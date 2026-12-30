import AVFoundation
import Foundation
import Speech
import UIKit

/// Why in-keyboard dictation cannot run right now. The keyboard falls back to
/// the Muesli handoff in every case except `.available`.
enum InKeyboardDictationAvailability: Equatable, Sendable {
    case available
    /// This keyboard has no in-keyboard session (for example no Full Access).
    case disabled
    case needsFullAccess
    case needsMicrophonePermission
    case needsSpeechPermission
    case onDeviceRecognitionUnsupported
    case recognizerUnavailable
    case captureNotReady
    /// The microphone failed to start in this keyboard session (for example
    /// `getUserMedia` was rejected). Cleared when the capture page reloads.
    case captureFailed

    var fallbackReason: String {
        switch self {
        case .available: "available"
        case .disabled: "disabled"
        case .needsFullAccess: "fullAccess"
        case .needsMicrophonePermission: "microphonePermission"
        case .needsSpeechPermission: "speechPermission"
        case .onDeviceRecognitionUnsupported: "onDeviceUnsupported"
        case .recognizerUnavailable: "recognizerUnavailable"
        case .captureNotReady: "captureNotReady"
        case .captureFailed: "captureFailed"
        }
    }
}

/// Joins Apple Speech results into one transcript for the whole recording.
///
/// On-device dictation ends an utterance after a pause and starts the next
/// result from empty, so `bestTranscription` only ever holds the latest
/// utterance. Using it alone inserted just the last sentence. Utterances are
/// committed when Speech marks one finished (`speechRecognitionMetadata`) or
/// when a result starts later in the audio than the one before it.
struct InKeyboardTranscriptAccumulator: Equatable, Sendable {
    /// Corrections of one utterance keep its start time; a new utterance
    /// starts at least this much later.
    static let restartThreshold: TimeInterval = 0.5

    private struct Utterance: Equatable, Sendable {
        var text: String
        var start: TimeInterval?
    }

    private var committed: [Utterance] = []
    private var current = Utterance(text: "", start: nil)

    var text: String {
        (committed + [current])
            .map(\.text)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
    }

    /// - Parameters:
    ///   - start: timestamp of the result's first segment, if any.
    ///   - endsUtterance: Speech attached utterance metadata to this result.
    mutating func apply(_ result: String, start: TimeInterval?, endsUtterance: Bool) {
        let next = Utterance(text: result.trimmingCharacters(in: .whitespacesAndNewlines), start: start)
        if let first = committed.first, Self.sameStart(start, first.start),
           Self.extends(next.text, committed.map(\.text).joined(separator: " ")) {
            // Speech did not restart: this result covers the whole recording.
            committed = []
        } else if current.text.isEmpty, let last = committed.last, Self.sameStart(start, last.start),
                  Self.extends(next.text, last.text) {
            // A repeat of the utterance just committed (for example the final
            // result after endAudio()): replace it instead of adding it twice.
            // Only an exact continuation counts. A looser match ("I like tea."
            // then "I like coffee.") would delete a real sentence, which is
            // worse than an occasional duplicated correction.
            committed.removeLast()
        } else if !current.text.isEmpty, !Self.sameStart(start, current.start) {
            commitCurrent()
        }
        if !next.text.isEmpty || current.text.isEmpty { current = next }
        if endsUtterance { commitCurrent() }
    }

    private mutating func commitCurrent() {
        if !current.text.isEmpty { committed.append(current) }
        current = Utterance(text: "", start: nil)
    }

    /// Results without timing are treated as revisions of the same utterance.
    private static func sameStart(_ lhs: TimeInterval?, _ rhs: TimeInterval?) -> Bool {
        guard let lhs, let rhs else { return true }
        return abs(lhs - rhs) <= restartThreshold
    }

