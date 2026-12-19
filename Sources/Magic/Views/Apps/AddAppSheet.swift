import SwiftUI
import AppKit
import MagicCore

/// 添加/编辑受管应用弹窗（支持拖选 .app 自动探测 Electron 与 BundleID，或配置 CLI 工具）
struct AddAppSheet: View {
    @Environment(AppState.self) private var appState
    @Environment(\.dismiss) private var dismiss

    let editingApp: ManagedApp?

    @State private var kind: AppKind = .guiApp
    @State private var name: String = ""
    @State private var executablePath: String = ""
    @State private var bundleIdentifier: String = ""
    @State private var isElectronApp: Bool = false
    @State private var boundProxyId: UUID?
    @State private var extraArgsText: String = ""
    @State private var preferredTerminal: TerminalApp = .iterm2
    @State private var defaultDirectory: String = NSHomeDirectory()

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text(editingApp == nil ? "添加受管应用" : "编辑受管应用")
                    .font(.headline)
                Spacer()
                Button("关闭") { dismiss() }
                    .buttonStyle(.borderless)
            }
            .padding(16)

            Divider()

            Form {
                Picker("应用形态", selection: $kind) {
                    ForEach(AppKind.allCases) { item in
                        Text(item.displayName).tag(item)
                    }
                }
                .pickerStyle(.segmented)

                HStack {
                    TextField(
                        kind == .guiApp ? "应用路径" : "命令路径",
                        text: $executablePath,
                        prompt: Text(kind == .guiApp ? "/Applications/xxx.app" : "/opt/homebrew/bin/xxx")
                    )
                    .font(.system(.body, design: .monospaced))
                    Button("浏览…") {
                        pickExecutable()
                    }
                }

                TextField("显示名称", text: $name)

                Picker("默认绑定代理", selection: $boundProxyId) {
                    ForEach(appState.proxies) { p in
                        Text(p.pickerLabel).tag(Optional(p.id))
                    }
                    Divider()
                    Text("直连（不注入代理）").tag(Optional<UUID>.none)
                }

                if kind == .guiApp {
                    TextField("Bundle Identifier（可选，自动识别）", text: $bundleIdentifier)
                        .font(.system(.body, design: .monospaced))
                    Toggle("Electron / Chromium 应用（追加 --proxy-server 参数）", isOn: $isElectronApp)
                } else {
                    Picker("外部终端", selection: $preferredTerminal) {
                        ForEach(TerminalApp.allCases) { term in
                            Text(term.displayName).tag(term)
                        }
                    }
                    HStack {
                        TextField("默认项目目录", text: $defaultDirectory)
                            .font(.system(.body, design: .monospaced))
                        Button("选择…") {
                            pickDirectory()
                        }
                    }
                }

                TextField("附加启动参数（空格分隔，可选）", text: $extraArgsText)
                    .font(.system(.body, design: .monospaced))
            }
            .formStyle(.grouped)
            .scrollContentBackground(.hidden)

            Divider()

            HStack {
                Spacer()
                Button("取消") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("保存") {
                    saveApp()
                    dismiss()
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(name.trimmingCharacters(in: .whitespaces).isEmpty || executablePath.trimmingCharacters(in: .whitespaces).isEmpty)
            }
            .padding(16)
        }
        .frame(width: 500, height: 470)
        .onAppear {
            if let existing = editingApp {
                kind = existing.kind
                name = existing.name
                executablePath = existing.executablePath
                bundleIdentifier = existing.bundleIdentifier ?? ""
                isElectronApp = existing.isElectronApp
                boundProxyId = existing.boundProxyId
                extraArgsText = existing.extraArgs.joined(separator: " ")
                preferredTerminal = existing.preferredTerminal ?? appState.settings.defaultTerminal
                defaultDirectory = existing.defaultDirectory ?? existing.recentDirectories.first ?? NSHomeDirectory()
            } else {
                boundProxyId = appState.clashProfile?.id
                preferredTerminal = appState.settings.defaultTerminal
            }
        }
    }

    private func pickExecutable() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = false
        if kind == .guiApp {
            panel.directoryURL = URL(fileURLWithPath: "/Applications")
            panel.canChooseFiles = true
            panel.canChooseDirectories = false
            panel.allowedContentTypes = [.application]
        } else {
            panel.directoryURL = URL(fileURLWithPath: "/opt/homebrew/bin")
            panel.canChooseFiles = true
            panel.canChooseDirectories = false
        }
        if panel.runModal() == .OK, let url = panel.url {
            executablePath = url.path
            if kind == .guiApp {
                let info = ManagedApp.inspectAppBundle(at: url.path)
                if name.isEmpty { name = info.displayName }
                bundleIdentifier = info.bundleId ?? ""
                isElectronApp = info.isElectron
            } else if name.isEmpty {
                name = url.lastPathComponent
            }
        }
    }

    private func pickDirectory() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        if panel.runModal() == .OK, let url = panel.url {
            defaultDirectory = url.path
        }
    }

    private func saveApp() {
        let args = extraArgsText
            .split(whereSeparator: { $0.isWhitespace })
            .map(String.init)
        var dirs = editingApp?.recentDirectories ?? []
        if kind == .cliTool && !defaultDirectory.isEmpty {
            dirs.removeAll { $0 == defaultDirectory }
            dirs.insert(defaultDirectory, at: 0)
        }

        let item = ManagedApp(
            id: editingApp?.id ?? UUID(),
            name: name.trimmingCharacters(in: .whitespaces),
            kind: kind,
            executablePath: executablePath.trimmingCharacters(in: .whitespaces),
            bundleIdentifier: bundleIdentifier.isEmpty ? nil : bundleIdentifier,
            isElectronApp: kind == .guiApp ? isElectronApp : false,
            boundProxyId: boundProxyId,
            extraArgs: args,
            extraEnv: editingApp?.extraEnv ?? [:],
            preferredTerminal: kind == .cliTool ? preferredTerminal : nil,
            recentDirectories: dirs,
            defaultDirectory: kind == .cliTool ? defaultDirectory : nil
        )
        appState.upsertApp(item)
    }
}
