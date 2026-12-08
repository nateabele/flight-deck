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
            hooks: { project in (made.first { project.path.hasPrefix($0.root.path) } ?? made[0]).hooks(at: project, drain: drain) },
            agents: { self.agents },
            notify: { agent, text in
                XCTAssertEqual(text, HookCutover.notice)
                guard !self.deaf.contains(agent) else { return false }
                self.told.append(agent)
                return true
            },
            knownRunners: made.reduce(into: []) { $0.formUnion($1.runners) })
    }
    @discardableResult
    private func start() async -> [String] { await cutover().run() }

    private var state: HookCutover.State? {
        (try? Data(contentsOf: root.appendingPathComponent("state.json"))).flatMap { try? JSONDecoder().decode(HookCutover.State.self, from: $0) }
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
        XCTAssertEqual(lines.first, "\(r.repo.path): done.", "\(lines)")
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
        // Someone puts the old tool back by hand: that is theirs to do.
        try r.installRunner(r.gitHooks, passArguments: true)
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
        var left = try XCTUnwrap(state)
        XCTAssertEqual(left.done, rigs.prefix(2).map(gitDir))
        left.projects = all
        left.finished = false
        try JSONEncoder().encode(left).write(to: root.appendingPathComponent("state.json"))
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
        var left = try XCTUnwrap(state)
        left.projects = [first.repo.path, second.repo.path]
        left.finished = false
        try JSONEncoder().encode(left).write(to: root.appendingPathComponent("state.json"))
        on = left.projects!
        let hooks = second.tree(second.treeHooks)
        chmod(root.appendingPathComponent("backup").path, 0o500)
        let lines = await start()
        XCTAssertTrue(lines.contains { $0.hasPrefix("\(second.repo.path): NOT done. ") && $0.contains("could not be backed up") }, "\(lines)")
        XCTAssertEqual(second.tree(second.treeHooks), hooks)
        XCTAssertEqual(try second.git("config", "core.hooksPath"), second.treeHooks.path + "\n")
        XCTAssertEqual(state?.finished, false)
        chmod(root.appendingPathComponent("backup").path, 0o700)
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
        XCTAssertTrue(lines.contains("\(gone): NOT done. This folder is not in a git repository. Flight Deck tries again when it next starts."), "\(lines)")
        XCTAssertEqual(state?.done, [gitDir(first), gitDir(last)])
        XCTAssertEqual(state?.finished, false)

        // It tries again at the next start, and only those two.
        try refused.git("config", "--worktree", "--unset", "core.hooksPath")
        on.removeAll { $0 == gone }
        let again = await start()
        try assertMoved(refused)
        XCTAssertEqual(again.filter { !$0.hasPrefix(" ") }, ["\(refused.repo.path): done.", "Agent Mail's own program (am) and its data are left alone."])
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
        XCTAssertEqual(lines.filter { !$0.hasPrefix(" ") }, ["\(r.repo.path): done.", "Agent Mail's own program (am) and its data are left alone."])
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

    func testAProjectTurnedOnLaterIsLeftToEnable() async throws {
        let refused = try rig(.b)
        try refused.refuseHooks()
        await start()
        XCTAssertEqual(state?.finished, false)
        let later = try rig(.c), before = later.tree(later.repo)
        await start()
        XCTAssertEqual(later.tree(later.repo), before)
        on.removeAll { $0 == refused.repo.path }
        await start()
        XCTAssertEqual(state?.finished, true, "a project that was turned off is not waited for")
        await start()
        XCTAssertEqual(later.tree(later.repo), before)
    }

    func testWithNoProjectsItIsFinished() async throws {
        let lines = await start()
        XCTAssertEqual(lines, [])
        XCTAssertEqual(state?.finished, true)
        let r = try rig(.b), before = r.tree(r.repo)
        await start()
        XCTAssertEqual(r.tree(r.repo), before)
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
        for text in ["", "{}", #"{"v":2,"done":[],"finished":false}"#] {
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
        XCTAssertTrue((lines.first ?? "").hasPrefix("Stopped: \(root.path)/state.json could not be written"), "\(lines)")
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
        XCTAssertEqual(lines.first, "\(moved.path): git did not run the hooks here. Repaired.", "\(lines)")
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
            XCTAssertEqual(lines.count, 1)
            XCTAssertTrue((lines.first ?? "").hasPrefix("\(moved.path): git does not run the hooks here, and Flight Deck could not repair that. "), "\(lines)")
            XCTAssertTrue((lines.first ?? "").contains("is not there now"), "\(lines)")
            XCTAssertEqual(r.tree(moved), before)
        }
    }

    func testAProjectTurnedOnAfterTheCutoverIsRepairedToo() async throws {
        await start()
        let r = try rig()
        try r.script(r.treeHooks.appendingPathComponent("pre-commit"), HookRig.log("mine"))
        try r.git("config", "core.hooksPath", ".githooks")
        try r.apply(.install)
        let moved = try move(r), lines = await start()
        XCTAssertEqual(lines.first, "\(moved.path): git did not run the hooks here. Repaired.", "\(lines)")
    }

    func testAStartWithNothingWrongIsCheap() async throws {
        let rigs = try HookRig.Shape.allCases.map { try rig($0) }
        await start()
        for r in rigs { try r.script(r.bin.appendingPathComponent("git"), "#!/bin/sh\necho git >>\"$HOOK_LOG\"\nexec /usr/bin/git \"$@\"\n"); r.clearLog() }
        let before = rigs.map { $0.tree($0.repo) }, lines = await start()
        XCTAssertEqual(lines, [])
        for r in rigs { XCTAssertLessThanOrEqual(r.log.count, 2); XCTAssertGreaterThan(r.log.count, 0) }
        XCTAssertEqual(rigs.map { $0.tree($0.repo) }, before)
    }
}
