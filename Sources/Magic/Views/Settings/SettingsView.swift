import SwiftUI
import AppKit
import MagicCore

/// 偏好设置视图（macOS 原生 Grouped Form 风格）
struct SettingsView: View {
    @Environment(AppState.self) private var appState

    @State private var noProxyDraft: String = ""
    @State private var manualClashSecret: String = ""

    var body: some View {
        @Bindable var state = appState

        Form {
            Section("常规与菜单栏") {
                Toggle("登录 macOS 时自动启动 Magic", isOn: Binding(
                    get: { appState.settings.launchAtLogin },
                    set: { appState.updateLaunchAtLogin($0) }
                ))

                Toggle("在顶部系统菜单栏常驻快捷面板", isOn: Binding(
                    get: { appState.settings.showMenuBarExtra },
                    set: { newVal in
                        guard newVal != appState.settings.showMenuBarExtra else { return }
                        appState.settings.showMenuBarExtra = newVal
                        appState.saveConfiguration()
                    }
                ))

                Picker("CLI 工具默认外部终端", selection: Binding(
                    get: { appState.settings.defaultTerminal },
                    set: { newVal in
                        guard newVal != appState.settings.defaultTerminal else { return }
                        appState.settings.defaultTerminal = newVal
                        appState.saveConfiguration()
                    }
                )) {
                    ForEach(TerminalApp.allCases) { term in
                        HStack {
                            Text(term.displayName)
                            if !term.isInstalled {
                                Text("（未安装）").foregroundStyle(.secondary)
                            }
                        }
                        .tag(term)
                    }
                }
            }

            Section {
                HStack {
                    Text("本地混合代理桥分配起始端口")
                    Spacer()
                    TextField("", value: Binding(
                        get: { appState.settings.localPortRangeStart },
                        set: { newVal in
                            let clamped = max(1025, min(64000, newVal))
                            guard clamped != appState.settings.localPortRangeStart else { return }
                            appState.settings.localPortRangeStart = clamped
                            appState.saveConfiguration()
                        }
                    ), format: .number.grouping(.never))
                    .font(.system(.body, design: .monospaced))
                    .frame(width: 84)
                    .textFieldStyle(.roundedBorder)
                }

                VStack(alignment: .leading, spacing: 6) {
                    Text("NO_PROXY 内网直连白名单（逗号分隔）")
                    TextField("127.0.0.1,localhost,192.168.0.0/16,*.local", text: $noProxyDraft)
                        .font(.system(.caption, design: .monospaced))
                        .onSubmit {
                            applyNoProxyDraft()
                        }
                    HStack {
                        Text("保护本机与公司 192.x 内网服务不被代理干扰")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Spacer()
                        Button("应用白名单") {
                            applyNoProxyDraft()
                        }
                        .controlSize(.small)
                    }
                }
            } header: {
                Text("网络与内网保护")
            }

            Section {
                HStack {
                    Text("当前发现状态")
                    Spacer()
                    Text(appState.clashDiscovery?.sourceDescription ?? "未探测")
                        .font(.system(.caption, design: .monospaced))
                        .foregroundStyle(appState.clashOnline ? .green : .secondary)
                }

                TextField("Clash Verge 配置目录", text: Binding(
                    get: { appState.settings.clashVergeConfigDir },
                    set: { newVal in
                        guard newVal != appState.settings.clashVergeConfigDir else { return }
                        appState.settings.clashVergeConfigDir = newVal
                        appState.saveConfiguration()
                    }
                ))
                .font(.system(.caption, design: .monospaced))

                TextField("手动覆盖 HTTP Controller 地址（留空自动用 Unix Socket）", text: Binding(
                    get: { appState.settings.clashManualControllerURL },
                    set: { newVal in
                        guard newVal != appState.settings.clashManualControllerURL else { return }
                        appState.settings.clashManualControllerURL = newVal
                        appState.saveConfiguration()
                    }
                ))
                .font(.system(.caption, design: .monospaced))

                HStack {
                    SecureField("手动 Controller Secret（可选，仅存 Keychain）", text: $manualClashSecret)
                    Button("保存 Secret") {
                        appState.saveClashManualSecret(manualClashSecret)
                        manualClashSecret = ""
                    }
                    .controlSize(.small)
                }

                HStack {
                    Spacer()
                    Button("重新探测并连接 Clash Verge") {
                        Task { await appState.refreshClashVerge() }
                    }
                }
            } header: {
                Text("Clash Verge Rev 联动")
            }

            Section("安全与配置文件") {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("配置文件路径")
                        Text(appState.configStore.configFileURL.path)
                            .font(.system(.caption, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                    }
                    Spacer()
                    Button("在 Finder 中显示") {
                        NSWorkspace.shared.activateFileViewerSelecting([appState.configStore.configFileURL])
                    }
                    .controlSize(.small)
                }

                HStack {
                    Text("敏感凭证存储")
                    Spacer()
                    Label("macOS Keychain 已启用（JSON 零明文）", systemImage: "lock.shield")
                        .font(.caption)
                        .foregroundStyle(.green)
                }
            }
        }
        .formStyle(.grouped)
        .onAppear {
            noProxyDraft = appState.settings.noProxyEnvValue
        }
    }

    private func applyNoProxyDraft() {
        let items = noProxyDraft
            .split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        appState.settings.noProxyList = items.isEmpty ? AppSettings.defaultNoProxyList : items
        appState.saveConfiguration()
        appState.showToast("已更新 NO_PROXY 内网直连白名单")
    }
}
