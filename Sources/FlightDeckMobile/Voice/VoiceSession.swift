import FleetKit
import Foundation
import Observation
import SwiftUI

/// A pending timer from `VoiceScheduler`. Cancelling one that already fired does nothing.
@MainActor
final class VoiceTimer {
    private var onCancel: (() -> Void)?
    init(cancel: @escaping () -> Void) { onCancel = cancel }
    func cancel() {
        onCancel?()
        onCancel = nil
    }
}

/// Voice mode's clock: the follow-up, silence and flush timers all go through it, so
/// a test moves time by hand instead of waiting.
@MainActor
struct VoiceScheduler {
    var now: () -> Date
    var after: (_ seconds: TimeInterval, _ work: @escaping @MainActor () -> Void) -> VoiceTimer

    static var live: VoiceScheduler {
        VoiceScheduler(
            now: { Date() },
            after: { seconds, work in
                let task = Task { @MainActor in
                    try? await Task.sleep(for: .seconds(seconds))
                    guard !Task.isCancelled else { return }
                    work()
                }
                return VoiceTimer { task.cancel() }
            }
        )
    }
}

/// Voice mode: on/off, the audio session, listening, the target and announcements (spec §4.1-
/// §4.5, §6.1). One per app. What an utterance *means* is not decided here; `onUtterance` hands
/// the text to the commander (Task 10).
///
/// **Announcements only while on, and only from a baseline taken while on.** Turning on makes
/// the next snapshot a baseline, so a session that finished while voice mode was off is not
/// announced as if it just happened (§4.2 "No speech for … changes that happened while voice
/// mode was off"). The same baseline is retaken after a reconnect. While disconnected nothing
/// is ingested at all; losing the Mac is said once (§4.7).
///
/// **The voice turn tracker runs whether or not voice mode is on.** A turn ends when its tab
/// goes idle even if nobody is listening, so a later, unrelated turn on that tab is never read
/// out as a voice reply. `turnOn` does not reset it for the same reason.
///
/// **Listening modes.** Nothing guesses where a sentence ends. A tap, the headset button and
/// the follow-up window listen until the next tap (or headset press); a hold listens until
/// release. A pause mid-sentence never sends half of it. Only a listen that has heard nothing
/// at all closes by itself: a tap after `silenceTimeout`, a follow-up window after
/// `followUpSeconds`, each with the close tone. Once speech is heard, only the person ends it.
@MainActor @Observable
final class VoiceSession {
    enum Phase: Equatable {
        case idle
        case listening(partial: String)
        case speaking(String)
    }

    private enum ListenMode { case tap, hold, followUp }

    /// A tap that hears nothing at all closes the mic after this long.
    static let silenceTimeout: TimeInterval = 6
    static let flushInterval: TimeInterval = 0.5
    static let recognitionUnavailable = "Speech recognition isn't available on this iPhone for your language."

    private(set) var isOn = false
    private(set) var phase: Phase = .idle
    /// Why the last `turnOn`, or the last attempt to open the mic, failed, for the voice bar.
    /// Cleared by the next one that succeeds.
    private(set) var lastError: String?
    /// The session whose timeline, or a screen pushed from it, is on screen. Set through
    /// `screenAppeared`/`screenDisappeared` by `holdsVoiceFocus`.
    var focusedSession: UUID? { didSet { updateTarget() } }
    /// `focusedSession`, else the session last announced or read, whichever is still in the
    /// fleet (§4.3).
    private(set) var target: UUID?
    /// "Open it", or a tap on the target chip; the UI navigates and clears it.
    var requestedOpen: UUID?

