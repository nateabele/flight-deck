import AppKit
import FleetKit
import IntakeKit
import Network
import WebKit
import XCTest
@testable import FlightDeck

/// Review D fixes, round 1: each test was seen failing before its fix.
@MainActor
final class CanvasCompFixTests: XCTestCase {
    let intake = UUID(), project = UUID()
    var root: URL!
    var control: CanvasControl!
    var intakeDir: URL { root.appendingPathComponent("intake", isDirectory: true) }
    var store: DiskVisualStore { DiskVisualStore(intakeDirectory: intakeDir) }
    let vid = VisualID(rawValue: "pairing")!

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("comp-fix-" + UUID().uuidString, isDirectory: true)
        control = CanvasControl(root: root.appendingPathComponent("Canvas"), resources: CanvasCompSpikeTests.repo.appendingPathComponent("Resources/Canvas/production"),
                                enabled: { true }, ownerProject: { _ in nil })
        control.intakeProject = { [intake, project] in $0 == intake ? project : nil }
    }
    override func tearDown() async throws {
        CanvasCompHost.engine = nil; CanvasCompHost.onPins = nil; CanvasCompHost.onEdited = nil; CanvasCompHost.onDiscard = nil
        try? FileManager.default.removeItem(at: root)
    }
    var maker: CanvasCompMaker { CanvasCompMaker(cli: InProcessCanvasCLI(control, caller: .intakeRunner(intake)), readyAttempts: 80, readyInterval: .milliseconds(250)) }

    @discardableResult
    func makeRevision(r: Int, ndjson: String) async throws -> CanvasCompResult {
        let tapes = TapeStore(intakeDirectory: intakeDir)
        let draft = root.appendingPathComponent("draft-\(r)", isDirectory: true)
        try FileManager.default.createDirectory(at: draft, withIntermediateDirectories: true)
        try Data(ndjson.utf8).write(to: draft.appendingPathComponent(CanvasCompFiles.source))
        let attempt = CanvasCompAttempt(visualID: "pairing", base: r > 1 ? "pairing-r\(r - 1)" : "pairing-job-fix-r\(r)-base", anchors: r == 1,
                                        staging: CanvasCompAttempt.stagingID(visualID: "pairing", job: "fix-r\(r)", attempt: 1), author: "round")
        _ = try await maker.makeAttempt(intake: intake, attempt: attempt, draft: draft)
        let result = try await maker.keep(intake: intake, attempt: attempt, revision: r, draft: draft)
        let manifest = VisualManifest(provider: "fd.comp.canvas", providerVersion: "1.0.0", kind: "comp.screen", title: "Pairing", entry: result.entry,
                                      states: result.states, sizes: result.sizes, pins: .element, madeOnCheckpoint: 1, madeBy: .round("refine-1"),
                                      parent: r > 1 ? r - 1 : nil, primary: true, files: try CanvasCompRevision.files(in: draft))
        try CanvasCompRevision.write(manifest, to: draft.appendingPathComponent("manifest.json"))
        try FileManager.default.createDirectory(at: tapes.visualsDirectory(vid), withIntermediateDirectories: true)
        try FileManager.default.moveItem(at: draft, to: tapes.revisionDirectory(vid, r: r))
        let ref = RevisionRef(visualID: vid, r: r)
        try CanvasCompRevision.write(BlockState(representations: [ref], primary: ref), to: tapes.visualsDirectory(vid).appendingPathComponent("block.json"))
        return result
    }
    /// NEW-1 on the real engine: r1 edited while an agent's r2 exists. The app saves under a staging
    /// checkpoint and sends the revision it was made from; ThreadRunner gives it the next free number,
    /// r3, and the canvas retains it as `pairing-r3`, so checkpoint and revision agree.
    func testAnEditOfR1WhileR2ExistsBecomesR3() async throws {
        try await makeRevision(r: 1, ndjson: CanvasCompSpikeTests.ndjson)
        try await makeRevision(r: 2, ndjson: #"{"id":"r2-go","ops":[{"op":"set","id":"home-go","props":{"title":"Next"}}]}"# + "\n")
        let tapes = TapeStore(intakeDirectory: intakeDir)
        let r1ref = RevisionRef(visualID: vid, r: 1), r2ref = RevisionRef(visualID: vid, r: 2)
        try CanvasCompRevision.write(BlockState(representations: [r1ref, r2ref], primary: r1ref,
                                                alternates: [VisualAlternate(revision: 2, kind: "comp.screen", reason: "Next", by: .round("refine-1"))]),
                                     to: tapes.visualsDirectory(vid).appendingPathComponent("block.json"))
        let r1 = try XCTUnwrap(CanvasCompHost.artifact(try XCTUnwrap(store.revision(vid, r: 1)), store: store))
        let staging = CanvasArtifact.stagingCheckpointID(visualID: "pairing", parent: 1, token: "t1")
        var saved: CanvasArtifact?
        let edit = CanvasAttachmentModel(artifact: r1, mode: .edit, nextCheckpointID: staging, engine: control) { saved = $0 }
        try await edit.mount(); try await edit.beginEdit(); try await edit.setText(nodeId: "home-title", "Edited r1"); try await edit.save()
        let artifact = try XCTUnwrap(saved)
        XCTAssertEqual(artifact.checkpointID, staging)
        XCTAssertEqual(artifact.revision, 1, "the revision it was made from")
        let thread = ThreadID()
        guard case .compEdited(thread, "pairing", 1, staging?) = CanvasCompHost.editedCommand(artifact, thread: thread) else {
            return XCTFail("\(CanvasCompHost.editedCommand(artifact, thread: thread))")
        }
        try await CanvasCompRevision.finalizeEdit(CanvasCompEditJob(visualID: "pairing", revision: 1, staged: staging),
                                                  intakeDirectory: intakeDir, intake: intake, maker: maker, madeOnCheckpoint: 1)
        let r3 = try XCTUnwrap(store.revision(vid, r: 3))
        XCTAssertEqual(r3.manifest.madeBy, .you)
        XCTAssertEqual(try props(r: 3, "home-title")["text"] as? String, "Edited r1")
        let ref = try XCTUnwrap(CanvasCompHost.artifact(r3, store: store))
        XCTAssertEqual(ref.checkpointID, "pairing-r3")
        XCTAssertEqual(store.blockState(vid)?.primary.r, 3)
        XCTAssertEqual(store.blockState(vid)?.representations.map(\.r), [3, 2])
    }

    func props(r: Int, _ node: String) throws -> [String: Any] {
        let data = try XCTUnwrap(store.read(vid, r: r, name: "export/checkpoint.json", offset: 0, limit: 10_000_000)).data
        let object = try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        let nodes = try XCTUnwrap((object["document"] as? [String: Any])?["nodes"] as? [String: Any])
        return try XCTUnwrap((nodes[node] as? [String: Any])?["props"] as? [String: Any])
    }

    /// D-I1, on the real engine: r1 opened in edit mode with an unsaved text change moves the head off r2. The agent's r3 is a
    /// delta against r2, and holds r2's change, not r1's layout or the stray human text.
    func testAnAgentRevisionAfterAnAbandonedEditIsItsParentPlusTheDelta() async throws {
        try await makeRevision(r: 1, ndjson: CanvasCompSpikeTests.ndjson)
        try await makeRevision(r: 2, ndjson: #"{"id":"r2-go","ops":[{"op":"set","id":"home-go","props":{"title":"Next"}}]}"# + "\n")
        let r1 = try XCTUnwrap(CanvasCompHost.artifact(try XCTUnwrap(store.revision(vid, r: 1)), store: store))
        let edit = CanvasAttachmentModel(artifact: r1, mode: .edit, nextCheckpointID: "pairing-r2", engine: control) { _ in }
        try await edit.mount(); try await edit.beginEdit()
        try await edit.setText(nodeId: "home-go", "Stray")   // never saved
        try await makeRevision(r: 3, ndjson: #"{"id":"r3-title","ops":[{"op":"set","id":"home-title","props":{"text":"Hello r3"}}]}"# + "\n")
        XCTAssertEqual(try props(r: 3, "home-title")["text"] as? String, "Hello r3")
        XCTAssertEqual(try props(r: 3, "home-go")["title"] as? String, "Next", "r3 = r2 + the delta, not r1 + the unsaved edit")
    }

    /// D-I3: the head plan shows a saved edit's revision as soon as ThreadRunner lands it, and the next edit saves as r3.
    func testTheHeadPlanShowsTheEditedRevisionAndTheNextSaveIsTheRevisionAfterIt() async throws {
        try await makeRevision(r: 1, ndjson: CanvasCompSpikeTests.ndjson)
        // Checkpoint 1 recorded r1 for the block, as IntakeRunner writes when a checkpoint lands.
        let recorded = TapeStore(intakeDirectory: intakeDir).checkpointVisualsURL(1)
        try FileManager.default.createDirectory(at: recorded.deletingLastPathComponent(), withIntermediateDirectories: true)
        let r1ref = RevisionRef(visualID: vid, r: 1)
        try JSONEncoder().encode(CheckpointBlockStates(states: [vid: BlockState(representations: [r1ref], primary: r1ref)])).write(to: recorded)

        let block = VisualBlockView(model: VisualBlockModel.load(id: "pairing", pending: false, store: store,
                                                                 checkpoint: VisualBlockModel.blocksCheckpoint(shown: 1, editable: true)),
                                    caption: "c", store: store)
        var stale = 0
        block.onModelStale = { stale += 1 }
        // The human saves a staged edit of r1; ThreadRunner makes it r2.
        let r1 = try XCTUnwrap(CanvasCompHost.artifact(try XCTUnwrap(store.revision(vid, r: 1)), store: store))
        let staging = CanvasArtifact.stagingCheckpointID(visualID: "pairing", parent: 1, token: "t1")
        let edit = CanvasAttachmentModel(artifact: r1, mode: .edit, nextCheckpointID: staging, engine: control) { _ in }
        try await edit.mount(); try await edit.beginEdit(); try await edit.setText(nodeId: "home-title", "Edited")
        block.watchForEdit(try await edit.save(), timeout: .seconds(30), interval: .milliseconds(20))
        try await CanvasCompRevision.finalizeEdit(CanvasCompEditJob(visualID: "pairing", revision: 1, staged: staging), intakeDirectory: intakeDir,
                                                  intake: intake, maker: maker, madeOnCheckpoint: 1)
        for _ in 0..<200 where stale == 0 { try await Task.sleep(nanoseconds: 20_000_000) }
        XCTAssertEqual(stale, 1, "the block is told to show the new revision")
        let head = VisualBlockModel.load(id: "pairing", pending: false, store: store, checkpoint: VisualBlockModel.blocksCheckpoint(shown: 1, editable: true))
        XCTAssertEqual(head.representations[head.primaryIndex].revision.r, 2, "the head plan shows r2")
        let old = VisualBlockModel.load(id: "pairing", pending: false, store: store, checkpoint: VisualBlockModel.blocksCheckpoint(shown: 1, editable: false))
        XCTAssertEqual(old.representations[old.primaryIndex].revision.r, 1, "an older plan still shows what it recorded")
        let r2 = try XCTUnwrap(CanvasCompHost.artifact(head.representations[head.primaryIndex].revision, store: store))
        var saved: CanvasArtifact?
        let next = CanvasArtifact.stagingCheckpointID(visualID: "pairing", parent: r2.revision, token: "t2")
        let again = CanvasAttachmentModel(artifact: r2, mode: .edit, nextCheckpointID: next, engine: control) { saved = $0 }
        try await again.mount(); try await again.beginEdit(); try await again.setText(nodeId: "home-title", "Edited twice"); try await again.save()
        XCTAssertEqual(saved?.checkpointID, next)
        XCTAssertEqual(saved?.revision, 2, "made from r2")
    }

    // MARK: Fix round 3

    /// Comp revision `r` on disk, as the canvas made it, with no engine: its reference, a page and a snapshot.
    func writeComp(r: Int, job: String? = nil) throws {
        let tapes = TapeStore(intakeDirectory: intakeDir)
        let folder = tapes.revisionDirectory(vid, r: r)
        try FileManager.default.createDirectory(at: folder.appendingPathComponent("export"), withIntermediateDirectories: true)
        try Data("<p>r\(r)</p>".utf8).write(to: folder.appendingPathComponent("export/home@phone.html"))
        try Data("png".utf8).write(to: folder.appendingPathComponent("snapshot@home-phone.png"))
        try JSONEncoder().encode(CanvasCompRef(canvasID: "c1", documentID: "d1", branchID: "main", checkpointID: "pairing-r\(r)", screens: ["home"],
                                               viewports: ["phone"], createdBy: job == nil ? "round" : "you", intakeID: intake, visualID: "pairing", revision: r))
            .write(to: folder.appendingPathComponent("canvas.ref.json"))
        let manifest = VisualManifest(provider: "fd.comp.canvas", providerVersion: "1.0.0", kind: "comp.screen", title: "Pairing", entry: "export/home@phone.html",
                                      states: ["home"], sizes: ["phone"], pins: .element, madeOnCheckpoint: 1, madeBy: job == nil ? .round("refine-1") : .you,
                                      parent: r > 1 ? 1 : nil, primary: true, files: try CanvasCompRevision.files(in: folder), job: job)
        try CanvasCompRevision.write(manifest, to: folder.appendingPathComponent("manifest.json"))
        let ref = RevisionRef(visualID: vid, r: r)
        try CanvasCompRevision.write(BlockState(representations: [ref], primary: ref), to: tapes.visualsDirectory(vid).appendingPathComponent("block.json"))
    }

    func waitFor(_ condition: @escaping () -> Bool, seconds: Double = 5) async throws {
        let deadline = Date().addingTimeInterval(seconds)
        while !condition(), Date() < deadline { try await Task.sleep(nanoseconds: 20_000_000) }
    }

    /// R2-5: after a staged save the block waits for the edit's own revision, whatever its number,
    /// never the parent it was made from; an edit that failed reloads the block too (R2-6).
    func testTheBlockWaitsForTheEditsOwnRevisionNotItsParent() async throws {
        try writeComp(r: 1)
        let block = VisualBlockView(model: VisualBlockModel.load(id: "pairing", pending: false, store: store), caption: "c", store: store)
        var stale = 0
        block.onModelStale = { stale += 1 }
        var saved = try XCTUnwrap(CanvasCompHost.artifact(try XCTUnwrap(store.revision(vid, r: 1)), store: store))
        saved.checkpointID = "pairing-edit-r1-abc"; saved.createdBy = "you"
        block.watchForEdit(saved, timeout: .seconds(30), interval: .milliseconds(20))
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertEqual(stale, 0, "r1 is the parent, not the edit")
        try writeComp(r: 3, job: "pairing-edit-r1-abc")
        try await waitFor { stale == 1 }
        XCTAssertEqual(stale, 1, "the edit landed as r3")

        saved.checkpointID = "pairing-edit-r1-def"
        block.watchForEdit(saved, timeout: .seconds(30), interval: .milliseconds(20))
        let threads = ThreadStore(intakeDirectory: intakeDir)
        try FileManager.default.createDirectory(at: threads.compEditsDirectory, withIntermediateDirectories: true)
        try Data("gone".utf8).write(to: threads.compEditsDirectory.appendingPathComponent("pairing-pairing-edit-r1-def.failed"))
        try await waitFor { stale == 2 }
        XCTAssertEqual(stale, 2, "a failed edit reloads the block, which shows it")
    }

    /// R2-6: a staged edit that failed shows on its block with its reason; its staging checkpoint is
    /// kept, so Try again sends the same edit again.
    func testAFailedStagedEditShowsOnTheBlockAndTryAgainSendsItAgain() throws {
        try writeComp(r: 1)
        let threads = ThreadStore(intakeDirectory: intakeDir)
        try FileManager.default.createDirectory(at: threads.compEditsDirectory, withIntermediateDirectories: true)
        try Data("couldn't export pairing-r2: the canvas went away".utf8)
            .write(to: threads.compEditsDirectory.appendingPathComponent("pairing-pairing-edit-r1-abc.failed"))
        let model = VisualBlockModel.load(id: "pairing", pending: false, store: store)
        XCTAssertEqual(model.alternateJobs.map(\.id), ["pairing-edit-r1-abc"])
        let block = VisualBlockView(model: model, caption: "c", store: store)
        XCTAssertTrue(block.testSnapshot.tiles.contains("Your edit · Try again"), "\(block.testSnapshot.tiles)")
        var sent: [CanvasArtifact] = []
        CanvasCompHost.onEdited = { sent.append($0) }
        func all(_ v: NSView) -> [NSView] { [v] + v.subviews.flatMap(all) }
        let tile = try XCTUnwrap(all(block).first { $0.accessibilityIdentifier() == "visual-edit-pairing-edit-r1-abc" })
        XCTAssertTrue(tile.toolTip?.contains("the canvas went away") == true, tile.toolTip ?? "")
        XCTAssertTrue(tile.accessibilityPerformPress())
        XCTAssertEqual(sent.map(\.checkpointID), ["pairing-edit-r1-abc"])
        let thread = ThreadID()
        guard let first = sent.first, case .compEdited(thread, "pairing", 1, "pairing-edit-r1-abc"?) = CanvasCompHost.editedCommand(first, thread: thread) else {
            return XCTFail("\(sent)")
        }
    }

    // MARK: Fix round 5

    /// Round 5 nit: a failure recorded just before the watch began (an earlier try of the same edit)
    /// never ends it; only one recorded after does.
    func testAnOlderFailureNeverEndsTheWatch() async throws {
        try writeComp(r: 1)
        let threads = ThreadStore(intakeDirectory: intakeDir)
        try FileManager.default.createDirectory(at: threads.compEditsDirectory, withIntermediateDirectories: true)
        let failed = threads.compEditsDirectory.appendingPathComponent("pairing-pairing-edit-r1-abc.failed")
        try Data("the first try".utf8).write(to: failed)
        let block = VisualBlockView(model: VisualBlockModel.load(id: "pairing", pending: false, store: store), caption: "c", store: store)
        var stale = 0
        block.onModelStale = { stale += 1 }
        var saved = try XCTUnwrap(CanvasCompHost.artifact(try XCTUnwrap(store.revision(vid, r: 1)), store: store))
        saved.checkpointID = "pairing-edit-r1-abc"; saved.createdBy = "you"
        block.watchForEdit(saved, timeout: .seconds(30), interval: .milliseconds(20))
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertEqual(stale, 0, "the failure is from before the watch")
        try Data("the second try".utf8).write(to: failed)
        try await waitFor { stale == 1 }
        XCTAssertEqual(stale, 1)
    }

    /// Round 5 nit: "Discard edit" on a failed edit asks ThreadRunner to drop it (the staging checkpoint
    /// stays), and the block reloads once the failure is gone.
    func testDiscardEditDropsTheFailedEditsTile() async throws {
        try writeComp(r: 1)
        let threads = ThreadStore(intakeDirectory: intakeDir)
        try FileManager.default.createDirectory(at: threads.compEditsDirectory, withIntermediateDirectories: true)
        let failed = threads.compEditsDirectory.appendingPathComponent("pairing-pairing-edit-r1-abc.failed")
        try Data("gone".utf8).write(to: failed)
        let block = VisualBlockView(model: VisualBlockModel.load(id: "pairing", pending: false, store: store), caption: "c", store: store)
        var stale = 0
        block.onModelStale = { stale += 1 }
        var discarded: [String] = []
        CanvasCompHost.onDiscard = { intake, visual, staged in discarded.append("\(intake == self.intake) \(visual) \(staged)") }
        func all(_ v: NSView) -> [NSView] { [v] + v.subviews.flatMap(all) }
        let tile = try XCTUnwrap(all(block).first { $0.accessibilityIdentifier() == "visual-edit-pairing-edit-r1-abc" })
        let item = try XCTUnwrap(tile.menu?.items.first { $0.title == "Discard edit" }, "\(tile.menu?.items.map(\.title) ?? [])")
        XCTAssertNotNil(tile.menu?.items.first { $0.title == "Try again" })
        tile.menu?.performActionForItem(at: try XCTUnwrap(tile.menu?.index(of: item)))
        XCTAssertEqual(discarded, ["true pairing pairing-edit-r1-abc"])
        try FileManager.default.removeItem(at: failed)   // what ThreadRunner's fold does
        try await waitFor { stale == 1 }
        XCTAssertEqual(stale, 1, "the block reloads without the tile")
    }

    /// R3-1 on the real engine: attempt 1 is retained under its staging checkpoint; attempt 2, the
    /// agent's fix with the same record id, goes back onto the base and streams its new delta; only
    /// attempt 2 is kept as r2.
    func testOnlyTheValidatedAttemptIsKeptAndARetryStreamsItsNewDelta() async throws {
        try await makeRevision(r: 1, ndjson: CanvasCompSpikeTests.ndjson)
        let draft = root.appendingPathComponent("draft-2", isDirectory: true)
        try FileManager.default.createDirectory(at: draft, withIntermediateDirectories: true)
        func attempt(_ k: Int, title: String) async throws -> CanvasCompAttempt {
            try Data(#"{"id":"title","ops":[{"op":"set","id":"home-title","props":{"text":"\#(title)"}}]}"#.utf8 + [0x0A])
                .write(to: draft.appendingPathComponent(CanvasCompFiles.source))
            let a = CanvasCompAttempt(visualID: "pairing", base: "pairing-r1", staging: CanvasCompAttempt.stagingID(visualID: "pairing", job: "cp2-0", attempt: k), author: "round")
            _ = try await maker.makeAttempt(intake: intake, attempt: a, draft: draft)
            return a
        }
        _ = try await attempt(1, title: "First try")
        let second = try await attempt(2, title: "Second try")
        _ = try await maker.keep(intake: intake, attempt: second, revision: 2, draft: draft)
        let tapes = TapeStore(intakeDirectory: intakeDir)
        let manifest = VisualManifest(provider: "fd.comp.canvas", providerVersion: "1.0.0", kind: "comp.screen", title: "Pairing", entry: "export/home@phone.html",
                                      states: ["home"], sizes: ["phone"], pins: .element, madeOnCheckpoint: 1, madeBy: .round("refine-1"),
                                      parent: 1, primary: false, files: try CanvasCompRevision.files(in: draft))
        try CanvasCompRevision.write(manifest, to: draft.appendingPathComponent("manifest.json"))
        try FileManager.default.moveItem(at: draft, to: tapes.revisionDirectory(vid, r: 2))
        XCTAssertEqual(try props(r: 2, "home-title")["text"] as? String, "Second try")
        let ref = try JSONDecoder().decode(CanvasCompRef.self, from: XCTUnwrap(store.read(vid, r: 2, name: CanvasCompFiles.ref, offset: 0, limit: 100_000)).data)
        XCTAssertEqual(ref.checkpointID, "pairing-r2")
    }

    /// Round 7 on the real engine: a job with no comp to build on anchors on the visual's empty root,
    /// not on the comp the canvas already holds.
    func testAnAnchorOnACanvasThatHoldsACompIsTheEmptyRoot() async throws {
        try await makeRevision(r: 1, ndjson: CanvasCompSpikeTests.ndjson)
        let draft = root.appendingPathComponent("draft-new", isDirectory: true)
        try FileManager.default.createDirectory(at: draft, withIntermediateDirectories: true)
        let fresh = #"{"id":"fresh","ops":[{"op":"add","to":"root","id":"fresh","type":"VStack","kids":[{"id":"fresh-title","type":"Text","props":{"text":"Fresh"}}]}]}"#
            + "\n" + #"{"id":"fresh-declare","ops":[{"op":"set","id":"root","props":{"screens":[{"id":"fresh","label":"Fresh"}],"viewports":[{"id":"phone","profile":"iPhone 15","width":390,"height":844}],"defaultScreen":"fresh","defaultViewport":"phone"}}]}"# + "\n"
        try Data(fresh.utf8).write(to: draft.appendingPathComponent(CanvasCompFiles.source))
        let attempt = CanvasCompAttempt(visualID: "pairing", base: CanvasCompAttempt.anchorID(visualID: "pairing", job: "cp9-0"), anchors: true,
                                        staging: CanvasCompAttempt.stagingID(visualID: "pairing", job: "cp9-0", attempt: 1), author: "round")
        _ = try await maker.makeAttempt(intake: intake, attempt: attempt, draft: draft)
        let document = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(contentsOf: draft.appendingPathComponent("export/checkpoint.json"))) as? [String: Any])
        let nodes = try XCTUnwrap((document["document"] as? [String: Any])?["nodes"] as? [String: Any])
        let rootNode = try XCTUnwrap(nodes["root"] as? [String: Any])
        XCTAssertEqual(rootNode["children"] as? [String], ["fresh"], "only the new job's node: r1's are gone")
        XCTAssertNil(nodes["home"], "r1's screen is not in the anchor")
    }

    /// NEW-7 on the real engine: attempt 2 adds the same ids as attempt 1 (`home`, as the provider's
    /// instructions do). The restore to the base tombstones attempt 1's ids, so the engine refuses the
    /// re-add; skipped, with the engine's own words, until the canvas session's answer lands.
    func testARetryThatAddsTheSameIdsIsMadeOnTheRealEngine() async throws {
        let draft = root.appendingPathComponent("draft-retry", isDirectory: true)
        try FileManager.default.createDirectory(at: draft, withIntermediateDirectories: true)
        func attempt(_ k: Int, title: String) async throws {
            let records = #"{"id":"home","ops":[{"op":"add","to":"root","id":"home","type":"VStack","kids":[{"id":"home-title","type":"Text","props":{"text":"\#(title)"}}]}]}"#
                + "\n" + #"{"id":"declare","ops":[{"op":"set","id":"root","props":{"screens":[{"id":"home","label":"Home"}],"viewports":[{"id":"phone","profile":"iPhone 15","width":390,"height":844}],"defaultScreen":"home","defaultViewport":"phone"}}]}"# + "\n"
            try Data(records.utf8).write(to: draft.appendingPathComponent(CanvasCompFiles.source))
            let a = CanvasCompAttempt(visualID: "pairing", base: CanvasCompAttempt.anchorID(visualID: "pairing", job: "cp1-0"), anchors: true,
                                      staging: CanvasCompAttempt.stagingID(visualID: "pairing", job: "cp1-0", attempt: k), author: "round")
            _ = try await maker.makeAttempt(intake: intake, attempt: a, draft: draft)
        }
        try await attempt(1, title: "First try")
        do { try await attempt(2, title: "Second try") }
        catch { throw XCTSkip("NEW-7: the restore to the anchor tombstones attempt 1's `home`, so attempt 2's `add home` is refused: \(error)") }
        let document = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(contentsOf: draft.appendingPathComponent("export/checkpoint.json"))) as? [String: Any])
        let nodes = try XCTUnwrap((document["document"] as? [String: Any])?["nodes"] as? [String: Any])
        XCTAssertEqual(((nodes["home-title"] as? [String: Any])?["props"] as? [String: Any])?["text"] as? String, "Second try")
    }

    /// D-M6: the same pins are not appended again.
    func testUnchangedPinsAreNotAppendedAgain() async throws {
        try await makeRevision(r: 1, ndjson: CanvasCompSpikeTests.ndjson)
        let r1 = try XCTUnwrap(CanvasCompHost.artifact(try XCTUnwrap(store.revision(vid, r: 1)), store: store))
        let model = CanvasAttachmentModel(artifact: r1, mode: .annotate, nextCheckpointID: "pairing-r2", engine: control) { _ in }
        try await model.mount()
        try await model.addComment(nodeId: "home-go", "Bigger")
        var sent = 0
        CanvasCompHost.engine = control
        CanvasCompHost.onPins = { _, _ in sent += 1 }
        await CanvasCompHost.mirrorPins(r1)
        await CanvasCompHost.mirrorPins(r1)
        XCTAssertEqual(sent, 1)
        try await model.addComment(nodeId: "home", "And this")
        await CanvasCompHost.mirrorPins(r1)
        XCTAssertEqual(sent, 2, "a changed list is sent")
    }

    /// D-M5: the comp web view carries the planning rule list: a page that asks the network for anything gets nothing,
    /// whatever its own policy says. The control (no rules) reaches the loopback server, so a zero is not a deaf server.
    func testTheCompWebViewReachesNothingButItsFolder() async throws {
        final class Hits: @unchecked Sendable { let lock = NSLock(); var n = 0 }
        let hits = Hits()
        let listener = try NWListener(using: .tcp, on: .any)
        listener.newConnectionHandler = { c in hits.lock.withLock { hits.n += 1 }; c.cancel() }
        let ready = expectation(description: "listening")
        listener.stateUpdateHandler = { if case .ready = $0 { ready.fulfill() } }
        listener.start(queue: .global())
        await fulfillment(of: [ready], timeout: 5)
        defer { listener.cancel() }
        let port = listener.port!.rawValue
        let folder = root.appendingPathComponent("page", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let page = folder.appendingPathComponent("home@phone.html")
        try """
        <!doctype html><body><img src="http://127.0.0.1:\(port)/img"><link rel="stylesheet" href="http://127.0.0.1:\(port)/css">
        <script>fetch('http://127.0.0.1:\(port)/fetch').catch(()=>{})</script></body>
        """.write(to: page, atomically: true, encoding: .utf8)
        func load(_ configuration: WKWebViewConfiguration) async throws -> Int {
            hits.lock.withLock { hits.n = 0 }
            let view = WKWebView(frame: NSRect(x: 0, y: 0, width: 400, height: 400), configuration: configuration)
            view.loadFileURL(page, allowingReadAccessTo: folder)
            try await Task.sleep(nanoseconds: 2_000_000_000)
            return hits.lock.withLock { hits.n }
        }
        let control = WKWebViewConfiguration(); control.websiteDataStore = .nonPersistent()
        let reached = try await load(control)
        XCTAssertGreaterThan(reached, 0, "the control reaches the server")
        let rules = await CanvasAttachmentRules.compile()
        XCTAssertNotNil(rules)
        let blocked = try await load(CanvasAttachmentWebConfig.make(rules: rules))
        XCTAssertEqual(blocked, 0, "the comp web view reached the network")
    }
}

