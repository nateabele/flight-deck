import FleetKit
import IntakeKit
import XCTest
@testable import FlightDeck

/// Git, or the app, stopped in the middle of an update of main's checkout. Nothing lands until the files are as
/// main has them, and the card says for each one what to do.
@MainActor
final class LandingHalfTests: XCTestCase {
    private typealias Op = WireLandingRequest.Op
    private var r: LandingServiceRig!

    override func setUp() async throws {
        r = try LandingServiceRig()
        try await r.start()
    }
    override func tearDown() async throws { await r.remove() }

    private func said(_ intake: ReleasedIntakeRef) -> String { ((try? r.line(intake)) ?? nil) ?? "nothing" }
    private func remove(_ names: String...) throws { for name in names { try FileManager.default.removeItem(atPath: r.project + "/" + name) } }

    /// A landing that passed its tests and waits for the person over b1.swift. The branch also changes a.txt and
    /// b.txt, which main has, and adds whatever `adds` does.
    private func waiting(_ adds: (String) async throws -> Void = { _ in }) async throws -> (intake: ReleasedIntakeRef, merge: String) {
        for name in ["a.txt", "b.txt", "slow.txt"] { try await r.commitOnMain(name, "main's") }
        let (_, b) = try await r.two(b: ["b1"])
        let checkout = try r.lane.swarm(b).checkout
        for name in ["a.txt", "b.txt", "slow.txt"] { try r.write("the branch's", to: name, in: checkout) }
        try await adds(checkout)
        try r.write("mine", to: "b1.swift")
        try await r.finish("b1", in: b)
        try await r.passes(until: "it waits") { try r.view(b)?.needsYou == true }
        let book = try XCTUnwrap(LandingStore(root: r.stateRoot).load().values.first)
        return (b, try XCTUnwrap(book.runs.first?.merge))
    }

    /// What the app saves right before it has git bring `files`.
    private func note(_ files: [String], _ merge: String, _ intake: ReleasedIntakeRef) throws {
        let (key, saved) = try XCTUnwrap(LandingStore(root: r.stateRoot).load().first)
        var book = saved
        book.moving = .init(files: files, branch: try XCTUnwrap(try r.lane.swarm(intake).laneRef).branch, merge: merge)
        LandingStore(root: r.stateRoot).save(book, project: key)
    }

    func testEachKindOfFileIsNamedWithWhatToDo() async throws {
        let (b, merge) = try await waiting { checkout in
            try self.r.write("new", to: "new.txt", in: checkout)
            try FileManager.default.createSymbolicLink(atPath: checkout + "/link", withDestinationPath: "a.txt")
        }
        // As a fast-forward leaves it whose filter failed: one written, one removed, and the new ones.
        try r.write("the branch's", to: "a.txt")
        try remove("b.txt")
        try r.write("new", to: "new.txt")
        try FileManager.default.createSymbolicLink(atPath: r.project + "/link", withDestinationPath: "a.txt")
        try note(["a.txt", "b.txt", "b1.swift", "link", "new.txt", "slow.txt"], merge, b)
        r.relaunch()
        for _ in 0..<2 { await r.pass() }
        let line = said(b)
        XCTAssertTrue(line.contains("Move these to the Trash") && line.contains("link and new.txt"), line)
        XCTAssertTrue(line.contains("Look at b1.swift first"), line)
        XCTAssertTrue(line.hasSuffix("git restore --source=HEAD --staged --worktree -- a.txt b.txt"), line)
        XCTAssertFalse(line.contains("slow.txt"), "git had not come to it: \(line)")
        XCTAssertNil(line.range(of: "commit", options: .caseInsensitive), line)
        XCTAssertEqual(try r.view(b)?.needsYou, true)
        let retry = await r.request(Op.retry, b)
        XCTAssertEqual(retry.status, "refused")
        XCTAssertTrue(retry.text?.hasSuffix("git restore --source=HEAD --staged --worktree -- a.txt b.txt") == true, "a command can be copied: \(retry.text ?? "")")

        // The wrong one of the two. It is no edit, and there is still a way out.
        try remove("a.txt", "b1.swift", "link", "new.txt")
        for _ in 0..<2 { await r.pass() }
        XCTAssertTrue(said(b).hasSuffix("git restore --source=HEAD --staged --worktree -- a.txt b.txt") && !said(b).contains("first"), said(b))
        try await r.lane.git("restore", "--", "a.txt", "b.txt", in: r.project)
        try await r.landed(b, "new.txt")
        XCTAssertEqual(r.read("a.txt"), "the branch's")
        XCTAssertEqual(r.ran.count, 2)
        XCTAssertEqual(r.messages.count, 0)
    }

