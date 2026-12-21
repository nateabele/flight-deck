import IntakeKit
import XCTest
@testable import FlightDeck

/// A project with a main checkout, one lane and a landing worktree, laid out as Flight Deck lays them
/// out. Real git, with a home of its own so that no setting of this Mac reaches it.
private struct LandingRig {
    let root: URL
    let environment: [String: String]
    var main: URL { root.appendingPathComponent("repo") }
    var lane: URL { root.appendingPathComponent("repo.fc/history-1a2b3c4d") }
    var landing: URL { root.appendingPathComponent("repo.fc/_landing") }
    static let branch = "fc/history-1a2b3c4d"

    init(tasks: Bool = true) throws {
        let made = FileManager.default.temporaryDirectory.appendingPathComponent("landing-git-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: made.appendingPathComponent("home"), withIntermediateDirectories: true)
        root = URL(fileURLWithPath: try XCTUnwrap(CheckoutPath.real(made.path)))
        var environment = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("GIT_") && $0.key != "XDG_CONFIG_HOME" }
        environment["HOME"] = root.appendingPathComponent("home").path
        self.environment = environment
        try Data("[user]\n\tname = t\n\temail = t@t\n[init]\n\tdefaultBranch = main\n[protocol \"file\"]\n\tallow = always\n".utf8)
            .write(to: root.appendingPathComponent("home/.gitconfig"))
        try FileManager.default.createDirectory(at: main, withIntermediateDirectories: true)
        try git("init", "-q", "-b", "main")
        try write("*.log\n", to: ".gitignore")
        try write("one\ntwo\nthree\n", to: "shared.swift")
        try write("main\n", to: "main.swift")
        try write("other\n", to: "other.swift")
        for name in ["a", "b"] { try write("\(name)\n", to: "parts/\(name).swift") }
        if tasks {
            try write("a1\n", to: ".beads/issues.jsonl")
            try write("c1\n", to: ".beads/config.yaml")
        }
        try commit("first")
        try git("worktree", "add", "-q", "-b", Self.branch, lane.path)
        try git("worktree", "add", "-q", "--detach", landing.path)
    }

    @discardableResult
    func git(_ args: String..., in dir: URL? = nil) throws -> String {
        let (code, text) = try status(args, in: dir)
        guard code == 0 else {
            throw NSError(domain: "git", code: Int(code), userInfo: [NSLocalizedDescriptionKey: "\(args): \(text)"])
        }
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func status(_ args: [String], in dir: URL? = nil) throws -> (Int32, String) {
        let process = Process(), out = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = ["git"] + args
        process.currentDirectoryURL = dir ?? main
        process.environment = environment
        process.standardOutput = out
        process.standardError = out
        try process.run()
        let text = String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        process.waitUntilExit()
        return (process.terminationStatus, text)
    }

    func write(_ text: String, to path: String, in dir: URL? = nil) throws {
        let url = (dir ?? main).appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
    }

    func read(_ path: String, in dir: URL? = nil) -> String? {
        try? String(contentsOf: (dir ?? main).appendingPathComponent(path), encoding: .utf8)
    }

    func delete(_ path: String, in dir: URL? = nil) throws {
        try FileManager.default.removeItem(at: (dir ?? main).appendingPathComponent(path))
    }

    /// Commits everything in `dir` and answers the new tip.
    @discardableResult
    func commit(_ message: String, in dir: URL? = nil) throws -> String {
        try git("add", "-A", in: dir)
        try git("commit", "-q", "-m", message, in: dir)
        return try git("rev-parse", "HEAD", in: dir)
    }

    func tip(_ ref: String, in dir: URL? = nil) throws -> String { try git("rev-parse", ref, in: dir) }

    /// The id of main's task folder in a commit, or "none".
    func tasks(_ commit: String) throws -> String {
        let (code, text) = try status(["rev-parse", "--verify", "-q", "\(commit):.beads"])
        return code == 0 ? text.trimmingCharacters(in: .whitespacesAndNewlines) : "none"
    }

    func hook(_ name: String, _ body: String) throws {
        let url = main.appendingPathComponent(".git/hooks/\(name)")
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("#!/bin/sh\n\(body)\n".utf8).write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
    }

    /// A submodule `lib` at the first of its two commits, checked out everywhere. Answers both.
    func addSubmodule() throws -> (first: String, second: String) {
        let source = root.appendingPathComponent("lib source")
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        try git("init", "-q", "-b", "main", in: source)
        try write("1\n", to: "lib.swift", in: source)
        let first = try commit("1", in: source)
        try write("2\n", to: "lib.swift", in: source)
        let second = try commit("2", in: source)
        try git("submodule", "--quiet", "add", source.path, "lib")
        try git("checkout", "-q", first, in: main.appendingPathComponent("lib"))
        try commit("lib")
        for checkout in [lane, landing] {
            try git("merge", "-q", "--ff-only", "main", in: checkout)
            try git("submodule", "--quiet", "update", "--init", in: checkout)
        }
        return (first, second)
    }

    /// The commit a submodule has in `commit`.
    func lib(_ commit: String) throws -> String { try git("rev-parse", "\(commit):lib") }

    func mergeInProgress(in dir: URL) -> Bool { (try? status(["rev-parse", "--verify", "-q", "MERGE_HEAD"], in: dir))?.0 == 0 }

    func remove() { try? FileManager.default.removeItem(at: root) }
}

/// Real git, with something done just before or after a call.
private struct BusyRunner: CommandRunner {
    var before: @Sendable ([String]) -> Void = { _ in }
    var after: @Sendable ([String]) -> Void = { _ in }
    func run(executable: String, arguments: [String], cwd: URL, environment: [String: String],
             processGroup: Bool, onSpawn: (@Sendable (Int32) -> Void)?) async throws -> CommandResult {
        before(arguments)
        let result = try await SystemCommandRunner().run(executable: executable, arguments: arguments, cwd: cwd, environment: environment,
                                                         processGroup: processGroup, onSpawn: onSpawn)
        after(arguments)
        return result
    }
}

private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0
    var count: Int { lock.withLock { value } }
    func next() -> Int { lock.withLock { value += 1; return value } }
}

final class LandingGitTests: XCTestCase {
    private var rig: LandingRig!
    private var git: LandingGit!

    override func setUpWithError() throws { try start() }
    override func tearDown() { rig.remove() }

    private func start(tasks: Bool = true) throws {
        rig?.remove()
        rig = try LandingRig(tasks: tasks)
        git = make()
    }

    private func make(_ runner: CommandRunner = SystemCommandRunner(), limit: TimeInterval = 120) -> LandingGit {
        let environment = rig.environment
        return LandingGit(runner: runner, limit: limit, environment: { environment })
    }

    private func build(_ lane: String = LandingRig.branch, main: String = "main", file: StaticString = #filePath, line: UInt = #line) async throws -> String {
        let merge = await git.build(main: main, lane: lane, message: "Merge it", in: rig.landing.path)
        guard case .built(let commit) = merge else {
            XCTFail("\(merge)", file: file, line: line)
            throw CancellationError()
        }
        return commit
    }

    private func land(_ commit: String) async -> LandingGit.Landed {
        await git.land(commit, branch: "main", checkout: rig.main.path)
    }

    private func conclude() async -> LandingGit.Merge {
        await git.conclude(main: "main", lane: LandingRig.branch, message: "Merge it", in: rig.landing.path)
    }

    // MARK: Building

    func testMainsTasksAlwaysWin() async throws {
        let cases: [(name: String, lane: (LandingRig) throws -> Void, main: (LandingRig) throws -> Void)] = [
            ("edited", { try $0.write("lane\n", to: ".beads/issues.jsonl", in: $0.lane) }, { _ in }),
            ("added", { try $0.write("lane\n", to: ".beads/extra/new.jsonl", in: $0.lane) }, { _ in }),
            ("deleted", { try $0.delete(".beads/config.yaml", in: $0.lane) }, { _ in }),
            ("folder deleted", { try $0.delete(".beads", in: $0.lane) }, { _ in }),
            ("both edited", { try $0.write("lane\n", to: ".beads/issues.jsonl", in: $0.lane) },
             { try $0.write("a2\n", to: ".beads/issues.jsonl") }),
            ("edited here, deleted there", { try $0.delete(".beads", in: $0.lane) }, { try $0.write("a2\n", to: ".beads/issues.jsonl") }),
            ("deleted here, edited there", { try $0.write("lane\n", to: ".beads/config.yaml", in: $0.lane) },
             { try $0.delete(".beads/config.yaml") }),
            ("both added", { try $0.write("lane\n", to: ".beads/new", in: $0.lane) }, { try $0.write("main\n", to: ".beads/new") }),
            ("main has none", { try $0.write("lane\n", to: ".beads/new", in: $0.lane) }, { try $0.delete(".beads") }),
        ]
        for item in cases {
            try start()
            try rig.write("lane\n", to: "lane.swift", in: rig.lane)
            try item.lane(rig)
            let lane = try rig.commit("lane", in: rig.lane)
            try rig.write("main 2\n", to: "main.swift")
            try item.main(rig)
            let main = try rig.commit("main")

            let merge = try await build()
            XCTAssertEqual(try rig.git("rev-list", "--parents", "-n", "1", merge), "\(merge) \(main) \(lane)", item.name)
            XCTAssertEqual(try rig.tasks(merge), try rig.tasks(main), item.name)
            XCTAssertEqual(try rig.git("show", "\(merge):lane.swift"), "lane", item.name)
            XCTAssertEqual(try rig.git("log", "-1", "--format=%s", merge), "Merge it", item.name)
            // What the tests will run on is the merge itself.
            XCTAssertEqual(try rig.git("status", "--porcelain", in: rig.landing), "", item.name)
            XCTAssertEqual(rig.read(".beads/issues.jsonl", in: rig.landing), rig.read(".beads/issues.jsonl"), item.name)
            let landed = await land(merge)
            XCTAssertEqual(landed, .landed, item.name)
            XCTAssertEqual(try rig.git("status", "--porcelain"), "", item.name)
        }
    }

    func testAProjectWithoutTasksLands() async throws {
        try start(tasks: false)
        try rig.write("lane\n", to: "lane.swift", in: rig.lane)
        try rig.commit("lane", in: rig.lane)
        let merge = try await build()
        XCTAssertEqual(try rig.tasks(merge), "none")
        let landed = await land(merge)
        XCTAssertEqual(landed, .landed)
    }

    private func conflict() throws {
        try rig.write("one\nlane\nthree\n", to: "shared.swift", in: rig.lane)
        try rig.write("lane\n", to: "caf\u{e9} \"new\".swift", in: rig.lane)
        try rig.write("lane\n", to: ".beads/issues.jsonl", in: rig.lane)
        try rig.write("lane\n", to: "lane.swift", in: rig.lane)
        try rig.commit("lane", in: rig.lane)
        try rig.write("one\nmain\nthree\n", to: "shared.swift")
        try rig.write("main\n", to: "caf\u{e9} \"new\".swift")
        try rig.write("a2\n", to: ".beads/issues.jsonl")
        try rig.commit("main")
    }

    func testAConflictNamesOnlyTheCodeFiles() async throws {
        try conflict()
        for _ in 0..<2 {   // the second starts over what the first left behind
            let merge = await git.build(main: "main", lane: LandingRig.branch, message: "m", in: rig.landing.path)
            XCTAssertEqual(merge, .conflicts(["caf\u{e9} \"new\".swift", "shared.swift"]))
            XCTAssertEqual(rig.read(".beads/issues.jsonl", in: rig.landing), "a2\n")
        }
        // An abandoned conflict and its leftovers do not reach the next merge.
        try rig.write("junk", to: "junk.swift", in: rig.landing)
        try rig.git("checkout", "-q", "main", "--", "shared.swift", "caf\u{e9} \"new\".swift", in: rig.lane)
        try rig.commit("lane gives way", in: rig.lane)
        let merge = try await build()
        XCTAssertEqual(try rig.git("diff", "--name-only", "main", merge), "lane.swift")
        XCTAssertNil(rig.read("junk.swift", in: rig.landing))
    }

