/*
 * Atoll (DynamicIsland)
 * Copyright (C) 2024-2026 Atoll Contributors
 *
 * Originally from boring.notch project
 * Modified and adapted for Atoll (DynamicIsland)
 * See THIRD_PARTY_NOTICES.md for the original NOTICE and attribution.
 *
 * This program is free software: you can redistribute it and/or modify
 * it under the terms of the GNU General Public License as published by
 * the Free Software Foundation, either version 3 of the License, or
 * (at your option) any later version.
 *
 * This program is distributed in the hope that it will be useful,
 * but WITHOUT ANY WARRANTY; without even the implied warranty of
 * MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE. See the
 * GNU General Public License for more details.
 *
 * You should have received a copy of the GNU General Public License
 * along with this program. If not, see <https://www.gnu.org/licenses/>.
 */

import Cocoa
import SwiftUI

class DynamicIslandWindow: NSPanel {
    private weak var interactionRegion: NotchInteractionRegion.RegionView?
    private weak var bongoClickRegion: NSView?
    var onBongoPointerExit: (() -> Void)?
    private var globalPointerMonitor: Any?
    private var localPointerMonitor: Any?

    func updateInteractionRegion(_ region: NotchInteractionRegion.RegionView) {
        interactionRegion = region
        updatePointerRouting()
    }

    private var interactionFrame: NSRect {
        guard let region = interactionRegion, region.window === self else { return .zero }
        if let size = region.expandedSize {
            // The window stays pinned to the screen top while tab changes move its bottom edge.
            let width = min(frame.width, size.width)
            let height = min(frame.height, size.height)
            return NSRect(x: (frame.width - width) / 2, y: frame.height - height,
                          width: width, height: height)
        }
        return region.convert(region.bounds, to: nil)
    }

    override func setFrame(_ frameRect: NSRect, display flag: Bool) {
        super.setFrame(frameRect, display: flag)
        if interactionRegion != nil { updatePointerRouting() }
    }

    func containsInteractionPoint(_ point: NSPoint, exitPadding: CGFloat = 0) -> Bool {
        guard isVisible, alphaValue >= 0.01 else { return false }
        return interactionFrame.insetBy(dx: -exitPadding, dy: -exitPadding)
            .contains(convertPoint(fromScreen: point))
    }

    func updateBongoClickRegion(_ region: NSView) {
        bongoClickRegion = region
        updatePointerRouting()
    }

    func removeBongoClickRegion(_ region: NSView) {
        guard bongoClickRegion === region else { return }
        bongoClickRegion = nil
        updatePointerRouting()
    }

    func canReceiveBongoClick(at point: NSPoint) -> Bool {
        guard containsBongoClickRegion(at: point), containsBongoClickRegion(at: NSEvent.mouseLocation) else {
            return false
        }
        updatePointerRouting()
        return !ignoresMouseEvents && NSWindow.windowNumber(at: point, belowWindowWithWindowNumber: 0) == windowNumber
    }

    func containsBongoClickRegion(at point: NSPoint) -> Bool {
        isVisible && alphaValue >= 0.01 && containsBongoClickPoint(convertPoint(fromScreen: point))
    }

    private func containsBongoClickPoint(_ point: NSPoint) -> Bool {
        guard let region = bongoClickRegion, region.window === self, !region.isHiddenOrHasHiddenAncestor else {
            return false
        }
        return Capsule().path(in: region.bounds).contains(region.convert(point, from: nil))
    }

    private func updatePointerRouting() {
        let local = convertPoint(fromScreen: NSEvent.mouseLocation)
        let shouldIgnore =
            !isVisible || alphaValue < 0.01 || !(interactionFrame.contains(local) || containsBongoClickPoint(local))
        if ignoresMouseEvents != shouldIgnore { ignoresMouseEvents = shouldIgnore }
    }