    /// `git status` is silent about a file that main ignores.
    func testAnIgnoredFileHoldsTheLandingToo() async throws {
        try await r.commitOnMain(".gitignore", "ignored.txt\n")
        let (b, merge) = try await waiting { checkout in
            try self.r.write("made", to: "ignored.txt", in: checkout)
            try await self.r.lane.git("add", "-f", "ignored.txt", in: checkout)
        }
        try remove("b1.swift")
        try r.write("made", to: "ignored.txt")
        try note(["b1.swift", "ignored.txt"], merge, b)
        r.relaunch()
        for _ in 0..<6 { await r.pass() }
        XCTAssertTrue(said(b).contains("git stopped halfway") && said(b).contains("ignored.txt"), said(b))
        XCTAssertLessThan(r.alerts.count, 3, "one for b1.swift and one for this: \(r.alerts)")
        XCTAssertEqual(r.ran.count, 1, "it is not tested again and again")
        try remove("ignored.txt")
        try await r.landed(b, "ignored.txt")
    }

    // MARK: A git that really stops

    /// main's checkout is updated by a real git whose filter blocks at slow.txt.
    private func blockedUpdate(also extra: [String] = [], _ adds: (String) async throws -> Void = { _ in }) async throws -> (intake: ReleasedIntakeRef, git: Process) {
        let script = r.root + "/slow.sh"
        try Data("""
            case "$PWD" in */repo)
                if [ -e '\(r.root)/block' ]; then : > '\(r.root)/blocked'; while [ -e '\(r.root)/block' ]; do sleep 0.05; done; fi;;
            esac
            cat
            """.utf8).write(to: URL(fileURLWithPath: script))
        try await r.lane.git("config", "filter.slow.smudge", "sh '\(script)'", in: r.project)
        try await r.lane.git("config", "filter.slow.clean", "cat", in: r.project)
        try await r.commitOnMain(".gitattributes", "slow.txt filter=slow\n")
        let (b, merge) = try await waiting(adds)
        try remove("b1.swift")
        try note(["a.txt", "b.txt", "b1.swift", "slow.txt"] + extra, merge, b)
        try r.write("", to: "block", in: r.root)
        let git = Process()
        git.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        git.arguments = ["git", "merge", "-q", "--ff-only", merge]
        git.currentDirectoryURL = URL(fileURLWithPath: r.project)
        git.standardError = FileHandle.nullDevice
        try git.run()
        let end = Date() + 20
        while !r.lane.exists(r.root + "/blocked"), Date() < end { try await Task.sleep(nanoseconds: 20_000_000) }
        XCTAssertTrue(r.lane.exists(r.root + "/blocked"), "precondition")
        XCTAssertNil(r.read("slow.txt"), "precondition: git removes a file before it writes the new one")
        r.usesRealProcesses = true
        return (b, git)
    }

