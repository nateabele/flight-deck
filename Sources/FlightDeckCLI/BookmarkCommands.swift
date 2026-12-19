import FleetKit
import Foundation

/// `flightdeck bookmark`: what the Bookmarks list does, for a document the app did not pick up by
/// itself (written by a shell script, say, or not named in a reply).
public enum BookmarkCommand: Equatable {
    /// `path` and `session` as typed; no session is the tab that asks, or none outside a tab.
    case add(path: String, title: String?, session: String?, keep: Bool)
    case list
    /// The bookmark's id, 4+ leading characters of it, or the path of one of its files.
    case remove(String)
}

enum BookmarkArguments {
    static func parse(_ c: inout CLIArguments.Cursor) throws -> CLICommand {
        let sub = try c.requirePositional("bookmark: missing subcommand (add, list or remove)")
        let verb = "bookmark \(sub)"
        switch sub {
        case "add":
            let path = try c.requirePositional("\(verb): missing path")
            var title: String?, session: String?, keep = false
            while let flag = c.nextFlag() {
                switch flag {
                case "--title": title = try c.require(after: flag)
                case "--session": session = try c.require(after: flag)
                case "--keep": keep = true
                default: throw CLIArguments.Cursor.unknownFlag(flag, in: verb)
                }
            }
            return .bookmark(.add(path: path, title: title, session: session, keep: keep))
        case "list", "ls":
            return .bookmark(.list)
        case "remove", "rm":
            return .bookmark(.remove(try c.requirePositional("\(verb): missing the bookmark's path or id")))
        default:
            throw CLIUsageError("bookmark: unknown subcommand \"\(sub)\" (add, list or remove)")
        }
    }
}

enum BookmarkOutput {
    static func table(_ rows: [WireBookmark], now: Date = Date()) -> String {
        guard !rows.isEmpty else { return "no bookmarks" }
        return rows.map { row in
            let notes = [row.projectName, BookmarkAge.stamp(row.producedAt, now: now), row.isKept ? "kept" : nil, row.isNew ? "new" : nil]
            let head = "\(row.id.uuidString.prefix(8))  \(row.title)  (\(notes.compactMap { $0 }.joined(separator: ", ")))"
            return ([head] + row.files.map { "          \($0)" }).joined(separator: "\n")
        }.joined(separator: "\n")
    }

    /// The bookmarks `token` names: a full id or a file's path exactly, else a prefix of an id.
    static func matches(_ token: String, path: String, in rows: [WireBookmark]) -> [WireBookmark] {
        if let id = UUID(uuidString: token) { return rows.filter { $0.id == id } }
        let byPath = rows.filter { $0.files.contains(path) }
        guard byPath.isEmpty, token.count >= 4 else { return byPath }
        return rows.filter { $0.id.uuidString.lowercased().hasPrefix(token.lowercased()) }
    }
}
