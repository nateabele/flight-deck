import CryptoKit
import Foundation
import IntakeKit
import OSLog

/// What the service knows of one landing beside its run. Losing any of it costs time, never work.
struct LandingNotes: Codable, Equatable {
    /// How many of the run's tests were judged. One more than this is the test it waits for.
    var judged = 0
    /// How often a test of this merge was cut off, by a crash or a restart of the Mac.
    var cutOff = 0
    /// How often in a row git, or the start of a test, failed at this step.
    var failures = 0
    /// The agents of main that were asked to commit.
    var told: Set<UUID> = []
    /// The files were held for their 30 minutes, and are free again.
    var letGo = false
    /// How long it has waited for main, without the time that no app was there. Saved every few minutes.
    var waited: TimeInterval = 0
    /// What nobody committed in the branch's folder, so that it does not land.
    var left: [String] = []
    /// It could not be told from the logs whose the failure is.
    var isUndecided = false
    /// Why the last run of the tests did not count, while they run again.
    var again: LandingText.Disturbed?
    /// What it halted over, where that can end without the person's Retry.
    var goesOnWith: Cause?
    var wait: LandingWait?
    /// Why it waits for the person now.
    var asks: Asks?
    /// For what the person was told, since it last needed nobody: "halted", and each of `Asks`.
    var alerted: Set<String> = []

    enum Asks: String, Codable {
        case unheld, inTheWay, wrongBranch, late
    }
    enum Cause: String, Codable {
        /// The project's settings were not ready, or wait for approval.
        case settings
        /// Its swarm was stopped, and may be started again.
        case swarm
        /// An update of main's checkout stopped halfway (`LandingBook.moving`).
        case halfway
        /// Its branch was gone.
        case branch
    }
}

extension LandingNotes {
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(judged: try c.decodeIfPresent(Int.self, forKey: .judged) ?? 0, cutOff: try c.decodeIfPresent(Int.self, forKey: .cutOff) ?? 0,
                  failures: try c.decodeIfPresent(Int.self, forKey: .failures) ?? 0, told: try c.decodeIfPresent(Set<UUID>.self, forKey: .told) ?? [],
                  letGo: try c.decodeIfPresent(Bool.self, forKey: .letGo) ?? false,
                  waited: try c.decodeIfPresent(TimeInterval.self, forKey: .waited) ?? 0, left: try c.decodeIfPresent([String].self, forKey: .left) ?? [],
                  isUndecided: try c.decodeIfPresent(Bool.self, forKey: .isUndecided) ?? false,
                  again: (try? c.decodeIfPresent(LandingText.Disturbed.self, forKey: .again)) ?? nil,
                  goesOnWith: (try? c.decodeIfPresent(Cause.self, forKey: .goesOnWith)) ?? nil,
                  // A wait that only a newer build knows starts again.
                  wait: (try? c.decodeIfPresent(LandingWait.self, forKey: .wait)) ?? nil,
                  asks: (try? c.decodeIfPresent(Asks.self, forKey: .asks)) ?? nil,
                  alerted: (try? c.decodeIfPresent(Set<String>.self, forKey: .alerted)) ?? nil ?? [])
    }
}

/// The landings of one project.
struct LandingBook: Codable, Equatable {
    /// One test run of main without a branch.
    struct MainTest: Codable, Equatable {
        var commit: String
        /// The test command it ran. The result of another one says nothing.
        var command: String
        var run: UUID
        /// It ended, and ran on that commit. Until then its result is nobody's.
        var isChecked: Bool?
    }
    /// An update of main's checkout. Saved right before git begins, when all of its files were as main has them,
    /// and gone only when they are that again or main has the merge. What else is found there meanwhile came from
    /// this update, whoever stopped it.
    struct Moving: Codable, Equatable {
        var files: [String]
        var branch: String
        var merge: String
        /// What was not as main has it at the last look. Nil until there was one.
        var left: LandingLeft?
        /// The person heard of it.
        var isTold: Bool?
        /// Why git could not say which files were left, in its own words.
        var unread: String?
    }
    /// Main fails its own tests, and who was told.
    struct RedMain: Codable, Equatable {
        var commit: String
        var failures: [String]
        var run: UUID?
        /// The task, or the need, that was filed for it. Nil until that worked.
        var task: String?
        /// `landing log` of this intake finds the log.
        var intake: UUID
        var tries = 0
    }
    /// The landing worktree, once its copies are there.
    struct Folder: Codable, Equatable {
        /// What the copies and the setup command were.
        var made: String
        /// The setup command, until it has ended well.
        var setup: UUID?
    }

    var runs: [LandingRun] = []
    /// By the run's id.
    var notes: [String: LandingNotes] = [:]
    /// Intake → its waves that are on main.
    var landed: [String: Set<Int>] = [:]
    /// The run that has the landing worktree.
    var turn: UUID?
    /// Runs in the landing worktree that were not yet seen to end. Until then nothing else may use it.
    var tests: Set<UUID> = []
    /// Intake → its last test, whose log the person can read.
    var logs: [String: UUID] = [:]
    /// Newest last.
    var mainTests: [MainTest] = []
    var redMain: RedMain?
    /// While there is one, nothing lands in this project.
    var moving: Moving?
    /// Intake → the closed tasks that a person said miss nothing, though their commit is not on the branch.
    var accepted: [String: Set<String>] = [:]
    /// Branch → what nobody committed in its folder when a wave with nothing to land was noted.
    var uncommitted: [String: [String]] = [:]
    /// Branch → what the person was told of its finished work that cannot land.
    var restingTold: [String: String] = [:]
    var folder: Folder?
    /// The branches that main must be brought into when they are quiet.
    var behind: Set<String> = []
    /// Branch → the rounds of fixes of a landing that stepped back, for the one that begins again.
    var steppedBack: [String: Int] = [:]
    /// Who holds the shared stack while tests run.
    var holder = UUID()

