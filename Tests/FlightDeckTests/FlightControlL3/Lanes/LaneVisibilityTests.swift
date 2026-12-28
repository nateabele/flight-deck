import IntakeKit
import XCTest
@testable import FlightDeck

/// A main checkout and one lane's worktree. Real git, with a home of its own.
private struct VisibilityRig {
    let root: URL
    let environment: [String: String]
    static let branch = "fc/history-1a2b3c4d"
    var state: URL { root.appendingPathComponent("state") }
    var main: String { root.appendingPathComponent("repo").path }
    var lane: String { root.appendingPathComponent("repo.fc/history-1a2b3c4d").path }

    init() throws {
        let made = FileManager.default.temporaryDirectory.appendingPathComponent("lane-visibility-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: made.appendingPathComponent("home"), withIntermediateDirectories: true)
        root = URL(fileURLWithPath: try XCTUnwrap(CheckoutPath.real(made.path)))
        var environment = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("GIT_") && $0.key != "XDG_CONFIG_HOME" }
        environment["HOME"] = root.appendingPathComponent("home").path
        self.environment = environment
        try Data("[user]\n\tname = t\n\temail = t@t\n".utf8).write(to: root.appendingPathComponent("home/.gitconfig"))
        try FileManager.default.createDirectory(atPath: main, withIntermediateDirectories: true)
        try git("init", "-q", "-b", "main", in: main)
        try commit("first", in: main)
        try git("worktree", "add", "-q", "-b", Self.branch, lane, in: main)
    }

    @discardableResult
    func git(_ args: String..., in dir: String) throws -> String {
        let process = Process(), out = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = ["git"] + args
        process.currentDirectoryURL = URL(fileURLWithPath: dir)
        process.environment = environment
        process.standardOutput = out
        process.standardError = out
        try process.run()
        let text = String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw NSError(domain: "git", code: Int(process.terminationStatus), userInfo: [NSLocalizedDescriptionKey: "\(args): \(text)"])
        }
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// A commit that adds one file, so that no two conflict. Answers its id.
    @discardableResult
    func commit(_ name: String, in dir: String) throws -> String {
        try Data(name.utf8).write(to: URL(fileURLWithPath: dir).appendingPathComponent("\(name).swift"))
        try git("add", "-A", in: dir)
        try git("commit", "-q", "-m", name, in: dir)
        return try git("rev-parse", "HEAD", in: dir)
    }

    /// The one file in `closes`, or nil.
    func file() throws -> URL? {
        let folder = state.appendingPathComponent("closes")
        guard FileManager.default.fileExists(atPath: folder.path) else { return nil }
        return try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil).first { $0.pathExtension == "json" }
    }

    func closes() throws -> [String: [String: Any]] {
        let file = try XCTUnwrap(try file())
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
        XCTAssertEqual(json["v"] as? Int, 1)
        return try XCTUnwrap(json["closes"] as? [String: [String: Any]])
    }
}

/// Real git that is counted, and that can be made to fail or to hang.
private final class WatchedRunner: CommandRunner, @unchecked Sendable {
    private let lock = NSLock()
    private var asked: [[String]] = []
    private var isBroken: @Sendable ([String]) -> Bool = { _ in false }
    private var held: ([String]) -> Bool = { _ in false }

    var calls: [[String]] { lock.withLock { asked } }
    /// The questions whether a commit is in a checkout.
    var ancestry: [[String]] { calls.filter { $0.first == "merge-base" } }
    func forget() { lock.withLock { asked = [] } }
    func fail(_ which: @escaping @Sendable ([String]) -> Bool) { lock.withLock { isBroken = which } }
    func work() { fail { _ in false } }
    func hold(_ on: Bool, only verb: String? = nil) { lock.withLock { held = { on && (verb == nil || $0.first == verb) } } }

    func run(executable: String, arguments: [String], cwd: URL, environment: [String: String],
             processGroup: Bool, onSpawn: (@Sendable (Int32) -> Void)?) async throws -> CommandResult {
        let broken = lock.withLock { asked.append(arguments); return isBroken(arguments) }
        while lock.withLock({ held(arguments) }) { try await Task.sleep(nanoseconds: 5_000_000) }
        if broken { throw CocoaError(.fileNoSuchFile) }
        return try await SystemCommandRunner().run(executable: executable, arguments: arguments, cwd: cwd, environment: environment,
                                                   processGroup: processGroup, onSpawn: onSpawn)
    }
}

@MainActor
final class LaneVisibilityTests: XCTestCase {
    private var rig: VisibilityRig!
    private var runner: WatchedRunner!
    private var clock = Date(timeIntervalSince1970: 1_800_000_000)
    private var visibility: LaneVisibility!

    override func setUp() async throws {
        rig = try VisibilityRig()
        runner = WatchedRunner()
        visibility = make()
    }
    override func tearDown() async throws { try? FileManager.default.removeItem(at: rig.root) }

    /// As after an app restart: only the file is left.
    private func make(limit: TimeInterval = 120) -> LaneVisibility {
        let environment = rig.environment
        return LaneVisibility(root: rig.state, git: LandingGit(runner: runner, environment: { environment }), now: { [unowned self] in clock },
                              branchGit: BranchGit(runner: runner, environment: { environment }), limit: limit)
    }

