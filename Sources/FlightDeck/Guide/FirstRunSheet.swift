import SwiftUI

/// The first-launch question "Do you write code?" and what answering it records.
enum FirstRun {
    /// Only a true first launch that has not answered yet. An upgrading user restored a
    /// `sessions.json`, so `launchedWithoutSessions` is false and they are never interrupted.
    static func shouldOffer(launchedWithoutSessions: Bool, answered: Bool) -> Bool {
        launchedWithoutSessions && !answered
    }

    /// Whether the sheet is up: `open` is the view's own flag (cleared once answered), and
    /// `suppressedUnderTest` is passed in so every combination can be tested under XCTest itself.
    static func shouldPresent(open: Bool, suppressedUnderTest: Bool,
                              launchedWithoutSessions: Bool, answered: Bool) -> Bool {
        open && !suppressedUnderTest && shouldOffer(launchedWithoutSessions: launchedWithoutSessions, answered: answered)
    }

    /// Under XCTest the app (or a hosted `RootView`) has no restored sessions either, and a modal
    /// sheet over that window would break every live test and the menu-bar gate.
    static var suppressedUnderTest: Bool {
        ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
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