    func testConcludeRefusesLeftoverMarkers() async throws {
        // Text that looks like a marker and was on the lane all along is nobody's leftover.
        try rig.write("<<<<<<< ours\n=======\n>>>>>>> theirs\n", to: "doc.md", in: rig.lane)
        try conflict()
        let other = "caf\u{e9} \"new\".swift"
        let built = await git.build(main: "main", lane: LandingRig.branch, message: "m", in: rig.landing.path)
        XCTAssertEqual(built, .conflicts([other, "shared.swift"]))
        let untouched = await conclude()
        XCTAssertEqual(untouched, .conflicts([other, "shared.swift"]))

        try rig.write("both\n", to: other, in: rig.landing)
        let notAdded = await conclude()
        XCTAssertEqual(notAdded, .conflicts([other, "shared.swift"]), "resolved, but git was not told")
        try rig.git("add", "-A", in: rig.landing)
        let markers = await conclude()
        XCTAssertEqual(markers, .conflicts(["shared.swift"]), "git was told, but the markers are still there")
        for leftover in ["one\n=======\nthree\n", "one\r\n>>>>>>> theirs\r\n", "||||||| base\n", "<<<<<<<\n"] {
            try rig.write(leftover, to: "shared.swift", in: rig.landing)
            try rig.git("add", "shared.swift", in: rig.landing)
            let merge = await conclude()
            XCTAssertEqual(merge, .conflicts(["shared.swift"]), leftover)
        }
        XCTAssertEqual(try rig.tip("HEAD", in: rig.landing), try rig.tip("main"), "nothing was committed")

        // An edit made after the `git add` is part of the resolution.
        try rig.write("one\nstaged\nthree\n", to: "shared.swift", in: rig.landing)
        try rig.git("add", "shared.swift", in: rig.landing)
        try rig.write("one\nboth\nthree\n", to: "shared.swift", in: rig.landing)
        try rig.write("theirs\n", to: ".beads/issues.jsonl", in: rig.landing)
        let done = await conclude()
        guard case .built(let merge) = done else { return XCTFail("\(done)") }
        XCTAssertEqual(try rig.git("rev-list", "--parents", "-n", "1", merge),
                       "\(merge) \(try rig.tip("main")) \(try rig.tip(LandingRig.branch))")
        XCTAssertEqual(try rig.git("show", "\(merge):shared.swift"), "one\nboth\nthree")
        XCTAssertEqual(try rig.tasks(merge), try rig.tasks("main"))
        XCTAssertEqual(try rig.git("log", "-1", "--format=%s", merge), "Merge it")
        XCTAssertEqual(try rig.git("status", "--porcelain", in: rig.landing), "")
    }

    private func resolve() throws {
        try rig.write("both\n", to: "caf\u{e9} \"new\".swift", in: rig.landing)
        try rig.write("one\nboth\nthree\n", to: "shared.swift", in: rig.landing)
        try rig.git("add", "-A", in: rig.landing)
    }

    func testConcludeNamesAFileGitWasNotToldAbout() async throws {
        try conflict()
        _ = await git.build(main: "main", lane: LandingRig.branch, message: "m", in: rig.landing.path)
        try resolve()
        try rig.write("new\n", to: "helper.swift", in: rig.landing)
        let merge = await conclude()
        guard case .failed(let why) = merge else { return XCTFail("\(merge)") }
        XCTAssertTrue(why.contains("helper.swift"), why)
        XCTAssertEqual(rig.read("helper.swift", in: rig.landing), "new\n")
    }

    func testAMergeCommittedByHandIsConcluded() async throws {
        try conflict()
        _ = await git.build(main: "main", lane: LandingRig.branch, message: "m", in: rig.landing.path)
        try resolve()
        try rig.write("theirs\n", to: ".beads/issues.jsonl", in: rig.landing)
        try rig.commit("my own words", in: rig.landing)
        let done = await conclude()
        guard case .built(let merge) = done else { return XCTFail("\(done)") }
        XCTAssertEqual(try rig.git("rev-list", "--parents", "-n", "1", merge),
                       "\(merge) \(try rig.tip("main")) \(try rig.tip(LandingRig.branch))")
        XCTAssertEqual(try rig.tasks(merge), try rig.tasks("main"))
        XCTAssertEqual(try rig.git("log", "-1", "--format=%s", merge), "Merge it")
    }

    func testConcludeWithNoMergeMakesNoCommit() async throws {
        try rig.write("lane\n", to: "lane.swift", in: rig.lane)
        try rig.commit("lane", in: rig.lane)
        let nothing = await conclude()
        guard case .failed = nothing else { return XCTFail("\(nothing)") }
        // Nor does main's own last commit being a merge make it one.
        try rig.git("merge", "-q", "--no-ff", "-m", "by hand", LandingRig.branch)
        try rig.git("checkout", "-q", "--detach", "main", in: rig.landing)
        let mains = await conclude()
        guard case .failed = mains else { return XCTFail("\(mains)") }
        XCTAssertEqual(try rig.tip("HEAD", in: rig.landing), try rig.tip("main"))
    }

    /// Main moves while the conflict is resolved. Given the resolved merge as the lane, the next build
    /// does not ask again.
    func testAResolvedConflictIsNotAskedAgainWhenMainMoves() async throws {
        try conflict()
        _ = await git.build(main: "main", lane: LandingRig.branch, message: "m", in: rig.landing.path)
        try resolve()
        try rig.write("main 2\n", to: "main.swift")
        let moved = try rig.commit("main moves")
        let done = await conclude()
        guard case .built(let resolved) = done else { return XCTFail("\(done)") }
        let early = await land(resolved)
        XCTAssertEqual(early, .mainMoved)
        let merge = try await build(resolved)
        XCTAssertEqual(try rig.tip("\(merge)^1"), moved)
        XCTAssertEqual(try rig.git("show", "\(merge):shared.swift"), "one\nboth\nthree")
        let landed = await land(merge)
        XCTAssertEqual(landed, .landed)
        let arrived = await git.contains(LandingRig.branch, in: "main", checkout: rig.main.path)
        XCTAssertEqual(arrived, true)
    }

    func testALaneAlreadyOnMainHasNothingToLand() async throws {
        let same = await git.build(main: "main", lane: LandingRig.branch, message: "m", in: rig.landing.path)
        XCTAssertEqual(same, .nothingToLand)
        try rig.write("main 2\n", to: "main.swift")
        try rig.commit("main")
        let behind = await git.build(main: "main", lane: LandingRig.branch, message: "m", in: rig.landing.path)
        XCTAssertEqual(behind, .nothingToLand)
        let unknown = await git.build(main: "main", lane: "fc/none", message: "m", in: rig.landing.path)
        guard case .failed = unknown else { return XCTFail("\(unknown)") }
    }

    /// Building throws away whatever is in the folder it is given.
    func testOnlyALandingWorktreeIsEverCleaned() async throws {
        try rig.write("lane\n", to: "lane.swift", in: rig.lane)
        try rig.commit("lane", in: rig.lane)
        // `_landing` gone, but its parent is inside somebody's repository.
        let nested = rig.main.appendingPathComponent("sub/_landing")
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
        for checkout in [rig.main, rig.lane] {
            try rig.write("mine\n", to: "other.swift", in: checkout)
            try rig.write("mine\n", to: "untracked.swift", in: checkout)
        }
        for folder in [rig.main, rig.lane, nested, rig.root, rig.root.appendingPathComponent("none")] {
            for merge in [await git.build(main: "main", lane: LandingRig.branch, message: "m", in: folder.path),
                          await git.conclude(main: "main", lane: LandingRig.branch, message: "m", in: folder.path)] {
                guard case .failed = merge else { return XCTFail("\(folder.lastPathComponent): \(merge)") }
            }
        }
        // Not even one whose HEAD is detached, as during a rebase.
        try rig.git("checkout", "-q", "--detach")
        let detached = await git.build(main: "main", lane: LandingRig.branch, message: "m", in: rig.main.path)
        guard case .failed = detached else { return XCTFail("\(detached)") }
        for checkout in [rig.main, rig.lane] {
            XCTAssertEqual(rig.read("other.swift", in: checkout), "mine\n")
            XCTAssertEqual(rig.read("untracked.swift", in: checkout), "mine\n")
        }
    }

    func testTheProjectsHooksRunAndMayRefuse() async throws {
        try rig.write("lane\n", to: "lane.swift", in: rig.lane)
        try rig.commit("lane", in: rig.lane)
        try rig.hook("pre-commit", "echo 'run the formatter first'; exit 1")
        let refused = await git.build(main: "main", lane: LandingRig.branch, message: "m", in: rig.landing.path)
        XCTAssertEqual(refused, .failed("run the formatter first"))
        try rig.hook("pre-commit", "exit 0")
        try rig.hook("commit-msg", "echo \"no ticket in: $(cat \"$1\")\" >&2; exit 1")
        let message = await git.build(main: "main", lane: LandingRig.branch, message: "Merge wave 2", in: rig.landing.path)
        XCTAssertEqual(message, .failed("no ticket in: Merge wave 2"))
        try rig.hook("commit-msg", "exit 0")
        try rig.hook("pre-commit", "echo hook > .beads/issues.jsonl; git add -A .beads")
        let tasks = await git.build(main: "main", lane: LandingRig.branch, message: "m", in: rig.landing.path)
        guard case .failed = tasks else { return XCTFail("a hook put other tasks in the merge: \(tasks)") }
        try rig.hook("pre-commit", "exit 0")
        _ = try await build()
    }

    // MARK: Landing

    private func laneEdits(_ paths: [String]) throws {
        for path in paths { try rig.write("lane\n", to: path, in: rig.lane) }
        try rig.git("add", "-f", "--", ".", in: rig.lane)
        try rig.git("commit", "-q", "-m", "lane", in: rig.lane)
    }

    func testAnEditMadeDuringTheLandingSurvives() async throws {
        try rig.git("config", "merge.autostash", "true")
        try laneEdits(["shared.swift", "lane.swift"])
        let merge = try await build()
        let main = try rig.tip("main")
        try rig.write("unstaged \u{0} edit", to: "main.swift")
        try rig.write("staged\n", to: "other.swift")
        try rig.write("staged new\n", to: "added.swift")
        try rig.git("add", "other.swift", "added.swift")
        try rig.write("staged, then edited\n", to: "other.swift")
        try rig.write("untracked\n", to: "notes/untracked.swift")
        try rig.write("a2\n", to: ".beads/issues.jsonl")
        let before = try rig.git("status", "--porcelain", "-uall"), staged = try rig.git("diff", "--cached")

        let landed = await land(merge)
        XCTAssertEqual(landed, .landed)
        XCTAssertNotEqual(try rig.tip("main"), main)
        XCTAssertEqual(try rig.tip("main"), merge)
        XCTAssertEqual(rig.read("shared.swift"), "lane\n")
        XCTAssertEqual(rig.read("main.swift"), "unstaged \u{0} edit")
        XCTAssertEqual(rig.read("other.swift"), "staged, then edited\n")
        XCTAssertEqual(rig.read("added.swift"), "staged new\n")
        XCTAssertEqual(rig.read("notes/untracked.swift"), "untracked\n")
        XCTAssertEqual(rig.read(".beads/issues.jsonl"), "a2\n")
        XCTAssertEqual(try rig.git("status", "--porcelain", "-uall"), before)
        XCTAssertEqual(try rig.git("diff", "--cached"), staged)
        XCTAssertEqual(try rig.git("stash", "list"), "")
        // Asked again, as after a restart, it has still landed.
        let again = await land(merge)
        XCTAssertEqual(again, .landed)
    }

