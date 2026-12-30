// SPDX-License-Identifier: GPL-3.0-or-later
// Based in part on implementation mechanisms from Vorssaint.
// Copyright (C) 2026 Vorssaint; modifications Copyright (C) 2026 youyeyejie.
// Adapted for MacKit; provenance and license update: 2026-11-04.
// See THIRD_PARTY_NOTICES.md and LICENSES/Vorssaint-GPL-3.0.txt.
import AppKit
import CoreGraphics
import QuartzCore
import Observation
import SwiftUI

@MainActor @Observable
final class WindowSwitcherService: FeatureModule {
    enum Mode { case applications, applicationWindows }

    let id = FeatureID.windowSwitcher
    private(set) var enabled = UserDefaults.standard.bool(forKey: "windowSwitcher.enabled")
    private(set) var applicationWindowsEnabled =
        (UserDefaults.standard.object(forKey: "windowSwitcher.applicationWindowsEnabled") as? Bool)
        ?? UserDefaults.standard.bool(forKey: "windowSwitcher.enabled")
    var hasEnabledShortcut: Bool { enabled || applicationWindowsEnabled }
    private(set) var showWindowlessApps =
        (UserDefaults.standard.object(forKey: "windowSwitcher.showWindowlessApps") as? Bool) ?? true
    private(set) var buttonsEnabled =
        (UserDefaults.standard.object(forKey: "windowSwitcher.buttonsEnabled") as? Bool) ?? true
    private var quitConfirmation: NSAlert?
    private var bulkQuitChordHeld = false
    private(set) var running = false
    private(set) var items: [WindowItem] = []
    private(set) var selectedIndex = 0
    private(set) var mode: Mode = .applications
    private(set) var previews: [CGWindowID: NSImage] = [:]
    private(set) var message: String?

    private var tap: CFMachPort?
    private var source: CFRunLoopSource?
    private var panel: NSPanel?
    private var suspended = false
    private var sessionTask: Task<Void, Never>?
    private var refreshTask: Task<Void, Never>?
    private let thumbnails = DockThumbnailStore()
    private var releaseTask: Task<Void, Never>?
    private var pendingCommit = false
    private var suppressCommit = false
    private var actedOn = Set<String>()
    private var pendingAction: Task<Void, Never>?
    private var steps = 0
    private(set) var columns = 4
    private var sessionID = UUID()
    private var selectedPID: pid_t?
    private var lastHoverPoint = CGPoint.zero

    var isAvailable: Bool { AXIsProcessTrusted() }

    init() {
        sync()
    }

    func setEnabled(_ value: Bool) {
        // Preserve the inherited setting before changing the old shared preference.
        UserDefaults.standard.set(applicationWindowsEnabled, forKey: "windowSwitcher.applicationWindowsEnabled")
        enabled = value
        UserDefaults.standard.set(value, forKey: "windowSwitcher.enabled")
        if !value, running, mode == .applications { closeSession() }
        sync()
    }

    func setApplicationWindowsEnabled(_ value: Bool) {
        applicationWindowsEnabled = value
        UserDefaults.standard.set(value, forKey: "windowSwitcher.applicationWindowsEnabled")
        if !value, running, mode == .applicationWindows { closeSession() }
        sync()
    }

    func setShowWindowlessApps(_ value: Bool) {
        showWindowlessApps = value
        UserDefaults.standard.set(value, forKey: "windowSwitcher.showWindowlessApps")
    }

    func setButtonsEnabled(_ value: Bool) {
        buttonsEnabled = value
        UserDefaults.standard.set(value, forKey: "windowSwitcher.buttonsEnabled")
    }

    func canQuit(_ item: WindowItem) -> Bool {
        if item.ownerPID == getpid() { return true }
        return AppQuitPolicy.allows(
            bundleID: NSRunningApplication(processIdentifier: item.ownerPID)?.bundleIdentifier,
            ownBundleID: Bundle.main.bundleIdentifier)
    }

