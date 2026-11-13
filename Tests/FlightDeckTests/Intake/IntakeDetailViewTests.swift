import AppKit
import SwiftUI
import XCTest
import IntakeKit
@testable import FlightDeck

private final class NoHeadless: HeadlessRunner, @unchecked Sendable {
    func run(_ command: (executable: String, arguments: [String], unsetEnvironment: [String]),
             cwd: URL) async throws -> (stdout: Data, stderr: String, exitCode: Int32) { (Data(), "", 1) }
}

private final class NoBr: FlywheelProcessRunner, @unchecked Sendable {
    func run(_ exe: String, _ args: [String], cwd: String?) async throws -> (stdout: String, exitCode: Int32) { ("", 127) }
}

/// `IntakeDetailView.canSendAnswers` is the guard behind "Send answers" being disabled —
/// pinned here so a blank/partial answer set can never regress into being sendable again.
final class IntakeDetailViewTests: XCTestCase {
    private let text = StructuredQuestion.text(id: "t", "Why?")
    private let single = StructuredQuestion(id: "s", text: "Which?", kind: .single,
        options: [.init(id: "a", label: "A"), .init(id: "b", label: "B")], allowOther: true)
    private let multi = StructuredQuestion(id: "m", text: "Which ones?", kind: .multi,
        options: [.init(id: "a", label: "A"), .init(id: "b", label: "B")])

    private func send(_ qs: [StructuredQuestion], _ answers: [StructuredAnswer]) -> Bool {
        IntakeDetailView.canSendAnswers(qs, answers)
    }

    /// A refused Send is shown, never dropped: every refusal has its own plain words, none of
    /// which is the wire code.
    func testEveryAnswerRefusalHasItsOwnWords() {
        let words = IntakeService.AnswerRefusal.allCases.map(IntakeDetailView.words)
        XCTAssertEqual(Set(words).count, IntakeService.AnswerRefusal.allCases.count)
        for (refusal, w) in zip(IntakeService.AnswerRefusal.allCases, words) {
            XCTAssertFalse(w.isEmpty)
            XCTAssertFalse(w.contains(refusal.rawValue), w)
        }
    }

    func testNoQuestionsCannotBeSent() {
        XCTAssertFalse(send([], []))
    }

    func testAnyIncompleteAnswerBlocksSending() {
        // A blank (or whitespace-only) text answer blocks.
        XCTAssertFalse(send([text], [StructuredAnswer(questionID: "t")]))
        XCTAssertFalse(send([text], [StructuredAnswer(questionID: "t", other: "  \n\t ")]))
        // A single with nothing chosen and no Other text blocks; an empty Other still blocks.
        XCTAssertFalse(send([single], [StructuredAnswer(questionID: "s")]))
        XCTAssertFalse(send([single], [StructuredAnswer(questionID: "s", other: " ")]))
        // A question with no answer yet blocks rather than counting as complete.
        XCTAssertFalse(send([text, multi], [StructuredAnswer(questionID: "t", other: "x")]))
        // A multi with nothing selected does not: "none" is a real answer.
        XCTAssertTrue(send([multi], [StructuredAnswer(questionID: "m")]))
    }

    func testEveryAnswerCompleteAllowsSending() {
        XCTAssertTrue(send([text, single, multi], [
            StructuredAnswer(questionID: "t", other: "  padded  "),
            StructuredAnswer(questionID: "s", selected: ["a"]),
            StructuredAnswer(questionID: "m", selected: ["a", "b"])]))
        XCTAssertTrue(send([single], [StructuredAnswer(questionID: "s", other: "something else")]))
    }

    func testOnlyTheRecommendedOptionCarriesTheCaption() {
        let q = StructuredQuestion(id: "s", text: "?", kind: .single,
                                   options: [.init(id: "a", label: "A"), .init(id: "b", label: "B")], recommended: ["b"])
        XCTAssertNil(StructuredQuestionView.caption(for: q.options[0], in: q))
        XCTAssertEqual(StructuredQuestionView.caption(for: q.options[1], in: q), "recommended")
    }

    // The close and primary action titles per state moved with the layout to `DetailLayout`
    // (`DetailLayoutTests.testPrimaryActionTitles`, `testCloseActionIsDiscardUntilReleased`).

