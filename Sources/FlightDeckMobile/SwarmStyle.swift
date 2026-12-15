import FleetKit
import SwiftUI

/// Every string the phone's swarm views show. Pure, so the decode and the copy are tested
/// without a simulator screen.
enum SwarmStyle {
    static func agent(for session: UUID, in project: WireProject) -> WireSwarmAgent? {
        (project.swarms ?? project.swarm.map { [$0] } ?? []).lazy.compactMap { $0.agents.first { $0.session == session } }.first
    }
    static func swarm(for intake: UUID, in fleet: FleetSnapshot) -> WireSwarm? {
        fleet.projects.lazy.compactMap { $0.swarms?.first { $0.intake == intake } }.first
    }
    /// The branch its agents work on; nil on main, which is the usual place and needs no line.
    static func branch(_ swarm: WireSwarm) -> String? { swarm.lane == "main" ? nil : swarm.lane }
    static func chip(_ agent: WireSwarmAgent) -> String? { agent.task.map { "\($0) · \(agent.kind)" } }
    static func detail(_ agent: WireSwarmAgent) -> String { [agent.model, agent.accountName].compactMap { $0 }.joined(separator: " · ") }
    static func cardTitle(_ swarm: WireSwarm) -> String { swarm.banner ?? swarm.summary }
    static func canPause(_ swarm: WireSwarm) -> Bool { ["running", "draining", "idle"].contains(swarm.state) }
    /// Draining is the one state with both: stop the drain by resuming, or finish pausing now.
    static func canResume(_ swarm: WireSwarm) -> Bool { swarm.state == "paused" || swarm.state == "draining" }
    static func meterText(_ meter: WireSwarmMeter) -> String {
        "\(meter.pool) · \(meter.accountName) · " + (meter.utilization.map { "\(Int(($0 * 100).rounded()))%" } ?? "no reading")
    }
}

/// A branch on its way to main, in the Mac's own sentence.
enum LandingStyle {
    /// No-break spaces around the dot: the clock wraps with the last word, not onto a line by itself.
    static func text(_ landing: WireLanding, clock: String?) -> String {
        [landing.line, clock].compactMap { $0 }.joined(separator: "\u{A0}·\u{A0}")
    }
    /// As `IntakeRowStyle.clockIsIdle`: one that waits on you can wait for hours.
    static func clockIsIdle(_ landing: WireLanding) -> Bool { landing.needsYou }
    /// The phone cannot retry or answer a landing, so it says where that is done.
    static func onTheMac(_ landing: WireLanding) -> String? { landing.needsYou ? "Handle this on your Mac for now." : nil }
}

/// What an intake's swarm adds to the intake's own row (the swarm card it replaces stays only for a
/// swarm whose intake has no row). One status, no repeats: the row's pill is the intake's execution
/// word, which already reads PAUSED for a paused swarm; agents are the rows beneath it; pool meters
/// are left out. Pure, so the copy is tested without a simulator screen.
struct IntakeSwarmLine: Equatable {
    enum Control: Equatable { case pause, resume }
    enum Tone: Equatable { case plain, warning, error }

    /// Replaces the pill: only for draining, the one swarm state the intake's own word cannot say.
    var pill: String?
    /// Replaces the row's fact when set: a failed command, or the swarm's own banner (its reason).
    var fact: String?
    var tone: Tone = .plain
    /// Appended to the row's fact: the time left, while the swarm is not paused.
    var suffix: String?
    var control: Control?
    /// Its branch on the way to main: a line of its own under the rest, which stays. The intake's
    /// other tasks can go on, even under a landing that has stopped.
    var landing: WireLanding?

    /// `completed`: every task of the intake is done. Its swarm may still idle, but there is no work
    /// left for a pause to hold, so the row offers no control.
    static func make(_ swarm: WireSwarm?, message: String?, completed: Bool = false) -> IntakeSwarmLine? {
        guard let swarm else { return nil }
        var line = IntakeSwarmLine(landing: swarm.landing)
        // Draining can do both; play resumes it, and the long press still offers Pause.
        if completed { line.control = nil }
        else if SwarmStyle.canResume(swarm) { line.control = .resume }
        else if SwarmStyle.canPause(swarm) { line.control = .pause }
        if swarm.state == "draining" { line.pill = "Draining" }
        if let message {
            line.fact = message
            line.tone = .error
        } else if let banner = swarm.banner, !banner.isEmpty {
            line.fact = banner
            line.tone = .warning
        } else if swarm.state != "paused", let eta = swarm.etaMinutes, eta > 0 {
            line.suffix = ETAFormat.duration(Double(eta))
        }
        return line
    }
}
