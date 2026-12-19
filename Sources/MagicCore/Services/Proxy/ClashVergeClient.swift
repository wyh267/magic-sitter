import Foundation
import Darwin

/// Clash Verge 自动发现配置结果
public struct ClashVergeDiscovery: Equatable, Sendable {
    public let mixedPort: Int
    public let unixSocketPath: String?
    public let httpControllerURL: String?
    /// 仅保存在内存用于请求鉴权，绝不打印日志或落盘
    public let secret: String?
    public let sourceDescription: String

    public init(
        mixedPort: Int,
        unixSocketPath: String?,
        httpControllerURL: String?,
        secret: String?,
        sourceDescription: String
    ) {
        self.mixedPort = mixedPort
        self.unixSocketPath = unixSocketPath
        self.httpControllerURL = httpControllerURL
        self.secret = secret
        self.sourceDescription = sourceDescription
    }
}

/// Clash 单个节点信息
public struct ClashNodeItem: Identifiable, Equatable, Sendable {
    public var id: String { name }
    public let name: String
    public let type: String
    public var delayMs: Int?

    public init(name: String, type: String, delayMs: Int? = nil) {
        self.name = name
        self.type = type
        self.delayMs = delayMs
    }
}

/// Clash 代理选择组（Selector）
public struct ClashSelectorGroup: Identifiable, Equatable, Sendable {
    public var id: String { name }
    public let name: String
    public let currentNode: String
    public let nodes: [ClashNodeItem]

    public init(name: String, currentNode: String, nodes: [ClashNodeItem]) {
        self.name = name
        self.currentNode = currentNode
        self.nodes = nodes
    }
}

/// Clash Verge 客户端错误
public enum ClashVergeError: LocalizedError {
    case controllerNotFound
    case unixSocketConnectFailed(String)
    case httpError(Int, String)
    case invalidResponse(String)

    public var errorDescription: String? {
        switch self {
        case .controllerNotFound:
            return "未检测到运行中的 Clash Verge 控制器（请确认 Clash Verge 已启动）"
        case let .unixSocketConnectFailed(msg):
            return "连接 Clash Unix Socket 失败: \(msg)"
        case let .httpError(code, body):
            return "Clash API 返回错误 (\(code)): \(body)"
        case let .invalidResponse(msg):
            return "解析 Clash API 响应失败: \(msg)"
        }
    }
}

/// Clash Verge Rev 无侵入联动客户端（优先直连 Unix Domain Socket，兼容 HTTP Controller 回退）
public final class ClashVergeClient: Sendable {
    public init() {}

    /// 轻量解析 clash-verge.yaml / verge.yaml 的顶层键值（无需引入第三方 YAML 库）
    public static func parseSimpleYAML(_ content: String) -> [String: String] {
        var result: [String: String] = [:]
        for rawLine in content.components(separatedBy: .newlines) {
            // 跳过缩进子项与注释行，仅解析顶层配置项
            if rawLine.isEmpty || rawLine.hasPrefix(" ") || rawLine.hasPrefix("\t") || rawLine.hasPrefix("#") {
                continue
            }
            guard let colonIdx = rawLine.firstIndex(of: ":") else { continue }
            let key = rawLine[..<colonIdx].trimmingCharacters(in: .whitespaces)
            var value = rawLine[rawLine.index(after: colonIdx)...].trimmingCharacters(in: .whitespaces)
            // 去除行尾注释（在非引号包裹场景下）
            if !value.hasPrefix("'"), !value.hasPrefix("\""), let hashIdx = value.firstIndex(of: "#") {
                value = value[..<hashIdx].trimmingCharacters(in: .whitespaces)
            }
            // 去除成对单引号或双引号
            if (value.hasPrefix("'") && value.hasSuffix("'")) || (value.hasPrefix("\"") && value.hasSuffix("\"")), value.count >= 2 {
                value = String(value.dropFirst().dropLast())
            }
            if value == "null" || value == "~" {
                value = ""
            }
            result[key] = value
        }
        return result
    }

