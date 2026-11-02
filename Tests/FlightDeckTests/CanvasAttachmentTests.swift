import XCTest
@testable import FlightDeck

// The attachment's modes are limits on the commands themselves. The fake engine records every JSON it is sent.
@MainActor
final class CanvasAttachmentTests: XCTestCase {
    final class Engine: CanvasAttachmentEngine {
        var sent: [String] = []
        var folder: URL
        var head = (revision: "rev-9", branch: "main")
        var checkpoints: [String: (revision: String, branch: String)] = ["pairing-r1": ("rev-1", "main")]
        /// The event that created each checkpoint, so a repeat of the same command is answered with the original, as the engine does.
        var created: [String: String] = [:]
        var loseNextCreateAck = false
        var renders = 0
        init(folder: URL) { self.folder = folder }
        var mutations: [String] { sent.filter { !($0.contains(#""kind":"checkpoint.list""#) || $0.contains(#""kind":"checkpoint.inspect""#) || $0.contains(#""kind":"scope.inspect""#) || $0.contains(#""kind":"render.static""#) || $0.contains(#""kind":"annotation.list""#) || $0.contains(#""kind":"restore.preview""#)) } }
        func exportFolder(canvasId: String, checkpointId: String) async throws -> URL { folder }
        func send(canvasID: String, json: String) async throws -> String {
            sent.append(json)
            let value = try CanvasJSON.parse(Data(json.utf8))
            switch value["kind"]?.text {
            case "checkpoint.list":
                let entries = checkpoints.sorted { $0.key < $1.key }.map { #"{"id":"\#($0.key)","revision":"\#($0.value.revision)","branchId":"\#($0.value.branch)","screens":[{"id":"home","label":"Home"}],"viewports":[{"id":"phone","profile":"p","width":390,"height":844}]}"# }.joined(separator: ",")
                return #"{"checkpoints":[\#(entries)],"revision":"\#(head.revision)","branchId":"\#(head.branch)","lastSeq":1}"#
            case "checkpoint.inspect": return #"{"checkpoint":{"id":"pairing-r1","revision":"rev-1"}}"#
            case "scope.inspect": return #"{"scopeId":"root","scopeHash":"\#(String(repeating: "c", count: 64))"}"#
            case "restore.preview": return #"{"plan":{"planHash":"\#(String(repeating: "d", count: 64))"}}"#
            case "restore.apply": head = ("rev-restored", "branch-2"); return #"{"revision":"rev-restored","branchId":"branch-2"}"#
            case "checkpoint.create":
                // The engine's own rules: a repeat of one command is the original; anything else needs the displayed revision and branch and a new ID.
                let id = value["checkpointId"]!.text!, event = value["eventId"]!.text!
                if created[event] == id { return #"{"firstSeq":3,"duplicate":true}"# }
                guard value["expectedRevision"]?.text == head.revision else { throw CanvasControlError(code: "stale", message: "checkpoint authored revision changed") }
                guard value["expectedBranchId"]?.text == nil || value["expectedBranchId"]?.text == head.branch else { throw CanvasControlError(code: "branch", message: "branch differs") }
                guard checkpoints[id] == nil else { throw CanvasControlError(code: "identity", message: "checkpoint ID already exists") }
                checkpoints[id] = (head.revision, head.branch); created[event] = id
                if loseNextCreateAck { loseNextCreateAck = false; throw CanvasControlError(code: "engine_timeout", message: "acknowledgement lost") }
                return #"{"firstSeq":3,"duplicate":false}"#
            case "render.static": renders += 1; return #"{"html":"<p>preview \#(renders)</p>","path":"home@phone.html"}"#
            case "annotation.list": return #"{"annotations":[]}"#
            default:
                head = ("rev-edit-\(sent.count)", head.branch); return #"{"revision":"\#(head.revision)","branchId":"\#(head.branch)"}"#
            }
        }
    }
    var dir: URL!
    let intake = UUID()
    /// The retained checkpoint's export folder: a manifest with the document, and the one page `home@phone.html`. Shared with the GUI gate.
    static func writeFixture(into dir: URL, page: String = "<p>exact</p>") throws {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let doc = #"{"rootId":"root","nodes":{"root":{"id":"root","type":"document","props":{},"children":["home"]},"home":{"id":"home","type":"VStack","props":{},"children":["title","go","raw"]},"title":{"id":"title","type":"Text","props":{"text":"Welcome"},"children":[]},"go":{"id":"go","type":"Button","props":{"title":"Continue"},"children":[]},"raw":{"id":"raw","type":"text","props":{"text":"raw"},"children":[]}}}"#
        let manifest = #"{"format":"flightdeck-checkpoint-export","canvasId":"c","documentId":"d","branchId":"main","checkpointId":"pairing-r1","screens":[{"id":"home","label":"Home"}],"viewports":[{"id":"phone","profile":"p","width":390,"height":844}],"defaultScreen":"home","defaultViewport":"phone","pages":{"home@phone":"home@phone.html"},"entry":"home@phone.html","hashes":{"treeHash":"x","files":{}},"document":\#(doc)}"#
        try Data(manifest.utf8).write(to: dir.appendingPathComponent("checkpoint.json")); try Data(page.utf8).write(to: dir.appendingPathComponent("home@phone.html"))
    }
    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("canvas-attachment-" + UUID().uuidString)
        try Self.writeFixture(into: dir)
    }
    override func tearDown() { try? FileManager.default.removeItem(at: dir) }
    func artifact() -> CanvasArtifact { CanvasArtifact(canvasID: "c", documentID: "d", branchID: "main", checkpointID: "pairing-r1", screens: ["home"], viewports: ["phone"], createdBy: "round", intakeID: intake, visualID: "pairing", revision: 1) }
    func model(_ mode: CanvasAttachmentMode, engine: Engine, saved: @escaping (CanvasArtifact) -> Void = { _ in }) -> CanvasAttachmentModel {
        CanvasAttachmentModel(artifact: artifact(), mode: mode, nextCheckpointID: "pairing-r2", engine: engine, onSave: saved)
    }
    let text = #"{"eventId":"e","actorId":"you","scopeId":"root","branchId":"main","baseRevision":"r","transactionId":"e","operations":[{"op":"text","nodeId":"raw","text":"new"}]}"#

    func testPolicyMatrix() {
        let a = artifact(), allows = { (json: String, mode: CanvasAttachmentMode) in CanvasAttachmentPolicy.permits(json, mode: mode, artifact: a, nextCheckpointID: "pairing-r2") }
        for mode in [CanvasAttachmentMode.readOnly, .edit, .annotate] {
            for query in [#"{"kind":"checkpoint.list"}"#, #"{"kind":"checkpoint.inspect","checkpointId":"x"}"#, #"{"kind":"annotation.list"}"#, #"{"kind":"checkpoint.export","checkpointId":"pairing-r1"}"#] { XCTAssertTrue(allows(query, mode), "\(mode) \(query)") }
            XCTAssertFalse(allows(#"{"kind":"checkpoint.export","checkpointId":"other"}"#, mode), "export of a different checkpoint")
            for hostile in ["", "not json", "[]", #"{"kind":"branch.fork","eventId":"e","actorId":"a","branchId":"b","label":"l","expectedRevision":"r"}"#, #"{"kind":"history.apply"}"#, #"{"kind":"feedback.send"}"#, #"{"kind":"unknown"}"#] { XCTAssertFalse(allows(hostile, mode), "\(mode) \(hostile)") }
        }
        XCTAssertFalse(allows(text, .readOnly)); XCTAssertFalse(allows(text, .annotate)); XCTAssertTrue(allows(text, .edit))
        XCTAssertFalse(allows(#"{"kind":"annotation.create"}"#, .readOnly)); XCTAssertFalse(allows(#"{"kind":"annotation.create"}"#, .edit)); XCTAssertTrue(allows(#"{"kind":"annotation.create"}"#, .annotate))
        XCTAssertFalse(allows(#"{"kind":"checkpoint.create","checkpointId":"pairing-r2","scopeId":"root","parentCheckpointId":null}"#, .readOnly))
        XCTAssertFalse(allows(#"{"kind":"checkpoint.create","checkpointId":"pairing-r2","scopeId":"root","parentCheckpointId":null}"#, .annotate))
        XCTAssertTrue(allows(#"{"kind":"checkpoint.create","checkpointId":"pairing-r2","scopeId":"root","parentCheckpointId":null}"#, .edit))
        XCTAssertFalse(allows(#"{"kind":"checkpoint.create","checkpointId":"pairing-r9","scopeId":"root","parentCheckpointId":null}"#, .edit), "only the next checkpoint")
        XCTAssertFalse(allows(#"{"kind":"checkpoint.create","checkpointId":"pairing-r2","scopeId":"home","parentCheckpointId":null}"#, .edit))
    }
    func testEditRefusesEveryStructuralOperation() {
        let a = artifact()
        func mutation(_ operation: String) -> String { #"{"eventId":"e","actorId":"you","scopeId":"root","branchId":"main","baseRevision":"r","transactionId":"e","operations":[\#(operation)]}"# }
        let structural = [#"{"op":"insert","parentId":"home","beforeId":null,"node":{"id":"n","type":"Text","props":{"text":"x"},"children":[]}}"#, #"{"op":"remove","nodeId":"title"}"#, #"{"op":"move","nodeId":"title","parentId":"root","beforeId":null}"#,
            #"{"op":"setType","nodeId":"title","type":"Button"}"#, #"{"op":"setProps","nodeId":"title","set":{"width":300},"unset":[]}"#, #"{"op":"setProps","nodeId":"title","set":{"text":"x"},"unset":["title"]}"#,
            #"{"op":"setProps","nodeId":"title","set":{"text":3},"unset":[]}"#, ##"{"op":"setProps","nodeId":"title","set":{"text":"x","accent":"#ff0000"},"unset":[]}"##, #"{"op":"setProps","nodeId":"title","set":{},"unset":[]}"#, #"{"op":"setProps","nodeId":"root","set":{"screens":"x"},"unset":[]}"#]
        for operation in structural { XCTAssertFalse(CanvasAttachmentPolicy.permits(mutation(operation), mode: .edit, artifact: a, nextCheckpointID: "pairing-r2"), operation) }
        XCTAssertFalse(CanvasAttachmentPolicy.permits(mutation(#"{"op":"text","nodeId":"raw","text":"ok"},{"op":"remove","nodeId":"title"}"#), mode: .edit, artifact: a, nextCheckpointID: "pairing-r2"), "one structural op among text ops refuses the whole command")
        XCTAssertFalse(CanvasAttachmentPolicy.permits(#"{"eventId":"e","actorId":"you","scopeId":"home","branchId":"main","baseRevision":"r","transactionId":"e","operations":[{"op":"text","nodeId":"raw","text":"x"}]}"#, mode: .edit, artifact: a, nextCheckpointID: "pairing-r2"), "document scope only")
        for ok in [#"{"op":"text","nodeId":"raw","text":"x"}"#, #"{"op":"setProps","nodeId":"title","set":{"text":"x"},"unset":[]}"#, #"{"op":"setProps","nodeId":"go","set":{"title":"x"},"unset":[]}"#] {
            XCTAssertTrue(CanvasAttachmentPolicy.permits(mutation(ok), mode: .edit, artifact: a, nextCheckpointID: "pairing-r2"), ok)
        }
    }
    func testReadOnlyMountsTheExactCheckpointAndNeverSendsAnythingButQueries() async throws {
        let engine = Engine(folder: dir), m = model(.readOnly, engine: engine)
        try await m.mount()
        try m.show(screen: "home", viewport: "phone")
        XCTAssertEqual(m.pageURL, dir.appendingPathComponent("home@phone.html"), "the page of the exported checkpoint folder")
        XCTAssertThrowsError(try m.show(screen: "ghost", viewport: "phone")); XCTAssertThrowsError(try m.show(screen: "home", viewport: "tablet"))
        for attempt in [{ try await m.beginEdit() }, { try await m.setText(nodeId: "title", "x") }, { _ = try await m.save() }, { try await m.addComment(nodeId: "title", "c") }, { try await m.send(self.text) },
                        { try await m.send(#"{"kind":"branch.fork","eventId":"e","actorId":"a","branchId":"b","label":"l","expectedRevision":"r"}"#) }, { try await m.send(#"{"kind":"history.apply"}"#) }] {
            do { try await attempt(); XCTFail("read-only mode ran a command") } catch let error as CanvasControlError { XCTAssertEqual(error.code, "mode_refused") }
        }
        XCTAssertEqual(engine.mutations, [], "no command that could move a branch head was ever sent")
        XCTAssertEqual(engine.head.revision, "rev-9"); XCTAssertEqual(engine.head.branch, "main")
    }
    func testF2cMountComparesTheArtifactsCanvasDocumentAndBranchToTheRetainedExport() async throws {
        for (name, change) in [("document", { (a: inout CanvasArtifact) in a.documentID = "other-document" }), ("branch", { (a: inout CanvasArtifact) in a.branchID = "other-branch" }), ("canvas", { (a: inout CanvasArtifact) in a.canvasID = "other-canvas" })] as [(String, (inout CanvasArtifact) -> Void)] {
            var wrong = artifact(); change(&wrong)
            let m = CanvasAttachmentModel(artifact: wrong, mode: .readOnly, nextCheckpointID: "pairing-r2", engine: Engine(folder: dir), onSave: { _ in })
            do { try await m.mount(); XCTFail("mounted an artifact whose \(name) is not the retained export's") } catch let error as CanvasControlError { XCTAssertEqual(error.code, "checkpoint_missing", name) }
            XCTAssertNil(m.pageURL, name)
        }
        let m = model(.readOnly, engine: Engine(folder: dir)); try await m.mount()
        XCTAssertEqual(m.manifest?.documentId, "d"); XCTAssertEqual(m.manifest?.branchId, "main")
    }
    func testMountRefusesAnArtifactThatDoesNotMatchItsCheckpoint() async throws {
        let engine = Engine(folder: dir)
        var wrong = artifact(); wrong.screens = ["ghost"]
        let m = CanvasAttachmentModel(artifact: wrong, mode: .readOnly, nextCheckpointID: "pairing-r2", engine: engine, onSave: { _ in })
        do { try await m.mount(); XCTFail("mounted a mismatched artifact") } catch let error as CanvasControlError { XCTAssertEqual(error.code, "checkpoint_missing") }
        XCTAssertNotNil(m.failure); XCTAssertNil(m.pageURL)
        let missing = CanvasAttachmentModel(artifact: artifact(), mode: .readOnly, nextCheckpointID: "pairing-r2", engine: Engine(folder: dir.appendingPathComponent("gone")), onSave: { _ in })
        do { try await missing.mount(); XCTFail("mounted a missing folder") } catch {}
    }
    func testEditStartsFromTheExactCheckpointWhenTheHeadIsAtItAndRestoresWhenNot() async throws {
        let at = Engine(folder: dir); at.head = ("rev-1", "main")
        let m1 = model(.edit, engine: at); try await m1.mount(); try await m1.beginEdit()
        XCTAssertFalse(at.sent.contains { $0.contains("restore.apply") }, "already at the checkpoint: no restore")
        let behind = Engine(folder: dir)
        let m2 = model(.edit, engine: behind); try await m2.mount(); try await m2.beginEdit()
        XCTAssertEqual(behind.sent.filter { $0.contains("restore.apply") }.count, 1)
        let apply = try CanvasJSON.parse(Data(try XCTUnwrap(behind.sent.first { $0.contains("restore.apply") }).utf8))
        XCTAssertEqual(apply["request"]?["checkpointId"]?.text, "pairing-r1"); XCTAssertEqual(apply["request"]?["scopeId"]?.text, "root"); XCTAssertEqual(apply["request"]?["statePolicy"]?.text, "preserve-compatible")
        XCTAssertEqual(apply["request"]?["expectedRevision"]?.text, "rev-9"); XCTAssertEqual(apply["planHash"]?.text, String(repeating: "d", count: 64))
        XCTAssertEqual(behind.head.branch, "branch-2", "the engine continued on a new branch; nothing newer was lost")
    }
    func testEditReplacesTextOnlyAndSavesTheNextCheckpointOnce() async throws {
        let engine = Engine(folder: dir); engine.head = ("rev-1", "main")
        var saved: [CanvasArtifact] = []
        let m = model(.edit, engine: engine) { saved.append($0) }
        try await m.mount(); try await m.beginEdit()
        try await m.setText(nodeId: "title", "Welcome back")        // a kit Text node: its text prop
        try await m.setText(nodeId: "go", "Next")                   // a Button: its title prop
        try await m.setText(nodeId: "raw", "changed")               // a core text node: the text operation
        do { try await m.setText(nodeId: "home", "x"); XCTFail("a stack has no text") } catch let error as CanvasControlError { XCTAssertEqual(error.code, "not_editable") }
        do { try await m.setText(nodeId: "ghost", "x"); XCTFail("unknown element") } catch {}
        let edits = try engine.mutations.map { try CanvasJSON.parse(Data($0.utf8)) }
        XCTAssertEqual(edits.count, 3)
        XCTAssertEqual(edits[0]["operations"]?.list?.first?["set"]?["text"]?.text, "Welcome back"); XCTAssertEqual(edits[1]["operations"]?.list?.first?["set"]?["title"]?.text, "Next"); XCTAssertEqual(edits[2]["operations"]?.list?.first?["op"]?.text, "text")
        XCTAssertEqual(edits[1]["baseRevision"]?.text, "rev-edit-\(engine.sent.firstIndex(of: engine.mutations[0])! + 1)", "each edit builds on the previous acknowledgement")
        try await m.refreshEditPreview(screen: "home", viewport: "phone")
        XCTAssertEqual(try String(contentsOf: try XCTUnwrap(m.pageURL)), "<p>preview 1</p>")
        XCTAssertEqual(try String(contentsOf: dir.appendingPathComponent("home@phone.html")), "<p>exact</p>", "the exact checkpoint's page is untouched by an edit preview")
        let result = try await m.save()
        XCTAssertEqual(result.checkpointID, "pairing-r2"); XCTAssertEqual(result.revision, 2); XCTAssertEqual(result.createdBy, "you")
        XCTAssertEqual(result.canvasID, "c"); XCTAssertEqual(result.documentID, "d"); XCTAssertEqual(result.intakeID, intake); XCTAssertEqual(result.visualID, "pairing"); XCTAssertEqual(result.branchID, "main")
        XCTAssertEqual(saved.first, result, "onSave called with the saved artifact")
        let creates = engine.sent.filter { $0.contains("checkpoint.create") }
        XCTAssertEqual(creates.count, 1); XCTAssertTrue(creates[0].contains(#""checkpointId":"pairing-r2""#))
        let retried = try await m.save()   // a retry of the same save: the engine answers with the original
        XCTAssertEqual(retried, result); XCTAssertEqual(engine.created.count, 1, "one checkpoint, not two")
        XCTAssertEqual(engine.checkpoints["pairing-r1"]?.revision, "rev-1", "the earlier revision is untouched")
    }
    // MARK: fix round
    private func edited(_ engine: Engine, saved: @escaping (CanvasArtifact) -> Void) async throws -> CanvasAttachmentModel {
        engine.head = ("rev-1", "main")
        let m = model(.edit, engine: engine, saved: saved)
        try await m.mount(); try await m.beginEdit(); try await m.setText(nodeId: "title", "Mine")
        return m
    }
    func testF2SaveCheckpointsTheDisplayedRevisionAndAMovedHeadIsAConflictWithNothingCreated() async throws {
        let engine = Engine(folder: dir); var saved: [CanvasArtifact] = []
        let m = try await edited(engine) { saved.append($0) }
        let displayed = engine.head   // the acknowledged edit the user is looking at
        engine.head = ("rev-producer", "main")   // a producer commits something else
        do { _ = try await m.save(); XCTFail("saved a head the user never saw") } catch let error as CanvasControlError { XCTAssertEqual(error.code, "stale") }
        XCTAssertNil(engine.checkpoints["pairing-r2"], "no checkpoint of the producer's tree"); XCTAssertTrue(saved.isEmpty, "no callback")
        let create = try CanvasJSON.parse(Data(try XCTUnwrap(engine.sent.last { $0.contains("checkpoint.create") }).utf8))
        XCTAssertEqual(create["expectedRevision"]?.text, displayed.revision, "pinned to the displayed revision, not the latest head")
        XCTAssertEqual(create["expectedBranchId"]?.text, displayed.branch)
    }
    func testF2AnExistingCheckpointOfAnotherEditIsRefusedAndAnEditAfterASaveIsNotSilentlyReplacedByTheOldOne() async throws {
        let engine = Engine(folder: dir); var saved: [CanvasArtifact] = []
        let m = try await edited(engine) { saved.append($0) }
        engine.checkpoints["pairing-r2"] = ("rev-someone-elses", "main")   // r2 already exists for a different edit
        do { _ = try await m.save(); XCTFail("accepted a checkpoint it did not make") } catch let error as CanvasControlError { XCTAssertEqual(error.code, "identity") }
        XCTAssertTrue(saved.isEmpty)
        engine.checkpoints["pairing-r2"] = nil
        let first = try await m.save()
        try await m.setText(nodeId: "go", "Another edit")
        do { _ = try await m.save(); XCTFail("reported the earlier save as the new edit") } catch let error as CanvasControlError { XCTAssertEqual(error.code, "identity") }
        XCTAssertEqual(saved, [first], "the second edit was not saved, and was not called saved")
    }
    func testF2AnAcknowledgementLossRetryReturnsTheOriginalSave() async throws {
        let engine = Engine(folder: dir); var saved: [CanvasArtifact] = []
        let m = try await edited(engine) { saved.append($0) }
        engine.loseNextCreateAck = true
        do { _ = try await m.save(); XCTFail("the acknowledgement was lost") } catch let error as CanvasControlError { XCTAssertEqual(error.code, "engine_timeout") }
        XCTAssertTrue(saved.isEmpty, "no callback without an acknowledged save")
        engine.head = ("rev-producer", "main")   // and the head has moved meanwhile
        let result = try await m.save()
        XCTAssertEqual(saved, [result]); XCTAssertEqual(engine.created.count, 1)
        let creates = try engine.sent.filter { $0.contains("checkpoint.create") }.map { try CanvasJSON.parse(Data($0.utf8)) }
        XCTAssertEqual(creates.count, 2)
        guard creates.count == 2 else { return }
        XCTAssertEqual(creates[0]["eventId"]?.text, creates[1]["eventId"]?.text, "the same event ID"); XCTAssertEqual(creates[0]["expectedRevision"]?.text, creates[1]["expectedRevision"]?.text)
        XCTAssertEqual(result.branchID, "main")
    }
    func testF6EachReplacementPublishesItsOwnWorkingPreviewOutsideTheImmutableExport() async throws {
        let engine = Engine(folder: dir); engine.head = ("rev-1", "main")
        try FileManager.default.createDirectory(at: dir.appendingPathComponent("assets"), withIntermediateDirectories: true)
        try Data("body{}".utf8).write(to: dir.appendingPathComponent("assets/kit.css"))
        let before = Set(try FileManager.default.contentsOfDirectory(atPath: dir.path))
        let m = model(.edit, engine: engine)
        try await m.mount(); try await m.beginEdit()
        try await m.refreshEditPreview(screen: "home", viewport: "phone")
        let first = try XCTUnwrap(m.pageURL)
        try await m.setText(nodeId: "title", "One"); try await m.refreshEditPreview(screen: "home", viewport: "phone")
        let second = try XCTUnwrap(m.pageURL)
        try await m.setText(nodeId: "title", "Two"); try await m.refreshEditPreview(screen: "home", viewport: "phone")
        let third = try XCTUnwrap(m.pageURL)
        XCTAssertEqual(Set([first, second, third]).count, 3, "a new URL each time, so the web view cannot keep the old DOM")
        XCTAssertEqual(try String(contentsOf: third), "<p>preview 3</p>")
        XCTAssertEqual(try String(contentsOf: second.deletingLastPathComponent().appendingPathComponent("assets/kit.css")), "body{}", "a working preview carries its own stylesheet beside it")
        for url in [first, second, third] { XCTAssertFalse(url.path.hasPrefix(dir.path + "/"), "a working preview inside the immutable export: \(url.path)") }
        XCTAssertEqual(Set(try FileManager.default.contentsOfDirectory(atPath: dir.path)), before, "the export folder gained nothing")
        XCTAssertEqual(try String(contentsOf: dir.appendingPathComponent("home@phone.html")), "<p>exact</p>")
    }
    func testSaveRefusesAWrongNextCheckpointID() async throws {
        let engine = Engine(folder: dir); engine.head = ("rev-1", "main")
        let m = CanvasAttachmentModel(artifact: artifact(), mode: .edit, nextCheckpointID: "pairing-r5", engine: engine, onSave: { _ in XCTFail("saved") })
        try await m.mount(); try await m.beginEdit()
        do { _ = try await m.save(); XCTFail() } catch let error as CanvasControlError { XCTAssertEqual(error.code, "artifact_invalid") }
        XCTAssertFalse(engine.sent.contains { $0.contains("checkpoint.create") })
    }
    func testAnnotateAddsACommentOnTheMountedRevisionAndNothingElse() async throws {
        let engine = Engine(folder: dir), m = model(.annotate, engine: engine)
        try await m.mount()
        try await m.addComment(nodeId: "title", "Friendlier?")
        let created = try CanvasJSON.parse(Data(try XCTUnwrap(engine.sent.last).utf8))
        XCTAssertEqual(created["kind"]?.text, "annotation.create"); XCTAssertEqual(created["nodeId"]?.text, "title"); XCTAssertEqual(created["subjectRevision"]?.text, "rev-1", "the checkpoint's own revision, not the head")
        XCTAssertEqual(created["actorId"]?.text, "canvas-user")
        _ = try await m.comments()
        do { try await m.beginEdit(); XCTFail("edit in annotate mode") } catch let error as CanvasControlError { XCTAssertEqual(error.code, "mode_refused") }
        do { try await m.setText(nodeId: "title", "x"); XCTFail() } catch {}
        XCTAssertEqual(engine.mutations.map { (try? CanvasJSON.parse(Data($0.utf8)))?["kind"]?.text }, ["annotation.create"])
    }
    func testModeIsEnforcedAtTheMomentOfSendingNotWhenTheModelWasMade() async throws {
        let engine = Engine(folder: dir); engine.head = ("rev-1", "main")
        let m = model(.edit, engine: engine)
        try await m.mount(); try await m.beginEdit()
        m.mode = .readOnly
        do { try await m.setText(nodeId: "title", "x"); XCTFail("edit ran after switching to read-only") } catch let error as CanvasControlError { XCTAssertEqual(error.code, "mode_refused") }
        XCTAssertEqual(engine.mutations, [])
    }
}
