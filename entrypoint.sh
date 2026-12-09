#!/usr/bin/env bash
set -e

# 清理可能残留的 X11 锁文件，防止容器重启失败
rm -f /tmp/.X99-lock /tmp/.X11-unix/X99

# 清理上一次会话残留的 D-Bus 状态，防止 XFCE 启动时读到失效的总线地址
# （容器 stop/start 后可写层保留旧 socket 与 session-bus 记录，会导致 settings server 弹窗）
unset DBUS_SESSION_BUS_ADDRESS
rm -rf /root/.dbus/session-bus
rm -f /tmp/dbus-*

# 确保 D-Bus 运行目录存在
mkdir -p /run/dbus
dbus-uuidgen > /var/lib/dbus/machine-id 2>/dev/null || true

# 统一密钥配置（同时支持 ACCESS_KEY 或 VNC_PASSWORD 环境变量，默认 mysecretkey）
KEY="${ACCESS_KEY:-${VNC_PASSWORD:-mysecretkey}}"

# 1. 配置 x11vnc 密码（配合 noVNC URL 参数 ?autoconnect=true&password=KEY 实现免弹窗直连）
mkdir -p /root/.vnc
x11vnc -storepasswd "${KEY}" /root/.vnc/passwd

# 2. 生成 Nginx 鉴权反向代理配置（CDP WebSocket + Playwright MCP streamable HTTP）
# 支持两种 URL 免弹窗传参方式：
#   方式 A (路径带 Key，推荐): http://localhost:9222/<KEY> 或 http://localhost:8931/<KEY>/mcp
#   方式 B (Query 参数带 Key): http://localhost:9222/?key=<KEY> 或 http://localhost:8931/mcp?key=<KEY>
cat > /etc/nginx/conf.d/cdp.conf <<EOF
map \$http_upgrade \$connection_upgrade {
    default upgrade;
    ''      close;
}

server {
    listen ${CDP_PORT};
    server_name _;

    # 方式 A：URL 路径携带密钥 /<KEY>/...（自动重写并修正 /json/version 返回的 ws 地址）
    location ~ ^/${KEY}(/.*)?\$ {
        set \$upstream_path \$1;
        if (\$upstream_path = "") {
            set \$upstream_path "/";
        }
        proxy_pass http://127.0.0.1:9223\$upstream_path\$is_args\$args;
        proxy_http_version 1.1;
        proxy_set_header Upgrade \$http_upgrade;
        proxy_set_header Connection \$connection_upgrade;
        proxy_set_header Host 127.0.0.1:9223;
        proxy_read_timeout 86400s;
        proxy_send_timeout 86400s;

        # 将 Chromium 返回的 WebSocket URL 自动注入 /<KEY> 前缀，确保 Playwright 后续 WS 握手自动带 Key
        sub_filter_types application/json;
        sub_filter_once off;
        sub_filter '127.0.0.1:9223/' '\$http_host/${KEY}/';
    }

    # 方式 B：URL Query 参数携带密钥 ?key=<KEY>
    location / {
        if (\$arg_key != "${KEY}") {
            return 403 "Forbidden: Invalid or missing key";
        }
        proxy_pass http://127.0.0.1:9223;
        proxy_http_version 1.1;
        proxy_set_header Upgrade \$http_upgrade;
        proxy_set_header Connection \$connection_upgrade;
        proxy_set_header Host 127.0.0.1:9223;
        proxy_read_timeout 86400s;
        proxy_send_timeout 86400s;

        sub_filter_types application/json;
        sub_filter_once off;
        sub_filter '127.0.0.1:9223/' '\$http_host/${KEY}/';
    }
}

server {
    listen ${MCP_PORT};
    server_name _;

    # 方式 A：URL 路径携带密钥 /<KEY>/mcp（Playwright MCP，streamable HTTP）
    location ~ ^/${KEY}(/.*)?\$ {
        set \$upstream_path \$1;
        if (\$upstream_path = "") {
            set \$upstream_path "/";
        }
        proxy_pass http://127.0.0.1:8932\$upstream_path\$is_args\$args;
        proxy_http_version 1.1;
        proxy_set_header Connection "";
        # Host 重写为回环地址，满足 playwright-mcp 默认 allowed-hosts（DNS rebinding）校验
        proxy_set_header Host 127.0.0.1:8932;
        # SSE / streamable HTTP 长连接必须关闭代理缓冲，保证事件实时透传
        proxy_buffering off;
        proxy_cache off;
        proxy_read_timeout 86400s;
        proxy_send_timeout 86400s;
    }

    # 方式 B：URL Query 参数携带密钥 ?key=<KEY>
    location / {
        if (\$arg_key != "${KEY}") {
            return 403 "Forbidden: Invalid or missing key";
        }
        proxy_pass http://127.0.0.1:8932;
        proxy_http_version 1.1;
        proxy_set_header Connection "";
        proxy_set_header Host 127.0.0.1:8932;
        proxy_buffering off;
        proxy_cache off;
        proxy_read_timeout 86400s;
        proxy_send_timeout 86400s;
    }
}
EOF

echo "========================================================================="
echo " Debian XFCE + noVNC + Chromium Container (URL Key Auth Enabled)"
echo " - noVNC 免弹窗直连 URL : http://localhost:${NOVNC_PORT}/vnc.html?autoconnect=true&password=${KEY}"
echo " - Playwright CDP URL 1 : http://localhost:${CDP_PORT}/${KEY}"
echo " - Playwright CDP URL 2 : http://localhost:${CDP_PORT}/?key=${KEY}"
echo " - Playwright MCP URL   : http://localhost:${MCP_PORT}/${KEY}/mcp"
echo "========================================================================="

exec /usr/bin/supervisord -c /etc/supervisor/conf.d/supervisord.conf