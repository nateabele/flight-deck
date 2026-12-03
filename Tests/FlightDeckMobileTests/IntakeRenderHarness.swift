import FleetKit
import SwiftUI
import UIKit
import XCTest
@testable import FlightDeckMobile

/// Draws Flight Control's phone screens (spec §10.5) so they can be looked at.
///
/// **Not a test, and it asserts nothing** — for the same reason as `ProseRenderHarness`: whether
/// a clock is readable on the strip, whether amber lands only on the stalled agent, whether a
/// row clips at the largest accessibility size, none of that is reachable by an assertion. It
/// draws the real screens (`IntakeScreen`, `RoundDetailScreen`, `PlanOutlineScreen`,
/// `PlanReaderScreen`) inside a `NavigationStack`, fed fixture details through a stub fetcher,
/// and writes PNGs. Phase 2 adds the steering surfaces: the transport row, the Rounds ±,
/// `NoteSheet`, and the reader's unsent and failed note cards.
///
/// Skipped unless `RENDER_INTAKE` is set. Its value is the output directory when it is an
/// absolute path (the simulator `test-ios.sh` creates is deleted when it exits, taking
/// `NSTemporaryDirectory()` with it), else the PNGs go to `NSTemporaryDirectory()`. An
/// app-hosted suite takes its environment from the SCHEME, not the command line
/// (`docs/MOBILE-UI.md`, "An offscreen render"), so for one run add, under `schemes:
/// FlightDeckMobile: test:` in `project.yml`,
///
///     environmentVariables:
///       RENDER_INTAKE: /tmp/<somewhere>/fc-renders
///
/// run `./scripts/test-ios.sh`, and take the entry back out.
@MainActor
final class IntakeRenderHarness: XCTestCase {

    /// iPhone 16/17 Pro in points. Screens are drawn at a phone's real size rather than measured:
    /// a `List` fills whatever it is offered, so measuring one reports the offer back.
    private static let width: CGFloat = 393
    private static let screenHeight: CGFloat = 852

    private var outputDirectory: URL!
    /// The models hold their fetcher `weak` (the real one is `FleetModel`, which outlives them),
    /// so a stub made inline is gone before the first request and the screen draws a spinner.
    private var stubs: [StubFetcher] = []
    /// `IntakeCommandModel` holds its commander `weak` for the same reason.
    private var commanders: [StubCommander] = []
    /// `VisualLoader` holds its fetcher `weak`, like the models above.
    private var visualFetchers: [RenderVisualFetcher] = []

    /// Called first by every render rather than from `setUp`, which is nonisolated.
    private func begin() throws {
        let value = ProcessInfo.processInfo.environment["RENDER_INTAKE"]
        try XCTSkipUnless(value != nil, "set RENDER_INTAKE to draw the Flight Control screens")
        outputDirectory = value!.hasPrefix("/")
            ? URL(fileURLWithPath: value!, isDirectory: true)
            : URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
        try FileManager.default.createDirectory(at: outputDirectory, withIntermediateDirectories: true)
    }

    private func stub(_ detail: WireIntakeDetail) -> StubFetcher {
        let fetcher = StubFetcher(detail: detail)
        stubs.append(fetcher)
        return fetcher
    }

    // MARK: - Renders

    func testDrawIntakeScreens() throws {
        try begin()
        for (name, detail) in Fixture.states {
            for style in [UIUserInterfaceStyle.light, .dark] {
                try draw(intake: detail, style: style, size: nil, to: "intake-\(name)-\(Self.styleName(style)).png")
            }
        }
        // The largest accessibility size, on a canvas tall enough to see every section: at
        // AX5 the screen's content runs to several phone heights.
        for (name, detail) in Fixture.states where ["running", "needs-answers", "failed"].contains(name) {
            try draw(intake: detail, style: .light, size: .accessibility5, to: "intake-\(name)-ax5.png", height: 2600)
        }
    }

    /// The New Intake sheet (spec §4.10): empty with its placeholder, and with a draft.
    func testDrawNewIntakeSheet() throws {
        try begin()
        let flightControl = FlightControlModel(fetcher: stub(Fixture.states[0].1))
        let model = NewIntakeModel(flightControl: flightControl, drafts: nil, open: { _ in 0 }, close: { _ in })
        let projects = [
            WireProject(id: UUID(), name: "larkOS", path: "/w/larkOS", intakes: [], canCreateIntake: true),
            WireProject(id: UUID(), name: "flight-deck", path: "/w/flight-deck", intakes: [], canCreateIntake: true)]
        for style in [UIUserInterfaceStyle.light, .dark] {
            let name = Self.styleName(style)
            model.present(project: projects[0].id)
            try write(screenImage(of: NewIntakeSheet(model: model, projects: projects), style: style, size: nil),
                      to: "new-intake-empty-\(name).png")
            model.text = "Let a phone start an intake: a + on the project header, a sheet with one field, and the draft kept per project."
            try write(screenImage(of: NewIntakeSheet(model: model, projects: projects), style: style, size: nil),
                      to: "new-intake-draft-\(name).png")
            model.text = ""
        }
    }

    /// The five strips stacked, measured then drawn (two passes, as `ProseRenderHarness` does), so
    /// the tones can be compared side by side without the list around them.
    func testDrawStrips() throws {
        try begin()
        let strips = VStack(alignment: .leading, spacing: 14) {
            ForEach(Fixture.states, id: \.0) { name, detail in
                Text(name).font(.caption2.weight(.semibold)).foregroundStyle(.secondary).padding(.horizontal, 12)
                BoardStrip(model: BoardStripModel(detail: detail), offset: 0, frozenAt: nil, onDot: { _ in })
            }
            Text("running, link lost").font(.caption2.weight(.semibold)).foregroundStyle(.secondary).padding(.horizontal, 12)
            BoardStrip(model: BoardStripModel(detail: Fixture.running), offset: 0,
                       frozenAt: Date().addingTimeInterval(-30), onDot: { _ in })
        }
        .padding(.vertical, 12)
        for style in [UIUserInterfaceStyle.light, .dark] {
            try write(measuredImage(of: strips, style: style), to: "strips-\(Self.styleName(style)).png")
        }
    }

    func testDrawRoundDetail() throws {
        try begin()
        let flightControl = FlightControlModel(fetcher: stub(Fixture.running))
        let model = flightControl.detailModel(for: Fixture.running.summary.id)
        model.refresh()
        for (name, checkpoint) in [("verdicts", 3), ("no-verdicts", 1)] {
            for style in [UIUserInterfaceStyle.light, .dark] {
                let view = NavigationStack {
                    RoundDetailScreen(intake: Fixture.running.summary.id, checkpoint: checkpoint,
                                      model: model, flightControl: flightControl)
                }
                try write(screenImage(of: view, style: style, size: nil), to: "round-\(name)-\(Self.styleName(style)).png")
            }
        }
    }

    /// The Rounds inspector with every agent family the Mac seats, so each provider icon (and
    /// each fallback's) is drawn.
    func testDrawRoundInspector() throws {
        try begin()
        func choice(_ agent: String, _ name: String, _ model: String) -> WireModelChoice {
            WireModelChoice(agent: agent, agentName: name, model: model, effort: "high")
        }
        let codex = choice("codex", "Codex", "gpt-6-sol"), claude = choice("claude", "Claude", "opus")
        let gemini = choice("gemini", "Gemini", "gemini-3.1-pro-high"), grok = choice("grok", "Grok", "grok-4.7")
        var detail = Fixture.running
        detail.roundConfig = WireRoundConfig(
            drafters: [WireSeat(choice: codex, persona: "arbiter", fallback: claude),
                       WireSeat(choice: claude, persona: "realist", fallback: codex),
                       WireSeat(choice: gemini, persona: "coverage", fallback: codex),
                       WireSeat(choice: grok, persona: "stressTest", fallback: claude)],
            synthesizer: WireSeat(choice: codex, persona: "arbiter", fallback: claude),
            reviewer: WireSeat(choice: codex, persona: "general", fallback: claude),
            crossReviewer: WireSeat(choice: gemini, persona: "general"), crossCheck: "firstAndLast",
            integrator: WireSeat(choice: claude), encoder: WireSeat(choice: codex),
            polisher: WireSeat(choice: choice("opencode", "OpenCode", "sonnet")), refinementCap: 5, polishCap: 6,
            freshEyesAndDedup: true, defaultPlay: "nextMajor", customized: true)
        let flightControl = FlightControlModel(fetcher: stub(detail))
        let model = flightControl.detailModel(for: detail.summary.id)
        model.refresh()
        for style in [UIUserInterfaceStyle.light, .dark] {
            let view = NavigationStack {
                RoundInspectorScreen(intake: detail.summary.id, preset: nil, model: model, flightControl: flightControl)
            }
            try write(screenImage(of: view, style: style, size: nil), to: "round-inspector-\(Self.styleName(style)).png")
        }
    }

