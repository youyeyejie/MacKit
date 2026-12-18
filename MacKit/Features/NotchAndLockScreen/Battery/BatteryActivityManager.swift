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

import Foundation
import IOKit.ps

/// Manages and monitors battery status changes on the device
/// - Note: This class uses the IOKit framework to monitor battery status
class BatteryActivityManager {

    static let shared = BatteryActivityManager()

    var onBatteryLevelChange: ((Float) -> Void)?
    var onMaxCapacityChange: ((Float) -> Void)?
    var onPowerModeChange: ((Bool) -> Void)?
    var onPowerSourceChange: ((Bool) -> Void)?
    var onChargingChange: ((Bool) -> Void)?
    var onTimeToFullChargeChange: ((Int) -> Void)?

    private var batterySource: CFRunLoopSource?
    private var observers: [(BatteryEvent) -> Void] = []
    private var previousBatteryInfo: BatteryInfo?

    enum BatteryEvent {
        case powerSourceChanged(isPluggedIn: Bool)
        case batteryLevelChanged(level: Float)
        case lowPowerModeChanged(isEnabled: Bool)
        case isChargingChanged(isCharging: Bool)
        case powerStatusChanged(info: BatteryInfo)
        case timeToFullChargeChanged(time: Int)
        case maxCapacityChanged(capacity: Float)
        case error(description: String)
    }

    private var pendingState: BatteryInfo.PowerState?
    private var confirmation: DispatchWorkItem?
    private var directPowerCheck: Task<Void, Never>?

    private let defaultBatteryInfo = BatteryInfo(
        isPluggedIn: false,
        isCharging: false,
        currentCapacity: 0,
        maxCapacity: 0,
        isInLowPowerMode: false,
        timeToFullCharge: 0
    )

    private init() {
        startMonitoring()
        setupLowPowerModeObserver()
    }