    func testAGitThatWasKilledLeavesNobodysFiles() async throws {
        let (b, git) = try await blockedUpdate()
        let end = Date() + 10
        kill(git.processIdentifier, SIGKILL)
        #if os(Linux)
        // Foundation waits there for the filter too, which waits for this file. git is gone since the signal.
        try remove("../block")
        git.waitUntilExit()
        #else
        git.waitUntilExit()
        try remove("../block")
        #endif
        while OrphanedGit.isIn(r.project), Date() < end { try await Task.sleep(nanoseconds: 20_000_000) }
        try? FileManager.default.removeItem(atPath: r.project + "/.git/index.lock")
        r.relaunch()
        for _ in 0..<2 { await r.pass() }
        XCTAssertFalse(said(b).contains("no agent holds"), said(b))
        XCTAssertTrue(said(b).hasSuffix("git restore --source=HEAD --staged --worktree -- a.txt b.txt slow.txt"), said(b))
        XCTAssertTrue(said(b).contains("to the Trash") && said(b).contains("b1.swift"), said(b))
        try remove("b1.swift")
        try await r.lane.git("restore", "--", "a.txt", "b.txt", "slow.txt", in: r.project)
        try await r.landed(b, "b1.swift")
        let merges = try await r.merges()
        XCTAssertEqual(merges, 1)
    }

    /// A git that died holding `index.lock` makes the command of the card fail. The card says so, and Flight Deck
    /// never removes the file.
    func testALockLeftByAKilledGitIsNamed() async throws {
        let (b, git) = try await blockedUpdate()
        let end = Date() + 10
        kill(git.processIdentifier, SIGKILL)
        #if os(Linux)
        // Foundation waits there for the filter too, which waits for this file. git is gone since the signal.
        try remove("../block")
        git.waitUntilExit()
        #else
        git.waitUntilExit()
        try remove("../block")
        #endif
        while OrphanedGit.isIn(r.project), Date() < end { try await Task.sleep(nanoseconds: 20_000_000) }
        let lock = r.project + "/.git/index.lock"
        try r.write("", to: ".git/index.lock")
        r.relaunch()
        for _ in 0..<3 { await r.pass() }
        XCTAssertTrue(said(b).contains("git left .git/index.lock behind"), said(b))
        XCTAssertFalse(said(b).contains(r.root), said(b))
        XCTAssertTrue(FileManager.default.fileExists(atPath: lock), "never removed by Flight Deck")
        try FileManager.default.removeItem(atPath: lock)
        for _ in 0..<2 { await r.pass() }
        XCTAssertFalse(said(b).contains("index.lock"), said(b))
    }

    /// An agent of main that runs `git add -A` would commit what git left of the branch, which no test has seen.
    func testAnAgentMayNotCommitWhatALandingLeft() async throws {
        let (b, git) = try await blockedUpdate()
        kill(git.processIdentifier, SIGKILL)
        #if os(Linux)
        // Foundation waits there for the filter too, which waits for this file. git is gone since the signal.
        try remove("../block")
        git.waitUntilExit()
        #else
        git.waitUntilExit()
        try remove("../block")
        #endif
        let end = Date() + 10
        while OrphanedGit.isIn(r.project), Date() < end { try await Task.sleep(nanoseconds: 20_000_000) }
        try? FileManager.default.removeItem(atPath: r.project + "/.git/index.lock")
        r.relaunch()
        for _ in 0..<2 { await r.pass() }
        XCTAssertTrue(said(b).contains("git stopped halfway"), said(b))
        let agent = try XCTUnwrap(r.lane.service.allRecords.first { $0.laneRef == nil }?.agents.first { $0.task != nil }).session
        r.locks.prepare(project: r.project)
        await r.locks.settle()
        func check(_ paths: [String], as caller: ControlCaller) async -> WireLockReply {
            await r.locks.handle(WireLockRequest(op: WireLockRequest.Op.check, paths: paths, checkout: r.project), caller: caller)
        }
        let refused = await check(["a.txt", "mine.txt"], as: .session(agent))
        XCTAssertEqual(refused.status, "held")
        XCTAssertEqual(refused.text, "Flight Deck refused this commit: a.txt comes from a landing that stopped halfway in the main checkout, and nobody has tested it there.\nTake it out of the index first: git restore --staged -- a.txt\nCommit only your own files: git add <your new files>, then git commit -m '…' -- <your files>")
        let own = await check(["mine.txt"], as: .session(agent))
        XCTAssertEqual(own.status, "ok", "other commits are not affected")
        let person = await check(["a.txt"], as: .human)
        XCTAssertEqual(person.status, "ok", "a person's own commit is as it was")
        try remove("b1.swift")
        try await r.lane.git("restore", "--source=HEAD", "--staged", "--worktree", "--", "a.txt", "b.txt", "slow.txt", in: r.project)
        for _ in 0..<2 { await r.pass() }
        let after = await check(["a.txt"], as: .session(agent))
        XCTAssertEqual(after.status, "ok", "the refusal ends with the list")
    }