    /// The commander's hook: one finished utterance, trimmed and non-empty.
    @ObservationIgnored var onUtterance: ((String) -> Void)?
    /// The commander's hook: voice mode just ended, so nothing it holds may fire later.
    @ObservationIgnored var onTurnOff: (() -> Void)?
    /// The commander's hook: a voice reply was read for `session`, and `rest` is what "read
    /// more" continues with (empty when it was read whole).
    @ObservationIgnored var onReplyRead: ((_ session: UUID, _ rest: [String]) -> Void)?
    /// A Claude reply at most this long is spoken whole; anything else gets its brief. See
    /// `speakReply`.
    static let wholeReplyWords = 80
    @ObservationIgnored let queue: SpeechQueue
    /// Which sessions are in a spoken turn. The commander records sent prompts and answers here.
    @ObservationIgnored var turns = VoiceTurnTracker()
    /// For the settings screen; read live, so a change takes effect on the next line.
    @ObservationIgnored let settings: VoiceSettings

    @ObservationIgnored private let fleet: VoiceFleetPort
    @ObservationIgnored private let makeListener: () -> SpeechListener
    @ObservationIgnored private let speaker: Speaker
    @ObservationIgnored private let audio: VoiceAudioControl
    @ObservationIgnored private let permissions: VoicePermissions
    @ObservationIgnored private let scheduler: VoiceScheduler

    /// What was spoken to each prompt this phone sent and the Mac has not yet typed or dropped,
    /// by token. `turns` cannot serve: it forgets after 60 s and `promptExpired` comes at 900.
    /// An entry goes when its prompt is typed, expired or refused by the Mac, and
    /// `spokenPromptLife` after it was spoken (a send that timed out may never hear from the Mac
    /// again), so the record cannot outgrow what is in flight.
    ///
    /// **Not when its session leaves the fleet.** A close and reopen restarts a session under the
    /// same id and the Mac keeps its queue, so the prompt can still expire after the gap.
    @ObservationIgnored private var spokenPrompts: [UUID: (session: UUID, text: String, at: Date)] = [:]
    /// Past the Mac's 900 s expiry, with room for a phone that was away.
    private static let spokenPromptLife: TimeInterval = 30 * 60
    /// Never-delivered lines that have not started playing, by prompt token: they came due while
    /// voice was off, or a tap, "stop" or a dropped link emptied the queue before their turn. Each
    /// `turnOn` queues them, and each leaves as it starts, so one cut part-way counts as heard
    /// and none is said twice. They are not queued again before the next `turnOn`.
    /// The line is resolved at expiry, so a session renamed or gone by the next `turnOn` is
    /// still named as it was then.
    @ObservationIgnored private var unheard: [(token: UUID, line: String)] = []

    @ObservationIgnored private var announcer = Announcer()
    @ObservationIgnored private var lastAnnounced: UUID?
    /// The next snapshot is read as a baseline: just turned on, or just reconnected.
    @ObservationIgnored private var needsBaseline = true
    @ObservationIgnored private var wasConnected = false
    @ObservationIgnored private var isStarting = false

    @ObservationIgnored private var listener: SpeechListener?
    @ObservationIgnored private var listenMode: ListenMode?
    @ObservationIgnored private var heardSpeech = false
    @ObservationIgnored private var giveUpTimer: VoiceTimer?
    @ObservationIgnored private var flushTimer: VoiceTimer?

    init(
        fleet: VoiceFleetPort,
        settings: VoiceSettings,
        makeListener: @escaping () -> SpeechListener,
        speaker: Speaker,
        audio: VoiceAudioControl = SystemVoiceAudio(),
        permissions: VoicePermissions,
        scheduler: VoiceScheduler = .live
    ) {
        self.fleet = fleet
        self.settings = settings
        self.makeListener = makeListener
        self.speaker = speaker
        self.audio = audio
        self.permissions = permissions
        self.scheduler = scheduler
        queue = SpeechQueue(speaker: speaker, settings: settings)

        queue.onSpeakingChanged = { [weak self] line in self?.speakingChanged(line) }
        queue.onIdleAfterPrompting = { [weak self] in self?.openFollowUp() }
        fleet.onSessionsChanged = { [weak self] previous, next in self?.sessionsChanged(previous, next) }
        fleet.onPromptTyped = { [weak self] session, token in self?.promptTyped(session, token) }
        fleet.onPromptExpired = { [weak self] session, token in self?.promptExpired(session, token) }
    }

