import Foundation

/// 代理通道健康与 AI 服务连通性自检器（走指定本地代理端口探测，不消耗 API Token）
public final class HealthChecker: Sendable {
    public init() {}

    /// 创建显式经由 `127.0.0.1:<localPort>` 的独立 ephemeral URLSession
    private func makeProxiedSession(localPort: Int, timeout: TimeInterval = 8) -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = timeout
        config.timeoutIntervalForResource = timeout + 2
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.connectionProxyDictionary = [
            kCFNetworkProxiesHTTPEnable as String: 1,
            kCFNetworkProxiesHTTPProxy as String: "127.0.0.1",
            kCFNetworkProxiesHTTPPort as String: localPort,
            kCFNetworkProxiesHTTPSEnable as String: 1,
            kCFNetworkProxiesHTTPSProxy as String: "127.0.0.1",
            kCFNetworkProxiesHTTPSPort as String: localPort
        ]
        return URLSession(configuration: config)
    }

    /// 快速测试通道基础延迟（ms）
    public func probeBaseLatency(localPort: Int) async -> Int? {
        let session = makeProxiedSession(localPort: localPort, timeout: 6)
        defer { session.invalidateAndCancel() }
        let probe = await probeURL("https://www.gstatic.com/generate_204", name: "基础连通", session: session)
        return probe.reachable ? probe.latencyMs : nil
    }

    /// 查询经由指定本地代理端口的公网出口 IP 与国家归属
    public func probeExitIP(localPort: Int) async -> (ip: String?, country: String?) {
        let session = makeProxiedSession(localPort: localPort, timeout: 8)
        defer { session.invalidateAndCancel() }

        // 优先查询 api.ip.sb，失败回退 ipinfo.io
        if let info = await fetchGeoJSON(urlString: "https://api.ip.sb/geoip", session: session) {
            return info
        }
        if let info = await fetchGeoJSON(urlString: "https://ipinfo.io/json", session: session) {
            return info
        }
        return (nil, nil)
    }

    /// 对单个代理通道执行完整诊断（并发检测基础延迟、出口 IP、OpenAI API 与 Google AI 可达性）
    public func runDiagnostics(for profile: ProxyProfile) async -> ChannelDiagnosticReport {
        let session = makeProxiedSession(localPort: profile.localMixedPort, timeout: 8)
        defer { session.invalidateAndCancel() }

        async let baseProbe = probeURL("https://www.gstatic.com/generate_204", name: "基础连通", session: session)
        async let geo = probeExitIP(localPort: profile.localMixedPort)
        // 仅做轻量 HTTPS 请求验证链路可达（OpenAI 返回 401/200 均说明网关与 TLS 正常，不消耗任何额度）
        async let openAI = probeURL("https://api.openai.com/v1/models", name: "OpenAI API", session: session)
        async let googleAI = probeURL("https://generativelanguage.googleapis.com/", name: "Google AI", session: session)

        let (baseResult, geoResult, openAIResult, googleResult) = await (baseProbe, geo, openAI, googleAI)

        return ChannelDiagnosticReport(
            proxyId: profile.id,
            proxyName: profile.name,
            localPort: profile.localMixedPort,
            checkedAt: Date(),
            exitIP: geoResult.ip,
            exitCountry: geoResult.country,
            baseLatencyMs: baseResult.reachable ? baseResult.latencyMs : nil,
            openAIProbe: openAIResult,
            googleAIProbe: googleResult
        )
    }

    private func probeURL(_ urlString: String, name: String, session: URLSession) async -> EndpointProbeResult {
        guard let url = URL(string: urlString) else {
            return EndpointProbeResult(targetName: name, reachable: false, latencyMs: nil, detail: "URL 无效")
        }
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.setValue("Magic-HealthCheck/1.0", forHTTPHeaderField: "User-Agent")

        let start = Date()
        do {
            let (_, response) = try await session.data(for: request)
            let elapsedMs = max(1, Int(Date().timeIntervalSince(start) * 1000))
            if let http = response as? HTTPURLResponse {
                // 只要收到目标服务端正常 HTTP 响应（含 200/204/301/401/403/404），即表示 TLS 与目标站点可达
                let reachable = (200...499).contains(http.statusCode)
                return EndpointProbeResult(
                    targetName: name,
                    reachable: reachable,
                    latencyMs: elapsedMs,
                    detail: "HTTP \(http.statusCode)"
                )
            }
            return EndpointProbeResult(targetName: name, reachable: true, latencyMs: elapsedMs, detail: "已连通")
        } catch {
            return EndpointProbeResult(
                targetName: name,
                reachable: false,
                latencyMs: nil,
                detail: error.localizedDescription
            )
        }
    }

    private func fetchGeoJSON(urlString: String, session: URLSession) async -> (ip: String?, country: String?)? {
        guard let url = URL(string: urlString) else { return nil }
        var request = URLRequest(url: url)
        request.setValue("Magic-HealthCheck/1.0", forHTTPHeaderField: "User-Agent")
        do {
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                return nil
            }
            let ip = obj["ip"] as? String
            let country = (obj["country_code"] as? String) ?? (obj["country"] as? String)
            if ip != nil {
                return (ip, country)
            }
            return nil
        } catch {
            return nil
        }
    }
}
