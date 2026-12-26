import CoreMedia
import CoreVideo
import Foundation
import Network
import VideoToolbox
import XCTest
@testable import MooncubCore

final class RTSPAndDepacketizerTests: XCTestCase {
    func testRTSPStreamDemuxerHandlesSplitChunksAndInterleavedOptionsResponses() {
        let sdp = "v=0\r\nm=video 0 RTP/AVP 96\r\n"
        let describeResp = "RTSP/1.0 200 OK\r\nCSeq: 1\r\nContent-Length: \(sdp.utf8.count)\r\n\r\n\(sdp)"
        let rtpPayload = Data([0x80, 0x60, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01, 0, 0, 0, 1, 0x65, 0xAA])
        var interleavedFrame = Data([0x24, 0x00, UInt8(rtpPayload.count >> 8), UInt8(rtpPayload.count & 0xFF)])
        interleavedFrame.append(rtpPayload)
        let optionsResp = "RTSP/1.0 200 OK\r\nCSeq: 5\r\nPublic: OPTIONS, DESCRIBE, SETUP, PLAY, TEARDOWN\r\n\r\n"

        var combined = Data(describeResp.utf8)
        combined.append(interleavedFrame)
        combined.append(Data(optionsResp.utf8))

        var demuxer = RTSPStreamDemuxer()
        var received: [RTSPStreamMessage] = []
        var offset = 0
        while offset < combined.count {
            let end = min(combined.count, offset + 3)
            received.append(contentsOf: demuxer.append(combined[offset..<end]))
            offset = end
        }

        XCTAssertEqual(received.count, 3)
        if case .response(let r1) = received[0] {
            XCTAssertEqual(r1.statusCode, 200)
            XCTAssertEqual(r1.body, sdp)
        } else {
            XCTFail("Expected DESCRIBE response first")
        }
        if case .interleaved(let ch, let payload) = received[1] {
            XCTAssertEqual(ch, 0)
            XCTAssertEqual(payload, rtpPayload)
        } else {
            XCTFail("Expected interleaved RTP frame second")
        }
        if case .response(let r3) = received[2] {
            XCTAssertEqual(r3.statusCode, 200)
            XCTAssertEqual(r3.headers["cseq"], "5")
        } else {
            XCTFail("Expected OPTIONS response third")
        }
    }

    func testSDPParserExtractsCodecsAndTracksIgnoringBackchannel() {
        let sdp = """
        v=0
        m=video 0 RTP/AVP 96
        a=rtpmap:96 H265/90000
        a=control:rtsp://127.0.0.1:38554/monitor/hd/video
        m=audio 0 RTP/AVP 8
        a=rtpmap:8 PCMA/8000
        a=control:rtsp://127.0.0.1:38554/monitor/hd/audio
        m=audio 0 RTP/AVP 8
        a=rtpmap:8 PCMA/8000
        a=control:rtsp://127.0.0.1:38554/monitor/hd/backchannel
        a=sendonly
        """
        let parsed = SDPDescription.parse(sdp, baseURL: "rtsp://127.0.0.1:38554/monitor/hd")
        XCTAssertEqual(parsed.videoCodec, .hevc)
        XCTAssertEqual(parsed.videoControlURL, "rtsp://127.0.0.1:38554/monitor/hd/video")
        XCTAssertEqual(parsed.audioCodec, .pcma)
        XCTAssertEqual(parsed.audioControlURL, "rtsp://127.0.0.1:38554/monitor/hd/audio")
    }

    func testH264DepacketizerSingleSTAPAAndFUA() {
        let dep = RTPVideoDepacketizer(codec: .h264)

        let sps = Data([0x67, 0x42, 0x00, 0x1E])
        let pps = Data([0x68, 0xCE, 0x3C, 0x80])
        var stapA = Data([24])
        stapA.append(contentsOf: [0, UInt8(sps.count)])
        stapA.append(sps)
        stapA.append(contentsOf: [0, UInt8(pps.count)])
        stapA.append(pps)

        let p1 = RTPPacket(payloadType: 96, marker: false, sequenceNumber: 1, timestamp: 90000, payload: stapA)
        XCTAssertTrue(dep.push(p1).isEmpty)

        let fua1 = Data([0x7C, 0x85, 0x11, 0x22])
        let fua2 = Data([0x7C, 0x45, 0x33, 0x44])
        let p2 = RTPPacket(payloadType: 96, marker: false, sequenceNumber: 2, timestamp: 90000, payload: fua1)
        let p3 = RTPPacket(payloadType: 96, marker: true, sequenceNumber: 3, timestamp: 90000, payload: fua2)

        XCTAssertTrue(dep.push(p2).isEmpty)
        let units = dep.push(p3)
        XCTAssertEqual(units.count, 1)
        XCTAssertTrue(units[0].isKeyframe)
        XCTAssertEqual(units[0].nalUnits, [sps, pps, Data([0x65, 0x11, 0x22, 0x33, 0x44])])
    }

