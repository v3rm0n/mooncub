import Foundation

public enum TuyaConstants {
    public static let signingKey =
        "com.philips.ph.babymonitorplus"
        + "_D2:D6:95:A1:1D:1B:84:F9:25:A9:45:6E:27:F4:45:E9:FD:87:C3:74"
        + ":63:AA:8A:34:32:A6:6A:23:3B:0F:D5:0F"
        + "_8n459nxk9g98gqgcwrpk3csv97uuwajm"
        + "_a3nfht4ufwfw9cmkspaftv4x89cx58qx"
    public static let appKey = "wx3at9qprkhskvkcsyhm"
    public static let packageName = "com.philips.ph.babymonitorplus"
    public static let chKey = "071d81fa"
    public static let defaultAPIURL = "https://a1.tuyaeu.com/api.json"
    public static let defaultCountryCode = "39"
    public static let dpsTemperature = "207"
}

/// Canonical camera entry matching `avent-webrtc-bridge`'s `cmd/addon/addon.go`.
public struct BridgeCamera: Codable, Sendable, Equatable, Identifiable {
    public var cameraID: String
    public var cameraName: String
    public var productID: String
    public var localKey: String
    public var p2pPassword: String
    public var lanIP: String
    public var lanProtocol: String

    public var id: String { cameraID }

    enum CodingKeys: String, CodingKey {
        case cameraID = "camera_id"
        case cameraName = "camera_name"
        case productID = "product_id"
        case localKey = "local_key"
        case p2pPassword = "p2p_password"
        case lanIP = "lan_ip"
        case lanProtocol = "lan_protocol"
    }

    public init(
        cameraID: String,
        cameraName: String = "camera",
        productID: String = "",
        localKey: String = "",
        p2pPassword: String = "",
        lanIP: String = "",
        lanProtocol: String = ""
    ) {
        self.cameraID = cameraID
        self.cameraName = cameraName
        self.productID = productID
        self.localKey = localKey
        self.p2pPassword = p2pPassword
        self.lanIP = lanIP
        self.lanProtocol = lanProtocol
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.cameraID = try container.decodeIfPresent(String.self, forKey: .cameraID) ?? ""
        self.cameraName = try container.decodeIfPresent(String.self, forKey: .cameraName) ?? "camera"
        self.productID = try container.decodeIfPresent(String.self, forKey: .productID) ?? ""
        self.localKey = try container.decodeIfPresent(String.self, forKey: .localKey) ?? ""
        self.p2pPassword = try container.decodeIfPresent(String.self, forKey: .p2pPassword) ?? ""
        self.lanIP = try container.decodeIfPresent(String.self, forKey: .lanIP) ?? ""
        self.lanProtocol = try container.decodeIfPresent(String.self, forKey: .lanProtocol) ?? ""
    }

    public static func fromDiscoveryDict(_ dict: [String: Any]) -> BridgeCamera {
        let id = (dict["deviceId"] as? String)
            ?? (dict["devId"] as? String)
            ?? (dict["id"] as? String)
            ?? ""
        let name = (dict["deviceName"] as? String)
            ?? (dict["name"] as? String)
            ?? "camera"
        let productID = (dict["productId"] as? String)
            ?? (dict["product_id"] as? String)
            ?? (dict["productKey"] as? String)
            ?? ""
        return BridgeCamera(cameraID: id, cameraName: name, productID: productID)
    }
}

/// Canonical bridge configuration persisted in Keychain and piped to `bridge --config /dev/stdin`.
public struct BridgeConfig: Codable, Sendable, Equatable {
    public var signingKey: String
    public var sid: String
    public var ecode: String
    public var partner: String
    public var appKey: String
    public var deviceID: String
    public var packageName: String
    public var apiHost: String
    public var talkback: Bool
    public var uid: String
    public var lanStreaming: Bool
    public var bridgePort: Int
    public var cameras: [BridgeCamera]

