import SwiftUI
import MagicCore

/// 代理与节点管理视图（上区：自有海外服务器独立隔离；下区：Clash Verge 共用出口联动）
struct ProxiesView: View {
    @Environment(AppState.self) private var appState

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                isolatedServersSection
                Divider()
                clashVergeSection
            }
            .padding(22)
        }
        .background(Color(nsColor: .windowBackgroundColor))
    }

    // MARK: 区块 1：自有海外服务器（独立端口隔离）

    private var isolatedServersSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                VStack(alignment: .leading, spacing: 3) {
                    Text("自有海外服务器（独立端口隔离）")
                        .font(.headline)
                    Text("每个节点独占一个本地免密混合代理桥（同时支持 HTTP + SOCKS5），可为不同 App 绑定不同地区出口 IP")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button {
                    appState.editingServer = nil
                    appState.showAddServerSheet = true
                } label: {
                    Label("添加服务器", systemImage: "plus")
                }
                .buttonStyle(.borderedProminent)
            }

            if appState.isolatedServers.isEmpty {
                VStack(spacing: 10) {
                    Image(systemName: "server.rack")
                        .font(.title2)
                        .foregroundStyle(.secondary)
                    Text("尚未添加自有海外服务器")
                        .font(.callout.weight(.medium))
                    Text("支持添加 SSH 隧道（ssh -D）或手动 HTTP / SOCKS5 代理，密码仅存 macOS Keychain。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Button("添加第一台海外服务器") {
                        appState.editingServer = nil
                        appState.showAddServerSheet = true
                    }
                    .buttonStyle(.borderedProminent)
                    .padding(.top, 4)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 28)
                .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 12))
                .overlay(
                    RoundedRectangle(cornerRadius: 12)
                        .strokeBorder(Color.primary.opacity(0.08), lineWidth: 1)
                )
            } else {
                VStack(spacing: 10) {
                    ForEach(appState.isolatedServers) { server in
                        ServerRowCard(profile: server)
                    }
                }
            }
        }
    }

    // MARK: 区块 2：Clash Verge 联动（共用出口）

    private var clashVergeSection: some View {
        @Bindable var state = appState

        return VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 8) {
                        Text("Clash Verge 联动（共用出口）")
                            .font(.headline)
                        Text(appState.clashOnline ? (appState.clashDiscovery?.sourceDescription ?? "已连接") : "未连接控制器")
                            .font(.caption2.weight(.medium))
                            .padding(.horizontal, 8)
                            .padding(.vertical, 2)
                            .background((appState.clashOnline ? Color.green : Color.orange).opacity(0.14), in: Capsule())
                            .foregroundStyle(appState.clashOnline ? .green : .orange)
                    }
                    Text("混合端口 127.0.0.1:\(String(appState.clashProfile?.localMixedPort ?? 7897)) · 不改写 Clash 配置文件 · 绑定 Clash 的 App 共用下方所选节点")
                        .font(.system(.caption, design: .monospaced))
                        .foregroundStyle(.secondary)
                }

                Spacer()

                HStack(spacing: 8) {
                    if !appState.clashGroups.isEmpty {
                        Picker("代理组", selection: $state.selectedClashGroupName) {
                            ForEach(appState.clashGroups) { g in
                                Text(g.name).tag(g.name)
                            }
                        }
                        .labelsHidden()
                        .frame(width: 150)
                    }

                    Button {
                        Task { await appState.refreshClashVerge() }
                    } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                    .buttonStyle(.bordered)
                    .disabled(appState.isRefreshingClash)
                    .help("重新探测并同步 Clash Verge 节点")

                    Button(appState.isTestingClashLatency ? "测速中…" : "全部测速") {
                        Task { await appState.testCurrentClashGroupLatencies() }
                    }
                    .buttonStyle(.bordered)
                    .disabled(!appState.clashOnline || appState.isTestingClashLatency)
                }
            }

            if let group = appState.currentClashGroup, appState.clashOnline {
                let columns = [GridItem(.adaptive(minimum: 175, maximum: 240), spacing: 10)]
                LazyVGrid(columns: columns, spacing: 10) {
                    ForEach(group.nodes) { node in
                        let isSelected = node.name == group.currentNode
                        Button {
                            Task { await appState.selectClashNode(node.name) }
                        } label: {
                            VStack(alignment: .leading, spacing: 8) {
                                HStack {
                                    Text(node.name)
                                        .font(.callout.weight(isSelected ? .semibold : .regular))
                                        .lineLimit(1)
                                    Spacer(minLength: 4)
                                    if isSelected {
                                        Circle()
                                            .fill(Color.accentColor)
                                            .frame(width: 7, height: 7)
                                    }
                                }
                                HStack {
                                    Text(isSelected ? "当前出口" : node.type)
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                    Spacer()
                                    if let ms = node.delayMs {
                                        Text("\(ms) ms")
                                            .font(.system(.caption, design: .monospaced))
                                            .monospacedDigit()
                                            .foregroundStyle(ms < 120 ? .green : (ms < 300 ? .orange : .red))
                                    } else {
                                        Text("—")
                                            .font(.system(.caption, design: .monospaced))
                                            .foregroundStyle(.secondary)
                                    }
                                }
                            }
                            .padding(11)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(
                                isSelected ? Color.accentColor.opacity(0.14) : Color(nsColor: .controlBackgroundColor),
                                in: RoundedRectangle(cornerRadius: 10, style: .continuous)
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: 10, style: .continuous)
                                    .strokeBorder(isSelected ? Color.accentColor : Color.primary.opacity(0.08), lineWidth: isSelected ? 1.5 : 1)
                            )
                        }
                        .buttonStyle(.plain)
                    }
                }
            } else {
                HStack(spacing: 12) {
                    Image(systemName: "bolt.slash")
                        .foregroundStyle(.orange)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("未检测到在线的 Clash Verge 控制器")
                            .font(.callout.weight(.medium))
                        Text("请确认 Clash Verge 已启动；若使用非默认控制器地址，可在「偏好设置」中手动填写。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("重新连接") {
                        Task { await appState.refreshClashVerge() }
                    }
                    .buttonStyle(.bordered)
                }
                .padding(14)
                .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 12))
                .overlay(
                    RoundedRectangle(cornerRadius: 12)
                        .strokeBorder(Color.primary.opacity(0.08), lineWidth: 1)
                )
            }
        }
    }
}