    func setSuspended(_ value: Bool) {
        suspended = value
        if value { stop() }
        sync()
    }

    func hover(index: Int) {
        let point = NSEvent.mouseLocation
        guard point != lastHoverPoint else { return }
        lastHoverPoint = point
        select(index: index)
    }

    func select(index: Int) {
        guard items.indices.contains(index) else { return }
        if selectedIndex != index { suppressCommit = false }
        selectedIndex = index
        if previews[items[index].id] == nil { schedulePreviews() }

    }

    func start() {
        guard hasEnabledShortcut, !suspended, tap == nil else { return }
        guard AXIsProcessTrusted() else {
            message = "需要辅助功能权限才能监听窗口切换快捷键。"
            return
        }
        let mask =
            CGEventMask(1 << CGEventType.keyDown.rawValue)
            | CGEventMask(1 << CGEventType.keyUp.rawValue)
            | CGEventMask(1 << CGEventType.flagsChanged.rawValue)
        guard
            let tap = CGEvent.tapCreate(
                tap: .cgSessionEventTap,
                place: .headInsertEventTap,
                options: .defaultTap,
                eventsOfInterest: mask,
                callback: { _, type, event, info in
                    guard let info else { return Unmanaged.passUnretained(event) }
                    let service = Unmanaged<WindowSwitcherService>.fromOpaque(info).takeUnretainedValue()
                    let consumed = MainActor.assumeIsolated { service.handle(type: type, event: event) == nil }
                    return consumed ? nil : Unmanaged.passUnretained(event)
                }, userInfo: Unmanaged.passUnretained(self).toOpaque())
        else {
            message = "无法建立窗口切换输入监听。"
            return
        }
        WindowRecency.shared.start(.switcher)
        self.tap = tap
        let source = CFMachPortCreateRunLoopSource(nil, tap, 0)
        self.source = source
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        message = nil
    }

    func sync() {
        if hasEnabledShortcut, !suspended { start() } else { stop() }
    }

