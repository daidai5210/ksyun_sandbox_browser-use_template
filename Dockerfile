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
    TZ=Asia/Shanghai \
    # 防御性配置：禁止 Playwright 相关包在安装时尝试下载内置浏览器，统一复用系统 Chromium
    PLAYWRIGHT_SKIP_BROWSER_DOWNLOAD=1

# 1. 安装核心运行环境
# 说明：以 Openbox 替代 XFCE 全家桶、移除编译工具链以减小体积；
# Chromium 运行依赖（libnss3/libgbm1/libasound2t64 及 mesa/LLVM 等）均由 apt 自动解析
RUN apt-get update && apt-get install -y --no-install-recommends \
    # 基础系统工具
    curl \
    ca-certificates \
    locales \
    tzdata \
    procps \
    nginx \
    supervisor \
    # Node.js 20+ 运行时与 npm（Playwright MCP 依赖）
    nodejs \
    npm \
    # 虚拟显示与极简窗口管理器（Openbox 替代 XFCE）
    xvfb \
    openbox \
    autocutsel \
    dbus-x11 \
    x11-xserver-utils \
    # VNC 与 noVNC 核心组件
    x11vnc \
    novnc \
    websockify \
    # Chromium 浏览器与 Selenium 驱动（功能完整保留）
    chromium \
    chromium-driver \
    chromium-sandbox \
    # 字体：与完整桌面版一致（noto-cjk 保证中文全覆盖），另加西文字体
    fonts-wqy-zenhei \
    fonts-wqy-microhei \
    fonts-noto-cjk \
    fonts-noto-color-emoji \
    fonts-liberation \
    fontconfig \
    && sed -i '/zh_CN.UTF-8/s/^# //g' /etc/locale.gen \
    && sed -i '/en_US.UTF-8/s/^# //g' /etc/locale.gen \
    && locale-gen \
    && fc-cache -fv \
    && ln -sf /usr/share/novnc/vnc.html /usr/share/novnc/index.html \
    && rm -f /etc/nginx/sites-enabled/default \
    && apt-get clean \
    && rm -rf /var/lib/apt/lists/*

# 2. 创建运行目录并配置 Openbox：所有窗口无边框并最大化（kiosk 式全屏 Chromium）
RUN mkdir -p /root/chromium-profile /var/log/supervisor /etc/xdg/openbox && \
    cat << 'EOF' > /etc/xdg/openbox/rc.xml
<?xml version="1.0" encoding="UTF-8"?>
<openbox_config xmlns="http://openbox.org/3.4/rc">
  <applications>
    <application class="*">
      <decor>no</decor>
      <maximized>true</maximized>
    </application>
  </applications>
</openbox_config>
EOF

# 3. 拷贝 Supervisor 配置与启动脚本
COPY supervisord.conf /etc/supervisor/conf.d/supervisord.conf
COPY entrypoint.sh /entrypoint.sh
RUN chmod +x /entrypoint.sh

# 4. 拷贝 envd 二进制（由 supervisord 托管，见 supervisord.conf 的 [program:envd]）
COPY --chmod=755 envd /usr/local/bin/envd

# 5. 安装官方 Playwright MCP（通过 CDP 接管容器内 Chromium，由 Nginx 鉴权代理对外发布）
RUN npm install -g @playwright/mcp@latest && npm cache clean --force

# 暴露端口：5900 (VNC), 6080 (noVNC Web), 9222 (Playwright CDP), 8931 (Playwright MCP), 49983 (envd)
EXPOSE 5900 6080 9222 8931 49983

ENTRYPOINT ["/entrypoint.sh"]