    /// From review on the task views take over the pane (spec §7.1): the header, the Tasks | Plan
    /// takeover, then the review bar while the release is pending or running and the released bar
    /// once it has run. No action bar: Release, Discard and Dismiss live in the bars.
    func testSectionsFromReviewOn() {
        for state in [IntakeState.review, .releasing] {
            XCTAssertEqual(DetailLayout.sections(for: state, hasClarifications: true),
                           [.header, .clarifications, .tasksOrPlan, .reviewBar], "\(state)")
            XCTAssertEqual(DetailLayout.sections(for: state, hasClarifications: false),
                           [.header, .tasksOrPlan, .reviewBar], "\(state)")
        }
        for state in [IntakeState.released, .partiallyReleased] {
            XCTAssertEqual(DetailLayout.sections(for: state, hasClarifications: false),
                           [.header, .tasksOrPlan, .releasedBar], "\(state)")
        }
    }

    /// Release lives in the review bar, so the review has no primary to open a sheet with.
    func testNoPrimaryInReview() {
        for preset in [Preset.bead, .sketch, .featurePlan, .fullPlan] {
            XCTAssertNil(DetailLayout.primaryAction(for: .review, preset: preset), "\(preset)")
        }
    }

    /// A single task has no plan to toggle to: Tasks alone, whatever was stored. Every other
    /// fidelity offers the toggle and opens on Tasks until the human picks Plan.
    func testPlanToggleHiddenForSingleTask() {
        XCTAssertFalse(DetailLayout.showsPlanToggle(preset: .bead))
        for preset in [Preset.sketch, .featurePlan, .fullPlan] {
            XCTAssertTrue(DetailLayout.showsPlanToggle(preset: preset), "\(preset)")
        }
        XCTAssertEqual(DetailLayout.paneTab(stored: .plan, preset: .bead), .taskGraph)
        XCTAssertEqual(DetailLayout.paneTab(stored: nil, preset: .fullPlan), .taskGraph)
        XCTAssertEqual(DetailLayout.paneTab(stored: .plan, preset: .fullPlan), .plan)
        XCTAssertEqual(DetailLayout.paneTab(stored: .taskChanges, preset: .fullPlan), .taskChanges)
        // One set of tabs in every state, in one order; Graph, Board and Outline are Tasks' styles.
        XCTAssertEqual(ShapingModel.ViewerMode.allCases.map(\.title), ["Plan", "Diff vs Previous", "Tasks", "Task Changes"])
    }

    func testRoundLabelNumbersByExchangePosition() {
        XCTAssertEqual(IntakeDetailView.roundLabel(index: 0, exchange: TriageExchange(questions: ["a", "b", "c"], answers: ["1", "2", "3"])),
                       "Round 1 · 3 questions")
        XCTAssertEqual(IntakeDetailView.roundLabel(index: 1, exchange: TriageExchange(questions: ["a"], answers: ["1"])),
                       "Round 2 · 1 question")
    }

    /// Detection lands after launch, often with the plan already on screen and its config seeded
    /// from the codex/claude fallback. The fresh detection re-seeds it with the agents now signed
    /// in; a config the human edited is left alone.
    func testDetectedAgentsReseedAnUneditedConfigOnly() throws {
        let detected = AvailableModels(choices: [
            .codex: .init(agent: .codex, model: "gpt-6-sol", effort: "high"),
            .claude: .init(agent: .claude, model: "opus", effort: "high"),
            .gemini: .init(agent: .gemini, model: "gemini-3.1-pro-high", effort: "high"),
            .grok: .init(agent: .grok, model: "grok-4.7", effort: "medium")])
        let stale = PresetExpansion.config(for: .fullPlan, available: .defaults)
        let fresh = try XCTUnwrap(IntakeDetailView.reseeded(stale, preset: .fullPlan, available: detected))
        XCTAssertEqual(fresh.drafters.map(\.choice.agent), [.codex, .claude, .gemini, .grok])
        XCTAssertEqual(fresh.crossReviewer?.choice.agent, .gemini)

        var edited = try XCTUnwrap(stale)
        edited.customized = true
        XCTAssertEqual(IntakeDetailView.reseeded(edited, preset: .fullPlan, available: detected), edited,
                       "the human's own edits survive a re-detection")
    }

    // MARK: - The Task inspector follows the focus

    /// The pane in review over three new tasks, with the inspector column open: what the window
    /// shows of it is read back from its title fields.
    private struct ReviewHost: View {
        @ObservedObject var service: IntakeService
        let id: UUID
        let focus: TaskFocusModel
        @State var shows = true

        var body: some View {
            if let intake = service.intake(id) {
                IntakeDetailView(service: service, intake: intake, showsInspector: $shows, taskFocus: focus)
            }
        }
    }