    private func killTheUpdate(_ git: Process) async throws {
        kill(git.processIdentifier, SIGKILL)
        #if os(Linux)
        // Foundation waits there for the filter too, which waits for this file. git is gone since the signal.
        try remove("../block")
        git.waitUntilExit()
        #else
        git.waitUntilExit()
        try remove("../block")
        #endif
        let end = Date() + 10
        while OrphanedGit.isIn(r.project), Date() < end { try await Task.sleep(nanoseconds: 20_000_000) }
        try? FileManager.default.removeItem(atPath: r.project + "/.git/index.lock")
    }

    private func check(_ paths: [String], as caller: ControlCaller) async -> WireLockReply {
        await r.locks.handle(WireLockRequest(op: WireLockRequest.Op.check, paths: paths, checkout: r.project), caller: caller)
    }

    private func mainAgent() throws -> UUID {
        try XCTUnwrap(r.lane.service.allRecords.first { $0.laneRef == nil }?.agents.first { $0.task != nil }).session
    }

    /// The whole sequence: the agent stages everything, the person does what the card says, and the agent's own commit
    /// has no file of the branch.
    func testAFileOfTheBranchThatWasStagedIsTakenOutOfTheIndexBeforeAnAgentCommits() async throws {
        let (b, git) = try await blockedUpdate()
        try await killTheUpdate(git)
        r.relaunch()
        for _ in 0..<2 { await r.pass() }
        r.locks.prepare(project: r.project)
        await r.locks.settle()
        let agent = try mainAgent()
        // 1. `git add -A`, and the commit is refused.
        try await r.lane.git("add", "-A", in: r.project)
        let first = await check(["b1.swift", "a.txt"], as: .session(agent))
        XCTAssertEqual(first.status, "held")
        XCTAssertTrue(first.text?.contains("git restore --staged -- b1.swift a.txt") == true, first.text ?? "")
        // 2. The person moves the copy to the Trash and puts the others back.
        try remove("b1.swift")
        try await r.lane.git("restore", "--source=HEAD", "--staged", "--worktree", "--", "a.txt", "b.txt", "slow.txt", in: r.project)
        for _ in 0..<2 { await r.pass() }
        XCTAssertTrue(said(b).contains("git restore --staged -- b1.swift"), said(b))
        let second = await check(["b1.swift"], as: .session(agent))
        XCTAssertEqual(second.status, "held", "the file is staged, though it is not on disk")
        // 3. Out of the index, and the agent commits its own file.
        try await r.lane.git("restore", "--staged", "--", "b1.swift", in: r.project)
        for _ in 0..<2 { await r.pass() }
        try r.write("mine", to: "mine.txt")
        try await r.lane.git("add", "mine.txt", in: r.project)
        try await r.lane.git("commit", "-q", "-m", "agent", in: r.project)
        let files = try await r.lane.git("show", "--name-only", "--format=", "HEAD", in: r.project)
        XCTAssertEqual(files, "mine.txt")
        try await r.landed(b, "b1.swift")
    }

    /// What an agent edits that git never reached is the agent's: it is not on the list, and it can be committed.
    func testAnAgentsOwnEditOfAFileThatGitNeverReachedCanBeCommitted() async throws {
        // After slow.txt, where git stopped.
        try await r.commitOnMain("zlast.txt", "main's")
        let (b, git) = try await blockedUpdate(also: ["zlast.txt"]) { checkout in try self.r.write("the branch's", to: "zlast.txt", in: checkout) }
        try await killTheUpdate(git)
        r.relaunch()
        for _ in 0..<2 { await r.pass() }
        XCTAssertTrue(said(b).contains("git stopped halfway"), said(b))
        r.locks.prepare(project: r.project)
        await r.locks.settle()
        let agent = try mainAgent()
        try r.write("the agent's own", to: "zlast.txt")
        for _ in 0..<2 { await r.pass() }
        XCTAssertFalse(said(b).contains("zlast.txt"), said(b))
        let own = await check(["zlast.txt"], as: .session(agent))
        XCTAssertEqual(own.status, "ok")
        try await r.lane.git("add", "zlast.txt", in: r.project)
        try await r.lane.git("commit", "-q", "-m", "agent", in: r.project)
        let files = try await r.lane.git("show", "--name-only", "--format=", "HEAD", in: r.project)
        XCTAssertEqual(files, "zlast.txt")
    }

