import XCTest
@testable import FleetKit

final class VoiceTurnMarkerTests: XCTestCase {
    private func tempDir() -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("voice-turn-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func userPrompt(token: UUID = UUID()) -> VoiceTurnMarker {
        VoiceTurnMarker(event: .userPromptSubmit, toolUseID: nil, token: token, writtenAt: Date())
    }

    private func postToolUse(_ id: String, token: UUID = UUID()) -> VoiceTurnMarker {
        VoiceTurnMarker(event: .postToolUse, toolUseID: id, token: token, writtenAt: Date())
    }

    func testUserPromptMarkerConsumedOnceOnUserPromptSubmit() {
        let dir = tempDir(); defer { try? FileManager.default.removeItem(at: dir) }
        let tab = UUID()
        VoiceTurnMarkers.write(userPrompt(), tab: tab, eventDirectory: dir)
        XCTAssertTrue(VoiceTurnMarkers.consume(hookEvent: "UserPromptSubmit", toolUseID: nil, tab: tab.uuidString, eventDirectory: dir))
        XCTAssertFalse(VoiceTurnMarkers.consume(hookEvent: "UserPromptSubmit", toolUseID: nil, tab: tab.uuidString, eventDirectory: dir))
    }

    func testPostToolUseMarkerNeedsMatchingCallID() {
        let dir = tempDir(); defer { try? FileManager.default.removeItem(at: dir) }
        let tab = UUID()
        VoiceTurnMarkers.write(postToolUse("toolu_A"), tab: tab, eventDirectory: dir)
        XCTAssertFalse(VoiceTurnMarkers.consume(hookEvent: "PostToolUse", toolUseID: "toolu_other", tab: tab.uuidString, eventDirectory: dir))
        XCTAssertTrue(FileManager.default.fileExists(atPath: VoiceTurnMarkers.url(tab: tab, eventDirectory: dir).path),
                      "a non-matching call must leave the marker in place")
        XCTAssertTrue(VoiceTurnMarkers.consume(hookEvent: "PostToolUse", toolUseID: "toolu_A", tab: tab.uuidString, eventDirectory: dir))
        XCTAssertFalse(FileManager.default.fileExists(atPath: VoiceTurnMarkers.url(tab: tab, eventDirectory: dir).path))
    }

    func testStopDiscardsPostToolUseMarker() {
        let dir = tempDir(); defer { try? FileManager.default.removeItem(at: dir) }
        let tab = UUID()
        VoiceTurnMarkers.write(postToolUse("toolu_A"), tab: tab, eventDirectory: dir)
        XCTAssertFalse(VoiceTurnMarkers.consume(hookEvent: "Stop", toolUseID: nil, tab: tab.uuidString, eventDirectory: dir))
        XCTAssertFalse(FileManager.default.fileExists(atPath: VoiceTurnMarkers.url(tab: tab, eventDirectory: dir).path))
    }

    func testUserPromptSubmitDiscardsStalePostToolUseMarker() {
        let dir = tempDir(); defer { try? FileManager.default.removeItem(at: dir) }
        let tab = UUID()
        VoiceTurnMarkers.write(postToolUse("toolu_A"), tab: tab, eventDirectory: dir)
        XCTAssertFalse(VoiceTurnMarkers.consume(hookEvent: "UserPromptSubmit", toolUseID: nil, tab: tab.uuidString, eventDirectory: dir))
        XCTAssertFalse(FileManager.default.fileExists(atPath: VoiceTurnMarkers.url(tab: tab, eventDirectory: dir).path))
    }

    func testMissingDirectoryOrMarkerReturnsFalse() {
        let dir = tempDir(); defer { try? FileManager.default.removeItem(at: dir) }
        let tab = UUID().uuidString
        XCTAssertFalse(VoiceTurnMarkers.consume(hookEvent: "UserPromptSubmit", toolUseID: nil, tab: tab, eventDirectory: dir))
        XCTAssertFalse(VoiceTurnMarkers.consume(hookEvent: "PostToolUse", toolUseID: "toolu_A", tab: tab, eventDirectory: dir.appendingPathComponent("nowhere-\(UUID().uuidString)")))
        XCTAssertFalse(VoiceTurnMarkers.consume(hookEvent: "Stop", toolUseID: nil, tab: "not-a-uuid", eventDirectory: dir))
    }

