import AppKit
import IntakeKit
import SwiftUI
import XCTest
@testable import FlightDeck

/// The Intakes list collapsing to its rail, through the real window shape — `RootView`'s
/// `NavigationSplitView`, `ProjectView`, a shaping `IntakeDetailView` with its plan editor —
/// in an offscreen titled window, as `ProjectViewInspectorLiveTests` hosts it.
///
/// Pins what the toggle must not cost: the detail pane is the same view before and after (its
/// state is keyed on the intake, never on the list), and it takes its new width ONCE — the
/// column slides over it rather than resizing it every frame of the animation, which re-laid
/// the whole detail tree per frame and restarted the plan editor's whole-plan pass on each.
@MainActor
final class ProjectViewIntakeListLiveTests: XCTestCase {
    private var root: URL!
    private var window: NSWindow?
    /// Undoes what the test wrote to `UserDefaults.standard` — see the inspector test's.
    private var restoreDefaults: (() -> Void)?

    override func setUp() {
        super.setUp()
        root = FileManager.default.temporaryDirectory.appendingPathComponent("ProjectViewIntakeListLiveTests-\(UUID())")
    }

    override func tearDown() {
        restoreDefaults?()
        window?.orderOut(nil)
        window?.contentViewController = nil
        try? FileManager.default.removeItem(at: root)
        super.tearDown()
    }

