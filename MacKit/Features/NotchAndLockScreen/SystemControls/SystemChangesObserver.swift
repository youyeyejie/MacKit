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
import CoreGraphics
import Defaults
import Foundation

final class SystemChangesObserver: MediaKeyInterceptorDelegate {
    private weak var coordinator: DynamicIslandViewCoordinator?
    private let volumeController = SystemVolumeController.shared
    private let brightnessController = SystemBrightnessController.shared
    private let keyboardBacklightController = SystemKeyboardBacklightController.shared
    private let mediaKeyInterceptor = MediaKeyInterceptor.shared

    private static let headsetIconSymbols: Set<String> = [
        "airpods",
        "airpodspro",
        "airpodsmax",
        "beats.headphones",
        "headphones",
    ]

    private var standardVolumeStep: Float {
        Float(Defaults[.volumeStepPercent]) / 100.0
    }
    private var fineVolumeStep: Float {
        Float(Defaults[.volumeFineStepPercent]) / 100.0
    }
    private var standardBrightnessStep: Float {
        Float(Defaults[.brightnessStepPercent]) / 100.0
    }
    private var fineBrightnessStep: Float {
        Float(Defaults[.brightnessFineStepPercent]) / 100.0
    }

    private var lastObservedVolume: Float?
    private var lastObservedMute: Bool?
    private var volumeEnabled = false
    private var brightnessEnabled = false
    private var keyboardBacklightEnabled = false

    init(coordinator: DynamicIslandViewCoordinator) {
        self.coordinator = coordinator
    }

    func startObserving(volumeEnabled: Bool, brightnessEnabled: Bool, keyboardBacklightEnabled: Bool) {
        self.volumeEnabled = volumeEnabled
        self.brightnessEnabled = brightnessEnabled
        self.keyboardBacklightEnabled = keyboardBacklightEnabled

        // Seed before installing callbacks. The controller queues its initial
        // snapshot asynchronously; receiving that snapshot is not a user change.
        lastObservedVolume = volumeController.currentVolume
        lastObservedMute = volumeController.isMuted
        volumeController.onVolumeChange = { [weak self] volume, muted, notifyAdjustment in
            Task { @MainActor in
                guard let self else { return }
                let changed =
                    self.lastObservedMute != muted
                    || abs((self.lastObservedVolume ?? volume) - volume) > 0.0001
                self.lastObservedVolume = volume
                self.lastObservedMute = muted
                guard notifyAdjustment, changed, self.volumeEnabled else { return }
                self.sendVolumeNotification(value: muted ? 0 : volume, isMuted: muted)
            }
        }
        volumeController.onRouteChange = { [weak self] in
            guard let self, self.volumeEnabled else { return }
            Task { @MainActor in
                // A route update is a new baseline, not a volume adjustment.
                self.lastObservedVolume = self.volumeController.currentVolume
                self.lastObservedMute = self.volumeController.isMuted
            }
        }
        volumeController.start()

        brightnessController.onBrightnessChange = { [weak self] brightness in
            guard let self, self.brightnessEnabled else { return }
            self.sendBrightnessNotification(value: brightness)
        }
        brightnessController.start()

        configureKeyboardBacklightCallback()
        if keyboardBacklightEnabled {
            keyboardBacklightController.start()
        }

        mediaKeyInterceptor.delegate = self
        mediaKeyInterceptor.configuration = MediaKeyConfiguration(
            interceptVolume: volumeEnabled,
            interceptBrightness: brightnessEnabled,
            interceptCommandModifiedBrightness: keyboardBacklightEnabled
        )
        if !mediaKeyInterceptor.start() {
            NSLog("⚠️ Media key interception unavailable; system HUD will remain visible")
        }
    }

    func update(volumeEnabled: Bool, brightnessEnabled: Bool, keyboardBacklightEnabled: Bool) {
        self.volumeEnabled = volumeEnabled
        self.brightnessEnabled = brightnessEnabled
        let backlightStateChanged = self.keyboardBacklightEnabled != keyboardBacklightEnabled
        self.keyboardBacklightEnabled = keyboardBacklightEnabled

        if keyboardBacklightEnabled {
            configureKeyboardBacklightCallback()
        } else {
            keyboardBacklightController.onBacklightChange = nil
        }

        if backlightStateChanged {
            if keyboardBacklightEnabled {
                keyboardBacklightController.start()
            } else {
                keyboardBacklightController.stop()
            }
        }

        mediaKeyInterceptor.configuration = MediaKeyConfiguration(
            interceptVolume: volumeEnabled,
            interceptBrightness: brightnessEnabled,
            interceptCommandModifiedBrightness: keyboardBacklightEnabled
        )
    }

    func stopObserving() {
        mediaKeyInterceptor.configuration = .disabled
        mediaKeyInterceptor.delegate = nil

        volumeController.stop()
        volumeController.onVolumeChange = nil
        volumeController.onRouteChange = nil

        brightnessController.stop()
        brightnessController.onBrightnessChange = nil

        keyboardBacklightController.stop()
        keyboardBacklightController.onBacklightChange = nil
    }

    // MARK: - MediaKeyInterceptorDelegate

    func mediaKeyInterceptor(
        _ interceptor: MediaKeyInterceptor,
        didReceiveVolumeCommand direction: MediaKeyDirection,
        step: MediaKeyStep,
        isRepeat: Bool,
        modifiers: NSEvent.ModifierFlags
    ) {
        guard volumeEnabled else { return }

        // Elastic Limit Detection (Vertical HUD)
        if Defaults[.enableVerticalHUD] {
            let volume = volumeController.currentVolume
            if direction == .up && volume >= 0.99 {
                Task { @MainActor in VerticalHUDWindowManager.shared.triggerBump(direction: 1) }
            } else if direction == .down && volume <= 0.01 {
                Task { @MainActor in VerticalHUDWindowManager.shared.triggerBump(direction: -1) }
            }
        }

        let baseStep = volumeStep(for: step)
        let delta = direction == .up ? baseStep : -baseStep
        volumeController.adjust(by: delta)
    }

