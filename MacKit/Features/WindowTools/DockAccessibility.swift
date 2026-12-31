// SPDX-License-Identifier: GPL-3.0-or-later
// Based in part on implementation mechanisms from Vorssaint.
// Copyright (C) 2026 Vorssaint; modifications Copyright (C) 2026 youyeyejie.
// Adapted for MacKit; provenance and license update: 2026-11-04.
// See THIRD_PARTY_NOTICES.md and LICENSES/Vorssaint-GPL-3.0.txt.
import AppKit
import ApplicationServices

@_silgen_name("_AXUIElementGetWindow")
private func dockWindowNumber(_ element: AXUIElement, _ id: UnsafeMutablePointer<CGWindowID>) -> AXError

/// AX references are confined to DockWindowAccess.queue after construction.
struct DockWindow: Identifiable, @unchecked Sendable {
    let id: CGWindowID
    let pid: pid_t
    let title: String
    let bounds: CGRect
    let minimized: Bool
    let fullscreen: Bool
    let element: AXUIElement?
}

enum DockAX {
    static func value(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
        var result: CFTypeRef?
        return AXUIElementCopyAttributeValue(element, name as CFString, &result) == .success ? result : nil
    }
    static func string(_ element: AXUIElement, _ name: String) -> String? { value(element, name) as? String }
    static func bool(_ element: AXUIElement, _ name: String) -> Bool {
        (value(element, name) as? NSNumber)?.boolValue ?? false
    }
    static func element(_ source: AXUIElement, _ name: String) -> AXUIElement? {
        guard let result = value(source, name), CFGetTypeID(result) == AXUIElementGetTypeID() else { return nil }
        return (result as! AXUIElement)
    }
    static func children(_ source: AXUIElement) -> [AXUIElement] {
        value(source, kAXChildrenAttribute) as? [AXUIElement] ?? []
    }
    static func frame(_ element: AXUIElement) -> CGRect? {
        guard let p = value(element, kAXPositionAttribute), CFGetTypeID(p) == AXValueGetTypeID(),
            let s = value(element, kAXSizeAttribute), CFGetTypeID(s) == AXValueGetTypeID()
        else { return nil }
        var origin = CGPoint.zero
        var size = CGSize.zero
        guard AXValueGetValue(p as! AXValue, .cgPoint, &origin), AXValueGetValue(s as! AXValue, .cgSize, &size) else {
            return nil
        }
        return CGRect(origin: origin, size: size)
    }
}

/// All target-app AX enumeration and mutations run off the input tap/UI thread.
enum DockWindowAccess {
    static let queue = DispatchQueue(label: "MacKit.Dock.Accessibility", qos: .userInitiated)

    static func windows(pid: pid_t) async -> [DockWindow] {
        if pid == getpid() { return await MainActor.run { ownWindows() } }
        return await externalWindows(pid: pid)
    }

    @MainActor private static func ownWindows() -> [DockWindow] {
        NSApp.windows.filter {
            $0.level == .normal && $0.styleMask.contains(.titled) && ($0.isVisible || $0.isMiniaturized)
        }.map {
            DockWindow(
                id: CGWindowID($0.windowNumber), pid: getpid(), title: $0.title,
                bounds: $0.frame, minimized: $0.isMiniaturized,
                fullscreen: $0.styleMask.contains(.fullScreen), element: nil)
        }
    }

    private static func externalWindows(pid: pid_t) async -> [DockWindow] {
        await withCheckedContinuation { continuation in
            queue.async { continuation.resume(returning: read(pid: pid)) }
        }
    }

