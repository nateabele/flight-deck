import AVFoundation
import XCTest
@testable import FlightDeckMobile

final class VoiceSettingsTests: XCTestCase {
    private func freshDefaults() -> UserDefaults {
        let name = "VoiceSettingsTests.\(UUID().uuidString)"
        let d = UserDefaults(suiteName: name)!
        d.removePersistentDomain(forName: name)
        return d
    }

    func testSettingsDefaults() {
        let s = VoiceSettings(defaults: freshDefaults())
        XCTAssertNil(s.voiceIdentifier)
        XCTAssertEqual(s.rate, AVSpeechUtteranceDefaultSpeechRate)
        XCTAssertEqual(s.followUpSeconds, 5)
        XCTAssertTrue(s.announceFinished)
        XCTAssertTrue(s.earcons)
    }

    func testSettingsPersist() {
        let d = freshDefaults()
        let s = VoiceSettings(defaults: d)
        s.voiceIdentifier = "com.apple.voice.test"
        s.rate = 0.6
        s.followUpSeconds = 0
        s.announceFinished = false
        s.earcons = false
        let again = VoiceSettings(defaults: d)
        XCTAssertEqual(again.voiceIdentifier, "com.apple.voice.test")
        XCTAssertEqual(again.rate, 0.6)
        XCTAssertEqual(again.followUpSeconds, 0, "an explicit 0 must not fall back to the default 5")
        XCTAssertFalse(again.announceFinished)
        XCTAssertFalse(again.earcons)
    }
}
