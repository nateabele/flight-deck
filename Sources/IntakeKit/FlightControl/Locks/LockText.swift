import Foundation

/// What a blocked agent reads. Every message names a way forward and none names a way around.
public enum LockText {
    /// Text safe to show on one line: each control, format or line-break character is a `?`. `lock wait`
    /// reads a `?` as any one character, so a path shown this way still waits for the file it means.
    public static func shown(_ text: String) -> String {
        var out = String.UnicodeScalarView()
        for c in text.unicodeScalars {
            switch c.properties.generalCategory {
            case .control, .lineSeparator, .paragraphSeparator: out.append("?")
            case .format where c != "\u{200D}": out.append("?")          // the joiner inside an emoji stays
            default: out.append(c)
            }
        }
        return String(out)
    }

    /// A folder that an agent is to work in. In quotes only when it has a space, or its end would look like a
    /// word of the sentence and a shell would take it for two.
    static func shownFolder(_ path: String) -> String {
        let path = shown(path)
        return path.contains(where: \.isWhitespace) ? doubleQuoted(path) : path
    }

    /// The same as `shown` for an agent's or a task's name, cut at 60 characters.
    public static func shownName(_ name: String) -> String {
        let name = shown(name)
        return name.count <= 60 ? name : name.prefix(59) + "…"
    }

    /// A file for a command that a person copies: bare where a shell reads it as it is.
    static func argument(_ path: String) -> String {
        let path = shown(path)
        // Git reads these as a pattern, which could name a file with somebody's work in it too.
        if path.hasPrefix(":") || path.contains(where: { "*?[\\".contains($0) }) { return quoted(":(literal)" + path) }
        let isPlain = path.unicodeScalars.allSatisfy { $0.isASCII && ($0.properties.isAlphabetic || ("0"..."9").contains($0) || "_./+@%-".unicodeScalars.contains($0)) }
        return isPlain ? path : quoted(path)
    }

