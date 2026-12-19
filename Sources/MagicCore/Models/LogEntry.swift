import Foundation

/// 运行日志级别
public enum LogLevel: String, Codable, Sendable {
    case info = "INFO"
    case success = "OK"
    case warning = "WARN"
    case error = "ERR"
}

/// 单条运行日志
public struct LogEntry: Identifiable, Equatable, Sendable {
    public let id: UUID
    public let timestamp: Date
    public let level: LogLevel
    public let category: String
    public let message: String

    public init(
        id: UUID = UUID(),
        timestamp: Date = Date(),
        level: LogLevel,
        category: String,
        message: String
    ) {
        self.id = id
        self.timestamp = timestamp
        self.level = level
        self.category = category
        self.message = message
    }

    public var formattedTime: String {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"
        return formatter.string(from: timestamp)
    }
}

/// 单个目标端点的探测结果
public struct EndpointProbeResult: Equatable, Sendable {
    public let targetName: String
    public let reachable: Bool
    public let latencyMs: Int?
    public let detail: String

    public init(targetName: String, reachable: Bool, latencyMs: Int?, detail: String) {
        self.targetName = targetName
        self.reachable = reachable
        self.latencyMs = latencyMs
        self.detail = detail
    }
}

/// 单个代理通道的完整诊断报告
public struct ChannelDiagnosticReport: Identifiable, Equatable, Sendable {
    public var id: UUID { proxyId }
    public let proxyId: UUID
    public let proxyName: String
    public let localPort: Int
    public let checkedAt: Date
    public let exitIP: String?
    public let exitCountry: String?
    public let baseLatencyMs: Int?
    public let openAIProbe: EndpointProbeResult
    public let googleAIProbe: EndpointProbeResult

    public init(
        proxyId: UUID,
        proxyName: String,
        localPort: Int,
        checkedAt: Date = Date(),
        exitIP: String?,
        exitCountry: String?,
        baseLatencyMs: Int?,
        openAIProbe: EndpointProbeResult,
        googleAIProbe: EndpointProbeResult
    ) {
        self.proxyId = proxyId
        self.proxyName = proxyName
        self.localPort = localPort
        self.checkedAt = checkedAt
        self.exitIP = exitIP
        self.exitCountry = exitCountry
        self.baseLatencyMs = baseLatencyMs
        self.openAIProbe = openAIProbe
        self.googleAIProbe = googleAIProbe
    }
}
