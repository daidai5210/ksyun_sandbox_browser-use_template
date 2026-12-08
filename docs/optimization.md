# AgentKit 浏览器沙箱镜像精简与优化实践

> **平台**：金山云 AgentKit 沙箱平台（`https://mgr.cn-beijing-6.kbox.ksyun.com`）
>
> **目标**：面向 browser-use / computer-use 场景的远程浏览器沙箱镜像，在保留核心能力的前提下，把镜像体积压到极致（解包后 < 1GB），并解决 AgentKit MicroVM 环境下的启动与鉴权问题。
>
> **最终成果**：镜像压缩后 **1.39 GB**，`docker export` 解包后 **945.8 MB**，相比原始方案（约 2.6 GB）精简约 **64%**。

---

## 1. 背景与需求

### 1.1 场景

我们需要在 AgentKit 沙箱平台（MicroVM）上运行一个**远程浏览器环境**，支撑三类使用方式：

| 方式 | 用途 | 入口 |
| :--- | :--- | :--- |
| **browser-use** | AI Agent 通过 CDP/MCP 协议操控浏览器 | Chrome CDP / Playwright MCP |
| **computer-use** | AI Agent 操作完整桌面（已按需求移除） | — |
| **人工接管** | 用户通过 noVNC 实时查看并手动操作 | noVNC Web 桌面 |

### 1.2 平台特性

AgentKit 沙箱平台是金山云提供的 MicroVM 沙箱服务，具备以下特性（决定了我们的实现方式）：

- **单监听端口 + 端口映射**：模板可声明多个监听端口，平台按端口转发。
- **通过 envd 管理沙箱**：平台通过镜像内的 `envd` 服务（端口 `49983`）执行命令、传输文件、管理生命周期。**envd 必须常驻**，否则平台判定沙箱"无常驻服务"并回收。
- **不继承 Dockerfile ENV**：这是踩坑最多的一点——MicroVM 启动时**不会自动注入 Dockerfile 里 `ENV` 声明的环境变量**，必须在入口脚本里兜底。
- **URL 鉴权**：平台用 `?access_token=` 标识沙箱实例，服务层需自行做 Key 鉴权。

### 1.3 原始方案

我们基于一个成熟的开源模板（`ksyun_sandbox_browser-use_template`）起步，其架构为：

```
tini(PID 1) → entrypoint.sh → supervisord 托管全部进程
                                  ├── envd(49983)
                                  ├── Xvfb + xfce4 桌面
                                  ├── x11vnc + websockify(Python) → noVNC(6080)
                                  ├── Chromium → CDP(9223)
                                  ├── playwright-mcp(8932)
                                  └── Nginx 反向代理(9222/8931) → URL Key 鉴权
```

该方案功能完整，但**镜像解包后约 2.6 GB**，且依赖 Python3、Nginx、supervisord、XFCE 桌面等大量组件。我们的任务是在**不破坏 browser-use / noVNC 核心能力**的前提下大幅精简。

---

## 2. 精简策略总览

我们从 6 个维度入手，逐项裁剪非必要组件。以下是完整的优化清单与收益（收益为实测估算）：

| # | 优化项 | 做法 | 节省 |
| :--- | :--- | :--- | :--- |
| 1 | **去掉 XFCE 桌面** | 直接用 TigerVNC(Xvnc) + Chromium，不装桌面环境 | ~400 MB |
| 2 | **Node.js 改用官方二进制** | 从 npmmirror tarball 提取 `node`/`npm`，不装 Debian 的 `nodejs npm`（避免 341 个 `node-*` deb 包） | ~350 MB |
| 3 | **去掉编译工具链** | 删除 `build-essential`、`gcc`、`git`、`perl` 等 | ~280 MB |
| 4 | **字体精简** | 仅保留 `fonts-wqy-microhei`（~5MB），删 `fonts-noto-cjk`(89MB) 等 | ~95 MB |
| 5 | **`--no-install-recommends`** | 全线启用，杜绝 `python3-numpy`、`iso-codes` 等间接依赖 | ~150 MB |
| 6 | **去掉 Nginx + supervisord + Python3** | 用 Node.js 脚本替代反向代理与进程管理 | ~40 MB |
| 7 | **静态 noVNC** | `apt-get download novnc` 仅提取静态 web 文件，不安装（避免带入 Python3） | — |
| 8 | **多阶段构建** | builder 阶段装 Node/MCP/noVNC，runtime 阶段只拷贝运行时文件 | 避免 OverlayFS 跨层残留 |
| 9 | **Chromium 语言包裁剪** | 仅保留 `zh-CN.pak`/`en-US.pak` | ~30 MB |
| 10 | **locale / 文档 / 图标清理** | 删 `/usr/share/{doc,man,info}`、非中英 locale、图标主题 | ~100 MB |

