import CryptoKit
import Foundation
import Security

/// A Claude OAuth access token. `description` withholds the value so a log line or a failed
/// assertion cannot leak it.
struct ClaudeAccessToken: Equatable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    let value: String
    let expiresAt: Date?

    var description: String {
        "ClaudeAccessToken(value: <redacted>, expiresAt: \(expiresAt.map { "\($0)" } ?? "nil"))"
    }
    var debugDescription: String { description }
}

protocol ClaudeCredentialReading: Sendable {
    /// nil when the account has no token stored; throws only for a keychain or parse failure.
    func token(forConfigHome home: URL, isBuiltIn: Bool) throws -> ClaudeAccessToken?
}

enum ClaudeCredentialReader {
    /// The keychain service Claude Code files an account's credentials under: the bare name for
    /// the built-in home, otherwise suffixed with the first eight hex digits of the SHA-256 of
    /// the config directory path.
    static func serviceName(forConfigHome home: URL, isBuiltIn: Bool) -> String {
        let base = "Claude Code-credentials"
        guard !isBuiltIn else { return base }
        let digest = SHA256.hash(data: Data(home.path.utf8))
        return base + "-" + digest.map { String(format: "%02x", $0) }.joined().prefix(8)
    }

    /// `claudeAiOauth.accessToken` and `expiresAt` (milliseconds since the epoch), or nil when
    /// the blob carries no OAuth login.
    static func parse(_ data: Data) throws -> ClaudeAccessToken? {
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let oauth = root["claudeAiOauth"] as? [String: Any],
              let value = oauth["accessToken"] as? String, !value.isEmpty
        else { return nil }
        let expiry = (oauth["expiresAt"] as? NSNumber).map { Date(timeIntervalSince1970: $0.doubleValue / 1000) }
        return ClaudeAccessToken(value: value, expiresAt: expiry)
    }
}

/// Reads the token from the login keychain. Read-only by construction: the only Security call
/// here is `SecItemCopyMatching`.
struct KeychainClaudeCredentialReader: ClaudeCredentialReading {
    struct KeychainError: Error, Equatable { let status: OSStatus }

    func token(forConfigHome home: URL, isBuiltIn: Bool) throws -> ClaudeAccessToken? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: ClaudeCredentialReader.serviceName(forConfigHome: home, isBuiltIn: isBuiltIn),
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = result as? Data else { throw KeychainError(status: status) }
        return try ClaudeCredentialReader.parse(data)
    }
}