    /// The Rounds editor in the three states it is reached in: a fidelity being chosen (nothing
    /// locked, an edit waiting for Start), a shaping intake with the stages that ran locked and an
    /// unsaved edit (Revert / Save), and one with a round in flight (everything disabled, and why).
    func testDrawRoundEditor() throws {
        try begin()
        let choosing = Fixture.editor(state: "awaitingChoice")
        let shaping = Fixture.editor(state: "shaping", lock: WireRoundsLock(
            editable: true, locked: ["drafter0", "drafter1", "synthesizer"], extraRefinement: 1, refinementFloor: 2))
        let running = Fixture.editor(state: "shaping", lock: WireRoundsLock(
            editable: false, reason: "Pause to change agents.", locked: ["drafter0", "drafter1", "synthesizer"],
            extraRefinement: 1, refinementFloor: 2))
        let cases: [(String, WireIntakeDetail, String?, Bool)] = [
            ("choosing", choosing, "featurePlan", true), ("shaping", shaping, nil, true), ("running", running, nil, false)]
        for (name, detail, preset, edited) in cases {
            let flightControl = FlightControlModel(fetcher: stub(detail))
            let model = flightControl.detailModel(for: detail.summary.id)
            model.refresh()
            if edited, let current = RoundEditing.make(detail: detail, preset: preset, drafts: [:]) {
                var editor = current.editor
                editor.setRefineRounds(editor.refineRounds + 1)
                model.roundDrafts[current.key] = RoundDraft(base: current.base, config: editor.config)
            }
            for style in [UIUserInterfaceStyle.light, .dark] {
                let view = NavigationStack {
                    RoundInspectorScreen(intake: detail.summary.id, preset: preset, model: model, flightControl: flightControl)
                }
                // The editor is several screens long: drawn a screen at a time, from the top.
                for (part, offset) in [("1", 0), ("2", 700), ("3", 1400), ("4", 2100)] as [(String, CGFloat)] {
                    try write(screenImage(of: view, style: style, size: nil, scrolledBy: offset),
                              to: "round-editor-\(name)-\(Self.styleName(style))-\(part).png")
                }
            }
        }
    }

    func testDrawClarifications() throws {
        try begin()
        let flightControl = FlightControlModel(fetcher: stub(Fixture.needsAnswers))
        let model = flightControl.detailModel(for: Fixture.needsAnswers.summary.id)
        model.refresh()
        let view = NavigationStack {
            ClarificationsScreen(intake: Fixture.needsAnswers.summary.id, model: model, flightControl: flightControl)
        }
        try write(screenImage(of: view, style: .light, size: nil), to: "clarifications-light.png")
    }

    func testDrawPlan() throws {
        try begin()
        let id = Fixture.running.summary.id
        for style in [UIUserInterfaceStyle.light, .dark] {
            let outline = NavigationStack {
                PlanOutlineScreen(intake: id, checkpoint: nil,
                                  flightControl: FlightControlModel(fetcher: stub(Fixture.running)))
            }
            try write(screenImage(of: outline, style: style, size: nil), to: "outline-\(Self.styleName(style)).png")

            // The note sheet is the screen's private state and a tap away; the reader with its
            // notes washed is what is reachable from here.
            for changes in [false, true] {
                let reader = NavigationStack {
                    PlanReaderScreen(intake: id, checkpoint: nil, startBlock: nil, changes: changes,
                                     flightControl: FlightControlModel(fetcher: stub(Fixture.running)))
                }
                try write(screenImage(of: reader, style: style, size: nil, height: 1700),
                          to: "reader-\(changes ? "changes" : "notes")-\(Self.styleName(style)).png")
            }
        }
    }

    /// The Sessions list's intake rows and the banner — the two places an intake shows before it
    /// is opened.
    func testDrawRowsAndBanner() throws {
        try begin()
        let rows = List {
            Section {
                ForEach(IntakeRowStyle.ordered(Fixture.states.map(\.1.summary))) { s in
                    NavigationLink(value: s.id) { IntakeRow(summary: s, offset: 0, frozenAt: nil) }
                }
            } header: { Text("larkOS").font(.footnote) }
        }
        let screen = NavigationStack {
            VStack(spacing: 0) {
                AttentionBanner(banner: IntakeBanner(id: UUID(), project: "larkOS",
                                                     title: "Drain the queue before the flag flip needs answers",
                                                     subtitle: "larkOS · 3 questions"),
                                onOpen: {}, onDismiss: {})
                rows
            }
            .navigationTitle("Sessions").navigationBarTitleDisplayMode(.inline)
        }
        for style in [UIUserInterfaceStyle.light, .dark] {
            try write(screenImage(of: screen, style: style, size: nil), to: "rows-\(Self.styleName(style)).png")
        }
        try write(screenImage(of: screen, style: .light, size: .accessibility5), to: "rows-ax5.png")
    }

    // MARK: - Phase 2: steering

    /// The strip with its transport row: running (only Pause and Stop live), paused (the default
    /// dot on Next major), a Pause the Mac is acting on, and a halt "stopping" (every key off,
    /// Stop reading "Stopping…"). The Stop confirmation is a system dialog and cannot be drawn.
    func testDrawTransportStrips() throws {
        try begin()
        let cases: [(String, WireIntakeDetail)] = [
            ("running", Fixture.steering(Fixture.running, enabled: ["pause", "stop", "extend", "trim"])),
            ("paused", Fixture.steering(Fixture.paused, enabled: ["step", "nextMajor", "toReview", "stop", "extend", "trim"])),
            ("pausing", Fixture.steering(Fixture.running, enabled: ["pause", "stop"], halt: "pausing")),
            ("stopping", Fixture.steering(Fixture.running, enabled: ["pause", "stop"], halt: "stopping")),
        ]
        let strips = VStack(alignment: .leading, spacing: 14) {
            ForEach(cases, id: \.0) { name, detail in
                Text(name).font(.caption2.weight(.semibold)).foregroundStyle(.secondary).padding(.horizontal, 12)
                BoardStrip(model: BoardStripModel(detail: detail), offset: 0, frozenAt: nil, onDot: { _ in },
                           keys: TransportKeys.keys(detail: detail, inFlight: []))
            }
            Text("running, link lost").font(.caption2.weight(.semibold)).foregroundStyle(.secondary).padding(.horizontal, 12)
            BoardStrip(model: BoardStripModel(detail: cases[0].1), offset: 0, frozenAt: Date().addingTimeInterval(-30),
                       onDot: { _ in }, keys: TransportKeys.keys(detail: cases[0].1, inFlight: []))
        }
        .padding(.vertical, 12)
        for style in [UIUserInterfaceStyle.light, .dark] {
            try write(measuredImage(of: strips, style: style), to: "transport-strips-\(Self.styleName(style)).png")
        }
        try write(measuredImage(of: strips, style: .light, size: .accessibility5), to: "transport-strips-ax5.png")
    }

    /// The whole intake screen while steering: the strip's transport row in place, and the
    /// Rounds header's "Refine ×5 − +".
    func testDrawSteeringIntakeScreen() throws {
        try begin()
        let running = Fixture.steering(Fixture.running, enabled: ["pause", "stop", "extend", "trim"])
        let paused = Fixture.steering(Fixture.paused, enabled: ["step", "nextMajor", "toReview", "stop", "extend", "trim"])
        for style in [UIUserInterfaceStyle.light, .dark] {
            try draw(intake: running, style: style, size: nil, to: "steer-running-\(Self.styleName(style)).png")
            try draw(intake: paused, style: style, size: nil, to: "steer-paused-\(Self.styleName(style)).png")
        }
        // 2600 as the Phase 1 AX5 renders: at 3200 the draw came back blank (one colour).
        try draw(intake: running, style: .light, size: .accessibility5, to: "steer-running-ax5.png", height: 2600)
    }

    /// The clarifying questions as choices: radio, checkbox, toggle and text, the recommended
    /// option marked, and "Other…" open on the last single question.
    func testDrawStructuredQuestions() throws {
        try begin()
        for style in [UIUserInterfaceStyle.light, .dark] {
            try draw(intake: Fixture.structuredQuestions, style: style, size: nil,
                     to: "structured-questions-\(Self.styleName(style)).png", height: 1900)
        }
    }

    /// `NoteSheet` on its own, full height: a phrase note (quote, all six kinds) and a plan-wide
    /// one (no quote, no Highlight). The keyboard is not drawn offscreen.
    func testDrawNoteSheet() throws {
        try begin()
        let phrase = NoteDraft(target: NoteDraftTarget(block: 4, quote: "wait until the queue drains — check queue.isEmpty"),
                               showing: 3, kind: "mustChange", text: "Say what happens to a job that is mid-flight when the ceiling hits.")
        let wide = NoteDraft(target: NoteDraftTarget(block: nil, quote: nil), showing: 3)
        for style in [UIUserInterfaceStyle.light, .dark] {
            try write(screenImage(of: NoteSheet(draft: phrase) { _ in }, style: style, size: nil),
                      to: "note-sheet-quote-\(Self.styleName(style)).png")
            try write(screenImage(of: NoteSheet(draft: wide) { _ in }, style: style, size: nil),
                      to: "note-sheet-plan-wide-\(Self.styleName(style)).png")
        }
        try write(screenImage(of: NoteSheet(draft: phrase) { _ in }, style: .light, size: .accessibility5),
                  to: "note-sheet-quote-ax5.png")
    }

    /// The reader at the head with notes on: one note the Mac has not answered ("Not yet sent")
    /// and one whose send failed (Retry / Discard, the reason in the message row).
    func testDrawReaderWithUnsentNotes() throws {
        try begin()
        let detail = Fixture.steering(Fixture.running, enabled: ["pause", "stop", "extend", "trim"])
        let id = detail.summary.id
        for (name, answer) in [("unsent", nil), ("failed", Result<Void, FleetRequestError>.failure(.server(code: "not_allowed")))] {
            let commander = StubCommander(answer: answer)
            commanders.append(commander)
            let flightControl = FlightControlModel(fetcher: stub(detail), commander: commander)
            flightControl.detailModel(for: id).refresh()
            let passage = NoteDraft(target: NoteDraftTarget(block: 4, quote: "the queue drains"), showing: 3,
                                    kind: "question", text: "What if a producer ignores the pause?")
            let wide = NoteDraft(target: NoteDraftTarget(block: nil, quote: nil), showing: 3,
                                 kind: "comment", text: "Keep the plan to one page.")
            var outbox = NoteOutbox()
            for d in [passage, wide] {
                outbox.submit(d)
                // The send the reader would have made: in flight until answered, or failed.
                flightControl.commands(for: id).send(.note(d.id), command: {
                    .intakeNote(id: id, token: $0, noteID: d.id, kind: d.kind, text: d.text,
                                checkpoint: d.checkpoint, block: d.target.block, quote: d.target.quote)
                }, onAck: {})
            }
            for style in [UIUserInterfaceStyle.light, .dark] {
                let reader = NavigationStack {
                    PlanReaderScreen(intake: id, checkpoint: nil, startBlock: nil, changes: false,
                                     flightControl: flightControl, outbox: outbox)
                }
                try write(screenImage(of: reader, style: style, size: nil, height: 2000),
                          to: "reader-\(name)-\(Self.styleName(style)).png")
            }
        }
    }