**体积变化**：

| 指标 | 原始方案 | 优化后 | 降幅 |
| :--- | :--- | :--- | :--- |
| 镜像压缩包 | ~2.6 GB | **1.39 GB** | -46% |
| `docker export` 解包 | ~2.6 GB | **945.8 MB** | -64% |

---

## 3. 架构改造

### 3.1 进程模型对比

**原始（supervisord + Nginx）**：

```
tini → entrypoint.sh → supervisord
                        ├── envd
                        ├── Xvfb + xfce4
                        ├── x11vnc + websockify(Python)
                        ├── Chromium
                        ├── playwright-mcp
                        └── Nginx(鉴权反代)
```

**优化后（无 Nginx / 无 supervisord）**：

```
tini → entrypoint.sh → envd(常驻, 49983)
                        ├── Xvnc(崩溃自动拉起)
                        ├── vncconfig(剪贴板)
                        ├── Chromium(崩溃自动拉起, CDP:9223)
                        ├── websockify.js(6080: noVNC 静态页 + WebSocket)
                        ├── cdp-auth.js(9222→9223, URL Key 鉴权)
                        ├── playwright-mcp(8932)
                        └── mcp-auth.js(8931→8932, URL Key 鉴权)
                        wait(envd) → 任一核心进程退出则容器退出
```

关键变化：
- **supervisord → entrypoint.sh 自管理**：用 `while true` 循环实现崩溃自动拉起，用 `wait $ENVD_PID` 保活。
- **Nginx → Node.js 鉴权代理**：`cdp-auth.js`/`mcp-auth.js` 负责 URL Key 校验与转发，`websockify.js` 一体提供 noVNC 静态页 + WebSocket。
- **Xvfb + xfce4 + x11vnc → TigerVNC(Xvnc)**：单进程同时提供虚拟 X Server 和 VNC Server。

### 3.2 端口与鉴权

| 端口 | 服务 | 鉴权方式 | 说明 |
| :--- | :--- | :--- | :--- |
| `6080` | noVNC | 无（VNC 密码可选） | Web 远程桌面 |
| `9222` | Chrome CDP | URL Key：`/KEY/...` 或 `?key=...` | browser-use 入口 |
| `8931` | Playwright MCP | URL Key：`/KEY/mcp` 或 `?key=...` | AI Agent 入口 |
| `49983` | envd | 平台 token | AgentKit 常驻管理服务 |

CDP/MCP 的鉴权代理在转发时会**重写 WebSocket 地址**：Chromium 返回的 `webSocketDebuggerUrl` 指向内部 `127.0.0.1:9223`，代理将其改写为 `ws://<host>/<KEY>/devtools/...`，确保 Playwright 后续 WS 握手自动携带 Key。

---

## 4. 关键文件说明

项目目录结构：

```
.
├── Dockerfile          # 多阶段构建
├── entrypoint.sh       # 进程管理（envd 常驻 + 崩溃拉起）
├── websockify.js       # noVNC 静态页 + WebSocket 转发
├── cdp-auth.js         # CDP URL Key 鉴权代理 + WS 地址重写
├── mcp-auth.js         # MCP URL Key 鉴权代理
└── envd                # AgentKit 管理服务二进制
```

### 4.1 Dockerfile（多阶段构建）

- **Stage 1 (builder)**：下载 Node.js tarball（npmmirror 源）、安装 `@playwright/mcp` 与 `ws`、提取静态 noVNC（`apt-get download novnc` + `dpkg-deb -x`）。
- **Stage 2 (runtime)**：`apt` 安装 TigerVNC + Chromium + 字体（全线 `--no-install-recommends`），同层清理文档/locale/图标，仅从 builder 拷贝 `node`、`@playwright`、`ws`、`/opt/novnc`。