    /// True when `next` repeats or continues `committed`. A shorter result
    /// ("A" after "Another idea.") is the start of a new utterance, never a
    /// revision, so it must not replace the committed text.
    /// Compares whole words, so "Nothing else." does not continue "No.".
    private static func extends(_ next: String, _ committed: String) -> Bool {
        let next = words(next), committed = words(committed)
        guard !next.isEmpty, !committed.isEmpty else { return false }
        return next.starts(with: committed)
    }

    /// Lowercased runs of letters and digits. Splitting at punctuation as
    /// well as spaces keeps sentence boundaries in languages written without
    /// spaces ("你好。世界。" is ["你好", "世界"]).
    private static func words(_ text: String) -> [String] {
        text.lowercased()
            .split(whereSeparator: { !$0.isLetter && !$0.isNumber })
            .map(String.init)
    }
}

struct InKeyboardDictationHandlers {
    var onListening: @MainActor () -> Void = {}
    var onPartial: @MainActor (String) -> Void = { _ in }
    var onLevel: @MainActor (Double) -> Void = { _ in }
    /// The recording ended while the keyboard model is still loading; the
    /// transcript waits for it. Carries the model's name.
    var onPreparingModel: @MainActor (String) -> Void = { _ in }
    /// The recording hit the keyboard model's length limit with no Apple
    /// Speech transcript to fall back on; the keyboard should stop as if the
    /// user tapped Stop.
    var onReachedLimit: @MainActor () -> Void = {}
    /// Final transcript (possibly empty when no speech was heard) and the
    /// engine that produced it.
    var onCompleted: @MainActor (String, String) -> Void = { _, _ in }
    var onFailed: @MainActor (String) -> Void = { _ in }
}

/// In-keyboard dictation engine, abstracted so `KeyboardController` is
/// testable without WebKit or Speech.
@MainActor
protocol InKeyboardDictating: AnyObject {
    func availability(hasFullAccess: Bool) -> InKeyboardDictationAvailability
    /// Returns false if capture could not be started; no handler fires then.
    func start(handlers: InKeyboardDictationHandlers) -> Bool
    /// Stops the microphone and delivers the final transcript via `onCompleted`.
    func finish()
    /// Stops the microphone and discards the transcript. No handler fires.
    func cancel()
    /// The keyboard model holds this recording's only audio (recording, or
    /// transcribing after Stop). Dismissing the keyboard should let it finish
    /// rather than cancel it.
    var holdsModelAudio: Bool { get }
}

/// What the keyboard model produced, named after the model that actually ran.
struct InKeyboardModelTranscript: Sendable {
    var text: String
    var engineIdentifier: String
}

/// A speech model that runs inside the keyboard process (shared by the app).
/// Abstracted so the session is testable without FluidAudio or WhisperKit.
@MainActor
protocol InKeyboardModelTranscribing: AnyObject {
    /// Loaded, or loading: a recording can rely on it either way, because
    /// `transcribe` waits for a load in progress.
    var canTranscribe: Bool { get }
    /// Still loading (compiling the first time, otherwise a warm load).
    var isPreparing: Bool { get }
    /// True when the loaded model can consume audio live and emit streaming
    /// partials + a full-context final result without buffering the whole clip
    /// or requiring Apple Speech for partials (e.g. TinyASR).
    var supportsLiveStreaming: Bool { get }
    var displayName: String? { get }
    var engineIdentifier: String? { get }
    /// Longest recording it transcribes; longer ones use Apple Speech.
    var maximumAudioSeconds: Double { get }
    /// Whether there is free memory to transcribe this much audio now.
    func hasRoomToTranscribe(seconds: Double) -> Bool
    /// - Parameter requiresHeadroom: refuse when free memory is short. Pass
    ///   false when there is no other transcript to fall back on: refusing
    ///   would lose the recording for certain, while trying usually works.
    func transcribe(_ samples: [Float], requiresHeadroom: Bool) async throws -> InKeyboardModelTranscript
    /// Starts a native live streaming session. Returns true if streaming started.
    func startStreamingSession(onPartial: @escaping @MainActor (String) -> Void) -> Bool
    /// Pushes 16 kHz mono Float32 samples into the active live streaming session.
    /// Returns `false` when the streaming queue has reached its soft limit and
    /// capture should stop cleanly before any audio would be discarded.
    @discardableResult
    func appendStreamingSamples(_ samples: [Float]) -> Bool
    /// Finalizes the active live streaming session and returns the final transcript.
    func finishStreamingSession() async throws -> InKeyboardModelTranscript
    /// Discards any active live streaming session without producing a transcript.
    func cancelStreamingSession()
}

