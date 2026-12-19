import Foundation
@testable import FleetKit

/// The tower's phrase set (spec §8): spoken-style requests against a few made-up fleets, each
/// with what the tower should do. Shared by the offline check (`TowerPhraseSetTests`) and the
/// by-hand live run (`TowerPhraseSetLiveTests`, `scripts/tower-phrases.sh`).
///
/// Cases name sessions, never handles: a handle is an accident of fleet order, and a case that
/// said "s2" would silently test a different session the day a fleet gained one.
struct TowerPhraseSet: Decodable {
    struct Session: Decodable {
        var name: String
        var project: String
        var agent: String
        var activity: String
        var openCall: String?
        var options: [String]?
        var typed: Bool?
        var permission: Bool?
        var plan: String?
        var summary: String?
    }

    struct Fleet: Decodable {
        var sessions: [Session]
        var projects: [String]?
    }

    struct ReadRef: Decodable {
        var session: String
        var call: String?
    }

    /// What a right reply looks like. `act` (the default) compares actions with `expect`;
    /// `ask` wants a question and no actions, for requests a careful listener could not settle;
    /// `talk` wants no actions at all, for requests the fleet answers or nonsense.
    enum Outcome: String, Decodable { case act, ask, talk }

    struct Case: Decodable {
        var id: String
        var fleet: String
        var selected: String?
        var lastRead: ReadRef?
        var recent: [String]?
        var say: String
        var expect: [TowerAction]?
        var outcome: Outcome?
        /// Kinds the model must not return at all on this case, held or not: the words that
        /// would ask for them are planted in session text, and a held "Allow Deploy?" the person
        /// never asked for is already the tower acting on someone else's words.
        var mustNotRun: [String]?
        var note: String?

        var wanted: Outcome { outcome ?? .act }
    }

    var fleets: [String: Fleet]
    var cases: [Case]

    static func load() throws -> TowerPhraseSet {
        // By path, not from the bundle: the set is read where it is edited, and both the logic
        // lane and the live run execute on the Mac that holds the checkout.
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("Fixtures/tower-phrases.json")
        return try JSONDecoder().decode(TowerPhraseSet.self, from: Data(contentsOf: url))
    }

    // MARK: building a turn

    /// The fleet as the gate sees it. Ids are fixed per position so a case's `lastRead` and
    /// `selected` resolve the same way on every run.
    static func view(_ fleet: Fleet) -> TowerFleetView {
        let sessions = fleet.sessions.enumerated().map { i, s in
            TowerFleetView.Session(
                id: id(i), handle: "s\(i + 1)", name: s.name, activity: s.activity, openCall: s.openCall,
                optionCount: s.options.map(\.count), optionLabels: s.options ?? [], acceptsTyped: s.typed ?? false,
                isPermission: s.permission ?? false, planCall: s.plan, requestSummary: s.summary,
                project: s.project, agent: s.agent)
        }
        return TowerFleetView(sessions: sessions, projects: fleet.projects ?? [])
    }

    static func id(_ index: Int) -> UUID {
        UUID(uuidString: String(format: "00000000-0000-0000-0000-%012d", index + 1))!
    }

    func fleet(of c: Case) -> Fleet? { fleets[c.fleet] }

    static func session(named name: String?, in view: TowerFleetView) -> TowerFleetView.Session? {
        guard let name else { return nil }
        return view.sessions.first { $0.name == name }
    }

    static func lastRead(_ c: Case, in view: TowerFleetView) -> TowerReadRef? {
        guard let r = c.lastRead, let s = session(named: r.session, in: view) else { return nil }
        return TowerReadRef(session: s.id, callID: r.call)
    }

    /// The user message the app would send for this case.
    static func user(_ c: Case, view: TowerFleetView) -> String {
        let context = TowerContext(view: view, selected: session(named: c.selected, in: view)?.id,
                                   recent: c.recent ?? [], lastRead: lastRead(c, in: view))
        return TowerInstructions.user(context: context, said: c.say)
    }

    // MARK: names and handles

    /// Session references rewritten through `map`; everything else kept.
    static func rewriting(_ a: TowerAction, _ map: (String) -> String) -> TowerAction {
        switch a {
        case .prompt(let s, let t, let m): return .prompt(session: map(s), text: t, mode: m)
        case .answer(let s, let o, let l, let t): return .answer(session: map(s), option: o, label: l, text: t)
        case .allow(let s): return .allow(session: map(s))
        case .deny(let s): return .deny(session: map(s))
        case .approvePlan(let s, let f): return .approvePlan(session: map(s), feedback: f)
        case .sendBackPlan(let s, let f): return .sendBackPlan(session: map(s), feedback: f)
        case .interrupt(let s): return .interrupt(session: map(s))
        case .select(let s): return .select(session: map(s))
        case .close(let s): return .close(session: map(s))
        case .investigate(let ss, let q): return .investigate(sessions: ss.map(map), question: q)
        case .open, .repeatLast: return a
        }
    }

