import Foundation
import SwiftUI
import AppKit
import ServiceManagement
import MagicCore

/// 侧边栏导航页签
enum SidebarTab: String, CaseIterable, Identifiable {
    case apps = "应用启动台"
    case proxies = "代理与节点"
    case diagnostics = "诊断与日志"
    case settings = "偏好设置"

    var id: String { rawValue }

    var iconName: String {
        switch self {
        case .apps: return "square.grid.2x2"
        case .proxies: return "globe"
        case .diagnostics: return "waveform.path.ecg"
        case .settings: return "gearshape"
        }
    }
}

/// GUI 已运行且切换代理节点时的确认弹窗数据
struct RestartConflictPrompt: Identifiable {
    let id = UUID()
    let app: ManagedApp
    let currentProxyName: String
    let targetProxyName: String
}

/// 全局应用状态协调器（SwiftUI @Observable）
@MainActor
@Observable
final class AppState {
    // 持久化数据
    var apps: [ManagedApp] = []
    var proxies: [ProxyProfile] = []
    var settings: AppSettings = AppSettings()

    // 导航与界面交互状态
    var selectedTab: SidebarTab = .apps
    var showAddServerSheet: Bool = false
    var editingServer: ProxyProfile?
    var showAddAppSheet: Bool = false
    var editingApp: ManagedApp?
    var pendingConflict: RestartConflictPrompt?
    var toastMessage: String?

    // 代理与进程运行时状态
    var snapshots: [UUID: ProxyRuntimeSnapshot] = [:]
    var runningGUIAppIds: Set<UUID> = []
    var activeProxyIdByGUIApp: [UUID: UUID?] = [:]
    var cliLaunchCountByApp: [UUID: Int] = [:]

    // Clash Verge 联动状态
    var clashDiscovery: ClashVergeDiscovery?
    var clashOnline: Bool = false
    var clashVersion: String?
    var clashGroups: [ClashSelectorGroup] = []
    var selectedClashGroupName: String = ""
    var isRefreshingClash: Bool = false
    var isTestingClashLatency: Bool = false

    // 诊断与日志
    var diagnosticReports: [UUID: ChannelDiagnosticReport] = [:]
    var isRunningDiagnostics: Bool = false
    var logs: [LogEntry] = []

    // 底层服务依赖
    let configStore: ConfigStore
    let secretStore: SecretStoring
    let runtimeManager: ProxyRuntimeManager
    let clashClient: ClashVergeClient
    let appLauncher: AppLauncher
    let healthChecker: HealthChecker

    private var workspaceObservers: [NSObjectProtocol] = []
    private var toastTask: Task<Void, Never>?

    init(
        configStore: ConfigStore = ConfigStore(),
        secretStore: SecretStoring = KeychainStore.shared
    ) {
        self.configStore = configStore
        self.secretStore = secretStore
        self.clashClient = ClashVergeClient()
        self.runtimeManager = ProxyRuntimeManager(
            sshManager: SSHTunnelManager(),
            secretStore: secretStore,
            clashClient: clashClient
        )
        self.appLauncher = AppLauncher()
        self.healthChecker = HealthChecker()

        loadInitialState()
        bindRuntimeCallbacks()
        observeWorkspaceApplications()
        refreshRunningGUIApps()

        Task {
            await refreshClashVerge(silent: true)
        }
    }

    // MARK: 初始化与持久化

    private func loadInitialState() {
        let config = configStore.loadOrCreateDefault()
        self.apps = config.apps
        self.proxies = config.proxies
        self.settings = config.settings
        for p in proxies {
            snapshots[p.id] = ProxyRuntimeSnapshot()
        }
        appendLog(.info, category: "系统", message: "已加载配置（受管应用 \(apps.count) 个，代理通道 \(proxies.count) 个）")
    }

    func saveConfiguration() {
        let config = MagicConfiguration(apps: apps, proxies: proxies, settings: settings)
        do {
            try configStore.save(config)
        } catch {
            appendLog(.error, category: "存储", message: "保存配置失败: \(error.localizedDescription)")
        }
    }

