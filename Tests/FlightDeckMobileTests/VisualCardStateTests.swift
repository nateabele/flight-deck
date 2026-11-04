import FleetKit
import XCTest
@testable import FlightDeckMobile

/// What a plan's visual card shows (wave 2 stream B): the revision live, or a neutral placeholder
/// at the card's shape while it waits for a web view or its bytes. Never a picture: no state of
/// the card is a snapshot.
final class VisualCardStateTests: XCTestCase {
    private func file(_ path: String) -> WireVisualFile { WireVisualFile(path: path, size: 1, sha256: String(repeating: "a", count: 64)) }

    private var diagram: WireVisualRef {
        WireVisualRef(id: "flow", revision: 2, kinds: ["sequence"], states: ["default"], sizes: ["wide", "phone"], aspect: 1.5,
                      files: [file("diagram.mmd"), file("snapshot@default-wide.png"), file("snapshot@default-phone.png")])
    }

    private var comp: WireVisualRef {
        WireVisualRef(id: "checkout", revision: 1, kinds: ["comp"], states: ["cart", "paid"], sizes: ["phone", "desktop"],
                      files: [file("export/index.html"), file("export/app.js"), file("snapshot@cart-phone.png")])
    }

    func testEachStateOfTheCard() {
        typealias S = VisualBlockStyle
        XCTAssertEqual(S.cardState(ref: nil, bytes: .ready, granted: true), .waiting, "the plan names a visual the Mac has not sent")
        XCTAssertEqual(S.cardState(ref: diagram, bytes: .loading, granted: true), .placeholder, "bytes on their way")
        XCTAssertEqual(S.cardState(ref: diagram, bytes: .ready, granted: false), .placeholder, "waiting for a web view")
        XCTAssertEqual(S.cardState(ref: diagram, bytes: .loading, granted: false), .placeholder)
        XCTAssertEqual(S.cardState(ref: diagram, bytes: .ready, granted: true), .live)
        XCTAssertEqual(S.cardState(ref: comp, bytes: .ready, granted: true), .live)
        XCTAssertEqual(S.cardState(ref: diagram, bytes: .failed, granted: true), .failed)
        let picturesOnly = WireVisualRef(id: "x", revision: 1, files: [file("snapshot@default-wide.png")])
        XCTAssertEqual(S.cardState(ref: picturesOnly, bytes: .ready, granted: true), .unsupported,
                       "a revision with nothing to run is said so, not shown as its snapshot")
    }

    func testTheLiveEntryIsTheCompsPageOrTheDiagramsSource() {
        XCTAssertEqual(VisualLiveEntry.of(comp.files ?? []), .page("export/index.html"))
        XCTAssertEqual(VisualLiveEntry.of(diagram.files ?? []), .diagram("diagram.mmd"))
        XCTAssertEqual(VisualLiveEntry.of([file("b.mmd"), file("a.mmd")]), .diagram("a.mmd"), "no diagram.mmd: the first by name")
        XCTAssertNil(VisualLiveEntry.of([file("snapshot@default-wide.png")]))
    }

    /// The card and the viewer open the same URL: a comp's page, or the diagram's page at the
    /// revision's root, with the state as the fragment and the size as the query.
    func testTheLiveURLCarriesTheStateAndSize() {
        XCTAssertEqual(VisualLiveEntry.url(for: diagram, state: "default", size: "phone")?.absoluteString,
                       "fdvisual://flow/r2/?size=phone#default")
        XCTAssertEqual(VisualLiveEntry.url(for: comp, state: "paid", size: "desktop")?.absoluteString,
                       "fdvisual://checkout/r1/export/index.html?size=desktop#paid")
        XCTAssertNil(VisualLiveEntry.url(for: WireVisualRef(id: "x", revision: 1, files: [file("snapshot@a-b.png")]), state: nil, size: nil))
    }

    /// Snapshots are never what the phone fetches to show a visual: the live files leave them out.
    func testTheLiveFilesLeaveOutEverySnapshot() {
        XCTAssertEqual(VisualLoader.liveFiles(diagram)?.map(\.path), ["diagram.mmd"])
        XCTAssertEqual(VisualLoader.liveFiles(comp)?.map(\.path), ["export/index.html", "export/app.js"])
        XCTAssertEqual(VisualLoader.liveFiles(WireVisualRef(id: "x", revision: 1, files: [file("snapshot.png")]))?.map(\.path), [])
    }

    /// A card is laid out at the width its size names and scaled to the card, so a desktop comp
    /// is the desktop page in miniature and a phone page fills the card.
    func testTheCardDrawsThePageAtItsSizesWidthScaledToTheCard() {
        XCTAssertEqual(VisualBlockStyle.pageWidth(size: "desktop", card: 360), 1280)
        XCTAssertEqual(VisualBlockStyle.pageWidth(size: "phone", card: 360), 390)
        XCTAssertEqual(VisualBlockStyle.pageWidth(size: "300", card: 360), 360, "never narrower than the card")
        XCTAssertEqual(VisualBlockStyle.pageWidth(size: nil, card: 360), CGFloat(VisualSizeWidth.defaultWidth))
        XCTAssertEqual(VisualBlockStyle.pageWidth(size: "wide", card: 360, diagram: true), 360,
                       "a diagram fits its drawing to the card itself, so it is laid out at the card's width")
    }
}
