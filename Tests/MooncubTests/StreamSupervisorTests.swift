import CoreVideo
import Foundation
import XCTest
@testable import MooncubCore

private final class FakeBridgeProcess: BridgeProcessHandle, @unchecked Sendable {
    private let lock = NSLock()
    private var _isRunning = true
    let environment: [String: String]
    let onLine: @Sendable (String) -> Void

    var isRunning: Bool {
        lock.lock()
        defer { lock.unlock() }
        return _isRunning
    }

    init(environment: [String: String], onLine: @escaping @Sendable (String) -> Void) {
        self.environment = environment
        self.onLine = onLine
    }

    func killProcess() {
        lock.lock()
        _isRunning = false
        lock.unlock()
    }

    func terminate() {
        killProcess()
    }
}

private final class MutableTestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var _monotonic: Double
    private var _wall: TimeInterval

    init(monotonic: Double = 1000.0, wall: TimeInterval = 1_700_000_000.0) {
        self._monotonic = monotonic
        self._wall = wall
    }

    var monotonic: Double {
        get { lock.lock(); defer { lock.unlock() }; return _monotonic }
        set { lock.lock(); _monotonic = newValue; lock.unlock() }
    }

    var wall: TimeInterval {
        get { lock.lock(); defer { lock.unlock() }; return _wall }
        set { lock.lock(); _wall = newValue; lock.unlock() }
    }

    var clock: StreamSupervisor.Clock {
        StreamSupervisor.Clock(
            monotonic: { self.monotonic },
            wall: { self.wall }
        )
    }
}

@MainActor
final class StreamSupervisorTests: XCTestCase {
    private var suiteName = ""
    private var testClock = MutableTestClock()
    private var activeBridge: FakeBridgeProcess?
    private var supervisor: StreamSupervisor!
    private var preferences: PreferencesStore!
    private var watchdogPulses = 0
    private var watchdogDisarms = 0
    private var watchdogCloses = 0
    private var _bridgeBox: UncheckedBox<FakeBridgeProcess>!

    override func setUp() async throws {
        suiteName = "mooncub.test.supervisor.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.set(true, forKey: "didMigrateLegacyQtSettings")
        preferences = PreferencesStore(
            defaults: defaults,
            legacyMainSuite: nil,
            legacyTempSuite: nil
        )
        preferences.cameraAudio = false
        preferences.showTemperature = false
        testClock = MutableTestClock(monotonic: 1000.0, wall: 1_700_000_000.0)
        watchdogPulses = 0
        watchdogDisarms = 0
        watchdogCloses = 0

        let bridgeBox = UncheckedBox<FakeBridgeProcess>()
        supervisor = StreamSupervisor(
            preferences: preferences,
            clock: testClock.clock,
            bridgeLauncher: { _, _, env, onLine in
                let proc = FakeBridgeProcess(environment: env, onLine: onLine)
                bridgeBox.value = proc
                return proc
            },
            portProbe: { _ in false },
            startRTSPClient: false
        )
        supervisor.onWatchdogPulse = { [weak self] in self?.watchdogPulses += 1 }
        supervisor.onWatchdogDisarm = { [weak self] in self?.watchdogDisarms += 1 }
        supervisor.onWatchdogClose = { [weak self] in self?.watchdogCloses += 1 }

        let config = BridgeConfig(
            sid: "sid1",
            deviceID: "dev1",
            apiHost: "a1.tuyaeu.com",
            cameras: [
                BridgeCamera(cameraID: "one", cameraName: "Cam One"),
                BridgeCamera(cameraID: "two", cameraName: "Cam Two"),
            ]
        )
        supervisor.configure(config: config, cameraIndex: 0)
        activeBridge = bridgeBox.value
        _bridgeBox = bridgeBox
    }

    override func tearDown() async throws {
        supervisor.stopStream(reconnecting: false)
        UserDefaults.standard.removePersistentDomain(forName: suiteName)
    }

    private func currentBridge() -> FakeBridgeProcess? {
        _bridgeBox.value
    }

