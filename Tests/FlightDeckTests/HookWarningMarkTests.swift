import XCTest
@testable import FlightDeck

/// The mark on a project's row in the sidebar, without a window.
@MainActor
final class HookWarningMarkTests: XCTestCase {
    func testARowIsMarkedOnlyWhileFlightControlIsOn() {
        let sentences = ["/w/app": "Git runs no hooks in app."]
        func row(_ path: String, isOn: Bool) -> String? { ProjectHeaderRow.hookWarning(sentences, for: URL(fileURLWithPath: path), isOn: isOn) }
        for path in ["/w/app", "/w/app/", "/w/x/../app"] { XCTAssertEqual(row(path, isOn: true), "Git runs no hooks in app.", path) }
        XCTAssertNil(row("/w/app", isOn: false))
        XCTAssertNil(row("/w/site", isOn: true))
    }

    func testAMarkSaysItsSentenceUntilItGoes() {
        let warnings = HookWarnings()
        warnings.set("Git runs no hooks in app.", for: "/w/app")
        XCTAssertEqual(warnings.sentences, ["/w/app": "Git runs no hooks in app."])
        var published = 0
        let watch = warnings.objectWillChange.sink { published += 1 }
        warnings.set("Git runs no hooks in app.", for: "/w/app")
        warnings.set(nil, for: "/w/site")
        XCTAssertEqual(published, 0, "nothing is redrawn when nothing changes")
        warnings.set(nil, for: "/w/app")
        XCTAssertEqual(warnings.sentences, [:])
        XCTAssertEqual(published, 1)
        watch.cancel()
    }
}