    private static func read(pid: pid_t) -> [DockWindow] {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.15)
        let raw = CGWindowListCopyWindowInfo([.optionAll, .excludeDesktopElements], 0) as? [[String: Any]] ?? []
        let surfaces = raw.filter {
            ($0[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value == pid
                && ($0[kCGWindowLayer as String] as? Int) == 0
        }
        let order = surfaces.compactMap { ($0[kCGWindowNumber as String] as? NSNumber)?.uint32Value }
        let axAnswer = DockAX.value(app, kAXWindowsAttribute) as? [AXUIElement]
        var elements = axAnswer ?? []
        for name in [kAXMainWindowAttribute, kAXFocusedWindowAttribute] {
            if let window = DockAX.element(app, name), !elements.contains(where: { CFEqual($0, window) }) {
                elements.append(window)
            }
        }
        var windows: [CGWindowID: DockWindow] = [:]
        let deadline = ProcessInfo.processInfo.systemUptime + 0.8
        for element in elements.prefix(64) {
            guard ProcessInfo.processInfo.systemUptime < deadline else { break }
            AXUIElementSetMessagingTimeout(element, 0.1)
            guard DockAX.string(element, kAXRoleAttribute) == kAXWindowRole else { continue }
            var id: CGWindowID = 0
            guard dockWindowNumber(element, &id) == .success, id != 0 else { continue }
            let minimized = DockAX.bool(element, kAXMinimizedAttribute)
            let fullscreen = DockAX.bool(element, "AXFullScreen")
            let subrole = DockAX.string(element, kAXSubroleAttribute)
            guard
                minimized || fullscreen || subrole == nil || subrole == kAXStandardWindowSubrole
                    || subrole == kAXDialogSubrole
            else { continue }
            guard let frame = DockAX.frame(element), frame.width >= 80, frame.height >= 50 else { continue }
            windows[id] = DockWindow(
                id: id, pid: pid, title: DockAX.string(element, kAXTitleAttribute) ?? "",
                bounds: frame, minimized: minimized, fullscreen: fullscreen, element: element)
        }
        // AX can omit fullscreen windows on another Space. Merge those CG
        // surfaces instead of treating the AX array as the entire directory.
        for info in surfaces where axAnswer == nil {
            guard let id = (info[kCGWindowNumber as String] as? NSNumber)?.uint32Value, windows[id] == nil,
                let bounds = info[kCGWindowBounds as String] as? NSDictionary,
                let frame = CGRect(dictionaryRepresentation: bounds), frame.width >= 80, frame.height >= 50
            else { continue }
            let title = info[kCGWindowName as String] as? String ?? ""
            guard
                WindowPresence.permitsSurface(
                    axAnswered: axAnswer != nil, onScreen: (info[kCGWindowIsOnscreen as String] as? Bool) == true,
                    hasTitle: !title.isEmpty)
            else { continue }
            windows[id] = DockWindow(
                id: id, pid: pid, title: title, bounds: frame, minimized: false, fullscreen: false, element: nil)
        }
        if windows.count > 1, NSRunningApplication(processIdentifier: pid)?.bundleIdentifier == "com.apple.finder" {
            removeInactiveFinderTabs(from: &windows, surfaces: surfaces)
        }
        return windows.values.sorted {
            let l = order.firstIndex(of: $0.id) ?? Int.max
            let r = order.firstIndex(of: $1.id) ?? Int.max
            return l == r ? $0.id < $1.id : l < r
        }
    }

    // Finder exposes inactive tabs as separate AX windows. Only the displayed
    // tab owns the tab group, even when the whole window is minimized.
    private static func removeInactiveFinderTabs(
        from windows: inout [CGWindowID: DockWindow], surfaces: [[String: Any]]
    ) {
        var tabOwners = Set<CGWindowID>()
        var inactiveTabs: [(owner: DockWindow, title: String)] = []
        for window in windows.values {
            guard let element = window.element,
                let group = DockAX.children(element).first(where: {
                    DockAX.string($0, kAXRoleAttribute) == kAXTabGroupRole
                }) else { continue }
            tabOwners.insert(window.id)
            guard let tabs = DockAX.value(group, kAXTabsAttribute) as? [AXUIElement],
                tabs.count > 1, tabs.contains(where: { DockAX.bool($0, kAXValueAttribute) }) else { continue }
            for tab in tabs {
                guard (DockAX.value(tab, kAXValueAttribute) as? NSNumber)?.boolValue == false,
                    let title = DockAX.string(tab, kAXTitleAttribute), !title.isEmpty else { continue }
                inactiveTabs.append((window, title))
            }
        }
        guard !inactiveTabs.isEmpty else { return }
        let visible = Set(surfaces.compactMap { info -> CGWindowID? in
            guard info[kCGWindowIsOnscreen as String] as? Bool == true else { return nil }
            return (info[kCGWindowNumber as String] as? NSNumber)?.uint32Value
        })
        for (owner, title) in inactiveTabs {
            let matches = windows.values.filter {
                !tabOwners.contains($0.id) && !visible.contains($0.id)
                    && $0.bounds == owner.bounds && $0.title == title
            }
            // Ambiguous matches may include an independent Finder window.
            let tabCount = inactiveTabs.filter { $0.owner.bounds == owner.bounds && $0.title == title }.count
            if matches.count == tabCount {
                for match in matches { windows.removeValue(forKey: match.id) }
            }
        }
    }

    static func setMinimized(_ value: Bool, windows: [DockWindow]) async {
        let own = windows.filter { $0.pid == getpid() }
        if !own.isEmpty {
            await MainActor.run {
                for item in own where !item.fullscreen {
                    guard let window = NSApp.windows.first(where: { $0.windowNumber == Int(item.id) }) else { continue }
                    if value { window.miniaturize(nil) } else { window.deminiaturize(nil) }
                }
            }
        }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            queue.async {
                for window in windows {
                    guard let element = window.element, !window.fullscreen else { continue }
                    _ = AXUIElementSetAttributeValue(
                        element, kAXMinimizedAttribute as CFString, value ? kCFBooleanTrue : kCFBooleanFalse)
                }
                continuation.resume()
            }
        }
    }