    /// `edges` are (dependent, prerequisite); "closed" names the closed tasks.
    private func graph(_ edges: [(String, String)], closed: Set<String>, other: [String: String] = [:]) -> GraphSnapshot {
        let ids = Set(edges.flatMap { [$0.0, $0.1] })
        return GraphSnapshot(beads: Dictionary(uniqueKeysWithValues: ids.map {
            ($0, BeadSnapshot(id: $0, title: $0, status: closed.contains($0) ? "closed" : other[$0] ?? "open"))
        }), edges: Set(edges.map { DepEdge(dependent: $0.0, dependency: $0.1) }))
    }

    private var onP1: GraphSnapshot { graph([("a1", "p1")], closed: ["p1"]) }

    private func hidden(in checkout: String, _ graph: GraphSnapshot? = nil) async -> [String: HiddenCode] {
        await visibility.hidden(project: rig.main, checkout: checkout, graph: graph ?? onP1)
    }

    /// The task is closed by a swarm, and git has said at which commit.
    private func closeInLane(_ task: String) async {
        await visibility.noteClose(task, project: rig.main, lane: VisibilityRig.branch, checkout: rig.lane)
        await visibility.settle()
    }
    private func closeInMain(_ task: String) async {
        await visibility.noteClose(task, project: rig.main, lane: "main", checkout: rig.main)
        await visibility.settle()
    }

    func testATaskWaitsForCodeFromAnotherLane() async throws {
        visibility.laneStarted(project: rig.main)
        try rig.commit("p1", in: rig.lane)
        await closeInLane("p1")
        var waits = await hidden(in: rig.main)
        XCTAssertEqual(waits, ["a1": HiddenCode(prerequisite: "p1")])
        waits = await hidden(in: rig.lane)
        XCTAssertEqual(waits, [:], "it is where it was made")
        // What the lane does next is not what the task waits for.
        try rig.git("merge", "-q", "--no-ff", "-m", "land", VisibilityRig.branch, in: rig.main)
        try rig.commit("later", in: rig.lane)
        waits = await hidden(in: rig.main)
        XCTAssertEqual(waits, [:])

        let back = graph([("b1", "p2")], closed: ["p2"])
        try rig.commit("p2", in: rig.main)
        await closeInMain("p2")
        waits = await hidden(in: rig.lane, back)
        XCTAssertEqual(waits, ["b1": HiddenCode(prerequisite: "p2")])
        waits = await hidden(in: rig.main, back)
        XCTAssertEqual(waits, [:])
        try rig.git("merge", "-q", "-m", "update", "main", in: rig.lane)
        waits = await hidden(in: rig.lane, back)
        XCTAssertEqual(waits, [:])
    }

    /// Only an open task waits, and only for a prerequisite that exists.
    func testOnlyOpenTasksWait() async throws {
        try rig.commit("p1", in: rig.lane)
        await closeInLane("p1")
        runner.forget()
        for graph in [graph([("a1", "p1")], closed: ["a1", "p1"]), graph([("a1", "p1")], closed: ["p1"], other: ["a1": "in_progress"]),
                      graph([("a1", "p1")], closed: [], other: ["p1": "tombstone"]),
                      GraphSnapshot(beads: ["a1": BeadSnapshot(id: "a1", title: "a1", status: "open")],
                                    edges: [DepEdge(dependent: "a1", dependency: "p1")])] {
            let waits = await hidden(in: rig.main, graph)
            XCTAssertEqual(waits, [:])
        }
        XCTAssertEqual(runner.calls, [])
    }

    /// `br` may call the dependent ready before the graph read that shows the close.
    func testACloseHoldsBeforeTheGraphShowsIt() async throws {
        try rig.commit("p1", in: rig.lane)
        await closeInLane("p1")
        let waits = await hidden(in: rig.main, graph([("a1", "p1")], closed: []))
        XCTAssertEqual(waits, ["a1": HiddenCode(prerequisite: "p1")])
    }

    func testAClosedTaskWithNoRecordHoldsNothing() async throws {
        try rig.commit("p1", in: rig.lane)
        await closeInLane("other")
        runner.forget()
        let waits = await hidden(in: rig.main)
        XCTAssertEqual(waits, [:])
        XCTAssertEqual(runner.calls, [])
    }