    func testCollapseSlidesOverTheDetailAndIsRememberedPerProject() throws {
        let prefs = PreferencesStore(persistence: PreferencesStoreTests.MemoryPersistence())
        let store = SessionStore(provider: nil, persistence: SessionPersistenceTests.FakePersistence(),
                                 preferences: prefs, intakesRoot: root)
        let tag = UUID().uuidString
        store.newSession(in: URL(fileURLWithPath: "/w/list-a-\(tag)", isDirectory: true))
        store.newSession(in: URL(fileURLWithPath: "/w/list-b-\(tag)", isDirectory: true))
        let a = try XCTUnwrap(store.repos.first { $0.url.path.hasSuffix("list-a-\(tag)") })
        let b = try XCTUnwrap(store.repos.first { $0.url.path.hasSuffix("list-b-\(tag)") })
        let session = try XCTUnwrap(store.selectedSessionID)
        for repo in [a, b] {
            var settings = prefs.projectSettings(repo.url.path)
            settings.flywheelEnabled = true
            prefs.setProjectSettings(repo.url.path, settings)
            try seedShaping(project: repo.url.standardizedFileURL.path)
        }
        let service = store.intakeService
        service.pollTapes()
        restoreDefaults = {
            for repo in [a, b] {
                service.setIntakeListCollapsed(false, inProject: repo.url.path)
                service.select(nil, inProject: repo.url.path)
            }
        }
        for repo in [a, b] {
            let path = repo.url.standardizedFileURL.path
            service.select(service.intakes(forProject: path).first?.id, inProject: path)
        }
        store.selectProject(a.id)

        let window = host(RootView(store: store, preferences: prefs))
        settle(1.5)
        let editor = try XCTUnwrap(find(PlanNSTextView.self, in: try XCTUnwrap(window.contentView)))
        let settleLayout = {
            let until = Date().addingTimeInterval(30)
            while editor.layingOutWholePlan, Date() < until { self.settle(0.02) }
        }
        settleLayout()
        // The two sides mirror each other: the list's toggle on the left, the inspector's at the
        // window's far right — `.primaryAction` lands there under `NavigationSplitView`, after
        // the flexible space, measured rather than read off the placement's docs.
        // Against the other items and the window's edge with a margin, not a pinned inset: the
        // toolbar's trailing padding is OS chrome (4 pt narrower on macOS 15 than on 26).
        let toolbarItems = try XCTUnwrap(window.toolbar?.items)
        let inspectorToggle = try XCTUnwrap(toolbarItems.first { $0.label.hasSuffix("Inspector") }?.view)
        let inspectorMaxX = inspectorToggle.convert(inspectorToggle.bounds, to: nil).maxX
        XCTAssertGreaterThan(inspectorMaxX, window.frame.width - 40,
                             "the inspector toggle sits at the window's far right")
        for other in toolbarItems.compactMap(\.view) where other !== inspectorToggle && other.window != nil {
            XCTAssertGreaterThan(inspectorMaxX, other.convert(other.bounds, to: nil).maxX,
                                 "the inspector toggle is the trailing-most toolbar item")
        }
        let expandedWidth = editor.frame.width
        let expandedX = editor.convert(editor.bounds, to: nil).minX
        let passes = editor.fullLayoutPasses

        // The ⌘/ overlay lists what this screen's own controls answer to, and stops when it is gone.
        let listed = { ScreenShortcuts.items(in: window) }
        XCTAssertTrue(listed().contains(ShortcutItem(title: "Collapse Intakes", chord: "⌥⌘S")), "\(listed())")
        XCTAssertTrue(listed().contains(ShortcutItem(title: "Hide Inspector", chord: "⌥⌘I"))
                      || listed().contains(ShortcutItem(title: "Show Inspector", chord: "⌥⌘I")), "\(listed())")
        XCTAssertTrue(listed().contains(ShortcutItem(title: "Archive Plan (in the list)", chord: "⌃⌘A")), "\(listed())")
        XCTAssertTrue(listed().contains(ShortcutItem(title: "Move Plan to Trash (in the list)", chord: "⌘⌫")), "\(listed())")
        XCTAssertTrue(listed().contains(ShortcutItem(title: "Triage", chord: "⌘↩")), "\(listed())")
        // The plan starts below the fold here, so its chords wait until it is scrolled to.
        let fold = ShortcutItem(title: "Fold Section (in the plan)", chord: "⌥⌘←")
        XCTAssertFalse(listed().contains(fold), "the plan is scrolled out of view: \(listed())")
        let clip = try XCTUnwrap(editor.enclosingScrollView?.contentView)
        let top = clip.bounds.origin
        editor.scrollToVisible(NSRect(x: 0, y: 0, width: 10, height: 200))
        settle(0.2)
        XCTAssertTrue(listed().contains(fold), "\(listed())")
        clip.scroll(to: top)
        settle(0.2)

        // With the plan focused, as ⌥⌘I is pinned: the chord must reach the toggle past the editor.
        XCTAssertTrue(window.makeFirstResponder(editor))
        XCTAssertTrue(pressListChord(in: window), "⌥⌘S must reach the list toggle past the focused editor")
        let widths = sampleWidths(of: editor, for: 0.6)
        XCTAssertTrue(service.intakeListCollapsed(forProject: a.url.path))
        XCTAssertTrue(find(PlanNSTextView.self, in: try XCTUnwrap(window.contentView)) === editor,
                      "the detail pane survived the toggle — its state is keyed on the intake, not the list")
        XCTAssertEqual(widths.count, 2, "one width change for the whole animation, not one per frame: \(widths)")
        XCTAssertEqual(widths.first, expandedWidth)
        XCTAssertTrue(listed().contains(ShortcutItem(title: "Expand Intakes", chord: "⌥⌘S")), "\(listed())")
        XCTAssertFalse(listed().contains { $0.title.hasSuffix("(in the list)") || $0.title == "Triage" },
                       "the list is behind its rail: \(listed())")
        let collapsedWidth = editor.frame.width
        // The expanded column is 320 wide, the rail 52; the detail gains what the column gave up.
        XCTAssertEqual(collapsedWidth - expandedWidth, 320 - IntakeRail.width, accuracy: 1)
        XCTAssertEqual(expandedX - editor.convert(editor.bounds, to: nil).minX, 320 - IntakeRail.width, accuracy: 1)
        settleLayout()
        XCTAssertEqual(editor.fullLayoutPasses, passes + 1, "one whole-plan pass for the one width")

        // Back out: the same, the other way.
        XCTAssertTrue(pressListChord(in: window))
        let back = sampleWidths(of: editor, for: 0.6)
        XCTAssertFalse(service.intakeListCollapsed(forProject: a.url.path))
        XCTAssertEqual(back, [collapsedWidth, expandedWidth])

        // Collapsed in A; B was never collapsed, so it reads expanded — not A's state.
        XCTAssertTrue(pressListChord(in: window))
        settle()
        store.selectProject(b.id)
        settle()
        XCTAssertFalse(service.intakeListCollapsed(forProject: b.url.path), "project B has its own list state")
        let bEditor = try XCTUnwrap(find(PlanNSTextView.self, in: try XCTUnwrap(window.contentView)))
        XCTAssertEqual(bEditor.frame.width, expandedWidth, accuracy: 1, "B's detail sits beside the expanded list")

        // A terminal tab in between tears `ProjectView` down entirely; A comes back collapsed.
        store.selectSession(session)
        settle()
        XCTAssertFalse(listed().contains { $0.title.hasSuffix("Intakes") || $0.title.hasSuffix("Inspector") },
                       "a terminal is on screen, not the plan: \(listed())")
        store.selectProject(a.id)
        settle(1.0)
        let aEditor = try XCTUnwrap(find(PlanNSTextView.self, in: try XCTUnwrap(window.contentView)))
        XCTAssertEqual(aEditor.frame.width, collapsedWidth, accuracy: 1, "project A's rail survived the switch")
    }

