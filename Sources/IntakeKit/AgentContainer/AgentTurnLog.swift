import Foundation
import os

/// What happened to each confined turn's container and folders, kept where it can be read later:
/// `~/Library/Logs/flight-deck-agent-turns.log`, one line per event, plus the same line at
/// `notice` in the unified log. The turn's launch, its teardown, every container and folder a
/// sweep removes and why, and a CLI stopped after its answer.
///
/// Why a file: on 2026-11-27 a Gemini Draft seat's heartbeat folder was removed while its turn
/// still ran, and nothing could say which path removed it. Those lines were at `info`, which
/// os_log keeps only in memory, and `log show` could not read the unified log from the session
/// that went looking anyway. Every process that runs turns (the app, each detached
/// `flightdeck intake run`) appends here. Each line is one `write` on an `O_APPEND` descriptor,
/// so lines from different processes do not interleave.
///
/// A test process writes nothing unless it names a file (`destination`): the suite's turns
/// must not land in the developer's real log.
public enum AgentTurnLog {
    static let logger = Logger(subsystem: "dev.flightdeck.FlightDeck", category: "AgentTurns")

    public static let defaultFile = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Logs/flight-deck-agent-turns.log")

    private static let lock = NSLock()
    nonisolated(unsafe) private static var override: URL?
    nonisolated(unsafe) private static var overridden = false

    /// Where lines go. nil writes no file (the unified log still gets the line). Set by tests.
    public static var destination: URL? {
        get {
            lock.lock(); defer { lock.unlock() }
            if overridden { return override }
            return ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil ? defaultFile : nil
        }
        set { lock.lock(); override = newValue; overridden = true; lock.unlock() }
    }

    /// Appends `message` with the time (local, with its offset, like the other Flight Deck logs
    /// in that folder) and the writing process's pid. Failures are swallowed: a log that cannot
    /// be written is no reason to change what the turn does.
    public static func note(_ message: String) {
        let line = message.replacingOccurrences(of: "\n", with: " ")
        logger.notice("\(line, privacy: .public)")
        guard let url = destination else { return }
        let stamp = ISO8601DateFormatter()
        stamp.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        stamp.timeZone = .current
        let text = "\(stamp.string(from: Date())) [\(getpid())] \(line)\n"
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let fd = open(url.path, O_WRONLY | O_APPEND | O_CREAT | O_CLOEXEC | O_NOFOLLOW, 0o644)
        guard fd >= 0 else { return }
        defer { close(fd) }
        let bytes = Array(text.utf8)
        _ = bytes.withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
    }
}
