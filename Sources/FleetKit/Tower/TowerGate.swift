import Foundation

// The gate between what the model chose and what the fleet does. The model is a suggester: it
// can name a session that does not exist, pick option 9 of 3, or "allow" a request that has
// since been replaced by a worse one. Everything it says is checked here, in code, against a
// snapshot of the fleet, so no wording of a prompt can talk the tower into a destructive act.

/// A snapshot of the fleet, built by the app for one turn.
public struct TowerFleetView: Equatable, Sendable {
    public struct Session: Equatable, Sendable {
        public var id: UUID
        /// What the model calls it ("s1"); the model never sees a UUID.
        public var handle: String
        public var name: String
        /// "idle", "busy" or "waiting".
        public var activity: String
        /// The id of whatever the session is waiting on (a question, permission or plan call).
        public var openCall: String?
        public var optionCount: Int?
        public var optionLabels: [String]
        public var acceptsTyped: Bool
        public var isPermission: Bool
        public var planCall: String?
        /// What an open permission would do ("run git push"), so the held line says it.
        public var requestSummary: String?
        /// The project the session is filed under and the agent it runs, for the model's
        /// context only: "open a session in Billing" and "the codex one" need them, the gate
        /// does not.
        public var project: String
        public var agent: String

        public init(id: UUID, handle: String, name: String, activity: String, openCall: String? = nil,
                    optionCount: Int? = nil, optionLabels: [String] = [], acceptsTyped: Bool = false,
                    isPermission: Bool = false, planCall: String? = nil, requestSummary: String? = nil,
                    project: String = "", agent: String = "") {
            self.id = id
            self.handle = handle
            self.name = name
            self.activity = activity
            self.openCall = openCall
            self.optionCount = optionCount
            self.optionLabels = optionLabels
            self.acceptsTyped = acceptsTyped
            self.isPermission = isPermission
            self.planCall = planCall
            self.requestSummary = requestSummary
            self.project = project
            self.agent = agent
        }
    }

    public var sessions: [Session]
    /// Every open project, a project with no sessions included, so "open one in Docs" can name it.
    public var projects: [String]
    public init(sessions: [Session], projects: [String] = []) {
        self.sessions = sessions
        self.projects = projects
    }
}

public struct TowerResolved: Equatable, Sendable {
    public var action: TowerAction
    public var session: UUID?
    /// The open call the action was checked against; a later check compares it again.
    public var call: String?
    public init(action: TowerAction, session: UUID? = nil, call: String? = nil) {
        self.action = action
        self.session = session
        self.call = call
    }
}

public enum TowerStep: Equatable, Sendable {
    /// Safe now.
    case run(TowerResolved)
    /// Needs a spoken yes.
    case hold(TowerResolved, line: String)
    /// The action cannot be trusted as given; say this and wait.
    case ask(String)
}

public enum TowerGate {
    public static func check(_ actions: [TowerAction], in view: TowerFleetView, lastRead: TowerReadRef?) -> [TowerStep] {
        actions.map { step(for: $0, in: view, lastRead: lastRead) }
    }

    /// Re-checks a held action at "yes". The fleet moves while the person thinks: a permission
    /// replaced in between must not be allowed on the strength of a yes to the old one.
    public static func confirm(_ held: TowerResolved, in view: TowerFleetView) -> TowerStep {
        guard let id = held.session, let s = view.sessions.first(where: { $0.id == id }) else {
            return .ask("That session is gone.")
        }
        switch held.action {
        case .close:
            return .run(TowerResolved(action: held.action, session: s.id))
        case .allow:
            guard let call = permissionCall(s) else { return .ask("\(s.name) isn't waiting on a request.") }
            let r = TowerResolved(action: held.action, session: s.id, call: call)
            return call == held.call ? .run(r) : .hold(r, line: allowLine(s))
        case .approvePlan:
            guard let call = s.planCall else { return .ask("\(s.name) has no plan waiting.") }
            let r = TowerResolved(action: held.action, session: s.id, call: call)
            return call == held.call ? .run(r) : .hold(r, line: "Approve \(s.name)'s plan?")
        default:
            // Nothing else is ever held; a stray one is checked afresh rather than trusted.
            return step(for: held.action, in: view, lastRead: nil)
        }
    }

