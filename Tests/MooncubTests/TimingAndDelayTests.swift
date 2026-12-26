import XCTest
@testable import MooncubCore

final class TimingAndDelayTests: XCTestCase {
    func testDelayFloorAndResetWhenTimingOrVideoIsLost() {
        var readout = DelayReadout()
        let (v1, a1) = readout.update(now: 100.0, received: 99.51, newFrame: true)
        XCTAssertEqual(DelayReadout.format(delay: v1), "Delay <0.5s")
        XCTAssertFalse(a1)

        XCTAssertEqual(DelayReadout.format(delay: nil), "Delay —")

        readout = DelayReadout()
        let (v2, a2) = readout.update(now: 100.0, received: 99.5, newFrame: true)
        XCTAssertEqual(DelayReadout.format(delay: v2), "Delay 0.5s")
        XCTAssertFalse(a2)

        readout = DelayReadout()
        let (v3, a3) = readout.update(now: 100.0, received: 98.8, newFrame: true)
        XCTAssertEqual(DelayReadout.format(delay: v3), "Delay 1.2s")
        XCTAssertFalse(a3)
    }

    func testDelayAveragesNewFramesOncePerSecondAndIgnoresRepaints() {
        var readout = DelayReadout()
        _ = readout.update(now: 100.0, received: 99.55, newFrame: true)

        for (now, age) in [(100.25, 0.6), (100.5, 0.8), (100.75, 0.8)] {
            let (val, alert) = readout.update(now: now, received: now - age, newFrame: true)
            XCTAssertEqual(DelayReadout.format(delay: val), "Delay <0.5s")
            XCTAssertFalse(alert)
        }

        // 20 repaints at 100.99 must not alter the averaged samples or trigger refresh early.
        for _ in 0..<20 {
            let (val, alert) = readout.update(now: 100.99, received: 99.95, newFrame: false)
            XCTAssertEqual(DelayReadout.format(delay: val), "Delay <0.5s")
            XCTAssertFalse(alert)
        }

        // At 101.0: average of (0.6, 0.8, 0.8, 1.0) = 0.8s
        let (avg1, alert1) = readout.update(now: 101.0, received: 100.0, newFrame: true)
        XCTAssertEqual(DelayReadout.format(delay: avg1), "Delay 0.8s")
        XCTAssertFalse(alert1)

        let (mid, midAlert) = readout.update(now: 101.5, received: 101.3, newFrame: true)
        XCTAssertEqual(DelayReadout.format(delay: mid), "Delay 0.8s")
        XCTAssertFalse(midAlert)

        let (avg2, alert2) = readout.update(now: 102.0, received: 101.7, newFrame: true)
        XCTAssertEqual(DelayReadout.format(delay: avg2), "Delay <0.5s")
        XCTAssertFalse(alert2)
    }

    func testDelayAlertAndRecoveryBypassAveraging() {
        var readout = DelayReadout()
        let (v1, a1) = readout.update(now: 100.0, received: 99.8, newFrame: true)
        XCTAssertEqual(DelayReadout.format(delay: v1), "Delay <0.5s")
        XCTAssertFalse(a1)

        let (v2, a2) = readout.update(now: 100.2, received: 98.0, newFrame: true)
        XCTAssertEqual(DelayReadout.format(delay: v2), "Delay 2.2s")
        XCTAssertTrue(a2)

        let (v3, a3) = readout.update(now: 100.4, received: 99.8, newFrame: true)
        XCTAssertEqual(DelayReadout.format(delay: v3), "Delay 0.6s")
        XCTAssertFalse(a3)
    }

    func testHeldPictureAgesAndTriggersAlertBetweenRefreshes() {
        var readout = DelayReadout()
        _ = readout.update(now: 100.0, received: 99.5, newFrame: true)
        _ = readout.update(now: 100.25, received: 99.75, newFrame: true)

        let (v1, a1) = readout.update(now: 101.05, received: 99.75, newFrame: false)
        XCTAssertEqual(DelayReadout.format(delay: v1), "Delay 1.3s")
        XCTAssertFalse(a1)

        let (v2, a2) = readout.update(now: 101.75, received: 99.75, newFrame: false)
        XCTAssertEqual(DelayReadout.format(delay: v2), "Delay 2.0s")
        XCTAssertTrue(a2)
    }

    func testInvalidOrRebasedTimingNeverClaimsLowDelay() {
        let timing = VideoTiming(wallNow: 1_700_000_000, monotonicNow: 500.0)
        XCTAssertNil(timing.resolveRTPTimestamp(1, now: 500.5))
        XCTAssertNil(timing.resolveRTPTimestamp(90_000, now: 501.0))

        let futureRTP = UInt32(65 * 90_000) + VideoTiming.viewerRTPBase
        XCTAssertNil(timing.resolveRTPTimestamp(futureRTP, now: 500.5))

        let rebasedPassed60s = UInt32(70 * 90_000) + VideoTiming.viewerRTPBase
        XCTAssertNil(timing.resolveRTPTimestamp(rebasedPassed60s, now: timing.origin + 130.0))
    }

    func testVideoTimingResolvesValidRTPTimestampsAndWraparound() {
        let timing = VideoTiming(wallNow: 1_700_000_000, monotonicNow: 1000.0)
        let rtp0 = UInt32(60.2 * 90_000) + VideoTiming.viewerRTPBase
        let received0 = timing.resolveRTPTimestamp(rtp0, now: 1000.5)
        XCTAssertNotNil(received0)
        XCTAssertEqual(received0!, 1000.2, accuracy: 0.001)

        let rtp1 = rtp0 &+ 90_000
        let received1 = timing.resolveRTPTimestamp(rtp1, now: 1001.5)
        XCTAssertEqual(received1!, 1001.2, accuracy: 0.001)
    }
}