    /// The reader with two live diagrams (wave 2 stream B): a sequence diagram with its state and
    /// size switches and an alternate, and a flowchart, each drawn by Mermaid in a pooled web view
    /// from its `diagram.mmd`, fetched in chunks and hash-checked through the real `VisualLoader`.
    /// No snapshot is served at all, so nothing on the card can be one. A visual that has not
    /// landed ("Waiting for ...") sits between them. Then the full-screen viewer on the first.
    func testDrawReaderWithVisuals() throws {
        try begin()
        var detail = Fixture.running
        detail.visuals = true
        let id = detail.summary.id
        let sequence = """
        sequenceDiagram
          participant P as Phone
          participant H as hostd
          participant M as Mac
          P->>H: pairing code
          H->>M: forward (SPAKE2)
          M-->>P: device key
          P->>M: hello (signed)
        """
        let flowchart = """
        flowchart LR
          A[Plan approved] --> B{Tests green?}
          B -- yes --> C[Release]
          B -- no --> D[Rollback]
          D --> A
        """
        func file(_ text: String) -> (Data, WireVisualFile) {
            let data = Data(text.utf8)
            return (data, WireVisualFile(path: "diagram.mmd", size: Int64(data.count), sha256: VisualCache.sha256Hex(data)))
        }
        let (seqData, seqFile) = file(sequence)
        let (flowData, flowFile) = file(flowchart)
        let markdown = """
        ## Pairing

        The phone and the Mac meet through hostd. The diagram shows the steps the maintainer sees.

        ```fd-visual id=pairing-handshake
        Pairing handshake: phone, Mac and hostd
        ```

        A second visual is still being drawn:

        ```fd-visual id=rollback-flow pending
        Rollback flow
        ```

        ```fd-visual id=release-gate
        Release gate
        ```

        Nothing below this line depends on either.
        """
        var plan = Fixture.plan
        plan.markdown = markdown
        plan.notes = []
        plan.added = nil
        plan.removed = nil
        let handshake = WireVisualRef(
            id: "pairing-handshake", revision: 2, kinds: ["sequence"],
            alternates: [WireVisualAlternate(revision: 3, kind: "flowchart", reason: "ordering is clearer", files: [flowFile])],
            states: ["pair", "confirm"], sizes: ["wide", "phone"], aspect: 1.6, files: [seqFile])
        plan.visuals = [handshake,
                        WireVisualRef(id: "release-gate", revision: 1, kinds: ["flowchart"], states: ["default"], sizes: ["wide"],
                                      aspect: 2.4, files: [flowFile])]
        let fetcher = stub(detail)
        fetcher.plan = plan
        let cacheDir = outputDirectory.appendingPathComponent("visual-cache-\(UUID())", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: cacheDir) }
        let visualFetcher = RenderVisualFetcher(files: ["pairing-handshake/2/diagram.mmd": seqData, "pairing-handshake/3/diagram.mmd": flowData,
                                                        "release-gate/1/diagram.mmd": flowData])
        visualFetchers.append(visualFetcher)
        let loader = VisualLoader(fetcher: visualFetcher, cache: VisualCache(directory: cacheDir, budget: 50_000_000), chunkSize: 4_096)
        for style in [UIUserInterfaceStyle.light, .dark] {
            let flightControl = FlightControlModel(fetcher: fetcher)
            flightControl.detailModel(for: id).refresh()
            let reader = NavigationStack {
                PlanReaderScreen(intake: id, checkpoint: nil, startBlock: nil, changes: false, flightControl: flightControl)
            }
            .environment(\.visualLoader, loader)
            .environment(\.visualLivePool, VisualLivePool(limit: VisualLivePool.defaultLimit))
            try write(screenImage(of: reader, style: style, size: nil, height: 1300, settle: 4),
                      to: "reader-visuals-\(Self.styleName(style)).png")
        }
        let viewer = VisualViewerScreen(intake: id, ref: handshake, initialState: "pair", initialSize: "phone")
            .environment(\.visualLoader, loader)
        try write(screenImage(of: viewer, style: .light, size: nil, settle: 4), to: "viewer-diagram-light.png")
        // The gate shut: the same plan from a Mac that does not say it serves visuals shows the
        // fence as the plain code block old plans always had.
        var ungated = detail
        ungated.visuals = nil
        let shutFetcher = stub(ungated)
        shutFetcher.plan = plan
        let flightControl = FlightControlModel(fetcher: shutFetcher)
        flightControl.detailModel(for: id).refresh()
        let reader = NavigationStack {
            PlanReaderScreen(intake: id, checkpoint: nil, startBlock: nil, changes: false, flightControl: flightControl)
        }
        .environment(\.visualLoader, loader)
        try write(screenImage(of: reader, style: .light, size: nil, height: 1100), to: "reader-visuals-gate-shut.png")
    }

    /// The reader with an `fd-arch` block (plan architecture view): the viewer inline with its tally,
    /// filter, chips and rows, open to the module level, light and dark; a version with the filter
    /// typed is a Mac-side test's, since a text field cannot be driven offscreen. Then the gate
    /// shut: the same plan from a Mac that does not say `arch` shows the plain code block.
    func testDrawReaderWithAnArchBlock() throws {
        try begin()
        var detail = Fixture.running
        detail.arch = true
        let id = detail.summary.id
        let markdown = """
        ## Approach

        Pagination becomes a property of an action's config, merged like `http` defaults.

        ```fd-arch
        * packages/server
          + src/resources/module/paginator.mts
            + interface PaginationMetadata
              + total?: number
              + cursor?: string
            + func parse(raw: Record<string, unknown>) → PaginationConfig | null
              + z.object().safeParse()
          * src/resources/module/cache.mts
            * func executeAction(resourceAction, params, options?)
              params:
                + options?: ExecuteOptions
                - legacy: boolean
              returns: Promise<unknown> → Promise<PageResult>
              calls:
                + Paginator.parse()
                - Legacy.paginate()
          - src/resources/module/legacy-paginate.mts
            - func paginate(action, params, max)
          > src/http/retry.mts → src/net/retry.mts
        * packages/sdk
          * src/client.mts
            * method Client.list(resource, params)
        ```

        Nothing below this line depends on it.
        """
        var plan = Fixture.plan
        plan.markdown = markdown
        plan.notes = []
        plan.added = nil
        plan.removed = nil
        plan.archTasks = ["packages/server/src/resources/module/paginator.mts": ["T-2"],
                          "packages/server/src/resources/module/cache.mts#executeAction": ["T-4", "T-6"],
                          "packages/server/src/resources/module/legacy-paginate.mts": ["T-6"]]
        let fetcher = stub(detail)
        fetcher.plan = plan
        for style in [UIUserInterfaceStyle.light, .dark] {
            let flightControl = FlightControlModel(fetcher: fetcher)
            flightControl.detailModel(for: id).refresh()
            let reader = NavigationStack {
                PlanReaderScreen(intake: id, checkpoint: nil, startBlock: nil, changes: false, flightControl: flightControl)
            }
            try write(screenImage(of: reader, style: style, size: nil, height: 1100),
                      to: "reader-arch-\(Self.styleName(style)).png")
        }
        var ungated = detail
        ungated.arch = nil
        let shutFetcher = stub(ungated)
        shutFetcher.plan = plan
        let flightControl = FlightControlModel(fetcher: shutFetcher)
        flightControl.detailModel(for: id).refresh()
        let reader = NavigationStack {
            PlanReaderScreen(intake: id, checkpoint: nil, startBlock: nil, changes: false, flightControl: flightControl)
        }
        try write(screenImage(of: reader, style: .light, size: nil, height: 1100), to: "reader-arch-gate-shut.png")
    }

    /// The reader at Refine 1 with notes written on earlier versions: in a block of this plan
    /// (the version named on the card) and listed under their version below the plan, each group
    /// a row that opens that version. Never "can't find".
    func testDrawReaderWithNotesFromOtherVersions() throws {
        try begin()
        let detail = Fixture.steering(Fixture.running, enabled: ["pause", "stop", "extend", "trim"])
        let id = detail.summary.id
        var plan = Fixture.plan
        plan.notes = [
            WireNote(id: UUID(), kind: "question", text: "Five minutes from when?", quote: "a ceiling of five minutes",
                     section: "Approach", blockIndex: 6, checkpoint: 3, version: "Refine 1"),
            WireNote(id: UUID(), kind: "comment", text: "Why not Postgres?", quote: "Run PostgreSQL on encrypted gp3 EBS storage",
                     section: "Approach", consumed: true, blockIndex: nil, checkpoint: 1, version: "Draft · Round 0"),
            WireNote(id: UUID(), kind: "mustChange", text: "Invite lists are optional.", quote: "specific invite list",
                     section: "Approach", consumed: true, blockIndex: nil, checkpoint: 1, version: "Draft · Round 0"),
            WireNote(id: UUID(), kind: "comment", text: "Name the snapshot cadence.", quote: "snapshots nightly",
                     section: "Approach", consumed: true, blockIndex: nil, checkpoint: 2, version: "Synthesis · Round 0"),
        ]
        for style in [UIUserInterfaceStyle.light, .dark] {
            let fetcher = stub(detail)
            fetcher.plan = plan
            let reader = NavigationStack {
                PlanReaderScreen(intake: id, checkpoint: nil, startBlock: nil, changes: false,
                                 flightControl: FlightControlModel(fetcher: fetcher))
            }
            try write(screenImage(of: reader, style: style, size: nil, height: 2300),
                      to: "reader-other-versions-\(Self.styleName(style)).png")
        }
    }

    /// The reader with ask threads on: a pending change in the gutter (the green bar beside its
    /// new text), a thread card under its passage, one that needs the person, and an ask sent
    /// but not yet listed; then the thread screen with a reply, a change and an open question.
    func testDrawThreads() throws {
        try begin()
        var detail = Fixture.steering(Fixture.running, enabled: ["pause", "stop", "extend", "trim"])
        detail.threads = true
        let id = detail.summary.id
        let thread = UUID(), asking = UUID()
        let diff = WirePendingDiff(id: UUID(), thread: thread, checkpoint: 3, blockIndex: 4,
                                   old: "wait until **the queue drains**",
                                   new: "wait until **every producer has confirmed it paused and the queue drains**", state: "pending")
        let summaries = [
            WireThreadSummary(id: thread, title: "Is the drain order safe?",
                              anchor: WireThreadAnchor(checkpoint: 3, block: 4, quote: "the queue drains"),
                              status: "needsYou", counts: WireThreadCounts(turns: 2, pendingDiffs: 1, openQuestions: 1),
                              excerpt: "Not quite: a producer can enqueue after the pause."),
            WireThreadSummary(id: asking, title: "Who gets paged?", anchor: WireThreadAnchor(checkpoint: 3, block: 8, quote: "resume the producers"),
                              status: "open", counts: WireThreadCounts(turns: 1), excerpt: "The on-call for the queue."),
        ]
        // A diff a newer round made stale: no new text to read in place, so a card under its block.
        let stale = WirePendingDiff(id: UUID(), thread: asking, checkpoint: 2, blockIndex: 8,
                                    old: "resume the producers", new: "resume the producers **one at a time**", state: "stale")
        var plan = Fixture.plan
        plan.threads = summaries
        plan.pendingDiffs = [diff, stale]
        for style in [UIUserInterfaceStyle.light, .dark] {
            let fetcher = stub(detail)
            fetcher.plan = plan
            let flightControl = FlightControlModel(fetcher: fetcher)
            flightControl.detailModel(for: id).refresh()
            // An ask sent from this reader that the Mac has acked but not listed.
            let sent = ThreadDraft(threadID: nil, anchor: WireThreadAnchor(checkpoint: 3, block: 6, quote: "a ceiling of five minutes"),
                                   text: "Why five minutes and not ten?")
            flightControl.threadOutbox(for: id).outbox.submit(sent)
            flightControl.threadOutbox(for: id).outbox.sending(sent.id, token: UUID())
            flightControl.threadOutbox(for: id).outbox.acked(sent.id)
            let reader = NavigationStack {
                PlanReaderScreen(intake: id, checkpoint: nil, startBlock: nil, changes: false, flightControl: flightControl)
            }
            try write(screenImage(of: reader, style: style, size: nil, height: 1900),
                      to: "reader-threads-\(Self.styleName(style)).png")
        }
        do {
            let fetcher = stub(detail)
            fetcher.plan = plan
            let flightControl = FlightControlModel(fetcher: fetcher)
            flightControl.detailModel(for: id).refresh()
            let reader = NavigationStack {
                PlanReaderScreen(intake: id, checkpoint: nil, startBlock: 4, changes: false, flightControl: flightControl)
            }
            try write(screenImage(of: reader, style: .light, size: .accessibility5, height: 2600), to: "reader-threads-ax5.png")
        }

        let question = WireStructuredQuestion(id: "q1", text: "Should a late producer be retried or dropped?", kind: "single",
                                              options: [WireOption(id: "retry", label: "Retry it"), WireOption(id: "drop", label: "Drop it")],
                                              recommended: ["retry"])
        // A grok thread: the header says it reads files only.
        var grokSummary = summaries[0]
        grokSummary.readsFilesOnly = true
        let page = WireThreadPage(
            thread: grokSummary,
            turns: [
                WireThreadTurn(seq: 1, messageID: "m1", you: "Is it safe to wait only for the queue to drain?",
                               reply: "Not quite. A producer can enqueue **after** the pause, so the queue can look empty and then fill again.",
                               decision: "Wait for each producer to confirm.", diffs: [diff.id], checkpoint: 3,
                               startedAt: Fixture.ago(120), endedAt: Fixture.ago(90)),
                WireThreadTurn(seq: 2, messageID: "m2", reply: "One more thing I need from you.", questions: [question],
                               checkpoint: 3, startedAt: Fixture.ago(60), endedAt: Fixture.ago(40)),
            ],
            diffs: [diff])
        for style in [UIUserInterfaceStyle.light, .dark] {
            let fetcher = stub(detail)
            fetcher.threadPage = page
            let flightControl = FlightControlModel(fetcher: fetcher)
            flightControl.detailModel(for: id).refresh()
            let screen = NavigationStack { ThreadScreen(intake: id, threadID: thread, flightControl: flightControl) }
            try write(screenImage(of: screen, style: style, size: nil, height: 1500),
                      to: "thread-\(Self.styleName(style)).png")
        }
        // A diff opened from the reader: the old text struck through by MarkdownUI's own text
        // style, both passages in the plan's serif.
        for style in [UIUserInterfaceStyle.light, .dark] {
            let sheet = PhoneDiffSheet(diff: diff, canDecide: true, deciding: false, onDecide: { _ in }, onOpenThread: {},
                                       serif: true)
            try write(screenImage(of: sheet, style: style, size: nil, height: 500), to: "diff-sheet-\(Self.styleName(style)).png")
        }
    }

    /// Review and Release (spec §4.5): a drifted task with its decision, an impossible one, a dropped
    /// row with Undo, an export refusal, and the Release button blocked; then the ready plan, Send
    /// Back…, a task in full, and a release under way and done.
    func testDrawReview() throws {
        try begin()
        for style in [UIUserInterfaceStyle.light, .dark] {
            let name = Self.styleName(style)
            try drawReview(Fixture.reviewDetail, Fixture.reviewBlocked, style: style, to: "review-blocked-\(name).png", height: 1500)
            try drawReview(Fixture.reviewDetail, Fixture.reviewReady, style: style, to: "review-ready-\(name).png", height: 1300)
            try drawReview(Fixture.reviewDetail, Fixture.reviewReady, style: style, to: "review-confirm-\(name).png",
                           height: 1300, confirming: true)
            try drawReview(Fixture.reviewDetail, Fixture.reviewBlocked, style: style, to: "review-ready-ax5-\(name).png",
                           size: .accessibility5, height: 2600, only: style == .light)
            for (state, review) in [("releasing", Fixture.releasing), ("released", Fixture.released), ("partial", Fixture.partial)] {
                try drawReview(Fixture.reviewing(review.state), review, style: style,
                               to: "review-\(state)-\(name).png", height: 700)
            }
            // Send Back… and one task in full.
            let fetcher = stub(Fixture.reviewDetail)
            let flightControl = FlightControlModel(fetcher: fetcher)
            let id = Fixture.reviewDetail.summary.id
            let model = flightControl.reviewModel(for: id)
            model.load(Fixture.reviewReady)
            model.sendBack.note = "Split the cache task: the in-memory part and the on-disk part are different jobs."
            model.sendBack.chosen = ["new:t1"]
            let commands = flightControl.commands(for: id)
            try write(screenImage(of: SendBackSheet(model: model, commands: commands, refresh: {}), style: style, size: nil, height: 700),
                      to: "review-sendback-\(name).png")
            flightControl.detailModel(for: id).refresh()
            let screen = NavigationStack {
                ReviewTaskScreen(intake: id, taskID: "new:t1", model: flightControl.detailModel(for: id), review: model,
                                 flightControl: flightControl)
            }
            try write(screenImage(of: screen, style: style, size: nil, height: 700), to: "review-task-\(name).png")
        }
    }

    /// The review's wave map (`ReviewWaveMapView`) on the mockup's three-wave plan: Store open on
    /// wave 2, then Menu items, then Document on wave 3; a dropped row with Undo; and the List
    /// one tap away. Scrolled so the map is on screen, as it is once the summary is read.
    func testDrawWaveMap() throws {
        try begin()
        let map = try XCTUnwrap(ReviewWaveMap(WaveMapFixture.review))
        let cases: [(String, WireReleaseReview, String, ReviewTaskView)] = [
            ("store", WaveMapFixture.review, WaveMapFixture.store, .map),
            ("menu", WaveMapFixture.review, WaveMapFixture.menu, .map),
            ("document", WaveMapFixture.review, WaveMapFixture.document, .map),
            ("settings", WaveMapFixture.review, WaveMapFixture.settings, .map),
            ("dropped", WaveMapFixture.withDrop, WaveMapFixture.surface, .map),
            ("list", WaveMapFixture.review, WaveMapFixture.store, .list),
        ]
        for style in [UIUserInterfaceStyle.light, .dark] {
            for (name, review, focus, view) in cases {
                try drawReview(Fixture.reviewDetail, review, style: style, to: "wavemap-\(name)-\(Self.styleName(style)).png",
                               scrolledBy: 160) { model in
                    model.taskView = view
                    model.hop(to: focus, in: map)
                }
            }
        }
    }

    /// A released plan's live tasks: the map with the blocked store task open, the list, and the
    /// task's screen with the agent's questions half answered.
    func testDrawReleasedLiveTasks() throws {
        try begin()
        var detail = Fixture.reviewing("released")
        detail.blockerReply = true
        let map = try XCTUnwrap(ReviewWaveMap(WaveMapFixture.released))
        for style in [UIUserInterfaceStyle.light, .dark] {
            let name = Self.styleName(style)
            for (view, focus) in [(ReviewTaskView.map, WaveMapFixture.store), (.map, WaveMapFixture.migrate), (.list, WaveMapFixture.store)] {
                try drawReview(detail, WaveMapFixture.released, style: style,
                               to: "released-\(view.rawValue.lowercased())-\(focus.split(separator: ":").last!)-\(name).png",
                               height: 1500) { model in
                    model.taskView = view
                    model.hop(to: focus, in: map)
                }
            }
            let fetcher = stub(detail)
            let flightControl = FlightControlModel(fetcher: fetcher)
            let model = flightControl.reviewModel(for: detail.summary.id)
            model.load(WaveMapFixture.released)
            let fields = WaveMapFixture.storeBlocker.fields!
            var draft = model.blockerDraft(WaveMapFixture.store, for: WaveMapFixture.storeBlocker)
            draft.choose(fields[0].options[0], in: fields[0])
            draft.check(true, fields[1])
            draft.note = "Keep the old global value as the fallback."
            model.setBlockerDraft(draft, for: WaveMapFixture.store)
            flightControl.detailModel(for: detail.summary.id).refresh()
            let screen = NavigationStack {
                ReviewTaskScreen(intake: detail.summary.id, taskID: WaveMapFixture.store,
                                 model: flightControl.detailModel(for: detail.summary.id), review: model, flightControl: flightControl)
            }
            try write(screenImage(of: screen, style: style, size: nil, height: 1500), to: "released-task-blocked-\(name).png")
        }
    }

    /// A released plan with its ETA: the progress line and wave line under Release, the live
    /// badges on the map's rows (store running over its estimate) and the list's, and the wave
    /// span in the page title; then the plan in review with the ETA line over its map.
    func testDrawReleasedProgress() throws {
        try begin()
        var detail = Fixture.reviewing("released")
        detail.blockerReply = true
        var released = WaveMapFixture.releasedWithETA
        released.projectETA?.etaAt = Date().addingTimeInterval(95 * 60)
        let releasedMap = try XCTUnwrap(ReviewWaveMap(released))
        let reviewMap = try XCTUnwrap(ReviewWaveMap(WaveMapFixture.reviewWithETA))
        for style in [UIUserInterfaceStyle.light, .dark] {
            let name = Self.styleName(style)
            for (view, focus) in [(ReviewTaskView.map, WaveMapFixture.surface), (.list, WaveMapFixture.store)] {
                try drawReview(detail, released, style: style, to: "released-progress-\(view.rawValue.lowercased())-\(name).png",
                               height: 1500) { model in
                    model.taskView = view
                    model.hop(to: focus, in: releasedMap)
                }
            }
            try drawReview(Fixture.reviewDetail, WaveMapFixture.reviewWithETA, style: style, to: "review-eta-map-\(name).png",
                           scrolledBy: 160) { $0.hop(to: WaveMapFixture.store, in: reviewMap) }
        }
    }

    /// The redesigned map on the 66-task, 19-wave plan: the whole released screen, wave 1 on its
    /// own (nothing open), cards open on a done, a waiting and the blocked task and on the gate,
    /// the largest Dynamic Type, and the plan in review with a card open and a dropped row.
    func testDrawWaveMapRedesign() throws {
        try begin()
        typealias R = WaveMapReleasedFixture
        var detail = Fixture.reviewing("released")
        detail.blockerReply = true
        let released = R.review
        let shots: [(String, WireReleaseReview, String?, String?, DynamicTypeSize?)] = [
            ("wave1", released, nil, nil, nil),
            ("wave1-ax", released, nil, nil, .accessibility5),
            ("card-done", released, R.finished[0], R.finished[0], nil),
            ("card-blocked", released, R.running, R.running, nil),
            ("card-gate", released, R.gate, R.gate, nil),
            ("card-waiting", released, "lib-105", "lib-105", nil),
            ("card-waiting-ax", released, "lib-105", "lib-105", .accessibility5),
            ("wave4", released, nil, "lib-113", nil),
            ("review", WaveMapFixture.reviewWithETA, nil, nil, nil),
            ("review-card", WaveMapFixture.reviewWithETA, WaveMapFixture.store, WaveMapFixture.store, nil),
            ("review-dropped", WaveMapFixture.withDrop, nil, WaveMapFixture.reset, nil),
        ]
        for style in [UIUserInterfaceStyle.light, .dark] {
            let name = Self.styleName(style)
            try drawReview(detail, released, style: style, to: "screen-released-\(name).png", height: 1500)
            for (shot, review, open, focus, size) in shots {
                try drawMap(review, style: style, open: open, focus: focus, size: size, to: "\(shot)-\(name).png")
            }
        }
    }

    // MARK: - Drawing

    private func drawReview(_ detail: WireIntakeDetail, _ review: WireReleaseReview, style: UIUserInterfaceStyle,
                            to name: String, size: DynamicTypeSize? = nil, height: CGFloat = screenHeight,
                            confirming: Bool = false, only: Bool = true, scrolledBy offset: CGFloat = 0,
                            prepare: (IntakeReviewModel) -> Void = { _ in }) throws {
        guard only else { return }
        let fleet = FleetModel(store: InMemoryPairedMacStore())
        let model = IntakeDetailModel(id: detail.summary.id, fetcher: stub(detail))
        model.refresh()
        let reviewModel = fleet.flightControl.reviewModel(for: detail.summary.id)
        reviewModel.load(review)
        reviewModel.confirmingRelease = confirming
        prepare(reviewModel)
        let view = NavigationStack { IntakeScreen(id: detail.summary.id, model: model, fleet: fleet) }
        try write(screenImage(of: view, style: style, size: size, height: height, scrolledBy: offset), to: name)
    }

    /// The map alone, as the intake screen's list row, so a card can be open from the start.
    private func drawMap(_ review: WireReleaseReview, style: UIUserInterfaceStyle, open: String?, focus: String?,
                         size: DynamicTypeSize?, to name: String) throws {
        let fleet = FleetModel(store: InMemoryPairedMacStore())
        let id = UUID()
        let model = fleet.flightControl.reviewModel(for: id)
        model.load(review)
        let map = try XCTUnwrap(ReviewWaveMap(review))
        if let focus { model.hop(to: focus, in: map) }
        let view = NavigationStack {
            List {
                Section {
                    ReviewWaveMapView(map: map, review: review, intake: id, model: model,
                                      commands: fleet.flightControl.commands(for: id), live: true,
                                      drop: { _ in }, undo: { _ in }, startsOpen: open)
                        .listRowInsets(EdgeInsets(top: 4, leading: 0, bottom: 8, trailing: 0))
                        .listRowBackground(Color.clear)
                        .listRowSeparator(.hidden)
                } header: { Text("Tasks · \(review.tasks.count)") }
            }
        }
        try write(screenImage(of: view, style: style, size: size, height: size == nil ? 900 : 1500), to: name)
    }

    private func draw(intake detail: WireIntakeDetail, style: UIUserInterfaceStyle, size: DynamicTypeSize?,
                      to name: String, height: CGFloat = screenHeight) throws {
        let fleet = FleetModel(store: InMemoryPairedMacStore())
        let model = IntakeDetailModel(id: detail.summary.id, fetcher: stub(detail))
        model.refresh()
        let view = NavigationStack { IntakeScreen(id: detail.summary.id, model: model, fleet: fleet) }
        try write(screenImage(of: view, style: style, size: size, height: height), to: name)
    }

    /// A phone-sized screen: fixed size, one window, and a short run-loop spin so `.task` loads
    /// and the `List`'s cells exist before `drawHierarchy`.
    private func screenImage(of view: some View, style: UIUserInterfaceStyle, size: DynamicTypeSize?,
                             height: CGFloat = screenHeight, scrolledBy offset: CGFloat = 0, settle: TimeInterval = 0.6) -> UIImage {
        let frame = CGRect(x: 0, y: 0, width: Self.width, height: height)
        let controller = UIHostingController(rootView: AnyView(sized(view, size)))
        controller.overrideUserInterfaceStyle = style
        controller.view.backgroundColor = .systemBackground
        controller.view.frame = frame
        // A live visual (a longer settle) gets a window in the app's scene: a card's web view in a
        // lazy stack draws only there. Every other render keeps the plain window it always had.
        let scene = settle > 0.6 ? UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first : nil
        let window = scene.map { UIWindow(windowScene: $0) } ?? UIWindow(frame: frame)
        window.frame = frame
        window.rootViewController = controller
        window.overrideUserInterfaceStyle = style
        if size != nil { window.traitOverrides.preferredContentSizeCategory = .accessibilityExtraExtraExtraLarge }
        window.isHidden = false
        window.layoutIfNeeded()
        // A live visual's web view draws out of process, a beat after the layout.
        let until = Date().addingTimeInterval(settle)
        while Date() < until {
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
            window.layoutIfNeeded()
        }
        // A list longer than the screen, seen a screen at a time: the list's own scroll view,
        // moved before the draw.
        if offset > 0, let list = Self.scrollView(in: controller.view) {
            list.setContentOffset(CGPoint(x: 0, y: offset), animated: false)
            window.layoutIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.4))
        }
        defer { window.isHidden = true }
        return UIGraphicsImageRenderer(size: frame.size).image { _ in
            controller.view.drawHierarchy(in: controller.view.bounds, afterScreenUpdates: true)
        }
    }

    private static func scrollView(in view: UIView) -> UIScrollView? {
        if let scroll = view as? UIScrollView { return scroll }
        for sub in view.subviews { if let found = scrollView(in: sub) { return found } }
        return nil
    }

    private func sized(_ view: some View, _ size: DynamicTypeSize?) -> some View {
        view.environment(\.dynamicTypeSize, size ?? .large)
    }

    /// **Measured in one window, drawn in another** — see `ProseRenderHarness.image(of:style:)`
    /// for why the two passes cannot share a window.
    private func measuredImage(of view: some View, style: UIUserInterfaceStyle, size type: DynamicTypeSize? = nil) -> UIImage {
        let view = sized(view, type)
        let measuring = UIHostingController(rootView: view.frame(width: Self.width))
        measuring.view.frame = CGRect(x: 0, y: 0, width: Self.width, height: 4000)
        let scratch = UIWindow(frame: measuring.view.frame)
        scratch.rootViewController = measuring
        scratch.isHidden = false
        scratch.layoutIfNeeded()
        let height = measuring.sizeThatFits(in: CGSize(width: Self.width, height: .greatestFiniteMagnitude)).height
        print("MEASURED strips \(Self.width)×\(height)")

        let size = CGSize(width: Self.width, height: height)
        let controller = UIHostingController(rootView: view.frame(width: Self.width))
        controller.overrideUserInterfaceStyle = style
        controller.view.backgroundColor = .systemBackground
        controller.view.frame = CGRect(origin: .zero, size: size)
        let window = UIWindow(frame: controller.view.frame)
        window.rootViewController = controller
        window.overrideUserInterfaceStyle = style
        window.isHidden = false
        window.layoutIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.3))
        return UIGraphicsImageRenderer(size: size).image { _ in
            controller.view.drawHierarchy(in: controller.view.bounds, afterScreenUpdates: true)
        }
    }

    /// Writes the PNG and prints its pixel size and how many distinct colours a 24×24 sample
    /// grid found — a blank image is the failure mode (MOBILE-UI), and it samples as 1 or 2.
    private func write(_ image: UIImage, to name: String) throws {
        let url = outputDirectory.appendingPathComponent(name)
        try XCTUnwrap(image.pngData()).write(to: url)
        let cg = try XCTUnwrap(image.cgImage)
        print("RENDERED \(url.path) \(cg.width)×\(cg.height)px scale=\(image.scale) colours=\(sampledColours(cg))")
    }

    private func sampledColours(_ image: CGImage) -> Int {
        let (w, h) = (image.width, image.height)
        var pixels = [UInt8](repeating: 0, count: w * h * 4)
        let drawn = pixels.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(data: buffer.baseAddress, width: w, height: h, bitsPerComponent: 8,
                                          bytesPerRow: w * 4, space: CGColorSpaceCreateDeviceRGB(),
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            context.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        guard drawn else { return -1 }
        var seen = Set<UInt32>()
        for gy in 0..<24 {
            for gx in 0..<24 {
                let (x, y) = (gx * (w - 1) / 23, gy * (h - 1) / 23)
                let i = (y * w + x) * 4
                seen.insert(UInt32(pixels[i]) << 24 | UInt32(pixels[i + 1]) << 16 | UInt32(pixels[i + 2]) << 8 | UInt32(pixels[i + 3]))
            }
        }
        return seen.count
    }

    private static func styleName(_ style: UIUserInterfaceStyle) -> String { style == .dark ? "dark" : "light" }
}

