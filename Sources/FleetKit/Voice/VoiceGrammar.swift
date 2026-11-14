import Foundation

/// What the phone knows about the focused session when it parses an utterance.
public struct VoiceContext: Equatable, Sendable {
    /// The target's open prompt, if any.
    public var prompt: OpenPrompt?
    /// Which question of a `.question` form is being asked.
    public var questionIndex: Int
    public var planGate: WirePlanGate?
    /// `WireSession.acceptsTypedAnswers`.
    public var acceptsTypedAnswers: Bool
    /// The phone has restated an irreversible act and is waiting for "confirm".
    public var awaitingReadback: Bool
    public var hasTarget: Bool

    /// Public and explicit: Swift does not synthesize a public memberwise init.
    public init(
        prompt: OpenPrompt? = nil, questionIndex: Int = 0, planGate: WirePlanGate? = nil,
        acceptsTypedAnswers: Bool = false, awaitingReadback: Bool = false, hasTarget: Bool = true
    ) {
        self.prompt = prompt
        self.questionIndex = questionIndex
        self.planGate = planGate
        self.acceptsTypedAnswers = acceptsTypedAnswers
        self.awaitingReadback = awaitingReadback
        self.hasTarget = hasTarget
    }
}

public enum VoiceIntent: Equatable, Sendable {
    case stop, voiceOff, sayAgain, status, next, readIt, readMore, openIt
    case allow, deny
    /// Zero-based option indices into `questions[questionIndex].options`.
    case select([Int])
    /// "something else: ..." or any utterance for a free-text question.
    case other(String)
    case approvePlan, sendBack(String)
    case interrupt, confirm
    case prompt(String)
    case noMatch
}

/// The closed grammar of spec 4.6, as a pure function.
///
/// **Command words match the WHOLE normalized utterance** (lowercase, punctuation removed,
/// whitespace collapsed, a leading or trailing "please" ignored). "what's the status of the
/// build" is therefore a prompt for the agent, not the `status` command: a command word inside
/// a sentence is far more often part of a request than a command. Only "send back ..." and
/// "something else ..." are prefix forms, because they carry a payload.
///
/// **Ambiguity is `.noMatch`, never a guess.** The phone retries, then points at the screen;
/// a wrong answer sent to an agent is worse than asking again.
public enum VoiceGrammar {
    public static func parse(_ utterance: String, in context: VoiceContext) -> VoiceIntent {
        let words = normalize(utterance)
        let norm = words.joined(separator: " ")
        if norm.isEmpty { return .noMatch }

        // 1. Global words always win, even during a readback and with no target.
        if let global = globals[norm] { return global }

        // 2. A readback accepts "confirm" and nothing else. "yes" and "roger" are refused on
        // purpose (spec 4.7).
        if context.awaitingReadback { return norm == "confirm" ? .confirm : .noMatch }

        guard context.hasTarget else { return .noMatch }

        // A sign-in is finished on the screen; nothing but a global word applies.
        if case .signIn? = context.prompt { return .noMatch }

        // 3. Permission.
        if case .permission? = context.prompt {
            if ["allow", "yes", "approve"].contains(norm) { return .allow }
            if ["deny", "no"].contains(norm) { return .deny }
        }

        // 4. Question.
        if case .question(_, let questions)? = context.prompt,
           questions.indices.contains(context.questionIndex) {
            let q = questions[context.questionIndex]
            if q.isAnswerable {
                if q.freeTextOnly {
                    return context.acceptsTypedAnswers ? .other(utterance.trimmed) : .noMatch
                }
                if q.allowsOther, context.acceptsTypedAnswers,
                   let rest = payload(after: "something\\s+else", in: utterance) {
                    return rest.isEmpty ? .noMatch : .other(rest)
                }
                if let picked = numbers(in: words) {
                    guard !picked.isEmpty, picked.count == 1 || q.multiSelect,
                          picked.allSatisfy({ $0 < q.options.count }), Set(picked).count == picked.count
                    else { return .noMatch }
                    return .select(picked)
                }
                if let index = uniqueLabel(norm, in: q.options) { return .select([index]) }
            }
        }

        // 5. Plan gate.
        if context.planGate != nil {
            if ["approve", "approve plan", "approve the plan"].contains(norm) { return .approvePlan }
            if let feedback = payload(after: "send\\s+back", in: utterance) {
                return feedback.isEmpty ? .noMatch : .sendBack(feedback)
            }
        }

        // 6. Interrupt.
        if norm == "interrupt" || norm == "cancel that" { return .interrupt }

        // 7. Anything else: a question the card is asking must not be answered by free text
        // (that would send the agent a prompt in place of the answer), so it is a miss.
        if context.prompt != nil || context.planGate != nil { return .noMatch }
        return .prompt(utterance)
    }

