import XCTest
@testable import FlightDeck

final class SecretRedactionTests: XCTestCase {
    func testWordsEndingInSkAreNotMangled() {
        let text = "disk-aaaaaaaaaaaaaaaaaaaaaaaa and task-bbbbbbbbbbbbbbbbbbbbbbbb"
        XCTAssertEqual(SecretRedaction.redact(text), text)
    }

    func testRealShapedKeysAreRedacted() {
        let text = "key=sk-ant-api03-\(String(repeating: "a", count: 30)) (sk-proj-\(String(repeating: "B", count: 30)))"
        XCTAssertEqual(SecretRedaction.redact(text), "key=[redacted] ([redacted])")
        XCTAssertEqual(SecretRedaction.redact("AKIAABCDEFGHIJKLMNOP"), "[redacted]")
        XCTAssertEqual(SecretRedaction.redact("ghp_\(String(repeating: "a", count: 36))"), "[redacted]")
    }
}
