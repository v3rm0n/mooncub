import CoreMedia
import CoreVideo
import Foundation
import VideoToolbox

/// Compares every active pixel row (`width * 4` bytes, ignoring row-stride padding)
/// of decoded `kCVPixelFormatType_32BGRA` frames.
/// Safety-critical: an identical frame must NEVER refresh the clock, freeze timer, or clear a warning.
public final class PixelBufferComparator: @unchecked Sendable {
    private let lock = NSLock()
    private var lastWidth: Int = 0
    private var lastHeight: Int = 0
    private var lastPixels: [UInt8] = []

    public init() {}

    public var hasAcceptedFrame: Bool {
        lock.lock()
        defer { lock.unlock() }
        return !lastPixels.isEmpty
    }

    public func reset() {
        lock.lock()
        defer { lock.unlock() }
        lastWidth = 0
        lastHeight = 0
        lastPixels.removeAll(keepingCapacity: false)
    }

    /// Returns `true` if `pixelBuffer` differs from the previously accepted frame (and stores it as the new baseline).
    /// Returns `false` if every active pixel is byte-identical to the previous accepted frame.
    public func acceptIfChanged(_ pixelBuffer: CVPixelBuffer) -> Bool {
        CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }

        guard let baseAddress = CVPixelBufferGetBaseAddress(pixelBuffer) else {
            return false
        }
        let width = CVPixelBufferGetWidth(pixelBuffer)
        let height = CVPixelBufferGetHeight(pixelBuffer)
        let bytesPerRow = CVPixelBufferGetBytesPerRow(pixelBuffer)
        let activeRowBytes = width * 4
        guard width > 0, height > 0, bytesPerRow >= activeRowBytes else {
            return false
        }
        let totalActiveBytes = height * activeRowBytes

        lock.lock()
        defer { lock.unlock() }

        if width == lastWidth && height == lastHeight && lastPixels.count == totalActiveBytes {
            let identical = lastPixels.withUnsafeBytes { prevRaw -> Bool in
                guard let prevBase = prevRaw.baseAddress else { return false }
                for row in 0..<height {
                    let curRow = baseAddress.advanced(by: row * bytesPerRow)
                    let prevRow = prevBase.advanced(by: row * activeRowBytes)
                    if memcmp(curRow, prevRow, activeRowBytes) != 0 {
                        return false
                    }
                }
                return true
            }
            if identical {
                return false
            }
        }

        if lastPixels.count != totalActiveBytes {
            lastPixels = [UInt8](repeating: 0, count: totalActiveBytes)
        }
        lastPixels.withUnsafeMutableBytes { dstRaw in
            guard let dstBase = dstRaw.baseAddress else { return }
            for row in 0..<height {
                let srcRow = baseAddress.advanced(by: row * bytesPerRow)
                let dstRow = dstBase.advanced(by: row * activeRowBytes)
                memcpy(dstRow, srcRow, activeRowBytes)
            }
        }
        lastWidth = width
        lastHeight = height
        return true
    }
}

/// Hardware-accelerated H.264 / HEVC decoder powered by VideoToolbox outputting IOSurface-backed BGRA frames.
public final class VideoDecoder: @unchecked Sendable {
    public struct DecodedFrame: @unchecked Sendable {
        public let pixelBuffer: CVPixelBuffer
        public let rtpTimestamp: UInt32
        public let width: Int
        public let height: Int
    }

    public let codec: VideoCodec
    private var formatDescription: CMVideoFormatDescription?
    private var session: VTDecompressionSession?

    private var h264SPS: Data?
    private var h264PPS: Data?
    private var hevcVPS: Data?
    private var hevcSPS: Data?
    private var hevcPPS: Data?
    private var awaitingKeyframe = true

    public init(codec: VideoCodec, initialParameterSets: [Data] = []) {
        self.codec = codec
        for ps in initialParameterSets {
            updateParameterSet(ps)
        }
        tryRebuildFormatAndSession()
    }

    deinit {
        invalidate()
    }

    public func invalidate() {
        if let session {
            VTDecompressionSessionInvalidate(session)
            self.session = nil
        }
        formatDescription = nil
        awaitingKeyframe = true
    }

