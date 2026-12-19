import FleetKit
import Foundation
@testable import FlightDeckMobile

/// Test doubles for voice mode's audio edge. Everything AVFoundation or Speech does is behind
/// these protocols, so the queue and session logic run with no audio at all.

@MainActor
final class FakeSpeaker: Speaker {
    private(set) var spoken: [String] = []
    private(set) var earcons: [Earcon] = []
    private(set) var stops = 0
    private var pending: [() -> Void] = []

    func speak(_ text: String, done: @escaping () -> Void) {
        spoken.append(text)
        pending.append(done)
    }

    /// Like `AVSpeechSynthesizer`, a stop still reports the cut line as done (`didCancel`), so
    /// the queue's own stale-callback guard is exercised rather than assumed.
    func stopNow() {
        stops += 1
        let cut = pending
        pending = []
        cut.forEach { $0() }
    }

    func play(_ e: Earcon) { earcons.append(e) }

    /// The line being spoken reaches its end.
    func finishCurrent() {
        guard !pending.isEmpty else { return }
        pending.removeFirst()()
    }
}

@MainActor
final class FakeListener: SpeechListener {
    private(set) var started = false
    private(set) var finished = false
    private(set) var cancelled = false
    private var onPartial: ((String) -> Void)?
    private var text = ""

    struct NoMic: Error {}
    /// Set to make `start` throw, as `SFSpeechListener` does with no on-device model or no input.
    var failsToStart = false

    private var onFailure: ((any Error) -> Void)?

    func start(onPartial: @escaping (String) -> Void, onFailure: @escaping (any Error) -> Void) throws {
        if failsToStart { throw NoMic() }
        started = true
        self.onPartial = onPartial
        self.onFailure = onFailure
    }

    /// A failure after `start` returned, as `AnalyzerListener` reports one from its analyzer.
    func fail() { onFailure?(NoMic()) }

    func say(_ partial: String) {
        text = partial
        onPartial?(partial)
    }

    func finish() -> String {
        finished = true
        return text
    }

    func cancel() { cancelled = true }
}

@MainActor
final class FakeVoiceAudio: VoiceAudioControl {
    private(set) var begins = 0
    private(set) var ends = 0
    private(set) var headsetButton: (() -> Void)?

    func begin(onHeadsetButton: @escaping () -> Void) throws {
        begins += 1
        headsetButton = onHeadsetButton
    }

    func end() {
        ends += 1
        headsetButton = nil
    }
}

@MainActor
final class FakePermissions: VoicePermissions {
    var microphone = true
    var speech = true
    var onDevice = true
    func requestMicrophone() async -> Bool { microphone }
    func requestSpeechRecognition() async -> Bool { speech }
    func onDeviceRecognitionAvailable() -> Bool { onDevice }
}

@MainActor
final class FakeFleetPort: VoiceFleetPort {
    var voiceSessions: [WireSession] = []
    var isConnected = true
    var onSessionsChanged: ((_ previous: [WireSession]?, _ next: [WireSession]) -> Void)?
    var onPromptTyped: ((_ session: UUID, _ token: UUID) -> Void)?
    var onPromptExpired: ((_ session: UUID, _ token: UUID) -> Void)?
    var items: [UUID: [TimelineItem]] = [:]
    var prompts: [UUID: OpenPrompt] = [:]

    /// Every `sendPrompt` and `answerPrompt` command, in order.
    private(set) var sentCommands: [FleetCommand] = []
    private(set) var interrupts: [UUID] = []
    /// What every send answers, at once. Nil holds each completion in `held` until `release`.
    var reply: Result<Void, FleetRequestError>? = .success(())
    private var held: [(Result<Void, FleetRequestError>) -> Void] = []

    func sendPrompt(_ command: FleetCommand, then completion: @escaping (Result<Void, FleetRequestError>) -> Void) {
        sentCommands.append(command)
        answer(completion)
    }

    func answerPrompt(_ command: FleetCommand, then completion: @escaping (Result<Void, FleetRequestError>) -> Void) {
        sentCommands.append(command)
        answer(completion)
    }