    func testACommitThatNoLongerExistsHoldsNothing() async throws {
        await closeInLane("p1")
        let file = try XCTUnwrap(try rig.file())
        try Data(#"{"v":1,"closes":{"p1":{"commit":"\#(String(repeating: "1", count: 40))","lane":"fc/x","at":"2027-01-15T08:00:00Z"}}}"#.utf8).write(to: file)
        visibility = make()
        let waits = await hidden(in: rig.main)
        XCTAssertEqual(waits, [:])
        XCTAssertTrue(runner.calls.contains { $0.last?.hasPrefix("1111") == true }, "git was asked")
    }

    func testAGitThatCannotAnswerHoldsTheTask() async throws {
        try rig.commit("p1", in: rig.lane)
        await closeInLane("p1")
        let unsure = ["a1": HiddenCode(prerequisite: "p1", unsure: true)]
        runner.fail { $0.first == "merge-base" }
        var waits = await hidden(in: rig.main)
        XCTAssertEqual(waits, unsure)
        runner.fail { _ in true }
        waits = await hidden(in: rig.main)
        XCTAssertEqual(waits, unsure)
        // It is asked again, since nothing was learnt. A read that the failing git left under way must be over first, or
        // a loaded Mac hands its answer to the next look.
        await visibility.settle()
        runner.work()
        waits = await hidden(in: rig.main)
        XCTAssertEqual(waits, ["a1": HiddenCode(prerequisite: "p1")])
    }

    /// The listing of branches starts beside the head. When git fails for the head the look is over: a look right
    /// after must not join the listing that was left under way, and take its failure as its own answer.
    func testALookAfterAFailedOneDoesNotJoinItsLeftoverListing() async throws {
        try rig.commit("p1", in: rig.lane)
        await closeInLane("p1")
        runner.fail { $0.first == "rev-parse" || $0.first == "for-each-ref" }
        runner.hold(true, only: "for-each-ref")
        let first = Task { await self.hidden(in: self.rig.main) }
        while !runner.calls.contains(where: { $0.first == "for-each-ref" }) { try await Task.sleep(nanoseconds: 2_000_000) }
        // Git works again from here on; the listing that is under way was asked while it failed, and ends later.
        runner.work()
        Task { try? await Task.sleep(nanoseconds: 150_000_000); self.runner.hold(false) }
        let failed = await first.value
        XCTAssertEqual(failed, ["a1": HiddenCode(prerequisite: "p1", unsure: true)])
        let waits = await hidden(in: rig.main)
        XCTAssertEqual(waits, ["a1": HiddenCode(prerequisite: "p1")], "a finished failure is not joined by a later look")
    }

    /// "On its way" is true of one of them, so the reason does not say that git could not tell.
    func testAKnownReasonComesBeforeAnUnansweredOne() async throws {
        let unanswered = try rig.commit("p1", in: rig.lane)
        await closeInLane("p1")
        try rig.commit("p2", in: rig.lane)
        await closeInLane("p2")
        runner.fail { $0.first == "merge-base" && $0.contains(unanswered) }
        let waits = await hidden(in: rig.main, graph([("a1", "p1"), ("a1", "p2"), ("a2", "p1")], closed: ["p1", "p2"]))
        XCTAssertEqual(waits, ["a1": HiddenCode(prerequisite: "p2"), "a2": HiddenCode(prerequisite: "p1", unsure: true)])
    }

    /// Without the commit the task could start without the code, so the close is kept and read again.
    func testACloseGitCouldNotReadHoldsUntilItCan() async throws {
        try rig.commit("p1", in: rig.lane)
        runner.fail { _ in true }
        await closeInLane("p1")
        XCTAssertNil(try rig.closes()["p1"]?["commit"])
        var waits = await hidden(in: rig.main)
        XCTAssertEqual(waits, ["a1": HiddenCode(prerequisite: "p1", unsure: true)])
        visibility = make()
        waits = await hidden(in: rig.main)
        XCTAssertEqual(waits, ["a1": HiddenCode(prerequisite: "p1", unsure: true)], "also after a restart")
        runner.work()
        waits = await hidden(in: rig.main)
        XCTAssertEqual(waits, ["a1": HiddenCode(prerequisite: "p1")])
        waits = await hidden(in: rig.lane)
        XCTAssertEqual(waits, [:])
    }

    /// A lane's folder goes only once main has its work.
    func testAnUnreadCloseOfALaneThatIsGoneIsReadInMain() async throws {
        try rig.commit("p1", in: rig.lane)
        runner.fail { _ in true }
        await closeInLane("p1")
        runner.work()
        try rig.git("merge", "-q", "--no-ff", "-m", "land", VisibilityRig.branch, in: rig.main)
        try rig.git("worktree", "remove", rig.lane, in: rig.main)
        let waits = await hidden(in: rig.main)
        XCTAssertEqual(waits, [:])
    }

    func testReopeningForgetsTheCommit() async throws {
        try rig.commit("p1", in: rig.lane)
        await closeInLane("p1")
        visibility.noteReopened("p1", project: rig.main)
        XCTAssertFalse(visibility.isNoted("p1", project: rig.main))
        var waits = await hidden(in: rig.main)
        XCTAssertEqual(waits, [:])
        visibility = make()
        waits = await hidden(in: rig.main)
        XCTAssertEqual(waits, [:], "also on disk")

        // Closed again, it is the new commit that counts.
        try rig.git("merge", "-q", "--no-ff", "-m", "land", VisibilityRig.branch, in: rig.main)
        let second = try rig.commit("p1 again", in: rig.lane)
        await closeInLane("p1")
        XCTAssertEqual(try rig.closes()["p1"]?["commit"] as? String, second)
        waits = await hidden(in: rig.main)
        XCTAssertEqual(waits, ["a1": HiddenCode(prerequisite: "p1")])
    }

    func testReopeningWhileTheCommitIsReadLeavesNoRecord() async throws {
        runner.hold(true)
        await visibility.noteClose("p1", project: rig.main, lane: VisibilityRig.branch, checkout: rig.lane)
        visibility.noteReopened("p1", project: rig.main)
        runner.hold(false)
        await visibility.settle()
        XCTAssertFalse(visibility.isNoted("p1", project: rig.main))
        XCTAssertTrue(try rig.closes().isEmpty)
    }

    /// It would not return while git hangs.
    func testNotingACloseDoesNotWaitForGit() async throws {
        let tip = try rig.commit("p1", in: rig.lane)
        runner.hold(true)
        await visibility.noteClose("p1", project: rig.main, lane: VisibilityRig.branch, checkout: rig.lane)
        XCTAssertTrue(visibility.isNoted("p1", project: rig.main))
        XCTAssertNotNil(try rig.closes()["p1"], "an app that quits now still holds what depends on it")
        runner.hold(false)
        await visibility.settle()
        XCTAssertEqual(try rig.closes()["p1"]?["commit"] as? String, tip)
    }

    func testAProjectWithoutLanesAsksGitNothing() async throws {
        await closeInMain("p1")
        visibility.noteReopened("p1", project: rig.main)
        await closeInMain("p1")
        let waits = await visibility.hidden(project: rig.main + "/", checkout: rig.main, graph: onP1)
        XCTAssertEqual(waits, [:])
        XCTAssertEqual(runner.calls, [])
        XCTAssertFalse(FileManager.default.fileExists(atPath: rig.state.path))

        // From its first lane on, a close in main counts, also after a restart.
        visibility.laneStarted(project: rig.main)
        visibility = make()
        await closeInMain("p1")
        XCTAssertEqual(try rig.closes()["p1"]?["lane"] as? String, "main")
    }

    /// A lane is also known by its checkout, so a missed start costs little.
    func testAskingForALanesCheckoutStartsTheRecords() async throws {
        _ = await hidden(in: rig.lane)
        XCTAssertEqual(runner.calls, [])
        await closeInMain("p1")
        XCTAssertTrue(visibility.isNoted("p1", project: rig.main))
    }

    func testACommitOnceSeenIsNotAskedAboutAgain() async throws {
        try rig.commit("p1", in: rig.lane)
        await closeInLane("p1")
        let shared = graph([("a1", "p1"), ("a2", "p1")], closed: ["p1"])
        _ = await hidden(in: rig.main, shared)
        XCTAssertEqual(runner.ancestry.count, 1, "two tasks, one question")
        // Nothing can have arrived while the checkout is at the same commit.
        runner.forget()
        let waits = await hidden(in: rig.main, shared)
        XCTAssertEqual(waits.count, 2)
        XCTAssertEqual(runner.calls.compactMap(\.first).sorted(), ["for-each-ref", "rev-parse"], "only where the checkout and the branches are")

        try rig.git("merge", "-q", "--no-ff", "-m", "land", VisibilityRig.branch, in: rig.main)
        _ = await hidden(in: rig.main, shared)
        XCTAssertEqual(runner.ancestry.count, 1)
        runner.forget()
        try rig.commit("more", in: rig.main)
        let after = await hidden(in: rig.main, shared)
        XCTAssertEqual(after, [:])
        XCTAssertEqual(runner.calls, [])
    }

    func testTwoPassesAtOnceAskOnce() async throws {
        let both = graph([("a1", "p1"), ("a2", "p2")], closed: ["p1", "p2"])
        for task in ["p1", "p2"] {
            try rig.commit(task, in: rig.lane)
            await closeInLane(task)
        }
        runner.forget()
        async let one = hidden(in: rig.main, both)
        async let two = hidden(in: rig.main, both)
        let (first, second) = await (one, two)
        XCTAssertEqual(first, ["a1": HiddenCode(prerequisite: "p1"), "a2": HiddenCode(prerequisite: "p2")])
        XCTAssertEqual(second, first)
        // Both in main, and p1 in the lane: p2 is the lane's tip.
        XCTAssertEqual(runner.ancestry.count, 3)
        XCTAssertEqual(Set(runner.ancestry).count, 3)
        XCTAssertEqual(runner.calls.filter { $0.first == "for-each-ref" }.count, 1)
        XCTAssertEqual(runner.calls.filter { $0.last == "HEAD^{commit}" }.count, 1)
    }

    func testTheFileKeepsTheCommitTheLaneAndTheTime() async throws {
        let tip = try rig.commit("p1", in: rig.lane)
        await closeInLane("p1")
        let p1 = try XCTUnwrap(try rig.closes()["p1"])
        XCTAssertEqual(p1["commit"] as? String, tip)
        XCTAssertEqual(p1["lane"] as? String, VisibilityRig.branch)
        XCTAssertEqual(p1["at"] as? String, "2027-01-15T08:00:00Z")
        XCTAssertEqual(p1["checkout"] as? String, rig.lane)
        XCTAssertEqual(p1["branch"] as? String, VisibilityRig.branch)
        XCTAssertEqual(p1.count, 5)
        visibility = make()
        let waits = await hidden(in: rig.main)
        XCTAssertEqual(waits, ["a1": HiddenCode(prerequisite: "p1")])
    }

    func testANewerOrCorruptFileIsMovedAside() async throws {
        await closeInLane("p1")
        let file = try XCTUnwrap(try rig.file())
        for (text, tag) in [(#"{"v":2,"closes":"a shape this build does not know"}"#, "v2"), ("not json", "corrupt")] {
            try Data(text.utf8).write(to: file)
            visibility = make()
            XCTAssertFalse(visibility.isNoted("p1", project: rig.main))
            XCTAssertEqual(try rig.closes().count, 0, "the project still has lanes")
            await closeInLane("p1")
            let names = try FileManager.default.contentsOfDirectory(atPath: file.deletingLastPathComponent().path)
            let aside = try XCTUnwrap(names.first { $0.hasPrefix("\(file.lastPathComponent).\(tag)-") }, "\(names)")
            XCTAssertEqual(try String(contentsOf: file.deletingLastPathComponent().appendingPathComponent(aside), encoding: .utf8), text)
            XCTAssertNotNil(try rig.closes()["p1"])
        }
    }

    /// A task can be given a new prerequisite, so a record goes only when it is old, nothing open depends on
    /// it and main has its code: then every later lane starts with it.
    func testAnOldRecordThatNothingNeedsIsForgottenOnceMainHasIt() async throws {
        try rig.commit("p1", in: rig.lane)
        for task in ["p1", "needed", "p3"] { await closeInLane(task) }
        let tasks = graph([("a1", "needed"), ("done", "p1"), ("done", "p3")], closed: ["needed", "p1", "p3", "done"])
        func noted() -> [String] { ["needed", "p1", "p3"].filter { visibility.isNoted($0, project: rig.main) } }

        clock += LaneVisibility.keepFor + 1
        await closeInLane("p3")
        _ = await hidden(in: rig.main, tasks)
        XCTAssertEqual(noted(), ["needed", "p1", "p3"], "main does not have it")
        try rig.git("merge", "-q", "--no-ff", "-m", "land", VisibilityRig.branch, in: rig.main)
        _ = await hidden(in: rig.lane, tasks)
        XCTAssertEqual(noted(), ["needed", "p1", "p3"], "another lane may still lack it")
        _ = await hidden(in: rig.main, tasks)
        XCTAssertEqual(noted(), ["needed", "p3"], "p3 was closed just now")
        XCTAssertEqual(try rig.closes().keys.sorted(), ["needed", "p3"])
    }

    // MARK: Commits that were rewritten, and branches that are gone

    private let held = ["a1": HiddenCode(prerequisite: "p1")]
    private let unsure = ["a1": HiddenCode(prerequisite: "p1", unsure: true)]

    /// The lane's folder is removed, and its branch too when asked.
    private func removeLane(branch: Bool) throws {
        try rig.git("worktree", "remove", "--force", rig.lane, in: rig.main)
        if branch { try rig.git("branch", "-q", "-D", VisibilityRig.branch, in: rig.main) }
    }

    func testACloseInTheSameLaneHoldsNothingAndAsksNothing() async throws {
        visibility.laneStarted(project: rig.main)
        try rig.commit("p1", in: rig.lane)
        await closeInLane("p1")
        await closeInMain("p2")
        try rig.git("commit", "-q", "--amend", "-m", "again", in: rig.lane)
        for _ in 0..<2 {
            runner.forget()
            var waits = await hidden(in: rig.lane)
            XCTAssertEqual(waits, [:])
            waits = await hidden(in: rig.main, graph([("b1", "p2")], closed: ["p2"]))
            XCTAssertEqual(waits, [:])
            XCTAssertEqual(runner.calls, [])
            visibility = make()
        }
    }

    func testAnAmendedCommitIsFollowed() async throws {
        let first = try rig.commit("p1", in: rig.lane)
        await closeInLane("p1")
        try rig.git("commit", "-q", "--amend", "-m", "better words", in: rig.lane)
        let second = try rig.git("rev-parse", "HEAD", in: rig.lane)
        XCTAssertNotEqual(first, second)
        var waits = await hidden(in: rig.main)
        XCTAssertEqual(waits, held)
        XCTAssertEqual(try rig.closes()["p1"]?["commit"] as? String, second)

        // Amended and landed between two passes.
        try rig.git("commit", "-q", "--amend", "-m", "best words", in: rig.lane)
        try rig.git("merge", "-q", "--no-ff", "-m", "land", VisibilityRig.branch, in: rig.main)
        waits = await hidden(in: rig.main)
        XCTAssertEqual(waits, [:])
    }

    func testARebaseOfMainIsFollowed() async throws {
        visibility.laneStarted(project: rig.main)
        try rig.git("branch", "upstream", in: rig.main)
        let first = try rig.commit("p1", in: rig.main)
        await closeInMain("p1")
        var waits = await hidden(in: rig.lane)
        XCTAssertEqual(waits, held)
        try rig.git("checkout", "-q", "upstream", in: rig.main)
        try rig.commit("theirs", in: rig.main)
        try rig.git("checkout", "-q", "main", in: rig.main)
        try rig.git("rebase", "-q", "upstream", in: rig.main)
        waits = await hidden(in: rig.lane)
        XCTAssertEqual(waits, held)
        XCTAssertNotEqual(try rig.closes()["p1"]?["commit"] as? String, first)
        try rig.git("merge", "-q", "-m", "update", "main", in: rig.lane)
        waits = await hidden(in: rig.lane)
        XCTAssertEqual(waits, [:])
    }

    /// The main checkout can be on another branch for a while. Its tip says nothing about what main closed.
    func testAnotherBranchInTheMainCheckoutIsNotARewrite() async throws {
        visibility.laneStarted(project: rig.main)
        let commit = try rig.commit("p1", in: rig.main)
        await closeInMain("p1")
        try rig.git("checkout", "-q", "-b", "other", "main~1", in: rig.main)
        let waits = await hidden(in: rig.lane)
        XCTAssertEqual(waits, held)
        XCTAssertEqual(try rig.closes()["p1"]?["commit"] as? String, commit)
    }

    func testABranchDeletedAfterASquashHoldsNothing() async throws {
        try rig.commit("p1", in: rig.lane)
        await closeInLane("p1")
        var waits = await hidden(in: rig.main)
        XCTAssertEqual(waits, held)
        try rig.git("merge", "-q", "--squash", VisibilityRig.branch, in: rig.main)
        try rig.git("commit", "-q", "-m", "squashed", in: rig.main)
        try removeLane(branch: true)
        waits = await hidden(in: rig.main)
        XCTAssertEqual(waits, [:])
    }

    /// Main did not move, so what was learnt about main alone would hold the task for ever.
    func testABranchDeletedWithoutLandingHoldsNothing() async throws {
        try rig.commit("p1", in: rig.lane)
        await closeInLane("p1")
        var waits = await hidden(in: rig.main)
        XCTAssertEqual(waits, held)
        try removeLane(branch: true)
        waits = await hidden(in: rig.main)
        XCTAssertEqual(waits, [:])
    }

    /// After a landing the branch goes, and its commit is on main: another lane still has to take it in.
    func testACommitOnAnotherBranchStillHolds() async throws {
        let other = rig.root.appendingPathComponent("repo.fc/other-5e6f7a8b").path
        try rig.git("worktree", "add", "-q", "-b", "fc/other-5e6f7a8b", other, in: rig.main)
        try rig.commit("p1", in: rig.lane)
        await closeInLane("p1")
        try rig.git("merge", "-q", "--no-ff", "-m", "land", VisibilityRig.branch, in: rig.main)
        try removeLane(branch: true)
        var waits = await hidden(in: other)
        XCTAssertEqual(waits, held)
        runner.forget()
        waits = await hidden(in: other)
        XCTAssertEqual(waits, held)
        XCTAssertEqual(runner.calls.count, 2, "\(runner.calls)")
        try rig.git("merge", "-q", "-m", "update", "main", in: other)
        waits = await hidden(in: other)
        XCTAssertEqual(waits, [:])
    }

    func testUnknownBranchesHoldTheTask() async throws {
        try rig.commit("p1", in: rig.lane)
        await closeInLane("p1")
        try removeLane(branch: true)
        for last in ["refs/heads", "--contains"] {
            runner.fail { $0.first == "for-each-ref" && (last == "refs/heads" || $0.contains(last)) }
            let waits = await hidden(in: rig.main)
            XCTAssertEqual(waits, unsure)
        }
    }

    // MARK: Folders that are gone

    /// A finished lane's folder goes to the Trash, and a relaunch starts in main.
    func testALaneWhoseFolderIsGoneIsAnsweredForMain() async throws {
        visibility.laneStarted(project: rig.main)
        try rig.commit("p2", in: rig.main)
        await closeInMain("p2")
        try rig.commit("p1", in: rig.lane)
        await closeInLane("p1")
        try removeLane(branch: false)
        let both = graph([("a1", "p1"), ("b1", "p2")], closed: ["p1", "p2"])
        var waits = await hidden(in: rig.lane, both)
        XCTAssertEqual(waits, held, "main has p2, and not what the lane closed")
        try rig.git("merge", "-q", "--no-ff", "-m", "land", VisibilityRig.branch, in: rig.main)
        waits = await hidden(in: rig.lane, both)
        XCTAssertEqual(waits, [:])
    }

    /// Main's tip in its place would say that main has the code.
    func testAnUnreadCloseIsReadOnTheLanesBranchWhenItsFolderIsGone() async throws {
        let tip = try rig.commit("p1", in: rig.lane)
        runner.fail { _ in true }
        await closeInLane("p1")
        try removeLane(branch: false)
        runner.fail { $0.first == "for-each-ref" }
        var waits = await hidden(in: rig.main)
        XCTAssertEqual(waits, unsure)
        XCTAssertNil(try rig.closes()["p1"]?["commit"])
        runner.work()
        waits = await hidden(in: rig.main)
        XCTAssertEqual(waits, held)
        XCTAssertEqual(try rig.closes()["p1"]?["commit"] as? String, tip)
    }

    // MARK: The file, and limits

    func testAFileThatCannotBeReadIsLeftAloneAndReadLater() async throws {
        let tip = try rig.commit("p1", in: rig.lane)
        for task in ["p1", "p3"] { await closeInLane(task) }
        let file = try XCTUnwrap(try rig.file())
        let before = try Data(contentsOf: file)
        func mode(_ bits: Int) throws { try FileManager.default.setAttributes([.posixPermissions: bits], ofItemAtPath: file.path) }
        try mode(0)
        visibility = make()
        let waits = await hidden(in: rig.main)
        XCTAssertEqual(waits, unsure, "its record may be there")
        // What happens meanwhile is kept.
        await closeInLane("p2")
        visibility.noteReopened("p3", project: rig.main)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: file.deletingLastPathComponent().path), [file.lastPathComponent])
        try mode(0o600)
        XCTAssertEqual(try Data(contentsOf: file), before)

        let after = await hidden(in: rig.main)
        XCTAssertEqual(after, held)
        XCTAssertEqual(try rig.closes().keys.sorted(), ["p1", "p2"])
        XCTAssertEqual(try rig.closes()["p1"]?["commit"] as? String, tip)
    }

