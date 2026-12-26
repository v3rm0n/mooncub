import Foundation

public enum StreamTimingConstants {
    public static let staleSeconds: TimeInterval = 2.0
    public static let reconnectSeconds: TimeInterval = 8.0
    public static let startTimeout: TimeInterval = 35.0
    public static let delayFloorSeconds: TimeInterval = 0.5
    public static let delayRefreshSeconds: TimeInterval = 1.0
    public static let retryDelays: [TimeInterval] = [1, 2, 4, 8, 16, 30]
    public static let rtspKeepaliveSeconds: TimeInterval = 25.0
}

/// Converts the bridge's 90 kHz RTP timestamps (offset from `MOONCUB_EPOCH_MS` + `viewerRTPBase`)
/// into local monotonic arrival times, rejecting zero-rebased or bogus clocks.
public final class VideoTiming: @unchecked Sendable {
    public static let leadSeconds: Double = 60.0
    public static let clockRate: Double = 90_000.0
    public static let viewerRTPBase: UInt32 = 1

    public let epochMS: Int64
    public let origin: Double

    private let lock = NSLock()
    private var aligned = false
    private var lastRTP: UInt32?
    private var unwrappedPTS: Int64 = 0

    public init(
        wallNow: TimeInterval = Date().timeIntervalSince1970,
        monotonicNow: Double = ProcessInfo.processInfo.systemUptime
    ) {
        self.epochMS = Int64(wallNow * 1000.0) - Int64(Self.leadSeconds * 1000.0)
        self.origin = monotonicNow - Self.leadSeconds
    }

    /// Converts an incoming 32-bit RTP timestamp into a local monotonic arrival time,
    /// returning `nil` if the timestamp appears unaligned, rebased to zero, or in the future.
    public func resolveRTPTimestamp(
        _ rtpTimestamp: UInt32,
        now: Double = ProcessInfo.processInfo.systemUptime
    ) -> Double? {
        lock.lock()
        defer { lock.unlock() }

        let ptsTicks: Int64
        if let previous = lastRTP {
            let delta = Int64(Int32(bitPattern: rtpTimestamp &- previous))
            unwrappedPTS += delta
            lastRTP = rtpTimestamp
            ptsTicks = unwrappedPTS
        } else {
            let initial = Int64(rtpTimestamp) - Int64(Self.viewerRTPBase)
            guard initial >= Int64(Self.leadSeconds * Self.clockRate) else {
                return nil
            }
            let received = origin + Double(initial) / Self.clockRate
            guard received <= now + 0.01 else {
                return nil
            }
            guard now - received <= StreamTimingConstants.startTimeout else {
                return nil
            }
            aligned = true
            lastRTP = rtpTimestamp
            unwrappedPTS = initial
            return received
        }

        return validatePTSLocked(ptsTicks, now: now)
    }

    /// Direct PTS validation helper (90 kHz ticks relative to `epochMS`).
    public func resolvePTS(
        _ ptsTicks: Int64,
        now: Double = ProcessInfo.processInfo.systemUptime
    ) -> Double? {
        lock.lock()
        defer { lock.unlock() }
        return validatePTSLocked(ptsTicks, now: now)
    }

    private func validatePTSLocked(_ ptsTicks: Int64, now: Double) -> Double? {
        let minTicks = Int64(Self.leadSeconds * Self.clockRate)
        guard ptsTicks >= minTicks else { return nil }
        let received = origin + Double(ptsTicks) / Self.clockRate
        guard received <= now + 0.01 else { return nil }
        if !aligned && (now - received) > StreamTimingConstants.startTimeout {
            return nil
        }
        aligned = true
        return received
    }
}

/// Smooths only the HUD readout once per second using new frames only.
/// Redraws age a held picture without adding samples; alert transitions (`>= 2.0s`) appear immediately.
public struct DelayReadout: Sendable, Equatable {
    public private(set) var value: Double?
    private var nextRefresh: Double = 0.0
    private var lastSample: Double = 0.0
    private var total: Double = 0.0
    private var count: Int = 0

    public init() {}

    @discardableResult
    public mutating func update(
        now: Double,
        received: Double,
        newFrame: Bool
    ) -> (value: Double, alert: Bool) {
        let age = max(0.0, now - received)
        if newFrame {
            lastSample = now
            total += age
            count += 1
        }

        let alert = age >= StreamTimingConstants.staleSeconds
        let previousAlert = (value ?? -1.0) >= StreamTimingConstants.staleSeconds
        let alertChanged = (value == nil) || (alert != previousAlert)

        if alertChanged || now >= nextRefresh {
            let held = (now - lastSample) >= (StreamTimingConstants.delayRefreshSeconds / 2.0)
            if alertChanged || alert || held || count == 0 {
                value = age
            } else {
                value = total / Double(count)
            }
            nextRefresh = now + StreamTimingConstants.delayRefreshSeconds
            total = 0.0
            count = 0
        }

        return (value ?? age, alert)
    }

    public static func format(delay: Double?) -> String {
        guard let delay else { return "Delay —" }
        if delay < StreamTimingConstants.delayFloorSeconds {
            return String(format: "Delay <%.1fs", StreamTimingConstants.delayFloorSeconds)
        }
        return String(format: "Delay %.1fs", delay)
    }
}
