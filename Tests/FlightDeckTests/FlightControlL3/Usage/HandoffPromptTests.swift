import FleetKit
import XCTest
import IntakeKit
@testable import FlightDeck

/// The hand-off prompt is the only thing the new agent knows about the old one, and the planner
/// decides when there is a hand-off at all. These pin the spec's wording line by line (§5.5),
/// the missing-transcript fallback (§7), and that only a quota crossing — never a full local
/// pool or a renamed account — produces a request.
final class HandoffPromptTests: XCTestCase {
    private let task = TaskRef(id: "fd-3x9", project: URL(fileURLWithPath: "/p/proj"))
    private let block = ExecutionBlock(kind: "tests", agent: .claude, model: "opus", pool: "claude-default",
                                       source: AssignmentSource(by: .rule, reason: "r", at: Date(timeIntervalSince1970: 0)))

    private func request(transcript: TranscriptPointer?, files: [String]) -> HandoffRequest {
        HandoffRequest(task: task, block: block, oldAgent: "BlueLake", oldSession: SessionRef(id: UUID(), agentName: "BlueLake"),
                       transcript: transcript, reservedFiles: files, fromAccount: UsageRefs.work)
    }

    func testRendersEverySpecLineForAPathPointer() {
        let p = TranscriptPointer(locator: .path("/Users/n/.claude/projects/-p-proj/abc.jsonl"), format: "JSONL",
                                  howToRead: "Read the last 200 lines first.")
        XCTAssertEqual(HandoffPrompt.render(request(transcript: p, files: ["Sources/A.swift", "Sources/B.swift"])), """
        You are continuing task fd-3x9, started by BlueLake, which stopped because its account reached its usage limit.
        Its transcript is at /Users/n/.claude/projects/-p-proj/abc.jsonl (JSONL). Read it to understand what was done and decided.
        Read the last 200 lines first.
        Run `git status` and `git diff` before changing anything. The work may be half done.
        Flight Deck moved its file locks to you. These files may hold uncommitted work: Sources/A.swift, Sources/B.swift.
        Then finish the task as described in `br show fd-3x9`.
        """)
    }

    func testACommandPointerSaysToRunIt() {
        let p = TranscriptPointer(locator: .command("opencode export ses_1"), format: "OpenCode session export, JSON", howToRead: "Read the messages array.")
        let text = HandoffPrompt.render(request(transcript: p, files: ["a"]))
        XCTAssertTrue(text.contains("Its transcript is available from `opencode export ses_1` (OpenCode session export, JSON). Read it to understand what was done and decided."))
    }

    func testHowToReadIsOmittedWhenEmpty() {
        let p = TranscriptPointer(locator: .path("/t.jsonl"), format: "JSONL", howToRead: "")
        let text = HandoffPrompt.render(request(transcript: p, files: ["a"]))
        XCTAssertTrue(text.contains("Its transcript is at /t.jsonl (JSONL). Read it to understand what was done and decided."))
        let lines = text.split(separator: "\n")
        XCTAssertFalse(text.contains("\n\n"), "no blank line from omitted howToRead")
    }

    func testAMissingTranscriptLeansOnGitAndTheTaskNotes() {
        let text = HandoffPrompt.render(request(transcript: nil, files: ["a"]))
        XCTAssertTrue(text.contains("Its transcript is not available. Lean on `git diff` and the task's notes in `br show fd-3x9` to understand what was done and decided."))
        XCTAssertFalse(text.contains("Its transcript is at"))
    }

    func testNoLocksSaysNothingOfThem() {
        let text = HandoffPrompt.render(request(transcript: nil, files: []))
        XCTAssertTrue(text.hasSuffix("""
        Run `git status` and `git diff` before changing anything. The work may be half done.
        Then finish the task as described in `br show fd-3x9`.
        """), text)
    }

