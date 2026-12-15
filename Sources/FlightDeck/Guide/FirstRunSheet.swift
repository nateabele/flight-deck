import SwiftUI

/// The first-launch question "Do you write code?" and what answering it records.
enum FirstRun {
    /// Only a true first launch that has not answered yet. An upgrading user restored a
    /// `sessions.json`, so `launchedWithoutSessions` is false and they are never interrupted.
    ///
    /// Or a question that was left open (`PreferencesStore.firstRunPending`). The first tab is saved
    /// before anyone can answer, so when the app died under the sheet the next launch looked like an
    /// upgrade and never asked.
    ///
    /// `forced` is `-FlightDeckOfferFirstRun`: an answer already given does not count.
    static func shouldOffer(launchedWithoutSessions: Bool, pending: Bool, answered: Bool, forced: Bool = false) -> Bool {
        forced ? launchedWithoutSessions : (launchedWithoutSessions || pending) && !answered
    }

    /// Whether the sheet is up: `open` is the view's own flag (cleared once answered), and
    /// `suppressedUnderTest` is passed in so every combination can be tested under XCTest itself.
    /// `forced` has no default here: a caller that left it out would lose the launch argument silently.
    static func shouldPresent(open: Bool, suppressedUnderTest: Bool, launchedWithoutSessions: Bool,
                              pending: Bool, answered: Bool, forced: Bool) -> Bool {
        open && !suppressedUnderTest && shouldOffer(
            launchedWithoutSessions: launchedWithoutSessions, pending: pending, answered: answered, forced: forced)
    }

    /// Under XCTest the app (or a hosted `RootView`) has no restored sessions either, and a modal
    /// sheet over that window would break every live test and the menu-bar gate.
    static var suppressedUnderTest: Bool {
        suppressed(environment: ProcessInfo.processInfo.environment,
                   stateDirectory: UserDefaults.standard.string(forKey: "FlightDeckStateDir"),
                   forced: FlightDeckApp.offersFirstRun())
    }

    /// `-FlightDeckStateDir` counts as well. The UI tests that relaunch the app start it on an empty
    /// directory with no reset flag, which reads as a first launch, and XCTest's variable is set in
    /// the test runner and not in the app it drives.
    static func suppressed(environment: [String: String], stateDirectory: String?, forced: Bool = false) -> Bool {
        environment["XCTestConfigurationFilePath"] != nil || (stateDirectory?.isEmpty == false && !forced)
    }

    /// Notes that the question is on screen, so a launch after this one dies asks it again. Not when
    /// it was `forced`: the preferences are shared, and the installed app would ask its own user.
    @MainActor
    static func offered(in preferences: PreferencesStore, forced: Bool = false) {
        guard !forced, !preferences.firstRunAnswered, !preferences.firstRunPending else { return }
        preferences.firstRunAnswered = false
    }

    /// Records the answer and applies it to the tab already open behind the sheet.
    @MainActor
    static func answer(_ mode: GuideMode, in preferences: PreferencesStore, for store: SessionStore) {
        record(mode, in: preferences)
        if mode != .developer { store.guideFirstTab() }
    }

    /// Records the answer: sets guideMode and firstRunAnswered = true.
    @MainActor
    static func record(_ mode: GuideMode, in preferences: PreferencesStore) {
        preferences.guideMode = mode
        preferences.firstRunAnswered = true
    }
}

/// Asked once; answering is the only way out, so there is no close button.
struct FirstRunSheet: View {
    let onAnswer: (GuideMode) -> Void

    var body: some View {
        VStack(spacing: 16) {
            Text("Do you write code?")
                .font(.title2.bold())
            HStack(spacing: 10) {
                Button("Yes") { onAnswer(.developer) }
                    .accessibilityIdentifier("first-run-yes")
                Button("A little") { onAnswer(.guidedExplain) }
                    .accessibilityIdentifier("first-run-little")
                Button("No") { onAnswer(.guided) }
                    .accessibilityIdentifier("first-run-no")
            }
            .controlSize(.large)
            Text("You can change this later in Settings → Agents.")
                .font(.footnote)
                .foregroundStyle(.secondary)
        }
        .padding(28)
        .frame(minWidth: 380)
        .interactiveDismissDisabled()
    }
}
