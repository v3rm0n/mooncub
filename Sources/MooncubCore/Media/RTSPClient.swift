import Foundation
import Network

public struct RTSPResponse: Sendable, Equatable {
    public let statusCode: Int
    public let statusText: String
    public let headers: [String: String] // lowercased keys
    public let body: String

    public init(statusCode: Int, statusText: String, headers: [String: String], body: String) {
        self.statusCode = statusCode
        self.statusText = statusText
        self.headers = headers
        self.body = body
    }

    public var sessionID: String? {
        guard let raw = headers["session"] else { return nil }
        let id = raw.split(separator: ";", maxSplits: 1).first.map(String.init) ?? raw
        let trimmed = id.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    public var interleavedRTPChannel: UInt8? {
        guard let transport = headers["transport"] else { return nil }
        guard let range = transport.range(of: "interleaved=") else { return nil }
        let rest = transport[range.upperBound...]
        let pair = rest.split(separator: ";", maxSplits: 1).first ?? rest
        let first = pair.split(separator: "-", maxSplits: 1).first ?? pair
        guard let channel = UInt8(first.trimmingCharacters(in: .whitespaces)) else { return nil }
        return channel
    }
}

public enum RTSPStreamMessage: Sendable, Equatable {
    case response(RTSPResponse)
    case interleaved(channel: UInt8, payload: Data)
}

/// Incremental parser for TCP RTSP sockets carrying interleaved `$` RTP frames and RTSP responses.
public struct RTSPStreamDemuxer: Sendable {
    private var buffer = Data()

    public init() {}

    public mutating func append(_ chunk: Data) -> [RTSPStreamMessage] {
        buffer.append(chunk)
        var messages: [RTSPStreamMessage] = []

        while !buffer.isEmpty {
            if buffer.first == 0x24 { // '$'
                guard buffer.count >= 4 else { break }
                let channel = buffer[buffer.index(buffer.startIndex, offsetBy: 1)]
                let hi = Int(buffer[buffer.index(buffer.startIndex, offsetBy: 2)])
                let lo = Int(buffer[buffer.index(buffer.startIndex, offsetBy: 3)])
                let length = (hi << 8) | lo
                let total = 4 + length
                guard buffer.count >= total else { break }
                let payloadStart = buffer.index(buffer.startIndex, offsetBy: 4)
                let payloadEnd = buffer.index(buffer.startIndex, offsetBy: total)
                let payload = Data(buffer[payloadStart..<payloadEnd])
                buffer.removeSubrange(buffer.startIndex..<payloadEnd)
                messages.append(.interleaved(channel: channel, payload: payload))
                continue
            }

            // RTSP text response
            let rtspPrefix = Data("RTSP/".utf8)
            if buffer.count < rtspPrefix.count {
                if rtspPrefix.starts(with: buffer) {
                    break
                }
                buffer.removeFirst()
                continue
            }

            if !buffer.starts(with: rtspPrefix) {
                // Skip any unexpected stray byte until next '$' or "RTSP/"
                buffer.removeFirst()
                continue
            }

            let separator = Data("\r\n\r\n".utf8)
            guard let headerEndRange = buffer.range(of: separator) else {
                break
            }

            let headerData = buffer[buffer.startIndex..<headerEndRange.lowerBound]
            guard let headerString = String(data: headerData, encoding: .utf8) else {
                buffer.removeSubrange(buffer.startIndex..<headerEndRange.upperBound)
                continue
            }

            let lines = headerString.components(separatedBy: "\r\n")
            guard let statusLine = lines.first else {
                buffer.removeSubrange(buffer.startIndex..<headerEndRange.upperBound)
                continue
            }

            let statusParts = statusLine.split(separator: " ", maxSplits: 2)
            let statusCode = statusParts.count >= 2 ? (Int(statusParts[1]) ?? 0) : 0
            let statusText = statusParts.count >= 3 ? String(statusParts[2]) : ""

            var headers: [String: String] = [:]
            for line in lines.dropFirst() {
                guard let colon = line.firstIndex(of: ":") else { continue }
                let key = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
                let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                headers[key] = value
            }

            let contentLength = Int(headers["content-length"] ?? "0") ?? 0
            let bodyStart = headerEndRange.upperBound
            let totalBytes = buffer.distance(from: buffer.startIndex, to: bodyStart) + contentLength
            guard buffer.count >= totalBytes else {
                break
            }

            let bodyEnd = buffer.index(bodyStart, offsetBy: contentLength)
            let bodyString = String(data: buffer[bodyStart..<bodyEnd], encoding: .utf8) ?? ""
            buffer.removeSubrange(buffer.startIndex..<bodyEnd)

            messages.append(.response(RTSPResponse(
                statusCode: statusCode,
                statusText: statusText,
                headers: headers,
                body: bodyString
            )))
        }

        return messages
    }
}

public struct SDPDescription: Sendable, Equatable {
    public let videoCodec: VideoCodec
    public let videoControlURL: String
    public let audioCodec: AudioCodec
    public let audioControlURL: String?
    public let spropParameterSets: [Data]

