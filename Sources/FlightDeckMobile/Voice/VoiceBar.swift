import FleetKit
import SwiftUI

/// What the voice bar shows, worked out from the session, the commander and the fleet so the
/// rules are tested without rendering (spec §4.1, §4.3, §4.7).
///
/// **One line of text, chosen in a fixed order.** The bar has room for one sentence, and four
/// things want it: the words being heard, a readback waiting for "confirm", a command waiting
/// out its Undo, and the line being spoken. They are taken in that order. What is being heard
/// wins over everything, because it is the maintainer's own voice and the only proof the mic is
/// open. A readback wins over the spoken line, because the spoken line *is* the readback
/// ("… Say confirm."), and the bar restates the act without the instruction it shows as its own
/// hint.
///
/// **Colour for exceptions only** (mobile spec §3): accent while the mic is open, amber while a
/// readback waits on the maintainer, nothing otherwise. An Undo window is not coloured: it goes
/// on its own unless touched, and nothing about it needs him.
struct VoiceBarState: Equatable {
    enum Tone: Equatable {
        case neutral
        /// The mic is open.
        case live
        /// A readback waits for "confirm".
        case needsYou
    }

    /// Up while voice mode is on, and also while a refused start's reason is unread: the
    /// toggle stays off then, and the bar is where the reason is said. Never while the software
    /// keyboard is up (see `VoiceBar`).
    let isVisible: Bool
    let isOn: Bool
    let targetID: UUID?
    /// The target's short title, for the chip.
    let targetTitle: String?
    let transcript: String?
    let showsUndo: Bool
    /// Words have been heard on an open mic, and Clear would throw them away.
    let showsClear: Bool
    let confirmHint: String?
    let isListening: Bool
    let tone: Tone
    let error: String?

    static let confirmWord = "Say confirm"

    var targetLabel: String { targetTitle.map { "Talking to \($0)" } ?? "No session" }

    /// The visibility rule alone, so `VoiceBar` can decide without reading the fleet.
    static func isVisible(isOn: Bool, error: String?, keyboardVisible: Bool) -> Bool {
        (isOn || error != nil) && !keyboardVisible
    }

    @MainActor
    init(session: VoiceSession, commander: VoiceCommander?, sessions: [WireSession], keyboardVisible: Bool = false) {
        isOn = session.isOn
        error = session.lastError
        isVisible = Self.isVisible(isOn: session.isOn, error: session.lastError, keyboardVisible: keyboardVisible)
        let target = session.target.flatMap { id in sessions.first { $0.id == id } }
        targetID = target?.id
        targetTitle = target.map { SpokenText.shortTitle($0.title) }

        var heard: String?
        if case .listening(let partial) = session.phase {
            isListening = true
            let words = partial.trimmingCharacters(in: .whitespacesAndNewlines)
            heard = words.isEmpty ? nil : words
        } else {
            isListening = false
        }
        showsClear = heard != nil
        var spoken: String?
        if case .speaking(let line) = session.phase { spoken = line }

        switch commander?.pending {
        case .readback(let action, _)?:
            showsUndo = false
            // Heard words or the prompt, never both: run together they read "confirm Say confirm".
            confirmHint = heard == nil ? Self.confirmWord : nil
            tone = .needsYou
            let restated = targetTitle.map { "\(action) for \($0)." } ?? "\(action)."
            transcript = heard ?? restated
        case .undo(let text, _)?:
            showsUndo = true
            confirmHint = nil
            tone = isListening ? .live : .neutral
            transcript = heard ?? text
        case nil:
            showsUndo = false
            confirmHint = nil
            tone = isListening ? .live : .neutral
            transcript = heard ?? spoken
        }
    }
}

