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

import AppKit
import Combine
import CoreAudio
import Defaults
import Foundation

final class NowPlayingController: ObservableObject, MediaControllerProtocol {
    private static let emptyPlaybackState = PlaybackState(bundleIdentifier: "", title: "", artist: "", album: "")

    func updatePlaybackInfo() async { await refreshSnapshot() }

    // MARK: - Properties
    @Published private(set) var playbackState = emptyPlaybackState

    var playbackStatePublisher: AnyPublisher<PlaybackState, Never> {
        $playbackState.eraseToAnyPublisher()
    }

    var isWorking: Bool {
        return process != nil && process?.isRunning == true
    }
    private var lastMusicItem:
        (title: String, artist: String, album: String, duration: TimeInterval, artworkData: Data?)?

    // MARK: - Media Remote Functions
    private let mediaRemoteBundle: CFBundle
    private let MRMediaRemoteSendCommandFunction: @convention(c) (Int, AnyObject?) -> Void
    private let MRMediaRemoteSetElapsedTimeFunction: @convention(c) (Double) -> Void
    private let MRMediaRemoteSetShuffleModeFunction: @convention(c) (Int) -> Void
    private let MRMediaRemoteSetRepeatModeFunction: @convention(c) (Int) -> Void

    private var process: Process?
    private var pipeHandler: JSONLinesPipeHandler?
    private var streamTask: Task<Void, Never>?
    private var refreshTask: Task<Void, Never>?
    private var restartTask: Task<Void, Never>?
    private var sessionObservers: [NSObjectProtocol] = []
    private let snapshots = SystemMediaSnapshotReader()
    private var refreshingSnapshot = false
    private var startingStream = false
    private var stopped = false
    private var terminatedSources: Set<String> = []
    private var lastReceivedAt = Date.distantPast
    private var pauseConfirmationTask: Task<Void, Never>?
    private var pendingPausedState: PlaybackState?
    private var explicitPlaybackCommandUntil = Date.distantPast
    private var systemPlaybackState = emptyPlaybackState
    private var recentPlayingSources: [PlaybackState] = []
    private var backgroundPlaybackTask: Task<Void, Never>?

    @MainActor var canLaunchIdleMediaApp: Bool {
        isWorking && lastReceivedAt != .distantPast && !playbackState.isPlaying
            && systemPlaybackState == Self.emptyPlaybackState
    }

    // MARK: - Initialization
    init?() {
        guard
            let bundle = CFBundleCreate(
                kCFAllocatorDefault,
                NSURL(fileURLWithPath: "/System/Library/PrivateFrameworks/MediaRemote.framework")),
            let MRMediaRemoteSendCommandPointer = CFBundleGetFunctionPointerForName(
                bundle, "MRMediaRemoteSendCommand" as CFString),
            let MRMediaRemoteSetElapsedTimePointer = CFBundleGetFunctionPointerForName(
                bundle, "MRMediaRemoteSetElapsedTime" as CFString),
            let MRMediaRemoteSetShuffleModePointer = CFBundleGetFunctionPointerForName(
                bundle, "MRMediaRemoteSetShuffleMode" as CFString),
            let MRMediaRemoteSetRepeatModePointer = CFBundleGetFunctionPointerForName(
                bundle, "MRMediaRemoteSetRepeatMode" as CFString)

        else { return nil }

        mediaRemoteBundle = bundle
        MRMediaRemoteSendCommandFunction = unsafeBitCast(
            MRMediaRemoteSendCommandPointer, to: (@convention(c) (Int, AnyObject?) -> Void).self)
        MRMediaRemoteSetElapsedTimeFunction = unsafeBitCast(
            MRMediaRemoteSetElapsedTimePointer, to: (@convention(c) (Double) -> Void).self)
        MRMediaRemoteSetShuffleModeFunction = unsafeBitCast(
            MRMediaRemoteSetShuffleModePointer, to: (@convention(c) (Int) -> Void).self)
        MRMediaRemoteSetRepeatModeFunction = unsafeBitCast(
            MRMediaRemoteSetRepeatModePointer, to: (@convention(c) (Int) -> Void).self)

        Task { @MainActor [weak self] in
            guard let self else { return }
            await self.setupNowPlayingObserver()
            await self.refreshSnapshot()
            self.installRecoveryObservers()
        }
    }

