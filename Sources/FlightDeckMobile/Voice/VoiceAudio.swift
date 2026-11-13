@preconcurrency import AVFoundation
import FleetKit
import Foundation
import MediaPlayer
@preconcurrency import Speech
import UIKit

// The hardware edge of voice mode. Nothing here is unit tested — it is AVFoundation, Speech and
// MediaPlayer calls with no logic of their own — so each piece is kept thin and stands behind
// a protocol `VoiceSession` is tested through.
//
// Callbacks that the system delivers off the main thread are built in `nonisolated` functions
// throughout: a closure written inside a `@MainActor` method inherits main-actor isolation,
// and Swift 6 traps when such a closure is called from another thread.

// MARK: - Audio session, idle timer, headset button

/// What voice mode holds while it is on, besides the speaker and the mic.
@MainActor protocol VoiceAudioControl: AnyObject {
    /// Activates the audio session, keeps the screen awake and takes the headset button.
    func begin(onHeadsetButton: @escaping () -> Void) throws
    /// Gives all of that back.
    func end()
}

@MainActor
final class SystemVoiceAudio: VoiceAudioControl {
    /// How long `end` waits before deactivating the session, so the off earcon (under 400 ms)
    /// is heard instead of being cut by the deactivation.
    static let deactivateDelay: Duration = .milliseconds(450)

    private var onHeadsetButton: (() -> Void)?
    private var targets: [(MPRemoteCommand, Any)] = []
    /// Bumped by every `begin`, so a deferred deactivation from an earlier `end` cannot tear
    /// down a session that was turned on again inside the delay.
    private var generation = 0

    func begin(onHeadsetButton: @escaping () -> Void) throws {
        generation += 1
        let session = AVAudioSession.sharedInstance()
        // `.default`, not `.voiceChat`. `.voiceChat`'s voice processing (echo cancellation)
        // holds the loudspeaker at call volume, which is too quiet to hear across a room even at
        // full volume. Echo cancellation is not needed: the mic is never open while the phone
        // speaks. A press cuts speech before the mic opens, the follow-up window opens only after
        // a line finishes, and announcements wait while the mic is open. `.allowBluetoothHFP` is
        // the iOS 26 SDK's name for `.allowBluetooth`, available back to iOS 1: the headset mic
        // is HFP.
        try session.setCategory(.playAndRecord, mode: .default, options: [.allowBluetoothHFP, .defaultToSpeaker])
        try session.setActive(true)
        UIApplication.shared.isIdleTimerDisabled = true

        self.onHeadsetButton = onHeadsetButton
        let center = MPRemoteCommandCenter.shared()
        for command in [center.togglePlayPauseCommand, center.playCommand, center.pauseCommand] {
            command.isEnabled = true
            targets.append((command, command.addTarget(handler: Self.press(self))))
        }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = [MPMediaItemPropertyTitle: "Flight Deck voice"]
    }

    /// Runs just before the deferred deactivation: the app stops the earcon engine here. A
    /// running `AVAudioEngine` keeps output I/O open, and `setActive(false)` then fails
    /// (silently, behind `try?`), so other apps' audio never resumes and the record
    /// session outlives voice mode. After the delay, so the off earcon still finishes.
    var beforeDeactivate: (() -> Void)?

    func end() {
        UIApplication.shared.isIdleTimerDisabled = false
        // Disabled as well as untargeted: an enabled command with no target still tells the
        // system this app takes the headset button, and the session cannot be let go cleanly.
        for (command, target) in targets {
            command.removeTarget(target)
            command.isEnabled = false
        }
        targets = []
        onHeadsetButton = nil
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil

        let mine = generation
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: Self.deactivateDelay)
            guard let self, self.generation == mine else { return }
            self.beforeDeactivate?()
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        }
    }

    private nonisolated static func press(
        _ audio: SystemVoiceAudio
    ) -> (MPRemoteCommandEvent) -> MPRemoteCommandHandlerStatus {
        { [weak audio] _ in
            Task { @MainActor [audio] in audio?.onHeadsetButton?() }
            return .success
        }
    }
}

// MARK: - Permissions

@MainActor protocol VoicePermissions: AnyObject {
    func requestMicrophone() async -> Bool
    func requestSpeechRecognition() async -> Bool
    /// Whether this iPhone can recognise speech on device for the current language. Voice mode
    /// recognises on device only (§4.5), and many languages have no on-device model.
    func onDeviceRecognitionAvailable() async -> Bool
}

@MainActor
final class SystemVoicePermissions: VoicePermissions {
    /// The same instance the listener factory reads, so the on-device answer is about the
    /// listener that will actually run.
    private let listeners: ListenerChoice

    init(listeners: ListenerChoice) { self.listeners = listeners }

    func requestMicrophone() async -> Bool {
        await AVAudioApplication.requestRecordPermission()
    }

    func requestSpeechRecognition() async -> Bool {
        await Self.speechAuthorized()
    }

    func onDeviceRecognitionAvailable() async -> Bool {
        await listeners.refresh()
    }

    private nonisolated static func speechAuthorized() async -> Bool {
        await withCheckedContinuation { continuation in
            SFSpeechRecognizer.requestAuthorization { status in
                continuation.resume(returning: status == .authorized)
            }
        }
    }
}

// MARK: - Speaker

