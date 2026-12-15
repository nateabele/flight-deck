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
        if !raisedNeedThisTurn, matches(clickInstruction, finalText) { return verdict(.clickInstruction) }
        if matches(handback, finalText) { return verdict(.handback) }
        // Only the tail: "want me to" early in a long report is narration, not how the turn ends.
        if matches(offer, String(finalText.suffix(400))) { return verdict(.offer) }
        if endsOnQuestion(finalText) { return verdict(.question) }
        return nil
    }

    public static let reasons: [TurnVerdict.Rule: String] = [
        .clickInstruction: "Your reply asks the person to do a step in a browser or app. If an agent can do it, do it. If only a person can (CAPTCHA, 2FA, card entry, accepting terms, an ID check, a password), raise it with `flightdeck need raise --kind handoff` and keep working on everything else.",
        .handback: "Your reply hands a step back to the person. Run it yourself. Only steps that need a person go to the Needs queue.",
        .offer: "Your reply ends by offering or asking permission. The direction is confirmed: decide, record it with `fd-guide decide`, and continue.",
        .question: "Your reply ends on a question. The direction is confirmed: choose the answer yourself, record it with `fd-guide decide`, and continue. Only a change of direction is asked, by amending the brief.",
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
    private static let clickInstruction = regex(
        #"\b(go to|open|visit|head to)\b.{0,80}\b(click|tap|press|select|sign in|log in)\b|"#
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

    /// A `?` inside a code fence or a quoted line is something the agent showed, not asked.
    private static func endsOnQuestion(_ text: String) -> Bool {
        let unfenced = codeFence.stringByReplacingMatches(
            in: text, range: NSRange(text.startIndex..., in: text), withTemplate: "")
        let lines = unfenced.split(whereSeparator: \.isNewline)
            .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix(">") }
        guard let last = lines.last(where: { !$0.trimmingCharacters(in: .whitespaces).isEmpty }) else { return false }
        let trimmed = last.trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: "*_`)")))
        return trimmed.hasSuffix("?")
    }
}