extension InKeyboardModelTranscribing {
    var supportsLiveStreaming: Bool { false }
    var maximumAudioSeconds: Double { KeyboardSpeechModel.maximumDurationSeconds }
    func hasRoomToTranscribe(seconds: Double) -> Bool { true }
    func startStreamingSession(onPartial: @escaping @MainActor (String) -> Void) -> Bool { false }
    @discardableResult
    func appendStreamingSamples(_ samples: [Float]) -> Bool { true }
    func finishStreamingSession() async throws -> InKeyboardModelTranscript { throw CancellationError() }
    func cancelStreamingSession() {}
}

/// Records with `WebAudioCapture` and transcribes on the iPhone, so audio never
/// leaves it. When the app has shared a Parakeet model that fits the keyboard's
/// memory, Parakeet writes the final text. Apple Speech (forced on-device)
/// streams the live partials and is the fallback whenever Parakeet is not
/// ready, the recording is too long for it, or it fails.
@MainActor
final class InKeyboardDictationSession: InKeyboardDictating {
    static let engineIdentifier = "apple-speech-keyboard"
    private static let finalResultTimeout: Duration = .seconds(4)

    private let capture = WebAudioCapture()
    private let recognizer: SFSpeechRecognizer?
    private let audioFormat = AVAudioFormat(
        commonFormat: .pcmFormatInt16,
        sampleRate: WebAudioCapture.sampleRate,
        channels: 1,
        interleaved: true
    )
    private let model: (any InKeyboardModelTranscribing)?

    /// Fires when the capture page loads (or reloads after a WebKit crash).
    var onReady: (() -> Void)?
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var task: SFSpeechRecognitionTask?
    private var handlers: InKeyboardDictationHandlers?
    private var transcript = InKeyboardTranscriptAccumulator()
    private var finalResultTimeoutTask: Task<Void, Never>?
    /// Incremented per recording so Speech callbacks that hop to the main
    /// actor after a cancel cannot drive the next recording.
    private var generation = 0
    private var didStartCapture = false
    private var captureStartFailed = false
    /// This recording's audio for the keyboard model, if it is in use.
    private var modelSamples: [Int16]?
    private var modelSamplesOverflowed = false
    private var modelSamplesReachedLimit = false
    private var lastRoomCheckSecond = -1
    /// Set per recording from the model in use.
    private var maximumModelSamples = Int(KeyboardSpeechModel.maximumDurationSeconds * WebAudioCapture.sampleRate)
    private var modelTranscriptionTask: Task<Void, Never>?
    /// True when the keyboard model itself is streaming audio live (e.g. TinyASR),
    /// supplying both live partials and the final full-context transcript.
    private var isModelStreamingActive = false
    private var latestStreamingPartial = ""

    init(
        locale: Locale = .current,
        model: (any InKeyboardModelTranscribing)? = nil
    ) {
        recognizer = SFSpeechRecognizer(locale: locale) ?? SFSpeechRecognizer(locale: Locale(identifier: "en-US"))
        self.model = model
        capture.onReady = { [weak self] in
            self?.captureStartFailed = false
            self?.onReady?()
        }
        capture.onStarted = { [weak self] in
            guard let self, self.handlers != nil else { return }
            self.didStartCapture = true
            self.handlers?.onListening()
        }
        capture.onAudio = { [weak self] data, rms in self?.append(data, rms: rms) }
        capture.onEnded = { [weak self] reason in self?.captureEnded(reason) }
    }