/// Answers every detail request with one fixture (then "unchanged"), and every plan request
/// with `Fixture.plan` — synchronously, so a screen has content by its first layout.
@MainActor
private final class StubFetcher: IntakeFetching, ThreadFetching, ReviewFetching {
    let detail: WireIntakeDetail
    private var served = false
    /// Served for every thread request when set.
    var threadPage: WireThreadPage?

    func intakeThread(_ id: UUID, threadID: UUID, since: Int?, then: @escaping (Result<WireThreadPage, FleetRequestError>) -> Void) {
        then(threadPage.map { .success($0) } ?? .failure(.server(code: "unknown_thread")))
    }
    func intakeReview(_ id: UUID, then: @escaping (Result<WireReleaseReview, FleetRequestError>) -> Void) {
        then(.failure(.disconnected))
    }
    /// Served instead of `Fixture.plan` when set.
    var plan: WireIntakePlan?
    init(detail: WireIntakeDetail) { self.detail = detail }

    func intakeDetail(_ id: UUID, ifNot: String?, then: @escaping (Result<WireIntakeDetail?, FleetRequestError>) -> Void) {
        then(.success(ifNot == detail.etag ? nil : detail))
    }

    func intakePlan(_ id: UUID, checkpoint: Int?, changes: Bool, then: @escaping (Result<WireIntakePlan, FleetRequestError>) -> Void) {
        var plan = self.plan ?? Fixture.plan
        if !changes { plan.added = nil; plan.removed = nil }
        then(.success(plan))
    }
}

