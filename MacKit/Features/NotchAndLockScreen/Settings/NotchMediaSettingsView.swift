// Derived from Atoll; GPL-3.0-or-later.
// Original settings by Richard Kunkli, 2024; MacKit host adaptation, 2026.
// See THIRD_PARTY_NOTICES.md.
import AppKit
import Defaults
import SwiftUI
import UniformTypeIdentifiers

struct NotchMediaSettingsView: View {
    private static let hideDelays: [Double] = [0, 1, 3, 5, 10, 15, 30, 60, -1]
    @Default(.pausedMediaHideDelay) private var pausedMediaHideDelay
    @Default(.idlePlayKeyApp) private var idlePlayKeyApp
    @ObservedObject private var accessibility = AccessibilityPermissionStore.shared

    var body: some View {
        Group {
            UnifiedSettingsSection("播放键") {
                SettingsRow(title: "媒体控制", subtitle: "选择无媒体活动时 F8 打开的应用") {
                    Menu {
                        Button("选择应用…", action: chooseIdlePlayKeyApp)
                        if idlePlayKeyApp != nil {
                            Button("恢复默认") { idlePlayKeyApp = nil }
                        }
                    } label: {
                        Text(idlePlayKeyAppName).lineLimit(1)
                    }
                    .fixedSize(horizontal: true, vertical: false)
                }
                if idlePlayKeyApp != nil && !accessibility.isAuthorized {
                    SettingsRow(title: "播放键需要辅助功能权限") {
                        Button("前往系统设置") { accessibility.openSystemSettings() }
                    }
                }
            }
            UnifiedSettingsSection("媒体控制") {
                Defaults.Toggle(key: .showStandardMediaControls) { Text("启用媒体控制") }
                Defaults.Toggle(key: .autoHideInactiveNotchMediaPlayer) { Text("自动隐藏未播放媒体的面板") }
                Defaults.Toggle(key: .showLyricsBelowBuiltinNotch) {
                    SettingsDescription(title: "只在常驻灵动刘海显示歌词", subtitle: "开启时优先在外接屏常驻刘海显示，否则在已启用的内建屏刘海显示横幅；关闭时所有灵动刘海均显示。")
                }
                CompactSettingsSlider(
                    value: Binding(
                        get: { Self.hideDelays.firstIndex(of: pausedMediaHideDelay).map(Double.init) ?? 2 },
                        set: { pausedMediaHideDelay = Self.hideDelays[Int($0.rounded())] }), in: 0...8, step: 1,
                    valueText: pausedMediaHideDelay < 0 ? "不收回" : "\(Int(pausedMediaHideDelay)) 秒", uniform: false
                ) {
                    Text("暂停时收回媒体面板")
                }
                Defaults.Toggle(key: .hideLyricsWhenPaused) {
                    SettingsDescription(title: "暂停时收回歌词横幅", subtitle: "设置暂停时不收回媒体面板时，开启此选项可收回歌词横幅。")
                }
                .disabled(pausedMediaHideDelay >= 0)

            }
            UnifiedSettingsSection("手势控制") {
                Defaults.Toggle(key: .swipeToChangeTrack) {
                    SettingsDescription(title: "启用左右滑动切歌", subtitle: "悬停在灵动刘海或展开后的媒体控制区域时，双指向左滑动切换下一首，向右滑动切换上一首。")
                }
            }
        }
        .onAppear { accessibility.refreshStatus() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            accessibility.refreshStatus()
        }
    }

    private var idlePlayKeyAppName: String {
        guard let idlePlayKeyApp else { return "系统默认" }
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: idlePlayKeyApp) else {
            return idlePlayKeyApp
        }
        return FileManager.default.displayName(atPath: url.path)
    }

    private func chooseIdlePlayKeyApp() {
        let panel = NSOpenPanel()
        panel.title = "选择播放键要打开的应用"
        panel.prompt = "选择"
        panel.allowedContentTypes = [.applicationBundle]
        panel.directoryURL = FileManager.default.urls(for: .applicationDirectory, in: .localDomainMask).first
        guard panel.runModal() == .OK, let url = panel.url, let appID = Bundle(url: url)?.bundleIdentifier else {
            return
        }
        idlePlayKeyApp = appID
    }
}
