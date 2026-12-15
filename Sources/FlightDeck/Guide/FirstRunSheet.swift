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
///
/// The picture is decoration: `WelcomeScene` follows the answer being pointed at, and the words on
/// each key say what it does. No answer is preselected, so a stray Return cannot choose one.
struct FirstRunSheet: View {
    let onAnswer: (GuideMode) -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hovered: GuideMode?
    /// Moved by the arrow keys. Hover wins while the pointer is on a key.
    @State private var stepped: GuideMode?
    @State private var chosen: GuideMode?
    @State private var takeoff = 0.0
    @FocusState private var focused: Bool

    /// How long the plane takes to leave. Short: the person has answered and wants to start.
    static let departure = 1.15
    static let size = CGSize(width: 820, height: 580)

    init(pointingAt mode: GuideMode? = nil, takeoff: Double = 0, onAnswer: @escaping (GuideMode) -> Void) {
        self.onAnswer = onAnswer
        _stepped = State(initialValue: mode)
        _takeoff = State(initialValue: takeoff)
    }

    private var pointedAt: GuideMode? { chosen ?? hovered ?? stepped }

    var body: some View {
        VStack(spacing: 0) {
            TimelineView(.animation(minimumInterval: 1 / 30, paused: reduceMotion)) { timeline in
                WelcomeScene(sky: Self.sky(for: pointedAt), takeoff: takeoff,
                             clock: reduceMotion ? 0 : timeline.date.timeIntervalSinceReferenceDate
                                 .truncatingRemainder(dividingBy: 3600))
            }
            .overlay(alignment: .top) { title }
            .clipped()
            console
        }
        .frame(width: Self.size.width, height: Self.size.height)
        .focusable()
        .focusEffectDisabled()
        .focused($focused)
        .onAppear { focused = true }
        .onKeyPress(.leftArrow) { step(-1) }
        .onKeyPress(.rightArrow) { step(1) }
        .onKeyPress(keys: [.return, .space]) { _ in
            guard let stepped else { return .ignored }
            choose(stepped)
            return .handled
        }
        .interactiveDismissDisabled()
    }

    private var title: some View {
        Text("Do you write code?")
            .font(.system(size: 50, weight: .black).width(.expanded))
            .tracking(-1.2)
            .foregroundStyle(.white)
            // A hard offset shadow, printed rather than blurred; it also keeps white readable on the day sky.
            .shadow(color: Color(red: 0.05, green: 0.06, blue: 0.25).opacity(0.75), radius: 0, x: 0, y: 3)
            .padding(.top, 40)
            .opacity(chosen == nil ? 1 : 0)
            .accessibilityAddTraits(.isHeader)
    }

    private var console: some View {
        VStack(spacing: 14) {
            HStack(spacing: 16) {
                ForEach(Self.answers, id: \.mode) { answer in
                    Button { choose(answer.mode) } label: { EmptyView() }
                        .buttonStyle(WelcomeKey(answer: answer, isLit: pointedAt == answer.mode, isDown: chosen == answer.mode))
                        .onHover { inside in
                            guard chosen == nil else { return }
                            withAnimation(sweep) {
                                if inside { hovered = answer.mode } else if hovered == answer.mode { hovered = nil }
                            }
                        }
                        .accessibilityLabel(answer.title)
                        .accessibilityHint(answer.detail)
                        .accessibilityIdentifier(answer.identifier)
                }
            }
            Text("You can change this later in Settings → Agents.")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(.white.opacity(0.62))
        }
        .padding(.horizontal, 26)
        .padding(.top, 24)
        .padding(.bottom, 16)
        .frame(maxWidth: .infinity)
        .background {
            LinearGradient(colors: [Color(red: 0.13, green: 0.15, blue: 0.24), Color(red: 0.07, green: 0.08, blue: 0.14)],
                           startPoint: .top, endPoint: .bottom)
                .overlay(alignment: .top) {
                    VStack(spacing: 0) {
                        Rectangle().fill(.black.opacity(0.55)).frame(height: 3)
                        Rectangle().fill(.white.opacity(0.16)).frame(height: 1.5)
                    }
                }
        }
    }