    func testAnEditToALandingFileIsInTheWay() async throws {
        try laneEdits(["shared.swift", "new.swift"])
        let merge = try await build()
        let main = try rig.tip("main")
        let edits: [(name: String, path: String, staged: Bool, hidden: String?)] = [
            ("unstaged", "shared.swift", false, nil), ("staged", "shared.swift", true, nil),
            ("untracked", "new.swift", false, nil), ("staged new", "new.swift", true, nil),
            ("assumed unchanged", "shared.swift", false, "assume-unchanged"), ("skipped", "shared.swift", false, "skip-worktree"),
        ]
        for autostash in ["false", "true"] {
            try rig.git("config", "merge.autostash", autostash)
            for edit in edits {
                let name = "\(edit.name), autostash \(autostash)"
                if let hidden = edit.hidden { try rig.git("update-index", "--\(hidden)", edit.path) }
                try rig.write("mine\n", to: edit.path)
                if edit.staged { try rig.git("add", edit.path) }
                let landed = await land(merge)
                guard case .inTheWay(let words) = landed else { return XCTFail("\(name): \(landed)") }
                XCTAssertTrue(words.contains(edit.path), words)
                XCTAssertEqual(rig.read(edit.path), "mine\n", name)
                XCTAssertEqual(try rig.tip("main"), main, name)
                XCTAssertEqual(try rig.git("stash", "list"), "", name)
                if let hidden = edit.hidden { try rig.git("update-index", "--no-\(hidden)", edit.path) }
                try rig.git("reset", "-q", "--hard")
                try rig.git("clean", "-fdq")
            }
        }
        let landed = await land(merge)
        XCTAssertEqual(landed, .landed)
    }

    func testAnIgnoredFileIsNotOverwritten() async throws {
        try rig.write("tracked\n", to: "out/a.swift")
        try rig.commit("out")
        try rig.git("merge", "-q", "--ff-only", "main", in: rig.lane)
        // The lane tracks one ignored name, and puts a file where main has a folder.
        try rig.delete("out", in: rig.lane)
        try laneEdits(["build.log", "out"])
        let merge = try await build()
        for path in ["build.log", "out/mine.log"] {
            try rig.write("mine\n", to: path)
            XCTAssertEqual(try rig.git("status", "--porcelain"), "", "git does not count it as work")
            let landed = await land(merge)
            guard case .inTheWay = landed else { return XCTFail("\(path): \(landed)") }
            XCTAssertEqual(rig.read(path), "mine\n")
            try rig.delete(path)
        }
        let landed = await land(merge)
        XCTAssertEqual(landed, .landed)
    }

    func testAnotherBranchInTheMainCheckoutIsNeverMoved() async throws {
        try laneEdits(["lane.swift"])
        let merge = try await build()
        let main = try rig.tip("main")
        try rig.git("checkout", "-q", "-b", "feature")
        let other = await land(merge)
        XCTAssertEqual(other, .wrongBranch("feature"))
        XCTAssertEqual(try rig.tip("feature"), main)
        try rig.git("checkout", "-q", "--detach")
        let detached = await land(merge)
        XCTAssertEqual(detached, .wrongBranch(nil))
        XCTAssertEqual(try rig.tip("HEAD"), main)
        XCTAssertEqual(try rig.tip("main"), main)
        let nowhere = await git.land(merge, branch: "main", checkout: rig.root.path)
        guard case .failed = nowhere else { return XCTFail("\(nowhere)") }
    }

    func testAMovedMainIsToldApartFromADirtyOne() async throws {
        try laneEdits(["shared.swift"])
        let merge = try await build()
        try rig.write("main 2\n", to: "main.swift")
        try rig.commit("main moves")
        try rig.write("mine\n", to: "shared.swift")
        let moved = await land(merge)
        XCTAssertEqual(moved, .mainMoved)
        let next = try await build()
        let dirty = await land(next)
        guard case .inTheWay = dirty else { return XCTFail("\(dirty)") }
        XCTAssertEqual(rig.read("shared.swift"), "mine\n")

        // Git gives a merge somebody has open the same exit code as a main that moved. Building again
        // would not help, and main has not moved.
        try rig.git("checkout", "-q", "--", "shared.swift")
        try rig.write("\(try rig.tip(LandingRig.branch))\n", to: ".git/MERGE_HEAD")
        let open = await land(next)
        guard case .inTheWay = open else { return XCTFail("\(open)") }
        try rig.delete(".git/MERGE_HEAD")
        let unknown = await land(String(repeating: "1", count: 40))
        guard case .failed = unknown else { return XCTFail("\(unknown)") }
        let landed = await land(next)
        XCTAssertEqual(landed, .landed)
    }

    /// Main moves after the branch was read, just as git starts.
    func testACommitAtTheLastMomentIsAMovedMain() async throws {
        try laneEdits(["shared.swift"])
        let merge = try await build()
        let rig = rig!
        let racing = make(BusyRunner(before: { arguments in
            guard arguments.first == "merge" else { return }
            try? rig.write("main 2\n", to: "main.swift")
            _ = try? rig.commit("main moves")
        }))
        let landed = await racing.land(merge, branch: "main", checkout: rig.main.path)
        XCTAssertEqual(landed, .mainMoved)
        XCTAssertEqual(rig.read("main.swift"), "main 2\n")
        XCTAssertEqual(rig.read("shared.swift"), "one\ntwo\nthree\n")
    }

    /// Stopping git while it writes the main checkout would leave half a landing there.
    func testASlowLandingIsLeftToFinish() async throws {
        try laneEdits(["shared.swift"])
        let merge = try await build()
        let mark = rig.root.appendingPathComponent("finished")
        try rig.hook("post-merge", "sleep 3; echo done > '\(mark.path)'")
        let impatient = make(limit: 1), checkout = rig.main.path
        let landing = Task { await impatient.land(merge, branch: "main", checkout: checkout) }
        landing.cancel()
        let landed = await landing.value
        XCTAssertEqual(landed, .landed)
        XCTAssertFalse(FileManager.default.fileExists(atPath: mark.path), "it was still running")
        let finished = expectation(for: NSPredicate { _, _ in FileManager.default.fileExists(atPath: mark.path) }, evaluatedWith: nil)
        await fulfillment(of: [finished], timeout: 20)
    }

    // MARK: Updating a lane

    private func update(_ git: LandingGit? = nil) async -> LandingGit.Update {
        await (git ?? self.git).update(lane: rig.lane.path, branch: LandingRig.branch, main: "main")
    }

    func testUpdatingALaneKeepsItsAgentsEdits() async throws {
        let seen = Counter()
        for ownCommits in [false, true] {
            if ownCommits { try start() }
            let rig = rig!
            let git = make(BusyRunner(after: { _ in if rig.mergeInProgress(in: rig.lane) { _ = seen.next() } }))
            let idle = await update(git)
            XCTAssertEqual(idle, .upToDate)
            if ownCommits {
                try rig.write("lane\n", to: "lane.swift", in: rig.lane)
                // Its task files differ from main's, and one is in conflict.
                try rig.write("lane\n", to: ".beads/issues.jsonl", in: rig.lane)
                try rig.write("lane\n", to: ".beads/mine", in: rig.lane)
                try rig.delete(".beads/config.yaml", in: rig.lane)
                try rig.commit("lane", in: rig.lane)
            }
            let own = try rig.tip("HEAD", in: rig.lane)
            try rig.write("one\nmain\nthree\n", to: "shared.swift")
            try rig.write("a2\n", to: ".beads/issues.jsonl")
            let main = try rig.commit("main")
            try rig.write("unstaged\n", to: "main.swift", in: rig.lane)
            try rig.write("staged\n", to: "other.swift", in: rig.lane)
            try rig.write("staged new\n", to: "added.swift", in: rig.lane)
            try rig.git("add", "other.swift", "added.swift", in: rig.lane)
            try rig.write("untracked\n", to: "untracked.swift", in: rig.lane)
            let before = try rig.git("status", "--porcelain", in: rig.lane), staged = try rig.git("diff", "--cached", in: rig.lane)

            let updated = await update(git)
            let tip = try rig.tip(LandingRig.branch)
            XCTAssertEqual(updated, .updated(tip))
            XCTAssertEqual(try rig.git("symbolic-ref", "--short", "HEAD", in: rig.lane), LandingRig.branch)
            XCTAssertEqual(try rig.git("rev-list", "--parents", "-n", "1", tip),
                           ownCommits ? "\(tip) \(own) \(main)" : "\(tip) \(own)")
            XCTAssertEqual(try rig.tasks(tip), try rig.tasks(main))
            XCTAssertEqual(try rig.git("show", "\(tip):shared.swift"), "one\nmain\nthree")
            XCTAssertEqual(rig.read("shared.swift", in: rig.lane), "one\nmain\nthree\n")
            XCTAssertEqual(rig.read(".beads/issues.jsonl", in: rig.lane), "a2\n")
            XCTAssertEqual(rig.read(".beads/config.yaml", in: rig.lane), "c1\n")
            XCTAssertNil(rig.read(".beads/mine", in: rig.lane))
            if ownCommits { XCTAssertEqual(rig.read("lane.swift", in: rig.lane), "lane\n") }
            XCTAssertEqual(rig.read("main.swift", in: rig.lane), "unstaged\n")
            XCTAssertEqual(rig.read("other.swift", in: rig.lane), "staged\n")
            XCTAssertEqual(rig.read("untracked.swift", in: rig.lane), "untracked\n")
            XCTAssertEqual(try rig.git("status", "--porcelain", in: rig.lane), before)
            XCTAssertEqual(try rig.git("diff", "--cached", in: rig.lane), staged)
            XCTAssertEqual(try rig.tip("main"), main)
            let again = await update(git)
            XCTAssertEqual(again, .upToDate)
        }
        XCTAssertEqual(seen.count, 0, "an agent's commit at that moment would have become the merge")
    }

    private func laneState() throws -> [String] {
        try [rig.tip("HEAD", in: rig.lane), rig.git("status", "--porcelain", in: rig.lane), rig.git("diff", in: rig.lane),
             rig.git("diff", "--cached", in: rig.lane), rig.read("shared.swift", in: rig.lane) ?? ""]
    }

    func testUpdatingALaneThatConflictsChangesNothing() async throws {
        try conflict()
        try rig.write("staged\n", to: "other.swift", in: rig.lane)
        try rig.git("add", "other.swift", in: rig.lane)
        try rig.write("unstaged\n", to: "main.swift", in: rig.lane)
        let before = try laneState()
        let updated = await update()
        XCTAssertEqual(updated, .conflicts(["caf\u{e9} \"new\".swift", "shared.swift"]))
        XCTAssertEqual(try laneState(), before)
        XCTAssertFalse(rig.mergeInProgress(in: rig.lane))
    }

    func testUpdatingALaneWaitsForAnAgentInMainsFiles() async throws {
        for ownCommits in [false, true] {
            try start()
            if ownCommits { try laneEdits(["lane.swift"]) }
            try rig.write("one\nmain\nthree\n", to: "shared.swift")
            try rig.commit("main")
            try rig.write("mine\n", to: "shared.swift", in: rig.lane)
            let before = try laneState()
            let busy = await update()
            guard case .busy(let words) = busy else { return XCTFail("\(busy)") }
            XCTAssertTrue(words.contains("shared.swift"), words)
            XCTAssertEqual(try laneState(), before)
        }
        // Nor is another branch checked out there ever moved.
        try rig.git("checkout", "-q", "-f", "-b", "elsewhere", in: rig.lane)
        let before = try rig.tip("elsewhere")
        let elsewhere = await update()
        guard case .busy = elsewhere else { return XCTFail("\(elsewhere)") }
        XCTAssertEqual(try rig.tip("elsewhere"), before)
    }