    deinit {
        backgroundPlaybackTask?.cancel()
        pauseConfirmationTask?.cancel()
        refreshTask?.cancel()
        restartTask?.cancel()
        streamTask?.cancel()
        process?.terminationHandler = nil
        if process?.isRunning == true { process?.terminate() }
        if let reader = pipeHandler { Task { await reader.close() } }
        for token in sessionObservers { NSWorkspace.shared.notificationCenter.removeObserver(token) }
    }

    func stopMonitoring() {
        backgroundPlaybackTask?.cancel()
        backgroundPlaybackTask = nil
        pauseConfirmationTask?.cancel()
        pauseConfirmationTask = nil
        pendingPausedState = nil
        stopped = true
        refreshTask?.cancel()
        restartTask?.cancel()
        streamTask?.cancel()
        process?.terminationHandler = nil
        if process?.isRunning == true { process?.terminate() }
        if let reader = pipeHandler { Task { await reader.close() } }
    }

    // MARK: - Protocol Implementation
    func play() async {
        guard await canControlCurrentSession() else { return }
        sendPlayCommand()
    }

    @MainActor func playAfterOpening(_ app: NSRunningApplication) async {
        guard let appID = app.bundleIdentifier else { return }
        let clock = ContinuousClock()
        let deadline = clock.now + .seconds(5)

        repeat {
            do { try await clock.sleep(for: .milliseconds(400)) } catch { return }
            guard !app.isTerminated, Defaults[.idlePlayKeyApp] == appID else { return }
            guard app.isFinishedLaunching, let snapshot = await snapshots.read() else { continue }
            guard !Task.isCancelled, !app.isTerminated, Defaults[.idlePlayKeyApp] == appID,
                !LockScreenManager.shared.isLocked, !DynamicIslandViewCoordinator.shared.cleaningActive
            else { return }

            let payload = snapshot.payload
            let source = payload?.parentApplicationBundleIdentifier ?? payload?.bundleIdentifier
            if let source, source != appID { return }
            if playbackState.isPlaying || payload?.playing == true || (payload?.playbackRate ?? 0) > 0 { return }

            if appID == NetEaseMusicAccessibility.bundleIdentifier {
                // NetEase can expose its playback menu before registering a Now Playing session.
                let canToggle = payload?.playing == false || payload?.playbackRate == 0
                    || (payload?.hasSession != true && !activeAudioOutputBundleIDs().contains(appID))
                if await NetEaseMusicAccessibility.play(app, allowToggle: canToggle) { return }
            }
            if source == appID {
                guard !Task.isCancelled, Defaults[.idlePlayKeyApp] == appID else { return }
                sendPlayCommand()
                return
            }
        } while clock.now < deadline
    }

    private func sendPlayCommand() {
        explicitPlaybackCommandUntil = Date().addingTimeInterval(0.5)
        pauseConfirmationTask?.cancel()
        pauseConfirmationTask = nil
        pendingPausedState = nil
        MRMediaRemoteSendCommandFunction(0, nil)
    }

    func pause() async {
        guard await canControlCurrentSession() else { return }
        explicitPlaybackCommandUntil = Date().addingTimeInterval(0.5)
        pauseConfirmationTask?.cancel()
        pauseConfirmationTask = nil
        pendingPausedState = nil
        MRMediaRemoteSendCommandFunction(1, nil)
    }

    func togglePlay() async {
        guard await canControlCurrentSession() else { return }
        explicitPlaybackCommandUntil = Date().addingTimeInterval(0.5)
        pauseConfirmationTask?.cancel()
        pauseConfirmationTask = nil
        pendingPausedState = nil
        MRMediaRemoteSendCommandFunction(2, nil)
    }

    func nextTrack() async {
        guard await canControlCurrentSession() else { return }
        MRMediaRemoteSendCommandFunction(4, nil)
    }

    func previousTrack() async {
        guard await canControlCurrentSession() else { return }
        MRMediaRemoteSendCommandFunction(5, nil)
    }

    func seek(to time: Double) async {
        guard await canControlCurrentSession() else { return }
        MRMediaRemoteSetElapsedTimeFunction(time)
    }