    static func raise(_ window: DockWindow) async {
        if window.pid == getpid() {
            await MainActor.run {
                guard let native = NSApp.windows.first(where: { $0.windowNumber == Int(window.id) }) else { return }
                if native.isMiniaturized { native.deminiaturize(nil) }
                native.makeKeyAndOrderFront(nil)
            }
            return
        }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            queue.async {
                let element = window.element ?? read(pid: window.pid).first(where: { $0.id == window.id })?.element
                if let element {
                    _ = AXUIElementSetAttributeValue(element, kAXMinimizedAttribute as CFString, kCFBooleanFalse)
                    let app = AXUIElementCreateApplication(window.pid)
                    AXUIElementSetMessagingTimeout(app, 0.15)
                    _ = AXUIElementSetAttributeValue(app, kAXMainWindowAttribute as CFString, element)
                    _ = AXUIElementSetAttributeValue(app, kAXFocusedWindowAttribute as CFString, element)
                    _ = AXUIElementSetAttributeValue(element, kAXFocusedAttribute as CFString, kCFBooleanTrue)
                    _ = AXUIElementSetAttributeValue(element, kAXMainAttribute as CFString, kCFBooleanTrue)
                    _ = AXUIElementPerformAction(element, kAXRaiseAction as CFString)
                }
                continuation.resume()
            }
        }
    }

    /// Full-screen Space transitions can replace the cached AX window.
    /// Resolve by window ID on each attempt and verify the resulting focus.
    static func focusForSwitch(_ window: DockWindow) async -> Bool {
        if window.pid == getpid() {
            await raise(window)
            return await MainActor.run { NSApp.keyWindow?.windowNumber == Int(window.id) }
        }
        return await onAXQueue {
            let app = AXUIElementCreateApplication(window.pid)
            AXUIElementSetMessagingTimeout(app, 0.2)
            guard let target = resolveAXWindow(pid: window.pid, id: window.id)
                ?? window.element.flatMap({ match(window.id, in: [$0]) }) else { return false }
            AXUIElementSetMessagingTimeout(target, 0.2)
            if DockAX.bool(target, kAXMinimizedAttribute) {
                AXUIElementSetAttributeValue(target, kAXMinimizedAttribute as CFString, kCFBooleanFalse)
            }
            AXUIElementSetAttributeValue(target, kAXMainAttribute as CFString, kCFBooleanTrue)
            AXUIElementSetAttributeValue(app, kAXFrontmostAttribute as CFString, kCFBooleanTrue)
            AXUIElementPerformAction(target, kAXRaiseAction as CFString)
            guard DockAX.bool(app, kAXFrontmostAttribute),
                let focused = DockAX.element(app, kAXFocusedWindowAttribute),
                match(window.id, in: [focused]) != nil else { return false }
            let info = CGWindowListCopyWindowInfo(.optionIncludingWindow, window.id) as? [[String: Any]]
            return info?.first?[kCGWindowIsOnscreen as String] as? Bool == true
        }
    }

    static func close(_ window: DockWindow) async {
        if window.pid == getpid() {
            await MainActor.run { NSApp.windows.first(where: { $0.windowNumber == Int(window.id) })?.performClose(nil) }
            return
        }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            queue.async {
                if let element = window.element, let button = DockAX.element(element, kAXCloseButtonAttribute) {
                    _ = AXUIElementPerformAction(button, kAXPressAction as CFString)
                }
                continuation.resume()
            }
        }
    }

    private static func onAXQueue<T: Sendable>(_ operation: @escaping @Sendable () -> T) async -> T {
        await withCheckedContinuation { continuation in
            queue.async { continuation.resume(returning: operation()) }
        }
    }

    static func resolveAXWindow(pid: pid_t, id: CGWindowID) -> AXUIElement? {
        if pid == getpid() { return nil }
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.3)
        var value: CFTypeRef?
        let status = AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &value)
        if let windows = value as? [AXUIElement], let match = match(id, in: windows) { return match }
        // A thin but successful AXWindows reply is common in custom UI apps.
        // A failed IPC reply is retried once rather than silently treated as empty.
        if status == .cannotComplete {
            AXUIElementSetMessagingTimeout(app, 0.5)
            if let windows = DockAX.value(app, kAXWindowsAttribute) as? [AXUIElement],
                let match = match(id, in: windows)
            {
                return match
            }
        }
        let children = DockAX.children(app).filter { DockAX.string($0, kAXRoleAttribute) == kAXWindowRole }
        if let match = match(id, in: children) { return match }
        let focused = [kAXMainWindowAttribute, kAXFocusedWindowAttribute].compactMap { DockAX.element(app, $0) }
        return match(id, in: focused)
    }

    private static func match(_ id: CGWindowID, in elements: [AXUIElement]) -> AXUIElement? {
        for element in elements.prefix(128) {
            AXUIElementSetMessagingTimeout(element, 0.15)
            var number: CGWindowID = 0
            if dockWindowNumber(element, &number) == .success, number == id { return element }
        }
        return nil
    }

    static func minimizeAllMenu(pid: pid_t) async -> Bool {
        if pid == getpid() { return false }
        return await withCheckedContinuation { continuation in
            queue.async {
                let app = AXUIElementCreateApplication(pid)
                AXUIElementSetMessagingTimeout(app, 0.15)
                guard let menu = DockAX.element(app, kAXMenuBarAttribute) else {
                    continuation.resume(returning: false)
                    return
                }
                var budget = 400
                let deadline = ProcessInfo.processInfo.systemUptime + 0.5
                for heading in DockAX.children(menu).reversed() {
                    for submenu in DockAX.children(heading) {
                        for item in DockAX.children(submenu) {
                            budget -= 1
                            guard budget >= 0, ProcessInfo.processInfo.systemUptime < deadline else {
                                continuation.resume(returning: false)
                                return
                            }
                            if DockAX.string(item, kAXIdentifierAttribute) == "miniaturizeAll:",
                                DockAX.bool(item, kAXEnabledAttribute)
                            {
                                continuation.resume(
                                    returning: AXUIElementPerformAction(item, kAXPressAction as CFString) == .success)
                                return
                            }
                        }
                    }
                }
                continuation.resume(returning: false)
            }
        }
    }
}

