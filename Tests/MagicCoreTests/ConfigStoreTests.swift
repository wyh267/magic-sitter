import XCTest
@testable import MagicCore

final class ConfigStoreTests: XCTestCase {
    func testSaveAndLoadRoundTrip() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("magic-config-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let fileURL = tempDir.appendingPathComponent("config.json")
        let store = ConfigStore(configFileURL: fileURL)

        let sshNode = ProxyProfile(
            name: "美国硅谷 VPS",
            regionCode: "US",
            kind: .sshTunnel,
            localMixedPort: 18001,
            upstream: .sshTunnel(
                host: "us.example.com",
                port: 22,
                username: "root",
                identityFile: "~/.ssh/id_ed25519",
                useSSHConfigAlias: false
            ),
            keychainCredentialId: "proxy-us-key"
        )
        let app = ManagedApp(
            name: "Codex CLI",
            kind: .cliTool,
            executablePath: "/opt/homebrew/bin/codex",
            boundProxyId: sshNode.id,
            preferredTerminal: .iterm2,
            recentDirectories: ["/tmp/proj"],
            defaultDirectory: "/tmp/proj"
        )
        let config = MagicConfiguration(apps: [app], proxies: [sshNode], settings: AppSettings())

        try store.save(config)
        let loaded = try store.load()
        XCTAssertEqual(loaded, config)

        // 确认持久化 JSON 中仅存 Keychain 引用 ID，不含任何明文密码字段
        let jsonText = try String(contentsOf: fileURL, encoding: .utf8)
        XCTAssertTrue(jsonText.contains("proxy-us-key"))
        XCTAssertFalse(jsonText.contains("password"))
    }

    func testPortAllocationAvoidsUsedAndReservedPorts() {
        let p1 = ProxyProfile(
            name: "Clash",
            kind: .clashVerge,
            localMixedPort: 7897,
            upstream: .clashVerge(configDir: nil, manualControllerURL: nil)
        )
        let p2 = ProxyProfile(
            name: "US",
            kind: .sshTunnel,
            localMixedPort: 18001,
            upstream: .sshTunnel(host: "a", port: 22, username: "u", identityFile: nil, useSSHConfigAlias: false)
        )
        let p3 = ProxyProfile(
            name: "JP",
            kind: .sshTunnel,
            localMixedPort: 18002,
            upstream: .sshTunnel(host: "b", port: 22, username: "u", identityFile: nil, useSSHConfigAlias: false)
        )

        let next = ConfigStore.allocateNextLocalPort(existingProxies: [p1, p2, p3], rangeStart: 18001)
        XCTAssertEqual(next, 18003)

        // 若起始端口刚好落在 Clash 保留端口 7897，应自动跳过
        let skipReserved = ConfigStore.allocateNextLocalPort(existingProxies: [], rangeStart: 7897)
        XCTAssertEqual(skipReserved, 7898)
    }

    func testInMemorySecretStoreCRUD() throws {
        let store = InMemorySecretStore()
        XCTAssertNil(try store.readSecret(forKey: "k1"))
        try store.saveSecret("s3cr3t!", forKey: "k1")
        XCTAssertEqual(try store.readSecret(forKey: "k1"), "s3cr3t!")
        try store.deleteSecret(forKey: "k1")
        XCTAssertNil(try store.readSecret(forKey: "k1"))
    }
}
