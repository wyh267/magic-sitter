import XCTest
import Darwin
@testable import MagicCore

final class ClashVergeClientTests: XCTestCase {
    func testParseClashVergeYAML() {
        let yaml = """
        # Clash Verge Rev generated config
        mixed-port: 7897
        allow-lan: false
        external-controller: ''
        external-controller-unix: /tmp/verge-mihomo.sock
        secret: 'my-secret-token'
        proxies:
          - name: node1
        """
        let map = ClashVergeClient.parseSimpleYAML(yaml)
        XCTAssertEqual(map["mixed-port"], "7897")
        XCTAssertEqual(map["external-controller"], "")
        XCTAssertEqual(map["external-controller-unix"], "/tmp/verge-mihomo.sock")
        XCTAssertEqual(map["secret"], "my-secret-token")
    }

    func testDecodeChunkedHTTPBody() throws {
        let raw = "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n5\r\nhello\r\n6\r\n world\r\n0\r\n\r\n"
        let body = try ClashVergeClient.parseRawHTTPResponse(Data(raw.utf8))
        XCTAssertEqual(String(data: body, encoding: .utf8), "hello world")
    }

    /// 端到端测试：拉起真实 AF_UNIX Domain Socket HTTP Mock Server 验证 ClashVergeClient 全链路通信
    func testUnixSocketEndToEndVersionAndProxies() async throws {
        let sockPath = "/tmp/magic-ut-\(UUID().uuidString.prefix(8)).sock"
        unlink(sockPath)
        defer { unlink(sockPath) }

        let serverFD = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        XCTAssertGreaterThanOrEqual(serverFD, 0)
        defer { Darwin.close(serverFD) }

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(sockPath.utf8CString)
        withUnsafeMutableBytes(of: &addr.sun_path) { buf in
            for i in 0..<bytes.count { buf[i] = UInt8(bitPattern: bytes[i]) }
        }
        let bindRes = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(serverFD, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        XCTAssertEqual(bindRes, 0)
        XCTAssertEqual(Darwin.listen(serverFD, 4), 0)

        // 后台线程依次响应 /version 与 /proxies 两次请求
        let serverDone = expectation(description: "unix mock server handled 2 requests")
        DispatchQueue.global().async {
            for _ in 0..<2 {
                let cfd = Darwin.accept(serverFD, nil, nil)
                guard cfd >= 0 else { continue }
                var buf = [UInt8](repeating: 0, count: 4096)
                let n = Darwin.recv(cfd, &buf, buf.count, 0)
                let req = n > 0 ? String(bytes: buf[0..<n], encoding: .utf8) ?? "" : ""
                let jsonBody: String
                if req.hasPrefix("GET /version") {
                    jsonBody = #"{"version":"v1.19.0","meta":true}"#
                } else {
                    jsonBody = """
                    {
                      "proxies": {
                        "PROXY": { "type": "Selector", "now": "JP-01", "all": ["HK-01", "JP-01"] },
                        "HK-01": { "type": "Shadowsocks", "history": [{"delay": 35}] },
                        "JP-01": { "type": "Trojan", "history": [{"delay": 58}] }
                      }
                    }
                    """
                }
                let resp = "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: \(jsonBody.utf8.count)\r\nConnection: close\r\n\r\n\(jsonBody)"
                _ = resp.withCString { Darwin.send(cfd, $0, strlen($0), 0) }
                Darwin.close(cfd)
            }
            serverDone.fulfill()
        }

        let client = ClashVergeClient()
        let discovery = ClashVergeDiscovery(
            mixedPort: 7897,
            unixSocketPath: sockPath,
            httpControllerURL: nil,
            secret: nil,
            sourceDescription: "unit-test"
        )

        let version = try await client.fetchVersion(using: discovery)
        XCTAssertEqual(version, "v1.19.0")

        let groups = try await client.fetchSelectorGroups(using: discovery)
        XCTAssertEqual(groups.count, 1)
        XCTAssertEqual(groups.first?.name, "PROXY")
        XCTAssertEqual(groups.first?.currentNode, "JP-01")
        XCTAssertEqual(groups.first?.nodes.first(where: { $0.name == "JP-01" })?.delayMs, 58)

        await fulfillment(of: [serverDone], timeout: 3.0)
    }
}
