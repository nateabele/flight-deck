import AppKit
import IntakeKit
import SwiftUI
import XCTest
@testable import FlightDeck

/// PNGs of a blocked task in the inspector, light and dark: with a form of every kind, and with
/// only the agent's line (a free-text Reply). Skipped unless `FD_PLANNING_RENDER_DIR` names an
/// output directory; they are `blocked-*.png`.
@MainActor
final class BlockedSectionRenderTests: XCTestCase {
    private func outputDirectory() throws -> URL {
        guard let dir = ProcessInfo.processInfo.environment["FD_PLANNING_RENDER_DIR"] else {
            throw XCTSkip("set FD_PLANNING_RENDER_DIR to render the planning PNGs")
        }
        let out = URL(fileURLWithPath: dir)
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        return out
    }

    private func set() -> TaskSet {
        var set = TaskSet(changeSet: ChangeSet(graphObservedAt: Date(timeIntervalSince1970: 0), ops: [
            .createBead(NewBead(tempId: "rpo", title: "Agree recovery-point, acknowledgment, backup-retention, and restore semantics",
                                priority: 0, description: "Record the AWS region and alternate Availability Zone, the RPO per store, and the restore drill.",
                                acceptance: "Every store has an accepted RPO and a tested restore.")),
        ]), graph: nil)
        set.nodes[0].releasedID = "larkos-4jz"
        set.nodes[0].status = .inProgress
        set.nodes[0].holder = "CreamBasin"
        return set.markingAgentBlocked(["larkos-4jz"])
    }

    private let form = BlockerForm(fields: [
        BlockerField(id: "retention", label: "Audit log retention", kind: .choice, options: ["1 year", "7 years", "Indefinite"]),
        BlockerField(id: "stores", label: "Stores that need a 15-minute RPO", kind: .multi, options: ["SQLite state", "S3 artifacts", "Audit log"]),
        BlockerField(id: "lock", label: "Object Lock (compliance mode) is approved for the audit bucket", kind: .check),
        BlockerField(id: "region", label: "Alternate region", kind: .text),
        BlockerField(id: "ack", label: "Acknowledgment-loss policy", kind: .longText),
    ])

    private func inspector(_ blocker: TaskBlocker) -> some View {
        let set = set()
        let context = BlockedTaskContext(blocker: { _ in blocker }, send: { _, _ in nil }, open: { _ in })
        return TaskInspector(set: set, id: set.nodes[0].id, onSelect: { _ in }, blocked: context).padding(16)
    }

    func testRenderABlockedTaskWithAForm() throws {
        let out = try outputDirectory()
        let blocker = TaskBlocker(task: "larkos-4jz", session: UUID(), agentName: "CreamBasin",
                                  summary: "Accepted per-store RPOs and acknowledgment-loss policy are still missing, and audit retention/Object Lock approval is unresolved.",
                                  form: form, since: Date().addingTimeInterval(-2 * 86_400))
        for (appearance, tone) in [(NSAppearance.Name.aqua, "light"), (.darkAqua, "dark")] {
            try PlanningRender.write(inspector(blocker), size: NSSize(width: 400, height: 1000),
                                     to: out.appendingPathComponent("blocked-form-\(tone).png"), appearance: appearance)
        }
    }

    func testRenderABlockedTaskWithOnlyItsLine() throws {
        let out = try outputDirectory()
        let blocker = TaskBlocker(task: "larkos-4jz", session: UUID(), agentName: "PinkPelican",
                                  summary: "Live acceptance requires LARKOS_TEST_OPENAI_API_KEY.", form: nil, since: nil)
        try PlanningRender.write(inspector(blocker), size: NSSize(width: 400, height: 560),
                                 to: out.appendingPathComponent("blocked-reply-dark.png"), appearance: .darkAqua)
    }

    func testRenderTheBoardCard() throws {
        let out = try outputDirectory()
        try PlanningRender.write(TaskViews(set: set(), mode: .board, focus: TaskFocusModel()).frame(width: 900, height: 360),
                                 size: NSSize(width: 900, height: 360), to: out.appendingPathComponent("blocked-board-dark.png"),
                                 appearance: .darkAqua)
        try PlanningRender.write(TaskViews(set: set(), mode: .graph, focus: TaskFocusModel()).frame(width: 900, height: 360),
                                 size: NSSize(width: 900, height: 360), to: out.appendingPathComponent("blocked-graph-light.png"),
                                 appearance: .aqua)
    }
}
