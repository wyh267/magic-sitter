# Magic

一款纯原生 **Swift + SwiftUI** 打造的 macOS 代理应用管理与启动器（主控台窗口 + 顶部菜单栏常驻），用于在统一面板中管理并启动 `Antigravity`、`Codex (ChatGPT.app)`、`Codex CLI` 等需要代理的 GUI / CLI 应用。

---

## 核心特性

- **纯原生、极轻量、零外部依赖**
  - 基于 SwiftUI + AppKit + `Network.framework` + `Security Keychain`，打包体积约 **4 MB**；
  - 无需内置 `mihomo` / `sing-box` 二进制、无需 root / TUN 提权、无需付费 Apple 开发者账号（本地 ad-hoc 签名即可运行）。
- **双源代理接入与按应用节点隔离**
  - **自有海外服务器（独立端口隔离）**：支持手动配置 **SSH 动态隧道（`ssh -D`）** 与 **HTTP / SOCKS5 代理**。每个节点由纯 Swift **本地混合代理桥（`LocalMixedProxyBridge`）** 分配独立本地端口（如 `127.0.0.1:18001`、`18002`），同时兼容 HTTP `CONNECT` 与 SOCKS5，实现不同应用走不同地区出口 IP，互不干扰。
  - **Clash Verge Rev 无侵入联动（共用出口）**：自动发现 Service Mode Unix Domain Socket（`/var/run/clash-verge-service/users/<uid>/verge-mihomo.sock`）与 `clash-verge.yaml`，支持在界面与菜单栏内直接切换代理组/节点与延迟测速，不改写 Clash 原配置。
- **双形态智能启动引擎**
  - **Electron / Chromium GUI 应用**：自动探测 `Electron Framework`、`CEF`、`Codex Framework`（如 `Antigravity.app`、`ChatGPT.app`），同时注入环境变量与 `--proxy-server` / `--proxy-bypass-list` 参数；切换节点时自动检测已运行实例冲突并提示一键重启生效。
  - **CLI 命令行工具**：以 `Codex CLI` 为代表，支持快捷选择项目目录并唤起 **iTerm2** 或 **Terminal.app**，仅在当前终端会话注入代理环境变量，**绝不修改 `~/.zshrc`**。
- **默认内网保护与安全存储**
  - 自动注入 `NO_PROXY` 白名单（`127.0.0.1`、`localhost`、`192.168.0.0/16`、`10.0.0.0/8`、`172.16.0.0/12`、`*.local`），不影响内网服务；
  - 所有代理密码、SSH 登录密码与手动 Clash Secret 严格存入 **macOS Keychain**，本地 `config.json` 零明文密钥；
  - 内置本地混合代理桥负责向上游鉴权并强制 SOCKS5 `ATYP=0x03` 远端域名解析，避免密码出现在进程命令行（`ps aux`）及本地 DNS 污染。
- **连通性自检与实时诊断**
  - 并发探测各在线通道延迟、公网出口 IP / 地区归属及 OpenAI / Google AI 接口可达性（不消耗 API Token），配套实时运行日志。

---

## 环境要求

- macOS 14.0+（Apple Silicon / Intel）
- Swift 6.0+ / Xcode 16+（支持 `swift build` 与 `swift test`）
- 可选联动环境：`Clash Verge Rev`、`iTerm2`

---

## 快速开始

### 1. 运行单元与端到端集成测试

```bash
swift test
```

### 2. 构建并打包原生 `Magic.app`

```bash
./scripts/build-app.sh
open build/Magic.app
```

打包脚本会自动完成 Release 编译、生成原生 `AppIcon.icns` 图标、写入 `Info.plist` 并执行本地 ad-hoc 签名。你也可以将 `build/Magic.app` 拖入 `/Applications` 使用，或直接执行 `open Package.swift` 在 Xcode 中打开调试。

---

## 工程目录结构

```text
.
├── Package.swift                                   # SwiftPM 工程定义（MagicCore + Magic + MagicCoreTests）
├── scripts/
│   └── build-app.sh                                # Release 编译、图标生成与 Magic.app 打包签名脚本
├── Sources/
│   ├── MagicCore/                                  # 独立核心引擎库（可无 UI 单元测试）
│   │   ├── Models/                                 # ManagedApp / ProxyProfile / AppSettings / LogEntry
│   │   └── Services/
│   │       ├── Storage/                            # ConfigStore (JSON) & KeychainStore
│   │       ├── Proxy/                              # LocalMixedProxyBridge / SSHTunnelManager / ClashVergeClient / ProxyRuntimeManager
│   │       ├── Launcher/                           # AppLauncher & TerminalBridge (iTerm2 / Terminal)
│   │       └── Diagnostics/                        # HealthChecker (出口 IP 与 AI 端点自检)
│   └── Magic/                                      # SwiftUI 原生界面层
│       ├── MagicApp.swift                          # WindowGroup + MenuBarExtra + 退出子进程清理
│       ├── AppState.swift                          # @MainActor @Observable 全局状态协调
│       └── Views/                                  # Apps / Proxies / Diagnostics / Settings / MenuBar
└── Tests/
    └── MagicCoreTests/                             # 本地回环 TCP 混合代理桥、AF_UNIX Socket、启动注入与存储测试
```

---

## 使用与权限说明

- **配置文件位置**：`~/Library/Application Support/Magic/config.json`（仅保存非敏感配置；密码均存入系统 Keychain，Service 为 `com.magic.proxy-launcher`）。
- **自动化权限**：首次通过 Magic 唤起 `iTerm2` 或 `Terminal.app` 启动 CLI 工具时，macOS 会弹出一次「允许 Magic 控制终端」授权提示，允许即可。
- **常驻与干净退出**：关闭主窗口后 Magic 会保持在顶部菜单栏常驻；点击菜单栏「退出」或 `⌘Q` 会自动终止所有托管的 `ssh` 隧道与本地混合桥进程，不留孤儿进程。
