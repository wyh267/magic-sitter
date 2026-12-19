import Foundation
import Network
import Darwin

/// 混合代理桥的上游目标配置
public enum BridgeUpstream: Equatable, Sendable {
    case socks5(host: String, port: Int, username: String?, password: String?)
    case http(host: String, port: Int, username: String?, password: String?)
}

/// 混合代理桥实时统计快照
public struct BridgeStats: Equatable, Sendable {
    public var activeConnections: Int = 0
    public var bytesSent: UInt64 = 0
    public var bytesReceived: UInt64 = 0
    public var lastTargetHost: String?

    public init(
        activeConnections: Int = 0,
        bytesSent: UInt64 = 0,
        bytesReceived: UInt64 = 0,
        lastTargetHost: String? = nil
    ) {
        self.activeConnections = activeConnections
        self.bytesSent = bytesSent
        self.bytesReceived = bytesReceived
        self.lastTargetHost = lastTargetHost
    }
}

/// 混合代理桥错误定义
public enum LocalBridgeError: LocalizedError {
    case invalidPort(Int)
    case listenerFailed(String)
    case protocolError(String)
    case upstreamFailed(String)

    public var errorDescription: String? {
        switch self {
        case let .invalidPort(port): return "无效的本地监听端口: \(port)"
        case let .listenerFailed(msg): return "本地混合代理桥启动失败: \(msg)"
        case let .protocolError(msg): return "代理协议解析失败: \(msg)"
        case let .upstreamFailed(msg): return "上游代理连接失败: \(msg)"
        }
    }
}

/// 纯 Swift 本地混合代理桥（仅监听 127.0.0.1，单端口同时支持 HTTP/HTTPS CONNECT 与 SOCKS5）
/// 作用：
/// 1. 将 ssh -D 仅提供的 SOCKS5 转为同时支持 HTTP_PROXY / HTTPS_PROXY / ALL_PROXY 的混合端口
/// 2. 向上游自动注入认证凭证，本地暴露免密端口，规避 Electron --proxy-server 不支持密码及 ps aux 泄密
/// 3. 向上游 SOCKS5 强制使用 ATYP=0x03 远端域名解析，避免本地 DNS 污染
public final class LocalMixedProxyBridge: @unchecked Sendable {
    public let requestedPort: Int
    public let upstream: BridgeUpstream

    private let queue: DispatchQueue
    private let statsLock = NSLock()
    private var listener: NWListener?
    private var sessions: [UUID: MixedProxySession] = [:]
    private var stats = BridgeStats()
    private var _listeningPort: Int = 0
    private let onStatsChange: ((BridgeStats) -> Void)?

    public var listeningPort: Int {
        statsLock.lock()
        defer { statsLock.unlock() }
        return _listeningPort
    }

    public var currentStats: BridgeStats {
        statsLock.lock()
        defer { statsLock.unlock() }
        return stats
    }

    public init(
        localPort: Int,
        upstream: BridgeUpstream,
        onStatsChange: ((BridgeStats) -> Void)? = nil
    ) {
        self.requestedPort = localPort
        self.upstream = upstream
        self.onStatsChange = onStatsChange
        self.queue = DispatchQueue(label: "com.magic.bridge.\(localPort).\(UUID().uuidString.prefix(6))")
    }

    /// 启动本地 127.0.0.1 混合代理监听
    public func start() async throws {
        guard requestedPort == 0 || (1...65535).contains(requestedPort) else {
            throw LocalBridgeError.invalidPort(requestedPort)
        }

        let params = NWParameters.tcp
        params.allowLocalEndpointReuse = true
        if requestedPort > 0, let nwPort = NWEndpoint.Port(rawValue: UInt16(requestedPort)) {
            params.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: nwPort)
        } else {
            params.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        }

        let newListener = try NWListener(using: params)
        self.listener = newListener

        newListener.newConnectionHandler = { [weak self] connection in
            self?.handleNewConnection(connection)
        }

        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            var resumed = false
            let resumeOnce: (Result<Void, Error>) -> Void = { result in
                guard !resumed else { return }
                resumed = true
                switch result {
                case .success: continuation.resume()
                case let .failure(err): continuation.resume(throwing: err)
                }
            }

