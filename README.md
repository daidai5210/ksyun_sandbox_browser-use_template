# 浏览器沙箱镜像（AgentKit 版）

面向 AI Agent 的轻量远程浏览器沙箱：容器内运行 Chromium 浏览器，可通过 **noVNC** 实时查看并手动操作，通过 **Chrome CDP** 和 **Playwright MCP** 远程操控浏览器，支撑 browser-use 场景。内置 **envd** 平台服务，面向 **金山云 AgentKit** 沙箱平台（MicroVM）优化。

> **基于开源项目二次开发**
>
> 本项目基于 [hunter-xue/ksyun_sandbox_browser-use_template](https://github.com/hunter-xue/ksyun_sandbox_browser-use_template) 改造。
>
> 原始方案为「Debian + XFCE 桌面 + Nginx + supervisord」架构，本项目在其基础上完成了**大幅体积精简**与 **AgentKit MicroVM 环境适配**，精简手段与对比详见下文「体积」与「与原始方案的差异」章节。

---

## 功能特性

- 🌐 **noVNC 远程桌面**：浏览器直接访问，**打开即自动连接**（无需点击"连接"按钮），实时查看并手动操作
- 🎭 **Chrome CDP 接入**：Chromium 常驻运行，开放 CDP 调试端口，Playwright 等工具可远程操控
- 🤖 **Playwright MCP**：官方 `@playwright/mcp` 以 streamable HTTP 发布，AI Agent 可直接调用，与 CDP 共享浏览器登录态
- 🔐 **URL Key 鉴权**：CDP / MCP 均支持 URL 路径或 Query 参数携带 Key，无 Key 返回 `403`
- 🔄 **服务自愈**：所有服务崩溃自动拉起，`envd` 常驻保活
- 🔧 **envd 平台服务**：静态编译二进制，随容器启动，AgentKit 通过它管理沙箱生命周期
- 📦 **体积精简**：镜像压缩包约 **354 MB**，解包 rootfs 约 **938 MB**（`docker images` 磁盘占用约 1.39 GB，口径不同，详见「体积」章节）

## 架构

```
tini (PID 1)
  └── entrypoint.sh
        ├── envd (常驻, 49983)         ← AgentKit 管理服务
        ├── Xvnc (崩溃自动拉起)          ← 虚拟 X Server + VNC
        ├── vncconfig                   ← 剪贴板同步
        ├── Chromium (崩溃自动拉起)      ← CDP 监听 127.0.0.1:9223
        ├── websockify.js (6080)        ← noVNC 静态页 + WebSocket
        ├── cdp-auth.js (9222→9223)     ← CDP URL Key 鉴权代理
        ├── playwright-mcp (8932)       ← MCP 内部服务
        └── mcp-auth.js (8931→8932)     ← MCP URL Key 鉴权代理
```

## 目录结构

```
.
├── Dockerfile              # 多阶段构建（builder 提取 Node/MCP/noVNC，runtime 仅运行时）
├── docker-compose.yml      # 本地/服务器部署编排
├── envd                    # AgentKit 平台管理服务二进制（Linux x86-64 静态编译）
└── scripts/
│   ├── entrypoint.sh       # 进程管理：envd 常驻 + 各服务崩溃自动拉起
│   ├── websockify.js       # noVNC 静态页 + WebSocket 转发（含自动连接跳转）
│   ├── cdp-auth.js         # CDP URL Key 鉴权代理 + WebSocket 地址重写
│   └── mcp-auth.js         # MCP URL Key 鉴权代理
```

## 端口说明

| 端口 | 服务 | 鉴权 | 说明 |
| :--- | :--- | :--- | :--- |
| `6080` | noVNC Web 桌面 | 无 | 浏览器远程桌面，打开即自动连接 |
| `9222` | Chrome CDP | URL Key | browser-use / Playwright 接入 |
| `8931` | Playwright MCP | URL Key | AI Agent 接入 |
| `49983` | envd | 平台 token | AgentKit 常驻管理服务 |

> **安全提示**：`6080` / `9222` / `8931` / `49983` 均具备对浏览器或沙箱的控制能力。生产环境务必配置强随机 `ACCESS_KEY`，并仅对可信网络开放（或置于内网/VPN 之后）。

---

## 快速开始

### 前置要求

- Docker 23+（多阶段构建）
- docker compose 插件（或直接用 `docker run`）
- 构建上下文中 `envd` 二进制需为 **Linux x86-64 静态编译**版本

### 1. 构建镜像

```bash
docker build -t browser-sandbox:slim .
```

### 2. 本地运行

**方式一：docker compose（推荐）**

```bash
export ACCESS_KEY=<你的强随机密钥>
docker compose up -d
```

**方式二：docker run**

```bash
docker run -d \
  --name browser-sandbox \
  --shm-size=2gb \
  -p 6080:6080 -p 9222:9222 -p 8931:8931 -p 49983:49983 \
  -e ACCESS_KEY=<你的强随机密钥> \
  browser-sandbox:slim
```

### 3. 访问入口

| 服务 | 地址 |
| :--- | :--- |
| noVNC 桌面 | `http://localhost:6080/`（自动重定向到 `?autoconnect=true`） |
| Chrome CDP | `http://localhost:9222/<ACCESS_KEY>/json/version` |
| Playwright MCP | `http://localhost:8931/<ACCESS_KEY>/mcp` |

### 4. 使用示例

**Playwright CDP 操控浏览器**：

```python
from playwright.sync_api import sync_playwright

ACCESS_KEY = "<你的密钥>"

with sync_playwright() as p:
    # 方式 A：路径带 Key（推荐）
    browser = p.chromium.connect_over_cdp(
        f"http://localhost:9222/{ACCESS_KEY}"
    )
    # 复用容器内已有浏览器上下文和标签页
    context = browser.contexts[0]
    page = context.pages[0] if context.pages else context.new_page()

    page.goto("https://www.ksyun.com")
    print(page.title())
    page.screenshot(path="screenshot.png")

    # 不要调用 browser.close()，否则会关闭容器内的 Chromium
```

**MCP 客户端接入**：

```json
{
  "mcpServers": {
    "playwright": {
      "url": "http://localhost:8931/<ACCESS_KEY>/mcp"
    }
  }
}
```

Claude Code 一行添加：

```bash
claude mcp add --transport http playwright http://localhost:8931/<ACCESS_KEY>/mcp
```

**CDP 鉴权的两种 URL 形式**：

```
方式 A（路径带 Key，推荐）: http://localhost:9222/<KEY>/json/version
方式 B（Query 带 Key）:      http://localhost:9222/json/version?key=<KEY>
```

Key 错误或缺失时返回 `403 Forbidden`。

---

## AgentKit 部署

本项目针对 **金山云 AgentKit** 沙箱平台（MicroVM）做了适配。平台地址：`https://mgr.cn-beijing-6.kbox.ksyun.com`。

### 部署步骤

1. **推送镜像**到镜像仓库（如 `hub-cn-beijing-6.kce.ksyun.com/<namespace>/browser-sandbox:slim`）。
2. 在 AgentKit 控制台**创建模板**，选择该镜像。
3. **声明监听端口**：`6080`、`9222`、`8931`、`49983`。
4. **配置环境变量**：设置 `ACCESS_KEY`（强随机密钥）。
5. 创建沙箱实例后，按平台返回的域名拼接访问地址。

### 访问地址格式

沙箱创建后，平台返回 `sandboxID` 与 `envdAccessToken`，按以下格式拼接：

```
noVNC : https://6080-<sandboxID>.<domain>/vnc.html?access_token=<token>&autoconnect=true
CDP   : https://9222-<sandboxID>.<domain>/<ACCESS_KEY>/json/version?access_token=<token>
MCP   : https://8931-<sandboxID>.<domain>/<ACCESS_KEY>/mcp?access_token=<token>
```

### ⚠️ AgentKit 注意事项

**这些是适配 AgentKit MicroVM 的关键点，部署/排查时务必注意：**

1. **envd 必须常驻**：AgentKit 通过镜像内的 `envd`（端口 `49983`）管理沙箱生命周期。如果 envd 未启动或退出，平台判定"无常驻服务"，会回收实例，所有端口返回 `504`。本项目 `entrypoint.sh` 已保证 envd **最先启动且常驻**。

2. **MicroVM 不继承 Dockerfile 的 `ENV` 变量**：这是最常见的坑。本地 Docker 运行正常，部署到 AgentKit 后服务起不来、端口 `504`，多半是这个原因。`entrypoint.sh` 已为所有依赖变量（`DISPLAY`、`SCREEN_WIDTH`、`NODE_PATH` 等）加默认值兜底。**若新增环境变量，务必在脚本里用 `${VAR:-默认值}` 兜底**。

3. **`require` 全局 npm 模块用绝对路径**：`NODE_PATH` 可能不被继承，`require('ws')` 会报 `Cannot find module`。本项目已改为 `require('/usr/local/lib/node_modules/ws')`。

4. **Xvnc 残留锁**：X Server 异常退出会留下 `/tmp/.X99-lock`，导致重启后无法启动。`entrypoint.sh` 已在每次启动前清理残留锁，并加重启循环。

5. **Chromium CDP 只监听回环**：Chromium 136+ 出于安全考虑，CDP 强制绑定 `127.0.0.1`，不支持 `--remote-debugging-address=0.0.0.0`。本项目用 `cdp-auth.js` 在 `0.0.0.0:9222` 监听并转发到 `127.0.0.1:9223`。

6. **生产环境必须改默认密钥**：`ACCESS_KEY` 默认值 `mysecretkey` 仅用于测试。CDP/MCP 端口具备完整浏览器控制能力，务必改为强随机密钥，且仅对可信网络开放。

---

## 验证清单

部署后可按以下顺序快速验证：

```bash
KEY=<你的密钥>

# noVNC（应 302 跳转到 ?autoconnect=true，浏览器打开直接显示桌面）
curl -s -o /dev/null -w "%{http_code} -> %{redirect_url}" http://localhost:6080/

# CDP 无 Key（应 403）
curl -s -o /dev/null -w "%{http_code}" http://localhost:9222/json/version

# CDP 正确 Key（应 200，返回 Chrome 版本）
curl -s http://localhost:9222/$KEY/json/version

# MCP 无 Key（应 403）
curl -s -o /dev/null -w "%{http_code}" http://localhost:8931/mcp

# MCP 正确 Key（应 400，MCP 协议需带请求头，400 属正常）
curl -s -o /dev/null -w "%{http_code}" http://localhost:8931/$KEY/mcp
```

---

## 体积

镜像体积受统计口径影响差异很大，下表四种口径**不可混用**，对比时请确认口径一致：

| 口径 | 含义 | 原始方案 | 本项目 |
| :--- | :--- | :--- | :--- |
| `docker images` 磁盘占用（DISK USAGE） | 镜像层落盘的块占用，按 4K 块对齐统计，小文件多时明显放大 | ~2.6 GB | **1.39 GB** |
| 镜像压缩包（`docker save` + gzip） | 用于传输/归档的镜像包，含各层与元数据 | — | **~354 MB** |
| `docker export` 解包 rootfs（未压缩 tar） | 容器根文件系统展开后的原始文件字节 | ~2.6 GB | **~938 MB** |
| 根文件系统压缩包（`docker export` + gzip） | 根文件系统 tar 再压缩后的体积 | — | **~381 MB** |

> 说明：`docker images` 的 1.39 GB 是磁盘块占用，`docker export` 的 938 MB 是解包后的文件字节数，两者口径不同，不能互相换算。对外发布体积建议引用「镜像压缩包 ~354 MB」或「解包 rootfs ~938 MB」。

精简手段包括：去 XFCE 桌面、Node.js 改官方二进制、去编译工具链、字体精简为「文泉驿微米黑 + Noto CJK」、`--no-install-recommends`、去 Nginx/supervisord/Python3、静态 noVNC、多阶段构建、Chromium/locale 清理。

## 与原始方案的差异

| 维度 | 原始方案 | 本项目 |
| :--- | :--- | :--- |
| 桌面环境 | XFCE4 桌面 | 无桌面，Chromium 直接运行 |
| 反向代理 | Nginx | Node.js 脚本（cdp-auth / mcp-auth / websockify） |
| 进程管理 | supervisord | entrypoint.sh 自管理（崩溃自动拉起） |
| 虚拟显示 | Xvfb + x11vnc | TigerVNC (Xvnc) 单进程 |
| noVNC | Python websockify | Node.js websockify（静态页 + WS 一体） |
| 自动连接 | 需手动点击 | 打开即自动连接 |
| CDP WebSocket 地址 | `ws://` 固定 | 按 HTTPS 自动 `wss://`，可用 `CDP_WS_PROTO` 强制覆盖 |
| MCP 版本与上下文 | 固定版本、不共享 | 与上游对齐 `@playwright/mcp@0.0.86` + `--shared-browser-context` 共享登录态 |
| 目标环境 | 通用 Docker | 重点适配 AgentKit MicroVM |

## 常用运维

```bash
docker logs -f browser-sandbox          # 查看日志
docker exec browser-sandbox ps aux      # 查看进程
docker restart browser-sandbox          # 重启
docker exec browser-sandbox pkill -f chromium   # 重启单个服务（supervisord/自愈会拉起）
```

## 参考

- 原始项目：[hunter-xue/ksyun_sandbox_browser-use_template](https://github.com/hunter-xue/ksyun_sandbox_browser-use_template)
- [Playwright](https://playwright.dev/) / [Playwright MCP](https://github.com/microsoft/playwright-mcp)
- [noVNC](https://github.com/novnc/noVNC)