    /// The work is in the branch's checkout. Looked for in the main one, it seems lost, and is done again there.
    func testABranchsHandoffNamesItsCheckout() {
        var r = request(transcript: nil, files: [])
        XCTAssertEqual(r.task.checkout.path, "/p/proj")
        r.task.lane = LaneRef(branch: "fc/history-1a2b3c4d", worktree: "/p/proj.fc/history-1a2b3c4d", index: 1)
        XCTAssertEqual(r.task.checkout.path, "/p/proj.fc/history-1a2b3c4d")
        let text = HandoffPrompt.render(r)
        XCTAssertTrue(text.hasSuffix("""
        You are working on the branch fc/history-1a2b3c4d in /p/proj.fc/history-1a2b3c4d. Commit there; never switch branches, and never edit files in another checkout of this project.
        Run `git status` and `git diff` in /p/proj.fc/history-1a2b3c4d before changing anything. The work may be half done.
        Then finish the task as described in `br show fd-3x9`.
        """), text)
    }

    func testNoPromptNamesAgentMail() {
        for files in [[], ["a.swift"]] {
            let text = HandoffPrompt.render(request(transcript: nil, files: files))
            for word in ["Agent Mail", "eserv"] { XCTAssertFalse(text.contains(word), text) }
        }
    }

    /// Every edit takes a lock, so the list can be long, and a prompt has a limit
    /// (`PromptText.maxCharacters`): past it no hand-off would ever start.
    func testALongListIsCut() {
        let files = (1...300).map { "Sources/Some/Long/Folder/Name/File\($0).swift" }
        let text = HandoffPrompt.render(request(transcript: nil, files: files))
        XCTAssertNil(PromptText.rejection(for: text))
        XCTAssertTrue(text.contains("File20.swift and 280 more."), text)
        XCTAssertFalse(text.contains("File21.swift"))
    }

    func testAFileNameWithALineBreakPassesThePromptsGate() {
        let text = HandoffPrompt.render(request(transcript: nil, files: ["a\u{1B}\nb.swift"]))
        XCTAssertNil(PromptText.rejection(for: text))
        XCTAssertTrue(text.contains("a??b.swift."), text)
    }

    /// There the main checkout may show nothing of the old agent's work.
    func testBesideOwnWorktreesTheNewAgentLooksThereToo() {
        func text(_ folders: [String]?, lane: LaneRef? = nil) -> String {
            var r = request(transcript: nil, files: [])
            r.task.lane = lane
            return HandoffPrompt.render(r, ownWorktrees: folders)
        }
        func line(_ folders: [String]) -> String { text(folders).components(separatedBy: "\n")[2] }
        let rest = " is for this task, then run `git status` and `git diff` there and in the main checkout before changing anything. The work may be half done."
        XCTAssertEqual(line(["/w/app/.worktrees/fd-3x9"]), "BlueLake's work may be in a worktree of its own: /w/app/.worktrees/fd-3x9. Check that it" + rest)
        XCTAssertEqual(line(["/w/a b", "/w/b\u{1B}"]), "BlueLake's work may be in one of these worktrees: \"/w/a b\", /w/b?. Check which one" + rest)
        XCTAssertEqual(line(["/w/a", "/w/b", "/w/c", "/w/d", "/w/e"]), "BlueLake's work may be in one of these worktrees: /w/a, /w/b, /w/c and 2 more. Check which one" + rest,
                       "no prompt that is too long to type")
        XCTAssertEqual(line([]), "BlueLake's work may be in a worktree of its own, and `git worktree list` shows where. Check that it" + rest)
        // Everywhere else not one byte changes: the first test in this class pins the whole text.
        XCTAssertEqual(text(nil), HandoffPrompt.render(request(transcript: nil, files: [])))
        let lane = LaneRef(branch: "fc/a-1", worktree: "/p/proj.fc/a-1", index: 1)
        XCTAssertEqual(text(["/w/a"], lane: lane), text(nil, lane: lane), "a lane's work is on its branch")
        XCTAssertTrue(text(nil, lane: lane).contains("Run `git status` and `git diff` in /p/proj.fc/a-1 before"))
        let spaced = LaneRef(branch: "fc/a-1", worktree: "/p/my proj.fc/a-1", index: 1)
        XCTAssertTrue(text(nil, lane: spaced).contains("Run `git status` and `git diff` in \"/p/my proj.fc/a-1\" before"), text(nil, lane: spaced))
    }