/// The voice bar: pinned at the bottom of every screen while voice mode is on (spec §4.1). The
/// target chip on top (a tap opens that session, §4.3), then the one line of text, then the mic
/// at the thumb.
///
/// **It reads the fleet itself** rather than being handed the session list, so only this view
/// re-renders on a fleet change; the app's root body, which builds it, stays independent of
/// the fleet. And it reads nothing while it is hidden.
///
/// **Gone while the software keyboard is up.** The timeline turns SwiftUI's keyboard avoidance
/// off and lifts its composer by hand, frame by frame through a drag-dismiss
/// (`KeyboardOverlapReader`). A bar riding SwiftUI's avoidance under it would sit still while
/// the composer tracked the finger, then snap. Typing and talking are not done at once, so the
/// bar steps aside instead of following. It goes on `keyboardWillShow`, before the keyboard
/// moves, and comes back on `keyboardDidHide`, after it has finished moving (not on
/// `WillHide`, when the keyboard safe area is still animating down). So the bar is never on
/// screen while the keyboard moves. Two notifications per show and hide, never per frame. The
/// bar also ignores the keyboard safe area, as a second guard against riding it.
struct VoiceBar: View {
    let voice: VoiceSession
    let commander: VoiceCommander?
    let fleet: any VoiceFleetPort
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var keyboardUp = false

    var body: some View {
        // A VStack, not a Group: an empty Group has no view to hang the observers on, and the
        // bar is empty exactly when they must keep listening.
        VStack(spacing: 0) {
            if VoiceBarState.isVisible(isOn: voice.isOn, error: voice.lastError, keyboardVisible: keyboardUp) {
                VoiceBarContent(
                    state: VoiceBarState(session: voice, commander: commander, sessions: fleet.voiceSessions,
                                         keyboardVisible: keyboardUp),
                    onOpenTarget: { voice.requestedOpen = voice.target },
                    onUndo: { commander?.undo() },
                    onClear: { voice.clearHeard() },
                    onDismissError: { voice.dismissError() },
                    onTap: { voice.tap() },
                    onPressBegan: { voice.pressBegan() },
                    onPressEnded: { voice.pressEnded() }
                )
                .ignoresSafeArea(.keyboard, edges: .bottom)
                .transition(reduceMotion ? .opacity : .move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(reduceMotion ? nil : .default, value: keyboardUp)
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillShowNotification)) { _ in
            keyboardUp = true
        }
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardDidHideNotification)) { _ in
            keyboardUp = false
        }
    }
}