    func testDuplicatesCannotChangeTimestampOrReviveStalePicture() throws {
        XCTAssertEqual(supervisor.currentBridgeEnvironment["MOONCUB_RELAY"], "0")
        XCTAssertEqual(supervisor.currentBridgeEnvironment["MOONCUB_EPOCH_MS"], String(supervisor.timing.epochMS))

        let frameA = try makeFrame(width: 32, height: 18, value: 0)
        XCTAssertTrue(supervisor.receiveDecodedFrame(frameA, receivedMonotonic: 1000.0))
        let firstTime = supervisor.frameTimeText
        let firstMonotonic = supervisor.lastFrameMonotonic
        XCTAssertTrue(supervisor.isStaleTimerActive)
        XCTAssertEqual(watchdogPulses, 1)

        testClock.monotonic = 1001.99
        testClock.wall = 1_700_000_001.99
        let frameADup = try makeFrame(width: 32, height: 18, value: 0)
        XCTAssertFalse(supervisor.receiveDecodedFrame(frameADup, receivedMonotonic: 1001.99))
        supervisor.tick()
        XCTAssertEqual(supervisor.lastFrameMonotonic, firstMonotonic)
        XCTAssertEqual(supervisor.frameTimeText, firstTime)
        XCTAssertTrue(supervisor.warningTitle.isEmpty)

        testClock.monotonic = 1002.0
        testClock.wall = 1_700_000_002.0
        supervisor.tick()
        XCTAssertEqual(supervisor.warningTitle, "Video may be frozen")
        XCTAssertTrue(supervisor.placeholderText.contains(firstTime))
        XCTAssertFalse(supervisor.isRetryScheduled)
        XCTAssertGreaterThan(watchdogDisarms, 0)

        XCTAssertFalse(supervisor.receiveDecodedFrame(frameA, receivedMonotonic: 1002.1))
        XCTAssertEqual(supervisor.warningTitle, "Video may be frozen")
        XCTAssertEqual(supervisor.lastFrameMonotonic, firstMonotonic)

        let frameB = try makeFrame(width: 32, height: 18, value: 0, lastPixelDelta: 1)
        testClock.monotonic = 1003.0
        testClock.wall = 1_700_000_003.0
        XCTAssertTrue(supervisor.receiveDecodedFrame(frameB, receivedMonotonic: 1003.0))
        XCTAssertTrue(supervisor.warningTitle.isEmpty)
        XCTAssertTrue(supervisor.isStaleTimerActive)
        XCTAssertNotEqual(supervisor.frameTimeText, firstTime)
    }

    func testSameCameraRetriesStayCoveredUntilImageChanges() throws {
        XCTAssertEqual(supervisor.currentBridgeEnvironment["MOONCUB_RELAY"], "0")
        let frameA = try makeFrame(width: 32, height: 18, value: 42)
        XCTAssertTrue(supervisor.receiveDecodedFrame(frameA, receivedMonotonic: 1000.0))

        testClock.monotonic = 1008.0
        testClock.wall = 1_700_000_008.0
        XCTAssertFalse(supervisor.receiveDecodedFrame(frameA, receivedMonotonic: 1008.0))
        supervisor.tick()
        XCTAssertTrue(supervisor.isRetryScheduled)
        XCTAssertFalse(supervisor.isStaleTimerActive)
        XCTAssertEqual(supervisor.warningTitle, "Video unavailable")

        supervisor.forceRetryNow()
        XCTAssertEqual(supervisor.currentBridgeEnvironment["MOONCUB_RELAY"], "1")
        XCTAssertFalse(supervisor.receiveDecodedFrame(frameA, receivedMonotonic: 1009.0))
        XCTAssertEqual(supervisor.warningTitle, "Video unavailable")
        XCTAssertEqual(supervisor.retryCount, 1)

        supervisor.connectCamera()
        XCTAssertFalse(supervisor.receiveDecodedFrame(frameA, receivedMonotonic: 1010.0))
        XCTAssertEqual(supervisor.warningTitle, "Video unavailable")

        supervisor.selectCamera(at: 1)
        XCTAssertTrue(supervisor.receiveDecodedFrame(frameA, receivedMonotonic: 1011.0))
        XCTAssertTrue(supervisor.warningTitle.isEmpty)

        supervisor.stopStream(reconnecting: false)
        XCTAssertFalse(supervisor.pixelComparator.hasAcceptedFrame)
        XCTAssertTrue(supervisor.frameTimeText.isEmpty)
        XCTAssertFalse(supervisor.isStaleTimerActive)
        XCTAssertGreaterThan(watchdogCloses, 0)
    }

