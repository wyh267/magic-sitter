import SwiftUI
import AppKit
import MagicCore

/// 应用启动台视图（核心管理 Antigravity.app、Codex CLI 及扩展应用）
struct AppsDashboardView: View {
    @Environment(AppState.self) private var appState

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                summaryStrip

                VStack(spacing: 14) {
                    ForEach(appState.apps) { app in
                        ManagedAppCard(app: app)
                    }
                }

                // 底部虚线添加入口
                Button {
                    appState.editingApp = nil
                    appState.showAddAppSheet = true
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: "plus.circle")
                        Text("添加更多需要代理的 GUI 应用或 CLI 工具（如 Claude Code、Cursor、Gemini CLI）")
                            .font(.callout)
                    }
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 14)
                    .background(
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .strokeBorder(style: StrokeStyle(lineWidth: 1, dash: [5, 4]))
                            .foregroundStyle(Color.secondary.opacity(0.35))
                    )
                }
                .buttonStyle(.plain)
            }
            .padding(22)
        }
        .background(Color(nsColor: .windowBackgroundColor))
    }

    /// 顶部 3 卡状态概览条
    private var summaryStrip: some View {
        HStack(spacing: 12) {
            SummaryStatCard(
                title: "受管应用",
                value: "\(appState.apps.count)",
                subtitle: "已配置",
                badgeText: "\(appState.runningGUIAppIds.count) GUI 运行中",
                badgeColor: appState.runningGUIAppIds.isEmpty ? .secondary : .green
            )

            SummaryStatCard(
                title: "独立混合端口",
                value: appState.activeIsolatedPortsSummary,
                subtitle: "零系统侵入",
                badgeText: "\(appState.onlineIsolatedCount) 条在线",
                badgeColor: appState.onlineIsolatedCount > 0 ? .green : .secondary
            )

            SummaryStatCard(
                title: "Clash 共用出口",
                value: appState.currentClashNodeDisplay,
                subtitle: ":\(appState.clashProfile?.localMixedPort ?? 7897)",
                badgeText: appState.currentClashNodeLatency.map { "\($0) ms" } ?? (appState.clashOnline ? "已连接" : "离线"),
                badgeColor: appState.clashOnline ? .green : .orange
            )
        }
    }
}

/// 概览统计卡片
private struct SummaryStatCard: View {
    let title: String
    let value: String
    let subtitle: String
    let badgeText: String
    let badgeColor: Color

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(title)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                Text(badgeText)
                    .font(.system(.caption2, design: .monospaced))
                    .monospacedDigit()
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .background(badgeColor.opacity(0.14), in: Capsule())
                    .foregroundStyle(badgeColor)
            }
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(value)
                    .font(.system(.headline, design: .monospaced))
                    .monospacedDigit()
                    .lineLimit(1)
                Text(subtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
        .padding(13)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.08), lineWidth: 1)
        )
    }
}

/// 单个受管应用卡片（兼容 Electron GUI 与外部终端 CLI 双形态）
private struct ManagedAppCard: View {
    @Environment(AppState.self) private var appState
    let app: ManagedApp

    @State private var showInjectionPreview = false
    @State private var selectedDirectory: String = ""

    private var boundProxy: ProxyProfile? {
        appState.proxy(for: app.boundProxyId)
    }

    private var isGUIRunning: Bool {
        appState.runningGUIAppIds.contains(app.id)
    }

    private var needsRestart: Bool {
        appState.guiNeedsRestart(app)
    }