    // MARK: vocabulary

    private static let globals: [String: VoiceIntent] = [
        "stop": .stop, "quiet": .stop,
        "voice off": .voiceOff,
        "say again": .sayAgain,
        "whos waiting": .status, "who is waiting": .status, "status": .status,
        "next": .next,
        "read it": .readIt, "read more": .readMore, "more": .readMore,
        "open it": .openIt,
    ]

    private static let cardinals: [String: Int] = [
        "one": 1, "two": 2, "three": 3, "four": 4, "five": 5,
        "six": 6, "seven": 7, "eight": 8, "nine": 9,
    ]
    private static let ordinals: [String: Int] = [
        "first": 1, "second": 2, "third": 3, "fourth": 4, "fifth": 5,
        "sixth": 6, "seventh": 7, "eighth": 8, "ninth": 9,
    ]

    // MARK: Picking a session by name

    /// What a name said with no session in focus picks out.
    public enum SessionMatch: Equatable, Sendable {
        case one(UUID)
        case many([UUID])
        case none
    }

    /// Lead-ins that may come before a name: "talk to seed", "switch to the auth tab".
    private static let nameLeadIns: [[String]] = [
        ["talk", "to"], ["switch", "to"], ["go", "to"], ["select"], ["open"], ["focus"],
    ]

    /// The session whose title the utterance names, with no session in focus.
    ///
    /// Tried in order, the first step with any match deciding: the whole title; a run of
    /// whole words inside the title ("login bug" in "Fix the login bug"); then the same two
    /// with a small spelling slack (edit distance up to a fifth of the name, none under four
    /// letters), for a recogniser that heard "seat" for "Seed". Several matches in a step is
    /// `.many`, never a guess, so the phone can ask which.
    public static func matchSession(_ utterance: String, among sessions: [(id: UUID, title: String)]) -> SessionMatch {
        var words = normalize(utterance)
        if let lead = nameLeadIns.first(where: { words.starts(with: $0) }) { words.removeFirst(lead.count) }
        if words.first == "the" { words.removeFirst() }
        if let last = words.last, ["session", "tab"].contains(last), words.count > 1 { words.removeLast() }
        let said = words.joined(separator: " ")
        guard !said.isEmpty else { return .none }

        let titled = sessions.map { (id: $0.id, words: normalize($0.title)) }.filter { !$0.words.isEmpty }
        func windows(_ title: [String]) -> [String] {
            guard title.count >= words.count else { return [] }
            return (0...(title.count - words.count)).map { title[$0..<($0 + words.count)].joined(separator: " ") }
        }
        let slack = said.count < 4 ? 0 : max(1, said.count / 5)
        let steps: [([String]) -> Bool] = [
            { $0.joined(separator: " ") == said },
            { windows($0).contains(said) },
            { editDistance($0.joined(separator: " "), said) <= slack },
            { windows($0).contains { editDistance($0, said) <= slack } },
        ]
        for step in steps {
            let hits = titled.filter { step($0.words) }.map(\.id)
            if hits.count == 1 { return .one(hits[0]) }
            if hits.count > 1 { return .many(hits) }
        }
        return .none
    }

    // MARK: helpers

    /// Lowercase, apostrophes dropped ("who's" -> "whos"), other punctuation to spaces,
    /// whitespace collapsed, a leading or trailing "please" removed.
    private static func normalize(_ s: String) -> [String] {
        var out = ""
        for ch in s.lowercased() {
            if ch == "'" || ch == "\u{2019}" { continue }
            out.append(ch.isLetter || ch.isNumber ? ch : " ")
        }
        var words = out.split(whereSeparator: { $0 == " " }).map(String.init)
        if words.first == "please" { words.removeFirst() }
        if words.last == "please" { words.removeLast() }
        return words
    }

