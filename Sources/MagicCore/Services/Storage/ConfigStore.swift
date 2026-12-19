import Foundation

/// 本地 JSON 配置持久化与默认数据预置器
public final class ConfigStore: Sendable {
    public let configFileURL: URL

    public static var defaultConfigFileURL: URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
        return appSupport
            .appendingPathComponent("Magic", isDirectory: true)
            .appendingPathComponent("config.json")
    }

    public init(configFileURL: URL = ConfigStore.defaultConfigFileURL) {
        self.configFileURL = configFileURL
    }

    /// 读取持久化配置；若首次启动不存在则生成默认配置并落盘
    public func loadOrCreateDefault() -> MagicConfiguration {
        if let loaded = try? load() {
            return loaded
        }
        let defaults = Self.makeDefaultConfiguration()
        try? save(defaults)
        return defaults
    }

    /// 从磁盘加载配置
    public func load() throws -> MagicConfiguration {
        let data = try Data(contentsOf: configFileURL)
        let decoder = JSONDecoder()
        return try decoder.decode(MagicConfiguration.self, from: data)
    }

    /// 原子落盘配置（绝不含任何明文密码或 Secret）
    public func save(_ config: MagicConfiguration) throws {
        let parentDir = configFileURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: parentDir, withIntermediateDirectories: true)

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(config)
        try data.write(to: configFileURL, options: [.atomic])
    }

    /// 为新添加的自有海外服务器分配下一个未占用的本地混合代理端口
    public static func allocateNextLocalPort(
        existingProxies: [ProxyProfile],
        rangeStart: Int = 18001,
        reservedPorts: Set<Int> = [7890, 7897]
    ) -> Int {
        let usedPorts = Set(existingProxies.map(\.localMixedPort)).union(reservedPorts)
        var candidate = max(1025, rangeStart)
        while usedPorts.contains(candidate) && candidate < 65000 {
            candidate += 1
        }
        return candidate
    }

    /// 根据本机环境构造开箱即用的首次默认配置
    public static func makeDefaultConfiguration() -> MagicConfiguration {
        let settings = AppSettings()

        // 1. 预置 Clash Verge 共用出口通道
        let clashProfile = ProxyProfile(
            name: "Clash Verge",
            regionCode: "AUTO",
            kind: .clashVerge,
            localMixedPort: 7897,
            autoStartOnLaunch: true,
            upstream: .clashVerge(configDir: settings.clashVergeConfigDir, manualControllerURL: nil)
        )

        var defaultApps: [ManagedApp] = []

        // 2. 预置 Antigravity.app（若本机已安装则自动读取真实 Bundle ID 与 Electron 状态）
        let antigravityPath = "/Applications/Antigravity.app"
        let agInspect = ManagedApp.inspectAppBundle(at: antigravityPath)
        defaultApps.append(
            ManagedApp(
                name: "Antigravity",
                kind: .guiApp,
                executablePath: antigravityPath,
                bundleIdentifier: agInspect.bundleId ?? "com.google.antigravity",
                isElectronApp: FileManager.default.fileExists(atPath: antigravityPath) ? agInspect.isElectron : true,
                boundProxyId: clashProfile.id
            )
        )

        // 2.5 若本机已安装 Codex 桌面版（/Applications/ChatGPT.app，Bundle ID: com.openai.codex）则自动预置
        let codexAppPath = "/Applications/ChatGPT.app"
        if FileManager.default.fileExists(atPath: codexAppPath) {
            let codexAppInspect = ManagedApp.inspectAppBundle(at: codexAppPath)
            defaultApps.append(
                ManagedApp(
                    name: codexAppInspect.bundleId == "com.openai.codex" ? "Codex (ChatGPT)" : codexAppInspect.displayName,
                    kind: .guiApp,
                    executablePath: codexAppPath,
                    bundleIdentifier: codexAppInspect.bundleId,
                    isElectronApp: codexAppInspect.isElectron,
                    boundProxyId: clashProfile.id
                )
            )
        }

        // 3. 预置 Codex CLI
        let codexPath = FileManager.default.fileExists(atPath: "/opt/homebrew/bin/codex")
            ? "/opt/homebrew/bin/codex"
            : "/usr/local/bin/codex"
        let home = NSHomeDirectory()
        let magicDir = (home as NSString).appendingPathComponent("Documents/magic")
        let initialDirs: [String] = FileManager.default.fileExists(atPath: magicDir)
            ? [magicDir, home]
            : [home]
        defaultApps.append(
            ManagedApp(
                name: "Codex CLI",
                kind: .cliTool,
                executablePath: codexPath,
                bundleIdentifier: nil,
                isElectronApp: false,
                boundProxyId: clashProfile.id,
                preferredTerminal: settings.defaultTerminal,
                recentDirectories: initialDirs,
                defaultDirectory: initialDirs.first
            )
        )

        return MagicConfiguration(
            apps: defaultApps,
            proxies: [clashProfile],
            settings: settings
        )
    }
}