    private var currentDir: String {
        if !selectedDirectory.isEmpty { return selectedDirectory }
        return app.defaultDirectory ?? app.recentDirectories.first ?? NSHomeDirectory()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            // 第一行：图标 + 名称/路径 + 核心操作按钮
            HStack(alignment: .top, spacing: 12) {
                appIconView

                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 8) {
                        Text(app.name)
                            .font(.headline)

                        Text(app.kind == .guiApp ? (app.isElectronApp ? "Electron GUI" : "macOS GUI") : "CLI 工具")
                            .font(.caption2)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2)
                            .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 5))
                            .foregroundStyle(.secondary)

                        statusPill
                    }

                    Text((app.executablePath as NSString).abbreviatingWithTildeInPath)
                        .font(.system(.caption, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }

                Spacer(minLength: 8)

                actionButtons
            }

            Divider()

            // 第二行：代理绑定选择器（CLI 额外展示项目目录与终端选择）
            if app.kind == .guiApp {
                guiControlsRow
            } else {
                cliControlsRow
            }

            // GUI 已运行但切换节点时的内联警告条
            if needsRestart {
                HStack(spacing: 10) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                    Text("已切换绑定代理节点，因 \(app.name) 正在运行，需重启进程才能注入新代理。")
                        .font(.caption)
                    Spacer()
                    Button("立即重启生效") {
                        Task { await appState.launchApp(app, forceRestart: true) }
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.orange)
                    .controlSize(.small)
                }
                .padding(10)
                .background(Color.orange.opacity(0.11), in: RoundedRectangle(cornerRadius: 8))
                .overlay(
                    RoundedRectangle(cornerRadius: 8)
                        .strokeBorder(Color.orange.opacity(0.35), lineWidth: 1)
                )
            }

            // 折叠查看精确注入参数 / 终端启动命令
            DisclosureGroup(
                app.kind == .guiApp ? "查看注入参数（Electron + 环境变量）" : "查看终端会话启动命令",
                isExpanded: $showInjectionPreview
            ) {
                injectionPreviewView
                    .padding(.top, 6)
            }
            .font(.caption)
            .foregroundStyle(.secondary)
        }
        .padding(16)
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.08), lineWidth: 1)
        )
        .onAppear {
            selectedDirectory = app.defaultDirectory ?? app.recentDirectories.first ?? NSHomeDirectory()
        }
    }

    @ViewBuilder
    private var appIconView: some View {
        if app.kind == .guiApp && FileManager.default.fileExists(atPath: app.executablePath) {
            Image(nsImage: NSWorkspace.shared.icon(forFile: app.executablePath))
                .resizable()
                .interpolation(.high)
                .frame(width: 42, height: 42)
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        } else {
            ZStack {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(app.kind == .cliTool ? Color.green.opacity(0.15) : Color.accentColor.opacity(0.15))
                Image(systemName: app.kind == .cliTool ? "terminal.fill" : "app.fill")
                    .font(.title3)
                    .foregroundStyle(app.kind == .cliTool ? Color.green : Color.accentColor)
            }
            .frame(width: 42, height: 42)
        }
    }

    @ViewBuilder
    private var statusPill: some View {
        if app.kind == .guiApp {
            HStack(spacing: 5) {
                Circle()
                    .fill(isGUIRunning ? Color.green : Color.secondary.opacity(0.5))
                    .frame(width: 6, height: 6)
                Text(isGUIRunning ? "运行中" : "未运行")
            }
            .font(.caption2.weight(.medium))
            .padding(.horizontal, 8)
            .padding(.vertical, 2)
            .background((isGUIRunning ? Color.green : Color.secondary).opacity(0.14), in: Capsule())
            .foregroundStyle(isGUIRunning ? .green : .secondary)
        } else {
            let count = appState.cliLaunchCountByApp[app.id] ?? 0
            Text(count > 0 ? "已启动 \(count) 次会话" : "按需唤起终端")
                .font(.caption2.weight(.medium))
                .padding(.horizontal, 8)
                .padding(.vertical, 2)
                .background((count > 0 ? Color.accentColor : Color.secondary).opacity(0.14), in: Capsule())
                .foregroundStyle(count > 0 ? Color.accentColor : Color.secondary)
        }
    }

    private var actionButtons: some View {
        HStack(spacing: 8) {
            if app.kind == .guiApp {
                Button {
                    Task { await appState.launchApp(app) }
                } label: {
                    Label(isGUIRunning ? "置前窗口" : "启动", systemImage: isGUIRunning ? "macwindow" : "play.fill")
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.regular)

                if isGUIRunning {
                    Button("重启") {
                        Task { await appState.launchApp(app, forceRestart: true) }
                    }
                    .buttonStyle(.bordered)

                    Button("停止") {
                        Task { await appState.stopGUIApp(app) }
                    }
                    .buttonStyle(.bordered)
                }
            } else {
                let termName = (app.preferredTerminal ?? appState.settings.defaultTerminal).displayName
                Button {
                    Task { await appState.launchApp(app, workingDirectory: currentDir) }
                } label: {
                    Label("在 \(termName) 启动", systemImage: "terminal")
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.regular)
            }

            Menu {
                Button("编辑配置…") {
                    appState.editingApp = app
                    appState.showAddAppSheet = true
                }
                Divider()
                Button("删除应用", role: .destructive) {
                    appState.deleteApp(id: app.id)
                }
            } label: {
                Image(systemName: "ellipsis.circle")
                    .font(.body)
            }
            .menuStyle(.borderlessButton)
            .frame(width: 24)
        }
    }

    private var guiControlsRow: some View {
        HStack(spacing: 12) {
            Text("绑定代理通道")
                .font(.caption)
                .foregroundStyle(.secondary)

            proxyBindingPicker

            if let boundProxy {
                let snap = appState.snapshots[boundProxy.id]
                HStack(spacing: 6) {
                    Circle()
                        .fill(snap?.state.isRunning == true ? Color.green : Color.secondary.opacity(0.5))
                        .frame(width: 6, height: 6)
                    if let ms = snap?.latencyMs {
                        Text("\(ms) ms")
                    } else {
                        Text(snap?.state.isRunning == true ? "就绪" : "启动时自动拉起")
                    }
                }
                .font(.system(.caption, design: .monospaced))
                .monospacedDigit()
                .foregroundStyle(.secondary)
            }

            Spacer()
        }
    }

    private var cliControlsRow: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                Text("代理")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .frame(width: 28, alignment: .leading)
                proxyBindingPicker

                Spacer(minLength: 8)

                Text("终端")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Picker("", selection: Binding(
                    get: { app.preferredTerminal ?? appState.settings.defaultTerminal },
                    set: { appState.updateCLITerminal(appId: app.id, terminal: $0) }
                )) {
                    ForEach(TerminalApp.allCases) { term in
                        Text(term.displayName).tag(term)
                    }
                }
                .labelsHidden()
                .frame(width: 125)
            }

            HStack(spacing: 10) {
                Text("目录")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .frame(width: 28, alignment: .leading)

                Picker("", selection: Binding(
                    get: { currentDir },
                    set: { newDir in
                        selectedDirectory = newDir
                        appState.updateCLIDirectory(appId: app.id, directory: newDir)
                    }
                )) {
                    let dirs = app.recentDirectories.isEmpty ? [NSHomeDirectory()] : app.recentDirectories
                    ForEach(dirs, id: \.self) { dir in
                        Text((dir as NSString).abbreviatingWithTildeInPath).tag(dir)
                    }
                }
                .labelsHidden()
                .frame(maxWidth: 360)

                Button("选择目录…") {
                    chooseFolderForCLI()
                }
                .buttonStyle(.bordered)
                .controlSize(.small)

                Spacer()
            }
        }
    }

    private var proxyBindingPicker: some View {
        Picker("", selection: Binding<UUID?>(
            get: { app.boundProxyId },
            set: { appState.updateAppBinding(appId: app.id, proxyId: $0) }
        )) {
            ForEach(appState.proxies) { p in
                Text(p.pickerLabel).tag(Optional(p.id))
            }
            Divider()
            Text("直连（不注入代理）").tag(Optional<UUID>.none)
        }
        .labelsHidden()
        .frame(maxWidth: 320)
    }

    private var injectionPreviewView: some View {
        let preview = AppLauncher.buildInjectionPreview(
            app: app,
            proxy: boundProxy,
            settings: appState.settings,
            workingDirectory: app.kind == .cliTool ? currentDir : nil
        )
        return VStack(alignment: .leading, spacing: 6) {
            if let cmd = preview.shellCommand {
                Text(cmd)
                    .font(.system(.caption, design: .monospaced))
                    .textSelection(.enabled)
                    .foregroundStyle(.primary)
            } else {
                if !preview.arguments.isEmpty {
                    Text("ARGS: \(preview.arguments.joined(separator: " "))")
                        .font(.system(.caption, design: .monospaced))
                        .textSelection(.enabled)
                }
                if !preview.environment.isEmpty {
                    let envLine = ["HTTP_PROXY", "HTTPS_PROXY", "ALL_PROXY", "NO_PROXY"]
                        .compactMap { k in preview.environment[k].map { "\(k)=\($0)" } }
                        .joined(separator: "\n")
                    Text(envLine)
                        .font(.system(.caption, design: .monospaced))
                        .textSelection(.enabled)
                        .foregroundStyle(.secondary)
                } else {
                    Text("直连模式：未注入代理参数或环境变量")
                        .font(.system(.caption, design: .monospaced))
                        .foregroundStyle(.secondary)
                }
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 8))
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .strokeBorder(Color.primary.opacity(0.08), lineWidth: 1)
        )
    }

    private func chooseFolderForCLI() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = "选择项目目录"
        if panel.runModal() == .OK, let url = panel.url {
            selectedDirectory = url.path
            appState.updateCLIDirectory(appId: app.id, directory: url.path)
        }
    }
}
