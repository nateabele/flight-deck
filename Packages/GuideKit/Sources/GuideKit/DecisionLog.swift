import Foundation

/// A choice the agent made instead of asking, recorded so the user can see and reverse it.
public struct Decision: Equatable, Sendable {
    public var date: Date
    public var what: String
    public var why: String
    public var instead: String?
    public var undo: String
    public init(date: Date, what: String, why: String, instead: String?, undo: String) {
        self.date = date; self.what = what; self.why = why; self.instead = instead; self.undo = undo
    }
}

public enum DecisionError: Error, Equatable { case emptyField(String) }

/// `.guide/decisions.md`. The format is fixed because `guide-explain` and the sweep parse it, so
/// every field is folded onto one line: a newline in `why` could otherwise open a forged `## ` entry.
public enum DecisionLog {
    private static let header = "# Decisions\n\n"
    private static let separator = " — "

    public static func render(_ d: Decision) -> String {
        var out = "## \(iso(d.date))\(separator)\(fold(d.what))\n- Why: \(fold(d.why))\n"
        if let instead = d.instead.map(fold), !instead.isEmpty { out += "- Instead of: \(instead)\n" }
        out += "- To change: \(fold(d.undo))\n\n"
        return out
    }

    public static func append(_ d: Decision, to project: GuideProject) throws {
        for (name, value) in [("what", d.what), ("why", d.why), ("undo", d.undo)] where fold(value).isEmpty {
            throw DecisionError.emptyField(name)
        }
        let fm = FileManager.default
        try fm.createDirectory(at: project.guideDirectory, withIntermediateDirectories: true)
        // Two processes (two guided tabs of one project) read-modify-write the same file; without a
        // lock the later write drops the earlier entry. The lock is on the `.guide/` directory itself,
        // so there is no lock file for a repo to commit.
        let fd = open(project.guideDirectory.path, O_RDONLY)
        guard fd >= 0 else { throw CocoaError(.fileWriteUnknown) }
        defer { close(fd) }
        guard flock(fd, LOCK_EX) == 0 else { throw CocoaError(.fileWriteUnknown) }
        defer { flock(fd, LOCK_UN) }
        // Only a missing file gets the header. Treating a failed read of an existing log as "absent"
        // would rewrite it as header + one entry and destroy every earlier decision.
        let existing = fm.fileExists(atPath: project.decisionsURL.path)
            ? try Data(contentsOf: project.decisionsURL)
            : Data(header.utf8)
        try (existing + Data(render(d).utf8)).write(to: project.decisionsURL, options: .atomic)
    }

    public static func entries(in project: GuideProject) -> [Decision] {
        guard let data = try? Data(contentsOf: project.decisionsURL),
              let text = String(data: data, encoding: .utf8) else { return [] }
        var result: [Decision] = []
        var current: Decision?
        func flush() { if let c = current { result.append(c) }; current = nil }
        for line in text.components(separatedBy: "\n") {
            if line.hasPrefix("## ") {
                flush()
                let heading = line.dropFirst(3)
                guard let r = heading.range(of: separator), let date = parseDate(String(heading[..<r.lowerBound])) else { continue }
                current = Decision(date: date, what: String(heading[r.upperBound...]), why: "", instead: nil, undo: "")
            } else if line.hasPrefix("- Why: ") {
                current?.why = String(line.dropFirst(7))
            } else if line.hasPrefix("- Instead of: ") {
                current?.instead = String(line.dropFirst(14))
            } else if line.hasPrefix("- To change: ") {
                current?.undo = String(line.dropFirst(13))
            }
        }
        flush()
        return result
    }

    private static func fold(_ s: String) -> String {
        s.components(separatedBy: .newlines).joined(separator: " ").trimmingCharacters(in: .whitespaces)
    }

    private static func iso(_ date: Date) -> String {
        let f = ISO8601DateFormatter()
        f.timeZone = TimeZone(identifier: "UTC")
        f.formatOptions = [.withInternetDateTime]
        return f.string(from: date)
    }

    private static func parseDate(_ s: String) -> Date? {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f.date(from: s)
    }
}
