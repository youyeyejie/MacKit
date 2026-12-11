// MacKit feature reduction, modified 2026-11-08.
// See THIRD_PARTY_NOTICES.md; GPL-3.0-or-later.
/*
 * Atoll (DynamicIsland)
 * Copyright (C) 2024-2026 Atoll Contributors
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

import AVFoundation
import AppKit
import Combine
import Defaults
import Foundation
import SwiftUI

enum LockScreenAnimationTimings {
    static let lockExpand: TimeInterval = 0.45
    static let unlockHandoffDuration: TimeInterval = 0.34
}

struct UnlockNotchHandoff: Equatable {
    let id = UUID()
    let screenName: String
    let surfaceSize: CGSize
    let verticalOffset: CGFloat
    var isAnimating = false
}

@MainActor
class LockScreenManager: ObservableObject {
    static let shared = LockScreenManager()

    // MARK: - Coordinator
    private let coordinator = DynamicIslandViewCoordinator.shared
    private weak var viewModel: DynamicIslandViewModel?

    // MARK: - Published Properties
    @Published var isLocked: Bool = false
    @Published private(set) var unlockHandoff: UnlockNotchHandoff?
    @Published var lastUpdated: Date = .distantPast

    // MARK: - Private Properties
    private var unlockHandoffTask: Task<Void, Never>?
    private var lockStatePollTask: Task<Void, Never>?

    // MARK: - Helpers

    private func timestamp() -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss.SSS"
        return formatter.string(from: Date())
    }

    // MARK: - Initialization
    private init() {
        setupObservers()
        print("LockScreenManager: 🔒 Initialized")
    }

    deinit {
        DistributedNotificationCenter.default().removeObserver(self)
        NSWorkspace.shared.notificationCenter.removeObserver(self)
        unlockHandoffTask?.cancel()
        lockStatePollTask?.cancel()
    }

    // MARK: - Setup

    private func setupObservers() {
        // Observe screen locked event
        DistributedNotificationCenter.default().addObserver(
            self,
            selector: #selector(screenLocked),
            name: .init("com.apple.screenIsLocked"),
            object: nil
        )

        // Observe screen unlocked event
        DistributedNotificationCenter.default().addObserver(
            self,
            selector: #selector(screenUnlocked),
            name: .init("com.apple.screenIsUnlocked"),
            object: nil
        )

        // Fallback: macOS sometimes delays `com.apple.screenIsUnlocked`, leaving
        // lock-screen widgets visible after the user-perceived unlock.
        // The workspace session-active notification typically fires earlier; the
        // guard at the top of `screenUnlocked` makes the call idempotent.
        NSWorkspace.shared.notificationCenter.addObserver(
            self,
            selector: #selector(screenUnlocked),
            name: NSWorkspace.sessionDidBecomeActiveNotification,
            object: nil
        )

        print("LockScreenManager: ✅ Observers registered for lock/unlock events")
    }

    // MARK: - Event Handlers

    @objc private func screenLocked() {
        guard !isLocked else {
            print("[\(timestamp())] LockScreenManager: 🔁 Duplicate LOCK event ignored")
            return
        }
        print("[\(timestamp())] LockScreenManager: 🔒 Screen LOCKED event received")
        Logger.log("LockScreenManager: Screen locked", category: .lifecycle)
        LockSoundPlayer.shared.playLockChime()
        LockScreenDisplayContextProvider.shared.refresh(reason: "screen-locked")

        // Update state SYNCHRONOUSLY without Task/await to avoid any delay
        lastUpdated = Date()
        unlockHandoffTask?.cancel()
        unlockHandoff = nil

        // Set locked state immediately without animation wrapper
        isLocked = true

        viewModel?.closeForLockScreen()

        if coordinator.expandingView.show {
            let currentType = coordinator.expandingView.type
            coordinator.toggleExpandingView(status: false, type: currentType)
        }

        if coordinator.sneakPeek.show {
            coordinator.toggleSneakPeek(status: false, type: coordinator.sneakPeek.type)
        }

        // Show panel FIRST (creates and shows window on lock screen)
        print("[\(timestamp())] LockScreenManager: 🎵 Showing lock screen panel")
        LockScreenPanelManager.shared.showPanel()
        LockScreenLiveActivityWindowManager.shared.showLocked()
        LockScreenWeatherManager.shared.showWeatherWidget()

        // THEN trigger lock icon in Atoll (only if enabled in settings)
        if Defaults[.enableLockScreenLiveActivity] {
            print("[\(timestamp())] LockScreenManager: 🔴 Starting lock icon live activity")
            coordinator.toggleExpandingView(status: true, type: .lockScreen)
        } else {
            print("[\(timestamp())] LockScreenManager: ⏭️ Lock icon disabled in settings")
        }

        startLockStatePolling()

        print("[\(timestamp())] LockScreenManager: ✅ Lock screen activated")
    }

    @objc private func screenUnlocked() {
        guard isLocked else {
            print("[\(timestamp())] LockScreenManager: 🔁 Unlock event ignored (already unlocked)")
            return
        }
        print("[\(timestamp())] LockScreenManager: 🔓 Screen UNLOCKED event received")
        Logger.log("LockScreenManager: Screen unlocked", category: .lifecycle)
        LockSoundPlayer.shared.playUnlockChime()
        LockScreenDisplayContextProvider.shared.refresh(reason: "screen-unlocked")
        lastUpdated = Date()
        unlockHandoffTask?.cancel()
        unlockHandoff = LockScreenLiveActivityWindowManager.shared.prepareUnlockHandoff()
        isLocked = false
        stopLockStatePolling()

        LockScreenPanelManager.shared.hidePanel()
        LockScreenWeatherManager.shared.hideWeatherWidget()
        if coordinator.expandingView.show && coordinator.expandingView.type == .lockScreen {
            coordinator.toggleExpandingView(status: false, type: .lockScreen)
        }
        AtollAppDelegate.shared?.restoreDesktopNotchAfterUnlock()

        // A disabled desktop island or a disconnected display cannot report layout.
        if let id = unlockHandoff?.id {
            unlockHandoffTask = Task { @MainActor [weak self] in
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
                self?.beginUnlockTransition(id: id)
            }
        }
    }

    func beginUnlockTransition(id: UUID) {
        guard !isLocked, var handoff = unlockHandoff, handoff.id == id, !handoff.isAnimating else { return }
        unlockHandoffTask?.cancel()
        unlockHandoffTask = nil
        LockScreenLiveActivityWindowManager.shared.hideImmediately()
        handoff.isAnimating = true
        withAnimation(.smooth(duration: LockScreenAnimationTimings.unlockHandoffDuration)) {
            unlockHandoff = handoff
        } completion: { [weak self] in
            guard self?.unlockHandoff?.id == id else { return }
            self?.unlockHandoff = nil
        }
    }

    // MARK: - Lock State Polling

    // Defensive fallback against late/missed `com.apple.screenIsUnlocked` and
    // `NSWorkspace.sessionDidBecomeActiveNotification` notifications, which
    // macOS sometimes delivers well after the user-perceived unlock — leaving
    // lock-screen widgets visible for an extra moment. While we believe we are
    // locked, poll the canonical session-lock state and fire `screenUnlocked()`
    // the moment the OS flips. The handler's duplicate-event guard makes this
    // safe to call alongside any later-arriving notification.
    private static func isSessionScreenLocked() -> Bool {
        guard let session = CGSessionCopyCurrentDictionary() as? [String: Any] else {
            return false
        }
        return session["CGSSessionScreenIsLocked"] as? Bool ?? false
    }

    private func startLockStatePolling() {
        lockStatePollTask?.cancel()
        lockStatePollTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(500))
                if Task.isCancelled { return }
                await MainActor.run {
                    guard let self, self.isLocked else { return }
                    if !Self.isSessionScreenLocked() {
                        print(
                            "[\(self.timestamp())] LockScreenManager: 🔓 Polling detected unlock ahead of notification")
                        self.screenUnlocked()
                    }
                }
            }
        }
    }

    private func stopLockStatePolling() {
        lockStatePollTask?.cancel()
        lockStatePollTask = nil
    }


}

// MARK: - Extensions

extension LockScreenManager {
    func configure(viewModel: DynamicIslandViewModel) {
        self.viewModel = viewModel
    }

    /// Get current lock status without async
    var currentLockStatus: Bool {
        return isLocked
    }

    /// Check if monitoring is available (for settings UI)
    var isMonitoringAvailable: Bool {
        return true  // Always available on macOS
    }
}

// MARK: - Lock Sound Playback

@MainActor
final class LockSoundPlayer {
    static let shared = LockSoundPlayer()
    private let throttleInterval: TimeInterval = 0.25
    private var players: [SoundType: AVAudioPlayer] = [:]
    private var lastPlaybackDates: [SoundType: Date] = [:]

    private init() {}

    func playLockChime() {
        play(.lock)
    }

    func playUnlockChime() {
        play(.unlock)
    }

    private func play(_ type: SoundType) {
        guard Defaults[.enableLockSounds] else { return }
        guard shouldPlay(type) else { return }
        guard let player = resolvePlayer(for: type) else { return }

        player.currentTime = 0
        player.play()
        lastPlaybackDates[type] = Date()
    }

    private func shouldPlay(_ type: SoundType) -> Bool {
        guard let last = lastPlaybackDates[type] else { return true }
        return Date().timeIntervalSince(last) >= throttleInterval
    }

    private func resolvePlayer(for type: SoundType) -> AVAudioPlayer? {
        if let cached = players[type] {
            return cached
        }

        guard let url = Bundle.main.url(forResource: type.resourceName, withExtension: "mp3") else {
            Logger.log("Missing \(type.resourceName).mp3 in bundle", category: .warning)
            return nil
        }

        do {
            let player = try AVAudioPlayer(contentsOf: url)
            player.prepareToPlay()
            players[type] = player
            return player
        } catch {
            Logger.log(
                "Failed to initialize lock sound player for \(type.resourceName): \(error.localizedDescription)",
                category: .error)
            return nil
        }
    }

    private enum SoundType: String {
        case lock
        case unlock

        var resourceName: String { rawValue }
    }
}
