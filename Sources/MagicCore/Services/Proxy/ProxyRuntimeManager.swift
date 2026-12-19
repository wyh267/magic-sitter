import Foundation

/// 代理通道运行时统一调度器
/// 负责协调 SSH 隧道、纯 Swift 本地混合代理桥、Clash Verge 探活及断线自动重连
public final class ProxyRuntimeManager: @unchecked Sendable {
    private let sshManager: SSHTunnelManager
    private let secretStore: SecretStoring
    private let clashClient: ClashVergeClient

    private let lock = NSLock()
    private var bridges: [UUID: LocalMixedProxyBridge] = [:]
    private var activeProfiles: [UUID: ProxyProfile] = [:]
    private var reconnectAttempts: [UUID: Int] = [:]
    private var reconnectTasks: [UUID: Task<Void, Never>] = [:]

    /// 状态变更与日志回调（由上层 AppState 订阅更新 UI）
    public var onStateChange: ((UUID, ProxyRuntimeState) -> Void)?
    public var onStatsChange: ((UUID, BridgeStats) -> Void)?
    public var onLog: ((LogLevel, String, String) -> Void)?

    public init(
        sshManager: SSHTunnelManager = SSHTunnelManager(),
        secretStore: SecretStoring = KeychainStore.shared,
        clashClient: ClashVergeClient = ClashVergeClient()
    ) {
        self.sshManager = sshManager
        self.secretStore = secretStore
        self.clashClient = clashClient

        self.sshManager.onUnexpectedExit = { [weak self] profileId, code, stderr in
            self?.handleUnexpectedSSHExit(profileId: profileId, code: code, stderr: stderr)
        }
    }

    deinit {
        stopAll()
    }

    /// 启动单个代理通道（SSH 隧道或手动 HTTP/SOCKS5 启动独立混合桥；Clash Verge 检查端口在线状态）
    public func startProxy(_ profile: ProxyProfile) async throws {
        cancelReconnect(for: profile.id)
        onStateChange?(profile.id, .starting)

        do {
            switch profile.upstream {
            case let .clashVerge(configDir, manualURL):
                let secret = try? profile.keychainCredentialId.flatMap { try secretStore.readSecret(forKey: $0) }
                let discovery = clashClient.discover(
                    configDir: configDir ?? AppSettings.defaultClashVergeConfigDir,
                    manualControllerURL: manualURL,
                    manualSecret: secret
                )
                if SSHTunnelManager.isLocalPortOpen(port: discovery.mixedPort) {
                    onStateChange?(profile.id, .running(activeConnections: 0))
                    onLog?(.success, "Clash", "已检测到 Clash Verge 混合端口 127.0.0.1:\(discovery.mixedPort) 在线")
                } else {
                    let msg = "未检测到 Clash Verge 本地端口 :\(discovery.mixedPort)，请先打开 Clash Verge"
                    onStateChange?(profile.id, .error(msg))
                    onLog?(.warning, "Clash", msg)
                    throw ClashVergeError.controllerNotFound
                }

            case let .sshTunnel(host, port, username, identityFile, useAlias):
                let password = try? profile.keychainCredentialId.flatMap { try secretStore.readSecret(forKey: $0) }
                onLog?(.info, "SSH", "正在建立 SSH 隧道 [\(profile.name)] -> \(profile.upstream.endpointSummary)")

                let internalSocksPort = try await sshManager.startTunnel(
                    profileId: profile.id,
                    host: host,
                    port: port,
                    username: username,
                    identityFile: identityFile,
                    useSSHConfigAlias: useAlias,
                    password: password
                )

                // 启动本地混合桥，将内部 SOCKS5 暴露为单端口 HTTP+SOCKS5 混合代理
                let bridge = LocalMixedProxyBridge(
                    localPort: profile.localMixedPort,
                    upstream: .socks5(host: "127.0.0.1", port: internalSocksPort, username: nil, password: nil),
                    onStatsChange: { [weak self] stats in
                        self?.onStatsChange?(profile.id, stats)
                    }
                )
                do {
                    try await bridge.start()
                } catch {
                    sshManager.stopTunnel(profileId: profile.id)
                    throw error
                }

                replaceBridge(bridge, for: profile)
                resetReconnectCounter(for: profile.id)
                onStateChange?(profile.id, .running(activeConnections: 0))
                onLog?(.success, "SSH", "隧道 [\(profile.name)] 已就绪，本地混合端口 127.0.0.1:\(bridge.listeningPort)")

            case let .httpSocks(proto, host, port, username):
                let password = try? profile.keychainCredentialId.flatMap { try secretStore.readSecret(forKey: $0) }
                let upstream: BridgeUpstream = proto == .socks5
                    ? .socks5(host: host, port: port, username: username, password: password)
                    : .http(host: host, port: port, username: username, password: password)

                let bridge = LocalMixedProxyBridge(
                    localPort: profile.localMixedPort,
                    upstream: upstream,
                    onStatsChange: { [weak self] stats in
                        self?.onStatsChange?(profile.id, stats)
                    }
                )
                try await bridge.start()
                replaceBridge(bridge, for: profile)
                onStateChange?(profile.id, .running(activeConnections: 0))
                onLog?(.success, "代理桥", "节点 [\(profile.name)] 本地免密混合桥已监听 127.0.0.1:\(bridge.listeningPort)")
            }
        } catch {
            onStateChange?(profile.id, .error(error.localizedDescription))
            onLog?(.error, "代理", "启动 [\(profile.name)] 失败: \(error.localizedDescription)")
            throw error
        }
    }

