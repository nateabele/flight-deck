import XCTest
import FleetKit
import IntakeKit
@testable import FlightDeck

/// Records what the service asked of the runner, instead of spawning `fd-abduco` — copied from
/// `IntakeDetailProjectionTests`, whose copy is private to its file.
@MainActor
private final class FakeRunnerController: IntakeRunnerControlling {
    var running: Set<UUID> = []
    var socketDirectory: URL = FileManager.default.temporaryDirectory
    func ensureRunning(_ id: UUID) -> Result<Void, RunnerStartError> { .success(()) }
    func isRunning(_ id: UUID, tape: Tape?) -> Bool { running.contains(id) }
    func reap(_ id: UUID) {}
    func socketPath(for id: UUID) -> String {
        socketDirectory.appendingPathComponent("intake-\(id.uuidString.lowercased()).sock").path
    }
}

/// `br`/`bv` answer nothing; no test here reaches them.
private final class SilentProcessRunner: FlywheelProcessRunner, @unchecked Sendable {
    func run(_ exe: String, _ args: [String], cwd: String?) async throws -> (stdout: String, exitCode: Int32) { ("", 127) }
}

/// A triage harness that never answers — no test here starts a turn, and one must never spawn.
private final class InertHeadlessRunner: HeadlessRunner, @unchecked Sendable {
    func run(_ command: (executable: String, arguments: [String], unsetEnvironment: [String]),
             cwd: URL) async throws -> (stdout: Data, stderr: String, exitCode: Int32) {
        (Data(), "", 1)
    }
}

/// The phone's steer commands as the Mac applies them (spec §6.5): validated against the same
/// `TransportRules` the desktop bar reads, refused with a named code, and idempotent per token —
/// a retry after a lost ack must not queue a second Step or a second copy of a note.
@MainActor
final class IntakePhoneCommandTests: XCTestCase {
    private var root: URL!
    private var runner: FakeRunnerController!
    private var clockNow = Date(timeIntervalSince1970: 1_800_000_000)

    override func setUp() {
        super.setUp()
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("IntakePhoneCommandTests-\(UUID())", isDirectory: true)
        runner = FakeRunnerController()
        runner.socketDirectory = root
    }
    override func tearDown() {
        try? FileManager.default.removeItem(at: root)
        super.tearDown()
    }

    // MARK: fixtures (from IntakeDetailProjectionTests)

    private func makeService(available: AvailableModels = .defaults) async -> IntakeService {
        let svc = IntakeService(store: IntakeStore(root: root), headless: InertHeadlessRunner(),
                                processRunner: SilentProcessRunner(),
                                triageSettings: TriageSettings(agent: .codex, model: "m1", effort: "high"),
                                availableModels: available, runner: runner,
                                inject: { _, _, _, _ in true }, hasSession: { _, _ in false },
                                now: { [unowned self] in self.clockNow },
                                readFile: { try? Data(contentsOf: $0) },
                                announce: { _ in })
        await svc.launchRecovery?.value
        for i in svc.intakes { await svc.convergenceFold(for: i.id)?.value }
        svc.pollTapes()
        return svc
    }

    /// Seeded with the Full-plan preset, whose reviewer and polisher give + and − a stage.
    @discardableResult
    private func seed(_ state: IntakeState) throws -> Intake {
        var i = Intake(projectPath: "/p", intent: "Plan the thing")
        i.state = state
        i.recommended = .fullPlan
        i.chosenPreset = .fullPlan
        i.roundConfig = PresetExpansion.config(for: .fullPlan, available: .defaults)
        try IntakeStore(root: root).save(i)
        return i
    }

    private func tapeStore(_ id: UUID) -> TapeStore {
        TapeStore(intakeDirectory: IntakeStore(root: root).directory(for: id))
    }

    private func updateTape(_ id: UUID, _ change: (inout Tape) -> Void) throws {
        var tape = tapeStore(id).loadTape()
        change(&tape)
        try tapeStore(id).saveTape(tape)
    }

    private func writeCheckpointFile(_ id: UUID, checkpoint: Int, _ name: String, _ text: String) throws {
        let dir = tapeStore(id).checkpointDirectory(checkpoint)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data(text.utf8).write(to: dir.appendingPathComponent(name))
    }

    private func commandLines(_ id: UUID) -> Int {
        guard let data = try? Data(contentsOf: tapeStore(id).commandsURL) else { return 0 }
        return String(decoding: data, as: UTF8.self).split(separator: "\n").count
    }

    private func seedTape(_ status: RunnerStatus) throws -> Intake {
        let i = try seed(.shaping)
        try updateTape(i.id) { tape in
            tape.status = status
            if status == .running { tape.roundInProgress = PlannedRound(stage: .draft, round: 0, major: true) }
        }
        return i
    }

    private static let plan = "# P\n\n## 1. Scope\n\nKeep **account sign-in** in scope.\n\nShip the rest later."
    private static let phrase = "Keep **account sign-in** in scope."

