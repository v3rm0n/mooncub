import Foundation
import Security

public protocol SessionStore: Sendable {
    func load() throws -> BridgeConfig?
    func save(_ config: BridgeConfig) throws
    func delete() throws
}

public enum KeychainStoreError: Error, LocalizedError, Equatable, Sendable {
    case unexpectedStatus(OSStatus)
    case invalidData

    public var errorDescription: String? {
        switch self {
        case .unexpectedStatus(let status):
            return "Keychain error (\(status))."
        case .invalidData:
            return "Saved session data could not be decoded."
        }
    }
}

/// Native macOS Keychain storage preserving exact v0.3.0 attributes for seamless upgrades.
public struct KeychainStore: SessionStore {
    public static let defaultService = "Nursery View"
    public static let defaultAccount = "Baby Monitor+ session"

    public let service: String
    public let account: String

    public init(service: String = defaultService, account: String = defaultAccount) {
        self.service = service
        self.account = account
    }

    public func load() throws -> BridgeConfig? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        if status == errSecItemNotFound {
            return nil
        }
        guard status == errSecSuccess else {
            throw KeychainStoreError.unexpectedStatus(status)
        }
        guard let data = item as? Data else {
            throw KeychainStoreError.invalidData
        }
        return try JSONDecoder().decode(BridgeConfig.self, from: data)
    }

    public func save(_ config: BridgeConfig) throws {
        let data = try JSONEncoder().encode(config)
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        let attributes: [String: Any] = [
            kSecValueData as String: data,
        ]

        let updateStatus = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if updateStatus == errSecSuccess {
            return
        }
        if updateStatus != errSecItemNotFound {
            throw KeychainStoreError.unexpectedStatus(updateStatus)
        }

        var addQuery = query
        addQuery[kSecValueData as String] = data
        let addStatus = SecItemAdd(addQuery as CFDictionary, nil)
        guard addStatus == errSecSuccess else {
            throw KeychainStoreError.unexpectedStatus(addStatus)
        }
    }

    public func delete() throws {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        let status = SecItemDelete(query as CFDictionary)
        if status == errSecSuccess || status == errSecItemNotFound {
            return
        }
        throw KeychainStoreError.unexpectedStatus(status)
    }
}

/// Thread-safe in-memory session store for unit tests.
public final class InMemorySessionStore: SessionStore, @unchecked Sendable {
    private let lock = NSLock()
    private var stored: BridgeConfig?
    public var shouldFailDelete = false

    public init(initial: BridgeConfig? = nil) {
        self.stored = initial
    }

    public func load() throws -> BridgeConfig? {
        lock.lock()
        defer { lock.unlock() }
        return stored
    }

    public func save(_ config: BridgeConfig) throws {
        lock.lock()
        defer { lock.unlock() }
        stored = config
    }

    public func delete() throws {
        lock.lock()
        defer { lock.unlock() }
        if shouldFailDelete {
            throw KeychainStoreError.unexpectedStatus(errSecAuthFailed)
        }
        stored = nil
    }
}