    func testHEVCDepacketizerAPAndFU() {
        let dep = RTPVideoDepacketizer(codec: .hevc)

        let vps = Data([0x40, 0x01, 0xAA])
        let sps = Data([0x42, 0x01, 0xBB])
        var ap = Data([0x60, 0x01])
        ap.append(contentsOf: [0, UInt8(vps.count)])
        ap.append(vps)
        ap.append(contentsOf: [0, UInt8(sps.count)])
        ap.append(sps)

        let fu1 = Data([0x62, 0x01, 0x80 | 19, 0xDE, 0xAD])
        let fu2 = Data([0x62, 0x01, 0x40 | 19, 0xBE, 0xEF])

        XCTAssertTrue(dep.push(RTPPacket(payloadType: 96, marker: false, sequenceNumber: 10, timestamp: 180000, payload: ap)).isEmpty)
        XCTAssertTrue(dep.push(RTPPacket(payloadType: 96, marker: false, sequenceNumber: 11, timestamp: 180000, payload: fu1)).isEmpty)
        let units = dep.push(RTPPacket(payloadType: 96, marker: true, sequenceNumber: 12, timestamp: 180000, payload: fu2))
        XCTAssertEqual(units.count, 1)
        XCTAssertTrue(units[0].isKeyframe)
        XCTAssertEqual(units[0].nalUnits, [vps, sps, Data([0x26, 0x01, 0xDE, 0xAD, 0xBE, 0xEF])])
    }

