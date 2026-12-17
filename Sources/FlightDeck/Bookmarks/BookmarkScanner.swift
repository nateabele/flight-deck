import Foundation

/// One agent reply as the search index holds it (`SQLiteSearchIndex.replies`).
struct BookmarkReply: Equatable, Sendable {
    let row: Int64
    let conversationID: String
    let projectPath: String
    let text: String
    let at: Date
    let transcript: String
    let offset: Int
    let agent: String
    let workingDirectory: String
    /// Who spoke next in this transcript; nil when the reply is its newest message.
    let nextRole: String?
    /// How the newest message to the agent before this reply began; nil when it has none.
    var prompt: String? = nil
}

/// A file a closing reply named, found on disk. Before any pattern is applied, so Settings can
/// try patterns against one scan.
struct BookmarkFind: Equatable, Sendable {
    let path: String
    let modified: Date
    let at: Date
    let conversationID: String
    let projectPath: String
    /// The turn answered another agent's message, not the person.
    let toAgent: Bool
}

enum BookmarkScanner {
    struct Result: Sendable {
        var finds: [BookmarkFind] = []
        /// Read through this row; a later scan starts after it.
        var cursor: Int64
        /// A reply that may not be its turn's last yet: look again shortly.
        var isPending = false
    }

    /// A file last changed longer than this before the reply that names it was read, not made:
    /// agents cite old specs in closing replies all day. Hours, not minutes, because a long turn
    /// writes a report early and reports on it at the end.
    static let producedWithin: TimeInterval = 6 * 3_600
    /// How long an agent whose transcript does not mark the end of a turn must stay quiet before
    /// its newest reply counts as one.
    static let settle: TimeInterval = 20

    static func scan(_ replies: [BookmarkReply], cursor: Int64, extensions: Set<String>, now: Date) -> Result {
        var result = Result(cursor: cursor)
        let paths = BookmarkPaths(extensions: extensions)
        for reply in replies {
            let named = paths.named(in: reply.text)
            if !named.isEmpty {
                let turn: BookmarkTurn
                if reply.agent == "claude" {
                    guard let read = BookmarkTurn.claude(transcript: URL(fileURLWithPath: reply.transcript), offset: reply.offset),
                          read.isClosing else { result.advance(to: reply.row); continue }
                    turn = read
                } else {
                    if reply.nextRole == nil, now.timeIntervalSince(reply.at) < settle { result.isPending = true; continue }
                    guard reply.nextRole != "assistant" else { result.advance(to: reply.row); continue }
                    turn = BookmarkTurn(isClosing: true, startedByAgent: reply.prompt.map(BookmarkTurn.isFromAgent) ?? false)
                }
                for name in named {
                    guard let path = BookmarkPaths.resolve(name, bases: [reply.workingDirectory, reply.projectPath], written: turn.written),
                          let modified = modificationDate(path),
                          turn.written.contains(path) || modified > reply.at.addingTimeInterval(-producedWithin) else { continue }
                    result.finds.append(BookmarkFind(path: path, modified: modified, at: reply.at, conversationID: reply.conversationID,
                                                     projectPath: reply.projectPath, toAgent: turn.startedByAgent))
                }
            }
            result.advance(to: reply.row)
        }
        return result
    }

    static func modificationDate(_ path: String) -> Date? {
        try? FileManager.default.attributesOfItem(atPath: path)[.modificationDate] as? Date
    }
}

private extension BookmarkScanner.Result {
    /// Never past a reply still pending: the next scan must see that row again.
    mutating func advance(to row: Int64) { if !isPending { cursor = max(cursor, row) } }
}

extension BookmarkRules {
    func accepts(_ find: BookmarkFind, onlyRepliesToMe: Bool) -> Bool {
        !(onlyRepliesToMe && find.toAgent) && matches(find.path)
    }
}

/// Which document a path is, whatever copy of the repository it sits in. A report written in a
/// worktree and merged to the main checkout is one document, and so are a report's HTML and
/// Markdown.
struct BookmarkIdentity: Equatable {
    let path: String
    /// The main checkout's path to the same file; the path itself outside a repository.
    let mainPath: String
    /// The checkout the file is in, or nil: what an HTML page may load its assets from.
    let checkout: String?
    var key: String { (mainPath as NSString).deletingPathExtension.lowercased() }

    init(path: String) {
        self.path = path
        var folder = (path as NSString).deletingLastPathComponent
        while folder.count > 1 {
            let git = (folder as NSString).appendingPathComponent(".git")
            var directory: ObjCBool = false
            if FileManager.default.fileExists(atPath: git, isDirectory: &directory) {
                checkout = folder
                mainPath = directory.boolValue ? path : Self.mainCheckout(gitFile: git).map { $0 + path.dropFirst(folder.count) } ?? path
                return
            }
            folder = (folder as NSString).deletingLastPathComponent
        }
        checkout = nil
        mainPath = path
    }

    /// The project the document belongs to: the innermost of `projects` that holds it, else its main
    /// checkout, else its folder.
    func project(among projects: [String]) -> String {
        let holders = projects.filter { mainPath.hasPrefix($0.hasSuffix("/") ? $0 : $0 + "/") }
        if let nearest = holders.max(by: { $0.count < $1.count }) { return nearest }
        guard let checkout, path.hasPrefix(checkout) else { return (mainPath as NSString).deletingLastPathComponent }
        return String(mainPath.dropLast(path.count - checkout.count))
    }

    /// A linked worktree's `.git` file names `<main>/.git/worktrees/<name>`. A submodule's names
    /// `…/modules/…`, and a submodule is its own repository.
    private static func mainCheckout(gitFile: String) -> String? {
        guard let text = try? String(contentsOfFile: gitFile, encoding: .utf8),
              let range = text.range(of: "/.git/worktrees/"), text.hasPrefix("gitdir: ") else { return nil }
        return String(text[text.index(text.startIndex, offsetBy: 8)..<range.lowerBound])
    }
}