    func testTabMatchingIsCaseInsensitive() {
        let dir = tempDir(); defer { try? FileManager.default.removeItem(at: dir) }
        let tab = UUID()
        VoiceTurnMarkers.write(userPrompt(), tab: tab, eventDirectory: dir)
        XCTAssertTrue(VoiceTurnMarkers.consume(hookEvent: "UserPromptSubmit", toolUseID: nil, tab: tab.uuidString.lowercased(), eventDirectory: dir))
    }

    func testURLUsesTheUppercaseTabUUIDUnderVoiceTurns() {
        let dir = URL(fileURLWithPath: "/tmp/events", isDirectory: true)
        let tab = UUID()
        XCTAssertEqual(
            VoiceTurnMarkers.url(tab: tab, eventDirectory: dir).path,
            "/tmp/events/voice-turns/\(tab.uuidString).json"
        )
    }

    func testWriteOverwritesForTheSameTab() throws {
        let dir = tempDir(); defer { try? FileManager.default.removeItem(at: dir) }
        let tab = UUID()
        let token = UUID()
        XCTAssertTrue(VoiceTurnMarkers.write(userPrompt(token: token), tab: tab, eventDirectory: dir))
        XCTAssertTrue(VoiceTurnMarkers.write(userPrompt(token: token), tab: tab, eventDirectory: dir))
        let data = try Data(contentsOf: VoiceTurnMarkers.url(tab: tab, eventDirectory: dir))
        let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .iso8601
        XCTAssertEqual(try decoder.decode(VoiceTurnMarker.self, from: data).token, token)
    }

    /// A whole second, because the file stores no fractions.
    private let written = Date(timeIntervalSince1970: 1_000_000)

    /// The prompt it was written for never fired a hook; the next one was typed at the desk.
    func testStaleUserPromptMarkerIsRefusedAndRemoved() {
        let dir = tempDir(); defer { try? FileManager.default.removeItem(at: dir) }
        let tab = UUID()
        VoiceTurnMarkers.write(.init(event: .userPromptSubmit, token: UUID(), writtenAt: written), tab: tab, eventDirectory: dir)
        XCTAssertFalse(VoiceTurnMarkers.consume(
            hookEvent: "UserPromptSubmit", toolUseID: nil, tab: tab.uuidString, eventDirectory: dir,
            now: written.addingTimeInterval(61)))
        XCTAssertFalse(FileManager.default.fileExists(atPath: VoiceTurnMarkers.url(tab: tab, eventDirectory: dir).path))
    }

    func testUserPromptMarkerIsGoodForSixtySeconds() {
        let dir = tempDir(); defer { try? FileManager.default.removeItem(at: dir) }
        let tab = UUID()
        VoiceTurnMarkers.write(.init(event: .userPromptSubmit, token: UUID(), writtenAt: written), tab: tab, eventDirectory: dir)
        XCTAssertTrue(VoiceTurnMarkers.consume(
            hookEvent: "UserPromptSubmit", toolUseID: nil, tab: tab.uuidString, eventDirectory: dir,
            now: written.addingTimeInterval(60)))
    }

    /// An allowed command can run for minutes before its `PostToolUse` fires.
    func testPostToolUseMarkerHasNoAgeLimit() {
        let dir = tempDir(); defer { try? FileManager.default.removeItem(at: dir) }
        let tab = UUID()
        VoiceTurnMarkers.write(.init(event: .postToolUse, toolUseID: "toolu_A", token: UUID(), writtenAt: written), tab: tab, eventDirectory: dir)
        XCTAssertTrue(VoiceTurnMarkers.consume(
            hookEvent: "PostToolUse", toolUseID: "toolu_A", tab: tab.uuidString, eventDirectory: dir,
            now: written.addingTimeInterval(600)))
    }
}