    /// Setup observer for low power mode changes
    private func setupLowPowerModeObserver() {
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(lowPowerModeChanged),
            name: NSNotification.Name.NSProcessInfoPowerStateDidChange,
            object: nil
        )
    }

    /// Called when low power mode is enabled or disabled
    @objc private func lowPowerModeChanged() {
        notifyBatteryChanges()
    }

    /// Starts monitoring battery changes
    private func startMonitoring() {
        guard
            let powerSource = IOPSNotificationCreateRunLoopSource(
                { context in
                    guard let context = context else { return }
                    let manager = Unmanaged<BatteryActivityManager>.fromOpaque(context).takeUnretainedValue()
                    manager.notifyBatteryChanges()
                }, Unmanaged.passUnretained(self).toOpaque())?.takeRetainedValue()
        else {
            return
        }
        batterySource = powerSource
        CFRunLoopAddSource(CFRunLoopGetMain(), powerSource, .commonModes)
    }

    /// Stops monitoring battery changes
    private func stopMonitoring() {
        if let powerSource = batterySource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), powerSource, .commonModes)
            batterySource = nil
        }
    }

    /// Checks for changes in a property and notifies observers
    private func checkAndNotify<T: Equatable>(
        previous: T,
        current: T,
        eventGenerator: (T) -> BatteryEvent
    ) {
        if previous != current {
            enqueueNotification(eventGenerator(current))
        }
    }

    private func notifyBatteryChanges() {
        DispatchQueue.main.async { [weak self] in self?.sampleBattery() }
    }

    private func sampleBattery(confirming expected: BatteryInfo.PowerState? = nil, retries: Int = 2) {
        if let expected, pendingState != expected { return }
        guard let info = MacBatteryManager.shared.currentStatus() else {
            if let expected {
                if retries > 0 {
                    scheduleConfirmation(of: expected, after: 1, retries: retries - 1)
                } else {
                    pendingState = nil
                    confirmation = nil
                }
            }
            return
        }

        let state = info.powerState
        if let previousBatteryInfo, previousBatteryInfo.powerState != state,
            state != expected, state == .direct {
            // A newly connected adapter may report AC before charging starts.
            // Repeated notifications for the same pending state must not restart the wait.
            if pendingState != state {
                scheduleConfirmation(of: state, after: 2.5)
            }
            return
        }
        confirmation?.cancel()
        confirmation = nil
        pendingState = nil
        publish(info)
    }

    private func scheduleConfirmation(of state: BatteryInfo.PowerState, after delay: TimeInterval, retries: Int = 2) {
        confirmation?.cancel()
        pendingState = state
        let work = DispatchWorkItem { [weak self] in self?.sampleBattery(confirming: state, retries: retries) }
        confirmation = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func publish(_ batteryInfo: BatteryInfo) {
        if previousBatteryInfo?.powerState != batteryInfo.powerState {
            monitorDirectPower(batteryInfo)
        }
        // Check for changes
        if let previousInfo = previousBatteryInfo {
            // Usar la función auxiliar para cada propiedad
            checkAndNotify(
                previous: previousInfo.isPluggedIn,
                current: batteryInfo.isPluggedIn,
                eventGenerator: { .powerSourceChanged(isPluggedIn: $0) }
            )

            checkAndNotify(
                previous: previousInfo.currentCapacity,
                current: batteryInfo.currentCapacity,
                eventGenerator: { .batteryLevelChanged(level: $0) }
            )

            checkAndNotify(
                previous: previousInfo.isCharging,
                current: batteryInfo.isCharging,
                eventGenerator: { .isChargingChanged(isCharging: $0) }
            )

            checkAndNotify(
                previous: previousInfo.isInLowPowerMode,
                current: batteryInfo.isInLowPowerMode,
                eventGenerator: { .lowPowerModeChanged(isEnabled: $0) }
            )

            checkAndNotify(
                previous: previousInfo.timeToFullCharge,
                current: batteryInfo.timeToFullCharge,
                eventGenerator: { .timeToFullChargeChanged(time: $0) }
            )

            checkAndNotify(
                previous: previousInfo.maxCapacity,
                current: batteryInfo.maxCapacity,
                eventGenerator: { .maxCapacityChanged(capacity: $0) }
            )

            if previousInfo.powerState != batteryInfo.powerState {
                enqueueNotification(.powerStatusChanged(info: batteryInfo))
            }
        } else {
            // First time notification
            enqueueNotification(.powerSourceChanged(isPluggedIn: batteryInfo.isPluggedIn))
            enqueueNotification(.batteryLevelChanged(level: batteryInfo.currentCapacity))
            enqueueNotification(.isChargingChanged(isCharging: batteryInfo.isCharging))
            enqueueNotification(.lowPowerModeChanged(isEnabled: batteryInfo.isInLowPowerMode))
            enqueueNotification(.timeToFullChargeChanged(time: batteryInfo.timeToFullCharge))
            enqueueNotification(.maxCapacityChanged(capacity: batteryInfo.maxCapacity))
        }

        // Update previous battery info
        previousBatteryInfo = batteryInfo

        // Trigger optional callbacks
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            self.onBatteryLevelChange?(batteryInfo.currentCapacity)
            self.onPowerSourceChange?(batteryInfo.isPluggedIn)
            self.onChargingChange?(batteryInfo.isCharging)
            self.onPowerModeChange?(batteryInfo.isInLowPowerMode)
            self.onTimeToFullChargeChange?(batteryInfo.timeToFullCharge)
            self.onMaxCapacityChange?(batteryInfo.maxCapacity)
        }
    }

    /// Enqueues a notification to be processed
    /// - Parameter event: The battery event
    private func enqueueNotification(_ event: BatteryEvent) {
        DispatchQueue.main.async { [weak self] in
            self?.notifyObservers(event: event)
        }
    }

    /// Initializes the battery information when the manager starts
    /// - Returns: Current battery information
    func initializeBatteryInfo() -> BatteryInfo {
        if previousBatteryInfo == nil {
            previousBatteryInfo = MacBatteryManager.shared.currentStatus()
            if let previousBatteryInfo { monitorDirectPower(previousBatteryInfo) }
        }
        return previousBatteryInfo ?? defaultBatteryInfo
    }

    // Lifting a charge limit need not change the power source or battery percentage.
    // Check during the banner, then less frequently while the adapter stays connected.
    private func monitorDirectPower(_ info: BatteryInfo) {
        directPowerCheck?.cancel()
        directPowerCheck = nil
        guard info.powerState == .direct else { return }
        directPowerCheck = Task { @MainActor [weak self] in
            var fastChecks = 8
            while !Task.isCancelled {
                let interval: Duration = fastChecks > 0 ? .milliseconds(500) : .seconds(5)
                do { try await Task.sleep(for: interval) } catch { return }
                guard let self, self.previousBatteryInfo?.powerState == .direct else { return }
                if fastChecks > 0 { fastChecks -= 1 }
                if let latest = MacBatteryManager.shared.currentStatus(), latest.powerState != .direct {
                    self.sampleBattery()
                }
            }
        }
    }

    /// Adds an observer to listen to battery changes
    /// - Parameter observer: The observer closure to be called on battery events
    /// - Returns: The ID of the observer for later removal
    func addObserver(_ observer: @escaping (BatteryEvent) -> Void) -> Int {
        observers.append(observer)
        return observers.count - 1
    }

    /// Removes an observer by its ID
    /// - Parameter id: The ID of the observer to be removed
    func removeObserver(byId id: Int) {
        guard id >= 0 && id < observers.count else { return }
        observers.remove(at: id)
    }

    /// Notifies all observers of a battery event
    /// - Parameter event: The battery event to notify
    private func notifyObservers(event: BatteryEvent) {
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            for observer in self.observers {
                observer(event)
            }
        }
    }

    /// Determines if the device has a battery
    /// - Returns: True if the computer has a battery, false otherwhise
    func hasBattery() -> Bool {
        MacBatteryManager.shared.currentStatus() != nil
    }

    deinit {
        directPowerCheck?.cancel()
        stopMonitoring()
        NotificationCenter.default.removeObserver(self)
    }

}

/// Struct to hold battery information
struct BatteryInfo {
    var isPluggedIn: Bool
    var isCharging: Bool
    var currentCapacity: Float
    var maxCapacity: Float
    var isInLowPowerMode: Bool
    var timeToFullCharge: Int

    enum PowerState { case battery, charging, direct, full }

    var powerState: PowerState {
        guard isPluggedIn else { return .battery }
        if currentCapacity >= 100 { return .full }
        return isCharging ? .charging : .direct
    }
}