    /// 停止单个代理通道（同时关闭混合桥和对应的 SSH 子进程）
    public func stopProxy(id: UUID, name: String? = nil) {
        cancelReconnect(for: id)

        lock.lock()
        let bridge = bridges.removeValue(forKey: id)
        let savedProfile = activeProfiles.removeValue(forKey: id)
        reconnectAttempts.removeValue(forKey: id)
        lock.unlock()

        bridge?.stop()
        sshManager.stopTunnel(profileId: id)
        onStateChange?(id, .stopped)

        if let displayName = name ?? savedProfile?.name {
            onLog?(.info, "代理", "已停止通道 [\(displayName)]")
        }
    }

    /// 确保绑定通道在启动 App 前已就绪（按需懒启动）
    public func ensureReady(for profile: ProxyProfile) async throws {
        if isRunning(profileId: profile.id) {
            return
        }
        try await startProxy(profile)
    }

    /// 判断通道当前是否正在运行
    public func isRunning(profileId: UUID) -> Bool {
        lock.lock()
        let hasBridge = bridges[profileId] != nil
        let isClash = activeProfiles[profileId]?.kind == .clashVerge
        lock.unlock()
        if isClash { return true }
        return hasBridge
    }

    /// 停止全部独立隧道与本地混合桥（App 退出时必须调用）
    public func stopAll() {
        lock.lock()
        let allBridges = Array(bridges.values)
        let allTasks = Array(reconnectTasks.values)
        bridges.removeAll()
        activeProfiles.removeAll()
        reconnectTasks.removeAll()
        reconnectAttempts.removeAll()
        lock.unlock()

        for task in allTasks { task.cancel() }
        for bridge in allBridges { bridge.stop() }
        sshManager.stopAll()
    }

    private func replaceBridge(_ newBridge: LocalMixedProxyBridge, for profile: ProxyProfile) {
        lock.lock()
        let oldBridge = bridges.updateValue(newBridge, forKey: profile.id)
        activeProfiles[profile.id] = profile
        lock.unlock()
        oldBridge?.stop()
    }

    private func cancelReconnect(for id: UUID) {
        lock.lock()
        let task = reconnectTasks.removeValue(forKey: id)
        lock.unlock()
        task?.cancel()
    }

    private func resetReconnectCounter(for id: UUID) {
        lock.lock()
        reconnectAttempts[id] = 0
        lock.unlock()
    }

    /// SSH 隧道意外中断时的指数退避自动重连（2s -> 5s -> 15s，最多 3 次）
    private func handleUnexpectedSSHExit(profileId: UUID, code: Int32, stderr: String) {
        lock.lock()
        let profile = activeProfiles[profileId]
        let bridge = bridges.removeValue(forKey: profileId)
        let attempt = (reconnectAttempts[profileId] ?? 0) + 1
        reconnectAttempts[profileId] = attempt
        lock.unlock()

        bridge?.stop()
        guard let profile else { return }

        let backoffSchedule: [UInt64] = [2, 5, 15]
        guard attempt <= backoffSchedule.count else {
            let msg = "SSH 隧道连续断线 \(attempt) 次已停止重连"
            onStateChange?(profileId, .error(msg))
            onLog?(.error, "SSH", "[\(profile.name)] \(msg) (\(stderr))")
            return
        }

        let delaySec = backoffSchedule[attempt - 1]
        onStateChange?(profileId, .starting)
        onLog?(.warning, "SSH", "[\(profile.name)] 隧道意外断开 (exit \(code))，\(delaySec) 秒后进行第 \(attempt) 次重连")

        let task = Task { [weak self] in
            try? await Task.sleep(nanoseconds: delaySec * 1_000_000_000)
            guard !Task.isCancelled, let self else { return }
            try? await self.startProxy(profile)
        }
        lock.lock()
        reconnectTasks[profileId] = task
        lock.unlock()
    }
}
