import AppKit
import IntakeKit
import XCTest
@testable import FlightDeck

/// What a block says about its visual jobs (wave 2, spec §9 and §11), read from the jobs
/// ThreadRunner keeps: Generating…, couldn't make this visual with the reason, a suggested visual
/// with its cost and Make it, and alternates still to come in the filmstrip.
@MainActor
final class VisualBlockJobTests: XCTestCase {
    private var fixture: VisualFixture!

    override func setUpWithError() throws { fixture = try VisualFixture() }
    override func tearDown() { fixture?.remove() }

    private func block(_ id: String, pending: Bool = true) -> VisualBlockView {
        let model = VisualBlockModel.load(id: id, pending: pending, store: fixture.store)
        let view = VisualBlockView(model: model, caption: "Pairing handshake", store: fixture.store)
        view.frame = NSRect(x: 0, y: 0, width: 760, height: VisualBlockLayout.height(for: model))
        view.layoutSubtreeIfNeeded()
        return view
    }

    func testAQueuedOrRunningJobSaysGenerating() throws {
        try fixture.job("flow", "t-1", kind: "diagram.flow", state: .running)
        let view = block("flow")
        XCTAssertEqual(view.testSnapshot.placeholder, "Generating… · Data flow")
        XCTAssertEqual(view.testPlaceholderDetail.detail, "Pairing handshake")
        XCTAssertFalse(view.testPlaceholderDetail.makeIt)
        // A job for a visual the fence doesn't call pending still shows as the request it is.
        XCTAssertEqual(VisualBlockModel.load(id: "flow", pending: false, store: fixture.store).content, .pending)
    }

    func testAFailedJobSaysWhy() throws {
        try fixture.job("flow", "t-1", state: .failed, failure: "the entry file diagram.mmd is missing")
        let view = block("flow")
        XCTAssertEqual(view.testSnapshot.placeholder, "Couldn't make this visual · flow")
        XCTAssertEqual(view.testPlaceholderDetail.detail, "the entry file diagram.mmd is missing")
    }

    /// A2-5: the placeholder shows the newest job for the visual, not an old failure.
    func testThePlaceholderShowsTheNewestJob() throws {
        try fixture.job("flow", "cp1-0", state: .failed, failure: "old")
        try fixture.job("flow", "cp2-0", kind: "diagram.flow", state: .queued)
        XCTAssertEqual(block("flow").testSnapshot.placeholder, "Generating… · Data flow")
    }

    /// A2-3: a mounted block reloads when its visual changes on disk: the placeholder becomes the
    /// drawing without the plan's text changing.
    func testAMountedBlockReloadsWhenItsVisualChanges() throws {
        try fixture.job("flow", "t-1", kind: "diagram.flow", state: .running)
        let textView = PlanNSTextView(frame: NSRect(x: 0, y: 0, width: 800, height: 600))
        let overlay = textView.visualBlocks
        overlay.store = fixture.store
        XCTAssertEqual(overlay.model(id: "flow", pending: true).content, .pending)
        try fixture.revision("flow", r: 1, source: VisualFixture.flowchart, kind: "diagram.flow")
        try fixture.block("flow", representations: [1], primary: 1)
        XCTAssertEqual(overlay.model(id: "flow", pending: true).content, .pending, "cached until told")
        NotificationCenter.default.post(name: .flightDeckVisualsChanged, object: fixture.root.standardizedFileURL.path)
        XCTAssertEqual(overlay.model(id: "flow", pending: true).representations.count, 1)
    }

    func testASuggestionShowsItsCostAndMakeItSendsTheJob() throws {
        try fixture.job("flow", "cp2-0", kind: "diagram.state", state: .suggested, reason: "It is a state machine")
        let view = block("flow")
        XCTAssertEqual(view.testSnapshot.placeholder, "Suggested visual · State · about 20 s · 6k tokens")
        XCTAssertEqual(view.testPlaceholderDetail.detail, "It is a state machine · Nothing is spent until you make it.")
        XCTAssertTrue(view.testPlaceholderDetail.makeIt)
        var made: [String] = []
        view.onMakeIt = { made.append($0) }
        let button = try XCTUnwrap(view.subviews.flatMap(\.subviews).compactMap { $0 as? NSButton }.first { $0.title == "Make it" })
        XCTAssertTrue(button.isEnabled)
        button.performClick(nil)
        XCTAssertEqual(made, ["cp2-0"])
    }

    /// One representation and an alternate on the way: the filmstrip shows, with the job's tile
    /// after the made ones, and a done job shows nothing.
    func testAlternatesStillToComeAreFilmstripTiles() throws {
        try fixture.revision("flow", r: 1, source: VisualFixture.flowchart, kind: "diagram.flow")
        try fixture.block("flow", representations: [1], primary: 1)
        try fixture.job("flow", "t-0", state: .done)
        try fixture.job("flow", "cp2-1", kind: "diagram.state", state: .suggested, alternate: true, reason: "As states")
        try fixture.job("flow", "t-2", kind: "diagram.er", state: .queued, alternate: true, by: .thread(ThreadID()))
        let model = VisualBlockModel.load(id: "flow", pending: false, store: fixture.store)
        XCTAssertTrue(model.showsFilmstrip)
        XCTAssertEqual(model.alternateJobs.map(\.id), ["cp2-1", "t-2"])
        XCTAssertEqual(VisualBlockLayout.height(for: model),
                       VisualBlockLayout.header + VisualBlockLayout.body + VisualBlockLayout.filmstrip)
        let view = block("flow", pending: false)
        XCTAssertEqual(view.testSnapshot.tiles, ["Data flow ★", "State · Make it", "Entity relations"])
    }