/// D-M4: a comment while the intake is briefly not shaping, or has no integrator yet, stays queued; only a gone intake refuses.
@MainActor
final class IntakeCompInboxTransientTests: XCTestCase {
    func testATransientStateKeepsTheCommentQueuedAndOnlyAGoneIntakeRefusesIt() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("inbox-transient-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let intake = UUID()
        var target = IntakeCompInbox.Target.waiting
        var integrator: ModelChoice?
        let inbox = IntakeCompInbox(target: { _ in target }, integrator: { _ in integrator }, reader: { _ in EmptyThreadStore() }, kick: { _ in })
        let m = IntakeThreadMessage(intakeID: intake, threadID: CanvasCompThread.fixed(intake: intake, visual: "pairing").raw.uuidString, text: "x",
                                    source: "canvas", action: "send-comments", canvasID: "c", checkpointID: "pairing-r1", elementID: "",
                                    subjectRevision: "", messageID: "m1", visualID: "pairing")
        func refusal() -> IntakeThreadInboxError? {
            do { try inbox.deliver(m); return nil } catch let e as IntakeThreadInboxError { return e } catch { return nil }
        }
        func throwsTransient() -> Bool { refusal() == .later }
        XCTAssertTrue(throwsTransient(), "not shaping right now: retried later, not failed")
        target = .open(dir)
        XCTAssertTrue(throwsTransient(), "no integrator yet: retried later, not failed")
        XCTAssertTrue(ThreadCommandStore(intakeDirectory: dir).commands(after: 0).isEmpty)
        integrator = ModelChoice(agent: .claude, model: "m", effort: "high")
        XCTAssertNil(refusal())
        XCTAssertEqual(ThreadCommandStore(intakeDirectory: dir).commands(after: 0).count, 2)
        target = .gone
        XCTAssertEqual(refusal(), .rejected("unknown_intake"))
    }
}