    /// Decodes a single access unit synchronously and invokes `onFrame` for each decoded `CVPixelBuffer`.
    public func decode(_ accessUnit: VideoAccessUnit, onFrame: @escaping @Sendable (DecodedFrame) -> Void) {
        var parameterSetsChanged = false
        var sliceNALs: [Data] = []
        sliceNALs.reserveCapacity(accessUnit.nalUnits.count)

        for nal in accessUnit.nalUnits {
            if updateParameterSet(nal) {
                parameterSetsChanged = true
            }
            if !isParameterSet(nal) {
                sliceNALs.append(nal)
            }
        }

        if parameterSetsChanged || session == nil {
            tryRebuildFormatAndSession()
        }

        guard let session, let formatDescription, !sliceNALs.isEmpty else {
            return
        }

        if awaitingKeyframe {
            guard accessUnit.isKeyframe else { return }
            awaitingKeyframe = false
        }

        // Convert NAL units to 4-byte length-prefixed AVCC/HVCC buffer.
        let totalBytes = sliceNALs.reduce(0) { $0 + 4 + $1.count }
        var avccData = Data(capacity: totalBytes)
        for nal in sliceNALs {
            var lengthBE = UInt32(nal.count).bigEndian
            withUnsafeBytes(of: &lengthBE) { avccData.append(contentsOf: $0) }
            avccData.append(nal)
        }

        var blockBuffer: CMBlockBuffer?
        let createStatus = CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault,
            memoryBlock: nil,
            blockLength: avccData.count,
            blockAllocator: kCFAllocatorDefault,
            customBlockSource: nil,
            offsetToData: 0,
            dataLength: avccData.count,
            flags: 0,
            blockBufferOut: &blockBuffer
        )
        guard createStatus == kCMBlockBufferNoErr, let blockBuffer else { return }

        let copyStatus = avccData.withUnsafeBytes { raw -> OSStatus in
            guard let ptr = raw.baseAddress else { return -1 }
            return CMBlockBufferReplaceDataBytes(
                with: ptr,
                blockBuffer: blockBuffer,
                offsetIntoDestination: 0,
                dataLength: avccData.count
            )
        }
        guard copyStatus == kCMBlockBufferNoErr else { return }

        var sampleSize = avccData.count
        var timingInfo = CMSampleTimingInfo(
            duration: .invalid,
            presentationTimeStamp: CMTime(value: CMTimeValue(accessUnit.timestamp), timescale: 90_000),
            decodeTimeStamp: .invalid
        )
        var sampleBuffer: CMSampleBuffer?
        let sampleStatus = CMSampleBufferCreateReady(
            allocator: kCFAllocatorDefault,
            dataBuffer: blockBuffer,
            formatDescription: formatDescription,
            sampleCount: 1,
            sampleTimingEntryCount: 1,
            sampleTimingArray: &timingInfo,
            sampleSizeEntryCount: 1,
            sampleSizeArray: &sampleSize,
            sampleBufferOut: &sampleBuffer
        )
        guard sampleStatus == noErr, let sampleBuffer else { return }

        var infoFlags = VTDecodeInfoFlags()
        let decodeStatus = VTDecompressionSessionDecodeFrame(
            session,
            sampleBuffer: sampleBuffer,
            flags: [],
            infoFlagsOut: &infoFlags
        ) { status, _, imageBuffer, _, _ in
            guard status == noErr, let imageBuffer else { return }
            let frame = DecodedFrame(
                pixelBuffer: imageBuffer,
                rtpTimestamp: accessUnit.timestamp,
                width: CVPixelBufferGetWidth(imageBuffer),
                height: CVPixelBufferGetHeight(imageBuffer)
            )
            onFrame(frame)
        }