> **为什么 noVNC 用 `apt-get download` 而非 GitHub**：服务器在境内，GitHub 直连超时；npm 的 `@novnc/novnc` 只有 `lib/` 源码、缺 `vnc.html`；Debian 的 `novnc` 包含完整静态 web 文件且 `apt-get download` 只下载不安装，不引入 Python3。

### 4.2 entrypoint.sh（进程管理 + 环境兜底）

这是**最关键**的文件，解决两类问题：

**（1）环境变量兜底**（详见第 5 节踩坑）：

```bash
export NODE_PATH=/usr/local/lib/node_modules
export DISPLAY="${DISPLAY:-:99}"
export SCREEN_WIDTH="${SCREEN_WIDTH:-1920}"
export SCREEN_HEIGHT="${SCREEN_HEIGHT:-1080}"
export VNC_PORT="${VNC_PORT:-5900}"
# ...
```

**（2）崩溃自动拉起 + 常驻保活**：

```bash
# envd 最先启动（AgentKit 健康检查依赖它）
/usr/local/bin/envd -port 49983 -isnotfc &
ENVD_PID=$!

# 各服务用 while true 拉起（含 Xvnc、Chromium、各 Node 脚本）
run_chromium() {
    while true; do
        chromium ... || true
        sleep 1
    done
}

# 常驻等待：envd 退出才触发容器退出
wait "$ENVD_PID"
```

### 4.3 Node.js 三个脚本

| 脚本 | 监听 | 职责 |
| :--- | :--- | :--- |
| `websockify.js` | `0.0.0.0:6080` | noVNC 静态文件服务 + WebSocket→VNC 转发（含背压限流、心跳保活） |
| `cdp-auth.js` | `0.0.0.0:9222` | URL Key 鉴权，转发到 Chromium CDP(9223)，重写 WS 地址 |
| `mcp-auth.js` | `0.0.0.0:8931` | URL Key 鉴权，转发到 Playwright MCP(8932) |

---

## 5. 踩坑与解决方案（重点）

以下是实践中遇到的核心问题，每个都是真实故障排查得出的结论，**复现时务必注意**。

### 5.1 AgentKit MicroVM 不继承 Dockerfile ENV

**现象**：镜像在本地 Docker 跑完全正常，部署到 AgentKit 后所有服务起不来、端口全 504。在沙箱内执行 `echo $DISPLAY`、`$SCREEN_WIDTH`、`$NODE_PATH` 全部为空。

**根因**：AgentKit MicroVM 启动镜像时**不自动注入 Dockerfile 的 `ENV` 变量**，而 `Xvnc -geometry ${SCREEN_WIDTH}x${SCREEN_HEIGHT}` 因变量为空变成非法参数，启动即崩。

**解决**：在 `entrypoint.sh` 顶部为所有依赖变量加默认值兜底：

```bash
export DISPLAY="${DISPLAY:-:99}"
export SCREEN_WIDTH="${SCREEN_WIDTH:-1920}"
export SCREEN_HEIGHT="${SCREEN_HEIGHT:-1080}"
export SCREEN_DEPTH="${SCREEN_DEPTH:-24}"
export VNC_PORT="${VNC_PORT:-5900}"
export NOVNC_PORT="${NOVNC_PORT:-6080}"
export CDP_PORT="${CDP_PORT:-9222}"
export MCP_PORT="${MCP_PORT:-8931}"
export NODE_PATH=/usr/local/lib/node_modules
```

> **教训**：凡是脚本里用到的环境变量，都要假设它可能为空，用 `${VAR:-默认值}` 兜底。不要依赖 Dockerfile 的 `ENV` 在目标环境一定生效。

### 5.2 Xvnc 残留锁文件导致启动失败

**现象**：Xvnc 报 `Fatal server error: Server is already active for display 99 ... remove /tmp/.X99-lock`，但实际没有 Xvnc 在运行。

**根因**：Xvnc 异常退出后留下 `/tmp/.X99-lock` 和 X11 socket，下次启动被残留锁挡住。

