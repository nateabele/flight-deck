@preconcurrency import AVFoundation
import Foundation
@preconcurrency import Speech

/// The mic, as text. One instance per listen: `VoiceSession` makes a fresh one each time, so an
/// implementation never has to reset itself.
///
/// It only streams. When to stop (a second tap, a hold's release, the follow-up window)
/// is `VoiceSession`'s decision, so every implementation behaves the same.
@MainActor protocol SpeechListener: AnyObject {
    /// Opens the mic. `onPartial` gets the whole transcript so far, each time it changes.
    ///
    /// A failure found while opening is thrown. One found after `start` has returned (the
    /// analyzer starts asynchronously) goes to `onFailure`, on the main actor, at most once; the
    /// listener hears nothing more after it, and the caller treats it as a `start` that threw.
    func start(onPartial: @escaping (String) -> Void, onFailure: @escaping (any Error) -> Void) throws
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
/// **It keeps every sentence.** On device the recognizer starts a new segment after a pause,
/// and from then on its results hold only the words since that pause: a listen of several
/// sentences sent only the last one (reported 2026-12-09). So results go through a
/// `SpeechTranscript`, which keeps each segment as it ends. A task that ends on its own (a
/// final result, or an error such as no speech after a long silence) is replaced by a new one
/// on the same mic, so the words after it are heard too.
///
/// **`finish` returns what has been heard rather than waiting for the recognizer's final
/// result.** The final result arrives asynchronously after `endAudio()` and is the same text in
/// practice; waiting for it would add a round trip to every utterance and make `finish` async
/// for no gain. The task is cancelled right after, so a late result cannot call back into a
/// listener that is done.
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

    /// Tasks that end having heard nothing are replaced this many times in a row, then no more:
    /// a recognizer that fails at once would otherwise be restarted without end.
    static let maxIdleRestarts = 3

    private let engine = AVAudioEngine()
    private let target = RequestTarget()
    private var recognizer: SFSpeechRecognizer?
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var task: SFSpeechRecognitionTask?
    /// Which task's results count: a result from a task that has been replaced is dropped.
    private var generation = 0
    private var heardSinceRestart = false
    private var idleRestarts = 0
    private var transcript = SpeechTranscript()
    private var onPartial: ((String) -> Void)?

    /// `onFailure` is not called: everything that can fail here fails before `start` returns,
    /// and the recognition task's own errors include the one its cancellation produces, which
    /// is not a failure.
    func start(onPartial: @escaping (String) -> Void, onFailure: @escaping (any Error) -> Void) throws {
        guard let recognizer = SFSpeechRecognizer(locale: .current), recognizer.isAvailable,
              recognizer.supportsOnDeviceRecognition
        else { throw SpeechListenerError.recognizerUnavailable }

        let input = engine.inputNode
        let format = input.outputFormat(forBus: 0)
        // With no input route the format is 0 Hz, and `installTap` then raises an Objective-C
        // exception no Swift `catch` can stop. Refuse first, as an ordinary error.
        guard format.sampleRate > 0, format.channelCount > 0 else { throw SpeechListenerError.noInput }

        input.installTap(onBus: 0, bufferSize: 1024, format: format, block: Self.feed(target))
        engine.prepare()
        do {
            try engine.start()
        } catch {
            input.removeTap(onBus: 0)
            throw error
        }

        self.recognizer = recognizer
        self.onPartial = onPartial
        beginTask()
    }

    /// A new request and task, fed by the tap from now on.
    private func beginTask() {
        guard let recognizer else { return }
        let request = SFSpeechAudioBufferRecognitionRequest()
        request.requiresOnDeviceRecognition = true
        request.shouldReportPartialResults = true
        self.request = request
        target.set(request)
        generation += 1
        heardSinceRestart = false
        task = recognizer.recognitionTask(with: request, resultHandler: Self.results(to: self, generation: generation))
    }

    // Both callbacks run off the main thread. They are built in `nonisolated` functions because
    // a closure written inside this `@MainActor` class would inherit main-actor isolation, and
    // Swift 6 traps when such a closure is called from the audio or recognition thread.

    /// The input tap: it appends to whichever request is current, from the audio thread as
    /// Apple's own live-transcription sample does.
    private nonisolated static func feed(_ target: RequestTarget) -> AVAudioNodeTapBlock {
        { buffer, _ in target.append(buffer) }
    }

    private nonisolated static func results(
        to listener: SFSpeechListener, generation: Int
    ) -> (SFSpeechRecognitionResult?, (any Error)?) -> Void {
        { [weak listener] result, error in
            let text = result?.bestTranscription.formattedString
            // Metadata comes with the last result of a segment, when the recognizer has heard
            // a pause; its next results start over from the words after it.
            let endsSegment = result.map { $0.isFinal || $0.speechRecognitionMetadata != nil } ?? false
            let taskEnded = result?.isFinal == true || error != nil
            Task { @MainActor [listener] in
                listener?.heard(text, endsSegment: endsSegment, taskEnded: taskEnded, generation: generation)
            }
        }
    }