    func testRTSPClientDualChannelSetupAndOptionsKeepaliveOverLoopbackTCP() throws {
        let serverQueue = DispatchQueue(label: "test.rtsp.server")
        let listener = try NWListener(using: .tcp, on: .any)

        let readyExp = expectation(description: "listener ready")
        let videoExp = expectation(description: "video RTP received")
        let audioExp = expectation(description: "audio RTP received")
        let optionsExp = expectation(description: "OPTIONS keepalive received")

        final class MockRTSPConnectionHandler: @unchecked Sendable {
            private let conn: NWConnection
            private var rxBuffer = Data()
            private let onRequest: @Sendable (String, String, String) -> Void
            private let onOptions: @Sendable () -> Void

            init(
                conn: NWConnection,
                onRequest: @escaping @Sendable (String, String, String) -> Void,
                onOptions: @escaping @Sendable () -> Void
            ) {
                self.conn = conn
                self.onRequest = onRequest
                self.onOptions = onOptions
            }

            func start() {
                readLoop()
            }

            private func readLoop() {
                conn.receive(minimumIncompleteLength: 1, maximumLength: 8192) { [self] data, _, isComplete, _ in
                    guard let data, !data.isEmpty else {
                        if !isComplete { self.readLoop() }
                        return
                    }
                    self.rxBuffer.append(data)
                    let sep = Data("\r\n\r\n".utf8)
                    while let range = self.rxBuffer.range(of: sep) {
                        let reqData = self.rxBuffer[self.rxBuffer.startIndex..<range.lowerBound]
                        self.rxBuffer.removeSubrange(self.rxBuffer.startIndex..<range.upperBound)
                        guard let reqStr = String(data: reqData, encoding: .utf8) else { continue }
                        let lines = reqStr.components(separatedBy: "\r\n")
                        guard let first = lines.first else { continue }
                        let parts = first.split(separator: " ")
                        guard parts.count >= 2 else { continue }
                        let method = String(parts[0])
                        let url = String(parts[1])
                        var cseq = "1"
                        var transport = ""
                        for l in lines.dropFirst() {
                            if l.lowercased().hasPrefix("cseq:") {
                                cseq = l.split(separator: ":", maxSplits: 1)[1].trimmingCharacters(in: .whitespaces)
                            } else if l.lowercased().hasPrefix("transport:") {
                                transport = l.split(separator: ":", maxSplits: 1)[1].trimmingCharacters(in: .whitespaces)
                            }
                        }

                        self.onRequest(method, url, transport)

                        switch method {
                        case "DESCRIBE":
                            let sdp = "v=0\r\nm=video 0 RTP/AVP 96\r\na=rtpmap:96 H264/90000\r\na=control:\(url)/video\r\nm=audio 0 RTP/AVP 0\r\na=rtpmap:0 PCMU/8000\r\na=control:\(url)/audio\r\n"
                            let resp = "RTSP/1.0 200 OK\r\nCSeq: \(cseq)\r\nContent-Base: \(url)\r\nContent-Type: application/sdp\r\nContent-Length: \(sdp.utf8.count)\r\n\r\n\(sdp)"
                            self.conn.send(content: Data(resp.utf8), completion: .idempotent)

                        case "SETUP":
                            let ch = url.hasSuffix("/audio") ? "2-3" : "0-1"
                            let resp = "RTSP/1.0 200 OK\r\nCSeq: \(cseq)\r\nTransport: RTP/AVP/TCP;unicast;interleaved=\(ch)\r\nSession: sess42;timeout=60\r\n\r\n"
                            self.conn.send(content: Data(resp.utf8), completion: .idempotent)

                        case "PLAY":
                            let resp = "RTSP/1.0 200 OK\r\nCSeq: \(cseq)\r\nSession: sess42\r\n\r\n"
                            var out = Data(resp.utf8)
                            let vPkt = RTPPacket(payloadType: 96, marker: true, sequenceNumber: 1, timestamp: 5_400_001, payload: Data([0x65, 0x01])).serialize()
                            out.append(contentsOf: [0x24, 0x00, UInt8(vPkt.count >> 8), UInt8(vPkt.count & 0xFF)])
                            out.append(vPkt)
                            let aPkt = RTPPacket(payloadType: 0, marker: false, sequenceNumber: 2, timestamp: 160, payload: Data(repeating: 0xFF, count: 160)).serialize()
                            out.append(contentsOf: [0x24, 0x02, UInt8(aPkt.count >> 8), UInt8(aPkt.count & 0xFF)])
                            out.append(aPkt)
                            self.conn.send(content: out, completion: .idempotent)

                        case "OPTIONS":
                            let resp = "RTSP/1.0 200 OK\r\nCSeq: \(cseq)\r\nPublic: OPTIONS, DESCRIBE, SETUP, PLAY, TEARDOWN\r\n\r\n"
                            self.conn.send(content: Data(resp.utf8), completion: .idempotent)
                            self.onOptions()

                        default:
                            let resp = "RTSP/1.0 200 OK\r\nCSeq: \(cseq)\r\n\r\n"
                            self.conn.send(content: Data(resp.utf8), completion: .idempotent)
                        }
                    }
                    if !isComplete { self.readLoop() }
                }
            }
        }

        final class RequestRecorder: @unchecked Sendable {
            private let lock = NSLock()
            var methods: [String] = []
            var setupURLs: [String] = []
            var setupTransports: [String] = []
            func record(method: String, url: String, transport: String) {
                lock.withLock {
                    methods.append(method)
                    if method == "SETUP" {
                        setupURLs.append(url)
                        setupTransports.append(transport)
                    }
                }
            }
            func snapshot() -> ([String], [String], [String]) {
                lock.withLock { (methods, setupURLs, setupTransports) }
            }
        }
        let recorder = RequestRecorder()

        listener.stateUpdateHandler = { state in
            if case .ready = state { readyExp.fulfill() }
        }

        listener.newConnectionHandler = { conn in
            conn.start(queue: serverQueue)
            let handler = MockRTSPConnectionHandler(
                conn: conn,
                onRequest: { method, url, transport in
                    recorder.record(method: method, url: url, transport: transport)
                },
                onOptions: {
                    optionsExp.fulfill()
                }
            )
            handler.start()
        }

        listener.start(queue: serverQueue)
        wait(for: [readyExp], timeout: 5)
        let port = try XCTUnwrap(listener.port?.rawValue)

        let client = try XCTUnwrap(RTSPClient(
            url: "rtsp://127.0.0.1:\(port)/monitor/hd",
            keepaliveInterval: 0.15,
            callbacks: RTSPClient.Callbacks(
                onVideoRTP: { pkt in
                    if pkt.payloadType == 96 { videoExp.fulfill() }
                },
                onAudioRTP: { pkt in
                    if pkt.payloadType == 0 { audioExp.fulfill() }
                }
            )
        ))
        client.start()
        wait(for: [videoExp, audioExp, optionsExp], timeout: 5)
        client.stop()
        listener.cancel()

        let (recordedMethods, recordedURLs, recordedTransports) = recorder.snapshot()

        XCTAssertEqual(Array(recordedMethods.prefix(4)), ["DESCRIBE", "SETUP", "SETUP", "PLAY"])
        XCTAssertTrue(recordedMethods.contains("OPTIONS"))
        XCTAssertEqual(recordedURLs.count, 2)
        XCTAssertTrue(recordedURLs[0].hasSuffix("/video"))
        XCTAssertTrue(recordedURLs[1].hasSuffix("/audio"))
        XCTAssertTrue(recordedTransports[0].contains("interleaved=0-1"))
        XCTAssertTrue(recordedTransports[1].contains("interleaved=2-3"))
    }