    /// Until the first look has read what git left, the refusal goes by all the files of the update.
    func testBeforeTheFirstLookTheWholeUpdateIsOnTheList() async throws {
        let (_, git) = try await blockedUpdate()
        try await killTheUpdate(git)
        r.relaunch()
        XCTAssertEqual(r.landing.halfLanding(r.project).sorted(), ["a.txt", "b.txt", "b1.swift", "slow.txt"])
    }

    /// A file that no lock covers (a lock file of the project) is compared too.
    func testAFileWithoutALockIsRefusedToo() async throws {
        let (_, git) = try await blockedUpdate(also: ["Package.resolved"]) { checkout in try self.r.write("the branch's", to: "Package.resolved", in: checkout) }
        try r.write("the branch's", to: "Package.resolved")
        try await killTheUpdate(git)
        r.relaunch()
        for _ in 0..<2 { await r.pass() }
        r.locks.prepare(project: r.project)
        await r.locks.settle()
        let refused = await check(["Package.resolved"], as: .session(try mainAgent()))
        XCTAssertEqual(refused.status, "held")
    }

    /// A filter that cannot run makes git's own look fail. The card has git's words, and the landing does not wait for ever.
    func testAGitThatCannotLookIsToldInItsOwnWords() async throws {
        try await r.lane.git("config", "filter.slow.clean", "cat", in: r.project)
        try await r.lane.git("config", "filter.slow.smudge", "cat", in: r.project)
        try await r.commitOnMain(".gitattributes", "slow.txt filter=slow\n")
        let (b, merge) = try await waiting()
        try remove("b1.swift")
        try await r.lane.git("config", "filter.slow.clean", "/nonexistent/program", in: r.project)
        try await r.lane.git("config", "filter.slow.required", "true", in: r.project)
        try note(["a.txt", "b.txt", "b1.swift", "slow.txt"], merge, b)
        let alerts = r.alerts.count
        r.relaunch()
        for _ in 0..<3 { await r.pass() }
        XCTAssertTrue(said(b).contains("git stopped halfway") && said(b).contains("filter"), said(b))
        XCTAssertFalse(said(b).contains("does not answer"), said(b))
        XCTAssertEqual(try r.view(b)?.needsYou, true)
        XCTAssertEqual(r.alerts.count, alerts + 1, "the person is told once")
    }

    /// The swarm was stopped while git wrote: `follow` halted the run quietly, so no run is left to tell the person
    /// that main's files are not as main has them. That is told once, by itself.
    func testAHalfwayLandingThatNoRunCarriesAnyMoreIsToldOnce() async throws {
        let (b, merge) = try await waiting()
        r.lane.service.stop(swarm: try r.lane.swarm(b).id)
        for _ in 0..<2 { await r.pass() }
        XCTAssertEqual(try r.stage(b), "halted", "quietly")
        try r.write("the branch's", to: "a.txt")
        try remove("b.txt")
        try note(["a.txt", "b.txt", "b1.swift", "slow.txt"], merge, b)
        let alerts = r.alerts.count
        r.relaunch()
        for _ in 0..<4 { await r.pass() }
        XCTAssertEqual(r.alerts.count, alerts + 1, "the person is told once: \(r.alerts.suffix(2))")
        let told = try XCTUnwrap(r.alerts.last)
        XCTAssertEqual(told.title, "A landing stopped")
        XCTAssertTrue(told.body.hasPrefix("History: Landing stopped: git stopped halfway"), told.body)
        XCTAssertTrue(told.body.contains("a.txt"), told.body)
    }

