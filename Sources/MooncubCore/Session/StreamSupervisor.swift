import AppKit
import CoreVideo
import Darwin
import Foundation
import Observation

public struct SendablePixelBuffer: @unchecked Sendable {
    public let buffer: CVPixelBuffer

    public init(_ buffer: CVPixelBuffer) {
        self.buffer = buffer
    }
}

public enum BridgeLogEvent: Sendable, Equatable {
    case route(String)
    case sessionExpired
    case disconnected(String)
    case stage(stage: String, timeoutReason: String)
}

/// Parses only known sanitized `avent-webrtc-bridge` status lines.
/// Never exposes or saves raw bridge logs (which may contain private account or network details).
public enum BridgeLogParser {
    public static func parse(
        line: String,
        hasReceivedFrame: Bool,
        currentStage: String
    ) -> BridgeLogEvent? {
        if line.contains("Mooncub route: ") {
            for route in ["Local", "Relay", "Direct"] {
                if line.contains("Mooncub route: \(route)") {
                    return .route(route)
                }
            }
            return nil
        }

        if hasReceivedFrame {
            return nil
        }

        if line.contains("SID_INVALID")
            || line.contains("USER_SESSION_LOSS")
            || line.contains("USER_SESSION_INVALID") {
            return .sessionExpired
        }
        if line.contains("No TURN allocation") {
            return .disconnected("Cloud relay unavailable.")
        }
        if line.contains("the camera never answered") {
            return .disconnected("Camera did not answer.")
        }
        if line.contains("the connection to it never came up") {
            return .disconnected("Camera answered but video could not connect.")
        }
        if line.contains("Serving 1 cameras") {
            return .stage(stage: "Connecting to cloud", timeoutReason: "Cloud messaging unavailable.")
        }
        if line.contains("MQTT connected for device") {
            return .stage(stage: "Requesting video", timeoutReason: "Could not start camera session.")
        }
        if line.contains("Requesting TURN relay") {
            return .stage(stage: "Requesting relay", timeoutReason: "Cloud relay did not respond.")
        }
        if line.contains("TURN allocation ready") && currentStage == "Requesting relay" {
            return .stage(stage: "Relay ready, waiting for camera", timeoutReason: "Camera did not answer.")
        }
        if line.contains("Offer to monitor:") && currentStage == "Requesting video" {
            return .stage(stage: "Waiting for camera", timeoutReason: "Camera did not answer.")
        }
        if line.contains("Answer from monitor:") {
            return .stage(stage: "Connecting video", timeoutReason: "Camera answered but video could not connect.")
        }
        if line.contains("WebRTC connection established") {
            return .stage(stage: "Waiting for video", timeoutReason: "Connected but no video received.")
        }
        return nil
    }
}

public protocol BridgeProcessHandle: AnyObject, Sendable {
    var isRunning: Bool { get }
    var environment: [String: String] { get }
    func terminate()
}

public final class SystemBridgeProcess: BridgeProcessHandle, @unchecked Sendable {
    private let process: Process
    private let tempDir: URL
    private let outputPipe: Pipe
    public let environment: [String: String]
    private let lineBufferLock = NSLock()
    private var partialLine = Data()

    public var isRunning: Bool { process.isRunning }

    public init(
        executableURL: URL,
        configJSON: Data,
        environment: [String: String],
        onLine: @escaping @Sendable (String) -> Void
    ) throws {
        self.environment = environment
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("mooncub-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true, attributes: [
            .posixPermissions: 0o700,
        ])
        self.tempDir = tempDir

        let proc = Process()
        proc.executableURL = executableURL
        proc.arguments = ["addon", "--config", "/dev/stdin", "--bind", "127.0.0.1", "--talkback-mode", "on_demand"]
        proc.currentDirectoryURL = tempDir
        var fullEnv = ProcessInfo.processInfo.environment
        for (k, v) in environment {
            fullEnv[k] = v
        }
        proc.environment = fullEnv

        let stdinPipe = Pipe()
        let mergedPipe = Pipe()
        proc.standardInput = stdinPipe
        proc.standardOutput = mergedPipe
        proc.standardError = mergedPipe
        self.process = proc
        self.outputPipe = mergedPipe

        mergedPipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let chunk = handle.availableData
            guard !chunk.isEmpty, let self else {
                handle.readabilityHandler = nil
                return
            }
            let lines = self.consumeLines(chunk)
            for line in lines {
                onLine(line)
            }
        }

        try proc.run()
        try? stdinPipe.fileHandleForWriting.write(contentsOf: configJSON)
        try? stdinPipe.fileHandleForWriting.close()
    }

    private func consumeLines(_ chunk: Data) -> [String] {
        lineBufferLock.lock()
        defer { lineBufferLock.unlock() }
        partialLine.append(chunk)
        var lines: [String] = []
        while let newline = partialLine.firstIndex(of: 0x0A) {
            let lineData = partialLine[partialLine.startIndex..<newline]
            partialLine.removeSubrange(partialLine.startIndex...newline)
            if let str = String(data: lineData, encoding: .utf8) {
                lines.append(str)
            }
        }
        if partialLine.count > 4096 {
            partialLine.removeFirst(partialLine.count - 4096)
        }
        return lines
    }

    public func terminate() {
        outputPipe.fileHandleForReading.readabilityHandler = nil
        if process.isRunning {
            kill(process.processIdentifier, SIGKILL)
            process.waitUntilExit()
        }
        try? FileManager.default.removeItem(at: tempDir)
    }

    deinit {
        terminate()
    }
}

/// Formats and parses the AppKit screen-rect heartbeat protocol shared between `Mooncub` and `ViewerWatchdog`.
public enum WatchdogHeartbeatProtocol {
    public static func encode(screenRect: CGRect) -> String {
        "\(screenRect.origin.x) \(screenRect.origin.y) \(screenRect.size.width) \(screenRect.size.height)\n"
    }

    public static let disarmLine = "\n"

    public static func decode(_ line: String) -> CGRect? {
        let parts = line.split(whereSeparator: { $0.isWhitespace }).compactMap { Double($0) }
        guard parts.count == 4, parts[2] > 0, parts[3] > 0 else { return nil }
        return CGRect(x: parts[0], y: parts[1], width: parts[2], height: parts[3])
    }
}

/// Owns off-main-actor RTSP, RTP depacketization, VideoToolbox hardware decode, and G.711 audio playback.
private final class MediaPipeline: @unchecked Sendable {
    private let queue = DispatchQueue(label: "ee.enum.mooncub.media", qos: .userInitiated)
    private let audioPlayer: G711AudioPlayer
    private let timing: VideoTiming
    private var rtspClient: RTSPClient?
    private var depacketizer: RTPVideoDepacketizer?
    private var decoder: VideoDecoder?
    private var audioCodec: AudioCodec = .pcmu
    private var stopped = false

    init(audioPlayer: G711AudioPlayer, timing: VideoTiming) {
        self.audioPlayer = audioPlayer
        self.timing = timing
    }

    func start(
        streamURL: String,
        onFrame: @escaping @Sendable (SendablePixelBuffer, Double?) -> Void,
        onDisconnect: @escaping @Sendable () -> Void
    ) -> Bool {
        audioPlayer.start()

        let callbacks = RTSPClient.Callbacks(
            onSDP: { [weak self] sdp in
                guard let self else { return }
                self.queue.async {
                    guard !self.stopped else { return }
                    self.depacketizer = RTPVideoDepacketizer(codec: sdp.videoCodec)
                    self.decoder?.invalidate()
                    self.decoder = VideoDecoder(
                        codec: sdp.videoCodec,
                        initialParameterSets: sdp.spropParameterSets
                    )
                    self.audioCodec = sdp.audioCodec
                }
            },
            onVideoRTP: { [weak self] packet in
                guard let self else { return }
                self.queue.async {
                    guard !self.stopped,
                          let depacketizer = self.depacketizer,
                          let decoder = self.decoder else {
                        return
                    }
                    for au in depacketizer.push(packet) {
                        let received = self.timing.resolveRTPTimestamp(au.timestamp)
                        decoder.decode(au) { frame in
                            onFrame(SendablePixelBuffer(frame.pixelBuffer), received)
                        }
                    }
                }
            },
            onAudioRTP: { [weak self] packet in
                guard let self else { return }
                self.queue.async {
                    guard !self.stopped else { return }
                    self.audioPlayer.enqueue(packet: packet, defaultCodec: self.audioCodec)
                }
            },
            onDisconnect: { _ in
                onDisconnect()
            }
        )

        guard let client = RTSPClient(url: streamURL, callbacks: callbacks) else {
            return false
        }
        rtspClient = client
        client.start()
        return true
    }