            newListener.stateUpdateHandler = { [weak self] state in
                switch state {
                case .ready:
                    if let port = newListener.port?.rawValue {
                        self?.setListeningPort(Int(port))
                    }
                    resumeOnce(.success(()))
                case let .failed(err):
                    resumeOnce(.failure(LocalBridgeError.listenerFailed(err.localizedDescription)))
                case .cancelled:
                    resumeOnce(.failure(LocalBridgeError.listenerFailed("监听已取消")))
                default:
                    break
                }
            }

            newListener.start(queue: self.queue)
        }
    }

    /// 停止监听并优雅关闭所有活跃会话
    public func stop() {
        queue.sync {
            listener?.stateUpdateHandler = nil
            listener?.newConnectionHandler = nil
            listener?.cancel()
            listener = nil

            let active = Array(sessions.values)
            sessions.removeAll()
            for session in active {
                session.close()
            }
        }
        statsLock.lock()
        _listeningPort = 0
        stats.activeConnections = 0
        let snapshot = stats
        statsLock.unlock()
        onStatsChange?(snapshot)
    }

    private func setListeningPort(_ port: Int) {
        statsLock.lock()
        _listeningPort = port
        statsLock.unlock()
    }

    private func handleNewConnection(_ clientConn: NWConnection) {
        let sessionId = UUID()
        let session = MixedProxySession(
            id: sessionId,
            client: clientConn,
            upstream: upstream,
            queue: queue,
            onTargetResolved: { [weak self] host in
                self?.recordTarget(host)
            },
            onTraffic: { [weak self] sent, received in
                self?.recordTraffic(sent: sent, received: received)
            },
            onClosed: { [weak self] id in
                self?.removeSession(id)
            }
        )
        sessions[sessionId] = session
        updateActiveConnections(sessions.count)
        session.start()
    }

    private func removeSession(_ id: UUID) {
        sessions.removeValue(forKey: id)
        updateActiveConnections(sessions.count)
    }

    private func updateActiveConnections(_ count: Int) {
        statsLock.lock()
        stats.activeConnections = count
        let snapshot = stats
        statsLock.unlock()
        onStatsChange?(snapshot)
    }

    private func recordTarget(_ host: String) {
        statsLock.lock()
        stats.lastTargetHost = host
        let snapshot = stats
        statsLock.unlock()
        onStatsChange?(snapshot)
    }

    private func recordTraffic(sent: UInt64, received: UInt64) {
        statsLock.lock()
        stats.bytesSent += sent
        stats.bytesReceived += received
        let snapshot = stats
        statsLock.unlock()
        onStatsChange?(snapshot)
    }
}

// MARK: - 单连接会话处理（支持 SOCKS5 与 HTTP CONNECT / Plain HTTP）

private final class MixedProxySession: @unchecked Sendable {
    let id: UUID
    private let client: NWConnection
    private let upstreamConfig: BridgeUpstream
    private let queue: DispatchQueue
    private let onTargetResolved: (String) -> Void
    private let onTraffic: (UInt64, UInt64) -> Void
    private let onClosed: (UUID) -> Void

    private var upstreamConn: NWConnection?
    private var clientBuffer = Data()
    private var upstreamBuffer = Data()
    private var isClosed = false

    init(
        id: UUID,
        client: NWConnection,
        upstream: BridgeUpstream,
        queue: DispatchQueue,
        onTargetResolved: @escaping (String) -> Void,
        onTraffic: @escaping (UInt64, UInt64) -> Void,
        onClosed: @escaping (UUID) -> Void
    ) {
        self.id = id
        self.client = client
        self.upstreamConfig = upstream
        self.queue = queue
        self.onTargetResolved = onTargetResolved
        self.onTraffic = onTraffic
        self.onClosed = onClosed
    }