    // MARK: - Fixtures

    /// The editor's width at every turn of the run loop for `seconds` — frame by frame through
    /// the animation — as the distinct values it took, in order.
    private func sampleWidths(of view: NSView, for seconds: TimeInterval) -> [CGFloat] {
        var widths = [view.frame.width]
        let until = Date().addingTimeInterval(seconds)
        while Date() < until {
            RunLoop.current.run(until: Date().addingTimeInterval(0.004))
            if view.frame.width != widths.last { widths.append(view.frame.width) }
        }
        return widths
    }

    /// A half-written request outlives the view it was typed in: a switch to another project, or
    /// to an agent's tab, re-creates `ProjectView` and used to drop its `@State` draft. Each
    /// project keeps its own, and the expanded composer comes back expanded.
    func testTheComposerDraftSurvivesSwitchingAwayAndBack() throws {
        let prefs = PreferencesStore(persistence: PreferencesStoreTests.MemoryPersistence())
        let store = SessionStore(provider: nil, persistence: SessionPersistenceTests.FakePersistence(),
                                 preferences: prefs, intakesRoot: root)
        let tag = UUID().uuidString
        store.newSession(in: URL(fileURLWithPath: "/w/draft-a-\(tag)", isDirectory: true))
        store.newSession(in: URL(fileURLWithPath: "/w/draft-b-\(tag)", isDirectory: true))
        let a = try XCTUnwrap(store.repos.first { $0.url.path.hasSuffix("draft-a-\(tag)") })
        let b = try XCTUnwrap(store.repos.first { $0.url.path.hasSuffix("draft-b-\(tag)") })
        let session = try XCTUnwrap(store.selectedSessionID)
        for repo in [a, b] {
            var settings = prefs.projectSettings(repo.url.path)
            settings.flywheelEnabled = true
            prefs.setProjectSettings(repo.url.path, settings)
        }
        let service = store.intakeService
        restoreDefaults = {
            for repo in [a, b] {
                service.setDraft("", inProject: repo.url.path)
                service.setComposerExpanded(false, inProject: repo.url.path)
            }
        }
        store.selectProject(a.id)
        let window = host(RootView(store: store, preferences: prefs))
        settle(1)
        let field = { (id: String) throws -> PlanNSTextView in
            try XCTUnwrap(self.find(PlanNSTextView.self, in: try XCTUnwrap(window.contentView), where: {
                $0.accessibilityIdentifier() == id
            }), "no \(id)")
        }
        let inline = "intake-intent-field"

        try field(inline).insertText("Half a request", replacementRange: NSRange(location: 0, length: 0))
        settle(0.3)
        XCTAssertEqual(service.draft(forProject: a.url.path), "Half a request")

        store.selectProject(b.id)
        settle()
        XCTAssertEqual(try field(inline).string, "", "one project's draft never shows in another's composer")

        store.selectProject(a.id)
        settle()
        XCTAssertEqual(try field(inline).string, "Half a request", "the draft came back with its project")

        store.selectSession(session)
        settle()
        XCTAssertNil(window.contentView.flatMap { find(PlanNSTextView.self, in: $0, where: { $0.accessibilityIdentifier() == inline }) },
                     "an agent's tab replaces the project view")
        store.selectProject(a.id)
        settle()
        XCTAssertEqual(try field(inline).string, "Half a request", "and back from an agent's tab")

        service.setComposerExpanded(true, inProject: a.url.path)
        store.selectProject(b.id)
        settle()
        store.selectProject(a.id)
        settle()
        XCTAssertEqual(try field("intake-intent-expanded-field").string, "Half a request",
                       "the composer reopened expanded, with its draft")
    }

