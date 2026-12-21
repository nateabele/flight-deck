import FleetKit
import Foundation

// `flightdeck intake …` and `flightdeck swarm pause|resume`: the Flight Control verbs over the
// wire ops the phone already sends (`FleetCommand` intake.* and swarm.*, the intake reads of
// `FleetRequest`). This file is the parsing; `IntakeCommands.swift` runs them and
// `IntakeOutput.swift` words what they print and why a refusal refused.

/// One parsed `flightdeck intake` verb. Intakes, tasks, threads and diffs are named as typed;
/// the runner resolves them against the fleet and the reads it needs, since only they know
/// which exist.
public struct IntakeCommand: Equatable {
    public var verb: Verb
    /// The idempotency key, when `--token` gave one. Every other invocation mints a fresh one,
    /// so a retry by hand is a new command and a retry by script that passes its own is not.
    public var token: UUID?

    public init(_ verb: Verb, token: UUID? = nil) {
        self.verb = verb
        self.token = token
    }

    public enum View: Equatable {
        case detail
        case plan(checkpoint: Int?, changes: Bool)
        case review
    }

    public enum NoteChange: Equatable {
        case add(text: String, kind: String, checkpoint: Int?, block: Int?, quote: String?)
        case remove(note: String)
        case retype(note: String, kind: String)
    }

    /// What `rounds` changes in the config the intake runs now.
    public struct RoundsEdit: Equatable {
        public var configFile: String?
        public var refinementCap: Int?
        public var polishCap: Int?
        public var freshEyes: Bool?
    }

    public enum Verb: Equatable {
        case ls(project: String?)
        case show(intake: String, view: View)
        /// `allowNamedPaths` is `--allow-named-paths`: the resubmission after the Mac refused files the intent names
        /// outside the project (`named_paths_outside`).
        case create(project: String, intent: String, allowNamedPaths: Bool = false)
        case wait(intake: String, states: [String], attention: Bool, timeout: TimeInterval?)
        case release(intake: String)
        case sendBack(intake: String, note: String?, chosen: [String])
        /// `action` is the wire's own: `drop`, `restore` or `confirm`.
        case reviewOp(intake: String, task: String, action: String)
        /// `answers` are `QUESTION=VALUE` as typed; `recommended` takes the agent's advice for
        /// every question not given.
        case answer(intake: String, answers: [String], recommended: Bool)
        case choose(intake: String, preset: String)
        case note(intake: String, change: NoteChange)
        case start(intake: String, preset: String, configFile: String?)
        case retry(intake: String)
        case tape(intake: String, command: String)
        case rounds(intake: String, edit: RoundsEdit)
        case defaultPlay(intake: String, mode: String)
        case threadList(intake: String)
        case threadShow(intake: String, thread: String)
        case threadSend(intake: String, thread: String?, text: String, anchor: WireThreadAnchor?)
        case threadAnswer(intake: String, thread: String, answers: [String], recommended: Bool)
        case threadResolve(intake: String, thread: String)
        case threadStop(intake: String, thread: String)
        case diffDecide(intake: String, thread: String, diff: String?, accept: Bool)
        /// `fields` are `FIELD=VALUE` as typed.
        case reply(intake: String, task: String, fields: [String], note: String)
    }

    /// `wait` outlives an app restart like `flightdeck wait` does: it resumes and re-evaluates.
    var survivesReconnect: Bool {
        if case .wait = verb { return true }
        return false
    }
}

enum IntakeArguments {
    /// `IntakeState` raw values, which `wait --state` is checked against: a state that can never
    /// hold would otherwise wait silently until its timeout.
    static let states = ["triaging", "needsAnswers", "awaitingChoice", "parked", "review", "releasing", "released",
                         "partiallyReleased", "failed", "interrupted", "discarded", "shaping"]
    static let noteKinds = ["comment", "question", "mustChange", "delete", "replace"]
    static let tapeCommands = ["step", "nextMajor", "toReview", "pause", "stop", "extend", "trim"]
    static let playModes = ["step", "nextMajor", "toReview"]
    /// The wire's name for the single-task fidelity: `Preset`'s raw value, which an older Mac
    /// stores under its former name. People write it `single-task` or `task`.
    static let singleTaskPreset = "bead"
    static let presets = [singleTaskPreset, "sketch", "featurePlan", "fullPlan"]