    /// `rest` of the ORIGINAL text after a prefix phrase, for the two prefix forms. Nil when
    /// the utterance does not start with the phrase (optionally after "please").
    private static func payload(after phrase: String, in utterance: String) -> String? {
        let pattern = "^\\s*(?:please[\\s,]+)?" + phrase + "\\b[\\s,:;.\\-]*(.*)$"
        guard let re = try? NSRegularExpression(
            pattern: pattern, options: [.caseInsensitive, .dotMatchesLineSeparators]),
              let m = re.firstMatch(
                in: utterance, range: NSRange(utterance.startIndex..., in: utterance)),
              let r = Range(m.range(at: 1), in: utterance)
        else { return nil }
        // A spoken "please" at the end is politeness, not part of the feedback or answer.
        var words = String(utterance[r]).trimmed.split(separator: " ").map(String.init)
        if let last = words.last, last.lowercased().trimmingCharacters(in: .punctuationCharacters) == "please" {
            words.removeLast()
        }
        return words.joined(separator: " ").trimmingCharacters(in: CharacterSet(charactersIn: ",;: "))
    }

    /// Zero-based indices when every word is a number ("two", "2", "second", "option two",
    /// "one and three"); nil when any word is something else.
    private static func numbers(in words: [String]) -> [Int]? {
        var ws = words[...]
        if let f = ws.first, f == "option" || f == "number" { ws = ws.dropFirst() }
        var picked: [Int] = []
        for w in ws {
            if w == "and" { continue }
            if let n = cardinals[w] ?? ordinals[w] ?? (w.count == 1 ? Int(w) : nil), n >= 1 {
                picked.append(n - 1)
            } else if let n = Int(w), n >= 1 {
                picked.append(n - 1)  // multi-digit: out of range, caught by the caller
            } else if w == "0" {
                picked.append(-1)  // reads as a number, and is out of range
            } else {
                return nil
            }
        }
        return picked.isEmpty ? nil : picked.map { $0 < 0 ? Int.max : $0 }
    }

    /// The one option whose normalized label equals the utterance, or is within
    /// `max(1, label.count / 5)` edits of it. An exact match beats near ones; two near
    /// matches are ambiguous and give nil.
    ///
    /// **Short labels (under 4 characters) match exactly only**: one edit turns "no" or "so"
    /// into "Go", and a wrong pick is worse than a retry. **A trailing parenthetical is
    /// dropped from the label first**, since "Go (Recommended)" is read aloud as "Go".
    private static func uniqueLabel(_ norm: String, in options: [PromptQuestion.Option]) -> Int? {
        let labels = options.map { option -> String in
            let bare = option.label.replacingOccurrences(
                of: "\\s*[(\\[][^()\\[\\]]*[)\\]]\\s*$", with: "", options: .regularExpression)
            let words = normalize(bare.isEmpty ? option.label : bare)
            return words.joined(separator: " ")
        }
        let exact = labels.indices.filter { labels[$0] == norm }
        if exact.count == 1 { return exact[0] }
        if exact.count > 1 { return nil }
        let near = labels.indices.filter {
            !labels[$0].isEmpty && editDistance(labels[$0], norm) <= (labels[$0].count < 4 ? 0 : max(1, labels[$0].count / 5))
        }
        return near.count == 1 ? near[0] : nil
    }

    private static func editDistance(_ a: String, _ b: String) -> Int {
        let a = Array(a), b = Array(b)
        if a.isEmpty { return b.count }
        if b.isEmpty { return a.count }
        var prev = Array(0...b.count)
        for i in 1...a.count {
            var cur = [i] + Array(repeating: 0, count: b.count)
            for j in 1...b.count {
                cur[j] = min(prev[j] + 1, cur[j - 1] + 1, prev[j - 1] + (a[i - 1] == b[j - 1] ? 0 : 1))
            }
            prev = cur
        }
        return prev[b.count]
    }
}

private extension String {
    var trimmed: String { trimmingCharacters(in: .whitespacesAndNewlines) }
}
