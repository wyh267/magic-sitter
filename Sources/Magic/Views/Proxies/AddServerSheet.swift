import SwiftUI
import AppKit
import MagicCore

/// 添加/编辑自有海外服务器弹窗（支持 SSH 隧道与手动 HTTP/SOCKS5 两种接入）
struct AddServerSheet: View {
    @Environment(AppState.self) private var appState
    @Environment(\.dismiss) private var dismiss

    let editingProfile: ProxyProfile?

    @State private var mode: ServerFormMode = .sshTunnel
    @State private var name: String = ""
    @State private var regionCode: String = "US"
    @State private var localMixedPort: Int = 18001
    @State private var autoStartOnLaunch: Bool = true

    // SSH 隧道字段
    @State private var sshHost: String = ""
    @State private var sshPort: String = "22"
    @State private var sshUsername: String = "root"
    @State private var sshIdentityFile: String = "~/.ssh/id_ed25519"
    @State private var useSSHConfigAlias: Bool = false

    // HTTP / SOCKS5 字段
    @State private var manualProto: ManualProxyProtocol = .socks5
    @State private var manualHost: String = ""
    @State private var manualPort: String = "1080"
    @State private var manualUsername: String = ""

    // 密码统一存 macOS Keychain（不落盘 JSON）
    @State private var secretPassword: String = ""

    private let regionOptions = ["US", "JP", "SG", "HK", "TW", "DE", "UK", "KR"]

    enum ServerFormMode: String, CaseIterable, Identifiable {
        case sshTunnel = "SSH 隧道 (ssh -D)"
        case httpSocks = "HTTP / SOCKS5 代理"
        var id: String { rawValue }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text(editingProfile == nil ? "添加自有海外服务器" : "编辑自有海外服务器")
                    .font(.headline)
                Spacer()
                Button("关闭") { dismiss() }
                    .buttonStyle(.borderless)
            }
            .padding(16)

            Divider()

