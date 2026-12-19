import XCTest
import IntakeKit
import FleetKit

/// The first prompt is typed into a live agent through the same gate a phone prompt uses
/// (`PromptText`), so it must always pass that gate — a description pasted with a carriage return
/// or a ten-thousand-character spec would otherwise be refused and the agent would sit idle.
final class TaskPromptTests: XCTestCase {
    func testTemplateIsTheSpecs() {
        let text = TaskPrompt.text(for: TaskDetail(id: "fd-3x9", title: "Add snapshot tests",
                                                   description: "Cover the parser.",
                                                   acceptance: "- every fixture has a snapshot",
                                                   status: "in_progress", assignee: "BlueLake"))
        XCTAssertEqual(text, """
            Your task is fd-3x9: Add snapshot tests.

            Cover the parser.

            Acceptance criteria:
            - every fixture has a snapshot

            Flight Deck locks each file when you first edit it and frees it when you commit it. If an edit is refused, another agent is in that file: the message says who, and what to do. Commit small and often, and name your files: git commit -m "…" -- <files>.
            When the acceptance criteria hold and your work is committed, run `br close fd-3x9`.
            """ + "\n" + TaskPrompt.waitRules + "\nIf only a person can unblock you, say so in one line that starts with BLOCKED:, then stop.\n" + TaskPrompt.blockerFormRules + "\n" + TaskPrompt.needRules)
    }

    func testPromptDescribesNeedForm() throws {
        let rules = TaskPrompt.needRules
        XCTAssertFalse(rules.contains("\n"), "one paragraph")
        for kind in ["credential", "infra", "access", "outbound", "signoff"] { XCTAssertTrue(rules.contains(kind), kind) }
        XCTAssertFalse(rules.contains("approval"), "approval is the fallback, not something an agent picks")
        XCTAssertTrue(rules.contains("BLOCKED: need <kind>: <what you need>"))
        XCTAssertTrue(rules.contains("Commit the work you have finished before you write a need."))
        XCTAssertTrue(rules.contains("Read `br comments <id>` first: an earlier attempt may have left notes."))
        XCTAssertTrue(rules.contains("plain BLOCKED: question"))
        XCTAssertLessThanOrEqual(rules.split(separator: " ").count, 140)
        XCTAssertTrue(TaskPrompt.blockerFormRules.contains("need form"), "the password line points to the need form")
        // The form the prompt shows parses to a need, line and JSON alike.
        let line = try XCTUnwrap(AgentOutputScan.blockedLines(in: "BLOCKED: need credential: OpenAI test API key").first)
        XCTAssertEqual(NeedSignal.parse(blocked: line), NeedSignal(kind: .credential, what: "OpenAI test API key"))
        let start = try XCTUnwrap(rules.range(of: "{\"need\""))
        let end = try XCTUnwrap(rules.range(of: "}}}", range: start.upperBound..<rules.endIndex))
        let need = BlockerForm.parseNeed(in: "```fd-blocked\n\(rules[start.lowerBound..<end.upperBound])\n```")
        XCTAssertEqual(need?.kind, .infra)
        XCTAssertNotNil(need?.probe)
    }

    func testAnAgentIsToldToSettleAWaitWithTheOtherAgent() throws {
        let rules = TaskPrompt.waitRules
        XCTAssertFalse(rules.contains("\n"), "one paragraph")
        for part in ["no person is needed", "`br show <task id>`", "flightdeck peer ask", "flightdeck peer send", "WAITING: <full task id>:"] {
            XCTAssertTrue(rules.contains(part), part)
        }
        XCTAssertTrue(TaskPrompt.text(for: TaskDetail(id: "a", title: "T", description: String(repeating: "word ", count: 4_000), acceptance: "",
                                                      status: "open", assignee: nil)).contains(rules), "never cut")
    }

    func testThePromptDoesNotNameAgentMail() {
        for body in ["", String(repeating: "word ", count: 4_000)] {
            let text = TaskPrompt.text(for: TaskDetail(id: "fd-1", title: "T", description: body, acceptance: body,
                                                       status: "open", assignee: nil))
            for word in ["Agent Mail", "eserve"] { XCTAssertFalse(text.contains(word), word) }
            XCTAssertTrue(text.contains("name your files: git commit -m \"…\" -- <files>."), "never cut")
            XCTAssertLessThanOrEqual(text.count, TaskPrompt.budget)
        }
    }