    private func snapshot(lease: AccountLease?, task: TaskRef? = TaskRef(id: "fd-3x9", project: URL(fileURLWithPath: "/p/proj"))) -> SwarmAgentSnapshot {
        SwarmAgentSnapshot(session: SessionRef(id: UUID(), agentName: "BlueLake"), agentName: "BlueLake", block: block, lease: lease, task: task)
    }

    private func planner(_ reader: CapacityReader, files: [String] = ["Sources/A.swift"]) -> LedgerHandoffPlanner {
        let pointer = TranscriptPointer(locator: .path("/t.jsonl"), format: "JSONL", howToRead: "tail")
        return LedgerHandoffPlanner(reader: reader, transcript: { _ in pointer }, reservedFiles: { _ in files })
    }

    func testRequestOnlyWhenTheLeasedAccountIsOverHard() {
        let reader = FakeCapacityReader()
        let lease = AccountLease(pool: "claude-default", account: UsageRefs.work)
        reader.byPool["claude-default"] = [AccountHeadroom(account: UsageRefs.work, worstUtilization: 0.9, state: .overSoft, resetsAt: nil)]
        XCTAssertNil(planner(reader).request(for: snapshot(lease: lease)), "over soft takes no new work but keeps what it has")
        reader.byPool["claude-default"] = [AccountHeadroom(account: UsageRefs.work, worstUtilization: 0.97, state: .overHard, resetsAt: nil)]
        let r = planner(reader).request(for: snapshot(lease: lease))
        XCTAssertEqual(r?.fromAccount, UsageRefs.work)
        XCTAssertEqual(r?.reservedFiles, ["Sources/A.swift"])
        XCTAssertEqual(r?.transcript?.locator, .path("/t.jsonl"))
        XCTAssertEqual(r?.oldAgent, "BlueLake")
    }

    func testARenamedAccountStillMatchesItsLease() {
        let reader = FakeCapacityReader()
        var renamed = UsageRefs.work; renamed.label = "Work (renamed)"
        reader.byPool["claude-default"] = [AccountHeadroom(account: renamed, worstUtilization: 1, state: .overHard, resetsAt: nil)]
        XCTAssertNotNil(planner(reader).request(for: snapshot(lease: AccountLease(pool: "claude-default", account: UsageRefs.work))),
                        "matching on the label would strand an agent on an exhausted account after a rename")
    }

    func testNoRequestWithoutALeaseATaskOrForALocalSlot() {
        let reader = FakeCapacityReader()
        let slot = AccountRef(agent: .gemini, id: nil, label: "Ollama")
        reader.byPool["ollama"] = [AccountHeadroom(account: slot, worstUtilization: 1, state: .overHard, resetsAt: nil)]
        XCTAssertNil(planner(reader).request(for: snapshot(lease: AccountLease(pool: "ollama", account: slot))),
                     "a full local pool is concurrency, not quota: nothing to hand off")
        XCTAssertNil(planner(reader).request(for: snapshot(lease: nil)))
        reader.byPool["claude-default"] = [AccountHeadroom(account: UsageRefs.work, worstUtilization: 1, state: .overHard, resetsAt: nil)]
        XCTAssertNil(planner(reader).request(for: snapshot(lease: AccountLease(pool: "claude-default", account: UsageRefs.work), task: nil)))
    }

    /// The agent before it was told, and the new one knows nothing of that.
    func testTheNewAgentIsToldOfTheSharedStack() {
        let rule = "Before you use the web stack, run `flightdeck lock add stack:web`, and release it when you are done."
        XCTAssertTrue(HandoffPrompt.render(request(transcript: nil, files: []), stack: "web").contains(rule))
        XCTAssertFalse(HandoffPrompt.render(request(transcript: nil, files: [])).contains("stack"))
    }
}