    func testAnOldRecordWithoutACommitIsForgottenWhenNothingNeedsIt() async throws {
        runner.fail { _ in true }
        for task in ["p1", "p2"] { await closeInLane(task) }
        let tasks = graph([("a1", "p1"), ("done", "p2")], closed: ["p1", "p2", "done"])
        _ = await hidden(in: rig.main, tasks)
        XCTAssertTrue(visibility.isNoted("p2", project: rig.main))
        clock += LaneVisibility.keepFor + 1
        _ = await hidden(in: rig.main, tasks)
        XCTAssertFalse(visibility.isNoted("p2", project: rig.main))
        XCTAssertTrue(visibility.isNoted("p1", project: rig.main))
    }

    func testAGitThatAnswersNothingIsNotAskedOnAndOn() async throws {
        let tasks = (0..<9).map { "p\($0)" }
        for task in tasks {
            try rig.commit(task, in: rig.lane)
            await closeInLane(task)
        }
        runner.forget()
        runner.fail { $0.first == "merge-base" }
        let all = graph(tasks.map { ("after \($0)", $0) }, closed: Set(tasks))
        var waits = await hidden(in: rig.main, all)
        XCTAssertEqual(waits.count, 9)
        XCTAssertTrue(waits.values.allSatisfy(\.unsure))
        XCTAssertLessThanOrEqual(runner.ancestry.count, 4)
        runner.work()
        waits = await hidden(in: rig.main, all)
        XCTAssertEqual(waits.count, 9)
        XCTAssertFalse(waits.values.contains(where: \.unsure))
    }

