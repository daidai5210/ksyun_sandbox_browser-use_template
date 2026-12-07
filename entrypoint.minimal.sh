#!/usr/bin/env bash
# ============================================================================
# entrypoint.sh (MicroVM 精简版)
# - 统一 Nginx 反向代理，对外唯一端口 8000
# - 四路路由: /novnc (noVNC) / /cdp (CDP) / /mcp (MCP) / 默认 (envd)
# ============================================================================
set -e

rm -f /tmp/.X99-lock /tmp/.X11-unix/X99
mkdir -p /run/dbus /root/.vnc
dbus-uuidgen > /var/lib/dbus/machine-id 2>/dev/null || true

KEY="${ACCESS_KEY:-${VNC_PASSWORD:-mysecretkey}}"

# 1. VNC 密码
x11vnc -storepasswd "${KEY}" /root/.vnc/passwd

# 2. 生成统一 Nginx 代理配置（单端口 8000 路由四路服务）
cat > /etc/nginx/conf.d/unified.conf <<NGINXEOF
map \$http_upgrade \$connection_upgrade {
    default upgrade;
    ''      close;
}

server {
    listen ${PROXY_PORT};
    server_name _;

    # ---- noVNC Web 桌面 ----
    location /novnc/ {
        proxy_pass http://127.0.0.1:${NOVNC_PORT}/;
        proxy_http_version 1.1;
        proxy_set_header Upgrade \$http_upgrade;
        proxy_set_header Connection "upgrade";
        proxy_read_timeout 86400s;
        proxy_send_timeout 86400s;
    }

    # ---- Playwright CDP（路径 Key 鉴权） ----
    location ~ ^/cdp/(.+?)(/.*)?\$ {
        set \$cdp_key \$1;
        if (\$cdp_key != "${KEY}") {
            return 403 "Forbidden: Invalid CDP key";
        }
        set \$cdp_path \$2;
        if (\$cdp_path = "") {
            set \$cdp_path "/";
        }
        proxy_pass http://127.0.0.1:${CDP_PORT}\$cdp_path\$is_args\$args;
        proxy_http_version 1.1;
        proxy_set_header Upgrade \$http_upgrade;
        proxy_set_header Connection \$connection_upgrade;
        proxy_set_header Host 127.0.0.1:${CDP_PORT};
        proxy_read_timeout 86400s;
        proxy_send_timeout 86400s;

        # 重写 Chromium 返回的 ws 地址，注入 /cdp/KEY 前缀
        sub_filter_types application/json;
        sub_filter_once off;
        sub_filter '127.0.0.1:${CDP_PORT}/' '\$http_host/cdp/${KEY}/';
    }

    # ---- Playwright MCP（路径 Key 鉴权，streamable HTTP） ----
    location ~ ^/mcp/(.+?)(/.*)?\$ {
        set \$mcp_key \$1;
        if (\$mcp_key != "${KEY}") {
            return 403 "Forbidden: Invalid MCP key";
        }
        set \$mcp_path \$2;
        if (\$mcp_path = "") {
            set \$mcp_path "/";
        }
        proxy_pass http://127.0.0.1:${MCP_PORT}\$mcp_path\$is_args\$args;
        proxy_http_version 1.1;
        proxy_set_header Connection "";
        proxy_set_header Host 127.0.0.1:${MCP_PORT};
        proxy_buffering off;
        proxy_cache off;
        proxy_read_timeout 86400s;
        proxy_send_timeout 86400s;
    }

    # ---- 默认路由: envd 管理服务 ----
    location / {
        proxy_pass http://127.0.0.1:49983;
        proxy_http_version 1.1;
        proxy_set_header Upgrade \$http_upgrade;
        proxy_set_header Connection "upgrade";
        proxy_read_timeout 86400s;
        proxy_send_timeout 86400s;
    }
}
NGINXEOF

echo "===================================================================="
echo " MicroVM 浏览器沙箱 (精简版)"
echo " 统一入口 : http://0.0.0.0:${PROXY_PORT}"
echo " noVNC    : /novnc/vnc.html?autoconnect=true&password=${KEY}"
echo " CDP      : /cdp/${KEY}/json/version"
echo " MCP      : /mcp/${KEY}/mcp"
echo " envd     : / (默认路由，AgentKit 自动连接)"
echo "===================================================================="

exec /usr/bin/supervisord -c /etc/supervisor/conf.d/supervisord.conf