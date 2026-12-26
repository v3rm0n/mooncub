import AppKit
import Foundation
import MooncubCore

/// Manages the independent `viewer-watchdog` helper process and delivers AppKit screen-rect heartbeats.
@MainActor
public final class WatchdogController {
    private let executableURL: URL
    private let timeoutSeconds: TimeInterval
    private var process: Process?
    private var stdinHandle: FileHandle?
    private var nextLaunchAttempt: Double = 0

    public private(set) var isOffline: Bool = false
    public var onOfflineChanged: ((Bool) -> Void)?

    public init(
        executableURL: URL? = nil,
        timeoutSeconds: TimeInterval = StreamTimingConstants.staleSeconds
    ) {
        self.executableURL = executableURL ?? Self.defaultExecutableURL()
        self.timeoutSeconds = timeoutSeconds
    }

    public static func defaultExecutableURL() -> URL {
        let bundleHelper = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/viewer-watchdog")
        if FileManager.default.isExecutableFile(atPath: bundleHelper.path) {
            return bundleHelper
        }
        let cwd = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
        for candidate in [
            cwd.appendingPathComponent(".build/release/ViewerWatchdog"),
            cwd.appendingPathComponent(".build/debug/ViewerWatchdog"),
            cwd.appendingPathComponent(".build/viewer-watchdog"),
        ] {
            if FileManager.default.isExecutableFile(atPath: candidate.path) {
                return candidate
            }
        }
        return bundleHelper
    }

    public func pulse(screenRect: CGRect, isVisible: Bool, isMinimized: Bool) {
        guard isVisible && !isMinimized else {
            disarm()
            return
        }
        ensureRunning()
        guard let stdinHandle, let process, process.isRunning else {
            return
        }
        let payload = WatchdogHeartbeatProtocol.encode(screenRect: screenRect)
        writeLine(payload, to: stdinHandle)
    }

    public func disarm() {
        guard let stdinHandle, let process, process.isRunning else { return }
        writeLine(WatchdogHeartbeatProtocol.disarmLine, to: stdinHandle)
    }

    public func close() {
        nextLaunchAttempt = 0
        if let stdinHandle {
            try? stdinHandle.close()
            self.stdinHandle = nil
        }
        if let proc = process {
            proc.terminationHandler = nil
            if proc.isRunning {
                proc.terminate()
            }
            process = nil
        }
        setOffline(false)
    }

    private func ensureRunning() {
        if let process, process.isRunning {
            return
        }
        let now = ProcessInfo.processInfo.systemUptime
        guard now >= nextLaunchAttempt else { return }
        nextLaunchAttempt = now + 5.0

        guard FileManager.default.isExecutableFile(atPath: executableURL.path) else {
            setOffline(true)
            return
        }

        let proc = Process()
        proc.executableURL = executableURL
        proc.arguments = [String(timeoutSeconds)]
        let pipe = Pipe()
        proc.standardInput = pipe
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice
        proc.terminationHandler = { [weak self] terminated in
            Task { @MainActor [weak self] in
                guard let self, self.process === terminated else { return }
                self.process = nil
                self.stdinHandle = nil
                self.setOffline(true)
            }
        }

        do {
            try proc.run()
            self.process = proc
            self.stdinHandle = pipe.fileHandleForWriting
            setOffline(false)
        } catch {
            setOffline(true)
        }
    }

    private func writeLine(_ line: String, to handle: FileHandle) {
        guard let data = line.data(using: .utf8) else { return }
        do {
            try handle.write(contentsOf: data)
        } catch {
            close()
            setOffline(true)
        }
    }

    private func setOffline(_ offline: Bool) {
        guard isOffline != offline else { return }
        isOffline = offline
        onOfflineChanged?(offline)
    }
}
