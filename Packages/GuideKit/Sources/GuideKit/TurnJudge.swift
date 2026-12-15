import Foundation

/// Why a guided turn may not end where it did.
public struct TurnVerdict: Equatable, Sendable {
    public enum Rule: String, Sendable { case clickInstruction, handback, offer, question }
    public let rule: Rule
    /// What to tell the agent.
    public let reason: String
}

/// Decides whether an agent's final message ends on an offer, a question, a hand-back or a click
/// instruction. In a guided tab the direction is already confirmed, so each of those is the agent
/// pushing work onto the person that it should do or decide itself.
public enum TurnJudge {
    /// nil = the turn may end. Checked in this order: clickInstruction, handback, offer, question.
    public static func judge(finalText: String, raisedNeedThisTurn: Bool) -> TurnVerdict? {
        let text = withoutAWaitingReport(finalText)
        if !raisedNeedThisTurn, endsOnAStep(text) { return verdict(.clickInstruction) }
        if matches(handback, text) { return verdict(.handback) }
        // Only the tail: "want me to" early in a long report is narration, not how the turn ends.
        if matches(offer, String(text.suffix(400))) { return verdict(.offer) }
        if endsOnQuestion(finalText) { return verdict(.question) }
        return nil
    }

    public static let reasons: [TurnVerdict.Rule: String] = [
        .clickInstruction: "Your reply asks the person to do a step in a browser or app. If an agent can do it, do it. If only a person can (CAPTCHA, 2FA, card entry, accepting terms, an ID check, a password), finish everything else first, then state the step in one line and stop.",
        .handback: "Your reply hands a step back to the person. Run it yourself. If only a person can do it, state it in one line and stop.",
        .offer: "Your reply ends by offering or asking permission. The direction is confirmed: decide, record it with `fd-guide decide`, and continue.",
        .question: "Your reply ends on a question. The direction is confirmed: choose the answer yourself, record it with `fd-guide decide`, and continue. If only the person can know it (a code, a password), say what you need in one line, not as a question, and stop. Only a change of direction is asked, by amending the brief.",
    ]

    private static func verdict(_ rule: TurnVerdict.Rule) -> TurnVerdict {
        TurnVerdict(rule: rule, reason: reasons[rule] ?? "")
    }

    // MARK: Patterns

