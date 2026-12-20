import AppKit
import CoreServices

/// The system hosts the extension. A dead extension cannot restart itself.
@MainActor
final class WallpaperRecovery {
    private static let provider = "com.mackit.app.wallpaper.extension"
    private var monitor: Task<Void, Never>?
    private var verification: Task<Void, Never>?
    private var missingChecks = 0
    private var lastAttempt = Date.distantPast
    private var attempts = 0
    private var startupCheckPending = false
    var statusChanged: ((Bool, String?) -> Void)?

    func start() {
        guard monitor == nil, ProcessInfo.processInfo.operatingSystemVersion.majorVersion >= 26 else { return }
        startupCheckPending = true
        monitor = Task { [weak self] in
            self?.check()
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(15)) } catch { return }
                guard let self else { return }
                self.check()
            }
        }
    }

    func stop() {
        monitor?.cancel()
        monitor = nil
        verification?.cancel()
        verification = nil
        missingChecks = 0
    }

    private var providers: [NSRunningApplication] {
        NSRunningApplication.runningApplications(withBundleIdentifier: Self.provider).filter { !$0.isTerminated }
    }

    private var wallpaperAgent: NSRunningApplication? {
        NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.wallpaper.agent").first {
            $0.executableURL?.path == "/System/Library/CoreServices/WallpaperAgent.app/Contents/MacOS/WallpaperAgent"
        }
    }

    private func check() {
        guard verification == nil else { return }
        guard selectedOnDesktop() else {
            missingChecks = 0
            attempts = 0
            return
        }
        let running = providers
        if !running.isEmpty {
            missingChecks = 0
            // Check once per launch, including a provider that starts after login.
            // Two running copies must not continually restart each other's provider.
            if startupCheckPending, let executable = bundledExecutable,
                running.allSatisfy({ $0.executableURL != nil }) {
                startupCheckPending = false
                if running.contains(where: { $0.executableURL?.resolvingSymlinksInPath() != executable }) {
                    recover(.switchProvider)
                }
            }
            return
        }
        missingChecks += 1
        // Two observations avoid restarting during ordinary provider transitions.
        guard missingChecks >= 2, attempts < 3 else { return }
        recover()
    }

    private var pluginURL: URL {
        Bundle.main.bundleURL.resolvingSymlinksInPath()
            .appendingPathComponent("Contents/Extensions/MacKitWallpaper.appex")
    }

    private var bundledExecutable: URL? {
        guard let bundle = Bundle(url: pluginURL), bundle.bundleIdentifier == Self.provider,
            let executable = bundle.executableURL?.resolvingSymlinksInPath(),
            FileManager.default.isExecutableFile(atPath: executable.path)
        else { return nil }
        return executable
    }

    enum Operation { case recoverMissing, switchProvider, restart }

    func recover(_ operation: Operation = .recoverMissing) {
        guard verification == nil else { return }
        guard selectedOnDesktop() else {
            statusChanged?(false, "请先在系统墙纸设置中选择 MacKit 动态壁纸。")
            return
        }
        if operation == .recoverMissing {
            guard providers.isEmpty else {
                statusChanged?(false, nil)
                return
            }
            guard Date().timeIntervalSince(lastAttempt) >= 60 else {
                statusChanged?(false, "正在等待系统恢复，请稍后再试。")
                return
            }
        }

        let app = Bundle.main.bundleURL.resolvingSymlinksInPath()
        guard let executable = bundledExecutable else {
            statusChanged?(false, "当前 MacKit 缺少可用的动态壁纸扩展。")
            return
        }

        statusChanged?(true, nil)
        verification = Task { [weak self] in
            guard let self else { return }
            let previous = self.providers
            let others = NSWorkspace.shared.urlsForApplications(withBundleIdentifier: "com.mackit.app")
                .map { $0.resolvingSymlinksInPath() }
                .filter { url in
                    guard url.path != app.path, url.lastPathComponent == "MacKit.app" else { return false }
                    let plugin = url.appendingPathComponent("Contents/Extensions/MacKitWallpaper.appex")
                    return Bundle(url: plugin)?.bundleIdentifier == Self.provider
                }
            // Restore other hosts even if switching fails, the user changes wallpaper, or the task is cancelled.
            defer {
                for url in others { _ = LSRegisterURL(url as CFURL, true) }
                self.verification = nil
            }
            let registered = await Self.registerProvider(app: app, excluding: others)
            guard !Task.isCancelled else { return }
            guard registered else {
                self.statusChanged?(false, "无法注册当前 MacKit 的动态壁纸扩展。")
                return
            }
            guard self.selectedOnDesktop(), let host = self.wallpaperAgent else {
                self.statusChanged?(false, "请在系统墙纸设置中重新选择 MacKit 壁纸。")
                return
            }
            let running = self.providers
            if operation != .restart && !running.isEmpty
                && running.allSatisfy({ $0.executableURL?.resolvingSymlinksInPath() == executable }) {
                self.statusChanged?(false, nil)
                return
            }
            if operation == .recoverMissing && !running.isEmpty {
                self.statusChanged?(false, nil)
                return
            }
            self.lastAttempt = Date()
            self.attempts += 1
            self.missingChecks = 0
            guard host.terminate() else {
                self.statusChanged?(false, "系统壁纸服务未接受重启请求。")
                return
            }
            // The system may keep the old extension alive across a host restart.
            for provider in previous where !provider.isTerminated {
                _ = provider.terminate()
            }
            let oldPIDs = Set(previous.map(\.processIdentifier))
            for _ in 0..<15 {
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
                let running = self.providers
                if !running.isEmpty && running.allSatisfy({
                    !oldPIDs.contains($0.processIdentifier) && $0.executableURL?.resolvingSymlinksInPath() == executable
                }) {
                    self.attempts = 0
                    self.statusChanged?(false, nil)
                    return
                }
            }
            self.statusChanged?(false, self.providers.isEmpty
                ? "壁纸服务启动超时，请在系统墙纸设置中重新选择 MacKit 壁纸。"
                : "系统未切换到当前 MacKit 的扩展，请在系统墙纸设置中重新选择。")
        }
    }

    private nonisolated static func registerProvider(app: URL, excluding others: [URL]) async -> Bool {
        await Task.detached(priority: .userInitiated) {
            guard LSRegisterURL(app as CFURL, true) == noErr else { return false }
            for other in others {
                let plugin = other.appendingPathComponent("Contents/Extensions/MacKitWallpaper.appex")
                let task = Process()
                task.executableURL = URL(fileURLWithPath: "/usr/bin/pluginkit")
                task.arguments = ["-r", plugin.path]
                task.standardOutput = FileHandle.nullDevice
                task.standardError = FileHandle.nullDevice
                do { try task.run() } catch { return false }
                let timeout = DispatchWorkItem { if task.isRunning { task.terminate() } }
                DispatchQueue.global().asyncAfter(deadline: .now() + 5, execute: timeout)
                task.waitUntilExit()
                timeout.cancel()
                guard task.terminationStatus == 0 else { return false }
            }
            return true
        }.value
    }

    private func selectedOnDesktop() -> Bool {
        let url = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/com.apple.wallpaper/Store/Index.plist")
        guard let data = try? Data(contentsOf: url),
            let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
        else { return false }
        // Ignore SystemDefault and Idle: they may retain MacKit after the desktop changes provider.
        return ["AllSpacesAndDisplays", "Displays", "Spaces"].contains { key in
            Self.containsDesktopProvider(plist[key])
        }
    }

    private static func containsDesktopProvider(_ value: Any?) -> Bool {
        guard let dictionary = value as? [String: Any] else { return false }
        if let desktop = dictionary["Desktop"] as? [String: Any],
            let content = desktop["Content"] as? [String: Any],
            let choices = content["Choices"] as? [[String: Any]],
            choices.contains(where: { $0["Provider"] as? String == provider })
        {
            return true
        }
        return dictionary.filter { $0.key != "Idle" && $0.key != "SystemDefault" }
            .values.contains { containsDesktopProvider($0) }
    }
}
