import Foundation

public enum VideoCodec: String, Sendable, Equatable {
    case h264
    case hevc
}

public enum AudioCodec: String, Sendable, Equatable {
    case pcmu // PT 0
    case pcma // PT 8
}

/// Parsed RFC 3550 RTP packet.
public struct RTPPacket: Sendable, Equatable {
    public let payloadType: UInt8
    public let marker: Bool
    public let sequenceNumber: UInt16
    public let timestamp: UInt32
    public let ssrc: UInt32
    public let payload: Data

    public init(
        payloadType: UInt8,
        marker: Bool,
        sequenceNumber: UInt16,
        timestamp: UInt32,
        ssrc: UInt32 = 0,
        payload: Data
    ) {
        self.payloadType = payloadType
        self.marker = marker
        self.sequenceNumber = sequenceNumber
        self.timestamp = timestamp
        self.ssrc = ssrc
        self.payload = payload
    }

    public static func parse(_ data: Data) -> RTPPacket? {
        guard data.count >= 12 else { return nil }
        return data.withUnsafeBytes { raw -> RTPPacket? in
            guard let ptr = raw.bindMemory(to: UInt8.self).baseAddress else { return nil }
            let version = ptr[0] >> 6
            guard version == 2 else { return nil }

            let hasPadding = (ptr[0] & 0x20) != 0
            let hasExtension = (ptr[0] & 0x10) != 0
            let csrcCount = Int(ptr[0] & 0x0F)

            let marker = (ptr[1] & 0x80) != 0
            let payloadType = ptr[1] & 0x7F
            let sequenceNumber = (UInt16(ptr[2]) << 8) | UInt16(ptr[3])
            let timestamp = (UInt32(ptr[4]) << 24)
                | (UInt32(ptr[5]) << 16)
                | (UInt32(ptr[6]) << 8)
                | UInt32(ptr[7])
            let ssrc = (UInt32(ptr[8]) << 24)
                | (UInt32(ptr[9]) << 16)
                | (UInt32(ptr[10]) << 8)
                | UInt32(ptr[11])

            var offset = 12 + csrcCount * 4
            guard offset <= data.count else { return nil }

            if hasExtension {
                guard offset + 4 <= data.count else { return nil }
                let extWords = (Int(ptr[offset + 2]) << 8) | Int(ptr[offset + 3])
                offset += 4 + extWords * 4
                guard offset <= data.count else { return nil }
            }

            var end = data.count
            if hasPadding {
                guard end > offset else { return nil }
                let padCount = Int(ptr[end - 1])
                guard padCount > 0, end - padCount >= offset else { return nil }
                end -= padCount
            }

            let payload = Data(bytes: ptr.advanced(by: offset), count: end - offset)
            return RTPPacket(
                payloadType: payloadType,
                marker: marker,
                sequenceNumber: sequenceNumber,
                timestamp: timestamp,
                ssrc: ssrc,
                payload: payload
            )
        }
    }

    public func serialize() -> Data {
        var bytes = Data(capacity: 12 + payload.count)
        bytes.append(0x80) // V=2, P=0, X=0, CC=0
        bytes.append((marker ? 0x80 : 0x00) | (payloadType & 0x7F))
        bytes.append(UInt8((sequenceNumber >> 8) & 0xFF))
        bytes.append(UInt8(sequenceNumber & 0xFF))
        bytes.append(UInt8((timestamp >> 24) & 0xFF))
        bytes.append(UInt8((timestamp >> 16) & 0xFF))
        bytes.append(UInt8((timestamp >> 8) & 0xFF))
        bytes.append(UInt8(timestamp & 0xFF))
        bytes.append(UInt8((ssrc >> 24) & 0xFF))
        bytes.append(UInt8((ssrc >> 16) & 0xFF))
        bytes.append(UInt8((ssrc >> 8) & 0xFF))
        bytes.append(UInt8(ssrc & 0xFF))
        bytes.append(payload)
        return bytes
    }
}