    // MARK: per action

    private static func step(for action: TowerAction, in view: TowerFleetView, lastRead: TowerReadRef?) -> TowerStep {
        switch action {
        case .open, .repeatLast:
            return .run(TowerResolved(action: action))
        case .investigate(let handles, _):
            for h in handles where find(h, in: view) == nil { return unknown(h, view) }
            return .run(TowerResolved(action: action))
        case .prompt(let h, _, _), .select(let h):
            guard let s = find(h, in: view) else { return unknown(h, view) }
            return .run(TowerResolved(action: action, session: s.id))
        case .close(let h):
            guard let s = find(h, in: view) else { return unknown(h, view) }
            return .hold(TowerResolved(action: action, session: s.id), line: "Close \(s.name)?")
        case .interrupt(let h):
            guard let s = find(h, in: view) else { return unknown(h, view) }
            // A key sent to an idle session lands in its prompt as text, so refuse it.
            if s.activity == "idle" { return .ask("\(s.name) isn't working on anything.") }
            return .run(TowerResolved(action: action, session: s.id))
        case .allow(let h):
            guard let s = find(h, in: view) else { return unknown(h, view) }
            guard let call = permissionCall(s) else { return .ask("\(s.name) isn't waiting on a request.") }
            let r = TowerResolved(action: action, session: s.id, call: call)
            // Only a request the person just heard read aloud runs on a bare "allow".
            if let lr = lastRead, lr.session == s.id, lr.callID == call { return .run(r) }
            return .hold(r, line: allowLine(s))
        case .deny(let h):
            guard let s = find(h, in: view) else { return unknown(h, view) }
            guard let call = permissionCall(s) else { return .ask("\(s.name) isn't waiting on a request.") }
            return .run(TowerResolved(action: action, session: s.id, call: call))
        case .approvePlan(let h, _):
            guard let s = find(h, in: view) else { return unknown(h, view) }
            guard let call = s.planCall else { return .ask("\(s.name) has no plan waiting.") }
            return .hold(TowerResolved(action: action, session: s.id, call: call), line: "Approve \(s.name)'s plan?")
        case .sendBackPlan(let h, _):
            guard let s = find(h, in: view) else { return unknown(h, view) }
            guard let call = s.planCall else { return .ask("\(s.name) has no plan waiting.") }
            return .run(TowerResolved(action: action, session: s.id, call: call))
        case .answer(let h, let option, let label, let text):
            guard let s = find(h, in: view) else { return unknown(h, view) }
            return answer(action, s, option: option, label: label, text: text)
        }
    }

    private static func answer(_ action: TowerAction, _ s: TowerFleetView.Session, option: Int?, label: String?,
                              text: String?) -> TowerStep {
        guard let call = s.openCall, !s.isPermission else { return .ask("\(s.name) isn't asking anything.") }
        // Zero is the Mac's port saying no one spoken option can answer this dialog (several
        // questions, a multi-select, one the driver cannot reach). "Billing has 0 options. Which
        // one?" would ask for a choice that does not exist, again on every try.
        if s.optionCount == 0 { return .ask("\(s.name)'s question has to be answered at the Mac.") }
        let count = s.optionCount ?? s.optionLabels.count
        func resolved(_ o: Int?) -> TowerStep {
            guard case .answer(let h, _, let l, let t) = action else { return .ask("Which one?") }
            return .run(TowerResolved(action: .answer(session: h, option: o, label: l, text: t), session: s.id, call: call))
        }
        if let o = option {
            return (1...max(count, 1)).contains(o) && count > 0 ? resolved(o) : .ask(optionsLine(s))
        }
        if let l = label {
            // Exact only: "the second one" is the model's guess, and a guess here answers the wrong question.
            if let i = s.optionLabels.firstIndex(where: { $0.caseInsensitiveCompare(l) == .orderedSame }) {
                return resolved(i + 1)
            }
            return .ask(optionsLine(s))
        }
        if text != nil {
            return s.acceptsTyped ? resolved(nil) : .ask(optionsLine(s, needing: true))
        }
        return .ask(optionsLine(s))
    }

