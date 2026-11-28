import Foundation

/// Ends a turn whose CLI printed its final answer but did not exit.
///
/// agy's stream ends with one `{"event":"result",…}` line, and agy normally exits within 1.5 s
/// of it (every Gemini run on this Mac to 2026-11-28). Once it did not: a Multi-Line Draft seat
/// printed a SUCCESS result at 17:05 on 2026-11-27, then ran on, idle, until its container was
/// killed at 19:30, and the seat was counted failed with its answer on disk. The result line is
/// the answer. So once a whole one has been read, the CLI has `grace` to exit by itself; then
/// its process group gets SIGTERM (a container turn's `docker run` passes it to the init, which
/// stops the CLI and still hands its session files out), and SIGKILL `killAfter` later.
/// `settle` then reads the run as the CLI's own clean exit, noting the stop in stderr.
///
/// Gemini only: claude and codex end their streams by exiting.
public final class AgentResultWatch: @unchecked Sendable {
    public static let defaultGrace: TimeInterval = 20
    public static let defaultKillAfter: TimeInterval = 10

    private let grace: TimeInterval
    private let killAfter: TimeInterval
    private let signal: @Sendable (Int32, Int32) -> Void
    private let label: String
    private let lock = NSLock()
    private var pid: Int32?
    private var pending = Data()
    private var seenAt: Date?
    private var stoppedAt: Date?
    private var done = false
    /// A line longer than this is not looked at (a result line is the answer, well under it).
    private static let lineLimit = 64 << 20

    /// nil for an agent whose stream ends with its exit.
    public init?(agent: AgentID, label: String, grace: TimeInterval = defaultGrace, killAfter: TimeInterval = defaultKillAfter,
                 signal: @escaping @Sendable (Int32, Int32) -> Void = { _ = killpg($0, $1) }) {
        guard agent == .gemini else { return nil }
        self.grace = grace
        self.killAfter = killAfter
        self.signal = signal
        self.label = label
    }

    /// The child's pid (it leads its own process group).
    public func spawned(_ pid: Int32) {
        lock.lock(); self.pid = pid; lock.unlock()
    }

    /// Each stdout chunk, in order.
    public func feed(_ chunk: Data) {
        lock.lock()
        guard !done, seenAt == nil else { lock.unlock(); return }
        pending.append(chunk)
        var found = false
        while let newline = pending.firstIndex(of: 0x0A) {
            let line = pending[pending.startIndex..<newline]
            pending = Data(pending[pending.index(after: newline)...])
            if Self.isResult(line) { found = true; break }
        }
        if pending.count > Self.lineLimit { pending = Data() }
        if found { seenAt = Date() }
        lock.unlock()
        if found { arm() }
    }

    /// The run returned: no signal is sent after this.
    public func finished() {
        lock.lock(); done = true; lock.unlock()
    }

    /// Whether the watch stopped the CLI.
    public var stopped: Bool { lock.lock(); defer { lock.unlock() }; return stoppedAt != nil }

    /// The run's result as the turn's: a CLI stopped after its answer exited 0.
    public func settle(_ result: CommandResult) -> CommandResult {
        finished()
        lock.lock()
        let seen = seenAt, stopped = stoppedAt
        lock.unlock()
        guard let seen, let stopped, result.exitCode != 0 else { return result }
        let note = "Flight Deck stopped the CLI \(Int(stopped.timeIntervalSince(seen))) s after its result line: it had not exited "
            + "(exit \(result.exitCode))."
        return CommandResult(stdout: result.stdout, stderr: note + (result.stderr.isEmpty ? "" : "\n" + result.stderr),
                             exitCode: 0, stdoutTruncated: result.stdoutTruncated)
    }

    /// `{"event":"result",…}`, the stream's last event.
    static func isResult(_ line: Data) -> Bool {
        guard line.count > 2, line.prefix(64).range(of: Data("\"result\"".utf8)) != nil,
              let object = try? JSONSerialization.jsonObject(with: line) as? [String: Any] else { return false }
        return object["event"] as? String == "result" && object["result"] is [String: Any]
    }

    private func arm() {
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + grace) { [self] in
            guard let pid = live() else { return }
            lock.lock(); stoppedAt = Date(); lock.unlock()
            AgentTurnLog.note("\(label): the CLI printed its result \(Int(grace)) s ago and has not exited; stopping it (SIGTERM)")
            signal(pid, SIGTERM)
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + killAfter) { [self] in
                guard let pid = live() else { return }
                AgentTurnLog.note("\(label): the CLI outlived SIGTERM by \(Int(killAfter)) s; killing it")
                signal(pid, SIGKILL)
            }
        }
    }

    /// The pid, while the run has not returned.
    private func live() -> Int32? {
        lock.lock(); defer { lock.unlock() }
        return done ? nil : pid
    }
}
