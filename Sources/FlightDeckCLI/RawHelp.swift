import FleetKit
import Foundation

/// What `flightdeck raw --help` adds under the verb's page: every `op` a `cmd` or `req` frame
/// can carry, with its fields and the verb that sends it where there is one. Written out here
/// because the wire types encode by hand; a test pins every op `FleetKit` knows to a row, so a
/// new op cannot ship undocumented.
enum RawHelp {
    struct Entry {
        let op: String
        /// Required fields, then `[optional]` ones.
        let fields: String
        var verb: String?
    }

    static let intro = """
    Frames are JSON objects, one per call: {"t":"cmd","cid":1,"op":"swarm.pause","project":"UUID"}. \
    t is cmd (do something: the reply is ack or err), req (ask something: the reply is data or \
    err) or hello. cid is your own number, echoed in the reply. Every id is a full UUID. token is \
    your idempotency key, a fresh UUID per command: sending the same one again is acked and \
    does nothing twice. A refusal comes back as {"t":"err","cid":1,"code":"…"}.
    """

    /// `cmd` frames: `FleetCommand`.
    static let commands: [Entry] = [
        Entry(op: "session.markRead", fields: "id"),
        Entry(op: "session.markUnread", fields: "id"),
        Entry(op: "session.prompt", fields: "id token text [voice]", verb: "send"),
        Entry(op: "prompt.answer", fields: "id token call answer… [agent] [voice]", verb: "answer"),
        Entry(op: "prompt.abort", fields: "id token"),
        Entry(op: "session.close", fields: "id", verb: "close"),
        Entry(op: "session.reopen", fields: "id", verb: "reopen"),
        Entry(op: "session.rename", fields: "id title", verb: "rename"),
        Entry(op: "session.viewing", fields: "[id]"),
        Entry(op: "session.interrupt", fields: "id", verb: "interrupt"),
        Entry(op: "session.new", fields: "project [agent accountIndex model effort worktree base]", verb: "new"),
        Entry(op: "project.collapse", fields: "id isCollapsed", verb: "collapse"),
        Entry(op: "plan.annotate", fields: "id token call text [block]", verb: "plan annotate"),
        Entry(op: "plan.resolve", fields: "id token call approve [feedback voice]", verb: "plan approve"),
        Entry(op: "intake.create", fields: "id token project intent [allowNamedPaths]", verb: "intake create"),
        Entry(op: "intake.tape", fields: "id token command [stage]", verb: "intake tape"),
        Entry(op: "intake.defaultPlay", fields: "id token mode", verb: "intake default-play"),
        Entry(op: "intake.retry", fields: "id token", verb: "intake retry"),
        Entry(op: "intake.note", fields: "id token noteID kind text [checkpoint block quote]", verb: "intake note"),
        Entry(op: "intake.removeNote", fields: "id token noteID", verb: "intake note --remove"),
        Entry(op: "intake.setNoteKind", fields: "id token noteID kind", verb: "intake note --retype"),
        Entry(op: "intake.choose", fields: "id token preset", verb: "intake choose"),
        Entry(op: "intake.answer", fields: "id token round digest answers", verb: "intake answer"),
        Entry(op: "intake.start", fields: "id token preset config base", verb: "intake start"),
        Entry(op: "intake.rounds", fields: "id token config base", verb: "intake rounds"),
        Entry(op: "intake.thread.send", fields: "id token text [threadID anchor]", verb: "intake thread send"),
        Entry(op: "intake.thread.answer", fields: "id token threadID answers [turn]", verb: "intake thread answer"),
        Entry(op: "intake.thread.resolve", fields: "id token threadID", verb: "intake thread resolve"),
        Entry(op: "intake.thread.stop", fields: "id token threadID", verb: "intake thread stop"),
        Entry(op: "intake.diff.decide", fields: "id token threadID diffID accept", verb: "intake diff"),
        Entry(op: "intake.reviewOp", fields: "id token index action", verb: "intake drop|restore|confirm"),
        Entry(op: "intake.reviewEdit", fields: "id token action [task fields other]", verb: "intake edit|link|unlink|undo|redo"),
        Entry(op: "intake.release", fields: "id token", verb: "intake release"),
        Entry(op: "intake.sendBack", fields: "id token text chosen", verb: "intake send-back"),
        Entry(op: "intake.blockerReply", fields: "id token task blockerKey answers text", verb: "intake reply"),
        Entry(op: "swarm.pause", fields: "project [swarm]", verb: "swarm pause"),
        Entry(op: "swarm.resume", fields: "project [swarm]", verb: "swarm resume"),
        Entry(op: "swarm.start", fields: "project token [intake cap poolCaps]", verb: "swarm start"),
        Entry(op: "swarm.stop", fields: "project [swarm]", verb: "swarm stop"),
        Entry(op: "intake.discard", fields: "id token", verb: "intake discard"),
        Entry(op: "intake.archive", fields: "id token [stop]", verb: "intake archive"),
        Entry(op: "intake.unarchive", fields: "id token", verb: "intake unarchive"),
        Entry(op: "project.flightControl", fields: "project enabled", verb: "project flight-control"),
        Entry(op: "bookmark", fields: "id bookmarkAction(opened|keep|unkeep|remove|restore)", verb: "bookmark remove"),
        Entry(op: "handoff.confirm", fields: "id"),
        Entry(op: "handoff.decline", fields: "id"),
        Entry(op: "client.lostMessage", fields: "token report"),
    ]

