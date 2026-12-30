import Foundation
import Security
import SightlineCore

struct Preferences: Codable {
    var gesture: DictationGesture = .hybrid
    var insert = true
    var polish = false
    var vocabulary = ""
    var router: RouterModel = .luna
    var readySound = true
    var fps = 1.0
    var standby = 30
    var sessionLimit = 5.0
    var dailyLimit = 15.0
    var showCost = true
    var worktree = true
    var base = "origin/main"
    var project = ""
    var reconnect = false

    init() {}

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        // Recover fields independently so additions and renamed picker choices
        // never cause an existing spending limit to silently revert.
        func read<T: Decodable>(_ key: CodingKeys, _ fallback: T) -> T {
            (try? values.decode(T.self, forKey: key)) ?? fallback
        }
        gesture = read(.gesture, gesture)
        insert = read(.insert, insert)
        polish = read(.polish, polish)
        vocabulary = read(.vocabulary, vocabulary)
        router = read(.router, router)
        readySound = read(.readySound, readySound)
        let rate = read(.fps, fps)
        if [0.2, 0.5, 1.0].contains(rate) { fps = rate }
        let timeout = read(.standby, standby)
        if [0, 10, 20, 30, 60].contains(timeout) { standby = timeout }
        sessionLimit = max(0.01, min(10_000, read(.sessionLimit, sessionLimit)))
        dailyLimit = max(0.01, min(10_000, read(.dailyLimit, dailyLimit)))
        showCost = read(.showCost, showCost)
        worktree = read(.worktree, worktree)
        base = read(.base, base)
        project = read(.project, project)
        reconnect = read(.reconnect, reconnect)
    }

    static var saved: Self {
        guard let data = UserDefaults.standard.data(forKey: "preferences"),
              let p = try? JSONDecoder().decode(Self.self, from: data) else { return Self() }
        return p
    }
    func persist() {
        if let data = try? JSONEncoder().encode(self) { UserDefaults.standard.set(data, forKey: "preferences") }
    }
}

enum KeyVault {
    private static var query: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: "com.guxie.sightline.openai",
         kSecAttrAccount as String: "openai",
         kSecAttrSynchronizable as String: false]
    }
    enum Failure: LocalizedError {
        case inaccessible
        var errorDescription: String? { "Keychain is unavailable. Unlock your login keychain and try again." }
    }
    static func exists() -> Bool {
        var q = query
        q[kSecReturnAttributes as String] = true
        return SecItemCopyMatching(q as CFDictionary, nil) == errSecSuccess
    }
    static func read() throws -> String {
        var q = query
        q[kSecReturnData as String] = true
        var item: CFTypeRef?
        let status = SecItemCopyMatching(q as CFDictionary, &item)
        if status == errSecItemNotFound { throw ServiceError.noKey }
        guard status == errSecSuccess, let data = item as? Data,
              let key = String(data: data, encoding: .utf8), !key.isEmpty else { throw Failure.inaccessible }
        return key
    }
    static func save(_ input: String) throws {
        let key = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty, !key.contains(where: \.isWhitespace) else { throw ServiceError.noKey }
        let attributes: [String: Any] = [kSecValueData as String: Data(key.utf8),
             kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly]
        var status = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound {
            status = SecItemAdd(query.merging(attributes) { _, new in new } as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw Failure.inaccessible }
    }
    static func forget() throws {
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw Failure.inaccessible }
    }
}
