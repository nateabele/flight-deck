import SwiftUI

/// Whether a project has opted into Flywheel coordination — the one predicate
/// `ProjectHeaderRow`'s context menu and `ProjectView`'s intake-vs-empty-state switch both
/// read, so the two can never disagree about which project shows which UI. Pure: takes the
/// settings record the caller already looked up rather than reaching into
/// `PreferencesStore`/`SessionStore` itself, so it is testable with neither in the loop.
enum FlywheelEnablement {
    static func isEnabled(_ settings: ProjectSettings?) -> Bool {
        settings?.flywheelEnabled == true
    }
}

/// The probe formula both "make this project flywheel" entry points resolve before deciding
/// which confirmation to raise: a project already carrying `.beads` gets "Enable…" (just the
/// hook install), a plain repo gets "Setup…" (bootstrap first). `cached` is whatever probe result
/// the caller already has in hand. Without one, the hooks read as not installed: reading them runs
/// git, and this is the main actor.
enum FlywheelEnableResolution {
    @MainActor
    static func status(for repo: URL, store: SessionStore, cached: FlywheelStatus?) -> FlywheelStatus {
        cached ?? store.flywheelSuggestion(for: repo) ?? FlywheelProjectProbe.withoutHooks(of: repo)
    }
}

/// The two confirmation dialogs behind every "make this project flywheel" action, shared so
/// the header's context menu item and the intake empty state's "Enable Flight Control…" button
/// run the literal same flow rather than two copies that could drift on wording or on which of
/// `enableFlywheel`/`setupFlywheel` a given repo actually needs. The caller decides which
/// binding to flip, based on `status.isFlywheelProject`.
struct FlywheelEnableDialogs: ViewModifier {
    let repo: Repo
    @ObservedObject var store: SessionStore
    let status: FlywheelStatus
    @Binding var showingEnableConfirmation: Bool
    @Binding var showingSetupConfirmation: Bool

    func body(content: Content) -> some View {
        content
            // Confirmation-gated: `enableFlywheel` writes git hooks, so the user sees exactly
            // what it is about to do before it runs.
            .confirmationDialog(
                "Enable Flight Control for \"\(repo.displayName)\"?",
                isPresented: $showingEnableConfirmation
            ) {
                Button("Enable") { Task { await store.enableFlywheel(for: repo.url) } }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text(setupStepsDescription)
            }
            // Same gating as above, for the plain-repo path: `setupFlywheel` additionally runs
            // `br agents --add`/`br init` before `enable`'s own steps, so the confirmation lists the
            // bootstrap alongside the install.
            .confirmationDialog(
                "Set Up Flight Control for \"\(repo.displayName)\"?",
                isPresented: $showingSetupConfirmation
            ) {
                Button("Setup") { Task { await store.setupFlywheel(for: repo.url) } }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text(Self.setUpText(status))
            }
    }

    /// What the confirmation dialog tells the user `enableFlywheel` is about to run — the
    /// same steps `FlywheelSetup.enable` will actually perform, since both consult the same
    /// `FlywheelStatus` shape.
    private var setupStepsDescription: String {
        guard !status.missing.isEmpty else {
            return "Setup is already complete; this only marks the project as Flight Control–enabled."
        }
        return "Will install: " + status.missing.joined(separator: ", ") + "."
    }

    /// What the confirmation dialog tells the user `setupFlywheel` is about to run: the
    /// bootstrap `FlywheelSetup.initialize` performs on a plain repo, ahead of the same
    /// guard/hook install `setupStepsDescription` lists. `status` must have the hooks, though the
    /// project has no tasks yet (`evenWithoutTasks`).
    nonisolated static func setUpText(_ status: FlywheelStatus) -> String {
        "Will initialize: task workspace, AGENTS.md."
            + (status.missing.isEmpty ? "" : " Will install: " + status.missing.joined(separator: ", ") + ".")
    }
}

extension View {
    func flywheelEnableConfirmations(
        repo: Repo, store: SessionStore, status: FlywheelStatus,
        showingEnableConfirmation: Binding<Bool>, showingSetupConfirmation: Binding<Bool>
    ) -> some View {
        modifier(FlywheelEnableDialogs(
            repo: repo, store: store, status: status,
            showingEnableConfirmation: showingEnableConfirmation,
            showingSetupConfirmation: showingSetupConfirmation
        ))
    }
}
