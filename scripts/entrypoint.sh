#!/usr/bin/env bash
# ============================================================================
# entrypoint.sh — 无 Nginx、无 supervisord
# 进程链: entrypoint.sh → envd(常驻) + 各服务(后台自动拉起)
# 直接端口映射：6080 noVNC / 9222 CDP / 8931 MCP / 49983 envd
# ============================================================================

export NODE_PATH=/usr/local/lib/node_modules
export PATH="/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"

# ---- AgentKit MicroVM 不继承 Dockerfile ENV，全部给默认值兜底 ----
export DISPLAY="${DISPLAY:-:99}"
export SCREEN_WIDTH="${SCREEN_WIDTH:-1920}"
export SCREEN_HEIGHT="${SCREEN_HEIGHT:-1080}"
export SCREEN_DEPTH="${SCREEN_DEPTH:-24}"
export VNC_PORT="${VNC_PORT:-5900}"
export NOVNC_PORT="${NOVNC_PORT:-6080}"
export CDP_PORT="${CDP_PORT:-9222}"
export MCP_PORT="${MCP_PORT:-8931}"
export TZ="${TZ:-Asia/Shanghai}"

KEY="${ACCESS_KEY:-${VNC_PASSWORD:-mysecretkey}}"
export ACCESS_KEY="${KEY}"
export CDP_WS_PROTO="${CDP_WS_PROTO:-}"

rm -f "/tmp/.X${DISPLAY#:}-lock" "/tmp/.X11-unix/X${DISPLAY#:}" /tmp/.X99-lock /tmp/.X11-unix/X99
mkdir -p /run/dbus /root/chromium-profile
dbus-uuidgen > /var/lib/dbus/machine-id 2>/dev/null

echo "========================================================================="
echo " Browser Sandbox (no nginx / no supervisord)"
echo " envd   : :49983 (resident)"
echo " noVNC  : :6080"
echo " CDP    : :9222  key=<KEY>"
echo " MCP    : :8931  key=<KEY>"
echo "========================================================================="

# ---- 0. envd 最先启动（AgentKit 常驻管理服务）----
/usr/local/bin/envd -port 49983 -isnotfc &
ENVD_PID=$!
echo "[entrypoint] envd started pid=$ENVD_PID"

# ---- 1. TigerVNC（崩溃自动拉起，每次启动前清理残留锁）----
run_xvnc() {
    while true; do
        rm -f "/tmp/.X${DISPLAY#:}-lock" "/tmp/.X11-unix/X${DISPLAY#:}" 2>/dev/null
        Xvnc "${DISPLAY}" \
            -geometry "${SCREEN_WIDTH}x${SCREEN_HEIGHT}" \
            -depth "${SCREEN_DEPTH}" \
            -rfbport "${VNC_PORT}" \
            -localhost -SecurityTypes None -AlwaysShared \
            -AcceptPointerEvents -AcceptKeyEvents || true
        echo "[entrypoint] Xvnc exited, restart in 1s"
        sleep 1
    done
}
run_xvnc &

for _ in $(seq 1 50); do
    [ -S "/tmp/.X11-unix/X${DISPLAY#:}" ] && break
    sleep 0.2
done
echo "[entrypoint] X11 ready"

# ---- 2. 剪贴板同步 ----
command -v vncconfig >/dev/null 2>&1 && vncconfig -nowin &

# ---- 3. Chromium（崩溃自动拉起）----
run_chromium() {
    while true; do
        chromium --no-sandbox --disable-dev-shm-usage --disable-gpu \
            --disable-crash-reporter --disk-cache-size=52428800 \
            --no-first-run --disable-infobars --disable-session-crashed-bubble \
            --lang=zh-CN --window-position=0,0 \
            --window-size="${SCREEN_WIDTH},${SCREEN_HEIGHT}" --start-maximized \
            --user-data-dir=/root/chromium-profile \
            --remote-debugging-address=127.0.0.1 --remote-debugging-port=9223 \
            about:blank || true
        echo "[entrypoint] chromium exited, restart in 1s"; sleep 1
    done
}
run_chromium &

# ---- 4. websockify（noVNC 静态页 + WebSocket，直连 6080）----
while true; do node /usr/local/bin/websockify.js; echo "[entrypoint] websockify exit, restart in 1s"; sleep 1; done &

# ---- 5. CDP 鉴权代理（9222 → 127.0.0.1:9223，URL Key，需重写 WS URL）----
while true; do \
    PROXY_LISTEN_PORT="$CDP_PORT" PROXY_TARGET_PORT=9223 PROXY_REWRITE_CDP_WS=1 \
    node /usr/local/bin/auth-proxy.js; \
    echo "[entrypoint] cdp-auth exit, restart in 1s"; sleep 1; done &

# ---- 6. Playwright MCP（回环 8932）----
while true; do node /usr/local/lib/node_modules/@playwright/mcp/cli.js \
    --host 127.0.0.1 --port 8932 --cdp-endpoint "http://127.0.0.1:9223" --shared-browser-context; \
    echo "[entrypoint] mcp exit, restart in 1s"; sleep 1; done &

# ---- 7. MCP 鉴权代理（8931 → 127.0.0.1:8932，URL Key，纯透传）----
while true; do \
    PROXY_LISTEN_PORT="$MCP_PORT" PROXY_TARGET_PORT=8932 PROXY_REWRITE_CDP_WS=0 \
    node /usr/local/bin/auth-proxy.js; \
    echo "[entrypoint] mcp-auth exit, restart in 1s"; sleep 1; done &

echo "[entrypoint] all background services launched"

# ---- 常驻等待：envd 退出才触发容器退出 ----
wait "$ENVD_PID"
CODE=$?
echo "[entrypoint] envd exited code=$CODE, shutting down"
kill 0 2>/dev/null
exit $CODE