    // MARK: On and off (§4.1)

    /// Asks for the mic and speech recognition, then starts. False, with `lastError` set, when
    /// either is refused or the audio session will not start.
    func turnOn() async -> Bool {
        // A second tap while the permission sheets are up must not start a second session.
        if isOn || isStarting { return isOn }
        isStarting = true
        defer { isStarting = false }
        guard await permissions.requestMicrophone() else {
            lastError = "Microphone access is off. Turn it on in Settings."
            return false
        }
        guard await permissions.requestSpeechRecognition() else {
            lastError = "Speech recognition is off. Turn it on in Settings."
            return false
        }
        guard await permissions.onDeviceRecognitionAvailable() else {
            lastError = Self.recognitionUnavailable
            return false
        }
        do {
            try audio.begin(onHeadsetButton: { [weak self] in self?.tap() })
        } catch {
            lastError = "Voice mode could not start the audio."
            return false
        }
        lastError = nil
        isOn = true
        announcer = Announcer(announceFinished: settings.announceFinished)
        needsBaseline = true
        wasConnected = fleet.isConnected
        scheduleFlush()
        // The queue is empty here (`turnOff` cut it), so nothing is queued twice.
        for (token, line) in unheard { sayNeverDelivered(line, token: token) }
        return true
    }

    /// Ending voice mode also drops any reason a mic failed to open while it was on: the voice
    /// bar stays up while `lastError` is set (it is how a refused `turnOn` is shown with the
    /// mode still off), and a reason about a session that is over would hold it there.
    func turnOff() {
        guard isOn else { return }
        lastError = nil
        isOn = false
        stopListening()
        queue.cut()
        queue.isHeld = false
        flushTimer?.cancel()
        flushTimer = nil
        phase = .idle
        if settings.earcons { speaker.play(.listenEnd) }
        audio.end()
        // After the cut, which ends a readback line and so may arm its window: the commander
        // drops that and any undo here. A "confirm" said after voice comes back on within the
        // 8 s must not fire an approve or interrupt from the session that ended.
        onTurnOff?()
    }

    /// The voice bar's dismiss on a refused start: the reason has been read.
    func dismissError() { lastError = nil }

    /// Voice mode ends whenever the app leaves the foreground, and does not come back on its own
    /// (V1, §4.1).
    func scenePhaseChanged(to phase: ScenePhase) {
        if phase != .active { turnOff() }
    }

    // MARK: Speaking (§4.5)

    /// Press-and-hold began: cut any speech and open the mic until `pressEnded`.
    func pressBegan() {
        guard isOn else { return }
        queue.cut()
        startListening(.hold)
    }

    func pressEnded() {
        guard listenMode == .hold else { return }
        finishListening()
    }

    /// A tap (or the headset button): while listening, send what was heard; otherwise cut any
    /// speech and listen until the next tap.
    func tap() {
        guard isOn else { return }
        if listener != nil {
            finishListening()
            return
        }
        queue.cut()
        startListening(.tap)
    }

    /// The bar's Clear: throw away what has been heard and keep listening, in the same mode,
    /// so the person can say it again (asked for 2026-12-09). Lines held for the mic stay held:
    /// the mic never closes in between. A listener that will not open again ends the listen
    /// as any failed start does.
    func clearHeard() {
        guard let mode = listenMode, let old = listener else { return }
        giveUpTimer?.cancel()
        giveUpTimer = nil
        old.cancel()
        listener = nil
        startListening(mode)
        if listener == nil { endListening() }
    }

    // MARK: Target (§4.3)