    private func heard(_ text: String?, endsSegment: Bool, taskEnded: Bool, generation: Int) {
        // Stopped, or from a replaced task: a late result is not news.
        guard request != nil, generation == self.generation else { return }
        if let text {
            if !text.isEmpty { heardSinceRestart = true }
            transcript.applyRecognizerResult(text, endsSegment: endsSegment || taskEnded)
            onPartial?(transcript.text)
        }
        if taskEnded { replaceTask() }
    }

    /// The task ended while the mic is still open: start another, so what is said next is
    /// heard. The ended one's words stay in the transcript.
    private func replaceTask() {
        idleRestarts = heardSinceRestart ? 0 : idleRestarts + 1
        guard idleRestarts <= Self.maxIdleRestarts else { return }
        let oldRequest = request
        let oldTask = task
        transcript.recognizerRestarted()
        beginTask()
        oldRequest?.endAudio()
        oldTask?.cancel()
    }

    func finish() -> String {
        let text = transcript.text
        stop()
        return text
    }

    func cancel() { stop() }

    private func stop() {
        target.set(nil)
        request?.endAudio()
        request = nil
        onPartial = nil
        task?.cancel()
        task = nil
        if engine.isRunning { engine.stop() }
        engine.inputNode.removeTap(onBus: 0)
    }
}

/// The request the input tap feeds. The tap runs on the audio thread and the request is
/// replaced on the main actor when a task is, so the two meet under a lock.
private final class RequestTarget: @unchecked Sendable {
    private let lock = NSLock()
    private var request: SFSpeechAudioBufferRecognitionRequest?

    func set(_ request: SFSpeechAudioBufferRecognitionRequest?) {
        lock.withLock { self.request = request }
    }

