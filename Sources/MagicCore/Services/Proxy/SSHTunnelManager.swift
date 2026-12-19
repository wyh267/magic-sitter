import Foundation
import Darwin

/// SSH 隧道运行错误
public enum SSHTunnelError: LocalizedError {
    case invalidConfiguration(String)
    case portAllocationFailed
    case startupTimeout(String)
    case processExited(Int32, String)

    public var errorDescription: String? {
        switch self {
        case let .invalidConfiguration(msg): return "SSH 配置无效: \(msg)"
        case .portAllocationFailed: return "无法分配内部本地 SOCKS 端口"
        case let .startupTimeout(stderr):
            return stderr.isEmpty ? "SSH 隧道连接超时（请检查网络或密钥权限）" : "SSH 隧道超时: \(stderr)"
        case let .processExited(code, stderr):
            return stderr.isEmpty ? "SSH 进程异常退出 (exit \(code))" : "SSH 退出 (\(code)): \(stderr)"
        }
    }
}

/// SSH 隧道单节点托管句柄
private final class ManagedSSHTunnel {
    let profileId: UUID
    let internalSocksPort: Int
    let process: Process
    let askpassScriptURL: URL?
    var manualStop: Bool = false
    var stderrText: String = ""
    let stderrLock = NSLock()

    init(profileId: UUID, internalSocksPort: Int, process: Process, askpassScriptURL: URL?) {
        self.profileId = profileId
        self.internalSocksPort = internalSocksPort
        self.process = process
        self.askpassScriptURL = askpassScriptURL
    }

    func appendStderr(_ text: String) {
        stderrLock.lock()
        stderrText += text
        stderrLock.unlock()
    }

    func readStderr() -> String {
        stderrLock.lock()
        defer { stderrLock.unlock() }
        return stderrText.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func cleanupAskpass() {
        if let url = askpassScriptURL {
            try? FileManager.default.removeItem(at: url)
        }
    }
}

/// SSH 动态端口转发守护管理器（托管 `ssh -N -D 127.0.0.1:<port>` 子进程）
public final class SSHTunnelManager: @unchecked Sendable {
    private let lock = NSLock()
    private var tunnels: [UUID: ManagedSSHTunnel] = [:]

    /// 隧道非主动断开回调（供上层触发指数退避重连与日志上报）
    public var onUnexpectedExit: ((UUID, Int32, String) -> Void)?

    public init() {}

    deinit {
        stopAll()
    }

    /// 构造标准 `ssh -N -D` 启动参数（纯函数，便于单元测试覆盖）
    public static func buildSSHArguments(
        internalSocksPort: Int,
        host: String,
        port: Int,
        username: String,
        identityFile: String?,
        useSSHConfigAlias: Bool,
        usePasswordAskpass: Bool
    ) -> [String] {
        var args: [String] = [
            "-N",
            "-D", "127.0.0.1:\(internalSocksPort)",
            "-o", "ServerAliveInterval=15",
            "-o", "ServerAliveCountMax=3",
            "-o", "ExitOnForwardFailure=yes",
            "-o", "StrictHostKeyChecking=accept-new",
            "-o", "ConnectTimeout=10"
        ]

        if !usePasswordAskpass {
            args.append(contentsOf: ["-o", "BatchMode=yes"])
        }

        if let identityFile, !identityFile.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let expanded = (identityFile as NSString).expandingTildeInPath
            args.append(contentsOf: ["-i", expanded])
        }

        if useSSHConfigAlias {
            args.append(host)
        } else {
            args.append(contentsOf: ["-p", "\(port)"])
            if username.isEmpty {
                args.append(host)
            } else {
                args.append("\(username)@\(host)")
            }
        }
        return args
    }

    /// 启动单个 SSH 节点的动态隧道，并等待内部 SOCKS5 端口真正就绪后返回该内部端口号
    public func startTunnel(
        profileId: UUID,
        host: String,
        port: Int,
        username: String,
        identityFile: String?,
        useSSHConfigAlias: Bool,
        password: String?
    ) async throws -> Int {
        guard !host.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw SSHTunnelError.invalidConfiguration("服务器地址不能为空")
        }

        // 若该节点已有旧隧道，先清理
        stopTunnel(profileId: profileId)

        guard let internalSocksPort = Self.findAvailableLoopbackPort() else {
            throw SSHTunnelError.portAllocationFailed
        }

        let hasPassword = !(password ?? "").isEmpty
        let args = Self.buildSSHArguments(
            internalSocksPort: internalSocksPort,
            host: host,
            port: port,
            username: username,
            identityFile: identityFile,
            useSSHConfigAlias: useSSHConfigAlias,
            usePasswordAskpass: hasPassword
        )

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
        process.arguments = args

        var env = ProcessInfo.processInfo.environment
        var askpassURL: URL?

