#!/usr/bin/env bash
# ============================================================================
# verify.sh —— 镜像瘦身后功能回归验证
# 用法: ./scripts/verify.sh <image-tag> [ACCESS_KEY]
# 覆盖: 镜像体积 / 四端口存活 / CDP 鉴权 / MCP 鉴权 / 浏览器真实渲染
# ============================================================================
set -uo pipefail

IMAGE="${1:-browser-sandbox-slim:extreme}"
KEY="${2:-extreme-slim-key-2026}"
NAME="slim-verify-$$"
PASS=0
FAIL=0

ok()   { echo "  [PASS] $1"; PASS=$((PASS+1)); }
bad()  { echo "  [FAIL] $1"; FAIL=$((FAIL+1)); }
info() { echo "  [INFO] $1"; }

echo "========================================================"
echo " 镜像瘦身回归验证  image=$IMAGE"
echo "========================================================"

echo
echo "--- 0. 镜像体积 ---"
docker images "$IMAGE" --format "{{.Repository}}:{{.Tag}}  CONTENT={{.Size}}  DISK={{.Size}}"
CONTAINER_ID=$(docker create "$IMAGE" 2>/dev/null)
if [ -n "$CONTAINER_ID" ]; then
  ROOTFS_BYTES=$(docker export "$CONTAINER_ID" 2>/dev/null | wc -c | tr -d ' ')
  TAR_BYTES=$(docker export "$CONTAINER_ID" 2>/dev/null | gzip -c | wc -c | tr -d ' ')
  docker rm -f "$CONTAINER_ID" >/dev/null 2>&1
  info "解包 rootfs: $((ROOTFS_BYTES/1024/1024)) MB"
  info "rootfs+gzip: $((TAR_BYTES/1024/1024)) MB"
fi

echo
echo "--- 1. 启动容器 ---"
docker rm -f "$NAME" >/dev/null 2>&1
docker run -d --name "$NAME" --shm-size=2gb \
  -p 16080:6080 -p 19222:9222 -p 18931:8931 -p 149983:49983 \
  -e ACCESS_KEY="$KEY" \
  "$IMAGE" >/dev/null 2>&1 || { bad "容器启动失败"; exit 1; }
ok "容器已启动"

echo
echo "--- 2. 等待服务就绪 ---"
for i in $(seq 1 30); do
  CDP_OK=$(curl -s -o /dev/null -w "%{http_code}" "http://127.0.0.1:19222/$KEY/json/version" 2>/dev/null)
  [ "$CDP_OK" = "200" ] && break
  sleep 1
done
info "等待 $i 秒后 CDP 状态码=$CDP_OK"

echo
echo "--- 3. 端口与鉴权 ---"
NOVNC_CODE=$(curl -s -o /dev/null -w "%{http_code}" "http://127.0.0.1:16080/" 2>/dev/null)
REDIRECT=$(curl -s -o /dev/null -w "%{redirect_url}" "http://127.0.0.1:16080/" 2>/dev/null)
case "$NOVNC_CODE" in 200|302) ok "noVNC :6080 响应 $NOVNC_CODE" ;; *) bad "noVNC :6080 返回 $NOVNC_CODE" ;; esac
case "$REDIRECT" in *autoconnect=true*) ok "noVNC 自动连接跳转正常" ;; *) bad "noVNC 未跳转 autoconnect ($REDIRECT)" ;; esac

CDP_NOKEY=$(curl -s -o /dev/null -w "%{http_code}" "http://127.0.0.1:19222/json/version" 2>/dev/null)
[ "$CDP_NOKEY" = "403" ] && ok "CDP 无 Key 返回 403" || bad "CDP 无 Key 返回 $CDP_NOKEY（期望 403）"

CDP_KEY=$(curl -s -o /dev/null -w "%{http_code}" "http://127.0.0.1:19222/$KEY/json/version" 2>/dev/null)
[ "$CDP_KEY" = "200" ] && ok "CDP 正确 Key 返回 200" || bad "CDP 正确 Key 返回 $CDP_KEY"

MCP_NOKEY=$(curl -s -o /dev/null -w "%{http_code}" "http://127.0.0.1:18931/mcp" 2>/dev/null)
[ "$MCP_NOKEY" = "403" ] && ok "MCP 无 Key 返回 403" || bad "MCP 无 Key 返回 $MCP_NOKEY（期望 403）"

