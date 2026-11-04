import CryptoKit
import FleetKit
import XCTest

/// The Mermaid page the Mac and the phone both serve (planning v2 wave 2, stream B): one shell, so
/// a diagram is drawn by the same page, under the same policy, on either end.
final class MermaidPageShellTests: XCTestCase {
    private let lib = "fdvisual://flow/lib/mermaid.min.js"
    private let boot = "fdvisual://flow/lib/fd-mermaid.js"

    private func page(_ source: String?, size: String? = nil, width: Int? = nil, error: String? = nil, fit: Bool = false) -> String {
        MermaidPageShell.html(source: source, state: nil, size: size, width: width, error: error,
                              libraryURL: lib, bootstrapURL: boot, fit: fit)
    }

    func testScriptComesOnlyFromTheSchemeAndThePageReachesNothingElse() {
        let html = page("graph TD; A-->B")
        XCTAssertTrue(html.contains(#"<meta http-equiv="Content-Security-Policy" content="default-src 'none'; script-src fdvisual:; "#),
                      "no inline script, no network: \(html)")
        XCTAssertFalse(html.contains("unsafe-eval"))
        XCTAssertTrue(html.contains(#"<script src="fdvisual://flow/lib/mermaid.min.js"></script>"#))
        XCTAssertTrue(html.contains(#"<script src="fdvisual://flow/lib/fd-mermaid.js"></script>"#))
        // The only other script element is the inert JSON block.
        XCTAssertEqual(html.components(separatedBy: "<script").count - 1, 3)
        XCTAssertTrue(html.contains(#"<script type="application/json" id="fd-config">"#))
    }

    func testTheSourceTravelsAsInertJSONThatCannotCloseItsBlock() throws {
        let html = page("graph TD; A[\"</script><script>alert(1)</script>\"] --> B & C")
        XCTAssertFalse(html.contains("</script><script>alert(1)"), "the source cannot end the JSON block")
        let start = try XCTUnwrap(html.range(of: #"<script type="application/json" id="fd-config">"#))
        let end = try XCTUnwrap(html.range(of: "</script>", range: start.upperBound..<html.endIndex))
        let json = String(html[start.upperBound..<end.lowerBound])
        let config = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
        XCTAssertEqual(config["source"] as? String, "graph TD; A[\"</script><script>alert(1)</script>\"] --> B & C")
    }

    func testSizeWidthErrorAndFitAreInTheConfig() throws {
        func config(_ html: String) throws -> [String: Any] {
            let start = try XCTUnwrap(html.range(of: #"id="fd-config">"#))
            let end = try XCTUnwrap(html.range(of: "</script>", range: start.upperBound..<html.endIndex))
            return try XCTUnwrap(JSONSerialization.jsonObject(with: Data(html[start.upperBound..<end.lowerBound].utf8)) as? [String: Any])
        }
        let sized = try config(page("graph TD; A", size: "phone", width: 390, fit: true))
        XCTAssertEqual(sized["size"] as? String, "phone")
        XCTAssertEqual(sized["width"] as? Int, 390)
        XCTAssertEqual(sized["fit"] as? Bool, true)
        let failed = try config(page(nil, error: "The bundled Mermaid library failed its integrity check."))
        XCTAssertEqual(failed["error"] as? String, "The bundled Mermaid library failed its integrity check.")
        XCTAssertEqual(failed["source"] as? String, "")
        XCTAssertNil(failed["fit"], "fit is said only when asked for")
    }

    /// A phone pinches and pans a diagram: the page says it may be zoomed.
    func testThePageMayBeZoomed() {
        let html = page("graph TD; A")
        XCTAssertTrue(html.contains(#"<meta name="viewport" content="width=device-width, initial-scale=1, minimum-scale=1, maximum-scale=8, user-scalable=yes">"#))
        XCTAssertTrue(MermaidPageShell.bootstrap.contains("config.fit"), "the bootstrap fits the drawing when asked")
    }

    // MARK: - The library's hash check

    private func folder(_ js: Data, manifestSHA: String? = nil, size: Int? = nil) throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("MermaidLib-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try js.write(to: dir.appendingPathComponent(MermaidLibrary.fileName))
        let sha = manifestSHA ?? SHA256.hash(data: js).map { String(format: "%02x", $0) }.joined()
        let manifest = #"{"version":"12.2.0","files":{"mermaid.min.js":{"sha256":"\#(sha)","size":\#(size ?? js.count)}}}"#
        try Data(manifest.utf8).write(to: dir.appendingPathComponent("manifest.json"))
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        return dir
    }

    func testTheLibraryLoadsOnlyWhenItsBytesMatchTheManifest() throws {
        let js = Data("window.mermaid = {};".utf8)
        guard case .success(let loaded) = MermaidLibrary.load(root: try folder(js)) else { return XCTFail("a matching file loads") }
        XCTAssertEqual(loaded.data, js)
        XCTAssertEqual(loaded.version, "12.2.0")
        XCTAssertEqual(MermaidLibrary.load(root: try folder(js, manifestSHA: String(repeating: "0", count: 64))).failure, .hashMismatch)
        XCTAssertEqual(MermaidLibrary.load(root: try folder(js, size: js.count + 1)).failure, .sizeMismatch)
        XCTAssertEqual(MermaidLibrary.load(root: FileManager.default.temporaryDirectory.appendingPathComponent("nowhere-\(UUID())")).failure, .missing)
    }
}

private extension Result {
    var failure: Failure? { if case .failure(let f) = self { return f } else { return nil } }
}
