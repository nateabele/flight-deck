import FleetKit
import SwiftUI

/// The sidebar's status vocabulary, on the phone.
///
/// `nil` activity renders **nothing**, which is not the same as idle: no glyph means no
/// agent process is registered for that tab, while a dot means one is running and quiet.
/// Collapsing the two would make every dead tab look alive.
///
/// Every branch must mean the same thing it means on the Mac — see
/// `Sources/FlightDeck/SessionStatusIcon.swift` — because two devices disagreeing about a
/// glyph is worse than the phone having no glyph at all. `waiting` therefore uses the Mac's
/// exact symbol *and* tint (`questionmark.circle.fill` orange), and the "this build doesn't
/// recognise this state" fallback uses a symbol neither the Mac nor any other branch here ever
/// draws (`circle.dotted`) — `questionmark.circle` was reused for both `waiting` and "unknown"
/// in an earlier draft of this file, which is exactly the kind of collision this comment
/// exists to prevent.
///
/// `"shell"` no longer reaches the phone as an activity value at all: the Mac decomposes it
/// into `activity: "idle"` plus the orthogonal `WireSession.hasBackgroundWork`, which the
/// caller renders as a `terminal.fill` badge beside this glyph rather than a branch of it.
///
/// The accessibility labels mirror `SessionStatus.tooltip`/`tooltip(unread:)` in
/// `Sources/FlightDeck/SessionStatus.swift` verbatim, string for string, including the
/// singularization at `subagentCount == 1` and the idle+unread override to
/// "Finished — not yet viewed" — a VoiceOver user hearing a different word than what the
/// Mac's own tooltip says for the identical state is the same kind of disagreement a
/// mismatched symbol would be.
struct SessionStatusGlyph: View {
    let session: WireSession

    var body: some View {
        // Ahead of the activity switch, and winning over every branch of it — the Mac's
        // precedence, for the Mac's reason (see `SessionStatusIcon`). Critically it also wins
        // over the `nil` branch, which renders no accessibility element at all: a session that
        // died and whose process then exited has `activity == nil`, and that is the case this
        // badge matters most for.
        if let moving = Self.movingCaption(for: session) {
            // A move retires one agent and resumes another, so `activity` is the old agent's
            // or nil for most of it. A spinner, because something is happening on the Mac.
            glyph(ProgressView().controlSize(.mini), label: moving)
        } else if let apiError = session.apiError {
            glyph(
                Image(systemName: "exclamationmark.triangle.fill").font(.caption)
                    .foregroundStyle(.red),
                label: apiError.label)
        } else {
            activityGlyph
        }
    }

    /// What a tab whose conversation is moving says, or nil when it is not moving
    /// (`WireSession.moving`). A kind this build does not know still says something.
    static func movingCaption(for session: WireSession) -> String? {
        switch session.moving {
        case nil: return nil
        case WireSessionMove.account: return "Switching accounts…"
        case WireSessionMove.project: return "Moving to another project…"
        default: return "Moving…"
        }
    }

    /// The activity vocabulary, unchanged — moved out of `body` only so the error branch above
    /// can precede it without nesting a switch inside an `if`.
    @ViewBuilder
    private var activityGlyph: some View {
        switch session.activity {
        case nil:
            // Matches the width of every other branch below so the column doesn't ragged
            // when adjacent rows are in different states, but carries no accessibility
            // element — there is nothing to announce for a tab with no agent process.
            Color.clear.frame(width: 18, height: 18)
        case "idle":
            // Unread is expressed HERE, in the status column, not as a separate badge on the
            // trailing edge. That is where the Mac puts it — `SessionStatusIcon` draws an
            // idle-and-unread session as a full-strength accent `circle.fill` and an
            // idle-and-read one as `.primary` at α 0.10 — and a badge on the opposite
            // side of the row for the same fact is the kind of split vocabulary this file
            // exists to prevent. It also made VoiceOver say the state twice.
            //
            // The distinction is tint, exactly as on the Mac: unread is full-strength accent,
            // read is 10% off the background — `.primary` at α 0.10 rather than a literal grey,
            // so it steps off the row's own fill in either appearance, and so the resting state
            // of nearly every row in the list stays quiet. The size is 8pt rather than the
            // Mac's 6 because this is read at arm's length on a phone rather than at desk
            // distance, and both branches share it so the column cannot ragged.
            glyph(
                Circle()
                    .fill(session.isUnread ? AnyShapeStyle(Color.accentColor)
                                           : AnyShapeStyle(HierarchicalShapeStyle.primary))
                    .opacity(session.isUnread ? 1 : 0.1)
                    .frame(width: 8, height: 8),
                label: label
            )
        case "busy":
            // The sub-agent count is not drawn here — see `SubagentCountBadge`, which the row
            // places at its trailing edge, as the Mac does. Inside this 18pt column the numeral
            // was squeezed against the spinner and clipped by the title beside it.
            glyph(ProgressView().controlSize(.mini), label: label)
        case "waiting":
            glyph(
                Image(systemName: "questionmark.circle.fill").font(.caption)
                    .foregroundStyle(.orange),
                label: label
            )
        default:
            // An activity this build does not know about still renders as *something*,
            // for the same reason `WireSession.agent` is a String: the Mac may be newer.
            glyph(
                Image(systemName: "circle.dotted").font(.caption).foregroundStyle(.secondary),
                label: label
            )
        }
    }

    /// What VoiceOver announces for this row, coalesced from `label(for:)`'s `nil` — which
    /// only ever means "no agent process", the one branch below that renders no accessibility
    /// element at all and so never reads this.
    private var label: String { Self.label(for: session) ?? "" }

