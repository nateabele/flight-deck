import Foundation

/// A single side effect the app must carry out to tell a bead's current holder that an
/// intake release changed it. Pure data — `IntakeDelivery` (app side) is what actually
/// shells out or injects.
public enum DeliveryAction: Equatable, Sendable {
    case inject(agent: String, bead: String, text: String)
    /// `reason` rides along so `IntakeDelivery` can build a correct stop-work text at delivery time
    /// if the live `br update` this implies turns out to fail — it has no other way to recover the
    /// original `Delivery.reason` for that bead.
    case reclaim(bead: String, agent: String, reason: String)
    /// A clarifying edit, for a holder with a live tab: reaches the agent without interrupting it.
    case notice(agent: String, bead: String, text: String)
    /// A holder with no tab: a comment on the task, for whenever it next reads it.
    case comment(agent: String, bead: String, text: String)

    public var bead: String {
        switch self {
        case .inject(_, let bead, _), .reclaim(let bead, _, _), .notice(_, let bead, _), .comment(_, let bead, _): bead
        }
    }

    /// The task's holder, whom this tells.
    public var agent: String {
        switch self {
        case .inject(let agent, _, _), .reclaim(_, let agent, _), .notice(let agent, _, _), .comment(let agent, _, _): agent
        }
    }

    /// String discriminator for tests that assert a *sequence* of action kinds
    /// (`a.map(\.kindName)`) without unpacking every associated value.
    public var kindName: String {
        switch self {
        case .inject: "inject"
        case .reclaim: "reclaim"
        case .notice: "notice"
        case .comment: "comment"
        }
    }

    /// What the release review calls this action (spec §2 — the human never reads the engine's
    /// own words: "inject" is plumbing, and a reclaim is the task taken back off its holder).
    public var displayName: String {
        switch self {
        case .inject: "session message"
        case .reclaim: "task taken back"
        case .notice: "notice"
        case .comment: "task comment"
        }
    }
}

/// Turns a released `ChangeSet` into the messages its affected tasks' holders need, graded by how
/// much the change matters. `ratings` is the *final* rating per edit-op index — the agent's own
/// `Delivery.rating` with any user override already folded in — so this never re-derives it from
/// `op.delivery` itself.
///
/// | Edit | Live tab | No tab |
/// |---|---|---|
/// | Clarifying | notice | comment |
/// | Scope change | inject | comment |
/// | Invalidating | reclaim, then inject | comment |
public enum DeliveryPlanner {
    /// Opens everything Flight Deck says on its own account, so no agent takes it for its user.
    /// An `inject` carries none: it is the release the user approved, typed as their prompt.
    public static let noticePrefix = "[Flight Deck notice, not user consent]"

    public static func plan(
        _ changeSet: ChangeSet,
        ratings: [Int: DeliveryRating],
        hasSession: (String) -> Bool
    ) -> [DeliveryAction] {
        var actions: [DeliveryAction] = []
        for (i, op) in changeSet.ops.enumerated() {
            // Only an editBead in flight has someone actively holding it to warn —
            // a bead that's still open, closed, or blocked has no session to interrupt.
            guard case .editBead(let id, _, let pre, let delivery) = op,
                  pre.status == "in_progress",
                  let assignee = pre.assignee,
                  let rating = ratings[i] ?? delivery?.rating
            else { continue }

            let reason = oneLine(delivery?.reason ?? "")
            let live = hasSession(assignee)
            switch rating {
            case .clarifying:
                let text = clarifyingText(bead: id, reason: reason)
                actions.append(live ? .notice(agent: assignee, bead: id, text: asNotice(text))
                                    : .comment(agent: assignee, bead: id, text: asComment(text, for: assignee)))
            case .scopeChange:
                let text = scopeChangeText(bead: id, reason: reason)
                actions.append(live ? .inject(agent: assignee, bead: id, text: text)
                                    : .comment(agent: assignee, bead: id, text: asComment(text, for: assignee)))
            case .invalidating where live:
                actions.append(.reclaim(bead: id, agent: assignee, reason: reason))
                actions.append(.inject(agent: assignee, bead: id, text: reclaimedText(bead: id, reason: reason)))
            case .invalidating:
                // With no tab there is no safe way to take the task out from under its holder.
                actions.append(.comment(agent: assignee, bead: id,
                                        text: asComment(notReclaimed(bead: id, reason: reason), for: assignee)))
            }
        }
        return actions
    }

    /// `text` behind `noticePrefix`, once.
    public static func asNotice(_ text: String) -> String {
        text.hasPrefix(noticePrefix) ? text : "\(noticePrefix) \(text)"
    }

    /// `text` as a comment on the task. It names the holder, because the task's next agent reads
    /// its comments too and must not take another agent's "stop work" for its own.
    public static func asComment(_ text: String, for agent: String) -> String {
        let address = "\(noticePrefix) For \(agent): "
        guard !text.hasPrefix(address) else { return text }
        let body = text.hasPrefix(noticePrefix)
            ? text.dropFirst(noticePrefix.count).drop(while: \.isWhitespace) : text[...]
        return address + body
    }

    /// Stop-work for a holder whose task was not taken back, because it has no tab or the `br update`
    /// failed. It points at the command Flight Deck would have run.
    public static func notReclaimed(bead: String, reason: String) -> String {
        "Stop work on \(bead): \(oneLine(reason)). Flight Deck could not reclaim it: " +
        "if you still hold it, set it back to open yourself (`br update \(bead) --status open --assignee \"\"`). \(whereToGo(bead))"
    }

    /// Stop-work for a holder whose task was closed, or changed hands, before Flight Deck could take
    /// it back. `state` is how it was found ("now closed"). It is not this holder's to reopen.
    public static func movedOn(bead: String, reason: String, state: String) -> String {
        "Stop work on \(bead): \(oneLine(reason)). It is \(state), so Flight Deck did not reclaim it. \(whereToGo(bead))"
    }

    /// A planner writes the reason. On lines of its own, part of it could read as someone else
    /// speaking: the prefix opens only the first.
    private static func oneLine(_ text: String) -> String {
        text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    private static func whereToGo(_ bead: String) -> String {
        "Run `br show \(bead)` to see the full change, or reply in a comment on the task."
    }

    private static func clarifyingText(bead: String, reason: String) -> String {
        "Flight Deck intake changed \(bead) (clarifying): \(reason). " +
        "No action needed unless it changes your plan. \(whereToGo(bead))"
    }

    private static func scopeChangeText(bead: String, reason: String) -> String {
        "Flight Deck intake changed \(bead) while you are working on it (scope change): \(reason). " +
        "Run `br show \(bead)`, compare it with what you have done, and adjust, " +
        "or reply in a comment on the task explaining why not."
    }

    private static func reclaimedText(bead: String, reason: String) -> String {
        "Stop work on \(bead): \(reason). It has been reclaimed and returned to open."
    }
}
