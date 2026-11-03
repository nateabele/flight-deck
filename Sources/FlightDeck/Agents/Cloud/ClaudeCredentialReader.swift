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
    /// `security` exited non-zero for a reason other than "no such item" (a locked keychain,
    /// a refused ACL, a cancelled prompt), or did not answer within `timeout` (`status` nil).
    struct KeychainError: Error, Equatable { let status: Int32? }

    /// `runProcess` killed the tool at its deadline.
    struct TimedOut: Error {}

    /// Runs a tool with an argv array, killing it after `timeout`, and returns its exit status
    /// and stdout; throws `TimedOut` when it had to kill it.
    typealias Run = @Sendable (
        _ tool: URL, _ arguments: [String], _ timeout: TimeInterval
    ) throws -> (status: Int32, output: Data)

    static let security = URL(fileURLWithPath: "/usr/bin/security")
    /// `errSecItemNotFound` as `security` reports it.
    static let itemNotFound: Int32 = 44

    var run: Run = KeychainClaudeCredentialReader.runProcess
    /// How long `security` may take. A locked keychain or a prompt nobody answers would
    /// otherwise hold the sync actor for good.
    var timeout: TimeInterval = 15

    func token(forConfigHome home: URL, isBuiltIn: Bool) throws -> CloudAccessToken? {
        let service = ClaudeCredentialReader.serviceName(forConfigHome: home, isBuiltIn: isBuiltIn)
        let status: Int32, output: Data
        do {
            (status, output) = try run(Self.security, ["find-generic-password", "-s", service, "-w"], timeout)
        } catch is TimedOut {
            throw KeychainError(status: nil)
        }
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

    static func runProcess(
        _ tool: URL, _ arguments: [String], timeout: TimeInterval
    ) throws -> (status: Int32, output: Data) {
        let process = Process()
        process.executableURL = tool
        process.arguments = arguments
        let stdout = Pipe()
        process.standardOutput = stdout
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        let exited = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in exited.signal() }
        try process.run()
        // Drained beside the wait: a full pipe would otherwise block the child forever.
        let output = Buffer()
        let drained = DispatchGroup()
        DispatchQueue.global(qos: .utility).async(group: drained) {
            output.data = stdout.fileHandleForReading.readDataToEndOfFile()
        }
        guard exited.wait(timeout: .now() + timeout) == .success else {
            process.terminate()
            if exited.wait(timeout: .now() + 2) == .timedOut { kill(process.processIdentifier, SIGKILL) }
            throw TimedOut()
        }
        guard drained.wait(timeout: .now() + timeout) == .success else { throw TimedOut() }
        return (process.terminationStatus, output.data)
    }

    /// Written by the stdout reader before `drained` is left, and read only after.
    private final class Buffer: @unchecked Sendable {
        var data = Data()
    }
}