    /// Whichever question hangs: the read of the close, where the checkout is, or whether it has the commit.
    func testAnAnswerThatTakesTooLongIsUnsure() async throws {
        XCTAssertEqual(LaneVisibility.patience, 10)
        try rig.commit("p1", in: rig.lane)
        runner.hold(true)
        visibility = make(limit: 0.3)
        await visibility.noteClose("p1", project: rig.main, lane: VisibilityRig.branch, checkout: rig.lane)
        let start = Date()
        var waits = await hidden(in: rig.main)
        XCTAssertEqual(waits, unsure)
        runner.hold(false)
        await visibility.settle()
        for verb in ["rev-parse", "for-each-ref", "merge-base"] {
            runner.hold(true, only: verb)
            waits = await hidden(in: rig.main)
            XCTAssertEqual(waits, unsure, verb)
            runner.hold(false)
        }
        XCTAssertLessThan(Date().timeIntervalSince(start), 30)
        visibility = make()
        waits = await hidden(in: rig.main)
        XCTAssertEqual(waits, held)
    }

    /// A lane's agent went to another branch, or to none, and closed the task there. The lane's own branch
    /// does not have that code.
    func testACloseOffTheLanesBranchIsHeldUntilItsCodeIsThere() async throws {
        for (task, away) in [("p1", "side"), ("p2", nil)] {
            if let away { try rig.git("checkout", "-q", "-b", away, in: rig.lane) } else { try rig.git("checkout", "-q", "--detach", in: rig.lane) }
            let commit = try rig.commit(task, in: rig.lane), graph = graph([("a1", task)], closed: [task])
            await closeInLane(task)
            var waits = await hidden(in: rig.main, graph)
            // That branch's tip is the closing commit. With no branch nobody can say what becomes of it.
            XCTAssertEqual(waits, ["a1": HiddenCode(prerequisite: task, unsure: away == nil)])
            XCTAssertEqual(try rig.closes()[task]?["commit"] as? String, away == nil ? nil : commit)
            try rig.git("checkout", "-q", VisibilityRig.branch, in: rig.lane)
            try rig.git("merge", "-q", commit, in: rig.lane)
            waits = await hidden(in: rig.main, graph)
            XCTAssertEqual(waits, ["a1": HiddenCode(prerequisite: task)])
            try rig.git("merge", "-q", commit, in: rig.main)
            waits = await hidden(in: rig.main, graph)
            XCTAssertEqual(waits, [:])
        }
    }