        if decodeStatus != noErr {
            awaitingKeyframe = true
        }
    }

    private func isParameterSet(_ nal: Data) -> Bool {
        guard let first = nal.first else { return false }
        switch codec {
        case .h264:
            let nalType = first & 0x1F
            return nalType == 7 || nalType == 8
        case .hevc:
            let nalType = (first >> 1) & 0x3F
            return nalType == 32 || nalType == 33 || nalType == 34
        }
    }

    @discardableResult
    private func updateParameterSet(_ nal: Data) -> Bool {
        guard let first = nal.first else { return false }
        switch codec {
        case .h264:
            let nalType = first & 0x1F
            if nalType == 7 && h264SPS != nal {
                h264SPS = nal
                return true
            }
            if nalType == 8 && h264PPS != nal {
                h264PPS = nal
                return true
            }
        case .hevc:
            let nalType = (first >> 1) & 0x3F
            if nalType == 32 && hevcVPS != nal {
                hevcVPS = nal
                return true
            }
            if nalType == 33 && hevcSPS != nal {
                hevcSPS = nal
                return true
            }
            if nalType == 34 && hevcPPS != nal {
                hevcPPS = nal
                return true
            }
        }
        return false
    }

    private func tryRebuildFormatAndSession() {
        var newFormat: CMVideoFormatDescription?

        switch codec {
        case .h264:
            guard let sps = h264SPS, let pps = h264PPS else { return }
            let status: OSStatus = sps.withUnsafeBytes { spsRaw in
                pps.withUnsafeBytes { ppsRaw in
                    guard let spsPtr = spsRaw.bindMemory(to: UInt8.self).baseAddress,
                          let ppsPtr = ppsRaw.bindMemory(to: UInt8.self).baseAddress else {
                        return -1
                    }
                    let pointers: [UnsafePointer<UInt8>] = [spsPtr, ppsPtr]
                    let sizes: [Int] = [sps.count, pps.count]
                    return CMVideoFormatDescriptionCreateFromH264ParameterSets(
                        allocator: kCFAllocatorDefault,
                        parameterSetCount: 2,
                        parameterSetPointers: pointers,
                        parameterSetSizes: sizes,
                        nalUnitHeaderLength: 4,
                        formatDescriptionOut: &newFormat
                    )
                }
            }
            guard status == noErr, let newFormat else { return }
            installFormatAndSession(newFormat)

        case .hevc:
            guard let vps = hevcVPS, let sps = hevcSPS, let pps = hevcPPS else { return }
            let status: OSStatus = vps.withUnsafeBytes { vpsRaw in
                sps.withUnsafeBytes { spsRaw in
                    pps.withUnsafeBytes { ppsRaw in
                        guard let vpsPtr = vpsRaw.bindMemory(to: UInt8.self).baseAddress,
                              let spsPtr = spsRaw.bindMemory(to: UInt8.self).baseAddress,
                              let ppsPtr = ppsRaw.bindMemory(to: UInt8.self).baseAddress else {
                            return -1
                        }
                        let pointers: [UnsafePointer<UInt8>] = [vpsPtr, spsPtr, ppsPtr]
                        let sizes: [Int] = [vps.count, sps.count, pps.count]
                        return CMVideoFormatDescriptionCreateFromHEVCParameterSets(
                            allocator: kCFAllocatorDefault,
                            parameterSetCount: 3,
                            parameterSetPointers: pointers,
                            parameterSetSizes: sizes,
                            nalUnitHeaderLength: 4,
                            extensions: nil,
                            formatDescriptionOut: &newFormat
                        )
                    }
                }
            }
            guard status == noErr, let newFormat else { return }
            installFormatAndSession(newFormat)
        }
    }

    private func installFormatAndSession(_ newFormat: CMVideoFormatDescription) {
        if let existing = session, let currentFormat = formatDescription,
           VTDecompressionSessionCanAcceptFormatDescription(existing, formatDescription: newFormat),
           CMFormatDescriptionEqual(currentFormat, otherFormatDescription: newFormat) {
            return
        }

        if let existing = session {
            VTDecompressionSessionInvalidate(existing)
            session = nil
        }

        let destinationAttributes: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA,
            kCVPixelBufferIOSurfacePropertiesKey: [:] as [String: Any],
            kCVPixelBufferMetalCompatibilityKey: true,
        ]

        let decoderSpec: [CFString: Any] = [
            kVTVideoDecoderSpecification_EnableHardwareAcceleratedVideoDecoder: true,
        ]

        var newSession: VTDecompressionSession?
        let status = VTDecompressionSessionCreate(
            allocator: kCFAllocatorDefault,
            formatDescription: newFormat,
            decoderSpecification: decoderSpec as CFDictionary,
            imageBufferAttributes: destinationAttributes as CFDictionary,
            outputCallback: nil,
            decompressionSessionOut: &newSession
        )
        guard status == noErr, let newSession else { return }

        VTSessionSetProperty(newSession, key: kVTDecompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        self.formatDescription = newFormat
        self.session = newSession
        self.awaitingKeyframe = true
    }
}
