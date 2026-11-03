import FleetKit
import Foundation

/// A separate entry point keeps a long-lived MCP stdio client out of CLIRunner's
/// one-command state machine. Both surfaces use the same authenticated local request.
enum PeerCLI {
    static let help = """
    flightdeck peer ask TARGET "question" [--timeout SECONDS]
    flightdeck peer send TARGET "message" [--notify-when-idle] [--from TAB_UUID]
    flightdeck peer list
    flightdeck peer receive [--after CURSOR] [--from TAB_UUID]
    flightdeck peer mcp

    TARGET is the tab's exact title (as `flightdeck ls` shows it), its id, a native
    conversation UUID, or a uds: address. No lookup is needed first; use the id only
    when two tabs share a title.

    ask sends the question and blocks until TARGET answers, then prints
    {"status":"replied","from":…,"reply":…}. One call, nothing to poll. It waits
    110 s by default (inside a Bash tool's 2-minute limit); pass --timeout up to
    3600 and raise the tool's own timeout to match. On timeout it prints
    {"status":"no_reply"} and exits 1; a late answer then reaches the tab as an
    ordinary peer message.

    send delivers one message and returns at once. "sent" means the socket write
    completed, not that the other model read it. A reply to a send wakes this tab
    on its own: do not poll receive for it.

    To answer a peer, send ONE message back to it. If it asked with ask, your
    send is returned to its waiting call.

    Inside a tab the sender is authenticated automatically. --from is for a human shell.
    """

    static let defaultAskTimeout = 110

    static func parse(_ arguments: [String]) throws -> WirePeerRequest? {
        var args = arguments
        guard let op = args.first else { return nil }
        args.removeFirst()
        if ["--help", "-h", "help"].contains(op) { return nil }
        guard ["list", "send", "ask", "receive"].contains(op) else { throw CLIUsageError("peer: unknown command \(op)") }
        var operands: [String] = [], notify = false, after = 0, source: UUID?, timeout: Int?
        var literal = false
        while !args.isEmpty {
            let next = args.removeFirst()
            if literal { operands.append(next); continue }
            switch next {
            case "--": literal = true
            case "--help", "-h": return nil
            case "--notify-when-idle": notify = true
            case "--after":
                guard !args.isEmpty, let value = Int(args.removeFirst()), value >= 0 else { throw CLIUsageError("peer: invalid cursor") }
                after = value
            case "--timeout":
                guard !args.isEmpty, let value = Int(args.removeFirst()), (1...3600).contains(value) else {
                    throw CLIUsageError("peer: --timeout takes 1 to 3600 seconds")
                }
                timeout = value
            case "--from":
                guard !args.isEmpty, let value = UUID(uuidString: args.removeFirst()) else { throw CLIUsageError("peer: --from needs a tab UUID") }
                source = value
            default:
                guard !next.hasPrefix("--") else { throw CLIUsageError("peer: unknown flag \(next); see flightdeck peer --help") }
                operands.append(next)
            }
        }
        let addressed = op == "send" || op == "ask"
        guard addressed ? operands.count == 2 : operands.isEmpty,
              op == "send" || !notify, op == "receive" || after == 0, op == "ask" || timeout == nil else { throw CLIUsageError(help) }
        return WirePeerRequest(operation: op, target: operands.first,
            message: operands.count == 2 ? operands[1] : nil, notifyWhenIdle: notify, after: after, source: source,
            timeout: op == "ask" ? timeout ?? defaultAskTimeout : nil)
    }
}
