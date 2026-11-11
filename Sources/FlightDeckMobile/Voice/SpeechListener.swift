@preconcurrency import AVFoundation
import Foundation
@preconcurrency import Speech

/// The mic, as text. One instance per listen: `VoiceSession` makes a fresh one each time, so an
/// implementation never has to reset itself.
///
/// It only streams. When to stop (the 0.8 s endpoint, a hold's release, the follow-up window)
/// is `VoiceSession`'s decision, so every implementation behaves the same.
@MainActor protocol SpeechListener: AnyObject {
    /// Opens the mic. `onPartial` gets the whole transcript so far, each time it changes.
    func start(onPartial: @escaping (String) -> Void) throws
    /// Stops and returns the final text: the last transcript heard.
    func finish() -> String
    /// Stops and discards.
    func cancel()
}

enum SpeechListenerError: Error {
    case recognizerUnavailable
    case noInput
}

/// `SFSpeechRecognizer`, on-device only (spec §4.5: audio never leaves the phone), fed from an
/// `AVAudioEngine` input tap.
///
/// **`finish` returns the last partial rather than waiting for the recognizer's final
/// result.** The final result arrives asynchronously after `endAudio()` and is the same text in
/// practice for short commands; waiting for it would add a round trip to every utterance and
/// make `finish` async for no gain. The task is cancelled right after, so a late result cannot
/// call back into a listener that is done.
///
/// The `SpeechAnalyzer` (iOS 26) implementation the spec also names is not here; this one runs
/// on every supported OS, and the protocol is the seam for adding it.
@MainActor
final class SFSpeechListener: SpeechListener {
    private let engine = AVAudioEngine()
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var task: SFSpeechRecognitionTask?
    private var latest = ""
    private var onPartial: ((String) -> Void)?

    func start(onPartial: @escaping (String) -> Void) throws {
        guard let recognizer = SFSpeechRecognizer(locale: .current), recognizer.isAvailable,
              recognizer.supportsOnDeviceRecognition
        else { throw SpeechListenerError.recognizerUnavailable }

        let input = engine.inputNode
        let format = input.outputFormat(forBus: 0)
        // With no input route the format is 0 Hz, and `installTap` then raises an Objective-C
        // exception no Swift `catch` can stop. Refuse first, as an ordinary error.
        guard format.sampleRate > 0, format.channelCount > 0 else { throw SpeechListenerError.noInput }

        let request = SFSpeechAudioBufferRecognitionRequest()
        request.requiresOnDeviceRecognition = true
        request.shouldReportPartialResults = true
        self.request = request

        input.installTap(onBus: 0, bufferSize: 1024, format: format, block: Self.feed(request))
        engine.prepare()
        do {
            try engine.start()
        } catch {
            input.removeTap(onBus: 0)
            throw error
        }

        self.onPartial = onPartial
        task = recognizer.recognitionTask(with: request, resultHandler: Self.results(to: self))
    }

    // Both callbacks run off the main thread. They are built in `nonisolated` functions because
    // a closure written inside this `@MainActor` class would inherit main-actor isolation, and
    // Swift 6 traps when such a closure is called from the audio or recognition thread.

    /// The input tap: it touches only the request, appending from the audio thread as Apple's
    /// own live-transcription sample does.
    private nonisolated static func feed(_ request: SFSpeechAudioBufferRecognitionRequest) -> AVAudioNodeTapBlock {
        { buffer, _ in request.append(buffer) }
    }

    private nonisolated static func results(
        to listener: SFSpeechListener
    ) -> (SFSpeechRecognitionResult?, (any Error)?) -> Void {
        { [weak listener] result, _ in
            guard let text = result?.bestTranscription.formattedString else { return }
            Task { @MainActor [listener] in listener?.heard(text) }
        }
    }

    private func heard(_ text: String) {
        guard request != nil else { return }   // stopped; a late result is not news
        latest = text
        onPartial?(text)
    }

    func finish() -> String {
        let text = latest
        stop()
        return text
    }

    func cancel() { stop() }

    private func stop() {
        request?.endAudio()
        request = nil
        onPartial = nil
        task?.cancel()
        task = nil
        if engine.isRunning { engine.stop() }
        engine.inputNode.removeTap(onBus: 0)
    }
}