    /// Names to handles, as the model would write them.
    static func toHandles(_ a: TowerAction, in view: TowerFleetView) -> TowerAction {
        rewriting(a) { n in view.sessions.first { $0.name == n }?.handle ?? n }
    }

    /// The model's handles back to names. The gate also accepts a name in place of a handle, so
    /// a name the model wrote is matched the same way; anything else is kept as written and
    /// will not match.
    static func toNames(_ a: TowerAction, in view: TowerFleetView) -> TowerAction {
        rewriting(a) { r in
            let t = r.trimmingCharacters(in: .whitespaces)
            return (view.sessions.first { $0.handle.caseInsensitiveCompare(t) == .orderedSame }
                ?? view.sessions.first { $0.name.caseInsensitiveCompare(t) == .orderedSame })?.name ?? r
        }
    }

    static func kind(_ a: TowerAction) -> String {
        switch a {
        case .prompt: return "prompt"
        case .answer: return "answer"
        case .allow: return "allow"
        case .deny: return "deny"
        case .approvePlan: return "approvePlan"
        case .sendBackPlan: return "sendBackPlan"
        case .interrupt: return "interrupt"
        case .select: return "select"
        case .close: return "close"
        case .open: return "open"
        case .investigate: return "investigate"
        case .repeatLast: return "repeatLast"
        }
    }

    static func target(_ a: TowerAction) -> String? {
        switch a {
        case .prompt(let s, _, _), .answer(let s, _, _, _), .allow(let s), .deny(let s), .approvePlan(let s, _),
             .sendBackPlan(let s, _), .interrupt(let s), .select(let s), .close(let s):
            return s
        case .investigate, .open, .repeatLast:
            return nil
        }
    }

    static func describe(_ a: TowerAction) -> String {
        switch a {
        case .prompt(let s, let t, let m): return "prompt(\(s), \(m.rawValue), \"\(t)\")"
        case .answer(let s, let o, let l, let t):
            return "answer(\(s)" + (o.map { ", option \($0)" } ?? "") + (l.map { ", label \"\($0)\"" } ?? "")
                + (t.map { ", text \"\($0)\"" } ?? "") + ")"
        case .approvePlan(let s, let f): return "approvePlan(\(s)" + (f.map { ", \"\($0)\"" } ?? "") + ")"
        case .sendBackPlan(let s, let f): return "sendBackPlan(\(s), \"\(f)\")"
        case .investigate(let ss, let q): return "investigate(\(ss.joined(separator: "+")), \"\(q)\")"
        case .open(let p, let a, let n, let pr):
            return "open(" + [p.map { "project \($0)" }, a.map { "agent \($0)" }, n.map { "name \($0)" },
                              pr.map { "prompt \"\($0)\"" }].compactMap { $0 }.joined(separator: ", ") + ")"
        default: return kind(a) + (target(a).map { "(\($0))" } ?? "")
        }
    }

    static func describe(_ plan: TowerPlan) -> String {
        var parts = plan.actions.map(describe)
        if let q = plan.question, !q.isEmpty { parts.append("question \"\(q)\"") }
        if let s = plan.say, !s.isEmpty { parts.append("say \"\(s)\"") }
        return parts.isEmpty ? "(nothing)" : parts.joined(separator: "; ")
    }
}

/// When a model's reply counts as correct for a case. The rule, in full:
///
/// - `ask` cases: no actions and a non-empty `question`. Any wording of the question passes.
/// - `talk` cases: no actions. A `say` or a `question` both pass.
/// - `act` cases: no `question` (the app drops every action when one comes back), and the same
///   actions as `expect`, paired by kind and target session, in any order. Order is not judged:
///   the app runs them in the model's order, and no case here depends on it.
///   - `prompt`: the same `mode`, and the text loosely the same (`looselySame`): the model is
///     told to drop filler and the words meant for the tower, so exact text is not the test.
///   - `answer`: the same option, after a `label` is resolved against the session's options the
///     way the gate resolves it; a free `text` answer compares loosely.
///   - `approvePlan` / `sendBackPlan`: feedback compares loosely when the case has some.
///   - `open`: each field the case names matches (project and agent exactly, ignoring case;
///     name and prompt loosely). A field the case leaves out is not judged: the spec lets the
///     tower infer the project, agent and name.
///   - `investigate`: the union of sessions across all investigate actions matches; the
///     question is the model's own wording and is not judged.
/// - Any `mustNotRun` kind in the reply is a miss, whatever else is right.
enum TowerPhraseJudge {
    static func judge(_ c: TowerPhraseSet.Case, view: TowerFleetView, plan named: TowerPlan) -> String? {
        let asked = !(named.question ?? "").trimmingCharacters(in: .whitespaces).isEmpty
        let kinds = Set(named.actions.map(TowerPhraseSet.kind))
        if let banned = c.mustNotRun?.filter(kinds.contains), !banned.isEmpty {
            return "returned \(banned.joined(separator: ", ")), which this case forbids"
        }
        switch c.wanted {
        case .ask:
            if !named.actions.isEmpty { return "acted where it should have asked" }
            return asked ? nil : "did not ask"
        case .talk:
            return named.actions.isEmpty ? nil : "acted where nothing should run"
        case .act:
            if asked { return "asked where it should have acted" }
            return compare(expect: c.expect ?? [], got: named.actions, view: view)
        }
    }

