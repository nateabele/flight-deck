import CryptoKit
import Foundation

protocol ClaudeCredentialReading: Sendable {
    /// nil when the account has no token stored; throws only for a keychain or parse failure.
    func token(forConfigHome home: URL, isBuiltIn: Bool) throws -> CloudAccessToken?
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
    static func parse(_ data: Data) throws -> CloudAccessToken? {
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let oauth = root["claudeAiOauth"] as? [String: Any],
              let value = oauth["accessToken"] as? String, !value.isEmpty
        else { return nil }
        let expiry = (oauth["expiresAt"] as? NSNumber).map { Date(timeIntervalSince1970: $0.doubleValue / 1000) }
        return CloudAccessToken(value: value, expiresAt: expiry)
    }
}

/// Reads the token from the login keychain through `/usr/bin/security`.
///
/// Not `SecItemCopyMatching`: Claude Code files its `Claude Code-credentials*` items with an ACL
/// that lets only `/usr/bin/security` (partition `apple-tool:`) decrypt them, so any other reader
/// gets a password dialog on every request. Read-only by construction: the one subcommand run is
/// `find-generic-password … -w`. The password comes back on stdout, which is parsed and never
/// logged.
struct KeychainClaudeCredentialReader: ClaudeCredentialReading {
    /// `security` exited non-zero for a reason other than "no such item": a locked keychain,
    /// a refused ACL, a cancelled prompt.
    struct KeychainError: Error, Equatable { let status: Int32 }

    /// Runs a tool with an argv array and returns its exit status and stdout.
    typealias Run = @Sendable (_ tool: URL, _ arguments: [String]) throws -> (status: Int32, output: Data)

    static let security = URL(fileURLWithPath: "/usr/bin/security")
    /// `errSecItemNotFound` as `security` reports it.
    static let itemNotFound: Int32 = 44

    var run: Run = KeychainClaudeCredentialReader.runProcess

    func token(forConfigHome home: URL, isBuiltIn: Bool) throws -> CloudAccessToken? {
        let service = ClaudeCredentialReader.serviceName(forConfigHome: home, isBuiltIn: isBuiltIn)
        let (status, output) = try run(Self.security, ["find-generic-password", "-s", service, "-w"])
        if status == Self.itemNotFound { return nil }
        guard status == 0 else { throw KeychainError(status: status) }
        return try ClaudeCredentialReader.parse(Self.password(from: output))
    }

    /// stdout less its trailing newline. `security` prints a password holding non-printable
    /// bytes as bare hex, so text that is all hex digits and does not parse as JSON is decoded.
    static func password(from output: Data) -> Data {
        var text = String(decoding: output, as: UTF8.self)
        while text.last?.isNewline == true { text.removeLast() }
        guard !text.hasPrefix("{"), text.count.isMultiple(of: 2), text.allSatisfy(\.isHexDigit) else {
            return Data(text.utf8)
        }
        var bytes = Data(capacity: text.count / 2)
        var index = text.startIndex
        while index < text.endIndex {
            let next = text.index(index, offsetBy: 2)
            guard let byte = UInt8(text[index..<next], radix: 16) else { return Data(text.utf8) }
            bytes.append(byte)
            index = next
        }
        return bytes
    }

    static func runProcess(_ tool: URL, _ arguments: [String]) throws -> (status: Int32, output: Data) {
        let process = Process()
        process.executableURL = tool
        process.arguments = arguments
        let stdout = Pipe()
        process.standardOutput = stdout
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        try process.run()
        // Read before waiting: a full pipe would otherwise block the child forever.
        let output = stdout.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (process.terminationStatus, output)
    }
}