    /// A git that died before it wrote a file leaves the lock and nothing else.
    func testALockAloneIsNamed() async throws {
        let (b, merge) = try await waiting()
        try remove("b1.swift")
        try note(["a.txt", "b.txt", "b1.swift"], merge, b)
        let lock = r.project + "/.git/index.lock"
        try r.write("", to: ".git/index.lock")
        try FileManager.default.setAttributes([.modificationDate: Date() - 600], ofItemAtPath: lock)
        r.relaunch()
        for _ in 0..<3 { await r.pass() }
        XCTAssertTrue(said(b).contains("git left .git/index.lock behind"), said(b))
        XCTAssertTrue(FileManager.default.fileExists(atPath: lock), "never removed by Flight Deck")
        try FileManager.default.removeItem(atPath: lock)
        try await r.landed(b, "b1.swift")
    }

    /// A file that the person put back is off the list for good: an agent's later edit of it is its own.
    func testAFileThatWasPutBackIsNotWatchedOn() async throws {
        let (b, merge) = try await waiting()
        try remove("b1.swift", "b.txt")
        try r.write("the branch's", to: "a.txt")
        try note(["a.txt", "b.txt", "b1.swift"], merge, b)
        r.relaunch()
        for _ in 0..<2 { await r.pass() }
        XCTAssertTrue(said(b).hasSuffix("git restore --source=HEAD --staged --worktree -- a.txt b.txt"), said(b))
        try await r.lane.git("restore", "--source=HEAD", "--staged", "--worktree", "--", "a.txt", in: r.project)
        for _ in 0..<2 { await r.pass() }
        XCTAssertTrue(said(b).hasSuffix("git restore --source=HEAD --staged --worktree -- b.txt"), said(b))
        try r.write("the agent's own", to: "a.txt")
        for _ in 0..<2 { await r.pass() }
        XCTAssertFalse(said(b).contains("a.txt"), said(b))
        XCTAssertEqual(r.landing.halfLanding(r.project), ["b.txt"])
    }

    /// In an app swap that git goes on, and may simply finish.
    func testAGitThatStillWritesIsWaitedForAndItsLandingNoted() async throws {
        let (b, git) = try await blockedUpdate()
        r.relaunch()
        let alerts = r.alerts.count
        for _ in 0..<3 { await r.pass() }
        XCTAssertEqual(said(b), "Landing wave 1 · git still writes the files of a landing in the main checkout")
        XCTAssertEqual(try r.view(b)?.needsYou, false)
        try remove("../block")
        git.waitUntilExit()
        XCTAssertEqual(git.terminationStatus, 0)
        try await r.landed(b, "b1.swift")
        XCTAssertEqual(r.read("slow.txt"), "the branch's")
        let merges = try await r.merges()
        XCTAssertEqual(merges, 1)
        XCTAssertEqual(r.ran.count, 1, "nothing is tested or landed again")
        XCTAssertEqual(r.alerts.count, alerts)
    }

    /// Nothing lands for as long as it takes the person, so what the tests used is free meanwhile.
    func testTheStackIsFreeWhileTheProjectWaits() async throws {
        r.settings.stackName = "web"
        r.lane.readiness = .ready(r.settings)
        let (_, b) = try await r.two(b: ["b1"])
        try r.gate("while [ ! -e '\(r.root)/go' ]; do sleep 0.05; done")
        try await r.finish("b1", in: b)
        try await r.passes(until: "the tests run") { r.ran.count == 1 }
        XCTAssertEqual(r.locks.held(project: r.project).count, 1, "precondition")
        try note(["b1.swift"], try XCTUnwrap(r.ran.first), b)
        try r.write("b1", to: "b1.swift")
        r.relaunch()
        try await r.passes(until: "the stack is free") { r.gates.unfinished(in: r.folder).isEmpty && r.locks.held(project: r.project).isEmpty }
        XCTAssertTrue(said(b).contains("git stopped halfway"), said(b))
    }
}