    func stop() {
        WindowRecency.shared.stop(.switcher)
        closeSession()
        if quitConfirmation != nil { NSApp.abortModal() }
        quitConfirmation?.window.close()
        quitConfirmation = nil
        if let tap {
            CGEvent.tapEnable(tap: tap, enable: false)
            CFMachPortInvalidate(tap)
        }
        if let source { CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes) }
        tap = nil
        source = nil
        running = false
    }

    private func handle(type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let tap { CGEvent.tapEnable(tap: tap, enable: true) }
            return Unmanaged.passUnretained(event)
        }
        guard hasEnabledShortcut, !suspended else { return Unmanaged.passUnretained(event) }
        let keyCode = event.getIntegerValueField(.keyboardEventKeycode)
        let command = event.flags.contains(.maskCommand)

        if type == .keyUp, keyCode == 12, bulkQuitChordHeld {
            bulkQuitChordHeld = false
            return nil
        }
        if type == .keyDown {
            if bulkQuitChordHeld || quitConfirmation != nil, command, event.flags.contains(.maskShift), keyCode == 12 {
                return nil
            }
            if running, command, [12, 13, 46].contains(keyCode) {
                guard buttonsEnabled else { return nil }
                guard event.getIntegerValueField(.keyboardEventAutorepeat) == 0 else { return nil }
                if keyCode == 12, event.flags.contains(.maskShift) {
                    if event.getIntegerValueField(.keyboardEventAutorepeat) == 0 {
                        suppressCommit = true
                        bulkQuitChordHeld = true
                        DispatchQueue.main.async { [weak self] in self?.confirmQuitAll() }
                    }
                    return nil
                }
            }
            if running, !items.isEmpty {
                if keyCode == 123 {
                    advance(by: -1)
                    return nil
                }
                if keyCode == 124 {
                    advance(by: 1)
                    return nil
                }
                if keyCode == 126 {
                    advance(by: -columns)
                    return nil
                }
                if keyCode == 125 {
                    advance(by: columns)
                    return nil
                }
                if command, keyCode == 13 {
                    closeSelected()
                    return nil
                }
                if command, keyCode == 46 {
                    minimizeSelected()
                    return nil
                }
                if command, keyCode == 12 {
                    quit(items[selectedIndex])
                    return nil
                }
            }
            guard command, !event.flags.contains(.maskControl), !event.flags.contains(.maskAlternate) else {
                return Unmanaged.passUnretained(event)
            }
            if keyCode == 48, enabled {
                if running {
                    advance(by: event.flags.contains(.maskShift) ? -1 : 1)
                } else {
                    begin(.applications, backwards: event.flags.contains(.maskShift))
                }
                return nil
            }
            if keyCode == 50, applicationWindowsEnabled {
                if running {
                    restrictToSelectedApplication(backwards: event.flags.contains(.maskShift))
                } else {
                    begin(.applicationWindows, backwards: event.flags.contains(.maskShift))
                }
                return nil
            }
        } else if type == .keyUp {
            if running, (keyCode == 48 && enabled) || (keyCode == 50 && applicationWindowsEnabled) { return nil }
            if keyCode == 55, running {
                commitSelection()
                return nil
            }
            if running, !command, keyCode != 55 {
                commitSelection()
                return nil
            }
        } else if type == .flagsChanged, running, !command {
            commitSelection()
            return nil
        }
        return Unmanaged.passUnretained(event)
    }

    private func snapshot(mode: Mode, pid: pid_t?) async -> [WindowItem] {
        let apps = NSWorkspace.shared.runningApplications.filter {
            ($0.activationPolicy == .regular || $0.processIdentifier == getpid()) && !$0.isTerminated
                && (mode == .applications || $0.processIdentifier == pid)
        }
        var result: [WindowItem] = []
        for app in apps {
            guard !Task.isCancelled else { return [] }
            let windows = await DockWindowAccess.windows(pid: app.processIdentifier)
            let name = app.localizedName ?? "应用"
            for window in windows {
                let item = WindowItem(
                    id: window.id, ownerPID: app.processIdentifier, ownerName: name,
                    title: window.title.isEmpty ? name : window.title, bounds: window.bounds,
                    isOnscreen: !app.isHidden && !window.minimized,
                    isMinimized: app.isHidden || window.minimized,
                    isFullscreen: window.fullscreen, appIcon: app.icon)
                item.window = window
                result.append(item)
            }
            if showWindowlessApps, windows.isEmpty, mode == .applications, app.processIdentifier != getpid() {
                result.append(
                    WindowItem(
                        id: 0, ownerPID: app.processIdentifier, ownerName: name,
                        title: "没有打开的窗口", bounds: .zero, isOnscreen: false,
                        isMinimized: app.isHidden, isFullscreen: false, appIcon: app.icon))
            }
        }
        return WindowRecency.shared.sorted(result) { $0.isWindowless ? nil : $0.stableID }
    }

    private func begin(_ requestedMode: Mode, backwards: Bool) {
        WindowRecency.shared.recordFocus()
        selectedPID = NSWorkspace.shared.frontmostApplication?.processIdentifier
        mode = requestedMode
        running = true
        pendingCommit = false
        suppressCommit = false
        steps = backwards ? -1 : 1
        sessionID = UUID()
        let token = sessionID
        // A Space switch can interrupt delivery of the Command flagsChanged event.
        releaseTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(80)) } catch { return }
                guard let self, self.sessionID == token, self.running else { return }
                if !CGEventSource.flagsState(.combinedSessionState).contains(.maskCommand) {
                    self.commitSelection()
                    return
                }
            }
        }
        sessionTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let started = ProcessInfo.processInfo.systemUptime
            let result = await self.snapshot(mode: requestedMode, pid: self.selectedPID)
            guard !Task.isCancelled, self.sessionID == token else { return }
            self.items = result
            guard !result.isEmpty else {
                self.closeSession()
                return
            }
            self.selectedIndex = (self.steps % result.count + result.count) % result.count
            if self.pendingCommit {
                self.commitSelection()
                return
            }
            let delay = 0.1 - (ProcessInfo.processInfo.systemUptime - started)
            if delay > 0 { try? await Task.sleep(for: .seconds(delay)) }
            guard !Task.isCancelled, self.sessionID == token else { return }
            self.showPanel()
            self.schedulePreviews()
            self.monitorSession()
        }
    }

    private func restrictToSelectedApplication(backwards: Bool) {
        guard items.indices.contains(selectedIndex) else { return }
        if mode == .applicationWindows {
            advance(by: backwards ? -1 : 1)
            return
        }
        let pid = items[selectedIndex].ownerPID
        let filtered = items.filter { $0.ownerPID == pid && !$0.isWindowless }
        guard !filtered.isEmpty else { return }
        items = filtered
        selectedPID = pid
        mode = .applicationWindows
        selectedIndex = 0
        resizePanelForCurrentItems()
        monitorSession()
        schedulePreviews()
    }

    private func advance(by offset: Int) {
        lastHoverPoint = NSEvent.mouseLocation
        guard !items.isEmpty else {
            steps += offset
            return
        }
        suppressCommit = false
        selectedIndex = (selectedIndex + offset % items.count + items.count) % items.count
        if previews[items[selectedIndex].id] == nil && !items[selectedIndex].isWindowless { schedulePreviews() }
    }

    private var previewTask: Task<Void, Never>?
    private func schedulePreviews() {
        previewTask?.cancel()
        let token = sessionID
        let windows = Array(items.dropFirst(max(0, selectedIndex - columns * 2)).prefix(24)).compactMap(\.window)
        for item in items {
            if let window = item.window, let image = thumbnails.cached(window) {
                previews[item.id] = NSImage(cgImage: image, size: NSSize(width: image.width, height: image.height))
            }
        }
        previewTask = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.thumbnails.refresh(windows) { id, image in
                guard self.running, self.sessionID == token else { return }
                if self.previews.count >= 24, self.previews[id] == nil,
                    let victim = self.previews.keys.max(by: { a, b in
                        abs((self.items.firstIndex { $0.id == a } ?? 0) - self.selectedIndex)
                            < abs((self.items.firstIndex { $0.id == b } ?? 0) - self.selectedIndex)
                    })
                {
                    self.previews[victim] = nil
                }
                self.previews[id] = NSImage(cgImage: image, size: NSSize(width: image.width, height: image.height))
            }
        }
    }

    private func monitorSession(refreshImmediately: Bool = false) {
        refreshTask?.cancel()
        refreshTask = Task { @MainActor [weak self] in
            var delay = refreshImmediately ? 100 : 900
            while !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(delay)) } catch { return }
                delay = 900
                guard !Task.isCancelled, let self, self.running else { return }
                let current = await self.snapshot(mode: self.mode, pid: self.selectedPID)
                guard !Task.isCancelled, self.running else { return }
                let previousCount = self.items.count
                let live = Set(current.map(\.stableID))
                let selected =
                    self.items.indices.contains(self.selectedIndex) ? self.items[self.selectedIndex].stableID : ""
                let existing = Set(self.items.map(\.stableID))
                for item in self.items {
                    if let fresh = current.first(where: { $0.stableID == item.stableID }) {
                        item.isMinimized = fresh.isMinimized
                    }
                }
                self.items =
                    self.items.filter { live.contains($0.stableID) }
                    + current.filter { !existing.contains($0.stableID) }
                self.items = self.items.enumerated().sorted {
                    if $0.element.isWindowless != $1.element.isWindowless { return !$0.element.isWindowless }
                    return $0.offset < $1.offset
                }.map(\.element)
                guard !self.items.isEmpty else {
                    self.closeSession()
                    return
                }
                self.selectedIndex =
                    self.items.firstIndex { $0.stableID == selected } ?? min(self.selectedIndex, self.items.count - 1)
                if self.items.count != previousCount {
                    self.resizePanelForCurrentItems()
                }
                let ids = Set(self.items.map(\.id))
                self.previews = self.previews.filter { ids.contains($0.key) }
            }
        }
    }

    func closeSelected() {
        guard items.indices.contains(selectedIndex) else { return }
        close(items[selectedIndex])
    }

    private func selectAfterAction(on item: WindowItem, entireApp: Bool = false) {
        guard items.indices.contains(selectedIndex) else { return }
        if entireApp {
            actedOn.formUnion(items.filter { $0.ownerPID == item.ownerPID }.map(\.stableID))
        } else {
            actedOn.insert(item.stableID)
        }
        guard actedOn.contains(items[selectedIndex].stableID) else { return }
        for offset in 1..<items.count {
            let index = (selectedIndex + offset) % items.count
            let candidate = items[index]
            if !candidate.isWindowless && !actedOn.contains(candidate.stableID) {
                select(index: index)
                return
            }
        }
        suppressCommit = true
    }

    func quit(_ item: WindowItem) {
        guard buttonsEnabled, canQuit(item) else { return }
        selectAfterAction(on: item, entireApp: true)
        NSRunningApplication(processIdentifier: item.ownerPID)?.terminate()
    }

    func close(_ item: WindowItem) {
        guard buttonsEnabled, let window = item.window else { return }
        selectAfterAction(on: item)
        let token = sessionID
        let previous = pendingAction
        pendingAction = Task { @MainActor [weak self] in
            await previous?.value
            await DockWindowAccess.close(window)
            guard let self, self.running, self.sessionID == token else { return }
            self.monitorSession(refreshImmediately: true)
        }
    }

    func minimize(_ item: WindowItem) {
        guard buttonsEnabled, let window = item.window, !window.fullscreen else { return }
        selectAfterAction(on: item)
        let previous = pendingAction
        pendingAction = Task { @MainActor in
            await previous?.value
            await DockWindowAccess.setMinimized(true, windows: [window])
            item.isMinimized = true
        }
    }

    func minimizeSelected() {
        guard items.indices.contains(selectedIndex) else { return }
        minimize(items[selectedIndex])
    }

    private func confirmQuitAll() {
        guard buttonsEnabled, quitConfirmation == nil else { return }
        let targets = NSWorkspace.shared.runningApplications.filter {
            $0.activationPolicy == .regular && !$0.isTerminated
                && AppQuitPolicy.allows(bundleID: $0.bundleIdentifier, ownBundleID: Bundle.main.bundleIdentifier)
        }
        closeSession()
        guard !targets.isEmpty else { return }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "要退出所有应用吗？"
        let names = targets.compactMap(\.localizedName).sorted().joined(separator: "、")
        alert.informativeText = "将请求退出：\(names)。"
        alert.addButton(withTitle: "取消").keyEquivalent = "\r"
        let quit = alert.addButton(withTitle: "退出所有应用")
        quit.keyEquivalent = ""
        quit.hasDestructiveAction = true
        quitConfirmation = alert
        NSApp.activate(ignoringOtherApps: true)
        let response = alert.runModal()
        quitConfirmation = nil
        guard response == .alertSecondButtonReturn else { return }
        for app in targets where !app.isTerminated {
            if AppQuitPolicy.allows(bundleID: app.bundleIdentifier, ownBundleID: Bundle.main.bundleIdentifier) {
                app.terminate()
            }
        }
    }

    private func commitSelection() {
        if suppressCommit {
            closeSession()
            return
        }
        guard !items.isEmpty else {
            pendingCommit = true
            return
        }
        guard running, items.indices.contains(selectedIndex) else {
            closeSession()
            return
        }
        let selected = items[selectedIndex]
        let action = pendingAction
        closeSession()
        let token = sessionID
        Task { @MainActor in
            await action?.value
            guard token == self.sessionID else { return }
            guard let app = NSRunningApplication(processIdentifier: selected.ownerPID) else { return }
            if app.isHidden { app.unhide() }
            let originalPID = NSWorkspace.shared.frontmostApplication?.processIdentifier
            app.activate(options: [.activateIgnoringOtherApps])
            guard let window = selected.window else {
                if let url = app.bundleURL {
                    let configuration = NSWorkspace.OpenConfiguration()
                    configuration.activates = true
                    NSWorkspace.shared.openApplication(at: url, configuration: configuration, completionHandler: { _, _ in })
                }
                return
            }
            // Retry across the Space animation, but yield to a new selection or another app.
            for delay in [0, 120, 220, 350] {
                if delay > 0 { try? await Task.sleep(for: .milliseconds(delay)) }
                guard self.sessionID == token, !app.isTerminated else { return }
                let frontPID = NSWorkspace.shared.frontmostApplication?.processIdentifier
                guard frontPID == nil || frontPID == originalPID || frontPID == window.pid else { return }
                if !app.isActive { app.activate(options: [.activateIgnoringOtherApps]) }
                let focused = await DockWindowAccess.focusForSwitch(window)
                if focused && delay > 0 { return }
            }
        }
    }

    private func showPanel() {
        if panel == nil {
            let panel = NSPanel(
                contentRect: .zero,
                styleMask: [.borderless, .nonactivatingPanel],
                backing: .buffered, defer: false)
            panel.level = .popUpMenu
            panel.isOpaque = false
            panel.backgroundColor = .clear
            panel.hasShadow = true
            panel.hidesOnDeactivate = false
            panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
            panel.contentView = PreviewHostingView(rootView: WindowSwitcherPanel(service: self))
            self.panel = panel
        }
        let point = NSEvent.mouseLocation
        lastHoverPoint = point
        let screen = (NSScreen.screens.first { $0.frame.contains(point) } ?? NSScreen.main)?.visibleFrame ?? .zero
        let builtin = NSScreen.screens.first { display in
            guard let number = display.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else {
                return false
            }
            return CGDisplayIsBuiltin(number.uint32Value) != 0
        }
        let reference = builtin?.frame ?? NSScreen.screens.first?.frame ?? screen
        columns = SwitcherLayout.columns(
            count: items.count, available: screen.size,
            targetAspect: reference.width / max(1, reference.height))
        layoutPanel(in: screen)
        panel?.orderFrontRegardless()
    }

    private func resizePanelForCurrentItems() {
        guard let screen = panel?.screen?.visibleFrame, !items.isEmpty else { return }
        // Preserve the current grid while removing empty rows and unused columns.
        columns = min(columns, items.count)
        lastHoverPoint = NSEvent.mouseLocation
        layoutPanel(in: screen, animated: true)
    }

    private func layoutPanel(in screen: NSRect, animated: Bool = false) {
        guard let panel else { return }
        let rows = (items.count + columns - 1) / columns
        let size = NSSize(width: CGFloat(columns) * 224 + 32, height: min(screen.height - 80, CGFloat(rows) * 184 + 64))
        let frame = NSRect(x: screen.midX - size.width / 2, y: screen.midY - size.height / 2,
                           width: size.width, height: size.height)
        guard panel.frame != frame else { return }
        guard animated, panel.isVisible, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else {
            panel.setFrame(frame, display: true)
            return
        }
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.22
            context.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            panel.animator().setFrame(frame, display: true)
        }
    }

    private func closeSession() {
        sessionID = UUID()
        actedOn.removeAll()
        pendingAction = nil
        releaseTask?.cancel()
        releaseTask = nil
        sessionTask?.cancel()
        sessionTask = nil
        refreshTask?.cancel()
        refreshTask = nil
        previewTask?.cancel()
        previewTask = nil
        panel?.orderOut(nil)
        running = false
        items.removeAll(keepingCapacity: false)
        previews.removeAll(keepingCapacity: false)
        selectedIndex = 0
        panel?.contentView = nil
        panel = nil
    }
}