    /// `req` frames: `FleetRequest`, `InfraRequest` and `DelegateRequest`.
    static let requests: [Entry] = [
        Entry(op: "timeline.page", fields: "session anchor [cursor] limit [agent]", verb: "timeline"),
        Entry(op: "session.newOptions", fields: "project", verb: "options"),
        Entry(op: "session.recentlyClosed", fields: "", verb: "closed"),
        Entry(op: "session.move", fields: "session projectPath", verb: "move"),
        Entry(op: "search.query", fields: "query limit", verb: "search"),
        Entry(op: "search.conversations", fields: ""),
        Entry(op: "search.open", fields: "conversationID projectPath [allowPicker]", verb: "open"),
        Entry(op: "mac.endpoints", fields: ""),
        Entry(op: "file.read", fields: "session path offset limit [maxPixel]"),
        Entry(op: "bookmark.read", fields: "bookmark [path] offset limit [maxPixel]"),
        Entry(op: "bookmark.add", fields: "bookmarkRequest…", verb: "bookmark add"),
        Entry(op: "account.list", fields: "session", verb: "account list"),
        Entry(op: "account.switch", fields: "session target", verb: "account switch"),
        Entry(op: "account.pick", fields: "session", verb: "account pick"),
        Entry(op: "guide.confirmBrief", fields: "project(path) [wait]", verb: "guide confirm-brief"),
        Entry(op: "guide.stage", fields: "change(JSON text)", verb: "guide stage"),
        Entry(op: "session.commands", fields: "session"),
        Entry(op: "tower.request", fields: "tower(text token [selected lastRead confirm])", verb: "tower"),
        Entry(op: "session.image", fields: "session data(base64) format"),
        Entry(op: "host.list", fields: "", verb: "host ls"),
        Entry(op: "host.info", fields: "name", verb: "host info"),
        Entry(op: "intake.detail", fields: "intake [ifNot]", verb: "intake show"),
        Entry(op: "intake.plan", fields: "intake [checkpoint] changes", verb: "intake show --plan"),
        Entry(op: "intake.thread.get", fields: "intake threadID [since]", verb: "intake thread show"),
        Entry(op: "intake.review", fields: "intake", verb: "intake show --review"),
        Entry(op: "intake.tasks", fields: "intake [fresh]", verb: "intake tasks"),
        Entry(op: "intake.archived", fields: "project", verb: "intake archived"),
        Entry(op: "swarm.options", fields: "project [intake]", verb: "swarm options"),
        Entry(op: "swarm.why", fields: "project task", verb: "swarm why"),
        Entry(op: "lock.request", fields: "lock", verb: "lock"),
        Entry(op: "landing.request", fields: "landing", verb: "landing"),
        Entry(op: "bugReport.open", fields: "report", verb: "bug-report open"),
        Entry(op: "bugReport.status", fields: "id", verb: "bug-report status"),
        Entry(op: "intake.visual.fetch", fields: "intake visualID revision part offset limit"),
        Entry(op: "peer.request", fields: "peer"),
        Entry(op: "canvas.request", fields: "canvas", verb: "canvas"),
        Entry(op: "infra.up", fields: "name cwd", verb: "infra up"),
        Entry(op: "infra.down", fields: "name [orphanID]", verb: "infra down"),
        Entry(op: "infra.ls", fields: "orphans", verb: "infra ls"),
        Entry(op: "infra.doctor", fields: "", verb: "infra doctor"),
        Entry(op: "infra.extend", fields: "name seconds", verb: "infra extend"),
        Entry(op: "infra.budget", fields: "action [usd]", verb: "infra budget"),
        Entry(op: "infra.seedKey", fields: "name cwd action", verb: "infra seed-key"),
        Entry(op: "delegate.run", fields: "run", verb: "run"),
        Entry(op: "delegate.exec", fields: "run", verb: "exec"),
        Entry(op: "delegate.up", fields: "run", verb: "up"),
        Entry(op: "delegate.down", fields: "service cwd", verb: "down"),
        Entry(op: "delegate.restart", fields: "service cwd", verb: "restart"),
        Entry(op: "delegate.sync", fields: "service cwd", verb: "sync"),
        Entry(op: "delegate.ps", fields: "", verb: "ps"),
        Entry(op: "delegate.wait", fields: "run [timeout from noTimeout]", verb: "wait RUN"),
        Entry(op: "delegate.logs", fields: "run follow [from]", verb: "logs"),
        Entry(op: "delegate.stop", fields: "run", verb: "stop"),
        Entry(op: "delegate.diff", fields: "run", verb: "diff"),
        Entry(op: "delegate.apply", fields: "run", verb: "apply"),
        Entry(op: "recipe.ls", fields: "cwd", verb: "recipe ls"),
        Entry(op: "recipe.add", fields: "cwd name recipe", verb: "recipe add"),
        Entry(op: "recipe.check", fields: "cwd", verb: "recipe check"),
        Entry(op: "host.disk", fields: "host", verb: "host ls --disk"),
        Entry(op: "host.prune", fields: "host [repo]", verb: "host prune"),
    ]