/// Complete decoded-ready video access unit assembled from one or more RTP packets.
public struct VideoAccessUnit: Sendable, Equatable {
    public let codec: VideoCodec
    public let timestamp: UInt32
    public let nalUnits: [Data]
    public let isKeyframe: Bool

    public init(codec: VideoCodec, timestamp: UInt32, nalUnits: [Data], isKeyframe: Bool) {
        self.codec = codec
        self.timestamp = timestamp
        self.nalUnits = nalUnits
        self.isKeyframe = isKeyframe
    }
}

/// RFC 6184 (H.264) and RFC 7798 (HEVC) RTP depacketizer.
public final class RTPVideoDepacketizer {
    public let codec: VideoCodec

    private var currentTimestamp: UInt32?
    private var currentNALs: [Data] = []
    private var fragmentBuffer: Data?
    private var lastFragmentSeq: UInt16?

    public init(codec: VideoCodec) {
        self.codec = codec
    }

    public func reset() {
        currentTimestamp = nil
        currentNALs.removeAll(keepingCapacity: true)
        fragmentBuffer = nil
        lastFragmentSeq = nil
    }

    /// Feeds one RTP packet and returns zero, one, or two completed access units
    /// (two when a timestamp change flushes the previous access unit and the new packet has marker=true).
    public func push(_ packet: RTPPacket) -> [VideoAccessUnit] {
        guard !packet.payload.isEmpty else { return [] }
        var emitted: [VideoAccessUnit] = []

        if let activeTS = currentTimestamp, activeTS != packet.timestamp {
            fragmentBuffer = nil
            lastFragmentSeq = nil
            if let unit = flushCurrentAccessUnit() {
                emitted.append(unit)
            }
        }
        currentTimestamp = packet.timestamp

        switch codec {
        case .h264:
            processH264(packet)
        case .hevc:
            processHEVC(packet)
        }

        if packet.marker, let unit = flushCurrentAccessUnit() {
            emitted.append(unit)
        }
        return emitted
    }

    public func flush() -> VideoAccessUnit? {
        fragmentBuffer = nil
        lastFragmentSeq = nil
        return flushCurrentAccessUnit()
    }

    private func flushCurrentAccessUnit() -> VideoAccessUnit? {
        guard let ts = currentTimestamp, !currentNALs.isEmpty else {
            currentTimestamp = nil
            currentNALs.removeAll(keepingCapacity: true)
            return nil
        }
        let nals = currentNALs
        currentNALs.removeAll(keepingCapacity: true)
        currentTimestamp = nil
        let isKeyframe = nals.contains { Self.isKeyframeNAL($0, codec: codec) }
        return VideoAccessUnit(codec: codec, timestamp: ts, nalUnits: nals, isKeyframe: isKeyframe)
    }

    private func processH264(_ packet: RTPPacket) {
        let payload = packet.payload
        guard let first = payload.first else { return }
        let nalType = first & 0x1F

        switch nalType {
        case 1...23:
            fragmentBuffer = nil
            lastFragmentSeq = nil
            currentNALs.append(payload)

        case 24: // STAP-A
            fragmentBuffer = nil
            lastFragmentSeq = nil
            var offset = 1
            while offset + 2 <= payload.count {
                let hi = Int(payload[payload.index(payload.startIndex, offsetBy: offset)])
                let lo = Int(payload[payload.index(payload.startIndex, offsetBy: offset + 1)])
                let size = (hi << 8) | lo
                offset += 2
                guard size > 0, offset + size <= payload.count else { break }
                let start = payload.index(payload.startIndex, offsetBy: offset)
                let end = payload.index(start, offsetBy: size)
                currentNALs.append(Data(payload[start..<end]))
                offset += size
            }

        case 28: // FU-A
            guard payload.count >= 2 else { return }
            let fuIndicator = first
            let fuHeader = payload[payload.index(payload.startIndex, offsetBy: 1)]
            let isStart = (fuHeader & 0x80) != 0
            let isEnd = (fuHeader & 0x40) != 0
            let realType = fuHeader & 0x1F
            let bodyStart = payload.index(payload.startIndex, offsetBy: 2)

            if isStart {
                var buf = Data(capacity: payload.count)
                buf.append((fuIndicator & 0xE0) | realType)
                buf.append(payload[bodyStart...])
                fragmentBuffer = buf
                lastFragmentSeq = packet.sequenceNumber
            } else if var buf = fragmentBuffer, let prevSeq = lastFragmentSeq {
                if packet.sequenceNumber == prevSeq &+ 1 {
                    buf.append(payload[bodyStart...])
                    fragmentBuffer = buf
                    lastFragmentSeq = packet.sequenceNumber
                } else {
                    // Sequence gap inside fragmented NAL unit: drop corrupted fragment.
                    fragmentBuffer = nil
                    lastFragmentSeq = nil
                    return
                }
            } else {
                return
            }

            if isEnd, let completed = fragmentBuffer {
                currentNALs.append(completed)
                fragmentBuffer = nil
                lastFragmentSeq = nil
            }

        default:
            break
        }
    }