/// Serves the render's visual files by `<visual>/<revision>/<path>`, a chunk at a time, as the Mac
/// would. Only `file:` parts: nothing on the phone asks for a snapshot.
@MainActor
private final class RenderVisualFetcher: VisualFetching {
    let files: [String: Data]
    init(files: [String: Data]) { self.files = files }

    func fetchVisual(intake: UUID, visualID: String, revision: Int, part: String, offset: Int64, limit: Int,
                     then completion: @escaping (Result<WireFileChunk, FleetRequestError>) -> Void) -> () -> Void {
        guard let path = WireVisualPart.filePath(in: part), let bytes = files["\(visualID)/\(revision)/\(path)"] else {
            completion(.failure(.server(code: "unknown_file"))); return {}
        }
        let start = min(Int(offset), bytes.count)
        let end = min(bytes.count, start + limit)
        completion(.success(WireFileChunk(path: path, size: Int64(bytes.count), offset: offset, data: bytes.subdata(in: start..<end))))
        return {}
    }
}

/// Never answers (`answer == nil`: the send stays in flight, as when the Mac has not acked), or
/// answers at once with `answer`.
@MainActor
private final class StubCommander: IntakeCommanding {
    let answer: Result<Void, FleetRequestError>?
    init(answer: Result<Void, FleetRequestError>?) { self.answer = answer }

