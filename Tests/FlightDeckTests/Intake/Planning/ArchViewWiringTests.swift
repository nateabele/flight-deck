import AppKit
import FleetKit
import IntakeKit
import SwiftUI
import XCTest
@testable import FlightDeck

/// The risky wiring of the Mac's architecture viewer (review B): what a chip click does to the shared
/// task focus, the inspector reading the editor's own text, twin blocks, Find over a hidden block,
/// the high-contrast colours, the empty fence and the projection of the chips to the phone.
@MainActor
final class ArchViewWiringTests: XCTestCase {
    private let key = ArchViewRenderTests.executeKey

    private func taskSet(refs: [String]? = nil) -> TaskSet {
        TaskSet(changeSet: ChangeSet(graphObservedAt: Date(timeIntervalSince1970: 0), ops: [
            .createBead(NewBead(tempId: "paginator", title: "Wrap executeAction", description: "d", archRefs: refs ?? [key])),
            .createBead(NewBead(tempId: "none", title: "Changelog", description: "d")),
        ]), graph: nil)
    }

    // MARK: - M2: a chip click and the shared focus

    /// In review the task views have published the editable set with its diff; a chip click must
    /// select the task the way a click in the graph does, and leave both alone.
    func testAChipClickSelectsInTheSetAlreadyShownAndKeepsEditingAndTheDiff() throws {
        let focus = TaskFocusModel()
        let shown = taskSet()
        let diff = TaskSetDiff(from: TaskSet(changeSet: ChangeSet(graphObservedAt: .distantPast, ops: []), graph: nil), to: shown)
        focus.show(shown, diff: diff, previous: nil, editable: true)
        let onDisk = taskSet(refs: [key, "other"])
        let id = try XCTUnwrap(shown.nodes.first?.id)
        let installed = ArchTaskChips.select(id, tasks: onDisk, focus: focus)
        XCTAssertNil(installed, "the set on screen is not replaced")
        XCTAssertEqual(focus.focus, id)
        XCTAssertTrue(focus.editable, "review editing stays on")
        XCTAssertNotNil(focus.diff, "the diff stays")
        XCTAssertEqual(focus.tasks, shown)
    }

    /// With no task view on screen the click installs the plan's tasks, and says so, so that
    /// leaving the plan can take them away again.
    func testAChipClickWithNoTaskViewInstallsTheSetAndItCanBeCleared() throws {
        let focus = TaskFocusModel()
        let set = taskSet()
        let id = try XCTUnwrap(set.nodes.first?.id)
        let installed = ArchTaskChips.select(id, tasks: set, focus: focus)
        XCTAssertEqual(installed, set)
        XCTAssertEqual(focus.focus, id)
        XCTAssertFalse(focus.editable)
        focus.clear(ifShowing: try XCTUnwrap(installed))
        XCTAssertNil(focus.tasks, "no stale set is left behind")
        XCTAssertNil(focus.focus)
    }

    func testAChipForATaskNotInTheSetSelectsNothing() {
        let focus = TaskFocusModel()
        XCTAssertNil(ArchTaskChips.select("new:gone", tasks: taskSet(), focus: focus))
        XCTAssertNil(focus.focus)
        XCTAssertNil(focus.tasks)
    }

    // MARK: - Chips