**解决**：每次启动 Xvnc 前清理残留锁，并加重启循环：

```bash
run_xvnc() {
    while true; do
        rm -f "/tmp/.X${DISPLAY#:}-lock" "/tmp/.X11-unix/X${DISPLAY#:}" 2>/dev/null
        Xvnc "${DISPLAY}" ... || true
        sleep 1
    done
}
```

> **教训**：X Server 类进程必须处理残留锁，否则重启后无法自愈。

### 5.3 `require('ws')` 依赖 NODE_PATH 导致启动失败

**现象**：Node 脚本报 `Cannot find module 'ws'`，在 AgentKit 上启动即退出。

**根因**：`ws` 装在 `/usr/local/lib/node_modules`，`require('ws')` 需要 `NODE_PATH` 环境变量才能解析，而 MicroVM 环境该变量丢失（同 5.1）。

**解决**：`require` 使用绝对路径，不依赖 `NODE_PATH`：

```js
// 不要用 require('ws')
const { WebSocketServer } = require('/usr/local/lib/node_modules/ws');
```

> **教训**：全局 npm 模块的引用要写绝对路径，或确保 `NODE_PATH` 被正确注入。

### 5.4 supervisord 的 `%(ENV_ACCESS_KEY)s` 导致全盘崩溃

**现象**：使用 supervisord 时，若 `ACCESS_KEY` 环境变量未注入，supervisord 解析配置报错直接退出，**所有服务全挂**。

**根因**：`environment=ACCESS_KEY="%(ENV_ACCESS_KEY)s"` 这种 supervisord 变量替换语法，变量未定义时会配置解析失败。

**解决**：最终方案**移除 supervisord**，改用 entrypoint 自管理；Node 脚本直接读 `process.env.ACCESS_KEY`（entrypoint 已 export，子进程自动继承）。

> **教训**：进程管理器的配置若依赖外部环境变量，必须保证变量存在，否则整个编排层崩塌。

### 5.5 去掉 Nginx 后 noVNC 无法显示

**现象**：移除 Nginx 后，访问 noVNC 地址一直"加载中"或 404。

**根因**：原来 Nginx 负责两件事——**静态文件服务**和**反向代理**。去掉 Nginx 后，`websockify.js` 只做了 WebSocket 转发，没人提供 `vnc.html` 等静态页面。

**解决**：`websockify.js` 改为一体两用——既提供 noVNC 静态文件（`/usr/share/novnc`），又处理 WebSocket 升级转发到 VNC。

> **教训**：去掉反向代理时，要确认它承担的静态文件服务职责有人接管。

### 5.6 noVNC 需要点击"连接"按钮

**现象**：打开 noVNC 链接后显示"点击连接"，需手动点击才显示画面。

**解决**：noVNC 从 URL 参数 `?autoconnect=true` 读取自动连接配置。在 `websockify.js` 里，访问根路径或 `vnc.html` 时自动补 `autoconnect=true` 并重定向：

```js
if (isVncPage && !query.includes('autoconnect=true')) {
  const target = (url === '/' ? '/vnc.html' : url) + '?' + (query ? query + '&' : '') + 'autoconnect=true';
  res.writeHead(302, { 'Location': target });
  return res.end();
}
```

> **效果**：用户打开链接直接看到桌面，无需任何点击。

### 5.7 Chromium CDP 的地址限制

**现象**：`--remote-debugging-address=0.0.0.0` 不生效，CDP 只监听 `127.0.0.1`。

**根因**：Chromium 136+ 出于安全考虑，CDP 强制只绑定回环地址。

**解决**：让 `cdp-auth.js` 在 `0.0.0.0:9222` 监听并转发到 `127.0.0.1:9223`，同时重写 `webSocketDebuggerUrl`。

---

## 6. 部署与验证

### 6.1 构建镜像

```bash
docker build -t browser-sandbox:slim .
```

### 6.2 本地验证

```bash
docker run -d --name browser-sandbox --shm-size=2gb \
  -p 6080:6080 -p 9222:9222 -p 8931:8931 -p 49983:49983 \
  -e ACCESS_KEY=<你的密钥> \
  browser-sandbox:slim
```

验证命令：