    func sendIntake(_ command: FleetCommand, then: @escaping (Result<Void, FleetRequestError>) -> Void) {
        if let answer { then(answer) }
    }
}

/// Fixture intakes, one per state the spec asks to see. Dates are relative to now so the clocks
/// read like a real run.
@MainActor
private enum Fixture {
    static let project = UUID()
    static let t = Date()
    static func ago(_ s: TimeInterval) -> Date { t.addingTimeInterval(-s) }

    static let states: [(String, WireIntakeDetail)] = [
        ("running", running), ("paused", paused), ("needs-answers", needsAnswers),
        ("awaiting-choice", awaitingChoice), ("failed", failed),
    ]

    static func slots(live: String?, failed: String? = nil) -> [WireSlot] {
        func state(_ id: String, landed: Bool) -> String {
            if id == failed { return "failed" }
            if id == live { return "live" }
            return landed ? "done" : "future"
        }
        return [
            WireSlot(id: "draft-0", name: "Drafts", code: "DRF", state: state("draft-0", landed: true), major: true, checkpoint: 1, duration: 512),
            WireSlot(id: "refine-1", name: "Refine 1", code: "RF1", state: state("refine-1", landed: true), group: "REFINE", checkpoint: 3, duration: 391),
            WireSlot(id: "refine-2", name: "Refine 2", code: "RF2", state: state("refine-2", landed: false), group: "REFINE"),
            WireSlot(id: "refine-3", name: "Refine 3", code: "RF3", state: state("refine-3", landed: false), group: "REFINE"),
            WireSlot(id: "encode-0", name: "Encode", code: "ENC", state: "future", major: true),
            WireSlot(id: "polish-1", name: "Polish 1", code: "PL1", state: "future", group: "POLISH"),
            WireSlot(id: "review-0", name: "Review", code: "REV", state: "future", major: true),
        ]
    }

    static func board(live: String?, failed: String? = nil, caption: String, since: Date?,
                      convergence: WireConvergence?) -> WireBoard {
        WireBoard(slots: slots(live: live, failed: failed), nowName: "Refine 2", nowChip: "ON COURSE",
                  clockCaption: caption, clockSince: since, stopsAt: "Encode", stopSlotID: "encode-0",
                  callingAt: "3 · Encode · Polish 1 · Review", convergence: convergence, defaultPlay: "nextMajor")
    }

    static let rounds: [WireRound] = [
        WireRound(checkpoint: 1, name: "Drafts", code: "DRF", stage: "draft", startedAt: nil, landedAt: ago(1_600),
                  outcome: "fallback", linesAdded: 0, linesRemoved: 0,
                  agents: [WireRoundAgent(role: "drafter", ran: "claude · opus · high", status: "ok"),
                           WireRoundAgent(role: "drafter", ran: "codex · gpt-6-sol · high", status: "substituted",
                                          detail: "fell back to codex · claude returned 529")]),
        WireRound(checkpoint: 3, name: "Refine 1", code: "RF1", stage: "refine", startedAt: ago(1_200), landedAt: ago(809),
                  outcome: "ok", changeCount: 41, linesAdded: 620, linesRemoved: 180,
                  verdicts: WireVerdicts(agreed: 33, somewhat: 6, declined: 2),
                  note: "Tightened the rollback path and split the drain into its own section.",
                  sectionsChanged: ["Approach", "Rollback", "Checks before the flip"],
                  agents: [WireRoundAgent(role: "reviewer", ran: "codex · gpt-6-sol · high", status: "ok"),
                           WireRoundAgent(role: "editor", ran: "claude · opus · high", status: "ok")],
                  notesConsumed: [WireNote(id: UUID(), kind: "mustChange", text: "Say what happens to a job mid-flight.",
                                           quote: "the queue drains", consumed: true, blockIndex: 4)]),
    ]