    func stop() {
        rtspClient?.stop()
        rtspClient = nil
        queue.async { [weak self] in
            guard let self else { return }
            self.stopped = true
            self.decoder?.invalidate()
            self.decoder = nil
            self.depacketizer = nil
        }
        audioPlayer.stop()
    }
}

/// Manages `bridge` lifecycle, RTSP/VideoToolbox/Audio streaming, reconnect/backoff,
/// freeze/duplicate-frame safety guards, App Nap suppression, and macOS sleep/wake handling.
@MainActor
@Observable
public final class StreamSupervisor {
    public struct Clock: Sendable {
        public var monotonic: @Sendable () -> Double
        public var wall: @Sendable () -> TimeInterval

        public init(
            monotonic: @escaping @Sendable () -> Double = { ProcessInfo.processInfo.systemUptime },
            wall: @escaping @Sendable () -> TimeInterval = { Date().timeIntervalSince1970 }
        ) {
            self.monotonic = monotonic
            self.wall = wall
        }
    }

    public typealias BridgeLauncher = @Sendable (
        _ config: BridgeConfig,
        _ port: Int,
        _ env: [String: String],
        _ onLine: @escaping @Sendable (String) -> Void
    ) throws -> any BridgeProcessHandle

    public typealias PortProbe = @Sendable (_ port: Int) -> Bool

    // MARK: - Observable State
    public private(set) var route: String = ""
    public private(set) var frameTimeText: String = ""
    public private(set) var frameReceivedMonotonic: Double?
    public private(set) var warningTitle: String = ""
    public private(set) var placeholderText: String = ""
    public private(set) var temperatureCelsius: Double?
    public private(set) var isSessionExpired: Bool = false
    public private(set) var retryCount: Int = 0
    public private(set) var quality: String = "hd"
    public private(set) var currentStreamURL: String = ""
    public private(set) var currentRelayEnabled: Bool = false
    public private(set) var isRetryScheduled: Bool = false
    public private(set) var lastScheduledRetryDelay: TimeInterval = 0
    public private(set) var isStaleTimerActive: Bool = false
    public private(set) var isBridgeActive: Bool = false

    // MARK: - Callbacks for VideoCanvas / Watchdog
    public var onFrameAccepted: ((CVPixelBuffer, Double?, String) -> Void)?
    public var onFrameCleared: ((String, String) -> Void)?
    public var onHudRefreshNeeded: (() -> Void)?
    public var onWatchdogPulse: (() -> Void)?
    public var onWatchdogDisarm: (() -> Void)?
    public var onWatchdogClose: (() -> Void)?

    // MARK: - Internal State
    public let preferences: PreferencesStore
    public let apiClient: TuyaAPIClient
    public let pixelComparator = PixelBufferComparator()
    public private(set) var timing: VideoTiming

    private let clock: Clock
    private let bridgeLauncher: BridgeLauncher
    private let portProbe: PortProbe
    private let audioPlayer: G711AudioPlayer
    private let startRTSPClient: Bool

    private var config: BridgeConfig?
    private var cameras: [BridgeCamera] = []
    private var currentCameraIndex: Int = 0
    private var bridgeProcess: (any BridgeProcessHandle)?
    private var mediaPipeline: MediaPipeline?
    private var activeGeneration: UInt64 = 0

    private var port: Int = 0
    private var stage: String = "Checking account"
    private var timeoutReason: String = "Account service did not respond."
    private var lastError: String = ""
    public private(set) var startedMonotonic: Double = 0
    public private(set) var lastFrameMonotonic: Double?
    public private(set) var lastTickWallTime: TimeInterval = 0
    private var nextTemperaturePoll: Double = 0
    private var temperatureTask: Task<Void, Never>?

    private var tickTimer: Timer?
    private var staleTimer: Timer?
    private var retryTimer: Timer?
    private var activityToken: NSObjectProtocol?
    private var sleepObserver: NSObjectProtocol?
    private var wakeObserver: NSObjectProtocol?
    private var rtspDisconnected = false
    private var mediaStarted = false

