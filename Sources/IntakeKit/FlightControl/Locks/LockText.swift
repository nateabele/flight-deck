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

    private static func who(_ e: LockEntry) -> String {
        let name = shownName(e.holder.agentName)
        return e.holder.task.map { "\(name) (task \(shownName($0)))" } ?? name
    }

    /// "<path> is being edited by <agent> (task <id>)", with no full stop.
    public static func editing(_ e: LockEntry) -> String { "\(shown(e.resource)) is being edited by \(who(e))" }

    public static func denied(_ e: LockEntry) -> String {
        let a = shownName(e.holder.agentName)
        // A name that had to be changed to be shown would not be found: its tab is.
        let peer = a == e.holder.agentName ? a : e.holder.session.uuidString.lowercased()
        // `:/` is the top of the checkout, whatever folder the agent is in.
        let file = LockTable.isToken(e.resource) ? shown(e.resource) : ":/" + shown(e.resource)
        return """
        Flight Deck: \(editing(e)), who has not committed it yet.
        Do one of these:
        - Commit your own finished work now, naming only your files.
        - Work in another file.
        - Ask \(a): flightdeck peer send \(quoted(peer)) '<your message>'
        - Wait for it: flightdeck lock wait \(quoted(file))
        """
    }

    public static func refusedCommit(_ held: [LockEntry]) -> String {
        var lines = held.prefix(10).map { "Flight Deck refused this commit: \(editing($0))." }
        if held.count > 10 { lines.append("+\(held.count - 10) more") }
        lines.append("Commit only your own files: git commit -m '…' -- <your files>")
        if let first = held.first { lines += denied(first).components(separatedBy: "\n").suffix(2) }
        return lines.joined(separator: "\n")
    }

    public static func deadlock(_ mine: [LockEntry], with other: String) -> String {
        "Waiting would never end: \(shownName(other)) is waiting for \(mine.map { shown($0.resource) }.joined(separator: ", ")), which you hold. Commit those files first, then wait again."
    }

    /// To an agent whose task was taken back, or handed to another agent.
    public static let noTask = "Flight Deck: you no longer have a task here, so you cannot lock files."

    public static let unreachable = "Flight Deck is not answering, so it cannot check this commit. Commit again in a minute."
}
