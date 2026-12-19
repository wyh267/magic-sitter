import Foundation

/// 全局应用偏好设置
public struct AppSettings: Codable, Equatable, Sendable {
    /// 启动 CLI 工具时的默认外部终端
    public var defaultTerminal: TerminalApp
    /// 自动注入的 NO_PROXY 内网直连保护列表
    public var noProxyList: [String]
    /// 独立服务器本地混合桥端口自动分配起始值
    public var localPortRangeStart: Int
    /// 登录时自动启动
    public var launchAtLogin: Bool
    /// 是否显示顶部菜单栏图标
    public var showMenuBarExtra: Bool
    /// Clash Verge 配置目录（留空则自动探测默认路径）
    public var clashVergeConfigDir: String
    /// 手动覆盖的 Clash Controller HTTP 地址（留空优先使用自动发现的 Unix Socket）
    public var clashManualControllerURL: String

    public static let defaultNoProxyList: [String] = [
        "127.0.0.1",
        "localhost",
        "::1",
        "192.168.0.0/16",
        "10.0.0.0/8",
        "172.16.0.0/12",
        "*.local"
    ]

    public static let defaultClashVergeConfigDir: String =
        (NSHomeDirectory() as NSString)
        .appendingPathComponent("Library/Application Support/io.github.clash-verge-rev.clash-verge-rev")

    public init(
        defaultTerminal: TerminalApp = TerminalApp.iterm2.isInstalled ? .iterm2 : .appleTerminal,
        noProxyList: [String] = AppSettings.defaultNoProxyList,
        localPortRangeStart: Int = 18001,
        launchAtLogin: Bool = false,
        showMenuBarExtra: Bool = true,
        clashVergeConfigDir: String = AppSettings.defaultClashVergeConfigDir,
        clashManualControllerURL: String = ""
    ) {
        self.defaultTerminal = defaultTerminal
        self.noProxyList = noProxyList
        self.localPortRangeStart = localPortRangeStart
        self.launchAtLogin = launchAtLogin
        self.showMenuBarExtra = showMenuBarExtra
        self.clashVergeConfigDir = clashVergeConfigDir
        self.clashManualControllerURL = clashManualControllerURL
    }

    /// 逗号分隔格式（供环境变量 NO_PROXY 使用）
    public var noProxyEnvValue: String {
        noProxyList
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: ",")
    }

    /// 分号分隔格式（供 Chromium/Electron --proxy-bypass-list 使用）
    public var electronProxyBypassList: String {
        noProxyList
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: ";")
    }
}

/// 顶层持久化配置容器
public struct MagicConfiguration: Codable, Equatable, Sendable {
    public var schemaVersion: Int = 1
    public var apps: [ManagedApp]
    public var proxies: [ProxyProfile]
    public var settings: AppSettings

    public init(
        schemaVersion: Int = 1,
        apps: [ManagedApp],
        proxies: [ProxyProfile],
        settings: AppSettings
    ) {
        self.schemaVersion = schemaVersion
        self.apps = apps
        self.proxies = proxies
        self.settings = settings
    }
}
