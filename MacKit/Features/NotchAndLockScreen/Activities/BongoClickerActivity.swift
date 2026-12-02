import SwiftUI

@MainActor
struct BongoClickerActivity: View {
    nonisolated static let spacing: CGFloat = 7
    private static let height: CGFloat = 44
    static let windowClearance = spacing + height + 8
    static let visibilityAnimation = Animation.easeInOut(duration: 0.24)

    let service: BongoClickerService
    let showsActivity: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var isVisible: Bool { showsActivity && service.showsCapsule }

    var body: some View {
        ZStack {
            if isVisible {
                capsule
                    .transition(
                        reduceMotion
                            ? .opacity
                            : .offset(y: -6).combined(with: .scale(scale: 0.92, anchor: .top)).combined(with: .opacity))
            }
        }
        .fixedSize()
        .allowsHitTesting(false)
        .animation(Self.visibilityAnimation, value: isVisible)
    }

    private var capsule: some View {
        HStack(spacing: 8) {
            Image(systemName: "pawprint.fill")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(.orange)
                .accessibilityHidden(true)

            switch service.phase {
            case .idle:
                EmptyView()
            case .waiting:
                Text("将鼠标移入开始连点")
            case .clicking, .finished:
                Text("\(service.sentClicks.formatted()) 次点击")
            }
        }
        .font(.system(size: 14, weight: .semibold))
        .monospacedDigit()
        .foregroundStyle(.white)
        .frame(width: 196, height: Self.height)
        .background(.black, in: Capsule())
        .background(BongoClickRegion())
        .overlay { Capsule().strokeBorder(.white.opacity(0.18)) }
        .shadow(color: .black.opacity(0.28), radius: 4, y: 2)
        .accessibilityIdentifier("BongoClickerActivity")
    }
}
