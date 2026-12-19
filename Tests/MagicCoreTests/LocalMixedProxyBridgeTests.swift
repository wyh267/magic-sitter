import XCTest
import Network
import Darwin
@testable import MagicCore

final class LocalMixedProxyBridgeTests: XCTestCase {
    /// 端到端测试 1：本地 HTTP CONNECT 客户端 -> LocalMixedProxyBridge -> 带 RFC 1929 认证的 SOCKS5 上游 -> 回声目标
    /// 同时验证桥接层向 SOCKS5 上游发送了 ATYP=0x03 远端域名解析 + 正确认证凭证
    func testHTTPConnectClientThroughAuthenticatedSocks5Upstream() async throws {
        // 1. 拉起一个模拟带认证的 SOCKS5 上游服务器（同时充当最终回声终点）
        let (mockSocksPort, listener, recorded) = try await startMockAuthSocks5Server(expectedUser: "alice", expectedPass: "s3cr3t")
        defer { listener.cancel() }

        // 2. 启动纯 Swift 本地混合代理桥（端口 0 自动分配）
        let bridge = LocalMixedProxyBridge(
            localPort: 0,
            upstream: .socks5(host: "127.0.0.1", port: mockSocksPort, username: "alice", password: "s3cr3t")
        )
        try await bridge.start()
        defer { bridge.stop() }
        XCTAssertGreaterThan(bridge.listeningPort, 0)

        // 3. 模拟本地客户端通过 HTTP CONNECT 发送域名目标（不带任何代理密码！）
        let reply = try await sendTCPExchange(
            host: "127.0.0.1",
            port: bridge.listeningPort,
            handshake: Data("CONNECT api.openai.com:443 HTTP/1.1\r\nHost: api.openai.com:443\r\n\r\n".utf8),
            expectedPrefix: "HTTP/1.1 200",
            payloadAfterTunnel: Data("PING-OPENAI".utf8)
        )

        XCTAssertEqual(String(data: reply, encoding: .utf8), "ECHO:PING-OPENAI")
        XCTAssertEqual(recorded.authedUser, "alice")
        XCTAssertEqual(recorded.authedPass, "s3cr3t")
        XCTAssertEqual(recorded.requestedATYP, 0x03) // 验证确实使用远端域名解析，防本地 DNS 污染
        XCTAssertEqual(recorded.requestedHost, "api.openai.com")
        XCTAssertEqual(recorded.requestedPort, 443)
        XCTAssertEqual(bridge.currentStats.lastTargetHost, "api.openai.com")
        XCTAssertGreaterThan(bridge.currentStats.bytesSent, 0)
        XCTAssertGreaterThan(bridge.currentStats.bytesReceived, 0)
    }

    /// 端到端测试 2：本地 SOCKS5 客户端 -> LocalMixedProxyBridge -> 带 Basic Auth 的 HTTP CONNECT 上游 -> 回声目标
    func testSocks5ClientThroughAuthenticatedHTTPUpstream() async throws {
        let (mockHTTPPort, listener, recorded) = try await startMockAuthHTTPProxyServer()
        defer { listener.cancel() }

        let bridge = LocalMixedProxyBridge(
            localPort: 0,
            upstream: .http(host: "127.0.0.1", port: mockHTTPPort, username: "bob", password: "pw!")
        )
        try await bridge.start()
        defer { bridge.stop() }

        // 模拟本地 SOCKS5 客户端（免密）连接 generativelanguage.googleapis.com:443
        let reply = try await sendSocks5TCPExchange(
            port: bridge.listeningPort,
            targetDomain: "generativelanguage.googleapis.com",
            targetPort: 443,
            payload: Data("HELLO-GEMINI".utf8)
        )

        XCTAssertEqual(String(data: reply, encoding: .utf8), "HTTP-ECHO:HELLO-GEMINI")
        let expectedBasic = Data("bob:pw!".utf8).base64EncodedString()
        XCTAssertTrue(recorded.rawConnectHeader.contains("CONNECT generativelanguage.googleapis.com:443 HTTP/1.1"))
        XCTAssertTrue(recorded.rawConnectHeader.contains("Proxy-Authorization: Basic \(expectedBasic)"))
    }

    // MARK: 测试辅助 Mock 服务器与同步客户端

    private final class RecordedSocks5: @unchecked Sendable {
        var authedUser: String = ""
        var authedPass: String = ""
        var requestedATYP: UInt8 = 0
        var requestedHost: String = ""
        var requestedPort: UInt16 = 0
    }

    private final class OnceFlag: @unchecked Sendable {
        var done = false
    }

    private final class RecordedHTTP: @unchecked Sendable {
        var rawConnectHeader: String = ""
    }

