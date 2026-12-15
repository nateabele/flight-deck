import XCTest
@testable import FlightDeck

@MainActor
final class GuidePreferencesTests: XCTestCase {
    private final class MemoryPersistence: PreferencesPersisting {
        var stored: Preferences?
        func load() -> Preferences? { stored }
        func save(_ preferences: Preferences) { stored = preferences }
    }

    private func makeStore() -> PreferencesStore {
        PreferencesStore(persistence: MemoryPersistence())
    }

    /// `load()` decodes with `try?`, so a blob that stops decoding resets every preference.
    /// Built by encoding a real `Preferences` and deleting the key, so the fixture cannot drift.
    func testAnOldBlobDecodesAsDeveloper() throws {
        var object = try XCTUnwrap(
            JSONSerialization.jsonObject(
                with: try JSONEncoder().encode(Preferences(guide: GuidePreferences(mode: .guided)))
            ) as? [String: Any]
        )
        object.removeValue(forKey: "guide")
        let legacy = try JSONSerialization.data(withJSONObject: object)

        let persistence = MemoryPersistence()
        persistence.stored = try JSONDecoder().decode(Preferences.self, from: legacy)
        let store = PreferencesStore(persistence: persistence)

        XCTAssertNil(store.preferences.guide)
        XCTAssertEqual(store.guideMode, .developer)
        XCTAssertFalse(store.firstRunAnswered)
        XCTAssertFalse(store.isGuided(project: "/p"))
    }

    func testTheProjectOverrideWins() {
        let store = makeStore()
        store.guideMode = .guided
        store.setProjectSettings("/p", ProjectSettings(guided: false))
        XCTAssertFalse(store.isGuided(project: "/p"))
        XCTAssertTrue(store.isGuided(project: "/q"))

        // And the other direction: a developer opting one project in.
        store.guideMode = .developer
        store.setProjectSettings("/p", ProjectSettings(guided: true))
        XCTAssertTrue(store.isGuided(project: "/p"))
        XCTAssertFalse(store.isGuided(project: "/q"))
    }

    func testGuidedProjectSettingsAreNotEmpty() throws {
        for value in [true, false] {
            let settings = ProjectSettings(guided: value)
            XCTAssertFalse(settings.isEmpty)
            let back = try JSONDecoder().decode(ProjectSettings.self, from: JSONEncoder().encode(settings))
            XCTAssertEqual(back, settings)
            XCTAssertEqual(back.guided, value)
        }
        XCTAssertTrue(ProjectSettings().isEmpty)
    }

    func testExplainMoreNeedsGuidedExplain() {
        let store = makeStore()
        store.guideMode = .guided
        XCTAssertFalse(store.explainsMore(project: "/p"))
        store.guideMode = .guidedExplain
        XCTAssertTrue(store.explainsMore(project: "/p"))
        store.setProjectSettings("/p", ProjectSettings(guided: false))
        XCTAssertFalse(store.explainsMore(project: "/p"))
        store.guideMode = .developer
        store.setProjectSettings("/p", ProjectSettings(guided: true))
        XCTAssertFalse(store.explainsMore(project: "/p"))
    }

    func testTheAnswerSurvivesARelaunch() {
        let persistence = MemoryPersistence()
        let store = PreferencesStore(persistence: persistence)
        store.guideMode = .guidedExplain
        store.firstRunAnswered = true
        let relaunched = PreferencesStore(persistence: persistence)
        XCTAssertEqual(relaunched.guideMode, .guidedExplain)
        XCTAssertTrue(relaunched.firstRunAnswered)
    }
}
