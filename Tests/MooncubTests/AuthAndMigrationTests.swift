import Foundation
import Security
import XCTest
@testable import MooncubCore

private final class MockTuyaTransport: TuyaHTTPTransport, @unchecked Sendable {
    struct RequestRecord {
        let url: URL
        let params: [String: String]
    }

    private let lock = NSLock()
    private var _requests: [RequestRecord] = []
    private let handler: (URL, [String: String]) throws -> [String: Any]

    var requests: [RequestRecord] {
        lock.lock()
        defer { lock.unlock() }
        return _requests
    }

    init(handler: @escaping (URL, [String: String]) throws -> [String: Any]) {
        self.handler = handler
    }

    func postForm(url: URL, params: [String: String], timeout: TimeInterval) async throws -> Data {
        lock.withLock {
            _requests.append(RequestRecord(url: url, params: params))
        }
        let obj = try handler(url, params)
        return try JSONSerialization.data(withJSONObject: obj)
    }
}

final class AuthAndMigrationTests: XCTestCase {
    func testTuyaMD5SwapAndHMACSignature() {
        XCTAssertEqual(
            TuyaSigning.swapMD5("0123456789abcdef0011223344556677"),
            "89abcdef012345674455667700112233"
        )
        XCTAssertEqual(TuyaSigning.swapMD5("short"), "short")

        let params: [String: String] = [
            "a": "tuya.m.device.get",
            "v": "1.0",
            "time": "1700000000",
            "clientId": TuyaConstants.appKey,
            "deviceId": "0123456789abcdef0123456789abcdef",
            "postData": "{\"devId\":\"cam123\"}",
            "ignoredExtra": "should_not_affect_signature",
            "sid": "",
        ]
        let sig1 = TuyaSigning.sign(params: params, signingKey: "test-key")
        let sig2 = TuyaSigning.sign(params: params.filter { $0.key != "ignoredExtra" && $0.key != "sid" }, signingKey: "test-key")
        XCTAssertEqual(sig1, sig2)
        XCTAssertEqual(sig1.count, 64)

        // Changing postData must change the signature.
        var modified = params
        modified["postData"] = "{\"devId\":\"cam456\"}"
        XCTAssertNotEqual(sig1, TuyaSigning.sign(params: modified, signingKey: "test-key"))

        // Golden vector verified directly against AventProxy's Python `api._sign`.
        let goldenParams: [String: String] = [
            "a": "tuya.m.device.get",
            "v": "1.0",
            "time": "1700000000",
            "clientId": "wx3at9qprkhskvkcsyhm",
            "deviceId": "0123456789abcdef0123456789abcdef",
            "postData": "{\"devId\":\"cam123\"}",
            "sid": "eu1234567890",
            "chKey": "071d81fa",
            "et": "0.0.1",
            "lang": "en_US",
            "os": "Android",
            "requestId": "11111111-2222-3333-4444-555555555555",
            "ttid": "sdk_international@wx3at9qprkhskvkcsyhm",
            "appVersion": "1.8.0",
        ]
        XCTAssertEqual(
            TuyaSigning.sign(params: goldenParams),
            "cf6b718d090eb13d6859913b89145995d97f07223f0f6d2e9c89914e2ba8d088"
        )
    }

    func testBridgeConfigDecodesLegacyV030KeychainJSON() throws {
        let json = """
        {
            "signing_key": "k",
            "sid": "eu_sid",
            "ecode": "ec",
            "partner": "pt",
            "app_key": "ak",
            "device_id": "dev",
            "package_name": "pkg",
            "api_host": "a1.tuyaeu.com",
            "talkback": false,
            "uid": "u1",
            "lan_streaming": false,
            "bridge_port": 0,
            "cameras": [
                {
                    "camera_id": "cam1",
                    "camera_name": "Nursery",
                    "product_id": "p1",
                    "local_key": "",
                    "p2p_password": "",
                    "lan_ip": "",
                    "lan_protocol": ""
                }
            ]
        }
        """
        let config = try JSONDecoder().decode(BridgeConfig.self, from: Data(json.utf8))
        XCTAssertEqual(config.sid, "eu_sid")
        XCTAssertEqual(config.cameras.count, 1)
        XCTAssertEqual(config.cameras[0].cameraID, "cam1")

        let launch = config.forBridgeLaunch(camera: config.cameras[0], port: 41234)
        XCTAssertEqual(launch.bridgePort, 41234)
        XCTAssertFalse(launch.lanStreaming)
        XCTAssertEqual(launch.cameras[0].cameraName, "monitor")
    }

