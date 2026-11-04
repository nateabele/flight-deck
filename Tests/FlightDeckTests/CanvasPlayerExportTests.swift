import XCTest
import FleetKit
@testable import FlightDeck

private let playerCSS = Data("body{color:red}".utf8)
private let playerCSSHash = CanvasBlobStore.hash(playerCSS)

// `export-checkpoint --player`: native validation admits exactly the three player files, and only when the request asked for the player.
// The files themselves (and document.json's shape) are made and tested in TypeScript (see test/player-export.test.ts).
@MainActor
final class CanvasPlayerExportTests: XCTestCase {
    static let tree = String(repeating: "c", count: 64)
    static let playerFiles = [("player.html", "<!doctype html>"), ("player.js", "(()=>{})()"), ("document.json", "{}")]
    func reply(pages: [(String, String)], assets: [(String, String, Int)] = [("assets/kit.css", playerCSSHash, playerCSS.count)], player: String? = "player.html", entry: String? = nil) -> String {
        var covered: [String: String] = [:]
        for page in pages { covered[page.0] = CanvasBlobStore.hash(Data(page.1.utf8)) }
        for asset in assets { covered[asset.0] = asset.1 }
        let files = covered.sorted { $0.key < $1.key }.map { "\"\($0.key)\":\"\($0.value)\"" }.joined(separator: ",")
        let manifest = #"{"format":"flightdeck-checkpoint-export","canvasId":"canvas-a","documentId":"doc-a","branchId":"main","checkpointId":"cp","screens":[{"id":"home","label":"Home"}],"viewports":[{"id":"phone","profile":"p","width":390,"height":844}],"defaultScreen":"home","defaultViewport":"phone","pages":{},"entry":"home@phone.html","hashes":{"treeHash":"\#(Self.tree)","files":{\#(files)}}}"#
        let html = pages.map { CanvasJSON.object([("path", .string($0.0)), ("html", .string($0.1))]).json }.joined(separator: ",")
        let blobs = assets.map { CanvasJSON.object([("path", .string($0.0)), ("blobHash", .string($0.1)), ("byteLength", .number(Double($0.2)))]).json }.joined(separator: ",")
        var fields: [(String, CanvasJSON)] = [("checkpointId", .string("cp")), ("treeHash", .string(Self.tree)), ("entry", .string(entry ?? pages[0].0)), ("html", .array([])), ("assets", .array([])), ("checkpointJson", .string(manifest))]
        if let player { fields.append(("player", .string(player))) }
        return CanvasJSON.object(fields).json.replacingOccurrences(of: #""html":[]"#, with: #""html":[\#(html)]"#).replacingOccurrences(of: #""assets":[]"#, with: #""assets":[\#(blobs)]"#)
    }
    func plan(_ text: String, player: Bool) throws -> CanvasCheckpointExportPlan { try CanvasCheckpointExportPlan(reply: text, canvas: "canvas-a", document: "doc-a", player: player) }
    let staticPage = [("home@phone.html", "<p>x</p>")]

    func testAPlayerPlanAdmitsExactlyThePlayerFilesBesideTheStaticPages() throws {
        let p = try plan(reply(pages: staticPage + Self.playerFiles), player: true)
        XCTAssertEqual(p.files, ["assets/kit.css", "checkpoint.json", "document.json", "home@phone.html", "player.html", "player.js"])
        XCTAssertEqual(p.entry, "home@phone.html")
    }
    func testThePlayerFilesAreRefusedWhenThePlayerWasNotAskedFor() throws {
        for extra in Self.playerFiles { XCTAssertThrowsError(try plan(reply(pages: staticPage + [extra], player: nil), player: false), extra.0) }
        XCTAssertThrowsError(try plan(reply(pages: staticPage, player: "player.html"), player: false), "a plan that names a player nobody asked for")
    }
    func testAPlayerPlanMustCarryAllThreeFilesAndNothingElse() throws {
        XCTAssertThrowsError(try plan(reply(pages: staticPage), player: true), "asked for the player, none came")
        XCTAssertThrowsError(try plan(reply(pages: staticPage + Self.playerFiles.dropLast()), player: true), "document.json missing")
        XCTAssertThrowsError(try plan(reply(pages: staticPage + Self.playerFiles + [("evil.js", "x")]), player: true), "a fourth non-page file")
        XCTAssertThrowsError(try plan(reply(pages: staticPage + Self.playerFiles + [("Player.html", "x")]), player: true), "a name that differs only by case")
        XCTAssertThrowsError(try plan(reply(pages: staticPage + Self.playerFiles, player: nil), player: true), "the plan must name its player entry")
        XCTAssertThrowsError(try plan(reply(pages: staticPage + Self.playerFiles, player: "other.html"), player: true))
        XCTAssertThrowsError(try plan(reply(pages: staticPage + Self.playerFiles + [("player.html", "dup")]), player: true), "duplicate")
    }
    func testAPlayerExportIsBoundedToSixtyFourFilesAndTenMegabytes() throws {
        let pages = (0..<(64 - 3 - 1 - 1 + 1)).map { ("p\($0)@v.html", "x") }   // 60 pages + 3 player + 1 asset + checkpoint.json = 65
        XCTAssertThrowsError(try plan(reply(pages: pages + Self.playerFiles), player: true), "65 files")
        let ok = (0..<59).map { ("p\($0)@v.html", "x") }                          // exactly 64
        XCTAssertEqual(try plan(reply(pages: ok + Self.playerFiles), player: true).files.count, 64)
        let big = [("player.js", String(repeating: "x", count: 10 * 1024 * 1024))]
        XCTAssertThrowsError(try plan(reply(pages: staticPage + [Self.playerFiles[0], big[0], Self.playerFiles[2]]), player: true), "10 MiB of script")
    }
    func testThePlayerFilesAreWrittenAndReported() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("canvas-player-" + UUID().uuidString); defer { try? FileManager.default.removeItem(at: dir) }
        let out = dir.appendingPathComponent("out")
        let files = try CanvasExportWriter.write(try plan(reply(pages: staticPage + Self.playerFiles), player: true), to: out.path) { hash in guard hash == playerCSSHash else { throw CanvasStorageError.missingBlob }; return playerCSS }
        XCTAssertEqual(files, ["assets/kit.css", "checkpoint.json", "document.json", "home@phone.html", "player.html", "player.js"])
        XCTAssertEqual(try String(contentsOf: out.appendingPathComponent("player.js")), "(()=>{})()")
    }
    func testOnlyExportCheckpointMayAskForThePlayer() throws {
        func request(_ op: String, player: Bool?) -> WireCanvasRequest { WireCanvasRequest(operation: op, canvasId: "c", checkpointId: "cp", out: "/tmp/x", player: player) }
        XCTAssertNoThrow(try CanvasCommands.validate(request("export-checkpoint", player: true)))
        XCTAssertNoThrow(try CanvasCommands.validate(request("export-checkpoint", player: nil)))
        XCTAssertThrowsError(try CanvasCommands.validate(request("snapshot", player: true)))
        XCTAssertThrowsError(try CanvasCommands.validate(WireCanvasRequest(operation: "status", canvasId: "c", player: true)))
        XCTAssertThrowsError(try CanvasCommands.validate(WireCanvasRequest(operation: "create", player: true)))
        let encoded = String(decoding: try JSONEncoder().encode(request("export-checkpoint", player: true)), as: UTF8.self)
        XCTAssertEqual(try JSONDecoder().decode(WireCanvasRequest.self, from: Data(encoded.utf8)).player, true)
        let old = #"{"version":1,"operation":"export-checkpoint","canvasId":"c","checkpointId":"cp","out":"/tmp/x"}"#
        XCTAssertNil(try JSONDecoder().decode(WireCanvasRequest.self, from: Data(old.utf8)).player, "a request from an older client has no player field")
    }
}