    /// How many screens on top belong to each session: its timeline, and the screens pushed
    /// from it (plan reader, item detail, cloud). See `screenAppeared`.
    @ObservationIgnored private var focusHolds: [UUID: Int] = [:]

    /// A screen that belongs to `id` came on top. Focus follows it (§4.3).
    ///
    /// **Counted, because a push fires the covered timeline's `onDisappear`.** Pushing the plan
    /// reader from a timeline is a disappear for the timeline and an appear for the reader,
    /// in either order. With a plain clear on disappear, the target fell back to an older
    /// announced session on the very screen where "approve" is most likely said. Each of a
    /// session's screens holds focus while it is on top; focus clears only when the last one
    /// goes, which is the timeline itself being popped or replaced. A transient clear is
    /// possible when the disappear comes first; the next appear restores it in the same
    /// update.
    func screenAppeared(for id: UUID) {
        focusHolds[id, default: 0] += 1
        focusedSession = id
    }

    /// A screen that belongs to `id` left the top. See `screenAppeared`.
    func screenDisappeared(for id: UUID) {
        guard let holds = focusHolds[id] else { return }
        focusHolds[id] = holds > 1 ? holds - 1 : nil
        if focusHolds[id] == nil, focusedSession == id { focusedSession = nil }
    }

    /// Makes `id` the session last announced or read.
    func setTarget(_ id: UUID?) {
        lastAnnounced = id
        updateTarget()
    }

    private func updateTarget() {
        let present = Set(fleet.voiceSessions.map(\.id))
        if let last = lastAnnounced, !present.contains(last) { lastAnnounced = nil }
        let next = [focusedSession, lastAnnounced].compactMap { $0 }.first { present.contains($0) }
        if target != next { target = next }
    }

    // MARK: Listening

    private func startListening(_ mode: ListenMode) {
        if listener != nil { stopListening() }
        let listener = makeListener()
        do {
            try listener.start(
                onPartial: { [weak self] partial in self?.heard(partial) },
                // Only the open listen's failure counts: one from a listener this session has
                // already finished or replaced is about a mic that is no longer open.
                onFailure: { [weak self, weak listener] _ in
                    guard let self, let listener, self.listener === listener else { return }
                    self.stopListening()
                    self.listenerFailed()
                }
            )
        } catch {
            listenerFailed()
            return
        }
        lastError = nil
        self.listener = listener
        listenMode = mode
        heardSpeech = false
        queue.isHeld = true
        phase = .listening(partial: "")
        switch mode {
        case .tap: giveUpTimer = scheduler.after(Self.silenceTimeout) { [weak self] in self?.giveUp() }
        case .followUp:
            giveUpTimer = scheduler.after(TimeInterval(settings.followUpSeconds)) { [weak self] in self?.giveUp() }
        case .hold: break
        }
    }

    /// A mic that would not open, or stopped working once open. Speech was already cut by the
    /// press. Silence now would read as "it did not hear the tap", so the failure is both heard
    /// and shown.
    private func listenerFailed() {
        phase = .idle
        lastError = Self.recognitionUnavailable
        if settings.earcons { speaker.play(.failed) }
    }

    private func heard(_ partial: String) {
        guard listener != nil else { return }
        phase = .listening(partial: partial)
        heardSpeech = heardSpeech || !partial.trimmingCharacters(in: .whitespaces).isEmpty
        // Speech was heard: the no-speech timeout is over, and from here only a tap, a headset
        // press or a release ends the listen.
        guard heardSpeech else { return }
        giveUpTimer?.cancel()
        giveUpTimer = nil
    }

    private func finishListening() {
        guard let listener else { return }
        let text = listener.finish().trimmingCharacters(in: .whitespacesAndNewlines)
        self.listener = nil
        endListening()
        if !text.isEmpty { onUtterance?(text) }
    }

    /// Nothing was said: close the mic with the close tone.
    private func giveUp() {
        guard listener != nil else { return }
        stopListening()
        if settings.earcons { speaker.play(.listenEnd) }
    }

