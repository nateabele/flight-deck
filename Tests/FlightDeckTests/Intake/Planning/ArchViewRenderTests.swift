import AppKit
import FleetKit
import IntakeKit
import SwiftUI
import XCTest
@testable import FlightDeck

/// The plan architecture viewer on the Mac (plan architecture view, spec §3, §4): the colours it
/// resolves, the block laid over its hidden source in the plan editor (its height following the
/// rows), and PNGs to look at against the approved mockup, light and dark: the block inline in a
/// plan, the inspector scoped to a task, a filter with highlights and the "Nothing matches" state.
/// The PNGs are skipped unless `FD_PLANNING_RENDER_DIR` names an output directory; they are
/// `arch-*.png`.
@MainActor
final class ArchViewRenderTests: XCTestCase {
    static let block = """
    * packages/server
      + src/resources/module/paginator.mts
        + const PAGINATION_TYPES: readonly ["offset", "cursor", "page"]
        + type PaginationType = (typeof PAGINATION_TYPES)[number]
        + interface PaginationMetadata
          + total?: number
          + cursor?: string
          + nextPage?: number
        + func parse(raw: Record<string, unknown>) → PaginationConfig | null
          + z.object().safeParse()
        + func execute({ config, params, run, page?, paginate? }) → Promise<unknown>
          + run() — the caller's fetch of one page; tracking runs inside it
      * src/resources/module/defaults.mts
        * interface MergedDefaults
          + pagination?: PaginationConfig
          * timeout: number → Duration
      * src/resources/module/cache.mts
        * func resolveActionConfig(action, scopes)
          calls:
            * Defaults.merge(["http"] → ["http", "pagination"])
        * func executeAction(resourceAction, params, options?)
          params:
            + options?: ExecuteOptions
            * params: Params → Params & PageParams — @page and @paginate are taken out before the Zod parse
            - legacy: boolean
          returns: Promise<unknown> → Promise<PageResult>
          calls:
            resourceAction.paramsType.parse()
            + Paginator.parse()
            + Paginator.execute() — wraps trackAPICall, handler and extractResponseJSON
            - Legacy.paginate()
        * class ResourceCache
          + pageSize: number
          * method invalidate(key)
            params:
              + scope?: CacheScope
          - method flushAll() — callers use invalidate(key, "all")
          > method get → read
      - src/resources/module/legacy-paginate.mts
        - func paginate(action, params, max)
      > src/http/retry.mts → src/net/retry.mts
    * packages/sdk
      * src/client.mts
        * method Client.list(resource, params)
          params:
            + page?: number
          calls:
            + Pagination.envelope()
    """

    static let plan = """
    ## 3. Approach

    Pagination becomes a property of an action's config, merged like `http` defaults. A new `Paginator` module owns parsing and the page loop. `executeAction` hands it a `run` callback that fetches one page, so the tracking and response handling that already exist run once per page without change.

    ### 3.1 Architectural impact

    ```fd-arch
    \(block)
    ```

    What the plan changes, by package and module. Calls are listed only where they leave their module.

    The legacy `paginate` helper is deleted in the same task that switches its two callers. Nothing outside `packages/server` calls it.

    ### 3.2 Risks

    A cursor API that returns an empty page before the end would stop the loop early.
    """

    static let executeKey = "packages/server/src/resources/module/cache.mts#executeAction"

    private func chip(_ id: String) -> ArchTaskChip { ArchTaskChip(taskID: id, label: id) }

    private var chips: [String: [ArchTaskChip]] {
        ["packages/server/src/resources/module/paginator.mts": [chip("T-2")],
         "packages/server/src/resources/module/defaults.mts#MergedDefaults": [chip("T-3")],
         "packages/server/src/resources/module/cache.mts#resolveActionConfig": [chip("T-3")],
         Self.executeKey: [chip("T-4"), chip("T-6")],
         "packages/server/src/resources/module/cache.mts#ResourceCache": [chip("T-5")],
         "packages/server/src/resources/module/legacy-paginate.mts": [chip("T-6")],
         "packages/sdk/src/client.mts#Client.list": [chip("T-7")]]
    }

    private func outputDirectory() throws -> URL {
        guard let dir = ProcessInfo.processInfo.environment["FD_PLANNING_RENDER_DIR"] else {
            throw XCTSkip("set FD_PLANNING_RENDER_DIR to render the planning PNGs")
        }
        let out = URL(fileURLWithPath: dir)
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        return out
    }

    private static let appearances: [(NSAppearance.Name, String)] = [(.aqua, "light"), (.darkAqua, "dark")]

    // MARK: - Colours

    private func resolved(_ color: Color, dark: Bool) -> ArchTone.HSBA {
        var out = ArchTone.HSBA(hue: 0, saturation: 0, brightness: 0, alpha: 0)
        NSAppearance(named: dark ? .darkAqua : .aqua)!.performAsCurrentDrawingAppearance {
            let c = NSColor(color).usingColorSpace(.sRGB)!
            var h: CGFloat = 0, s: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
            c.getHue(&h, saturation: &s, brightness: &b, alpha: &a)
            out = ArchTone.HSBA(hue: h, saturation: s, brightness: b, alpha: a)
        }
        return out
    }