    /// Both are rules, so a long task never cuts them.
    func testTheLaneAndTheStackAreNamed() {
        let lane = LaneRef(branch: "fc/history-1a2b3c4d", worktree: "/w/app.fc/history-1a2b3c4d", index: 2)
        let branchRule = "You are working on the branch fc/history-1a2b3c4d in /w/app.fc/history-1a2b3c4d. "
            + "Commit there; never switch branches, and never edit files in another checkout of this project."
        let stackRule = "Before you use the dev-db stack, run `flightdeck lock add stack:dev-db`, and release it when you are done."
        for body in ["Short.", String(repeating: "word ", count: 4_000)] {
            let task = TaskDetail(id: "fd-1", title: "T", description: body, acceptance: body, status: "open", assignee: nil)
            let text = TaskPrompt.text(for: task, lane: lane, stack: "dev-db")
            XCTAssertTrue(text.contains("\n" + branchRule + "\n"), text)
            XCTAssertTrue(text.contains("\n" + stackRule + "\n"), text)
            XCTAssertTrue(text.contains(TaskPrompt.waitRules), "an agent in a lane stops for other work as any other does, and it is never cut")
            XCTAssertLessThanOrEqual(text.count, TaskPrompt.budget)
            XCTAssertNil(PromptText.rejection(for: text))
            let main = TaskPrompt.text(for: task)
            XCTAssertFalse(main.contains("branch fc/"), "an agent in the main checkout has no branch of its own")
            XCTAssertFalse(main.contains("stack"), main)
        }
    }

    private static let everywhere = TaskPrompt.waitRules
        + "\nIf only a person can unblock you, say so in one line that starts with BLOCKED:, then stop.\n" + TaskPrompt.blockerFormRules + "\n" + TaskPrompt.needRules

    private static let locked = """
        Flight Deck locks each file when you first edit it and frees it when you commit it. If an edit is refused, another agent is in that file: the message says who, and what to do. Commit small and often, and name your files: git commit -m "…" -- <files>.
        When the acceptance criteria hold and your work is committed, run `br close fd-1`.
        """ + "\n" + everywhere

    /// Each says what is true where the agent works. In a normal project and in a lane not one byte changes
    /// because the agents of some projects have worktrees.
    func testEachKindOfProjectGetsWhatIsTrueThere() {
        let task = TaskDetail(id: "fd-1", title: "T", description: "", acceptance: "", status: "open", assignee: nil)
        let lane = LaneRef(branch: "fc/a-1", worktree: "/w/app.fc/a-1", index: 1)
        XCTAssertEqual(TaskPrompt.text(for: task), "Your task is fd-1: T.\n\n" + Self.locked)
        let inLane = "Your task is fd-1: T.\n\nYou are working on the branch fc/a-1 in /w/app.fc/a-1. Commit there; never switch branches, "
            + "and never edit files in another checkout of this project.\n\n" + Self.locked
        XCTAssertEqual(TaskPrompt.text(for: task, lane: lane), inLane)
        let spaced = LaneRef(branch: "fc/a-1", worktree: "/w/my app.fc/a-1", index: 1)
        XCTAssertEqual(TaskPrompt.text(for: task, lane: spaced), inLane.replacingOccurrences(of: "/w/app.fc/a-1", with: "\"/w/my app.fc/a-1\""))
        XCTAssertEqual(TaskPrompt.text(for: task, lane: lane, ownWorktrees: true), inLane, "a lane's files are locked, and it lands by itself")
        XCTAssertEqual(TaskPrompt.text(for: task, ownWorktrees: true), """
            Your task is fd-1: T.

            Flight Deck's file locks cover the main checkout only: there, a file is locked when you first edit it and freed when you commit it, and a refused edit says who is in that file and what to do. For work in a worktree of your own, and for how to merge it, follow this project's own instructions. Commit small and often, and name your files: git commit -m "…" -- <files>.
            When the acceptance criteria hold and your work is committed, and merged if those instructions ask for that, run `br close fd-1`.
            """ + "\n" + Self.everywhere)
    }