    func testPixelBufferComparatorIgnoresStridePaddingAndCatchesLastPixelChange() throws {
        let comparator = PixelBufferComparator()
        let pb1 = try makeBGRAFrame(width: 17, height: 11, fill: (10, 20, 30, 255))
        let pb2 = try makeBGRAFrame(width: 17, height: 11, fill: (10, 20, 30, 255))

        CVPixelBufferLockBaseAddress(pb2, [])
        let stride = CVPixelBufferGetBytesPerRow(pb2)
        let activeRow = 17 * 4
        if stride > activeRow, let base = CVPixelBufferGetBaseAddress(pb2)?.assumingMemoryBound(to: UInt8.self) {
            base[activeRow] = 0xAA
            base[stride + activeRow] = 0xBB
        }
        CVPixelBufferUnlockBaseAddress(pb2, [])

        XCTAssertTrue(comparator.acceptIfChanged(pb1))
        XCTAssertFalse(comparator.acceptIfChanged(pb2), "Stride padding differences must NOT count as a new frame")

        let pb3 = try makeBGRAFrame(width: 17, height: 11, fill: (10, 20, 30, 255))
        CVPixelBufferLockBaseAddress(pb3, [])
        if let base = CVPixelBufferGetBaseAddress(pb3)?.assumingMemoryBound(to: UInt8.self) {
            let lastPixelOffset = 10 * CVPixelBufferGetBytesPerRow(pb3) + 16 * 4
            base[lastPixelOffset] = 11
        }
        CVPixelBufferUnlockBaseAddress(pb3, [])

        XCTAssertTrue(comparator.acceptIfChanged(pb3), "A 1-byte change in the final active pixel MUST be accepted")
        XCTAssertFalse(comparator.acceptIfChanged(pb3))

        comparator.reset()
        XCTAssertTrue(comparator.acceptIfChanged(pb3), "After reset, same pixels are accepted again")
    }

    func testEndToEndVideoToolboxH264EncodeDepacketizeDecodeAndDuplicateGuard() throws {
        let width = 128
        let height = 96
        let redFrame = try makeBGRAFrame(width: width, height: height, fill: (0, 0, 250, 255))
        let blueFrame = try makeBGRAFrame(width: width, height: height, fill: (250, 0, 0, 255))

        final class TestAccumulator: @unchecked Sendable {
            private let lock = NSLock()
            var units: [VideoAccessUnit] = []
            var acceptedCount = 0
            func append(_ unit: VideoAccessUnit) {
                lock.lock(); units.append(unit); lock.unlock()
            }
            func incrementAccepted() {
                lock.lock(); acceptedCount += 1; lock.unlock()
            }
        }
        let acc = TestAccumulator()
        var compSession: VTCompressionSession?
        let createStatus = VTCompressionSessionCreate(
            allocator: kCFAllocatorDefault,
            width: Int32(width),
            height: Int32(height),
            codecType: kCMVideoCodecType_H264,
            encoderSpecification: nil,
            imageBufferAttributes: nil,
            compressedDataAllocator: nil,
            outputCallback: nil,
            refcon: nil,
            compressionSessionOut: &compSession
        )
        XCTAssertEqual(createStatus, noErr)
        let session = try XCTUnwrap(compSession)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AllowFrameReordering, value: kCFBooleanFalse)
        VTCompressionSessionPrepareToEncodeFrames(session)