    private func startMockAuthSocks5Server(expectedUser: String, expectedPass: String) async throws -> (Int, NWListener, RecordedSocks5) {
        let recorded = RecordedSocks5()
        let queue = DispatchQueue(label: "test.mock.socks5")
        let params = NWParameters.tcp
        params.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        let listener = try NWListener(using: params)

        listener.newConnectionHandler = { conn in
            conn.start(queue: queue)
            // 1. 读 greeting
            conn.receive(minimumIncompleteLength: 3, maximumLength: 64) { data, _, _, _ in
                guard let data, data.first == 0x05 else { conn.cancel(); return }
                // 要求 RFC 1929 用户名密码认证 (0x02)
                conn.send(content: Data([0x05, 0x02]), completion: .contentProcessed { _ in
                    // 2. 读 RFC 1929 auth
                    conn.receive(minimumIncompleteLength: 5, maximumLength: 256) { authData, _, _, _ in
                        guard let authData, authData.count >= 5, authData[0] == 0x01 else { conn.cancel(); return }
                        let uLen = Int(authData[1])
                        let user = String(data: authData.subdata(in: 2..<(2 + uLen)), encoding: .utf8) ?? ""
                        let pLen = Int(authData[2 + uLen])
                        let pass = String(data: authData.subdata(in: (3 + uLen)..<(3 + uLen + pLen)), encoding: .utf8) ?? ""
                        recorded.authedUser = user
                        recorded.authedPass = pass
                        let status: UInt8 = (user == expectedUser && pass == expectedPass) ? 0x00 : 0x01
                        conn.send(content: Data([0x01, status]), completion: .contentProcessed { _ in
                            guard status == 0x00 else { conn.cancel(); return }
                            // 3. 读 CONNECT 请求
                            conn.receive(minimumIncompleteLength: 7, maximumLength: 512) { reqData, _, _, _ in
                                guard let reqData, reqData.count >= 7, reqData[1] == 0x01 else { conn.cancel(); return }
                                recorded.requestedATYP = reqData[3]
                                if reqData[3] == 0x03 {
                                    let hLen = Int(reqData[4])
                                    recorded.requestedHost = String(data: reqData.subdata(in: 5..<(5 + hLen)), encoding: .utf8) ?? ""
                                    recorded.requestedPort = (UInt16(reqData[5 + hLen]) << 8) | UInt16(reqData[6 + hLen])
                                }
                                conn.send(content: Data([0x05, 0x00, 0x00, 0x01, 0, 0, 0, 0, 0, 0]), completion: .contentProcessed { _ in
                                    // 4. 隧道建立后回声返回
                                    conn.receive(minimumIncompleteLength: 1, maximumLength: 1024) { payload, _, _, _ in
                                        if let payload {
                                            var echo = Data("ECHO:".utf8)
                                            echo.append(payload)
                                            conn.send(content: echo, completion: .contentProcessed { _ in
                                                conn.cancel()
                                            })
                                        }
                                    }
                                })
                            }
                        })
                    }
                })
            }
        }

        let port: Int = try await withCheckedThrowingContinuation { cont in
            let once = OnceFlag()
            listener.stateUpdateHandler = { state in
                guard !once.done else { return }
                if case .ready = state, let p = listener.port?.rawValue {
                    once.done = true
                    cont.resume(returning: Int(p))
                } else if case let .failed(e) = state {
                    once.done = true
                    cont.resume(throwing: e)
                }
            }
            listener.start(queue: queue)
        }
        return (port, listener, recorded)
    }

    private func startMockAuthHTTPProxyServer() async throws -> (Int, NWListener, RecordedHTTP) {
        let recorded = RecordedHTTP()
        let queue = DispatchQueue(label: "test.mock.http")
        let params = NWParameters.tcp
        params.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        let listener = try NWListener(using: params)

        listener.newConnectionHandler = { conn in
            conn.start(queue: queue)
            conn.receive(minimumIncompleteLength: 16, maximumLength: 4096) { data, _, _, _ in
                guard let data, let str = String(data: data, encoding: .utf8) else { conn.cancel(); return }
                recorded.rawConnectHeader = str
                conn.send(content: Data("HTTP/1.1 200 Connection Established\r\n\r\n".utf8), completion: .contentProcessed { _ in
                    conn.receive(minimumIncompleteLength: 1, maximumLength: 1024) { payload, _, _, _ in
                        if let payload {
                            var echo = Data("HTTP-ECHO:".utf8)
                            echo.append(payload)
                            conn.send(content: echo, completion: .contentProcessed { _ in
                                conn.cancel()
                            })
                        }
                    }
                })
            }
        }

        let port: Int = try await withCheckedThrowingContinuation { cont in
            let once = OnceFlag()
            listener.stateUpdateHandler = { state in
                guard !once.done else { return }
                if case .ready = state, let p = listener.port?.rawValue {
                    once.done = true
                    cont.resume(returning: Int(p))
                } else if case let .failed(e) = state {
                    once.done = true
                    cont.resume(throwing: e)
                }
            }
            listener.start(queue: queue)
        }
        return (port, listener, recorded)
    }

