import CryptoKit
import XCTest
@testable import IntakeKit

/// Spec §9 step 5 within §18's limits, and the manifest and block a passing draft becomes.
final class VisualDraftTests: XCTestCase {
    private var intake: URL!
    private var draft: URL!
    private let id = VisualID(rawValue: "flow")!
    private let mermaid = VisualKindOffer(kind: "diagram.flow", providerID: "fd.diagram.mermaid", summary: "Flow",
                                          output: "mermaid", entry: "diagram.mmd", pins: "nodes")
    private let page = VisualKindOffer(kind: "page.screen", providerID: "acme.pages", summary: "A page", output: "html",
                                       entry: "index.html", states: ["default", "empty", "error"], sizes: ["phone", "desktop"],
                                       pins: "dom")

    override func setUpWithError() throws {
        intake = FileManager.default.temporaryDirectory.appendingPathComponent("fd-draft-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: intake, withIntermediateDirectories: true)
        draft = try VisualDraft.prepare(id, r: 1, offer: mermaid, intakeDirectory: intake)
    }

    override func tearDown() { try? FileManager.default.removeItem(at: intake) }

    private func write(_ name: String, _ text: String) throws {
        let url = draft.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
    }

    private func info(_ states: [String] = []) throws {
        try write("visual.json", #"{"title":"Sync","caption":null,"states":\#(states.isEmpty ? "[]" : "[\"" + states.joined(separator: "\",\"") + "\"]")}"#)
    }

    private func problems(_ offer: VisualKindOffer? = nil) -> [String] {
        if case .failure(let p) = VisualDraftValidator.validate(draft: draft, offer: offer ?? mermaid) { return p.problems }
        return []
    }

    func testACleanDraftPassesWithEveryFileHashed() throws {
        try write("diagram.mmd", "flowchart TD\n  a --> b\n")
        try info()
        guard case .success(let v) = VisualDraftValidator.validate(draft: draft, offer: mermaid) else { return XCTFail("\(problems())") }
        XCTAssertEqual(v.entry, "diagram.mmd")
        XCTAssertEqual(v.info.title, "Sync")
        XCTAssertEqual(v.files.map(\.path), ["diagram.mmd", "visual.json"])
        let data = Data("flowchart TD\n  a --> b\n".utf8)
        XCTAssertEqual(v.files[0], VisualFileEntry(path: "diagram.mmd", size: Int64(data.count),
                                                   sha256: SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()))
        XCTAssertEqual(v.sizes, ["default"])
    }

    func testAMissingEntryOrVisualJsonIsRefused() throws {
        XCTAssertTrue(problems().contains { $0.hasPrefix("visual.json is missing") })
        XCTAssertTrue(problems().contains { $0.contains("the entry file diagram.mmd is missing") })
        try write("visual.json", #"{"title":""}"#)
        XCTAssertTrue(problems().contains("visual.json has an empty title."))
    }

    func testExternalURLsAreRefusedButNamespacesAreNot() throws {
        try info()
        try write("diagram.mmd", "flowchart TD\n  a --> b\n")
        try write("chart.svg", #"<svg xmlns="http://www.w3.org/2000/svg" xmlns:xlink="http://www.w3.org/1999/xlink"><rect/></svg>"#)
        XCTAssertEqual(problems(), [])
        try write("chart.svg", #"<svg xmlns="http://www.w3.org/2000/svg"><image href="https://cdn.example.com/a.png"/></svg>"#)
        XCTAssertEqual(problems(), ["chart.svg reaches outside the visual: https://cdn.example.com/a.png",
                                    "chart.svg has an href to https://cdn.example.com/a.png; a picture runs nothing and links nowhere."])
        try write("chart.svg", #"<svg xmlns="http://www.w3.org/2000/svg"><style>@import url(//fonts.example.com/x.css);</style></svg>"#)
        XCTAssertEqual(problems(), ["chart.svg reaches outside the visual: //fonts.example.com"])
        try write("chart.svg", "<svg xmlns=\"http://www.w3.org/2000/svg\"><!-- a // comment --></svg>")
        XCTAssertEqual(problems(), [], "a // inside text is not a reference")
    }

    func testTheLimits() throws {
        try info()
        try write("diagram.mmd", "flowchart TD\n")
        try write("empty.txt", "")
        XCTAssertTrue(problems().contains("empty.txt is empty."))
        try FileManager.default.removeItem(at: draft.appendingPathComponent("empty.txt"))
        try FileManager.default.createSymbolicLink(at: draft.appendingPathComponent("link.mmd"), withDestinationURL: URL(fileURLWithPath: "/etc/hosts"))
        XCTAssertTrue(problems().contains("link.mmd is a link; write plain files only."))
        try FileManager.default.removeItem(at: draft.appendingPathComponent("link.mmd"))
        for i in 0..<64 { try write("parts/p\(i).txt", "x") }
        XCTAssertTrue(problems().contains { $0.contains("a visual is at most 64") }, "\(problems())")
        try FileManager.default.removeItem(at: draft.appendingPathComponent("parts"))
        try Data(count: Int(VisualDraftValidator.maxBytes)).write(to: draft.appendingPathComponent("big.png"))
        XCTAssertTrue(problems().contains { $0.contains("a visual is at most 10485760 bytes (10 MB)") }, "\(problems())")
    }

    func testDeclaredStatesMustBeTheKindsAndExistInThePage() throws {
        try FileManager.default.removeItem(at: draft)
        draft = try VisualDraft.prepare(id, r: 1, offer: page, intakeDirectory: intake)
        try info(["empty", "loading"])
        try write("index.html", #"<html><body><section id="empty">No jobs</section></body></html>"#)
        XCTAssertEqual(problems(page), [
            "state \"loading\" is not one page.screen declares (default, empty, error).",
            "state \"loading\" is declared but index.html has no element with id=\"loading\".",
        ])
        try info(["default", "empty"])
        guard case .success(let v) = VisualDraftValidator.validate(draft: draft, offer: page) else { return XCTFail("\(problems(page))") }
        XCTAssertEqual(v.states, ["default", "empty"])
        XCTAssertEqual(v.sizes, ["phone", "desktop"])
    }

    func testAssetsAreCopiedIntoTheDraft() throws {
        let provider = intake.appendingPathComponent("provider", isDirectory: true)
        try FileManager.default.createDirectory(at: provider.appendingPathComponent("css"), withIntermediateDirectories: true)
        try Data("body{}".utf8).write(to: provider.appendingPathComponent("css/kit.css"))
        var offer = page
        offer.providerFolder = provider.path
        offer.assets = ["css/kit.css", "../escape.css"]
        let made = try VisualDraft.prepare(id, r: 2, offer: offer, intakeDirectory: intake)
        XCTAssertEqual(try String(contentsOf: made.appendingPathComponent("css/kit.css"), encoding: .utf8), "body{}")
        XCTAssertEqual(made.lastPathComponent, "draft-2")
        XCTAssertEqual(VisualDraft.nextRevision(id, in: intake), 3)
    }

    // MARK: - Finalizing

    func testFinalizeWritesTheManifestMakesRnAndNamesItInTheBlock() throws {
        try write("diagram.mmd", "flowchart TD\n  a --> b\n")
        try info()
        guard case .success(let v) = VisualDraftValidator.validate(draft: draft, offer: mermaid) else { return XCTFail() }
        let thread = ThreadID()
        let job = VisualJob(id: "j", visualID: id, kind: mermaid.kind, brief: "b", by: .thread(thread), thread: thread,
                            checkpoint: 4, createdAt: Date())
        try VisualRevisionWriter.finalize(v, draft: draft, id: id, r: 1, offer: mermaid, job: job, intakeDirectory: intake)
        let store = DiskVisualStore(intakeDirectory: intake)
        let rev = try XCTUnwrap(store.revision(id, r: 1))
        XCTAssertEqual(rev.manifest.provider, "fd.diagram.mermaid")
        XCTAssertEqual(rev.manifest.madeOnCheckpoint, 4)
        XCTAssertEqual(rev.manifest.madeBy, .thread(thread))
        XCTAssertNil(rev.manifest.parent)
        XCTAssertTrue(rev.manifest.primary)
        XCTAssertEqual(rev.manifest.files, v.files)
        XCTAssertEqual(store.blockState(id), BlockState(representations: [RevisionRef(visualID: id, r: 1)], primary: RevisionRef(visualID: id, r: 1)))
        XCTAssertFalse(FileManager.default.fileExists(atPath: draft.path))

        // An alternate is listed with its reason; the primary stays.
        let alt = try VisualDraft.prepare(id, r: 2, offer: mermaid, intakeDirectory: intake)
        try Data("stateDiagram-v2\n  [*] --> a\n".utf8).write(to: alt.appendingPathComponent("diagram.mmd"))
        try Data(#"{"title":"Sync states"}"#.utf8).write(to: alt.appendingPathComponent("visual.json"))
        guard case .success(let v2) = VisualDraftValidator.validate(draft: alt, offer: mermaid) else { return XCTFail() }
        var altJob = job
        altJob.alternate = true
        altJob.reason = "It is a state machine"
        altJob.by = .round("Refine 2")
        try VisualRevisionWriter.finalize(v2, draft: alt, id: id, r: 2, offer: mermaid, job: altJob, intakeDirectory: intake)
        let state = try XCTUnwrap(store.blockState(id))
        XCTAssertEqual(state.primary.r, 1)
        XCTAssertEqual(state.representations.map(\.r), [1, 2])
        XCTAssertEqual(state.alternates, [VisualAlternate(revision: 2, kind: "diagram.flow", reason: "It is a state machine", by: .round("Refine 2"))])
        XCTAssertEqual(store.revision(id, r: 2)?.manifest.parent, 1)

        XCTAssertFalse(try VisualRevisionWriter.makePrimary(id, r: 9, intakeDirectory: intake), "a revision the block doesn't show")
        XCTAssertTrue(try VisualRevisionWriter.makePrimary(id, r: 2, intakeDirectory: intake))
        XCTAssertEqual(store.blockState(id)?.primary.r, 2)
    }

    /// A block written before `alternates` decodes, and one with them round-trips.
    func testBlockStateAlternatesAreOptional() throws {
        let old = #"{"representations":[{"visualID":"flow","r":1}],"primary":{"visualID":"flow","r":1}}"#
        let state = try IntakeJSON.decoder.decode(BlockState.self, from: Data(old.utf8))
        XCTAssertNil(state.alternates)
        var withAlt = state
        withAlt.alternates = [VisualAlternate(revision: 2, kind: "k", reason: "r", by: .you)]
        XCTAssertEqual(try IntakeJSON.decoder.decode(BlockState.self, from: IntakeJSON.encoder.encode(withAlt)), withAlt)
    }

    // MARK: - Fix round 1

    /// A1-6: the agent can't forge the names Flight Deck writes.
    func testReservedNamesAreRefused() throws {
        try info()
        try write("diagram.mmd", "flowchart TD\n")
        for name in ["snapshot@default-default.png", "manifest.json", "block.json", "canvas.ref.json", "pins.json"] {
            try write(name, "x")
            XCTAssertTrue(problems().contains("\(name) is a name Flight Deck writes; don't write it."), "\(name): \(problems())")
            try FileManager.default.removeItem(at: draft.appendingPathComponent(name))
        }
        XCTAssertEqual(problems(), [])
    }

    /// A1-9: the scan's gaps are closed.
    func testTheURLScanCatchesDataURLsLocalhostEscapesAndUnlistedExtensions() throws {
        try info()
        try write("diagram.mmd", "flowchart TD\n  a[metadata: ok] --> b[Data: fine]\n")
        XCTAssertEqual(problems(), [], "a word ending in data: is not a URL")
        for (name, text, url) in [("a.mmd", #"x <a href="data:text/html,<script>">"#, "data:text/html"),
                                  ("b.mmd", #"<img src="//localhost:8080/x">"#, "//localhost:8080"),
                                  ("c.js", #"fetch("https:\/\/evil.example\/x")"#, "https://evil.example/x"),
                                  ("noext", "load http://evil.example/a", "http://evil.example/a"),
                                  ("d.xhtml", "<a href='https://evil.example'>", "https://evil.example")] {
            try write(name, text)
            let found = problems()
            XCTAssertTrue(found.contains { $0.hasPrefix("\(name) reaches outside the visual: \(url)") }, "\(name): \(found)")
            try FileManager.default.removeItem(at: draft.appendingPathComponent(name))
        }
        try write("ok.svg", #"<svg xmlns="http://www.w3.org/2000/svg"><image href="data:image/png;base64,AAAA"/></svg>"#)
        XCTAssertEqual(problems(), [], "an inline image is no load")
    }

    /// A1-9: an SVG carries no script, no handler, no foreign object, no outside link.
    func testAnSVGWithScriptIsRefused() throws {
        try info()
        try write("diagram.mmd", "flowchart TD\n")
        for (bad, why) in [("<script>alert(1)</script>", "<script"), ("<rect onclick=\"x()\"/>", "an on… handler"),
                           ("<foreignObject/>", "<foreignObject"), ("<a href=\"page.html\"/>", "an href to page.html")] {
            try write("p.svg", #"<svg xmlns="http://www.w3.org/2000/svg">"# + bad + "</svg>")
            XCTAssertTrue(problems().contains("p.svg has \(why); a picture runs nothing and links nowhere."), "\(bad): \(problems())")
        }
        try write("p.svg", ##"<svg xmlns="http://www.w3.org/2000/svg"><use href="#a"/></svg>"##)
        XCTAssertEqual(problems(), [])
    }

    /// A1-11: an asset that became a link after the catalogue read it is not followed.
    func testALinkedAssetIsNotCopied() throws {
        let provider = intake.appendingPathComponent("provider", isDirectory: true)
        try FileManager.default.createDirectory(at: provider, withIntermediateDirectories: true)
        let secret = intake.appendingPathComponent("secret.txt")
        try Data("secret".utf8).write(to: secret)
        try FileManager.default.createSymbolicLink(at: provider.appendingPathComponent("kit.css"), withDestinationURL: secret)
        try Data("Draw.".utf8).write(to: provider.appendingPathComponent("kind.md"))
        try FileManager.default.createSymbolicLink(at: provider.appendingPathComponent("evil.md"), withDestinationURL: secret)
        var offer = page
        offer.providerFolder = provider.path
        offer.assets = ["kit.css"]
        XCTAssertThrowsError(try VisualDraft.prepare(id, r: 3, offer: offer, intakeDirectory: intake))
        offer.instructions = provider.appendingPathComponent("evil.md").path
        XCTAssertNil(offer.readInstructions())
        offer.instructions = provider.appendingPathComponent("kind.md").path
        XCTAssertEqual(offer.readInstructions(), "Draw.")
    }

    /// NEW-3: a comp's draft may not hold `pins.json`, `manifest.json` or `block.json` either; its
    /// canvas reference and snapshots are the canvas's own.
    func testACompDraftIsCheckedForReservedNamesToo() throws {
        try info()
        try write("comp.ndjson", "{}\n")
        try write("pins.json", "[]")
        let comp = CanvasCompResult(states: ["home"], sizes: ["phone"], entry: "comp.ndjson")
        guard case .failure(let p) = VisualDraftValidator.validate(draft: draft, offer: mermaid, comp: comp) else { return XCTFail() }
        XCTAssertEqual(p.problems, ["pins.json is a name Flight Deck writes; don't write it."])
    }
}
