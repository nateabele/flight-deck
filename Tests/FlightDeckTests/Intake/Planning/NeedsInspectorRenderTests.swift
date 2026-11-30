import AppKit
import IntakeKit
import SwiftUI
import XCTest
@testable import FlightDeck

/// PNGs of the Needs inspector at the column's minimum width (300) and its ideal (440), light and
/// dark: shaping with three needs from a checkpoint's change set (one inferred, one that blocks nothing, only Check again offered) and a released plan with
/// one met and two unmet (one with a failing probe naming an account). Skipped unless
/// `FD_NEEDS_RENDER_DIR` names an output directory; they are `needs-*.png`.
@MainActor
final class NeedsInspectorRenderTests: XCTestCase {
    private func outputDirectory() throws -> URL {
        guard let dir = ProcessInfo.processInfo.environment["FD_NEEDS_RENDER_DIR"] else {
            throw XCTSkip("set FD_NEEDS_RENDER_DIR to render the Needs inspector PNGs")
        }
        let out = URL(fileURLWithPath: dir)
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        return out
    }

    private let titles = NeedsFixtures.titles.merging([
        "fd-7": "Ship the invoice export",
        "fd-9": "Backfill historical invoices",
    ]) { $1 }

    /// Read the way a shaping plan's needs are: a checkpoint's `changeset.json`, decoded, as a task set.
    private func shapingItems() throws -> [NeedItem] {
        let changeSet = try ChangeSet.decode(NeedsFixtures.changeSet().encoded())
        return NeedQueue.items(tasks: TaskSet(changeSet: changeSet, graph: nil), live: nil)
    }

    private func releasedItems() -> [NeedItem] {
        [
            NeedItem(id: "fd-3", opIndex: 0, title: "Production database read access",
                     need: Need(kind: .access, source: .declared, evidence: nil,
                                probe: .command("psql \"$DATABASE_URL\" -c 'select 1' >/dev/null", timeoutSeconds: 20)),
                     isMet: false, closeReason: nil, blocks: ["fd-7", "fd-9"], unclaimedBlocked: 2),
            NeedItem(id: "fd-4", opIndex: 1, title: "Finance approves the refund policy",
                     need: Need(kind: .approval, source: .inferred, evidence: "Refunds above $500 need a second approver."),
                     isMet: false, closeReason: nil, blocks: ["fd-9"], unclaimedBlocked: 1),
            NeedItem(id: "fd-2", opIndex: nil, title: "Mail provider API key",
                     need: Need(kind: .credential, source: .declared, probe: .env("MAIL_API_KEY")),
                     isMet: true, closeReason: "probe passed: work, personal", blocks: ["fd-7"], unclaimedBlocked: 0),
        ]
    }

    private let failing = ProbeOutcome(
        passed: false,
        results: [ProbeAccountResult(account: "work", passed: true, output: ""),
                  ProbeAccountResult(account: "personal", passed: false,
                                     output: "psql: error: connection to server at \"db.internal\" failed: Operation timed out")],
        at: Date().addingTimeInterval(-180))

    private func column(items: [NeedItem], probes: [String: ProbeOutcome] = [:], resolvable: Bool = true, width: CGFloat) -> some View {
        VStack(spacing: 0) {
            InspectorModeHeader(modes: [.notes, .rounds, .task, .needs], mode: .needs,
                                unmetNeeds: NeedQueue.unmetCount(items), select: { _ in })
            Divider()
            ScrollView {
                NeedsInspector(items: items, probes: probes, resolvable: resolvable, taskTitle: { [titles] in titles[$0] ?? $0 }, actions: .inert)
                    .padding(16)
            }
        }
        .frame(width: width)
    }

    private func render(_ name: String, items: [NeedItem], probes: [String: ProbeOutcome] = [:], resolvable: Bool = true) throws {
        let out = try outputDirectory()
        for width in [CGFloat(300), 440] {
            for (appearance, tone) in [(NSAppearance.Name.aqua, "light"), (.darkAqua, "dark")] {
                try PlanningRender.write(column(items: items, probes: probes, resolvable: resolvable, width: width), size: NSSize(width: width, height: 760),
                                         to: out.appendingPathComponent("needs-\(name)-\(Int(width))-\(tone).png"),
                                         appearance: appearance)
            }
        }
    }

    func testRenderShapingNeeds() throws {
        try render("shaping", items: shapingItems(), resolvable: false)
    }

    func testRenderReleasedNeeds() throws {
        try render("released", items: releasedItems(), probes: ["fd-3": failing])
    }

    func testRenderEmpty() throws {
        let out = try outputDirectory()
        try PlanningRender.write(column(items: [], width: 300), size: NSSize(width: 300, height: 240),
                                 to: out.appendingPathComponent("needs-empty-300-dark.png"), appearance: .darkAqua)
    }
}