    /// Hosts the hidden capture web view. Call once the keyboard view exists.
    func attach(to view: UIView) {
        capture.attach(to: view)
    }

    func tearDown() {
        cancel()
        capture.tearDown()
    }

    func availability(hasFullAccess: Bool) -> InKeyboardDictationAvailability {
        guard hasFullAccess else { return .needsFullAccess }
        guard AVAudioApplication.shared.recordPermission == .granted else { return .needsMicrophonePermission }
        if model?.canTranscribe != true {
            // Without the keyboard model, Apple Speech must be usable.
            guard SFSpeechRecognizer.authorizationStatus() == .authorized else { return .needsSpeechPermission }
            guard let recognizer else { return .recognizerUnavailable }
            guard recognizer.supportsOnDeviceRecognition else { return .onDeviceRecognitionUnsupported }
            guard recognizer.isAvailable else { return .recognizerUnavailable }
        }
        guard capture.isReady else { return .captureNotReady }
        guard !captureStartFailed else { return .captureFailed }
        return .available
    }

    func start(handlers: InKeyboardDictationHandlers) -> Bool {
        guard self.handlers == nil, capture.isReady, !captureStartFailed else { return false }
        let usesModel = model?.canTranscribe == true
        let appleRecognizer = Self.usableAppleRecognizer(recognizer)
        guard usesModel || appleRecognizer != nil else { return false }

        self.handlers = handlers
        transcript = InKeyboardTranscriptAccumulator()
        didStartCapture = false
        modelSamplesOverflowed = false
        modelSamplesReachedLimit = false
        lastRoomCheckSecond = -1
        isModelStreamingActive = false
        latestStreamingPartial = ""
        generation += 1
        let generation = generation

        if usesModel, let model, model.supportsLiveStreaming,
           model.startStreamingSession(onPartial: { [weak self] partial in
               guard let self, self.generation == generation, self.handlers != nil else { return }
               self.latestStreamingPartial = partial
               self.handlers?.onPartial(partial)
           }) {
            isModelStreamingActive = true
            modelSamples = nil
            KeyboardDiagnosticsLog.record("inline.engine", [
                "final": model.engineIdentifier ?? "model",
                "partials": "model"
            ])
            capture.start()
            return true
        }

        modelSamples = usesModel ? [] : nil
        if let model, usesModel {
            maximumModelSamples = Int(model.maximumAudioSeconds * WebAudioCapture.sampleRate)
        }
        if let appleRecognizer {
            let request = SFSpeechAudioBufferRecognitionRequest()
            request.shouldReportPartialResults = true
            request.requiresOnDeviceRecognition = true
            request.addsPunctuation = true
            request.taskHint = .dictation
            self.request = request
            task = appleRecognizer.recognitionTask(
                with: request,
                resultHandler: Self.makeResultHandler { [weak self] update in
                    guard let self, self.generation == generation else { return }
                    self.handleRecognition(update)
                }
            )
        }
        KeyboardDiagnosticsLog.record("inline.engine", [
            "final": usesModel ? (model?.engineIdentifier ?? "model") : Self.engineIdentifier,
            "partials": appleRecognizer == nil ? "none" : "apple"
        ])
        capture.start()
        return true
    }

    private static func usableAppleRecognizer(_ recognizer: SFSpeechRecognizer?) -> SFSpeechRecognizer? {
        guard SFSpeechRecognizer.authorizationStatus() == .authorized,
              let recognizer,
              recognizer.supportsOnDeviceRecognition,
              recognizer.isAvailable else { return nil }
        return recognizer
    }

    func finish() {
        guard handlers != nil else { return }
        capture.stop()
    }

    func cancel() {
        guard handlers != nil else { return }
        reset()
    }

    var holdsModelAudio: Bool {
        handlers != nil && (isModelStreamingActive || (modelSamples != nil && !modelSamplesOverflowed) || modelTranscriptionTask != nil)
    }