    /// `kebab-case`, `snake_case` and the wire's `camelCase` all name one value.
    static func camel(_ word: String) -> String {
        let parts = word.split(whereSeparator: { $0 == "-" || $0 == "_" }).map(String.init)
        guard let first = parts.first else { return word }
        return first + parts.dropFirst().map { $0.prefix(1).uppercased() + $0.dropFirst() }.joined()
    }

    /// The wire spelling of `word` among `allowed`, or a usage error naming them.
    static func choice(_ word: String, of allowed: [String], what: String, verb: String) throws -> String {
        let wanted = camel(word).lowercased()
        guard let match = allowed.first(where: { $0.lowercased() == wanted }) else {
            let shown = allowed.map { kebab($0) }.joined(separator: ", ")
            throw CLIUsageError("\(verb): \(what) must be one of \(shown), got \"\(word)\"")
        }
        return match
    }

    static func kebab(_ word: String) -> String {
        word.reduce(into: "") { text, ch in
            if ch.isUppercase { text += "-" + ch.lowercased() } else { text.append(ch) }
        }
    }

    static func preset(_ word: String, verb: String) throws -> String {
        if ["task", "single", "single-task", "singletask"].contains(word.lowercased()) { return singleTaskPreset }
        let shown = ["single-task", "sketch", "feature-plan", "full-plan"]
        guard let match = presets.first(where: { $0.lowercased() == camel(word).lowercased() }) else {
            throw CLIUsageError("\(verb): the fidelity must be one of \(shown.joined(separator: ", ")), got \"\(word)\"")
        }
        return match
    }

    static func parse(_ sub: String, _ c: inout CLIArguments.Cursor) throws -> CLICommand {
        var token: UUID?
        let verb = try parseVerb(sub, &c, token: &token)
        return .intake(IntakeCommand(verb, token: token))
    }