    private func sendTCPExchange(
        host: String,
        port: Int,
        handshake: Data,
        expectedPrefix: String,
        payloadAfterTunnel: Data
    ) async throws -> Data {
        try await withCheckedThrowingContinuation { cont in
            DispatchQueue.global().async {
                let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
                guard fd >= 0 else { cont.resume(throwing: NSError(domain: "sock", code: 1)); return }
                defer { Darwin.close(fd) }

                var tv = timeval(tv_sec: 4, tv_usec: 0)
                setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

                var addr = sockaddr_in()
                addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
                addr.sin_family = sa_family_t(AF_INET)
                addr.sin_port = UInt16(port).bigEndian
                addr.sin_addr = in_addr(s_addr: inet_addr(host))
                let rc = withUnsafePointer(to: &addr) {
                    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                        Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                    }
                }
                guard rc == 0 else { cont.resume(throwing: NSError(domain: "conn", code: Int(errno))); return }

                _ = handshake.withUnsafeBytes { Darwin.send(fd, $0.baseAddress, handshake.count, 0) }
                var hBuf = [UInt8](repeating: 0, count: 1024)
                let hn = Darwin.recv(fd, &hBuf, hBuf.count, 0)
                let hStr = hn > 0 ? String(bytes: hBuf[0..<hn], encoding: .utf8) ?? "" : ""
                guard hStr.hasPrefix(expectedPrefix) else {
                    cont.resume(throwing: NSError(domain: "handshake", code: 2, userInfo: [NSLocalizedDescriptionKey: hStr]))
                    return
                }

                _ = payloadAfterTunnel.withUnsafeBytes { Darwin.send(fd, $0.baseAddress, payloadAfterTunnel.count, 0) }
                var pBuf = [UInt8](repeating: 0, count: 1024)
                let pn = Darwin.recv(fd, &pBuf, pBuf.count, 0)
                cont.resume(returning: pn > 0 ? Data(pBuf[0..<pn]) : Data())
            }
        }
    }

    private func sendSocks5TCPExchange(port: Int, targetDomain: String, targetPort: UInt16, payload: Data) async throws -> Data {
        try await withCheckedThrowingContinuation { cont in
            DispatchQueue.global().async {
                let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
                guard fd >= 0 else { cont.resume(throwing: NSError(domain: "sock", code: 1)); return }
                defer { Darwin.close(fd) }

                var tv = timeval(tv_sec: 4, tv_usec: 0)
                setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

                var addr = sockaddr_in()
                addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
                addr.sin_family = sa_family_t(AF_INET)
                addr.sin_port = UInt16(port).bigEndian
                addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
                let rc = withUnsafePointer(to: &addr) {
                    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                        Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                    }
                }
                guard rc == 0 else { cont.resume(throwing: NSError(domain: "conn", code: Int(errno))); return }

                // 1. Greeting
                let greet: [UInt8] = [0x05, 0x01, 0x00]
                _ = Darwin.send(fd, greet, greet.count, 0)
                var gResp = [UInt8](repeating: 0, count: 2)
                guard Darwin.recv(fd, &gResp, 2, 0) == 2, gResp == [0x05, 0x00] else {
                    cont.resume(throwing: NSError(domain: "socks5", code: 1))
                    return
                }

                // 2. CONNECT
                let dBytes = [UInt8](targetDomain.utf8)
                var req: [UInt8] = [0x05, 0x01, 0x00, 0x03, UInt8(dBytes.count)]
                req.append(contentsOf: dBytes)
                req.append(UInt8(targetPort >> 8))
                req.append(UInt8(targetPort & 0xFF))
                _ = Darwin.send(fd, req, req.count, 0)

                var cResp = [UInt8](repeating: 0, count: 10)
                guard Darwin.recv(fd, &cResp, 10, 0) == 10, cResp[1] == 0x00 else {
                    cont.resume(throwing: NSError(domain: "socks5", code: 2))
                    return
                }

                // 3. Payload
                _ = payload.withUnsafeBytes { Darwin.send(fd, $0.baseAddress, payload.count, 0) }
                var out = [UInt8](repeating: 0, count: 1024)
                let n = Darwin.recv(fd, &out, out.count, 0)
                cont.resume(returning: n > 0 ? Data(out[0..<n]) : Data())
            }
        }
    }
}