    /// A shaping intake whose checkpoint 1 holds `plan`, and the block index of `phrase` in it.
    private func seedPlan(_ plan: String = plan, phrase: String = phrase) throws -> (Intake, Int) {
        let i = try seed(.shaping)
        try updateTape(i.id) { tape in
            tape.status = .paused
            tape.checkpoints = [Checkpoint(id: 1, stage: .synthesis, round: 0, major: true, createdAt: self.clockNow)]
        }
        try writeCheckpointFile(i.id, checkpoint: 1, "plan.md", plan)
        let block = try XCTUnwrap(PlanBlocks.split(plan).blocks.first { $0.text == phrase }?.index)
        return (i, block)
    }

    /// The notes queued in `commands.jsonl`, withdrawals applied — notes are not folded into the
    /// published tape until a runner acks them, and no runner runs here.
    private func queuedNotes(_ id: UUID) -> [PlanNote] {
        tapeStore(id).commands(after: 0).reduce(into: []) { notes, queued in
            switch queued.command {
            case .note(let note): notes.append(note)
            case .removeNote(let withdrawn): notes.removeAll { $0.id == withdrawn }
            default: break
            }
        }
    }

    // MARK: transport

    // MARK: intake.create

    func testCreateCapturesUnderThePhonesIdAndTriages() async throws {
        let svc = await makeService()
        let id = UUID()
        XCTAssertNil(svc.phoneCreate(id, token: UUID(), project: "/p", intent: "Add dark mode"))
        let made = try XCTUnwrap(svc.intakes.first { $0.id == id })
        XCTAssertEqual(made.intent, "Add dark mode")
        XCTAssertEqual(made.state, .triaging)
        XCTAssertEqual(made.projectPath, IntakeService.projectKey("/p"))
    }

    /// A retry after a lost ack — same token, or a new one from a phone that restarted — meets
    /// the intake its first delivery made, and is acked without making a second.
    func testCreateIsIdempotentPerIdAndNeverOverwrites() async throws {
        let svc = await makeService()
        let id = UUID(), token = UUID()
        XCTAssertNil(svc.phoneCreate(id, token: token, project: "/p", intent: "first"))
        XCTAssertNil(svc.phoneCreate(id, token: token, project: "/p", intent: "first"))
        XCTAssertNil(svc.phoneCreate(id, token: UUID(), project: "/p", intent: "second"))
        XCTAssertEqual(svc.intakes.filter { $0.id == id }.count, 1)
        XCTAssertEqual(svc.intakes.first { $0.id == id }?.intent, "first")
    }

    func testCreateRefusesBlankIntentAndLeavesTheTokenUsable() async throws {
        let svc = await makeService()
        let id = UUID(), token = UUID()
        XCTAssertEqual(svc.phoneCreate(id, token: token, project: "/p", intent: " \n "), "empty_intent")
        XCTAssertTrue(svc.intakes.isEmpty)
        XCTAssertNil(svc.phoneCreate(id, token: token, project: "/p", intent: "now with words"))
        XCTAssertEqual(svc.intakes.count, 1)
    }

    // MARK: named paths