    func canControlCurrentSession() async -> Bool {
        let expected = playbackState
        guard !expected.bundleIdentifier.isEmpty, let payload = await snapshots.read()?.payload else { return false }
        let source = payload.parentApplicationBundleIdentifier ?? payload.bundleIdentifier
        return source == expected.bundleIdentifier && payload.title == expected.title
            && playbackState.bundleIdentifier == expected.bundleIdentifier && playbackState.title == expected.title
    }

    func isActive() -> Bool {
        return true
    }

    @MainActor func toggleShuffle() async {
        guard await canControlCurrentSession() else { return }
        // MediaRemoteAdapter defines disabled=1, albums=2, tracks=3.
        // Send through the Apple-signed bridge rather than relying on host-private calls.
        let mode = playbackState.isShuffled ? 1 : 3
        if !(await snapshots.setShuffle(mode)) { MRMediaRemoteSetShuffleModeFunction(mode) }
        try? await Task.sleep(for: .milliseconds(250))
        await refreshSnapshot()
    }

    @MainActor func toggleRepeat() async {
        guard await canControlCurrentSession() else { return }
        let newRepeatMode = (playbackState.repeatMode == .off) ? 3 : (playbackState.repeatMode.rawValue - 1)
        systemPlaybackState.repeatMode = RepeatMode(rawValue: newRepeatMode) ?? .off
        playbackState.repeatMode = systemPlaybackState.repeatMode
        MRMediaRemoteSetRepeatModeFunction(newRepeatMode)
    }

    @MainActor private func refreshSnapshot() async {
        guard !stopped, !refreshingSnapshot else { return }
        refreshingSnapshot = true
        defer { refreshingSnapshot = false }
        let lastUpdate = lastReceivedAt
        guard let update = await snapshots.read(), lastReceivedAt == lastUpdate else { return }
        await handleAdapterUpdate(update)
    }