    public init(
        videoCodec: VideoCodec,
        videoControlURL: String,
        audioCodec: AudioCodec,
        audioControlURL: String?,
        spropParameterSets: [Data] = []
    ) {
        self.videoCodec = videoCodec
        self.videoControlURL = videoControlURL
        self.audioCodec = audioCodec
        self.audioControlURL = audioControlURL
        self.spropParameterSets = spropParameterSets
    }

    public static func parse(_ sdp: String, baseURL: String) -> SDPDescription {
        let trimmedBase = baseURL.hasSuffix("/") ? String(baseURL.dropLast()) : baseURL
        var section = ""
        var videoCodec: VideoCodec = .h264
        var videoControl = "\(trimmedBase)/video"
        var audioCodec: AudioCodec = .pcmu
        var audioControl: String? = "\(trimmedBase)/audio"
        var hasAudioSection = false
        var sprops: [Data] = []

        for rawLine in sdp.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            if line.hasPrefix("m=video") {
                section = "video"
            } else if line.hasPrefix("m=audio") {
                section = "audio"
                hasAudioSection = true
            } else if line.hasPrefix("m=") {
                section = "other"
            } else if line.hasPrefix("a=rtpmap:") {
                let lower = line.lowercased()
                if section == "video" {
                    if lower.contains("h265") || lower.contains("hevc") {
                        videoCodec = .hevc
                    } else if lower.contains("h264") {
                        videoCodec = .h264
                    }
                } else if section == "audio" {
                    if lower.contains("pcma") {
                        audioCodec = .pcma
                    } else if lower.contains("pcmu") {
                        audioCodec = .pcmu
                    }
                }
            } else if line.hasPrefix("a=fmtp:") && section == "video" {
                if let range = line.range(of: "sprop-parameter-sets=") {
                    let rest = line[range.upperBound...]
                    let value = rest.split(separator: ";", maxSplits: 1).first ?? rest
                    for b64 in value.split(separator: ",") {
                        if let data = Data(base64Encoded: String(b64).trimmingCharacters(in: .whitespaces)),
                           !data.isEmpty {
                            sprops.append(data)
                        }
                    }
                }
            } else if line.hasPrefix("a=control:") {
                let control = String(line.dropFirst("a=control:".count))
                guard control != "*" else { continue }
                let resolved: String
                if control.hasPrefix("rtsp://") {
                    resolved = control
                } else if control.hasPrefix("/") {
                    resolved = "\(trimmedBase)\(control)"
                } else {
                    resolved = "\(trimmedBase)/\(control)"
                }
                if section == "video" {
                    videoControl = resolved
                } else if section == "audio" && !resolved.contains("/backchannel") {
                    audioControl = resolved
                }
            }
        }

        if !hasAudioSection {
            audioControl = "\(trimmedBase)/audio"
        }

        return SDPDescription(
            videoCodec: videoCodec,
            videoControlURL: videoControl,
            audioCodec: audioCodec,
            audioControlURL: audioControl,
            spropParameterSets: sprops
        )
    }
}

public enum RTSPClientError: Error, Sendable {
    case invalidURL
    case connectionClosed
    case protocolError(String)
    case unexpectedStatus(Int)
}

/// Single-socket TCP interleaved RTSP client tailored for `avent-webrtc-bridge`.
/// Always runs DESCRIBE, SETUP /video (channels 0-1), SETUP /audio (channels 2-3), PLAY,
/// and sends an OPTIONS keepalive every 25s to stay within the bridge's 60s read timeout.
public final class RTSPClient: @unchecked Sendable {
    public struct Callbacks: Sendable {
        public var onSDP: @Sendable (SDPDescription) -> Void
        public var onVideoRTP: @Sendable (RTPPacket) -> Void
        public var onAudioRTP: @Sendable (RTPPacket) -> Void
        public var onDisconnect: @Sendable (Error?) -> Void

        public init(
            onSDP: @escaping @Sendable (SDPDescription) -> Void = { _ in },
            onVideoRTP: @escaping @Sendable (RTPPacket) -> Void = { _ in },
            onAudioRTP: @escaping @Sendable (RTPPacket) -> Void = { _ in },
            onDisconnect: @escaping @Sendable (Error?) -> Void = { _ in }
        ) {
            self.onSDP = onSDP
            self.onVideoRTP = onVideoRTP
            self.onAudioRTP = onAudioRTP
            self.onDisconnect = onDisconnect
        }
    }

