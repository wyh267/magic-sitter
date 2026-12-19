import Foundation

/// 受管应用类型
public enum AppKind: String, Codable, CaseIterable, Identifiable, Sendable {
    case guiApp = "gui"
    case cliTool = "cli"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .guiApp: return "GUI 应用"
        case .cliTool: return "CLI 工具"
        }
    }
}

/// 支持唤起的外部终端类型
public enum TerminalApp: String, Codable, CaseIterable, Identifiable, Sendable {
    case iterm2 = "iTerm2"
    case appleTerminal = "Terminal"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .iterm2: return "iTerm2"
        case .appleTerminal: return "Terminal.app"
        }
    }

    /// 检测终端是否已安装在本机
    public var isInstalled: Bool {
        switch self {
        case .iterm2:
            return FileManager.default.fileExists(atPath: "/Applications/iTerm.app")
        case .appleTerminal:
            return true
        }
    }
}

/// 受管应用配置模型
public struct ManagedApp: Identifiable, Codable, Equatable, Sendable {
    public var id: UUID
    /// 展示名称（例如 "Antigravity" / "Codex CLI"）
    public var name: String
    /// 应用形态（GUI 或 CLI）
    public var kind: AppKind
    /// 可执行路径（GUI 为 `.app` 路径，CLI 为二进制绝对路径）
    public var executablePath: String
    /// GUI 应用的 Bundle Identifier（用于进程检测与提取原生图标）
    public var bundleIdentifier: String?
    /// 是否为 Electron/Chromium 应用（决定是否附加 --proxy-server 参数）
    public var isElectronApp: Bool
    /// 绑定的代理通道 ID（nil 表示直连，不注入代理）
    public var boundProxyId: UUID?
    /// 附加启动参数
    public var extraArgs: [String]
    /// 自定义附加环境变量
    public var extraEnv: [String: String]
    /// CLI 专属：首选外部终端
    public var preferredTerminal: TerminalApp?
    /// CLI 专属：常用/最近工作目录列表
    public var recentDirectories: [String]
    /// CLI 专属：当前默认工作目录
    public var defaultDirectory: String?

    public init(
        id: UUID = UUID(),
        name: String,
        kind: AppKind,
        executablePath: String,
        bundleIdentifier: String? = nil,
        isElectronApp: Bool = false,
        boundProxyId: UUID? = nil,
        extraArgs: [String] = [],
        extraEnv: [String: String] = [:],
        preferredTerminal: TerminalApp? = nil,
        recentDirectories: [String] = [],
        defaultDirectory: String? = nil
    ) {
        self.id = id
        self.name = name
        self.kind = kind
        self.executablePath = executablePath
        self.bundleIdentifier = bundleIdentifier
        self.isElectronApp = isElectronApp
        self.boundProxyId = boundProxyId
        self.extraArgs = extraArgs
        self.extraEnv = extraEnv
        self.preferredTerminal = preferredTerminal
        self.recentDirectories = recentDirectories
        self.defaultDirectory = defaultDirectory
    }

    /// 自动探测指定 `.app` 路径是否为 Electron / Chromium 应用并读取 Bundle Identifier
    public static func inspectAppBundle(at path: String) -> (bundleId: String?, isElectron: Bool, displayName: String) {
        let url = URL(fileURLWithPath: path)
        let bundle = Bundle(url: url)
        let bundleId = bundle?.bundleIdentifier
        let displayName = (bundle?.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String)
            ?? (bundle?.object(forInfoDictionaryKey: "CFBundleName") as? String)
            ?? url.deletingPathExtension().lastPathComponent
        let isChromiumBased = detectChromiumOrElectron(in: url)
        return (bundleId, isChromiumBased, displayName)
    }

    /// 识别标准 Electron、CEF 及定制 Chromium 框架（如 ChatGPT/Codex 的 Codex Framework.framework）
    private static func detectChromiumOrElectron(in appURL: URL) -> Bool {
        let fm = FileManager.default
        let frameworksURL = appURL.appendingPathComponent("Contents/Frameworks")
        let knownNames = [
            "Electron Framework.framework",
            "Chromium Embedded Framework.framework",
            "Codex Framework.framework"
        ]
        for name in knownNames {
            if fm.fileExists(atPath: frameworksURL.appendingPathComponent(name).path) {
                return true
            }
        }
        // 兜底检查 Frameworks 下是否存在 Chromium/Electron 风格的 Renderer Helper App
        if let items = try? fm.contentsOfDirectory(at: frameworksURL, includingPropertiesForKeys: nil) {
            for item in items where item.pathExtension == "app" && item.lastPathComponent.localizedCaseInsensitiveContains("Renderer") {
                return true
            }
        }
        return false
    }
}
