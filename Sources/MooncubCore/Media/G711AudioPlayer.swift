import AVFoundation
import Foundation

/// Decodes 8 kHz mono G.711 PCMU (PT 0) and PCMA (PT 8) payloads into Float32 PCM
/// and plays them through AVAudioEngine following macOS default audio output changes.
public final class G711AudioPlayer: @unchecked Sendable {
    private static let muLawTable: [Float] = (0..<256).map { byte in
        let inv = ~UInt8(byte)
        let sign: Float = (inv & 0x80) != 0 ? -1.0 : 1.0
        let exponent = Int((inv >> 4) & 0x07)
        let mantissa = Int(inv & 0x0F)
        let sample = (((mantissa << 3) + 0x84) << exponent) - 0x84
        return sign * (Float(sample) / 32768.0)
    }

    private static let aLawTable: [Float] = (0..<256).map { byte in
        let val = UInt8(byte) ^ 0x55
        let sign: Float = (val & 0x80) != 0 ? -1.0 : 1.0
        let exponent = Int((val >> 4) & 0x07)
        let mantissa = Int(val & 0x0F)
        let sample: Int
        if exponent == 0 {
            sample = (mantissa << 4) + 8
        } else {
            sample = ((mantissa << 4) + 0x108) << (exponent - 1)
        }
        return sign * (Float(sample) / 32768.0)
    }

    public static func decodeSample(_ byte: UInt8, codec: AudioCodec) -> Float {
        switch codec {
        case .pcmu: return muLawTable[Int(byte)]
        case .pcma: return aLawTable[Int(byte)]
        }
    }

    public static func decode(_ payload: Data, codec: AudioCodec) -> [Float] {
        let table = (codec == .pcmu) ? muLawTable : aLawTable
        var samples = [Float](repeating: 0, count: payload.count)
        payload.withUnsafeBytes { raw in
            guard let ptr = raw.bindMemory(to: UInt8.self).baseAddress else { return }
            for i in 0..<payload.count {
                samples[i] = table[Int(ptr[i])]
            }
        }
        return samples
    }

    private let queue = DispatchQueue(label: "ee.enum.mooncub.audio", qos: .userInteractive)
    private let inputFormat = AVAudioFormat(
        commonFormat: .pcmFormatFloat32,
        sampleRate: 8000,
        channels: 1,
        interleaved: false
    )!

    private var engine: AVAudioEngine?
    private var playerNode: AVAudioPlayerNode?
    private var configObserver: NSObjectProtocol?
    private var _isMuted = false
    private var isStarted = false
    private var pendingBuffers = 0
    private let maxPendingBuffers = 14

    public var isMuted: Bool {
        get { queue.sync { _isMuted } }
        set {
            queue.async { [weak self] in
                guard let self else { return }
                self._isMuted = newValue
                self.playerNode?.volume = newValue ? 0.0 : 1.0
                if newValue {
                    self.playerNode?.stop()
                    self.pendingBuffers = 0
                } else if self.isStarted {
                    self.ensureEngineRunningOnQueue()
                    if let node = self.playerNode, !node.isPlaying {
                        node.play()
                    }
                }
            }
        }
    }

    public init(muted: Bool = false) {
        self._isMuted = muted
    }

    deinit {
        stop()
    }

    public func start() {
        queue.async { [weak self] in
            guard let self else { return }
            self.isStarted = true
            if !self._isMuted {
                self.ensureEngineRunningOnQueue()
            }
        }
    }

    public func stop() {
        queue.sync {
            isStarted = false
            teardownEngineOnQueue()
        }
    }

    public func enqueue(packet: RTPPacket, defaultCodec: AudioCodec) {
        let codec: AudioCodec
        switch packet.payloadType {
        case 0: codec = .pcmu
        case 8: codec = .pcma
        default: codec = defaultCodec
        }
        guard !packet.payload.isEmpty else { return }

        queue.async { [weak self] in
            guard let self, self.isStarted, !self._isMuted else { return }
            guard self.pendingBuffers < self.maxPendingBuffers else { return }
            self.ensureEngineRunningOnQueue()
            guard let node = self.playerNode, let engine = self.engine, engine.isRunning else { return }

            let sampleCount = AVAudioFrameCount(packet.payload.count)
            guard let buffer = AVAudioPCMBuffer(pcmFormat: self.inputFormat, frameCapacity: sampleCount),
                  let channelData = buffer.floatChannelData?[0] else {
                return
            }
            buffer.frameLength = sampleCount
            let table = (codec == .pcmu) ? Self.muLawTable : Self.aLawTable
            packet.payload.withUnsafeBytes { raw in
                guard let src = raw.bindMemory(to: UInt8.self).baseAddress else { return }
                for i in 0..<packet.payload.count {
                    channelData[i] = table[Int(src[i])]
                }
            }

            if !node.isPlaying {
                node.play()
            }
            self.pendingBuffers += 1
            node.scheduleBuffer(buffer) { [weak self] in
                guard let strongSelf = self else { return }
                strongSelf.queue.async {
                    strongSelf.pendingBuffers = max(0, strongSelf.pendingBuffers - 1)
                }
            }
        }
    }

    private func ensureEngineRunningOnQueue() {
        if let engine, engine.isRunning {
            return
        }
        teardownEngineOnQueue()

        let engine = AVAudioEngine()
        let node = AVAudioPlayerNode()
        engine.attach(node)
        engine.connect(node, to: engine.mainMixerNode, format: inputFormat)
        node.volume = _isMuted ? 0.0 : 1.0

        configObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: engine,
            queue: nil
        ) { [weak self] _ in
            guard let strongSelf = self else { return }
            strongSelf.queue.async {
                guard strongSelf.isStarted, !strongSelf._isMuted else { return }
                strongSelf.teardownEngineOnQueue()
                strongSelf.ensureEngineRunningOnQueue()
            }
        }

        do {
            try engine.start()
            node.play()
            self.engine = engine
            self.playerNode = node
        } catch {
            teardownEngineOnQueue()
        }
    }

    private func teardownEngineOnQueue() {
        if let observer = configObserver {
            NotificationCenter.default.removeObserver(observer)
            configObserver = nil
        }
        playerNode?.stop()
        engine?.stop()
        playerNode = nil
        engine = nil
        pendingBuffers = 0
    }
}
