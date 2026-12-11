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

import Defaults
import SwiftUI

struct LockScreenLiveActivity: View {
    @EnvironmentObject var vm: DynamicIslandViewModel
    @ObservedObject private var lockScreenManager = LockScreenManager.shared
    @StateObject private var iconAnimator = LockIconAnimator(initiallyLocked: LockScreenManager.shared.isLocked)

    private var layout: ClosedNotchActivityLayout {
        ClosedNotchActivityLayout(notchHeight: vm.effectiveClosedNotchHeight)
    }

    var body: some View {
        let iconSize = max(0, vm.effectiveClosedNotchHeight - 12)
        HStack(spacing: 0) {
            LockIconProgressView(progress: iconAnimator.progress)
                .frame(width: iconSize, height: iconSize)
                .frame(width: layout.wingWidth())

            Color.black
                .frame(width: max(vm.closedNotchSize.width, ClosedNotchActivityLayout.minimumCenterWidth))

            Color.clear
                .frame(width: layout.wingWidth())
        }
        .frame(height: vm.effectiveClosedNotchHeight)
        .onAppear {
            iconAnimator.update(isLocked: lockScreenManager.isLocked, animated: false)
        }
        .onChange(of: lockScreenManager.isLocked) { _, locked in
            iconAnimator.update(isLocked: locked)
        }
    }
}
