#!/usr/bin/env bash
# ============================================================================
# verify.sh —— 镜像瘦身后功能回归验证
# 用法: ./scripts/verify.sh <image-tag> [ACCESS_KEY]
# 覆盖: 镜像体积 / 四端口存活 / CDP 鉴权 / MCP 鉴权 / WS 重写 / 真实渲染 + 中文字形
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
echo "--- 0. 镜像体积（三口径）---"
docker images "$IMAGE" --format "  DISK(块对齐)={{.Size}}"
CONTAINER_ID=$(docker create "$IMAGE" 2>/dev/null)
if [ -n "$CONTAINER_ID" ]; then
  ROOTFS_BYTES=$(docker export "$CONTAINER_ID" 2>/dev/null | wc -c | tr -d ' ')
  GZ_BYTES=$(docker export "$CONTAINER_ID" 2>/dev/null | gzip -c | wc -c | tr -d ' ')
  docker rm -f "$CONTAINER_ID" >/dev/null 2>&1
  info "解包 rootfs      : $((ROOTFS_BYTES/1024/1024)) MB"
  info "rootfs + gzip    : $((GZ_BYTES/1024/1024)) MB"
fi
SAVE_BYTES=$(docker save "$IMAGE" 2>/dev/null | gzip -c | wc -c | tr -d ' ')
info "镜像压缩包(发布) : $((SAVE_BYTES/1024/1024)) MB"

echo
echo "--- 1. 启动容器 ---"
docker rm -f "$NAME" >/dev/null 2>&1
docker run -d --name "$NAME" --shm-size=2gb \
  -p 16080:6080 -p 19222:9222 -p 18931:8931 -p 14983:49983 \
  -e ACCESS_KEY="$KEY" \
  "$IMAGE" >/dev/null || { bad "容器启动失败"; exit 1; }
ok "容器已启动"

echo
echo "--- 2. 等待服务就绪 ---"
CDP_OK=000
for i in $(seq 1 40); do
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

ENVD_CODE=$(curl -s -o /dev/null -w "%{http_code}" "http://127.0.0.1:14983/" 2>/dev/null)
case "$ENVD_CODE" in 200|404) ok "envd :49983 存活 ($ENVD_CODE)" ;; *) bad "envd :49983 返回 $ENVD_CODE" ;; esac

echo
echo "--- 4. CDP webSocketDebuggerUrl 重写 ---"
WS_URL=$(curl -s "http://127.0.0.1:19222/$KEY/json/version" 2>/dev/null | grep -o '"webSocketDebuggerUrl":"[^"]*"' | head -1)
info "WS URL: $WS_URL"
case "$WS_URL" in
  *"/$KEY/devtools"*) ok "WS 地址已重写为带 Key 的外部地址" ;;
  *) bad "WS 地址未正确重写: $WS_URL" ;;
esac

echo
echo "--- 5. 真实渲染（容器内 node + ws 走 CDP）---"
# 注意：不能用第二个 chromium --dump-dom，容器内已有实例会永久挂住。
cat > /tmp/slim-render.js <<'JSEOF'
const http = require('http');
const WebSocket = require('ws');

const getJSON = p => new Promise((res, rej) => {
  http.get('http://127.0.0.1:9223' + p, r => {
    let d = ''; r.on('data', c => d += c);
    r.on('end', () => { try { res(JSON.parse(d)); } catch (e) { rej(e); } });
  }).on('error', rej);
});

