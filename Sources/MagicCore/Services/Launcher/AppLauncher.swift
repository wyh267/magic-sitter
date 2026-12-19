import Foundation
import AppKit

/// 启动结果枚举（含 GUI 已运行且切换节点时的冲突确认态）
public enum AppLaunchOutcome: Equatable, Sendable {
    case launched(summary: String)
    case activatedExisting
    case needsRestartConfirmation(currentProxyName: String, targetProxyName: String)
}

/// 注入参数预览快照（用于界面折叠面板展示与单元测试）
public struct LaunchInjectionPreview: Equatable, Sendable {
    public let environment: [String: String]
    public let arguments: [String]
    public let shellCommand: String?

    public init(environment: [String: String], arguments: [String], shellCommand: String?) {
        self.environment = environment
        self.arguments = arguments
        self.shellCommand = shellCommand
    }
}

/// 启动引擎错误
public enum AppLauncherError: LocalizedError {
    case executableNotFound(String)
    case launchFailed(String)

    public var errorDescription: String? {
        switch self {
        case let .executableNotFound(path):
            return "未找到应用或可执行文件: \(path)"
        case let .launchFailed(msg):
            return "启动应用失败: \(msg)"
        }
    }
}

/// 双形态应用启动引擎（支持 Electron GUI 双通道注入、实例冲突检测与 CLI 外部终端唤起）
public final class AppLauncher: @unchecked Sendable {
    private let terminalBridge: TerminalBridge
    private let lock = NSLock()
    /// 记录通过本软件启动的 GUI 应用当时所绑定的代理通道 ID（用于检测节点变更冲突）
    private var launchedProxyByAppId: [UUID: UUID?] = [:]

    public init(terminalBridge: TerminalBridge = TerminalBridge()) {
        self.terminalBridge = terminalBridge
    }

    // MARK: 纯函数：代理环境变量与启动参数构造

    /// 生成代理环境变量字典（同时包含大写与小写键，兼容 Go/Node/Python/Rust/curl/Electron 子进程）
    public static func buildProxyEnvironment(
        proxy: ProxyProfile?,
        settings: AppSettings,
        extraEnv: [String: String] = [:]
    ) -> [String: String] {
        var env: [String: String] = [:]

        if let proxy {
            let httpURL = "http://127.0.0.1:\(proxy.localMixedPort)"
            let socksURL = "socks5h://127.0.0.1:\(proxy.localMixedPort)"
            let noProxy = settings.noProxyEnvValue

            env["HTTP_PROXY"] = httpURL
            env["HTTPS_PROXY"] = httpURL
            env["ALL_PROXY"] = socksURL
            env["NO_PROXY"] = noProxy
            env["http_proxy"] = httpURL
            env["https_proxy"] = httpURL
            env["all_proxy"] = socksURL
            env["no_proxy"] = noProxy
        }

        for (k, v) in extraEnv where !k.trimmingCharacters(in: .whitespaces).isEmpty {
            env[k] = v
        }
        return env
    }

    /// 生成 GUI 应用启动参数（Electron 应用自动追加 --proxy-server 与 --proxy-bypass-list）
    public static func buildGUIArguments(
        app: ManagedApp,
        proxy: ProxyProfile?,
        settings: AppSettings
    ) -> [String] {
        var args: [String] = []
        if app.isElectronApp, let proxy {
            args.append("--proxy-server=http://127.0.0.1:\(proxy.localMixedPort)")
            let bypass = settings.electronProxyBypassList
            if !bypass.isEmpty {
                args.append("--proxy-bypass-list=\(bypass)")
            }
        }
        args.append(contentsOf: app.extraArgs)
        return args
    }

    /// 生成完整注入参数预览（供 UI 展示与排错）
    public static func buildInjectionPreview(
        app: ManagedApp,
        proxy: ProxyProfile?,
        settings: AppSettings,
        workingDirectory: String? = nil
    ) -> LaunchInjectionPreview {
        let env = buildProxyEnvironment(proxy: proxy, settings: settings, extraEnv: app.extraEnv)
        switch app.kind {
        case .guiApp:
            let args = buildGUIArguments(app: app, proxy: proxy, settings: settings)
            return LaunchInjectionPreview(environment: env, arguments: args, shellCommand: nil)
        case .cliTool:
            let dir = workingDirectory ?? app.defaultDirectory ?? app.recentDirectories.first
            let cmd = TerminalBridge.buildShellCommand(
                executablePath: app.executablePath,
                workingDirectory: dir,
                environment: env,
                extraArgs: app.extraArgs
            )
            return LaunchInjectionPreview(environment: env, arguments: app.extraArgs, shellCommand: cmd)
        }
    }

    // MARK: GUI 运行状态查询与记录

    /// 查找正在运行的 macOS GUI 应用实例
    public func findRunningApplication(for app: ManagedApp) -> NSRunningApplication? {
        guard app.kind == .guiApp else { return nil }
        let targetURL = URL(fileURLWithPath: (app.executablePath as NSString).expandingTildeInPath).standardizedFileURL
        return NSWorkspace.shared.runningApplications.first { running in
            if let bid = app.bundleIdentifier, !bid.isEmpty, running.bundleIdentifier == bid {
                return true
            }
            if let runURL = running.bundleURL?.standardizedFileURL, runURL == targetURL {
                return true
            }
            return false
        }
    }

    public func isGUIRunning(_ app: ManagedApp) -> Bool {
        findRunningApplication(for: app) != nil
    }

    /// 查询该 GUI App 当前活跃进程启动时绑定的代理 ID（nil 表示未记录或非本软件启动）
    public func recordedActiveProxyId(for appId: UUID) -> UUID?? {
        lock.lock()
        defer { lock.unlock() }
        return launchedProxyByAppId[appId]
    }

