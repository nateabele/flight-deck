import XCTest
@testable import FlightDeck

/// `PluginReload` picks the claude tabs that need `/reload-plugins`. Probe P1 showed that a
/// running session never notices a skill added to its plugin, so a wrong answer here either
/// leaves a tab without the skill until it is relaunched, or types into every tab on every launch.
final class PluginReloadTests: XCTestCase {
    private var plugin: URL!
    private var defaults: UserDefaults!
    private var suite: String!

    override func setUpWithError() throws {
        plugin = FileManager.default.temporaryDirectory
            .appendingPathComponent("PluginReloadTests-\(UUID().uuidString)", isDirectory: true)
        try write("{}", to: ".claude-plugin/plugin.json")
        suite = "PluginReloadTests-\(UUID().uuidString)"
        defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: plugin)
        defaults.removePersistentDomain(forName: suite)
    }

    private func write(_ text: String, to path: String) throws {
        let url = plugin.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
    }

    // MARK: - Fingerprint

    func testFingerprintIsStableForUnchangedContent() throws {
        XCTAssertNotNil(PluginReload.fingerprint(of: plugin))
        XCTAssertEqual(PluginReload.fingerprint(of: plugin), PluginReload.fingerprint(of: plugin))
    }

    /// The P1 case exactly: a skill directory appears in a plugin that a session already loaded.
    func testFingerprintChangesWhenASkillIsAdded() throws {
        let before = PluginReload.fingerprint(of: plugin)
        try write("---\nname: delegate\n---\n", to: "skills/delegate/SKILL.md")
        XCTAssertNotEqual(PluginReload.fingerprint(of: plugin), before)
    }

    func testFingerprintChangesWhenBytesMoveBetweenFiles() throws {
        try write("ab", to: "a")
        try write("c", to: "b")
        let before = PluginReload.fingerprint(of: plugin)
        try write("a", to: "a")
        try write("bc", to: "b")
        XCTAssertNotEqual(PluginReload.fingerprint(of: plugin), before,
                          "unframed concatenation would hash both layouts to `abc`")
    }

    // MARK: - Changed since the last run

    func testFirstRunWithTheCheckCountsAsChanged() {
        XCTAssertTrue(PluginReload.pluginChanged(current: "v1", defaults: defaults),
                      "tabs adopted from a build that predates the check never had the skill")
    }

    func testSameFingerprintAsLastRunIsUnchanged() {
        _ = PluginReload.pluginChanged(current: "v1", defaults: defaults)
        XCTAssertFalse(PluginReload.pluginChanged(current: "v1", defaults: defaults))
    }

    func testNewFingerprintIsChangedOnceThenRecorded() {
        _ = PluginReload.pluginChanged(current: "v1", defaults: defaults)
        XCTAssertTrue(PluginReload.pluginChanged(current: "v2", defaults: defaults))
        XCTAssertFalse(PluginReload.pluginChanged(current: "v2", defaults: defaults))
    }

    func testUnreadablePluginNeverTriggersAReload() {
        XCTAssertFalse(PluginReload.pluginChanged(current: nil, defaults: defaults))
        XCTAssertNil(defaults.string(forKey: PluginReload.fingerprintDefaultsKey()),
                     "a nil must not overwrite the record, or the next good run reloads everything")
    }

    // MARK: - Which tabs

    /// Debug and Release share a defaults domain: launching one must not make the other read
    /// its own unchanged plugin as changed.
    func testEachBuildKeepsItsOwnFingerprint() {
        _ = PluginReload.pluginChanged(current: "release", defaults: defaults, debug: false)
        XCTAssertTrue(PluginReload.pluginChanged(current: "debug", defaults: defaults, debug: true))
        XCTAssertFalse(PluginReload.pluginChanged(current: "release", defaults: defaults, debug: false))
        XCTAssertEqual(defaults.string(forKey: "ClaudePluginFingerprint"), "release", "Release keeps the key it always had")
    }

    func testAdoptedTabsNeedAReloadOnlyWhenThePluginChanged() {
        let a = UUID(), b = UUID()
        XCTAssertEqual(PluginReload(adopted: [a, b], pluginChanged: true).stale, [a, b])
        XCTAssertTrue(PluginReload(adopted: [a, b], pluginChanged: false).stale.isEmpty)
    }

    /// The previous run's record only counts for tabs whose claude is still the same process.
    func testStillStaleCarriesOverOnlyForAdoptedTabs() {
        let kept = UUID(), relaunched = UUID(), done = UUID()
        let reload = PluginReload(adopted: [kept, done], pluginChanged: false, stillStale: [kept, relaunched])
        XCTAssertEqual(reload.stale, [kept])
    }

    func testATabLeavesOnlyWhenTheBoxReadsBackEmptyOrItIsForgotten() {
        let a = UUID(), b = UUID()
        var reload = PluginReload(adopted: [a, b], pluginChanged: true)
        reload.sent(a, at: Date())
        XCTAssertFalse(reload.needsReload(a), "not retyped while its box is unchecked")
        reload.checked(a, submitted: false)
        XCTAssertFalse(reload.needsReload(a), "a lost Return waits for the next activation")
        reload.activated()
        XCTAssertTrue(reload.needsReload(a))
        reload.sent(a, at: Date())
        reload.checked(a, submitted: true)
        reload.activated()
        XCTAssertFalse(reload.needsReload(a))
        reload.forget(b)
        XCTAssertEqual(reload.stale, [])
    }

    func testLeftoverStripsEveryLeadingCopyAndKeepsTheDraft() {
        XCTAssertEqual(PluginReload.leftover(in: "/reload-plugins"), "")
        XCTAssertEqual(PluginReload.leftover(in: "/reload-plugins/reload-plugins/reload-plugins"), "")
        XCTAssertEqual(PluginReload.leftover(in: "/reload-plugins /reload-pluginsfix it"), "fix it")
        XCTAssertNil(PluginReload.leftover(in: ""), "an empty box means it was submitted")
        XCTAssertNil(PluginReload.leftover(in: "fix it /reload-plugins"), "the user's own text")
    }

    // MARK: - The guide pack

    private func refreshGuidePack(to copy: URL) -> Bool {
        GuidePluginLocation.refreshAtStartup(source: plugin, destination: copy, defaults: defaults)
    }

    /// A release that changes only the guide pack used to leave `ClaudePlugin`'s fingerprint as it
    /// was, so no open guided tab was ever told.
    func testANewGuidePackIsCopiedAndReportedOnceAndOnlyWhereThereIsACopy() throws {
        let copy = plugin.appendingPathExtension("copy"), skill = copy.appendingPathComponent("SKILL.md")
        defer { try? FileManager.default.removeItem(at: copy) }
        try write("one", to: "SKILL.md")
        XCTAssertFalse(refreshGuidePack(to: copy))
        XCTAssertFalse(FileManager.default.fileExists(atPath: copy.path), "a developer gets no folder")

        try ClaudePluginLocation.materialize(from: plugin, to: copy)
        XCTAssertFalse(refreshGuidePack(to: copy), "the build that made the copy")
        try write("two", to: "SKILL.md")
        XCTAssertTrue(refreshGuidePack(to: copy))
        XCTAssertEqual(try String(contentsOf: skill, encoding: .utf8), "two")
        XCTAssertFalse(refreshGuidePack(to: copy))
        XCTAssertTrue(PluginReload.pluginChanged(current: "v1", defaults: defaults), "a record of its own")
    }

    @MainActor
    func testANewGuidePackMakesOnlyGuidedTabsStale() throws {
        let preferences = PreferencesStore(persistence: nil)
        let store = SessionStore(provider: nil, preferences: preferences)
        preferences.setProjectSettings("/w/guided", ProjectSettings(guided: true))
        let guided = store.newSession(in: URL(fileURLWithPath: "/w/guided")).id
        let plain = store.newSession(in: URL(fileURLWithPath: "/w/plain")).id
        let opened = store.newSession(in: URL(fileURLWithPath: "/w/guided")).id
        var saved: Set<UUID> = []
        store.armPluginReload(pluginChanged: false, guidePackChanged: true, adopted: [guided, plain]) { saved = $0 }
        XCTAssertEqual(saved, [guided], "not \(opened), which this run launched with the new pack")
        store.armPluginReload(pluginChanged: false, adopted: [guided, plain]) { saved = $0 }
        XCTAssertEqual(saved, [])
        store.armPluginReload(pluginChanged: true, adopted: [guided, plain]) { saved = $0 }
        XCTAssertEqual(saved, [guided, plain])
    }

    func testTheStaleRecordRoundTripsPerBuild() {
        let a = UUID()
        PluginReload.recordStale([a], in: defaults, debug: true)
        XCTAssertEqual(PluginReload.staleTabs(in: defaults, debug: true), [a])
        XCTAssertEqual(PluginReload.staleTabs(in: defaults, debug: false), [])
    }

    func testOnlyIdleBusyEdgesInsideTheWindowAreMasked() {
        let a = UUID(), other = UUID(), t0 = Date()
        var reload = PluginReload(adopted: [a], pluginChanged: true)
        reload.sent(a, at: t0)
        XCTAssertTrue(reload.masks(a, from: .idle, to: .busy, now: t0))
        XCTAssertTrue(reload.masks(a, from: .busy, to: .idle, now: t0))
        XCTAssertFalse(reload.masks(a, from: .busy, to: .waiting, now: t0), "a dialog wants the user")
        XCTAssertFalse(reload.masks(a, from: .busy, to: nil, now: t0), "an exit is not the blip")
        XCTAssertFalse(reload.masks(a, from: .busy, to: .idle,
                                    now: t0.addingTimeInterval(PluginReload.quietWindow)),
                       "a busy spell that outlives the window is real work")
        XCTAssertFalse(reload.masks(other, from: .busy, to: .idle, now: t0))
    }

    func testTheWindowClosesWhenTheBlipLandsOrSomethingElseHappens() {
        let landed = UUID(), dialog = UUID(), unseen = UUID(), t0 = Date()
        var reload = PluginReload(adopted: [landed, dialog, unseen], pluginChanged: true)
        for id in [landed, dialog, unseen] { reload.sent(id, at: t0) }
        reload.settle([
            StatusTransition(id: landed, old: SessionStatus(activity: .idle), new: SessionStatus(activity: .busy)),
            StatusTransition(id: dialog, old: SessionStatus(activity: .idle), new: SessionStatus(activity: .busy)),
        ], now: t0)
        XCTAssertEqual(Set(reload.quietUntil.keys), [landed, dialog, unseen], "busy is the blip under way")
        reload.settle([
            StatusTransition(id: landed, old: SessionStatus(activity: .busy), new: SessionStatus(activity: .idle)),
            StatusTransition(id: dialog, old: SessionStatus(activity: .busy), new: SessionStatus(activity: .waiting)),
        ], now: t0)
        XCTAssertEqual(Set(reload.quietUntil.keys), [unseen])
        reload.settle([], now: t0.addingTimeInterval(PluginReload.quietWindow))
        XCTAssertTrue(reload.quietUntil.isEmpty, "a blip no poll saw expires with its window")
    }

    func testCommandIsTheOneP1Verified() {
        XCTAssertEqual(PluginReload.command, "/reload-plugins")
    }
}
