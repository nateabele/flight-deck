import AppKit
import FleetKit
import IntakeKit
import SwiftUI
import XCTest
@testable import FlightDeck

/// Inline diagrams in the Mac's plan editor: a ```` ```mermaid ```` fence is drawn as a card over its
/// hidden source, as tall as the card once the picture has drawn, and a fence that will not parse
/// keeps its card with Mermaid's message. PNGs (`diagram-*.png`) when `FD_PLANNING_RENDER_DIR` is set.
@MainActor
final class DiagramBlockRenderTests: XCTestCase {
    static let plan = """
    ## Approach

    The server selects a target from the owning node's log-derived move state, computes an inverse from its before and after images, then submits the result through the ordinary commit path.

    **Undo and redo state transitions**

    ```mermaid
    stateDiagram-v2
        state "Unchanged (prior state kept)" as Unchanged
        [*] --> Live: eligible edit or AI turn
        Live --> Checking: undo
        Redoable --> Checking: redo
        Checking --> Blocked: dependency, unreadable basis, or missing snapshot
        Blocked --> Checking: refreshed state permits retry
        Checking --> Held: checked Batch held; no move
        Held --> Checking: accepted; revalidate same target
        Held --> Unchanged: cancelled or refused
        Checking --> Redoable: undo appended; original dots hollow
        Checking --> Live: redo appended; original dots live
        Redoable --> ArchivedLane: own new edit clears redo; hollow dots remain
    ```

    **Undo request and commit message order**

    ```mermaid
    sequenceDiagram
        participant D as Designer
        participant C as Workspace channel
        participant O as Owner and per-member guard
        D->>C: undo or redo with patchId and expectedTarget
        C->>O: check history role; on_owner
        O-->>C: original committed result
        C-->>D: re-read role; filtered reply
    ```

    A broken one keeps its card:

    ```mermaid
    sequenceDiagram
        A->>B: one
        two
    ```

    The architecture diff below lists the planned changes.
    """

    private func editor(_ plan: String, width: CGFloat) -> some View {
        ScrollView {
            PlanTextView(text: .constant(plan), editable: true, onCommit: { _ in }, incoming: nil, onShowIncoming: {})
                .padding(.horizontal, 40)
        }
        .frame(width: width)
    }

    private func overlay(in host: NSView) -> DiagramBlockOverlay? {
        PlanReadableRenderTests.find(PlanNSTextView.self, in: host)?.diagramBlocks
    }

    /// Runs the loop until `done` or `seconds` pass: the pictures are drawn by WebKit, off screen.
    private func wait(_ seconds: TimeInterval, until done: () -> Bool) {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end, !done() { RunLoop.current.run(until: Date().addingTimeInterval(0.1)) }
    }

    private func host(_ plan: String, width: CGFloat = 900, height: CGFloat = 2200, appearance: NSAppearance.Name = .darkAqua)
        -> (NSWindow, NSHostingView<some View>) {
        let window = NSWindow(contentRect: NSRect(x: -10_000, y: -10_000, width: width, height: height), styleMask: [.borderless],
                              backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: appearance)
        let host = NSHostingView(rootView: editor(plan, width: width))
        host.frame = NSRect(x: 0, y: 0, width: width, height: height)
        window.contentView = host
        window.orderFrontRegardless()
        return (window, host)
    }

    func testEachMermaidFenceIsACardOverItsHiddenSourceAsTallAsTheCard() throws {
        let (window, host) = host(Self.plan)
        defer { window.orderOut(nil) }
        wait(2) { overlay(in: host)?.blocks.count == 3 }
        let diagrams = try XCTUnwrap(overlay(in: host))
        XCTAssertEqual(diagrams.blocks.count, 3, "every mermaid fence draws a card")
        let models = diagrams.blocks.values.map { $0.rootView.model }
        wait(30) { models.allSatisfy { $0.card.phase != .drawing } }
        wait(2) { false }
        host.layoutSubtreeIfNeeded()

        let drawn = models.filter { $0.card.phase == .drawn }
        XCTAssertEqual(drawn.count, 2, "the state and sequence diagrams draw, semicolons in labels and all")
        XCTAssertEqual(Set(drawn.map(\.card.diagram.title)), ["State diagram", "Sequence diagram"])
        let broken = try XCTUnwrap(models.first { if case .failed = $0.card.phase { return true }; return false })
        if case .failed(let message) = broken.card.phase { XCTAssertTrue(message.lowercased().contains("parse"), message) }
        for hosting in diagrams.blocks.values {
            let model = hosting.rootView.model
            XCTAssertGreaterThan(model.card.height, 100)
            XCTAssertEqual(hosting.frame.height, model.card.height, accuracy: 1.5, "the band is as tall as the card")
        }
    }

    func testTheCardsRenderInLightAndDark() throws {
        guard let dir = ProcessInfo.processInfo.environment["FD_PLANNING_RENDER_DIR"] else {
            throw XCTSkip("set FD_PLANNING_RENDER_DIR to render the planning PNGs")
        }
        let out = URL(fileURLWithPath: dir)
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        for (appearance, name) in [(NSAppearance.Name.darkAqua, "dark"), (.aqua, "light")] {
            let (window, host) = host(Self.plan, appearance: appearance)
            defer { window.orderOut(nil) }
            wait(2) { overlay(in: host)?.blocks.count == 3 }
            let models = overlay(in: host)?.blocks.values.map { $0.rootView.model } ?? []
            wait(30) { models.allSatisfy { $0.card.phase != .drawing } }
            wait(2) { false }
            host.layoutSubtreeIfNeeded()
            let rep = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: rep)
            try XCTUnwrap(rep.representation(using: .png, properties: [:])).write(to: out.appendingPathComponent("diagram-plan-\(name).png"))
        }
    }

    /// The caret in a fence shows its source to edit, as an arch block's; an empty fence is code.
    func testAnEmptyFenceStaysCode() throws {
        let (window, host) = host("Intro\n\n```mermaid\n\n```\n\nAfter")
        defer { window.orderOut(nil) }
        wait(1.5) { false }
        XCTAssertEqual(try XCTUnwrap(overlay(in: host)).blocks.count, 0)
    }
}
