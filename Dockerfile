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
    LANG=zh_CN.UTF-8 \
    LC_ALL=zh_CN.UTF-8 \
    TZ=Asia/Shanghai

# 1. 安装开发组件 (build-essential)、XFCE 桌面、Chromium、VNC/noVNC、Nginx 及中文字体
# 注：Debian 13 (trixie) 完成了 64-bit time_t (t64) 迁移，Playwright/Chromium 依赖库已由 apt 自动解析，仅需显式补充 libasound2t64
RUN apt-get update && apt-get install -y --no-install-recommends \
    # 基础编译与开发工具
    build-essential \
    git \
    curl \
    wget \
    ca-certificates \
    gnupg \
    locales \
    tzdata \
    procps \
    net-tools \
    nginx \
    supervisor \
    # Node.js 20+ 运行时与 npm（Playwright MCP 依赖）
    nodejs \
    npm \
    # XFCE4 桌面环境与虚拟显示
    xfce4 \
    xfce4-goodies \
    xfce4-terminal \
    xvfb \
    dbus-x11 \
    x11-utils \
    x11-xserver-utils \
    # VNC 与 noVNC 三大核心组件
    x11vnc \
    novnc \
    websockify \
    # Chromium 浏览器与 Playwright 运行时依赖 (Debian 13 Trixie)
    chromium \
    chromium-driver \
    chromium-sandbox \
    libnss3 \
    libatk-bridge2.0-0t64 \
    libdrm2 \
    libxkbcommon0 \
    libgbm1 \
    libasound2t64 \
    # 中文字体与 Emoji 字体支持
    fonts-wqy-zenhei \
    fonts-wqy-microhei \
    fonts-noto-cjk \
    fonts-noto-color-emoji \
    fontconfig \
    && sed -i '/zh_CN.UTF-8/s/^# //g' /etc/locale.gen \
    && sed -i '/en_US.UTF-8/s/^# //g' /etc/locale.gen \
    && locale-gen \
    && fc-cache -fv \
    && ln -sf /usr/share/novnc/vnc.html /usr/share/novnc/index.html \
    && rm -f /etc/nginx/sites-enabled/default \
    && apt-get clean \
    && rm -rf /var/lib/apt/lists/*

# 2. 创建 Chromium 用户数据目录并禁用 XFCE 锁屏/屏保
RUN mkdir -p /root/chromium-profile /var/log/supervisor && \
    rm -f /etc/xdg/autostart/xfce4-screensaver.desktop \
          /etc/xdg/autostart/light-locker.desktop

# 3. 拷贝 Supervisor 配置与启动脚本
COPY supervisord.conf /etc/supervisor/conf.d/supervisord.conf
COPY entrypoint.sh /entrypoint.sh
RUN chmod +x /entrypoint.sh

# 4. 拷贝 envd 二进制与 XFCE 会话启动包装脚本（均由 supervisord 托管）
COPY --chmod=755 envd /usr/local/bin/envd
COPY --chmod=755 start-xfce-session.sh /usr/local/bin/start-xfce-session.sh

# 5. 安装官方 Playwright MCP（通过 CDP 接管容器内 Chromium，由 Nginx 鉴权代理对外发布）
RUN npm install -g @playwright/mcp@latest && npm cache clean --force

# 暴露端口：5900 (VNC), 6080 (noVNC Web), 9222 (Playwright CDP), 8931 (Playwright MCP), 49983 (envd)
EXPOSE 5900 6080 9222 8931 49983

ENTRYPOINT ["/entrypoint.sh"]