    /// 自动探测本机 Clash Verge Rev 的端口与控制器地址
    public func discover(
        configDir: String = AppSettings.defaultClashVergeConfigDir,
        manualControllerURL: String? = nil,
        manualSecret: String? = nil
    ) -> ClashVergeDiscovery {
        let dirURL = URL(fileURLWithPath: (configDir as NSString).expandingTildeInPath)
        let clashYAMLURL = dirURL.appendingPathComponent("clash-verge.yaml")
        let vergeYAMLURL = dirURL.appendingPathComponent("verge.yaml")

        var clashMap: [String: String] = [:]
        if let content = try? String(contentsOf: clashYAMLURL, encoding: .utf8) {
            clashMap = Self.parseSimpleYAML(content)
        }
        var vergeMap: [String: String] = [:]
        if let content = try? String(contentsOf: vergeYAMLURL, encoding: .utf8) {
            vergeMap = Self.parseSimpleYAML(content)
        }

        let mixedPort = Int(clashMap["mixed-port"] ?? "")
            ?? Int(vergeMap["verge_mixed_port"] ?? "")
            ?? 7897

        // 若用户显式填写了手动 HTTP Controller，优先采用手动覆盖
        if let manual = manualControllerURL?.trimmingCharacters(in: .whitespacesAndNewlines), !manual.isEmpty {
            let normalized = manual.hasPrefix("http://") || manual.hasPrefix("https://") ? manual : "http://\(manual)"
            return ClashVergeDiscovery(
                mixedPort: mixedPort,
                unixSocketPath: nil,
                httpControllerURL: normalized,
                secret: manualSecret ?? (clashMap["secret"]?.isEmpty == false ? clashMap["secret"] : nil),
                sourceDescription: "手动 HTTP 控制器 (\(normalized))"
            )
        }

        // 优先检查 Clash Verge Rev 常见的 Unix Domain Socket 路径：
        // 1) Service Mode（root 服务托管核心）：/var/run/clash-verge-service/users/<uid>/verge-mihomo.sock
        // 2) 普通/Sidecar 模式：clash-verge.yaml 中的 external-controller-unix
        // 3) 兼容旧版或临时目录路径：/tmp/verge/verge-mihomo.sock 与 $TMPDIR/verge-mihomo.sock
        let uid = getuid()
        let serviceSockPath = "/var/run/clash-verge-service/users/\(uid)/verge-mihomo.sock"
        let yamlSockPath = clashMap["external-controller-unix"] ?? ""
        let tmpVergeSock = "/tmp/verge/verge-mihomo.sock"
        let userTmpSock = (NSTemporaryDirectory() as NSString).appendingPathComponent("verge-mihomo.sock")

        let candidateSockets: [(path: String, label: String)] = [
            (serviceSockPath, "Unix Socket (Service Mode)"),
            (yamlSockPath, "Unix Socket 自动发现"),
            (tmpVergeSock, "Unix Socket (/tmp/verge)"),
            (userTmpSock, "Unix Socket (临时目录)")
        ]

        for candidate in candidateSockets where !candidate.path.isEmpty {
            if FileManager.default.fileExists(atPath: candidate.path) {
                return ClashVergeDiscovery(
                    mixedPort: mixedPort,
                    unixSocketPath: candidate.path,
                    httpControllerURL: nil,
                    secret: clashMap["secret"]?.isEmpty == false ? clashMap["secret"] : nil,
                    sourceDescription: candidate.label
                )
            }
        }

        // 其次检查 clash-verge.yaml 中是否开启了 HTTP external-controller
        if let httpCtrl = clashMap["external-controller"], !httpCtrl.isEmpty {
            let normalized = httpCtrl.hasPrefix("http://") || httpCtrl.hasPrefix("https://") ? httpCtrl : "http://\(httpCtrl)"
            return ClashVergeDiscovery(
                mixedPort: mixedPort,
                unixSocketPath: nil,
                httpControllerURL: normalized,
                secret: clashMap["secret"]?.isEmpty == false ? clashMap["secret"] : nil,
                sourceDescription: "HTTP 控制器 (\(normalized))"
            )
        }

        // 兜底检查常见默认端口
        return ClashVergeDiscovery(
            mixedPort: mixedPort,
            unixSocketPath: nil,
            httpControllerURL: "http://127.0.0.1:9097",
            secret: manualSecret,
            sourceDescription: "默认探测 (127.0.0.1:9097)"
        )
    }

