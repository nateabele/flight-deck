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
/// On iOS 26 `AnalyzerListener` below is used instead whenever its model for the language is on
/// the phone; `ListenerChoice` decides. This one runs on every supported OS.
@MainActor
final class SFSpeechListener: SpeechListener {
    /// Whether this listener can run here: a recognizer for the current language that works
    /// without the network. `start` checks the same and throws when it cannot.
    static var isAvailableOnDevice: Bool {
        guard let recognizer = SFSpeechRecognizer(locale: .current) else { return false }
        return recognizer.isAvailable && recognizer.supportsOnDeviceRecognition
    }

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

// MARK: - Which listener

/// Picks the listener for each listen, and answers `turnOn`'s on-device check for that same
/// listener. One instance, shared by `SystemVoicePermissions` and `VoiceSession`'s factory, so
/// the check and the listener it vouches for cannot disagree.
///
/// **`refresh` is the only place the choice changes.** The analyzer's readiness is only known
/// asynchronously (`supportedLocale`, `AssetInventory.status`), and the factory is synchronous,
/// so `turnOn` (already async, and always before any listen) works it out and the factory reads
/// the answer.
///
/// **A missing model is installed in the background, not waited for.** The download can run to
/// minutes on a slow network, and `turnOn` holds the voice bar on "starting" until it returns.
/// So this session uses `SFSpeechListener` (when that recognizer works on device), and a later
/// `turnOn` picks the analyzer up once the install has finished.
@MainActor
final class ListenerChoice {
    /// The locale `AnalyzerListener` runs, as `SpeechTranscriber` names it; nil means
    /// `SFSpeechListener`. Set only when the model for it is installed.
    private var analyzerLocale: Locale?
    private var installing = false

    /// Settles which listener this session uses. False when neither can recognise the current
    /// language on device.
    func refresh() async -> Bool {
        analyzerLocale = nil
        if #available(iOS 26, *), SpeechTranscriber.isAvailable,
           let locale = await SpeechTranscriber.supportedLocale(equivalentTo: .current) {
            let module = AnalyzerListener.transcriber(locale: locale)
            switch await AssetInventory.status(forModules: [module]) {
            case .installed:
                analyzerLocale = locale
                return true
            case .supported, .downloading:
                install(module)
            case .unsupported:
                break
            @unknown default:
                break
            }
        }
        return SFSpeechListener.isAvailableOnDevice
    }

    func makeListener() -> SpeechListener {
        if #available(iOS 26, *), let locale = analyzerLocale { return AnalyzerListener(locale: locale) }
        return SFSpeechListener()
    }

    /// Asks for the model once per app run; a failed or refused install leaves the fallback in
    /// place, and the next `turnOn` after a relaunch asks again.
    @available(iOS 26, *)
    private func install(_ module: SpeechTranscriber) {
        guard !installing else { return }
        installing = true
        Task.detached {
            try? await AssetInventory.assetInstallationRequest(supporting: [module])?.downloadAndInstall()
        }
    }
}

// MARK: - SpeechAnalyzer (iOS 26)

/// The analyzer's transcript so far. `SpeechTranscriber` sends volatile results (its current
/// guess for the audio not yet settled, each one replacing the last) and finalized results
/// (settled segments, each following the one before). The text is the finalized segments in
/// order, then the latest volatile guess.
struct AnalyzerTranscript {
    private var finalized = ""
    private var volatile = ""

    var text: String { Self.join(finalized, volatile).trimmingCharacters(in: .whitespaces) }

    mutating func apply(_ segment: String, isFinal: Bool) {
        if isFinal {
            finalized = Self.join(finalized, segment)
            volatile = ""
        } else {
            volatile = segment
        }
    }

    /// One space between two non-empty pieces, unless one of them brings its own.
    private static func join(_ head: String, _ tail: String) -> String {
        guard let last = head.last, let first = tail.first else { return head + tail }
        return last.isWhitespace || first.isWhitespace ? head + tail : head + " " + tail
    }
}

/// `SpeechTranscriber` through a `SpeechAnalyzer`, fed from an `AVAudioEngine` input tap. The
/// analyzer only ever runs on device, so §4.5 holds with no flag to set.
///
/// `ListenerChoice` builds one only for a locale whose model is installed.
///
/// **The audio goes through two streams.** The tap yields the mic's buffers as they come; a
/// detached task converts each one to the analyzer's format and passes it on. The analyzer's
/// format is only known asynchronously (`bestAvailableAudioFormat`), while `start` must be
/// synchronous and the tap must be installed in it (that is where the 0 Hz guard applies). The
/// first stream holds the buffers that arrive before the format is known, so none is lost.
///
/// **`finish` returns what has been heard, finalized and volatile.** As with `SFSpeechListener`,
/// it does not wait for the analyzer to finalize the trailing volatile text: that would make
/// `finish` async, and for a short command the volatile guess is the same words.
///
/// An analyzer that fails after `start` delivers nothing more; `VoiceSession`'s silence timeout
/// then ends the listen, as it does for a recognizer that hears nothing.
@available(iOS 26, *)
@MainActor
final class AnalyzerListener: SpeechListener {
    /// The module, configured the same for the asset check and for listening, since the
    /// assets a module needs can depend on its options.
    nonisolated static func transcriber(locale: Locale) -> SpeechTranscriber {
        SpeechTranscriber(locale: locale, transcriptionOptions: [],
                          reportingOptions: [.volatileResults, .fastResults], attributeOptions: [])
    }