    // OFFER and HANDBACK are ported from the user's stop-gate.py so the two gates agree. One
    // addition: `commit` in "should i (...)". Without it "Should I commit this?" is not an offer,
    // and falls through to the generic question rule with the wrong reason.
    private static let offer = regex(
        #"(want me to|say the word|shall i|should i (proceed|go ahead|start|continue|do|commit)|"#
        + #"your call|whenever you'?re ready|ready (to|for me to) (start|proceed|go)|"#
        + #"(does|do) (this|that|these) (look|sound) (right|good)|sound good\?|look right\?|"#
        + #"let me know (if|whether|when) (you'?d like|you want)|if you'?d like,? i can|"#
        + #"happy to .{0,40}if you)"#)
    private static let handback = regex(
        #"(yours to (run|do|make|try)|you can (now )?run|please run|you'?ll need to run|"#
        + #"your (one )?manual step|paste (it|the output|the result)|in the replit shell|"#
        + #"run (this|the following) (yourself|in your terminal))"#)
    // Held against one sentence at a time, from its first word. A report uses the same words about the
    // product ("visitors can now sign in"), and only an instruction starts with the verb.
    private static let stepLead = #"^(?:(?:now|then|next|first|finally|and|so|just|please)\b,?\s+)*"#
        + #"(?:you(?:['’]ll| will)?\s+(?:(?:now|still|just)\s+)?(?:need|have)\s+to\s+)?"#
    private static let clickInstruction = regex(
        stepLead + #"(?:go to|open|visit|head to)\b.{0,80}(?:\band\b|\bthen\b|,)\s+(?:then\s+)?(?:click|tap|press|select|sign in|log in)\b|"#
        + stepLead
        + #"\bplease (click|tap|sign in|log in|enter)\b"#)
    // A fence may span lines, so `.` must match newlines. An unterminated fence runs to the end of
    // the text: a half-written block's `?` is code, not a question.
    private static let codeFence = regex("```.*?(```|$)", dotAll: true)

    private static func regex(_ pattern: String, dotAll: Bool = false) -> NSRegularExpression {
        var options: NSRegularExpression.Options = [.caseInsensitive]
        if dotAll { options.insert(.dotMatchesLineSeparators) }
        // The patterns are literals above; a failure here is a programming error caught by the tests.
        return try! NSRegularExpression(pattern: pattern, options: options)
    }

    private static func matches(_ re: NSRegularExpression, _ text: String) -> Bool {
        re.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil
    }

    /// The last sentences, since a step named early in a long report is not how the turn ends.
    private static func endsOnAStep(_ text: String) -> Bool {
        var length = 0
        for sentence in prose(text).flatMap(sentences).reversed() {
            guard length < 400 else { return false }
            if matches(clickInstruction, sentence) { return true }
            length += sentence.count
        }
        return false
    }

    /// The reply without what it says of a bug report that waits in Flight Deck; untouched when it
    /// speaks of none. Sending a report is the person's alone, so "that's your call" is the truth there,
    /// and a redirect would tell the agent to do it or to decide it. A question stays: the agent has
    /// nothing to ask about a report, because Flight Deck asks.
    private static func withoutAWaitingReport(_ text: String) -> String {
        func isStatement(_ sentence: String) -> Bool {
            !sentence.trimmingCharacters(in: .whitespaces.union(CharacterSet(charactersIn: "*_`)\"'”’"))).hasSuffix("?")
        }
        let all = split(text)
        guard all.contains(where: { isStatement($0) && matches(waitingReport, $0) }) else { return text }
        return all.filter { !(isStatement($0) && matches(aboutTheReport, $0)) }.joined(separator: "\n")
    }

    /// One sentence that names a report and where it waits.
    private static let waitingReport = regex(#"\breport\b.*\b(sidebar|flight deck)\b|\b(sidebar|flight deck)\b.*\breport\b"#)
    private static let aboutTheReport = regex(
        #"\b(report|notice|sidebar|press send)\b|^\W*(that|this|it)(['’]s| is) (all )?your call\b"#)

    /// A line's sentences without their bullets, numbers and emphasis. Quotes stay, because a quoted
    /// sentence is a label the agent is naming.
    private static func sentences(_ line: String) -> [String] {
        split(line.replacingOccurrences(of: "*", with: ""))
            .map { $0.trimmingCharacters(in: CharacterSet(charactersIn: " \t#_-•.()0123456789")) }
    }

    private static func split(_ text: String) -> [String] {
        sentenceEnd.stringByReplacingMatches(in: text, range: NSRange(text.startIndex..., in: text), withTemplate: "\n")
            .split(separator: "\n").map(String.init)
    }

    private static let sentenceEnd = regex(#"(?<=[.!?])[)"'”’*_]*\s+"#)

    /// The lines the agent wrote itself. One inside a code fence or quoted with `>` is something it
    /// showed, not said.
    private static func prose(_ text: String) -> [String] {
        let unfenced = codeFence.stringByReplacingMatches(
            in: text, range: NSRange(text.startIndex..., in: text), withTemplate: "")
        return unfenced.split(whereSeparator: \.isNewline).map(String.init)
            .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix(">") }
    }

    private static func endsOnQuestion(_ text: String) -> Bool {
        guard let last = prose(text).last(where: { !$0.trimmingCharacters(in: .whitespaces).isEmpty }) else { return false }
        let trimmed = last.trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: "*_`)")))
        return trimmed.hasSuffix("?")
    }
}