    /// 检查 Clash 内核版本与在线状态
    public func fetchVersion(using discovery: ClashVergeDiscovery) async throws -> String {
        let data = try await sendRequest(method: "GET", path: "/version", body: nil, discovery: discovery)
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let version = obj["version"] as? String else {
            throw ClashVergeError.invalidResponse("无法读取 version 字段")
        }
        return version
    }

    /// 拉取所有可切换的 Selector 代理组及节点列表
    public func fetchSelectorGroups(using discovery: ClashVergeDiscovery) async throws -> [ClashSelectorGroup] {
        let data = try await sendRequest(method: "GET", path: "/proxies", body: nil, discovery: discovery)
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let proxiesMap = root["proxies"] as? [String: [String: Any]] else {
            throw ClashVergeError.invalidResponse("无法解析 proxies 字典")
        }

        var groups: [ClashSelectorGroup] = []
        for (groupName, info) in proxiesMap {
            guard let type = info["type"] as? String, type == "Selector",
                  let allNames = info["all"] as? [String],
                  let now = info["now"] as? String else {
                continue
            }

            let items: [ClashNodeItem] = allNames.map { nodeName in
                let detail = proxiesMap[nodeName]
                let nodeType = (detail?["type"] as? String) ?? "Proxy"
                var lastDelay: Int?
                if let history = detail?["history"] as? [[String: Any]],
                   let last = history.last,
                   let delay = last["delay"] as? Int, delay > 0 {
                    lastDelay = delay
                }
                return ClashNodeItem(name: nodeName, type: nodeType, delayMs: lastDelay)
            }

            groups.append(ClashSelectorGroup(name: groupName, currentNode: now, nodes: items))
        }

        // 将非 GLOBAL 组排在前面，并按常见主组名优先排序
        groups.sort { a, b in
            let score: (String) -> Int = { name in
                let upper = name.uppercased()
                if upper == "GLOBAL" { return 100 }
                if upper == "PROXY" || name.contains("节点选择") || name.contains("手动") { return 0 }
                if upper.contains("AI") || upper.contains("OPENAI") || upper.contains("GOOGLE") { return 1 }
                return 10
            }
            let sa = score(a.name)
            let sb = score(b.name)
            if sa != sb { return sa < sb }
            return a.name.localizedCaseInsensitiveCompare(b.name) == .orderedAscending
        }
        return groups
    }

    /// 切换指定代理组当前使用的节点
    public func selectNode(group: String, nodeName: String, using discovery: ClashVergeDiscovery) async throws {
        let encodedGroup = encodePathSegment(group)
        let payload = try JSONSerialization.data(withJSONObject: ["name": nodeName])
        _ = try await sendRequest(method: "PUT", path: "/proxies/\(encodedGroup)", body: payload, discovery: discovery)
    }

    /// 对单个节点发起延迟测试（毫秒）
    public func testNodeDelay(
        nodeName: String,
        testURL: String = "https://www.gstatic.com/generate_204",
        timeoutMs: Int = 5000,
        using discovery: ClashVergeDiscovery
    ) async throws -> Int {
        let encodedName = encodePathSegment(nodeName)
        let encodedURL = testURL.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? testURL
        let path = "/proxies/\(encodedName)/delay?url=\(encodedURL)&timeout=\(timeoutMs)"
        let data = try await sendRequest(method: "GET", path: path, body: nil, discovery: discovery)
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let delay = obj["delay"] as? Int else {
            throw ClashVergeError.invalidResponse("测速未返回有效 delay")
        }
        return delay
    }

    // MARK: 底层通信层（AF_UNIX Socket HTTP 与直连 URLSession HTTP）