    /// One literal argument in a POSIX shell.
    private static func quoted(_ argument: String) -> String {
        "'" + argument.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    /// The same in double quotes, where a shell still reads four characters. Scalars, because a shell
    /// reads one of them with a mark joined to it too.
    private static func doubleQuoted(_ argument: String) -> String {
        var out = String.UnicodeScalarView()
        for c in argument.unicodeScalars {
            if "\\\"$`".unicodeScalars.contains(c) { out.append("\\") }
            out.append(c)
        }
        return "\"" + String(out) + "\""
    }

    private static func who(_ e: LockEntry) -> String {
        let name = shownName(e.holder.agentName)
        return e.holder.task.map { "\(name) (task \(shownName($0)))" } ?? name
    }

    /// "<path> is being edited by <agent> (task <id>)", with no full stop.
    public static func editing(_ e: LockEntry) -> String { "\(shown(e.resource)) is being edited by \(who(e))" }

    // In each of these, `top` is the top of the checkout a lock is in, where that is not the reader's own, and
    // `canWait` is whether `lock wait` would let the reader wait: only an agent with a task may.

    /// `isOpen`: whether a holder's tab is, so that it can be asked.
    public static func denied(_ e: LockEntry, top: String? = nil, canWait: Bool = true, isOpen: (UUID) -> Bool = { _ in true }) -> String {
        let lines = ["Flight Deck: \(editing(e)), who has not committed it yet."] + ownWork + commands(e, top, canWait, isOpen)
        return lines.joined(separator: "\n")
    }

    /// What anyone can do who may not edit a file now.
    private static let ownWork = ["Do one of these:", "- Commit your own finished work now, naming only your files.", "- Work in another file."]

    /// A resource as `flightdeck lock` takes it. `:/` is the top of the checkout that the agent is in,
    /// whatever its folder, so a file in another checkout needs its whole path.
    private static func argument(_ resource: String, _ top: String?) -> String {
        shown(LockTable.isToken(resource) ? resource : (top.map { $0 + "/" } ?? ":/") + resource)
    }

    /// How to ask the holder, and how to wait. `peer send` finds a tab by its title or id, and a holder's
    /// title need not be its name, so it is given the id.
    private static func commands(_ e: LockEntry, _ top: String?, _ canWait: Bool, _ isOpen: (UUID) -> Bool) -> [String] {
        let session = e.holder.session
        let file = argument(e.resource, top)
        let ask = "- Ask \(shownName(e.holder.agentName)): flightdeck peer send \(quoted(session.uuidString.lowercased())) '<your message>'"
        return (isOpen(session) ? [ask] : []) + (canWait ? ["- Wait for it: flightdeck lock wait \(quoted(file))"] : [])
    }

    /// A commit of files that a landing which stopped halfway left in the main checkout. No way around is named:
    /// the files are put right by the person, and then the refusal ends. The agent takes them out of the index,
    /// where `git add -A` put them, and commits its own files by path.
    public static func halfLanding(_ files: [String]) -> String {
        let shownFiles = files.prefix(10)
        var lines = ["Flight Deck refused this commit: \(shownFiles.map(shown).joined(separator: ", ")) \(files.count == 1 ? "comes" : "come") from a landing that stopped halfway in the main checkout, and nobody has tested \(files.count == 1 ? "it" : "them") there."]
        if files.count > 10 { lines.append("+\(files.count - 10) more") }
        lines.append("Take \(files.count == 1 ? "it" : "them") out of the index first: git restore --staged -- " + shownFiles.map(argument).joined(separator: " "))
        lines.append("Commit only your own files: git add <your new files>, then git commit -m '…' -- <your files>")
        return lines.joined(separator: "\n")
    }

    public static func refusedCommit(_ held: [LockEntry], top: String? = nil, canWait: Bool = true, isOpen: (UUID) -> Bool = { _ in true }) -> String {
        var lines = held.prefix(10).map { "Flight Deck refused this commit: \(editing($0))." }
        if held.count > 10 { lines.append("+\(held.count - 10) more") }
        lines.append("Commit only your own files: git add <your new files>, then git commit -m '…' -- <your files>")
        if let first = held.first { lines += commands(first, top, canWait, isOpen) }
        return lines.joined(separator: "\n")
    }

    public static func deadlock(_ mine: [LockEntry], with other: String, top: (LockEntry) -> String? = { _ in nil }) -> String {
        "Waiting would never end: \(shownName(other)) is waiting for \(names(mine, top)), which you hold." + waysOut(mine, top)
    }

    /// The same where the circle goes through a landing.
    public static func deadlock(_ mine: [LockEntry], landing hold: LandingHold, top: (LockEntry) -> String? = { _ in nil }) -> String {
        "Waiting would never end: the branch \(shown(hold.branch)) is waiting to land until \(names(mine, top)), which you hold, are committed."
            + waysOut(mine, top)
    }

    private static func names(_ mine: [LockEntry], _ top: (LockEntry) -> String?) -> String {
        mine.map { e in shown(LockTable.isToken(e.resource) ? e.resource : (top(e).map { $0 + "/" } ?? "") + e.resource) }.joined(separator: ", ")
    }

    /// How to end a circle of waits. A lock that no commit frees must be released.
    private static func waysOut(_ mine: [LockEntry], _ top: (LockEntry) -> String?) -> String {
        let byCommit = mine.filter(LockTable.endsWithACommit), byRelease = mine.filter { !LockTable.endsWithACommit($0) }
        var text = byCommit.isEmpty ? "" : " Commit those files first, then wait again."
        if !byRelease.isEmpty {
            let names = byRelease.map { doubleQuoted(argument($0.resource, top($0))) }.joined(separator: " ")
            text += " Release those locks first (flightdeck lock release \(names)), then wait again."
        }
        return text
    }

    /// To an agent that a landing stops. There is nobody to ask: the landing ends on its own.
    public static func landing(_ hold: LandingHold, path: String, top: String? = nil, canWait: Bool = true) -> String {
        let lines = ["Flight Deck: \(shown(path)) is about to change on main: the branch \(shown(hold.branch)) is landing."] + ownWork
            + (canWait ? ["- Wait for it: flightdeck lock wait \(doubleQuoted(argument(path, top)))"] : [])
        return lines.joined(separator: "\n")
    }

    /// To an agent whose task was taken back, or handed to another agent.
    public static let noTask = "Flight Deck: you no longer have a task here, so you cannot lock files."

    public static let unreachable = "Flight Deck is not answering, so it cannot check this commit. Commit again in a minute."
}
