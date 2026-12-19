import Foundation

/// 代理通道类型
public enum ProxyKind: String, Codable, CaseIterable, Identifiable, Sendable {
    case clashVerge = "clashVerge"
    case sshTunnel = "sshTunnel"
    case httpSocks = "httpSocks"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .clashVerge: return "Clash Verge"
        case .sshTunnel: return "SSH 隧道"
        case .httpSocks: return "HTTP / SOCKS5"
        }
    }

    /// 是否为独立端口隔离的自有海外服务器节点
    public var isIsolatedServer: Bool {
        self != .clashVerge
    }
}

/// 手动代理的上游协议类型
public enum ManualProxyProtocol: String, Codable, CaseIterable, Identifiable, Sendable {
    case socks5 = "SOCKS5"
    case http = "HTTP"

    public var id: String { rawValue }
}

/// 上游代理配置体（严禁在其中直接持久化明文密码，密码统一存 Keychain）
public enum UpstreamConfig: Codable, Equatable, Sendable {
    case clashVerge(configDir: String?, manualControllerURL: String?)
    case sshTunnel(host: String, port: Int, username: String, identityFile: String?, useSSHConfigAlias: Bool)
    case httpSocks(protocolType: ManualProxyProtocol, host: String, port: Int, username: String?)

    /// 用于界面展示的简洁端点描述
    public var endpointSummary: String {
        switch self {
        case let .clashVerge(_, manualURL):
            if let manualURL, !manualURL.isEmpty {
                return manualURL
            }
            return "自动发现 (Unix Socket)"
        case let .sshTunnel(host, port, username, _, useAlias):
            if useAlias {
                return "ssh config: \(host)"
            }
            return "\(username)@\(host):\(port)"
        case let .httpSocks(proto, host, port, username):
            if let username, !username.isEmpty {
                return "\(proto.rawValue) · \(username)@\(host):\(port)"
            }
            return "\(proto.rawValue) · \(host):\(port)"
        }
    }
}

/// 代理通道持久化配置模型
public struct ProxyProfile: Identifiable, Codable, Equatable, Sendable {
    public var id: UUID
    /// 节点名称（如 "美国硅谷 VPS" / "Clash Verge"）
    public var name: String
    /// 地区代码（如 "US" / "JP" / "SG" / "HK" / "AUTO"）
    public var regionCode: String
    /// 通道类型
    public var kind: ProxyKind
    /// 对外暴露的本地混合代理端口（独立节点自动分配 18001~18099，Clash 读取 7897）
    public var localMixedPort: Int
    /// 启动绑定 App 时是否自动拉起隧道/混合桥
    public var autoStartOnLaunch: Bool
    /// 上游连接配置
    public var upstream: UpstreamConfig
    /// macOS Keychain 中的凭证引用键（为空表示无密码）
    public var keychainCredentialId: String?

    public init(
        id: UUID = UUID(),
        name: String,
        regionCode: String = "US",
        kind: ProxyKind,
        localMixedPort: Int,
        autoStartOnLaunch: Bool = true,
        upstream: UpstreamConfig,
        keychainCredentialId: String? = nil
    ) {
        self.id = id
        self.name = name
        self.regionCode = regionCode
        self.kind = kind
        self.localMixedPort = localMixedPort
        self.autoStartOnLaunch = autoStartOnLaunch
        self.upstream = upstream
        self.keychainCredentialId = keychainCredentialId
    }

    /// 地区对应的旗帜图标
    public var regionFlag: String {
        switch regionCode.uppercased() {
        case "US": return "🇺🇸"
        case "JP": return "🇯🇵"
        case "SG": return "🇸🇬"
        case "HK": return "🇭🇰"
        case "TW": return "🇹🇼"
        case "UK", "GB": return "🇬🇧"
        case "DE": return "🇩🇪"
        case "KR": return "🇰🇷"
        case "AUTO", "CLASH": return "⚡️"
        default: return "🌐"
        }
    }

    /// 下拉菜单与标签展示文案
    public var pickerLabel: String {
        if kind == .clashVerge {
            return "⚡️ \(name) · 共用出口 (:\(localMixedPort))"
        }
        return "\(regionFlag) \(name) · \(kind.displayName) (:\(localMixedPort))"
    }
}

/// 代理通道运行时状态
public enum ProxyRuntimeState: Equatable, Sendable {
    case stopped
    case starting
    case running(activeConnections: Int)
    case error(String)

    public var isRunning: Bool {
        if case .running = self { return true }
        return false
    }

    public var statusText: String {
        switch self {
        case .stopped: return "已休眠"
        case .starting: return "启动中…"
        case let .running(conns): return conns > 0 ? "运行中 (\(conns) 连接)" : "运行中"
        case let .error(msg): return "异常: \(msg)"
        }
    }
}

/// 单通道实时运行快照（不落盘）
public struct ProxyRuntimeSnapshot: Equatable, Sendable {
    public var state: ProxyRuntimeState = .stopped
    public var latencyMs: Int?
    public var exitIP: String?
    public var exitRegion: String?
    public var bytesSent: UInt64 = 0
    public var bytesReceived: UInt64 = 0
    public var activeConnections: Int = 0
    public var lastCheckedAt: Date?

    public init() {}
}