    private let locale: Locale
    private let engine = AVAudioEngine()
    private var analyzer: SpeechAnalyzer?
    private var mic: AsyncStream<MicBuffer>.Continuation?
    private var feeding: Task<Void, Never>?
    private var reading: Task<Void, Never>?
    private var transcript = AnalyzerTranscript()
    private var onPartial: ((String) -> Void)?

    init(locale: Locale) { self.locale = locale }

    func start(onPartial: @escaping (String) -> Void) throws {
        let input = engine.inputNode
        let format = input.outputFormat(forBus: 0)
        // With no input route the format is 0 Hz, and `installTap` then raises an Objective-C
        // exception no Swift `catch` can stop. Refuse first, as an ordinary error.
        guard format.sampleRate > 0, format.channelCount > 0 else { throw SpeechListenerError.noInput }

        let (buffers, mic) = AsyncStream.makeStream(of: MicBuffer.self)
        input.installTap(onBus: 0, bufferSize: 1024, format: format, block: Self.tap(into: mic))
        engine.prepare()
        do {
            try engine.start()
        } catch {
            input.removeTap(onBus: 0)
            mic.finish()
            throw error
        }

        let transcriber = Self.transcriber(locale: locale)
        // `lingering` keeps the model loaded for a while after this listen, since each listen
        // makes a new analyzer and the next one usually follows within seconds.
        let analyzer = SpeechAnalyzer(
            modules: [transcriber],
            options: .init(priority: .userInitiated, modelRetention: .lingering)
        )
        self.analyzer = analyzer
        self.mic = mic
        self.onPartial = onPartial
        feeding = Task.detached {
            await Self.feed(buffers, from: format, to: analyzer, using: transcriber)
        }
        reading = Task { [weak self] in
            do {
                for try await result in transcriber.results {
                    self?.heard(String(result.text.characters), isFinal: result.isFinal)
                }
            } catch {}
        }
    }

    // The tap and the feed run off the main actor. They are `nonisolated` static functions
    // because a closure written inside this `@MainActor` class would inherit main-actor
    // isolation, and Swift 6 traps when the audio thread calls such a closure.

    private nonisolated static func tap(into mic: AsyncStream<MicBuffer>.Continuation) -> AVAudioNodeTapBlock {
        { buffer, _ in mic.yield(MicBuffer(buffer: buffer)) }
    }

    /// Starts the analyzer on a stream of converted buffers and fills it from `buffers` until
    /// the mic stream ends or the task is cancelled.
    private nonisolated static func feed(
        _ buffers: AsyncStream<MicBuffer>, from micFormat: AVAudioFormat,
        to analyzer: SpeechAnalyzer, using transcriber: SpeechTranscriber
    ) async {
        let target = await SpeechAnalyzer.bestAvailableAudioFormat(
            compatibleWith: [transcriber], considering: micFormat
        ) ?? micFormat
        let converter = target == micFormat ? nil : AVAudioConverter(from: micFormat, to: target)
        let (inputs, analyzerInput) = AsyncStream.makeStream(of: AnalyzerInput.self)
        do {
            try await analyzer.start(inputSequence: inputs)
        } catch {
            return
        }
        for await chunk in buffers {
            guard let buffer = convert(chunk.buffer, with: converter, to: target) else { continue }
            analyzerInput.yield(AnalyzerInput(buffer: buffer))
        }
        analyzerInput.finish()
    }

    /// The mic's buffer in the analyzer's format: the same buffer when no converter is needed,
    /// nil when conversion fails (that buffer is dropped, not the listen).
    private nonisolated static func convert(
        _ buffer: AVAudioPCMBuffer, with converter: AVAudioConverter?, to format: AVAudioFormat
    ) -> AVAudioPCMBuffer? {
        guard let converter else { return buffer }
        let ratio = format.sampleRate / buffer.format.sampleRate
        let capacity = AVAudioFrameCount((Double(buffer.frameLength) * ratio).rounded(.up)) + 1
        guard let output = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: capacity) else { return nil }
        // The input block is typed `@Sendable`, but `convert(to:error:withInputFrom:)` calls it
        // synchronously, on this thread, before it returns: nothing else can touch the flag.
        nonisolated(unsafe) var handedOver = false
        var error: NSError?
        let status = converter.convert(to: output, error: &error) { _, inputStatus in
            if handedOver {
                inputStatus.pointee = .noDataNow
                return nil
            }
            handedOver = true
            inputStatus.pointee = .haveData
            return buffer
        }
        guard status != .error, output.frameLength > 0 else { return nil }
        return output
    }

    private func heard(_ text: String, isFinal: Bool) {
        guard analyzer != nil else { return }   // stopped; a late result is not news
        transcript.apply(text, isFinal: isFinal)
        onPartial?(transcript.text)
    }

    func finish() -> String {
        let text = transcript.text
        stop()
        return text
    }

    func cancel() { stop() }

    private func stop() {
        if engine.isRunning { engine.stop() }
        engine.inputNode.removeTap(onBus: 0)
        mic?.finish()
        mic = nil
        feeding?.cancel()
        feeding = nil
        reading?.cancel()
        reading = nil
        onPartial = nil
        if let analyzer {
            Task { await analyzer.cancelAndFinishNow() }
        }
        analyzer = nil
    }
}

/// A mic buffer crossing from the audio thread to the feed task. Each one is handed over once
/// and never touched again by the tap, so the unchecked sendability holds.
private struct MicBuffer: @unchecked Sendable {
    let buffer: AVAudioPCMBuffer
}