(async () => {
  const list = await getJSON('/json/list');
  const page = list.find(t => t.type === 'page');
  if (!page) { console.log('FAIL no page target'); process.exit(1); }

  const ws = new WebSocket(page.webSocketDebuggerUrl);
  let id = 0; const pending = new Map();
  const send = (method, params = {}) => new Promise((res, rej) => {
    const i = ++id; pending.set(i, { res, rej });
    ws.send(JSON.stringify({ id: i, method, params }));
  });
  ws.on('message', m => {
    const msg = JSON.parse(m);
    if (msg.id && pending.has(msg.id)) {
      const { res, rej } = pending.get(msg.id); pending.delete(msg.id);
      msg.error ? rej(new Error(msg.error.message)) : res(msg.result);
    }
  });
  await new Promise((res, rej) => { ws.on('open', res); ws.on('error', rej); });

  await send('Page.enable');
  await send('Page.navigate', { url: "data:text/html;charset=utf-8,<html><body style='background:%231a73e8;color:%23fff;font-size:48px;font-family:sans-serif'><h1>SLIM-RENDER-OK</h1><p>中文渲染测试 12345</p></body></html>" });
  await new Promise(r => setTimeout(r, 1500));

  const text = (await send('Runtime.evaluate', {
    expression: 'document.body.innerText', returnByValue: true })).result.value;

  // 字形检测：画「中」与缺字符 U+FFFF，比对像素量，不同即说明有真实中文字形
  const glyph = (await send('Runtime.evaluate', {
    expression: `(() => {
      const c = document.createElement('canvas'); c.width = 64; c.height = 64;
      const g = c.getContext('2d');
      const draw = ch => { g.clearRect(0,0,64,64); g.font = '32px sans-serif'; g.fillStyle = '#000';
        g.fillText(ch, 8, 44); const d = g.getImageData(0,0,64,64).data; let s = 0;
        for (let i = 3; i < d.length; i += 4) s += d[i]; return s; };
      return JSON.stringify({ zhong: draw('中'), tofu: draw('\\uFFFF'), latin: draw('A') });
    })()`, returnByValue: true })).result.value;

  const shot = await send('Page.captureScreenshot', { format: 'png' });
  console.log('TEXT ' + JSON.stringify((text || '').slice(0, 60)));
  console.log('GLYPH ' + glyph);
  console.log('SHOT ' + Buffer.from(shot.data, 'base64').length);
  ws.close();
  process.exit(0);
})().catch(e => { console.log('FAIL ' + e.message); process.exit(1); });
JSEOF

docker cp /tmp/slim-render.js "$NAME:/tmp/slim-render.js" >/dev/null 2>&1
RENDER=$(docker exec "$NAME" timeout 45 node /tmp/slim-render.js 2>&1)
echo "$RENDER" | sed 's/^/  | /'

if echo "$RENDER" | grep -q "SLIM-RENDER-OK" && echo "$RENDER" | grep -q "中文渲染测试"; then
  ok "页面导航 + DOM 文本正常"
else
  bad "页面渲染失败"
fi

ZH=$(echo "$RENDER" | grep '^GLYPH' | sed 's/.*"zhong":\([0-9]*\).*/\1/')
TF=$(echo "$RENDER" | grep '^GLYPH' | sed 's/.*"tofu":\([0-9]*\).*/\1/')
if [ -n "$ZH" ] && [ -n "$TF" ] && [ "$ZH" -gt 0 ] && [ "$ZH" != "$TF" ]; then
  ok "中文字形真实渲染（非豆腐块）zhong=$ZH tofu=$TF"
else
  bad "中文字形异常 zhong=${ZH:-?} tofu=${TF:-?}"
fi

SHOT=$(echo "$RENDER" | grep '^SHOT' | awk '{print $2}')
if [ -n "$SHOT" ] && [ "$SHOT" -gt 5000 ]; then
  ok "截图已生成 (${SHOT} bytes)"
else
  bad "截图异常 (${SHOT:-0} bytes)"
fi

echo
echo "--- 6. 进程存活（扫 /proc，镜像内无 ps）---"
PROC_LIST=$(docker exec "$NAME" sh -c 'for p in /proc/[0-9]*; do tr "\0" " " < "$p/cmdline" 2>/dev/null; echo; done' 2>/dev/null)
echo "$PROC_LIST" | grep -oE "(Xvnc|/usr/lib/chromium/chromium|websockify\.js|cdp-auth\.js|mcp-auth\.js|cli\.js|envd)" | sort | uniq -c | sed 's/^/  [INFO] /'
SRV_COUNT=$(echo "$PROC_LIST" | grep -cE "Xvnc|chromium|websockify|cdp-auth|mcp-auth|envd")
[ "$SRV_COUNT" -ge 5 ] && ok "核心进程数=$SRV_COUNT（Xvnc/Chromium/3 代理/envd）" || bad "核心进程数不足: $SRV_COUNT"

echo
echo "========================================================"
echo " 结果: PASS=$PASS  FAIL=$FAIL"
echo "========================================================"
[ "$FAIL" -eq 0 ] && echo " 全部通过 ✓" || echo " 存在失败项 ✗"
echo " 容器保留: $NAME（可 docker logs / docker exec 排查）"
exit "$FAIL"
