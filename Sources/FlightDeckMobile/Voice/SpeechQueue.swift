import FleetKit
import Foundation

/// The phone's one voice: speech and earcons. `SystemSpeaker` is the real one; tests use a fake.
///
/// `speak`'s `done` is called once when the line ends, *including* when `stopNow` cut it
/// (`AVSpeechSynthesizer` reports a cancel through its delegate too). `SpeechQueue` ignores a
/// `done` for a line it no longer considers current, so a speaker need not be careful here.
@MainActor protocol Speaker: AnyObject {
    func speak(_ text: String, done: @escaping () -> Void)
    func stopNow()
    func play(_ e: Earcon)
}

/// One speaker for everything the phone says (spec §4.2 "One speaker", §6.1).
///
/// **Order.** Tier first, then arrival. A new line is inserted after every waiting line of
/// the same or a more urgent tier, so a tier-1 "needs you" jumps ahead of a waiting tier-4
/// "finished" but behind an earlier tier-1 line.
///
/// **Never cuts.** The line playing always finishes; only `cut()` (a press, or "stop") stops
/// it. A tier-1 event arriving mid-line plays next.
///
/// **History.** Each line is recorded when it *starts*, not when it ends, because the line a
/// press cut is exactly the one "say again" is asked for. A replay is not recorded again.
///
/// **Held.** `isHeld` keeps the queue from starting its next line while the mic is open:
/// announcements arriving while the maintainer talks wait for him to finish instead of
/// talking over him. The current line is never affected; a press cuts it first anyway.
@MainActor
final class SpeechQueue {
    static let historyLimit = 10

    private struct Line {
        let text: String
        let tier: Int
        let earcon: Earcon?
        let opensFollowUp: Bool
        let record: Bool
        /// Runs when the line starts playing; never for one cut or dropped while it waited.
        var onStart: (() -> Void)? = nil
        /// Runs once when the line is over: spoken to the end, cut, or dropped unplayed.
        var onEnd: (() -> Void)? = nil
    }

    private let speaker: Speaker
    private let settings: VoiceSettings
    private var waiting: [Line] = []
    private var current: Line?
    /// Bumped on every start and cut, so a `done` from a line that was cut is recognised as
    /// stale and does not start the next one.
    private var generation = 0

    /// The last lines spoken, oldest first.
    private(set) var history: [String] = []
    /// A line marked `opensFollowUp` finished and nothing is waiting after it: the moment the
    /// follow-up window opens (spec §4.5).
    var onIdleAfterPrompting: (() -> Void)?
    /// The line now playing, or nil when the queue goes quiet. For the voice bar.
    var onSpeakingChanged: ((String?) -> Void)?

    var isSpeaking: Bool { current != nil }

    var isHeld = false {
        didSet { if !isHeld { startNextIfIdle() } }
    }

    init(speaker: Speaker, settings: VoiceSettings) {
        self.speaker = speaker
        self.settings = settings
    }

    /// `onEnd` runs once the line is over however it ends: spoken through, cut by a press, or
    /// dropped before it played. A readback starts its window there (see `VoiceCommander`).
    /// `onStart` runs when it starts playing, so a caller can tell a line that was heard, if only
    /// in part, from one that never was (see `VoiceSession.unheard`).
    func enqueue(
        _ line: String, tier: Int, earcon: Earcon?, opensFollowUp: Bool = false,
        onStart: (() -> Void)? = nil, onEnd: (() -> Void)? = nil
    ) {
        insert(Line(text: line, tier: tier, earcon: earcon, opensFollowUp: opensFollowUp, record: true,
                    onStart: onStart, onEnd: onEnd))
    }

    /// A press or "stop": silence now, and nothing waiting survives it.
    func cut() {
        let ended = ([current] + waiting).compactMap { $0?.onEnd }
        waiting = []
        generation += 1
        let wasSpeaking = current != nil
        current = nil
        speaker.stopNow()
        if wasSpeaking { onSpeakingChanged?(nil) }
        ended.forEach { $0() }
    }

    /// Forgets every line still waiting; the one playing finishes.
    func dropWaiting() {
        let ended = waiting.compactMap(\.onEnd)
        waiting = []
        ended.forEach { $0() }
    }

    /// Replays the last line, ahead of anything waiting, without its earcon.
    func sayAgain() {
        guard let last = history.last else { return }
        insert(Line(text: last, tier: 0, earcon: nil, opensFollowUp: false, record: false))
    }

    // MARK: Private

    private func insert(_ line: Line) {
        let index = waiting.firstIndex { $0.tier > line.tier } ?? waiting.endIndex
        waiting.insert(line, at: index)
        startNextIfIdle()
    }

    private func startNextIfIdle() {
        guard current == nil, !isHeld, !waiting.isEmpty else { return }
        let line = waiting.removeFirst()
        current = line
        generation += 1
        let mine = generation
        if line.record {
            history.append(line.text)
            if history.count > Self.historyLimit { history.removeFirst(history.count - Self.historyLimit) }
        }
        line.onStart?()
        if let earcon = line.earcon, settings.earcons { speaker.play(earcon) }
        onSpeakingChanged?(line.text)
        speaker.speak(line.text) { [weak self] in self?.finished(mine) }
    }

    private func finished(_ generation: Int) {
        guard generation == self.generation, let line = current else { return }
        current = nil
        line.onEnd?()
        if waiting.isEmpty || isHeld {
            onSpeakingChanged?(nil)
        }
        if line.opensFollowUp, waiting.isEmpty {
            onIdleAfterPrompting?()
        }
        startNextIfIdle()
    }
}