    // MARK: The same changes under another id

    /// Two commits of the lane, the second of them the one that closed p1, and main moved on.
    private func twoInLane() async throws -> [String] {
        visibility.laneStarted(project: rig.main)
        let ids = [try rig.commit("p0", in: rig.lane), try rig.commit("p1", in: rig.lane)]
        await closeInLane("p1")
        try rig.commit("elsewhere", in: rig.main)
        let waits = await hidden(in: rig.main)
        XCTAssertEqual(waits, ["a1": HiddenCode(prerequisite: "p1")], "precondition")
        return ids
    }

    /// Somebody rebased the branch into main by hand and kept it. Its own commits never arrive.
    func testABranchRebasedIntoMainAndKeptHoldsNothing() async throws {
        let ids = try await twoInLane()
        try rig.git("cherry-pick", ids[0], ids[1], in: rig.main)
        var waits = await hidden(in: rig.main)
        XCTAssertEqual(waits, [:])
        // Final, like a commit that arrived: what the branch does next brings nothing back.
        runner.forget()
        try rig.commit("later", in: rig.lane)
        waits = await hidden(in: rig.main)
        XCTAssertEqual(waits, [:])
        XCTAssertEqual(runner.calls.filter { $0.first == "cherry" }, [])
    }

    func testARebaseThatLeftOneCommitOutStillHolds() async throws {
        let ids = try await twoInLane()
        try rig.git("cherry-pick", ids[1], in: rig.main)
        var waits = await hidden(in: rig.main)
        XCTAssertEqual(waits, ["a1": HiddenCode(prerequisite: "p1")])
        runner.forget()
        waits = await hidden(in: rig.main)
        XCTAssertEqual(waits, ["a1": HiddenCode(prerequisite: "p1")])
        XCTAssertEqual(runner.calls.filter { $0.first == "cherry" }, [], "not asked again while neither branch moves")
        try rig.git("cherry-pick", ids[0], in: rig.main)
        waits = await hidden(in: rig.main)
        XCTAssertEqual(waits, [:])
    }

