import XCTest
import IntakeKit

/// The rule that says whether a project's agents already use worktrees of their own. When in doubt it says no.
final class OwnWorktreesTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private let tasks: Set = ["fd-3x9", "fd-7ab", "fd-7ab.1", "fd-c2"]

    private func list(_ blocks: [[String]]) -> Data { Data(blocks.map { $0.map { $0 + "\0" }.joined() + "\0" }.joined().utf8) }
    private func entry(_ folder: String, _ branch: String? = nil, _ commit: String = "c") -> OwnWorktrees.Entry { .init(folder: folder, branch: branch, commit: commit) }
    private func isDetected(_ entries: OwnWorktrees.Entry...) -> Bool { OwnWorktrees.isDetected(entries, tasks: tasks) }

    func testTheMainCheckoutAndFlightDecksOwnAreLeftOut() {
        let found = OwnWorktrees.entries(list([
            ["worktree /w/fd-3x9", "HEAD aaa", "branch refs/heads/task/fd-7ab"],
            ["worktree /w/app/.worktrees/fd-3x9", "HEAD bbb", "branch refs/heads/task/fd-3x9"],
            ["worktree /w/app.fc/fix-fd-7ab-1a2b3c4d", "HEAD ccc", "branch refs/heads/fc/fix-fd-7ab-1a2b3c4d"],
            ["worktree /w/app.fc/_landing", "HEAD ddd", "detached"],
            ["worktree /w/new\nline", "HEAD eee", "detached", "locked by fd", "prunable gone"],
            ["worktree /w/unborn", "HEAD 0000000000000000000000000000000000000000", "branch refs/heads/x"],
        ]))
        XCTAssertEqual(found, [entry("/w/app/.worktrees/fd-3x9", "task/fd-3x9", "bbb"), entry("/w/new\nline", nil, "eee")])
        XCTAssertEqual(OwnWorktrees.entries(Data()), [])
        XCTAssertEqual(OwnWorktrees.entries(list([["worktree /w/app.git", "bare"]])), [])
    }

    func testOnlyThoseUsedInTheLastWeekCount() {
        let entries = [entry("/a", nil, "a"), entry("/b", nil, "b"), entry("/c", nil, "c"), entry("/d", nil, "a")]
        func line(_ days: Double, _ commit: String) -> String { "\(Int(now.timeIntervalSince1970 - days * 86_400)) \(commit)\n" }
        let used = OwnWorktrees.used(entries, times: Data((line(6.9, "a") + line(7.1, "b") + "nonsense\n").utf8), now: now)
        XCTAssertEqual(used.map(\.folder), ["/a", "/d"], "git did not know the third")
    }

    func testTwoThatNameDifferentTasksAreEnough() {
        XCTAssertTrue(isDetected(entry("/w/fd-3x9"), entry("/w/x", "task/fd-7ab")), "the folder or the branch")
        XCTAssertTrue(isDetected(entry("/w/app-FD-3X9-fix"), entry("/w/x", "me/fd-c2_again")))
        XCTAssertFalse(isDetected(entry("/w/fd-3x9", "task/fd-3x9")), "somebody moved one task out of the way")
        XCTAssertFalse(isDetected(entry("/w/fd-3x9"), entry("/w/fd-3x9-again")), "the same task")
        XCTAssertFalse(isDetected())
    }

    func testATaskIsNamedOnlyByItsWholeId() {
        XCTAssertFalse(isDetected(entry("/w/afd-3x9"), entry("/w/fd-7abc"), entry("/w/fd-c21")), "part of another word")
        XCTAssertFalse(isDetected(entry("/w/3x9"), entry("/w/c2")), "an id without its prefix is any word")
        XCTAssertFalse(isDetected(entry("/fd-3x9/one"), entry("/fd-7ab/two")), "a folder around it names nothing")
        XCTAssertFalse(isDetected(entry("/w/fd-7ab.1"), entry("/w/x", "fd-7ab.1")), "the part of a task, and not the task too")
        XCTAssertTrue(isDetected(entry("/w/fd-7ab.1"), entry("/w/fd-7ab")))
        XCTAssertFalse(OwnWorktrees.isDetected([entry("/w/a"), entry("/w/b")], tasks: [""]), "an empty id is in every name")
    }

    /// The likeliest first: an agent looks there.
    func testTheFolderWithExactlyTheTasksNameComesFirst() {
        let entries = [entry("/w/review-fd-3x9"), entry("/w/new", "fd-3x9-again"), entry("/w/fd-3x9"), entry("/w/x", "task/fd-3x9")]
        XCTAssertEqual(OwnWorktrees.folders(of: "fd-3x9", in: entries, tasks: tasks), ["/w/fd-3x9", "/w/x", "/w/review-fd-3x9", "/w/new"])
    }

    func testANameWithTwoTasksIsOfTheFirst() {
        let entries = [entry("/w/fd-3x9-after-fd-c2"), entry("/w/x", "fd-c2-before-fd-7ab")]
        XCTAssertEqual(OwnWorktrees.folders(of: "fd-c2", in: entries, tasks: tasks), ["/w/x"])
        XCTAssertEqual(OwnWorktrees.folders(of: "fd-7ab", in: entries, tasks: tasks), [])
        XCTAssertEqual(OwnWorktrees.folders(of: "fd-3x9", in: entries, tasks: []), ["/w/fd-3x9-after-fd-c2"], "the store could not be read")
        XCTAssertTrue(isDetected(entry("/w/fd-3x9-after-fd-c2"), entry("/w/fd-c2")))
        XCTAssertFalse(isDetected(entry("/w/fd-c2"), entry("/w/fd-c2-then-fd-7ab.1")), "the longer id does not win over the first")
    }

    func testTheNewestComeFirst() {
        let entries = [entry("/a", nil, "a"), entry("/b", nil, "b"), entry("/c", nil, "c"), entry("/d", nil, "b")]
        let times = Data("100 a\n300 b\n".utf8)
        XCTAssertEqual(OwnWorktrees.newestFirst(entries, times: times).map(\.folder), ["/b", "/d", "/a", "/c"])
    }

    func testTheFoldersOfATask() {
        let entries = [entry("/w/fd-3x9"), entry("/w/x", "task/fd-3x9"), entry("/w/lt-3x9"), entry("/w/fd-3x9.2"), entry("/w/fd-7ab")]
        XCTAssertEqual(OwnWorktrees.folders(of: "fd-3x9", in: entries), ["/w/fd-3x9", "/w/x"])
        XCTAssertEqual(OwnWorktrees.folders(of: "", in: entries), [])
    }

    func testTheTasksAreReadFromTheStoresFile() {
        let file = """
            {"id":"fd-3x9","title":"A \\"id\\":\\"x\\"","status":"closed"}

            {"title":"no id"}
            {"id":"fd-7ab","status":"open","comments":[{"id":4}]}
            {"id":"fd-c2","sta
            """
        XCTAssertEqual(OwnWorktrees.tasks(Data(file.utf8)), ["fd-3x9", "fd-7ab"], "the last line is being written")
    }
}
