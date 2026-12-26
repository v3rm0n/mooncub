import CryptoKit
import Foundation
import Security

public struct TuyaAPIError: Error, LocalizedError, Equatable, Sendable {
    public let code: String
    public let message: String

    public init(code: String, message: String) {
        self.code = code
        self.message = message
    }

    public var errorDescription: String? {
        "Account service returned \(code). Check your details and retry."
    }
}

public enum TuyaClientError: Error, LocalizedError, Equatable, Sendable {
    case countryMismatch
    case noCameras
    case invalidPublicKey
    case encryptionFailed
    case invalidResponse
    case networkFailure

    public var errorDescription: String? {
        switch self {
        case .countryMismatch:
            return "Check that the country matches your Baby Monitor+ account."
        case .noCameras:
            return "No cameras appeared in this Baby Monitor+ account."
        case .invalidPublicKey, .encryptionFailed, .invalidResponse, .networkFailure:
            return "Could not reach the account service. Check the connection and retry."
        }
    }
}

public struct TuyaLoginChallenge: Sendable, Equatable {
    public let apiHost: String
    public let callingCode: String
    public let deviceID: String

    public init(apiHost: String, callingCode: String, deviceID: String) {
        self.apiHost = apiHost
        self.callingCode = callingCode
        self.deviceID = deviceID
    }
}

/// Cryptographic signing and RSA encryption helpers for the Tuya Mobile SDK protocol.
public enum TuyaSigning {
    public static let signParamWhitelist: Set<String> = [
        "a", "v", "lat", "lon", "lang", "deviceId", "appVersion", "ttid",
        "isH5", "h5Token", "os", "clientId", "postData", "time", "requestId",
        "et", "n4h5", "sid", "chKey", "sp",
    ]