    private func seedShaping(project: String) throws {
        var intake = Intake(projectPath: project, intent: "Plan the thing")
        intake.state = .shaping
        intake.recommended = .featurePlan
        intake.chosenPreset = .featurePlan
        intake.roundConfig = PresetExpansion.config(for: .featurePlan, available: .defaults)
        try IntakeStore(root: root).save(intake)
        let tapes = TapeStore(intakeDirectory: IntakeStore(root: root).directory(for: intake.id))
        var tape = tapes.loadTape()
        let plan = (0..<60).map { "## \($0). Section\n\nSome words to note in section \($0), long enough to wrap at the pane's width once or twice over." }
            .joined(separator: "\n\n")
        try tapes.writeCheckpoint(Checkpoint(id: 1, stage: .draft, round: 0, major: true, createdAt: Date()),
                                  files: ["drafts/0.md": Data("# Plan\n\n\(plan)\n".utf8)], into: &tape)
        tape.status = .paused
        try tapes.saveTape(tape)
    }

    /// Titled, so SwiftUI builds a real window; parked far off any display and never made key.
    private func host(_ view: some View) -> NSWindow {
        let frame = NSRect(x: -10_000, y: -10_000, width: 1300, height: 800)
        let window = ParkedWindow(contentRect: frame, styleMask: [.titled, .closable, .resizable, .fullSizeContentView],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentViewController = NSHostingController(rootView: view)
        window.setFrame(frame, display: true)
        window.orderFrontRegardless()
        self.window = window
        return window
    }

    private func settle(_ seconds: TimeInterval = 0.6) {
        RunLoop.current.run(until: Date().addingTimeInterval(seconds))
    }

    private func pressListChord(in window: NSWindow) -> Bool {
        let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [.command, .option], timestamp: 0,
                                     windowNumber: window.windowNumber, context: nil, characters: "ß",
                                     charactersIgnoringModifiers: "s", isARepeat: false, keyCode: 1)
        return event.map(window.performKeyEquivalent(with:)) ?? false
    }

    private func find<T: NSView>(_ type: T.Type, in view: NSView, where matches: (T) -> Bool = { _ in true }) -> T? {
        if let match = view as? T, matches(match) { return match }
        for sub in view.subviews { if let match = find(type, in: sub, where: matches) { return match } }
        return nil
    }
}

/// A titled window that stays where it is put: AppKit constrains a titled window's frame onto a
/// screen when it is ordered front, which brought a window "parked" at -10,000 onto the
/// human's display, bottom-left, for the length of the test.
final class ParkedWindow: NSWindow {
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect { frameRect }
}
