#!/usr/bin/env bash
# ============================================================================
# entrypoint.sh — supervisord 托管所有进程（含 envd 常驻服务）
#   AgentKit 通过 envd(49983) 管理沙箱，supervisord 保证全部服务 autorestart
# ============================================================================
set -e

# 清理 X11 锁文件
rm -f /tmp/.X99-lock /tmp/.X11-unix/X99

# D-Bus
mkdir -p /run/dbus
dbus-uuidgen > /var/lib/dbus/machine-id 2>/dev/null || true

# 密钥（同时支持 ACCESS_KEY 或 VNC_PASSWORD）
KEY="${ACCESS_KEY:-${VNC_PASSWORD:-mysecretkey}}"
export ACCESS_KEY="${KEY}"

# X11 剪贴板密码（noVNC URL ?password=KEY 免弹窗直连）
mkdir -p /root/.vnc
x11vnc -storepasswd "${KEY}" /root/.vnc/passwd 2>/dev/null || true

echo "========================================================================="
echo " Browser Sandbox (supervisord managed)"
echo " noVNC  : http://<host>:${NOVNC_PORT}/vnc.html?autoconnect=true&password=${KEY}"
echo " CDP    : http://<host>:${CDP_PORT}/${KEY}"
echo " MCP    : http://<host>:${MCP_PORT}/${KEY}/mcp"
echo " envd   : port 49983 (AgentKit resident service)"
echo "========================================================================="

exec /usr/bin/supervisord -c /etc/supervisor/conf.d/supervisord.conf