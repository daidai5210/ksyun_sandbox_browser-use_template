# ============================================================================
# 多阶段构建：无 Nginx、无 supervisord 的极简浏览器沙箱 —— 极限瘦身版
# 直连端口: 6080 noVNC / 9222 CDP / 8931 MCP / 49983 envd
#
# 相对 slim 版追加三类极限清理（全部合入安装 RUN 同一层，避免层残留）：
#   1. mesa/LLVM/Z3 软件渲染栈 ~191MB
#      libgbm.so.1 / libGL.so.1 均为 libglvnd 薄壳，对 mesa 仅 dlopen 软依赖、
#      无硬 NEEDED；--disable-gpu + Xvnc 软件帧缓冲下不触发 GL 路径，可整体删除。
#   2. perl 全家 ~54MB
#      仅被 tigervnc-standalone-server -> libfile-readbackwards-perl 间接依赖，
#      入口直接 exec Xvnc，不经过 vncserver 包装脚本，可删。
#   3. Vulkan 验证层等调试件 ~23MB
#      libVkLayer_khronos_validation.so 为开发期校验层，--disable-gpu 下永不加载。
#      （crashpad handler 不可删：分组还原实验证实 stub 会让 Chromium 卡死在启动早期）
# 另在 builder 阶段 strip node 符号表（省 .symtab/.debug_* 约 4.8MB）。
#
# 注意：清理必须与 apt-get install 写在同一 RUN，否则被删文件仍留在历史层；
#      RUN 内不用 # 注释（行续接时会被 shell 注释掉后续命令），改用 : "..." 空操作。
# ============================================================================
FROM debian:trixie-slim AS builder

ENV DEBIAN_FRONTEND=noninteractive
ARG NODE_VERSION=20.19.2
ARG PLAYWRIGHT_MCP_VERSION=0.0.86

