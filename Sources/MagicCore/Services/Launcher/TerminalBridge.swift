import Foundation

/// 外部终端唤起错误
public enum TerminalBridgeError: LocalizedError {
    case terminalNotInstalled(TerminalApp)
    case appleScriptFailed(String)

    public var errorDescription: String? {
        switch self {
        case let .terminalNotInstalled(term):
            return "未检测到已安装的 \(term.displayName)"
        case let .appleScriptFailed(stderr):
            if stderr.contains("-1743") || stderr.lowercased().contains("not authorized") {
                return "缺少自动化控制权限：请在「系统设置 → 隐私与安全性 → 自动化」中允许 Magic 控制终端"
            }
            return "唤起外部终端失败: \(stderr)"
        }
    }
}

/// 外部终端无侵入唤起桥接器（支持 iTerm2 与系统 Terminal.app，绝不修改 ~/.zshrc）
public final class TerminalBridge: Sendable {
    public init() {}

    /// POSIX Shell 安全单引号转义
    public static func shellQuote(_ value: String) -> String {
        let escaped = value.replacingOccurrences(of: "'", with: "'\\''")
        return "'\(escaped)'"
    }

    /// AppleScript 双引号字符串字面量转义
    public static func appleScriptEscape(_ value: String) -> String {
        value
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
            .replacingOccurrences(of: "\n", with: "\\n")
            .replacingOccurrences(of: "\r", with: "")
    }

    /// 生成单次终端会话启动命令（仅在当前 Tab 注入代理环境变量并启动 CLI）
    public static func buildShellCommand(
        executablePath: String,
        workingDirectory: String?,
        environment: [String: String],
        extraArgs: [String]
    ) -> String {
        var segments: [String] = []

        if let dir = workingDirectory?.trimmingCharacters(in: .whitespacesAndNewlines), !dir.isEmpty {
            let expanded = (dir as NSString).expandingTildeInPath
            segments.append("cd \(shellQuote(expanded))")
        }

        if !environment.isEmpty {
            let exports = environment
                .keys
                .sorted()
                .map { key in
                    "\(key)=\(shellQuote(environment[key] ?? ""))"
                }
                .joined(separator: " ")
            segments.append("export \(exports)")
        }

        let execToken = shellQuote((executablePath as NSString).expandingTildeInPath)
        if extraArgs.isEmpty {
            segments.append(execToken)
        } else {
            let argsJoined = extraArgs.map { shellQuote($0) }.joined(separator: " ")
            segments.append("\(execToken) \(argsJoined)")
        }

        return segments.joined(separator: " && ")
    }

    /// 构造指定终端的 AppleScript 脚本（纯函数，便于单元测试）
    public static func buildAppleScript(
        terminal: TerminalApp,
        shellCommand: String,
        tabTitle: String
    ) -> String {
        let escapedCmd = appleScriptEscape(shellCommand)
        let escapedTitle = appleScriptEscape(tabTitle)

        switch terminal {
        case .iterm2:
            return """
            tell application "iTerm"
                activate
                if (count of windows) = 0 then
                    create window with default profile
                else
                    tell current window
                        create tab with default profile
                    end tell
                end if
                tell current session of current window
                    set name to "\(escapedTitle)"
                    write text "\(escapedCmd)"
                end tell
            end tell
            """
        case .appleTerminal:
            return """
            tell application "Terminal"
                activate
                do script "\(escapedCmd)"
            end tell
            """
        }
    }

    /// 在选定外部终端中新建会话并执行命令
    public func launchInTerminal(
        terminal: TerminalApp,
        shellCommand: String,
        tabTitle: String
    ) async throws {
        guard terminal.isInstalled else {
            throw TerminalBridgeError.terminalNotInstalled(terminal)
        }

        let script = Self.buildAppleScript(terminal: terminal, shellCommand: shellCommand, tabTitle: tabTitle)

        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            DispatchQueue.global(qos: .userInitiated).async {
                let proc = Process()
                proc.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
                proc.arguments = ["-e", script]

                let errPipe = Pipe()
                proc.standardError = errPipe
                proc.standardOutput = Pipe()

                do {
                    try proc.run()
                    proc.waitUntilExit()
                    if proc.terminationStatus == 0 {
                        continuation.resume()
                    } else {
                        let data = errPipe.fileHandleForReading.readDataToEndOfFile()
                        let stderr = String(data: data, encoding: .utf8)?
                            .trimmingCharacters(in: .whitespacesAndNewlines) ?? "osascript 退出码 \(proc.terminationStatus)"
                        continuation.resume(throwing: TerminalBridgeError.appleScriptFailed(stderr))
                    }
                } catch {
                    continuation.resume(throwing: TerminalBridgeError.appleScriptFailed(error.localizedDescription))
                }
            }
        }
    }
}
