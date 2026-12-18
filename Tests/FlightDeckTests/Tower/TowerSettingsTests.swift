import XCTest
import IntakeKit
@testable import FlightDeck

private struct NoRunner: HeadlessRunner {
    func run(_ command: (executable: String, arguments: [String], unsetEnvironment: [String]), cwd: URL) async throws -> (stdout: Data, stderr: String, exitCode: Int32) {
        XCTFail("a settings test must never run a model"); return (Data(), "", 1)
    }
}

final class TowerSettingsTests: XCTestCase {
    func testOldPreferencesDecodeWithoutTower() throws {
        // A blob an older build wrote: the current encoding with no `tower` key at all.
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(Preferences())) as? [String: Any])
        object["tower"] = nil
        let old = try JSONSerialization.data(withJSONObject: object)
        let decoded = try JSONDecoder().decode(Preferences.self, from: old)
        XCTAssertNil(decoded.tower)
        // And a stored choice survives a round trip.
        var p = Preferences()
        p.tower = TowerSettings.standard
        XCTAssertEqual(try JSONDecoder().decode(Preferences.self, from: JSONEncoder().encode(p)).tower, .standard)
    }

    func testDefaultsAreHaikuThenSonnet() {
        let s = TowerSettings.standard
        XCTAssertEqual(s.primary, .init(provider: .claude, model: "claude-haiku-5-5", effort: nil, localURL: nil))
        XCTAssertEqual(s.secondary, .init(provider: .claude, model: "claude-sonnet-5-5", effort: "low", localURL: nil))
    }

    func testEffortIsDroppedForAModelWithNone() throws {
        var available = AvailableModels(codex: nil, claude: nil)
        available.options[.claude] = [ModelOption(id: "claude-haiku-5-5", name: "Haiku", efforts: []),
                                      ModelOption(id: "claude-sonnet-5-5", name: "Sonnet", efforts: ["low", "high"])]
        let none = TowerSettings.Choice(provider: .claude, model: "claude-haiku-5-5", effort: "low", localURL: nil)
        let some = TowerSettings.Choice(provider: .claude, model: "claude-sonnet-5-5", effort: "low", localURL: nil)
        XCTAssertNil((try none.build(runner: NoRunner(), available: available) as? ClaudeTowerModel)?.effort)
        XCTAssertEqual((try some.build(runner: NoRunner(), available: available) as? ClaudeTowerModel)?.effort, "low")
    }

    func testLocalURLMustBeLocalhost() throws {
        let remote = TowerSettings.Choice(provider: .local, model: "m", effort: nil, localURL: "http://example.com:11434/v1")
        XCTAssertThrowsError(try remote.build(runner: NoRunner(), available: nil))
        let blank = TowerSettings.Choice(provider: .local, model: "m", effort: nil, localURL: nil)
        XCTAssertThrowsError(try blank.build(runner: NoRunner(), available: nil))
        let ok = TowerSettings.Choice(provider: .local, model: "m", effort: nil, localURL: "http://127.0.0.1:11434/v1")
        XCTAssertTrue(try ok.build(runner: NoRunner(), available: nil) is LocalTowerModel)
        var settings = TowerSettings.standard
        settings.primary = remote
        XCTAssertThrowsError(try settings.makeModel(runner: NoRunner()))
    }

    @MainActor
    func testChangeTakesEffectOnTheNextRequest() throws {
        let store = PreferencesStore(persistence: nil)
        let make = TowerSettings.modelFactory(preferences: store, runner: NoRunner())
        XCTAssertTrue(make() is FallbackTowerModel)
        store.updateTower { $0.primary = .init(provider: .local, model: "m", effort: nil, localURL: "https://evil.example/v1") }
        // A bad address answers every request with an error rather than quietly using Haiku.
        let broken = make()
        XCTAssertFalse(broken is FallbackTowerModel)
        let exp = expectation(description: "unavailable")
        Task {
            do { _ = try await broken.complete(system: "", user: "", schema: "{}"); XCTFail("should throw") }
            catch { XCTAssertEqual(error as? TowerModelError, .unavailable) }
            exp.fulfill()
        }
        wait(for: [exp], timeout: 2)
        store.updateTower { $0 = .standard }
        XCTAssertNil(store.preferences.tower, "the standard choice is stored as never configured")
        XCTAssertTrue(make() is FallbackTowerModel)
    }
}