    private func bindRuntimeCallbacks() {
        runtimeManager.onStateChange = { [weak self] profileId, newState in
            Task { @MainActor [weak self] in
                guard let self else { return }
                var snap = self.snapshots[profileId] ?? ProxyRuntimeSnapshot()
                snap.state = newState
                self.snapshots[profileId] = snap
            }
        }
        runtimeManager.onStatsChange = { [weak self] profileId, stats in
            Task { @MainActor [weak self] in
                guard let self else { return }
                var snap = self.snapshots[profileId] ?? ProxyRuntimeSnapshot()
                snap.activeConnections = stats.activeConnections
                snap.bytesSent = stats.bytesSent
                snap.bytesReceived = stats.bytesReceived
                if snap.state.isRunning {
                    snap.state = .running(activeConnections: stats.activeConnections)
                }
                self.snapshots[profileId] = snap
            }
        }
        runtimeManager.onLog = { [weak self] level, category, message in
            Task { @MainActor [weak self] in
                self?.appendLog(level, category: category, message: message)
            }
        }
    }

    private func observeWorkspaceApplications() {
        let nc = NSWorkspace.shared.notificationCenter
        let launchObs = nc.addObserver(forName: NSWorkspace.didLaunchApplicationNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.refreshRunningGUIApps()
            }
        }
        let termObs = nc.addObserver(forName: NSWorkspace.didTerminateApplicationNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.refreshRunningGUIApps()
            }
        }
        workspaceObservers = [launchObs, termObs]
    }

    func refreshRunningGUIApps() {
        var runningIds: Set<UUID> = []
        for app in apps where app.kind == .guiApp {
            if appLauncher.isGUIRunning(app) {
                runningIds.insert(app.id)
            } else {
                appLauncher.clearRecordedProxy(for: app.id)
                activeProxyIdByGUIApp.removeValue(forKey: app.id)
            }
        }
        runningGUIAppIds = runningIds
    }

    // MARK: 便捷计算属性

    var isolatedServers: [ProxyProfile] {
        proxies.filter { $0.kind.isIsolatedServer }
    }

    var clashProfile: ProxyProfile? {
        proxies.first { $0.kind == .clashVerge }
    }

    var onlineIsolatedCount: Int {
        isolatedServers.filter { snapshots[$0.id]?.state.isRunning == true }.count
    }

    var activeIsolatedPortsSummary: String {
        let ports = isolatedServers
            .filter { snapshots[$0.id]?.state.isRunning == true }
            .map { ":\($0.localMixedPort)" }
        return ports.isEmpty ? "未启动" : ports.joined(separator: ", ")
    }

    var currentClashGroup: ClashSelectorGroup? {
        clashGroups.first { $0.name == selectedClashGroupName } ?? clashGroups.first
    }

    var currentClashNodeDisplay: String {
        guard clashOnline else { return "未连接" }
        return currentClashGroup?.currentNode ?? "已连接"
    }

    var currentClashNodeLatency: Int? {
        guard let group = currentClashGroup else { return nil }
        return group.nodes.first(where: { $0.name == group.currentNode })?.delayMs
    }

    func proxy(for id: UUID?) -> ProxyProfile? {
        guard let id else { return nil }
        return proxies.first { $0.id == id }
    }

    func boundApps(for proxyId: UUID) -> [ManagedApp] {
        apps.filter { $0.boundProxyId == proxyId }
    }

    /// 检查某个 GUI App 当前是否处于“已运行但绑定代理已变更，需要重启”状态
    func guiNeedsRestart(_ app: ManagedApp) -> Bool {
        guard app.kind == .guiApp, runningGUIAppIds.contains(app.id) else { return false }
        guard let recorded = activeProxyIdByGUIApp[app.id] else {
            return app.boundProxyId != nil
        }
        return recorded != app.boundProxyId
    }

    // MARK: 应用管理与启动操作

    func updateAppBinding(appId: UUID, proxyId: UUID?) {
        guard let idx = apps.firstIndex(where: { $0.id == appId }) else { return }
        guard apps[idx].boundProxyId != proxyId else { return }
        apps[idx].boundProxyId = proxyId
        saveConfiguration()
        let proxyName = proxy(for: proxyId)?.name ?? "直连"
        appendLog(.info, category: "应用", message: "[\(apps[idx].name)] 绑定代理通道 -> \(proxyName)")
    }

    func updateCLIDirectory(appId: UUID, directory: String) {
        guard let idx = apps.firstIndex(where: { $0.id == appId }) else { return }
        let clean = directory.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty, apps[idx].defaultDirectory != clean else { return }
        apps[idx].defaultDirectory = clean
        apps[idx].recentDirectories.removeAll { $0 == clean }
        apps[idx].recentDirectories.insert(clean, at: 0)
        if apps[idx].recentDirectories.count > 10 {
            apps[idx].recentDirectories = Array(apps[idx].recentDirectories.prefix(10))
        }
        saveConfiguration()
    }

    func updateCLITerminal(appId: UUID, terminal: TerminalApp) {
        guard let idx = apps.firstIndex(where: { $0.id == appId }) else { return }
        guard apps[idx].preferredTerminal != terminal else { return }
        apps[idx].preferredTerminal = terminal
        saveConfiguration()
    }

    func upsertApp(_ app: ManagedApp) {
        if let idx = apps.firstIndex(where: { $0.id == app.id }) {
            apps[idx] = app
            appendLog(.info, category: "应用", message: "已更新受管应用 [\(app.name)]")
        } else {
            apps.append(app)
            appendLog(.success, category: "应用", message: "已添加受管应用 [\(app.name)]")
        }
        saveConfiguration()
        refreshRunningGUIApps()
    }

    func deleteApp(id: UUID) {
        guard let idx = apps.firstIndex(where: { $0.id == id }) else { return }
        let removed = apps.remove(at: idx)
        saveConfiguration()
        appendLog(.info, category: "应用", message: "已移除受管应用 [\(removed.name)]")
    }

    /// 启动受管应用（若绑定了独立通道且尚未运行，自动按需拉起隧道与混合桥）
    func launchApp(
        _ app: ManagedApp,
        workingDirectory: String? = nil,
        forceRestart: Bool = false
    ) async {
        let targetProxy = proxy(for: app.boundProxyId)

        // 按需确保绑定的代理通道已就绪
        if let targetProxy {
            let currentlyRunning = snapshots[targetProxy.id]?.state.isRunning == true
            if !currentlyRunning {
                if targetProxy.kind.isIsolatedServer && targetProxy.autoStartOnLaunch {
                    showToast("正在拉起 [\(targetProxy.name)] 代理通道…")
                    do {
                        try await runtimeManager.ensureReady(for: targetProxy)
                    } catch {
                        showToast("代理启动失败: \(error.localizedDescription)")
                        return
                    }
                } else if targetProxy.kind == .clashVerge {
                    await refreshClashVerge(silent: true)
                    if !clashOnline && !SSHTunnelManager.isLocalPortOpen(port: targetProxy.localMixedPort) {
                        showToast("Clash Verge 端口 :\(targetProxy.localMixedPort) 未就绪，请先启动 Clash Verge")
                        appendLog(.warning, category: "启动", message: "启动 [\(app.name)] 中止：Clash Verge 端口 :\(targetProxy.localMixedPort) 不可达")
                        return
                    }
                }
            }
        }

        do {
            let outcome = try await appLauncher.launch(
                app: app,
                proxy: targetProxy,
                allProxies: proxies,
                settings: settings,
                workingDirectory: workingDirectory,
                forceRestartIfRunning: forceRestart
            )

            switch outcome {
            case let .launched(summary):
                if app.kind == .guiApp {
                    activeProxyIdByGUIApp[app.id] = targetProxy?.id
                    refreshRunningGUIApps()
                } else {
                    cliLaunchCountByApp[app.id, default: 0] += 1
                }
                appendLog(.success, category: "启动", message: summary)
                showToast(summary)

            case .activatedExisting:
                showToast("\(app.name) 已在运行，已前置激活窗口")

            case let .needsRestartConfirmation(currentName, targetName):
                pendingConflict = RestartConflictPrompt(
                    app: app,
                    currentProxyName: currentName,
                    targetProxyName: targetName
                )
            }
        } catch {
            appendLog(.error, category: "启动", message: "启动 [\(app.name)] 失败: \(error.localizedDescription)")
            showToast(error.localizedDescription)
        }
    }

    func stopGUIApp(_ app: ManagedApp) async {
        _ = await appLauncher.terminateGUIApp(app)
        activeProxyIdByGUIApp.removeValue(forKey: app.id)
        refreshRunningGUIApps()
        appendLog(.info, category: "应用", message: "已停止 \(app.name)")
        showToast("已停止 \(app.name)")
    }

    func activateExistingGUI(_ app: ManagedApp) {
        _ = appLauncher.activateExistingGUIApp(app)
        showToast("已切换到当前 \(app.name) 窗口")
    }

    // MARK: 代理服务器管理与启停

    func nextAvailablePort() -> Int {
        ConfigStore.allocateNextLocalPort(existingProxies: proxies, rangeStart: settings.localPortRangeStart)
    }

    func upsertServer(_ profile: ProxyProfile, secretPassword: String?) {
        var mutable = profile
        if let pwd = secretPassword, !pwd.isEmpty {
            let key = mutable.keychainCredentialId ?? "proxy-\(mutable.id.uuidString)"
            do {
                try secretStore.saveSecret(pwd, forKey: key)
                mutable.keychainCredentialId = key
            } catch {
                appendLog(.error, category: "Keychain", message: "保存节点密码失败: \(error.localizedDescription)")
            }
        }

        if let idx = proxies.firstIndex(where: { $0.id == mutable.id }) {
            let wasRunning = snapshots[mutable.id]?.state.isRunning == true
            proxies[idx] = mutable
            saveConfiguration()
            appendLog(.info, category: "节点", message: "已更新自建服务器 [\(mutable.name)] (:\(mutable.localMixedPort))")
            if wasRunning {
                Task {
                    runtimeManager.stopProxy(id: mutable.id, name: mutable.name)
                    try? await runtimeManager.startProxy(mutable)
                }
            }
        } else {
            proxies.append(mutable)
            snapshots[mutable.id] = ProxyRuntimeSnapshot()
            saveConfiguration()
            appendLog(.success, category: "节点", message: "已新增自建服务器 [\(mutable.name)]，分配本地混合端口 :\(mutable.localMixedPort)")
        }
    }

    func deleteServer(_ profile: ProxyProfile) {
        guard profile.kind.isIsolatedServer else { return }
        runtimeManager.stopProxy(id: profile.id, name: profile.name)
        if let credKey = profile.keychainCredentialId {
            try? secretStore.deleteSecret(forKey: credKey)
        }
        proxies.removeAll { $0.id == profile.id }
        snapshots.removeValue(forKey: profile.id)
        diagnosticReports.removeValue(forKey: profile.id)
        // 解绑指向该节点的应用，回退为 Clash Verge 或直连
        let fallbackId = clashProfile?.id
        for idx in apps.indices where apps[idx].boundProxyId == profile.id {
            apps[idx].boundProxyId = fallbackId
        }
        saveConfiguration()
        appendLog(.info, category: "节点", message: "已删除自建服务器 [\(profile.name)]")
    }

    func toggleProxy(_ profile: ProxyProfile) async {
        if snapshots[profile.id]?.state.isRunning == true {
            runtimeManager.stopProxy(id: profile.id, name: profile.name)
            showToast("已停止 \(profile.name)")
        } else {
            do {
                try await runtimeManager.startProxy(profile)
                showToast("\(profile.name) (:\(profile.localMixedPort)) 已启动")
                await probeSingleProxy(profile)
            } catch {
                showToast("启动失败: \(error.localizedDescription)")
            }
        }
    }

    func stopAllIsolatedTunnels() {
        for srv in isolatedServers {
            runtimeManager.stopProxy(id: srv.id, name: srv.name)
        }
        showToast("已停止所有独立隧道与混合代理桥")
    }

    // MARK: Clash Verge 无侵入联动

    func refreshClashVerge(silent: Bool = false) async {
        isRefreshingClash = true
        defer { isRefreshingClash = false }

        let manualSecret = try? secretStore.readSecret(forKey: "clash-manual-secret")
        let discovery = clashClient.discover(
            configDir: settings.clashVergeConfigDir,
            manualControllerURL: settings.clashManualControllerURL.isEmpty ? nil : settings.clashManualControllerURL,
            manualSecret: manualSecret
        )
        self.clashDiscovery = discovery

        // 同步更新 Clash Profile 的本地混合端口
        if let idx = proxies.firstIndex(where: { $0.kind == .clashVerge }) {
            if proxies[idx].localMixedPort != discovery.mixedPort {
                proxies[idx].localMixedPort = discovery.mixedPort
                saveConfiguration()
            }
        }

        do {
            let version = try await clashClient.fetchVersion(using: discovery)
            let groups = try await clashClient.fetchSelectorGroups(using: discovery)
            self.clashVersion = version
            self.clashGroups = groups
            self.clashOnline = true
            if selectedClashGroupName.isEmpty || !groups.contains(where: { $0.name == selectedClashGroupName }) {
                selectedClashGroupName = groups.first?.name ?? ""
            }
            if let cp = clashProfile {
                var snap = snapshots[cp.id] ?? ProxyRuntimeSnapshot()
                snap.state = .running(activeConnections: 0)
                snapshots[cp.id] = snap
            }
            if !silent {
                appendLog(.success, category: "Clash", message: "已连接 Clash Verge (\(version)，\(discovery.sourceDescription)，mixed-port: \(discovery.mixedPort))")
                showToast("Clash Verge 节点同步完成")
            } else {
                appendLog(.success, category: "Clash", message: "自动发现 Clash Verge (\(version)，\(discovery.sourceDescription)，:\(discovery.mixedPort))")
            }
        } catch {
            self.clashOnline = false
            self.clashVersion = nil
            if let cp = clashProfile {
                var snap = snapshots[cp.id] ?? ProxyRuntimeSnapshot()
                let portOpen = SSHTunnelManager.isLocalPortOpen(port: discovery.mixedPort)
                snap.state = portOpen ? .running(activeConnections: 0) : .stopped
                snapshots[cp.id] = snap
            }
            if !silent {
                appendLog(.warning, category: "Clash", message: "连接 Clash 控制器失败: \(error.localizedDescription)")
                showToast("未连接到 Clash 控制器：\(error.localizedDescription)")
            }
        }
    }

    func selectClashNode(_ nodeName: String) async {
        guard let discovery = clashDiscovery, let group = currentClashGroup else { return }
        do {
            try await clashClient.selectNode(group: group.name, nodeName: nodeName, using: discovery)
            await refreshClashVerge(silent: true)
            appendLog(.info, category: "Clash", message: "已切换 [\(group.name)] 节点 -> \(nodeName)")
            showToast("Clash 出口已切换为：\(nodeName)")
        } catch {
            appendLog(.error, category: "Clash", message: "切换节点失败: \(error.localizedDescription)")
            showToast("切换节点失败: \(error.localizedDescription)")
        }
    }

    func testCurrentClashGroupLatencies() async {
        guard let discovery = clashDiscovery, let group = currentClashGroup else { return }
        isTestingClashLatency = true
        defer { isTestingClashLatency = false }

        // 控制并发度测试前 24 个节点延迟，避免瞬时请求风暴
        let targetNodes = Array(group.nodes.prefix(24))
        var updatedDelays: [String: Int] = [:]

        await withTaskGroup(of: (String, Int?).self) { tg in
            for node in targetNodes {
                tg.addTask { [clashClient] in
                    let delay = try? await clashClient.testNodeDelay(nodeName: node.name, using: discovery)
                    return (node.name, delay)
                }
            }
            for await (name, ms) in tg {
                if let ms { updatedDelays[name] = ms }
            }
        }

        if let gIdx = clashGroups.firstIndex(where: { $0.name == group.name }) {
            let newNodes = clashGroups[gIdx].nodes.map { item -> ClashNodeItem in
                var copy = item
                if let ms = updatedDelays[item.name] {
                    copy.delayMs = ms
                }
                return copy
            }
            clashGroups[gIdx] = ClashSelectorGroup(
                name: clashGroups[gIdx].name,
                currentNode: clashGroups[gIdx].currentNode,
                nodes: newNodes
            )
        }
        appendLog(.success, category: "Clash", message: "已完成 [\(group.name)] \(updatedDelays.count)/\(targetNodes.count) 个节点测速")
        showToast("Clash 节点测速完成")
    }

    // MARK: 连通性与自检

    func probeSingleProxy(_ profile: ProxyProfile) async {
        let isReady = snapshots[profile.id]?.state.isRunning == true
            || (profile.kind == .clashVerge && SSHTunnelManager.isLocalPortOpen(port: profile.localMixedPort))
        guard isReady else {
            showToast("[\(profile.name)] 尚未启动")
            return
        }
        let report = await healthChecker.runDiagnostics(for: profile)
        diagnosticReports[profile.id] = report
        var snap = snapshots[profile.id] ?? ProxyRuntimeSnapshot()
        snap.latencyMs = report.baseLatencyMs
        snap.exitIP = report.exitIP
        snap.exitRegion = report.exitCountry
        snap.lastCheckedAt = report.checkedAt
        snapshots[profile.id] = snap

        let ipDesc = [report.exitIP, report.exitCountry].compactMap { $0 }.joined(separator: " ")
        let msDesc = report.baseLatencyMs.map { "\($0) ms" } ?? "超时"
        appendLog(.info, category: "自检", message: "[\(profile.name)] 延迟 \(msDesc)，出口 \(ipDesc.isEmpty ? "未知" : ipDesc)")
    }

    func runAllDiagnostics() async {
        isRunningDiagnostics = true
        defer { isRunningDiagnostics = false }

        let activeProxies = proxies.filter { p in
            snapshots[p.id]?.state.isRunning == true
                || (p.kind == .clashVerge && SSHTunnelManager.isLocalPortOpen(port: p.localMixedPort))
        }
        guard !activeProxies.isEmpty else {
            showToast("当前没有运行中的代理通道")
            return
        }

        await withTaskGroup(of: ChannelDiagnosticReport.self) { tg in
            for p in activeProxies {
                tg.addTask { [healthChecker] in
                    await healthChecker.runDiagnostics(for: p)
                }
            }
            for await report in tg {
                diagnosticReports[report.proxyId] = report
                var snap = snapshots[report.proxyId] ?? ProxyRuntimeSnapshot()
                snap.latencyMs = report.baseLatencyMs
                snap.exitIP = report.exitIP
                snap.exitRegion = report.exitCountry
                snap.lastCheckedAt = report.checkedAt
                snapshots[report.proxyId] = snap
            }
        }
        appendLog(.success, category: "自检", message: "已完成 \(activeProxies.count) 条在线通道的出口 IP 与 AI 端点连通性探测")
        showToast("全通道连通性复检完成")
    }

    // MARK: 设置与系统集成

    func updateLaunchAtLogin(_ enabled: Bool) {
        guard settings.launchAtLogin != enabled else { return }
        settings.launchAtLogin = enabled
        saveConfiguration()
        do {
            if enabled {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
            appendLog(.info, category: "设置", message: enabled ? "已开启登录时自动启动" : "已关闭登录时自动启动")
        } catch {
            // 非 .app 打包运行（如 swift run 调试）下 SMAppService 注册可能返回错误，不阻断设置保存
            appendLog(.warning, category: "设置", message: "系统开机自启注册提示（需在 Magic.app 打包后生效）: \(error.localizedDescription)")
        }
    }

    func saveClashManualSecret(_ secret: String) {
        do {
            if secret.isEmpty {
                try secretStore.deleteSecret(forKey: "clash-manual-secret")
            } else {
                try secretStore.saveSecret(secret, forKey: "clash-manual-secret")
            }
            showToast("Clash Secret 已安全更新至 Keychain")
        } catch {
            showToast("Keychain 保存失败: \(error.localizedDescription)")
        }
    }

    // MARK: 日志、Toast 与退出清理

    func appendLog(_ level: LogLevel, category: String, message: String) {
        logs.insert(LogEntry(level: level, category: category, message: message), at: 0)
        if logs.count > 300 {
            logs = Array(logs.prefix(300))
        }
    }

    func clearLogs() {
        logs.removeAll()
    }

    func showToast(_ message: String) {
        toastMessage = message
        toastTask?.cancel()
        toastTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 3_200_000_000)
            guard !Task.isCancelled else { return }
            self?.toastMessage = nil
        }
    }

    func cleanupOnTerminate() {
        runtimeManager.stopAll()
        for obs in workspaceObservers {
            NSWorkspace.shared.notificationCenter.removeObserver(obs)
        }
        workspaceObservers.removeAll()
    }
}
