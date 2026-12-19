import FleetKit
import Foundation

/// A separate entry point keeps a long-lived MCP stdio client out of CLIRunner's
/// one-command state machine. Both surfaces use the same authenticated local request.
enum PeerCLI {
    static let help = """
    flightdeck peer ask TARGET "question" [--timeout D]
    flightdeck peer send TARGET "message" [--notify-when-idle] [--from TAB_UUID]
    flightdeck peer ask|send TARGET (- | --file PATH) …
    flightdeck peer list   (alias: ls)
    flightdeck peer receive [--after CURSOR] [--from TAB_UUID]
    flightdeck peer mcp

    TARGET is the tab's exact title (as `flightdeck ls` shows it), its id, a native
    conversation UUID, or a uds: address. No lookup is needed first; use the id only
    when two tabs share a title.

    ask sends the question and blocks until TARGET answers, then prints
    {"status":"replied","from":…,"reply":…}. One call, nothing to poll. It waits
    110 s by default (inside a Bash tool's 2-minute limit); pass --timeout up to
    1h and raise the tool's own timeout to match. On timeout it prints
    {"status":"no_reply"} and exits 1; a late answer then reaches the tab as an
    ordinary peer message.

    Long or quote-heavy text: pass - as the message to read stdin, or --file PATH to
    read it from a file (give exactly one of message, -, --file). One trailing
    newline is dropped.

    D is seconds or a duration: 90, 90s, 2m, 1h, 1m30s.

    send delivers one message and returns. "sent" with "confirmed":true means that
    the other tab's inbox has the whole message, not that the other model read it.
    "confirmed":false means only that the message was written: a Claude tab's own
    inbox does not say whether it took it. "answered" in place of "confirmed" means
    that the message went to the other tab's waiting ask.
    A reply to a send wakes this tab on its own: do not poll receive for it.

    Exit codes: 0 ok, 1 failed (an ask with no reply included), 2 usage error,
    3 outcome unknown: nothing confirmed the send or ask in time, and it may still be
    delivered. Look first with `flightdeck timeline TARGET`. Running the command
    again can deliver it twice, except where the error text says that it does not.

    To answer a peer, send ONE message back to it. If it asked with ask, your
    send is returned to its waiting call.

    Inside a tab the sender is authenticated automatically. --from is for a human shell.
    """

    static let defaultAskTimeout = 110

    static func parse(_ arguments: [String], input: CLIInputs.MessageSource = .live) throws -> WirePeerRequest? {
        var args = arguments
        guard let verb = args.first else { return nil }
        args.removeFirst()
        if ["--help", "-h", "help"].contains(verb) { return nil }
        guard ["list", "ls", "send", "ask", "receive"].contains(verb) else { throw CLIUsageError("peer: unknown command \(verb)") }
        let op = verb == "ls" ? "list" : verb
        var operands: [String] = [], notify = false, after = 0, source: UUID?, timeout: Int?
        var literal = false, literalFrom = Int.max, file: String?
        while !args.isEmpty {
            let next = args.removeFirst()
            if literal { operands.append(next); continue }
            switch next {
            case "--": literal = true; literalFrom = operands.count
            case "--help", "-h": return nil
            case "--notify-when-idle": notify = true
            case "--after":
                guard !args.isEmpty, let value = Int(args.removeFirst()), value >= 0 else { throw CLIUsageError("peer: invalid cursor") }
                after = value
            case "--timeout":
                guard !args.isEmpty, let value = CLIInputs.seconds(args.removeFirst()), (1...3600).contains(value) else {
                    throw CLIUsageError("peer: --timeout takes 1 to 3600 seconds (\(CLIInputs.durationForms))")
                }
                timeout = value
            case "--file":
                guard !args.isEmpty else { throw CLIUsageError("peer: --file needs a path") }
                file = args.removeFirst()
            case "--from":
                guard !args.isEmpty, let value = UUID(uuidString: args.removeFirst()) else { throw CLIUsageError("peer: --from needs a tab UUID") }
                source = value
            default:
                guard !next.hasPrefix("--") else { throw CLIUsageError("peer: unknown flag \(next); see flightdeck peer --help") }
                operands.append(next)
            }
        }
        let addressed = op == "send" || op == "ask"
        guard addressed ? (1...2).contains(operands.count) : operands.isEmpty && file == nil,
              op == "send" || !notify, op == "receive" || after == 0, op == "ask" || timeout == nil else { throw CLIUsageError(help) }
        let message = addressed
            ? try input.resolve(inline: operands.count == 2 ? operands[1] : nil, literal: literalFrom <= 1, file: file, verb: "peer \(op)")
            : nil
        return WirePeerRequest(operation: op, target: operands.first,
            message: message, notifyWhenIdle: notify, after: after, source: source,
            timeout: op == "ask" ? timeout ?? defaultAskTimeout : nil)
    }
}