    @MainActor private func scheduleRestart() {
        guard !stopped else { return }
        restartTask?.cancel()
        restartTask = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: .seconds(3)) } catch { return }
            await self?.setupNowPlayingObserver()
            await self?.refreshSnapshot()
        }
    }

    @MainActor private func installRecoveryObservers() {
        guard refreshTask == nil else { return }
        let workspace = NSWorkspace.shared.notificationCenter
        sessionObservers.append(
            workspace.addObserver(forName: NSWorkspace.didTerminateApplicationNotification, object: nil, queue: .main) {
                [weak self] note in
                guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                    let id = app.bundleIdentifier
                else { return }
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.terminatedSources.insert(id)
                    self.recentPlayingSources.removeAll { $0.bundleIdentifier == id }
                    guard self.systemPlaybackState.bundleIdentifier == id else {
                        self.publishPlayback()
                        return
                    }
                    self.pauseConfirmationTask?.cancel()
                    self.pauseConfirmationTask = nil
                    self.pendingPausedState = nil
                    self.recordSystemPlayback(Self.emptyPlaybackState)
                    self.lastReceivedAt = Date()
                }
            })
        sessionObservers.append(
            workspace.addObserver(forName: NSWorkspace.didLaunchApplicationNotification, object: nil, queue: .main) {
                [weak self] note in
                guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                    let id = app.bundleIdentifier
                else { return }
                Task { @MainActor [weak self] in self?.terminatedSources.remove(id) }
            })
        for name in [NSWorkspace.didWakeNotification, NSWorkspace.sessionDidBecomeActiveNotification] {
            let token = NSWorkspace.shared.notificationCenter.addObserver(forName: name, object: nil, queue: .main) {
                [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.process?.terminationHandler = nil
                    if self.process?.isRunning == true { self.process?.terminate() }
                    self.process = nil
                    await self.setupNowPlayingObserver()
                    await self.refreshSnapshot()
                }
            }
            sessionObservers.append(token)
        }
        refreshTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(10)) } catch { return }
                guard let self else { return }
                if self.process?.isRunning != true { await self.setupNowPlayingObserver() }
                if Date().timeIntervalSince(self.lastReceivedAt) >= 10 { await self.refreshSnapshot() }
            }
        }
    }

    // MARK: - Setup Methods
    @MainActor private func setupNowPlayingObserver() async {
        guard !stopped, !startingStream, process?.isRunning != true else { return }
        startingStream = true
        defer { startingStream = false }
        streamTask?.cancel()
        process?.terminationHandler = nil
        if let reader = pipeHandler { await reader.close() }
        guard !stopped, let resources = Bundle.main.resourceURL else { return }
        let next = Process()
        next.executableURL = URL(fileURLWithPath: "/usr/bin/perl")
        next.arguments = [
            resources.appendingPathComponent("mediaremote-adapter.pl").path,
            resources.appendingPathComponent("MediaRemoteAdapter.framework").path, "stream",
        ]
        let reader = JSONLinesPipeHandler()
        let output = await reader.getPipe()
        next.standardOutput = output
        next.standardError = FileHandle.nullDevice
        next.terminationHandler = { [weak self] _ in
            Task { @MainActor [weak self] in self?.scheduleRestart() }
        }
        process = next
        pipeHandler = reader
        do {
            try next.run()
            try? output.fileHandleForWriting.close()
            streamTask = Task { [weak self, reader] in
                await reader.readJSONLines(as: NowPlayingUpdate.self) { [weak self] update in
                    await self?.handleAdapterUpdate(update)
                }
            }
        } catch {
            scheduleRestart()
        }
    }

    // MARK: - Async Stream Processing

    // MARK: - Update Methods
    @MainActor private func handleAdapterUpdate(_ update: NowPlayingUpdate) async {
        guard !stopped else { return }
        let diff = update.diff ?? false
        // The stream sends an empty full payload when idle; a one-shot read returns JSON null.
        if !diff && update.payload?.hasSession != true {
            lastReceivedAt = Date()
            pauseConfirmationTask?.cancel()
            pauseConfirmationTask = nil
            pendingPausedState = nil
            if systemPlaybackState != Self.emptyPlaybackState { recordSystemPlayback(Self.emptyPlaybackState) }
            return
        }
        guard let payload = update.payload else { return }
        let source = payload.parentApplicationBundleIdentifier ?? payload.bundleIdentifier
        if let source, terminatedSources.contains(source) { return }
        // Late diffs without an owner must not resurrect a terminated session.
        if diff && (source ?? "").isEmpty && systemPlaybackState.bundleIdentifier.isEmpty { return }
        let changedSource = source != nil && source != systemPlaybackState.bundleIdentifier
        // Full snapshots can omit metadata during play/pause transitions too.
        // Preserve omitted fields for the same source instead of briefly publishing
        // an empty track (which refetches lyrics and flips the artwork twice).
        var value =
            changedSource
            ? PlaybackState(bundleIdentifier: source ?? "", title: "", artist: "", album: "") : systemPlaybackState
        if let title = payload.title, title != systemPlaybackState.title {
            // Metadata and the elapsed-time update can arrive separately.
            // Never use the preceding song's clock to select the new song's lyric.
            value.currentTime = 0
            value.duration = 0
            value.lastUpdated = Date()
            value.artwork = nil
            value.contentIdentifier = nil
            value.contentURL = nil
        }
        value.title = payload.title ?? value.title
        value.artist = payload.artist ?? value.artist
        value.album = payload.album ?? value.album
        value.duration = payload.duration ?? value.duration
        value.currentTime = payload.elapsedTime ?? value.currentTime
        value.contentIdentifier = payload.contentItemIdentifier ?? value.contentIdentifier
        value.contentURL = payload.contentURL ?? value.contentURL
        if let source { value.bundleIdentifier = source }
        if let mode = payload.shuffleMode { value.isShuffled = mode != 1 }
        if let mode = payload.repeatMode { value.repeatMode = RepeatMode(rawValue: mode) ?? .off }
        if let artwork = payload.artworkData {
            value.artwork = Data(base64Encoded: artwork.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        if let timestamp = payload.timestamp {
            let parser = ISO8601DateFormatter()
            parser.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            value.lastUpdated = parser.date(from: timestamp) ?? ISO8601DateFormatter().date(from: timestamp) ?? Date()
        } else if payload.elapsedTime != nil || !diff {
            value.lastUpdated = Date()
        }
        if let playing = payload.playing {
            if playing != systemPlaybackState.isPlaying && payload.elapsedTime == nil && !changedSource {
                let elapsed =
                    systemPlaybackState.isPlaying
                    ? max(0, Date().timeIntervalSince(systemPlaybackState.lastUpdated)) * systemPlaybackState.playbackRate : 0
                value.currentTime = systemPlaybackState.currentTime + elapsed
                if value.duration > 0 { value.currentTime = min(value.currentTime, value.duration) }
                value.lastUpdated = Date()
            }
            value.isPlaying = playing
        }
        if payload.playing == nil, let rate = payload.playbackRate { value.isPlaying = rate > 0 }
        value.playbackRate = payload.playbackRate ?? (value.isPlaying ? (diff ? systemPlaybackState.playbackRate : 1) : 0)
        if payload.playing == nil, payload.playbackRate == nil,
            pendingPausedState != nil, !changedSource {
            // Metadata-only diffs do not confirm that playback resumed.
            value.isPlaying = false
            value.playbackRate = 0
        }
        lastReceivedAt = Date()
        if !value.isPlaying && systemPlaybackState.isPlaying && !changedSource
            && Date() >= explicitPlaybackCommandUntil {
            pendingPausedState = value
            if pauseConfirmationTask == nil {
                pauseConfirmationTask = Task { @MainActor [weak self] in
                    do { try await Task.sleep(for: .milliseconds(300)) } catch { return }
                    guard let self, let paused = self.pendingPausedState else { return }
                    self.pendingPausedState = nil
                    self.pauseConfirmationTask = nil
                    self.recordSystemPlayback(paused)
                }
            }
            // Preserve the transport state while publishing the new metadata.
            value.isPlaying = true
            value.playbackRate = max(1, systemPlaybackState.playbackRate)
        } else {
            pauseConfirmationTask?.cancel()
            pauseConfirmationTask = nil
            pendingPausedState = nil
        }
        recordSystemPlayback(value)
    }

    @MainActor private func recordSystemPlayback(_ state: PlaybackState) {
        systemPlaybackState = state
        if !state.bundleIdentifier.isEmpty {
            recentPlayingSources.removeAll { $0.bundleIdentifier == state.bundleIdentifier }
            if state.isPlaying, !state.title.isEmpty {
                recentPlayingSources.insert(state, at: 0)
                if recentPlayingSources.count > 8 { recentPlayingSources.removeLast() }
            }
        }
        publishPlayback(force: true)
    }

    @MainActor private func publishPlayback(force: Bool = false) {
        var displayState = systemPlaybackState
        if !displayState.isPlaying, !recentPlayingSources.isEmpty {
            if backgroundPlaybackTask == nil {
                backgroundPlaybackTask = Task { @MainActor [weak self] in
                    while !Task.isCancelled {
                        do { try await Task.sleep(for: .seconds(1)) } catch { return }
                        guard let self else { return }
                        self.publishPlayback()
                    }
                }
            }
            let outputs = activeAudioOutputBundleIDs()
            if let playing = recentPlayingSources.first(where: { candidate in
                outputs.contains { id in
                    id == candidate.bundleIdentifier || id.hasPrefix(candidate.bundleIdentifier + ".")
                }
            }) {
                displayState = playing
            }
        } else {
            backgroundPlaybackTask?.cancel()
            backgroundPlaybackTask = nil
        }

        if force || playbackState != displayState { playbackState = displayState }
    }

    private func activeAudioOutputBundleIDs() -> Set<String> {
        let system = AudioObjectID(kAudioObjectSystemObject)
        var list = audioPropertyAddress(kAudioHardwarePropertyProcessObjectList)
        var byteCount: UInt32 = 0
        let stride = MemoryLayout<AudioObjectID>.stride
        guard AudioObjectGetPropertyDataSize(system, &list, 0, nil, &byteCount) == noErr,
            byteCount >= stride else { return [] }
        var processes = [AudioObjectID](repeating: 0, count: Int(byteCount) / stride)
        let status = processes.withUnsafeMutableBufferPointer { buffer -> OSStatus in
            guard let address = buffer.baseAddress else { return kAudioHardwareUnspecifiedError }
            return AudioObjectGetPropertyData(system, &list, 0, nil, &byteCount, address)
        }
        guard status == noErr else { return [] }
        return Set(processes.prefix(Int(byteCount) / stride).compactMap { process in
            var output = audioPropertyAddress(kAudioProcessPropertyIsRunningOutput)
            var running: UInt32 = 0
            var size = UInt32(MemoryLayout<UInt32>.size)
            guard AudioObjectGetPropertyData(process, &output, 0, nil, &size, &running) == noErr, running != 0
            else { return nil }
            var bundle = audioPropertyAddress(kAudioProcessPropertyBundleID)
            var value: Unmanaged<CFString>?
            size = UInt32(MemoryLayout.size(ofValue: value))
            guard AudioObjectGetPropertyData(process, &bundle, 0, nil, &size, &value) == noErr
            else { return nil }
            return value?.takeRetainedValue() as String?
        })
    }

    private func audioPropertyAddress(_ selector: AudioObjectPropertySelector) -> AudioObjectPropertyAddress {
        .init(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    }

}

struct NowPlayingUpdate: Codable {
    let payload: NowPlayingPayload?
    let diff: Bool?
}

struct NowPlayingPayload: Codable {
    let title: String?
    let artist: String?
    let album: String?
    let duration: Double?
    let elapsedTime: Double?
    let shuffleMode: Int?
    let repeatMode: Int?
    let artworkData: String?
    let timestamp: String?
    let playbackRate: Double?
    let playing: Bool?
    let parentApplicationBundleIdentifier: String?
    let bundleIdentifier: String?
    let contentItemIdentifier: String?
    let contentURL: String?

    var hasSession: Bool {
        playing == true || (playbackRate ?? 0) > 0
            || [
                parentApplicationBundleIdentifier, bundleIdentifier, title, artist, album, contentItemIdentifier,
                contentURL,
            ]
            .contains { $0?.isEmpty == false }
    }
}

// Drain complete UTF-8 lines: partial multibyte characters must not discard a snapshot.
actor JSONLinesPipeHandler {
    private let pipe = Pipe()
    func getPipe() -> Pipe { pipe }
    func readJSONLines<T: Decodable>(as type: T.Type, onLine: @escaping (T) async -> Void) async {
        do {
            for try await line in pipe.fileHandleForReading.bytes.lines {
                guard !Task.isCancelled else { return }
                guard !line.isEmpty, line.utf8.count <= 16_777_216,
                    let decoded = try? JSONDecoder().decode(type, from: Data(line.utf8))
                else { continue }
                await onLine(decoded)
            }
        } catch {
            if !Task.isCancelled { print("MacKit: media stream interrupted; recovery will refresh its snapshot.") }
        }
    }
    func close() {
        try? pipe.fileHandleForReading.close()
        try? pipe.fileHandleForWriting.close()
    }
}

private actor SystemMediaSnapshotReader {
    func setShuffle(_ mode: Int) -> Bool {
        guard let resources = Bundle.main.resourceURL else { return false }
        let child = Process()
        child.executableURL = URL(fileURLWithPath: "/usr/bin/perl")
        child.arguments = [
            resources.appendingPathComponent("mediaremote-adapter.pl").path,
            resources.appendingPathComponent("MediaRemoteAdapter.framework").path, "shuffle", String(mode),
        ]
        child.standardOutput = FileHandle.nullDevice
        child.standardError = FileHandle.nullDevice
        do { try child.run() } catch { return false }
        let timeout = DispatchWorkItem { if child.isRunning { child.terminate() } }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 3, execute: timeout)
        child.waitUntilExit()
        timeout.cancel()
        return child.terminationStatus == 0
    }
    func read() -> NowPlayingUpdate? {
        guard let resources = Bundle.main.resourceURL else { return nil }
        let child = Process()
        child.executableURL = URL(fileURLWithPath: "/usr/bin/perl")
        child.arguments = [
            resources.appendingPathComponent("mediaremote-adapter.pl").path,
            resources.appendingPathComponent("MediaRemoteAdapter.framework").path, "get",
        ]
        let output = Pipe()
        child.standardOutput = output
        child.standardError = FileHandle.nullDevice
        do { try child.run() } catch { return nil }
        try? output.fileHandleForWriting.close()
        let deadline = DispatchWorkItem { if child.isRunning { child.terminate() } }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 3, execute: deadline)
        let data = output.fileHandleForReading.readDataToEndOfFile()
        child.waitUntilExit()
        deadline.cancel()
        guard child.terminationStatus == 0 else { return nil }
        do {
            let payload = try JSONDecoder().decode(NowPlayingPayload?.self, from: data)
            return NowPlayingUpdate(payload: payload, diff: false)
        } catch {
            return nil
        }
    }
}