    private enum HandshakeStage {
        case connecting
        case describeSent
        case setupVideoSent
        case setupAudioSent
        case playSent
        case playing
        case stopped
    }

    public let streamURL: String
    private let host: String
    private let port: UInt16
    private let keepaliveInterval: TimeInterval
    private let callbacks: Callbacks
    private let queue = DispatchQueue(label: "ee.enum.mooncub.rtsp", qos: .userInitiated)

    private var connection: NWConnection?
    private var keepaliveTimer: DispatchSourceTimer?
    private var demuxer = RTSPStreamDemuxer()
    private var stage: HandshakeStage = .connecting
    private var cseq = 0
    private var sessionID: String?
    private var sdp: SDPDescription?
    private var videoChannel: UInt8 = 0
    private var audioChannel: UInt8 = 2
    private var notifiedDisconnect = false

    public init?(
        url: String,
        keepaliveInterval: TimeInterval = StreamTimingConstants.rtspKeepaliveSeconds,
        callbacks: Callbacks
    ) {
        guard let parsed = URL(string: url),
              let host = parsed.host,
              let port = parsed.port,
              port > 0, port <= Int(UInt16.max) else {
            return nil
        }
        self.streamURL = url
        self.host = host
        self.port = UInt16(port)
        self.keepaliveInterval = keepaliveInterval
        self.callbacks = callbacks
    }

    public func start() {
        queue.async { [weak self] in
            self?.startOnQueue()
        }
    }

    public func stop() {
        queue.async { [weak self] in
            self?.stopOnQueue(sendTeardown: true, notifyError: nil, notify: false)
        }
    }

