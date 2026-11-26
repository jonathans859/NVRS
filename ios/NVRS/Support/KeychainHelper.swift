import Foundation
import Security

/// Minimal keychain wrapper for the shared secret: the active one, plus one
/// per saved connection. `AfterFirstUnlock` so background reconnects can
/// still read it.
enum KeychainHelper {
    private static let service = "com.jonathan859.nvrs"
    private static let activeAccount = "shared-secret"

    private static func savedAccount(_ connectionID: String) -> String {
        "saved-secret:\(connectionID)"
    }

    private static func baseQuery(account: String) -> [String: Any] {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        #if os(macOS)
        // The iOS-style keychain; the legacy file-based one ignores
        // kSecAttrAccessible. Requires a signed, sandboxed app (ours is).
        query[kSecUseDataProtectionKeychain as String] = true
        #endif
        return query
    }

    @discardableResult
    static func saveSecret(_ value: String) -> OSStatus {
        save(value, account: activeAccount)
    }

    static func loadSecret() -> String {
        load(account: activeAccount)
    }

    @discardableResult
    static func saveSecret(_ value: String, forConnection id: String) -> OSStatus {
        save(value, account: savedAccount(id))
    }

    /// Words for a failed save, for the Settings screen.
    static func describe(_ status: OSStatus) -> String {
        if let message = SecCopyErrorMessageString(status, nil) as String? {
            return message
        }
        return String(localized: "error \(Int(status))")
    }

    static func loadSecret(forConnection id: String) -> String {
        load(account: savedAccount(id))
    }

    static func deleteSecret(forConnection id: String) {
        SecItemDelete(baseQuery(account: savedAccount(id)) as CFDictionary)
    }

    /// Updates the item in place, adding it only when there is none yet. It
    /// used to delete and then add, ignoring both results, so a failed add
    /// lost the secret without a word. Returns `errSecSuccess` or the failure.
    private static func save(_ value: String, account: String) -> OSStatus {
        let query = baseQuery(account: account)
        guard !value.isEmpty else {
            let status = SecItemDelete(query as CFDictionary)
            return status == errSecItemNotFound ? errSecSuccess : status
        }
        let attributes: [String: Any] = [
            kSecValueData as String: Data(value.utf8),
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlock,
        ]
        let status = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        guard status == errSecItemNotFound else { return status }
        return SecItemAdd(query.merging(attributes) { $1 } as CFDictionary, nil)
    }

    private static func load(account: String) -> String {
        var query = baseQuery(account: account)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: AnyObject?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data,
              let value = String(data: data, encoding: .utf8)
        else { return "" }
        return value
    }
}