# apt 抗弱网：超时 + 重试，避免半开连接把构建挂死
RUN printf 'Acquire::http::Timeout "25";\nAcquire::https::Timeout "25";\nAcquire::Retries "5";\nAcquire::http::Pipeline-Depth "0";\n' \
        > /etc/apt/apt.conf.d/99resilient \
    && sed -i 's|http://deb.debian.org/debian|http://mirrors.tuna.tsinghua.edu.cn/debian|g' /etc/apt/sources.list.d/debian.sources \
    && sed -i 's|http://security.debian.org/debian-security|http://mirrors.tuna.tsinghua.edu.cn/debian-security|g' /etc/apt/sources.list.d/debian.sources \
    && apt-get update \
    && apt-get install -y --no-install-recommends ca-certificates curl xz-utils binutils \
    && rm -rf /var/lib/apt/lists/*

# Node：只解出运行时需要的路径，并立即 strip 符号表
RUN curl -fsSL "https://npmmirror.com/mirrors/node/v${NODE_VERSION}/node-v${NODE_VERSION}-linux-x64.tar.xz" -o /tmp/node.tar.xz \
    && tar -xJf /tmp/node.tar.xz -C /usr/local --strip-components=1 \
        "node-v${NODE_VERSION}-linux-x64/bin/node" \
        "node-v${NODE_VERSION}-linux-x64/bin/npm" \
        "node-v${NODE_VERSION}-linux-x64/lib/node_modules/npm" \
    && rm /tmp/node.tar.xz \
    && strip --strip-unneeded /usr/local/bin/node \
    && npm config set registry https://registry.npmmirror.com

# Playwright MCP + ws，并清理非运行时文件
RUN npm install -g "@playwright/mcp@${PLAYWRIGHT_MCP_VERSION}" ws \
    && npm cache clean --force \
    && find /usr/local/lib/node_modules -type f \( -name "*.d.ts" -o -name "*.map" -o -name "*.md" -o -name "LICENSE*" \) -delete \
    && find /usr/local/lib/node_modules -type d \( -name "test" -o -name "tests" -o -name "docs" \) -exec rm -rf {} + 2>/dev/null || true

# 纯静态 noVNC（apt-get download 不引入 Python3）
RUN printf 'Acquire::http::Timeout "25";\nAcquire::https::Timeout "25";\nAcquire::Retries "5";\n' \
        > /etc/apt/apt.conf.d/99resilient \
    && sed -i 's|http://deb.debian.org/debian|http://mirrors.tuna.tsinghua.edu.cn/debian|g' /etc/apt/sources.list.d/debian.sources \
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

# ---- 安装 + 极限清理：必须同一 RUN，否则删除无效（层残留）----
RUN printf 'Acquire::http::Timeout "25";\nAcquire::https::Timeout "25";\nAcquire::Retries "5";\nAcquire::http::Pipeline-Depth "0";\n' \
        > /etc/apt/apt.conf.d/99resilient \
    && sed -i 's|http://deb.debian.org/debian|http://mirrors.tuna.tsinghua.edu.cn/debian|g' /etc/apt/sources.list.d/debian.sources \
    && sed -i 's|http://security.debian.org/debian-security|http://mirrors.tuna.tsinghua.edu.cn/debian-security|g' /etc/apt/sources.list.d/debian.sources \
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
    && : "===== 1. mesa/LLVM/Z3 软件渲染栈 (~191MB) =====" \
    && rm -f /usr/lib/x86_64-linux-gnu/libLLVM.so* \
             /usr/lib/x86_64-linux-gnu/libLLVM-*.so* \
             /usr/lib/x86_64-linux-gnu/libgallium-*.so* \
             /usr/lib/x86_64-linux-gnu/libz3.so* \
    && rm -rf /usr/lib/x86_64-linux-gnu/dri \
    && : "===== 2. perl 全家 (~54MB) =====" \
    && rm -rf /usr/share/perl /usr/share/perl5 /etc/perl \
              /usr/lib/x86_64-linux-gnu/perl \
              /usr/lib/x86_64-linux-gnu/perl-base \
    && rm -f /usr/bin/perl* /usr/lib/x86_64-linux-gnu/libperl.so* \
    && : "===== 3. Vulkan 验证层 (~23MB) =====" \
    && rm -f /usr/lib/chromium/libVkLayer_khronos_validation.so \
             /usr/lib/chromium/libVkICD_mock_icd.so \
    && : "===== 3b. crashpad handler 必须保留原二进制 =====" \
    && : "  分组还原实验证实：stub（sleep infinity / exit 0）会让 Chromium 卡在启动早期，" \
    && : "  DevTools 永不绑定（进程数 4 vs 基线 13）。Chromium 必须 posix_spawn 它并等握手，" \
    && : "  3.3MB 换 191MB mesa 删除，划算。" \
    && : "===== 3c. Noto CJK 砍 Serif 与 Bold（~73MB），留 Sans-Regular + 文泉驿 =====" \
    && rm -f /usr/share/fonts/opentype/noto/NotoSerifCJK-*.ttc \
             /usr/share/fonts/opentype/noto/NotoSansCJK-Bold.ttc \
    && fc-cache -f >/dev/null 2>&1 \
    && : "===== 4. 包管理与 systemd 守护进程残留（保留 libsystemd.so.0）=====" \
    && rm -rf /var/lib/dpkg /var/lib/apt /var/cache/apt /var/cache/debconf \
              /usr/share/mime /usr/share/gtk-3.0 \
              /usr/lib/systemd /lib/systemd /etc/systemd \
              /usr/lib/x86_64-linux-gnu/systemd \
    && rm -f /usr/bin/systemd-* \
    && : "===== 5. 文档 / 主题 / locale 白名单 =====" \
    && find /usr/lib/chromium/locales -type f ! -name 'zh-CN.pak' ! -name 'en-US.pak' -delete 2>/dev/null || true \
    && rm -rf /usr/share/doc/* /usr/share/man/* /usr/share/info/* \
        /usr/share/icons/* /usr/share/themes/* \
    && find /usr/share/locale -mindepth 1 -maxdepth 1 \
        ! -name 'en*' ! -name 'zh*' ! -name 'locale.alias' \
        -exec rm -rf {} + 2>/dev/null || true \
    && : "===== 体积自检 =====" \
    && echo "SLIM REPORT:" \
    && du -sh /usr/lib/chromium /usr/lib/x86_64-linux-gnu /usr/local /usr/share 2>/dev/null \
    && du -sh / 2>/dev/null | tail -1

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