    /// With only the model transcribing, a recording that outgrows the free
    /// memory must stop while it can still be transcribed: the model would
    /// struggle with it at Stop, with no Apple Speech text to fall back on.
    /// Checked from the first buffer, then once a second, two seconds ahead.
    private func hasRoomForModelAudio(samples: Int) -> Bool {
        let rate = Int(WebAudioCapture.sampleRate)
        guard request == nil, let model, samples / rate != lastRoomCheckSecond else { return true }
        lastRoomCheckSecond = samples / rate
        return model.hasRoomToTranscribe(seconds: Double(samples) / Double(rate) + 2)
    }

    private func append(_ data: Data, rms: Float) {
        handlers?.onLevel(Double(min(max(rms * 8, 0), 1)))
        let frames = AVAudioFrameCount(data.count / MemoryLayout<Int16>.size)
        if frames > 0, isModelStreamingActive, let model {
            guard !modelSamplesReachedLimit else { return }
            let floats: [Float] = data.withUnsafeBytes { raw in
                let int16Buffer = raw.bindMemory(to: Int16.self)
                var out: [Float] = []
                out.reserveCapacity(int16Buffer.count)
                let scale = Float(Int16.max)
                for sample in int16Buffer {
                    out.append(Float(sample) / scale)
                }
                return out
            }
            if !model.appendStreamingSamples(floats) {
                modelSamplesReachedLimit = true
                KeyboardDiagnosticsLog.record("inline.reachedModelLimit")
                handlers?.onReachedLimit()
            }
            return
        }
        if frames > 0, modelSamples != nil, !modelSamplesOverflowed, !modelSamplesReachedLimit {
            let total = modelSamples!.count + Int(frames)
            if total > maximumModelSamples || !hasRoomForModelAudio(samples: total) {
                if request == nil {
                    // Only the keyboard model is transcribing, so there is no
                    // other transcript to fall back on: stop at its limit and
                    // transcribe what was recorded instead of losing it.
                    if !modelSamplesReachedLimit {
                        modelSamplesReachedLimit = true
                        KeyboardDiagnosticsLog.record("inline.reachedModelLimit")
                        handlers?.onReachedLimit()
                    }
                } else {
                    // Too long for the keyboard model; Apple Speech's text is
                    // used. Dropping the buffer (nil) also lets Speech's final
                    // result complete the dictation without the timeout.
                    modelSamplesOverflowed = true
                    modelSamples = nil
                }
            } else {
                data.withUnsafeBytes { raw in
                    modelSamples!.append(contentsOf: raw.bindMemory(to: Int16.self))
                }
            }
        }
        guard frames > 0,
              let request,
              let audioFormat,
              let buffer = AVAudioPCMBuffer(pcmFormat: audioFormat, frameCapacity: frames),
              let channel = buffer.int16ChannelData?[0] else { return }
        buffer.frameLength = frames
        data.withUnsafeBytes { raw in
            guard let base = raw.bindMemory(to: Int16.self).baseAddress else { return }
            channel.update(from: base, count: Int(frames))
        }
        request.append(buffer)
    }

    private func captureEnded(_ reason: String) {
        guard handlers != nil else { return }
        KeyboardDiagnosticsLog.record("inline.captureEnded", [
            "reason": reason == WebAudioCapture.stoppedReason ? "stopped" : String(reason.prefix(48))
        ])
        if reason != WebAudioCapture.stoppedReason, !didStartCapture {
            // The microphone never started, so there is nothing to transcribe.
            // Fail now and route the next Record to the Muesli handoff.
            captureStartFailed = true
            fail(reason)
            return
        }
        request?.endAudio()
        if isModelStreamingActive, let model {
            finishStreamingWithModel(model)
            return
        }
        if let samples = modelSamples, !modelSamplesOverflowed, !samples.isEmpty, let model {
            transcribeWithModel(model, samples: samples)
            return
        }
        guard task != nil else {
            // Apple Speech isn't running (never started, or already ended):
            // its transcript so far is all there is.
            complete(with: transcript.text, engine: Self.engineIdentifier)
            return
        }
        waitForAppleFinal()
    }