    func start() {
        client.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready:
                self.detectProtocol()
            case .failed, .cancelled:
                self.close()
            default:
                break
            }
        }
        client.start(queue: queue)
    }

    func close() {
        guard !isClosed else { return }
        isClosed = true
        client.stateUpdateHandler = nil
        client.cancel()
        upstreamConn?.stateUpdateHandler = nil
        upstreamConn?.cancel()
        upstreamConn = nil
        onClosed(id)
    }

    /// 读取首字节自动判断客户端协议（0x05 为 SOCKS5，其余为 HTTP 代理）
    private func detectProtocol() {
        readClientAtLeast(1) { [weak self] in
            guard let self, !self.isClosed, let firstByte = self.clientBuffer.first else { return }
            if firstByte == 0x05 {
                self.handleLocalSocks5Greeting()
            } else {
                self.handleLocalHTTPRequest()
            }
        }
    }

    // MARK: 本地 SOCKS5 协议处理

    private func handleLocalSocks5Greeting() {
        readClientAtLeast(2) { [weak self] in
            guard let self, !self.isClosed else { return }
            let nMethods = Int(self.clientBuffer[1])
            self.readClientAtLeast(2 + nMethods) { [weak self] in
                guard let self, !self.isClosed else { return }
                self.consumeClient(2 + nMethods)
                // 本地 127.0.0.1 固定返回免认证 (0x00)
                self.send(Data([0x05, 0x00]), on: self.client) { [weak self] ok in
                    guard let self, ok else { self?.close(); return }
                    self.handleLocalSocks5Request()
                }
            }
        }
    }

    private func handleLocalSocks5Request() {
        readClientAtLeast(4) { [weak self] in
            guard let self, !self.isClosed else { return }
            let version = self.clientBuffer[0]
            let command = self.clientBuffer[1]
            let atyp = self.clientBuffer[3]

            guard version == 0x05, command == 0x01 else {
                // 仅支持 TCP CONNECT
                self.send(Data([0x05, 0x07, 0x00, 0x01, 0, 0, 0, 0, 0, 0]), on: self.client) { _ in
                    self.close()
                }
                return
            }

            switch atyp {
            case 0x01: // IPv4 (4 + 4 + 2 = 10 bytes)
                self.readClientAtLeast(10) { [weak self] in
                    guard let self, !self.isClosed else { return }
                    let ip = "\(self.clientBuffer[4]).\(self.clientBuffer[5]).\(self.clientBuffer[6]).\(self.clientBuffer[7])"
                    let port = (UInt16(self.clientBuffer[8]) << 8) | UInt16(self.clientBuffer[9])
                    self.consumeClient(10)
                    self.connectAndTunnel(targetHost: ip, targetPort: port, localIsSocks5: true, plainHTTPRewrite: nil)
                }
            case 0x03: // 域名 (4 + 1 + len + 2)
                self.readClientAtLeast(5) { [weak self] in
                    guard let self, !self.isClosed else { return }
                    let hostLen = Int(self.clientBuffer[4])
                    let totalLen = 5 + hostLen + 2
                    self.readClientAtLeast(totalLen) { [weak self] in
                        guard let self, !self.isClosed else { return }
                        let hostData = self.clientBuffer.subdata(in: 5..<(5 + hostLen))
                        guard let host = String(data: hostData, encoding: .utf8) else {
                            self.close()
                            return
                        }
                        let port = (UInt16(self.clientBuffer[5 + hostLen]) << 8) | UInt16(self.clientBuffer[5 + hostLen + 1])
                        self.consumeClient(totalLen)
                        self.connectAndTunnel(targetHost: host, targetPort: port, localIsSocks5: true, plainHTTPRewrite: nil)
                    }
                }
            case 0x04: // IPv6 (4 + 16 + 2 = 22 bytes)
                self.readClientAtLeast(22) { [weak self] in
                    guard let self, !self.isClosed else { return }
                    let addrBytes = [UInt8](self.clientBuffer.subdata(in: 4..<20))
                    var in6 = in6_addr()
                    memcpy(&in6, addrBytes, 16)
                    var strBuf = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
                    inet_ntop(AF_INET6, &in6, &strBuf, socklen_t(INET6_ADDRSTRLEN))
                    let ip6 = String(cString: strBuf)
                    let port = (UInt16(self.clientBuffer[20]) << 8) | UInt16(self.clientBuffer[21])
                    self.consumeClient(22)
                    self.connectAndTunnel(targetHost: ip6, targetPort: port, localIsSocks5: true, plainHTTPRewrite: nil)
                }
            default:
                self.send(Data([0x05, 0x08, 0x00, 0x01, 0, 0, 0, 0, 0, 0]), on: self.client) { _ in
                    self.close()
                }
            }
        }
    }

    // MARK: 本地 HTTP 代理处理（CONNECT + 明文 HTTP）

    private func handleLocalHTTPRequest() {
        let delimiter = Data([0x0D, 0x0A, 0x0D, 0x0A]) // \r\n\r\n
        readClientUntil(delimiter: delimiter, maxBytes: 65536) { [weak self] headerRange in
            guard let self, !self.isClosed else { return }
            let headerLen = headerRange.upperBound - self.clientBuffer.startIndex
            let headerData = Data(self.clientBuffer.prefix(headerLen))
            self.consumeClient(headerLen)

            guard let headerStr = String(data: headerData, encoding: .utf8) ?? String(data: headerData, encoding: .isoLatin1) else {
                self.close()
                return
            }

            let lines = headerStr.components(separatedBy: "\r\n")
            guard let requestLine = lines.first else {
                self.close()
                return
            }
            let parts = requestLine.split(separator: " ", maxSplits: 2)
            guard parts.count >= 2 else {
                self.close()
                return
            }
            let method = String(parts[0]).uppercased()
            let rawTarget = String(parts[1])
            let httpVersion = parts.count >= 3 ? String(parts[2]) : "HTTP/1.1"

            if method == "CONNECT" {
                guard let (host, port) = Self.parseHostPort(rawTarget, defaultPort: 443) else {
                    self.close()
                    return
                }
                self.connectAndTunnel(targetHost: host, targetPort: port, localIsSocks5: false, plainHTTPRewrite: nil)
            } else {
                // 明文 HTTP 代理请求（如 GET http://example.com/path HTTP/1.1）
                guard let url = URL(string: rawTarget), let host = url.host else {
                    self.close()
                    return
                }
                let port = UInt16(url.port ?? 80)

                switch self.upstreamConfig {
                case let .http(_, _, username, password):
                    // 上游也是 HTTP 代理：直接透传完整请求并注入上游 Proxy-Authorization
                    let forwarded = Self.injectProxyAuthIntoHTTPHeader(
                        originalLines: lines,
                        username: username,
                        password: password
                    )
                    self.forwardPlainHTTPToHTTPUpstream(targetHost: host, headerData: forwarded)
                case .socks5:
                    // 上游是 SOCKS5：通过 SOCKS5 连目标站点后，将请求行改写为相对路径
                    let relativePath = Self.extractRelativePath(from: url)
                    let rewritten = Self.rewriteProxyHTTPToOriginHeader(
                        method: method,
                        relativePath: relativePath,
                        httpVersion: httpVersion,
                        originalLines: lines,
                        defaultHostHeader: url.port != nil ? "\(host):\(port)" : host
                    )
                    self.connectAndTunnel(targetHost: host, targetPort: port, localIsSocks5: false, plainHTTPRewrite: rewritten)
                }
            }
        }
    }

    // MARK: 上游建连与握手

    private func openUpstreamConnection(readyHandler: @escaping (NWConnection) -> Void) {
        let upHost: String
        let upPort: Int
        switch upstreamConfig {
        case let .socks5(host, port, _, _):
            upHost = host
            upPort = port
        case let .http(host, port, _, _):
            upHost = host
            upPort = port
        }

        guard let nwPort = NWEndpoint.Port(rawValue: UInt16(upPort)) else {
            close()
            return
        }

        let conn = NWConnection(host: NWEndpoint.Host(upHost), port: nwPort, using: .tcp)
        self.upstreamConn = conn
        conn.stateUpdateHandler = { [weak self] state in
            guard let self, !self.isClosed else { return }
            switch state {
            case .ready:
                readyHandler(conn)
            case .failed, .cancelled:
                self.close()
            default:
                break
            }
        }
        conn.start(queue: queue)
    }

    private func forwardPlainHTTPToHTTPUpstream(targetHost: String, headerData: Data) {
        onTargetResolved(targetHost)
        openUpstreamConnection { [weak self] upConn in
            guard let self, !self.isClosed else { return }
            var payload = headerData
            if !self.clientBuffer.isEmpty {
                payload.append(self.clientBuffer)
                self.clientBuffer.removeAll()
            }
            self.send(payload, on: upConn) { [weak self] ok in
                guard let self, ok else { self?.close(); return }
                self.onTraffic(UInt64(payload.count), 0)
                self.startBidirectionalRelay(upConn: upConn)
            }
        }
    }

    private func connectAndTunnel(
        targetHost: String,
        targetPort: UInt16,
        localIsSocks5: Bool,
        plainHTTPRewrite: Data?
    ) {
        onTargetResolved(targetHost)
        openUpstreamConnection { [weak self] upConn in
            guard let self, !self.isClosed else { return }
            switch self.upstreamConfig {
            case let .socks5(_, _, username, password):
                self.performUpstreamSocks5Handshake(
                    upConn: upConn,
                    targetHost: targetHost,
                    targetPort: targetPort,
                    username: username,
                    password: password
                ) { [weak self] success in
                    guard let self, !self.isClosed else { return }
                    guard success else {
                        self.sendLocalFailureAndClose(localIsSocks5: localIsSocks5)
                        return
                    }
                    self.completeTunnelSetup(upConn: upConn, localIsSocks5: localIsSocks5, plainHTTPRewrite: plainHTTPRewrite)
                }

            case let .http(_, _, username, password):
                self.performUpstreamHTTPConnect(
                    upConn: upConn,
                    targetHost: targetHost,
                    targetPort: targetPort,
                    username: username,
                    password: password
                ) { [weak self] success in
                    guard let self, !self.isClosed else { return }
                    guard success else {
                        self.sendLocalFailureAndClose(localIsSocks5: localIsSocks5)
                        return
                    }
                    self.completeTunnelSetup(upConn: upConn, localIsSocks5: localIsSocks5, plainHTTPRewrite: plainHTTPRewrite)
                }
            }
        }
    }

    private func completeTunnelSetup(upConn: NWConnection, localIsSocks5: Bool, plainHTTPRewrite: Data?) {
        if let rewritten = plainHTTPRewrite {
            // 明文 HTTP 经 SOCKS5 转发：无需向客户端回复 200 Connection Established，直接发送改写后的 HTTP 请求
            var payload = rewritten
            if !clientBuffer.isEmpty {
                payload.append(clientBuffer)
                clientBuffer.removeAll()
            }
            send(payload, on: upConn) { [weak self] ok in
                guard let self, ok else { self?.close(); return }
                self.onTraffic(UInt64(payload.count), 0)
                self.startBidirectionalRelay(upConn: upConn)
            }
            return
        }

        let response: Data = localIsSocks5
            ? Data([0x05, 0x00, 0x00, 0x01, 0, 0, 0, 0, 0, 0])
            : Data("HTTP/1.1 200 Connection Established\r\n\r\n".utf8)

        send(response, on: client) { [weak self] ok in
            guard let self, ok else { self?.close(); return }
            self.startBidirectionalRelay(upConn: upConn)
        }
    }

    private func sendLocalFailureAndClose(localIsSocks5: Bool) {
        let response: Data = localIsSocks5
            ? Data([0x05, 0x01, 0x00, 0x01, 0, 0, 0, 0, 0, 0])
            : Data("HTTP/1.1 502 Bad Gateway\r\nContent-Length: 0\r\n\r\n".utf8)
        send(response, on: client) { [weak self] _ in
            self?.close()
        }
    }

    // MARK: 上游 SOCKS5 握手（支持 RFC 1929 认证 + ATYP=0x03 远端域名解析）

    private func performUpstreamSocks5Handshake(
        upConn: NWConnection,
        targetHost: String,
        targetPort: UInt16,
        username: String?,
        password: String?,
        completion: @escaping (Bool) -> Void
    ) {
        let hasAuth = !(username ?? "").isEmpty
        let greeting: Data = hasAuth ? Data([0x05, 0x02, 0x00, 0x02]) : Data([0x05, 0x01, 0x00])

        send(greeting, on: upConn) { [weak self] ok in
            guard let self, ok else { completion(false); return }
            self.readUpstreamAtLeast(2, on: upConn) { [weak self] in
                guard let self, !self.isClosed else { completion(false); return }
                let ver = self.upstreamBuffer[0]
                let chosen = self.upstreamBuffer[1]
                self.consumeUpstream(2)
                guard ver == 0x05 else { completion(false); return }

                if chosen == 0x00 {
                    self.sendUpstreamSocks5Connect(upConn: upConn, host: targetHost, port: targetPort, completion: completion)
                } else if chosen == 0x02, let u = username {
                    let p = password ?? ""
                    let uBytes = [UInt8](u.utf8)
                    let pBytes = [UInt8](p.utf8)
                    guard uBytes.count <= 255, pBytes.count <= 255 else { completion(false); return }
                    var authReq = Data([0x01, UInt8(uBytes.count)])
                    authReq.append(contentsOf: uBytes)
                    authReq.append(UInt8(pBytes.count))
                    authReq.append(contentsOf: pBytes)
                    self.send(authReq, on: upConn) { [weak self] ok in
                        guard let self, ok else { completion(false); return }
                        self.readUpstreamAtLeast(2, on: upConn) { [weak self] in
                            guard let self, !self.isClosed else { completion(false); return }
                            let authStatus = self.upstreamBuffer[1]
                            self.consumeUpstream(2)
                            guard authStatus == 0x00 else { completion(false); return }
                            self.sendUpstreamSocks5Connect(upConn: upConn, host: targetHost, port: targetPort, completion: completion)
                        }
                    }
                } else {
                    completion(false)
                }
            }
        }
    }

    private func sendUpstreamSocks5Connect(
        upConn: NWConnection,
        host: String,
        port: UInt16,
        completion: @escaping (Bool) -> Void
    ) {
        var req = Data([0x05, 0x01, 0x00])

        // 若是字面量 IPv4/IPv6 则发对应地址类型；域名强制发 ATYP=0x03 交给远端解析防止本地 DNS 污染
        var ipv4 = in_addr()
        var ipv6 = in6_addr()
        if inet_pton(AF_INET, host, &ipv4) == 1 {
            req.append(0x01)
            withUnsafeBytes(of: ipv4) { req.append(contentsOf: $0) }
        } else if inet_pton(AF_INET6, host, &ipv6) == 1 {
            req.append(0x04)
            withUnsafeBytes(of: ipv6) { req.append(contentsOf: $0) }
        } else {
            let domainBytes = [UInt8](host.utf8)
            guard domainBytes.count <= 255 else { completion(false); return }
            req.append(0x03)
            req.append(UInt8(domainBytes.count))
            req.append(contentsOf: domainBytes)
        }
        req.append(UInt8(port >> 8))
        req.append(UInt8(port & 0xFF))

        send(req, on: upConn) { [weak self] ok in
            guard let self, ok else { completion(false); return }
            self.readUpstreamAtLeast(4, on: upConn) { [weak self] in
                guard let self, !self.isClosed else { completion(false); return }
                let ver = self.upstreamBuffer[0]
                let rep = self.upstreamBuffer[1]
                let atyp = self.upstreamBuffer[3]
                guard ver == 0x05, rep == 0x00 else { completion(false); return }

                switch atyp {
                case 0x01:
                    self.readUpstreamAtLeast(10, on: upConn) { [weak self] in
                        self?.consumeUpstream(10)
                        completion(true)
                    }
                case 0x04:
                    self.readUpstreamAtLeast(22, on: upConn) { [weak self] in
                        self?.consumeUpstream(22)
                        completion(true)
                    }
                case 0x03:
                    self.readUpstreamAtLeast(5, on: upConn) { [weak self] in
                        guard let self else { completion(false); return }
                        let len = Int(self.upstreamBuffer[4])
                        self.readUpstreamAtLeast(5 + len + 2, on: upConn) { [weak self] in
                            self?.consumeUpstream(5 + len + 2)
                            completion(true)
                        }
                    }
                default:
                    completion(false)
                }
            }
        }
    }

    // MARK: 上游 HTTP CONNECT 握手（支持 Basic Auth）

    private func performUpstreamHTTPConnect(
        upConn: NWConnection,
        targetHost: String,
        targetPort: UInt16,
        username: String?,
        password: String?,
        completion: @escaping (Bool) -> Void
    ) {
        let hostPort = targetHost.contains(":") ? "[\(targetHost)]:\(targetPort)" : "\(targetHost):\(targetPort)"
        var req = "CONNECT \(hostPort) HTTP/1.1\r\nHost: \(hostPort)\r\n"
        if let username, !username.isEmpty {
            let token = Data("\(username):\(password ?? "")".utf8).base64EncodedString()
            req += "Proxy-Authorization: Basic \(token)\r\n"
        }
        req += "\r\n"

        send(Data(req.utf8), on: upConn) { [weak self] ok in
            guard let self, ok else { completion(false); return }
            let delimiter = Data([0x0D, 0x0A, 0x0D, 0x0A])
            self.readUpstreamUntil(delimiter: delimiter, on: upConn, maxBytes: 16384) { [weak self] range in
                guard let self, !self.isClosed else { completion(false); return }
                let headerLen = range.upperBound - self.upstreamBuffer.startIndex
                let headerData = Data(self.upstreamBuffer.prefix(headerLen))
                self.consumeUpstream(headerLen)
                let headerStr = String(data: headerData, encoding: .isoLatin1) ?? ""
                let firstLine = headerStr.components(separatedBy: "\r\n").first ?? ""
                let okStatus = firstLine.contains(" 200")
                completion(okStatus)
            }
        }
    }

    // MARK: 双向全双工 TCP 转发

    private func startBidirectionalRelay(upConn: NWConnection) {
        // 先冲刷握手期间已缓存的粘包余量数据
        if !clientBuffer.isEmpty {
            let pending = clientBuffer
            clientBuffer.removeAll()
            send(pending, on: upConn) { [weak self] ok in
                guard let self, ok else { self?.close(); return }
                self.onTraffic(UInt64(pending.count), 0)
                self.pumpClientToUpstream(upConn: upConn)
            }
        } else {
            pumpClientToUpstream(upConn: upConn)
        }

        if !upstreamBuffer.isEmpty {
            let pending = upstreamBuffer
            upstreamBuffer.removeAll()
            send(pending, on: client) { [weak self] ok in
                guard let self, ok else { self?.close(); return }
                self.onTraffic(0, UInt64(pending.count))
                self.pumpUpstreamToClient(upConn: upConn)
            }
        } else {
            pumpUpstreamToClient(upConn: upConn)
        }
    }

    private func pumpClientToUpstream(upConn: NWConnection) {
        guard !isClosed else { return }
        client.receive(minimumIncompleteLength: 1, maximumLength: 32768) { [weak self] data, _, isComplete, error in
            guard let self, !self.isClosed else { return }
            if let data, !data.isEmpty {
                self.send(data, on: upConn) { [weak self] ok in
                    guard let self, ok else { self?.close(); return }
                    self.onTraffic(UInt64(data.count), 0)
                    if isComplete || error != nil {
                        self.close()
                    } else {
                        self.pumpClientToUpstream(upConn: upConn)
                    }
                }
            } else {
                self.close()
            }
        }
    }

    private func pumpUpstreamToClient(upConn: NWConnection) {
        guard !isClosed else { return }
        upConn.receive(minimumIncompleteLength: 1, maximumLength: 32768) { [weak self] data, _, isComplete, error in
            guard let self, !self.isClosed else { return }
            if let data, !data.isEmpty {
                self.send(data, on: self.client) { [weak self] ok in
                    guard let self, ok else { self?.close(); return }
                    self.onTraffic(0, UInt64(data.count))
                    if isComplete || error != nil {
                        self.close()
                    } else {
                        self.pumpUpstreamToClient(upConn: upConn)
                    }
                }
            } else {
                self.close()
            }
        }
    }

    // MARK: 底层缓冲读/写辅助

    /// 消费缓冲前 count 字节并确保剩余 Data 的 startIndex 归零，杜绝 Swift Data 切片下标陷阱
    private func consumeClient(_ count: Int) {
        clientBuffer = Data(clientBuffer.dropFirst(count))
    }

    private func consumeUpstream(_ count: Int) {
        upstreamBuffer = Data(upstreamBuffer.dropFirst(count))
    }

    private func readClientAtLeast(_ count: Int, completion: @escaping () -> Void) {
        if clientBuffer.count >= count {
            completion()
            return
        }
        client.receive(minimumIncompleteLength: 1, maximumLength: 16384) { [weak self] data, _, isComplete, error in
            guard let self, !self.isClosed else { return }
            if let data, !data.isEmpty {
                self.clientBuffer.append(data)
                if self.clientBuffer.count >= count {
                    completion()
                } else if isComplete || error != nil {
                    self.close()
                } else {
                    self.readClientAtLeast(count, completion: completion)
                }
            } else {
                self.close()
            }
        }
    }

    private func readClientUntil(delimiter: Data, maxBytes: Int, completion: @escaping (Range<Data.Index>) -> Void) {
        if let range = clientBuffer.range(of: delimiter) {
            completion(range)
            return
        }
        guard clientBuffer.count < maxBytes else { close(); return }
        client.receive(minimumIncompleteLength: 1, maximumLength: 16384) { [weak self] data, _, isComplete, error in
            guard let self, !self.isClosed else { return }
            if let data, !data.isEmpty {
                self.clientBuffer.append(data)
                if let range = self.clientBuffer.range(of: delimiter) {
                    completion(range)
                } else if isComplete || error != nil {
                    self.close()
                } else {
                    self.readClientUntil(delimiter: delimiter, maxBytes: maxBytes, completion: completion)
                }
            } else {
                self.close()
            }
        }
    }

    private func readUpstreamAtLeast(_ count: Int, on conn: NWConnection, completion: @escaping () -> Void) {
        if upstreamBuffer.count >= count {
            completion()
            return
        }
        conn.receive(minimumIncompleteLength: 1, maximumLength: 16384) { [weak self] data, _, isComplete, error in
            guard let self, !self.isClosed else { return }
            if let data, !data.isEmpty {
                self.upstreamBuffer.append(data)
                if self.upstreamBuffer.count >= count {
                    completion()
                } else if isComplete || error != nil {
                    self.close()
                } else {
                    self.readUpstreamAtLeast(count, on: conn, completion: completion)
                }
            } else {
                self.close()
            }
        }
    }

    private func readUpstreamUntil(delimiter: Data, on conn: NWConnection, maxBytes: Int, completion: @escaping (Range<Data.Index>) -> Void) {
        if let range = upstreamBuffer.range(of: delimiter) {
            completion(range)
            return
        }
        guard upstreamBuffer.count < maxBytes else { close(); return }
        conn.receive(minimumIncompleteLength: 1, maximumLength: 16384) { [weak self] data, _, isComplete, error in
            guard let self, !self.isClosed else { return }
            if let data, !data.isEmpty {
                self.upstreamBuffer.append(data)
                if let range = self.upstreamBuffer.range(of: delimiter) {
                    completion(range)
                } else if isComplete || error != nil {
                    self.close()
                } else {
                    self.readUpstreamUntil(delimiter: delimiter, on: conn, maxBytes: maxBytes, completion: completion)
                }
            } else {
                self.close()
            }
        }
    }

    private func send(_ data: Data, on conn: NWConnection, completion: @escaping (Bool) -> Void) {
        conn.send(content: data, completion: .contentProcessed { error in
            completion(error == nil)
        })
    }

    // MARK: HTTP 解析与头改写工具

    static func parseHostPort(_ raw: String, defaultPort: UInt16) -> (String, UInt16)? {
        if raw.hasPrefix("[") {
            guard let closeIdx = raw.firstIndex(of: "]") else { return nil }
            let host = String(raw[raw.index(after: raw.startIndex)..<closeIdx])
            let afterBracket = raw[raw.index(after: closeIdx)...]
            if afterBracket.hasPrefix(":"), let port = UInt16(afterBracket.dropFirst()) {
                return (host, port)
            }
            return (host, defaultPort)
        }
        if let colon = raw.lastIndex(of: ":") {
            let host = String(raw[..<colon])
            let portStr = String(raw[raw.index(after: colon)...])
            if let port = UInt16(portStr) {
                return (host, port)
            }
        }
        return raw.isEmpty ? nil : (raw, defaultPort)
    }

    private static func extractRelativePath(from url: URL) -> String {
        var path = url.path.isEmpty ? "/" : url.path
        if let query = url.query, !query.isEmpty {
            path += "?\(query)"
        }
        return path
    }

    private static func injectProxyAuthIntoHTTPHeader(
        originalLines: [String],
        username: String?,
        password: String?
    ) -> Data {
        var filtered = originalLines.filter { line in
            !line.isEmpty && !line.lowercased().hasPrefix("proxy-authorization:")
        }
        if let username, !username.isEmpty {
            let token = Data("\(username):\(password ?? "")".utf8).base64EncodedString()
            filtered.append("Proxy-Authorization: Basic \(token)")
        }
        return Data((filtered.joined(separator: "\r\n") + "\r\n\r\n").utf8)
    }

    private static func rewriteProxyHTTPToOriginHeader(
        method: String,
        relativePath: String,
        httpVersion: String,
        originalLines: [String],
        defaultHostHeader: String
    ) -> Data {
        var out: [String] = ["\(method) \(relativePath) \(httpVersion)"]
        var hasHost = false
        for line in originalLines.dropFirst() where !line.isEmpty {
            let lower = line.lowercased()
            if lower.hasPrefix("proxy-connection:") || lower.hasPrefix("proxy-authorization:") {
                continue
            }
            if lower.hasPrefix("host:") {
                hasHost = true
            }
            out.append(line)
        }
        if !hasHost {
            out.append("Host: \(defaultHostHeader)")
        }
        return Data((out.joined(separator: "\r\n") + "\r\n\r\n").utf8)
    }
}
