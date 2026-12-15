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

    /// The same for an agent's or a task's name, cut at 60 characters.
    public static func shownName(_ name: String) -> String {
        let name = shown(name)
        return name.count <= 60 ? name : name.prefix(59) + "…"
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

    /// `isOpen`: whether a holder's tab is, so that it can be asked.
    public static func denied(_ e: LockEntry, isOpen: (UUID) -> Bool = { _ in true }) -> String {
        """
        Flight Deck: \(editing(e)), who has not committed it yet.
        Do one of these:
        - Commit your own finished work now, naming only your files.
        - Work in another file.
        \(commands(e, isOpen).joined(separator: "\n"))
        """
    }

    /// A resource as `flightdeck lock` takes it. `:/` is the top of the checkout, whatever folder the agent is in.
    private static func argument(_ resource: String) -> String {
        LockTable.isToken(resource) ? shown(resource) : ":/" + shown(resource)
    }

    /// How to ask the holder, and how to wait. `peer send` finds a tab by its title or id, and a holder's
    /// title need not be its name, so it is given the id.
    private static func commands(_ e: LockEntry, _ isOpen: (UUID) -> Bool) -> [String] {
        let session = e.holder.session
        let file = argument(e.resource)
        let ask = "- Ask \(shownName(e.holder.agentName)): flightdeck peer send \(quoted(session.uuidString.lowercased())) '<your message>'"
        return (isOpen(session) ? [ask] : []) + ["- Wait for it: flightdeck lock wait \(quoted(file))"]
    }

    public static func refusedCommit(_ held: [LockEntry], isOpen: (UUID) -> Bool = { _ in true }) -> String {
        var lines = held.prefix(10).map { "Flight Deck refused this commit: \(editing($0))." }
        if held.count > 10 { lines.append("+\(held.count - 10) more") }
        lines.append("Commit only your own files: git commit -m '…' -- <your files>")
        if let first = held.first { lines += commands(first, isOpen) }
        return lines.joined(separator: "\n")
    }

    public static func deadlock(_ mine: [LockEntry], with other: String) -> String {
        "Waiting would never end: \(shownName(other)) is waiting for \(mine.map { shown($0.resource) }.joined(separator: ", ")), which you hold. Commit those files first, then wait again."
    }

    /// The same where the circle goes through a landing. A lock that no commit frees must be released.
    public static func deadlock(_ mine: [LockEntry], landing hold: LandingHold) -> String {
        var text = "Waiting would never end: the branch \(shown(hold.branch)) is waiting to land until \(mine.map { shown($0.resource) }.joined(separator: ", ")), which you hold, are committed."
        let byCommit = mine.filter(LockTable.endsWithACommit), byRelease = mine.filter { !LockTable.endsWithACommit($0) }
        if !byCommit.isEmpty { text += " Commit those files first, then wait again." }
        if !byRelease.isEmpty {
            let names = byRelease.map { doubleQuoted(argument($0.resource)) }.joined(separator: " ")
            text += " Release those locks first (flightdeck lock release \(names)), then wait again."
        }
        return text
    }

    /// To an agent that a landing stops. There is nobody to ask: the landing ends on its own.
    public static func landing(_ hold: LandingHold, path: String) -> String {
        """
        Flight Deck: \(shown(path)) is about to change on main: the branch \(shown(hold.branch)) is landing.
        Do one of these:
        - Commit your own finished work now, naming only your files.
        - Work in another file.
        - Wait for it: flightdeck lock wait \(doubleQuoted(":/" + shown(path)))
        """
    }

    /// To an agent whose task was taken back, or handed to another agent.
    public static let noTask = "Flight Deck: you no longer have a task here, so you cannot lock files."

    public static let unreachable = "Flight Deck is not answering, so it cannot check this commit. Commit again in a minute."
}