    private func system(_ color: NSColor, dark: Bool) -> ArchTone.HSBA {
        var out = ArchTone.HSBA(hue: 0, saturation: 0, brightness: 0, alpha: 0)
        NSAppearance(named: dark ? .darkAqua : .aqua)!.performAsCurrentDrawingAppearance {
            let c = color.usingColorSpace(.sRGB)!
            var h: CGFloat = 0, s: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
            c.getHue(&h, saturation: &s, brightness: &b, alpha: &a)
            out = ArchTone.HSBA(hue: h, saturation: s, brightness: b, alpha: a)
        }
        return out
    }

    /// Added and removed are the system green and red, brightness and saturation each times 0.9,
    /// resolved for the appearance they are drawn in.
    func testAddedAndRemovedAreTheSystemColoursAtNinetyPercentInLightAndDark() {
        for dark in [false, true] {
            for (palette, base) in [(ArchPalette.added, NSColor.systemGreen), (ArchPalette.removed, NSColor.systemRed)] {
                let want = system(base, dark: dark)
                let got = resolved(palette, dark: dark)
                XCTAssertEqual(got.hue, want.hue, accuracy: 0.003, "hue, dark \(dark)")
                XCTAssertEqual(got.saturation, want.saturation * 0.9, accuracy: 0.004, "saturation, dark \(dark)")
                XCTAssertEqual(got.brightness, want.brightness * 0.9, accuracy: 0.004, "brightness, dark \(dark)")
            }
        }
        // The system colour is itself different in the two appearances, so the dynamic colour follows it.
        XCTAssertNotEqual(resolved(ArchPalette.added, dark: false).brightness, resolved(ArchPalette.added, dark: true).brightness)
    }

    func testTheSoftenedColourIsTheResolvedSystemColourTimesNinetyPercent() {
        for dark in [false, true] {
            let want = system(.systemGreen, dark: dark)
            let got = ArchPalette.softened(.green, dark: dark)
            XCTAssertEqual(got.brightness, want.brightness * 0.9, accuracy: 0.004)
            XCTAssertEqual(got.saturation, want.saturation * 0.9, accuracy: 0.004)
        }
    }

    // MARK: - In the plan editor

    private func editor(chips: [String: [ArchTaskChip]] = [:], onSelect: ((String) -> Void)? = nil, width: CGFloat = 900,
                        plan: String = ArchViewRenderTests.plan) -> some View {
        ScrollView {
            PlanTextView(text: .constant(plan), editable: true, onCommit: { _ in }, incoming: nil, onShowIncoming: {})
                .architecture(chips: chips, onSelect: onSelect)
                .padding(.horizontal, 40)
        }
        .frame(width: width)
    }

    private func overlay(in host: NSView) -> ArchBlockOverlay? {
        PlanReadableRenderTests.find(PlanNSTextView.self, in: host)?.archBlocks
    }

    /// The viewer is laid over the block's hidden source, and as tall as that source's lines.
    func testTheBlockIsDrawnOverItsHiddenSourceAndItsHeightFollowsTheRows() throws {
        let window = NSWindow(contentRect: NSRect(x: -10_000, y: -10_000, width: 900, height: 1200), styleMask: [.borderless],
                              backing: .buffered, defer: false)
        let host = NSHostingView(rootView: editor())
        host.frame = NSRect(x: 0, y: 0, width: 900, height: 1200)
        window.contentView = host
        window.orderFrontRegardless()
        RunLoop.current.run(until: Date().addingTimeInterval(1.5))
        host.layoutSubtreeIfNeeded()

        let arch = try XCTUnwrap(overlay(in: host))
        let hosting = try XCTUnwrap(arch.blocks.values.first, "an fd-arch fence draws the viewer")
        XCTAssertEqual(arch.blocks.count, 1)
        let model = hosting.rootView.model
        XCTAssertGreaterThan(model.height, 100, "the viewer reported its height")
        XCTAssertEqual(hosting.frame.height, model.height, accuracy: 1.5, "the band is as tall as the viewer")
        let before = model.height

        model.state.expandAll()
        RunLoop.current.run(until: Date().addingTimeInterval(1))
        host.layoutSubtreeIfNeeded()
        XCTAssertGreaterThan(model.height, before + 100, "expanding opens rows")
        XCTAssertEqual(try XCTUnwrap(arch.blocks.values.first).frame.height, model.height, accuracy: 1.5, "the hidden lines grew with it")

        model.state.query = "websocket"
        RunLoop.current.run(until: Date().addingTimeInterval(1))
        host.layoutSubtreeIfNeeded()
        XCTAssertLessThan(model.height, before, "no match leaves the short empty state")
        XCTAssertEqual(try XCTUnwrap(arch.blocks.values.first).frame.height, model.height, accuracy: 1.5)
        window.orderOut(nil)
    }