    func testThePromptBesideOwnWorktreesKeepsItsRulesInTheBudget() {
        let long = String(repeating: "word ", count: 4_000)
        let text = TaskPrompt.text(for: TaskDetail(id: "fd-1", title: "T", description: long, acceptance: long, status: "open", assignee: nil),
                                   stack: "web", ownWorktrees: true)
        XCTAssertLessThanOrEqual(text.count, TaskPrompt.budget)
        XCTAssertNil(PromptText.rejection(for: text))
        XCTAssertTrue(text.contains("follow this project's own instructions"), "never cut")
        XCTAssertTrue(text.hasSuffix(TaskPrompt.needRules))
    }

    func testAWorktreePathWithAControlCharacterPassesThePromptsGate() {
        let lane = LaneRef(branch: "fc/a", worktree: "/w/a\u{1B}pp.fc/a", index: 1)
        let text = TaskPrompt.text(for: TaskDetail(id: "fd-1", title: "T", description: "", acceptance: "",
                                                   status: "open", assignee: nil), lane: lane, stack: "d\u{1B}b\n")
        XCTAssertNil(PromptText.rejection(for: text))
        XCTAssertTrue(text.contains("Before you use the d?b? stack, run `flightdeck lock add stack:d?b?`"), text)
    }

    func testPromptStillWithinBudget() {
        let long = String(repeating: "word ", count: 4_000)
        let text = TaskPrompt.text(for: TaskDetail(id: "fd-1", title: "T", description: long, acceptance: long,
                                                   status: "open", assignee: nil))
        XCTAssertLessThanOrEqual(text.count, TaskPrompt.budget)
        XCTAssertNil(PromptText.rejection(for: text))
        XCTAssertTrue(text.hasSuffix(TaskPrompt.needRules), "the need rules are instructions: never cut")
    }

    /// The card's form (`BlockerForm`) parses exactly the shape the rules show the agent.
    func testTheBlockerRulesExampleParsesAsAForm() throws {
        let rules = TaskPrompt.blockerFormRules
        XCTAssertFalse(rules.contains("\n"), "one paragraph")
        let start = try XCTUnwrap(rules.range(of: "{\"fields\""))
        let end = try XCTUnwrap(rules.range(of: "]}]}"))
        let json = String(rules[start.lowerBound..<end.upperBound])
        let form = try XCTUnwrap(BlockerForm.parse(in: "```fd-blocked\n\(json)\n```"))
        XCTAssertEqual(form.fields, [BlockerField(id: "retention", label: "Audit log retention", kind: .choice,
                                                  options: ["1 year", "7 years"])])
        for kind in ["choice", "multi", "check", "text", "longText"] { XCTAssertTrue(rules.contains(kind), kind) }
        XCTAssertTrue(rules.contains("Never ask for a password, API key or token"))
    }

    func testEmptySectionsAreOmitted() {
        let text = TaskPrompt.text(for: TaskDetail(id: "a", title: "T", description: "  ", acceptance: "",
                                                   status: "open", assignee: nil))
        XCTAssertFalse(text.contains("Acceptance criteria:"))
        XCTAssertTrue(text.hasPrefix("Your task is a: T.\n\nFlight Deck locks each file"))
    }

    func testControlCharactersAreStrippedSoThePromptPassesTheGate() {
        let text = TaskPrompt.text(for: TaskDetail(id: "a", title: "T", description: "line1\r\nline2\u{1B}[0m\u{07}",
                                                   acceptance: "ok\tfine", status: "open", assignee: nil))
        XCTAssertNil(PromptText.rejection(for: text))
        XCTAssertTrue(text.contains("line1\nline2[0m"))
        XCTAssertTrue(text.contains("ok\tfine"))
    }

    func testLongBodiesAreCutToTheBudgetWithAPointer() {
        let long = String(repeating: "word ", count: 4_000)
        let text = TaskPrompt.text(for: TaskDetail(id: "fd-1", title: "T", description: long, acceptance: long,
                                                   status: "open", assignee: nil))
        XCTAssertLessThanOrEqual(text.count, TaskPrompt.budget)
        XCTAssertNil(PromptText.rejection(for: text))
        XCTAssertTrue(text.contains("run `br show fd-1` for the rest"))
        XCTAssertTrue(text.hasSuffix("If only a person can unblock you, say so in one line that starts with BLOCKED:, then stop.\n" + TaskPrompt.blockerFormRules + "\n" + TaskPrompt.needRules))
    }
}
