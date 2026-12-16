import Foundation

/// How loud an intake's glyph is: its tint, and whether its tile is filled.
public enum IntakeTone: Equatable, Sendable { case live, attention, failure, quiet }

/// The SF Symbol and tone an intake row draws in its tile. Shared by the phone's Sessions list and
/// the Mac's sidebar, so the two devices draw the same intake the same way.
public struct IntakeGlyph: Equatable, Sendable {
    public let symbol: String
    public let tone: IntakeTone
    public init(symbol: String, tone: IntakeTone) {
        self.symbol = symbol
        self.tone = tone
    }
}

extension WireIntakeSummary {
    /// The intake's tile glyph, from its state, its execution and the Mac's attention rule.
    public var glyph: IntakeGlyph {
        switch state {
        case "failed", "interrupted": IntakeGlyph(symbol: "exclamationmark", tone: .failure)
        case "needsAnswers": IntakeGlyph(symbol: "questionmark", tone: .attention)
        case "awaitingChoice", "review", "partiallyReleased": IntakeGlyph(symbol: "diamond", tone: .attention)
        // Release only means planning finished: a checkmark waits for every task to be closed.
        case "released":
            switch execution {
            case "executing": IntakeGlyph(symbol: "bolt.fill", tone: .live)
            case "starting": IntakeGlyph(symbol: "airplane", tone: .live)
            case "blocked": IntakeGlyph(symbol: "hand.raised.fill", tone: .attention)
            case "unstaffed": IntakeGlyph(symbol: "exclamationmark", tone: .attention)
            case "stalled": IntakeGlyph(symbol: "exclamationmark.triangle.fill", tone: .attention)
            case "waitingOnYou": IntakeGlyph(symbol: "person.fill.questionmark", tone: .attention)
            case "paused": IntakeGlyph(symbol: "pause.fill", tone: .attention)
            // Not an error and nothing for you to do: it waits on something else closing.
            case "waiting": IntakeGlyph(symbol: "hourglass", tone: .quiet)
            // Goes on by itself, so it is neutral until it has stopped and waits on you.
            case "landing": IntakeGlyph(symbol: "airplane.arrival", tone: landingNeedsYou == true ? .attention : .quiet)
            // nil: no tasks to follow, or an older Mac.
            case "completed", nil: IntakeGlyph(symbol: "checkmark", tone: .quiet)
            // From a newer Mac. A checkmark would say finished, and only `completed` is.
            default: IntakeGlyph(symbol: "bolt.fill", tone: .live)
            }
        default:
            if needsAttention { IntakeGlyph(symbol: "pause.fill", tone: .attention) }
            else if runStatus == "running" || state == "triaging" { IntakeGlyph(symbol: "airplane", tone: .live) }
            else { IntakeGlyph(symbol: "pause.fill", tone: .quiet) }
        }
    }
}

/// Agent sessions grouped under the Flight Control intake their swarm works for.
///
/// Pure, so both devices group the same way and a test can check it without a sidebar. A session
/// belongs to an intake when it is an agent of a swarm whose intake is set; Run Ready Tasks agents
/// and sessions opened by hand stay loose. The Mac's sidebar and the phone's Sessions list each
/// keep their own open/closed state per intake; only the grouping is shared.
public enum IntakeSessionGrouping {
    public struct Group: Equatable, Sendable {
        public let intake: UUID
        /// In the project's own session order.
        public let sessions: [UUID]
        public init(intake: UUID, sessions: [UUID]) {
            self.intake = intake
            self.sessions = sessions
        }
    }

    /// Groups `sessions` (one project's, in its order) by `intakeOf`. Only intakes in `intakes` get
    /// a group, in that order, and only when at least one session belongs to them; every other
    /// session is loose, in its own order.
    public static func group(sessions: [UUID], intakes: [UUID], intakeOf: (UUID) -> UUID?)
        -> (groups: [Group], loose: [UUID]) {
        let shown = Set(intakes)
        var members: [UUID: [UUID]] = [:]
        var loose: [UUID] = []
        for session in sessions {
            if let intake = intakeOf(session), shown.contains(intake) {
                members[intake, default: []].append(session)
            } else {
                loose.append(session)
            }
        }
        let groups = intakes.compactMap { id in members[id].map { Group(intake: id, sessions: $0) } }
        return (groups, loose)
    }

    /// Session → intake: the Mac's stamps (`WireIntakeSummary.sessions`) first, then the live
    /// swarms' agents for a tab not stamped yet (or from a Mac that sends no stamps).
    public static func intakeBySession(_ swarms: [WireSwarm], intakes: [WireIntakeSummary]) -> [UUID: UUID] {
        var map = intakeBySession(swarms)
        for intake in intakes {
            for session in intake.sessions ?? [] { map[session] = intake.id }
        }
        return map
    }

    /// Session → intake, from a project's swarms. The first swarm naming a session wins, so a
    /// caller passes its swarms newest first when an agent could appear in two.
    public static func intakeBySession(_ swarms: [WireSwarm]) -> [UUID: UUID] {
        var map: [UUID: UUID] = [:]
        for swarm in swarms {
            guard let intake = swarm.intake else { continue }
            for agent in swarm.agents where map[agent.session] == nil {
                map[agent.session] = intake
            }
        }
        return map
    }
}