```bash
# noVNC（应 302 跳转到 ?autoconnect=true）
curl -s -o /dev/null -w "%{http_code} -> %{redirect_url}" http://127.0.0.1:6080/

# CDP 无 Key（应 403）
curl -s -o /dev/null -w "%{http_code}" http://127.0.0.1:9222/json/version

# CDP 正确 Key（应 200，返回 Chrome 版本）
curl -s http://127.0.0.1:9222/<KEY>/json/version

# MCP 无 Key（应 403）
curl -s -o /dev/null -w "%{http_code}" http://127.0.0.1:8931/mcp
```

### 6.3 推送到镜像仓库

```bash
docker tag browser-sandbox:slim <registry>/<namespace>/browser-sandbox:slim
docker push <registry>/<namespace>/browser-sandbox:slim
```

### 6.4 AgentKit 部署

1. 在 AgentKit 控制台用镜像创建模板，声明监听端口 `6080, 9222, 8931, 49983`。
2. 配置环境变量 `ACCESS_KEY`（**注意**：因 MicroVM 不继承 Dockerfile ENV，务必在模板环境变量里显式配置）。
3. 创建沙箱实例后即可使用。

### 6.5 使用示例

**Playwright CDP 连接**：

```python
from playwright.sync_api import sync_playwright

with sync_playwright() as p:
    browser = p.chromium.connect_over_cdp(
        "https://9222-<sandbox_id>.<domain>/<ACCESS_KEY>"
    )
    page = browser.contexts[0].pages[0]
    page.goto("https://www.ksyun.com")
    page.screenshot(path="screenshot.png")
```

**MCP 客户端配置**：

```json
{
  "mcpServers": {
    "playwright": {
      "url": "https://8931-<sandbox_id>.<domain>/<ACCESS_KEY>/mcp"
    }
  }
}
```

---

## 7. 复现清单

按以下顺序操作即可完整复现：

1. **准备**：`debian:trixie-slim` 底座，确保可访问 npmmirror 与 Debian 阿里云镜像源。
2. **builder 阶段**：下载 Node.js tarball（`v20.19.2`）、`npm install -g @playwright/mcp@0.0.28 ws`、提取静态 noVNC。
3. **runtime 阶段**：`apt` 安装 `tini`、`tigervnc-standalone-server`、`tigervnc-tools`、`chromium`、字体，同层清理。
4. **拷贝**：`node`、`@playwright`、`ws`、`/opt/novnc`、三个 Node 脚本、`entrypoint.sh`、`envd`。
5. **入口**：`ENTRYPOINT ["/usr/bin/tini", "--", "/entrypoint.sh"]`。
6. **重点检查**：
   - [ ] `entrypoint.sh` 所有环境变量有默认值兜底（应对 5.1）
   - [ ] Xvnc 启动前清理残留锁 + 崩溃重启循环（应对 5.2）
   - [ ] `require('ws')` 用绝对路径（应对 5.3）
   - [ ] 不使用 supervisord 或确保其环境变量已注入（应对 5.4）
   - [ ] `websockify.js` 同时提供静态页 + WebSocket（应对 5.5）
   - [ ] noVNC 自动补 `autoconnect=true`（应对 5.6）
   - [ ] CDP 鉴权代理监听 `0.0.0.0` 并重写 WS 地址（应对 5.7）
   - [ ] `envd` 最先启动且常驻（AgentKit 健康检查依赖）

---

## 8. 总结

| 维度 | 成果 |
| :--- | :--- |
| **体积** | 解包后 2.6 GB → **945.8 MB**（-64%），满足 <1GB 要求 |
| **功能** | browser-use（CDP/MCP）、noVNC 人工接管、URL Key 鉴权全部保留 |
| **稳定性** | envd 常驻 + 各服务崩溃自动拉起 + Xvnc 锁清理自愈 |
| **体验** | noVNC 打开即自动连接，无需手动点击 |

**核心经验**：镜像精简不能只看体积，更要关注**目标运行环境的差异**。本次最大的坑（MicroVM 不继承 ENV）正是"本地 Docker 正常、部署环境失败"的典型。凡是假设环境变量存在、假设进程管理器兜底、假设文件权限到位的地方，在 MicroVM/Serverless 环境都要重新验证并加兜底。
