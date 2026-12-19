import Darwin
import Foundation

/// One Foundation-only child per native PID identity. Pipes carry host commands; there is
/// no second control socket to grant to every agent sandbox, and no polling subprocess.
@MainActor
final class PeerHelperProcess {
    /// How long a helper may take to answer. `PeerDeadline` in the CLI is built on it.
    static let callLimit: TimeInterval = 8
    let process = Process()
    private let input = Pipe(), output = Pipe()
    private var next = 0
    private struct Call {
        let continuation: CheckedContinuation<Any, Error>
        /// A send that was handed over may arrive, whatever becomes of the helper's answer.
        let sends: Bool
        func fail(_ why: String) {
            continuation.resume(throwing: sends ? PeerFailure.unknown(why) : PeerFailure.invalid(why))
        }
    }
    private var pending: [Int: Call] = [:]
    private var readyContinuation: CheckedContinuation<Void, Error>?
    private var reader: PeerPipeReader?
    private var source: DispatchSourceRead?
    private var stopping = false
    /// What the helper said before it exited without being asked to.
    private var failure: String?
    /// Test seams: run before each read of the helper's output, and counts a read of a closed descriptor.
    nonisolated(unsafe) static var beforeRead: (() -> Void)?
    nonisolated(unsafe) static var strayReads = 0
    private(set) var address: String?
    var onEvent: (([String: Any]) -> Void)?
    var onExit: (() -> Void)?

    init(executable: URL, arguments: [String], directory: String) {
        process.executableURL = executable; process.arguments = arguments
        process.currentDirectoryURL = URL(fileURLWithPath: directory)
        // Everything the app starts inherits what is not close-on-exec, and tabs outlive the app: a
        // tab that holds an end of these pipes keeps the helper alive too.
        for end in [input, output].flatMap({ [$0.fileHandleForReading, $0.fileHandleForWriting] }) {
            _ = fcntl(end.fileDescriptor, F_SETFD, FD_CLOEXEC)
        }
        process.standardInput = input; process.standardOutput = output
        // A helper never prints payloads or tokens on stderr. Use the app's inherited log
        // rather than another undrained pipe that could deadlock on a diagnostic burst.
        process.standardError = FileHandle.standardError
        // No unrelated account/API secrets need to be inherited by a socket relay.
        process.environment = ["PATH": "/usr/bin:/bin", "LANG": "en_US.UTF-8", "TZ": "UTC"]
    }

    func start() async throws {
        try await withCheckedThrowingContinuation { continuation in
            readyContinuation = continuation
            let reader = PeerPipeReader { [weak self] object in
                Task { @MainActor in self?.received(object) }
            }
            self.reader = reader
            // Not `readabilityHandler`: it duplicates the descriptor, and the copy is not close-on-exec.
            let fd = output.fileHandleForReading.fileDescriptor
            let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: .global(qos: .userInitiated))
            source.setEventHandler { [weak source] in
                Self.beforeRead?()
                if fcntl(fd, F_GETFD) == -1 { Self.strayReads += 1; source?.cancel(); return }
                var bytes = [UInt8](repeating: 0, count: 65536)
                let count = Darwin.read(fd, &bytes, bytes.count)
                if count < 0, errno == EINTR || errno == EAGAIN { return }
                reader.accept(Data(bytes.prefix(max(0, count))))
                if count <= 0 { source?.cancel() }
            }
            // The pipe closes its descriptor when it goes, so it goes only when the source is done: a
            // read that is running while the helper's object is released must not meet a closed number.
            let pipe = output
            source.setCancelHandler { _ = pipe }
            self.source = source
            source.resume()
            process.terminationHandler = { [weak self] process in
                Task { @MainActor in
                    guard let self else { return }
                    self.failed(PeerFailure.invalid("peer helper exited (\(process.terminationStatus))" + (self.failure.map { ": \($0)" } ?? "")))
                    if !self.stopping { self.onExit?() }
                }
            }
            do { try process.run() }
            catch { failed(error) }
            DispatchQueue.main.asyncAfter(deadline: .now() + 10) { [weak self] in
                guard let self, self.readyContinuation != nil else { return }
                self.failed(PeerFailure.invalid("peer helper did not become ready")); self.stop()
            }
        }
    }
    func call(_ method: String, _ params: [String: Any] = [:]) async throws -> Any {
        guard process.isRunning, address != nil else { throw PeerFailure.invalid("peer helper is not running") }
        next += 1; let id = next
        return try await withCheckedThrowingContinuation { continuation in
            pending[id] = Call(continuation: continuation, sends: method == "send")
            do { try input.fileHandleForWriting.write(contentsOf: PeerJSON.line(["id": id, "method": method, "params": params])) }
            catch { pending.removeValue(forKey: id)?.continuation.resume(throwing: error) }
            DispatchQueue.main.asyncAfter(deadline: .now() + Self.callLimit) { [weak self] in
                self?.pending.removeValue(forKey: id)?.fail("peer helper request timed out")
            }
        }
    }
    private func received(_ object: [String: Any]) {
        if object["type"] as? String == "ready", let path = object["socket"] as? String {
            address = "uds:" + path
            readyContinuation?.resume(); readyContinuation = nil
        } else if let id = object["id"] as? Int, let call = pending.removeValue(forKey: id) {
            if let why = object["unknown"] as? String { call.continuation.resume(throwing: PeerFailure.unknown(why, takesIDsOnce: object["once"] as? Bool ?? false)) }
            else if let error = object["error"] as? String {
                call.continuation.resume(throwing: object["denied"] as? Bool == true ? PeerFailure.denied(error) : PeerFailure.invalid(error))
            }
            else { call.continuation.resume(returning: object["result"] ?? [:]) }
        } else if object["type"] as? String == "failed" { failure = object["message"] as? String
        } else { onEvent?(object) }
    }
    private func failed(_ error: Error) {
        address = nil
        source?.cancel(); source = nil
        reader = nil
        readyContinuation?.resume(throwing: error); readyContinuation = nil
        let waiting = pending; pending.removeAll()
        for call in waiting.values { call.fail(String(describing: error)) }
    }
    func stop() {
        stopping = true
        source?.cancel(); source = nil
        try? input.fileHandleForWriting.close()
        if process.isRunning { process.terminate() }
        failed(PeerFailure.invalid("peer endpoint closed"))
    }
    deinit {
        source?.cancel(); source = nil
        try? input.fileHandleForWriting.close()
        if process.isRunning { process.terminate() }
    }
}

/// FileHandle calls its handler off-main. Decode there, then cross the actor boundary with
/// complete frames; reparsing an ever-growing String on the UI thread stalls large fleets.
private final class PeerPipeReader: @unchecked Sendable {
    private var decoder = PeerFrameDecoder()
    private let deliver: ([String: Any]) -> Void
    private let lock = NSLock()
    init(_ deliver: @escaping ([String: Any]) -> Void) { self.deliver = deliver }
    func accept(_ data: Data) {
        lock.lock(); defer { lock.unlock() }
        for frame in (try? decoder.push(data, eof: data.isEmpty)) ?? [] { deliver(frame) }
    }
}
