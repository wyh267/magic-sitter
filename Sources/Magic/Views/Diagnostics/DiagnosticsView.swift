import SwiftUI
import AppKit
import MagicCore

/// 连通性自检与实时运行日志视图
struct DiagnosticsView: View {
    @Environment(AppState.self) private var appState

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                headerRow
                diagnosticsTableCard
                noProxyBanner
                liveLogsCard
            }
            .padding(22)
        }
        .background(Color(nsColor: .windowBackgroundColor))
    }

    private var headerRow: some View {
        HStack {
            VStack(alignment: .leading, spacing: 3) {
                Text("AI 服务连通性与出口 IP 自检")
                    .font(.headline)
                Text("通过各通道本地混合端口并发探测延迟、公网出口 IP 与 AI 端点可达性（不消耗任何 API Token）")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Button {
                Task { await appState.runAllDiagnostics() }
            } label: {
                if appState.isRunningDiagnostics {
                    HStack(spacing: 6) {
                        ProgressView().controlSize(.small)
                        Text("探测中…")
                    }
                } else {
                    Label("一键全部复检", systemImage: "stethoscope")
                }
            }
            .buttonStyle(.borderedProminent)
            .disabled(appState.isRunningDiagnostics)
        }
    }

    private var diagnosticsTableCard: some View {
        VStack(spacing: 0) {
            // 表头
            HStack(spacing: 12) {
                Text("代理通道").frame(maxWidth: .infinity, alignment: .leading)
                Text("本地端口").frame(width: 72, alignment: .leading)
                Text("出口 IP / 归属").frame(width: 155, alignment: .leading)
                Text("OpenAI API").frame(width: 96, alignment: .leading)
                Text("Google AI").frame(width: 96, alignment: .leading)
                Text("绑定应用").frame(width: 110, alignment: .leading)
            }
            .font(.caption.weight(.medium))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 14)
            .padding(.vertical, 10)

            Divider()

            ForEach(appState.proxies) { proxy in
                let snap = appState.snapshots[proxy.id]
                let report = appState.diagnosticReports[proxy.id]
                let isOnline = snap?.state.isRunning == true || (proxy.kind == .clashVerge && appState.clashOnline)
                let boundNames = appState.boundApps(for: proxy.id).map(\.name).joined(separator: ", ")

                HStack(spacing: 12) {
                    HStack(spacing: 6) {
                        Text(proxy.regionFlag)
                        Text(proxy.name)
                            .lineLimit(1)
                    }
                    .font(.callout.weight(.medium))
                    .frame(maxWidth: .infinity, alignment: .leading)

                    Text(":\(String(proxy.localMixedPort))")
                        .font(.system(.caption, design: .monospaced))
                        .monospacedDigit()
                        .foregroundStyle(Color.accentColor)
                        .frame(width: 72, alignment: .leading)

                    Group {
                        if let ip = report?.exitIP ?? snap?.exitIP {
                            let cc = report?.exitCountry ?? snap?.exitRegion ?? ""
                            Text(cc.isEmpty ? ip : "\(ip) (\(cc))")
                        } else {
                            Text(isOnline ? "点击复检" : "通道休眠")
                        }
                    }
                    .font(.system(.caption, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .frame(width: 155, alignment: .leading)

                    probeCell(report?.openAIProbe)
                        .frame(width: 96, alignment: .leading)

                    probeCell(report?.googleAIProbe)
                        .frame(width: 96, alignment: .leading)

                    Text(boundNames.isEmpty ? "未绑定" : boundNames)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .frame(width: 110, alignment: .leading)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)

                if proxy.id != appState.proxies.last?.id {
                    Divider()
                }
            }
        }
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.08), lineWidth: 1)
        )
    }

    @ViewBuilder
    private func probeCell(_ probe: EndpointProbeResult?) -> some View {
        if let probe {
            HStack(spacing: 5) {
                Circle()
                    .fill(probe.reachable ? Color.green : Color.red)
                    .frame(width: 6, height: 6)
                Text(probe.reachable ? (probe.latencyMs.map { "\($0) ms" } ?? "可达") : "不可达")
                    .font(.system(.caption, design: .monospaced))
                    .monospacedDigit()
                    .foregroundStyle(probe.reachable ? .green : .red)
            }
            .help(probe.detail)
        } else {
            Text("—")
                .font(.system(.caption, design: .monospaced))
                .foregroundStyle(.secondary)
        }
    }

    private var noProxyBanner: some View {
        HStack(spacing: 10) {
            Circle()
                .fill(Color.green)
                .frame(width: 8, height: 8)
            Text("内网直连保护已生效 (NO_PROXY)")
                .font(.callout.weight(.medium))
            Spacer()
            Text(appState.settings.noProxyEnvValue)
                .font(.system(.caption, design: .monospaced))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.tail)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 11)
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.08), lineWidth: 1)
        )
    }

    private var liveLogsCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("实时运行日志")
                    .font(.callout.weight(.semibold))
                Text("(\(appState.logs.count))")
                    .font(.system(.caption, design: .monospaced))
                    .foregroundStyle(.secondary)
                Spacer()
                Button("复制全部") {
                    let text = appState.logs
                        .map { "[\($0.formattedTime)] [\($0.level.rawValue)] [\($0.category)] \($0.message)" }
                        .joined(separator: "\n")
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(text, forType: .string)
                    appState.showToast("已复制运行日志到剪贴板")
                }
                .buttonStyle(.borderless)
                .font(.caption)

                Button("清空") {
                    appState.clearLogs()
                }
                .buttonStyle(.borderless)
                .font(.caption)
                .foregroundStyle(.secondary)
            }

            ScrollView {
                LazyVStack(alignment: .leading, spacing: 6) {
                    if appState.logs.isEmpty {
                        Text("暂无运行日志")
                            .font(.system(.caption, design: .monospaced))
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(appState.logs) { entry in
                            HStack(alignment: .top, spacing: 8) {
                                Text("[\(entry.formattedTime)]")
                                    .foregroundStyle(.secondary)
                                Text(entry.level.rawValue)
                                    .fontWeight(.semibold)
                                    .foregroundStyle(color(for: entry.level))
                                    .frame(width: 36, alignment: .leading)
                                Text("[\(entry.category)]")
                                    .foregroundStyle(.secondary)
                                Text(entry.message)
                                    .textSelection(.enabled)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                            .font(.system(.caption, design: .monospaced))
                        }
                    }
                }
                .padding(12)
            }
            .frame(minHeight: 200, maxHeight: 280)
            .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 8))
            .overlay(
                RoundedRectangle(cornerRadius: 8)
                    .strokeBorder(Color.primary.opacity(0.08), lineWidth: 1)
            )
        }
        .padding(14)
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.08), lineWidth: 1)
        )
    }

    private func color(for level: LogLevel) -> Color {
        switch level {
        case .info: return .accentColor
        case .success: return .green
        case .warning: return .orange
        case .error: return .red
        }
    }
}
