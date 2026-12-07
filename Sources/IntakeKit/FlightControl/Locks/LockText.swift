import Foundation

/// What a blocked agent reads. Every message names a way forward and none names a way around.
public enum LockText {
    private static func who(_ e: LockEntry) -> String {
        e.holder.task.map { "\(e.holder.agentName) (task \($0))" } ?? e.holder.agentName
    }

    public static func denied(_ e: LockEntry) -> String {
        let a = e.holder.agentName
        return """
        Flight Deck: \(e.resource) is being edited by \(who(e)), who has not committed it yet.
        Do one of these:
        - Commit your own finished work now, naming only your files.
        - Work in another file.
        - Ask \(a): flightdeck peer send "\(a)" "<your message>"
        - Wait for it: flightdeck lock wait "\(e.resource)"
        """
    }

    public static func refusedCommit(_ held: [LockEntry]) -> String {
        var lines = held.prefix(10).map { "Flight Deck refused this commit: \($0.resource) is being edited by \(who($0))." }
        if held.count > 10 { lines.append("+\(held.count - 10) more") }
        lines.append("Commit only your own files: git commit -m \"…\" -- <your files>")
        if let first = held.first { lines += denied(first).components(separatedBy: "\n").suffix(2) }
        return lines.joined(separator: "\n")
    }

    public static func deadlock(_ mine: [LockEntry], with other: String) -> String {
        "Waiting would never end: \(other) is waiting for \(mine.map(\.resource).joined(separator: ", ")), which you hold. Commit those files first, then wait again."
    }

    public static let unreachable = "Flight Deck is not answering, so it cannot check this commit. Commit again in a minute."
}