    private func step(_ by: Int) -> KeyPress.Result {
        guard chosen == nil else { return .handled }
        let modes = Self.answers.map(\.mode)
        let index = stepped.flatMap(modes.firstIndex(of:)).map { min(max($0 + by, 0), modes.count - 1) }
        hovered = nil
        withAnimation(sweep) { stepped = modes[index ?? (by > 0 ? 0 : modes.count - 1)] }
        return .handled
    }

    private var sweep: Animation? { reduceMotion ? nil : .easeInOut(duration: 0.45) }

    /// Answers once. The sheet closes when the plane has gone, so a second click on the way out
    /// must not answer again with another key.
    private func choose(_ mode: GuideMode) {
        guard chosen == nil else { return }
        withAnimation(sweep) { chosen = mode }
        NSHapticFeedbackManager.defaultPerformer.perform(.generic, performanceTime: .now)
        guard !reduceMotion else { return onAnswer(mode) }
        withAnimation(.easeIn(duration: Self.departure)) { takeoff = 1 }
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(Self.departure))
            onAnswer(mode)
        }
    }

    static func sky(for mode: GuideMode?) -> WelcomeScene.Sky {
        switch mode {
        case .developer: return .night
        case .guidedExplain: return .dawn
        case .guided: return .day
        case nil: return .resting
        }
    }

    struct Answer {
        let mode: GuideMode
        let title: String
        /// What the answer does, in the person's words.
        let detail: String
        let identifier: String
        let face: Color, side: Color, ink: Color
    }

    static let answers = [
        Answer(mode: .developer, title: "Yes", detail: "You fly. Flight Deck stays out of your way.",
               identifier: "first-run-yes", face: Color(red: 0.43, green: 0.39, blue: 0.98),
               side: Color(red: 0.23, green: 0.19, blue: 0.66), ink: .white),
        Answer(mode: .guidedExplain, title: "A little", detail: "Your agent flies, and explains as it goes.",
               identifier: "first-run-little", face: Color(red: 1, green: 0.60, blue: 0.24),
               side: Color(red: 0.74, green: 0.33, blue: 0.08), ink: Color(red: 0.23, green: 0.08, blue: 0.02)),
        Answer(mode: .guided, title: "No", detail: "Say what you want. Your agent builds it.",
               identifier: "first-run-no", face: Color(red: 0.22, green: 0.86, blue: 0.76),
               side: Color(red: 0.05, green: 0.52, blue: 0.47), ink: Color(red: 0.01, green: 0.17, blue: 0.18)),
    ]
}

/// One chunky console key: a face on a thick side, which the face sinks into when pressed.
private struct WelcomeKey: ButtonStyle {
    let answer: FirstRunSheet.Answer
    let isLit: Bool
    let isDown: Bool

    func makeBody(configuration: Configuration) -> some View {
        let down = configuration.isPressed || isDown
        let travel: CGFloat = down ? 8 : (isLit ? -2 : 0)
        let shape = RoundedRectangle(cornerRadius: 18, style: .continuous)
        ZStack(alignment: .top) {
            shape.fill(answer.side).frame(height: 98).offset(y: 10)
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text(answer.title).font(.system(size: 25, weight: .heavy).width(.expanded))
                    Spacer()
                    Circle()
                        .fill(isLit || down ? Color.white : answer.ink.opacity(0.22))
                        .frame(width: 11, height: 11)
                        .shadow(color: .white.opacity(isLit || down ? 0.9 : 0), radius: 5)
                }
                Text(answer.detail)
                    .font(.system(size: 13, weight: .semibold))
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
                    .opacity(0.88)
                Spacer(minLength: 0)
            }
            .foregroundStyle(answer.ink)
            .padding(.horizontal, 18)
            .padding(.top, 13)
            .frame(maxWidth: .infinity, minHeight: 98, maxHeight: 98, alignment: .topLeading)
            .background {
                shape.fill(answer.face)
                    .overlay(shape.strokeBorder(.white.opacity(isLit ? 0.85 : 0.28), lineWidth: isLit ? 2.5 : 1.5))
            }
            .offset(y: travel)
        }
        .frame(height: 108)
        .contentShape(Rectangle())
        .animation(.spring(response: 0.18, dampingFraction: 0.6), value: down)
        .animation(.spring(response: 0.25, dampingFraction: 0.65), value: isLit)
    }
}