    private func stopListening() {
        listener?.cancel()
        listener = nil
        endListening()
    }

    private func endListening() {
        listenMode = nil
        giveUpTimer?.cancel()
        giveUpTimer = nil
        if case .listening = phase { phase = .idle }
        queue.isHeld = false
    }

    /// The follow-up window (§4.5): after a reply or a prompt read-out, the mic opens on its
    /// own with the start tone.
    private func openFollowUp() {
        guard isOn, listener == nil, settings.followUpSeconds > 0 else { return }
        if settings.earcons { speaker.play(.listenStart) }
        startListening(.followUp)
    }

    private func speakingChanged(_ line: String?) {
        if let line {
            phase = .speaking(line)
        } else if case .speaking = phase {
            phase = .idle
        }
    }

    // MARK: Announcements (§4.2)

    /// The commander recorded a prompt it is about to send. See `spokenPrompts`.
    func noteSpokenPrompt(token: UUID, session: UUID, text: String) {
        let now = scheduler.now()
        spokenPrompts = spokenPrompts.filter { now.timeIntervalSince($0.value.at) < Self.spokenPromptLife }
        spokenPrompts[token] = (session, text, now)
    }

    /// The Mac itself refused the send, so it holds nothing that could expire.
    func forgetSpokenPrompt(token: UUID) { spokenPrompts[token] = nil }

    /// The Mac dropped a queued prompt unsent. Said only for one this phone spoke; a prompt typed
    /// on the screen has its own failed row, and one already typed was delivered after all.
    private func promptExpired(_ session: UUID, _ token: UUID) {
        guard let spoken = spokenPrompts.removeValue(forKey: token) else { return }
        guard let wire = fleet.voiceSessions.first(where: { $0.id == session }) else { return }
        let line = VoiceLines.neverDelivered(wire.title, text: spoken.text)
        unheard.append((token, line))
        if isOn { sayNeverDelivered(line, token: token) }
    }

    /// Queues one of `unheard`, which it leaves once it starts playing.
    private func sayNeverDelivered(_ line: String, token: UUID) {
        queue.enqueue(line, tier: 1, earcon: .failed, onStart: { [weak self] in
            self?.unheard.removeAll { $0.token == token }
        })
    }

    private func promptTyped(_ session: UUID, _ token: UUID) {
        spokenPrompts[token] = nil
        if turns.typed(token: token, at: scheduler.now()) == nil {
            turns.nonVoicePromptTyped(session: session)
        }
    }

    private func sessionsChanged(_ previous: [WireSession]?, _ next: [WireSession]) {
        updateTarget()
        if isOn { checkConnection() }

        if isOn, fleet.isConnected {
            let baseline = needsBaseline ? nil : previous
            needsBaseline = false
            let announcements = announcer.ingest(
                previous: baseline, next: next, voiceTurns: turns.active, now: scheduler.now()
            )
            deliver(announcements)
        }

        // After ingest, which needs to see the turn to call the reply a voice one.
        if let previous {
            let before = Dictionary(previous.map { ($0.id, $0.activity) }, uniquingKeysWith: { _, last in last })
            for session in next where session.activity == "idle" {
                if let old = before[session.id], old != "idle" { turns.sessionWentIdle(session.id) }
            }
        } else {
            // **A baseline has no transitions, so it ends turns by state.** A resync (or the
            // first snapshot after a reconnect) carries no `previous`, so a turn that finished
            // while the phone was away never went busy→idle here. Left open, the next desk
            // turn on that tab would be read out as this voice reply. Any tab not working any
            // more ends its turn: idle, gone, or with no agent process. A dialog (`waiting`) is
            // still the same turn.
            let now = Dictionary(next.map { ($0.id, $0.activity) }, uniquingKeysWith: { _, last in last })
            for id in turns.active {
                let activity = now[id] ?? nil
                if activity != "busy", activity != "waiting" { turns.sessionWentIdle(id) }
            }
        }
    }