    static let agents: [WireAgent] = [
        WireAgent(id: "a1", glyph: "running", role: "reviewer", identity: "codex · gpt-6-sol · high",
                  headline: "Checking the drain order against the flag flip", action: "Reading Sources/Queue/Drain.swift",
                  steps: "14 steps", contextFraction: 0.42, startedAt: ago(214), lastEventAt: ago(3)),
        WireAgent(id: "a2", glyph: "done", role: "reviewer", identity: "claude · opus · high",
                  result: "Flagged 9 changes, 2 of them blocking", duration: 391),
        WireAgent(id: "a3", glyph: "running", role: "reviewer", identity: "gemini · 3-pro",
                  headline: "Reviewing the rollback section", action: "Running swift test --filter QueueTests",
                  steps: "6 steps", contextFraction: 0.18, startedAt: ago(400), lastEventAt: ago(128)),
        WireAgent(id: "a4", glyph: "running", role: "editor", identity: "claude · sonnet · medium",
                  headline: "Waiting for reviews", action: "Waiting for reviews", startedAt: ago(90), lastEventAt: ago(41)),
    ]

    static let running = WireIntakeDetail(
        etag: "run", project: project,
        summary: WireIntakeSummary(id: UUID(), title: "Drain the queue before the flag flip", state: "shaping",
                                   needsAttention: false, preset: "fullPlan", now: "Refine 2", runStatus: "running",
                                   clockSince: ago(754), agentsDone: 1, agentsTotal: 4, createdAt: ago(2_000)),
        intent: "Drain the queue before flipping the flag.",
        board: board(live: "refine-2", caption: "IN THE AIR", since: ago(754),
                     convergence: WireConvergence(word: "DIVERGING ↗", amber: true, spark: [41, 52])),
        agents: agents, rounds: rounds,
        questions: WireQuestions(answered: [WireExchange(questions: ["Which flag?"], answers: ["queue_v2"])]),
        pendingNotes: 2, headCheckpoint: 3, servedAt: t)

    static let paused = WireIntakeDetail(
        etag: "paused", project: project,
        summary: WireIntakeSummary(id: UUID(), title: "Split the billing export", state: "shaping",
                                   needsAttention: false, preset: "featurePlan", now: "Refine 2", runStatus: "paused",
                                   clockSince: ago(4_000), createdAt: ago(9_000)),
        intent: "Split the billing export.",
        board: board(live: nil, caption: "PAUSED FOR", since: ago(4_000),
                     convergence: WireConvergence(word: "SETTLING ↘", spark: [41, 12])),
        rounds: rounds, pendingNotes: 0, headCheckpoint: 3, servedAt: t)

    static let needsAnswers = WireIntakeDetail(
        etag: "answers", project: project,
        summary: WireIntakeSummary(id: UUID(), title: "Add retries to the sync worker", state: "needsAnswers",
                                   needsAttention: true, preset: "bead", now: "Clarify 2", questionCount: 3,
                                   createdAt: ago(300)),
        intent: "Add retries to the sync worker.",
        questions: WireQuestions(
            open: ["Should a retry reuse the original request id, or mint a new one so the server logs tell them apart?",
                   "What is the ceiling on attempts?",
                   "Is a 409 retryable?"],
            answered: [WireExchange(questions: ["Which worker — the push or the pull side?", "Is backoff jittered today?"],
                                    answers: ["Pull.", "No, fixed 2 s."])]),
        servedAt: t)

    static let structuredQuestions: WireIntakeDetail = {
        var d = needsAnswers
        d.steer = true
        d.structuredQuestions = true
        d.summary.questionCount = 5
        d.questions = WireQuestions(
            open: [], answered: [WireExchange(questions: ["Which worker?"], answers: ["Pull."])], round: 1,
            structured: [
                WireStructuredQuestion(
                    id: "q1", text: "Should a retry reuse the original request id?", kind: "single",
                    options: [WireOption(id: "reuse", label: "Reuse it", detail: "The server can dedupe."),
                              WireOption(id: "mint", label: "Mint a new one", detail: "Logs tell attempts apart.")],
                    recommended: ["reuse"], allowOther: true),
                WireStructuredQuestion(
                    id: "q2", text: "Which errors are retryable?", kind: "multi",
                    options: [WireOption(id: "timeout", label: "Timeouts"), WireOption(id: "409", label: "409 Conflict"),
                              WireOption(id: "5xx", label: "5xx responses")],
                    recommended: ["timeout", "5xx"], allowOther: true),
                WireStructuredQuestion(
                    id: "q3", text: "Add jitter to the backoff?", kind: "toggle",
                    options: [WireOption(id: "jitter", label: "Yes, add jitter")], recommended: ["jitter"]),
                WireStructuredQuestion(id: "q4", text: "What is the ceiling on attempts?", kind: "text"),
                WireStructuredQuestion(
                    id: "q5", text: "Where should failures be reported?", kind: "single",
                    options: [WireOption(id: "log", label: "The log"), WireOption(id: "pager", label: "The pager")],
                    allowOther: true),
            ],
            digest: "0f1e2d3c4b5a6978")
        return d
    }()

    /// A Feature plan with everything the editor draws: a rotating reviewer, integrator and polisher,
    /// fallbacks, a cross-check agent on a model with no effort levels, and a role billing its own
    /// pool beside an agent with an Account choice.
    static func editorConfig() -> WireRoundConfig {
        func choice(_ agent: String, _ name: String, _ model: String, _ modelName: String, _ effort: String = "high",
                    pool: Bool = false) -> WireModelChoice {
            WireModelChoice(agent: agent, agentName: name, model: model, effort: effort, modelName: modelName,
                            account: pool ? "Work pool" : nil, accountKey: pool ? "pool:work" : nil)
        }
        let codex = choice("codex", "Codex", "gpt-6-sol", "GPT 6 Sol")
        let claude = choice("claude", "Claude", "opus", "Opus 5.5")
        let gemini = choice("gemini", "Gemini", "gemini-3.1-pro-high", "Gemini 3.1 Pro (High)", "")
        let work = choice("claude", "Claude", "opus", "Opus 5.5", pool: true)
        return WireRoundConfig(
            drafters: [WireSeat(choice: codex, persona: "arbiter", fallback: claude),
                       WireSeat(choice: claude, persona: "realist", fallback: codex)],
            synthesizer: WireSeat(choice: codex, persona: "arbiter", fallback: claude),
            reviewer: WireSeat(choice: codex, persona: "general", fallback: claude),
            crossReviewer: WireSeat(choice: gemini, persona: "general"), crossCheck: "firstAndLast",
            integrator: WireSeat(choice: work), encoder: WireSeat(choice: codex),
            polisher: WireSeat(choice: claude), refinementCap: 3, polishCap: 2,
            freshEyesAndDedup: true, defaultPlay: "nextMajor", customized: false,
            reviewers: [WireSeat(choice: codex, persona: "general", fallback: claude),
                        WireSeat(choice: claude, persona: "general", fallback: codex)],
            integrators: [WireSeat(choice: work), WireSeat(choice: codex)],
            polishers: [WireSeat(choice: claude), WireSeat(choice: gemini)])
    }

    static let editorMenu: WireRoundsMenu = {
        let claudeModels = [WireModelOption(id: "opus", name: "Opus 5.5", efforts: ["low", "medium", "high"]),
                            WireModelOption(id: "haiku", name: "Haiku 4.5")]
        let codexModels = [WireModelOption(id: "gpt-6-sol", name: "GPT 6 Sol", efforts: ["medium", "high", "xhigh"])]
        let geminiModels = [WireModelOption(id: "gemini-3.1-pro-high", name: "Gemini 3.1 Pro (High)")]
        return WireRoundsMenu(agents: [
            WireAgentOption(agent: "claude", name: "Claude", models: claudeModels, efforts: ["low", "medium", "high"],
                            planningEffort: "high",
                            defaultChoice: WireModelChoice(agent: "claude", agentName: "Claude", model: "opus", effort: "high"),
                            accounts: WireAccountMenu(defaultTitle: "Project default — Personal", offersChoice: true, options: [
                                WireAccountOption(key: "account:work", title: "Work"),
                                WireAccountOption(key: "pool:work", title: "Work pool", isPool: true)])),
            WireAgentOption(agent: "codex", name: "Codex", models: codexModels, efforts: ["medium", "high", "xhigh"],
                            planningEffort: "high",
                            defaultChoice: WireModelChoice(agent: "codex", agentName: "Codex", model: "gpt-6-sol", effort: "high")),
            WireAgentOption(agent: "gemini", name: "Gemini", models: geminiModels,
                            defaultChoice: WireModelChoice(agent: "gemini", agentName: "Gemini", model: "gemini-3.1-pro-high", effort: "")),
            WireAgentOption(agent: "grok", name: "Grok", reason: "Grok: run `grok login`"),
        ])
    }()

