import XCTest
@testable import FlightDeck

private let exportCSS = Data("body{color:red}".utf8)
private let exportCSSHash = CanvasBlobStore.hash(exportCSS)

// The writer: what lands where, and what is refused. The pages themselves are made by TypeScript (see test/export-checkpoint.test.ts).
@MainActor
final class CanvasCheckpointExportTests: XCTestCase {
    var dir: URL!
    override func setUp() { dir = FileManager.default.temporaryDirectory.appendingPathComponent("canvas-export-" + UUID().uuidString); try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true) }
    override func tearDown() { try? FileManager.default.removeItem(at: dir) }
    func manifest(_ id: String = "pairing-r1", files: [String: String] = [:]) -> String {
        #"{"format":"flightdeck-checkpoint-export","checkpointId":"\#(id)","screens":[{"id":"home","label":"Home"}],"viewports":[{"id":"phone","profile":"p","width":390,"height":844}],"defaultScreen":"home","defaultViewport":"phone","pages":{"home@phone":"home@phone.html"},"entry":"home@phone.html","hashes":{"treeHash":"\#(String(repeating: "b", count: 64))","files":\#(String(decoding: try! JSONSerialization.data(withJSONObject: files), as: UTF8.self))}}"#
    }
    func reply(id: String = "pairing-r1", pages: [(String, String)] = [("home@phone.html", "<p>x</p>")], assets: [(String, String, Int)] = [("assets/kit.css", exportCSSHash, exportCSS.count)], json: String? = nil, entry: String? = nil) -> String {
        let html = pages.map { CanvasJSON.object([("path", .string($0.0)), ("html", .string($0.1))]).json }.joined(separator: ",")
        let files = assets.map { CanvasJSON.object([("path", .string($0.0)), ("blobHash", .string($0.1)), ("byteLength", .number(Double($0.2)))]).json }.joined(separator: ",")
        return CanvasJSON.object([("checkpointId", .string(id)), ("treeHash", .string(String(repeating: "b", count: 64))), ("entry", .string(entry ?? pages[0].0)), ("html", .array([])), ("assets", .array([])), ("checkpointJson", .string(json ?? manifest(id)))]).json
            .replacingOccurrences(of: #""html":[]"#, with: #""html":[\#(html)]"#).replacingOccurrences(of: #""assets":[]"#, with: #""assets":[\#(files)]"#)
    }
    func plan(_ text: String? = nil) throws -> CanvasCheckpointExportPlan { try CanvasCheckpointExportPlan(reply: text ?? reply()) }
    let blob: (String) throws -> Data = { hash in guard hash == exportCSSHash else { throw CanvasStorageError.missingBlob }; return exportCSS }

    func testWritesPagesAssetsAndManifestRelativelyAndReportsTheFiles() throws {
        let out = dir.appendingPathComponent("out")
        let files = try CanvasExportWriter.write(try plan(), to: out.path, blob: blob)
        XCTAssertEqual(files, ["assets/kit.css", "checkpoint.json", "home@phone.html"])
        XCTAssertEqual(try Data(contentsOf: out.appendingPathComponent("assets/kit.css")), exportCSS)
        XCTAssertEqual(try String(contentsOf: out.appendingPathComponent("home@phone.html")), "<p>x</p>")
        XCTAssertEqual(try CanvasExportManifest.read(out).checkpointId, "pairing-r1")
    }
    func testUnsafePathsAndShapesAreRefusedBeforeAnythingIsWritten() throws {
        for path in ["../escape@x.html", "/abs@x.html", "a/b@x.html", ".hidden@x.html", "sp ace@x.html", "x@y.htm", "nul\0@x.html", String(repeating: "a", count: 200) + "@x.html"] {
            XCTAssertThrowsError(try plan(reply(pages: [(path, "x")])), path)
        }
        for asset in ["../kit.css", "assets/../kit.css", "assets/a/b/c", "kit.css", "assets//x", "assets/.x"] { XCTAssertThrowsError(try plan(reply(assets: [(asset, exportCSSHash, 1)])), asset) }
        XCTAssertThrowsError(try plan(reply(pages: [("a@b.html", "x"), ("a@b.html", "y")])), "duplicate name")
        XCTAssertThrowsError(try plan(reply(entry: "missing@x.html")), "entry must be a page")
        XCTAssertThrowsError(try plan(reply(assets: [("assets/x", "not-a-hash", 1)])))
        XCTAssertThrowsError(try plan(reply(pages: [("a@b.html", String(repeating: "x", count: CanvasCheckpointExportPlan.maxHTMLBytes + 1))])), "page bytes bounded")
        XCTAssertThrowsError(try plan(reply(pages: (0...CanvasCheckpointExportPlan.maxPages).map { ("p\($0)@v.html", "x") })), "page count bounded")
        XCTAssertThrowsError(try plan("{}")); XCTAssertThrowsError(try plan("not json"))
        XCTAssertTrue(CanvasCheckpointExportPlan.isSafe("home@phone.html")); XCTAssertTrue(CanvasCheckpointExportPlan.isSafe("assets/blobs/\(exportCSSHash)"))
    }
    func testFolderConfinement() throws {
        // A foreign, non-empty folder is never written into, and nothing in it changes.
        let foreign = dir.appendingPathComponent("foreign"); try FileManager.default.createDirectory(at: foreign, withIntermediateDirectories: true)
        try Data("mine".utf8).write(to: foreign.appendingPathComponent("notes.txt"))
        XCTAssertThrowsError(try CanvasExportWriter.write(try plan(), to: foreign.path, blob: blob)) { XCTAssertEqual(($0 as? CanvasControlError)?.code, "out_unavailable") }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: foreign.path), ["notes.txt"])
        XCTAssertEqual(try String(contentsOf: foreign.appendingPathComponent("notes.txt")), "mine")
        // A symbolic link in place of the folder is not followed.
        let target = dir.appendingPathComponent("target"); try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        let link = dir.appendingPathComponent("link"); try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
        XCTAssertThrowsError(try CanvasExportWriter.write(try plan(), to: link.path, blob: blob))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: target.path), [])
        // A symlinked sub-folder cannot redirect a write out of the export.
        let sneaky = dir.appendingPathComponent("sneaky"), outside = dir.appendingPathComponent("outside")
        try FileManager.default.createDirectory(at: sneaky, withIntermediateDirectories: true); try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        try CanvasExportWriter.write(try plan(), to: sneaky.path, blob: blob)
        try FileManager.default.removeItem(at: sneaky.appendingPathComponent("assets")); try FileManager.default.createSymbolicLink(at: sneaky.appendingPathComponent("assets"), withDestinationURL: outside)
        XCTAssertThrowsError(try CanvasExportWriter.write(try plan(), to: sneaky.path, blob: blob))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: outside.path), [], "a write escaped through a symlinked folder")
        // A symlink where a file goes is refused, and its target untouched.
        let victim = dir.appendingPathComponent("victim.txt"); try Data("keep".utf8).write(to: victim)
        let again = dir.appendingPathComponent("again"); try CanvasExportWriter.write(try plan(), to: again.path, blob: blob)
        try FileManager.default.removeItem(at: again.appendingPathComponent("home@phone.html")); try FileManager.default.createSymbolicLink(at: again.appendingPathComponent("home@phone.html"), withDestinationURL: victim)
        XCTAssertThrowsError(try CanvasExportWriter.write(try plan(), to: again.path, blob: blob))
        XCTAssertEqual(try String(contentsOf: victim), "keep")
        // Relative, empty and NUL paths are refused.
        for bad in ["relative/dir", "", "/tmp/a\0b"] { XCTAssertThrowsError(try CanvasExportWriter.write(try plan(), to: bad, blob: blob), bad) }
    }
    func testAnEarlierExportOfTheSameCheckpointIsReplacedButAnotherIsNot() throws {
        let out = dir.appendingPathComponent("out")
        try CanvasExportWriter.write(try plan(), to: out.path, blob: blob)
        try CanvasExportWriter.write(try plan(reply(pages: [("home@phone.html", "<p>changed</p>")])), to: out.path, blob: blob)
        XCTAssertEqual(try String(contentsOf: out.appendingPathComponent("home@phone.html")), "<p>changed</p>")
        XCTAssertThrowsError(try CanvasExportWriter.write(try plan(reply(id: "pairing-r2")), to: out.path, blob: blob))
        XCTAssertEqual(try CanvasExportManifest.read(out).checkpointId, "pairing-r1")
    }
    func testAPinnedBlobThatIsMissingOrDiffersIsVersionMissingAndWritesNoManifest() throws {
        let out = dir.appendingPathComponent("out")
        XCTAssertThrowsError(try CanvasExportWriter.write(try plan(), to: out.path, blob: { _ in throw CanvasStorageError.missingBlob }))
        XCTAssertThrowsError(try CanvasExportWriter.write(try plan(), to: out.path, blob: { _ in Data("other bytes".utf8) })) { XCTAssertEqual(($0 as? CanvasControlError)?.code, "version_missing") }
        XCTAssertFalse(FileManager.default.fileExists(atPath: out.path), "a refused export left no half-export behind")
        XCTAssertNoThrow(try CanvasExportWriter.write(try plan(), to: out.path, blob: blob), "and the retry is not blocked")
    }
    func testTheCacheTrustsAFolderOnlyWhileEveryListedFileStillHashesRight() throws {
        let cache = CanvasExportCache(root: dir.appendingPathComponent("exports")), folder = cache.folder(canvasId: "canvas", checkpointId: "pairing-r1")
        XCTAssertNil(cache.verified(folder, checkpointId: "pairing-r1"))
        let page = Data("<p>x</p>".utf8)
        let json = manifest(files: ["home@phone.html": CanvasBlobStore.hash(page), "assets/kit.css": exportCSSHash])
        try CanvasExportWriter.write(try plan(reply(json: json)), to: folder.path, blob: blob)
        XCTAssertNotNil(cache.verified(folder, checkpointId: "pairing-r1"))
        XCTAssertNil(cache.verified(folder, checkpointId: "pairing-r2"), "a folder of another checkpoint")
        try Data("tampered".utf8).write(to: folder.appendingPathComponent("assets/kit.css"))
        XCTAssertNil(cache.verified(folder, checkpointId: "pairing-r1"), "changed bytes are not the checkpoint")
        XCTAssertNotEqual(cache.folder(canvasId: "canvas", checkpointId: "a/../b"), cache.folder(canvasId: "canvas", checkpointId: "ab"))
        XCTAssertFalse(cache.folder(canvasId: "canvas", checkpointId: "../../etc").path.contains(".."), "a checkpoint ID never becomes a path part")
    }

    // MARK: snapshot selection and the layout proof (pure)
    func exportManifest() throws -> CanvasExportManifest {
        try JSONDecoder().decode(CanvasExportManifest.self, from: Data(#"{"format":"flightdeck-checkpoint-export","checkpointId":"c","screens":[{"id":"home","label":"H"},{"id":"settings","label":"S"},{"id":"empty","label":"E"}],"viewports":[{"id":"phone","profile":"p","width":390,"height":844},{"id":"tablet","profile":"p","width":820,"height":1180},{"id":"desktop","profile":"p","width":1000,"height":700}],"defaultScreen":"home","defaultViewport":"phone","pages":{"home@phone":"a.html","settings@phone":"b.html","empty@phone":"c.html","home@tablet":"d.html","home@desktop":"e.html","settings@tablet":"f.html"},"entry":"a.html","hashes":{"treeHash":"x","files":{}}}"#.utf8))
    }
    func testTheDefaultSnapshotSetIsEveryScreenAtTheDefaultViewportPlusTheDefaultScreenAtEveryViewport() throws {
        let m = try exportManifest()
        let names = { (pairs: [(screen: String, viewport: String)]) in pairs.map { "\($0.screen)@\($0.viewport)" } }
        XCTAssertEqual(names(try CanvasSnapshotter.combinations(m, screens: [], viewports: [])), ["home@phone", "settings@phone", "empty@phone", "home@tablet", "home@desktop"])
        XCTAssertEqual(names(try CanvasSnapshotter.combinations(m, screens: ["settings"], viewports: [])), ["settings@phone"])
        XCTAssertEqual(names(try CanvasSnapshotter.combinations(m, screens: [], viewports: ["tablet", "desktop"])), ["home@tablet", "home@desktop"])
        XCTAssertEqual(names(try CanvasSnapshotter.combinations(m, screens: ["home", "settings"], viewports: ["tablet", "phone"])), ["home@tablet", "home@phone", "settings@tablet", "settings@phone"])
        XCTAssertEqual(names(try CanvasSnapshotter.combinations(m, screens: ["home", "home"], viewports: [])), ["home@phone"], "repeats collapse")
        XCTAssertThrowsError(try CanvasSnapshotter.combinations(m, screens: ["ghost"], viewports: [])) { XCTAssertEqual(($0 as? CanvasControlError)?.code, "unknown_page") }
        XCTAssertThrowsError(try CanvasSnapshotter.combinations(m, screens: ["empty"], viewports: ["desktop"]), "a page the export does not hold")
    }
    func testLayoutIsFinalOnlyAfterThreeIdenticalFinishedMeasurements() {
        let done = CanvasLayoutSample(fonts: "loaded", ready: "complete", styles: 1, stylesLoaded: 1, nodes: 9, scrollWidth: 390, scrollHeight: 844, layout: "aa")
        XCTAssertFalse(CanvasLayoutProof.isFinal([])); XCTAssertFalse(CanvasLayoutProof.isFinal([done, done]), "two samples are not enough")
        XCTAssertTrue(CanvasLayoutProof.isFinal([done, done, done]))
        var moved = done; moved.layout = "bb"
        XCTAssertFalse(CanvasLayoutProof.isFinal([done, done, moved]), "boxes moved between the last two measurements")
        XCTAssertTrue(CanvasLayoutProof.isFinal([done, moved, moved, moved]), "settled after earlier movement")
        func unfinished(_ edit: (inout CanvasLayoutSample) -> Void) -> CanvasLayoutSample { var s = done; edit(&s); return s }
        for sample in [unfinished { $0.fonts = "loading" }, unfinished { $0.ready = "interactive" }, unfinished { $0.stylesLoaded = 0 }, unfinished { $0.nodes = 0 }] {
            XCTAssertFalse(CanvasLayoutProof.isFinal([sample, sample, sample, sample]), "\(sample)")
        }
        var tall = done; tall.scrollHeight = 900
        XCTAssertFalse(CanvasLayoutProof.isFinal([done, done, tall]), "scroll size changed")
    }
    func testAnArtifactIsAConsistentDurableReferenceNotAURL() throws {
        let intake = UUID()
        var a = CanvasArtifact(canvasID: "c", documentID: "d", branchID: "main", checkpointID: "pairing-r2", screens: ["home"], viewports: ["phone"], createdBy: "round", intakeID: intake, visualID: "pairing", revision: 2)
        XCTAssertNoThrow(try a.validate())
        XCTAssertEqual(try JSONDecoder().decode(CanvasArtifact.self, from: JSONEncoder().encode(a)), a)
        let json = String(decoding: try JSONEncoder().encode(a), as: UTF8.self)
        for key in ["canvasID", "documentID", "branchID", "checkpointID", "screens", "viewports", "createdBy", "intakeID", "visualID", "revision"] { XCTAssertTrue(json.contains("\"\(key)\""), key) }
        XCTAssertFalse(json.contains("http") || json.contains("localhost") || json.contains("file:"), "a reference, never a URL")
        XCTAssertEqual(CanvasArtifact.checkpointID(visualID: "pairing", revision: 3), "pairing-r3")
        a.createdBy = "robot"; XCTAssertThrowsError(try a.validate()); a.createdBy = "you"
        a.checkpointID = "pairing-r9"; XCTAssertThrowsError(try a.validate(), "checkpoint not named for its revision"); a.checkpointID = "pairing-r2"
        a.visualID = "../x"; XCTAssertThrowsError(try a.validate())
    }
}
