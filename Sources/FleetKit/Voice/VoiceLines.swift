import Foundation

/// Every sentence the phone speaks of its own accord, as exact copy (spec §4.2, §4.4, §4.6,
/// §4.7). Kept in one place so the wording is reviewable and testable without audio. Titles are
/// cut to their short form here, so a caller may pass a full tab title.
public enum VoiceLines {
    // MARK: Fixed lines

    public static let sent = "Sent."
    public static let denied = "Denied."
    public static let sentBack = "Sent back."
    /// No full stop, matching the spec's quoted copy; the new prompt's read-out follows it.
    public static let movedOn = "That question moved on"
    public static let lostMac = "Lost the Mac."
    public static let notConnected = "Not connected."
    public static let noSession = "No session in focus."
    /// A name said with no session in focus that matches no session's title.
    public static let noSessionNamed = "No session by that name."
    public static let useScreen = "Use the screen"
    public static let waitingNotWorking = "It's waiting on you, not working."
    /// "Interrupt" on a tab that is neither busy nor waiting: there is no turn to stop.
    public static let notWorking = "It's not working on anything."
    /// "Confirm" with no readback waiting for it.
    public static let nothingToConfirm = "Nothing to confirm."
    /// The acks for an allow, and for a confirmed readback (§4.7 "two or three words").
    public static let allowed = "Allowed."
    public static let approved = "Approved."
    public static let interrupted = "Interrupted."
    /// After a reply cut to its brief (§6.3).
    public static let readMoreOffer = "Say read more for the rest."
    /// "Read it" on a session whose agent has said nothing since the last prompt.
    public static let nothingToRead = "Nothing to read."
    /// "Read it" when the text could not be fetched: not the same as there being nothing to read.
    public static let couldNotRead = "I couldn't get the text. Try again, or use the screen."
    /// "Read more" after the last chunk.
    public static let endOfReply = "That's the end."

    /// "Answered: Go." The labels of every pick, in question order, as the agent will see them.
    public static func answered(_ labels: [String]) -> String {
        let spoken = labels.map { stripEnd(SpokenText.clean($0)) }.filter { !$0.isEmpty }
        return spoken.isEmpty ? "Answered." : "Answered: \(spoken.joined(separator: ", "))."
    }

    // MARK: Announcements (§4.2)

    public static func needsYou(_ titles: [String]) -> String {
        titles.count == 1 ? "\(name(titles[0])) needs you." : "\(capitalized(count(titles.count))) sessions need you."
    }

    public static func finished(_ titles: [String]) -> String {
        titles.count == 1 ? "\(name(titles[0])) finished." : "\(capitalized(count(titles.count))) sessions finished."
    }

    /// `label` is `SessionAPIError.label`, e.g. "Stopped — API error 529 (overloaded) · retrying,
    /// attempt 2". Only the part before the first " · " is spoken (the retry state is noise
    /// by the time a person hears it), without its "Stopped — " lead (the sentence says it).
    public static func stopped(_ title: String, label: String) -> String {
        var reason = label.components(separatedBy: " · ").first ?? label
        if let r = reason.range(of: "Stopped — ", options: [.caseInsensitive, .anchored]) {
            reason.removeSubrange(r)
        }
        reason = SpokenText.clean(reason)
        return sentence("\(name(title)) stopped: \(reason)")
    }

    /// A spoken prompt the Mac dropped unsent (`promptExpired`, 900 s after it was queued), after
    /// "Sent." had already been said. Up to twelve words are read back whole, so the person
    /// knows which message it was; a longer one gives its first eight, since a full read-out of a
    /// dictated paragraph would be the longest line voice speaks on its own.
    public static func neverDelivered(_ title: String, text: String) -> String {
        let words = SpokenText.clean(text).split(whereSeparator: { $0.isWhitespace })
        let lead = "\(name(title)) never got your message"
        guard !words.isEmpty else { return "\(lead)." }
        if words.count <= 12 { return "\(lead): \(stripEnd(words.joined(separator: " ")))." }
        return "\(lead), starting: \(stripEnd(words.prefix(8).joined(separator: " ")))."
    }

    // MARK: Prompt read-outs (§4.4)

    public static func permission(_ title: String, tool: String?, summary: String?) -> String {
        let tool = tool.map(SpokenText.clean).flatMap { $0.isEmpty ? nil : $0 }
        let summary = summary.map(SpokenText.clean).flatMap { $0.isEmpty ? nil : $0 }
        switch (tool, summary) {
        case let (tool?, summary?): return "\(name(title)) wants to run \(tool): \(stripEnd(summary)). Allow?"
        case let (tool?, nil): return "\(name(title)) wants to run \(tool). Allow?"
        case let (nil, summary?): return "\(name(title)) asks permission: \(stripEnd(summary)). Allow?"
        case (nil, nil): return "\(name(title)) asks permission. Allow?"
        }
    }

