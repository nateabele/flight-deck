import Foundation

/// Every file and keychain touch the account guard makes to an agent's login, behind one
/// protocol, so no test ever reads or writes a real login: the unit suite hands the vault a
/// fake and never constructs `SystemAccountCredentialIO` with its real keychain at all.
///
/// Synchronous and `Sendable`: the vault runs on a background queue (a keychain tool exec is
/// a process spawn, which a timer tick on the main thread must not pay for every account).
protocol AccountCredentialIO: Sendable {
    /// The account name the agents file their keychain items under — what `claude` passes as
    /// `-a`. A parameter of the seam rather than `NSUserName()` at the call site so a test names
    /// it.
    var userName: String { get }

    func readFile(_ url: URL) -> Data?
    /// Replaces `url` whole, atomically, readable by its owner only: a login file is a secret
    /// and must never be a moment half-written under an agent that may read it.
    func writeFile(_ data: Data, to url: URL) throws
    func removeFile(_ url: URL) throws

    func readKeychain(service: String, account: String) -> CredentialKeychainRead
    func writeKeychain(_ data: Data, service: String, account: String) throws
    func removeKeychain(service: String, account: String) throws
}

enum CredentialKeychainRead: Equatable, Sendable {
    case found(Data)
    case missing
    /// The item may be there, but it could not be read (locked keychain, a denied prompt, the
    /// tool failed). Never treated as "missing": a snapshot of nothing over a good one is the
    /// failure this distinction exists to prevent.
    case failed(String)
}

struct AccountCredentialIOError: Error, Equatable, CustomStringConvertible {
    var description: String
}

/// The keychain half of `SystemAccountCredentialIO`, split out so a test can run the real file
/// half against a temporary directory and fake only this.
protocol CredentialKeychain: Sendable {
    func read(service: String, account: String) -> CredentialKeychainRead
    func write(_ data: Data, service: String, account: String) throws
    func remove(service: String, account: String) throws
}

/// Files through `FileManager`, keychain through whatever `CredentialKeychain` it is given.
struct SystemAccountCredentialIO: AccountCredentialIO {
    var keychain: CredentialKeychain
    var userName: String

    init(keychain: CredentialKeychain = SecurityToolKeychain(), userName: String = NSUserName()) {
        self.keychain = keychain
        self.userName = userName
    }

    func readFile(_ url: URL) -> Data? { try? Data(contentsOf: url) }

    func writeFile(_ data: Data, to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        // Atomic replace, then 0600: `Data.write(.atomic)` keeps the destination's mode only
        // when it already exists, and a login written world-readable on first creation is a leak.
        try data.write(to: url, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    func removeFile(_ url: URL) throws {
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        try FileManager.default.removeItem(at: url)
    }

    func readKeychain(service: String, account: String) -> CredentialKeychainRead {
        keychain.read(service: service, account: account)
    }

    func writeKeychain(_ data: Data, service: String, account: String) throws {
        try keychain.write(data, service: service, account: account)
    }

    func removeKeychain(service: String, account: String) throws {
        try keychain.remove(service: service, account: account)
    }
}

/// The macOS keychain through `/usr/bin/security`, the way `claude` itself reads and writes its
/// own items — which is the whole reason it is not `SecItemCopyMatching`.
///
/// A keychain item's access list names the program that created it. `claude` creates its login
/// item with `security add-generic-password`, so `security` is trusted to read it and Flight
/// Deck, a different binary, is not: `SecItem*` from here pops "Flight Deck wants to use your
/// confidential information stored in 'Claude Code-credentials-…'" at the first read, and again
/// after every re-signed build. Going through the same tool reads and writes with no prompt, and
/// the item keeps the access list claude gave it.
///
/// The one place a secret touches a process boundary. A write goes down `security -i`'s STDIN,
/// never argv, so it is not in the process table for the length of the call (claude's own
/// writer puts it in argv; this does not copy that).
struct SecurityToolKeychain: CredentialKeychain {
    var toolPath = "/usr/bin/security"
    var timeout: TimeInterval = 8

    func read(service: String, account: String) -> CredentialKeychainRead {
        let result = run(["find-generic-password", "-a", account, "-s", service, "-w"], stdin: nil)
        switch result.status {
        case 0:
            var data = result.stdout
            if data.last == 0x0A { data.removeLast() }
            return .found(data)
        // errSecItemNotFound, as the tool reports it.
        case 44: return .missing
        default: return .failed("security exited \(result.status)")
        }
    }

    func write(_ data: Data, service: String, account: String) throws {
        let hex = data.map { String(format: "%02x", $0) }.joined()
        let command = "add-generic-password -U -a \"\(account)\" -s \"\(service)\" -X \"\(hex)\"\n"
        let result = run(["-i"], stdin: Data(command.utf8))
        // `security -i` reports a failed command on stderr and still exits 0, so the only
        // honest check is to read the item back.
        guard result.status == 0, read(service: service, account: account) == .found(data) else {
            throw AccountCredentialIOError(description: "the keychain item \(service) could not be written")
        }
    }

    func remove(service: String, account: String) throws {
        let result = run(["delete-generic-password", "-a", account, "-s", service], stdin: nil)
        guard result.status == 0 || result.status == 44 else {
            throw AccountCredentialIOError(description: "the keychain item \(service) could not be removed")
        }
    }

    private func run(_ arguments: [String], stdin: Data?) -> (status: Int32, stdout: Data) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: toolPath)
        process.arguments = arguments
        let out = Pipe(), input = Pipe()
        process.standardOutput = out
        process.standardError = FileHandle.nullDevice
        process.standardInput = input
        do { try process.run() } catch { return (-1, Data()) }
        if let stdin { input.fileHandleForWriting.write(stdin) }
        try? input.fileHandleForWriting.close()
        // A watchdog rather than `waitUntilExit()` alone: a locked keychain can put up a prompt
        // nobody sees, and this runs on a background queue other work waits behind.
        let watchdog = DispatchWorkItem { if process.isRunning { process.terminate() } }
        DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: watchdog)
        let data = out.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        watchdog.cancel()
        return (process.terminationStatus, data)
    }
}
