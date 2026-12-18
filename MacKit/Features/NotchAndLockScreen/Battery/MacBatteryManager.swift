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

import Foundation
import IOKit
import IOKit.ps

/// Lightweight helper for querying macOS battery charging status and ETA.
final class MacBatteryManager {
    static let shared = MacBatteryManager()

    private init() {}

    func currentStatus() -> BatteryInfo? {
        guard let snapshot = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
            let sources = IOPSCopyPowerSourcesList(snapshot)?.takeRetainedValue() as? [CFTypeRef]
        else { return nil }

        for source in sources {
            guard let description = IOPSGetPowerSourceDescription(snapshot, source)?.takeUnretainedValue()
                as? [String: Any] else { continue }
            guard description[kIOPSTypeKey] as? String == kIOPSInternalBatteryType else { continue }
            let hardware = description[kIOPSPowerSourceStateKey] as? String == kIOPSACPowerValue
                ? chargingSignals() : nil
            return Self.batteryInfo(from: description, hardware: hardware)
        }
        return nil
    }

    private func chargingSignals() -> [String: Any]? {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSmartBattery"))
        guard service != IO_OBJECT_NULL else { return nil }
        defer { IOObjectRelease(service) }
        var properties: Unmanaged<CFMutableDictionary>?
        guard IORegistryEntryCreateCFProperties(service, &properties, kCFAllocatorDefault, 0) == KERN_SUCCESS
        else { return nil }
        return properties?.takeRetainedValue() as? [String: Any]
    }

    static func batteryInfo(from description: [String: Any], hardware: [String: Any]? = nil) -> BatteryInfo? {
        guard description[kIOPSTypeKey] as? String == kIOPSInternalBatteryType,
            let current = description[kIOPSCurrentCapacityKey] as? Float,
            let maximum = description[kIOPSMaxCapacityKey] as? Float,
            maximum > 0, current >= 0, current <= maximum,
            let source = description[kIOPSPowerSourceStateKey] as? String,
            source == kIOPSACPowerValue || source == kIOPSBatteryPowerValue,
            let charging = description[kIOPSIsChargingKey] as? Bool
        else { return nil }

        let pluggedIn = source == kIOPSACPowerValue
        let finishing = description[kIOPSIsFinishingChargeKey] as? Bool ?? false
        // IOPS and the battery controller may update at different times when a limit is lifted.
        // Negative current can be exposed as an unsigned, two's-complement number.
        let currentMA = (hardware?["InstantAmperage"] as? NSNumber)?.int32Value ?? 0
        let controllerCharging = hardware?["ExternalConnected"] as? Bool == true
            && (hardware?["IsCharging"] as? Bool == true || currentMA > 0)
        let isCharging = pluggedIn && current < maximum && (charging || finishing || controllerCharging)
        let minutes = description[kIOPSTimeToFullChargeKey] as? Int ?? 0
        return BatteryInfo(
            isPluggedIn: pluggedIn,
            isCharging: isCharging,
            currentCapacity: current * 100 / maximum,
            maxCapacity: 100,
            isInLowPowerMode: ProcessInfo.processInfo.isLowPowerModeEnabled,
            timeToFullCharge: isCharging ? max(0, minutes) : 0
        )
    }
}