/// The bar drawn from a `VoiceBarState` alone, so a render needs no live session.
struct VoiceBarContent: View {
    let state: VoiceBarState
    var onOpenTarget: () -> Void = {}
    var onUndo: () -> Void = {}
    var onClear: () -> Void = {}
    var onDismissError: () -> Void = {}
    var onTap: () -> Void = {}
    var onPressBegan: () -> Void = {}
    var onPressEnded: () -> Void = {}

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                // Off (a refused start), there is nothing to talk to: only the reason shows.
                if state.isOn { targetChip }
                Spacer(minLength: 0)
                if state.showsClear {
                    // Untinted, as Undo: the mic stays open, and nothing here needs him.
                    Button("Clear", action: onClear)
                        .buttonStyle(.bordered)
                        .tint(.primary)
                        .controlSize(.small)
                        .accessibilityHint("Discards what was heard and keeps listening")
                        .accessibilityIdentifier("voice-clear")
                }
                if state.showsUndo {
                    // Untinted: accent means live, and an Undo window is not (mobile spec §3).
                    Button("Undo", action: onUndo)
                        .buttonStyle(.bordered)
                        .tint(.primary)
                        .controlSize(.small)
                        .accessibilityIdentifier("voice-undo")
                }
                if !state.isOn {
                    Button(action: onDismissError) {
                        Image(systemName: "xmark")
                    }
                    .buttonStyle(.borderless)
                    .accessibilityLabel("Dismiss")
                }
            }
            if let error = state.error {
                Text(error)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            } else if state.transcript != nil || state.confirmHint != nil {
                line
            }
            if state.isOn {
                MicButton(isListening: state.isListening, onTap: onTap,
                          onPressBegan: onPressBegan, onPressEnded: onPressEnded)
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, 10)
        .padding(.bottom, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.bar)
        // The edge carries the tone: amber for a readback; a hairline otherwise, as the
        // system's own bars have.
        .overlay(alignment: .top) {
            Rectangle()
                .fill(state.tone == .needsYou ? AnyShapeStyle(Instrument.amber) : AnyShapeStyle(.separator))
                .frame(height: state.tone == .needsYou ? 2 : 0.5)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("voice-bar")
    }

    @ViewBuilder private var targetChip: some View {
        if let title = state.targetTitle {
            Button(action: onOpenTarget) {
                HStack(spacing: 4) {
                    Text("Talking to ").foregroundStyle(.secondary) + Text(title).italic()
                    Image(systemName: "chevron.right")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.tertiary)
                }
                .font(.subheadline)
                .lineLimit(1)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(state.targetLabel)
            .accessibilityHint("Opens the session")
            .accessibilityIdentifier("voice-target")
        } else {
            Text(state.targetLabel)
                .font(.subheadline)
                .foregroundStyle(.secondary)
        }
    }

    /// One run of text, the confirm hint flowing on after the restated act as the spoken
    /// readback does, rather than a column beside it that the act wraps around.
    private var line: some View {
        let words = Text(state.transcript ?? "")
            .foregroundColor(state.isListening ? .primary : .secondary)
        let hint = state.confirmHint.map {
            Text((state.transcript == nil ? "" : " ") + $0)
                .fontWeight(.semibold)
                .foregroundColor(Instrument.amber)
        }
        return (hint.map { words + $0 } ?? words)
            .font(.body)
            .lineLimit(3)
            .truncationMode(.head)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// The mic: one full-width control for both tap and hold (spec §4.5, §8 left to the builder).
///
/// **A press held past `holdThreshold` is push-to-talk; anything shorter is a tap.** One control
/// rather than two, because the thumb finds one place without looking, and the difference
/// between the two is something the hand already does. The hold starts at the threshold, not at
/// touch-down: starting at touch-down would open a hold-mode mic on every tap and then have to
/// turn it into a tap-mode one on release, and the two end on different rules (release against
/// a second tap). A tap acts on release, as any button does.
///
/// A gesture rather than a `Button`, which cannot tell a hold from a tap; VoiceOver gets it as
/// a button whose action is the tap.
struct MicButton: View {
    static let holdThreshold: Duration = .milliseconds(300)

    let isListening: Bool
    let onTap: () -> Void
    let onPressBegan: () -> Void
    let onPressEnded: () -> Void

    /// Down while a finger is on the control. A `@GestureState` because it is the one piece of
    /// gesture state SwiftUI resets on CANCELLATION as well as on release; `onEnded` is skipped
    /// when the system takes the touch (a swipe up from the home indicator, right under this
    /// control) or the view goes away mid-press. Its fall to false is what closes a hold that
    /// never saw a release, so a push-to-talk mic can never stay open with no finger on it.
    @GestureState private var isPressed = false
    /// A press is in progress: set by the first `onChanged`, cleared by whichever of `onEnded`
    /// or the `isPressed` reset comes first.
    @State private var pressStarted = false
    @State private var isHolding = false
    @State private var holdTimer: Task<Void, Never>?

    var body: some View {
        Label(isListening ? "Send" : "Talk", systemImage: isListening ? "waveform" : "mic.fill")
            .font(.headline)
            .frame(maxWidth: .infinity, minHeight: 50)
            .foregroundStyle(isListening ? Color.white : Color.primary)
            .background(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(isListening ? AnyShapeStyle(Color.accentColor) : AnyShapeStyle(.fill.tertiary))
            )
            .opacity(isPressed && !isListening ? 0.7 : 1)
            .contentShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            .gesture(
                DragGesture(minimumDistance: 0)
                    .updating($isPressed) { _, pressed, _ in pressed = true }
                    .onChanged { _ in pressDown() }
                    .onEnded { _ in finishPress(released: true) }
            )
            .onChange(of: isPressed) { _, pressed in
                if !pressed { finishPress(released: false) }
            }
            // Removed mid-press (voice turned off, the app left the foreground): no release
            // will ever come, so the hold is ended here.
            .onDisappear { finishPress(released: false) }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(isListening ? "Send" : "Talk")
            .accessibilityHint("Tap to talk, or hold and release")
            .accessibilityAddTraits(.isButton)
            .accessibilityAction { onTap() }
            .accessibilityIdentifier("voice-mic")
    }

    private func pressDown() {
        guard !pressStarted else { return }
        pressStarted = true
        holdTimer = Task { @MainActor in
            try? await Task.sleep(for: Self.holdThreshold)
            guard !Task.isCancelled, pressStarted else { return }
            isHolding = true
            onPressBegan()
        }
    }

    /// The press is over, by release or by cancellation, whichever arrives first; the second
    /// finds nothing to do. A hold is ended either way: on cancellation, ending it sends what
    /// was heard, the same as lifting the finger would have. A tap acts only on a real release,
    /// so a swipe that the system took does not open the mic.
    ///
    /// This relies on `onEnded` running before the `isPressed` reset reaches `onChange` on a
    /// normal release: the gesture's callbacks run as the touch is processed, and `onChange`
    /// only on the view update after it. Were it the other way round, a tap would be lost, but
    /// a hold would still close, which is the half that must never fail.
    private func finishPress(released: Bool) {
        holdTimer?.cancel()
        holdTimer = nil
        guard pressStarted else { return }
        pressStarted = false
        if isHolding {
            isHolding = false
            onPressEnded()
        } else if released {
            onTap()
        }
    }
}

/// The mic toggle for a toolbar (spec §4.1): voice mode on and off. Reads the app's
/// `VoiceSession` from the environment and draws nothing without one, so a screen built alone
/// (a test, a render) needs no voice mode.
struct VoiceToggle: View {
    @Environment(VoiceSession.self) private var voice: VoiceSession?

    var body: some View {
        if let voice {
            Button {
                if voice.isOn {
                    voice.turnOff()
                } else {
                    // A refusal leaves the mode off and its reason on the bar (`lastError`).
                    Task { _ = await voice.turnOn() }
                }
            } label: {
                Image(systemName: voice.isOn ? "mic.fill" : "mic")
            }
            .accessibilityLabel("Voice mode")
            .accessibilityValue(voice.isOn ? "On" : "Off")
            .accessibilityIdentifier("voice-toggle")
        }
    }
}

// MARK: - Placement

extension View {
    /// The voice bar, under everything this view shows, on the app's root so it stays put
    /// through pushes.
    ///
    /// **Stacked below, not inset or overlaid.** The bar first sat in a root `safeAreaInset`.
    /// A bottom inset outside a `NavigationStack` never reaches the lists inside it, so the bar
    /// covered the last rows of the Sessions list and they could not be scrolled clear
    /// (reported 2026-11-13). An inset applied per screen was no better: a list does not pick
    /// up an inset whose height changes after it has drawn, which is every time voice mode is
    /// turned on. In a `VStack` the stack's own frame ends at the bar's top, so every screen
    /// in it lays out above the bar with nothing to propagate (`VoiceBarInsetTests`). The bar
    /// is zero height while hidden, which leaves the stack exactly as it was.
    func withVoiceBar(voice: VoiceSession, commander: VoiceCommander?, fleet: any VoiceFleetPort) -> some View {
        VStack(spacing: 0) {
            self
            VoiceBar(voice: voice, commander: commander, fleet: fleet)
        }
    }
}