    public var currentBridgeEnvironment: [String: String] {
        bridgeProcess?.environment ?? [:]
    }

    public init(
        preferences: PreferencesStore,
        apiClient: TuyaAPIClient = TuyaAPIClient(),
        clock: Clock = Clock(),
        bridgeExecutableURL: URL? = nil,
        bridgeLauncher: BridgeLauncher? = nil,
        portProbe: PortProbe? = nil,
        startRTSPClient: Bool = true
    ) {
        self.preferences = preferences
        self.apiClient = apiClient
        self.clock = clock
        self.timing = VideoTiming(wallNow: clock.wall(), monotonicNow: clock.monotonic())
        self.audioPlayer = G711AudioPlayer(muted: !preferences.cameraAudio)
        self.startRTSPClient = startRTSPClient

        if let bridgeLauncher {
            self.bridgeLauncher = bridgeLauncher
        } else {
            let exeURL = bridgeExecutableURL ?? Self.defaultBridgeURL()
            self.bridgeLauncher = { config, _, env, onLine in
                let data = try JSONEncoder().encode(config)
                return try SystemBridgeProcess(
                    executableURL: exeURL,
                    configJSON: data,
                    environment: env,
                    onLine: onLine
                )
            }
        }

        self.portProbe = portProbe ?? Self.defaultPortProbe

        let wsCenter = NSWorkspace.shared.notificationCenter
        self.sleepObserver = wsCenter.addObserver(
            forName: NSWorkspace.willSleepNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.handleSystemSleep()
            }
        }
        self.wakeObserver = wsCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.handleSystemWake()
            }
        }
    }

    public static func defaultBridgeURL() -> URL {
        let bundleURL = Bundle.main.bundleURL
        let helpersURL = bundleURL.appendingPathComponent("Contents/Helpers/bridge")
        if FileManager.default.isExecutableFile(atPath: helpersURL.path) {
            return helpersURL
        }
        return URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            .appendingPathComponent(".build/bridge")
    }

    nonisolated public static func defaultPortProbe(_ port: Int) -> Bool {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { close(fd) }

        let flags = fcntl(fd, F_GETFL, 0)
        if flags >= 0 {
            _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
        }

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = UInt16(port).bigEndian
        inet_pton(AF_INET, "127.0.0.1", &addr.sin_addr)

        let res = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        if res == 0 {
            return true
        }
        if errno != EINPROGRESS {
            return false
        }

        var pfd = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
        let pollRes = poll(&pfd, 1, 50)
        guard pollRes > 0 else { return false }
        var soError: Int32 = 0
        var len = socklen_t(MemoryLayout<Int32>.size)
        getsockopt(fd, SOL_SOCKET, SO_ERROR, &soError, &len)
        return soError == 0
    }

    private static func allocateEphemeralLoopbackPort() -> Int {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return 38554 }
        defer { close(fd) }

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        inet_pton(AF_INET, "127.0.0.1", &addr.sin_addr)

        let bound = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bound == 0 else { return 38554 }

        var actual = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        let ok = withUnsafeMutablePointer(to: &actual) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                getsockname(fd, $0, &len)
            }
        }
        guard ok == 0 else { return 38554 }
        return Int(UInt16(bigEndian: actual.sin_port))
    }

    // MARK: - Public Control API

    public func configure(config: BridgeConfig, cameraIndex: Int = 0) {
        self.config = config
        self.cameras = config.cameras
        self.currentCameraIndex = max(0, min(cameraIndex, max(0, config.cameras.count - 1)))
        self.isSessionExpired = false
        connectCamera()
    }

    public func selectCamera(at index: Int) {
        guard index >= 0, index < cameras.count, index != currentCameraIndex else { return }
        pixelComparator.reset()
        currentCameraIndex = index
        connectCamera()
    }

    public func connectCamera() {
        stopStream(reconnecting: true)
        retryCount = 0
        lastError = ""
        isSessionExpired = false
        startStream()
    }

    public func setAudioEnabled(_ enabled: Bool) {
        audioPlayer.isMuted = !enabled
    }

    public func refreshTemperaturePreference() {
        if !preferences.showTemperature {
            temperatureTask?.cancel()
            temperatureTask = nil
            temperatureCelsius = nil
            nextTemperaturePoll = 0
            onHudRefreshNeeded?()
        } else {
            nextTemperaturePoll = 0
            if lastFrameMonotonic != nil {
                pollTemperatureIfNeeded(now: clock.monotonic())
            }
            onHudRefreshNeeded?()
        }
    }

    public func stopStream(reconnecting: Bool = false) {
        activeGeneration &+= 1
        retryTimer?.invalidate()
        retryTimer = nil
        isRetryScheduled = false

        tickTimer?.invalidate()
        tickTimer = nil

        staleTimer?.invalidate()
        staleTimer = nil
        isStaleTimerActive = false

        route = ""
        frameTimeText = ""
        frameReceivedMonotonic = nil
        clearDisplay(placeholder: "", warning: "")
        onWatchdogDisarm?()

        if !reconnecting {
            pixelComparator.reset()
            onWatchdogClose?()
            releaseActivityToken()
        }

        temperatureTask?.cancel()
        temperatureTask = nil
        temperatureCelsius = nil
        nextTemperaturePoll = 0

        mediaPipeline?.stop()
        mediaPipeline = nil
        mediaStarted = false
        rtspDisconnected = false

        bridgeProcess?.terminate()
        bridgeProcess = nil
        isBridgeActive = false
        lastFrameMonotonic = nil
    }

    public func startStream() {
        guard let config, currentCameraIndex < cameras.count else { return }

        beginActivityTokenIfNeeded()
        activeGeneration &+= 1
        let gen = activeGeneration

        let relay = (retryCount % 2) == 1
        currentRelayEnabled = relay
        quality = (retryCount % 4) >= 2 ? "sd" : "hd"
        stage = "Checking account"
        timeoutReason = "Account service did not respond."
        showProgress(elapsed: 0)

        port = Self.allocateEphemeralLoopbackPort()
        currentStreamURL = "rtsp://127.0.0.1:\(port)/monitor/\(quality)"
        let launchConfig = config.forBridgeLaunch(camera: cameras[currentCameraIndex], port: port)

        timing = VideoTiming(wallNow: clock.wall(), monotonicNow: clock.monotonic())
        let env = [
            "MOONCUB_EPOCH_MS": String(timing.epochMS),
            "MOONCUB_RELAY": relay ? "1" : "0",
        ]

        do {
            bridgeProcess = try bridgeLauncher(launchConfig, port, env) { [weak self] line in
                Task { @MainActor [weak self] in
                    guard let self, self.activeGeneration == gen else { return }
                    self.handleBridgeLogLine(line)
                }
            }
            isBridgeActive = true
        } catch {
            isBridgeActive = false
            disconnected(message: "Could not start camera helper.")
            return
        }

        startedMonotonic = clock.monotonic()
        lastTickWallTime = clock.wall()
        mediaStarted = false
        rtspDisconnected = false
        audioPlayer.isMuted = !preferences.cameraAudio

        tickTimer?.invalidate()
        let tick = Timer(timeInterval: 0.25, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.tick()
            }
        }
        RunLoop.main.add(tick, forMode: .common)
        tickTimer = tick
    }

    // MARK: - Testing / Deterministic Control Helpers

    public func simulateBridgeLine(_ line: String) {
        handleBridgeLogLine(line)
    }

    public func simulateStartAge(_ seconds: TimeInterval) {
        startedMonotonic -= seconds
    }

    public func simulateLastFrameAge(_ seconds: TimeInterval) {
        if let lf = lastFrameMonotonic {
            lastFrameMonotonic = lf - seconds
        }
    }

    public func simulateLastTickWallGap(_ seconds: TimeInterval) {
        lastTickWallTime -= seconds
    }

    public func forceRetryNow() {
        guard isRetryScheduled else { return }
        retryTimer?.invalidate()
        retryTimer = nil
        isRetryScheduled = false
        startStream()
    }

    public func setRetryCountForTesting(_ count: Int) {
        retryCount = count
    }

    public func setLastFrameForTesting(_ monotonic: Double?) {
        lastFrameMonotonic = monotonic
    }

    public func markMediaStartedForTesting() {
        mediaStarted = true
    }

    public func simulateMediaStopped() {
        rtspDisconnected = true
    }

    // MARK: - Supervision Loop

    public var isViewerPaused: Bool {
        mediaStarted && (clock.wall() - lastTickWallTime) >= StreamTimingConstants.staleSeconds
    }

    public func tick() {
        guard bridgeProcess != nil || mediaStarted else { return }

        if isViewerPaused {
            disconnected(message: "Viewer paused. Restarting video.")
            return
        }
        lastTickWallTime = clock.wall()
        let now = clock.monotonic()

        if lastFrameMonotonic == nil {
            let elapsed = now - startedMonotonic
            if elapsed >= StreamTimingConstants.startTimeout {
                disconnected(message: timeoutReason)
                return
            }
            showProgress(elapsed: elapsed)
        }

        if let bridge = bridgeProcess, !bridge.isRunning {
            isBridgeActive = false
            disconnected(message: lastFrameMonotonic != nil ? "Camera connection closed." : timeoutReason)
            return
        }

        if !mediaStarted && startRTSPClient {
            if portProbe(port) {
                startMediaPipeline()
            }
        }

        if mediaStarted && rtspDisconnected {
            disconnected(message: lastFrameMonotonic != nil ? "Video stopped." : timeoutReason)
            return
        }

        if let lastFrame = lastFrameMonotonic {
            if now - lastFrame >= StreamTimingConstants.reconnectSeconds {
                disconnected(message: "No fresh video received.")
                return
            }
            if now - lastFrame >= StreamTimingConstants.staleSeconds {
                warnStale()
            } else {
                onWatchdogPulse?()
                onHudRefreshNeeded?()
            }
            pollTemperatureIfNeeded(now: now)
        }
    }

    public func warnStale() {
        guard !frameTimeText.isEmpty else { return }
        staleTimer?.invalidate()
        staleTimer = nil
        isStaleTimerActive = false
        let lastChange = frameTimeText
        frameTimeText = ""
        frameReceivedMonotonic = nil
        clearDisplay(
            placeholder: "Last change \(lastChange)\nCheck on your baby.",
            warning: "Video may be frozen"
        )
        onWatchdogDisarm?()
    }

    /// Processes a decoded video frame, rejecting byte-identical frames and updating timers/HUD.
    @discardableResult
    public func receiveDecodedFrame(_ pixelBuffer: CVPixelBuffer, receivedMonotonic: Double?) -> Bool {
        if isViewerPaused {
            return false
        }
        guard pixelComparator.acceptIfChanged(pixelBuffer) else {
            return false
        }

        let now = clock.monotonic()
        let wallNow = clock.wall()
        retryCount = 0
        lastError = ""
        lastFrameMonotonic = now
        frameReceivedMonotonic = receivedMonotonic

        let wallTimestamp: TimeInterval
        if let receivedMonotonic {
            wallTimestamp = wallNow - (now - receivedMonotonic)
        } else {
            wallTimestamp = wallNow
        }
        frameTimeText = Self.formatClock(wallTimestamp)
        warningTitle = ""
        placeholderText = ""

        if !isStaleTimerActive {
            onWatchdogPulse?()
        }
        armStaleTimer()
        onFrameAccepted?(pixelBuffer, receivedMonotonic, frameTimeText)
        return true
    }

    public func disconnected(message: String) {
        stopStream(reconnecting: true)
        lastError = message
        let delayIndex = min(retryCount, StreamTimingConstants.retryDelays.count - 1)
        let delay = StreamTimingConstants.retryDelays[delayIndex]
        retryCount += 1
        lastScheduledRetryDelay = delay
        showConnectionStatus("\(message)\nReconnecting in \(Int(delay))s…")

        isRetryScheduled = true
        retryTimer?.invalidate()
        let retry = Timer(timeInterval: delay, repeats: false) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.isRetryScheduled = false
                self.startStream()
            }
        }
        RunLoop.main.add(retry, forMode: .common)
        retryTimer = retry
    }

    // MARK: - Private Implementation

    private func handleBridgeLogLine(_ line: String) {
        guard let event = BridgeLogParser.parse(
            line: line,
            hasReceivedFrame: lastFrameMonotonic != nil,
            currentStage: stage
        ) else {
            return
        }

        switch event {
        case .route(let newRoute):
            route = newRoute
            onHudRefreshNeeded?()

        case .sessionExpired:
            isSessionExpired = true
            stopStream(reconnecting: false)
            clearDisplay(
                placeholder: "Session expired.\nRight-click to sign out, then sign in again.",
                warning: ""
            )

        case .disconnected(let reason):
            disconnected(message: reason)

        case .stage(let newStage, let newTimeoutReason):
            stage = newStage
            timeoutReason = newTimeoutReason
            if lastFrameMonotonic == nil {
                showProgress(elapsed: max(0, clock.monotonic() - startedMonotonic))
            }
        }
    }

    private func startMediaPipeline() {
        mediaStarted = true
        let gen = activeGeneration
        let pipeline = MediaPipeline(audioPlayer: audioPlayer, timing: timing)
        let started = pipeline.start(
            streamURL: currentStreamURL,
            onFrame: { [weak self] sendableBuffer, received in
                Task { @MainActor [weak self] in
                    guard let self, self.activeGeneration == gen else { return }
                    _ = self.receiveDecodedFrame(sendableBuffer.buffer, receivedMonotonic: received)
                }
            },
            onDisconnect: { [weak self] in
                Task { @MainActor [weak self] in
                    guard let self, self.activeGeneration == gen else { return }
                    self.rtspDisconnected = true
                }
            }
        )
        if started {
            mediaPipeline = pipeline
        } else {
            rtspDisconnected = true
        }
    }

    private func armStaleTimer() {
        staleTimer?.invalidate()
        isStaleTimerActive = true
        let stale = Timer(
            timeInterval: StreamTimingConstants.staleSeconds,
            repeats: false
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.warnStale()
            }
        }
        stale.tolerance = 0.01
        RunLoop.main.add(stale, forMode: .common)
        staleTimer = stale
    }

    private func pollTemperatureIfNeeded(now: Double) {
        guard preferences.showTemperature,
              temperatureTask == nil,
              now >= nextTemperaturePoll,
              let config,
              currentCameraIndex < cameras.count else {
            return
        }
        nextTemperaturePoll = now + 30.0
        let cameraID = cameras[currentCameraIndex].cameraID
        let gen = activeGeneration
        temperatureTask = Task { [weak self] in
            guard let self else { return }
            let value = try? await self.apiClient.readTemperature(config: config, cameraID: cameraID)
            guard !Task.isCancelled, self.activeGeneration == gen else { return }
            self.temperatureTask = nil
            self.temperatureCelsius = value
            self.onHudRefreshNeeded?()
        }
    }

    private func showProgress(elapsed: Double) {
        let previous = lastError.isEmpty ? "" : "\n\(lastError)"
        showConnectionStatus("\(stage)… \(quality.uppercased()) · \(Int(elapsed))s\(previous)")
    }

    private func showConnectionStatus(_ message: String) {
        let warning = pixelComparator.hasAcceptedFrame ? "Video unavailable" : ""
        clearDisplay(placeholder: message, warning: warning)
    }

    private func clearDisplay(placeholder: String, warning: String) {
        placeholderText = placeholder
        warningTitle = warning
        onFrameCleared?(placeholder, warning)
    }

    private func handleSystemSleep() {
        guard bridgeProcess != nil || mediaStarted else { return }
        stopStream(reconnecting: true)
    }

    private func handleSystemWake() {
        guard config != nil, !cameras.isEmpty, !isSessionExpired else { return }
        disconnected(message: "Viewer paused. Restarting video.")
    }

    private func beginActivityTokenIfNeeded() {
        guard activityToken == nil else { return }
        activityToken = ProcessInfo.processInfo.beginActivity(
            options: [.userInitiated, .latencyCritical],
            reason: "Live baby monitor video supervision"
        )
    }

    private func releaseActivityToken() {
        if let token = activityToken {
            ProcessInfo.processInfo.endActivity(token)
            activityToken = nil
        }
    }

    private static let clockFormatter: DateFormatter = {
        let df = DateFormatter()
        df.dateFormat = "HH:mm:ss"
        df.locale = Locale(identifier: "en_US_POSIX")
        return df
    }()

    public static func formatClock(_ wallTimestamp: TimeInterval) -> String {
        clockFormatter.string(from: Date(timeIntervalSince1970: wallTimestamp))
    }
}
