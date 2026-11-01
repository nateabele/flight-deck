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
    static let tree = String(repeating: "b", count: 64)
    /// What the manifest's own hash map says: every page by the hash of its bytes, every asset by its blob hash.
    func coverage(pages: [(String, String)], assets: [(String, String, Int)]) -> [String: String] {
        var map: [String: String] = [:]
        for page in pages { map[page.0] = CanvasBlobStore.hash(Data(page.1.utf8)) }
        for asset in assets { map[asset.0] = asset.1 }
        return map
    }
    func manifest(_ id: String = "pairing-r1", files: [String: String] = [:], canvas: String = "canvas-a", document: String = "doc-a", tree: String = tree) -> String {
        #"{"format":"flightdeck-checkpoint-export","canvasId":"\#(canvas)","documentId":"\#(document)","branchId":"main","checkpointId":"\#(id)","screens":[{"id":"home","label":"Home"}],"viewports":[{"id":"phone","profile":"p","width":390,"height":844}],"defaultScreen":"home","defaultViewport":"phone","pages":{"home@phone":"home@phone.html"},"entry":"home@phone.html","hashes":{"treeHash":"\#(tree)","files":\#(String(decoding: try! JSONSerialization.data(withJSONObject: files), as: UTF8.self))}}"#
    }
    func reply(id: String = "pairing-r1", canvas: String = "canvas-a", document: String = "doc-a", tree: String = tree, pages: [(String, String)] = [("home@phone.html", "<p>x</p>")], assets: [(String, String, Int)] = [("assets/kit.css", exportCSSHash, exportCSS.count)], json: String? = nil, entry: String? = nil) -> String {
        let html = pages.map { CanvasJSON.object([("path", .string($0.0)), ("html", .string($0.1))]).json }.joined(separator: ",")
        let files = assets.map { CanvasJSON.object([("path", .string($0.0)), ("blobHash", .string($0.1)), ("byteLength", .number(Double($0.2)))]).json }.joined(separator: ",")
        return CanvasJSON.object([("checkpointId", .string(id)), ("treeHash", .string(tree)), ("entry", .string(entry ?? pages[0].0)), ("html", .array([])), ("assets", .array([])), ("checkpointJson", .string(json ?? manifest(id, files: coverage(pages: pages, assets: assets), canvas: canvas, document: document, tree: tree)))]).json
            .replacingOccurrences(of: #""html":[]"#, with: #""html":[\#(html)]"#).replacingOccurrences(of: #""assets":[]"#, with: #""assets":[\#(files)]"#)
    }
    func plan(_ text: String? = nil) throws -> CanvasCheckpointExportPlan { try CanvasCheckpointExportPlan(reply: text ?? reply(), canvas: "canvas-a", document: "doc-a") }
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
    /// A sealed export in a fresh cache, with the checkpoint's real pages and an asset, as `CanvasControl.exportFolder` leaves it.
    func sealedCache() throws -> (cache: CanvasExportCache, folder: URL) {
        try? FileManager.default.removeItem(at: dir.appendingPathComponent("exports"))
        let cache = CanvasExportCache(root: dir.appendingPathComponent("exports")), folder = cache.folder(canvasId: "canvas-a", checkpointId: "pairing-r1")
        let page = Data("<p>x</p>".utf8)
        let json = manifest(files: ["home@phone.html": CanvasBlobStore.hash(page), "assets/kit.css": exportCSSHash])
        let made = try plan(reply(json: json))
        try CanvasExportWriter.write(made, to: folder.path, blob: blob)
        try cache.seal(made, in: folder, canvasId: "canvas-a", documentId: "doc-a")
        return (cache, folder)
    }
    func trusted(_ cache: CanvasExportCache, _ folder: URL, canvas: String = "canvas-a", document: String = "doc-a", checkpoint: String = "pairing-r1") -> CanvasExportManifest? {
        cache.verified(folder, canvasId: canvas, documentId: document, checkpointId: checkpoint)
    }
    func rewrite(_ folder: URL, _ edit: (String) -> String) throws {
        let url = folder.appendingPathComponent("checkpoint.json")
        try Data(edit(try String(contentsOf: url, encoding: .utf8)).utf8).write(to: url)
    }
    func testF2cTheCacheIsBoundToTheExpectedCanvasRegisteredDocumentAndCheckpoint() throws {
        let (cache, folder) = try sealedCache()
        XCTAssertNotNil(trusted(cache, folder))
        XCTAssertNil(trusted(cache, folder, canvas: "canvas-b"), "another canvas")
        XCTAssertNil(trusted(cache, folder, document: "doc-b"), "a document the canvas is not registered with")
        XCTAssertNil(trusted(cache, folder, checkpoint: "pairing-r2"), "another checkpoint")
        let empty = CanvasExportCache(root: dir.appendingPathComponent("elsewhere"))
        XCTAssertNil(empty.verified(folder, canvasId: "canvas-a", documentId: "doc-a", checkpointId: "pairing-r1"), "no completion record of its own is no trust")
    }
    func testF2cAnAlteredManifestIsRefusedWhateverItClaimsAndEvenWithEveryPageUnchanged() throws {
        // Each tampering keeps the pages and assets byte-for-byte, so only the manifest (the source) differs.
        let edits: [(String, (String) -> String)] = [
            ("document ID", { $0.replacingOccurrences(of: "\"documentId\":\"doc-a\"", with: "\"documentId\":\"doc-evil\"") }),
            ("tree hash", { $0.replacingOccurrences(of: String(repeating: "b", count: 64), with: String(repeating: "e", count: 64)) }),
            ("hash map emptied", { $0.replacingOccurrences(of: #""files":{"#, with: #""files":{}, "was":{"#) }),
            ("page mapping", { $0.replacingOccurrences(of: #""pages":{"home@phone":"home@phone.html"}"#, with: #""pages":{"home@phone":"assets/kit.css"}"#) }),
            ("source bytes", { $0 + " " }),
            ("branch", { $0.replacingOccurrences(of: "\"canvasId\"", with: "\"extra\":1,\"canvasId\"") }),
        ]
        for (name, edit) in edits {
            let (cache, folder) = try sealedCache()
            XCTAssertNotNil(trusted(cache, folder), "\(name): the untouched cache must verify first")
            try rewrite(folder, edit)
            XCTAssertNil(trusted(cache, folder), "\(name) was accepted")
        }
    }
    func testF2cAPlanWhoseOwnHashMapDoesNotCoverItsPagesAndAssetsIsRefusedBeforeAnythingIsWritten() throws {
        let page = Data("<p>x</p>".utf8)
        let good: [String: String] = ["home@phone.html": CanvasBlobStore.hash(page), "assets/kit.css": exportCSSHash]
        XCTAssertNoThrow(try plan(reply(json: manifest(files: good))))
        var wrongPage = good; wrongPage["home@phone.html"] = String(repeating: "0", count: 64)
        var wrongAsset = good; wrongAsset["assets/kit.css"] = String(repeating: "0", count: 64)
        var missingAsset = good; missingAsset["assets/kit.css"] = nil
        var missingPage = good; missingPage["home@phone.html"] = nil
        var extra = good; extra["home@tablet.html"] = exportCSSHash
        for (name, files) in [("empty", [:]), ("wrong page hash", wrongPage), ("wrong asset hash", wrongAsset), ("missing asset", missingAsset), ("missing page", missingPage), ("unlisted extra", extra)] as [(String, [String: String])] {
            XCTAssertThrowsError(try plan(reply(json: manifest(files: files))), name) { XCTAssertEqual(($0 as? CanvasControlError)?.code, "export_invalid", name) }
        }
        let page2 = Data("<p>x</p>".utf8); _ = page2
    }
    func testF2cAMissingChangedOrUnrecordedPageOrAssetIsRefused() throws {
        for path in ["home@phone.html", "assets/kit.css", "checkpoint.json"] {
            let (cache, folder) = try sealedCache()
            try Data("tampered".utf8).write(to: folder.appendingPathComponent(path))
            XCTAssertNil(trusted(cache, folder), "changed \(path)")
            let (c2, f2) = (cache, folder)
            try? FileManager.default.removeItem(at: f2.appendingPathComponent(path)); XCTAssertNil(trusted(c2, f2), "missing \(path)")
            try? FileManager.default.removeItem(at: dir.appendingPathComponent("exports"))
        }
    }
    func testF2cTheCompletionRecordCannotBeForgedMovedOrDropped() throws {
        let (cache, folder) = try sealedCache()
        let record = folder.deletingLastPathComponent().appendingPathComponent(folder.lastPathComponent + ".record.json")
        let original = try Data(contentsOf: record)
        // Forged hashes with no key: the MAC fails.
        let forged = String(decoding: original, as: UTF8.self).replacingOccurrences(of: exportCSSHash, with: String(repeating: "9", count: 64))
        try Data(forged.utf8).write(to: record); XCTAssertNil(trusted(cache, folder), "a record edited without the key")
        try original.write(to: record); XCTAssertNotNil(trusted(cache, folder))
        // Another canvas's record copied beside this folder.
        let other = CanvasExportCache(root: cache.root).folder(canvasId: "canvas-b", checkpointId: "pairing-r1")
        try FileManager.default.createDirectory(at: other.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: folder, to: other)
        try original.write(to: other.deletingLastPathComponent().appendingPathComponent(other.lastPathComponent + ".record.json"))
        XCTAssertNil(trusted(cache, other, canvas: "canvas-b"), "a record made for canvas-a does not vouch for canvas-b")
        try FileManager.default.removeItem(at: record)
        XCTAssertNil(trusted(cache, folder), "no record, no trust")
    }
    // MARK: fix round
    func testF3AnotherDocumentsCheckpointWithTheSameIDCannotReplaceAnExport() throws {
        let out = dir.appendingPathComponent("out")
        try CanvasExportWriter.write(try plan(reply(pages: [("home@phone.html", "<p>A</p>")])), to: out.path, blob: blob)
        func snapshot() throws -> [String: Data] { Dictionary(uniqueKeysWithValues: try FileManager.default.subpathsOfDirectory(atPath: out.path).compactMap { p in var d: ObjCBool = false; FileManager.default.fileExists(atPath: out.appendingPathComponent(p).path, isDirectory: &d); return d.boolValue ? nil : (p, try Data(contentsOf: out.appendingPathComponent(p))) }) }
        let kept = try snapshot()
        for other in [reply(canvas: "canvas-b", pages: [("home@phone.html", "<p>B</p>")]), reply(document: "doc-b", pages: [("home@phone.html", "<p>B</p>")]), reply(tree: String(repeating: "c", count: 64), pages: [("home@phone.html", "<p>B</p>")])] {
            XCTAssertThrowsError(try CanvasExportWriter.write(try CanvasCheckpointExportPlan(reply: other, canvas: other.contains("canvas-b") ? "canvas-b" : "canvas-a", document: other.contains("doc-b") ? "doc-b" : "doc-a"), to: out.path, blob: blob)) { XCTAssertEqual(($0 as? CanvasControlError)?.code, "out_unavailable") }
            XCTAssertEqual(try snapshot(), kept, "a refused replacement changed an existing byte")
        }
        // The verified repeat of the same canvas, document, checkpoint and tree still succeeds.
        XCTAssertNoThrow(try CanvasExportWriter.write(try plan(reply(pages: [("home@phone.html", "<p>A</p>")])), to: out.path, blob: blob))
    }
    func testF3AnExportPlanMustNameTheCanvasItWasAskedOfAndAgreeWithItsOwnEnvelope() throws {
        XCTAssertThrowsError(try CanvasCheckpointExportPlan(reply: reply(canvas: "canvas-b"), canvas: "canvas-a", document: "doc-a"), "an engine answering for another canvas")
        XCTAssertThrowsError(try CanvasCheckpointExportPlan(reply: reply(document: "doc-b"), canvas: "canvas-a", document: "doc-a"), "an engine answering for a document the canvas is not registered with")
        XCTAssertThrowsError(try plan(reply(json: manifest("other-id"))), "manifest and envelope disagree on the checkpoint")
        XCTAssertThrowsError(try plan(reply(json: manifest(tree: String(repeating: "d", count: 64)))), "manifest and envelope disagree on the tree")
        XCTAssertThrowsError(try plan(reply(json: manifest(canvas: "", document: "doc-a"))), "no canvas identity")
        XCTAssertThrowsError(try plan(reply(json: manifest(document: ""))), "no document identity")
    }
    func testF7MaximumLengthIDsHaveSupportedNamesAndCaseOnlyDifferencesAreRefusedBeforeAnythingIsWritten() throws {
        let screen = String(repeating: "s", count: 64), viewport = String(repeating: "v", count: 64)
        let page = "\(screen)@\(viewport).html", snapshot = "snapshot@\(screen)-\(viewport).png"
        XCTAssertEqual(page.utf8.count, 134); XCTAssertEqual(snapshot.utf8.count, 142)
        XCTAssertTrue(CanvasCheckpointExportPlan.isSafe(page)); XCTAssertTrue(CanvasCheckpointExportPlan.isSafe(snapshot))
        let out = dir.appendingPathComponent("long")
        try CanvasExportWriter.write(try plan(reply(pages: [(page, "<p/>")], assets: [])), to: out.path, blob: blob)
        XCTAssertTrue(FileManager.default.fileExists(atPath: out.appendingPathComponent(page).path))
        let folder = try CanvasConfinedFolder(dir.appendingPathComponent("shots").path)
        XCTAssertNoThrow(try folder.place(snapshot, Data([1])))
        let cased = dir.appendingPathComponent("cased")
        XCTAssertThrowsError(try plan(reply(pages: [("Home@phone.html", "A"), ("home@phone.html", "B")]))) { XCTAssertEqual(($0 as? CanvasControlError)?.code, "export_invalid") }
        XCTAssertThrowsError(try plan(reply(pages: [("a@b.html", "x")], assets: [("assets/Kit.css", exportCSSHash, exportCSS.count), ("assets/kit.css", exportCSSHash, exportCSS.count)])))
        XCTAssertFalse(FileManager.default.fileExists(atPath: cased.path))
    }
    func testF7SnapshotNamesThatWouldCollideAreRefusedBeforeAnyPageIsRendered() throws {
        let manifest = try JSONDecoder().decode(CanvasExportManifest.self, from: Data(#"{"format":"flightdeck-checkpoint-export","canvasId":"c","documentId":"d","branchId":"main","checkpointId":"x","screens":[{"id":"a","label":"A"},{"id":"a-b","label":"AB"},{"id":"Home","label":"H"},{"id":"home","label":"h"}],"viewports":[{"id":"c","profile":"p","width":390,"height":844},{"id":"b-c","profile":"p","width":390,"height":844}],"defaultScreen":"a","defaultViewport":"c","pages":{"a@c":"1.html","a-b@c":"2.html","a@b-c":"3.html","a-b@b-c":"4.html","Home@c":"5.html","home@c":"6.html"},"entry":"1.html","hashes":{"treeHash":"x","files":{}}}"#.utf8))
        XCTAssertThrowsError(try CanvasSnapshotter.combinations(manifest, screens: [], viewports: [])) { XCTAssertEqual(($0 as? CanvasControlError)?.code, "name_collision") }
        XCTAssertThrowsError(try CanvasSnapshotter.combinations(manifest, screens: ["a-b", "a"], viewports: ["c", "b-c"]), "the product holds (a-b,c) and (a,b-c)")
        XCTAssertThrowsError(try CanvasSnapshotter.combinations(manifest, screens: ["Home", "home"], viewports: ["c"]), "case-only")
        XCTAssertEqual(try CanvasSnapshotter.combinations(manifest, screens: ["a-b"], viewports: ["c"]).count, 1, "a selection that does not collide is fine")
    }

    // MARK: snapshot selection and the layout proof (pure)
    func exportManifest() throws -> CanvasExportManifest {
        try JSONDecoder().decode(CanvasExportManifest.self, from: Data(#"{"format":"flightdeck-checkpoint-export","canvasId":"c","documentId":"d","branchId":"main","checkpointId":"c","screens":[{"id":"home","label":"H"},{"id":"settings","label":"S"},{"id":"empty","label":"E"}],"viewports":[{"id":"phone","profile":"p","width":390,"height":844},{"id":"tablet","profile":"p","width":820,"height":1180},{"id":"desktop","profile":"p","width":1000,"height":700}],"defaultScreen":"home","defaultViewport":"phone","pages":{"home@phone":"a.html","settings@phone":"b.html","empty@phone":"c.html","home@tablet":"d.html","home@desktop":"e.html","settings@tablet":"f.html"},"entry":"a.html","hashes":{"treeHash":"x","files":{}}}"#.utf8))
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

    // MARK: fix round 2: the export folder is pinned between the check and the write (the F3 method, applied to `place`)
    private func swap(_ path: URL, with elsewhere: URL) -> () -> Void {
        let moved = path.deletingLastPathComponent().appendingPathComponent(path.lastPathComponent + ".moved")
        return {
            try? FileManager.default.moveItem(at: path, to: moved)
            try? FileManager.default.createSymbolicLink(at: path, withDestinationURL: elsewhere)
        }
    }
    /// A folder that is not part of the export and holds a file of someone else's, which nothing may write beside or remove.
    private func bystander() throws -> (folder: URL, file: URL) {
        let folder = dir.appendingPathComponent("bystander-" + UUID().uuidString), file = folder.appendingPathComponent("theirs.txt")
        try FileManager.default.createDirectory(at: folder.appendingPathComponent("assets"), withIntermediateDirectories: true)
        try Data("theirs".utf8).write(to: file)
        return (folder, file)
    }
    private func names(_ folder: URL) -> [String] { ((try? FileManager.default.subpathsOfDirectory(atPath: folder.path)) ?? []).sorted() }
    func testAnExportFolderReplacedByALinkAfterTheCheckDoesNotRedirectThePagesAndALeftoverCleanupNeverReachesTheTarget() throws {
        let other = try bystander(), before = names(other.folder)
        let out = dir.appendingPathComponent("race-leaf"); try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)   // empty: a failed export cleans it up
        XCTAssertThrowsError(try CanvasExportWriter.write(try plan(), to: out.path, beforeOpen: swap(out, with: other.folder), blob: blob)) { XCTAssertEqual(($0 as? CanvasControlError)?.code, "out_unavailable") }
        XCTAssertEqual(names(other.folder), before, "nothing was written beside, or removed from, the link's target")
        XCTAssertEqual(try Data(contentsOf: other.file), Data("theirs".utf8))
        XCTAssertEqual(names(dir.appendingPathComponent("race-leaf.moved")), [], "and nothing landed in the folder that moved")
    }
    func testAnAncestorOfTheExportFolderReplacedByALinkAfterTheCheckDoesNotRedirectThePagesAndAPriorExportSurvives() throws {
        let other = try bystander()
        try FileManager.default.createDirectory(at: other.folder.appendingPathComponent("out"), withIntermediateDirectories: true)
        let before = names(other.folder), ancestor = dir.appendingPathComponent("race-a"), out = ancestor.appendingPathComponent("out")
        try FileManager.default.createDirectory(at: ancestor, withIntermediateDirectories: true)
        try CanvasExportWriter.write(try plan(), to: out.path, blob: blob)
        let prior = names(out); let page = try Data(contentsOf: out.appendingPathComponent("home@phone.html"))
        XCTAssertThrowsError(try CanvasExportWriter.write(try plan(reply(pages: [("home@phone.html", "<p>changed</p>")])), to: out.path, beforeOpen: swap(ancestor, with: other.folder), blob: blob)) { XCTAssertEqual(($0 as? CanvasControlError)?.code, "out_unavailable") }
        XCTAssertEqual(names(other.folder), before, "the link's target is untouched")
        let moved = dir.appendingPathComponent("race-a.moved/out")
        XCTAssertEqual(names(moved), prior, "the earlier export is exactly as it was, with no partial file")
        XCTAssertEqual(try Data(contentsOf: moved.appendingPathComponent("home@phone.html")), page)
    }
    func testASnapshotFolderReplacedByALinkAfterTheCheckDoesNotRedirectThePngAndTheEarlierFileSurvives() throws {
        let other = try bystander(), before = names(other.folder)
        let out = dir.appendingPathComponent("race-shots"), folder = try CanvasConfinedFolder(out.path, authority: .replacePlain(["snapshot@a-b.png"]))
        try folder.place("snapshot@a-b.png", Data([1]))
        XCTAssertThrowsError(try folder.place("snapshot@a-b.png", Data([2]), beforeOpen: swap(out, with: other.folder))) { XCTAssertEqual(($0 as? CanvasControlError)?.code, "out_unavailable") }
        XCTAssertEqual(names(other.folder), before)
        XCTAssertEqual(try Data(contentsOf: dir.appendingPathComponent("race-shots.moved/snapshot@a-b.png")), Data([1]), "the earlier file is as it was")
        XCTAssertEqual(names(dir.appendingPathComponent("race-shots.moved")), ["snapshot@a-b.png"], "and no temporary file remains")
    }

    // MARK: cleanup removes only what this export made (fix round 3, R1)

    /// A new output whose ancestor is replaced after the check: the failure cleanup must not follow the replacement and delete the export that is there.
    func testANewOutputWhoseAncestorIsReplacedAfterTheCheckLeavesTheExportThatIsThereAlone() throws {
        let other = try bystander(), theirs = other.folder.appendingPathComponent("out")
        try FileManager.default.createDirectory(at: theirs.appendingPathComponent("assets"), withIntermediateDirectories: true)
        try Data("their page".utf8).write(to: theirs.appendingPathComponent("home@phone.html")); try Data("their asset".utf8).write(to: theirs.appendingPathComponent("assets/kit.css"))
        let before = names(other.folder), ancestor = dir.appendingPathComponent("race-new"), out = ancestor.appendingPathComponent("out")
        try FileManager.default.createDirectory(at: ancestor, withIntermediateDirectories: true)   // `out` itself is absent: this export makes it
        XCTAssertThrowsError(try CanvasExportWriter.write(try plan(), to: out.path, beforeOpen: swap(ancestor, with: other.folder), blob: blob)) { XCTAssertEqual(($0 as? CanvasControlError)?.code, "out_unavailable") }
        XCTAssertEqual(names(other.folder), before, "nothing was added to, or removed from, what the replacement points at")
        XCTAssertEqual(try Data(contentsOf: other.file), Data("theirs".utf8))
        XCTAssertEqual(try Data(contentsOf: theirs.appendingPathComponent("home@phone.html")), Data("their page".utf8))
        XCTAssertEqual(try Data(contentsOf: theirs.appendingPathComponent("assets/kit.css")), Data("their asset".utf8))
    }
    /// An empty folder that gets someone else's entries after the check: a failed export removes the pages it wrote and nothing of theirs.
    func testAnEmptyOutputThatGainsSomeoneElsesEntriesAfterTheCheckKeepsThemWhenTheExportFails() throws {
        let out = dir.appendingPathComponent("race-owned"); try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        var added = false
        let seam = {
            guard !added else { return }; added = true
            try? Data("theirs".utf8).write(to: out.appendingPathComponent("theirs.txt")); try? Data("not a folder".utf8).write(to: out.appendingPathComponent("assets"))   // the asset write then refuses
        }
        XCTAssertThrowsError(try CanvasExportWriter.write(try plan(), to: out.path, beforeOpen: seam, blob: blob)) { XCTAssertEqual(($0 as? CanvasControlError)?.code, "out_unavailable") }
        XCTAssertEqual(names(out), ["assets", "theirs.txt"], "their entries are there and the export's own page is not")
        XCTAssertEqual(try Data(contentsOf: out.appendingPathComponent("theirs.txt")), Data("theirs".utf8))
        XCTAssertEqual(try Data(contentsOf: out.appendingPathComponent("assets")), Data("not a folder".utf8))
    }
    /// The same for a folder this export made: a foreign entry beside its pages stays, with the folder, and a link it did not make is not followed.
    func testANewOutputThatGainsSomeoneElsesLinkAfterTheCheckKeepsItAndTheFolderAndNeverFollowsIt() throws {
        let other = try bystander(), before = names(other.folder), out = dir.appendingPathComponent("race-new-owned")
        var calls = 0
        let seam = { calls += 1; if calls == 2 { try? FileManager.default.createSymbolicLink(at: out.appendingPathComponent("assets"), withDestinationURL: other.folder) } }
        XCTAssertThrowsError(try CanvasExportWriter.write(try plan(), to: out.path, beforeOpen: seam, blob: blob)) { XCTAssertEqual(($0 as? CanvasControlError)?.code, "out_unavailable") }
        XCTAssertEqual(names(out), ["assets"], "the page this export wrote is removed; the link, which is not its own, stays")
        XCTAssertEqual(names(other.folder), before)
    }
    /// What this folder made, and only that, comes back out: files, the sub-folder, and the output folder itself once it is empty.
    func testRollingBackRemovesTheFilesFoldersAndOutputFolderThatThisFolderMade() throws {
        let out = dir.appendingPathComponent("rollback-new/out")
        let folder = try CanvasConfinedFolder(out.path)
        try folder.place("home@phone.html", Data("<p>x</p>".utf8)); try folder.place("assets/kit.css", exportCSS)
        folder.rollBack()
        XCTAssertFalse(FileManager.default.fileExists(atPath: out.path), "the folder it created is gone")
        XCTAssertTrue(FileManager.default.fileExists(atPath: out.deletingLastPathComponent().path), "and nothing above it")
    }

    // MARK: replacement authority is decided at admission (fix round 4)

    private func sentinel(_ name: String, in out: URL) throws -> Data {
        let bytes = Data("their \(name) bytes".utf8); try bytes.write(to: out.appendingPathComponent(name)); return bytes
    }
    /// An empty output that gains someone's file at a planned page name after admission, plus a plain `assets` file so a later write fails: the export refuses and their bytes survive.
    func testAnEmptyOutputThatGainsAFileAtAPlannedNameAfterAdmissionRefusesAndKeepsItsBytes() throws {
        let out = dir.appendingPathComponent("race-collide-empty"); try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        var theirs = Data(), added = false
        let seam = {
            guard !added else { return }; added = true
            theirs = (try? self.sentinel("home@phone.html", in: out)) ?? Data(); try? Data("not a folder".utf8).write(to: out.appendingPathComponent("assets"))
        }
        XCTAssertThrowsError(try CanvasExportWriter.write(try plan(), to: out.path, beforeOpen: seam, blob: blob)) { XCTAssertEqual(($0 as? CanvasControlError)?.code, "out_unavailable") }
        XCTAssertEqual(try Data(contentsOf: out.appendingPathComponent("home@phone.html")), theirs, "their page is byte for byte what they wrote")
        XCTAssertEqual(try Data(contentsOf: out.appendingPathComponent("assets")), Data("not a folder".utf8))
        XCTAssertEqual(names(out), ["assets", "home@phone.html"])
    }
    func testANewOutputThatGainsAFileAtAPlannedNameAfterAdmissionRefusesAndKeepsItsBytes() throws {
        let out = dir.appendingPathComponent("race-collide-new")
        var theirs = Data(), added = false
        let seam = {
            guard !added else { return }; added = true
            theirs = (try? self.sentinel("home@phone.html", in: out)) ?? Data(); try? Data("not a folder".utf8).write(to: out.appendingPathComponent("assets"))
        }
        XCTAssertThrowsError(try CanvasExportWriter.write(try plan(), to: out.path, beforeOpen: seam, blob: blob)) { XCTAssertEqual(($0 as? CanvasControlError)?.code, "out_unavailable") }
        XCTAssertEqual(try Data(contentsOf: out.appendingPathComponent("home@phone.html")), theirs)
        XCTAssertEqual(names(out), ["assets", "home@phone.html"], "the folder this export made stays, since it holds their entries")
    }
    /// A bystander at a name the plan does not use is not touched by a successful export either.
    func testABystanderAtANameThatDoesNotCollideSurvivesASuccessfulExportIntoAnEmptyOutput() throws {
        let out = dir.appendingPathComponent("race-neighbour"); try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        var theirs = Data(), added = false
        let seam = { guard !added else { return }; added = true; theirs = (try? self.sentinel("notes.txt", in: out)) ?? Data() }
        XCTAssertNoThrow(try CanvasExportWriter.write(try plan(), to: out.path, beforeOpen: seam, blob: blob))
        XCTAssertEqual(try Data(contentsOf: out.appendingPathComponent("notes.txt")), theirs)
        XCTAssertEqual(names(out), ["assets", "assets/kit.css", "checkpoint.json", "home@phone.html", "notes.txt"])
    }
    /// A repeat over a validated earlier export replaces exactly the names that export recorded and leaves a neighbour it did not record.
    func testARepeatOverAnEarlierExportReplacesTheRecordedNamesAndLeavesAnUnrecordedNeighbour() throws {
        let out = dir.appendingPathComponent("repeat-owned")
        try CanvasExportWriter.write(try plan(), to: out.path, blob: blob)
        let notes = try sentinel("notes.txt", in: out)
        XCTAssertNoThrow(try CanvasExportWriter.write(try plan(reply(pages: [("home@phone.html", "<p>changed</p>")])), to: out.path, blob: blob))
        XCTAssertEqual(try String(contentsOf: out.appendingPathComponent("home@phone.html")), "<p>changed</p>")
        XCTAssertEqual(try Data(contentsOf: out.appendingPathComponent("notes.txt")), notes)
        XCTAssertEqual(names(out), ["assets", "assets/kit.css", "checkpoint.json", "home@phone.html", "notes.txt"], "no temporary or replaced-aside file remains")
    }
    /// Chosen policy: a planned name the earlier export did not record is refused and left untouched, not replaced.
    func testARepeatOverAnEarlierExportRefusesAPlannedNameItDidNotRecord() throws {
        let out = dir.appendingPathComponent("repeat-unrecorded")
        try CanvasExportWriter.write(try plan(), to: out.path, blob: blob)
        try Data(manifest(files: coverage(pages: [], assets: [("assets/kit.css", exportCSSHash, exportCSS.count)])).utf8).write(to: out.appendingPathComponent("checkpoint.json"))
        let page = try Data(contentsOf: out.appendingPathComponent("home@phone.html"))
        XCTAssertThrowsError(try CanvasExportWriter.write(try plan(reply(pages: [("home@phone.html", "<p>changed</p>")])), to: out.path, blob: blob)) { XCTAssertEqual(($0 as? CanvasControlError)?.code, "out_unavailable") }
        XCTAssertEqual(try Data(contentsOf: out.appendingPathComponent("home@phone.html")), page, "the unrecorded name keeps its bytes")
    }
    /// The recorded name is replaced only if it is still the file that was there at admission: a different file moved into the name afterwards is refused and kept.
    func testARepeatOverAnEarlierExportDoesNotReplaceARecordedNameThatWasSwappedForAnotherFileAfterAdmission() throws {
        let out = dir.appendingPathComponent("repeat-swapped")
        try CanvasExportWriter.write(try plan(), to: out.path, blob: blob)
        var theirs = Data(), swapped = false
        let seam = {
            guard !swapped else { return }; swapped = true
            try? FileManager.default.removeItem(at: out.appendingPathComponent("home@phone.html")); theirs = (try? self.sentinel("home@phone.html", in: out)) ?? Data()
        }
        XCTAssertThrowsError(try CanvasExportWriter.write(try plan(reply(pages: [("home@phone.html", "<p>changed</p>")])), to: out.path, beforeOpen: seam, blob: blob)) { XCTAssertEqual(($0 as? CanvasControlError)?.code, "out_unavailable") }
        XCTAssertEqual(try Data(contentsOf: out.appendingPathComponent("home@phone.html")), theirs)
        XCTAssertEqual(names(out).filter { $0.hasPrefix(".") }, [], "no temporary or aside file remains")
    }
    /// Snapshots replace their own earlier files by an explicit named authority; nothing else in the folder is replaced.
    func testASnapshotFolderReplacesOnlyTheNamesItWasGivenAuthorityFor() throws {
        let shots = dir.appendingPathComponent("shots-authority"), name = "snapshot@home-phone.png"
        let first = try CanvasConfinedFolder(shots.path, authority: .replacePlain([name]))
        try first.place(name, Data([1]))
        let second = try CanvasConfinedFolder(shots.path, authority: .replacePlain([name]))
        try second.place(name, Data([2]))
        XCTAssertEqual(try Data(contentsOf: shots.appendingPathComponent(name)), Data([2]))
        let theirs = try sentinel("snapshot@other-phone.png", in: shots)
        XCTAssertThrowsError(try second.place("snapshot@other-phone.png", Data([3]))) { XCTAssertEqual(($0 as? CanvasControlError)?.code, "out_unavailable") }
        XCTAssertEqual(try Data(contentsOf: shots.appendingPathComponent("snapshot@other-phone.png")), theirs, "a name outside the authority is never replaced")
        XCTAssertEqual(names(shots).filter { $0.hasPrefix(".") }, [])
        // The default authority replaces nothing at all.
        let plain = try CanvasConfinedFolder(dir.appendingPathComponent("plain").path)
        try plain.place(name, Data([1]))
        XCTAssertThrowsError(try plain.place(name, Data([2]))); XCTAssertEqual(try Data(contentsOf: dir.appendingPathComponent("plain/\(name)")), Data([1]))
    }
}
