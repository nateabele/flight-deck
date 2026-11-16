import Foundation
@testable import FlightDeck

// The account guard's fakes. Nothing here, and nothing in the guard's tests, constructs
// `SecurityToolKeychain` or `SystemAccountCredentialIO` with its default keychain: every test
// that touches a login touches a temporary directory and an in-memory keychain, and no test
// can read or write the developer's real credentials.

/// A keychain that is a dictionary.
final class FakeCredentialKeychain: CredentialKeychain, @unchecked Sendable {
    private let lock = NSLock()
    private var items: [String: Data] = [:]
    /// Every read answers `.failed`, as a locked keychain would.
    var failsReads = false
    private(set) var writes: [String] = []

    private func key(_ service: String, _ account: String) -> String { "\(service)|\(account)" }

    func read(service: String, account: String) -> CredentialKeychainRead {
        lock.withLock {
            if failsReads { return .failed("locked") }
            return items[key(service, account)].map(CredentialKeychainRead.found) ?? .missing
        }
    }

    func write(_ data: Data, service: String, account: String) throws {
        lock.withLock {
            items[key(service, account)] = data
            writes.append(service)
        }
    }

    func remove(service: String, account: String) throws {
        _ = lock.withLock { items.removeValue(forKey: key(service, account)) }
    }

    func has(service: String, account: String) -> Bool {
        lock.withLock { items[key(service, account)] != nil }
    }

    var services: Set<String> { lock.withLock { Set(items.keys.map { String($0.split(separator: "|")[0]) }) } }
}

/// The whole seam in memory: files are a dictionary keyed by path. For tests of the vault
/// that name no real directory at all.
final class InMemoryCredentialIO: AccountCredentialIO, @unchecked Sendable {
    let keychain = FakeCredentialKeychain()
    let userName = "tester"
    private let lock = NSLock()
    private var files: [String: Data] = [:]
    var failsFileWrites = false

    func readFile(_ url: URL) -> Data? { lock.withLock { files[url.path] } }

    func writeFile(_ data: Data, to url: URL) throws {
        if failsFileWrites { throw AccountCredentialIOError(description: "disk full") }
        lock.withLock { files[url.path] = data }
    }

    func removeFile(_ url: URL) throws { _ = lock.withLock { files.removeValue(forKey: url.path) } }

    func readKeychain(service: String, account: String) -> CredentialKeychainRead {
        keychain.read(service: service, account: account)
    }

    func writeKeychain(_ data: Data, service: String, account: String) throws {
        try keychain.write(data, service: service, account: account)
    }

    func removeKeychain(service: String, account: String) throws {
        try keychain.remove(service: service, account: account)
    }

    // Test conveniences.
    func put(_ text: String, at url: URL) { lock.withLock { files[url.path] = Data(text.utf8) } }
    func text(at url: URL) -> String? { readFile(url).flatMap { String(data: $0, encoding: .utf8) } }
    func exists(_ url: URL) -> Bool { readFile(url) != nil }
}

/// Login file contents, in the shapes the real CLIs write.
enum FakeLogins {
    /// A codex `auth.json` whose id token carries `email`. The token is an unsigned JWT: the
    /// reader decodes and never verifies.
    static func codexAuth(email: String, refresh: String = "refresh-1", access: String = "access-1") -> String {
        func b64(_ s: String) -> String {
            Data(s.utf8).base64EncodedString()
                .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
                .replacingOccurrences(of: "=", with: "")
        }
        let id = "\(b64(#"{"alg":"none"}"#)).\(b64(#"{"email":"\#(email)"}"#)).sig"
        return #"{"tokens":{"id_token":"\#(id)","access_token":"\#(access)","refresh_token":"\#(refresh)"}}"#
    }

    static func grokAuth(email: String, token: String = "t1") -> String {
        #"{"https://auth.x.ai::client":{"email":"\#(email)","access_token":"\#(token)"}}"#
    }

    static func claudeJSON(email: String, organization: String = "Org") -> String {
        #"{"numStartups":3,"oauthAccount":{"emailAddress":"\#(email)","organizationName":"\#(organization)"}}"#
    }

    static func claudeKeychain(refresh: String = "r1", access: String = "a1") -> String {
        #"{"claudeAiOauth":{"accessToken":"\#(access)","refreshToken":"\#(refresh)","expiresAt":1}}"#
    }
}