    public func sendRequest(
        method: String,
        path: String,
        body: Data?,
        discovery: ClashVergeDiscovery
    ) async throws -> Data {
        if let unixPath = discovery.unixSocketPath {
            return try await performUnixSocketHTTP(
                socketPath: unixPath,
                method: method,
                path: path,
                body: body,
                secret: discovery.secret
            )
        }
        guard let baseStr = discovery.httpControllerURL, let baseURL = URL(string: baseStr) else {
            throw ClashVergeError.controllerNotFound
        }
        return try await performStandardHTTP(
            baseURL: baseURL,
            method: method,
            path: path,
            body: body,
            secret: discovery.secret
        )
    }

    /// 直连本地 HTTP Controller（显式清空 connectionProxyDictionary 防止本机系统代理回环）
    private func performStandardHTTP(
        baseURL: URL,
        method: String,
        path: String,
        body: Data?,
        secret: String?
    ) async throws -> Data {
        guard let fullURL = URL(string: path, relativeTo: baseURL) else {
            throw ClashVergeError.invalidResponse("非法请求路径: \(path)")
        }
        var request = URLRequest(url: fullURL)
        request.httpMethod = method
        request.timeoutInterval = 6
        if let secret, !secret.isEmpty {
            request.setValue("Bearer \(secret)", forHTTPHeaderField: "Authorization")
        }
        if let body {
            request.httpBody = body
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }

        let config = URLSessionConfiguration.ephemeral
        config.connectionProxyDictionary = [:] // 关键：访问本地控制器绝不走系统代理
        config.timeoutIntervalForRequest = 6
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }

        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw ClashVergeError.invalidResponse("非 HTTP 响应")
        }
        guard (200...299).contains(http.statusCode) else {
            let text = String(data: data, encoding: .utf8) ?? ""
            throw ClashVergeError.httpError(http.statusCode, text)
        }
        return data
    }

    /// 通过 POSIX AF_UNIX Socket 直接发起 HTTP/1.1 请求（适配 Clash Verge Rev 默认配置）
    public func performUnixSocketHTTP(
        socketPath: String,
        method: String,
        path: String,
        body: Data?,
        secret: String?
    ) async throws -> Data {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    let data = try Self.syncUnixSocketHTTP(
                        socketPath: socketPath,
                        method: method,
                        path: path,
                        body: body,
                        secret: secret
                    )
                    continuation.resume(returning: data)
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    private static func syncUnixSocketHTTP(
        socketPath: String,
        method: String,
        path: String,
        body: Data?,
        secret: String?
    ) throws -> Data {
        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else {
            throw ClashVergeError.unixSocketConnectFailed("创建 socket 失败 (errno=\(errno))")
        }
        defer { Darwin.close(fd) }

        // 设置 6 秒收发超时，避免对端异常时线程卡死
        var tv = timeval(tv_sec: 6, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let maxLen = MemoryLayout.size(ofValue: addr.sun_path)
        let pathBytes = Array(socketPath.utf8CString)
        guard pathBytes.count <= maxLen else {
            throw ClashVergeError.unixSocketConnectFailed("Unix Socket 路径超长")
        }
        withUnsafeMutableBytes(of: &addr.sun_path) { rawBuf in
            for i in 0..<pathBytes.count {
                rawBuf[i] = UInt8(bitPattern: pathBytes[i])
            }
        }

        let connectRes = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.connect(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard connectRes == 0 else {
            throw ClashVergeError.unixSocketConnectFailed(String(cString: strerror(errno)))
        }

        // 组装标准 HTTP/1.1 请求（使用 Connection: close 确保读到 EOF 即完整响应）
        var reqHeader = "\(method) \(path) HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n"
        if let secret, !secret.isEmpty {
            reqHeader += "Authorization: Bearer \(secret)\r\n"
        }
        if let body {
            reqHeader += "Content-Type: application/json\r\nContent-Length: \(body.count)\r\n"
        }
        reqHeader += "\r\n"

        var reqData = Data(reqHeader.utf8)
        if let body {
            reqData.append(body)
        }

        // 完整发送请求字节
        try reqData.withUnsafeBytes { rawBuf in
            guard let base = rawBuf.baseAddress else { return }
            var totalSent = 0
            while totalSent < reqData.count {
                let sent = Darwin.send(fd, base.advanced(by: totalSent), reqData.count - totalSent, 0)
                if sent <= 0 {
                    throw ClashVergeError.unixSocketConnectFailed("发送请求失败 (errno=\(errno))")
                }
                totalSent += sent
            }
        }

        // 循环读取全部响应直至 EOF
        var rawResponse = Data()
        var chunk = [UInt8](repeating: 0, count: 16384)
        while true {
            let n = Darwin.recv(fd, &chunk, chunk.count, 0)
            if n > 0 {
                rawResponse.append(chunk, count: n)
            } else if n == 0 {
                break
            } else {
                throw ClashVergeError.unixSocketConnectFailed("读取响应失败 (errno=\(errno))")
            }
        }

        return try parseRawHTTPResponse(rawResponse)
    }

    /// 解析原始 HTTP/1.1 响应（支持状态码校验与 Transfer-Encoding: chunked 解码）
    public static func parseRawHTTPResponse(_ raw: Data) throws -> Data {
        let separator = Data([0x0D, 0x0A, 0x0D, 0x0A])
        guard let range = raw.range(of: separator) else {
            throw ClashVergeError.invalidResponse("响应缺少 HTTP 头分隔符")
        }
        let headerData = raw.subdata(in: 0..<range.lowerBound)
        var bodyData = raw.subdata(in: range.upperBound..<raw.count)

        guard let headerText = String(data: headerData, encoding: .utf8) ?? String(data: headerData, encoding: .isoLatin1) else {
            throw ClashVergeError.invalidResponse("无法解码响应头")
        }
        let lines = headerText.components(separatedBy: "\r\n")
        guard let statusLine = lines.first else {
            throw ClashVergeError.invalidResponse("缺少 HTTP 状态行")
        }
        let statusParts = statusLine.split(separator: " ")
        guard statusParts.count >= 2, let statusCode = Int(statusParts[1]) else {
            throw ClashVergeError.invalidResponse("非法状态行: \(statusLine)")
        }

        let isChunked = lines.dropFirst().contains { line in
            let lower = line.lowercased()
            return lower.hasPrefix("transfer-encoding:") && lower.contains("chunked")
        }
        if isChunked {
            bodyData = decodeChunkedBody(bodyData)
        }

        guard (200...299).contains(statusCode) else {
            let text = String(data: bodyData, encoding: .utf8) ?? ""
            throw ClashVergeError.httpError(statusCode, text)
        }
        return bodyData
    }

    /// 解码 HTTP/1.1 Transfer-Encoding: chunked 响应体
    public static func decodeChunkedBody(_ data: Data) -> Data {
        var result = Data()
        var index = data.startIndex
        let crlf = Data([0x0D, 0x0A])

        while index < data.endIndex {
            guard let lineEnd = data.range(of: crlf, in: index..<data.endIndex) else { break }
            let sizeLineData = data.subdata(in: index..<lineEnd.lowerBound)
            guard let sizeLine = String(data: sizeLineData, encoding: .ascii)?
                .split(separator: ";").first?
                .trimmingCharacters(in: .whitespaces),
                let chunkSize = Int(sizeLine, radix: 16) else {
                break
            }
            if chunkSize == 0 { break }
            let chunkStart = lineEnd.upperBound
            let chunkEnd = chunkStart + chunkSize
            guard chunkEnd <= data.endIndex else {
                result.append(data.subdata(in: chunkStart..<data.endIndex))
                break
            }
            result.append(data.subdata(in: chunkStart..<chunkEnd))
            index = min(data.endIndex, chunkEnd + 2) // 跳过 chunk 后的 \r\n
        }
        return result
    }

    private func encodePathSegment(_ segment: String) -> String {
        var allowed = CharacterSet.urlPathAllowed
        allowed.remove(charactersIn: "/?&=#")
        return segment.addingPercentEncoding(withAllowedCharacters: allowed) ?? segment
    }
}