    private static func parseVerb(_ sub: String, _ c: inout CLIArguments.Cursor, token: inout UUID?) throws -> IntakeCommand.Verb {
        func intake(_ verb: String) throws -> String { try c.requirePositional("intake \(verb): missing intake") }
        /// The flags every verb shares, then the verb's own; whatever a verb leaves is refused by name.
        func flags(_ verb: String, _ own: (String, inout CLIArguments.Cursor) throws -> Bool) throws {
            while let flag = c.nextFlag() {
                if flag == "--token" {
                    let text = try c.require(after: flag)
                    guard let id = UUID(uuidString: text) else { throw CLIUsageError("--token expects a UUID, got \"\(text)\"") }
                    token = id
                } else if try !own(flag, &c) {
                    throw CLIArguments.Cursor.unknownFlag(flag, in: "intake \(verb)")
                }
            }
        }

        switch sub {
        case "ls":
            let project = c.optionalPositional()
            try flags("ls") { _, _ in false }
            return .ls(project: project)

        case "show":
            let id = try intake(sub)
            var view = IntakeCommand.View.detail
            var checkpoint: Int?
            var changes = false
            var views = 0
            try flags(sub) { flag, c in
                switch flag {
                case "--plan": view = .plan(checkpoint: nil, changes: false); views += 1
                case "--review": view = .review; views += 1
                case "--checkpoint": checkpoint = try c.int(after: flag)
                case "--changes": changes = true
                default: return false
                }
                return true
            }
            if case .plan = view { view = .plan(checkpoint: checkpoint, changes: changes) }
            else if checkpoint != nil || changes { throw CLIUsageError("intake show: --checkpoint and --changes need --plan") }
            if views > 1 { throw CLIUsageError("intake show: --plan and --review are alternatives") }
            return .show(intake: id, view: view)

        case "create":
            let project = try c.requirePositional("intake create: missing project")
            // Every remaining word is the intent, so `intake create P -- fix the login` needs no quotes.
            var words: [String] = []
            while let word = c.optionalPositional() { words.append(word) }
            var allowNamedPaths = false
            try flags(sub) { flag, _ in
                guard flag == "--allow-named-paths" else { return false }
                allowNamedPaths = true
                return true
            }
            let intent = words.joined(separator: " ")
            guard !intent.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw CLIUsageError("intake create: missing the intent (flightdeck intake create P -- \"what you want done\")")
            }
            return .create(project: project, intent: intent, allowNamedPaths: allowNamedPaths)

        case "wait":
            let id = try intake(sub)
            var wanted: [String] = []
            var attention = false
            var timeout: TimeInterval?
            try flags(sub) { flag, c in
                switch flag {
                case "--state":
                    for word in try c.require(after: flag).split(separator: ",") {
                        wanted.append(try choice(String(word), of: states, what: "--state", verb: "intake wait"))
                    }
                case "--attention": attention = true
                case "--timeout": timeout = TimeInterval(try c.seconds(after: flag))
                default: return false
                }
                return true
            }
            guard !wanted.isEmpty || attention else {
                throw CLIUsageError("intake wait: say what to wait for: --state STATE (repeatable) or --attention")
            }
            return .wait(intake: id, states: wanted, attention: attention, timeout: timeout)

        case "release":
            let id = try intake(sub)
            try flags(sub) { _, _ in false }
            return .release(intake: id)

        case "send-back":
            let id = try intake(sub)
            var note: String?
            var chosen: [String] = []
            try flags(sub) { flag, c in
                switch flag {
                case "--note": note = try c.require(after: flag)
                case "--chosen": chosen.append(try c.require(after: flag))
                default: return false
                }
                return true
            }
            return .sendBack(intake: id, note: note, chosen: chosen)

        case "drop", "restore", "confirm":
            let id = try intake(sub)
            let task = try c.requirePositional("intake \(sub): missing task")
            try flags(sub) { _, _ in false }
            return .reviewOp(intake: id, task: task, action: sub)

        case "answer":
            let id = try intake(sub)
            let (answers, recommended) = try answerFlags(sub, flags: flags)
            return .answer(intake: id, answers: answers, recommended: recommended)

        case "choose":
            let id = try intake(sub)
            let fidelity = try preset(try c.requirePositional("intake choose: missing fidelity"), verb: "intake choose")
            try flags(sub) { _, _ in false }
            return .choose(intake: id, preset: fidelity)

        case "note":
            let id = try intake(sub)
            let text = c.optionalPositional()
            var kind: String?
            var checkpoint: Int?
            var block: Int?
            var quote: String?
            var remove: String?
            var retype: String?
            try flags(sub) { flag, c in
                switch flag {
                case "--kind": kind = try choice(try c.require(after: flag), of: noteKinds, what: "--kind", verb: "intake note")
                case "--checkpoint": checkpoint = try c.int(after: flag)
                case "--block": block = try c.int(after: flag)
                case "--quote": quote = try c.require(after: flag)
                case "--remove": remove = try c.require(after: flag)
                case "--retype": retype = try c.require(after: flag)
                default: return false
                }
                return true
            }
            if let remove {
                guard text == nil, retype == nil, kind == nil else {
                    throw CLIUsageError("intake note: --remove takes a note id and nothing else")
                }
                return .note(intake: id, change: .remove(note: remove))
            }
            if let retype {
                guard text == nil, let kind else { throw CLIUsageError("intake note: --retype ID needs --kind KIND and no text") }
                return .note(intake: id, change: .retype(note: retype, kind: kind))
            }
            // An empty comment is a Highlight on the Mac, but a CLI note with no words and no
            // place to point at says nothing, so the text is required.
            guard let text else { throw CLIUsageError("intake note: missing the note's text") }
            if block != nil, checkpoint == nil { throw CLIUsageError("intake note: --block needs --checkpoint") }
            return .note(intake: id, change: .add(text: text, kind: kind ?? "comment", checkpoint: checkpoint,
                                                  block: block, quote: quote))

        case "start":
            let id = try intake(sub)
            let fidelity = try preset(try c.requirePositional("intake start: missing fidelity"), verb: "intake start")
            var file: String?
            try flags(sub) { flag, c in
                guard flag == "--config" else { return false }
                file = try c.require(after: flag)
                return true
            }
            if fidelity == singleTaskPreset, file != nil {
                throw CLIUsageError("intake start: a single task has no rounds to configure; use intake choose")
            }
            return .start(intake: id, preset: fidelity, configFile: file)

        case "retry":
            let id = try intake(sub)
            try flags(sub) { _, _ in false }
            return .retry(intake: id)

        case "tape":
            let id = try intake(sub)
            let word = try c.requirePositional("intake tape: missing command (step, next-major, to-review, pause, stop, extend or trim)")
            let command = try choice(word, of: tapeCommands, what: "the command", verb: "intake tape")
            try flags(sub) { _, _ in false }
            return .tape(intake: id, command: command)

        case "rounds":
            let id = try intake(sub)
            var edit = IntakeCommand.RoundsEdit()
            try flags(sub) { flag, c in
                switch flag {
                case "--config": edit.configFile = try c.require(after: flag)
                case "--refinement-cap": edit.refinementCap = try c.int(after: flag)
                case "--polish-cap": edit.polishCap = try c.int(after: flag)
                case "--fresh-eyes":
                    let word = try c.require(after: flag)
                    guard ["on", "off"].contains(word) else { throw CLIUsageError("--fresh-eyes expects on or off, got \"\(word)\"") }
                    edit.freshEyes = word == "on"
                default: return false
                }
                return true
            }
            if edit == IntakeCommand.RoundsEdit() {
                throw CLIUsageError("intake rounds: say what to change: --config FILE, --refinement-cap N, --polish-cap N or --fresh-eyes on|off")
            }
            if edit.configFile != nil, edit.refinementCap != nil || edit.polishCap != nil || edit.freshEyes != nil {
                throw CLIUsageError("intake rounds: --config replaces the whole config; give it alone")
            }
            return .rounds(intake: id, edit: edit)

        case "default-play":
            let id = try intake(sub)
            let word = try c.requirePositional("intake default-play: missing mode (step, next-major or to-review)")
            let mode = try choice(word, of: playModes, what: "the mode", verb: "intake default-play")
            try flags(sub) { _, _ in false }
            return .defaultPlay(intake: id, mode: mode)

        case "thread":
            return try parseThread(&c, token: &token)

        case "diff":
            let action = try c.requirePositional("intake diff: missing accept or reject")
            guard ["accept", "reject"].contains(action) else { throw CLIUsageError("intake diff: unknown subcommand \"\(action)\"") }
            let id = try intake("diff \(action)")
            let thread = try c.requirePositional("intake diff \(action): missing thread")
            let diff = c.optionalPositional()
            try flags("diff \(action)") { _, _ in false }
            return .diffDecide(intake: id, thread: thread, diff: diff, accept: action == "accept")

        case "reply":
            let id = try intake(sub)
            let task = try c.requirePositional("intake reply: missing task")
            var fields: [String] = []
            var note = ""
            try flags(sub) { flag, c in
                switch flag {
                case "--field": fields.append(try c.require(after: flag))
                case "--note": note = try c.require(after: flag)
                default: return false
                }
                return true
            }
            return .reply(intake: id, task: task, fields: fields, note: note)

        default:
            throw CLIUsageError("intake: unknown subcommand \"\(sub)\"")
        }
    }

    private static func parseThread(_ c: inout CLIArguments.Cursor, token: inout UUID?) throws -> IntakeCommand.Verb {
        let sub = try c.requirePositional("intake thread: missing subcommand (ls, show, send, answer or resolve)")
        let verb = "thread \(sub)"
        func flags(_ own: (String, inout CLIArguments.Cursor) throws -> Bool) throws {
            while let flag = c.nextFlag() {
                if flag == "--token" {
                    let text = try c.require(after: flag)
                    guard let id = UUID(uuidString: text) else { throw CLIUsageError("--token expects a UUID, got \"\(text)\"") }
                    token = id
                } else if try !own(flag, &c) {
                    throw CLIArguments.Cursor.unknownFlag(flag, in: "intake \(verb)")
                }
            }
        }
        switch sub {
        case "ls":
            let id = try c.requirePositional("intake thread ls: missing intake")
            try flags { _, _ in false }
            return .threadList(intake: id)
        case "show", "resolve", "stop":
            let id = try c.requirePositional("intake \(verb): missing intake")
            let thread = try c.requirePositional("intake \(verb): missing thread")
            try flags { _, _ in false }
            switch sub {
            case "show": return .threadShow(intake: id, thread: thread)
            case "stop": return .threadStop(intake: id, thread: thread)
            default: return .threadResolve(intake: id, thread: thread)
            }
        case "send":
            let id = try c.requirePositional("intake thread send: missing intake")
            let text = try c.requirePositional("intake thread send: missing the message")
            var thread: String?
            var anchor = WireThreadAnchor()
            try flags { flag, c in
                switch flag {
                case "--thread": thread = try c.require(after: flag)
                case "--checkpoint": anchor.checkpoint = try c.int(after: flag)
                case "--block": anchor.block = try c.int(after: flag)
                case "--quote": anchor.quote = try c.require(after: flag)
                default: return false
                }
                return true
            }
            if thread != nil, anchor != WireThreadAnchor() {
                throw CLIUsageError("intake thread send: a reply goes to its thread's own place; --checkpoint, --block and --quote are for a new thread")
            }
            if anchor.block != nil, anchor.checkpoint == nil { throw CLIUsageError("intake thread send: --block needs --checkpoint") }
            return .threadSend(intake: id, thread: thread, text: text, anchor: anchor == WireThreadAnchor() ? nil : anchor)
        case "answer":
            let id = try c.requirePositional("intake thread answer: missing intake")
            let thread = try c.requirePositional("intake thread answer: missing thread")
            let (answers, recommended) = try answerFlags(verb, flags: { _, own in try flags(own) })
            return .threadAnswer(intake: id, thread: thread, answers: answers, recommended: recommended)
        default:
            throw CLIUsageError("intake thread: unknown subcommand \"\(sub)\"")
        }
    }

    /// `--answer QUESTION=VALUE` (repeatable) and `--recommended`, shared by `answer` and
    /// `thread answer`.
    private static func answerFlags(
        _ verb: String, flags: (String, (String, inout CLIArguments.Cursor) throws -> Bool) throws -> Void
    ) throws -> ([String], Bool) {
        var answers: [String] = []
        var recommended = false
        try flags(verb) { flag, c in
            switch flag {
            case "--answer":
                let pair = try c.require(after: flag)
                guard pair.contains("=") else { throw CLIUsageError("--answer expects QUESTION=VALUE, got \"\(pair)\"") }
                answers.append(pair)
            case "--recommended": recommended = true
            default: return false
            }
            return true
        }
        guard !answers.isEmpty || recommended else {
            throw CLIUsageError("intake \(verb): give --answer QUESTION=VALUE for each question, or --recommended")
        }
        return (answers, recommended)
    }
}

extension CLICommand {
    /// What this command claims in its `hello`. The Mac withholds `project.intakes` and
    /// `project.swarm` events from a peer that has not, and `intake wait` is driven by them; every
    /// other command claims nothing, so `tail` and the rest see the stream they always did.
    /// `executionStates`: this build prints every intake `execution` value, so it gets them as they are, and `landingState`: it prints a landing as "Landing", where an app would otherwise say Executing.
    var advertisedCaps: [String] {
        switch self {
        case .intake: [FleetCapability.flightControl, FleetCapability.swarm, FleetCapability.namedPaths, FleetCapability.executionStates, FleetCapability.landingState]
        case .swarmControl, .swarm, .intakeTasks, .intakeEdit, .lifecycle:
            [FleetCapability.flightControl, FleetCapability.swarm, FleetCapability.executionStates, FleetCapability.landingState]
        default: []
        }
    }
}
