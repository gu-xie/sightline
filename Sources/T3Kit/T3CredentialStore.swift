import Foundation
import Security

internal enum T3AuthMode: String, Codable, Sendable, Equatable {
    case oauthBearer
    case none
}

/// Persisted connection and OAuth credential bundle scoped to a single canonical MCP endpoint.
internal struct T3StoredConnection: Codable, Sendable, Equatable {
    var endpointKey: String
    var endpointURL: String
    var isT3Connect: Bool
    var authMode: T3AuthMode
    var issuer: String?
    var tokenEndpoint: String?
    var clientID: String?
    var accessToken: String?
    var refreshToken: String?
    var expiresAt: Date?
    var grantedScope: String?
    var resourceURI: String? = nil
    var savedAt: Date

    /// Returns true if the stored access token is missing or within the expiry leeway window.
    func isAccessTokenExpired(now: Date = Date(), leeway: TimeInterval = 30) -> Bool {
        guard authMode == .oauthBearer else { return false }
        guard let token = accessToken, !token.isEmpty else { return true }
        guard let expiresAt else { return false }
        return now.addingTimeInterval(leeway) >= expiresAt
    }
}

/// Abstract credential store so production uses macOS Keychain exclusively while tests use in-memory storage.
internal protocol T3CredentialStore: Sendable {
    func saveActiveEndpointKey(_ key: String) throws
    func loadActiveEndpointKey() throws -> String?
    func saveConnection(_ connection: T3StoredConnection) throws
    func loadConnection(forEndpointKey key: String) throws -> T3StoredConnection?
    func deleteConnection(forEndpointKey key: String) throws
    func deleteAll() throws
}

/// Production Keychain-only credential store. Never writes to UserDefaults, disk, or iCloud Keychain.
internal final class KeychainCredentialStore: T3CredentialStore {
    static let defaultService = "com.sightline.t3kit.oauth"
    private static let activeEndpointAccount = "active-endpoint"

    let service: String

    init(service: String = KeychainCredentialStore.defaultService) {
        self.service = service
    }

    func saveActiveEndpointKey(_ key: String) throws {
        try upsertItem(account: Self.activeEndpointAccount, data: Data(key.utf8))
    }

    func loadActiveEndpointKey() throws -> String? {
        guard let data = try readItem(account: Self.activeEndpointAccount) else {
            return nil
        }
        return String(data: data, encoding: .utf8)
    }

    func saveConnection(_ connection: T3StoredConnection) throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(connection)
        try upsertItem(account: accountName(forEndpointKey: connection.endpointKey), data: data)
    }

    func loadConnection(forEndpointKey key: String) throws -> T3StoredConnection? {
        guard let data = try readItem(account: accountName(forEndpointKey: key)) else {
            return nil
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(T3StoredConnection.self, from: data)
    }

    func deleteConnection(forEndpointKey key: String) throws {
        try deleteItem(account: accountName(forEndpointKey: key))
        if try loadActiveEndpointKey() == key {
            try deleteItem(account: Self.activeEndpointAccount)
        }
    }

    func deleteAll() throws {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrSynchronizable as String: kCFBooleanFalse as Any,
        ]
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw T3Error.keychainError(status: status)
        }
    }

    // Exposed internally so tests can verify Keychain attributes without touching the real Keychain.
    internal func baseQuery(account: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecAttrSynchronizable as String: kCFBooleanFalse as Any,
        ]
    }

    internal func addQuery(account: String, data: Data) -> [String: Any] {
        var query = baseQuery(account: account)
        query[kSecValueData as String] = data
        query[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        return query
    }

    internal func accountName(forEndpointKey key: String) -> String {
        "endpoint.\(key)"
    }

    private func upsertItem(account: String, data: Data) throws {
        let updateQuery = baseQuery(account: account)
        let attributes: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
        ]
        let updateStatus = SecItemUpdate(updateQuery as CFDictionary, attributes as CFDictionary)
        if updateStatus == errSecSuccess {
            return
        }
        if updateStatus == errSecItemNotFound {
            let addStatus = SecItemAdd(addQuery(account: account, data: data) as CFDictionary, nil)
            guard addStatus == errSecSuccess else {
                throw T3Error.keychainError(status: addStatus)
            }
            return
        }
        throw T3Error.keychainError(status: updateStatus)
    }

    private func readItem(account: String) throws -> Data? {
        var query = baseQuery(account: account)
        query[kSecReturnData as String] = kCFBooleanTrue
        query[kSecMatchLimit as String] = kSecMatchLimitOne

        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound {
            return nil
        }
        guard status == errSecSuccess else {
            throw T3Error.keychainError(status: status)
        }
        return result as? Data
    }

    private func deleteItem(account: String) throws {
        let status = SecItemDelete(baseQuery(account: account) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw T3Error.keychainError(status: status)
        }
    }
}

/// Thread-safe ephemeral credential store for unit and integration tests (never touches Keychain).
internal final class InMemoryCredentialStore: T3CredentialStore, @unchecked Sendable {
    private let lock = NSLock()
    private var activeKey: String?
    private var records: [String: T3StoredConnection] = [:]

    init() {}

    func saveActiveEndpointKey(_ key: String) throws {
        lock.lock()
        defer { lock.unlock() }
        activeKey = key
    }

    func loadActiveEndpointKey() throws -> String? {
        lock.lock()
        defer { lock.unlock() }
        return activeKey
    }

    func saveConnection(_ connection: T3StoredConnection) throws {
        lock.lock()
        defer { lock.unlock() }
        records[connection.endpointKey] = connection
    }

    func loadConnection(forEndpointKey key: String) throws -> T3StoredConnection? {
        lock.lock()
        defer { lock.unlock() }
        return records[key]
    }

    func deleteConnection(forEndpointKey key: String) throws {
        lock.lock()
        defer { lock.unlock() }
        records.removeValue(forKey: key)
        if activeKey == key {
            activeKey = nil
        }
    }

    func deleteAll() throws {
        lock.lock()
        defer { lock.unlock() }
        activeKey = nil
        records.removeAll()
    }

    func storedEndpointKeys() -> [String] {
        lock.lock()
        defer { lock.unlock() }
        return Array(records.keys).sorted()
    }
}