MCP_KEY=$(curl -s -o /dev/null -w "%{http_code}" "http://127.0.0.1:18931/$KEY/mcp" 2>/dev/null)
case "$MCP_KEY" in 200|400|406) ok "MCP 正确 Key 返回 $MCP_KEY" ;; *) bad "MCP 正确 Key 返回 $MCP_KEY" ;; esac

ENVD_CODE=$(curl -s -o /dev/null -w "%{http_code}" "http://127.0.0.1:149983/" 2>/dev/null)
info "envd :49983 HTTP $ENVD_CODE"

echo
echo "--- 4. CDP webSocketDebuggerUrl 重写 ---"
WS_URL=$(curl -s "http://127.0.0.1:19222/$KEY/json/version" 2>/dev/null | grep -o '"webSocketDebuggerUrl":"[^"]*"' | head -1)
info "WS URL: $WS_URL"
case "$WS_URL" in
  *"/$KEY/devtools"*) ok "WS 地址已重写为带 Key 的外部地址" ;;
  *) bad "WS 地址未正确重写: $WS_URL" ;;
esac

echo
echo "--- 5. 浏览器真实渲染（Playwright 走 CDP）---"
cat > /tmp/slim-render-test.py <<'PYEOF'
import sys, json
try:
    from playwright.sync_api import sync_playwright
except ImportError:
    print("  [SKIP] 宿主机无 playwright，改用容器内验证")
    sys.exit(3)

key = sys.argv[1] if len(sys.argv) > 1 else "extreme-slim-key-2026"
try:
    with sync_playwright() as p:
        browser = p.chromium.connect_over_cdp(f"http://127.0.0.1:19222/{key}")
        ctx = browser.contexts[0] if browser.contexts else browser.new_context()
        page = ctx.pages[0] if ctx.pages else ctx.new_page()
        page.goto("data:text/html,<html><body style='background:#1a73e8;color:#fff;font-size:48px;font-family:sans-serif'><h1>SLIM-RENDER-OK</h1><p>中文渲染测试 12345</p></body></html>")
        page.wait_for_timeout(800)
        title = page.evaluate("document.body.innerText")
        shot = page.screenshot(path="/tmp/slim-verify.png")
        print(f"  [PASS] 页面文本: {title[:40]!r}")
        print(f"  [PASS] 截图已生成 /tmp/slim-verify.png ({len(shot)} bytes)")
        sys.exit(0)
except Exception as e:
    print(f"  [FAIL] 渲染验证失败: {e}")
    sys.exit(1)
PYEOF

python3 /tmp/slim-render-test.py "$KEY"
PY_RC=$?
if [ $PY_RC -eq 3 ]; then
  info "宿主机无 playwright，使用容器内 Chromium 命令行验证渲染"
  docker exec "$NAME" chromium --no-sandbox --disable-gpu --disable-dev-shm-usage \
    --dump-dom "data:text/html,<h1>RENDER-OK</h1>" 2>/dev/null | grep -q "RENDER-OK" \
    && ok "容器内 Chromium 渲染正常" \
    || bad "容器内 Chromium 渲染失败"
elif [ $PY_RC -ne 0 ]; then
  bad "Playwright 渲染验证失败"
else
  PASS=$((PASS+1))
fi

echo
echo "--- 6. 进程存活 ---"
docker exec "$NAME" ps aux 2>/dev/null | grep -E "Xvnc|chromium|node|envd" | grep -v grep | awk '{print "  [INFO] "$11" "$12}' | head -8
SRV_COUNT=$(docker exec "$NAME" ps aux 2>/dev/null | grep -cE "Xvnc|chromium|websockify|cdp-auth|mcp-auth|envd")
[ "$SRV_COUNT" -ge 5 ] && ok "核心进程数=$SRV_COUNT（Xvnc/Chromium/3 代理/envd）" || bad "核心进程数不足: $SRV_COUNT"

echo
echo "========================================================"
echo " 结果: PASS=$PASS  FAIL=$FAIL"
echo "========================================================"
[ "$FAIL" -eq 0 ] && echo " 全部通过 ✓" || echo " 存在失败项 ✗"
echo " 容器保留: $NAME（可 docker logs / docker exec 排查）"
exit "$FAIL"