private struct WindowSwitcherPanel: View {
    @Bindable var service: WindowSwitcherService

    var body: some View {
        VStack(spacing: 10) {
            HStack(spacing: 5) {
                Text(service.mode == .applications ? "窗口切换" : "应用内窗口")
                    .font(.system(size: 13, weight: .semibold))
                Spacer()
                Text(service.buttonsEnabled ? "松开 ⌘ 确定 · ⌘Q 退出 · ⌘W 关闭 · ⌘M 最小化" : "松开 ⌘ 确定")
                    .font(.system(size: 11)).foregroundStyle(.secondary)
            }
            ScrollViewReader { proxy in
                ScrollView(.vertical, showsIndicators: true) {
                    LazyVGrid(
                        columns: Array(repeating: GridItem(.fixed(216), spacing: 8), count: service.columns),
                        spacing: 12
                    ) {
                        ForEach(Array(service.items.enumerated()), id: \.element.stableID) { index, item in
                            WindowSwitcherCard(
                                item: item, image: service.previews[item.id], selected: index == service.selectedIndex,
                                buttonsEnabled: service.buttonsEnabled, canQuit: service.canQuit(item),
                                quit: { service.quit(item) }, close: { service.close(item) },
                                minimize: { service.minimize(item) }
                            )
                            .id(item.stableID)
                            .onTapGesture { service.select(index: index) }
                            .onContinuousHover { phase in if case .active = phase { service.hover(index: index) } }
                        }
                    }
                }
                .onChange(of: service.selectedIndex) { _, _ in
                    if service.items.indices.contains(service.selectedIndex) {
                        proxy.scrollTo(service.items[service.selectedIndex].stableID)
                    }
                }
            }
        }
        .padding(14)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 18))
        .overlay(RoundedRectangle(cornerRadius: 18).strokeBorder(Color.white.opacity(0.14)))
        .padding(8)
    }
}