/// 单台自有海外服务器卡片行
private struct ServerRowCard: View {
    @Environment(AppState.self) private var appState
    let profile: ProxyProfile

    private var snap: ProxyRuntimeSnapshot {
        appState.snapshots[profile.id] ?? ProxyRuntimeSnapshot()
    }

    private var boundNames: String {
        let names = appState.boundApps(for: profile.id).map(\.name)
        return names.isEmpty ? "未绑定应用" : "绑定: " + names.joined(separator: ", ")
    }

    var body: some View {
        HStack(spacing: 12) {
            Text(profile.regionFlag)
                .font(.title2)
                .frame(width: 38, height: 38)
                .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 9))
                .overlay(
                    RoundedRectangle(cornerRadius: 9)
                        .strokeBorder(Color.primary.opacity(0.08), lineWidth: 1)
                )

            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 7) {
                    Text(profile.name)
                        .font(.callout.weight(.semibold))

                    Text(profile.kind.displayName)
                        .font(.caption2)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 5))
                        .foregroundStyle(.secondary)

                    Text(":\(String(profile.localMixedPort))")
                        .font(.system(.caption, design: .monospaced).weight(.medium))
                        .monospacedDigit()
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Color.accentColor.opacity(0.14), in: RoundedRectangle(cornerRadius: 5))
                        .foregroundStyle(Color.accentColor)

                    Text(boundNames)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }

                HStack(spacing: 8) {
                    Text(profile.upstream.endpointSummary)
                        .font(.system(.caption, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)

                    if let ip = snap.exitIP {
                        Text("· 出口 \(ip) \(snap.exitRegion ?? "")")
                            .font(.system(.caption, design: .monospaced))
                            .foregroundStyle(.secondary)
                    }
                }

                if case let .error(errMsg) = snap.state {
                    Text(errMsg)
                        .font(.caption2)
                        .foregroundStyle(.red)
                        .lineLimit(2)
                }
            }

            Spacer(minLength: 8)

            HStack(spacing: 10) {
                if case .starting = snap.state {
                    ProgressView()
                        .controlSize(.small)
                } else if snap.state.isRunning {
                    Text(snap.latencyMs.map { "\($0) ms" } ?? "运行中")
                        .font(.system(.caption, design: .monospaced))
                        .monospacedDigit()
                        .foregroundStyle(.green)
                } else {
                    Text("已休眠")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Button("测速") {
                    Task { await appState.probeSingleProxy(profile) }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(!snap.state.isRunning)

                Toggle("", isOn: Binding(
                    get: { snap.state.isRunning },
                    set: { newVal in
                        guard newVal != snap.state.isRunning else { return }
                        Task { await appState.toggleProxy(profile) }
                    }
                ))
                .toggleStyle(.switch)
                .labelsHidden()

                Menu {
                    Button("编辑节点…") {
                        appState.editingServer = profile
                        appState.showAddServerSheet = true
                    }
                    Divider()
                    Button("删除节点", role: .destructive) {
                        appState.deleteServer(profile)
                    }
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
                .menuStyle(.borderlessButton)
                .frame(width: 22)
            }
        }
        .padding(13)
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.08), lineWidth: 1)
        )
    }
}
