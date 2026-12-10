import AppKit
import FleetKit
import SwiftUI
import XCTest
@testable import FlightDeck

/// Renders the sidebar with intake groups offscreen to PNGs for design review — skipped by default.
/// Set `FD_SIDEBAR_RENDER_DIR` to an output directory to run it. The parked-`NSHostingView` +
/// `layer.render(in:)` technique of `ProjectViewRenderTests` (screencapture is denied here).
@MainActor
final class IntakeGroupSidebarRenderTests: XCTestCase {
    func testRenderIntakeGroups() throws {
        guard let dir = ProcessInfo.processInfo.environment["FD_SIDEBAR_RENDER_DIR"] else {
            throw XCTSkip("set FD_SIDEBAR_RENDER_DIR to render the intake-group sidebar PNGs")
        }
        let out = URL(fileURLWithPath: dir)
        let store = SessionStore(provider: nil, persistence: SessionPersistenceTests.FakePersistence())
        store.intakeCollapseDefaults = nil
        let project = URL(fileURLWithPath: "/w/flight-deck", isDirectory: true)
        let titles = ["sidebar-intake-groups", "phone-disclosure-row", "intake-ui-state", "fc-locks-hooks",
                      "lease-reclaim", "Task Sessions", "release swap", "scrub unpushed"]
        var ids: [UUID] = []
        for title in titles {
            let session = store.newSession(in: project)
            store.rename(session.id, to: title)
            ids.append(session.id)
        }
        let executing = UUID(), blocked = UUID()
        store.intakeGroupsOverride = { _ in
            [.init(intake: executing, sessions: Array(ids[0...2])), .init(intake: blocked, sessions: Array(ids[3...4]))]
        }
        var a = WireIntakeSummary(id: executing, title: "Task sessions under intakes", state: "released",
                                  needsAttention: false, createdAt: Date())
        a.execution = "executing"
        var b = WireIntakeSummary(id: blocked, title: "FC parallel intakes, phase 2", state: "released",
                                  needsAttention: true, createdAt: Date())
        b.execution = "blocked"
        store.intakeSummaryOverrides = [executing: a, blocked: b]
        store.applyRegistryForTesting([
            ids[0]: SessionStatus(activity: .busy), ids[1]: SessionStatus(activity: .busy),
            ids[2]: SessionStatus(activity: .waiting), ids[3]: SessionStatus(activity: .busy),
            ids[4]: SessionStatus(activity: .idle), ids[5]: SessionStatus(activity: .busy),
        ])
        store.selectedSessionID = ids[5]

        try render(SessionSidebar(store: store), appearance: .darkAqua, to: out.appendingPathComponent("sidebar-open.png"))
        store.storeCollapsedIntakes([blocked])
        try render(SessionSidebar(store: store), appearance: .darkAqua, to: out.appendingPathComponent("sidebar-one-closed.png"))
        store.selectedSessionID = ids[3]
        try render(SessionSidebar(store: store), appearance: .aqua, to: out.appendingPathComponent("sidebar-light-selection-in-closed.png"))
        // The project's view is up with an intake selected: its row draws the selection, not the header.
        let repo = try XCTUnwrap(store.repos.first)
        store.selectProject(repo.id)
        store.intakeListSelectionOverrides = [repo.id: executing]
        try render(SessionSidebar(store: store), appearance: .darkAqua, to: out.appendingPathComponent("sidebar-intake-selected.png"))
        store.intakeListSelectionOverrides = [repo.id: UUID()]
        try render(SessionSidebar(store: store), appearance: .darkAqua, to: out.appendingPathComponent("sidebar-intake-without-row.png"))
    }

    private func render(_ view: some View, appearance: NSAppearance.Name, to url: URL) throws {
        let size = NSSize(width: 300, height: 420)
        let root = view.frame(width: size.width, height: size.height, alignment: .topLeading)
            .background(Color(nsColor: .windowBackgroundColor))
            .environment(\.controlActiveState, .key)
        let host = NSHostingView(rootView: root)
        host.frame = NSRect(origin: .zero, size: size)
        let window = NSWindow(contentRect: NSRect(x: -10_000, y: -10_000, width: size.width, height: size.height),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: appearance)
        window.contentView = host
        window.orderFrontRegardless()
        host.layoutSubtreeIfNeeded()
        RunLoop.current.run(until: Date().addingTimeInterval(0.4))
        host.layoutSubtreeIfNeeded()

        let scale: CGFloat = 2
        let rep = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size.width * scale),
                                                 pixelsHigh: Int(size.height * scale), bitsPerSample: 8, samplesPerPixel: 4,
                                                 hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                                                 bytesPerRow: 0, bitsPerPixel: 0))
        let context = try XCTUnwrap(NSGraphicsContext(bitmapImageRep: rep)).cgContext
        context.translateBy(x: 0, y: size.height * scale)
        context.scaleBy(x: scale, y: -scale)
        try XCTUnwrap(host.layer).render(in: context)
        window.orderOut(nil)
        try XCTUnwrap(rep.representation(using: .png, properties: [:])).write(to: url)
    }
}
