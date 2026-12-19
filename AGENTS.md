# AGENTS.md

本文档为在本仓库（`magic-sitter` / **Magic**）中协作开发的 AI Coding Agent 提供架构约束、已知踩坑清单与验证规范。修改任何代码前请先通读本文件。

---

## 1. 项目概览与技术栈

- **定位**：macOS 原生代理应用管理与启动器（主控台 `NavigationSplitView` + 顶部菜单栏 `MenuBarExtra`）。
- **语言与平台**：Swift（`swift-tools-version: 6.0`，目标启用 `.swiftLanguageMode(.v5)`）、SwiftUI、AppKit、`Network.framework`、`Security`、POSIX `Darwin`，最低支持 **macOS 14.0**。
- **模块分层**（见 `Package.swift`）：
  - `MagicCore`（库目标）：所有数据模型、存储、代理桥、SSH 隧道、Clash 客户端、启动引擎与健康自检，**严禁依赖 SwiftUI 视图层**，保持完全可测试。
  - `Magic`（可执行目标）：`MagicApp`、`AppState` 及全部 SwiftUI 视图。
  - `MagicCoreTests`（测试目标）：纯 `XCTest` 单元与端到端回环集成测试。
- **语言规范**：代码注释、设计文档与提交信息默认使用**中文**。

---

## 2. 不可破坏的架构约束（Invariants）

1. **零外部代理二进制 & 零特权依赖**：不要引入 `mihomo` / `sing-box` Sidecar 二进制，不要引入 `Network Extension` / TUN / root 提权逻辑，不要添加无必要的第三方 SwiftPM 依赖。
2. **零外部环境侵入**：
   - 严禁修改用户的 `~/.zshrc` 或任何 Shell 配置文件（CLI 代理仅在新建终端 Tab 的单次会话中 `export`）；
   - 严禁修改 Clash Verge 的配置文件（仅只读发现 + REST API 交互）；
   - 严禁修改 macOS 系统全局代理设置。
3. **敏感凭证零落盘、零日志**：
   - 所有上游代理密码、SSH 密码、Clash Secret 必须经由 `SecretStoring`（生产为 `KeychainStore`，测试为 `InMemorySecretStore`）存取；
   - `config.json` 严禁写入明文密码；日志（`LogEntry`）严禁输出凭证或完整订阅链接。
4. **子进程与临时文件生命周期**：
   - 所有 `ssh -N -D` 子进程必须由 `SSHTunnelManager` 托管，在 `MagicAppDelegate.applicationWillTerminate` 中同步调用 `stopAll()` 清理（`SIGTERM` 超时 `SIGKILL`），严禁残留孤儿 `ssh` 进程；
   - 使用密码登录 SSH 生成的 `0700` 临时 `SSH_ASKPASS` 脚本，必须在隧道就绪或终止时立即删除。
5. **仅监听回环地址**：`LocalMixedProxyBridge` 必须显式绑定 `127.0.0.1`（`NWEndpoint.Host.ipv4(.loopback)`），绝不可暴露到局域网或 `0.0.0.0`。

---

## 3. 已知实战踩坑清单（严禁回退）

修改相关模块时必须遵守以下结论，避免历史问题复发：

1. **SwiftUI `MenuBarExtra(isInserted:)` + `@Observable` 主线程死循环**：
   - macOS 上 `MenuBarExtraController` 刷新场景时会通过 `NSStatusItem` KVO 同步回写 `isInserted` Binding 的当前值（即使值未变化）。
   - **规则**：`MagicApp.swift` 及全部自定义 `Binding(get:set:)` 与 `AppState` 写入方法**必须做相等性守卫**（`guard newVal != oldVal else { return }`），否则会触发 `@Observable` 无限重绘与同步写盘卡死（菊花）。
2. **Swift `Data.removeFirst()` 非零 `startIndex` 崩溃陷阱**：
   - Foundation `Data.removeFirst(n)` 不会将 `startIndex` 重置为 `0`，后续按 `[0]` / `[1]` 索引访问会直接 `SIGTRAP` 崩溃。
   - **规则**：`LocalMixedProxyBridge.swift` 消费缓冲必须统一调用 `consumeClient(_:)` / `consumeUpstream(_:)`（通过 `Data(buffer.dropFirst(n))` 重置 `startIndex = 0`）。
3. **Clash Verge Rev Service Mode Unix Socket 发现顺序**：
   - Service Mode 下 `verge-mihomo` 实际监听 `/var/run/clash-verge-service/users/<uid>/verge-mihomo.sock`，覆盖 `clash-verge.yaml` 中的 `external-controller-unix` 路径。
   - **规则**：`ClashVergeClient.discover` 必须优先探测 Service Mode Socket，再回退 YAML 路径与 HTTP Controller；且 HTTP Controller 回退的 `URLSession` 必须显式设置 `connectionProxyDictionary = [:]`，防止本机系统代理造成请求回环。
4. **SwiftUI `Text` 端口号千分位逗号问题**：
   - 在 `Text("...:\(port)")` 中直接插 `Int` 会走 `LocalizedStringKey` 被格式化为 `7,897`。
   - **规则**：所有端口号插值必须写成 `String(port)`（如 `:\(String(port))`）。
5. **非标准命名的 Chromium 桌面应用识别**：
   - 部分应用（如 OpenAI Codex 桌面版 `/Applications/ChatGPT.app`，Bundle ID `com.openai.codex`）使用定制框架名 `Codex Framework.framework` 而非 `Electron Framework.framework`。
   - **规则**：维护 `ManagedApp.inspectAppBundle(at:)` 时需保留对标准 Electron、CEF、定制框架及 Renderer Helper 的识别逻辑。

---

## 4. 变更与验证要求

- **优先保持精简与局部修改**：不要做与任务无关的大规模重构，新增非 UI 能力优先下沉至 `MagicCore`。
- **必跑验证命令**：
  1. 单元与端到端测试（必须 0 warnings、全部通过）：
     ```bash
     swift test
     ```
  2. 涉及界面、生命周期、权限或打包配置改动时，必须重新构建并校验 `.app` 签名与 `Info.plist`：
     ```bash
     ./scripts/build-app.sh
     codesign --verify --deep --strict build/Magic.app
     plutil -lint build/Magic.app/Contents/Info.plist
     ```
  3. 涉及 `MagicApp` / `MenuBarExtra` / `AppState` 启动路径改动时，建议拉起 `build/Magic.app` 并用 `/usr/bin/sample <pid> 1` 确认主线程空闲、CPU 接近 `0%` 且可正常响应退出。
