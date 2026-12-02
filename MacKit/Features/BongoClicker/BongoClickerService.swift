import AppKit
import Combine
import CoreGraphics
import Observation

@MainActor @Observable
final class BongoClickerService {
    enum Phase: Equatable {
        case idle, countdown(Int), clicking
    }

    static let intervalDefaultsKey = "bongoClicker.intervalSeconds"
    static let defaultInterval = 0.16
    private static let intervalRange = 0.01...Double(Int32.max)
    private static let gameBundleID = "com.Irox-Games.BongoCat"

    private(set) var phase: Phase = .idle
    private(set) var sentClicks = 0
    private(set) var message: String?
    var isActive: Bool { phase != .idle }
    @ObservationIgnored private var run: Task<Void, Never>?
    @ObservationIgnored private var observers: [AnyCancellable] = []

    init() {
        let center = NSWorkspace.shared.notificationCenter
        for name in [
            NSWorkspace.willSleepNotification, NSWorkspace.sessionDidResignActiveNotification,
            NSWorkspace.activeSpaceDidChangeNotification,
        ] {
            observers.append(
                center.publisher(for: name).receive(on: DispatchQueue.main).sink { [weak self] _ in
                    self?.stop()
                })
        }
    }

    static func numericIntervalText(_ text: String, decimalSeparator: String?) -> String? {
        let normalized = text.replacingOccurrences(of: decimalSeparator ?? ".", with: ".")
        let parts = normalized.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count <= 2, parts.joined().allSatisfy({ $0.isASCII && $0.isNumber }) else { return nil }
        return normalized
    }

    static func interval(from text: String, decimalSeparator: String?) -> Double? {
        guard let input = numericIntervalText(text, decimalSeparator: decimalSeparator),
            let seconds = Double(input),
            intervalRange.contains(seconds)
        else { return nil }
        return seconds
    }

    func startUsingSavedInterval() {
        let saved = UserDefaults.standard.string(forKey: Self.intervalDefaultsKey) ?? ""
        let interval = Self.interval(from: saved, decimalSeparator: nil) ?? Self.defaultInterval
        start(intervalSeconds: interval)
    }

    func start(intervalSeconds: Double) {
        guard !isActive, Self.intervalRange.contains(intervalSeconds) else { return }
        guard let game = NSRunningApplication.runningApplications(withBundleIdentifier: Self.gameBundleID).first else {
            message = "请先在 Steam 中启动 Bongo Cat。"
            return
        }
        guard CGPreflightPostEventAccess() else {
            message = "无法发送鼠标事件，请检查 MacKit 的辅助功能权限。"
            return
        }
        guard let source = CGEventSource(stateID: .privateState) else {
            message = "无法创建鼠标事件源。"
            return
        }

        let interval = Duration.seconds(intervalSeconds)
        message = nil
        sentClicks = 0
        phase = .countdown(3)
        run = Task { [weak self] in
            for remaining in [2, 1, 0] {
                try? await Task.sleep(for: .seconds(1))
                guard !Task.isCancelled else { return }
                if remaining > 0 { self?.phase = .countdown(remaining) }
            }
            guard let target = CGEvent(source: nil)?.location else {
                self?.stop(message: "无法读取鼠标位置。")
                return
            }
            self?.phase = .clicking
            let clock = ContinuousClock()
            var nextClick = clock.now
            while !Task.isCancelled, self?.canContinue(at: target, game: game) == true {
                let now = clock.now
                if now >= nextClick {
                    guard self?.click(at: target, source: source) == true else { return }
                    nextClick = now + interval
                }
                try? await clock.sleep(until: min(nextClick, now + .milliseconds(50)))
            }
        }
    }

    func stop(message: String? = nil) {
        guard isActive else { return }
        run?.cancel()
        run = nil
        phase = .idle
        self.message = message
    }

    private func canContinue(at target: CGPoint, game: NSRunningApplication) -> Bool {
        guard !game.isTerminated else {
            stop(message: "Bongo Cat 已退出。")
            return false
        }
        guard CGEvent(source: nil)?.location == target else {
            stop(message: "鼠标已移动，连点已停止。")
            return false
        }
        return true
    }

    private func click(at target: CGPoint, source: CGEventSource) -> Bool {
        guard CGPreflightPostEventAccess(),
            let down = CGEvent(
                mouseEventSource: source, mouseType: .leftMouseDown, mouseCursorPosition: target, mouseButton: .left),
            let up = CGEvent(
                mouseEventSource: source, mouseType: .leftMouseUp, mouseCursorPosition: target, mouseButton: .left)
        else {
            stop(message: "无法发送鼠标事件，请检查 MacKit 的辅助功能权限。")
            return false
        }
        for event in [down, up] {
            event.flags = []
            event.setIntegerValueField(.mouseEventClickState, value: 1)
            event.post(tap: .cghidEventTap)
        }
        sentClicks += 1
        return true
    }
}