    func append(_ buffer: AVAudioPCMBuffer) {
        lock.withLock { request?.append(buffer) }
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
///
/// **An analyzer that fails is not chosen again this app run.** The failure is reported after
/// `start` (see `SpeechListener.start`); the listen that hit it fails visibly, and every later
/// listen, and every later `turnOn` check, is about `SFSpeechListener`. Retrying on the next
/// `turnOn` would make the first listen of each session fail the same way.
@MainActor
final class ListenerChoice {
    /// The locale `AnalyzerListener` runs, as `SpeechTranscriber` names it; nil means
    /// `SFSpeechListener`. Set only when the model for it is installed and reserved.
    private var analyzerLocale: Locale?
    private var installing = false
    private var analyzerFailed = false

    /// Settles which listener this session uses. False when neither can recognise the current
    /// language on device.
    func refresh() async -> Bool {
        analyzerLocale = nil
        if #available(iOS 26, *), !analyzerFailed, SpeechTranscriber.isAvailable,
           let locale = await SpeechTranscriber.supportedLocale(equivalentTo: .current) {
            let module = AnalyzerListener.transcriber(locale: locale)
            switch await AssetInventory.status(forModules: [module]) {
            case .installed:
                if await Self.reserve(locale) {
                    analyzerLocale = locale
                    return true
                }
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
        if #available(iOS 26, *), let locale = analyzerLocale {
            return AnalyzerListener(locale: locale, onFailed: { [weak self] in self?.analyzerDidFail() })
        }
        return SFSpeechListener()
    }

    private func analyzerDidFail() {
        analyzerFailed = true
        analyzerLocale = nil
    }

    /// Assets are reserved per app (`AssetInventory`, up to `maximumReservedLocales`): a locale
    /// the system or another app installed reports `.installed` here, yet the analyzer refuses
    /// it (`assetLocaleNotAllocated`) until this app reserves it. True when the locale is this
    /// app's, already or now.
    ///
    /// An already-reserved locale is checked first because the SDK does not say what `reserve`
    /// returns for one, and a `false` there must not read as a refusal.
    @available(iOS 26, *)
    private static func reserve(_ locale: Locale) async -> Bool {
        let id = locale.identifier(.bcp47)
        if await AssetInventory.reservedLocales.contains(where: { $0.identifier(.bcp47) == id }) { return true }
        return (try? await AssetInventory.reserve(locale: locale)) ?? false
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

/// A listen's transcript so far, for both listeners. `SpeechTranscriber` sends volatile results
/// (its current guess for the audio not yet settled, each one replacing the last) and finalized
/// results (settled segments, each following the one before). The text is the finalized
/// segments in order, then the latest volatile guess. `SFSpeechRecognizer`'s results come
/// through `applyRecognizerResult`, which turns them into the same two kinds.
struct SpeechTranscript {
    private var finalized = ""
    private var volatile = ""
    /// The recognizer's whole text at its last segment end. Its next results normally start
    /// over; one that repeats this text first has it taken off, so it is not kept twice.
    private var recognizerSegmentEnd = ""

    var text: String { Self.join(finalized, volatile).trimmingCharacters(in: .whitespaces) }

    mutating func apply(_ segment: String, isFinal: Bool) {
        if isFinal {
            finalized = Self.join(finalized, segment)
            volatile = ""
        } else {
            volatile = segment
        }
    }

    /// One `SFSpeechRecognizer` result: the text since the recognizer last started a segment,
    /// and whether this result ends one (a pause was heard, or the task is over).
    ///
    /// A recognizer that starts over without saying so is caught too: a partial that is under
    /// half as long as the one it replaces and starts on a different word is a new segment,
    /// not a revision, so the words before it are kept.
    mutating func applyRecognizerResult(_ text: String, endsSegment: Bool) {
        var segment = text
        if !recognizerSegmentEnd.isEmpty, segment.hasPrefix(recognizerSegmentEnd) {
            segment = String(segment.dropFirst(recognizerSegmentEnd.count))
        } else if Self.startedOver(from: volatile, to: segment) {
            apply(volatile, isFinal: true)
        }
        apply(segment, isFinal: endsSegment)
        if endsSegment { recognizerSegmentEnd = text }
    }

    /// A new recognition task: its results start from nothing. Words still volatile are kept.
    mutating func recognizerRestarted() {
        apply(volatile, isFinal: true)
        recognizerSegmentEnd = ""
    }

    private static func startedOver(from previous: String, to next: String) -> Bool {
        let old = previous.split(whereSeparator: \.isWhitespace)
        let new = next.split(whereSeparator: \.isWhitespace)
        guard old.count >= 3, new.count * 2 < old.count else { return false }
        return new.first?.lowercased() != old.first?.lowercased()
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
/// **The analyzer itself starts after `start` has returned**, in the feed task, so its
/// failures (`assetLocaleNotAllocated`, `noModel`, `incompatibleAudioFormats` and the like) and
/// a results stream that ends in an error go to `onFailure`, once, and to `onFailed`, which
/// tells `ListenerChoice` not to pick this listener again. Errors after `finish` or `cancel`
/// (the cancellation's own) are dropped.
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
    private var transcript = SpeechTranscript()
    private var onPartial: ((String) -> Void)?
    private var onFailure: ((any Error) -> Void)?
    private let onFailed: () -> Void

    init(locale: Locale, onFailed: @escaping () -> Void) {
        self.locale = locale
        self.onFailed = onFailed
    }

    func start(onPartial: @escaping (String) -> Void, onFailure: @escaping (any Error) -> Void) throws {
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
        self.onFailure = onFailure
        feeding = Task.detached { [weak self] in
            do {
                try await Self.feed(buffers, from: format, to: analyzer, using: transcriber)
            } catch {
                await self?.failed(error)
            }
        }
        reading = Task { [weak self] in
            do {
                for try await result in transcriber.results {
                    self?.heard(String(result.text.characters), isFinal: result.isFinal)
                }
            } catch {
                self?.failed(error)
            }
        }
    }

    // The tap and the feed run off the main actor. They are `nonisolated` static functions
    // because a closure written inside this `@MainActor` class would inherit main-actor
    // isolation, and Swift 6 traps when the audio thread calls such a closure.

    private nonisolated static func tap(into mic: AsyncStream<MicBuffer>.Continuation) -> AVAudioNodeTapBlock {
        { buffer, _ in mic.yield(MicBuffer(buffer: buffer)) }
    }

    /// Starts the analyzer on a stream of converted buffers and fills it from `buffers` until
    /// the mic stream ends or the task is cancelled. Throws what `analyzer.start` throws.
    private nonisolated static func feed(
        _ buffers: AsyncStream<MicBuffer>, from micFormat: AVAudioFormat,
        to analyzer: SpeechAnalyzer, using transcriber: SpeechTranscriber
    ) async throws {
        let target = await SpeechAnalyzer.bestAvailableAudioFormat(
            compatibleWith: [transcriber], considering: micFormat
        ) ?? micFormat
        let converter = target == micFormat ? nil : AVAudioConverter(from: micFormat, to: target)
        // Stopped while the format was being found: `stop` has already finished the analyzer,
        // and starting it now would only start one that is done.
        if Task.isCancelled { return }
        let (inputs, analyzerInput) = AsyncStream.makeStream(of: AnalyzerInput.self)
        defer { analyzerInput.finish() }
        try await analyzer.start(inputSequence: inputs)
        for await chunk in buffers {
            guard let buffer = convert(chunk.buffer, with: converter, to: target) else { continue }
            analyzerInput.yield(AnalyzerInput(buffer: buffer))
        }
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

    /// Tears down first, so the second of two errors (feed and results both end) and any error
    /// after `finish` or `cancel` find `analyzer` nil and are dropped.
    private func failed(_ error: any Error) {
        guard analyzer != nil else { return }
        let report = onFailure
        stop()
        onFailed()
        report?(error)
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
        onFailure = nil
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
