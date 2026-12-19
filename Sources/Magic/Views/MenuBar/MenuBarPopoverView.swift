import SwiftUI
import AppKit
import MagicCore

/// 顶部菜单栏常驻快捷面板（340pt 紧凑原生 Popover）
struct MenuBarPopoverView: View {
    @Environment(AppState.self) private var appState
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            // 顶部标题与主窗口入口
            HStack {
                HStack(spacing: 7) {
                    Image(systemName: "square.stack.3d.up.fill")
                        .foregroundStyle(Color.accentColor)
                    Text("Magic")
                        .font(.headline)
                    Text(appState.onlineIsolatedCount > 0 || appState.clashOnline ? "就绪" : "待机")
                        .font(.caption2.weight(.medium))
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(Color.green.opacity(0.14), in: Capsule())
                        .foregroundStyle(.green)
                }
                Spacer()
                Button("打开主控台 ↗") {
                    openMainWindow(tab: nil)
                }
                .buttonStyle(.borderless)
                .font(.caption)
                .foregroundStyle(Color.accentColor)
            }

            Divider()

            // 快速启动区
            VStack(alignment: .leading, spacing: 8) {
                Text("快速启动")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)

                ForEach(appState.apps) { app in
                    MenuBarAppRow(app: app)
                }
            }

            Divider()

            // 代理通道快览与 Clash 节点快速切换
            VStack(alignment: .leading, spacing: 8) {
                Text("代理通道快览")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)

                if appState.isolatedServers.isEmpty {
                    Text("尚未添加自有海外服务器（可在主控台添加）")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(appState.isolatedServers) { srv in
                        let snap = appState.snapshots[srv.id]
                        let isOn = snap?.state.isRunning == true
                        HStack(spacing: 8) {
                            Circle()
                                .fill(isOn ? Color.green : Color.secondary.opacity(0.45))
                                .frame(width: 7, height: 7)
                            Text("\(srv.regionFlag) \(srv.name)")
                                .font(.caption)
                                .lineLimit(1)
                            Spacer()
                            Text(":\(String(srv.localMixedPort))")
                                .font(.system(.caption, design: .monospaced))
                                .monospacedDigit()
                                .foregroundStyle(.secondary)
                            if let ms = snap?.latencyMs, isOn {
                                Text("\(ms)ms")
                                    .font(.system(.caption2, design: .monospaced))
                                    .monospacedDigit()
                                    .foregroundStyle(.green)
                            }
                            Toggle("", isOn: Binding(
                                get: { isOn },
                                set: { newVal in
                                    guard newVal != isOn else { return }
                                    Task { await appState.toggleProxy(srv) }
                                }
                            ))
                            .toggleStyle(.switch)
                            .controlSize(.mini)
                            .labelsHidden()
                        }
                    }
                }

                if let group = appState.currentClashGroup, appState.clashOnline {
                    HStack {
                        Text("Clash 节点")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Spacer()
                        Picker("", selection: Binding(
                            get: { group.currentNode },
                            set: { newNode in
                                guard newNode != group.currentNode else { return }
                                Task { await appState.selectClashNode(newNode) }
                            }
                        )) {
                            ForEach(group.nodes) { node in
                                let suffix = node.delayMs.map { " (\($0)ms)" } ?? ""
                                Text("\(node.name)\(suffix)").tag(node.name)
                            }
                        }
                        .labelsHidden()
                        .frame(width: 195)
                    }
                }
            }

            Divider()

            // 底部快捷操作栏
            HStack {
                Button("自检与日志") {
                    openMainWindow(tab: .diagnostics)
                }
                .buttonStyle(.borderless)
                .font(.caption)

                Spacer()

                if appState.onlineIsolatedCount > 0 {
                    Button("停止全部隧道") {
                        appState.stopAllIsolatedTunnels()
                    }
                    .buttonStyle(.borderless)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }

                Button("退出") {
                    appState.cleanupOnTerminate()
                    NSApp.terminate(nil)
                }
                .buttonStyle(.borderless)
                .font(.caption)
                .foregroundStyle(.red)
            }
        }
        .padding(14)
        .frame(width: 340)
    }

    private func openMainWindow(tab: SidebarTab?) {
        if let tab {
            appState.selectedTab = tab
        }
        openWindow(id: "main")
        NSApp.activate(ignoringOtherApps: true)
    }
}

/// 菜单栏内单个应用的紧凑快捷启动行
private struct MenuBarAppRow: View {
    @Environment(AppState.self) private var appState
    let app: ManagedApp

    private var boundProxy: ProxyProfile? {
        appState.proxy(for: app.boundProxyId)
    }

    private var isGUIRunning: Bool {
        appState.runningGUIAppIds.contains(app.id)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Circle()
                    .fill(app.kind == .guiApp ? (isGUIRunning ? Color.green : Color.secondary.opacity(0.45)) : Color.accentColor)
                    .frame(width: 7, height: 7)

                VStack(alignment: .leading, spacing: 2) {
                    Text(app.name)
                        .font(.callout.weight(.medium))
                        .lineLimit(1)
                    Text(boundProxy.map { "\($0.regionFlag) \($0.name) (:\($0.localMixedPort))" } ?? "直连")
                        .font(.system(.caption2, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }

                Spacer()

                Button {
                    Task { await appState.launchApp(app) }
                } label: {
                    Text(app.kind == .cliTool ? (app.preferredTerminal ?? appState.settings.defaultTerminal).rawValue : (isGUIRunning ? "置前" : "启动"))
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
            }

            if app.kind == .cliTool {
                let dirs = app.recentDirectories.isEmpty ? [NSHomeDirectory()] : app.recentDirectories
                Picker("", selection: Binding(
                    get: { app.defaultDirectory ?? dirs.first ?? NSHomeDirectory() },
                    set: { appState.updateCLIDirectory(appId: app.id, directory: $0) }
                )) {
                    ForEach(dirs, id: \.self) { dir in
                        Text((dir as NSString).abbreviatingWithTildeInPath).tag(dir)
                    }
                }
                .labelsHidden()
                .controlSize(.small)
            }
        }
        .padding(9)
        .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.07), lineWidth: 1)
        )
    }
}