    /// The whole accessibility vocabulary, in one place and reachable without SwiftUI.
    ///
    /// `nil` means *no accessibility element*, which is not the same as an empty label: a tab
    /// with no agent process registered has nothing to announce, and giving it a label would
    /// make VoiceOver stop on every dead row in the list. A background flag cannot resurrect
    /// one — `label(for:)` below only appends its clause once `baseLabel` has returned
    /// something to append it to.
    ///
    /// Every string here must equal what `SessionStatus.tooltip`/`tooltip(unread:)` produces
    /// for the identical state on the Mac (`Sources/FlightDeck/SessionStatus.swift`). That
    /// invariant is checked from both ends: `SessionStatusGlyphTests` on iOS pins these
    /// strings, and `SessionStatusTests`/`SessionReadPolicyTests` on macOS pin the same
    /// literals against `tooltip`. Either side drifting fails its own suite.
    private static func baseLabel(for session: WireSession) -> String? {
        switch session.activity {
        case nil:
            return nil
        case "idle":
            // `SessionStatus.tooltip(unread:)`'s one override: an idle session that hasn't
            // been opened yet reads as finished-but-unseen, not merely idle.
            return session.isUnread ? "Finished — not yet viewed" : "Idle"
        case "busy":
            // `SessionStatus.tooltip`'s `.busy` branch. The count comes from
            // `subagentSummary`, which is nil for codex at any count — see that property.
            guard let summary = session.subagentSummary else { return "Working" }
            return "Working — \(summary)"
        case "waiting":
            // `SessionStatus.tooltip`'s `.waiting` branch: `answerless` wins over the reason
            // either way, for the same reason it does there — it is this Mac's own verdict
            // that nothing is open, which is truer than whatever string `claude` gave.
            guard !session.answerless else { return "Still working (no response needed)" }
            if let sub = session.blockedSubagent, let waitingFor = session.waitingFor, !waitingFor.isEmpty {
                return "Waiting for you — \(sub.type): \(waitingFor)"
            }
            guard let waitingFor = session.waitingFor, !waitingFor.isEmpty else {
                return "Waiting for you"
            }
            return "Waiting for you — \(waitingFor)"
        default:
            // An activity this build does not know about, matching `body`'s own fallback.
            return "Unrecognized status"
        }
    }

    /// `FleetListScreen`'s own short caption beneath a waiting tab's title — the bare reason
    /// (`"input needed"`) `claude` gave, unchanged from before `answerless` existed, or
    /// `answerless`'s replacement sentence once this Mac has confirmed there is nothing to give
    /// a reason for.
    ///
    /// Reuses `baseLabel`'s own `"waiting"` branch for the `answerless` case rather than
    /// repeating `"Still working (no response needed)"` a third time in this file — that
    /// literal already lives in exactly one place here. Closes the gap a review caught: this
    /// caption used to be rendered directly from `WireSession.waitingFor` in `FleetListScreen`,
    /// bypassing `answerless` (and this whole file) entirely, so VoiceOver announced the new
    /// sentence while the visible orange caption still said "input needed".
    static func waitingCaption(for session: WireSession) -> String? {
        guard session.waitingFor != nil else { return nil }
        if !session.answerless, let sub = session.blockedSubagent, let waitingFor = session.waitingFor,
           !waitingFor.isEmpty {
            return "\(sub.type): \(waitingFor)"
        }
        return session.answerless ? baseLabel(for: session) : session.waitingFor
    }

    /// Appends `SessionStatus.tooltip(unread:backgroundWork:)`'s background clause, verbatim
    /// and always last, so every label `baseLabel` produced before the flag existed is
    /// byte-identical when it is false.
    static func label(for session: WireSession) -> String? {
        // Before `baseLabel`, deliberately: that function returns nil for a nil activity, and
        // this state must still announce. Not appended like the background clause either — this
        // replaces the label rather than decorating it, because the session is not in the state
        // the base string would describe.
        // First of all: the tab is between two agents, so neither the old one's activity nor
        // the error it died on describes it.
        if let moving = movingCaption(for: session) { return moving }
        if let apiError = session.apiError { return apiError.label }
        guard let base = baseLabel(for: session) else { return nil }
        guard session.hasBackgroundWork else { return base }
        return base + " — background command running"
    }

    /// Fixes every glyph's column at the same width — `Color.clear`, a 6pt dot, an SF Symbol
    /// and a `ProgressView` all render at different intrinsic sizes, and without a shared
    /// frame the row titles they sit beside ragged from one row to the next.
    @ViewBuilder
    private func glyph(_ content: some View, label: String) -> some View {
        content
            .frame(width: 18, alignment: .center)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(label)
    }
}

/// A busy session's sub-agent count, drawn at the row's trailing edge — the phone's copy of
/// the Mac's `SubagentCount` (`Sources/FlightDeck/SessionStatusIcon.swift`): same placement,
/// font, monospaced digits and tint, so the two devices draw the same row the same way.
///
/// Trailing rather than beside the status glyph for the Mac's reason, and a sharper one here:
/// the glyph column is a fixed 18pt so titles line up, and a spinner plus a numeral does not
/// fit in it — the count rendered squished and cut off between the spinner and the title.
///
/// Through `subagentSummary` rather than off `subagentCount` directly, so this badge and the
/// timeline header cannot disagree: a codex tab's 0 means "unknown", and neither screen may
/// render it as "none". Hidden from accessibility — `SessionStatusGlyph.label` already says
/// "Working — N subagents", and a bare numeral read after the title would say it twice.
struct SubagentCountBadge: View {
    let session: WireSession

    var body: some View {
        if session.activity == "busy", session.subagentSummary != nil {
            Text("\(session.subagentCount)")
                .font(.caption2.monospacedDigit())
                .foregroundStyle(.tint)
                .accessibilityHidden(true)
        }
    }
}