    static let keptMainTests = 5

    subscript(notes run: UUID) -> LandingNotes {
        get { notes[run.uuidString] ?? LandingNotes() }
        set { notes[run.uuidString] = newValue == LandingNotes() ? nil : newValue }
    }
    func landed(_ intake: UUID) -> Set<Int> { landed[intake.uuidString] ?? [] }

    /// The test runs whose logs something still needs.
    var keptRuns: Set<UUID> {
        tests.union(logs.values).union(mainTests.map(\.run)).union(runs.flatMap(\.gates)).union([redMain?.run, folder?.setup].compactMap { $0 })
    }

    var isEmpty: Bool { self == LandingBook(holder: holder) }
}

extension LandingBook {
    /// Only the runs must not be lost: each other field has a value to start again from.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        func get<T: Decodable>(_ key: CodingKeys, _ type: T.Type) -> T? { (try? c.decodeIfPresent(type, forKey: key)) ?? nil }
        self.init(runs: try c.decodeIfPresent(LandingRuns.self, forKey: .runs)?.runs ?? [],
                  notes: get(.notes, [String: LandingNotes].self) ?? [:], landed: get(.landed, [String: Set<Int>].self) ?? [:],
                  turn: get(.turn, UUID.self), tests: get(.tests, Set<UUID>.self) ?? [], logs: get(.logs, [String: UUID].self) ?? [:],
                  mainTests: get(.mainTests, [MainTest].self) ?? [], redMain: get(.redMain, RedMain.self), moving: get(.moving, Moving.self),
                  accepted: get(.accepted, [String: Set<String>].self) ?? [:], uncommitted: get(.uncommitted, [String: [String]].self) ?? [:],
                  restingTold: get(.restingTold, [String: String].self) ?? [:], folder: get(.folder, Folder.self),
                  behind: get(.behind, Set<String>.self) ?? [], steppedBack: get(.steppedBack, [String: Int].self) ?? [:], holder: get(.holder, UUID.self) ?? UUID())
    }
}

/// `<root>/landings/<16 hex of SHA-256(project)>.json`, `{"v":1,"project":…,"book":{…}}`. `root` is the folder
/// `swarms.json` is in. Only the app instance that writes the lock tables writes here (`LockService.isReady`).
@MainActor
final class LandingStore {
    static let fileVersion = 1
    private static let logger = Logger(subsystem: "dev.flightdeck.FlightDeck", category: "landing")

    private struct File: Codable { var v: Int; var project: String; var book: LandingBook }
    private struct Head: Decodable { var v: Int; var project: String? }
    private struct Count: Decodable {
        struct Book: Decodable { var runs: LandingRuns? }
        var book: Book?
    }

    private let directory: URL

    init(root: URL) { directory = root.appendingPathComponent("landings", isDirectory: true) }

    /// Whether any landing was ever saved. A Mac with no branch lane has no such folder, and none is made.
    var isThere: Bool { FileManager.default.fileExists(atPath: directory.path) }

    /// Project → its book. A file that cannot be read whole is copied aside first: the next save replaces it.
    func load() -> [String: LandingBook] {
        var books: [String: LandingBook] = [:]
        for name in (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? [] {
            // `agents.json` beside them is the Integrator's.
            guard name.hasSuffix(".json"), name.dropLast(5).count == 16, name.dropLast(5).allSatisfy(\.isHexDigit) else { continue }
            let url = directory.appendingPathComponent(name)
            let data = (try? Data(contentsOf: url)) ?? Data(), decoder = JSONDecoder()
            if let head = try? decoder.decode(Head.self, from: data), head.v > Self.fileVersion {
                keep(url, as: "v\(head.v)", because: "was written by a newer Flight Deck (v\(head.v))")
            } else if let file = try? decoder.decode(File.self, from: data) {
                let lost = (try? decoder.decode(Count.self, from: data))?.book?.runs?.lost ?? 0
                if lost > 0 { keep(url, as: "partly", because: "has \(lost) landing(s) that do not decode", copying: true) }
                books[file.project] = file.book
            } else {
                keep(url, as: "corrupt", because: "did not decode")
            }
        }
        return books
    }

    func save(_ book: LandingBook, project: String) {
        let digest = SHA256.hash(data: Data(project.utf8)).prefix(8).map { String(format: "%02x", $0) }.joined()
        let url = directory.appendingPathComponent("\(digest).json")
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            // Dates keep their full precision: the limits are counted from them.
            try encoder.encode(File(v: Self.fileVersion, project: project, book: book)).write(to: url, options: .atomic)
        } catch {
            Self.logger.error("could not save landings: \(String(describing: error), privacy: .public)")
        }
    }

    private func keep(_ url: URL, as tag: String, because reason: String, copying: Bool = false) {
        let aside = url.deletingLastPathComponent().appendingPathComponent("\(url.lastPathComponent).\(tag)-\(Int(Date().timeIntervalSince1970))")
        do {
            if copying { try FileManager.default.copyItem(at: url, to: aside) } else { try FileManager.default.moveItem(at: url, to: aside) }
            Self.logger.error("\(url.lastPathComponent, privacy: .public) \(reason, privacy: .public); kept as \(aside.lastPathComponent, privacy: .public)")
        } catch {
            Self.logger.error("\(url.lastPathComponent, privacy: .public) \(reason, privacy: .public) and could not be kept: \(String(describing: error), privacy: .public)")
        }
    }
}