    /// Every op the listing documents.
    static var documentedOps: Set<String> { Set((commands + requests).map(\.op)) }

    static var listing: String {
        var lines = ["", CLIHelp.wrap(intro, indent: ""), "", "Commands (\"t\":\"cmd\"), field by field:"]
        lines += commands.map(row)
        lines += ["", "Requests (\"t\":\"req\"):"]
        lines += requests.map(row)
        lines += ["", CLIHelp.wrap("""
        Fields in [brackets] may be left out. A field with … after it is an object or array, \
        shaped like the matching type in Sources/FleetKit. An arrow names the flightdeck verb \
        that sends the frame, which is the easier way to send it.
        """, indent: "")]
        return lines.joined(separator: "\n")
    }

    private static let opWidth = 22

    /// `  op                    fields  -> verb`, wrapped under the fields column.
    private static func row(_ entry: Entry) -> String {
        let indent = String(repeating: " ", count: 2 + opWidth)
        let text = [entry.fields, entry.verb.map { "→ flightdeck \($0)" }].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: "  ")
        let head = "  " + entry.op.padding(toLength: opWidth, withPad: " ", startingAt: 0)
        guard !text.isEmpty else { return "  " + entry.op }
        let wrapped = CLIHelp.wrap(text, indent: indent).components(separatedBy: "\n")
        return head + wrapped[0].dropFirst(indent.count) + (wrapped.count > 1 ? "\n" + wrapped.dropFirst().joined(separator: "\n") : "")
    }
}