    /// With the caret in the block, its source shows as code and can be edited: no viewer.
    func testTheCaretInTheBlockShowsItsSourceAndTheViewerGoes() throws {
        let window = NSWindow(contentRect: NSRect(x: -10_000, y: -10_000, width: 900, height: 1200), styleMask: [.borderless],
                              backing: .buffered, defer: false)
        let host = NSHostingView(rootView: editor())
        host.frame = NSRect(x: 0, y: 0, width: 900, height: 1200)
        window.contentView = host
        window.orderFrontRegardless()
        RunLoop.current.run(until: Date().addingTimeInterval(1.5))
        let text = try XCTUnwrap(PlanReadableRenderTests.find(PlanNSTextView.self, in: host))
        let arch = text.archBlocks
        XCTAssertEqual(arch.blocks.count, 1)
        window.makeFirstResponder(text)
        text.setSelectedRange((text.string as NSString).range(of: "func parse"))
        RunLoop.current.run(until: Date().addingTimeInterval(1))
        XCTAssertEqual(arch.blocks.count, 0, "the source shows while the caret is in the block")
        window.makeFirstResponder(nil)
        RunLoop.current.run(until: Date().addingTimeInterval(1))
        XCTAssertEqual(arch.blocks.count, 1, "and the viewer returns when it leaves")
        window.orderOut(nil)
    }

    func testRenderTheBlockInlineInAPlan() throws {
        let out = try outputDirectory()
        for (appearance, tone) in Self.appearances {
            try PlanningRender.write(editor(chips: chips, onSelect: { _ in }), size: NSSize(width: 900, height: 1000),
                                     to: out.appendingPathComponent("arch-inline-plan-\(tone).png"), appearance: appearance)
        }
    }

    // MARK: - Inspector

    private func taskSet() -> TaskSet {
        TaskSet(changeSet: ChangeSet(graphObservedAt: Date(timeIntervalSince1970: 0), ops: [
            .createBead(NewBead(tempId: "paginator", title: "Wrap executeAction in the paginator",
                                description: "Route every resource action through Paginator.execute with a run callback that keeps tracking and response extraction per page.",
                                acceptance: "An action with pagination returns every page; one without it makes exactly one request.",
                                archRefs: [Self.executeKey])),
            .createBead(NewBead(tempId: "none", title: "Update the changelog", description: "Note the new pagination option.")),
        ]), graph: nil)
    }

    func testRenderTheInspectorScopedToATask() throws {
        let out = try outputDirectory()
        let set = taskSet()
        let body = try XCTUnwrap(ArchInspectorSection.body(of: Self.plan))
        for (appearance, tone) in Self.appearances {
            try PlanningRender.write(
                TaskInspector(set: set, id: try XCTUnwrap(set.nodes.first?.id), onSelect: { _ in }, archBody: body).padding(16),
                size: NSSize(width: 400, height: 900), to: out.appendingPathComponent("arch-inspector-task-\(tone).png"), appearance: appearance)
        }
        try PlanningRender.write(
            TaskInspector(set: set, id: try XCTUnwrap(set.nodes.last?.id), onSelect: { _ in }, archBody: body).padding(16),
            size: NSSize(width: 400, height: 260), to: out.appendingPathComponent("arch-inspector-no-refs-dark.png"))
    }

    /// The inspector shows the section only when the plan has a block.
    func testTheInspectorSectionNeedsABlockInThePlan() {
        XCTAssertNil(ArchInspectorSection.body(of: "## Approach\n\nNo code changes."))
        XCTAssertNil(ArchInspectorSection.body(of: nil))
        XCTAssertNotNil(ArchInspectorSection.body(of: Self.plan))
    }

    func testTheTaskChipsAreEachEntrysCitingTasks() {
        let chips = ArchTaskChips.chips(taskSet())
        XCTAssertEqual(chips[Self.executeKey]?.count, 1)
        XCTAssertEqual(chips[Self.executeKey]?.first?.taskID, taskSet().nodes.first?.id)
    }

    // MARK: - States

    private func standalone(query: String = "", marks: Set<ArchOutline.Mark> = [], width: CGFloat = 560) -> some View {
        let model = ArchViewModel(body: ArchInspectorSection.body(of: Self.plan) ?? "", style: .plan)
        model.state.query = query
        model.state.marks = marks
        model.taskChips = chips
        return ArchOutlineView(model: model).padding(20).frame(width: width)
    }

    func testRenderAFilterWithHighlights() throws {
        let out = try outputDirectory()
        for (appearance, tone) in Self.appearances {
            try PlanningRender.write(standalone(query: "page"), size: NSSize(width: 600, height: 900),
                                     to: out.appendingPathComponent("arch-filter-highlight-\(tone).png"), appearance: appearance)
        }
        try PlanningRender.write(standalone(marks: [.removed]), size: NSSize(width: 600, height: 560),
                                 to: out.appendingPathComponent("arch-chip-removed-light.png"), appearance: .aqua)
    }

    func testRenderTheNoMatchState() throws {
        let out = try outputDirectory()
        for (appearance, tone) in Self.appearances {
            try PlanningRender.write(standalone(query: "websocket"), size: NSSize(width: 600, height: 220),
                                     to: out.appendingPathComponent("arch-no-match-\(tone).png"), appearance: appearance)
        }
    }
}