        for (index, buffer) in [redFrame, blueFrame].enumerated() {
            let pts = CMTime(value: CMTimeValue(5_400_001 + index * 3000), timescale: 90_000)
            let encStatus = VTCompressionSessionEncodeFrame(
                session,
                imageBuffer: buffer,
                presentationTimeStamp: pts,
                duration: .invalid,
                frameProperties: [kVTEncodeFrameOptionKey_ForceKeyFrame: true] as CFDictionary,
                infoFlagsOut: nil
            ) { status, _, sampleBuffer in
                guard status == noErr, let sampleBuffer else { return }
                var nals: [Data] = []
                if let fmt = CMSampleBufferGetFormatDescription(sampleBuffer) {
                    var count = 0
                    CMVideoFormatDescriptionGetH264ParameterSetAtIndex(fmt, parameterSetIndex: 0, parameterSetPointerOut: nil, parameterSetSizeOut: nil, parameterSetCountOut: &count, nalUnitHeaderLengthOut: nil)
                    for i in 0..<count {
                        var ptr: UnsafePointer<UInt8>?
                        var size = 0
                        if CMVideoFormatDescriptionGetH264ParameterSetAtIndex(fmt, parameterSetIndex: i, parameterSetPointerOut: &ptr, parameterSetSizeOut: &size, parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil) == noErr,
                           let ptr {
                            nals.append(Data(bytes: ptr, count: size))
                        }
                    }
                }
                if let block = CMSampleBufferGetDataBuffer(sampleBuffer) {
                    var totalLen = 0
                    var dataPtr: UnsafeMutablePointer<CChar>?
                    if CMBlockBufferGetDataPointer(block, atOffset: 0, lengthAtOffsetOut: nil, totalLengthOut: &totalLen, dataPointerOut: &dataPtr) == kCMBlockBufferNoErr,
                       let dataPtr {
                        let raw = Data(bytes: dataPtr, count: totalLen)
                        var off = 0
                        while off + 4 <= raw.count {
                            let len = (Int(raw[off]) << 24) | (Int(raw[off + 1]) << 16) | (Int(raw[off + 2]) << 8) | Int(raw[off + 3])
                            off += 4
                            if len > 0 && off + len <= raw.count {
                                nals.append(raw[off..<(off + len)])
                            }
                            off += len
                        }
                    }
                }
                acc.append(VideoAccessUnit(
                    codec: .h264,
                    timestamp: UInt32(pts.value),
                    nalUnits: nals,
                    isKeyframe: true
                ))
            }
            XCTAssertEqual(encStatus, noErr)
        }
        VTCompressionSessionCompleteFrames(session, untilPresentationTimeStamp: .invalid)
        VTCompressionSessionInvalidate(session)

        XCTAssertEqual(acc.units.count, 2)

        let decoder = VideoDecoder(codec: .h264)
        let comparator = PixelBufferComparator()

        decoder.decode(acc.units[0]) { frame in
            XCTAssertEqual(frame.width, width)
            XCTAssertEqual(frame.height, height)
            if comparator.acceptIfChanged(frame.pixelBuffer) { acc.incrementAccepted() }
        }
        decoder.decode(acc.units[0]) { frame in
            if comparator.acceptIfChanged(frame.pixelBuffer) { acc.incrementAccepted() }
        }
        decoder.decode(acc.units[1]) { frame in
            if comparator.acceptIfChanged(frame.pixelBuffer) { acc.incrementAccepted() }
        }

        XCTAssertEqual(acc.acceptedCount, 2)
    }

    func testG711LookupDecoder() {
        let pcmu = G711AudioPlayer.decode(Data([0xFF, 0x7F, 0x00, 0x80]), codec: .pcmu)
        XCTAssertEqual(pcmu.count, 4)
        XCTAssertLessThan(abs(pcmu[0]), 0.01)
        XCTAssertLessThan(abs(pcmu[1]), 0.01)
        XCTAssertTrue(pcmu.allSatisfy { $0 >= -1.0 && $0 <= 1.0 })

        let pcma = G711AudioPlayer.decode(Data([0xD5, 0x55, 0x2A, 0xAA]), codec: .pcma)
        XCTAssertEqual(pcma.count, 4)
        XCTAssertLessThan(abs(pcma[0]), 0.01)
        XCTAssertTrue(pcma.allSatisfy { $0 >= -1.0 && $0 <= 1.0 })
    }

    private func makeBGRAFrame(width: Int, height: Int, fill: (UInt8, UInt8, UInt8, UInt8)) throws -> CVPixelBuffer {
        var pb: CVPixelBuffer?
        let attrs: [CFString: Any] = [
            kCVPixelBufferIOSurfacePropertiesKey: [:] as [String: Any],
        ]
        let status = CVPixelBufferCreate(
            kCFAllocatorDefault,
            width,
            height,
            kCVPixelFormatType_32BGRA,
            attrs as CFDictionary,
            &pb
        )
        XCTAssertEqual(status, kCVReturnSuccess)
        let buffer = try XCTUnwrap(pb)
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        let stride = CVPixelBufferGetBytesPerRow(buffer)
        let base = try XCTUnwrap(CVPixelBufferGetBaseAddress(buffer)?.assumingMemoryBound(to: UInt8.self))
        for y in 0..<height {
            let row = base.advanced(by: y * stride)
            for x in 0..<width {
                row[x * 4 + 0] = fill.0
                row[x * 4 + 1] = fill.1
                row[x * 4 + 2] = fill.2
                row[x * 4 + 3] = fill.3
            }
        }
        return buffer
    }
}