    func testResumeDiscardsQueuedVideoBeforeReconnecting() throws {
        let frameA = try makeFrame(width: 32, height: 18, value: 123)
        XCTAssertTrue(supervisor.receiveDecodedFrame(frameA, receivedMonotonic: 1000.0))
        supervisor.markMediaStartedForTesting()

        testClock.wall += 3.0
        let queuedFrame = try makeFrame(width: 32, height: 18, value: 200)
        XCTAssertFalse(supervisor.receiveDecodedFrame(queuedFrame, receivedMonotonic: 1003.0))

        supervisor.tick()
        XCTAssertTrue(supervisor.placeholderText.contains("paused"))
        XCTAssertTrue(supervisor.isRetryScheduled)
    }

    func testStalledVideoRecoversAndResetsBackoff() throws {
        XCTAssertEqual(supervisor.currentBridgeEnvironment["MOONCUB_RELAY"], "0")
        let frameA = try makeFrame(width: 32, height: 18, value: 10)
        XCTAssertTrue(supervisor.receiveDecodedFrame(frameA, receivedMonotonic: 1000.0))

        testClock.monotonic = 1009.0
        testClock.wall = 1_700_000_009.0
        supervisor.tick()
        XCTAssertFalse(supervisor.isBridgeActive)
        XCTAssertTrue(supervisor.isRetryScheduled)

        supervisor.forceRetryNow()
        XCTAssertEqual(supervisor.currentBridgeEnvironment["MOONCUB_RELAY"], "1")

        let frameB = try makeFrame(width: 32, height: 18, value: 99)
        XCTAssertTrue(supervisor.receiveDecodedFrame(frameB, receivedMonotonic: 1010.0))
        XCTAssertEqual(supervisor.retryCount, 0)

        supervisor.markMediaStartedForTesting()
        supervisor.simulateMediaStopped()
        supervisor.tick()
        XCTAssertTrue(supervisor.isRetryScheduled)
        XCTAssertEqual(supervisor.lastScheduledRetryDelay, 1.0)
    }

    func testFailedAttemptsBackOffAndAlternateHDAndSDWithRelay() {
        let expectedDelays: [TimeInterval] = [1, 2, 4, 8, 16, 30, 30]
        for (attempt, delay) in expectedDelays.enumerated() {
            let expectedRelay = (attempt % 2) == 1 ? "1" : "0"
            let expectedSuffix = (attempt % 4) >= 2 ? "/sd" : "/hd"
            XCTAssertEqual(supervisor.currentBridgeEnvironment["MOONCUB_RELAY"], expectedRelay, "attempt \(attempt)")
            XCTAssertTrue(supervisor.currentStreamURL.hasSuffix(expectedSuffix), "attempt \(attempt)")

            currentBridge()?.killProcess()
            supervisor.tick()
            XCTAssertEqual(supervisor.lastScheduledRetryDelay, delay, "attempt \(attempt)")
            supervisor.forceRetryNow()
        }
    }

    func testSelectedRouteSurvivesStartupAndResetsOnDisconnect() {
        supervisor.simulateBridgeLine("TURN allocation ready")
        XCTAssertEqual(supervisor.route, "")

        supervisor.simulateBridgeLine("Mooncub route: Local")
        XCTAssertEqual(supervisor.route, "Local")

        supervisor.setLastFrameForTesting(testClock.monotonic)
        supervisor.simulateBridgeLine("Mooncub route: Relay")
        supervisor.simulateBridgeLine("Mooncub route: unknown")
        XCTAssertEqual(supervisor.route, "Relay")

        supervisor.stopStream(reconnecting: false)
        XCTAssertEqual(supervisor.route, "")
    }

    func testNoRelaySkipsWaitAndTriesSD() {
        supervisor.stopStream(reconnecting: false)
        supervisor.setRetryCountForTesting(1)
        supervisor.startStream()

        supervisor.simulateBridgeLine("Requesting TURN relay")
        supervisor.simulateBridgeLine("No TURN allocation")
        XCTAssertFalse(supervisor.isBridgeActive)
        XCTAssertTrue(supervisor.isRetryScheduled)

        supervisor.forceRetryNow()
        XCTAssertEqual(supervisor.currentBridgeEnvironment["MOONCUB_RELAY"], "0")
        XCTAssertTrue(supervisor.currentStreamURL.hasSuffix("/sd"))
        XCTAssertTrue(supervisor.placeholderText.contains("Cloud relay unavailable"))
    }

