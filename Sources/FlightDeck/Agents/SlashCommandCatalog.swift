import FleetKit
import Foundation
import IntakeKit

/// The slash commands a tab's agent takes, for the phone composer's completion list.
///
/// Two halves. **Built-ins** are listed here by hand, and only the ones that do their work
/// from one line: a command that opens a picker or a dialog in the terminal (`/resume`,
/// `/mcp`, `/config`, a bare `/model` in codex) leaves the tab waiting on a screen nobody at
/// the phone can see, the trap `SessionInfoStyle.opensAccountSheet` already routes around for
/// `/switch-account`.
///
/// **Skills** come from the claude transcript itself: claude writes a `skill_listing`
/// attachment, names and one-line descriptions, when a session starts. That is the list the
/// agent was actually given, plugins and project skills included, under whatever config
/// directory the tab's account uses; scanning `~/.claude*/skills` would have to rebuild that
/// resolution and would still be wrong for a session started before a skill was added.
///
/// Thread-safe. Each transcript is scanned once, then only from where the previous scan
/// stopped, so asking again on every screen open costs a read of the new bytes.
final class SlashCommandCatalog: @unchecked Sendable {
    private struct Scan {
        var offset: UInt64 = 0
        var skills: [WireSlashCommand] = []
    }

    private let lock = NSLock()
    private var scans: [URL: Scan] = [:]
    /// Past this many transcripts the cache is dropped and rebuilt on demand. A tab's catalog
    /// is a few kilobytes; this bounds a Mac that has served hundreds of tabs since launch.
    private static let maxScans = 64

    func commands(for agent: AgentID, transcript: URL?) -> [WireSlashCommand] {
        var commands = Self.builtins(for: agent)
        guard agent == .claude, let transcript else { return commands }
        let builtinNames = Set(commands.map(\.name))
        commands += skills(in: transcript).filter { !builtinNames.contains($0.name) }
        return commands
    }

    // MARK: Built-ins

    static func builtins(for agent: AgentID) -> [WireSlashCommand] {
        switch agent {
        case .claude: return claudeBuiltins
        case .codex: return codexBuiltins
        case .grok, .gemini, .opencode: return []
        }
    }

    static let claudeBuiltins: [WireSlashCommand] = [
        .init(name: "compact", summary: "Summarize the conversation to free up context. Optional: what to keep"),
        .init(name: "clear", summary: "Start a new conversation in this tab"),
        .init(name: "rename", summary: "Rename this session"),
        .init(name: "model", summary: "Switch model, e.g. /model opus"),
        .init(name: "effort", summary: "Set reasoning effort: low, medium, high, xhigh, max"),
        .init(name: "context", summary: "Show what is using the context window"),
        .init(name: "cost", summary: "Show this session's cost and duration"),
        .init(name: "usage", summary: "Show plan usage limits"),
        .init(name: "add-dir", summary: "Add a working directory"),
        .init(name: "reload-plugins", summary: "Reload plugins, skills, agents and hooks"),
        .init(name: "reload-skills", summary: "Reload skills"),
        .init(name: "switch-account", summary: "Move this conversation to another account"),
    ]

    static let codexBuiltins: [WireSlashCommand] = [
        .init(name: "compact", summary: "Summarize the conversation to free up context"),
        .init(name: "new", summary: "Start a new conversation in this tab"),
        .init(name: "diff", summary: "Show the git diff, untracked files included"),
        .init(name: "status", summary: "Show the session's configuration and token usage"),
        .init(name: "init", summary: "Create an AGENTS.md with instructions for Codex"),
    ]

    // MARK: Skills

    func skills(in transcript: URL) -> [WireSlashCommand] {
        lock.lock()
        var scan = scans[transcript] ?? Scan()
        lock.unlock()

        guard let handle = try? FileHandle(forReadingFrom: transcript) else { return scan.skills }
        defer { try? handle.close() }
        let end = (try? handle.seekToEnd()) ?? 0
        // A file shorter than the last scan was replaced (a `/clear` reuses nothing, but a
        // rewrite or a move might): start over.
        if end < scan.offset { scan = Scan() }
        if end > scan.offset, (try? handle.seek(toOffset: scan.offset)) != nil,
           let data = try? handle.readToEnd(),
           let lastNewline = data.lastIndex(of: UInt8(ascii: "\n")) {
            let complete = data[data.startIndex...lastNewline]
            if let latest = Self.latestListing(in: complete) { scan.skills = latest }
            scan.offset += UInt64(complete.count)
        }

        lock.lock()
        if scans.count >= Self.maxScans, scans[transcript] == nil { scans.removeAll() }
        scans[transcript] = scan
        lock.unlock()
        return scan.skills
    }

    private static let marker = Data(#""type":"skill_listing""#.utf8)

    /// The skills the last `skill_listing` record in `data` names, or nil when it has none.
    /// Only lines holding the marker are parsed; a transcript is mostly tool output.
    static func latestListing(in data: Data) -> [WireSlashCommand]? {
        var latest: [WireSlashCommand]?
        var searchFrom = data.startIndex
        while let hit = data.range(of: marker, in: searchFrom..<data.endIndex) {
            let lineStart = data[data.startIndex..<hit.lowerBound].lastIndex(of: UInt8(ascii: "\n"))
                .map { data.index(after: $0) } ?? data.startIndex
            let lineEnd = data[hit.upperBound...].firstIndex(of: UInt8(ascii: "\n")) ?? data.endIndex
            if let parsed = listing(fromLine: data[lineStart..<lineEnd]) { latest = parsed }
            searchFrom = lineEnd
        }
        return latest
    }

    /// One `skill_listing` attachment record, as commands: the `names` array in its order,
    /// each with the description its `content` gives as `- name: description`.
    static func listing(fromLine line: Data) -> [WireSlashCommand]? {
        guard let record = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
              let attachment = record["attachment"] as? [String: Any],
              attachment["type"] as? String == "skill_listing"
        else { return nil }
        let content = attachment["content"] as? String ?? ""
        var summaries: [String: String] = [:]
        for row in content.split(separator: "\n") where row.hasPrefix("- ") {
            let body = row.dropFirst(2)
            guard let colon = body.range(of: ": ") else { continue }
            let name = String(body[..<colon.lowerBound])
            summaries[name] = summary(String(body[colon.upperBound...]))
        }
        let names = attachment["names"] as? [String] ?? Array(summaries.keys).sorted()
        return names.map { WireSlashCommand(name: $0, summary: summaries[$0] ?? "", source: WireSlashCommand.skill) }
    }

    /// The first sentence, at most 160 characters: the phone shows one line of it.
    static func summary(_ text: String) -> String {
        var line = text.trimmingCharacters(in: .whitespaces)
        if let stop = line.range(of: ". ") { line = String(line[..<stop.lowerBound]) }
        if line.count > 160 { line = String(line.prefix(159)) + "…" }
        return line
    }
}