    /// `state` "awaitingChoice" offers Feature plan with the editor's config; "shaping" runs it.
    static func editor(state: String, lock: WireRoundsLock? = nil) -> WireIntakeDetail {
        let config = editorConfig()
        let shaping = state == "shaping"
        return WireIntakeDetail(
            etag: "editor-\(state)-\(lock?.editable == false)", project: project,
            summary: WireIntakeSummary(id: UUID(), title: "Move settings to the new schema", state: state,
                                       needsAttention: !shaping, preset: shaping ? "featurePlan" : nil,
                                       runStatus: shaping ? "paused" : nil, createdAt: ago(600)),
            intent: "Move settings to the new schema.",
            choice: shaping ? nil : WireChoice(recommended: "featurePlan", presets: [
                WirePresetOption(preset: "bead"), WirePresetOption(preset: "featurePlan", config: config)]),
            servedAt: t, steer: true, choose: true, roundConfig: shaping ? config : nil,
            editRounds: true, roundsMenu: editorMenu, roundsLock: lock)
    }

    static let awaitingChoice = WireIntakeDetail(
        etag: "choice", project: project,
        summary: WireIntakeSummary(id: UUID(), title: "Move settings to the new schema", state: "awaitingChoice",
                                   needsAttention: true, createdAt: ago(600)),
        intent: "Move settings to the new schema.",
        questions: WireQuestions(answered: [WireExchange(questions: ["Keep the old keys readable?"], answers: ["For one release."])]),
        choice: WireChoice(recommended: "featurePlan",
                           reason: "Three files and a migration; a sketch would skip the rollback, a full plan is more than it needs.",
                           roundsSummary: "Drafts · 2 refine · review"),
        servedAt: t)

    static let failed = WireIntakeDetail(
        etag: "failed", project: project,
        summary: WireIntakeSummary(id: UUID(), title: "Rewrite the log shipper", state: "failed", needsAttention: true,
                                   preset: "fullPlan", now: "Refine 2", runStatus: "failed", createdAt: ago(5_000)),
        intent: "Rewrite the log shipper.",
        board: board(live: nil, failed: "refine-2", caption: "IN THE AIR", since: nil, convergence: nil),
        rounds: rounds,
        failure: WireFailure(reason: "Every reviewer failed in Refine 2: claude exited 1, codex hit its rate limit twice.",
                             output: "error: rate limit exceeded (429)\nretry-after: 60\nexit status 1"),
        pendingNotes: 1, headCheckpoint: 3, servedAt: t)

    // MARK: Review

    static let reviewID = UUID()

    /// An intake in review, from a Mac that licenses it (`review`).
    static func reviewing(_ state: String = "review") -> WireIntakeDetail {
        var d = WireIntakeDetail(
            etag: "review-\(state)", project: project,
            summary: WireIntakeSummary(id: reviewID, title: "Drain the queue before the flag flip", state: state,
                                       needsAttention: state == "review", preset: "fullPlan", now: "Review",
                                       releasedTaskCount: state == "review" ? nil : 3, createdAt: ago(9_000)),
            intent: "Drain the queue before flipping the flag.",
            board: board(live: nil, caption: "READY FOR", since: ago(300), convergence: WireConvergence(word: "SETTLED", spark: [41, 12])),
            rounds: rounds, pendingNotes: 0, headCheckpoint: 3, servedAt: t)
        d.steer = true
        d.review = true
        return d
    }
    static let reviewDetail = reviewing()

    static func task(_ op: Int, _ title: String, origin: String = "new", priority: Int? = 2, description: String? = nil,
                     acceptance: String? = nil, dropped: Bool = false, drift: WireTaskDrift? = nil, also: Int = 0,
                     revised: Bool = false, edited: Bool = false, waits: Bool = false,
                     dependsOn: [String] = [], neededBy: [String] = []) -> WireReviewTask {
        WireReviewTask(op: op, id: "new:t\(op)", title: title, origin: origin, type: "task", priority: priority,
                       labels: ["queue"], description: description, acceptance: acceptance, isDropped: dropped,
                       undoOp: dropped ? op : nil, alsoDrops: also, drift: drift, revised: revised, reviewEdited: edited,
                       waitsForRelease: waits, dependsOn: dependsOn, neededBy: neededBy)
    }

    static let readyTasks: [WireReviewTask] = [
        task(0, "Pause producers before the flag flips", priority: 1,
             description: "Stop every `Producer` from enqueueing while the flag flips, so nothing starts under the old flag and finishes under the new one.",
             acceptance: "No job is enqueued between `pause(all:)` and `resume(all:)`; a test enqueues from three threads and sees zero.",
             also: 2, revised: true, neededBy: ["Wait for in-flight jobs"]),
        task(1, "Wait for in-flight jobs", priority: 2, edited: true, dependsOn: ["Pause producers before the flag flips"]),
        task(3, "Flip queue_v2", origin: "edit", priority: 2, waits: true),
    ]

    static let readyBase = WireReleaseReview(
        state: "review", summary: "3 new tasks · 1 edit · 2 dependencies", canRelease: true,
        releaseButton: "Release 3 New Tasks",
        confirmation: "Writes 3 new tasks · 1 edit · 2 dependencies · 1 notice (1 session message).",
        tasks: readyTasks)

    static let reviewReady = readyBase

    static let reviewBlocked: WireReleaseReview = {
        var r = readyBase
        r.droppedLine = "1 dropped"
        r.canRelease = false
        r.releaseHelp = "Release is blocked: docs/plans/drain-queue has uncommitted changes. Commit or stash them, then try again."
        r.exportRefusal = "docs/plans/drain-queue has uncommitted changes. Commit or stash them, then try again."
        r.visualWarnings = ["A chart of the queue depth was removed from the plan, so a task no longer cites it."]
        r.tasks = [
            task(4, "Alert when a producer ignores the pause", priority: 1,
                 drift: WireTaskDrift(kind: "drifted", reason: "fd-q2 was open at triage and is in_progress by BlueFalcon now")),
            task(5, "Delete the old drain script", origin: "edit", priority: 3,
                 drift: WireTaskDrift(kind: "impossible", reason: "fd-q9 no longer exists")),
        ] + readyTasks + [
            task(6, "Rename the flag in the dashboards", dropped: true),
        ]
        return r
    }()

    static let releasing = WireReleaseReview(
        state: "releasing", summary: "3 new tasks · 1 edit · 2 dependencies", canRelease: false,
        releaseButton: "Release 3 New Tasks", confirmation: "", canSendBack: false, result: WireReleaseResult())
    static let released = WireReleaseReview(
        state: "released", summary: "3 new tasks · 1 edit · 2 dependencies", canRelease: false,
        releaseButton: "Release 3 New Tasks", confirmation: "", canSendBack: false,
        result: WireReleaseResult(taskCount: 3, warnings: ["BlueFalcon has no Flight Deck session, so the notice went to mail only."]))
    static let partial = WireReleaseReview(
        state: "partiallyReleased", summary: "3 new tasks · 1 edit · 2 dependencies", canRelease: false,
        releaseButton: "Release 3 New Tasks", confirmation: "", canSendBack: false,
        result: WireReleaseResult(taskCount: 2, error: "br create failed: the database is locked."))

    /// `detail` from a Mac that takes commands: `steer`, the board's controls with `enabled` live,
    /// and a Refine cycle of five that both ± act on.
    static func steering(_ detail: WireIntakeDetail, enabled: [String], halt: String? = nil) -> WireIntakeDetail {
        var d = detail
        d.steer = true
        d.halt = halt
        d.etag += "-steer-\(enabled.joined())-\(halt ?? "")"
        d.board?.controls = WireControls(enabled: enabled, extendStage: "refine", trimStage: "refine",
                                         cycleName: "Refine", cyclePlanned: 5)
        return d
    }

    static let markdown = """
    # Drain the queue before the flag flip

    ## Goal

    Flip `queue_v2` without losing a job. A job that starts under the old flag and finishes under the new one writes a row neither side can read.

    ## Approach

    Stop intake, then wait until **the queue drains** — check `queue.isEmpty`, not `queue.count == 0`, which races.

    - Pause the producers with `Producer.pause(all:)`.
    - Wait for in-flight jobs, with a ceiling of five minutes.

    ## Rollback

    If the drain times out, resume the producers and leave the flag where it was. Nothing has been written under the new flag yet, so there is nothing to undo.

    ### Checks before the flip

    Compare the row counts on both sides and refuse to flip on a mismatch.
    """

    static let plan = WireIntakePlan(
        checkpoint: 3, roundName: "Refine 1", editsVersion: "v1", markdown: markdown,
        outline: [
            WireSection(heading: "Drain the queue before the flag flip", level: 1, blockIndex: 0, churn: [12, 2]),
            WireSection(heading: "Goal", level: 2, blockIndex: 1, churn: [4, 0], settledSince: "Refine 1"),
            WireSection(heading: "Approach", level: 2, blockIndex: 3, churn: [30, 22], diverging: true),
            WireSection(heading: "Rollback", level: 2, blockIndex: 7, churn: [18, 9]),
            WireSection(heading: "Checks before the flip", level: 3, blockIndex: 9, churn: [0, 6]),
        ],
        notes: [
            WireNote(id: UUID(), kind: "question", text: "Five minutes from when — the pause or the last enqueue?",
                     quote: "a ceiling of five minutes", section: "Approach", blockIndex: 6),
            WireNote(id: UUID(), kind: "comment", text: "", quote: "the queue drains", section: "Approach", blockIndex: 4),
            WireNote(id: UUID(), kind: "mustChange", text: "Say who gets paged.", quote: "resume the producers",
                     section: "Rollback", consumed: true, blockIndex: 8),
            WireNote(id: UUID(), kind: "comment", text: "The old wording about batch jobs went missing.",
                     quote: "batch jobs are retried", section: "Approach", blockIndex: nil),
        ],
        added: [5, 6],
        removed: [WireRemovedBlock(after: 4, text: "Batch jobs are retried by the scheduler, so they can be ignored.")])
}