    func testAnAgentsCommitDuringTheUpdateIsKept() async throws {
        try laneEdits(["lane.swift"])
        try rig.write("main 2\n", to: "main.swift")
        let main = try rig.commit("main")
        let rig = rig!, merges = Counter()
        // The first try is overtaken; the second starts from the agent's commit.
        let racing = make(BusyRunner(before: { arguments in
            guard arguments.first == "merge", merges.next() == 1 else { return }
            try? rig.write("agent\n", to: "agent.swift", in: rig.lane)
            _ = try? rig.commit("agent", in: rig.lane)
        }))
        let updated = await update(racing)
        let tip = try rig.tip(LandingRig.branch)
        XCTAssertEqual(updated, .updated(tip))
        XCTAssertEqual(merges.count, 2)
        XCTAssertEqual(try rig.git("show", "\(tip):agent.swift"), "agent")
        XCTAssertEqual(try rig.tip("\(tip)^2"), main)

        // One that never stops is left alone.
        try rig.write("main 3\n", to: "main.swift")
        try rig.commit("main again")
        let always = make(BusyRunner(before: { arguments in
            guard arguments.first == "merge" else { return }
            try? rig.write("agent \(merges.next())\n", to: "agent.swift", in: rig.lane)
            _ = try? rig.commit("agent", in: rig.lane)
        }))
        let busy = await update(always)
        guard case .busy = busy else { return XCTFail("\(busy)") }
        XCTAssertEqual(try rig.git("status", "--porcelain", in: rig.lane), "")
    }

    // MARK: Questions

    func testWhichCommitsARefContains() async throws {
        let first = try rig.tip("main")
        let own = try { try laneEdits(["lane.swift"]); return try rig.tip(LandingRig.branch) }()
        let checkout = rig.main.path
        let old = await git.contains(first, in: LandingRig.branch, checkout: checkout)
        XCTAssertEqual(old, true)
        let new = await git.contains(own, in: "main", checkout: checkout)
        XCTAssertEqual(new, false)
        let gone = await git.contains(String(repeating: "1", count: 40), in: "main", checkout: checkout)
        XCTAssertEqual(gone, .some(true), "a commit that does not exist can never arrive")
        let noRef = await git.contains(first, in: "fc/none", checkout: checkout)
        XCTAssertNil(noRef)
        let noRepo = await git.contains(first, in: "main", checkout: rig.root.path)
        XCTAssertNil(noRepo)
        let noFolder = await git.contains(first, in: "main", checkout: rig.root.path + "/none")
        XCTAssertNil(noFolder)
        let tip = await git.tip(LandingRig.branch, in: checkout)
        XCTAssertEqual(tip, own)
        let noTip = await git.tip("--all", in: checkout)
        XCTAssertNil(noTip)
        let branch = await git.branch(of: rig.lane.path)
        XCTAssertEqual(branch, LandingRig.branch)
        let detached = await git.branch(of: rig.landing.path)
        XCTAssertNil(detached)
    }

    func testChangedNamesBothSidesOfARenameAndNoTasks() async throws {
        try rig.git("mv", "shared.swift", "caf\u{e9} \"new\".swift", in: rig.lane)
        try rig.write("lane\n", to: ".beads/issues.jsonl", in: rig.lane)
        try rig.delete("other.swift", in: rig.lane)
        try rig.write("x\n", to: "line\nbreak.swift", in: rig.lane)
        try rig.write("x\n", to: ".beadsish", in: rig.lane)
        try rig.commit("lane", in: rig.lane)
        try rig.git("config", "diff.renames", "copies")
        let changed = await git.changed(from: "main", to: LandingRig.branch, in: rig.main.path)
        XCTAssertEqual(changed, ["shared.swift", "caf\u{e9} \"new\".swift", "other.swift", "line\nbreak.swift", ".beadsish"])
        let none = await git.changed(from: "main", to: "main", in: rig.main.path)
        XCTAssertEqual(none, [])
        let unknown = await git.changed(from: "main", to: "fc/none", in: rig.main.path)
        XCTAssertNil(unknown)
    }

    // MARK: Work git does not see

    /// What a checkout looks like to the person in it.
    private func state(_ checkout: URL) throws -> [String] {
        let files = try FileManager.default.subpathsOfDirectory(atPath: checkout.path).filter { !$0.hasPrefix(".git") }.sorted()
        return try [rig.tip("HEAD", in: checkout), rig.git("status", "--porcelain", "-uall", "--ignore-submodules=none", in: checkout),
                    rig.git("diff", "--cached", in: checkout), files.joined(separator: "\n")] + files.compactMap { rig.read($0, in: checkout) }
    }

    /// In a fresh project, `change` is made on the lane and brought to main, or on main and brought to the
    /// lane, after `work` in the checkout it arrives in. `before` prepares the project.
    private func arrive(at lane: Bool, before: (LandingRig) throws -> Void = { _ in }, change: (LandingRig, URL) throws -> Void,
                        work: (LandingRig, URL) throws -> Void) async throws -> (refusal: String?, partly: [String]?, unchanged: Bool) {
        try start()
        let rig = rig!
        try before(rig)
        let from = lane ? rig.main : rig.lane, to = lane ? rig.lane : rig.main
        try change(rig, from)
        try rig.commit("change", in: from)
        if lane {
            // Its own commit, so that the merge is built aside.
            try rig.write("lane\n", to: "lane.swift", in: rig.lane)
            try rig.git("add", "lane.swift", in: rig.lane)
            try rig.git("commit", "-q", "-m", "own", in: rig.lane)
        }
        let merge = lane ? "" : try await build()
        try work(rig, to)
        let before = try state(to)
        if lane {
            let updated = await update()
            let same = try state(to) == before
            switch updated {
            case .busy(let words): return (words, nil, same)
            case .partly(let paths): return (nil, paths, same)
            default: return (nil, nil, same)
            }
        }
        let landed = await land(merge)
        let same = try state(to) == before
        switch landed {
        case .inTheWay(let words): return (words, nil, same)
        case .partly(let paths): return (nil, paths, same)
        default: return (nil, nil, same)
        }
    }

    /// Git takes a missing file for an unchanged one, and would write it again.
    func testAFileDeletedOrMovedHereIsInTheWay() async throws {
        let cases: [(name: String, path: String, work: (URL) throws -> Void)] = [
            ("deleted", "shared.swift", { try FileManager.default.removeItem(at: $0.appendingPathComponent("shared.swift")) }),
            ("moved", "shared.swift", {
                try FileManager.default.moveItem(at: $0.appendingPathComponent("shared.swift"), to: $0.appendingPathComponent("renamed.swift"))
            }),
            ("folder deleted", "parts/a.swift", { try FileManager.default.removeItem(at: $0.appendingPathComponent("parts")) }),
            ("folder moved, with a link in its place", "parts/a.swift", {
                try FileManager.default.moveItem(at: $0.appendingPathComponent("parts"), to: $0.appendingPathComponent("pieces"))
                try FileManager.default.createSymbolicLink(atPath: $0.appendingPathComponent("parts").path, withDestinationPath: "pieces")
            }),
        ]
        for lane in [false, true] {
            for item in cases {
                let name = "\(item.name), \(lane ? "lane" : "main")"
                let result = try await arrive(at: lane, change: { rig, from in
                    try rig.write("one\nnew\nthree\n", to: "shared.swift", in: from)
                    try rig.write("new\n", to: "parts/a.swift", in: from)
                }, work: { try item.work($1) })
                XCTAssertTrue(result.unchanged, name)
                XCTAssertTrue(result.refusal?.contains(item.path) == true, "\(name): \(result)")
            }
        }
        // One the merge does not change stops nothing.
        try start()
        try laneEdits(["lane.swift"])
        let merge = try await build()
        try rig.delete("shared.swift")
        let landed = await land(merge)
        XCTAssertEqual(landed, .landed)
        XCTAssertNil(rig.read("shared.swift"))
    }

    func testAFileDeletedHereAndByTheMergeIsNotInTheWay() async throws {
        for lane in [false, true] {
            try start()
            let from = lane ? rig.main : rig.lane, to = lane ? rig.lane : rig.main
            try rig.delete("shared.swift", in: from)
            try rig.delete("parts", in: from)
            try rig.commit("delete", in: from)
            let merge = lane ? "" : try await build()
            try rig.delete("shared.swift", in: to)
            try FileManager.default.moveItem(at: to.appendingPathComponent("parts"), to: to.appendingPathComponent("pieces"))
            if lane {
                let updated = await update()
                XCTAssertEqual(updated, .updated(try rig.tip("main")))
            } else {
                let landed = await land(merge)
                XCTAssertEqual(landed, .landed)
            }
            XCTAssertEqual(rig.read("pieces/a.swift", in: to), "a\n")
            XCTAssertEqual(try rig.git("status", "--porcelain", in: to), "?? pieces/")
        }
    }

    /// An agent made the same change by hand. Git refuses, and wrote nothing.
    func testAnEditThatEqualsTheMergeIsAnOrdinaryRefusal() async throws {
        try laneEdits(["shared.swift", "new.swift", "main.swift"])
        let merge = try await build()
        for path in ["shared.swift", "new.swift"] {
            try rig.write("lane\n", to: path)
            for _ in 0..<2 {
                let landed = await land(merge)
                guard case .inTheWay(let words) = landed else { return XCTFail("\(path): \(landed)") }
                XCTAssertTrue(words.contains(path), words)
            }
        }
        // Next to one that was there already, only what git wrote is named.
        try rig.git("checkout", "-q", "--", "shared.swift")
        try rig.delete("new.swift")
        XCTAssertEqual(chflags(rig.main.appendingPathComponent("shared.swift").path, UInt32(UF_IMMUTABLE)), 0)
        let partly = await land(merge)
        XCTAssertEqual(partly, .partly(["main.swift", "new.swift"]))
        XCTAssertEqual(chflags(rig.main.appendingPathComponent("shared.swift").path, 0), 0)

        // Once a person has put it right, the landing lands, and the next refusal is ordinary again.
        try rig.git("checkout", "-q", "--", "main.swift")
        try rig.delete("new.swift")
        let landed = await land(merge)
        XCTAssertEqual(landed, .landed)
        try rig.write("lane 2\n", to: "main.swift", in: rig.lane)
        try rig.commit("lane 2", in: rig.lane)
        let next = try await build()
        try rig.write("lane 2\n", to: "main.swift")
        let refused = await land(next)
        guard case .inTheWay = refused else { return XCTFail("\(refused)") }
    }

    func testEditsInASubmoduleTheMergeReplacesAreInTheWay() async throws {
        for lane in [false, true] {
            for link in [false, true] {
                let name = "\(link ? "link" : "file"), \(lane ? "lane" : "main")"
                let result = try await arrive(at: lane, before: { _ = try $0.addSubmodule() }, change: { rig, from in
                    try rig.git("rm", "-q", "-f", "lib", in: from)
                    if link {
                        try FileManager.default.createSymbolicLink(atPath: from.appendingPathComponent("lib").path, withDestinationPath: "parts")
                    } else {
                        try rig.write("plain\n", to: "lib", in: from)
                    }
                }, work: { rig, to in try rig.write("mine\n", to: "lib/lib.swift", in: to) })
                XCTAssertTrue(result.unchanged, name)
                XCTAssertTrue(result.refusal?.contains("lib") == true, "\(name): \(result)")
            }
        }
        // A submodule nobody checked out is an empty folder, and holds no work.
        try start()
        _ = try rig.addSubmodule()
        try rig.git("rm", "-q", "-f", "lib", in: rig.lane)
        try rig.write("plain\n", to: "lib", in: rig.lane)
        try rig.commit("lane", in: rig.lane)
        let merge = try await build()
        try rig.git("submodule", "--quiet", "deinit", "-f", "lib")
        let landed = await land(merge)
        XCTAssertEqual(landed, .landed)
        XCTAssertEqual(rig.read("lib"), "plain\n")
    }

