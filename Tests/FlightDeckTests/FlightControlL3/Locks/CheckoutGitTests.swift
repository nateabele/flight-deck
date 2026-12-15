import IntakeKit
import XCTest
@testable import FlightDeck

/// Real git over a temporary repository.
struct LockGitRepo {
    let root: URL

    init() throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("lock-git-\(UUID().uuidString)")
        root = base
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        try git("init", "-q", "-b", "main")
    }

    @discardableResult
    func git(_ args: String..., in dir: URL? = nil) throws -> String {
        let process = Process(), out = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = ["git", "-c", "user.name=t", "-c", "user.email=t@t", "-c", "core.hooksPath=/dev/null",
                             "-c", "commit.gpgsign=false", "-c", "init.defaultBranch=main"] + args
        process.currentDirectoryURL = dir ?? root
        process.environment = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("GIT_") }
        process.standardOutput = out
        process.standardError = out
        try process.run()
        let text = String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw NSError(domain: "git", code: Int(process.terminationStatus), userInfo: [NSLocalizedDescriptionKey: "\(args): \(text)"])
        }
        return text
    }

    func write(_ text: String, to path: String) throws {
        let url = root.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
    }

    func commit(_ paths: String...) throws {
        for path in paths { try git("add", "-A", "--", path) }
        try git("commit", "-qm", "x")
    }

    func remove() { try? FileManager.default.removeItem(at: root) }
}

/// A command that runs until it is cancelled, however long that takes.
private struct HungRunner: CommandRunner {
    func run(executable: String, arguments: [String], cwd: URL, environment: [String: String],
             processGroup: Bool, onSpawn: (@Sendable (Int32) -> Void)?) async throws -> CommandResult {
        // Deaf to cancellation, as a process stuck in the kernel is.
        await withCheckedContinuation { c in DispatchQueue.global().asyncAfter(deadline: .now() + 4) { c.resume() } }
        return CommandResult(stdout: Data(), stderr: "", exitCode: 0)
    }
}

/// Notes the PATH it is given.
private final class EnvironmentRunner: CommandRunner, @unchecked Sendable {
    private let lock = NSLock()
    private var seen: String?
    var path: String? { lock.withLock { seen } }
    func run(executable: String, arguments: [String], cwd: URL, environment: [String: String],
             processGroup: Bool, onSpawn: (@Sendable (Int32) -> Void)?) async throws -> CommandResult {
        lock.withLock { seen = environment["PATH"] }
        return CommandResult(stdout: Data(), stderr: "", exitCode: 1)
    }
}

final class CheckoutGitTests: XCTestCase {
    private var repo: LockGitRepo!
    private let git = CheckoutGit()
    private var top: String!

    override func setUp() async throws {
        repo = try LockGitRepo()
        top = await git.topLevel(of: repo.root.path)
        XCTAssertNotNil(top)
    }
    override func tearDown() { repo.remove() }

    func testTopLevelIsTheRealPathOfTheCheckout() async throws {
        // The temporary directory is itself behind a link (/var → /private/var).
        XCTAssertEqual(top, CheckoutPath.real(repo.root.path))
        XCTAssertTrue(top.hasPrefix("/private/"))
        try repo.write("x", to: "sub dir/a.swift")
        let sub = await git.topLevel(of: repo.root.appendingPathComponent("sub dir").path)
        XCTAssertEqual(sub, top)
        let outside = await git.topLevel(of: "/")
        XCTAssertNil(outside)
        let missing = await git.topLevel(of: repo.root.path + "/nowhere")
        XCTAssertNil(missing)
    }

