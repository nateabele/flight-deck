import Foundation

protocol BugReportLogReading: Sendable {
    /// The app's own lines of the unified log, oldest first, as `log show --style ndjson` prints them.
    func read() async -> (lines: [Data], notes: [String])
}

/// `log show`, because a report is often written after a crash and `OSLogStore` gives an app only
/// the lines of its present process.
struct BugReportUnifiedLog: BugReportLogReading {
    /// Hours back, newest slice first: `log show` prints oldest first, so one long read cut off by
    /// the clock would lose the minutes the report is about.
    var slices: [(from: Double, to: Double)] = [(1, 0), (3, 1), (8, 3)]
    var budget: TimeInterval = 40
    static let maxSliceBytes = 24_000_000

    func read() async -> (lines: [Data], notes: [String]) {
        let start = Date()
        var lines: [Data] = [], notes: [String] = []
        for slice in slices {
            let left = budget - Date().timeIntervalSince(start)
            guard left > 1 else {
                notes.append("app-log.jsonl: the log is slow to read, so nothing older than \(Int(slice.to)) h is included.")
                break
            }
            let result = await BugReportCommand.run("/usr/bin/log", [
                "show", "--style", "ndjson", "--info",
                "--start", Self.stamp(start.addingTimeInterval(-slice.from * 3600)), "--end", Self.stamp(start.addingTimeInterval(-slice.to * 3600)),
                // Test runs log under the app's own name.
                "--predicate", #"subsystem == "dev.flightdeck.FlightDeck" AND NOT process == "xctest""#,
            ], seconds: left, limit: Self.maxSliceBytes)
            lines = result.output.split(separator: 0x0A).map { Data($0) } + lines
            if result.timedOut { notes.append("app-log.jsonl: reading the log took too long, so the part from \(Int(slice.from)) to \(Int(slice.to)) h ago is incomplete.") }
            else if result.status != 0 { notes.append("app-log.jsonl: `log show` ended with \(result.status).") }
        }
        return (lines, notes)
    }

    private static func stamp(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return formatter.string(from: date)
    }
}

/// A command with a time limit and a size limit, its output kept up to either.
enum BugReportCommand {
    static func run(_ path: String, _ arguments: [String], seconds: TimeInterval, limit: Int = .max) async -> (output: Data, status: Int32, timedOut: Bool) {
        await withCheckedContinuation { done in
            DispatchQueue.global(qos: .utility).async {
                let process = Process(), pipe = Pipe(), expired = Flag()
                process.executableURL = URL(fileURLWithPath: path)
                process.arguments = arguments
                process.standardOutput = pipe
                process.standardError = FileHandle.nullDevice
                do { try process.run() } catch { return done.resume(returning: (Data(), -1, false)) }
                let timer = DispatchWorkItem { expired.set(); process.terminate() }
                DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + seconds, execute: timer)
                var output = Data()
                // Past the limit the oldest half goes, so what is kept is always the end.
                while case let chunk = pipe.fileHandleForReading.availableData, !chunk.isEmpty {
                    output.append(chunk)
                    if output.count / 2 > limit { output = Data(output.suffix(limit)) }
                }
                process.waitUntilExit()
                timer.cancel()
                done.resume(returning: (output.count > limit ? Data(output.suffix(limit)) : output, process.terminationStatus, expired.isSet))
            }
        }
    }

    private final class Flag: @unchecked Sendable {
        private let lock = NSLock()
        private var value = false
        func set() { lock.withLock { value = true } }
        var isSet: Bool { lock.withLock { value } }
    }
}
