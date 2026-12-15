import IntakeKit
import XCTest
@testable import FlightDeck

/// The one-time move of the projects' git hooks, in temp repositories shaped like the real ones.
@MainActor
final class HookCutoverTests: XCTestCase {
    private var made: [HookRig] = []
    private var root: URL!
    /// What the app would have: the projects that are on, the agents that hold a task, and what they were told.
    private var on: [String] = []
    private var agents: [UUID] = []
    private var told: [UUID] = []
    private var deaf: Set<UUID> = []
    private var drain: TimeInterval = 10
    /// What was put on screen, and whether anything can be.
    private var shown: [(id: String, title: String, body: String)] = []
    private var canShow = true
    private var onAlert: () -> Void = {}
    private let marks = HookWarnings()
    private let center = NotificationCenter()
    private var pause: ((Duration) async -> Void)?
    private func about(_ project: String) -> String { "\(project): its git hooks are about to be changed." }
    /// Runs when the cutover asks about a project.
    private var asked: (URL) -> Void = { _ in }

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("fd cutover \(UUID().uuidString)/am-cutover")
    }
    override func tearDown() async throws {
        chmod(root.appendingPathComponent("backup").path, 0o700)
        try? FileManager.default.removeItem(at: root.deletingLastPathComponent())
        made.forEach { $0.cleanUp() }
        made = []
    }

    /// A new repository, which Flight Control is on in.
    private func rig(_ shape: HookRig.Shape? = nil, known: Bool = true) throws -> HookRig {
        let r = try HookRig()
        made.append(r)
        if let shape { try r.make(shape, known: known) }
        on.append(r.repo.path)
        return r
    }
    /// The app's next start.
    private func cutover() -> HookCutover {
        let made = made, drain = drain
        return HookCutover(
            root: root, projects: { self.on },
            hooks: { project in self.asked(project); return (made.first { project.path.hasPrefix($0.root.path) } ?? made[0]).hooks(at: project, drain: drain) },
            agents: { self.agents },
            notify: { agent, text in
                XCTAssertEqual(text, HookCutover.notice)
                guard !self.deaf.contains(agent) else { return false }
                self.told.append(agent)
                return true
            },
            alert: { id, title, body in
                self.onAlert()
                guard self.canShow else { return false }
                self.shown.append((id, title, body))
                return true
            },
            warnings: marks, pause: pause, center: center,
            knownRunners: made.reduce(into: []) { $0.formUnion($1.runners) })
    }
    @discardableResult
    private func start() async -> [String] { await cutover().run() }

    private var state: CutoverRecord? {
        (try? Data(contentsOf: root.appendingPathComponent("state.json"))).flatMap { try? JSONDecoder().decode(CutoverRecord.self, from: $0) }
    }
    private var report: String { (try? String(contentsOf: root.appendingPathComponent("report.txt"), encoding: .utf8)) ?? "" }
    private func gitDir(_ r: HookRig) -> String { r.repo.path + "/.git" }
    private let tab = ["FLIGHT_DECK_SESSION_ID": "x"]

    private func assertMoved(_ r: HookRig, _ what: String = "", line: UInt = #line) throws {
        let status = r.hooks().status()
        XCTAssertTrue(status.guardInstalled, what, line: line)
        XCTAssertFalse(status.agentMailInstalled, what, line: line)
    }

    // MARK: When

    func testItRunsOnlyInARealReleaseLaunch() throws {
        let suite = "fd-cutover-\(UUID().uuidString)", defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        for wanted in [nil, true, false] {
            for directory in [nil, "/tmp/another deck"] {
                defaults.removePersistentDomain(forName: suite)
                if let wanted { defaults.set(wanted, forKey: "FlightDeckHookCutover") }
                if let directory { defaults.set(directory, forKey: "FlightDeckStateDir") }
                for bits in 0..<8 {
                    let debug = bits & 1 != 0, testing = bits & 2 != 0, reset = bits & 4 != 0
                    XCTAssertEqual(HookCutover.shouldRun(debug: debug, testing: testing, resetState: reset, defaults: defaults),
                                   bits == 0 && wanted != false && directory == nil, "\(bits) \(String(describing: wanted)) \(String(describing: directory))")
                }
            }
        }
    }

    func testARunDoesNotHoldTheMainActor() async throws {
        let r = try rig(.b)
        try r.closeGate()
        let run = Task { await start() }
        let end = Date().addingTimeInterval(10)
        // This loop is on the main actor too, so it goes on only if the run is not.
        while !r.isAtGate, Date() < end { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertTrue(r.isAtGate)
        r.openGate()
        let lines = await run.value
        XCTAssertTrue(lines.contains("\(r.repo.path): done."), "\(lines)")
    }

    // MARK: The move

    func testItMovesEveryProjectAndSaysSo() async throws {
        var rigs: [HookRig.Shape: HookRig] = [:]
        for shape in HookRig.Shape.allCases { rigs[shape] = try rig(shape) }
        try rigs[.b]!.write("AGENTS.md", "Reserve files with Agent Mail.\n")
        let lines = await start()
        for (shape, r) in rigs {
            try assertMoved(r, shape.rawValue)
            XCTAssertTrue(lines.contains("\(r.repo.path): done."), "\(lines)")
            XCTAssertEqual(try r.git("status", "--porcelain", "--untracked-files=no"), "", "no tracked file was changed")
            r.clearLog()
            XCTAssertEqual(try r.commit(env: tab).status, 0, shape.rawValue)
            XCTAssertTrue(r.log.contains("flightdeck [lock] [check] [--staged]"), "\(shape): \(r.log)")
            XCTAssertEqual(r.logged("gitleaks"), shape == .a ? 1 : 0, shape.rawValue)
        }
        XCTAssertNotEqual(try rigs[.a]!.commit(env: ["SCAN_STATUS": "1"]).status, 0, "a failing scan stops a commit")
        XCTAssertTrue(lines.contains { $0.hasPrefix("  restore \(rigs[.a]!.repo.path)") }, "\(lines)")
        XCTAssertTrue(lines.contains { $0.hasPrefix("  runs now: pre-commit: secret scan (gitleaks), ") }, "\(lines)")
        XCTAssertTrue(lines.contains("  left alone: \(rigs[.b]!.repo.path)/.agent-mail.yaml"), "\(lines)")
        XCTAssertTrue(lines.contains("  left alone: \(rigs[.b]!.repo.path)/AGENTS.md, which still names Agent Mail"), "\(lines)")
        XCTAssertTrue(lines.contains("Agent Mail's own program (am) and its data are left alone."))
        for line in lines { XCTAssertTrue(report.contains(line), line) }
        XCTAssertEqual(state?.finished, true)
        XCTAssertEqual(Set(state?.done ?? []), Set(rigs.values.map(gitDir)))
    }

    func testAnotherStartDoesNothing() async throws {
        let r = try rig(.c)
        await start()
        let before = r.tree(r.repo), said = report
        let again = await start()
        XCTAssertEqual(again, [])
        XCTAssertEqual(r.tree(r.repo), before)
        XCTAssertEqual(report, said)
    }

    func testItRunsOnceAndResumesAfterAnInterruption() async throws {
        let rigs = try HookRig.Shape.allCases.map { try rig($0) }
        // Stopped after two projects, as if the app had quit: the rest are not on yet, as far as it got.
        let all = on
        on = Array(all.prefix(2))
        await start()
        XCTAssertEqual(state?.done, rigs.prefix(2).map(gitDir))
        on = all

        let before = rigs.map { $0.tree($0.repo) }
        let lines = await start()
        XCTAssertEqual(lines.filter { $0.hasSuffix(": done.") }, all.dropFirst(2).map { "\($0): done." })
        for (i, r) in rigs.enumerated() {
            XCTAssertEqual(r.tree(r.repo) == before[i], i < 2, "\(i)")
            try assertMoved(r, "\(i)")
        }
        XCTAssertEqual(state?.finished, true)
        XCTAssertEqual(state?.done, rigs.map(gitDir))
    }

    func testAProjectThatCannotBeBackedUpIsNotChanged() async throws {
        let first = try rig(.b), second = try rig(.a)
        on = [first.repo.path]
        await start()
        on = [first.repo.path, second.repo.path]
        let hooks = second.tree(second.treeHooks)
        // Not by its mode, which the cutover sets.
        let backup = root.appendingPathComponent("backup").path
        _ = try second.run("/bin/chmod", ["+a", "everyone deny add_subdirectory,add_file", backup])
        let lines = await start()
        XCTAssertTrue(lines.contains { $0.hasPrefix("\(second.repo.path): NOT done. ") && $0.contains("could not be backed up") }, "\(lines)")
        XCTAssertEqual(second.tree(second.treeHooks), hooks)
        XCTAssertEqual(try second.git("config", "core.hooksPath"), second.treeHooks.path + "\n")
        XCTAssertEqual(state?.finished, false)
        _ = try second.run("/bin/chmod", ["-N", backup])
        await start()
        try assertMoved(second)
        XCTAssertEqual(state?.finished, true)
    }

    func testOneBrokenProjectDoesNotStopTheOthers() async throws {
        let first = try rig(.a), refused = try rig(.b), last = try rig(.c)
        try refused.refuseHooks()
        let gone = made[0].root.appendingPathComponent("gone").path
        on.insert(gone, at: 1)
        let before = refused.tree(refused.repo)
        let lines = await start()
        try assertMoved(first)
        try assertMoved(last)
        XCTAssertEqual(refused.tree(refused.repo), before)
        XCTAssertTrue(lines.contains("\(refused.repo.path): NOT done. This worktree sets its own core.hooksPath. Unset it there, then try again. Nothing was changed. Flight Deck tries again when it next starts."), "\(lines)")
        XCTAssertTrue(lines.contains("\(gone): could not be checked. This folder is not in a git repository. Flight Deck tries again when it next starts."), "\(lines)")
        XCTAssertEqual(state?.done, [gitDir(first), gitDir(last)])
        XCTAssertEqual(state?.finished, false)

        // It tries again at the next start, and only those two.
        try refused.git("config", "--worktree", "--unset", "core.hooksPath")
        on.removeAll { $0 == gone }
        let again = await start()
        try assertMoved(refused)
        XCTAssertEqual(again.filter { !$0.hasPrefix(" ") }, [about(refused.repo.path), "\(refused.repo.path): done.", "Agent Mail's own program (am) and its data are left alone."])
        XCTAssertEqual(state?.finished, true)
    }

    /// It changes nothing more there, and its plan then says "nothing to change", which is not "done".
    func testAProjectThatKeepsAnOldHookIsNotDone() async throws {
        let r = try rig(.b, known: false)
        for _ in 1...2 {
            let lines = await start()
            XCTAssertTrue(lines.contains("\(r.repo.path): NOT done. The lines below say what was left. Flight Deck tries again when it next starts."), "\(lines)")
            XCTAssertTrue(lines.contains { $0.contains("leave \(r.gitHooks.path)/pre-commit: Agent Mail's runner, in a version Flight Deck does not know") }, "\(lines)")
            XCTAssertEqual(state?.done, [])
            XCTAssertEqual(state?.finished, false)
        }
        XCTAssertEqual(try r.commit().status, 0)
    }

    func testACommitThatIsStillRunningIsWaitedForUntilTheNextStart() async throws {
        let r = try rig(.a)
        drain = 0.2
        let commit = try r.startCommit(env: ["AM_SLEEP": "6"])
        r.waitFor("am-pre-commit")
        let lines = await start()
        XCTAssertTrue(lines.contains("\(r.repo.path): NOT done. The lines below say what was left. Flight Deck tries again when it next starts."), "\(lines)")
        XCTAssertTrue(lines.contains { $0.hasSuffix("pre-commit.orig: a commit or push that is still running needs it") }, "\(lines)")
        XCTAssertEqual(state?.finished, false)
        XCTAssertEqual(commit.wait().status, 0)
        XCTAssertEqual(r.logged("gitleaks"), 1, "that commit was scanned")
        await start()
        XCTAssertEqual(state?.done, [gitDir(r)])
        XCTAssertEqual(state?.finished, true)
    }

    /// Something else changes the hooks path between the plan and its last step.
    func testAChangeInTheMiddleStopsItUntilTheNextStart() async throws {
        let r = try rig(.a)
        let seen = r.root.appendingPathComponent("seen").path.replacingOccurrences(of: "'", with: "'\\''")
        try r.script(r.bin.appendingPathComponent("git"), """
        #!/bin/sh
        case "$*" in
        *--show-scope*)
          echo x >>'\(seen)'
          if [ "$(wc -l <'\(seen)')" -eq 2 ]; then /usr/bin/git -C "$2" config core.hooksPath .githooks; fi
          ;;
        esac
        exec /usr/bin/git "$@"

        """)
        let lines = await start()
        XCTAssertTrue(lines.contains { $0.hasPrefix("\(r.repo.path): NOT done. core.hooksPath changed while") }, "\(lines)")
        XCTAssertTrue(lines.contains { $0.hasPrefix("  write \(r.dispatcher.path)/") }, "what it did before that: \(lines)")
        XCTAssertFalse(lines.contains { $0.hasPrefix("  set core.hooksPath") }, "\(lines)")
        XCTAssertEqual(try r.git("config", "core.hooksPath"), ".githooks\n")
        XCTAssertEqual(try r.commit().status, 0)
        XCTAssertEqual(r.logged("gitleaks"), 1)
        XCTAssertEqual(state?.finished, false)
        await start()
        try assertMoved(r)
        XCTAssertEqual(state?.finished, true)
    }

    func testARepositoryWithSeveralProjectsIsDoneOnce() async throws {
        let r = try rig(.b)
        let tree = r.root.appendingPathComponent("tree")
        try r.git("worktree", "add", "-q", "-b", "side", tree.path)
        on.append(tree.path)
        let lines = await start()
        XCTAssertEqual(lines.filter { !$0.hasPrefix(" ") }, [about(r.repo.path), "\(r.repo.path): done.", "Agent Mail's own program (am) and its data are left alone."])
        XCTAssertEqual(state?.done, [gitDir(r)])
        XCTAssertEqual(state?.finished, true)
    }

    /// The first one was tried and is not done, so neither is the second.
    func testAProjectInARepositoryThatWasTriedIsNotDoneEither() async throws {
        let r = try rig(.b, known: false)
        let tree = r.root.appendingPathComponent("tree")
        try r.git("worktree", "add", "-q", "-b", "side", tree.path)
        on.append(tree.path)
        await start()
        XCTAssertEqual(state?.done, [])
        XCTAssertEqual(state?.finished, false)
    }

    func testAProjectThatIsOffIsDoneOnceItIsOn() async throws {
        let r = try rig(.b), before = r.tree(r.repo)
        on = []
        for _ in 1...2 { let lines = await start(); XCTAssertEqual(lines, []) }
        XCTAssertNotEqual(state?.finished, true)
        XCTAssertEqual(r.tree(r.repo), before)
        on = [r.repo.path]
        await start()
        try assertMoved(r)
        XCTAssertEqual(state?.finished, true)
        // The others are done, and one more comes on.
        let later = try rig(.c)
        await start()
        try assertMoved(later)
    }

    func testARefusedProjectThatIsTurnedOffAndOnAgainComesRight() async throws {
        _ = try rig(.c)
        let refused = try rig(.b), all = on
        try refused.refuseHooks()
        await start()
        XCTAssertEqual(state?.finished, false)
        on.removeLast()
        await start()
        XCTAssertEqual(state?.finished, true, "it is not waited for")
        try refused.git("config", "--worktree", "--unset", "core.hooksPath")
        on = all
        await start()
        try assertMoved(refused)
    }

    // MARK: The old tool, back again

    /// An older Flight Deck was used for a while.
    func testTheOldToolIsTakenOutAgain() async throws {
        let a = try rig(.a), b = try rig(.b)
        await start()
        for (r, dir) in [(a, a.dispatcher), (b, b.gitHooks)] {
            try FileManager.default.moveItem(at: dir.appendingPathComponent("pre-commit"), to: dir.appendingPathComponent("pre-commit.orig"))
            try r.installRunner(dir)
            XCTAssertTrue(r.hooks().status().agentMailInstalled)
        }
        let lines = await start()
        for r in [a, b] {
            XCTAssertTrue(lines.contains("\(r.repo.path): repaired."), "\(lines)")
            try assertMoved(r)
        }
        XCTAssertEqual(try a.commit(env: tab).status, 0)
        XCTAssertEqual(a.logged("gitleaks"), 1)
        let again = await start()
        XCTAssertEqual(again, [])
    }

    // MARK: On screen

    func testAProjectThatIsNotGuardedIsShownOnce() async throws {
        let r = try rig(.b)
        try r.script(r.treeHooks.appendingPathComponent("post-commit"), HookRig.log("theirs"))
        try r.refuseHooks()
        await start()
        XCTAssertEqual(shown.map(\.title), ["Git hooks in my repo"])
        XCTAssertEqual(shown.first?.body, "Commits in my repo are not guarded: an agent can commit a file that another agent is editing. This worktree sets its own core.hooksPath. Unset it there, then try again. More is in \(root.path)/report.txt.")
        XCTAssertTrue(report.contains("WARNING: Commits in my repo are not guarded"), report)
        await start()
        XCTAssertEqual(shown.count, 1)
        // It changes.
        try r.git("config", "--worktree", "--unset", "core.hooksPath")
        try r.git("config", "core.hooksPath", ".gone")
        await start()
        XCTAssertEqual(shown.count, 2)
        XCTAssertTrue((shown.last?.body ?? "").hasPrefix("Git runs no hooks in my repo, so any secret scan there is off. "), "\(shown)")
        await start()
        XCTAssertEqual(shown.count, 2)
        // It is put right, and then it comes back.
        try r.git("config", "--unset", "core.hooksPath")
        await start()
        try assertMoved(r)
        XCTAssertEqual(shown.count, 2)
        try r.git("config", "core.hooksPath", ".gone")
        await start()
        XCTAssertEqual(shown.count, 3)
        XCTAssertEqual(Set(shown.map(\.id)).count, 2, "one for each problem, so that a later one replaces it")
    }

    func testEachProjectIsShown() async throws {
        let first = try rig(.b), second = try rig(.c)
        for r in [first, second] { try r.refuseHooks() }
        await start()
        XCTAssertEqual(shown.count, 2)
        XCTAssertEqual(Set(shown.map(\.id)).count, 2)
        on.removeFirst()
        await start()
        on = [first.repo.path, second.repo.path]
        await start()
        XCTAssertEqual(shown.count, 3, "turned off and on again, it is shown again")
    }

    func testAGuardThatIsLostIsShown() async throws {
        let r = try rig(.b)
        await start()
        XCTAssertEqual(shown.count, 0)
        try FileManager.default.removeItem(at: r.gitHooks.appendingPathComponent("hooks.d/pre-commit/50-flight-deck-guard"))
        await start()
        XCTAssertTrue((shown.first?.body ?? "").contains("are not guarded"), "\(shown)")
    }

    func testHooksThatAreSwitchedOffOnPurposeAreNotShown() async throws {
        let r = try rig(.b)
        await start()
        try r.git("config", "core.hooksPath", "/dev/null")
        await start()
        XCTAssertEqual(shown.count, 0)
    }

    /// Not to know is not to know that it is wrong, or that it is right.
    func testAGitThatDoesNotFinishShowsNothing() async throws {
        let r = try rig(.b)
        await start()
        try r.closeGate()
        let lines = await start()
        XCTAssertTrue((lines.first ?? "").hasPrefix("\(r.repo.path): could not be checked. git "), "\(lines)")
        XCTAssertEqual(shown.count, 0)
        r.openGate()
        try r.git("config", "core.hooksPath", ".gone")
        await start()
        XCTAssertEqual(shown.count, 1)
        try r.closeGate()
        try? FileManager.default.removeItem(at: r.root.appendingPathComponent("gate"))
        await start()
        r.openGate()
        await start()
        XCTAssertEqual(shown.count, 1)
    }

    func testWhatCouldNotBeShownIsShownAtTheNextStart() async throws {
        let r = try rig(.b)
        try r.refuseHooks()
        canShow = false
        await start()
        canShow = true
        await start()
        XCTAssertEqual(shown.count, 1)
    }

    // MARK: In the sidebar

    func testAProjectIsMarkedWhileItsProblemLasts() async throws {
        let r = try rig(.b), fine = try rig(.c)
        await start()
        XCTAssertEqual(marks.sentences, [:])
        try r.git("config", "core.hooksPath", ".gone")
        // Nothing can be put on screen, and the row says it all the same.
        canShow = false
        let now = cutover()
        _ = await now.run()
        let said = "Git runs no hooks in my repo, so any secret scan there is off. Git looks for hooks in .gone, which is not there. Put it back, or set core.hooksPath to the right folder."
        XCTAssertEqual(marks.sentences, [r.repo.path: said])
        XCTAssertNil(marks.sentences[fine.repo.path])
        await now.recheck()
        XCTAssertEqual(marks.sentences, [r.repo.path: said])
        // A git that does not finish tells nothing.
        try r.closeGate()
        await now.recheck()
        XCTAssertEqual(marks.sentences, [r.repo.path: said])
        r.openGate()
        try r.git("config", "--unset", "core.hooksPath")
        await now.recheck()
        XCTAssertEqual(marks.sentences, [:])
    }

    /// It was shown once, long ago, and the row still says it.
    func testAProjectThatWasShownBeforeIsMarkedToo() async throws {
        let r = try rig(.b)
        try r.refuseHooks()
        await start()
        marks.set(nil, for: r.repo.path)
        await start()
        XCTAssertEqual(shown.count, 1)
        XCTAssertNotNil(marks.sentences[r.repo.path])
        on = []
        await start()
        XCTAssertEqual(marks.sentences, [:], "a project that is off")
    }

    func testAMarkIsThereWhileAnAlertWaits() async throws {
        let r = try rig(.b)
        try r.refuseHooks()
        onAlert = { XCTAssertNotNil(self.marks.sentences[r.repo.path]) }
        await start()
        XCTAssertEqual(shown.count, 1)
    }

    func testARecheckChangesNoHooks() async throws {
        let r = try rig(.b)
        try r.refuseHooks()
        let now = cutover()
        _ = await now.run()
        XCTAssertNotNil(marks.sentences[r.repo.path])
        try r.git("config", "--worktree", "--unset", "core.hooksPath")
        let before = r.tree(r.repo)
        await now.recheck()
        XCTAssertEqual(r.tree(r.repo), before)
    }

    /// Often while the user may be at work on it, then seldom.
    func testAMarkIsLookedAtLessOftenAfterTenMinutes() async throws {
        let r = try rig(.b)
        try r.refuseHooks()
        var pauses: [Duration] = []
        pause = { duration in
            pauses.append(duration)
            if pauses.count == 24 { self.on = [] }
        }
        await start()
        let end = Date().addingTimeInterval(60)
        while !marks.sentences.isEmpty, Date() < end { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(pauses, Array(repeating: .seconds(30), count: 20) + Array(repeating: .seconds(300), count: 4), "and it ends with the last mark")
    }

    func testAMarkIsLookedAtWhenTheAppComesToTheFront() async throws {
        let r = try rig(.b)
        await start()
        try r.git("config", "core.hooksPath", ".gone")
        pause = { _ in while !Task.isCancelled, !self.marks.sentences.isEmpty { try? await Task.sleep(for: .milliseconds(20)) } }
        let now = cutover()
        _ = await now.run()
        XCTAssertNotNil(marks.sentences[r.repo.path])
        try r.git("config", "--unset", "core.hooksPath")
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertNotNil(marks.sentences[r.repo.path], "not yet")
        center.post(name: NSApplication.didBecomeActiveNotification, object: nil)
        let end = Date().addingTimeInterval(20)
        while !marks.sentences.isEmpty, Date() < end { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(marks.sentences, [:])
        withExtendedLifetime(now) {}
    }

    /// The shell is asked at a start, never by the look every half minute.
    func testAShellThatSeesOtherHooksIsMarkedAndAskedOnce() async throws {
        let r = try rig()
        try r.script(r.gitHooks.appendingPathComponent("pre-commit"), HookRig.scan)
        let asked = Counter()
        r.asking = { _ in asked.add(); return ["/else/where"] }
        let before = r.tree(r.repo), now = cutover(), lines = await now.run()
        XCTAssertTrue(lines.contains { $0.hasPrefix("\(r.repo.path): NOT done. In your shell, git's core.hooksPath is /else/where.") }, "\(lines)")
        XCTAssertEqual(r.tree(r.repo), before)
        XCTAssertEqual(asked.count, 1)
        let said = marks.sentences[r.repo.path]
        XCTAssertTrue(said?.contains("In your shell") == true, "\(marks.sentences)")
        await now.recheck()
        XCTAssertEqual(marks.sentences[r.repo.path], said)
        XCTAssertEqual(asked.count, 1)
        r.asking = { _ in [] }
        await start()
        try assertMoved(r)
        XCTAssertEqual(marks.sentences, [:])
    }
    private final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var n = 0
        func add() { lock.withLock { n += 1 } }
        var count: Int { lock.withLock { n } }
    }

    /// Another tool follows core.hooksPath into Flight Deck's folder, and a hook of the project's own stops.
    func testAnyHookThatIsReplacedIsMarkedAndShownOnce() async throws {
        let r = try rig(.a)
        await start()
        for name in ["pre-push", "commit-msg"] { try r.script(r.treeHooks.appendingPathComponent(name), HookRig.log("own")) }
        await start()
        XCTAssertEqual(marks.sentences, [:], "an untouched one")
        XCTAssertEqual(shown.count, 0)
        for name in ["pre-push", "commit-msg"] { try r.script(r.dispatcher.appendingPathComponent(name), HookRig.log("tool")) }
        let before = r.tree(r.repo)
        for _ in 1...2 { await start() }
        XCTAssertEqual(r.tree(r.repo), before)
        let said = marks.sentences[r.repo.path] ?? ""
        for name in ["commit-msg", "pre-push"] { XCTAssertTrue(said.contains("\(name) in my repo was replaced, so my repo's own \(name) does not run."), said) }
        XCTAssertEqual(shown.count, 2)
        XCTAssertEqual(Set(shown.map(\.id)).count, 2, "neither takes the other's place")
        for name in ["pre-push", "commit-msg"] { try r.script(r.dispatcher.appendingPathComponent(name), String(decoding: HookScripts.dispatcher(name, original: r.treeHooks.path), as: UTF8.self)) }
        await start()
        XCTAssertEqual(marks.sentences, [:])
    }

    /// Git's config may have been misread, so the scan is left to run, and the user is told.
    func testAHooksFolderThatGitNoLongerNamesIsMarkedAndStillRuns() async throws {
        let r = try rig(), other = r.root.appendingPathComponent("other")
        try r.script(r.gitHooks.appendingPathComponent("pre-commit"), HookRig.scan)
        await start()
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
        try r.git("config", "--global", "core.hooksPath", other.path)
        let before = r.tree(r.repo)
        for _ in 1...2 { await start() }
        XCTAssertEqual(r.tree(r.repo), before)
        XCTAssertEqual(marks.sentences[r.repo.path], "Git's hooks folder is now \(other.path). Flight Deck still runs the hooks in \(r.gitHooks.path). To switch, turn Flight Control off in my repo, then on again.")
        XCTAssertEqual(shown.count, 1)
        XCTAssertEqual(try r.commit(env: tab).status, 0)
        XCTAssertEqual(r.logged("gitleaks"), 1)
    }

    /// It is in the report, once, and nowhere else.
    func testAnEditedScriptIsReportedOnce() async throws {
        let r = try rig(.b), file = r.gitHooks.appendingPathComponent("hooks.d/pre-commit/50-flight-deck-guard")
        await start()
        try r.script(file, (r.text(file) ?? "") + "# mine\n")
        var lines = await start()
        XCTAssertTrue(lines.contains("\(file.path) was edited, so Flight Deck does not update it. To replace it, turn Flight Control off in my repo, then on again."), "\(lines)")
        lines = await start()
        XCTAssertEqual(lines, [])
        XCTAssertEqual(shown.count, 0)
        XCTAssertEqual(marks.sentences, [:])
    }

    // MARK: What the user changes afterwards

    private var backups: [String] { ((try? FileManager.default.contentsOfDirectory(atPath: root.appendingPathComponent("backup").path)) ?? []).sorted() }

    /// Turned on by hand, so this start is the first that the cutover sees of it.
    func testWhatTheUserChangesAfterEnableIsLeft() async throws {
        let r = try rig(.a)
        _ = try await r.setup(NoRunner()).enable(repo: r.repo)
        try assertMoved(r)
        try r.git("config", "core.hooksPath", r.treeHooks.path)
        let before = r.tree(r.repo)
        await start()
        XCTAssertEqual(r.tree(r.repo), before)
        XCTAssertEqual(backups, [])
        XCTAssertNotNil(marks.sentences[r.repo.path], "but it is said")
    }

    func testARepositoryThatCanNeverBeDoneIsChangedOnce() async throws {
        let r = try rig()
        try r.script(r.treeHooks.appendingPathComponent("commit-msg"), HookRig.log("mine"))
        try r.installRunner(r.treeHooks)
        try r.git("add", ".githooks")
        try r.git("commit", "-q", "-m", "hooks")
        try r.git("config", "core.hooksPath", ".githooks")
        await start()
        XCTAssertTrue(r.hooks().status().guardInstalled)
        XCTAssertEqual(state?.finished, false)
        try r.git("config", "core.hooksPath", ".githooks")
        let before = r.tree(r.repo), kept = backups
        for _ in 1...2 {
            let lines = await start()
            XCTAssertTrue(lines.contains { $0.hasPrefix("\(r.repo.path): NOT done. ") }, "\(lines)")
            XCTAssertEqual(r.tree(r.repo), before)
            XCTAssertEqual(backups, kept)
        }
    }

    func testAStartThatCanChangeNothingKeepsNoCopy() async throws {
        let r = try rig(.b)
        chmod(r.gitHooks.path, 0o555)
        defer { chmod(r.gitHooks.path, 0o755) }
        await start()
        let before = r.tree(r.repo), kept = backups
        for _ in 1...2 {
            let lines = await start()
            XCTAssertTrue(lines.contains { $0.hasPrefix("\(r.repo.path): NOT done. ") }, "\(lines)")
            XCTAssertEqual(r.tree(r.repo), before)
            XCTAssertEqual(backups, kept)
        }
    }

    private struct NoRunner: FlywheelProcessRunner {
        func run(_ exe: String, _ args: [String], cwd: String?) async throws -> (stdout: String, exitCode: Int32) { XCTFail("\(exe) \(args)"); return ("", 1) }
    }

    // MARK: A crash

    /// git runs while the hooks are being changed, so the report must already say what will be.
    func testTheReportSaysWhatWillChangeBeforeItDoes() async throws {
        let r = try rig(.a)
        let seen = r.root.appendingPathComponent("report seen").path, report = root.appendingPathComponent("report.txt").path
        func quoted(_ s: String) -> String { "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'" }
        try r.script(r.bin.appendingPathComponent("git"), """
        #!/bin/sh
        case "$*" in
        *"config --local"*) cp \(quoted(report)) \(quoted(seen)) ;;
        esac
        exec /usr/bin/git "$@"

        """)
        await start()
        let then = r.text(URL(fileURLWithPath: seen)) ?? ""
        XCTAssertTrue(then.contains(about(r.repo.path)), then)
        XCTAssertTrue(then.contains("  will set core.hooksPath to \(r.dispatcher.path)"), then)
        XCTAssertFalse(then.contains(": done."), then)
        XCTAssertTrue(self.report.contains("\(r.repo.path): done."))
    }

    /// The hooks had gone in, and that start did not live to say so.
    func testAProjectThatWasDoneByAStartThatDiedIsReported() async throws {
        let r = try rig(.b)
        try r.apply(.cutover)
        let lines = await start()
        XCTAssertTrue(lines.contains("\(r.repo.path): done."), "\(lines)")
        XCTAssertFalse(lines.contains(about(r.repo.path)))
        let again = await start()
        XCTAssertEqual(again, [])
    }

    /// What it was before this start: a crash that came before is not forgotten.
    func testACleanQuitIsNotCounted() async throws {
        _ = try rig(.b)
        let attempts = root.appendingPathComponent("attempts")
        var running: String?, quit: String?
        func text() -> String? { try? String(contentsOf: attempts, encoding: .utf8) }
        asked = { _ in
            running = text()
            self.center.post(name: NSApplication.willTerminateNotification, object: nil)
            quit = text()
        }
        await start()
        XCTAssertEqual(running, "1")
        XCTAssertNil(quit)
        try Data("1".utf8).write(to: attempts)
        await start()
        XCTAssertEqual(running, "2")
        XCTAssertEqual(quit, "1")
        // Once it has ended, a quit has nothing to put back.
        XCTAssertNil(text())
        center.post(name: NSApplication.willTerminateNotification, object: nil)
        XCTAssertNil(text())
    }

    func testTheReportIsWrittenAsEachProjectEnds() async throws {
        let first = try rig(.b), second = try rig(.c)
        var then = ""
        asked = { if $0.path == second.repo.path { then = self.report } }
        await start()
        XCTAssertTrue(then.contains("\(first.repo.path): done."), then)
        XCTAssertTrue(then.contains("  delete \(first.gitHooks.path)"), then)
        XCTAssertEqual(report.components(separatedBy: "\(first.repo.path): done.").count, 2, "once")
    }

    /// An alert can wait for hours, until Flight Deck is not in front. To quit meanwhile is no crash.
    func testAnAlertIsNotPartOfTheAttempt() async throws {
        let r = try rig(.b), attempts = root.appendingPathComponent("attempts").path
        try r.refuseHooks()
        onAlert = { XCTAssertFalse(FileManager.default.fileExists(atPath: attempts)) }
        await start()
        XCTAssertEqual(shown.count, 1)
    }

    func testTwoStartsThatDiedStopIt() async throws {
        let r = try rig(.b), attempts = root.appendingPathComponent("attempts")
        var during: Data?
        asked = { _ in during = try? Data(contentsOf: attempts) }
        try r.refuseHooks()
        // What a start that died would leave.
        for _ in 1...2 {
            await start()
            XCTAssertFalse(FileManager.default.fileExists(atPath: attempts.path))
            XCTAssertNotNil(during)
            try during?.write(to: attempts)
        }
        try r.git("config", "--worktree", "--unset", "core.hooksPath")
        shown = []
        let before = r.tree(r.repo), said = "Flight Deck stopped twice while it looked after git hooks, so now it leaves them alone. To let it try again, delete \(attempts.path)."
        var lines = await start()
        XCTAssertEqual(lines, [said])
        XCTAssertEqual(shown.map(\.body), [said])
        XCTAssertEqual(shown.first?.title, "Git hooks are left alone")
        XCTAssertEqual(r.tree(r.repo), before)
        XCTAssertTrue(report.contains(said))
        lines = await start()
        XCTAssertEqual(lines, [])
        XCTAssertEqual(shown.count, 1)
        try FileManager.default.removeItem(at: attempts)
        await start()
        try assertMoved(r)
    }

    /// It never overlaps an Enable or a Remove, and a project that is off when its turn comes is left alone.
    func testItWaitsForItsTurnAndThenLooksAgain() async throws {
        let r = try rig(.b), before = r.tree(r.repo)
        let (held, hold) = AsyncStream.makeStream(of: Void.self)
        let (end, ending) = AsyncStream.makeStream(of: Void.self)
        let remove = Task { @MainActor in
            try await HookTurns().take(r.hooks()) {
                hold.finish()
                for await _ in end {}
                on = []
            }
        }
        for await _ in held {}
        let run = Task { await start() }
        try await Task.sleep(for: .milliseconds(700))
        XCTAssertEqual(r.tree(r.repo), before, "it waits")
        ending.finish()
        try await remove.value
        _ = await run.value
        XCTAssertEqual(r.tree(r.repo), before)
        XCTAssertEqual(state?.done, [])
    }

    func testItNeverRunsAm() async throws {
        let old = ProcessInfo.processInfo.environment["PATH"] ?? "/usr/bin:/bin"
        let rigs = try HookRig.Shape.allCases.map { try rig($0) }
        for r in rigs { try r.script(r.bin.appendingPathComponent("am"), HookRig.log("am-program")) }
        setenv("PATH", rigs[0].bin.path + ":" + old, 1)
        setenv("HOOK_LOG", rigs[0].env["HOOK_LOG"]!, 1)
        defer { setenv("PATH", old, 1); unsetenv("HOOK_LOG") }
        agents = [UUID()]
        await start()
        await start()
        XCTAssertEqual(state?.finished, true)
        for r in rigs { XCTAssertEqual(r.log, [], "nothing was run but git") }
    }

    // MARK: Files

    func testOnlyTheUserCanReadWhatItKeeps() async throws {
        let r = try rig(.a)
        try r.git("config", "remote.origin.url", "https://me:hunter2@example.com/x.git")
        await start()
        for folder in [root!, root.appendingPathComponent("backup"), root.appendingPathComponent("backup/1")] { XCTAssertEqual(r.mode(folder), 0o700, folder.path) }
        XCTAssertEqual(r.mode(root.appendingPathComponent("report.txt")), 0o600)
        let kept = r.tree(root)
        XCTAssertTrue(kept.keys.contains { $0.hasPrefix("backup/1/") && $0.hasSuffix("/.githooks/pre-commit") }, "\(kept.keys.sorted())")
        XCTAssertTrue(kept.keys.contains { $0.hasSuffix("/core.hooksPath") })
        for (name, what) in kept {
            let text = what.split(separator: " ").last.flatMap { Data(base64Encoded: String($0)) }.map { String(decoding: $0, as: UTF8.self) } ?? ""
            XCTAssertFalse(text.contains("hunter2"), name)
        }
    }

    func testARecordThatCannotBeReadStopsIt() async throws {
        let r = try rig(.b), before = r.tree(r.repo)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        for text in ["", "{}", #"{"v":2,"done":[],"finished":false,"shown":{}}"#] {
            try Data(text.utf8).write(to: root.appendingPathComponent("state.json"))
            let lines = await start()
            XCTAssertEqual(lines, ["Stopped: \(root.path)/state.json cannot be read. No git hooks were changed."], text)
            XCTAssertEqual(r.tree(r.repo), before)
        }
    }

    func testARecordThatCannotBeKeptStopsIt() async throws {
        let r = try rig(.b), before = r.tree(r.repo)
        try FileManager.default.createDirectory(at: root.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data().write(to: root)
        let lines = await start()
        XCTAssertEqual(lines.count, 1)
        XCTAssertTrue((lines.first ?? "").hasPrefix("Stopped: \(root.path)/attempts could not be written"), "\(lines)")
        XCTAssertEqual(r.tree(r.repo), before)
        XCTAssertEqual(told, [])
    }

    // MARK: The notice

    func testOnlyAgentsHoldingATaskAreTold() async throws {
        _ = try rig(.b)
        let busy = UUID(), away = UUID(), finished = UUID(), late = UUID()
        agents = [busy, busy, away, finished]
        deaf = [away, finished]
        var lines = await start()
        XCTAssertEqual(told, [busy])
        XCTAssertTrue(lines.contains("Agents told to stop using Agent Mail: 1."), "\(lines)")
        XCTAssertTrue(lines.contains("Agents that could not be told: 2. Flight Deck tries again when it next starts."), "\(lines)")

        // At the next start: the one that is still at work, and not one that began since.
        agents = [busy, away, late]
        deaf = []
        lines = await start()
        XCTAssertEqual(told, [busy, away])
        XCTAssertEqual(lines, ["Agents told to stop using Agent Mail: 1."])
        agents = [busy, away, finished, late]
        lines = await start()
        XCTAssertEqual(told, [busy, away])
        XCTAssertEqual(lines, [])
    }

    func testAgentsAreToldEvenWhenAProjectIsRefused() async throws {
        let r = try rig(.b)
        try r.refuseHooks()
        agents = [UUID()]
        await start()
        XCTAssertEqual(told, agents)
        XCTAssertEqual(state?.finished, false)
        await start()
        XCTAssertEqual(told, agents)
    }

    // MARK: The repair

    /// A repository that dispatches to its own `path`, after the cutover.
    private func dispatched(_ path: (HookRig) -> String) async throws -> HookRig {
        let r = try rig()
        try r.script(r.treeHooks.appendingPathComponent("pre-commit"), HookRig.log("mine"))
        try r.git("add", ".githooks")
        try r.git("commit", "-q", "-m", "hooks")
        try r.git("config", "core.hooksPath", path(r))
        let lines = await start()
        XCTAssertTrue(lines.contains("\(r.repo.path): done."), "\(lines)")
        XCTAssertEqual(state?.finished, true)
        return r
    }
    private func move(_ r: HookRig) throws -> URL {
        let to = r.root.appendingPathComponent("moved here")
        try FileManager.default.moveItem(at: r.repo, to: to)
        on = [to.path]
        r.clearLog()
        return to
    }

    func testAMovedRepositoryIsRepairedAtTheNextStart() async throws {
        let r = try await dispatched { _ in ".githooks" }, moved = try move(r)
        _ = try r.commit(at: moved)
        XCTAssertEqual(r.log, [], "git runs no hooks there")
        let lines = await start()
        XCTAssertTrue(lines.contains("\(moved.path): done."), "\(lines)")
        XCTAssertEqual(shown.count, 0)
        XCTAssertTrue(lines.contains("  set core.hooksPath to \(moved.path)/.git/flight-deck-hooks"), "\(lines)")
        XCTAssertEqual(try r.commit(at: moved, env: tab).status, 0)
        XCTAssertEqual(r.log, ["flightdeck [lock] [check] [--staged]", "mine"])
        let again = await start()
        XCTAssertEqual(again, [])
    }

    /// Where its own hooks are now is not known, and is not guessed.
    func testAMovedRepositoryThatCannotBeRepairedIsReported() async throws {
        let r = try await dispatched { $0.treeHooks.path }, moved = try move(r), before = r.tree(moved)
        for _ in 1...2 {
            let lines = await start()
            XCTAssertTrue(lines.contains { $0.hasPrefix("\(moved.path): NOT done. ") && $0.contains("is not there now") }, "\(lines)")
            XCTAssertEqual(r.tree(moved), before)
        }
        XCTAssertEqual(shown.count, 1)
        XCTAssertTrue((shown.first?.body ?? "").hasPrefix("Git runs no hooks in moved here, so any secret scan there is off. "), "\(shown)")
    }

    func testAStartWithNothingWrongIsCheap() async throws {
        let rigs = try HookRig.Shape.allCases.map { try rig($0) }
        await start()
        for r in rigs { try r.script(r.bin.appendingPathComponent("git"), "#!/bin/sh\necho git >>\"$HOOK_LOG\"\nexec /usr/bin/git \"$@\"\n"); r.clearLog() }
        let before = rigs.map { $0.tree($0.repo) }, lines = await start()
        XCTAssertEqual(lines, [])
        for r in rigs { XCTAssertLessThanOrEqual(r.log.count, 12); XCTAssertGreaterThan(r.log.count, 0) }
        XCTAssertEqual(rigs.map { $0.tree($0.repo) }, before)
    }
}
