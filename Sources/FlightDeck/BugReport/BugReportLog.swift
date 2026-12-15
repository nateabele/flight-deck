import Foundation

protocol BugReportLogReading: Sendable {
    /// The app's own lines of the unified log, oldest first, as `log show --style ndjson` prints them.
    func read() async -> (lines: [Data], notes: [String])
}

/// `log show`, because a report is often written after a crash and `OSLogStore` gives an app only
/// the lines of its present process.
struct BugReportUnifiedLog: BugReportLogReading {
    /// Hours back. `log show` prints oldest first, so one long read cut off by the clock would lose
    /// the minutes the report is about. Read at the same time: one after another took twice as long.
    var slices: [(from: Double, to: Double)] = [(8, 3), (3, 1), (1, 0)]
    /// For all of them together. On a slow Mac the report goes with what was read by then.
    var budget: TimeInterval = 15
    var tool = "/usr/bin/log"
    static let maxSliceBytes = 8_000_000

    func read() async -> (lines: [Data], notes: [String]) {
        let now = Date()
        let parts = await withTaskGroup(of: (Int, (output: Data, status: Int32, timedOut: Bool)).self) { group in
            for (index, slice) in slices.enumerated() {
                group.addTask {
                    (index, await BugReportProcess.run(tool, [
                        "show", "--style", "ndjson", "--info",
                        "--start", Self.stamp(now.addingTimeInterval(-slice.from * 3600)), "--end", Self.stamp(now.addingTimeInterval(-slice.to * 3600)),
                        // Test runs log under the app's own name.
                        "--predicate", #"subsystem == "dev.flightdeck.FlightDeck" AND NOT process == "xctest""#,
                    ], seconds: budget, limit: Self.maxSliceBytes))
                }
            }
            return await group.reduce(into: [:]) { $0[$1.0] = $1.1 }
        }
        var lines: [Data] = [], notes: [String] = []
        for (index, slice) in slices.enumerated() {
            guard let part = parts[index] else { continue }
            lines += part.output.split(separator: 0x0A).map { Data($0) }
            if part.timedOut {
                notes.append("app-log.jsonl: reading the log took longer than \(Int(budget)) seconds, so the part from \(Int(slice.from)) to \(Int(slice.to)) hours ago is incomplete.")
            } else if part.status != 0 { notes.append("app-log.jsonl: `log show` ended with \(part.status).") }
        }
        return (lines, notes)
    }

    private static func stamp(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return formatter.string(from: date)
    }

    /// One line as the bundle holds it. `log` has already put `<private>` where the app marked a
    /// value private; the names of files are masked here as well, because the lock messages are
    /// made of them and whose files they are is not known.
    static func entry(_ line: Data) -> [String: Any]? {
        guard let raw = try? JSONSerialization.jsonObject(with: line) as? [String: Any], let message = raw["eventMessage"] as? String else { return nil }
        let category = raw["category"] as? String ?? ""
        var text = message
        // A phone prompt's token is its id, and the thread that ties a lost message's lines
        // together. Under the name `token` the redactor would take it for a credential.
        text = replace(#"\btoken=([0-9A-Fa-f]{8}-[0-9A-Fa-f-]{27})"#, in: text, with: "message=$1")
        // The app's own folders have spaces in them, which would cut their paths into pieces below.
        text = text.replacingOccurrences(of: "/Application Support/Flight Deck", with: "/AppSupport/FlightDeck")
            .replacingOccurrences(of: "Flight Deck.app/", with: "FlightDeck.app/")
        text = replace(#"(?<![\w/<~:.-])(?!\d+/\d+\b)(?:[\w.@+-]+/)+[\w@+-][\w.@+-]*?(\.[A-Za-z]\w{0,7})?(?![\w/.-]*[\w/])"#, in: text, with: "<path>$1")
        if category == "locks" { text = replace(#"(?<![\w/<>.-])[\w@+-][\w.@+-]*(\.[A-Za-z]\w{0,7})(?![\w/.-]*[\w/])"#, in: text, with: "<file>$1") }
        let process = (raw["processImagePath"] as? String).map { ($0 as NSString).lastPathComponent } ?? ""
        return ["t": raw["timestamp"] as? String ?? "", "cat": category, "level": raw["messageType"] as? String ?? "",
                "pid": raw["processID"] as? Int ?? 0, "process": process,
                "installed": (raw["processImagePath"] as? String)?.hasPrefix("/Applications/") ?? false,
                "msg": BugReportShape.clipped(text, 4000)]
    }

    private static func replace(_ pattern: String, in text: String, with template: String) -> String {
        text.replacingOccurrences(of: pattern, with: template, options: .regularExpression)
    }
}
