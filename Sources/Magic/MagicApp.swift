import SwiftUI
import AppKit

/// macOS 应用生命周期代理（确保关闭主窗口时退回菜单栏常驻，彻底退出时清理全部 ssh 隧道与桥接进程）
final class MagicAppDelegate: NSObject, NSApplicationDelegate {
    weak var appState: AppState?

    func applicationDidFinishLaunching(_ notification: Notification) {
        // 确保作为常规 GUI 应用（支持主窗口 + Dock + 菜单栏双形态）激活
        NSApp.setActivationPolicy(.regular)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        // 关闭主窗口后保持顶部菜单栏常驻运行
        return false
    }

    func applicationWillTerminate(_ notification: Notification) {
        Task { @MainActor in
            appState?.cleanupOnTerminate()
        }
        // 同步保底清理，防止主队列未及调度导致 ssh 孤儿进程
        appState?.runtimeManager.stopAll()
    }
}

@main
struct MagicApp: App {
    @NSApplicationDelegateAdaptor(MagicAppDelegate.self) private var appDelegate
    @State private var appState = AppState()

    init() {
        // 在初始化后立即挂载状态引用到 AppDelegate
    }

    var body: some Scene {
        WindowGroup("Magic", id: "main") {
            MainWindowView()
                .environment(appState)
                .frame(minWidth: 840, minHeight: 560)
                .onAppear {
                    appDelegate.appState = appState
                }
        }
        .defaultSize(width: 980, height: 650)
        .windowStyle(.titleBar)
        .commands {
            CommandGroup(replacing: .newItem) {
                Button("添加自有海外服务器…") {
                    appState.editingServer = nil
                    appState.showAddServerSheet = true
                }
                .keyboardShortcut("n", modifiers: [.command])

                Button("添加受管应用…") {
                    appState.editingApp = nil
                    appState.showAddAppSheet = true
                }
                .keyboardShortcut("n", modifiers: [.command, .shift])
            }
        }

        // 顶部菜单栏常驻快捷面板（必须判断值变化，防止 NSStatusItem KVO 回写触发 @Observable 死循环）
        MenuBarExtra(isInserted: Binding(
            get: { appState.settings.showMenuBarExtra },
            set: { newVal in
                guard newVal != appState.settings.showMenuBarExtra else { return }
                appState.settings.showMenuBarExtra = newVal
                appState.saveConfiguration()
            }
        )) {
            MenuBarPopoverView()
                .environment(appState)
                .onAppear {
                    appDelegate.appState = appState
                    appState.refreshRunningGUIApps()
                }
        } label: {
            HStack(spacing: 4) {
                Image(systemName: "square.stack.3d.up.fill")
                if appState.onlineIsolatedCount > 0 {
                    Text("\(appState.onlineIsolatedCount)")
                        .font(.system(.caption, design: .monospaced))
                        .monospacedDigit()
                }
            }
        }
        .menuBarExtraStyle(.window)
    }
}