    /// Git stopped with part of the merge written. Whoever is asked next must not hunt for an agent.
    func testAHalfWrittenFastForwardSaysSo() async throws {
        for lane in [false, true] {
            let result = try await arrive(at: lane, change: { rig, from in
                try rig.write("new\n", to: "main.swift", in: from)
                try rig.write("one\nnew\nthree\n", to: "shared.swift", in: from)
                try rig.write("new\n", to: "added.swift", in: from)
            }, work: { rig, to in XCTAssertEqual(chflags(to.appendingPathComponent("shared.swift").path, UInt32(UF_IMMUTABLE)), 0) })
            let to = lane ? rig.lane : rig.main
            defer { _ = chflags(to.appendingPathComponent("shared.swift").path, 0) }
            XCTAssertEqual(result.partly, ["added.swift", "main.swift"], "\(result)")
            XCTAssertEqual(rig.read("main.swift", in: to), "new\n", "left for a person to look at")
            // Every later try says the same, and does not name the landing's own files as somebody's edits.
            if lane {
                let again = await update()
                XCTAssertEqual(again, .partly(["added.swift", "main.swift"]))
            } else {
                let again = await land(try rig.tip("HEAD", in: rig.landing))
                XCTAssertEqual(again, .partly(["added.swift", "main.swift"]))
            }
        }
    }

    /// A filter that fails stops git after it removed the old file.
    func testAFileGitRemovedAndDidNotWriteIsHalfWritten() async throws {
        try rig.write("*.bin filter=f\n", to: ".gitattributes")
        try rig.write("1\n", to: "a.bin")
        try rig.commit("bin")
        try rig.git("merge", "-q", "--ff-only", "main", in: rig.lane)
        try rig.write("2\n", to: "a.bin", in: rig.lane)
        try rig.commit("lane", in: rig.lane)
        let merge = try await build()
        try rig.git("config", "filter.f.smudge", "false")
        try rig.git("config", "filter.f.clean", "cat")
        try rig.git("config", "filter.f.required", "true")
        let landed = await land(merge)
        XCTAssertNil(rig.read("a.bin"))
        XCTAssertEqual(landed, .partly(["a.bin"]))
    }

    func testAHeldIndexLockIsBusyNotAnEdit() async throws {
        try laneEdits(["lane.swift"])
        let merge = try await build()
        try rig.write("", to: ".git/index.lock")
        let landed = await land(merge)
        XCTAssertEqual(landed, .busy)
        try rig.delete(".git/index.lock")
        let again = await land(merge)
        XCTAssertEqual(again, .landed)
    }

    func testTheBranchsOwnMergeOptionsDoNotApply() async throws {
        for options in ["--squash", "-s ours", "--no-ff"] {
            try start()
            try laneEdits(["lane.swift"])
            let merge = try await build()
            try rig.git("config", "branch.main.mergeOptions", options)
            let landed = await land(merge)
            XCTAssertEqual(landed, .landed, options)
            XCTAssertEqual(try rig.tip("main"), merge, options)
            XCTAssertEqual(try rig.git("status", "--porcelain"), "", options)

            try rig.write("lane 2\n", to: "lane.swift", in: rig.lane)
            try rig.commit("lane 2", in: rig.lane)
            try rig.write("main 2\n", to: "main.swift")
            let main = try rig.commit("main 2")
            try rig.git("config", "branch.\(LandingRig.branch).mergeOptions", options)
            let updated = await update()
            XCTAssertEqual(updated, .updated(try rig.tip(LandingRig.branch)), options)
            XCTAssertEqual(try rig.tip("\(LandingRig.branch)^2"), main, options)
            XCTAssertEqual(try rig.git("status", "--porcelain", in: rig.lane), "", options)
        }
    }

    func testACommitRightAfterTheLandingIsStillLanded() async throws {
        try laneEdits(["lane.swift"])
        let merge = try await build()
        let rig = rig!
        let racing = make(BusyRunner(after: { arguments in
            guard arguments.first == "merge" else { return }
            try? rig.write("main 2\n", to: "main.swift")
            _ = try? rig.commit("agent")
        }))
        let landed = await racing.land(merge, branch: "main", checkout: rig.main.path)
        XCTAssertEqual(landed, .landed)
        XCTAssertEqual(try rig.tip("main^"), merge)
    }

    // MARK: The folder is the merge

    func testConcludeKeepsWhatHappenedToASubmodule() async throws {
        for change in ["bumped on the lane", "bumped on main", "removed on the lane"] {
            try start()
            let commits = try rig.addSubmodule()
            if change == "removed on the lane" {
                try rig.git("rm", "-q", "-f", "lib", in: rig.lane)
            } else {
                let from = change == "bumped on main" ? rig.main : rig.lane
                try rig.git("checkout", "-q", commits.second, in: from.appendingPathComponent("lib"))
            }
            try conflict()
            let built = await git.build(main: "main", lane: LandingRig.branch, message: "m", in: rig.landing.path)
            XCTAssertEqual(built, .conflicts(["caf\u{e9} \"new\".swift", "shared.swift"]), change)
            try rig.write("both\n", to: "caf\u{e9} \"new\".swift", in: rig.landing)
            try rig.write("both\n", to: "shared.swift", in: rig.landing)
            try rig.git("add", "shared.swift", "caf\u{e9} \"new\".swift", in: rig.landing)
            try rig.write("both, later\n", to: "shared.swift", in: rig.landing)
            let done = await conclude()
            guard case .built(let merge) = done else { return XCTFail("\(change): \(done)") }
            XCTAssertEqual(try rig.git("show", "\(merge):shared.swift"), "both, later", change)
            if change == "removed on the lane" {
                XCTAssertNotEqual(try rig.status(["rev-parse", "--verify", "-q", "\(merge):lib"]).0, 0)
                XCTAssertNil(rig.read("lib/lib.swift", in: rig.landing))
            } else {
                XCTAssertEqual(try rig.lib(merge), commits.second, change)
                XCTAssertEqual(rig.read("lib/lib.swift", in: rig.landing), "2\n", change)
            }
        }
    }

    func testBuildBringsSubmodulesAlong() async throws {
        let commits = try rig.addSubmodule()
        try rig.git("checkout", "-q", commits.second, in: rig.lane.appendingPathComponent("lib"))
        try rig.commit("bump", in: rig.lane)
        try rig.write("left over\n", to: "lib/lib.swift", in: rig.landing)
        try rig.write("left over\n", to: "lib/junk.swift", in: rig.landing)
        let merge = try await build()
        XCTAssertEqual(try rig.lib(merge), commits.second)
        XCTAssertEqual(rig.read("lib/lib.swift", in: rig.landing), "2\n")
        XCTAssertEqual(try rig.git("status", "--porcelain", "--ignore-submodules=none", in: rig.landing), "")

        // One that the lane removed leaves nothing behind, and comes back empty with main.
        try rig.git("rm", "-q", "-f", "lib", in: rig.lane)
        try rig.commit("no lib", in: rig.lane)
        let without = try await build()
        XCTAssertEqual(try rig.git("diff", "--name-only", "main", without), ".gitmodules\nlib")
        XCTAssertNil(rig.read("lib/lib.swift", in: rig.landing))
    }

    /// Nothing fetches into the landing worktree's own copy of a submodule.
    func testASubmodulesNewCommitComesFromAnotherCheckout() async throws {
        for bumped in ["main", "lane"] {
            try start()
            _ = try rig.addSubmodule()
            // Its origin is gone, so a commit can only come from this disk.
            try rig.delete("lib source", in: rig.root)
            try laneEdits(["lane.swift"])
            let from = bumped == "main" ? rig.main : rig.lane
            try rig.write("3\n", to: "lib/lib.swift", in: from)
            let commit = try rig.commit("3", in: from.appendingPathComponent("lib"))
            try rig.git("add", "lib", in: from)
            try rig.git("commit", "-q", "-m", "bump", in: from)
            let merge = try await build()
            XCTAssertEqual(try rig.lib(merge), commit, bumped)
            XCTAssertEqual(rig.read("lib/lib.swift", in: rig.landing), "3\n", bumped)
            XCTAssertEqual(try rig.git("status", "--porcelain", "--ignore-submodules=none", in: rig.landing), "", bumped)
        }

        let nowhere = String(repeating: "1", count: 40)
        try rig.git("update-index", "--cacheinfo", "160000,\(nowhere),lib", in: rig.lane)
        try rig.git("commit", "-q", "-m", "bump to nothing", in: rig.lane)
        let missing = await git.build(main: "main", lane: LandingRig.branch, message: "m", in: rig.landing.path)
        guard case .failed(let why) = missing else { return XCTFail("\(missing)") }
        XCTAssertTrue(why.contains("lib") && why.contains(nowhere.prefix(12)), why)
    }

    func testASubmoduleComesBackAfterALaneThatRemovedIt() async throws {
        _ = try rig.addSubmodule()
        try laneEdits(["lane.swift"])
        let keeps = try rig.tip(LandingRig.branch)
        try rig.git("rm", "-q", "-f", "lib", in: rig.lane)
        try rig.git("commit", "-q", "-m", "no lib", in: rig.lane)
        _ = try await build()
        XCTAssertNil(rig.read("lib/lib.swift", in: rig.landing))
        _ = try await build(keeps)
        XCTAssertEqual(rig.read("lib/lib.swift", in: rig.landing), "1\n")

        // Nor is it lost when a lane moves it, and it finds its way back.
        try rig.git("reset", "-q", "--hard", keeps, in: rig.lane)
        try rig.git("submodule", "--quiet", "update", "--init", in: rig.lane)
        try rig.git("mv", "lib", "vendor lib", in: rig.lane)
        try rig.git("commit", "-q", "-a", "-m", "move lib", in: rig.lane)
        _ = try await build()
        XCTAssertEqual(rig.read("vendor lib/lib.swift", in: rig.landing), "1\n")
        XCTAssertNil(rig.read("lib/lib.swift", in: rig.landing))
        _ = try await build(keeps)
        XCTAssertEqual(rig.read("lib/lib.swift", in: rig.landing), "1\n")
    }

    /// Files that git shows as modified however they are checked out.
    private func addFilesThatAlwaysDiffer() throws {
        try rig.write("a\r\nb\r\n", to: "crlf.txt")
        try rig.write("raw\n", to: "raw.bin")
        try rig.commit("before the rules")
        try rig.git("config", "filter.f.clean", "sed s/^/clean:/")
        try rig.git("config", "filter.f.smudge", "sed s/^clean://")
        try rig.git("config", "filter.f.required", "true")
        try rig.write("*.txt text\n*.bin filter=f\n", to: ".gitattributes")
        var names = ["--add"]
        for name in ["Same.md", "same.md"] {
            try rig.write("\(name)\n", to: "parts/blob")
            names += ["--cacheinfo", "100644,\(try rig.git("hash-object", "-w", "parts/blob")),\(name)"]
        }
        try rig.delete("parts/blob")
        XCTAssertEqual(try rig.status(["update-index"] + names).0, 0)
        try rig.git("add", ".gitattributes")
        try rig.git("commit", "-q", "-m", "the rules")
        try rig.git("merge", "-q", "--ff-only", "main", in: rig.lane)
    }

    /// In the commit, not on disk: the bytes git has.
    private func blob(_ path: String, in commit: String) throws -> String { try rig.status(["cat-file", "blob", "\(commit):\(path)"]).1 }

    func testAFileThatAlwaysDiffersStopsNoLanding() async throws {
        try addFilesThatAlwaysDiffer()
        func laneCommits(_ paths: String...) throws {
            for path in paths { try rig.git("add", path, in: rig.lane) }
            try rig.git("commit", "-q", "-m", "lane", in: rig.lane)
        }
        try rig.write("lane\n", to: "lane.swift", in: rig.lane)
        try laneCommits("lane.swift")
        for _ in 0..<2 {
            let merge = try await build()
            XCTAssertEqual(try rig.git("diff", "--name-only", "main", merge), "lane.swift")
            XCTAssertNotEqual(try rig.git("status", "--porcelain", in: rig.landing), "", "this test needs a file that differs")
        }
        // What a hook does is still seen, also in such a file.
        for path in ["main.swift", "crlf.txt", "raw.bin"] {
            try rig.hook("pre-commit", "echo hook >> \(path)")
            let merge = await git.build(main: "main", lane: LandingRig.branch, message: "m", in: rig.landing.path)
            guard case .failed(let why) = merge else { return XCTFail("\(path): \(merge)") }
            XCTAssertTrue(why.contains(path), why)
        }
        try rig.hook("pre-commit", "exit 0")

        // A lane may change such a file, and may be the one that puts it right.
        try rig.write("a\r\nlane\r\n", to: "crlf.txt", in: rig.lane)
        try rig.write("lane\n", to: "raw.bin", in: rig.lane)
        try laneCommits("crlf.txt", "raw.bin")
        let merge = try await build()
        XCTAssertEqual(try blob("crlf.txt", in: merge), "a\nlane\n")
        XCTAssertEqual(try blob("raw.bin", in: merge), "clean:lane\n")
        XCTAssertEqual(rig.read("raw.bin", in: rig.landing), "lane\n")
    }

