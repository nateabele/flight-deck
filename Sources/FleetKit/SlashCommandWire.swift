import Foundation

// session.commands   {session}   slashCommands {commands:[WireSlashCommand]}

/// One slash command a tab's agent takes, as the phone's composer offers it.
///
/// `name` has no leading slash: `rename`, `codex:rescue`. `summary` is one line and may be
/// empty. `source` is `builtin` (the agent's own command) or `skill` (a skill or plugin
/// command the transcript listed). A `String`, not an enum, for `WireSession.agent`'s reason:
/// a newer Mac adding a source must not break an older phone's decode.
public struct WireSlashCommand: Codable, Equatable, Hashable, Sendable, Identifiable {
    public var name: String
    public var summary: String
    public var source: String

    public var id: String { name }

    public static let builtin = "builtin"
    public static let skill = "skill"

    public init(name: String, summary: String = "", source: String = WireSlashCommand.builtin) {
        self.name = name
        self.summary = summary
        self.source = source
    }

    enum CodingKeys: String, CodingKey { case name, summary, source }

    /// Only `name` is required, so a Mac that sends less still gives the phone a list.
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        name = try c.decode(String.self, forKey: .name)
        summary = try c.decodeIfPresent(String.self, forKey: .summary) ?? ""
        source = try c.decodeIfPresent(String.self, forKey: .source) ?? Self.builtin
    }
}

/// Which commands the composer offers for what is typed so far.
///
/// Pure, so the phone's list and its tests agree without a window.
public enum SlashCommandCompletion {
    /// The most rows the list shows. More than this covers the conversation the reader is
    /// typing into, and a longer prefix narrows it faster than scrolling would.
    public static let maxRows = 6

    /// The partial command name in `draft`, without its slash, or `nil` when `draft` is not
    /// a command still being named: it must start with `/` (after leading spaces) and hold no
    /// whitespace after it. Once the name is followed by a space the reader is typing its
    /// arguments, and the list has nothing left to offer.
    public static func query(in draft: String) -> Substring? {
        let trimmed = draft.drop { $0 == " " }
        guard trimmed.first == "/" else { return nil }
        let name = trimmed.dropFirst()
        guard !name.contains(where: \.isWhitespace) else { return nil }
        return name
    }

    /// The rows for `draft`, best first, at most `maxRows`.
    ///
    /// Ranked in four tiers: an exact name, a name that starts with the query, a namespaced
    /// name whose part after `:` starts with it (`rescue` finds `codex:rescue`), then a name
    /// that merely contains it. Within a tier built-ins come first (they are what a reader
    /// reaches for from a phone), then alphabetical. Case is ignored. A bare `/` lists the
    /// built-ins first.
    ///
    /// An exact match that is the only match is NOT offered: the reader has typed the whole
    /// name already, and a list repeating it back covers the conversation for nothing.
    public static func matches(for draft: String, in commands: [WireSlashCommand]) -> [WireSlashCommand] {
        guard let query = query(in: draft) else { return [] }
        let q = query.lowercased()
        func tier(_ command: WireSlashCommand) -> Int? {
            let name = command.name.lowercased()
            if q.isEmpty { return 1 }
            if name == q { return 0 }
            if name.hasPrefix(q) { return 1 }
            if let colon = name.firstIndex(of: ":"), name[name.index(after: colon)...].hasPrefix(q) { return 2 }
            if name.contains(q) { return 3 }
            return nil
        }
        var seen = Set<String>()
        let ranked = commands
            .filter { seen.insert($0.name.lowercased()).inserted }
            .compactMap { command in tier(command).map { (command, $0) } }
            .sorted { a, b in
                if a.1 != b.1 { return a.1 < b.1 }
                let aBuiltin = a.0.source == WireSlashCommand.builtin
                let bBuiltin = b.0.source == WireSlashCommand.builtin
                if aBuiltin != bBuiltin { return aBuiltin }
                return a.0.name.localizedStandardCompare(b.0.name) == .orderedAscending
            }
            .map(\.0)
        if ranked.count == 1, ranked[0].name.lowercased() == q { return [] }
        return Array(ranked.prefix(maxRows))
    }

    /// The draft after choosing `command`: its name and one space, ready for arguments, with
    /// whatever leading spaces the reader typed dropped.
    public static func completing(_ command: WireSlashCommand) -> String {
        "/\(command.name) "
    }
}