    public func clearRecordedProxy(for appId: UUID) {
        lock.lock()
        launchedProxyByAppId.removeValue(forKey: appId)
        lock.unlock()
    }

    // MARK: 启动 / 重启 / 停止执行

    /// 启动受管应用（GUI 自动处理已运行实例冲突；CLI 自动唤起外部终端）
    public func launch(
        app: ManagedApp,
        proxy: ProxyProfile?,
        allProxies: [ProxyProfile],
        settings: AppSettings,
        workingDirectory: String? = nil,
        terminalOverride: TerminalApp? = nil,
        forceRestartIfRunning: Bool = false
    ) async throws -> AppLaunchOutcome {
        let expandedPath = (app.executablePath as NSString).expandingTildeInPath
        guard FileManager.default.fileExists(atPath: expandedPath) else {
            throw AppLauncherError.executableNotFound(expandedPath)
        }

        switch app.kind {
        case .guiApp:
            return try await launchGUI(
                app: app,
                expandedPath: expandedPath,
                proxy: proxy,
                allProxies: allProxies,
                settings: settings,
                forceRestart: forceRestartIfRunning
            )
        case .cliTool:
            let terminal = terminalOverride ?? app.preferredTerminal ?? settings.defaultTerminal
            let dir = workingDirectory ?? app.defaultDirectory ?? app.recentDirectories.first ?? NSHomeDirectory()
            let env = Self.buildProxyEnvironment(proxy: proxy, settings: settings, extraEnv: app.extraEnv)
            let cmd = TerminalBridge.buildShellCommand(
                executablePath: expandedPath,
                workingDirectory: dir,
                environment: env,
                extraArgs: app.extraArgs
            )
            let proxyLabel = proxy.map { "\($0.regionFlag) \($0.name) (:\($0.localMixedPort))" } ?? "直连"
            let tabTitle = "\(app.name) · \(proxyLabel)"
            try await terminalBridge.launchInTerminal(terminal: terminal, shellCommand: cmd, tabTitle: tabTitle)
            return .launched(summary: "已在 \(terminal.displayName) 启动 \(app.name)（目录: \((dir as NSString).abbreviatingWithTildeInPath)，通道: \(proxyLabel)）")
        }
    }

    /// 优雅停止正在运行的 GUI 应用
    public func terminateGUIApp(_ app: ManagedApp) async -> Bool {
        guard let running = findRunningApplication(for: app) else {
            clearRecordedProxy(for: app.id)
            return true
        }
        running.terminate()
        let deadline = Date().addingTimeInterval(5)
        while !running.isTerminated && Date() < deadline {
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        if !running.isTerminated {
            running.forceTerminate()
            try? await Task.sleep(nanoseconds: 300_000_000)
        }
        clearRecordedProxy(for: app.id)
        return running.isTerminated
    }

    /// 仅前置激活已运行的 GUI 应用窗口
    @MainActor
    public func activateExistingGUIApp(_ app: ManagedApp) -> Bool {
        guard let running = findRunningApplication(for: app) else { return false }
        return running.activate(options: [.activateAllWindows])
    }

    private func launchGUI(
        app: ManagedApp,
        expandedPath: String,
        proxy: ProxyProfile?,
        allProxies: [ProxyProfile],
        settings: AppSettings,
        forceRestart: Bool
    ) async throws -> AppLaunchOutcome {
        if let running = findRunningApplication(for: app) {
            if forceRestart {
                _ = await terminateGUIApp(app)
                // 留出短暂间隔等待 Electron Helper 释放单实例锁
                try? await Task.sleep(nanoseconds: 350_000_000)
            } else {
                let recorded = recordedActiveProxyId(for: app.id)
                let targetProxyId = proxy?.id
                // 若当前运行实例并非使用目标节点启动（或系外部手动启动无法确认代理），提示用户重启以生效
                if let knownProxyId = recorded {
                    if knownProxyId != targetProxyId {
                        let currentName = knownProxyId
                            .flatMap { id in allProxies.first(where: { $0.id == id }) }
                            .map { "\($0.regionFlag) \($0.name) (:\($0.localMixedPort))" } ?? "直连"
                        let targetName = proxy
                            .map { "\($0.regionFlag) \($0.name) (:\($0.localMixedPort))" } ?? "直连"
                        return .needsRestartConfirmation(currentProxyName: currentName, targetProxyName: targetName)
                    }
                } else if targetProxyId != nil {
                    let targetName = proxy
                        .map { "\($0.regionFlag) \($0.name) (:\($0.localMixedPort))" } ?? "直连"
                    return .needsRestartConfirmation(currentProxyName: "外部已启动实例（代理未知）", targetProxyName: targetName)
                }

                await MainActor.run {
                    _ = running.activate(options: [.activateAllWindows])
                }
                return .activatedExisting
            }
        }

        let appURL = URL(fileURLWithPath: expandedPath)
        let config = NSWorkspace.OpenConfiguration()
        config.activates = true
        config.arguments = Self.buildGUIArguments(app: app, proxy: proxy, settings: settings)
        config.environment = Self.buildProxyEnvironment(proxy: proxy, settings: settings, extraEnv: app.extraEnv)

        do {
            _ = try await NSWorkspace.shared.openApplication(at: appURL, configuration: config)
        } catch {
            throw AppLauncherError.launchFailed(error.localizedDescription)
        }

        lock.withLock {
            launchedProxyByAppId[app.id] = proxy?.id
        }

        let proxyLabel = proxy.map { "\($0.regionFlag) \($0.name) (:\($0.localMixedPort))" } ?? "直连"
        return .launched(summary: "已启动 \(app.name)（出口: \(proxyLabel)）")
    }
}