    func testConcludeLeavesFilesThatAlwaysDifferAlone() async throws {
        try addFilesThatAlwaysDiffer()
        for edited in [false, true] {
            for (dir, text) in [(rig.main, "main"), (rig.lane, "lane")] {
                try rig.write("\(text) \(edited)\n", to: "shared.swift", in: dir)
                try rig.git("add", "shared.swift", in: dir)
                try rig.git("commit", "-q", "-m", "both", in: dir)
            }
            let built = await git.build(main: "main", lane: LandingRig.branch, message: "m", in: rig.landing.path)
            XCTAssertEqual(built, .conflicts(["shared.swift"]))
            try rig.write("both\n", to: "shared.swift", in: rig.landing)
            try rig.git("add", "shared.swift", in: rig.landing)
            if edited { try rig.write("a\r\nresolved\r\n", to: "crlf.txt", in: rig.landing) }
            git = make()   // as after a restart
            let done = await conclude()
            guard case .built(let merge) = done else { return XCTFail("\(done)") }
            XCTAssertEqual(try blob("crlf.txt", in: merge), edited ? "a\nresolved\n" : "a\r\nb\r\n")
            XCTAssertEqual(try blob("raw.bin", in: merge), "raw\n")
            XCTAssertEqual(try blob("Same.md", in: merge), "Same.md\n")
            XCTAssertEqual(try blob("same.md", in: merge), "same.md\n")
        }
    }

    /// A submodule folder that was copied, not checked out, still belongs to the main checkout's.
    func testASubmoduleOfAnotherCheckoutIsNotTouched() async throws {
        let commits = try rig.addSubmodule()
        try rig.git("checkout", "-q", commits.second, in: rig.lane.appendingPathComponent("lib"))
        try rig.commit("bump", in: rig.lane)
        let copy = rig.landing.appendingPathComponent("lib")
        try FileManager.default.removeItem(at: copy)
        try FileManager.default.copyItem(at: rig.main.appendingPathComponent("lib"), to: copy)
        try rig.write("gitdir: \(rig.main.path)/.git/modules/lib\n", to: "lib/.git", in: rig.landing)
        try rig.write("mine\n", to: "lib/lib.swift")
        try rig.write("mine\n", to: "lib/untracked.swift")
        let merge = await git.build(main: "main", lane: LandingRig.branch, message: "m", in: rig.landing.path)
        guard case .failed(let why) = merge else { return XCTFail("\(merge)") }
        XCTAssertTrue(why.contains("lib"), why)
        XCTAssertEqual(rig.read("lib/lib.swift"), "mine\n")
        XCTAssertEqual(rig.read("lib/untracked.swift"), "mine\n")
        XCTAssertEqual(try rig.tip("HEAD", in: rig.main.appendingPathComponent("lib")), commits.first)
    }

    func testAHookThatLeavesTheFolderUnlikeTheMergeFails() async throws {
        try laneEdits(["lane.swift"])
        for (hook, path) in [("echo formatted >> lane.swift", "lane.swift"), ("echo x > made.swift", "made.swift")] {
            try rig.hook("pre-commit", hook)
            let merge = await git.build(main: "main", lane: LandingRig.branch, message: "m", in: rig.landing.path)
            guard case .failed(let why) = merge else { return XCTFail("\(hook): \(merge)") }
            XCTAssertTrue(why.contains(path), why)
        }
        try rig.hook("pre-commit", "echo formatted >> lane.swift; git add lane.swift")
        let merge = try await build()
        XCTAssertEqual(try rig.git("show", "\(merge):lane.swift"), "lane\nformatted")
    }

    func testLeftoverMarkersAreFoundWhateverTheSettings() async throws {
        try rig.git("config", "color.ui", "always")
        try rig.write("*.md conflict-marker-size=12\n", to: ".gitattributes")
        try rig.write("one\n", to: "doc.md")
        try rig.commit("doc")
        try rig.git("merge", "-q", "--ff-only", "main", in: rig.lane)
        for (dir, text) in [(rig.main, "main\n"), (rig.lane, "lane\n")] {
            try rig.write(text, to: "doc.md", in: dir)
            try rig.write(text, to: "shared.swift", in: dir)
            try rig.commit("both", in: dir)
        }
        let built = await git.build(main: "main", lane: LandingRig.branch, message: "m", in: rig.landing.path)
        XCTAssertEqual(built, .conflicts(["doc.md", "shared.swift"]))
        XCTAssertTrue(rig.read("doc.md", in: rig.landing)?.contains("<<<<<<<<<<<< ") == true)
        try rig.git("add", "-A", in: rig.landing)
        let both = await conclude()
        XCTAssertEqual(both, .conflicts(["doc.md", "shared.swift"]))
        try rig.write("both\n", to: "shared.swift", in: rig.landing)
        // Seven is only text in this file.
        try rig.write("=======\nboth\n============\n", to: "doc.md", in: rig.landing)
        let one = await conclude()
        XCTAssertEqual(one, .conflicts(["doc.md"]))
        try rig.write("=======\nboth\n", to: "doc.md", in: rig.landing)
        let done = await conclude()
        guard case .built = done else { return XCTFail("\(done)") }
    }

    func testALaneInTheMiddleOfARebaseIsNotCleaned() async throws {
        try laneEdits(["lane.swift"])
        try rig.git("checkout", "-q", "--detach", in: rig.lane)
        try rig.write("mine\n", to: "other.swift", in: rig.lane)
        try rig.write("mine\n", to: "untracked.swift", in: rig.lane)
        for merge in [await git.build(main: "main", lane: LandingRig.branch, message: "m", in: rig.lane.path),
                      await git.conclude(main: "main", lane: LandingRig.branch, message: "m", in: rig.lane.path)] {
            guard case .failed = merge else { return XCTFail("\(merge)") }
        }
        XCTAssertEqual(rig.read("other.swift", in: rig.lane), "mine\n")
        XCTAssertEqual(rig.read("untracked.swift", in: rig.lane), "mine\n")
    }

    func testATaskStoreALaneCommittedDoesNotStayInTheLandingWorktree() async throws {
        try rig.write("*.log\n.beads/beads.db\n", to: ".gitignore")
        try rig.commit("ignore")
        try rig.git("merge", "-q", "--ff-only", "main", in: rig.lane)
        try laneEdits(["lane.swift", ".beads/beads.db"])
        let merge = try await build()
        XCTAssertEqual(try rig.tasks(merge), try rig.tasks("main"))
        XCTAssertNil(rig.read(".beads/beads.db", in: rig.landing))
        XCTAssertEqual(rig.read(".beads/issues.jsonl", in: rig.landing), "a1\n")
    }

    // MARK: Which branch is main

    /// The setting, then what the remote calls its default, then the usual names, then what is checked out.
    func testWhichBranchIsMain() async throws {
        let rig = try LandingRig()
        defer { try? FileManager.default.removeItem(at: rig.root) }
        let environment = rig.environment
        let git = LandingGit(environment: { environment })
        func main(_ name: String? = nil) async -> LandingGit.Main { await git.mainBranch(named: name, in: rig.main.path) }
        try rig.git("checkout", "-q", "-b", "wip")
        var answer = await main()
        XCTAssertEqual(answer, .branch("main"), "whatever is checked out")
        try rig.git("branch", "develop")
        answer = await main("develop")
        XCTAssertEqual(answer, .branch("develop"))
        answer = await main("gone")
        XCTAssertEqual(answer, .missing("there is no branch gone, which the project's settings name as main"), "never another one instead")

        try rig.git("update-ref", "refs/remotes/origin/develop", "HEAD")
        try rig.git("symbolic-ref", "refs/remotes/origin/HEAD", "refs/remotes/origin/develop")
        answer = await main()
        XCTAssertEqual(answer, .branch("develop"))
        try rig.git("branch", "-D", "develop")
        answer = await main()
        XCTAssertEqual(answer, .branch("main"), "there is no local one of that name")
        try rig.git("branch", "-m", "main", "master")
        answer = await main()
        XCTAssertEqual(answer, .branch("master"))
        try rig.git("branch", "-D", "master")
        answer = await main()
        XCTAssertEqual(answer, .branch("wip"))
        try rig.git("checkout", "-q", "--detach")
        answer = await main()
        XCTAssertEqual(answer, .missing("the main checkout is on no branch"))
        answer = await git.mainBranch(named: nil, in: rig.root.path)
        XCTAssertEqual(answer, .unknown, "git could not say")
    }

    /// A test run leaves files behind, and after a test of main it is main that is there.
    func testCheckOutPutsTheFolderAtACommit() async throws {
        let r = try LandingRig()
        defer { try? FileManager.default.removeItem(at: r.root) }
        let git = LandingGit(environment: { [environment = r.environment] in environment })
        try r.write("lane\n", to: "new.swift", in: r.lane)
        let lane = try r.commit("lane", in: r.lane), main = try r.tip("main")
        for (commit, has) in [(lane, true), (main, false)] {
            try r.write("left", to: "left.swift", in: r.landing)
            try r.write("edited", to: "shared.swift", in: r.landing)
            let why = await git.checkOut(commit, in: r.landing.path)
            XCTAssertNil(why)
            XCTAssertEqual(try r.tip("HEAD", in: r.landing), commit)
            XCTAssertEqual(r.read("new.swift", in: r.landing) != nil, has)
            XCTAssertEqual(try r.git("status", "--porcelain", in: r.landing), "")
        }
        // Only there: it throws changes away.
        try r.write("mine", to: "shared.swift")
        for other in [r.main, r.lane] {
            let why = await git.checkOut(main, in: other.path)
            XCTAssertNotNil(why)
        }
        XCTAssertEqual(r.read("shared.swift"), "mine")
        let base = await git.base(lane, "main", in: r.main.path)
        XCTAssertEqual(base, main)
        let touching = await git.commits(from: "main", to: lane, touching: ["new.swift"], most: 5, in: r.main.path)
        let none = await git.commits(from: "main", to: lane, touching: ["other.swift"], most: 5, in: r.main.path)
        XCTAssertEqual(touching, [lane])
        XCTAssertEqual(none, [])
    }

    /// A green test says something only about the files it ran on. Some files differ from their commit however
    /// they are checked out, and those are no change.
    func testWhatChangedUnderATestIsFound() async throws {
        let r = try LandingRig()
        defer { try? FileManager.default.removeItem(at: r.root) }
        let git = LandingGit(environment: { [environment = r.environment] in environment })
        // CRLF in a file that git takes for text.
        try r.write("a\r\nb\r\n", to: "odd.txt")
        _ = try r.commit("odd")
        try r.write("odd.txt text\n", to: ".gitattributes")
        let main = try r.commit("as text")
        let why = await git.checkOut(main, in: r.landing.path)
        XCTAssertNil(why)
        func strayed() async -> LandingGit.Strayed? { await git.strayed(from: main, in: r.landing.path) }
        let clean = await strayed()
        XCTAssertEqual(clean?.isNothing, true, "\(String(describing: clean))")
        try r.write("new", to: "built.o", in: r.landing)
        let untracked = await strayed()
        XCTAssertEqual(untracked?.isNothing, true, "tests may leave new files")
        try r.write("edited", to: "shared.swift", in: r.landing)
        let edited = await strayed()
        XCTAssertEqual(edited, .init(isElsewhere: false, files: ["shared.swift"]))
        // What a commit there would hold.
        _ = try r.git("add", "shared.swift", in: r.landing)
        let staged = await strayed()
        XCTAssertEqual(staged?.files, ["shared.swift"])
        _ = try r.git("commit", "-q", "-m", "x", in: r.landing)
        let committed = await strayed()
        XCTAssertEqual(committed, .init(isElsewhere: true, files: ["shared.swift"]))
        let again = await git.checkOut(main, in: r.landing.path)
        XCTAssertNil(again)
        try r.write("a\r\nchanged\r\n", to: "odd.txt", in: r.landing)
        let odd = await strayed()
        XCTAssertEqual(odd?.files, ["odd.txt"])
    }