/// Only the foreground app needs a focus observer. History contains IDs, never thumbnails.
@MainActor
final class WindowRecency {
    static let shared = WindowRecency()
    enum Client { case switcher, dock }
    private var clients = Set<Client>()
    private var history: [String] = []
    private var tokens: [NSObjectProtocol] = []
    private var observer: AXObserver?
    private var generation = UUID()

    func start(_ client: Client) {
        guard clients.insert(client).inserted, clients.count == 1 else { return }
        let info = CGWindowListCopyWindowInfo([.optionAll, .excludeDesktopElements], 0) as? [[String: Any]] ?? []
        history = info.compactMap { row in
            guard row[kCGWindowLayer as String] as? Int == 0,
                let pid = row[kCGWindowOwnerPID as String] as? NSNumber,
                let id = row[kCGWindowNumber as String] as? NSNumber else { return nil }
            return "\(pid):\(id)"
        }.prefix(512).map { $0 }
        let center = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.didActivateApplicationNotification, NSWorkspace.activeSpaceDidChangeNotification] {
            tokens.append(center.addObserver(forName: name, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated { WindowRecency.shared.observeFrontmost() }
            })
        }
        observeFrontmost()
    }

    func stop(_ client: Client) {
        guard clients.remove(client) != nil, clients.isEmpty else { return }
        tokens.forEach { NSWorkspace.shared.notificationCenter.removeObserver($0) }
        tokens.removeAll()
        disconnect()
        history.removeAll()
    }

    private func disconnect() {
        generation = UUID()
        if let observer {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes)
        }
        observer = nil
    }

    private func observeFrontmost() {
        disconnect()
        guard !clients.isEmpty, let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier else { return }
        let token = generation
        let app = AXUIElementCreateApplication(pid)
        var result: AXObserver?
        if AXObserverCreate(pid, { _, _, _, _ in
            MainActor.assumeIsolated { WindowRecency.shared.recordFocus() }
        }, &result) == .success, let result {
            observer = result
            CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(result), .commonModes)
            DockWindowAccess.queue.async {
                AXUIElementSetMessagingTimeout(app, 0.15)
                AXObserverAddNotification(result, app, kAXFocusedWindowChangedNotification as CFString, nil)
                DispatchQueue.main.async {
                    guard self.generation == token else { return }
                    self.recordFocus()
                }
            }
        }
        recordFocus()
    }

    func recordFocus() {
        guard !clients.isEmpty, let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier else { return }
        let token = generation
        DockWindowAccess.queue.async {
            let app = AXUIElementCreateApplication(pid)
            AXUIElementSetMessagingTimeout(app, 0.15)
            var number: CGWindowID = 0
            guard let focused = DockAX.element(app, kAXFocusedWindowAttribute),
                dockWindowNumber(focused, &number) == .success, number != 0 else { return }
            let key = "\(pid):\(number)"
            DispatchQueue.main.async {
                guard self.generation == token, self.history.first != key else { return }
                self.history.removeAll { $0 == key }
                self.history.insert(key, at: 0)
                if self.history.count > 512 { self.history.removeLast() }
            }
        }
    }

    func sorted<T>(_ windows: [T], key: (T) -> String?) -> [T] {
        let ranks = Dictionary(history.enumerated().map { ($0.element, $0.offset) }, uniquingKeysWith: min)
        // Swift's stable sort preserves system stacking order for unobserved windows.
        func rank(_ item: T) -> Int {
            guard let id = key(item) else { return Int.max }
            return ranks[id] ?? history.count
        }
        return windows.sorted { rank($0) < rank($1) }
    }
}