    func testRSAPasswordEncryptionRoundTripWithSPKIAndPKCS1() throws {
        let keyAttrs: [String: Any] = [
            kSecAttrKeyType as String: kSecAttrKeyTypeRSA,
            kSecAttrKeySizeInBits as String: 2048,
        ]
        var cfErr: Unmanaged<CFError>?
        guard let privateKey = SecKeyCreateRandomKey(keyAttrs as CFDictionary, &cfErr),
              let publicKey = SecKeyCopyPublicKey(privateKey),
              let pkcs1Data = SecKeyCopyExternalRepresentation(publicKey, &cfErr) as Data? else {
            XCTFail("Failed to generate RSA test keypair")
            return
        }

        // Wrap PKCS#1 key into an X.509 SubjectPublicKeyInfo (the format Tuya sends in `pbKey`).
        let spkiData = wrapPKCS1InSPKI(pkcs1Data)
        XCTAssertEqual(TuyaSigning.stripSubjectPublicKeyInfoHeader(spkiData), pkcs1Data)

        for keyBase64 in [pkcs1Data.base64EncodedString(), spkiData.base64EncodedString()] {
            let encryptedHex = try TuyaSigning.encryptPassword("super-secret-pass", publicKeyBase64: keyBase64)
            let cipherBytes = try XCTUnwrap(hexToData(encryptedHex))
            XCTAssertEqual(cipherBytes.count, 256)

            var decErr: Unmanaged<CFError>?
            let decrypted = try XCTUnwrap(
                SecKeyCreateDecryptedData(privateKey, .rsaEncryptionPKCS1, cipherBytes as CFData, &decErr) as Data?
            )
            XCTAssertEqual(String(data: decrypted, encoding: .utf8), TuyaSigning.md5Hex("super-secret-pass"))
        }
    }

    func testRegionRoutingAndWrongDataCenterClassification() {
        XCTAssertFalse(TuyaRegionRouter.isWrongDataCenter("USER_PASSWD_WRONG"))
        XCTAssertFalse(TuyaRegionRouter.isWrongDataCenter("MFA_NEED_SEND_CODE"))
        XCTAssertFalse(TuyaRegionRouter.isWrongDataCenter("INVALID_CODE"))
        XCTAssertTrue(TuyaRegionRouter.isWrongDataCenter("USER_NOT_EXIST"))
        XCTAssertTrue(TuyaRegionRouter.isWrongDataCenter("USER_SESSION_INVALID"))
        XCTAssertTrue(TuyaRegionRouter.isWrongDataCenter("REGION_MISMATCH"))

        let usCandidates = TuyaRegionRouter.loginCandidates(country: "US")
        XCTAssertEqual(usCandidates.map(\.dataCenter), ["us", "eu", "in", "cn"])
        XCTAssertTrue(usCandidates.allSatisfy { $0.callingCode == "1" })

        let unknownCandidates = TuyaRegionRouter.loginCandidates(country: "ZZ")
        XCTAssertEqual(unknownCandidates.map(\.dataCenter), ["eu", "us", "in", "cn"])
        XCTAssertEqual(unknownCandidates.map(\.callingCode), ["39", "1", "91", "86"])

        XCTAssertEqual(TuyaRegionRouter.normalizeAPIHost("https://a1.tuyaus.com/api.json"), "a1.tuyaus.com")
        XCTAssertEqual(TuyaRegionRouter.normalizeAPIHost("a1.tuyaeu.com"), "a1.tuyaeu.com")
        XCTAssertEqual(
            TuyaRegionRouter.hostsFromDomain([
                "mobileApiUrl": "https://a1.tuyaus.com/api.json",
                "mobileMqttsUrl": "m1.tuyaus.com",
                "regionCode": "AZ",
            ]),
            ["api_host": "a1.tuyaus.com", "mqtt_host": "m1.tuyaus.com", "region_code": "AZ"]
        )
    }