    // MARK: helpers

    private static func permissionCall(_ s: TowerFleetView.Session) -> String? {
        s.isPermission ? s.openCall : nil
    }

    private static func allowLine(_ s: TowerFleetView.Session) -> String {
        if let what = s.requestSummary, !what.isEmpty { return "Allow \(s.name) to \(what)?" }
        return "Allow \(s.name)'s request?"
    }

    private static func optionsLine(_ s: TowerFleetView.Session, needing: Bool = false) -> String {
        let n = s.optionCount ?? s.optionLabels.count
        guard !s.optionLabels.isEmpty else { return "\(s.name) has \(n) options. Which one?" }
        let list = s.optionLabels.joined(separator: ", ")
        if needing { return "\(s.name) needs one of its options: \(list). Which one?" }
        return "\(s.name) has \(n) options: \(list). Which one?"
    }

    /// Handle first; an exact name second, because the model sometimes writes the name.
    private static func find(_ ref: String, in view: TowerFleetView) -> TowerFleetView.Session? {
        let r = ref.trimmingCharacters(in: .whitespaces)
        return view.sessions.first { $0.handle.caseInsensitiveCompare(r) == .orderedSame }
            ?? view.sessions.first { $0.name.caseInsensitiveCompare(r) == .orderedSame }
    }

    /// A session the model could not name becomes a question that offers real sessions, never a
    /// guess at which. A misheard name ("bill in") offers the nearest names; a bare handle miss
    /// ("s9") carries no name to compare, so it offers the first two.
    private static func unknown(_ ref: String, _ view: TowerFleetView) -> TowerStep {
        let said = squash(ref)
        var names = view.sessions.prefix(2).map(\.name)
        let isHandle = said.range(of: #"^s\d+$"#, options: .regularExpression) != nil
        if !isHandle, !said.isEmpty {
            let scored = view.sessions.compactMap { s -> (String, Int)? in
                let n = squash(s.name)
                guard !n.isEmpty else { return nil }
                // A name that starts with, or is started by, what was said is the closest there is.
                if n.hasPrefix(said) || said.hasPrefix(n) { return (s.name, 0) }
                let d = editDistance(n, said)
                // Too far apart is noise: offering it would be the first-two fallback in disguise.
                return Double(d) <= 0.7 * Double(max(n.count, said.count)) ? (s.name, d) : nil
            }
            let near = scored.enumerated().sorted { ($0.element.1, $0.offset) < ($1.element.1, $1.offset) }
                .prefix(2).map(\.element.0)
            if !near.isEmpty { names = Array(near) }
        }
        switch names.count {
        case 0: return .ask("Which session?")
        case 1: return .ask("Did you mean \(names[0])?")
        default: return .ask("\(names[0]) or \(names[1])?")
        }
    }

    private static func squash(_ s: String) -> String {
        String(s.lowercased().filter { $0.isLetter || $0.isNumber })
    }

    private static func editDistance(_ a: String, _ b: String) -> Int {
        let a = Array(a), b = Array(b)
        var prev = Array(0...b.count)
        for i in 1...max(a.count, 1) where !a.isEmpty {
            var cur = [i]
            for j in 1...max(b.count, 1) where !b.isEmpty {
                cur.append(min(prev[j] + 1, cur[j - 1] + 1, prev[j - 1] + (a[i - 1] == b[j - 1] ? 0 : 1)))
            }
            prev = cur
        }
        return prev.last ?? 0
    }
}
