import FleetKit
import Foundation

/// The words and numbers of a thread's live state, apart from SwiftUI so a test can read them:
/// the answering timer, how a turn is shown, what Stop is doing, what a message sent now will do.

/// Clock arithmetic and wording for the answering pill.
enum ThreadClock {
    /// No page from the Mac for this long, while a thread answers, turns the pill amber.
    static let silenceLimit: TimeInterval = 120

    /// `3:41`, and `1:02:05` past an hour. Whole seconds, never negative.
    static func elapsed(_ seconds: TimeInterval) -> String {
        let total = max(0, Int(seconds))
        let h = total / 3600, m = (total % 3600) / 60, s = total % 60
        return h > 0 ? String(format: "%d:%02d:%02d", h, m, s) : String(format: "%d:%02d", m, s)
    }

    /// How long a turn that began at `started` (the Mac's clock) has run at `now` (the phone's):
    /// the same correction every other phone clock makes (`macClockOffset` = Mac − phone).
    static func running(since started: Date, now: Date, macOffset: TimeInterval) -> TimeInterval {
        max(0, now.addingTimeInterval(macOffset).timeIntervalSince(started))
    }

    /// How long a finished turn ran: both ends are the Mac's own, so no offset.
    static func ran(_ turn: WireThreadTurn) -> TimeInterval? {
        turn.endedAt.map { max(0, $0.timeIntervalSince(turn.startedAt)) }
    }

    /// `No word from your Mac for 2 m`: whole minutes, hours once there are any.
    static func silenceWords(_ seconds: TimeInterval) -> String {
        let minutes = max(0, Int(seconds)) / 60
        let span = minutes >= 60 ? "\(minutes / 60) h \(minutes % 60) m" : "\(minutes) m"
        return "No word from your Mac for \(span)"
    }

    /// The clock time of a message, in the phone's locale: `15:58` or `3:58 PM`.
    static func timeOfDay(_ date: Date) -> String {
        date.formatted(date: .omitted, time: .shortened)
    }
}

/// How one turn is drawn.
enum ThreadTurnPhase: Equatable {
    /// "Now reading checkpoint 4": a version marker, not a message.
    case divider
    /// A message sent while another turn ran: it waits its turn.
    case queued
    /// The turn the agent is working on.
    case answering
    /// The person stopped it.
    case stopped
    /// Has its answer (or its error).
    case finished

    static func of(_ turn: WireThreadTurn, running: Int?) -> ThreadTurnPhase {
        if ThreadStyle.isDivider(turn) { return .divider }
        if turn.endedAt != nil { return turn.stopped == true ? .stopped : .finished }
        return turn.seq == running ? .answering : .queued
    }
}

/// What the Stop button is doing.
enum ThreadStopState: Equatable {
    /// Not shown: this Mac cannot stop a turn, nothing is running, or the thread is closed to the phone.
    case hidden
    case ready
    /// Sent, and the Mac has not yet reported the turn over.
    case stopping

    /// `stoppingTurn` is the turn the person asked to stop: kept until that turn is reported ended,
    /// or the send fails (the screen clears it then).
    static func of(supported: Bool, canAsk: Bool, running: WireThreadTurn?, stoppingTurn: Int?) -> ThreadStopState {
        guard supported, canAsk, let running, running.endedAt == nil else { return .hidden }
        return stoppingTurn == running.seq ? .stopping : .ready
    }
}

/// What the composer says while a turn runs, and what a message sent then does. A thread runs
/// one turn at a time (`ThreadRunner.claimNext`), so a message sent mid-turn becomes the next
/// turn, started once the running one ends or is stopped.
enum ThreadComposerCopy {
    static let placeholder = "Reply to the agent"
    static let answeringPlaceholder = "Add to your question…"
    static let answeringCaption = "Sent after this answer finishes"

    static func placeholder(answering: Bool) -> String { answering ? answeringPlaceholder : placeholder }
    static func caption(answering: Bool) -> String? { answering ? answeringCaption : nil }
}

extension ThreadStyle {
    /// The version marker ThreadRunner draws between turns (`ThreadTurn.dividerPrefix`): no message.
    static func isDivider(_ turn: WireThreadTurn) -> Bool { turn.messageID.hasPrefix("divider:") }

    /// The pill's words while the agent works: `Answering · 3:41`.
    static func answeringPill(elapsed: TimeInterval) -> String {
        "\(statusWords("answering")) · \(ThreadClock.elapsed(elapsed))"
    }

    /// The pill's words once the person stopped it: `Stopped by you · 3:52`.
    static func stoppedPill(ran: TimeInterval?) -> String {
        ran.map { "Stopped by you · \(ThreadClock.elapsed($0))" } ?? "Stopped by you"
    }
}

/// The top card's small line under the quote: the anchor's section, who asked and when.
enum ThreadAskedLine {
    static func words(anchor: WireThreadAnchor?, at: Date?) -> String {
        var parts: [String] = []
        if anchor?.quote != nil {
            if let section = anchor?.section?.trimmingCharacters(in: CharacterSet(charactersIn: "# ").union(.whitespaces)), !section.isEmpty {
                parts.append(section)
            }
        } else {
            parts.append("About the whole plan")
        }
        parts.append(at.map { "You · \(ThreadClock.timeOfDay($0))" } ?? "You")
        return parts.joined(separator: " · ")
    }
}
