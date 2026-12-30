import AppKit
import Combine
import CoreGraphics
import Observation

@MainActor @Observable
final class BongoClickerService {
    enum Phase: Equatable {
        case idle, waiting, clicking, finished
    }

    static let intervalDefaultsKey = "bongoClicker.intervalSeconds"
    static let defaultInterval = 0.06
    private static let intervalRange = 0.01...Double(Int32.max)
    private static let gameBundleID = "com.Irox-Games.BongoCat"

    private(set) var phase: Phase = .idle
    private(set) var sentClicks = 0
    private(set) var message: String?
    var isActive: Bool { phase == .waiting || phase == .clicking }
    var showsCapsule: Bool { phase != .idle }
    @ObservationIgnored private var activityTask: Task<Void, Never>?
    @ObservationIgnored private var observers: [AnyCancellable] = []
    @ObservationIgnored private weak var clickWindow: DynamicIslandWindow?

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
        if text.isEmpty { return defaultInterval }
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
        guard NotchIntegration.shared.canShowBongoClickRegion else {
            message = "请先启用灵动刘海，并让它显示在屏幕上。"
            return
        }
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
        guard let initialPointer = CGEvent(source: nil)?.location else {
            message = "无法读取鼠标位置。"
            return
        }

        let interval = Duration.seconds(intervalSeconds)
        activityTask?.cancel()
        message = nil
        sentClicks = 0
        phase = .waiting
        activityTask = Task { [weak self] in
            let clock = ContinuousClock()
            var nextClick = clock.now
            var initialPosition: CGPoint? = initialPointer
            while !Task.isCancelled, let self, let target = self.pointerLocation(game: game) {
                let now = clock.now
                if self.phase == .waiting, target != initialPosition {
                    initialPosition = nil
                    self.beginClicking(at: target)
                }
                if self.phase == .clicking, now >= nextClick {
                    guard self.click(at: target, source: source) else { return }
                    nextClick = now + interval
                }
                let nextCheck = now + .milliseconds(50)
                try? await clock.sleep(until: self.phase == .clicking ? min(nextClick, nextCheck) : nextCheck)
            }
        }
    }

    func stop(message: String? = nil, keepCapsule: Bool = false) {
        guard showsCapsule else { return }
        let showFinalCount = keepCapsule && phase == .clicking
        activityTask?.cancel()
        activityTask = nil
        clickWindow?.onBongoPointerExit = nil
        clickWindow = nil
        if isActive { self.message = message }
        phase = showFinalCount ? .finished : .idle
        if showFinalCount {
            activityTask = Task { [weak self] in
                try? await Task.sleep(for: .seconds(1))
                guard !Task.isCancelled else { return }
                self?.phase = .idle
                self?.activityTask = nil
            }
        }
    }

    private func pointerLocation(game: NSRunningApplication) -> CGPoint? {
        guard !game.isTerminated else {
            stop(message: "Bongo Cat 已退出。")
            return nil
        }
        guard NotchIntegration.shared.canShowBongoClickRegion else {
            stop(message: "灵动岛已隐藏。")
            return nil
        }
        guard let pointer = CGEvent(source: nil)?.location else {
            stop(message: "无法读取鼠标位置。")
            return nil
        }
        if phase == .clicking, clickWindow?.containsBongoClickRegion(at: NSEvent.mouseLocation) != true {
            stopAfterPointerExit()
            return nil
        }
        return pointer
    }

    private func beginClicking(at target: CGPoint) {
        guard let window = NotchIntegration.shared.bongoClickWindow(at: target) else { return }
        clickWindow = window
        window.onBongoPointerExit = { [weak self] in self?.stopAfterPointerExit() }
        phase = .clicking
    }

    private func stopAfterPointerExit() {
        stop(keepCapsule: true)
    }

    private func click(at target: CGPoint, source: CGEventSource) -> Bool {
        guard let clickWindow, NotchIntegration.shared.bongoClickWindow(at: target) === clickWindow else {
            if self.clickWindow?.containsBongoClickRegion(at: NSEvent.mouseLocation) == true {
                stop(message: "无法将点击发送到连点胶囊。", keepCapsule: true)
            } else {
                stopAfterPointerExit()
            }
            return false
        }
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
