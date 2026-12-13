import Foundation
import Security

public struct OAuthTokens: Codable, Equatable, Sendable {
    public var accessToken: String
    public var refreshToken: String
    public var expiresAt: Date

    public init(accessToken: String, refreshToken: String, expiresAt: Date) {
        self.accessToken = accessToken
        self.refreshToken = refreshToken
        self.expiresAt = expiresAt
    }

    /// Treat tokens as expired a minute early so a request never races the deadline.
    public var isExpired: Bool { expiresAt.timeIntervalSinceNow < 60 }
}

/// Stores OAuth tokens in the Keychain, shared by the app (which signs in) and the
/// extension (which uses and refreshes them) through the app group.
public enum TokenStore {
    private static let service = "CloudDrive.OAuth"

    private static func baseQuery(account: String) -> [String: Any] {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecUseDataProtectionKeychain as String: true,
        ]
        // On macOS an app group can serve as a keychain access group.
        if let group = SharedContainer.appGroupIdentifier {
            query[kSecAttrAccessGroup as String] = group
        }
        return query
    }

    public static func save(_ tokens: OAuthTokens, account: String) throws {
        let data = try JSONEncoder().encode(tokens)
        let query = baseQuery(account: account)
        let update: [String: Any] = [kSecValueData as String: data]

        var status = SecItemUpdate(query as CFDictionary, update as CFDictionary)
        if status == errSecItemNotFound {
            var add = query
            add[kSecValueData as String] = data
            add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
            status = SecItemAdd(add as CFDictionary, nil)
        }
        guard status == errSecSuccess else {
            throw CloudError.misconfigured("Keychain save failed (OSStatus \(status))")
        }
    }

    public static func load(account: String) throws -> OAuthTokens? {
        var query = baseQuery(account: account)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne

        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = result as? Data else {
            throw CloudError.misconfigured("Keychain read failed (OSStatus \(status))")
        }
        return try JSONDecoder().decode(OAuthTokens.self, from: data)
    }

    public static func delete(account: String) {
        SecItemDelete(baseQuery(account: account) as CFDictionary)
    }
}