    public static func md5Hex(_ string: String) -> String {
        let digest = Insecure.MD5.hash(data: Data(string.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    public static func swapMD5(_ hex: String) -> String {
        let chars = Array(hex)
        guard chars.count == 32 else { return hex }
        return String(chars[8..<16] + chars[0..<8] + chars[24..<32] + chars[16..<24])
    }

    public static func sign(
        params: [String: String],
        signingKey: String = TuyaConstants.signingKey
    ) -> String {
        var filtered: [String: String] = [:]
        for (key, value) in params where signParamWhitelist.contains(key) && !value.isEmpty {
            filtered[key] = value
        }
        if let postData = filtered["postData"], !postData.isEmpty {
            filtered["postData"] = swapMD5(md5Hex(postData))
        }
        let paramString = filtered.keys.sorted()
            .map { "\($0)=\(filtered[$0]!)" }
            .joined(separator: "||")

        let key = SymmetricKey(data: Data(signingKey.utf8))
        let mac = HMAC<SHA256>.authenticationCode(for: Data(paramString.utf8), using: key)
        return mac.map { String(format: "%02x", $0) }.joined()
    }

    public static func newDeviceID() -> String {
        UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
    }

    /// Encrypts the lowercase MD5 hex of `password` with the server's RSA public key using PKCS#1 v1.5.
    public static func encryptPassword(_ password: String, publicKeyBase64: String) throws -> String {
        let cleaned = publicKeyBase64
            .replacingOccurrences(of: "-----BEGIN PUBLIC KEY-----", with: "")
            .replacingOccurrences(of: "-----END PUBLIC KEY-----", with: "")
            .replacingOccurrences(of: "-----BEGIN RSA PUBLIC KEY-----", with: "")
            .replacingOccurrences(of: "-----END RSA PUBLIC KEY-----", with: "")
            .components(separatedBy: .whitespacesAndNewlines)
            .joined()

        guard let derData = Data(base64Encoded: cleaned), !derData.isEmpty else {
            throw TuyaClientError.invalidPublicKey
        }

        let secKey = try makeRSAPublicKey(fromDER: derData)
        let md5Pass = Data(md5Hex(password).utf8)

        var cfError: Unmanaged<CFError>?
        guard let encrypted = SecKeyCreateEncryptedData(
            secKey,
            .rsaEncryptionPKCS1,
            md5Pass as CFData,
            &cfError
        ) as Data? else {
            throw TuyaClientError.encryptionFailed
        }

        return encrypted.map { String(format: "%02x", $0) }.joined()
    }

    private static func makeRSAPublicKey(fromDER der: Data) throws -> SecKey {
        let attributes: [String: Any] = [
            kSecAttrKeyType as String: kSecAttrKeyTypeRSA,
            kSecAttrKeyClass as String: kSecAttrKeyClassPublic,
        ]
        var cfError: Unmanaged<CFError>?
        if let key = SecKeyCreateWithData(der as CFData, attributes as CFDictionary, &cfError) {
            return key
        }
        // Fallback: unwrap X.509 SubjectPublicKeyInfo into raw PKCS#1 RSAPublicKey bytes.
        if let pkcs1 = stripSubjectPublicKeyInfoHeader(der),
           let key = SecKeyCreateWithData(pkcs1 as CFData, attributes as CFDictionary, &cfError) {
            return key
        }
        throw TuyaClientError.invalidPublicKey
    }

    /// Strips an X.509 SubjectPublicKeyInfo ASN.1 wrapper to yield the inner PKCS#1 RSAPublicKey DER.
    public static func stripSubjectPublicKeyInfoHeader(_ der: Data) -> Data? {
        let bytes = [UInt8](der)
        var index = 0

        func readTagAndLength() -> (tag: UInt8, length: Int)? {
            guard index < bytes.count else { return nil }
            let tag = bytes[index]
            index += 1
            guard index < bytes.count else { return nil }
            let first = bytes[index]
            index += 1
            if first & 0x80 == 0 {
                return (tag, Int(first))
            }
            let count = Int(first & 0x7F)
            guard count > 0, count <= 4, index + count <= bytes.count else { return nil }
            var length = 0
            for _ in 0..<count {
                length = (length << 8) | Int(bytes[index])
                index += 1
            }
            return (tag, length)
        }

        // Outer SEQUENCE
        guard let outer = readTagAndLength(), outer.tag == 0x30 else { return nil }
        // AlgorithmIdentifier SEQUENCE (skip)
        guard let alg = readTagAndLength(), alg.tag == 0x30, index + alg.length <= bytes.count else {
            return nil
        }
        index += alg.length
        // BIT STRING containing unused-bits byte (0x00) + RSAPublicKey SEQUENCE
        guard let bitString = readTagAndLength(), bitString.tag == 0x03,
              bitString.length > 1, index + bitString.length <= bytes.count,
              bytes[index] == 0x00 else {
            return nil
        }
        let keyStart = index + 1
        let keyEnd = index + bitString.length
        return Data(bytes[keyStart..<keyEnd])
    }

    public static func formURLEncode(_ params: [String: String]) -> Data {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        let encoded = params.keys.sorted().map { key -> String in
            let k = key.addingPercentEncoding(withAllowedCharacters: allowed) ?? key
            let v = (params[key] ?? "").addingPercentEncoding(withAllowedCharacters: allowed) ?? ""
            return "\(k)=\(v)"
        }.joined(separator: "&")
        return Data(encoded.utf8)
    }
}

public protocol TuyaHTTPTransport: Sendable {
    func postForm(url: URL, params: [String: String], timeout: TimeInterval) async throws -> Data
}

public struct URLSessionTuyaTransport: TuyaHTTPTransport {
    private let session: URLSession

    public init(session: URLSession? = nil) {
        if let session {
            self.session = session
        } else {
            let config = URLSessionConfiguration.ephemeral
            config.timeoutIntervalForRequest = 20
            config.timeoutIntervalForResource = 20
            self.session = URLSession(configuration: config)
        }
    }

    public func postForm(url: URL, params: [String: String], timeout: TimeInterval) async throws -> Data {
        var request = URLRequest(url: url, timeoutInterval: timeout)
        request.httpMethod = "POST"
        request.setValue("Thing-UA=APP/Android/1.8.0/SDK/6.7.0", forHTTPHeaderField: "User-Agent")
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.httpBody = TuyaSigning.formURLEncode(params)

        let (data, _) = try await session.data(for: request)
        return data
    }
}

/// Async Tuya Mobile SDK client for Philips Avent Baby Monitor+ login, discovery, and temperature polling.
public final class TuyaAPIClient: Sendable {
    private let transport: any TuyaHTTPTransport
    private let nowProvider: @Sendable () -> TimeInterval

    public init(
        transport: any TuyaHTTPTransport = URLSessionTuyaTransport(),
        nowProvider: @escaping @Sendable () -> TimeInterval = { Date().timeIntervalSince1970 }
    ) {
        self.transport = transport
        self.nowProvider = nowProvider
    }

    // MARK: - High-Level Account Operations

    public func requestCode(
        email: String,
        password: String,
        country: String
    ) async throws -> TuyaLoginChallenge {
        for candidate in TuyaRegionRouter.loginCandidates(country: country) {
            let host = TuyaRegionRouter.apiHost(forDataCenter: candidate.dataCenter)
            let deviceID = TuyaSigning.newDeviceID()
            let apiURL = TuyaRegionRouter.apiURL(forHost: host)

            do {
                do {
                    _ = try await submitLoginPassword(
                        apiURL: apiURL,
                        callingCode: candidate.callingCode,
                        deviceID: deviceID,
                        email: email,
                        password: password,
                        mfaCode: ""
                    )
                } catch let error as TuyaAPIError {
                    if error.code != "MFA_NEED_SEND_CODE" {
                        throw error
                    }
                }

                _ = try await submitTriggerMFA(
                    apiURL: apiURL,
                    callingCode: candidate.callingCode,
                    deviceID: deviceID,
                    email: email,
                    password: password
                )
                return TuyaLoginChallenge(apiHost: host, callingCode: candidate.callingCode, deviceID: deviceID)
            } catch let error as TuyaAPIError {
                if !TuyaRegionRouter.isWrongDataCenter(error.code) {
                    throw error
                }
            }
        }
        throw TuyaClientError.countryMismatch
    }

    public func verify(
        email: String,
        password: String,
        code: String,
        challenge: TuyaLoginChallenge
    ) async throws -> BridgeConfig {
        let initialURL = TuyaRegionRouter.apiURL(forHost: challenge.apiHost)
        let result = try await submitLoginPassword(
            apiURL: initialURL,
            callingCode: challenge.callingCode,
            deviceID: challenge.deviceID,
            email: email,
            password: password,
            mfaCode: code
        )

        guard let sid = result["sid"] as? String, !sid.isEmpty,
              let uid = result["uid"] as? String else {
            throw TuyaClientError.invalidResponse
        }

        let domainHosts = TuyaRegionRouter.hostsFromDomain(result["domain"] as? [String: Any])
        let resolvedHost = domainHosts["api_host"] ?? challenge.apiHost
        let resolvedURL = TuyaRegionRouter.apiURL(forHost: resolvedHost)

        let rawCameras = await discoverCameras(
            apiURL: resolvedURL,
            sid: sid,
            callingCode: challenge.callingCode,
            deviceID: challenge.deviceID
        )

        let cameras = rawCameras
            .map(BridgeCamera.fromDiscoveryDict)
            .filter { !$0.cameraID.isEmpty }

        guard !cameras.isEmpty else {
            throw TuyaClientError.noCameras
        }

        return BridgeConfig(
            signingKey: TuyaConstants.signingKey,
            sid: sid,
            ecode: result["ecode"] as? String ?? "",
            partner: result["partnerIdentity"] as? String ?? "",
            appKey: TuyaConstants.appKey,
            deviceID: challenge.deviceID,
            packageName: TuyaConstants.packageName,
            apiHost: resolvedHost,
            talkback: false,
            uid: uid,
            lanStreaming: false,
            bridgePort: 0,
            cameras: cameras
        )
    }

    public func readTemperature(config: BridgeConfig, cameraID: String) async throws -> Double? {
        let apiURL = TuyaRegionRouter.apiURL(forHost: config.apiHost)
        let result = try await call(
            apiURL: apiURL,
            action: "tuya.m.device.get",
            version: "1.0",
            sid: config.sid,
            deviceID: config.deviceID,
            postData: ["devId": cameraID],
            timeout: 5
        )
        guard let device = result as? [String: Any],
              let dps = device["dps"] as? [String: Any],
              let raw = dps[TuyaConstants.dpsTemperature] else {
            return nil
        }
        // Mirror Python's `type(raw) is int` (exclude Bool).
        if let number = raw as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() {
            let intValue = number.intValue
            if number.doubleValue == Double(intValue) {
                return Double(intValue) / 100.0
            }
        }
        return nil
    }

    public static func userFacingErrorMessage(for error: Error) -> String {
        if let clientError = error as? TuyaClientError, let desc = clientError.errorDescription {
            return desc
        }
        if let apiError = error as? TuyaAPIError, let desc = apiError.errorDescription {
            return desc
        }
        return "Could not reach the account service. Check the connection and retry."
    }

    // MARK: - Low-Level Tuya Calls

    private func submitLoginPassword(
        apiURL: URL,
        callingCode: String,
        deviceID: String,
        email: String,
        password: String,
        mfaCode: String
    ) async throws -> [String: Any] {
        let challenge = try await getRSAToken(
            apiURL: apiURL,
            callingCode: callingCode,
            deviceID: deviceID,
            email: email
        )
        guard let pbKey = challenge["pbKey"] as? String,
              let token = challenge["token"] as? String else {
            throw TuyaClientError.invalidResponse
        }
        let encrypted = try TuyaSigning.encryptPassword(password, publicKeyBase64: pbKey)
        let optionsJSON = try encodeJSONString(["group": 1, "mfaCode": mfaCode])
        let result = try await call(
            apiURL: apiURL,
            action: "thing.m.user.email.password.login",
            version: "3.0",
            sid: "",
            deviceID: deviceID,
            postData: [
                "countryCode": callingCode,
                "email": email,
                "passwd": encrypted,
                "token": token,
                "ifencrypt": 1,
                "options": optionsJSON,
            ]
        )
        guard let dict = result as? [String: Any] else {
            throw TuyaClientError.invalidResponse
        }
        return dict
    }

    private func submitTriggerMFA(
        apiURL: URL,
        callingCode: String,
        deviceID: String,
        email: String,
        password: String
    ) async throws -> Any? {
        let challenge = try await getRSAToken(
            apiURL: apiURL,
            callingCode: callingCode,
            deviceID: deviceID,
            email: email
        )
        guard let pbKey = challenge["pbKey"] as? String,
              let token = challenge["token"] as? String else {
            throw TuyaClientError.invalidResponse
        }
        let encrypted = try TuyaSigning.encryptPassword(password, publicKeyBase64: pbKey)
        let optionsJSON = try encodeJSONString(["group": 1, "mfaCode": "null"])
        return try await call(
            apiURL: apiURL,
            action: "thing.m.user.username.mfa.code.get",
            version: "1.0",
            sid: "",
            deviceID: deviceID,
            postData: [
                "countryCode": callingCode,
                "username": email,
                "passwd": encrypted,
                "token": token,
                "ifencrypt": 1,
                "options": optionsJSON,
            ]
        )
    }

    private func getRSAToken(
        apiURL: URL,
        callingCode: String,
        deviceID: String,
        email: String
    ) async throws -> [String: Any] {
        let result = try await call(
            apiURL: apiURL,
            action: "thing.m.user.username.token.get",
            version: "2.0",
            sid: "",
            deviceID: deviceID,
            postData: [
                "countryCode": callingCode,
                "username": email,
                "isUid": false,
            ]
        )
        guard let dict = result as? [String: Any] else {
            throw TuyaClientError.invalidResponse
        }
        return dict
    }

    private func discoverCameras(
        apiURL: URL,
        sid: String,
        callingCode: String,
        deviceID: String
    ) async -> [[String: Any]] {
        var cameras = await discoverOwnedCameras(apiURL: apiURL, sid: sid, deviceID: deviceID)
        var seenIDs = Set(cameras.compactMap { extractDeviceID($0) })
        for shared in await discoverSharedCameras(apiURL: apiURL, sid: sid, deviceID: deviceID) {
            if let id = extractDeviceID(shared), !seenIDs.contains(id) {
                seenIDs.insert(id)
                cameras.append(shared)
            }
        }
        return cameras
    }

    private func discoverSharedCameras(
        apiURL: URL,
        sid: String,
        deviceID: String
    ) async -> [[String: Any]] {
        guard let result = try? await call(
            apiURL: apiURL,
            action: "tuya.m.my.shared.device.list",
            version: "1.0",
            sid: sid,
            deviceID: deviceID
        ) as? [[String: Any]] else {
            return []
        }
        var found: [[String: Any]] = []
        var seen = Set<String>()
        for dev in result {
            if let id = dev["devId"] as? String, !id.isEmpty, !seen.contains(id) {
                seen.insert(id)
                found.append(dev)
            }
        }
        return found
    }

    private func discoverOwnedCameras(
        apiURL: URL,
        sid: String,
        deviceID: String
    ) async -> [[String: Any]] {
        var cameras: [[String: Any]] = []
        var seen = Set<String>()

        let homes = (try? await call(
            apiURL: apiURL,
            action: "m.life.home.space.list",
            version: "1.0",
            sid: sid,
            deviceID: deviceID
        ) as? [[String: Any]]) ?? []

        for home in homes {
            let gid = stringID(home["gid"])
            guard !gid.isEmpty else { continue }

            // Strategy 1: room-based discovery
            for version in ["2.0", "1.0"] {
                if let rooms = try? await call(
                    apiURL: apiURL,
                    action: "tuya.m.location.get",
                    version: version,
                    sid: sid,
                    deviceID: deviceID,
                    postData: ["gid": gid],
                    extraParams: ["gid": gid]
                ) as? [[String: Any]] {
                    for room in rooms {
                        for dev in (room["deviceList"] as? [[String: Any]]) ?? [] {
                            if let id = extractDeviceID(dev), !seen.contains(id) {
                                seen.insert(id)
                                cameras.append(dev)
                            }
                        }
                    }
                    if !cameras.isEmpty { break }
                }
            }

            // Strategy 2: group device list per home
            if cameras.isEmpty {
                if let list = try? await call(
                    apiURL: apiURL,
                    action: "tuya.m.my.group.device.list",
                    version: "1.0",
                    sid: sid,
                    deviceID: deviceID,
                    extraParams: ["gid": gid]
                ) as? [[String: Any]] {
                    for dev in list {
                        if let id = extractDeviceID(dev), !seen.contains(id) {
                            seen.insert(id)
                            cameras.append(dev)
                        }
                    }
                }
            }
        }

        if !cameras.isEmpty { return cameras }

        // Strategy 3: relation list
        for home in homes {
            let gid = stringID(home["gid"])
            guard !gid.isEmpty else { continue }
            if let list = try? await call(
                apiURL: apiURL,
                action: "tuya.m.my.group.device.relation.list",
                version: "1.0",
                sid: sid,
                deviceID: deviceID,
                extraParams: ["gid": gid]
            ) as? [[String: Any]] {
                for dev in list {
                    if let id = extractDeviceID(dev), !seen.contains(id) {
                        seen.insert(id)
                        cameras.append(dev)
                    }
                }
            }
        }

        if !cameras.isEmpty { return cameras }

        // Strategy 4: flat device list
        if let list = try? await call(
            apiURL: apiURL,
            action: "tuya.m.device.list.get",
            version: "1.0",
            sid: sid,
            deviceID: deviceID
        ) as? [[String: Any]] {
            for dev in list {
                if let id = extractDeviceID(dev), !seen.contains(id) {
                    seen.insert(id)
                    cameras.append(dev)
                }
            }
        }

        return cameras
    }

    private func extractDeviceID(_ dict: [String: Any]) -> String? {
        if let id = dict["devId"] as? String, !id.isEmpty { return id }
        if let id = dict["deviceId"] as? String, !id.isEmpty { return id }
        if let id = dict["id"] as? String, !id.isEmpty { return id }
        return nil
    }

    private func stringID(_ value: Any?) -> String {
        if let str = value as? String { return str }
        if let num = value as? NSNumber { return num.stringValue }
        return ""
    }

    public func buildParams(
        action: String,
        version: String = "1.0",
        sid: String,
        deviceID: String,
        postData: Any? = nil
    ) throws -> [String: String] {
        var params: [String: String] = [
            "a": action,
            "v": version,
            "time": String(Int(nowProvider())),
            "appVersion": "1.8.0",
            "appRnVersion": "5.92",
            "channel": "oem",
            "chKey": TuyaConstants.chKey,
            "clientId": TuyaConstants.appKey,
            "cp": "gzip",
            "deviceCoreVersion": "6.7.0",
            "deviceId": deviceID,
            "et": "0.0.1",
            "nd": "1",
            "lang": "en_US",
            "os": "Android",
            "osSystem": "14",
            "platform": "ha_integration",
            "requestId": UUID().uuidString.lowercased(),
            "sdkVersion": "6.7.0",
            "sid": sid,
            "timeZoneId": "Europe/Rome",
            "ttid": "sdk_international@\(TuyaConstants.appKey)",
        ]
        if let postData {
            if let str = postData as? String {
                params["postData"] = str
            } else {
                params["postData"] = try encodeJSONString(postData)
            }
        }
        params["sign"] = TuyaSigning.sign(params: params)
        return params
    }

    private func call(
        apiURL: URL,
        action: String,
        version: String,
        sid: String,
        deviceID: String,
        postData: Any? = nil,
        extraParams: [String: String]? = nil,
        timeout: TimeInterval = 20
    ) async throws -> Any? {
        var params = try buildParams(
            action: action,
            version: version,
            sid: sid,
            deviceID: deviceID,
            postData: postData
        )
        if let extraParams {
            for (k, v) in extraParams {
                params[k] = v
            }
        }
        let data = try await transport.postForm(url: apiURL, params: params, timeout: timeout)
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw TuyaClientError.invalidResponse
        }
        let success = (object["success"] as? Bool) ?? false
        guard success else {
            let code = object["errorCode"] as? String ?? "UNKNOWN"
            let message = object["errorMsg"] as? String ?? "Unknown error"
            throw TuyaAPIError(code: code, message: message)
        }
        return object["result"]
    }

    private func encodeJSONString(_ object: Any) throws -> String {
        let data = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
        guard let string = String(data: data, encoding: .utf8) else {
            throw TuyaClientError.invalidResponse
        }
        return string
    }
}
