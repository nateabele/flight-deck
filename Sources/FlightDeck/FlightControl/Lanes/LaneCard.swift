import FleetKit
import Foundation
import IntakeKit

/// What an intake's card says under its swarm about the way of its work to main: the landing first, because
/// it can need the person, then the branch. No lines for an intake that has main to itself.
struct LaneCard: Equatable {
    enum Action: Equatable {
        case showLog, retry, setUp
        /// Starts the swarm of a branch that nothing lands any more.
        case land
        case showFolder
    }

    struct Line: Equatable {
        enum Subject: String { case landing, code, branch }
        var subject: Subject
        var text: String
        var needsYou = false
        var actions: [Action] = []
    }

    struct Facts {
        /// The intake's live swarm, else its newest.
        var record: SwarmRecord
        var landing: WireLanding? = nil
        var hasLog = false
        /// `IntakeDisplayStatus.waitingLine`, when it waits for code.
        var waiting: String? = nil
        var allTasksClosed = false
        /// The project got its branches after this swarm started.
        var isSetUp = false
        /// The lane's folder is there.
        var hasFolder = false
    }

    var lines: [Line] = []

    init(_ facts: Facts, now: Date) {
        if let landing = facts.landing {
            var actions: [Action] = facts.hasLog ? [.showLog] : []
            // One that waits for the person's file goes on by itself once that is committed.
            if landing.needsYou, landing.stage != LandingStage.waitingForMain.rawValue { actions.append(.retry) }
            lines.append(Line(subject: .landing, text: Self.text(landing, now: now), needsYou: landing.needsYou, actions: actions))
        }
        if let waiting = facts.waiting { lines.append(Line(subject: .code, text: waiting)) }
        if let branch = Self.branch(facts) { lines.append(branch) }
    }

    /// Whether a live swarm has any of these lines, without what must be read from disk.
    static func isNeeded(_ record: SwarmRecord, landing: WireLanding?, status: IntakeDisplayStatus?) -> Bool {
        landing != nil || record.laneRef != nil || record.laneNote != nil || status?.waitingForCode.isEmpty == false
    }

    private static func branch(_ facts: Facts) -> Line? {
        let record = facts.record
        guard let name = record.laneRef?.branch else {
            guard record.state != .stopped, let note = record.laneNote else { return nil }
            return shared(note, isSetUp: facts.isSetUp)
        }
        if record.state == .stopped {
            guard record.isLaneMade else { return nil }
            guard record.stopCause != .finished else {
                guard let why = record.keptBecause else { return nil }
                guard facts.hasFolder else { return Line(subject: .branch, text: "Branch \(name) has landed and is kept: \(why)") }
                let folder = (record.checkout as NSString).abbreviatingWithTildeInPath
                return Line(subject: .branch, text: "Branch \(name) has landed. Its folder \(folder) is kept: \(why)", actions: [.showFolder])
            }
            // The header says that it is paused. A stopped landing has a Retry of its own, and with open tasks
            // Run Tasks… goes on in the branch.
            return Line(subject: .branch, text: "Branch \(name) is kept until its work lands",
                        actions: facts.landing == nil && facts.allTasksClosed ? [.land] : [])
        }
        if record.hold?.kind == .preparing {
            // The banner says why there is none, unless it is only about the restart.
            return record.banner == nil || record.banner == SwarmStore.restartBanner ? Line(subject: .branch, text: "Making its branch \(name)") : nil
        }
        return Line(subject: .branch, text: "On branch \(name)")
    }

    /// An intake that works in main beside another one, and why.
    static func shared(_ note: String, isSetUp: Bool = false) -> Line {
        guard note != LaneKeeper.tasksInMain else { return Line(subject: .branch, text: "Shares main: \(note)") }
        // A lane never changes, so this swarm stays where it started.
        guard !isSetUp else { return Line(subject: .branch, text: "Shares main: it started before separate branches were set up") }
        return Line(subject: .branch, text: "Shares main: \(note)", actions: offers(note))
    }

    /// Under the release button: where the intake will work. Nil when it gets main to itself.
    static func start(_ choice: LaneKeeper.Choice?) -> Line? {
        switch choice {
        case .branch: Line(subject: .branch, text: "Will start on its own branch: another intake is running")
        case .main(let note?):
            note == LaneKeeper.tasksInMain ? nil : Line(subject: .branch, text: "Will share main: \(note)", actions: offers(note))
        case .main(nil), nil: nil
        }
    }

    /// Branches are not offered where the agents have worktrees of their own. The settings still let the person.
    private static func offers(_ note: String) -> [Action] { note == LaneKeeper.ownWorktrees ? [] : [.setUp] }

    // MARK: The landing's line

    /// The stages that end by themselves, where the minutes say whether it is still worth waiting.
    private static let timed: Set<LandingStage> = [.draining, .queued, .merging, .conflict, .testing, .retesting, .testingMain, .triage, .fixing]

    static func text(_ landing: WireLanding, now: Date) -> String {
        guard !landing.needsYou, LandingStage(rawValue: landing.stage).map(timed.contains) == true,
              let time = elapsed(since: landing.since, now: now) else { return landing.line }
        // No-break spaces, so that the minutes do not wrap onto a line by themselves.
        return "\(landing.line)\u{A0}·\u{A0}\(time.replacingOccurrences(of: " ", with: "\u{A0}"))"
    }

    /// "12 min", "1 h 5 min"; nil in the first minute.
    static func elapsed(since: Date, now: Date) -> String? {
        let minutes = Int(now.timeIntervalSince(since) / 60)
        guard minutes > 0 else { return nil }
        guard minutes >= 60 else { return "\(minutes) min" }
        return minutes % 60 == 0 ? "\(minutes / 60) h" : "\(minutes / 60) h \(minutes % 60) min"
    }
}

extension SwarmService {
    /// The swarm whose branch and landing an intake's card shows.
    func cardRecord(project: String, intake: UUID) -> SwarmRecord? {
        liveRecord(project: project, intake: intake) ?? record(project: project, intake: intake)
    }

    /// What main lacks of the intake's work, for its status (`IntakeDisplayStatus.derive`). From memory: a swarm
    /// in a branch finishes only once main has its work, so any other end leaves some behind.
    func landing(project: String, intake: UUID) -> IntakeLanding? {
        guard let record = cardRecord(project: project, intake: intake) else { return nil }
        if let landing = landings?.view(record.id) { return .open(needsYou: landing.needsYou) }
        guard record.isLaneMade else { return nil }
        if record.state != .stopped { return .due }
        return record.stopCause == .finished ? nil : .left
    }

    /// Where a swarm launched now for the intake would work; nil where nothing would start.
    func laneChoice(project: String, intake: UUID) -> LaneKeeper.Choice? {
        guard let laneKeeper, isEnabled(project) else { return nil }
        return laneKeeper.choose(project: project, intake: intake, title: intakeTitle(intake) ?? "",
                                 others: records(forProject: project).filter { $0.intake != intake },
                                 previous: record(project: project, intake: intake), isOpen: { !self.isClosed($0, project) })
    }

    /// The newest log of the project's tests.
    func lastTestLog(project: String) -> URL? {
        records(forProject: project).reversed().lazy.compactMap { self.landings?.log($0.id) }.first
    }
}