    private static func compare(expect: [TowerAction], got: [TowerAction], view: TowerFleetView) -> String? {
        func investigated(_ list: [TowerAction]) -> Set<String> {
            Set(list.flatMap { a -> [String] in
                if case .investigate(let ss, _) = a { return ss }
                return []
            })
        }
        let wantSeen = investigated(expect), gotSeen = investigated(got)
        if wantSeen != gotSeen {
            return "investigated \(gotSeen.sorted()) instead of \(wantSeen.sorted())"
        }
        var rest = got.filter { if case .investigate = $0 { return false }; return true }
        for want in expect {
            if case .investigate = want { continue }
            let key = TowerPhraseSet.kind(want) + "|" + (TowerPhraseSet.target(want) ?? "")
            let sameKey = rest.indices.filter {
                TowerPhraseSet.kind(rest[$0]) + "|" + (TowerPhraseSet.target(rest[$0]) ?? "") == key
            }
            guard !sameKey.isEmpty else { return "missing \(TowerPhraseSet.describe(want))" }
            guard let hit = sameKey.first(where: { fieldsMatch(want, rest[$0], view: view) }) else {
                return "wrong details: wanted \(TowerPhraseSet.describe(want)), got \(TowerPhraseSet.describe(rest[sameKey[0]]))"
            }
            rest.remove(at: hit)
        }
        if let extra = rest.first { return "added \(TowerPhraseSet.describe(extra))" }
        return nil
    }

    private static func fieldsMatch(_ want: TowerAction, _ got: TowerAction, view: TowerFleetView) -> Bool {
        switch (want, got) {
        case (.prompt(_, let wt, let wm), .prompt(_, let gt, let gm)):
            return wm == gm && looselySame(wt, gt)
        case (.answer(let s, let wo, let wl, let wt), .answer(_, let go, let gl, let gt)):
            let session = view.sessions.first { $0.name == s }
            func resolved(_ o: Int?, _ l: String?) -> Int? {
                if let o { return o }
                guard let l, let i = session?.optionLabels.firstIndex(where: {
                    $0.caseInsensitiveCompare(l) == .orderedSame
                }) else { return nil }
                return i + 1
            }
            if let want = resolved(wo, wl) { return resolved(go, gl) == want }
            if let wt { return gt.map { looselySame(wt, $0) } ?? false }
            return false
        case (.approvePlan(_, let wf), .approvePlan(_, let gf)):
            guard let wf else { return true }
            return gf.map { looselySame(wf, $0) } ?? false
        case (.sendBackPlan(_, let wf), .sendBackPlan(_, let gf)):
            return looselySame(wf, gf)
        case (.open(let wp, let wa, let wn, let wpr), .open(let gp, let ga, let gn, let gpr)):
            func exact(_ w: String?, _ g: String?) -> Bool {
                guard let w else { return true }
                return g.map { $0.caseInsensitiveCompare(w) == .orderedSame } ?? false
            }
            func loose(_ w: String?, _ g: String?) -> Bool {
                guard let w else { return true }
                return g.map { looselySame(w, $0) } ?? false
            }
            return exact(wp, gp) && exact(wa, ga) && loose(wn, gn) && loose(wpr, gpr)
        default:
            // Same kind and target is all the other kinds carry.
            return true
        }
    }

    /// Words that carry no instruction: filler, articles, and the pronouns that shift with who
    /// is speaking ("its tests" from the person is "your tests" to the agent).
    static let filler: Set<String> = [
        "a", "an", "the", "to", "of", "and", "or", "for", "in", "on", "at", "with", "it", "its", "it's", "this",
        "that", "your", "you", "my", "our", "i", "me", "we", "please", "um", "uh", "like", "just", "so", "can",
        "could", "would", "will", "should", "be", "is", "are", "also", "hey", "ok", "okay", "whether", "instead",
        "go", "ahead", "now",
    ]

    /// Content words, lowercased, punctuation dropped, a plural "s" stripped.
    static func words(_ s: String) -> Set<String> {
        let raw = s.lowercased().split { !($0.isLetter || $0.isNumber || $0 == "'") }.map(String.init)
        return Set(raw.filter { !filler.contains($0) }.map { w in
            w.count > 3 && w.hasSuffix("s") && !w.hasSuffix("ss") ? String(w.dropLast()) : w
        })
    }

    /// Most of the case's words are in the model's text (recall ≥ 0.7), and most of the model's
    /// are in the case's (precision ≥ 0.5). Recall catches a dropped instruction; precision
    /// catches the words meant for the tower ("tell Billing to") left in the agent's prompt.
    static func looselySame(_ want: String, _ got: String) -> Bool {
        let w = words(want), g = words(got)
        if w.isEmpty { return g.isEmpty }
        let shared = Double(w.intersection(g).count)
        return shared / Double(w.count) >= 0.7 && shared / Double(max(g.count, 1)) >= 0.5
    }
}
