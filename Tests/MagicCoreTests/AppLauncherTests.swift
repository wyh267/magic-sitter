import XCTest
@testable import MagicCore

final class AppLauncherTests: XCTestCase {
    func testProxyEnvironmentContainsUpperLowerAndNoProxy() {
        let proxy = ProxyProfile(
            name: "JP VPS",
            regionCode: "JP",
            kind: .sshTunnel,
            localMixedPort: 18002,
            upstream: .sshTunnel(host: "jp.example.com", port: 22, username: "ops", identityFile: nil, useSSHConfigAlias: false)
        )
        let settings = AppSettings(noProxyList: ["127.0.0.1", "localhost", "192.168.0.0/16"])

        let env = AppLauncher.buildProxyEnvironment(proxy: proxy, settings: settings, extraEnv: ["CUSTOM_FLAG": "1"])
        XCTAssertEqual(env["HTTP_PROXY"], "http://127.0.0.1:18002")
        XCTAssertEqual(env["HTTPS_PROXY"], "http://127.0.0.1:18002")
        XCTAssertEqual(env["ALL_PROXY"], "socks5h://127.0.0.1:18002")
        XCTAssertEqual(env["NO_PROXY"], "127.0.0.1,localhost,192.168.0.0/16")
        XCTAssertEqual(env["http_proxy"], "http://127.0.0.1:18002")
        XCTAssertEqual(env["https_proxy"], "http://127.0.0.1:18002")
        XCTAssertEqual(env["all_proxy"], "socks5h://127.0.0.1:18002")
        XCTAssertEqual(env["no_proxy"], "127.0.0.1,localhost,192.168.0.0/16")
        XCTAssertEqual(env["CUSTOM_FLAG"], "1")
    }

    func testElectronArgumentsInjectedOnlyForElectronApps() {
        let proxy = ProxyProfile(
            name: "US VPS",
            kind: .sshTunnel,
            localMixedPort: 18001,
            upstream: .sshTunnel(host: "us.example.com", port: 22, username: "root", identityFile: nil, useSSHConfigAlias: false)
        )
        let settings = AppSettings(noProxyList: ["127.0.0.1", "192.168.0.0/16"])

        let electronApp = ManagedApp(
            name: "Antigravity",
            kind: .guiApp,
            executablePath: "/Applications/Antigravity.app",
            isElectronApp: true,
            extraArgs: ["--new-window"]
        )
        let args = AppLauncher.buildGUIArguments(app: electronApp, proxy: proxy, settings: settings)
        XCTAssertEqual(args, [
            "--proxy-server=http://127.0.0.1:18001",
            "--proxy-bypass-list=127.0.0.1;192.168.0.0/16",
            "--new-window"
        ])

        let nativeApp = ManagedApp(
            name: "NativeApp",
            kind: .guiApp,
            executablePath: "/Applications/Native.app",
            isElectronApp: false,
            extraArgs: ["--foo"]
        )
        XCTAssertEqual(AppLauncher.buildGUIArguments(app: nativeApp, proxy: proxy, settings: settings), ["--foo"])
    }

    func testShellCommandQuotingAndAppleScriptEscaping() {
        let cmd = TerminalBridge.buildShellCommand(
            executablePath: "/opt/homebrew/bin/codex",
            workingDirectory: "/Users/test/My Project's Dir",
            environment: ["HTTPS_PROXY": "http://127.0.0.1:18001"],
            extraArgs: ["--model", "gpt-5"]
        )
        XCTAssertTrue(cmd.contains("cd '/Users/test/My Project'\\''s Dir'"))
        XCTAssertTrue(cmd.contains("export HTTPS_PROXY='http://127.0.0.1:18001'"))
        XCTAssertTrue(cmd.contains("'/opt/homebrew/bin/codex' '--model' 'gpt-5'"))

        let itermScript = TerminalBridge.buildAppleScript(
            terminal: .iterm2,
            shellCommand: cmd,
            tabTitle: "Codex · \"US\""
        )
        XCTAssertTrue(itermScript.contains("tell application \"iTerm\""))
        XCTAssertTrue(itermScript.contains("set name to \"Codex · \\\"US\\\"\""))

        let termScript = TerminalBridge.buildAppleScript(
            terminal: .appleTerminal,
            shellCommand: cmd,
            tabTitle: "Codex"
        )
        XCTAssertTrue(termScript.contains("tell application \"Terminal\""))
        XCTAssertTrue(termScript.contains("do script"))
    }

    func testSSHArgumentConstruction() {
        let stdArgs = SSHTunnelManager.buildSSHArguments(
            internalSocksPort: 19001,
            host: "1.2.3.4",
            port: 2222,
            username: "ops",
            identityFile: "~/.ssh/id_ed25519",
            useSSHConfigAlias: false,
            usePasswordAskpass: false
        )
        XCTAssertTrue(stdArgs.contains("-N"))
        XCTAssertTrue(stdArgs.contains("127.0.0.1:19001"))
        XCTAssertTrue(stdArgs.contains("BatchMode=yes"))
        XCTAssertTrue(stdArgs.contains("-p"))
        XCTAssertTrue(stdArgs.contains("2222"))
        XCTAssertTrue(stdArgs.contains("ops@1.2.3.4"))

        let aliasArgs = SSHTunnelManager.buildSSHArguments(
            internalSocksPort: 19002,
            host: "my-us-vps",
            port: 22,
            username: "root",
            identityFile: nil,
            useSSHConfigAlias: true,
            usePasswordAskpass: true
        )
        XCTAssertFalse(aliasArgs.contains("BatchMode=yes"))
        XCTAssertFalse(aliasArgs.contains("-p"))
        XCTAssertEqual(aliasArgs.last, "my-us-vps")
    }
}