    private func scheduleFlush() {
        flushTimer = scheduler.after(Self.flushInterval) { [weak self] in
            guard let self, isOn else { return }
            checkConnection()
            if fleet.isConnected { deliver(announcer.flush(now: scheduler.now())) }
            scheduleFlush()
        }
    }

    private func checkConnection() {
        let connected = fleet.isConnected
        defer { wasConnected = connected }
        if wasConnected, !connected {
            // Whatever was waiting to be said describes a fleet the phone can no longer see,
            // and the reconnect baseline would not withdraw it: drop it all, keep the line
            // already playing (a press cuts that), and say only that the Mac is gone.
            announcer = Announcer(announceFinished: settings.announceFinished)
            queue.dropWaiting()
            queue.enqueue(VoiceLines.lostMac, tier: 1, earcon: .failed)
        } else if !wasConnected, connected {
            needsBaseline = true
        }
    }

    private func deliver(_ announcements: [Announcement]) {
        for announcement in announcements { deliver(announcement) }
    }

    /// Output naming is how the maintainer learns what the target just became (§4.2), so every
    /// line that names one session makes it the target. A coalesced "three sessions finished"
    /// names none and leaves the target alone; a coalesced "two sessions need you" reads the
    /// first one's prompt, so the first one becomes the target.
    private func deliver(_ announcement: Announcement) {
        let sessions = Dictionary(fleet.voiceSessions.map { ($0.id, $0) }, uniquingKeysWith: { _, last in last })
        switch announcement {
        case .needsYou(let ids):
            let present = ids.compactMap { sessions[$0] }
            guard let first = present.first else { return }
            queue.enqueue(VoiceLines.needsYou(present.map(\.title)), tier: 1, earcon: .needsYou)
            if focusedSession == nil { setTarget(first.id) }
            if let target, let session = present.first(where: { $0.id == target }) {
                readOut(session)
            }
        case .stopped(let id, let label):
            guard let session = sessions[id] else { return }
            queue.enqueue(VoiceLines.stopped(session.title, label: label), tier: 2, earcon: .failed)
            if focusedSession == nil { setTarget(id) }
        case .finished(let ids):
            guard settings.announceFinished else { return }
            let present = ids.compactMap { sessions[$0] }
            guard !present.isEmpty else { return }
            queue.enqueue(VoiceLines.finished(present.map(\.title)), tier: 4, earcon: .done)
            if present.count == 1, focusedSession == nil { setTarget(present[0].id) }
        case .voiceReply(let id):
            guard let session = sessions[id] else { return }
            if focusedSession == nil { setTarget(id) }
            fleet.latestItems(for: id) { [weak self] result in
                guard let self, isOn else { return }
                let reply = (try? result.get()).flatMap(SpokenText.lastReply(in:)).map(SpokenText.clean) ?? ""
                guard !reply.isEmpty else {
                    return queue.enqueue(Self.repliedOnScreen(session.title), tier: 3, earcon: nil, opensFollowUp: true)
                }
                queue.enqueue(speakReply(reply, agent: session.agent, for: id), tier: 3, earcon: nil, opensFollowUp: true)
            }
        }
    }

    /// What a voice reply says aloud (§6.3), and what it leaves for "read more".
    ///
    /// **Whole only when it was shaped for the ear.** Only Claude reads the voice context, and
    /// a conditioned reply is one to three short sentences (§5.4), so a Claude reply of at most
    /// `wholeReplyWords` is spoken whole. Everything else was not conditioned, or ignored it:
    /// another agent, a prompt that waited past the freshness window, a marker that could not
    /// be written. Those get the brief and the offer, and the rest is handed to the commander
    /// so "read more" continues from where the brief stopped.
    private func speakReply(_ cleaned: String, agent: String, for id: UUID) -> String {
        if agent == "claude", SpokenText.wordCount(cleaned) <= Self.wholeReplyWords {
            onReplyRead?(id, [])
            return cleaned
        }
        let cut = SpokenText.briefAndRest(cleaned)
        onReplyRead?(id, cut.rest)
        return cut.rest.isEmpty ? cut.brief : cut.brief + " " + VoiceLines.readMoreOffer
    }

