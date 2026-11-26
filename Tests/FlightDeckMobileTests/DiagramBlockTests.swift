import FleetKit
import XCTest
@testable import FlightDeckMobile

/// The plan reader's inline diagrams: a Mermaid fence is a diagram card in a plan and stays a code
/// block in a transcript, and its page is served from the fence's text and the bundled library alone.
final class DiagramBlockTests: XCTestCase {
    private let block = "```mermaid\nstateDiagram-v2\n  [*] --> Live: edit\n  Live --> Checking: undo\n```"
    private let source = "stateDiagram-v2\n  [*] --> Live: edit\n  Live --> Checking: undo"

    func testTheReaderDrawsAMermaidFenceAsADiagramAndATranscriptDoesNot() {
        XCTAssertEqual(PlanReaderStyle.segments(of: block), [.diagram(PlanDiagram(language: .mermaid, source: source))])
        XCTAssertEqual(TimelineSegmenter.segments(of: block), [.code(language: "mermaid", source)], "a transcript keeps the code block")
        XCTAssertEqual(PlanReaderStyle.segments(of: "```mermaid\n\n```"), [.code(language: "mermaid", "")], "an empty fence is no card")
        XCTAssertEqual(PlanReaderStyle.segments(of: "```swift\nlet x = 1\n```"), [.code(language: "swift", "let x = 1")])
    }

    func testTheInlinePageIsTheFencesTextAndNothingElseIsServed() throws {
        let h = VisualSchemeHandler(inlineDiagram: source)
        guard case .file(let data, let mime) = h.resolve(VisualSchemeHandler.inlinePage) else { return XCTFail("the page") }
        XCTAssertEqual(mime, "text/html")
        let page = String(decoding: data, as: UTF8.self)
        XCTAssertEqual(page, MermaidPageShell.html(source: source, state: nil, size: nil, width: nil,
                                                   libraryURL: "fdvisual://inline/lib/mermaid.min.js",
                                                   bootstrapURL: "fdvisual://inline/lib/fd-mermaid.js", fit: true))
        guard case .success(let bundled) = MermaidLibrary.bundled else { return XCTFail("the app bundles Mermaid") }
        XCTAssertEqual(h.resolve(URL(string: "fdvisual://inline/lib/mermaid.min.js")!), .file(bundled.data, mime: "text/javascript"))
        for bad in ["fdvisual://inline/r1/diagram.mmd", "fdvisual://inline/r2/", "fdvisual://other/r1/",
                    "fdvisual://inline/lib/manifest.json", "fdvisual://inline/r1/..%2F..%2Fx"] {
            XCTAssertEqual(h.resolve(URL(string: bad)!), .refused, bad)
        }
    }

    func testAPageReportsItsShapeOrMermaidsMessage() {
        XCTAssertEqual(DiagramDrawing.parse(#"{"aspect":2.5}"#), DiagramDrawing(aspect: 2.5))
        XCTAssertEqual(DiagramDrawing.parse(#"{"aspect":1,"height":140}"#), DiagramDrawing(aspect: 1, naturalHeight: 140))
        XCTAssertEqual(DiagramDrawing.parse(#"{"aspect":0}"#), DiagramDrawing())
        XCTAssertEqual(DiagramDrawing.parse(#"{"error":"Parse error on line 2"}"#), DiagramDrawing(error: "Parse error on line 2"))
        XCTAssertEqual(DiagramDrawing.parse(nil), DiagramDrawing())
    }

    func testTheCardIsTheDrawingsShapeWithinItsBounds() {
        XCTAssertEqual(DiagramBlockCard.pictureHeight(width: 330, aspect: 3), 120, "a wide drawing is never shorter than the floor")
        XCTAssertEqual(DiagramBlockCard.pictureHeight(width: 330, aspect: 1.1), 300, accuracy: 0.5)
        XCTAssertEqual(DiagramBlockCard.pictureHeight(width: 330, aspect: 0.2), 440, "a tall one is capped; full screen shows it whole")
        XCTAssertEqual(DiagramBlockCard.pictureHeight(width: 330, aspect: nil), 200, "unknown until drawn")
        XCTAssertEqual(DiagramBlockCard.pictureHeight(width: 330, aspect: 1, natural: 150), 182, "a small drawing is never blown up")
    }
}