    func testCameraAnswerTimeoutDoesNotExposePrivateLogs() {
        supervisor.simulateBridgeLine("Answer from monitor: secret-sdp-candidate-ip-192.0.2.1")
        XCTAssertTrue(supervisor.placeholderText.contains("Connecting video"))
        XCTAssertFalse(supervisor.placeholderText.contains("secret-sdp"))

        testClock.monotonic += StreamTimingConstants.startTimeout
        supervisor.tick()
        XCTAssertTrue(supervisor.placeholderText.contains("Camera answered"))
        XCTAssertTrue(supervisor.isRetryScheduled)
    }

    func testExpiredSessionStopsRetries() {
        supervisor.simulateBridgeLine("error: USER_SESSION_INVALID")
        XCTAssertTrue(supervisor.isSessionExpired)
        XCTAssertTrue(supervisor.placeholderText.contains("sign in again"))
        XCTAssertFalse(supervisor.isBridgeActive)
        XCTAssertFalse(supervisor.isRetryScheduled)
    }

    func testUserActionsCancelRetries() {
        testClock.monotonic += 56
        supervisor.tick()
        XCTAssertTrue(supervisor.isRetryScheduled)
        supervisor.connectCamera()
        XCTAssertFalse(supervisor.isRetryScheduled)

        testClock.monotonic += 56
        supervisor.tick()
        XCTAssertTrue(supervisor.isRetryScheduled)
        supervisor.selectCamera(at: 1)
        XCTAssertFalse(supervisor.isRetryScheduled)

        testClock.monotonic += 56
        supervisor.tick()
        XCTAssertTrue(supervisor.isRetryScheduled)
        supervisor.stopStream(reconnecting: false)
        XCTAssertFalse(supervisor.isRetryScheduled)
        XCTAssertFalse(supervisor.isBridgeActive)
    }

    func testWatchdogHeartbeatProtocol() {
        let rect = CGRect(x: 120.5, y: 240.0, width: 540.0, height: 304.0)
        let encoded = WatchdogHeartbeatProtocol.encode(screenRect: rect)
        XCTAssertTrue(encoded.hasSuffix("\n"))
        XCTAssertEqual(WatchdogHeartbeatProtocol.decode(encoded), rect)
        XCTAssertNil(WatchdogHeartbeatProtocol.decode(WatchdogHeartbeatProtocol.disarmLine))
        XCTAssertNil(WatchdogHeartbeatProtocol.decode("10 20 0 100"))
    }

    func testStaleTimerFiresIndependentlyWithoutPeriodicTick() async throws {
        let frame = try makeFrame(width: 16, height: 16, value: 77)
        XCTAssertTrue(supervisor.receiveDecodedFrame(frame, receivedMonotonic: 1000.0))
        XCTAssertTrue(supervisor.warningTitle.isEmpty)

        try await Task.sleep(for: .milliseconds(2250))
        XCTAssertEqual(supervisor.warningTitle, "Video may be frozen")
        XCTAssertFalse(supervisor.isRetryScheduled)
    }

    private func makeFrame(width: Int, height: Int, value: UInt8, lastPixelDelta: UInt8 = 0) throws -> CVPixelBuffer {
        var pb: CVPixelBuffer?
        let status = CVPixelBufferCreate(kCFAllocatorDefault, width, height, kCVPixelFormatType_32BGRA, nil, &pb)
        XCTAssertEqual(status, kCVReturnSuccess)
        let buffer = try XCTUnwrap(pb)
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        let stride = CVPixelBufferGetBytesPerRow(buffer)
        let base = try XCTUnwrap(CVPixelBufferGetBaseAddress(buffer)?.assumingMemoryBound(to: UInt8.self))
        for y in 0..<height {
            let row = base.advanced(by: y * stride)
            for x in 0..<(width * 4) {
                row[x] = value
            }
        }
        if lastPixelDelta != 0 {
            let lastByte = (height - 1) * stride + (width * 4) - 1
            base[lastByte] = value &+ lastPixelDelta
        }
        return buffer
    }
}

private final class UncheckedBox<T>: @unchecked Sendable {
    var value: T?
}