    private func hosted<V: View>(_ view: V, size: NSSize = NSSize(width: 420, height: 800)) -> (NSWindow, NSHostingView<V>) {
        let window = NSWindow(contentRect: NSRect(x: -10_000, y: -10_000, width: size.width, height: size.height),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        let host = NSHostingView(rootView: view)
        host.frame = NSRect(origin: .zero, size: size)
        window.contentView = host
        window.orderFrontRegardless()
        RunLoop.current.run(until: Date().addingTimeInterval(1))
        return (window, host)
    }

    /// A chip drawn on the plan's block reaches the editor's `onSelect` with its task: the whole
    /// route from `PlanTextView.architecture` through the overlay to the viewer's model.
    func testAChipOnThePlansBlockSelectsItsTask() throws {
        var selected: String?
        let chips = [key: [ArchTaskChip(taskID: "new:paginator", label: "T-4")]]
        let editor = ScrollView {
            PlanTextView(text: .constant(ArchViewRenderTests.plan), editable: true, onCommit: { _ in }, incoming: nil, onShowIncoming: {})
                .architecture(chips: chips, onSelect: { selected = $0 })
        }.frame(width: 900)
        let (window, host) = hosted(editor, size: NSSize(width: 900, height: 1200))
        let text = try XCTUnwrap(PlanReadableRenderTests.find(PlanNSTextView.self, in: host))
        let model = try XCTUnwrap(text.archBlocks.blocks.values.first).rootView.model
        let entry = try XCTUnwrap(model.state.outline.roots.first?.contents.flatMap { [$0] + $0.contents }.first { $0.key == key })
        let chip = try XCTUnwrap(model.chips(for: entry).first)
        XCTAssertEqual(chip.label, "T-4")
        model.select(chip)
        XCTAssertEqual(selected, "new:paginator")
        window.orderOut(nil)
    }

    // MARK: - Inspector

    func testTheInspectorScopesToTheTasksCitedEntriesAndSaysWhenItCitesNone() throws {
        let set = taskSet()
        XCTAssertEqual(ArchInspectorSection.Mode.of(refs: set.nodes[0].archRefs, wholePlan: false), .scoped([key]), "the task's own archRefs")
        XCTAssertEqual(ArchInspectorSection.Mode.of(refs: set.nodes[1].archRefs, wholePlan: false), .citesNothing)
        XCTAssertEqual(ArchInspectorSection.Mode.of(refs: set.nodes[1].archRefs, wholePlan: true), .wholePlan, "the switch still offers Whole plan")
        // The scoped viewer shows the entry and its ancestors, and no task chips.
        let body = try XCTUnwrap(ArchInspectorSection.body(of: ArchViewRenderTests.plan))
        let model = ArchViewModel(body: body, style: .inspector, scope: Set(set.nodes[0].archRefs))
        let names = model.state.rows.compactMap { row -> String? in
            if case .entry(let e, _, _) = row.content { return e.text } else { return nil }
        }
        XCTAssertTrue(names.contains { $0.hasPrefix("executeAction") })
        XCTAssertFalse(names.contains("packages/sdk"))
        model.taskChips = ArchTaskChips.chips(set).mapValues { $0 }
        XCTAssertTrue(model.chips(for: model.state.outline.roots[0]).isEmpty, "none while scoped")
        model.state.scope = nil
        XCTAssertFalse(model.showsChips == false, "whole plan shows the chips")
        // And the inspector builds with the block, and without it.
        let (w1, _) = hosted(TaskInspector(set: set, id: set.nodes[0].id, onSelect: { _ in }, archBody: body))
        let (w2, _) = hosted(TaskInspector(set: set, id: set.nodes[1].id, onSelect: { _ in }, archBody: nil))
        w1.orderOut(nil); w2.orderOut(nil)
    }

    // MARK: - L5: the inspector's text is the editor's

    func testTheFocusModelParsesThePlansBlocksOnceAndOnlyWhenTheyChange() {
        let focus = TaskFocusModel()
        var publishes = 0
        let sub = focus.objectWillChange.sink { publishes += 1 }
        focus.plan(text: ArchViewRenderTests.plan)
        XCTAssertNotNil(focus.archBody)
        XCTAssertEqual(publishes, 1)
        focus.plan(text: ArchViewRenderTests.plan + "\nmore prose")
        XCTAssertEqual(publishes, 1, "prose outside the block is not a new block")
        focus.plan(text: ArchViewRenderTests.plan.replacingOccurrences(of: "pageSize", with: "pageLimit"))
        XCTAssertEqual(publishes, 2)
        XCTAssertTrue(focus.archBody?.contains("pageLimit") ?? false)
        focus.plan(text: nil)
        XCTAssertNil(focus.archBody)
        sub.cancel()
    }

    /// Typing in the editor (before any commit) reaches the focus model's body: the inspector shows the text held, not the file's.
    func testTypingInTheEditorUpdatesTheInspectorsBodyBeforeAnyCommit() throws {
        let focus = TaskFocusModel()
        let editor = ScrollView {
            PlanTextView(text: .constant(ArchViewRenderTests.plan), editable: true, onCommit: { _ in }, incoming: nil, onShowIncoming: {})
                .observingText { focus.plan(text: $0) }
        }.frame(width: 900)
        let (window, host) = hosted(editor, size: NSSize(width: 900, height: 1200))
        XCTAssertNotNil(focus.archBody, "the loaded text is published")
        let text = try XCTUnwrap(PlanReadableRenderTests.find(PlanNSTextView.self, in: host))
        window.makeFirstResponder(text)
        let at = (text.string as NSString).range(of: "* packages/sdk")
        text.setSelectedRange(NSRange(location: at.location, length: 0))
        text.insertText("* packages/unsaved\n", replacementRange: NSRange(location: at.location, length: 0))
        RunLoop.current.run(until: Date().addingTimeInterval(0.5))
        XCTAssertTrue(focus.archBody?.contains("packages/unsaved") ?? false, "unsaved edits are in the body")
        window.orderOut(nil)
    }

    // MARK: - Overlay: Find, twins

    private func plan(twice: Bool) -> String {
        let block = "```fd-arch\n\(ArchViewRenderTests.block)\n```"
        return "## A\n\nBefore.\n\n\(block)\n\nBetween.\n\n" + (twice ? "\(block)\n\n" : "") + "After."
    }

    private func editor(_ plan: String) -> some View {
        ScrollView { PlanTextView(text: .constant(plan), editable: true, onCommit: { _ in }, incoming: nil, onShowIncoming: {}) }
            .frame(width: 900)
    }

    func testFindOverAHiddenBlockShowsItsSource() throws {
        let (window, host) = hosted(editor(plan(twice: false)), size: NSSize(width: 900, height: 1200))
        let text = try XCTUnwrap(PlanReadableRenderTests.find(PlanNSTextView.self, in: host))
        XCTAssertEqual(text.archBlocks.blocks.count, 1)
        let range = (text.string as NSString).range(of: "func parse")
        text.setSelectedRange(range)
        text.showFindIndicator(for: range)
        RunLoop.current.run(until: Date().addingTimeInterval(1))
        XCTAssertEqual(text.archBlocks.blocks.count, 0, "Find's match is shown as text, not under the viewer")
        window.orderOut(nil)
    }

    /// Two identical blocks: with the caret in the first, the second keeps its own viewer state.
    func testTwinBlocksKeepTheirOwnStateWhenTheFirstIsRevealed() throws {
        let (window, host) = hosted(editor(plan(twice: true)), size: NSSize(width: 900, height: 2000))
        let text = try XCTUnwrap(PlanReadableRenderTests.find(PlanNSTextView.self, in: host))
        let arch = text.archBlocks
        XCTAssertEqual(arch.blocks.count, 2)
        let secondKey = try XCTUnwrap(arch.blocks.keys.first { $0.hasPrefix("1|") })
        let second = try XCTUnwrap(arch.blocks[secondKey]).rootView.model
        second.state.query = "legacy"
        window.makeFirstResponder(text)
        text.setSelectedRange((text.string as NSString).range(of: "func parse"))
        RunLoop.current.run(until: Date().addingTimeInterval(1))
        XCTAssertEqual(arch.blocks.count, 1, "the first block shows its source")
        let remaining = try XCTUnwrap(arch.blocks.first)
        XCTAssertTrue(remaining.key.hasPrefix("1|"), "the second is still the second, not the first")
        XCTAssertTrue(remaining.value.rootView.model === second)
        XCTAssertEqual(remaining.value.rootView.model.state.query, "legacy")
        window.orderOut(nil)
    }

    // MARK: - Styler

    /// A closed fence with nothing in it is still a code block, not two raw lines.
    func testAnEmptyClosedArchFenceIsStyledAsCode() {
        let text = "Before.\n\n```fd-arch\n```\n\nAfter."
        let storage = NSTextStorage(string: text)
        let blocks = MarkdownStyler.blocks(text)
        MarkdownStyler.apply(to: storage, blocks: blocks, revealBlock: nil, edits: [], proposals: [], theme: .standard)
        let at = (text as NSString).range(of: "```fd-arch").location
        XCTAssertNotNil(storage.attribute(.planCodeBox, at: at, effectiveRange: nil))
        XCTAssertNil(storage.attribute(.planArch, at: at, effectiveRange: nil))
    }

    func testARowBreaksAfterSlashesDotsCommasAndParentheses() {
        let broken = ArchRowText.breakable("a/b.c(d, e)")
        XCTAssertEqual(broken.replacingOccurrences(of: "\u{200B}", with: "|"), "a/|b.|c(|d, |e)")
    }

    // MARK: - Colours in high contrast

    private func hsb(_ color: NSColor, _ appearance: NSAppearance) -> ArchTone.HSBA {
        var out = ArchTone.HSBA(hue: 0, saturation: 0, brightness: 0, alpha: 0)
        appearance.performAsCurrentDrawingAppearance {
            let c = color.usingColorSpace(.sRGB)!
            var h: CGFloat = 0, s: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
            c.getHue(&h, saturation: &s, brightness: &b, alpha: &a)
            out = ArchTone.HSBA(hue: h, saturation: s, brightness: b, alpha: a)
        }
        return out
    }

    /// With Increase Contrast on, the system green and red are their accessibility variants, and the
    /// 0.9 rule applies to those.
    func testTheHighContrastVariantsAreSoftenedToo() throws {
        let names: [NSAppearance.Name] = [.aqua, .darkAqua, .accessibilityHighContrastAqua, .accessibilityHighContrastDarkAqua]
        for name in names {
            let appearance = try XCTUnwrap(NSAppearance(named: name))
            for (palette, base) in [(ArchPalette.added, NSColor.systemGreen), (ArchPalette.removed, NSColor.systemRed)] {
                let want = hsb(base, appearance)
                let got = hsb(NSColor(palette), appearance)
                XCTAssertEqual(got.saturation, want.saturation * 0.9, accuracy: 0.004, "\(name.rawValue) saturation")
                XCTAssertEqual(got.brightness, want.brightness * 0.9, accuracy: 0.004, "\(name.rawValue) brightness")
            }
        }
    }

    // MARK: - Projection to the phone

    func testThePlansChipsReachThePhoneOnlyWhenThePlanHasABlock() {
        let set = taskSet()
        let withBlock = IntakePlanProjection.archTasks(markdown: ArchViewRenderTests.plan, tasks: set)
        XCTAssertEqual(withBlock?[key]?.count, 1)
        XCTAssertNil(IntakePlanProjection.archTasks(markdown: "## No code here", tasks: set))
        XCTAssertNil(IntakePlanProjection.archTasks(markdown: ArchViewRenderTests.plan, tasks: nil))
        XCTAssertNil(IntakePlanProjection.archTasks(markdown: ArchViewRenderTests.plan, tasks: taskSet(refs: [])), "no task cites an entry")
    }
}