    func interrupt(_ id: UUID, then completion: @escaping (Result<Void, FleetRequestError>) -> Void) {
        interrupts.append(id)
        answer(completion)
    }

    private func answer(_ completion: @escaping (Result<Void, FleetRequestError>) -> Void) {
        if let reply { completion(reply) } else { held.append(completion) }
    }

    /// Answers every held send with `result`.
    func release(_ result: Result<Void, FleetRequestError>) {
        let waiting = held
        held = []
        waiting.forEach { $0(result) }
    }

    func latestItems(for session: UUID, then completion: @escaping (Result<[TimelineItem], FleetRequestError>) -> Void) {
        let answer: Result<[TimelineItem], FleetRequestError> = itemsFailure.map { .failure($0) } ?? .success(items[session] ?? [])
        guard holdsItemFetches else { return completion(answer) }
        heldItemFetches.append { completion(answer) }
    }

    /// Set to make every `latestItems` fail, as a dropped link or an unreadable transcript does.
    var itemsFailure: FleetRequestError?
    /// True holds every `latestItems` answer until `releaseItemFetches`, as a page fetch over
    /// the network would.
    var holdsItemFetches = false
    private var heldItemFetches: [() -> Void] = []

    func releaseItemFetches() {
        let waiting = heldItemFetches
        heldItemFetches = []
        waiting.forEach { $0() }
    }

    /// Dialogs of sessions with no live timeline model: only `fetchOpenPrompt` finds these.
    var unopenedPrompts: [UUID: OpenPrompt] = [:]

    func openPrompt(for session: UUID) -> OpenPrompt? { prompts[session] }

    /// True holds every `fetchOpenPrompt` answer until `releasePromptFetches`, as a page fetch
    /// over the network would.
    var holdsPromptFetches = false
    private var heldPromptFetches: [() -> Void] = []

    func fetchOpenPrompt(for session: UUID, then completion: @escaping (OpenPrompt?) -> Void) {
        guard holdsPromptFetches else { return completion(prompts[session] ?? unopenedPrompts[session]) }
        heldPromptFetches.append { [unowned self] in completion(prompts[session] ?? unopenedPrompts[session]) }
    }

    func releasePromptFetches() {
        let waiting = heldPromptFetches
        heldPromptFetches = []
        waiting.forEach { $0() }
    }

    /// Publishes `next` the way `FleetModel` does: the hook sees the old list, then the new one.
    func publish(_ next: [WireSession], baseline: Bool = false) {
        let previous = voiceSessions
        voiceSessions = next
        onSessionsChanged?(baseline ? nil : previous, next)
    }
}

/// A clock a test moves by hand. `advance` runs every timer that falls due, in time order,
/// with `now` set to the moment each one was due, so a repeating timer that re-arms itself
/// from its own callback fires the right number of times.
@MainActor
final class ManualClock {
    private(set) var now = Date(timeIntervalSince1970: 1_000_000)
    private var timers: [(id: Int, at: Date, work: @MainActor () -> Void)] = []
    private var nextID = 0

    var scheduler: VoiceScheduler {
        VoiceScheduler(
            now: { [unowned self] in now },
            after: { [unowned self] seconds, work in
                nextID += 1
                let id = nextID
                timers.append((id, now.addingTimeInterval(seconds), work))
                return VoiceTimer { [weak self] in self?.timers.removeAll { $0.id == id } }
            }
        )
    }

    func advance(_ seconds: TimeInterval) {
        let end = now.addingTimeInterval(seconds)
        while let next = timers.filter({ $0.at <= end }).min(by: { ($0.at, $0.id) < ($1.at, $1.id) }) {
            timers.removeAll { $0.id == next.id }
            now = next.at
            next.work()
        }
        now = end
    }
}

func isolatedVoiceSettings() -> VoiceSettings {
    VoiceSettings(defaults: UserDefaults(suiteName: "voice-tests-\(UUID().uuidString)")!)
}
