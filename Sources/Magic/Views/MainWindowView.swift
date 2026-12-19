import SwiftUI
import MagicCore

/// 主控台窗口（OrbStack / Raycast 原生工程风 NavigationSplitView）
struct MainWindowView: View {
    @Environment(AppState.self) private var appState

    var body: some View {
        @Bindable var state = appState

        NavigationSplitView {
            sidebarContent
                .navigationSplitViewColumnWidth(min: 200, ideal: 216, max: 240)
        } detail: {
            ZStack(alignment: .bottomTrailing) {
                detailContent
                    .frame(maxWidth: .infinity, maxHeight: .infinity)

                // 轻量化原生 Toast 反馈条
                if let toast = appState.toastMessage {
                    HStack(spacing: 8) {
                        Circle()
                            .fill(Color.accentColor)
                            .frame(width: 7, height: 7)
                        Text(toast)
                            .font(.callout)
                            .lineLimit(2)
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 9)
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .strokeBorder(Color.primary.opacity(0.12), lineWidth: 1)
                    )
                    .shadow(color: .black.opacity(0.14), radius: 12, y: 4)
                    .padding(18)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
                }
            }
            .animation(.easeInOut(duration: 0.2), value: appState.toastMessage)
        }
        .toolbar {
            ToolbarItemGroup(placement: .primaryAction) {
                // 顶部 Clash 状态药丸
                Button {
                    appState.selectedTab = .proxies
                    Task { await appState.refreshClashVerge() }
                } label: {
                    HStack(spacing: 6) {
                        Circle()
                            .fill(appState.clashOnline ? Color.green : Color.secondary)
                            .frame(width: 7, height: 7)
                        Text("Clash :\(String(appState.clashProfile?.localMixedPort ?? 7897))")
                            .font(.system(.caption, design: .monospaced))
                            .monospacedDigit()
                        Text("· \(appState.currentClashNodeDisplay)")
                            .font(.caption)
                            .lineLimit(1)
                            .frame(maxWidth: 130, alignment: .leading)
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                }
                .buttonStyle(.bordered)
                .help("点击查看或刷新 Clash Verge 节点状态")

                Button {
                    appState.editingServer = nil
                    appState.showAddServerSheet = true
                } label: {
                    Label("添加节点", systemImage: "plus")
                }
                .buttonStyle(.borderedProminent)
            }
        }
        .sheet(isPresented: $state.showAddServerSheet) {
            AddServerSheet(editingProfile: appState.editingServer)
                .environment(appState)
        }
        .sheet(isPresented: $state.showAddAppSheet) {
            AddAppSheet(editingApp: appState.editingApp)
                .environment(appState)
        }
        .alert(
            item: $state.pendingConflict
        ) { conflict in
            Alert(
                title: Text("\(conflict.app.name) 已在旧节点下运行"),
                message: Text(
                    "当前进程运行于 \(conflict.currentProxyName)，新选择的出口为 \(conflict.targetProxyName)。macOS 无法向运行中的 Electron 进程热注入新代理，是否重启以生效？"
                ),
                primaryButton: .default(Text("重启以应用新节点")) {
                    Task {
                        await appState.launchApp(conflict.app, forceRestart: true)
                    }
                },
                secondaryButton: .cancel(Text("仅切换到已有窗口")) {
                    appState.activateExistingGUI(conflict.app)
                }
            )
        }
    }

    // MARK: 左侧毛玻璃导航栏

    private var sidebarContent: some View {
        @Bindable var state = appState

        return VStack(spacing: 0) {
            List(selection: $state.selectedTab) {
                Section("工作台") {
                    ForEach(SidebarTab.allCases) { tab in
                        HStack {
                            Label(tab.rawValue, systemImage: tab.iconName)
                            Spacer()
                            if tab == .apps {
                                Text("\(appState.apps.count)")
                                    .font(.system(.caption2, design: .monospaced))
                                    .monospacedDigit()
                                    .foregroundStyle(.secondary)
                            } else if tab == .proxies && appState.onlineIsolatedCount > 0 {
                                Text("\(appState.onlineIsolatedCount) 在线")
                                    .font(.system(.caption2, design: .monospaced))
                                    .monospacedDigit()
                                    .foregroundStyle(.green)
                            }
                        }
                        .tag(tab)
                    }
                }
            }
            .listStyle(.sidebar)

            // 侧边栏底部实时状态汇总卡片
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("独立隔离桥")
                        .foregroundStyle(.secondary)
                    Spacer()
                    Text("\(appState.onlineIsolatedCount) / \(appState.isolatedServers.count) 运行")
                        .font(.system(.caption, design: .monospaced))
                        .monospacedDigit()
                        .foregroundStyle(appState.onlineIsolatedCount > 0 ? .green : .secondary)
                }
                HStack {
                    Text("Clash Verge")
                        .foregroundStyle(.secondary)
                    Spacer()
                    HStack(spacing: 5) {
                        Circle()
                            .fill(appState.clashOnline ? Color.green : Color.orange)
                            .frame(width: 6, height: 6)
                        Text(appState.clashOnline ? "已联动" : "未连接")
                            .foregroundStyle(appState.clashOnline ? .green : .secondary)
                    }
                }
                Divider()
                HStack {
                    Text("内网直连保护")
                        .foregroundStyle(.secondary)
                    Spacer()
                    Text("192.168/16")
                        .font(.system(.caption, design: .monospaced))
                        .foregroundStyle(.secondary)
                }
            }
            .font(.caption)
            .padding(12)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.08), lineWidth: 1)
            )
            .padding(12)
        }
    }

    // MARK: 右侧详情视图分发

    @ViewBuilder
    private var detailContent: some View {
        switch appState.selectedTab {
        case .apps:
            AppsDashboardView()
        case .proxies:
            ProxiesView()
        case .diagnostics:
            DiagnosticsView()
        case .settings:
            SettingsView()
        }
    }
}