    func testStatusNeverTakesTheIndexLock() async throws {
        try repo.write("1", to: "a.swift")
        try repo.commit("a.swift")
        try repo.write("2", to: "a.swift")
        let index = repo.root.appendingPathComponent(".git/index")
        // The same content with a new time is what makes plain `git status` rewrite the index.
        try repo.write("1", to: "b.swift")
        try repo.commit("b.swift")
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -5000)],
                                              ofItemAtPath: repo.root.appendingPathComponent("b.swift").path)
        let before = try Data(contentsOf: index)
        let free = await git.dirty(["a.swift", "b.swift"], in: top)
        XCTAssertEqual(free, ["a.swift"])
        XCTAssertEqual(try Data(contentsOf: index), before, "a check must not rewrite the index")

        try Data().write(to: repo.root.appendingPathComponent(".git/index.lock"))
        let locked = await git.dirty(["a.swift", "b.swift"], in: top)
        XCTAssertEqual(locked, ["a.swift"])
    }

    func testUntrackedRenamedAndSpacedNamesAreDirty() async throws {
        let spaced = "sp ace/new file.swift", newline = "line\nbreak.swift", odd = "what*[1]?.md", accented = "caf\u{e9}.swift"
        for path in ["kept.swift", "old.swift", "gone.swift"] { try repo.write("long enough to look renamed\n\(path)", to: path) }
        try repo.commit("kept.swift", "old.swift", "gone.swift")
        for path in [spaced, newline, odd, accented] { try repo.write("x", to: path) }
        try repo.git("mv", "old.swift", "new.swift")
        try FileManager.default.removeItem(at: repo.root.appendingPathComponent("gone.swift"))
        // A user whose config hides untracked files, or looks for copies, changes nothing.
        try repo.git("config", "status.showUntrackedFiles", "no")
        try repo.git("config", "status.renames", "copies")

        let all = ["kept.swift", "old.swift", "new.swift", "gone.swift", spaced, newline, odd, accented, "never/made.swift"]
        let dirty = await git.dirty(all, in: top)
        XCTAssertEqual(dirty, ["old.swift", "new.swift", "gone.swift", spaced, newline, odd, accented])
        // One at a time, as a denial asks: half of a rename is still dirty.
        for path in all {
            let one = await git.dirty([path], in: top)
            XCTAssertEqual(one, dirty!.contains(path) ? [path] : [], path)
        }
        // Not asked about is not answered, and no paths is not "the whole checkout".
        let none = await git.dirty([], in: top)
        XCTAssertEqual(none, [])
        let directory = await git.dirty(["sp ace"], in: top)
        XCTAssertEqual(directory, ["sp ace"], "a directory is dirty while a file in it is")
        let literal = await git.dirty(["*.swift"], in: top)
        XCTAssertEqual(literal, [], "a path is a name, never a pattern")
    }

    /// Git lists a tracked file under the case it was added with; the caller names it as it is on disk.
    func testAFileWhoseCaseChangedOnDiskIsStillDirty() async throws {
        try XCTSkipUnless(CheckoutPath.ignoresCase(top), "a case-sensitive volume")
        try repo.write("1", to: "Foo.swift")
        try repo.commit("Foo.swift")
        try repo.write("2", to: "Foo.swift")
        let dirty = await git.dirty(["foo.swift"], in: top)
        XCTAssertEqual(dirty, ["foo.swift"], "answered in the caller's spelling")
    }

    func testManyPathsAreAskedInPieces() async throws {
        try repo.write("x", to: "f700.swift")
        let dirty = await git.dirty((0..<900).map { "f\($0).swift" }, in: top)
        XCTAssertEqual(dirty, ["f700.swift"])
    }

    func testAnUnreadableCheckoutIsNilNotClean() async throws {
        try FileManager.default.removeItem(at: repo.root.appendingPathComponent(".git"))
        let broken = await git.dirty(["a.swift"], in: top)
        XCTAssertNil(broken)
        let missing = await git.dirty(["a.swift"], in: top + "/nowhere")
        XCTAssertNil(missing)
    }

    func testAHungGitAnswersNilAtTheDeadline() async {
        let began = Date()
        let dirty = await CheckoutGit(runner: HungRunner()).dirty(["a.swift"], in: top, within: 0.3)
        XCTAssertNil(dirty)
        XCTAssertLessThan(Date().timeIntervalSince(began), 2)
    }

    // MARK: Filters (Git LFS)

    /// A repository whose `.bin` files go through a filter that git must run and that is in `bin`, which
    /// is on no PATH of this process, as git-lfs is for an app started from Finder. `a.bin` is committed,
    /// then edited with no change of size: git can only tell by running the filter.
    private func filtered() throws -> (bin: String, remove: () -> Void) {
        let bin = FileManager.default.temporaryDirectory.appendingPathComponent("lock-filter-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        let tool = bin.appendingPathComponent("fd-test-filter")
        try Data("#!/bin/sh\nexec /bin/cat\n".utf8).write(to: tool)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: tool.path)
        try repo.write("*.bin filter=fdtest -text\n", to: ".gitattributes")
        for path in ["a.bin", "b.txt", "c.txt"] { try repo.write("one", to: path) }
        for key in ["clean", "smudge"] { try repo.git("config", "filter.fdtest.\(key)", tool.path) }
        try repo.git("config", "filter.fdtest.required", "true")
        try repo.commit(".gitattributes", "a.bin", "b.txt", "c.txt")
        for key in ["clean", "smudge"] { try repo.git("config", "filter.fdtest.\(key)", "fd-test-filter") }
        try repo.write("two", to: "a.bin")
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -5000)],
                                              ofItemAtPath: repo.root.appendingPathComponent("a.bin").path)
        return (bin.path, { try? FileManager.default.removeItem(at: bin) })
    }

    func testAFilterOnTheLoginShellsPathIsFound() async throws {
        let filter = try filtered()
        defer { filter.remove() }
        let bare = await CheckoutGit(loginPath: { nil }).dirty(["a.bin", "b.txt"], in: top)
        XCTAssertNil(bare, "without it, git fails: one such file, and nothing asked with it can be read")
        let others = await CheckoutGit(loginPath: { nil }).dirty(["b.txt", "c.txt"], in: top)
        XCTAssertEqual(others, [], "git runs the filter only for the files it is asked about")
        let repaired = await CheckoutGit(loginPath: { filter.bin }).dirty(["a.bin", "b.txt"], in: top)
        XCTAssertEqual(repaired, ["a.bin"])
    }

    /// As the app makes it. The lookup runs a login shell, so a call never waits for one.
    func testTheAppsGitHasTheLoginShellsPath() async throws {
        let runner = EnvironmentRunner()
        _ = await Task.detached { LoginShellPath.resolve() }.value
        let login = (LoginShellPath.resolve() ?? "").split(separator: ":").map(String.init)
        try XCTSkipIf(login.isEmpty, "no login shell")
        let path = "/usr/bin:/bin", before = ProcessInfo.processInfo.environment["PATH"] ?? path
        setenv("PATH", path, 1)
        defer { setenv("PATH", before, 1) }
        _ = await CheckoutGit(runner: runner).topLevel(of: top)
        let used = (runner.path ?? "").split(separator: ":").map(String.init)
        XCTAssertEqual(used.prefix(2), ["/usr/bin", "/bin"], "the app's own comes first")
        XCTAssertEqual(Set(login).subtracting(used), [])
    }

    func testExemptGlobsComeFromGitConfig() async throws {
        let none = await git.exemptGlobs(in: top)
        XCTAssertEqual(none, [])
        try repo.git("config", "--add", "flightdeck.lockExempt", "Generated/**")
        try repo.git("config", "--add", "flightdeck.lockExempt", "*.snap shot")
        let two = await git.exemptGlobs(in: top)
        XCTAssertEqual(two, ["Generated/**", "*.snap shot"])
    }

    // MARK: Paths

    func testAPathIsRelativeHoweverItIsSpelled() throws {
        try repo.write("x", to: "Dir/Foo.swift")
        try repo.write("x", to: "sp ace\nline.swift")
        let link = FileManager.default.temporaryDirectory.appendingPathComponent("lock-link-\(UUID().uuidString)")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: repo.root)
        defer { try? FileManager.default.removeItem(at: link) }
        func relative(_ path: String) -> String? { CheckoutPath.relative(path, to: top) }

        let unresolved = repo.root.path                      // /var/…, not /private/var/…
        XCTAssertFalse(unresolved.hasPrefix("/private/"))
        XCTAssertEqual(relative(unresolved + "/Dir/Foo.swift"), "Dir/Foo.swift")
        XCTAssertEqual(relative(top + "/Dir/Foo.swift"), "Dir/Foo.swift")
        XCTAssertEqual(relative(link.path + "/Dir/Foo.swift"), "Dir/Foo.swift")
        XCTAssertEqual(relative(top + "//Dir/./../Dir/Foo.swift"), "Dir/Foo.swift")
        XCTAssertEqual(relative(unresolved + "/sp ace\nline.swift"), "sp ace\nline.swift")
        // Not there yet: a new file, in a new folder, through a link.
        XCTAssertEqual(relative(link.path + "/Dir/New.swift"), "Dir/New.swift")
        XCTAssertEqual(relative(unresolved + "/new/deep/../New file.swift"), "new/New file.swift")
        if CheckoutPath.ignoresCase(top) {
            XCTAssertEqual(relative(unresolved + "/dir/foo.SWIFT"), "Dir/Foo.swift")
            XCTAssertEqual(relative(unresolved.uppercased() + "/dir/New.swift"), "Dir/New.swift")
        }
        // A link inside the checkout is the file it names: that is what an edit changes.
        try FileManager.default.createSymbolicLink(atPath: top + "/alias.swift", withDestinationPath: "Dir/Foo.swift")
        XCTAssertEqual(relative(top + "/alias.swift"), "Dir/Foo.swift")
    }

    func testAPathOutsideTheCheckoutIsNil() throws {
        try repo.write("x", to: "a.swift")
        try repo.commit("a.swift")
        let sibling = FileManager.default.temporaryDirectory.appendingPathComponent("lock-wt-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: sibling) }
        try repo.git("worktree", "add", "-q", "--detach", sibling.path)
        try repo.git("worktree", "add", "-q", "--detach", repo.root.appendingPathComponent(".worktrees/in").path)
        let nested = repo.root.appendingPathComponent("vendor/lib")
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
        try repo.git("init", "-q", in: nested)
        try FileManager.default.createSymbolicLink(atPath: top + "/out.txt", withDestinationPath: "/etc/hosts")
        func relative(_ path: String) -> String? { CheckoutPath.relative(path, to: top) }

        XCTAssertEqual(relative(top + "/a.swift"), "a.swift")
        XCTAssertNil(relative(sibling.path + "/a.swift"), "another worktree")
        XCTAssertNil(relative(top + "/.worktrees/in/a.swift"), "a worktree inside the checkout")
        XCTAssertNil(relative(top + "/vendor/lib/src/new.c"), "a nested repository")
        XCTAssertEqual(relative(top + "/vendor/new.c"), "vendor/new.c")
        XCTAssertNil(relative(top + "/.git/config"))
        XCTAssertNil(relative(top + "/../elsewhere.swift"))
        XCTAssertNil(relative(top + "-other/a.swift"), "a folder whose name only starts the same")
        XCTAssertNil(relative(top + "/out.txt"), "a link out of the checkout")
        XCTAssertNil(relative(top))
        XCTAssertNil(relative("a.swift"))
        XCTAssertNil(relative(""))
        XCTAssertNil(relative(top + "/a\0.swift"))
    }
}