/// `AVSpeechSynthesizer` for lines and a synthesized tone for earcons, on the one audio session.
@MainActor
final class SystemSpeaker: NSObject, Speaker {
    private let settings: VoiceSettings
    private let synthesizer = AVSpeechSynthesizer()
    private let earcons = EarconPlayer()
    private let relay = SpeechRelay()
    private var pending: [ObjectIdentifier: () -> Void] = [:]
    /// When the last earcon stops sounding. A line spoken right after waits for it, so the tone
    /// comes before the words instead of under them.
    private var earconUntil = Date.distantPast

    init(settings: VoiceSettings) {
        self.settings = settings
        super.init()
        relay.onDone = { [weak self] id in self?.pending.removeValue(forKey: id)?() }
        synthesizer.delegate = relay
    }

    func speak(_ text: String, done: @escaping () -> Void) {
        let utterance = AVSpeechUtterance(string: text)
        utterance.rate = settings.rate
        utterance.voice = settings.voiceIdentifier.flatMap(AVSpeechSynthesisVoice.init(identifier:))
            ?? AVSpeechSynthesisVoice(language: AVSpeechSynthesisVoice.currentLanguageCode())
        utterance.preUtteranceDelay = max(0, earconUntil.timeIntervalSinceNow)
        pending[ObjectIdentifier(utterance)] = done
        synthesizer.speak(utterance)
    }

    func stopNow() {
        synthesizer.stopSpeaking(at: .immediate)
        earcons.stop()
    }

    func play(_ e: Earcon) {
        earconUntil = Date().addingTimeInterval(earcons.play(e))
    }

    /// Stops the earcon engine before the audio session is deactivated. See
    /// `SystemVoiceAudio.beforeDeactivate`. The next earcon starts it again.
    func releaseOutput() {
        earcons.shutDown()
    }
}

/// The synthesizer's delegate. Its callbacks arrive on a synthesizer queue, so they carry only
/// the utterance's identity (Sendable) across to the main actor.
private final class SpeechRelay: NSObject, AVSpeechSynthesizerDelegate, @unchecked Sendable {
    /// Set once, before the synthesizer has anything to report, and only read after.
    @MainActor var onDone: ((ObjectIdentifier) -> Void)?

    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        report(ObjectIdentifier(utterance))
    }

    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        report(ObjectIdentifier(utterance))
    }

    private func report(_ id: ObjectIdentifier) {
        Task { @MainActor in self.onDone?(id) }
    }
}

// MARK: - Earcons

/// Earcons are synthesized at runtime, not shipped as assets: short sine tones, each under
/// 400 ms, with a few milliseconds of fade at each edge so they do not click. The shapes follow
/// the spec's names: needs-you rises, failed is low and broken, done is one soft note, and the
/// listen tones are a quick rise (open) and fall (close).
@MainActor
final class EarconPlayer {
    private static let sampleRate = 44_100.0
    private let engine = AVAudioEngine()
    private let player = AVAudioPlayerNode()
    private let format = AVAudioFormat(standardFormatWithSampleRate: EarconPlayer.sampleRate, channels: 1)!
    private var buffers: [Earcon: AVAudioPCMBuffer] = [:]

    init() {
        engine.attach(player)
        engine.connect(player, to: engine.mainMixerNode, format: format)
    }

    /// Plays `e` and returns how long it lasts.
    @discardableResult
    func play(_ e: Earcon) -> TimeInterval {
        let buffer = buffers[e] ?? Self.render(Self.notes(e), format: format)
        buffers[e] = buffer
        if !engine.isRunning {
            engine.prepare()
            guard (try? engine.start()) != nil else { return 0 }
        }
        player.scheduleBuffer(buffer, at: nil, options: .interrupts)
        if !player.isPlaying { player.play() }
        return Double(buffer.frameLength) / Self.sampleRate
    }

    func stop() { player.stop() }

    /// Stops the player and the engine, which closes output I/O. `play` restarts the engine.
    func shutDown() {
        player.stop()
        engine.stop()
    }

    /// (frequency in Hz, or 0 for a rest; seconds; gain)
    private static func notes(_ e: Earcon) -> [(Double, Double, Float)] {
        switch e {
        case .needsYou: [(660, 0.12, 0.3), (880, 0.16, 0.3)]
        case .failed: [(220, 0.11, 0.35), (0, 0.05, 0), (185, 0.16, 0.35)]
        case .done: [(784, 0.18, 0.18)]
        case .listenStart: [(880, 0.07, 0.22), (1175, 0.09, 0.22)]
        case .listenEnd: [(1175, 0.07, 0.22), (880, 0.09, 0.22)]
        }
    }

    private static func render(_ notes: [(Double, Double, Float)], format: AVAudioFormat) -> AVAudioPCMBuffer {
        let total = notes.reduce(0) { $0 + Int($1.1 * sampleRate) }
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(total))!
        buffer.frameLength = AVAudioFrameCount(total)
        let samples = buffer.floatChannelData![0]
        let fade = Int(0.006 * sampleRate)
        var offset = 0
        for (frequency, seconds, gain) in notes {
            let count = Int(seconds * sampleRate)
            for i in 0..<count {
                let edge = Float(min(i, count - 1 - i, fade)) / Float(fade)
                let phase = 2 * Double.pi * frequency * Double(i) / sampleRate
                samples[offset + i] = frequency == 0 ? 0 : Float(sin(phase)) * gain * min(1, edge)
            }
            offset += count
        }
        return buffer
    }
}