    func testTheCommitsOfAStretch() async throws {
        let r = try LandingRig()
        defer { try? FileManager.default.removeItem(at: r.root) }
        let git = LandingGit(environment: { [environment = r.environment] in environment })
        try r.write("1", to: "one.swift", in: r.lane)
        let one = try r.commit("one", in: r.lane)
        try r.write("2", to: "two.swift", in: r.lane)
        let two = try r.commit("two", in: r.lane)
        let all = await git.commits(from: "main", to: two, in: r.main.path), none = await git.commits(from: two, to: one, in: r.main.path)
        XCTAssertEqual(all, [one, two])
        XCTAssertEqual(none, [])
        let unknown = await git.commits(from: "nothing", to: two, in: r.main.path)
        XCTAssertNil(unknown)
    }

    /// What to do with each file that an update which stopped halfway left in main's checkout.
    func testEachFileOfAHalfLandingIsToldApart() async throws {
        let r = try LandingRig()
        defer { try? FileManager.default.removeItem(at: r.root) }
        let git = LandingGit(environment: { [environment = r.environment] in environment })
        let files = FileManager.default, main = r.main.path
        try r.write("main\n", to: "edited.swift")
        try r.write("main\n", to: "gone.swift")
        try r.write("main\n", to: "run.sh")
        try files.createSymbolicLink(atPath: main + "/link", withDestinationPath: "gone.swift")
        try r.commit("before", in: r.main)
        try r.git("merge", "-q", "main", in: r.lane)
        try r.write("lane\n", to: "shared.swift", in: r.lane)
        try r.write("new\n", to: "a b/new.swift", in: r.lane)
        try r.write("other\n", to: "other.swift", in: r.lane)
        try r.write("lane\n", to: "edited.swift", in: r.lane)
        try files.createSymbolicLink(atPath: r.lane.path + "/new link", withDestinationPath: "nowhere")
        let commit = try r.commit("lane", in: r.lane)
        let all = ["shared.swift", "a b/new.swift", "other.swift", "edited.swift", "gone.swift", "run.sh", "link", "new link"]
        var left = await git.left(all, of: commit, in: main).list
        XCTAssertEqual(left, LandingLeft(), "nothing was written")

        try r.write("lane\n", to: "shared.swift")
        try r.write("new\n", to: "a b/new.swift")
        try files.createSymbolicLink(atPath: main + "/new link", withDestinationPath: "nowhere")
        try r.write("mine\n", to: "other.swift")
        try r.write("mine\n", to: "edited.swift")
        try r.delete("gone.swift")
        try files.setAttributes([.posixPermissions: 0o755], ofItemAtPath: main + "/run.sh")
        try files.removeItem(atPath: main + "/link")
        try files.createSymbolicLink(atPath: main + "/link", withDestinationPath: "elsewhere")
        left = await git.left(all, of: commit, in: main).list
        XCTAssertEqual(left, LandingLeft(copies: ["a b/new.swift", "new link"], mains: ["shared.swift", "gone.swift", "run.sh"], edited: ["other.swift", "edited.swift", "link"]))
        // Git's own words, not a wait.
        let unknown = await git.left(all, of: "nothing", in: main)
        guard case .failed(let words) = unknown else { return XCTFail("\(unknown)") }
        XCTAssertTrue(words.contains("nothing"), words)
    }

    /// A filter that is required and cannot run makes `git status` fail. The landing is told git's words, and does not wait.
    func testAFilterThatCannotRunIsGitsOwnWords() async throws {
        let r = try LandingRig()
        defer { try? FileManager.default.removeItem(at: r.root) }
        let git = LandingGit(environment: { [environment = r.environment] in environment })
        try r.git("config", "filter.up.clean", "cat")
        try r.git("config", "filter.up.smudge", "cat")
        try r.write("main\n", to: "f.flt")
        try r.write("*.flt filter=up\n", to: ".gitattributes")
        try r.commit("before", in: r.main)
        try r.git("merge", "-q", "main", in: r.lane)
        try r.write("lane\n", to: "f.flt", in: r.lane)
        let commit = try r.commit("lane", in: r.lane)
        try r.git("config", "filter.up.clean", "/nonexistent/program")
        try r.git("config", "filter.up.required", "true")
        let looked = await git.left(["f.flt"], of: commit, in: r.main.path)
        guard case .failed(let words) = looked else { return XCTFail("\(looked)") }
        XCTAssertTrue(words.contains("filter"), words)
    }

    /// A look is a question, and writes nothing in the person's repository: no shared index file of a split
    /// index, and no hook of the project runs.
    func testALookRunsNoHookAndLeavesNoSharedIndex() async throws {
        let r = try LandingRig()
        defer { try? FileManager.default.removeItem(at: r.root) }
        let git = LandingGit(environment: { [environment = r.environment] in environment })
        try r.git("config", "core.splitIndex", "true")
        try r.hook("post-index-change", "touch '\(r.root.path)/hooked'")
        try r.write("main\n", to: "f.txt")
        try r.commit("before", in: r.main)
        try r.git("merge", "-q", "main", in: r.lane)
        try r.write("lane\n", to: "f.txt", in: r.lane)
        let commit = try r.commit("lane", in: r.lane)
        try? FileManager.default.removeItem(at: r.root.appendingPathComponent("hooked"))
        let shared = { (try? FileManager.default.contentsOfDirectory(atPath: r.main.path + "/.git").filter { $0.hasPrefix("sharedindex.") }) ?? [] }
        let before = shared()
        try r.write("lane\n", to: "f.txt")
        let left = await git.left(["f.txt"], of: commit, in: r.main.path).list
        XCTAssertEqual(left, LandingLeft(mains: ["f.txt"]))
        XCTAssertFalse(FileManager.default.fileExists(atPath: r.root.path + "/hooked"), "the project's hook ran")
        XCTAssertEqual(shared(), before, "a shared index was left in .git")
    }

    /// An untouched main is as main has it, whatever the branch did to the names.
    func testAnUntouchedMainHasNothingLeftUnderOtherNames() async throws {
        let r = try LandingRig()
        defer { try? FileManager.default.removeItem(at: r.root) }
        let git = LandingGit(environment: { [environment = r.environment] in environment })
        let main = r.main.path
        try r.write("main\n", to: "Foo.swift")
        try r.write("main\n", to: "x/a")
        try r.write("main\n", to: "y")
        try r.commit("before", in: r.main)
        try r.git("merge", "-q", "main", in: r.lane)
        // A folder becomes a file, a file becomes a folder, and a name changes only in its case.
        try r.git("rm", "-q", "-r", "x", in: r.lane)
        try r.write("file\n", to: "x", in: r.lane)
        try r.git("rm", "-q", "y", in: r.lane)
        try r.write("b\n", to: "y/b", in: r.lane)
        try r.git("mv", "Foo.swift", "foo.tmp", in: r.lane)
        try r.git("mv", "foo.tmp", "foo.swift", in: r.lane)
        let commit = try r.commit("lane", in: r.lane)
        let all = ["Foo.swift", "foo.swift", "x", "x/a", "y", "y/b"]
        let left = await git.left(all, of: commit, in: main).list
        XCTAssertEqual(left, LandingLeft(), "nothing was written")
    }

    /// Git wrote the branch's file where main had a folder: that file is a copy, and main's file below is gone.
    func testAFolderThatBecameAFileIsToldApart() async throws {
        let r = try LandingRig()
        defer { try? FileManager.default.removeItem(at: r.root) }
        let git = LandingGit(environment: { [environment = r.environment] in environment })
        try r.write("main\n", to: "x/a")
        try r.commit("before", in: r.main)
        try r.git("merge", "-q", "main", in: r.lane)
        try r.git("rm", "-q", "-r", "x", in: r.lane)
        try r.write("file\n", to: "x", in: r.lane)
        let commit = try r.commit("lane", in: r.lane)
        try FileManager.default.removeItem(atPath: r.main.path + "/x")
        try r.write("file\n", to: "x")
        let left = await git.left(["x", "x/a"], of: commit, in: r.main.path).list
        XCTAssertEqual(left, LandingLeft(copies: ["x"], mains: ["x/a"]))
    }

    /// A file that is staged with the branch's content while the folder has main's is not as main has it.
    func testAHalfStagedFileIsNamed() async throws {
        let r = try LandingRig()
        defer { try? FileManager.default.removeItem(at: r.root) }
        let git = LandingGit(environment: { [environment = r.environment] in environment })
        try r.write("main\n", to: "f.txt")
        try r.commit("before", in: r.main)
        try r.git("merge", "-q", "main", in: r.lane)
        try r.write("lane\n", to: "f.txt", in: r.lane)
        let commit = try r.commit("lane", in: r.lane)
        try r.write("lane\n", to: "f.txt")
        try r.git("add", "f.txt", in: r.main)
        try r.write("main\n", to: "f.txt")
        let left = await git.left(["f.txt"], of: commit, in: r.main.path).list
        XCTAssertEqual(left, LandingLeft(mains: ["f.txt"]))
    }

    /// A file that a sparse checkout leaves out is not removed.
    func testAFileOfASparseCheckoutIsNotRemoved() async throws {
        let r = try LandingRig()
        defer { try? FileManager.default.removeItem(at: r.root) }
        let git = LandingGit(environment: { [environment = r.environment] in environment })
        try r.write("main\n", to: "f.txt")
        try r.write("main\n", to: "g.txt")
        try r.commit("before", in: r.main)
        try r.git("merge", "-q", "main", in: r.lane)
        try r.write("lane\n", to: "f.txt", in: r.lane)
        let commit = try r.commit("lane", in: r.lane)
        try r.git("update-index", "--skip-worktree", "f.txt", in: r.main)
        try r.delete("f.txt")
        let left = await git.left(["f.txt", "g.txt"], of: commit, in: r.main.path).list
        XCTAssertEqual(left, LandingLeft())
    }

    // MARK: Every kind of change, on real git

    /// One change of the branch. `before`: what main has (a path with `->` is a link). `change`: what the branch does.
    /// `half`: what an update that stopped halfway leaves, and `left`: what that must be named.
    private struct HalfRow {
        var name: String
        var before: [String: String] = [:]
        var change: (LandingRig) throws -> Void
        var files: [String]
        var half: (LandingRig) throws -> Void = { _ in }
        var left = LandingLeft()
        var needsCase = false
        var setUp: (LandingRig) throws -> Void = { _ in }
        /// After main's own commit of `before`, and before the branch begins: what main commits next.
        var late: (LandingRig) throws -> Void = { _ in }
    }

    private static func put(_ r: LandingRig, _ text: String, _ path: String, in dir: URL? = nil) throws {
        let url = (dir ?? r.main).appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? FileManager.default.removeItem(at: url)
        if text.hasPrefix("->") {
            try FileManager.default.createSymbolicLink(atPath: url.path, withDestinationPath: String(text.dropFirst(2)))
        } else {
            try Data(text.utf8).write(to: url)
        }
    }