    override func sendEvent(_ event: NSEvent) {
        switch event.type {
        case .leftMouseDown, .leftMouseUp, .leftMouseDragged, .rightMouseDown, .rightMouseUp, .rightMouseDragged,
            .otherMouseDown, .otherMouseUp, .otherMouseDragged, .scrollWheel:
            // Consume clicks before they reach the island's SwiftUI controls.
            if containsBongoClickPoint(event.locationInWindow) { return }
        default:
            break
        }
        super.sendEvent(event)
    }

    private func installPointerRouting() {
        let motion: NSEvent.EventTypeMask = [.mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged]
        globalPointerMonitor = NSEvent.addGlobalMonitorForEvents(matching: motion) { [weak self] event in
            self?.handlePointerMotion(event)
        }
        localPointerMonitor = NSEvent.addLocalMonitorForEvents(matching: motion) { [weak self] event in
            self?.handlePointerMotion(event)
            return event
        }
    }

    private func handlePointerMotion(_ event: NSEvent) {
        updatePointerRouting()
        guard let onBongoPointerExit else { return }
        let point = event.window?.convertPoint(toScreen: event.locationInWindow) ?? event.locationInWindow
        if !containsBongoClickRegion(at: point) { onBongoPointerExit() }
    }

    override func close() {
        ignoresMouseEvents = true
        if let globalPointerMonitor { NSEvent.removeMonitor(globalPointerMonitor) }
        if let localPointerMonitor { NSEvent.removeMonitor(localPointerMonitor) }
        globalPointerMonitor = nil
        localPointerMonitor = nil
        super.close()
    }
    override init(
        contentRect: NSRect,
        styleMask: NSWindow.StyleMask,
        backing: NSWindow.BackingStoreType,
        defer flag: Bool
    ) {
        super.init(
            contentRect: contentRect,
            styleMask: styleMask,
            backing: backing,
            defer: flag
        )

        // Fail open until the visible SwiftUI content reports its hit region.
        ignoresMouseEvents = true
        installPointerRouting()
        isFloatingPanel = true
        hidesOnDeactivate = false
        isOpaque = false
        titleVisibility = .hidden
        titlebarAppearsTransparent = true
        backgroundColor = .clear
        isMovable = false

        collectionBehavior = [
            .fullScreenAuxiliary,
            .canJoinAllSpaces,
            .ignoresCycle,
            .stationary,
        ]

        isReleasedWhenClosed = false
        level = .mainMenu + 3
        hasShadow = false

        ScreenCaptureVisibilityManager.shared.register(self, scope: .entireInterface)
    }

    override var canBecomeKey: Bool {
        true
    }

    override var canBecomeMain: Bool { false }

}

/// Reports the capsule separately so it can catch clicks without expanding the island.
struct BongoClickRegion: NSViewRepresentable {
    func makeNSView(context: Context) -> RegionView { RegionView() }
    func updateNSView(_ view: RegionView, context: Context) {}

    static func dismantleNSView(_ view: RegionView, coordinator: ()) {
        (view.window as? DynamicIslandWindow)?.removeBongoClickRegion(view)
    }

    final class RegionView: NSView {
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            (window as? DynamicIslandWindow)?.updateBongoClickRegion(self)
        }

        override func layout() {
            super.layout()
            (window as? DynamicIslandWindow)?.updateBongoClickRegion(self)
        }
    }
}

/// Reports the visible notch, rather than the oversized transparent hosting area.
struct NotchInteractionRegion: NSViewRepresentable {
    let expandedSize: CGSize?

    func makeNSView(context: Context) -> RegionView { RegionView() }
    func updateNSView(_ view: RegionView, context: Context) {
        view.expandedSize = expandedSize
        view.publish()
    }
    final class RegionView: NSView {
        var expandedSize: CGSize?
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            publish()
        }
        override func layout() {
            super.layout()
            publish()
        }
        func publish() {
            guard let window = window as? DynamicIslandWindow else { return }
            window.updateInteractionRegion(self)
        }
    }
}