    func testMultiDataCenterFallbackDiscoveryAndTemperaturePolling() async throws {
        let keyAttrs: [String: Any] = [
            kSecAttrKeyType as String: kSecAttrKeyTypeRSA,
            kSecAttrKeySizeInBits as String: 2048,
        ]
        var cfErr: Unmanaged<CFError>?
        let priv = try XCTUnwrap(SecKeyCreateRandomKey(keyAttrs as CFDictionary, &cfErr))
        let pub = try XCTUnwrap(SecKeyCopyPublicKey(priv))
        let pkcs1 = try XCTUnwrap(SecKeyCopyExternalRepresentation(pub, &cfErr) as Data?)
        let spkiB64 = wrapPKCS1InSPKI(pkcs1).base64EncodedString()

        let transport = MockTuyaTransport { url, params in
            let action = params["a"] ?? ""
            let host = url.host ?? ""

            switch action {
            case "thing.m.user.username.token.get":
                return ["success": true, "result": ["pbKey": spkiB64, "token": "tok123"]]

            case "thing.m.user.email.password.login":
                if host == "a1.tuyaeu.com" {
                    return ["success": false, "errorCode": "USER_NOT_EXIST", "errorMsg": "Wrong DC"]
                }
                if let postData = params["postData"], postData.contains("123456") {
                    return [
                        "success": true,
                        "result": [
                            "sid": "sid_live_1",
                            "uid": "uid_1",
                            "ecode": "ec_1",
                            "partnerIdentity": "part_1",
                            "domain": ["mobileApiUrl": "https://a1.tuyaus.com/api.json"],
                        ],
                    ]
                }
                return ["success": false, "errorCode": "MFA_NEED_SEND_CODE", "errorMsg": "Send MFA"]

            case "thing.m.user.username.mfa.code.get":
                return ["success": true, "result": true]

            case "m.life.home.space.list":
                return ["success": true, "result": [["gid": 42]]]

            case "tuya.m.location.get":
                return [
                    "success": true,
                    "result": [[
                        "deviceList": [
                            ["devId": "cam_owned", "name": "Nursery", "productId": "prod1"],
                        ],
                    ]],
                ]

            case "tuya.m.my.shared.device.list":
                return [
                    "success": true,
                    "result": [
                        ["devId": "cam_owned", "name": "Nursery Duplicate"],
                        ["devId": "cam_shared", "name": "Playroom", "productId": "prod2"],
                    ],
                ]

            case "tuya.m.device.get":
                return ["success": true, "result": ["dps": ["207": 2150]]]

            default:
                return ["success": false, "errorCode": "UNEXPECTED", "errorMsg": action]
            }
        }

        let client = TuyaAPIClient(transport: transport)
        let challenge = try await client.requestCode(email: "parent@example.com", password: "pw", country: "EE")
        XCTAssertEqual(challenge.apiHost, "a1.tuyaus.com")
        XCTAssertEqual(challenge.callingCode, "372")

        let config = try await client.verify(email: "parent@example.com", password: "pw", code: "123456", challenge: challenge)
        XCTAssertEqual(config.sid, "sid_live_1")
        XCTAssertEqual(config.apiHost, "a1.tuyaus.com")
        XCTAssertEqual(config.cameras.map(\.cameraID), ["cam_owned", "cam_shared"])
        XCTAssertEqual(config.cameras.map(\.cameraName), ["Nursery", "Playroom"])

        let temp = try await client.readTemperature(config: config, cameraID: "cam_owned")
        XCTAssertEqual(temp, 21.5)
    }

    func testSecretRedactorMasksNestedSecrets() {
        let input: [String: Any] = [
            "name": "Nursery",
            "sid": "secret-sid",
            "ip": "1.2.3.4",
            "devices": [
                ["devId": "abc", "localKey": "topsecret", "mac": "aa:bb:cc"],
            ],
        ]
        let output = SecretRedactor.redact(input) as? [String: Any]
        XCTAssertEqual(output?["name"] as? String, "Nursery")
        XCTAssertEqual(output?["sid"] as? String, SecretRedactor.redacted)
        XCTAssertEqual(output?["ip"] as? String, SecretRedactor.redacted)
        let devices = output?["devices"] as? [[String: Any]]
        XCTAssertEqual(devices?.first?["devId"] as? String, "abc")
        XCTAssertEqual(devices?.first?["localKey"] as? String, SecretRedactor.redacted)
        XCTAssertEqual(devices?.first?["mac"] as? String, SecretRedactor.redacted)
    }

