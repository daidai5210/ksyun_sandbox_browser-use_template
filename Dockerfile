# ============================================================================
# 多阶段构建：无 Nginx、无 supervisord 的极简浏览器沙箱
# 直连端口: 6080 noVNC / 9222 CDP / 8931 MCP / 49983 envd
# ============================================================================
FROM debian:trixie-slim AS builder

ENV DEBIAN_FRONTEND=noninteractive
ARG NODE_VERSION=20.19.2
ARG PLAYWRIGHT_MCP_VERSION=0.0.86

RUN sed -i 's|http://deb.debian.org/debian|http://mirrors.aliyun.com/debian|g' /etc/apt/sources.list.d/debian.sources \
    && sed -i 's|http://security.debian.org/debian-security|http://mirrors.aliyun.com/debian-security|g' /etc/apt/sources.list.d/debian.sources \
    && apt-get update \
    && apt-get install -y --no-install-recommends ca-certificates curl xz-utils \
    && rm -rf /var/lib/apt/lists/*

RUN curl -fsSL "https://npmmirror.com/mirrors/node/v${NODE_VERSION}/node-v${NODE_VERSION}-linux-x64.tar.xz" -o /tmp/node.tar.xz \
    && tar -xJf /tmp/node.tar.xz -C /usr/local --strip-components=1 \
        "node-v${NODE_VERSION}-linux-x64/bin/node" \
        "node-v${NODE_VERSION}-linux-x64/bin/npm" \
        "node-v${NODE_VERSION}-linux-x64/lib/node_modules/npm" \
    && rm /tmp/node.tar.xz \
    && npm config set registry https://registry.npmmirror.com

RUN npm install -g "@playwright/mcp@${PLAYWRIGHT_MCP_VERSION}" ws \
    && npm cache clean --force \
    && find /usr/local/lib/node_modules -type f \( -name "*.d.ts" -o -name "*.map" -o -name "*.md" -o -name "LICENSE*" \) -delete \
    && find /usr/local/lib/node_modules -type d \( -name "test" -o -name "tests" -o -name "docs" \) -exec rm -rf {} + 2>/dev/null || true

# 纯静态 noVNC（apt-get download 不引入 Python3）
RUN sed -i 's|http://deb.debian.org/debian|http://mirrors.aliyun.com/debian|g' /etc/apt/sources.list.d/debian.sources \
    && apt-get update \
    && mkdir -p /tmp/novnc-deb /opt/novnc \
    && cd /tmp/novnc-deb \
    && apt-get download novnc \
    && dpkg-deb -x ./*.deb /tmp/novnc-deb \
    && cp -a /tmp/novnc-deb/usr/share/novnc/. /opt/novnc/ \
    && ln -sf /opt/novnc/vnc.html /opt/novnc/index.html \
    && rm -rf /tmp/novnc-deb /var/lib/apt/lists/*

# ============================================================================
FROM debian:trixie-slim

ENV DEBIAN_FRONTEND=noninteractive \
    DISPLAY=:99 \
    SCREEN_WIDTH=1920 \
    SCREEN_HEIGHT=1080 \
    SCREEN_DEPTH=24 \
    VNC_PORT=5900 \
    NOVNC_PORT=6080 \
    CDP_PORT=9222 \
    MCP_PORT=8931 \
    ACCESS_KEY=mysecretkey \
    LANG=C.UTF-8 \
    LC_ALL=C.UTF-8 \
    TZ=Asia/Shanghai \
    NODE_PATH=/usr/local/lib/node_modules

RUN sed -i 's|http://deb.debian.org/debian|http://mirrors.aliyun.com/debian|g' /etc/apt/sources.list.d/debian.sources \
    && sed -i 's|http://security.debian.org/debian-security|http://mirrors.aliyun.com/debian-security|g' /etc/apt/sources.list.d/debian.sources \
    && apt-get update \
    && apt-get install -y --no-install-recommends \
        tini \
        ca-certificates tzdata \
        tigervnc-standalone-server tigervnc-tools \
        chromium \
        libnss3 libatk-bridge2.0-0t64 libdrm2 libxkbcommon0 libgbm1 libasound2t64 \
        fonts-wqy-microhei fonts-noto-cjk fontconfig \
    && ln -snf /usr/share/zoneinfo/$TZ /etc/localtime && echo $TZ > /etc/timezone \
    && fc-cache -fv \
    && mkdir -p /root/chromium-profile /run/dbus \
    && find /usr/lib/chromium/locales -type f ! -name 'zh-CN.pak' ! -name 'en-US.pak' -delete 2>/dev/null || true \
    && rm -rf /usr/share/doc/* /usr/share/man/* /usr/share/info/* \
        /usr/share/icons/* /usr/share/themes/* \
        /var/cache/apt/* /var/lib/apt/lists/* \
    && find /usr/share/locale -mindepth 1 -maxdepth 1 \
        ! -name 'en*' ! -name 'zh*' ! -name 'locale.alias' \
        -exec rm -rf {} + 2>/dev/null || true

COPY --from=builder /usr/local/bin/node /usr/local/bin/node
COPY --from=builder /usr/local/lib/node_modules/@playwright /usr/local/lib/node_modules/@playwright
COPY --from=builder /usr/local/lib/node_modules/ws /usr/local/lib/node_modules/ws
COPY --from=builder /opt/novnc /usr/share/novnc

COPY scripts/websockify.js /usr/local/bin/websockify.js
COPY scripts/cdp-auth.js /usr/local/bin/cdp-auth.js
COPY scripts/mcp-auth.js /usr/local/bin/mcp-auth.js
COPY scripts/entrypoint.sh /entrypoint.sh
RUN chmod +x /entrypoint.sh
COPY envd /usr/local/bin/envd
RUN chmod +x /usr/local/bin/envd

EXPOSE 6080 9222 8931 49983
ENTRYPOINT ["/usr/bin/tini", "--", "/entrypoint.sh"]