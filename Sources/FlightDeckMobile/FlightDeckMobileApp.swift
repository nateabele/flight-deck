import FleetKit
import MarkdownUI
import Network
import SwiftUI

@main
struct FlightDeckMobileApp: App {
    /// Answers the system's orientation question: portrait but on the plan view (`OrientationGate`).
    @UIApplicationDelegateAdaptor(OrientationAppDelegate.self) private var orientation
    @State private var model: FleetModel
    /// Voice mode, one for the app and built on `model`. Off until a toolbar's mic toggle turns
    /// it on; `scenePhase` below ends it whenever the app leaves the foreground (spec §4.1, V1).
    /// Handed down through the environment, so the toolbars and the timeline's focus reach it
    /// without every screen in between taking it as a parameter.
    @State private var voice: VoiceSession
    /// What an utterance does. It hooks itself onto `voice.onUtterance` when built, and must
    /// live as long as `voice`: without it, heard words go nowhere.
    @State private var commander: VoiceCommander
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
        // `SpeechAnalyzer` on iOS 26 when its model for the language is on the phone,
        // `SFSpeechListener` otherwise. Shared with the permissions so `turnOn`'s on-device
        // check is about the listener the factory will make.
        let listeners = ListenerChoice()
        let speaker = SystemSpeaker(settings: settings)
        let audio = SystemVoiceAudio()
        audio.beforeDeactivate = { [weak speaker] in speaker?.releaseOutput() }
        let voice = VoiceSession(
            fleet: model, settings: settings,
            makeListener: { listeners.makeListener() },
            speaker: speaker,
            audio: audio,
            permissions: SystemVoicePermissions(listeners: listeners)
        )
        _model = State(initialValue: model)
        _voice = State(initialValue: voice)
        _commander = State(initialValue: VoiceCommander(fleet: model, session: voice))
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
            // The voice bar (spec §4.1): on the root rather than on each screen, so it is at
            // the bottom of every screen the stack pushes and survives the push. Stacked
            // below the screens rather than inset, so each one lays out above it (see
            // `withVoiceBar`). The bar draws nothing while voice mode is off.
            .withVoiceBar(voice: voice, commander: commander, fleet: model)
            .animation(reduceMotion ? nil : .default, value: voice.isOn)
            .environment(voice)
            // "Open it", or a tap on the bar's target chip (§4.3, §4.6): pushed the way a
            // Sessions-list row pushes, by the tab id. No push when that timeline is already
            // the one on screen, which would stack a second copy of it.
            .onChange(of: voice.requestedOpen) { _, id in
                guard let id else { return }
                voice.requestedOpen = nil
                guard voice.focusedSession != id else { return }
                model.path.append(id)
            }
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