    /// A project folder, and a file outside it that a request can name.
    private func namedFixture() throws -> (project: String, outside: URL) {
        let project = root.appendingPathComponent("project", isDirectory: true)
        let elsewhere = root.appendingPathComponent("elsewhere", isDirectory: true)
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: elsewhere, withIntermediateDirectories: true)
        let outside = elsewhere.appendingPathComponent("CONTEXT.md")
        try Data("context".utf8).write(to: outside)
        // realpath, as the check reports it: `/var/folders` is `/private/var/folders`.
        let real = try XCTUnwrap(realpath(outside.path, nil).map { p in defer { free(p) }; return String(cString: p) })
        return (project.path, URL(fileURLWithPath: real))
    }

    /// Refused with its code and nothing made: no intake, no file, and the phone's minted id and
    /// token stay clean for the resubmission that carries the approved list.
    func testCreateNamingFilesOutsideTheProjectIsRefusedAndMakesNothing() async throws {
        let (project, outside) = try namedFixture()
        let svc = await makeService()
        let id = UUID(), token = UUID()
        XCTAssertEqual(svc.phoneCreate(id, token: token, project: project, intent: "Read \(outside.path) first"),
                       "named_paths_outside")
        XCTAssertTrue(svc.intakes.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: IntakeStore(root: root).directory(for: id).path))
        XCTAssertEqual(svc.namedPathsOutside(intent: "Read \(outside.path) first", project: project).count, 1)

        XCTAssertNil(svc.phoneCreate(id, token: token, project: project, intent: "Read \(outside.path) first",
                                     allowedNamedPaths: [outside.path]), "the same id and token, now approved")
        let made = try XCTUnwrap(svc.intakes.first { $0.id == id })
        XCTAssertEqual(made.namedPaths.count, 1)
        XCTAssertTrue(made.namedPaths[0].hasSuffix("/elsewhere/CONTEXT.md"))
    }

    /// The grant is the list the person saw: a path in the request that is not on it is asked about again.
    func testOnlyThePathsOnTheApprovedListAreGrantedAndANewOneIsRefusedAgain() async throws {
        let (project, outside) = try namedFixture()
        let other = outside.deletingLastPathComponent().appendingPathComponent("OTHER.md")
        try Data("o".utf8).write(to: other)
        let other2 = outside.deletingLastPathComponent().appendingPathComponent("OTHER.md")
        let svc = await makeService()
        let intent = "Read \(outside.path) and \(other2.path)"
        // Approved only the first: the second is "new" to the person.
        let refusal = svc.capture(intent: intent, project: project, allowedNamedPaths: [outside.path])
        XCTAssertEqual(refusal, .outside([outside.path, other2.path]), "the whole list is shown again to approve")
        XCTAssertTrue(svc.intakes.isEmpty)
        XCTAssertNil(svc.capture(intent: intent, project: project, allowedNamedPaths: [outside.path, other2.path]))
        XCTAssertEqual(svc.intakes.first { $0.intent == intent }?.namedPaths, [outside.path, other2.path])
        // A path approved but no longer named grants nothing it was not asked for.
        XCTAssertNil(svc.capture(intent: "Read \(outside.path)", project: project, allowedNamedPaths: [outside.path, "/etc/hosts"]))
        XCTAssertEqual(svc.intakes.first { $0.intent == "Read \(outside.path)" }?.namedPaths, [outside.path])
    }

    func testAPathThatIsNeverSharedIsRefusedEvenWithAnApprovalAndNothingIsMade() async throws {
        let (project, _) = try namedFixture()
        let svc = await makeService()
        let key = NSHomeDirectory() + "/.ssh/id_ed25519"
        let detection = NamedPaths.Detection(denied: [.init(path: key, reason: "your SSH keys")])
        let refusal = svc.capture(intent: "Read \(key)", project: project, allowedNamedPaths: [key], detection: detection)
        XCTAssertEqual(refusal?.code, "named_path_denied")
        XCTAssertTrue(refusal?.message.contains("\(key): it is your SSH keys") == true, refusal?.message ?? "")
        XCTAssertEqual(NamedPathsRefusal.paths(inMessage: refusal?.message ?? ""), [key])
        XCTAssertTrue(svc.intakes.isEmpty)
        let unchecked = svc.capture(intent: "Read /Volumes/X/a", project: project, detection: .init(unchecked: ["/Volumes/X/a"]))
        XCTAssertEqual(unchecked?.code, "named_path_unchecked")
        XCTAssertTrue(unchecked?.message.contains("/Volumes/X/a") == true)
    }

    /// An older phone cannot answer the refusal, so it is never given one: its create lands with no grant.
    func testAClientThatDidNotClaimNamedPathsCreatesWithNoGrantAndANewOneIsRefused() async throws {
        let (project, outside) = try namedFixture()
        let svc = await makeService()
        let intent = "Read \(outside.path) first"
        let old = UUID()
        XCTAssertNil(svc.phoneCreate(old, token: UUID(), project: project, intent: intent, enforcesNamedPaths: false))
        XCTAssertEqual(try XCTUnwrap(svc.intakes.first { $0.id == old }).namedPaths, [], "no grant")
        let new = UUID()
        XCTAssertEqual(svc.phoneCreate(new, token: UUID(), project: project, intent: intent, enforcesNamedPaths: true), "named_paths_outside")
        XCTAssertNil(svc.intakes.first { $0.id == new })
        // Denied paths cannot reach an old client either: it creates with no grant at all.
        let key = NSHomeDirectory() + "/.ssh/id_ed25519"
        XCTAssertNil(svc.phoneCreate(UUID(), token: UUID(), project: project, intent: "x \(key)", enforcesNamedPaths: false,
                                     detection: .init(denied: [.init(path: key, reason: "your SSH keys")])))
    }

    /// IntakeKit builds the message and FleetKit reads it: the two must agree.
    func testTheRefusalMessageIsReadBackByTheFleetKitSide() async throws {
        let (project, outside) = try namedFixture()
        let svc = await makeService()
        let refusal = try XCTUnwrap(svc.phoneCreateRefusal(UUID(), token: UUID(), project: project, intent: "Read \(outside.path)"))
        XCTAssertEqual(refusal.code, "named_paths_outside")
        let carried = NamedPathsRefusal.carried(code: refusal.code, message: refusal.message)
        XCTAssertEqual(NamedPathsRefusal.paths(in: carried), [outside.path])
        XCTAssertEqual(NamedPathsRefusal.paths(inMessage: refusal.message ?? ""), NamedPaths.paths(inMessage: refusal.message ?? ""))
    }

    func testTheDesktopsCaptureRefusesTheSameWayAndAnApprovedOneKeepsTheGrantOnDisk() async throws {
        let (project, outside) = try namedFixture()
        let svc = await makeService()
        let intent = "Read \(outside.path) first"
        XCTAssertEqual(svc.capture(intent: intent, project: project), .outside([outside.path]))
        XCTAssertTrue(svc.intakes.isEmpty)
        XCTAssertNil(svc.capture(intent: "Add dark mode", project: project), "nothing named, nothing refused")
        XCTAssertNil(svc.capture(intent: intent, project: project, allowedNamedPaths: [outside.path]))
        let granted = try XCTUnwrap(svc.intakes.first { $0.intent == intent })
        let saved = try Data(contentsOf: IntakeStore(root: root).directory(for: granted.id).appendingPathComponent("intake.json"))
        XCTAssertTrue(String(decoding: saved, as: UTF8.self).contains("namedPaths"))
        XCTAssertEqual(try XCTUnwrap(svc.intakes.first { $0.intent == "Add dark mode" }).namedPaths, [])
    }

    func testAPauseWhileRunningIsQueued() async throws {
        let i = try seedTape(.running)
        let svc = await makeService()
        let before = commandLines(i.id)
        XCTAssertNil(svc.phoneTape(i.id, token: UUID(), command: "pause", stage: nil))
        XCTAssertEqual(svc.halts[i.id]?.kind, .pause)
        XCTAssertEqual(commandLines(i.id), before + 1)
    }

    func testARepeatedTokenAcksWithoutSendingAgain() async throws {
        let i = try seedTape(.paused)
        let svc = await makeService()
        let before = commandLines(i.id)
        let token = UUID()
        XCTAssertNil(svc.phoneTape(i.id, token: token, command: "step", stage: nil))
        XCTAssertNil(svc.phoneTape(i.id, token: token, command: "step", stage: nil), "a retry is acked")
        XCTAssertEqual(commandLines(i.id), before + 1, "but not applied twice")
    }

    func testAKeyTheRulesDisallowIsRefused() async throws {
        let failed = try seedTape(.failed)
        let running = try seedTape(.running)
        let svc = await makeService()
        XCTAssertEqual(svc.phoneTape(failed.id, token: UUID(), command: "nextMajor", stage: nil), "not_allowed")
        XCTAssertEqual(svc.phoneTape(running.id, token: UUID(), command: "step", stage: nil), "not_allowed")
        XCTAssertEqual(svc.phoneTape(running.id, token: UUID(), command: "rewind", stage: nil), "unknown_command")
    }

    func testExtendNeedsTheRulesStage() async throws {
        let i = try seedTape(.paused)
        let svc = await makeService()
        XCTAssertEqual(svc.phoneTape(i.id, token: UUID(), command: "extend", stage: "polish"), "not_allowed")
        XCTAssertNil(svc.phoneTape(i.id, token: UUID(), command: "extend", stage: "refine"))
    }

    /// A refused command does not burn its token: the corrected retry with the same token applies.
    func testARefusalLeavesTheTokenUsable() async throws {
        let i = try seedTape(.paused)
        let svc = await makeService()
        let token = UUID()
        let before = commandLines(i.id)
        XCTAssertEqual(svc.phoneTape(i.id, token: token, command: "extend", stage: "polish"), "not_allowed")
        XCTAssertNil(svc.phoneTape(i.id, token: token, command: "extend", stage: "refine"))
        XCTAssertEqual(commandLines(i.id), before + 1)
    }

    func testANonShapingIntakeHasMovedOn() async throws {
        let review = try seed(.review)
        let svc = await makeService()
        XCTAssertEqual(svc.phoneTape(review.id, token: UUID(), command: "pause", stage: nil), "intake_moved_on")
        XCTAssertEqual(svc.phoneTape(UUID(), token: UUID(), command: "pause", stage: nil), "unknown_intake")
        XCTAssertEqual(svc.phoneDefaultPlay(review.id, token: UUID(), mode: "step"), "intake_moved_on")
        XCTAssertEqual(svc.phoneNote(review.id, token: UUID(), noteID: UUID(), kind: "comment", text: "x",
                                     checkpoint: nil, block: nil, quote: nil), "intake_moved_on")
        XCTAssertEqual(svc.phoneRemoveNote(review.id, token: UUID(), noteID: UUID()), "intake_moved_on")
    }

    func testDefaultPlay() async throws {
        let i = try seedTape(.paused)
        let svc = await makeService()
        XCTAssertNil(svc.phoneDefaultPlay(i.id, token: UUID(), mode: "toReview"))
        XCTAssertEqual(svc.intakes.first { $0.id == i.id }?.roundConfig?.defaultPlay, .toReview)
        XCTAssertEqual(svc.phoneDefaultPlay(i.id, token: UUID(), mode: "sideways"), "unknown_mode")
    }

    // MARK: fidelity

    /// An intake waiting on the choice, as triage leaves it: recommended, nothing chosen.
    @discardableResult
    private func seedChoice(_ state: IntakeState) throws -> Intake {
        var i = Intake(projectPath: "/p", intent: "Plan the thing")
        i.state = state
        i.recommended = .featurePlan
        try IntakeStore(root: root).save(i)
        return i
    }

    func testChoosingAFidelityRunsTheStockConfigThroughChoose() async throws {
        let i = try seedChoice(.awaitingChoice)
        let svc = await makeService()
        XCTAssertNil(svc.phoneChoose(i.id, token: UUID(), preset: "sketch"))
        let after = try XCTUnwrap(svc.intakes.first { $0.id == i.id })
        XCTAssertEqual(after.state, .shaping)
        XCTAssertEqual(after.chosenPreset, .sketch)
        XCTAssertEqual(after.roundConfig, PresetExpansion.config(for: .sketch, available: .defaults))
    }

    func testAParkedIntakeCanBeChosenFromThePhone() async throws {
        let i = try seedChoice(.parked)
        let svc = await makeService()
        XCTAssertNil(svc.phoneChoose(i.id, token: UUID(), preset: "fullPlan"))
        XCTAssertEqual(svc.intakes.first { $0.id == i.id }?.chosenPreset, .fullPlan)
    }

    func testAChoiceIsRefusedOnceTheIntakeHasMovedOn() async throws {
        let shaping = try seed(.shaping), review = try seed(.review)
        let svc = await makeService()
        XCTAssertEqual(svc.phoneChoose(shaping.id, token: UUID(), preset: "sketch"), "intake_moved_on")
        // Review takes Single task on the Mac; the phone offers no choice there.
        XCTAssertEqual(svc.phoneChoose(review.id, token: UUID(), preset: "bead"), "intake_moved_on")
        XCTAssertEqual(svc.phoneChoose(UUID(), token: UUID(), preset: "sketch"), "unknown_intake")
    }

    func testAnUnknownFidelityIsRefusedWithoutBurningTheToken() async throws {
        let i = try seedChoice(.awaitingChoice)
        let svc = await makeService()
        let token = UUID()
        XCTAssertEqual(svc.phoneChoose(i.id, token: token, preset: "enormous"), "unknown_preset")
        XCTAssertEqual(svc.intakes.first { $0.id == i.id }?.state, .awaitingChoice)
        XCTAssertNil(svc.phoneChoose(i.id, token: token, preset: "sketch"))
    }

    func testAPlanningFidelityWithNoAgentIsRefusedNotFailed() async throws {
        let i = try seedChoice(.awaitingChoice)
        let svc = await makeService(available: AvailableModels(choices: [:]))
        XCTAssertEqual(svc.phoneChoose(i.id, token: UUID(), preset: "fullPlan"), "no_agents")
        XCTAssertEqual(svc.intakes.first { $0.id == i.id }?.state, .awaitingChoice)
    }

    func testARetriedChoiceUnderTheSameTokenIsAckedOnce() async throws {
        let i = try seedChoice(.awaitingChoice)
        let svc = await makeService()
        let token = UUID()
        XCTAssertNil(svc.phoneChoose(i.id, token: token, preset: "sketch"))
        let lines = commandLines(i.id)
        XCTAssertNil(svc.phoneChoose(i.id, token: token, preset: "sketch"))
        XCTAssertEqual(commandLines(i.id), lines)
    }

    // MARK: notes

    func testANoteOnAPhraseAnchorsToThatPhrase() async throws {
        let (i, block) = try seedPlan()
        let svc = await makeService()
        let noteID = UUID()
        XCTAssertNil(svc.phoneNote(i.id, token: UUID(), noteID: noteID, kind: "mustChange", text: "No.",
                                   checkpoint: 1, block: block, quote: "account sign-in in scope"))
        let note = try XCTUnwrap(queuedNotes(i.id).first { $0.id == noteID })
        XCTAssertEqual(note.kind, .mustChange)
        XCTAssertEqual(note.note, "No.")
        XCTAssertEqual(note.anchor?.quote, "account sign-in** in scope")
        XCTAssertEqual(note.anchor?.checkpoint, 1)
    }

    func testAPhraseNotFoundAnchorsToTheWholeBlock() async throws {
        let (i, block) = try seedPlan()
        let svc = await makeService()
        let noteID = UUID()
        XCTAssertNil(svc.phoneNote(i.id, token: UUID(), noteID: noteID, kind: "comment", text: "Hm.",
                                   checkpoint: 1, block: block, quote: "not in the text"))
        XCTAssertEqual(queuedNotes(i.id).first { $0.id == noteID }?.anchor?.quote, Self.phrase)
    }

    /// An earlier block that merely CONTAINS this block's text must not be taken for it: the
    /// phrase "TBD" on `- TBD` anchors in that item, not inside `- TBD later` above it.
    func testAnEarlierBlockContainingTheTextIsNotTheBlock() async throws {
        let (i, block) = try seedPlan("# P\n\n- TBD later\n- TBD\n\nEnd.", phrase: "- TBD")
        let svc = await makeService()
        let noteID = UUID()
        XCTAssertNil(svc.phoneNote(i.id, token: UUID(), noteID: noteID, kind: "comment", text: "Which?",
                                   checkpoint: 1, block: block, quote: "TBD"))
        let anchor = try XCTUnwrap(queuedNotes(i.id).first { $0.id == noteID }?.anchor)
        XCTAssertEqual(anchor.quote, "TBD")
        XCTAssertTrue(anchor.prefix.hasSuffix("- TBD later\n- "), "anchored inside the wrong block: \(anchor.prefix)")
        XCTAssertTrue(anchor.suffix.hasPrefix("\n\nEnd."), "anchored inside the wrong block: \(anchor.suffix)")
    }

    /// Two identical items: a note on the second anchors to the second.
    func testTheSecondOfTwoIdenticalBlocksIsTheSecond() async throws {
        let plan = "# P\n\n- TBD\n- TBD\n\nEnd."
        let (i, _) = try seedPlan(plan, phrase: "- TBD")
        let second = try XCTUnwrap(PlanBlocks.split(plan).blocks.last { $0.text == "- TBD" }?.index)
        let svc = await makeService()
        let noteID = UUID()
        XCTAssertNil(svc.phoneNote(i.id, token: UUID(), noteID: noteID, kind: "comment", text: "This one.",
                                   checkpoint: 1, block: second, quote: "TBD"))
        let anchor = try XCTUnwrap(queuedNotes(i.id).first { $0.id == noteID }?.anchor)
        XCTAssertTrue(anchor.prefix.hasSuffix("- TBD\n- "), "anchored to the first item: \(anchor.prefix)")
        XCTAssertTrue(anchor.suffix.hasPrefix("\n\nEnd."))
    }

    /// A blank quote is no phrase at all: the whole block, the same as a nil quote.
    func testABlankQuoteAnchorsToTheWholeBlock() async throws {
        let (i, block) = try seedPlan()
        let svc = await makeService()
        let noteID = UUID()
        XCTAssertNil(svc.phoneNote(i.id, token: UUID(), noteID: noteID, kind: "comment", text: "Hm.",
                                   checkpoint: 1, block: block, quote: "  "))
        XCTAssertEqual(queuedNotes(i.id).first { $0.id == noteID }?.anchor?.quote, Self.phrase)
    }

    func testAPlanWideNoteHasNoAnchor() async throws {
        let (i, _) = try seedPlan()
        let svc = await makeService()
        let noteID = UUID()
        XCTAssertNil(svc.phoneNote(i.id, token: UUID(), noteID: noteID, kind: "comment", text: "Overall fine.",
                                   checkpoint: nil, block: nil, quote: nil))
        let note = try XCTUnwrap(queuedNotes(i.id).first { $0.id == noteID })
        XCTAssertNil(note.anchor)
    }

    func testAHighlightMayBeEmptyButACommentOnAQuestionMayNot() async throws {
        let (i, block) = try seedPlan()
        let svc = await makeService()
        XCTAssertNil(svc.phoneNote(i.id, token: UUID(), noteID: UUID(), kind: "comment", text: "",
                                   checkpoint: 1, block: block, quote: nil))
        XCTAssertEqual(svc.phoneNote(i.id, token: UUID(), noteID: UUID(), kind: "question", text: "  ",
                                     checkpoint: 1, block: block, quote: nil), "empty_note")
        XCTAssertEqual(svc.phoneNote(i.id, token: UUID(), noteID: UUID(), kind: "shout", text: "x",
                                     checkpoint: nil, block: nil, quote: nil), "unknown_kind")
    }

    func testBadBlockAndCheckpoint() async throws {
        let (i, _) = try seedPlan()
        let svc = await makeService()
        XCTAssertEqual(svc.phoneNote(i.id, token: UUID(), noteID: UUID(), kind: "comment", text: "x",
                                     checkpoint: 1, block: 999, quote: nil), "unknown_block")
        XCTAssertEqual(svc.phoneNote(i.id, token: UUID(), noteID: UUID(), kind: "comment", text: "x",
                                     checkpoint: 999, block: 0, quote: nil), "unknown_checkpoint")
    }

    func testARepeatedNoteTokenAddsOneNote() async throws {
        let (i, _) = try seedPlan()
        let svc = await makeService()
        let before = commandLines(i.id)
        let token = UUID()
        for _ in 0..<2 {
            XCTAssertNil(svc.phoneNote(i.id, token: token, noteID: UUID(), kind: "comment", text: "Once.",
                                       checkpoint: nil, block: nil, quote: nil))
        }
        XCTAssertEqual(commandLines(i.id), before + 1)
    }

    /// The backstop behind the phone's token: a note id already pending is the same note, even
    /// under a fresh token (a retry whose token the phone lost), so it is acked, not queued twice.
    func testARepeatedNoteIDUnderANewTokenAddsOneNote() async throws {
        let (i, _) = try seedPlan()
        let svc = await makeService()
        let before = commandLines(i.id)
        let noteID = UUID()
        for _ in 0..<2 {
            XCTAssertNil(svc.phoneNote(i.id, token: UUID(), noteID: noteID, kind: "comment", text: "Once.",
                                       checkpoint: nil, block: nil, quote: nil))
        }
        XCTAssertEqual(commandLines(i.id), before + 1)
        XCTAssertEqual(queuedNotes(i.id).filter { $0.id == noteID }.count, 1)
    }

    /// A retry after a lost ack finds the state its own first delivery changed — the note is
    /// already gone — and must still be acked, not refused as consumed.
    func testARetriedRemoveIsAckedNotRefused() async throws {
        let (i, _) = try seedPlan()
        let svc = await makeService()
        let noteID = UUID()
        XCTAssertNil(svc.phoneNote(i.id, token: UUID(), noteID: noteID, kind: "comment", text: "Drop me.",
                                   checkpoint: nil, block: nil, quote: nil))
        let token = UUID()
        XCTAssertNil(svc.phoneRemoveNote(i.id, token: token, noteID: noteID))
        let before = commandLines(i.id)
        XCTAssertNil(svc.phoneRemoveNote(i.id, token: token, noteID: noteID))
        XCTAssertEqual(commandLines(i.id), before)
    }

    func testRemovingAPendingNoteAndAConsumedOne() async throws {
        let (i, _) = try seedPlan()
        let svc = await makeService()
        let noteID = UUID()
        XCTAssertNil(svc.phoneNote(i.id, token: UUID(), noteID: noteID, kind: "comment", text: "Drop me.",
                                   checkpoint: nil, block: nil, quote: nil))
        XCTAssertNil(svc.phoneRemoveNote(i.id, token: UUID(), noteID: noteID))
        XCTAssertFalse(queuedNotes(i.id).contains { $0.id == noteID })
        XCTAssertEqual(svc.phoneRemoveNote(i.id, token: UUID(), noteID: UUID()), "note_consumed")
    }

    // MARK: retyping a note

    func testRetypingAPendingNoteQueuesItOnceAndFoldsIntoThePendingView() async throws {
        let (i, _) = try seedPlan()
        let svc = await makeService()
        let noteID = UUID()
        XCTAssertNil(svc.phoneNote(i.id, token: UUID(), noteID: noteID, kind: "comment", text: "Which provider?",
                                   checkpoint: nil, block: nil, quote: nil))
        let token = UUID()
        XCTAssertNil(svc.phoneSetNoteKind(i.id, token: token, noteID: noteID, kind: "question"))
        XCTAssertTrue(tapeStore(i.id).commands(after: 0).contains { $0.command == .setNoteKind(noteID, .question) })
        let before = commandLines(i.id)
        XCTAssertNil(svc.phoneSetNoteKind(i.id, token: token, noteID: noteID, kind: "question"), "a retry under the same token is acked")
        XCTAssertEqual(commandLines(i.id), before)
        // The queued note is retyped, then the next retype sees that and queues nothing for the same type.
        XCTAssertNil(svc.phoneSetNoteKind(i.id, token: UUID(), noteID: noteID, kind: "question"))
        XCTAssertEqual(commandLines(i.id), before, "already that type: nothing to queue")
    }

    func testRetypingRefusesWhatCannotBeDone() async throws {
        let (i, _) = try seedPlan()
        let svc = await makeService()
        let noteID = UUID()
        XCTAssertNil(svc.phoneNote(i.id, token: UUID(), noteID: noteID, kind: "comment", text: "",
                                   checkpoint: nil, block: nil, quote: nil))
        XCTAssertEqual(svc.phoneSetNoteKind(i.id, token: UUID(), noteID: noteID, kind: "nonsense"), "unknown_kind")
        XCTAssertEqual(svc.phoneSetNoteKind(i.id, token: UUID(), noteID: noteID, kind: "question"), "empty_note")
        XCTAssertEqual(svc.phoneSetNoteKind(i.id, token: UUID(), noteID: UUID(), kind: "question"), "note_consumed",
                       "no pending note by that id: a round has read it")
    }

    // MARK: structured answers

    private func seedAsking(rounds: Int, answeredFirst: Bool = false) throws -> Intake {
        var i = Intake(projectPath: "/p", intent: "Plan the thing")
        i.state = .needsAnswers
        i.exchanges = (0..<rounds).map { n in
            TriageExchange(questions: ["Q\(n)?"], answers: n < rounds - 1 || answeredFirst ? ["done"] : nil)
        }
        try IntakeStore(root: root).save(i)
        return i
    }

    /// The open round's digest, as the projection shows it to the phone.
    private func digest(_ i: Intake) -> String { i.exchanges.last?.questionsDigest ?? "" }

    func testPhoneAnswerForAReplacedRoundAtTheSameIndexIsStale() async throws {
        // A retry clears the exchanges: the new round is index 0 again, asking something else.
        // An answer to the old round 0 names the old digest and must not land on the new one.
        var i = try seedAsking(rounds: 1)
        let old = digest(i)
        i.exchanges = [TriageExchange(questions: ["Something else?"])]
        try IntakeStore(root: root).save(i)
        let svc = await makeService()
        let answers = [WireStructuredAnswer(questionID: "q1", other: "for the old question")]
        XCTAssertEqual(svc.phoneAnswer(i.id, round: 0, digest: old, answers: answers, token: UUID()), "stale_questions")
        XCTAssertNil(svc.intakes.first { $0.id == i.id }?.exchanges[0].answers)
        XCTAssertNil(svc.phoneAnswer(i.id, round: 0, digest: digest(i), answers: answers, token: UUID()))
    }

    func testPhoneAnswerAnswersTheOpenRound() async throws {
        let i = try seedAsking(rounds: 1)
        let svc = await makeService()
        let answers = [WireStructuredAnswer(questionID: "q1", selected: [], other: "the README")]
        XCTAssertNil(svc.phoneAnswer(i.id, round: 0, digest: digest(i), answers: answers, token: UUID()))
        let after = try XCTUnwrap(svc.intakes.first { $0.id == i.id })
        XCTAssertEqual(after.exchanges[0].answers, ["the README"])
        XCTAssertEqual(after.exchanges[0].structuredAnswers, [StructuredAnswer(questionID: "q1", selected: [], other: "the README")])
    }

    func testPhoneAnswerPassesOnTheServicesRefusal() async throws {
        let i = try seedAsking(rounds: 1)
        let svc = await makeService()
        XCTAssertEqual(svc.phoneAnswer(i.id, round: 0, digest: digest(i), answers: [WireStructuredAnswer(questionID: "zz", other: "x")], token: UUID()),
                       "unknown_question")
        XCTAssertEqual(svc.phoneAnswer(i.id, round: 0, digest: digest(i), answers: [WireStructuredAnswer(questionID: "q1", other: " ")], token: UUID()),
                       "invalid_answer")
        XCTAssertEqual(svc.phoneAnswer(UUID(), round: 0, digest: "", answers: [], token: UUID()), "unknown_intake")
    }

    func testPhoneAnswerForAnEarlierRoundIsRefusedAsStale() async throws {
        // Round 0 answered on the Mac, round 1 now open: a phone still showing round 0 must not
        // have its answers land on round 1's different questions.
        let i = try seedAsking(rounds: 2)
        let svc = await makeService()
        let answers = [WireStructuredAnswer(questionID: "q1", other: "old")]
        XCTAssertEqual(svc.phoneAnswer(i.id, round: 0, digest: digest(i), answers: answers, token: UUID()), "stale_questions")
        let after = try XCTUnwrap(svc.intakes.first { $0.id == i.id })
        XCTAssertNil(after.exchanges[1].answers)
        XCTAssertEqual(after.state, .needsAnswers)
    }

    func testPhoneAnswerForAnAlreadyAnsweredRoundIsStale() async throws {
        // Answered, no new round yet, and the intake still reads needsAnswers (as before triage
        // moves it): a second phone with a fresh token gets the one "your round is gone" code.
        let i = try seedAsking(rounds: 1)
        let svc = await makeService()
        let answers = [WireStructuredAnswer(questionID: "q1", other: "first")]
        XCTAssertNil(svc.phoneAnswer(i.id, round: 0, digest: digest(i), answers: answers, token: UUID()))
        XCTAssertEqual(svc.phoneAnswer(i.id, round: 0, digest: digest(i), answers: [WireStructuredAnswer(questionID: "q1", other: "second")],
                                       token: UUID()), "stale_questions")
        XCTAssertEqual(svc.intakes.first { $0.id == i.id }?.exchanges[0].answers, ["first"])
    }

    func testPhoneAnswerTokenIsIdempotent() async throws {
        let i = try seedAsking(rounds: 1)
        let svc = await makeService()
        let token = UUID()
        let answers = [WireStructuredAnswer(questionID: "q1", other: "once")]
        XCTAssertNil(svc.phoneAnswer(i.id, round: 0, digest: digest(i), answers: answers, token: token))
        // The retry meets a state its first delivery changed; it must be acked, not refused stale.
        XCTAssertNil(svc.phoneAnswer(i.id, round: 0, digest: digest(i), answers: answers, token: token))
        XCTAssertEqual(svc.intakes.first { $0.id == i.id }?.exchanges[0].answers, ["once"])
    }

    // MARK: retry

    func testRetryOfAFailedTapeQueuesTheSameStepAsTheTransportKey() async throws {
        let i = try seedTape(.failed)
        let svc = await makeService()
        let before = commandLines(i.id)
        XCTAssertNil(svc.phoneRetry(i.id, token: UUID()))
        XCTAssertEqual(commandLines(i.id), before + 1)
        XCTAssertEqual(tapeStore(i.id).commands(after: 0).last?.command, .step)
    }

    func testARepeatedRetryTokenIsAckedOnce() async throws {
        let i = try seedTape(.failed)
        let svc = await makeService()
        let before = commandLines(i.id)
        let token = UUID()
        XCTAssertNil(svc.phoneRetry(i.id, token: token))
        XCTAssertNil(svc.phoneRetry(i.id, token: token))
        XCTAssertEqual(commandLines(i.id), before + 1)
    }

    func testRetryIsRefusedWhereTheMacWouldRefuse() async throws {
        let running = try seedTape(.running)
        let paused = try seedTape(.paused)
        let released = try seed(.released)
        let svc = await makeService()
        XCTAssertEqual(svc.phoneRetry(running.id, token: UUID()), "not_allowed")
        XCTAssertEqual(svc.phoneRetry(paused.id, token: UUID()), "not_allowed", "Resume is a Step, not a retry")
        XCTAssertEqual(svc.phoneRetry(released.id, token: UUID()), "intake_moved_on")
        XCTAssertEqual(svc.phoneRetry(UUID(), token: UUID()), "unknown_intake")
    }

    func testRetryOfAnIntakeThatFailedRunsTheServicesOwnRetry() async throws {
        let i = try seed(.failed)
        let svc = await makeService()
        XCTAssertNil(svc.phoneRetry(i.id, token: UUID()))
        XCTAssertEqual(svc.intakes.first { $0.id == i.id }?.state, .shaping, "the same resume `retry(_:)` does")
    }
}