        if hasPassword, let password {
            let scriptURL = try createAskpassScript()
            askpassURL = scriptURL
            env["SSH_ASKPASS"] = scriptURL.path
            env["SSH_ASKPASS_REQUIRE"] = "force"
            env["DISPLAY"] = ":0"
            env["MAGIC_SSH_PASS"] = password
        }
        process.environment = env

        let stderrPipe = Pipe()
        process.standardError = stderrPipe
        process.standardOutput = Pipe()
        process.standardInput = FileHandle.nullDevice

        let handle = ManagedSSHTunnel(
            profileId: profileId,
            internalSocksPort: internalSocksPort,
            process: process,
            askpassScriptURL: askpassURL
        )

        stderrPipe.fileHandleForReading.readabilityHandler = { fh in
            let data = fh.availableData
            if !data.isEmpty, let str = String(data: data, encoding: .utf8) {
                handle.appendStderr(str)
            }
        }

        process.terminationHandler = { [weak self] proc in
            stderrPipe.fileHandleForReading.readabilityHandler = nil
            handle.cleanupAskpass()
            guard let self else { return }

            var shouldNotify = false
            self.lock.lock()
            if self.tunnels[profileId] === handle {
                self.tunnels.removeValue(forKey: profileId)
                shouldNotify = !handle.manualStop
            }
            self.lock.unlock()

            if shouldNotify {
                self.onUnexpectedExit?(profileId, proc.terminationStatus, handle.readStderr())
            }
        }

        lock.withLock {
            tunnels[profileId] = handle
        }

        try process.run()

        // 轮询等待 127.0.0.1:<internalSocksPort> 开始接受连接（最多 12 秒）
        let deadline = Date().addingTimeInterval(12)
        while Date() < deadline {
            if !process.isRunning {
                let errText = handle.readStderr()
                handle.cleanupAskpass()
                throw SSHTunnelError.processExited(process.terminationStatus, errText)
            }
            if Self.isLocalPortOpen(port: internalSocksPort) {
                // 隧道已就绪，立即删除一次性 askpass 脚本降低敏感文件暴露窗口
                handle.cleanupAskpass()
                return internalSocksPort
            }
            try await Task.sleep(nanoseconds: 150_000_000)
        }

        let errText = handle.readStderr()
        stopTunnel(profileId: profileId)
        throw SSHTunnelError.startupTimeout(errText)
    }

    /// 停止单个 SSH 隧道进程
    public func stopTunnel(profileId: UUID) {
        lock.lock()
        let handle = tunnels.removeValue(forKey: profileId)
        lock.unlock()

        guard let handle else { return }
        handle.manualStop = true
        handle.cleanupAskpass()

        if handle.process.isRunning {
            handle.process.terminate()
            // 最多等待 400ms 优雅退出，超时强制 SIGKILL 杜绝孤儿进程
            let waitUntil = Date().addingTimeInterval(0.4)
            while handle.process.isRunning && Date() < waitUntil {
                usleep(20_000)
            }
            if handle.process.isRunning {
                kill(handle.process.processIdentifier, SIGKILL)
            }
        }
    }

    /// 退出 App 时清理全部托管的 SSH 隧道进程
    public func stopAll() {
        lock.lock()
        let ids = Array(tunnels.keys)
        lock.unlock()
        for id in ids {
            stopTunnel(profileId: id)
        }
    }

    /// 查询指定节点当前是否存活
    public func isRunning(profileId: UUID) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return tunnels[profileId]?.process.isRunning == true
    }

    /// 临时申请一个空闲的 127.0.0.1 本地端口供 `ssh -D` 监听
    public static func findAvailableLoopbackPort() -> Int? {
        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        defer { Darwin.close(fd) }

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))

        let bindResult = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.bind(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindResult == 0 else { return nil }

        var boundAddr = sockaddr_in()
        var addrLen = socklen_t(MemoryLayout<sockaddr_in>.size)
        let nameResult = withUnsafeMutablePointer(to: &boundAddr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.getsockname(fd, sockPtr, &addrLen)
            }
        }
        guard nameResult == 0 else { return nil }
        return Int(UInt16(bigEndian: boundAddr.sin_port))
    }

    /// 快速探测本地端口是否已经进入 LISTEN 状态
    public static func isLocalPortOpen(port: Int) -> Bool {
        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { Darwin.close(fd) }

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = UInt16(port).bigEndian
        addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))

        let result = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.connect(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        return result == 0
    }

    /// 创建 0700 权限的临时 SSH_ASKPASS 脚本（从私有环境变量回吐密码）
    private func createAskpassScript() throws -> URL {
        let tempDir = FileManager.default.temporaryDirectory
        let scriptURL = tempDir.appendingPathComponent("magic-askpass-\(UUID().uuidString).sh")
        let content = "#!/bin/sh\nprintf '%s\\n' \"$MAGIC_SSH_PASS\"\n"
        try content.write(to: scriptURL, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: scriptURL.path)
        return scriptURL
    }
}