    enum CodingKeys: String, CodingKey {
        case signingKey = "signing_key"
        case sid
        case ecode
        case partner
        case appKey = "app_key"
        case deviceID = "device_id"
        case packageName = "package_name"
        case apiHost = "api_host"
        case talkback
        case uid
        case lanStreaming = "lan_streaming"
        case bridgePort = "bridge_port"
        case cameras
    }

    public init(
        signingKey: String = TuyaConstants.signingKey,
        sid: String,
        ecode: String = "",
        partner: String = "",
        appKey: String = TuyaConstants.appKey,
        deviceID: String,
        packageName: String = TuyaConstants.packageName,
        apiHost: String,
        talkback: Bool = false,
        uid: String = "",
        lanStreaming: Bool = false,
        bridgePort: Int = 0,
        cameras: [BridgeCamera]
    ) {
        self.signingKey = signingKey
        self.sid = sid
        self.ecode = ecode
        self.partner = partner
        self.appKey = appKey
        self.deviceID = deviceID
        self.packageName = packageName
        self.apiHost = apiHost
        self.talkback = talkback
        self.uid = uid
        self.lanStreaming = lanStreaming
        self.bridgePort = bridgePort
        self.cameras = cameras
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.signingKey = try container.decodeIfPresent(String.self, forKey: .signingKey) ?? TuyaConstants.signingKey
        self.sid = try container.decodeIfPresent(String.self, forKey: .sid) ?? ""
        self.ecode = try container.decodeIfPresent(String.self, forKey: .ecode) ?? ""
        self.partner = try container.decodeIfPresent(String.self, forKey: .partner) ?? ""
        self.appKey = try container.decodeIfPresent(String.self, forKey: .appKey) ?? TuyaConstants.appKey
        self.deviceID = try container.decodeIfPresent(String.self, forKey: .deviceID) ?? ""
        self.packageName = try container.decodeIfPresent(String.self, forKey: .packageName) ?? TuyaConstants.packageName
        self.apiHost = try container.decodeIfPresent(String.self, forKey: .apiHost) ?? TuyaRegionRouter.apiHost(forDataCenter: TuyaRegionRouter.defaultDataCenter)
        self.talkback = try container.decodeIfPresent(Bool.self, forKey: .talkback) ?? false
        self.uid = try container.decodeIfPresent(String.self, forKey: .uid) ?? ""
        self.lanStreaming = try container.decodeIfPresent(Bool.self, forKey: .lanStreaming) ?? false
        self.bridgePort = try container.decodeIfPresent(Int.self, forKey: .bridgePort) ?? 0
        self.cameras = try container.decodeIfPresent([BridgeCamera].self, forKey: .cameras) ?? []
    }

    /// Returns a copy configured for launching `bridge` for a single camera on `port`.
    public func forBridgeLaunch(camera: BridgeCamera, port: Int) -> BridgeConfig {
        var monitorCamera = camera
        monitorCamera.cameraName = "monitor"
        var copy = self
        copy.cameras = [monitorCamera]
        copy.bridgePort = port
        copy.lanStreaming = false
        return copy
    }
}

/// Redacts sensitive keys from debug payloads before logging.
public enum SecretRedactor {
    public static let redacted = "**REDACTED**"

    public static let secretKeys: Set<String> = [
        "sid", "ecode", "uid", "partner", "partneridentity", "partner_identity",
        "password", "passwd", "email", "username", "mobile", "phone",
        "token", "access_token", "refresh_token", "sessionid", "session_id",
        "localkey", "local_key", "p2p_password", "lan_ip", "psk", "secret", "devkey", "dev_key",
        "lat", "lon", "lng", "latitude", "longitude", "ip",
        "mac",
    ]

    public static func redact(_ value: Any) -> Any {
        if let dict = value as? [String: Any] {
            var output: [String: Any] = [:]
            output.reserveCapacity(dict.count)
            for (key, item) in dict {
                if secretKeys.contains(key.lowercased()) {
                    output[key] = redacted
                } else {
                    output[key] = redact(item)
                }
            }
            return output
        }
        if let array = value as? [Any] {
            return array.map(redact)
        }
        return value
    }
}