    private func startOnQueue() {
        guard stage == .connecting else { return }
        guard let nwPort = NWEndpoint.Port(rawValue: port) else {
            stopOnQueue(sendTeardown: false, notifyError: RTSPClientError.invalidURL, notify: true)
            return
        }

        let tcpOptions = NWProtocolTCP.Options()
        tcpOptions.noDelay = true
        tcpOptions.connectionTimeout = 5
        let params = NWParameters(tls: nil, tcp: tcpOptions)

        let conn = NWConnection(host: NWEndpoint.Host(host), port: nwPort, using: params)
        self.connection = conn

        conn.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready:
                self.sendDescribe()
                self.receiveNext()
            case .failed(let error):
                self.stopOnQueue(sendTeardown: false, notifyError: error, notify: true)
            case .cancelled:
                self.stopOnQueue(sendTeardown: false, notifyError: nil, notify: false)
            default:
                break
            }
        }

        conn.start(queue: queue)
    }

    private func receiveNext() {
        guard stage != .stopped, let conn = connection else { return }
        conn.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, isComplete, error in
            guard let self, self.stage != .stopped else { return }
            if let data, !data.isEmpty {
                let messages = self.demuxer.append(data)
                for msg in messages {
                    self.handle(message: msg)
                    if self.stage == .stopped { return }
                }
            }
            if let error {
                self.stopOnQueue(sendTeardown: false, notifyError: error, notify: true)
                return
            }
            if isComplete {
                self.stopOnQueue(sendTeardown: false, notifyError: RTSPClientError.connectionClosed, notify: true)
                return
            }
            self.receiveNext()
        }
    }

    private func handle(message: RTSPStreamMessage) {
        switch message {
        case .interleaved(let channel, let payload):
            guard stage == .playing else { return }
            guard let packet = RTPPacket.parse(payload) else { return }
            if channel == videoChannel {
                callbacks.onVideoRTP(packet)
            } else if channel == audioChannel {
                callbacks.onAudioRTP(packet)
            }

        case .response(let response):
            handleResponse(response)
        }
    }

    private func handleResponse(_ response: RTSPResponse) {
        switch stage {
        case .describeSent:
            guard response.statusCode == 200 else {
                stopOnQueue(sendTeardown: false, notifyError: RTSPClientError.unexpectedStatus(response.statusCode), notify: true)
                return
            }
            let base = response.headers["content-base"] ?? streamURL
            let parsed = SDPDescription.parse(response.body, baseURL: base)
            sdp = parsed
            callbacks.onSDP(parsed)
            sendSetupVideo(controlURL: parsed.videoControlURL)

        case .setupVideoSent:
            guard response.statusCode == 200 else {
                stopOnQueue(sendTeardown: false, notifyError: RTSPClientError.unexpectedStatus(response.statusCode), notify: true)
                return
            }
            if let sid = response.sessionID {
                sessionID = sid
            }
            if let ch = response.interleavedRTPChannel {
                videoChannel = ch
            }
            let audioURL = sdp?.audioControlURL ?? "\(streamURL)/audio"
            sendSetupAudio(controlURL: audioURL)

        case .setupAudioSent:
            guard response.statusCode == 200 else {
                stopOnQueue(sendTeardown: false, notifyError: RTSPClientError.unexpectedStatus(response.statusCode), notify: true)
                return
            }
            if let sid = response.sessionID {
                sessionID = sid
            }
            if let ch = response.interleavedRTPChannel {
                audioChannel = ch
            }
            sendPlay()

        case .playSent:
            guard response.statusCode == 200 else {
                stopOnQueue(sendTeardown: false, notifyError: RTSPClientError.unexpectedStatus(response.statusCode), notify: true)
                return
            }
            stage = .playing
            startKeepaliveTimer()

        case .playing:
            // Keepalive OPTIONS response.
            break

        case .connecting, .stopped:
            break
        }
    }

    private func sendDescribe() {
        stage = .describeSent
        sendRequest(method: "DESCRIBE", url: streamURL, headers: [
            ("Accept", "application/sdp"),
            ("User-Agent", "Mooncub/1.0"),
        ])
    }

    private func sendSetupVideo(controlURL: String) {
        stage = .setupVideoSent
        sendRequest(method: "SETUP", url: controlURL, headers: [
            ("Transport", "RTP/AVP/TCP;unicast;interleaved=0-1"),
            ("User-Agent", "Mooncub/1.0"),
        ])
    }

    private func sendSetupAudio(controlURL: String) {
        stage = .setupAudioSent
        var headers: [(String, String)] = [
            ("Transport", "RTP/AVP/TCP;unicast;interleaved=2-3"),
            ("User-Agent", "Mooncub/1.0"),
        ]
        if let sessionID {
            headers.append(("Session", sessionID))
        }
        sendRequest(method: "SETUP", url: controlURL, headers: headers)
    }

    private func sendPlay() {
        stage = .playSent
        var headers: [(String, String)] = [
            ("Range", "npt=0.000-"),
            ("User-Agent", "Mooncub/1.0"),
        ]
        if let sessionID {
            headers.append(("Session", sessionID))
        }
        sendRequest(method: "PLAY", url: streamURL, headers: headers)
    }

    private func sendKeepaliveOptions() {
        guard stage == .playing else { return }
        var headers: [(String, String)] = [("User-Agent", "Mooncub/1.0")]
        if let sessionID {
            headers.append(("Session", sessionID))
        }
        sendRequest(method: "OPTIONS", url: streamURL, headers: headers)
    }

    private func sendRequest(method: String, url: String, headers: [(String, String)]) {
        guard let conn = connection else { return }
        cseq += 1
        var lines = ["\(method) \(url) RTSP/1.0", "CSeq: \(cseq)"]
        for (key, value) in headers {
            lines.append("\(key): \(value)")
        }
        lines.append("")
        lines.append("")
        let data = Data(lines.joined(separator: "\r\n").utf8)
        conn.send(content: data, completion: .contentProcessed { [weak self] error in
            if let error, let self, self.stage != .stopped {
                self.stopOnQueue(sendTeardown: false, notifyError: error, notify: true)
            }
        })
    }

    private func startKeepaliveTimer() {
        keepaliveTimer?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: queue)
        let intervalNS = max(1, Int(keepaliveInterval * 1_000_000_000))
        timer.schedule(deadline: .now() + .nanoseconds(intervalNS), repeating: .nanoseconds(intervalNS))
        timer.setEventHandler { [weak self] in
            self?.sendKeepaliveOptions()
        }
        timer.resume()
        keepaliveTimer = timer
    }

    private func stopOnQueue(sendTeardown: Bool, notifyError: Error?, notify: Bool) {
        let wasStopped = (stage == .stopped)
        stage = .stopped
        keepaliveTimer?.cancel()
        keepaliveTimer = nil

        if sendTeardown, !wasStopped, let sessionID, let conn = connection {
            cseq += 1
            let req = "TEARDOWN \(streamURL) RTSP/1.0\r\nCSeq: \(cseq)\r\nSession: \(sessionID)\r\n\r\n"
            conn.send(content: Data(req.utf8), completion: .contentProcessed { _ in
                conn.cancel()
            })
        } else {
            connection?.cancel()
        }
        connection = nil

        if notify && !notifiedDisconnect {
            notifiedDisconnect = true
            callbacks.onDisconnect(notifyError)
        }
    }
}