            Form {
                Picker("接入协议", selection: $mode) {
                    ForEach(ServerFormMode.allCases) { item in
                        Text(item.rawValue).tag(item)
                    }
                }
                .pickerStyle(.segmented)

                HStack {
                    TextField("节点名称（如：美国硅谷 VPS）", text: $name)
                    Picker("地区", selection: $regionCode) {
                        ForEach(regionOptions, id: \.self) { code in
                            Text(code).tag(code)
                        }
                    }
                    .frame(width: 110)
                }

                if mode == .sshTunnel {
                    Toggle("直接使用 ~/.ssh/config 中的 Host 别名", isOn: $useSSHConfigAlias)

                    HStack {
                        TextField(useSSHConfigAlias ? "SSH Config Host 别名" : "服务器 IP 或域名", text: $sshHost)
                            .font(.system(.body, design: .monospaced))
                        if !useSSHConfigAlias {
                            TextField("端口", text: $sshPort)
                                .font(.system(.body, design: .monospaced))
                                .frame(width: 76)
                        }
                    }

                    if !useSSHConfigAlias {
                        TextField("SSH 用户名", text: $sshUsername)
                            .font(.system(.body, design: .monospaced))
                    }

                    HStack {
                        TextField("私钥路径（可选，如 ~/.ssh/id_ed25519）", text: $sshIdentityFile)
                            .font(.system(.body, design: .monospaced))
                        Button("选择私钥…") {
                            pickIdentityFile()
                        }
                    }

                    SecureField("SSH 登录密码（可选，留空走私钥；仅存 Keychain）", text: $secretPassword)
                } else {
                    Picker("上游代理协议", selection: $manualProto) {
                        ForEach(ManualProxyProtocol.allCases) { proto in
                            Text(proto.rawValue).tag(proto)
                        }
                    }
                    .pickerStyle(.segmented)

                    HStack {
                        TextField("代理服务器 IP 或域名", text: $manualHost)
                            .font(.system(.body, design: .monospaced))
                        TextField("端口", text: $manualPort)
                            .font(.system(.body, design: .monospaced))
                            .frame(width: 84)
                    }

                    TextField("认证用户名（可选，免认证留空）", text: $manualUsername)
                        .font(.system(.body, design: .monospaced))
                    SecureField("认证密码（可选，仅存 Keychain）", text: $secretPassword)
                }

                Section {
                    HStack {
                        Text("本地隔离混合代理端口")
                        Spacer()
                        Text("127.0.0.1:")
                            .font(.system(.body, design: .monospaced))
                            .foregroundStyle(.secondary)
                        TextField("", value: $localMixedPort, format: .number.grouping(.never))
                            .font(.system(.body, design: .monospaced))
                            .frame(width: 76)
                            .textFieldStyle(.roundedBorder)
                    }

                    Toggle("启动绑定 App 时自动拉起该通道", isOn: $autoStartOnLaunch)
                } footer: {
                    Text("Magic 会为该节点启动纯 Swift 本地混合代理桥，同时暴露免密 HTTP 与 SOCKS5 协议，避免泄露上游密码。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .formStyle(.grouped)
            .scrollContentBackground(.hidden)

            Divider()

            HStack {
                Spacer()
                Button("取消") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("保存节点") {
                    saveServer()
                    dismiss()
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(!isFormValid)
            }
            .padding(16)
        }
        .frame(width: 520, height: 530)
        .onAppear {
            if let existing = editingProfile {
                name = existing.name
                regionCode = existing.regionCode
                localMixedPort = existing.localMixedPort
                autoStartOnLaunch = existing.autoStartOnLaunch
                switch existing.upstream {
                case let .sshTunnel(host, port, username, identityFile, useAlias):
                    mode = .sshTunnel
                    sshHost = host
                    sshPort = "\(port)"
                    sshUsername = username
                    sshIdentityFile = identityFile ?? ""
                    useSSHConfigAlias = useAlias
                case let .httpSocks(proto, host, port, username):
                    mode = .httpSocks
                    manualProto = proto
                    manualHost = host
                    manualPort = "\(port)"
                    manualUsername = username ?? ""
                case .clashVerge:
                    break
                }
            } else {
                localMixedPort = appState.nextAvailablePort()
            }
        }
    }

    private var isFormValid: Bool {
        guard !name.trimmingCharacters(in: .whitespaces).isEmpty else { return false }
        guard (1025...65535).contains(localMixedPort) else { return false }
        if mode == .sshTunnel {
            return !sshHost.trimmingCharacters(in: .whitespaces).isEmpty
        } else {
            return !manualHost.trimmingCharacters(in: .whitespaces).isEmpty && (Int(manualPort) ?? 0) > 0
        }
    }

    private func pickIdentityFile() {
        let panel = NSOpenPanel()
        panel.directoryURL = URL(fileURLWithPath: (NSHomeDirectory() as NSString).appendingPathComponent(".ssh"))
        panel.showsHiddenFiles = true
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        if panel.runModal() == .OK, let url = panel.url {
            sshIdentityFile = (url.path as NSString).abbreviatingWithTildeInPath
        }
    }

    private func saveServer() {
        let upstream: UpstreamConfig
        let kind: ProxyKind
        if mode == .sshTunnel {
            kind = .sshTunnel
            upstream = .sshTunnel(
                host: sshHost.trimmingCharacters(in: .whitespaces),
                port: Int(sshPort) ?? 22,
                username: sshUsername.trimmingCharacters(in: .whitespaces),
                identityFile: sshIdentityFile.trimmingCharacters(in: .whitespaces).isEmpty ? nil : sshIdentityFile.trimmingCharacters(in: .whitespaces),
                useSSHConfigAlias: useSSHConfigAlias
            )
        } else {
            kind = .httpSocks
            upstream = .httpSocks(
                protocolType: manualProto,
                host: manualHost.trimmingCharacters(in: .whitespaces),
                port: Int(manualPort) ?? 1080,
                username: manualUsername.trimmingCharacters(in: .whitespaces).isEmpty ? nil : manualUsername.trimmingCharacters(in: .whitespaces)
            )
        }

        let profile = ProxyProfile(
            id: editingProfile?.id ?? UUID(),
            name: name.trimmingCharacters(in: .whitespaces),
            regionCode: regionCode,
            kind: kind,
            localMixedPort: localMixedPort,
            autoStartOnLaunch: autoStartOnLaunch,
            upstream: upstream,
            keychainCredentialId: editingProfile?.keychainCredentialId
        )
        appState.upsertServer(profile, secretPassword: secretPassword.isEmpty ? nil : secretPassword)
    }
}