    /// Main commits its attributes alone, after its files were refreshed in the index a second later: their times then
    /// say they are clean, whatever git's filters would make of them. (An entry written in the same second as the
    /// index is looked at again by content, as long as it is not refreshed.)
    private static func attribute(_ r: LandingRig, _ text: String) throws {
        Thread.sleep(forTimeInterval: 1.1)
        try r.git("update-index", "--refresh")
        try put(r, text, ".gitattributes")
        try r.git("add", ".gitattributes")
        try r.git("commit", "-q", "-m", "attributes", "--", ".gitattributes")
    }

    private static let halfRows: [HalfRow] = [
        HalfRow(name: "edit", before: ["e.txt": "main\n"], change: { try put($0, "lane\n", "e.txt", in: $0.lane) }, files: ["e.txt"],
                half: { try put($0, "lane\n", "e.txt") }, left: LandingLeft(mains: ["e.txt"])),
        HalfRow(name: "edit in a subfolder", before: ["s/t/u.txt": "main\n"], change: { try put($0, "lane\n", "s/t/u.txt", in: $0.lane) }, files: ["s/t/u.txt"],
                half: { try put($0, "lane\n", "s/t/u.txt") }, left: LandingLeft(mains: ["s/t/u.txt"])),
        HalfRow(name: "new file", change: { try put($0, "new\n", "n.txt", in: $0.lane) }, files: ["n.txt"],
                half: { try put($0, "new\n", "n.txt") }, left: LandingLeft(copies: ["n.txt"])),
        HalfRow(name: "new file, staged", change: { try put($0, "new\n", "n.txt", in: $0.lane) }, files: ["n.txt"],
                half: { try put($0, "new\n", "n.txt"); try $0.git("add", "n.txt") }, left: LandingLeft(copies: ["n.txt"], staged: ["n.txt"])),
        HalfRow(name: "new file, staged and gone", change: { try put($0, "new\n", "n.txt", in: $0.lane) }, files: ["n.txt"],
                half: { try put($0, "new\n", "n.txt"); try $0.git("add", "n.txt"); try $0.delete("n.txt") }, left: LandingLeft(staged: ["n.txt"])),
        HalfRow(name: "removal", before: ["r.txt": "main\n"], change: { try $0.delete("r.txt", in: $0.lane) }, files: ["r.txt"],
                half: { try $0.delete("r.txt") }, left: LandingLeft(mains: ["r.txt"])),
        HalfRow(name: "mode", before: ["m.sh": "echo\n"],
                change: { try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: $0.lane.path + "/m.sh") }, files: ["m.sh"],
                half: { try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: $0.main.path + "/m.sh") }, left: LandingLeft(mains: ["m.sh"])),
        HalfRow(name: "link to file", before: ["l": "->t.txt", "t.txt": "t\n"], change: { try put($0, "file\n", "l", in: $0.lane) }, files: ["l"],
                half: { try put($0, "file\n", "l") }, left: LandingLeft(mains: ["l"])),
        HalfRow(name: "file to link", before: ["f": "file\n"], change: { try put($0, "->t.txt", "f", in: $0.lane) }, files: ["f"],
                half: { try put($0, "->t.txt", "f") }, left: LandingLeft(mains: ["f"])),
        HalfRow(name: "file to folder", before: ["y": "file\n"], change: { try $0.delete("y", in: $0.lane); try put($0, "b\n", "y/b", in: $0.lane) }, files: ["y", "y/b"],
                half: { try $0.delete("y"); try put($0, "b\n", "y/b") }, left: LandingLeft(copies: ["y/b"], mains: ["y"])),
        HalfRow(name: "folder to file", before: ["z/a": "main\n"], change: { try $0.delete("z", in: $0.lane); try put($0, "file\n", "z", in: $0.lane) }, files: ["z", "z/a"],
                half: { try $0.delete("z"); try put($0, "file\n", "z") }, left: LandingLeft(copies: ["z"], mains: ["z/a"])),
        HalfRow(name: "link to folder", before: ["d/a": "main\n", "k": "->d"], change: { try $0.delete("k", in: $0.lane); try put($0, "b\n", "k/a", in: $0.lane) }, files: ["k", "k/a"],
                half: { try $0.delete("k"); try put($0, "b\n", "k/a") }, left: LandingLeft(copies: ["k/a"], mains: ["k"])),
        HalfRow(name: "folder to link", before: ["d/a": "main\n", "k/a": "main\n"], change: { try $0.delete("k", in: $0.lane); try put($0, "->d", "k", in: $0.lane) }, files: ["k", "k/a"],
                half: { try $0.delete("k"); try put($0, "->d", "k") }, left: LandingLeft(copies: ["k"], mains: ["k/a"])),
        HalfRow(name: "file renamed by case", before: ["Fc.swift": "main\n"],
                change: { try $0.git("mv", "Fc.swift", "tmp.swift", in: $0.lane); try $0.git("mv", "tmp.swift", "fc.swift", in: $0.lane) }, files: ["Fc.swift", "fc.swift"],
                needsCase: true),
        HalfRow(name: "folder renamed by case", before: ["Fd/a": "main\n"],
                change: { try $0.git("mv", "Fd", "tmp", in: $0.lane); try $0.git("mv", "tmp", "fd", in: $0.lane) }, files: ["Fd/a", "fd/a"],
                needsCase: true),
        // Git wrote the branch's `fo.swift` where main had `Fo.swift`: the volume says it is the same file.
        HalfRow(name: "file renamed by case, with other text", before: ["Fo.swift": "main\n"],
                change: { try $0.git("mv", "Fo.swift", "tmp.swift", in: $0.lane); try $0.git("mv", "tmp.swift", "fo.swift", in: $0.lane); try put($0, "lane\n", "fo.swift", in: $0.lane) },
                files: ["Fo.swift", "fo.swift"], half: { try $0.delete("Fo.swift"); try put($0, "lane\n", "fo.swift") }, left: LandingLeft(mains: ["Fo.swift"]),
                needsCase: true),
        HalfRow(name: "ignored file", change: { try put($0, "new\n", "i.log", in: $0.lane); try $0.git("add", "-f", "i.log", in: $0.lane) }, files: ["i.log"],
                half: { try put($0, "new\n", "i.log") }, left: LandingLeft(copies: ["i.log"])),
        HalfRow(name: "spaces and other letters", before: ["a b/ünï cödé.txt": "main\n"], change: { try put($0, "lane\n", "a b/ünï cödé.txt", in: $0.lane); try put($0, "new\n", "sp ace ñ.txt", in: $0.lane) },
                files: ["a b/ünï cödé.txt", "sp ace ñ.txt"], half: { try put($0, "lane\n", "a b/ünï cödé.txt"); try put($0, "new\n", "sp ace ñ.txt") },
                left: LandingLeft(copies: ["sp ace ñ.txt"], mains: ["a b/ünï cödé.txt"])),
        HalfRow(name: "a file with a clean and smudge filter", before: [".gitattributes": "*.flt filter=up\n", "f.flt": "hello\n"],
                change: { try put($0, "world\n", "f.flt", in: $0.lane) }, files: ["f.flt"], half: { try put($0, "world\n", "f.flt") }, left: LandingLeft(mains: ["f.flt"]),
                setUp: { try $0.git("config", "filter.up.clean", "tr a-z A-Z"); try $0.git("config", "filter.up.smudge", "cat") }),
        // Main ignores a folder that holds other files, and the branch adds a file there with `-f`.
        HalfRow(name: "a file in an ignored folder that has other files", before: [".gitignore": "*.log\nbuild/\n", "build/out.o": "o\n"],
                change: { try put($0, "new\n", "build/new.txt", in: $0.lane); try $0.git("add", "-f", "build/new.txt", in: $0.lane) }, files: ["build/new.txt"],
                half: { try put($0, "new\n", "build/new.txt") }, left: LandingLeft(copies: ["build/new.txt"])),
        // Main's own files that git would write in another way (the well-known LFS and line ending cases): `git status` is
        // silent about them in main, and the card has nothing to put right.
        HalfRow(name: "a CRLF file under a text attribute", before: ["w.txt": "main\r\n"],
                change: { try put($0, "lane\r\n", "w.txt", in: $0.lane) }, files: ["w.txt"],
                late: { try attribute($0, "*.txt text\n") }),
        HalfRow(name: "a raw file under a filter pattern", before: ["f.dat": "raw\n"],
                change: { try put($0, "lane\n", "f.dat", in: $0.lane) }, files: ["f.dat"],
                setUp: { try $0.git("config", "filter.up.clean", "tr a-z A-Z"); try $0.git("config", "filter.up.smudge", "cat") },
                late: { try attribute($0, "*.dat filter=up\n") }),
    ]

    /// For each change: an untouched main has nothing left (a), what git can leave is named (b), and what the card
    /// says puts main back, with all its own files, so that the landing then succeeds (c).
    func testEveryKindOfChangeIsToldAndPutRight() async throws {
        for row in Self.halfRows {
            let r = try LandingRig()
            defer { try? FileManager.default.removeItem(at: r.root) }
            if row.needsCase, !CheckoutPath.ignoresCase(r.main.path) { continue }
            let git = LandingGit(environment: { [environment = r.environment] in environment })
            try row.setUp(r)
            for (path, text) in row.before { try Self.put(r, text, path) }
            if !row.before.isEmpty { try r.commit("before", in: r.main) }
            try row.late(r)
            XCTAssertEqual(try r.git("status", "--porcelain", "--untracked-files=all"), "", "\(row.name): main is clean to begin with")
            try r.git("merge", "-q", "main", in: r.lane)
            try row.change(r)
            let commit = try r.commit("lane", in: r.lane)
            let main = r.main.path

            let untouched = await git.left(row.files, of: commit, in: main).list
            XCTAssertEqual(untouched, LandingLeft(), "\(row.name): an untouched main")
            try row.half(r)
            let half = await git.left(row.files, of: commit, in: main).list
            XCTAssertEqual(half, row.left, "\(row.name): what git left")

            // What the card says, in its order.
            for file in row.left.copies { try? r.delete(file) }
            for file in row.left.staged { try r.git("restore", "--staged", "--", file) }
            for file in row.left.mains { try r.git("restore", "--source=HEAD", "--staged", "--worktree", "--", file) }
            let after = await git.left(row.files, of: commit, in: main).list
            XCTAssertEqual(after, LandingLeft(), "\(row.name): after the card")
            let dirty = try r.git("status", "--porcelain", "--untracked-files=all")
            XCTAssertEqual(dirty, "", "\(row.name): main's own files are all as they were")
            let landed = await git.land(commit, branch: "main", checkout: main)
            XCTAssertEqual(landed, .landed, "\(row.name): the landing then succeeds")
        }
    }

    /// 1,000 of the files in a folder of 2,000, as a look at the files costs it (one pass in 20 s while a landing stands).
    func testALookAtAThousandFilesInABigFolderIsQuick() async throws {
        let r = try LandingRig()
        defer { try? FileManager.default.removeItem(at: r.root) }
        let git = LandingGit(environment: { [environment = r.environment] in environment })
        for n in 0..<2_000 { try r.write("main \(n)\n", to: "big/f\(n).txt") }
        try r.commit("before", in: r.main)
        try r.git("merge", "-q", "main", in: r.lane)
        for n in 0..<1_000 { try r.write("lane \(n)\n", to: "big/f\(n).txt", in: r.lane) }
        let commit = try r.commit("lane", in: r.lane)
        let files = (0..<1_000).map { "big/f\($0).txt" }
        var times: [Double] = []
        for _ in 0..<3 {
            let start = ProcessInfo.processInfo.systemUptime
            let left = await git.left(files, of: commit, in: r.main.path).list
            times.append(ProcessInfo.processInfo.systemUptime - start)
            XCTAssertEqual(left, LandingLeft())
        }
        print("LEFT 1000 of 2000 files, seconds: \(times.map { String(format: "%.2f", $0) })")
        XCTAssertLessThan(times.min() ?? 99, 5)
    }
}