    /// Speech answers endAudio() with a final result asynchronously; wait for
    /// it, but don't let a missing one strand the keyboard in "Transcribing".
    private func waitForAppleFinal() {
        finalResultTimeoutTask?.cancel()
        finalResultTimeoutTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: Self.finalResultTimeout)
            guard !Task.isCancelled, let self else { return }
            self.complete(with: self.transcript.text, engine: Self.engineIdentifier)
        }
    }

    /// Finalizes a native live streaming session (e.g. TinyASR) and delivers its
    /// full-context second-pass transcript. Keeps `isModelStreamingActive` set until
    /// completion or `reset()` so cancelling mid-finalization also cancels the native
    /// streaming session instead of letting a queued finish run.
    private func finishStreamingWithModel(_ model: any InKeyboardModelTranscribing) {
        let generation = generation
        let fallbackPartial = latestStreamingPartial.trimmingCharacters(in: .whitespacesAndNewlines)
        let fallbackEngine = model.engineIdentifier ?? Self.engineIdentifier
        modelTranscriptionTask = Task { @MainActor [weak self] in
            let result: Result<InKeyboardModelTranscript, Error>
            do {
                result = .success(try await model.finishStreamingSession())
            } catch {
                result = .failure(error)
            }
            guard let self, self.generation == generation, !Task.isCancelled else { return }
            self.isModelStreamingActive = false
            self.modelTranscriptionTask = nil
            switch result {
            case .success(let output):
                // Honor an empty final transcript (e.g. retracted noise/silence) instead of
                // pasting an earlier partial that the second pass retracted.
                let trimmed = output.text.trimmingCharacters(in: .whitespacesAndNewlines)
                self.complete(with: trimmed, engine: output.engineIdentifier)
            case .failure(let error):
                KeyboardDiagnosticsLog.record("inline.modelFailed", [
                    "reason": String(String(describing: error).prefix(48))
                ])
                if !fallbackPartial.isEmpty {
                    self.complete(with: fallbackPartial, engine: fallbackEngine)
                } else {
                    self.fail(error.localizedDescription)
                }
            }
        }
    }

    /// Parakeet writes the final text; Apple Speech's transcript so far is the
    /// fallback if it fails.
    private func transcribeWithModel(_ model: any InKeyboardModelTranscribing, samples: [Int16]) {
        modelSamples = nil
        let generation = generation
        if model.isPreparing {
            handlers?.onPreparingModel(model.displayName ?? "your model")
        }
        // Apple Speech's transcript is the fallback: running, or already heard.
        let hasFallback = task != nil || !transcript.text.isEmpty
        modelTranscriptionTask = Task { @MainActor [weak self] in
            let floats = samples.map { Float($0) / Float(Int16.max) }
            let result: Result<InKeyboardModelTranscript, Error>
            do {
                result = .success(try await model.transcribe(floats, requiresHeadroom: hasFallback))
            } catch {
                result = .failure(error)
            }
            guard let self, self.generation == generation, !Task.isCancelled else { return }
            if case .success(let output) = result,
               !output.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                self.complete(with: output.text, engine: output.engineIdentifier)
                return
            }
            if case .failure(let error) = result {
                KeyboardDiagnosticsLog.record("inline.modelFailed", [
                    "reason": String(String(describing: error).prefix(48))
                ])
            }
            // The model failed or heard nothing: fall back to Apple Speech.
            // Its final words may still be on the way, so let them arrive
            // before completing.
            self.modelTranscriptionTask = nil
            if self.task != nil {
                self.waitForAppleFinal()
            } else if case .failure(let error) = result, self.transcript.text.isEmpty {
                self.fail(error.localizedDescription)
            } else {
                self.complete(with: self.transcript.text, engine: Self.engineIdentifier)
            }
        }
    }

    private func handleRecognition(_ update: RecognitionUpdate) {
        let text = update.text
        let isFinal = update.isFinal
        let errorDescription = update.errorDescription
        let isNoSpeechError = update.isNoSpeechError
        guard let handlers else { return }
        // With the keyboard model writing the final text, Apple Speech only
        // feeds partials: its final result or error must not end the session.
        let feedsPartialsOnly = modelSamples != nil || modelTranscriptionTask != nil
        if let text {
            transcript.apply(text, start: update.firstSegmentStart, endsUtterance: update.endsUtterance)
            if isFinal, !feedsPartialsOnly {
                complete(with: transcript.text, engine: Self.engineIdentifier)
            } else if isFinal {
                appleSpeechEnded()
            } else {
                handlers.onPartial(transcript.text)
            }
            return
        }
        guard let errorDescription else { return }
        guard !feedsPartialsOnly else {
            appleSpeechEnded()
            return
        }
        if isNoSpeechError || !transcript.text.isEmpty {
            complete(with: transcript.text, engine: Self.engineIdentifier)
        } else {
            fail(errorDescription)
        }
    }

    /// Apple Speech finished or failed while the keyboard model holds the
    /// audio. Stop treating it as a live fallback: past the model's length
    /// limit the recording must then stop rather than discard model audio.
    private func appleSpeechEnded() {
        task = nil
        request = nil
        KeyboardDiagnosticsLog.record("inline.appleSpeechEnded")
    }

    private func complete(with text: String, engine: String) {
        guard let handlers else { return }
        reset()
        handlers.onCompleted(text, engine)
    }

    private func fail(_ message: String) {
        guard let handlers else { return }
        reset()
        handlers.onFailed(message)
    }

    private func reset() {
        handlers = nil
        generation += 1
        didStartCapture = false
        finalResultTimeoutTask?.cancel()
        finalResultTimeoutTask = nil
        modelTranscriptionTask?.cancel()
        modelTranscriptionTask = nil
        if isModelStreamingActive {
            model?.cancelStreamingSession()
            isModelStreamingActive = false
        }
        latestStreamingPartial = ""
        modelSamples = nil
        modelSamplesOverflowed = false
        modelSamplesReachedLimit = false
        task?.cancel()
        task = nil
        request = nil
        transcript = InKeyboardTranscriptAccumulator()
        if capture.isCapturing { capture.stop() }
    }

    fileprivate struct RecognitionUpdate: Sendable {
        let text: String?
        let firstSegmentStart: TimeInterval?
        let endsUtterance: Bool
        let isFinal: Bool
        let errorDescription: String?
        let isNoSpeechError: Bool
    }

    /// Built outside main-actor isolation: Speech calls this on its own queue,
    /// and a closure inferred as @MainActor would trap there under Swift 6.
    nonisolated private static func makeResultHandler(
        deliver: @escaping @MainActor @Sendable (RecognitionUpdate) -> Void
    ) -> @Sendable (SFSpeechRecognitionResult?, Error?) -> Void {
        { result, error in
            // Extract Sendable values before hopping off Speech's queue.
            let update = RecognitionUpdate(
                text: result?.bestTranscription.formattedString,
                firstSegmentStart: result?.bestTranscription.segments.first?.timestamp,
                endsUtterance: result?.speechRecognitionMetadata != nil,
                isFinal: result?.isFinal ?? false,
                errorDescription: error.map { ($0 as NSError).localizedDescription },
                isNoSpeechError: error.map(isNoSpeechError) ?? false
            )
            Task { @MainActor in deliver(update) }
        }
    }

    /// kAFAssistantErrorDomain 1110: "No speech detected".
    nonisolated private static func isNoSpeechError(_ error: Error) -> Bool {
        let nsError = error as NSError
        return nsError.domain == "kAFAssistantErrorDomain" && nsError.code == 1110
    }
}