    /// The block's own alternates list (wave 2) carries the round's reason; the tile is amber.
    func testABlockAlternatesReasonIsShown() throws {
        try fixture.revision("flow", r: 1, source: VisualFixture.flowchart, kind: "diagram.flow")
        try fixture.revision("flow", r: 2, source: VisualFixture.sequence, kind: "diagram.sequence", primary: false, madeBy: .round("Refine 2"))
        let vid = VisualID(rawValue: "flow")!
        let state = BlockState(representations: [RevisionRef(visualID: vid, r: 1), RevisionRef(visualID: vid, r: 2)],
                               primary: RevisionRef(visualID: vid, r: 1),
                               alternates: [VisualAlternate(revision: 2, kind: "diagram.sequence", reason: "Shows the order", by: .round("Refine 2"))])
        try IntakeJSON.encoder.encode(state).write(to: fixture.tape.visualsDirectory(vid).appendingPathComponent("block.json"))
        let model = VisualBlockModel.load(id: "flow", pending: false, store: fixture.store)
        XCTAssertEqual(model.representations.map(\.label), ["Data flow", "Sequence"])
        XCTAssertEqual(model.representations[1].reason, "Shows the order")
        XCTAssertTrue(model.representations[1].proposedByRound)
    }

    /// The provider kind ids read as their last word.
    func testProviderKindIdsReadAsTheirLastWord() {
        XCTAssertEqual(VisualKindLabel.label("diagram.sequence"), "Sequence")
        XCTAssertEqual(VisualKindLabel.label("diagram.component"), "Components")
        XCTAssertEqual(VisualKindLabel.label("diagram.er"), "Entity relations")
        XCTAssertEqual(VisualKindLabel.label("diagram.svg"), "Svg")
    }

    /// A hand-written SVG is shown as a picture: the page is an `<img>` of the revision's file and
    /// the bootstrap it loads, never the SVG as a document.
    func testAnSVGRevisionIsShownAsAnImage() throws {
        let vid = VisualID(rawValue: "map")!
        let dir = fixture.tape.revisionDirectory(vid, r: 1)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let svg = Data(#"<svg xmlns="http://www.w3.org/2000/svg" width="40" height="20"><rect width="40" height="20"/></svg>"#.utf8)
        try svg.write(to: dir.appendingPathComponent("diagram.svg"))
        let manifest = VisualManifest(provider: "fd.diagram.svg", providerVersion: "1.0.0", kind: "diagram.svg", title: "Map",
                                      entry: "diagram.svg", madeOnCheckpoint: 1, madeBy: .you, primary: true,
                                      files: [VisualFileEntry(path: "diagram.svg", size: Int64(svg.count), sha256: VisualFixture.sha(svg))])
        try IntakeJSON.encoder.encode(manifest).write(to: dir.appendingPathComponent("manifest.json"))
        XCTAssertEqual(VisualRenderer.of(manifest), .image)
        let handler = VisualSchemeHandler(store: fixture.store, library: { _ in nil })
        guard case .ok(let page, "text/html") = handler.respond(to: VisualScheme.url(.page(vid, r: 1, state: nil, size: nil))) else {
            return XCTFail("no page")
        }
        let html = String(decoding: page, as: UTF8.self)
        XCTAssertTrue(html.contains(#"<img id="fd-image" alt="" src="fdvisual://map/r1/diagram.svg">"#), html)
        XCTAssertTrue(html.contains("img-src fdvisual:"))
        guard case .ok(let script, "text/javascript") = handler.respond(to: VisualScheme.url(.library(vid, name: ImagePage.bootstrapName))) else {
            return XCTFail("no bootstrap")
        }
        XCTAssertTrue(String(decoding: script, as: UTF8.self).contains("status: 'rendered'"))
    }

    /// The Mac's live view carries the phone's content rules: every load but `fdvisual:` blocked.
    func testTheMacsContentRulesBlockEverythingButFdvisual() async throws {
        let rules = try JSONSerialization.jsonObject(with: Data(VisualContentRules.json.utf8)) as? [[String: [String: String]]]
        XCTAssertEqual(rules?.first?["trigger"]?["url-filter"], ".*")
        XCTAssertEqual(rules?.first?["action"]?["type"], "block")
        XCTAssertEqual(rules?.last?["trigger"]?["url-filter"], "^fdvisual:")
        XCTAssertEqual(rules?.last?["action"]?["type"], "ignore-previous-rules")
        let compiled = await VisualContentRules.prepare()
        XCTAssertNotNil(compiled, "the rules compile")
    }
}
