import XCTest
import FleetKit

/// `canvas` is in the global help catalogue, and every way of asking for its help reaches the Canvas help text.
final class CLIArgumentsCanvasTests: XCTestCase {
    private func operation(_ words: [String]) throws -> String? {
        guard case .canvas(let command) = try CLIArguments.parse(words).command else { return nil }
        return command.operation
    }

    func testEveryHelpSpellingOfCanvasReachesTheCanvasHelp() throws {
        for words in [["canvas"], ["canvas", "--help"], ["canvas", "-h"], ["help", "canvas"], ["--help", "canvas"], ["canvas", "apply", "--help"]] {
            XCTAssertEqual(try operation(words), "help", words.joined(separator: " "))
        }
    }

    func testCanvasIsInTheCatalogueAndOverview() {
        XCTAssertEqual(CLIHelp.topic(for: ["canvas"]), "canvas")
        XCTAssertTrue(CLIHelp.text(for: nil).contains("persistent app-owned previews"))
        XCTAssertTrue(CanvasArguments.help.contains("flightdeck canvas"))
    }

    func testCanvasOperationsAndOtherHelpAreUnchanged() throws {
        XCTAssertEqual(try operation(["canvas", "status", "c1"]), "status")
        guard case .help(let topic) = try CLIArguments.parse(["help", "send"]).command else { return XCTFail("not help") }
        XCTAssertEqual(topic, "send")
        XCTAssertThrowsError(try CLIArguments.parse(["help", "nonsense"])) { XCTAssertTrue(($0 as? CLIUsageError)?.message.contains("unknown command") == true) }
    }
}