    private func processHEVC(_ packet: RTPPacket) {
        let payload = packet.payload
        guard payload.count >= 2 else { return }
        let hdr0 = payload[payload.startIndex]
        let hdr1 = payload[payload.index(payload.startIndex, offsetBy: 1)]
        let nalType = (hdr0 >> 1) & 0x3F

        switch nalType {
        case 0...47:
            fragmentBuffer = nil
            lastFragmentSeq = nil
            currentNALs.append(payload)

        case 48: // Aggregation Packet (AP)
            fragmentBuffer = nil
            lastFragmentSeq = nil
            var offset = 2
            while offset + 2 <= payload.count {
                let hi = Int(payload[payload.index(payload.startIndex, offsetBy: offset)])
                let lo = Int(payload[payload.index(payload.startIndex, offsetBy: offset + 1)])
                let size = (hi << 8) | lo
                offset += 2
                guard size > 0, offset + size <= payload.count else { break }
                let start = payload.index(payload.startIndex, offsetBy: offset)
                let end = payload.index(start, offsetBy: size)
                currentNALs.append(Data(payload[start..<end]))
                offset += size
            }

        case 49: // Fragmentation Unit (FU)
            guard payload.count >= 3 else { return }
            let fuHeader = payload[payload.index(payload.startIndex, offsetBy: 2)]
            let isStart = (fuHeader & 0x80) != 0
            let isEnd = (fuHeader & 0x40) != 0
            let fuType = fuHeader & 0x3F
            let bodyStart = payload.index(payload.startIndex, offsetBy: 3)

            if isStart {
                var buf = Data(capacity: payload.count)
                let reconstructed0 = (hdr0 & 0x81) | (fuType << 1)
                buf.append(reconstructed0)
                buf.append(hdr1)
                buf.append(payload[bodyStart...])
                fragmentBuffer = buf
                lastFragmentSeq = packet.sequenceNumber
            } else if var buf = fragmentBuffer, let prevSeq = lastFragmentSeq {
                if packet.sequenceNumber == prevSeq &+ 1 {
                    buf.append(payload[bodyStart...])
                    fragmentBuffer = buf
                    lastFragmentSeq = packet.sequenceNumber
                } else {
                    fragmentBuffer = nil
                    lastFragmentSeq = nil
                    return
                }
            } else {
                return
            }

            if isEnd, let completed = fragmentBuffer {
                currentNALs.append(completed)
                fragmentBuffer = nil
                lastFragmentSeq = nil
            }

        default:
            break
        }
    }

    public static func isKeyframeNAL(_ nal: Data, codec: VideoCodec) -> Bool {
        guard let first = nal.first else { return false }
        switch codec {
        case .h264:
            return (first & 0x1F) == 5
        case .hevc:
            let nalType = (first >> 1) & 0x3F
            return (16...21).contains(nalType)
        }
    }
}