    @MainActor
    private func reviewWindow(_ focus: TaskFocusModel) throws -> (NSWindow, IntakeService, UUID) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("IntakeDetailViewTests-\(UUID())", isDirectory: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        var i = Intake(projectPath: "/p", intent: "Do things")
        i.state = .review
        i.recommended = .fullPlan
        i.changeSet = ChangeSet(graphObservedAt: Date(timeIntervalSince1970: 1_800_000_000), ops: [
            .createBead(NewBead(tempId: "n1", title: "First", description: "d")),
            .createBead(NewBead(tempId: "n2", title: "Second", description: "d")),
            .addEdge(from: .new("n2"), to: .new("n1"), kind: .blocks),
            .createBead(NewBead(tempId: "n3", title: "Third", description: "d")),
        ])
        let store = IntakeStore(root: root)
        try store.save(i)
        let triage = store.directory(for: i.id).appendingPathComponent("triage", isDirectory: true)
        try FileManager.default.createDirectory(at: triage, withIntermediateDirectories: true)
        try IntakeJSON.encoder.encode(GraphSnapshot(beads: [:])).write(to: triage.appendingPathComponent("graph.json"))
        let service = IntakeService(store: store, headless: NoHeadless(), processRunner: NoBr(),
                                    triageSettings: TriageSettings(agent: .codex, model: "m1", effort: "high"),
                                    inject: { _, _, _, _ in true }, hasSession: { _, _ in false })
        service.setTaskViewMode(.outline, for: i.id)
        let window = ParkedWindow(contentRect: NSRect(x: -10000, y: 0, width: 1400, height: 900),
                                  styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentViewController = NSHostingController(rootView: ReviewHost(service: service, id: i.id, focus: focus))
        window.orderFrontRegardless()
        addTeardownBlock { @MainActor in window.orderOut(nil); window.contentViewController = nil }
        spin(2)
        return (window, service, i.id)
    }

    @MainActor private func spin(_ seconds: TimeInterval) { RunLoop.current.run(until: Date().addingTimeInterval(seconds)) }

    @MainActor private func titleFields(_ window: NSWindow) -> [NSTextField] {
        func fields(_ v: NSView) -> [NSTextField] { ((v as? NSTextField).map { [$0] } ?? []) + v.subviews.flatMap(fields) }
        return fields(window.contentView!).filter { $0.placeholderString == "Title" }
    }

    @MainActor private func titles(_ service: IntakeService, _ id: UUID) -> [String] {
        service.reviewOps(id).compactMap { if case .createBead(let b) = $0 { b.title } else { nil } }
    }

    /// A second selection, and one after a nil focus (an edge click), each put their own task in
    /// the inspector. The column used to keep the first: its ScrollViewReader kept the content it
    /// had built, since the focus lives in the model and nothing it captured had changed.
    @MainActor
    func testTheInspectorFollowsEverySelection() throws {
        let focus = TaskFocusModel()
        let (window, _, _) = try reviewWindow(focus)
        focus.focus = "new:n1"; spin(1.2)
        XCTAssertEqual(titleFields(window).map(\.stringValue), ["First"])
        focus.focus = "new:n2"; spin(1.2)
        XCTAssertEqual(titleFields(window).map(\.stringValue), ["Second"], "the task selected second")
        focus.focus = nil; spin(0.6)
        XCTAssertEqual(titleFields(window).map(\.stringValue), [], "an edge click: the placeholder")
        focus.focus = "new:n3"; spin(1.2)
        XCTAssertEqual(titleFields(window).map(\.stringValue), ["Third"], "a card clicked after the edge")
    }

    /// A title typed and not yet committed, with the keyboard still in it, when another task is
    /// selected: it lands on the task it was typed for, never the one now shown, and the field
    /// gives up Release's ⌘↩ as it goes.
    @MainActor
    func testADraftCommitsToItsOwnTaskWhenTheSelectionMoves() throws {
        let focus = TaskFocusModel()
        let (window, service, id) = try reviewWindow(focus)
        focus.focus = "new:n1"; spin(1.2)
        let field = try XCTUnwrap(titleFields(window).first)
        window.makeFirstResponder(field); spin(0.3)
        let editor = try XCTUnwrap(window.firstResponder as? NSTextView)
        editor.selectAll(nil)
        editor.insertText("Renamed first", replacementRange: NSRange(location: NSNotFound, length: 0))
        spin(0.3)
        XCTAssertTrue(focus.editingField)
        XCTAssertEqual(titles(service, id), ["First", "Second", "Third"], "not committed yet")
        focus.focus = "new:n2"; spin(1.2)
        XCTAssertEqual(titles(service, id), ["Renamed first", "Second", "Third"], "the draft went to the task it was typed for")
        XCTAssertEqual(titleFields(window).map(\.stringValue), ["Second"])
        XCTAssertFalse(focus.editingField, "the field went with its task")
    }
}