    func mediaKeyInterceptorDidToggleMute(_ interceptor: MediaKeyInterceptor) {
        guard volumeEnabled else { return }
        volumeController.toggleMute()
    }

    func mediaKeyInterceptor(
        _ interceptor: MediaKeyInterceptor,
        didReceiveBrightnessCommand direction: MediaKeyDirection,
        step: MediaKeyStep,
        isRepeat: Bool,
        modifiers: NSEvent.ModifierFlags
    ) {
        // Elastic Limit Detection (Vertical HUD)
        if Defaults[.enableVerticalHUD] {
            let brightness = brightnessController.currentBrightness
            if direction == .up && brightness >= 0.99 {
                Task { @MainActor in VerticalHUDWindowManager.shared.triggerBump(direction: 1) }
            } else if direction == .down && brightness <= 0.01 {
                Task { @MainActor in VerticalHUDWindowManager.shared.triggerBump(direction: -1) }
            }
        }

        let baseStep = brightnessStep(for: step)
        let delta = direction == .up ? baseStep : -baseStep
        if modifiers.contains(.command) && keyboardBacklightEnabled {
            keyboardBacklightController.adjust(by: delta)
        } else if brightnessEnabled {
            brightnessController.adjust(by: delta)
        }
    }

    // MARK: - HUD Dispatch

    @MainActor
    private func sendVolumeNotification(value: Float, isMuted: Bool) {
        // The CoreAudio volume write wakes the native OSD; suppress it immediately
        // so only our notch HUD shows (parity with brightness). No-op unless active.
        SystemOSDManager.suppressNativeOSDNow()

        if HUDSuppressionCoordinator.shared.shouldSuppressVolumeHUD {
            return
        }

        // Send to Circular HUD if enabled

        // Send to Vertical HUD if enabled
        if Defaults[.enableVerticalHUD] && Defaults[.enableVolumeHUD] {
            let icon = resolvedVolumeIcon(isMuted: isMuted)
            VerticalHUDWindowManager.shared.show(type: .volume, value: CGFloat(value), icon: icon)
            return
        }

        // Send to custom OSD if enabled

        // Send to notch HUD if enabled and OSD/Vertical/Circular is not enabled
        if Defaults[.enableSystemHUD] && !Defaults[.enableVerticalHUD] && Defaults[.enableVolumeHUD] {
            Task { @MainActor in
                guard let coordinator else { return }
                coordinator.toggleSneakPeek(
                    status: true,
                    type: .volume,
                    value: CGFloat(value),
                    icon: isMuted ? "speaker.slash" : ""
                )
            }
        }
    }

    @MainActor
    private func resolvedVolumeIcon(isMuted: Bool) -> String {
        guard let icon = BluetoothAudioManager.shared.activeDeviceIconSymbol() else { return "" }
        if isMuted && Self.headsetIconSymbols.contains(icon) {
            return "headphones.slash"
        }
        return icon
    }

    private func sendBrightnessNotification(value: Float) {
        // Send to Circular HUD if enabled

        // Send to Vertical HUD if enabled
        if Defaults[.enableVerticalHUD] && Defaults[.enableBrightnessHUD] {
            Task { @MainActor in
                VerticalHUDWindowManager.shared.show(type: .brightness, value: CGFloat(value))
            }
            return
        }

        // Send to custom OSD if enabled

        // Send to notch HUD if enabled and OSD/Vertical/Circular is not enabled
        if Defaults[.enableSystemHUD] && !Defaults[.enableVerticalHUD] && Defaults[.enableBrightnessHUD] {
            Task { @MainActor in
                guard let coordinator else { return }
                coordinator.toggleSneakPeek(
                    status: true,
                    type: .brightness,
                    value: CGFloat(value),
                    icon: ""
                )
            }
        }
    }

    private func sendKeyboardBacklightNotification(value: Float) {
        // Send to Circular HUD if enabled

        // Send to Vertical HUD if enabled
        if Defaults[.enableVerticalHUD] && Defaults[.enableKeyboardBacklightHUD] {
            Task { @MainActor in
                VerticalHUDWindowManager.shared.show(type: .backlight, value: CGFloat(value))
            }
            return
        }

        // Send to custom OSD if enabled

        // Send to notch HUD if enabled and OSD/Vertical/Circular is not enabled
        if Defaults[.enableSystemHUD] && !Defaults[.enableVerticalHUD] && Defaults[.enableKeyboardBacklightHUD] {
            Task { @MainActor in
                guard let coordinator else { return }
                coordinator.toggleSneakPeek(
                    status: true,
                    type: .backlight,
                    value: CGFloat(value),
                    icon: ""
                )
            }
        }
    }

    private func configureKeyboardBacklightCallback() {
        if keyboardBacklightEnabled {
            keyboardBacklightController.onBacklightChange = { [weak self] value in
                guard let self, self.keyboardBacklightEnabled else { return }
                self.sendKeyboardBacklightNotification(value: value)
            }
        } else {
            keyboardBacklightController.onBacklightChange = nil
        }
    }
}

extension SystemChangesObserver {
    fileprivate func volumeStep(for step: MediaKeyStep) -> Float {
        switch step {
        case .standard:
            return standardVolumeStep
        case .fine:
            return fineVolumeStep
        }
    }

    fileprivate func brightnessStep(for step: MediaKeyStep) -> Float {
        switch step {
        case .standard:
            return standardBrightnessStep
        case .fine:
            return fineBrightnessStep
        }
    }
}
