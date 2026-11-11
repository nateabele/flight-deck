import FleetKit
import MarkdownUI
import Network
import SwiftUI

@main
struct FlightDeckMobileApp: App {
    @State private var model: FleetModel
    /// Voice mode, one for the app and built on `model`. Nothing shows it yet; it is off until
    /// the voice UI turns it on, and `scenePhase` below ends it whenever the app leaves the
    /// foreground (spec §4.1, V1).
    @State private var voice: VoiceSession
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// Remembers whether the app was actually suspended. See `RedialOnReturn` — reading it off
    /// a single transition is the version that shipped and never fired.
    @State private var redial = RedialOnReturn()
    /// The foreground-network-switch counterpart to `redial` above: `RedialOnReturn` only ever
    /// sees `scenePhase`, so a Wi-Fi↔cellular change that happens without the app leaving the
    /// foreground is invisible to it. See `RedialOnPathChange`'s doc comment for the full case.
    @State private var pathWatcher = PathChangeWatcher()

    init() {
        let model = FleetModel(cache: PhoneCache(), drafts: DraftStore(), answerDrafts: AnswerDraftStore(),
                               intakeDrafts: DraftStore(directory: DraftStore.defaultIntakeDirectory()))
        let settings = VoiceSettings()
        _model = State(initialValue: model)
        _voice = State(initialValue: VoiceSession(
            fleet: model, settings: settings,
            makeListener: { SFSpeechListener() },
            speaker: SystemSpeaker(settings: settings)
        ))
    }

    var body: some Scene {
        WindowGroup {
            // A `Group`, not the bare `if`/`else`, so `onAppear` below has one stable view to
            // attach to rather than three — attaching it inside each branch would re-run it
            // every time `model.mac` flips PairingScreen to FleetListScreen, which is exactly
            // the moment `pathWatcher` should already be running, not (re)starting.
            Group {
                // A UI-test launch short-circuits the real app: the harness reproduces one
                // SwiftUI structure in isolation (see `UITestHarness`) and must never touch the
                // fleet, so it stands in front of pairing entirely. Present only when the launch
                // argument is set, which a shipping run never does.
                if let harness = UITestHarness.requested {
                    UITestHarness.view(for: harness)
                } else if model.mac == nil {
                    PairingScreen(model: model)
                } else {
                    FleetListScreen(model: model)
                }
            }
            .overlay(alignment: .top) {
                if let banner = model.flightControl.banners.first {
                    AttentionBanner(
                        banner: banner,
                        onOpen: {
                            model.flightControl.dismissBanner(banner.id)
                            openIntake(banner.id)
                        },
                        onDismiss: { model.flightControl.dismissBanner(banner.id) }
                    )
                    // A fresh view per banner: the queue reuses this one otherwise, so a later
                    // banner would neither re-run the VoiceOver announcement nor the transition.
                    .id(banner.id)
                    .transition(reduceMotion ? .opacity : .move(edge: .top).combined(with: .opacity))
                }
            }
            .animation(.default, value: model.flightControl.banners.first?.id)
            // Every fenced block in every screen below, coloured as the Mac's terminal colours it.
            .markdownCodeSyntaxHighlighter(.claudeCode)
            // Started here, once, alongside the view it backs — `start()` is idempotent so a
            // second `onAppear` (the window regaining an already-appeared root, which SwiftUI
            // does not promise never to deliver) costs nothing beyond the guard check.
            .onAppear {
                ClaudeCodeHighlightEngine.shared.prewarm()
                MainStallWatch.start()
                pathWatcher.onRedial = {
                    guard model.mac != nil else { return }
                    model.reconnect()
                }
                pathWatcher.start()
            }
        }
        // **Redial on every return from the background.**
        //
        // iOS tears down an app's sockets when it suspends, and it does not tell the app: the
        // connector comes back believing it is connected to a socket that no longer exists, so
        // nothing retries, no backoff fires, and the fleet list sits there stale until the app
        // is force-quit. Force-quitting "fixing" it is the tell — that is the only path that
        // rebuilt the connector.
        //
        // Unconditional rather than gated on the connector's own state, precisely because that
        // state is what cannot be trusted here: it describes a socket iOS destroyed without
        // telling anyone. `reconnect()` is idempotent from the list's point of view — it
        // rebuilds the connector and re-runs discovery — so the cost of a redundant call is
        // one handshake, against a session that otherwise never comes back.
        //
        // Fed every transition, because the decision cannot be made from one of them: iOS
        // returns from the background through `.inactive`, so `.active` never arrives with
        // `.background` behind it. `RedialOnReturn` carries the whole argument, including the
        // banner case this still deliberately ignores.
        .onChange(of: scenePhase) { _, phase in
            voice.scenePhaseChanged(to: phase)
            // The last moment this process is sure to run: write what it holds, so the next
            // launch opens on it and resumes rather than re-downloading.
            if phase == .background { model.persistNow() }
            guard redial.phaseChanged(to: phase), model.mac != nil else { return }
            model.reconnect()
        }
    }

    /// A no-op when that intake is already on top: pushing it again stacks a duplicate screen.
    private func openIntake(_ id: UUID) {
        guard model.flightControl.onScreen != id else { return }
        model.path.append(IntakeRoute.intake(id))
    }
}