    /// The header and question, then the options numbered. `offerOther` adds a last "something
    /// else" option; the caller passes it only when the Mac drives the text row.
    public static func question(_ q: PromptQuestion, offerOther: Bool) -> String {
        var parts: [String] = []
        let header = q.header.map(SpokenText.clean) ?? ""
        if !header.isEmpty { parts.append(sentence(header)) }
        parts.append(sentence(SpokenText.clean(q.question)))
        var labels = q.options.map { SpokenText.clean($0.label) }
        if offerOther && !q.freeTextOnly { labels.append("something else") }
        for (i, label) in labels.enumerated() where !q.freeTextOnly {
            parts.append("\(capitalized(count(i + 1))), \(label).")
        }
        if q.multiSelect { parts.append("Say any that apply.") }
        return parts.joined(separator: " ")
    }

    /// `planTitle` is `SpokenText.planTitle`; its "a plan" fallback reads as "has a plan ready."
    public static func planReady(_ title: String, planTitle: String) -> String {
        let lead = planTitle == "a plan"
            ? "\(name(title)) has a plan ready."
            : "\(name(title)) has a plan ready: \(stripEnd(planTitle))."
        return "\(lead) Approve, send back, or read it?"
    }

    // MARK: Status (§4.6)

    /// "Two need you: Seed, Auth. One stopped. Five working." Plus "And four more finished." when
    /// the flood cap swallowed some.
    /// A name picked a session: "Talking to Seed."
    public static func talkingTo(_ title: String) -> String {
        "Talking to \(SpokenText.shortTitle(title))."
    }

    /// A name that fits several sessions: "Which one: Fix login, or Fix logout?"
    public static func whichSession(_ titles: [String]) -> String {
        let names = titles.prefix(4).map(SpokenText.shortTitle)
        guard names.count > 1 else { return names.first.map { "Which one: \($0)?" } ?? noSessionNamed }
        return "Which one: \(names.dropLast().joined(separator: ", ")), or \(names.last!)?"
    }

    public static func status(waiting: [String], stopped: Int, working: Int, droppedFinished: Int) -> String {
        var parts: [String] = []
        switch waiting.count {
        case 0: parts.append("Nothing needs you.")
        case 1: parts.append("One needs you: \(name(waiting[0])).")
        default:
            parts.append("\(capitalized(count(waiting.count))) need you: \(waiting.map(name).joined(separator: ", ")).")
        }
        if stopped > 0 { parts.append("\(capitalized(count(stopped))) stopped.") }
        if working > 0 { parts.append("\(capitalized(count(working))) working.") }
        if droppedFinished > 0 { parts.append("And \(count(droppedFinished)) more finished.") }
        return parts.joined(separator: " ")
    }

    // MARK: Confirmation (§4.7)

    /// "Approve the plan" + "Seed" -> "Approve the plan for Seed. Say confirm." The caller
    /// words the action so it reads after "for": "Interrupt the agent", not "Interrupt".
    public static func readback(_ action: String, title: String) -> String {
        "\(action) for \(name(title)). Say confirm."
    }

    /// "Say a number, one to three." One option reads "Say one."
    public static func retry(optionCount: Int) -> String {
        switch optionCount {
        case ..<2: return "Say one."
        case 2: return "Say a number, one or two."
        default: return "Say a number, one to \(count(optionCount))."
        }
    }

    // MARK: Helpers

    private static let words = ["zero", "one", "two", "three", "four", "five", "six", "seven",
                                "eight", "nine", "ten", "eleven", "twelve"]

    private static func count(_ n: Int) -> String {
        n >= 0 && n < words.count ? words[n] : String(n)
    }

    private static func capitalized(_ s: String) -> String { s.prefix(1).uppercased() + s.dropFirst() }

    private static func name(_ title: String) -> String { SpokenText.shortTitle(title) }

    private static func stripEnd(_ s: String) -> String {
        var s = s
        while let last = s.last, ".!?:;,".contains(last) { s.removeLast() }
        return s
    }

    /// Ends `s` with a full stop unless it already ends a sentence.
    private static func sentence(_ s: String) -> String {
        guard let last = s.last else { return s }
        return ".!?".contains(last) ? s : s + "."
    }
}