private struct WindowSwitcherCard: View {
    let item: WindowItem
    let image: NSImage?
    let selected: Bool
    let buttonsEnabled: Bool
    let canQuit: Bool
    let quit: () -> Void
    let close: () -> Void
    let minimize: () -> Void

    var body: some View {
        VStack(spacing: 6) {
            PreviewHeader(
                title: item.title, description: item.ownerName, hasWindow: !item.isWindowless,
                canMinimize: !item.isWindowless && !item.isFullscreen && !item.isMinimized,
                quit: quit, close: close, minimize: minimize,
                appIcon: item.appIcon, showsControls: buttonsEnabled, canQuit: canQuit)
            ZStack {
                RoundedRectangle(cornerRadius: 8).fill(Color.black.opacity(0.12))
                if let image {
                    Image(nsImage: image).resizable().scaledToFit().padding(2).frame(
                        maxWidth: .infinity, maxHeight: .infinity)
                } else if let icon = item.appIcon {
                    Image(nsImage: icon).resizable().scaledToFit().padding(32)
                } else {
                    Image(systemName: "macwindow").font(.system(size: 28)).foregroundStyle(.secondary)
                }
            }.frame(width: 204, height: 124)
                .overlay(alignment: .bottomTrailing) {
                    PreviewStateBadge(minimized: item.isMinimized, fullscreen: item.isFullscreen)
                }
        }.frame(width: 204)

            .padding(6)
            .background(
                selected ? Color.accentColor.opacity(0.18) : Color.clear,
                in: RoundedRectangle(cornerRadius: 11)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 11)
                    .stroke(selected ? Color.accentColor : Color.clear, lineWidth: 2))
    }
}

private final class PreviewHostingView<Content: View>: NSHostingView<Content> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}