    func testACherryPickWithAChangedHunkStillHolds() async throws {
        let ids = try await twoInLane()
        try rig.git("cherry-pick", ids[0], ids[1], in: rig.main)
        try Data("another p1".utf8).write(to: URL(fileURLWithPath: rig.main + "/p1.swift"))
        try rig.git("commit", "-q", "-a", "--amend", "-m", "p1", in: rig.main)
        let waits = await hidden(in: rig.main)
        XCTAssertEqual(waits, ["a1": HiddenCode(prerequisite: "p1")])
    }

    /// `git cherry` leaves merges out, and one can hold lines that somebody wrote to solve a conflict.
    func testAMergeWithLinesOfItsOwnStillHolds() async throws {
        visibility.laneStarted(project: rig.main)
        try rig.commit("same", in: rig.lane)
        let own = try rig.git("rev-parse", "HEAD", in: rig.lane)
        try Data("main's".utf8).write(to: URL(fileURLWithPath: rig.main + "/same.swift"))
        try rig.git("add", "-A", in: rig.main)
        try rig.git("commit", "-q", "-m", "main's", in: rig.main)
        XCTAssertThrowsError(try rig.git("merge", "-q", "main", in: rig.lane))
        try Data("solved".utf8).write(to: URL(fileURLWithPath: rig.lane + "/same.swift"))
        try rig.git("commit", "-q", "-a", "-m", "merge", in: rig.lane)
        await closeInLane("p1")
        // The lane's commit on main, without what the merge made of it.
        try rig.git("rm", "-q", "same.swift", in: rig.main)
        try rig.git("commit", "-q", "-m", "away", in: rig.main)
        try rig.git("cherry-pick", own, in: rig.main)
        let waits = await hidden(in: rig.main)
        XCTAssertEqual(waits, ["a1": HiddenCode(prerequisite: "p1")])
    }

    /// More than that is not looked through, and a git that fails says nothing: both hold.
    func testNoAnswerAboutTheSameChangesHolds() async throws {
        let ids = try await twoInLane()
        try rig.git("cherry-pick", ids[0], ids[1], in: rig.main)
        runner.fail { $0.first == "cherry" }
        var waits = await hidden(in: rig.main)
        XCTAssertEqual(waits, ["a1": HiddenCode(prerequisite: "p1")])
        runner.work()
        waits = await hidden(in: rig.main)
        XCTAssertEqual(waits, [:], "asked again, though no branch moved")

        for n in 0..<201 { try rig.git("commit", "-q", "--allow-empty", "-m", "\(n)", in: rig.lane) }
        await closeInLane("p2")
        runner.forget()
        waits = await hidden(in: rig.main, graph([("a1", "p2")], closed: ["p2"]))
        XCTAssertEqual(waits, ["a1": HiddenCode(prerequisite: "p2")])
        XCTAssertEqual(runner.calls.filter { $0.first == "cherry" }, [])
    }
}