    @MainActor
    func testLegacyQtSettingsMigrationAndCoordinateConversion() {
        let suiteSuffix = UUID().uuidString
        let targetDefaults = UserDefaults(suiteName: "mooncub.test.target.\(suiteSuffix)")!
        let legacyMain = UserDefaults(suiteName: "mooncub.test.legacyMain.\(suiteSuffix)")!
        let legacyTemp = UserDefaults(suiteName: "mooncub.test.legacyTemp.\(suiteSuffix)")!
        defer {
            targetDefaults.removePersistentDomain(forName: "mooncub.test.target.\(suiteSuffix)")
            legacyMain.removePersistentDomain(forName: "mooncub.test.legacyMain.\(suiteSuffix)")
            legacyTemp.removePersistentDomain(forName: "mooncub.test.legacyTemp.\(suiteSuffix)")
        }

        legacyMain.set(false, forKey: "always_on_top")
        legacyMain.set(false, forKey: "camera_audio")
        legacyMain.set(false, forKey: "show_frame_time")
        legacyMain.set(true, forKey: "show_delay")
        legacyMain.set(false, forKey: "show_route")
        legacyMain.set(2.5, forKey: "watch_zoom")
        legacyMain.set(0.3, forKey: "watch_cx")
        legacyMain.set(0.7, forKey: "watch_cy")
        // Qt top-left origin on a 1080-tall primary screen: y=50, h=420 -> AppKit y = 1080 - 50 - 420 = 610
        legacyMain.set("@Rect(40 50 640 420)", forKey: "watch_rect")

        legacyTemp.set(false, forKey: "visible")
        legacyTemp.set("°F", forKey: "Units")
        legacyTemp.set("Bottom left", forKey: "Position")

        let screens = [CGRect(x: 0, y: 0, width: 1920, height: 1080)]
        let store = PreferencesStore(
            defaults: targetDefaults,
            legacyMainSuite: legacyMain,
            legacyTempSuite: legacyTemp,
            primaryScreenHeight: 1080,
            availableScreenFrames: screens
        )

        XCTAssertFalse(store.floatOnTop)
        XCTAssertFalse(store.cameraAudio)
        XCTAssertFalse(store.showFrameTime)
        XCTAssertTrue(store.showDelay)
        XCTAssertFalse(store.showRoute)
        XCTAssertFalse(store.showTemperature)
        XCTAssertEqual(store.temperatureUnit, .fahrenheit)
        XCTAssertEqual(store.temperatureCorner, .bottomLeft)
        XCTAssertEqual(store.watchZoom, 2.5, accuracy: 0.001)
        XCTAssertEqual(store.watchCenterX, 0.3, accuracy: 0.001)
        XCTAssertEqual(store.watchCenterY, 0.7, accuracy: 0.001)
        XCTAssertEqual(store.watchRect, CGRect(x: 40, y: 610, width: 640, height: 420))

        // Subsequent launch must not re-migrate over user's new preference.
        store.floatOnTop = true
        let store2 = PreferencesStore(
            defaults: targetDefaults,
            legacyMainSuite: legacyMain,
            legacyTempSuite: legacyTemp,
            primaryScreenHeight: 1080,
            availableScreenFrames: screens
        )
        XCTAssertTrue(store2.floatOnTop)

        // Undersized legacy rect clamps to 160x90; off-screen rect is rejected.
        let clamped = PreferencesStore.parseLegacyQtRect("@Rect(10 20 80 40)", primaryScreenHeight: 1080, availableScreenFrames: screens)
        XCTAssertEqual(clamped, CGRect(x: 10, y: 1020, width: 160, height: 90))
        let offScreen = PreferencesStore.parseLegacyQtRect("@Rect(5000 5000 300 200)", primaryScreenHeight: 1080, availableScreenFrames: screens)
        XCTAssertNil(offScreen)
    }

    // MARK: - Helpers

    private func wrapPKCS1InSPKI(_ pkcs1: Data) -> Data {
        let algID = Data([
            0x30, 0x0D,
            0x06, 0x09, 0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x01, 0x01, 0x01,
            0x05, 0x00,
        ])
        var bitStringPayload = Data([0x00])
        bitStringPayload.append(pkcs1)
        let bitString = asn1Wrap(tag: 0x03, content: bitStringPayload)
        var seqContent = Data()
        seqContent.append(algID)
        seqContent.append(bitString)
        return asn1Wrap(tag: 0x30, content: seqContent)
    }

    private func asn1Wrap(tag: UInt8, content: Data) -> Data {
        var out = Data([tag])
        let len = content.count
        if len < 0x80 {
            out.append(UInt8(len))
        } else if len < 0x100 {
            out.append(0x81)
            out.append(UInt8(len))
        } else {
            out.append(0x82)
            out.append(UInt8((len >> 8) & 0xFF))
            out.append(UInt8(len & 0xFF))
        }
        out.append(content)
        return out
    }

    private func hexToData(_ hex: String) -> Data? {
        guard hex.count.isMultiple(of: 2) else { return nil }
        var data = Data(capacity: hex.count / 2)
        var idx = hex.startIndex
        while idx < hex.endIndex {
            let next = hex.index(idx, offsetBy: 2)
            guard let byte = UInt8(hex[idx..<next], radix: 16) else { return nil }
            data.append(byte)
            idx = next
        }
        return data
    }
}