    /// Sessions whose "finished" line the flood cap swallowed since the last call, for the
    /// status digest's "And four more finished." Taking them resets the count, so a second
    /// "status" does not repeat it.
    func takeDroppedFinished() -> Int { announcer.takeDropped() }

    /// Speaks the prompt itself, in the fixed shapes of §4.4, and opens the follow-up window. A
    /// plan gate wins over a dialog: while a gate is open the dialog *is* the gate, and the
    /// snapshot carries it. A dialog may need a page fetched (a session nobody opened), so it is
    /// spoken when the fetch answers, if voice mode is still on and the session still waiting.
    /// Nothing is spoken for a sign-in, or when no dialog can be found. Internal so the
    /// commander reads a prompt in the same shapes ("next", and after "That question moved on").
    func readOut(_ session: WireSession) {
        if let gate = session.planGate {
            let line = VoiceLines.planReady(session.title, planTitle: SpokenText.planTitle(gate.plan))
            queue.enqueue(line, tier: 1, earcon: nil, opensFollowUp: true)
            return
        }
        fleet.fetchOpenPrompt(for: session.id) { [weak self] prompt in
            self?.speakFetched(prompt, for: session)
        }
    }

    /// Speaks a prompt `fetchOpenPrompt` already answered, so a caller that fetched it for its
    /// own reasons ("read it") does not fetch a second time. The checks are the ones a read-out
    /// needs when the answer lands late. False when nothing was said: a read-out nobody asked for
    /// may end there, but "read it" must answer some other way.
    @discardableResult
    func speakFetched(_ prompt: OpenPrompt?, for session: WireSession) -> Bool {
        // Connected as well: a fetch that answers after "Lost the Mac." describes a fleet
        // the phone can no longer see, and must not be the line after that one (§7).
        guard isOn, fleet.isConnected,
              fleet.voiceSessions.first(where: { $0.id == session.id })?.activity == "waiting"
        else { return false }
        let line: String? = switch prompt {
        case .permission(_, let tool, let summary)?:
            VoiceLines.permission(session.title, tool: tool, summary: summary)
        case .question(_, let questions)?:
            questions.first.map { VoiceLines.question($0, offerOther: session.acceptsTypedAnswers) }
        case .signIn?, nil:
            nil
        }
        guard let line else { return false }
        queue.enqueue(line, tier: 1, earcon: nil, opensFollowUp: true)
        return true
    }

    /// A voice reply with nothing to say aloud: all code, or the fetch failed.
    private static func repliedOnScreen(_ title: String) -> String {
        "\(SpokenText.shortTitle(title)) replied with code. It's on screen."
    }
}

/// Makes a screen hold voice focus on `session` while it is on top: a session's timeline and
/// every screen pushed from it. See `VoiceSession.screenAppeared`.
///
/// Each screen counts once, however often SwiftUI repeats `onAppear`: an unbalanced appear
/// would leave focus stuck on a session nobody is looking at.
private struct HoldsVoiceFocus: ViewModifier {
    let session: UUID
    @Environment(VoiceSession.self) private var voice: VoiceSession?
    @State private var holding = false

    func body(content: Content) -> some View {
        content
            .onAppear {
                guard !holding else { return }
                holding = true
                voice?.screenAppeared(for: session)
            }
            .onDisappear {
                guard holding else { return }
                holding = false
                voice?.screenDisappeared(for: session)
            }
    }
}

extension View {
    func holdsVoiceFocus(_ session: UUID) -> some View {
        modifier(HoldsVoiceFocus(session: session))
    }
}
