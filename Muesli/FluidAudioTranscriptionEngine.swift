import AVFoundation
import CoreML
import Foundation
@preconcurrency import FluidAudio
import MLX
import TinyASR
import UIKit

// FluidAudio's offline diarizer internally guards its mutable CoreML state but
// does not currently declare Sendable conformance.
extension OfflineDiarizerManager: @retroactive @unchecked Sendable {}

// Muesli only passes AVAudioPCMBuffer instances across actor boundaries after
// they have been copied out of the realtime audio tap or created for local file
// reads. FluidAudio's streaming API is actor-isolated, so Swift needs this
// explicit assertion for those immutable handoff buffers.
extension AVAudioPCMBuffer: @retroactive @unchecked Sendable {}

actor FluidAudioTranscriptionEngine: TranscriptionEngine {
    nonisolated var identifier: String {
        MuesliPreferences.transcriptionModel.engineIdentifier
    }

    private var appleRuntime: Any?
    private var nemotronManager: StreamingNemotronMultilingualAsrManager?
    private let nemotronSessions = NemotronSessionGate()
    private var realtimeNemotronSessionID: UUID?
    private var isLoadingNemotron = false
    private var unifiedManager: UnifiedAsrManager?
    private var isLoadingUnified = false
    private var canaryManager: CanaryManager?
    private var fluidSpeech: FluidSpeechMLX?
    private var tinyASRRuntime: TinyASRRuntime?
    private var loadedTinyASRPackID: String?
    private var isLoadingTinyASR = false
    private let tinyASRSessions = NemotronSessionGate()
    private var realtimeTinyASRSessionID: UUID?
    private var tinyASRStreamingSession: TinyASRStreamingSession?
    private var tinyASRPartialCallback: (@Sendable (String) -> Void)?
    private var isLoadingCatalogModel = false
    private var modelGeneration = UUID()
    private var manager: AsrManager?
    private var streamingManager: StreamingEouAsrManager?
    private var whisperRuntime: WhisperKitTranscriptionRuntime?
    private var loadedWhisperModel: LocalTranscriptionModel?
    private var cohereEngine: Any?
    /// Nano on the Metal engine (`CohereNanoMetalEngine`, iOS 26), used while
    /// Muesli is active. At most one of this and `cohereEngine` is loaded.
    private var cohereMetal: Any?
    /// Set when the Metal engine failed to load, so Nano stays on MLX until
    /// the model changes.
    private var cohereMetalFailed = false
    private var loadedCohereModel: LocalTranscriptionModel?
    private var isLoadingManager = false
    private var isLoadingStreamingManager = false
    private var isLoadingWhisperRuntime = false
    private var isLoadingCohere = false
    private var selectedModel = MuesliPreferences.transcriptionModel
    private var diarizationRuntime: FluidAudioDiarizationRuntime?

    func selectModel(_ model: LocalTranscriptionModel) async {
        guard selectedModel != model else { return }
        let runtimeToUnload = whisperRuntime
        selectedModel = model
        modelGeneration = UUID()
        let sessionToRelease = realtimeNemotronSessionID
        realtimeNemotronSessionID = nil
        let tinyASRSessionToRelease = realtimeTinyASRSessionID
        realtimeTinyASRSessionID = nil
        tinyASRStreamingSession = nil
        tinyASRPartialCallback = nil
        appleRuntime = nil
        nemotronManager = nil
        isLoadingNemotron = false
        unifiedManager = nil
        isLoadingUnified = false
        canaryManager = nil
        fluidSpeech = nil
        tinyASRRuntime = nil
        loadedTinyASRPackID = nil
        isLoadingTinyASR = false
        isLoadingCatalogModel = false
        manager = nil
        streamingManager = nil
        whisperRuntime = nil
        loadedWhisperModel = nil
        let hadCohere = cohereEngine != nil
        cohereEngine = nil
        cohereMetal = nil
        cohereMetalFailed = false
        loadedCohereModel = nil
        isLoadingManager = false
        isLoadingStreamingManager = false
        isLoadingWhisperRuntime = false
        isLoadingCohere = false
        if hadCohere { MLX.Memory.clearCache() }
        if let sessionToRelease { await nemotronSessions.release(sessionToRelease) }
        if let tinyASRSessionToRelease { await tinyASRSessions.release(tinyASRSessionToRelease) }
        await runtimeToUnload?.unload()
    }

    func isLoaded(for model: LocalTranscriptionModel) -> Bool {
        guard selectedModel == model else { return false }
        if model == .appleSpeech { return appleRuntime != nil }
        if model.unifiedFamily != nil { return unifiedManager != nil }
        if model == .canary1bV2 { return canaryManager != nil }
        if model == .fluidSpeechPro { return fluidSpeech != nil }
        if model == .tinyASR {
            return tinyASRRuntime != nil && loadedTinyASRPackID == TinyASRPreferences.selectedPack().id
        }
        if model == .nemotron35 { return nemotronManager != nil }
        if model.cohereVariant != nil {
            return loadedCohereModel == model && (cohereEngine != nil || cohereMetal != nil)
        }
        if model.family == .whisper {
            return loadedWhisperModel == model && whisperRuntime != nil
        }
        if model.supportsRealtimeStreaming {
            return streamingManager != nil
        }
        return manager != nil
    }

    func unloadModel(_ model: LocalTranscriptionModel) async {
        guard selectedModel == model else { return }
        if let whisperRuntime {
            await whisperRuntime.unload()
        }
        modelGeneration = UUID()
        let sessionToRelease = realtimeNemotronSessionID
        realtimeNemotronSessionID = nil
        let tinyASRSessionToRelease = realtimeTinyASRSessionID
        realtimeTinyASRSessionID = nil
        tinyASRStreamingSession = nil
        tinyASRPartialCallback = nil
        appleRuntime = nil
        nemotronManager = nil
        isLoadingNemotron = false
        unifiedManager = nil
        isLoadingUnified = false
        canaryManager = nil
        fluidSpeech = nil
        tinyASRRuntime = nil
        loadedTinyASRPackID = nil
        isLoadingTinyASR = false
        isLoadingCatalogModel = false
        manager = nil
        streamingManager = nil
        whisperRuntime = nil
        loadedWhisperModel = nil
        let hadCohere = cohereEngine != nil
        cohereEngine = nil
        cohereMetal = nil
        cohereMetalFailed = false
        loadedCohereModel = nil
        isLoadingManager = false
        isLoadingStreamingManager = false
        isLoadingWhisperRuntime = false
        isLoadingCohere = false
        if hadCohere { MLX.Memory.clearCache() }
        if let sessionToRelease { await nemotronSessions.release(sessionToRelease) }
        if let tinyASRSessionToRelease { await tinyASRSessions.release(tinyASRSessionToRelease) }
    }

    func prepare(progress: (@Sendable (Double, String?) -> Void)? = nil) async throws {
        if selectedModel == .appleSpeech {
            if #available(iOS 26, *) {
                let generation = modelGeneration
                let runtime = AppleSpeechRuntime()
                try await runtime.prepare(progress: progress)
                try Task.checkCancellation()
                guard generation == modelGeneration else { throw CancellationError() }
                appleRuntime = runtime
                return
            }
            throw CocoaError(.featureUnsupported)
        }
        if selectedModel == .nemotron35 {
            _ = try await loadedNemotronManager(progress: progress)
        } else if selectedModel.unifiedFamily != nil {
            _ = try await loadedUnifiedManager(progress: progress)
        } else if selectedModel.cohereVariant != nil {
            guard #available(iOS 18, *) else { throw CocoaError(.featureUnsupported) }
            let model = selectedModel
            let generation = modelGeneration
            if #available(iOS 26, *),
               try await loadedCohereMetal(for: model, generation: generation, progress: progress) != nil {
                // Loaded on the Metal engine.
            } else {
                _ = try await loadedCohereEngine(for: model, generation: generation, progress: progress)
            }
        } else if selectedModel == .canary1bV2 {
            _ = try await loadedCanaryManager(progress: progress)
        } else if selectedModel == .fluidSpeechPro {
            _ = try await loadedFluidSpeech(onCPU: await Self.isInBackground(), progress: progress)
        } else if selectedModel == .tinyASR {
            _ = try await loadedTinyASRRuntime(progress: progress)
        } else if selectedModel.family == .whisper {
            _ = try await loadedWhisperRuntime(progress: progress)
        } else if selectedModel.supportsRealtimeStreaming {
            _ = try await loadedStreamingManager(progress: progress)
        } else {
            _ = try await loadedManager(progress: progress)
        }
    }

    func transcribe(
        audioURL: URL,
        progress: (@Sendable (TranscriptionProgressUpdate) -> Void)? = nil
    ) async throws -> String {
        let result = try await transcribeDetailed(audioURL: audioURL, progress: progress)
        return result.text
    }

    func transcribeDetailed(
        audioURL: URL,
        progress: (@Sendable (TranscriptionProgressUpdate) -> Void)? = nil
    ) async throws -> DetailedTranscriptionResult {
        if selectedModel == .appleSpeech {
            if #available(iOS 26, *), let runtime = appleRuntime as? AppleSpeechRuntime {
                progress?(.init(fractionCompleted: nil, message: "Transcribing"))
                return try await runtime.transcribe(audioURL, progress: progress)
            }
            throw CocoaError(.featureUnsupported)
        }
        if selectedModel == .canary1bV2 {
            return try await transcribeWithCanary(audioURL: audioURL, progress: progress)
        }
        if selectedModel == .fluidSpeechPro {
            return try await transcribeWithFluidSpeech(audioURL: audioURL, progress: progress)
        }
        if selectedModel == .tinyASR {
            return try await transcribeWithTinyASR(audioURL: audioURL, progress: progress)
        }
        if selectedModel.unifiedFamily != nil {
            let manager = try await loadedUnifiedManager { fraction, message in
                progress?(.init(fractionCompleted: fraction, message: message))
            }
            try Task.checkCancellation()
            let samples = try AudioConverter().resampleAudioFile(audioURL)
            progress?(.init(fractionCompleted: 0, message: "Transcribing"))
            let result = try await manager.transcribeWithTimings(samples)
            try Task.checkCancellation()
            progress?(.init(fractionCompleted: 1, message: "Transcription complete"))
            return DetailedTranscriptionResult(
                text: result.text.trimmingCharacters(in: .whitespacesAndNewlines),
                duration: Double(samples.count) / 16_000,
                tokens: result.tokenTimings.map {
                    TimedTranscriptToken(token: $0.token, startTime: $0.startTime,
                                         endTime: $0.endTime, confidence: $0.confidence)
                }
            )
        }
        if selectedModel == .nemotron35 {
            return try await transcribeWithNemotron(audioURL: audioURL, progress: progress)
        }
        if selectedModel.cohereVariant != nil {
            guard #available(iOS 18, *) else { throw CocoaError(.featureUnsupported) }
            return try await transcribeWithCohere(audioURL: audioURL, progress: progress)
        }
        if selectedModel.family == .whisper {
            return try await transcribeWithWhisperKit(audioURL: audioURL, progress: progress)
        }
        if selectedModel.supportsRealtimeStreaming {
            return try await transcribeWithStreamingManager(audioURL: audioURL, progress: progress)
        }

        let manager = try await loadedManager { fraction, status in
            progress?(.init(fractionCompleted: fraction, message: status))
        }
        progress?(.init(fractionCompleted: 0, message: "Transcribing"))
        let progressTask: Task<Void, Never>? = Self.shouldObserveOfflineProgress(for: audioURL)
            ? Task {
                let stream = await manager.transcriptionProgressStream
                do {
                    for try await fraction in stream {
                        try Task.checkCancellation()
                        progress?(.init(fractionCompleted: fraction, message: "Transcribing"))
                    }
                } catch is CancellationError {
                    return
                } catch {
                    return
                }
            }
            : nil
        defer {
            progressTask?.cancel()
        }

        var decoderState = TdtDecoderState.make(decoderLayers: await manager.decoderLayerCount)
        let result = try await manager.transcribe(audioURL, decoderState: &decoderState)
        progress?(.init(fractionCompleted: 1, message: "Transcription complete"))
        return DetailedTranscriptionResult(
            text: result.text.trimmingCharacters(in: .whitespacesAndNewlines),
            duration: result.duration,
            tokens: (result.tokenTimings ?? []).map {
                TimedTranscriptToken(
                    token: $0.token,
                    startTime: $0.startTime,
                    endTime: $0.endTime,
                    confidence: $0.confidence
                )
            }
        )
    }

    @discardableResult
    func startRealtimeSession(
        partialTranscript: (@Sendable (String) -> Void)? = nil,
        endOfUtterance: (@Sendable (String) -> Void)? = nil,
        progress: (@Sendable (Double, String?) -> Void)? = nil
    ) async throws -> UUID? {
        if selectedModel == .nemotron35 {
            let generation = modelGeneration
            let token = try await nemotronSessions.acquire()
            var beganOperation = false
            do {
                try await nemotronSessions.beginOperation(token)
                beganOperation = true
                guard generation == modelGeneration else { throw CancellationError() }
                let manager = try await loadedNemotronManager(progress: progress)
                await manager.reset()
                await manager.setPartialCallback(partialTranscript ?? { _ in })
                try Task.checkCancellation()
                guard generation == modelGeneration else { throw CancellationError() }
                realtimeNemotronSessionID = token
                await nemotronSessions.endOperation(token)
                return token
            } catch {
                if beganOperation { await nemotronSessions.endOperation(token) }
                await nemotronSessions.release(token)
                throw error
            }
        }
        if selectedModel == .tinyASR {
            let generation = modelGeneration
            let token = try await tinyASRSessions.acquire()
            var beganOperation = false
            do {
                try await tinyASRSessions.beginOperation(token)
                beganOperation = true
                guard generation == modelGeneration else { throw CancellationError() }
                let runtime = try await loadedTinyASRRuntime(progress: progress)
                let pack = TinyASRPreferences.selectedPack()
                let languageOverride = TinyASRPreferences.languageOverride(for: pack)
                let context = Self.tinyASRCustomDictionaryContext()
                let session = try runtime.makeStreamingSession(
                    language: languageOverride,
                    beam: 0,
                    lowCPU: false,
                    context: context
                )
                try Task.checkCancellation()
                guard generation == modelGeneration else { throw CancellationError() }
                tinyASRStreamingSession = session
                tinyASRPartialCallback = partialTranscript
                realtimeTinyASRSessionID = token
                await tinyASRSessions.endOperation(token)
                return token
            } catch {
                if beganOperation { await tinyASRSessions.endOperation(token) }
                await tinyASRSessions.release(token)
                throw error
            }
        }
        let manager = try await loadedStreamingManager(progress: progress)
        await manager.reset()
        if let partialTranscript {
            await manager.setPartialCallback(partialTranscript)
        }
        if let endOfUtterance {
            await manager.setEouCallback(endOfUtterance)
        }
        return nil
    }

    func processRealtimeAudioBuffer(_ buffer: AVAudioPCMBuffer) async throws {
        guard selectedModel.supportsRealtimeStreaming else { return }
        if selectedModel == .nemotron35 {
            guard let token = realtimeNemotronSessionID else { throw CancellationError() }
            var beganOperation = false
            do {
                try await nemotronSessions.beginOperation(token)
                beganOperation = true
                let manager = try await loadedNemotronManager(progress: nil)
                _ = try await manager.process(audioBuffer: buffer)
                await nemotronSessions.endOperation(token)
            } catch {
                if beganOperation { await nemotronSessions.endOperation(token) }
                await cancelRealtimeSession(token)
                throw error
            }
            return
        }
        if selectedModel == .tinyASR {
            guard let token = realtimeTinyASRSessionID else { throw CancellationError() }
            var beganOperation = false
            do {
                try await tinyASRSessions.beginOperation(token)
                beganOperation = true
                guard let session = tinyASRStreamingSession else { throw CancellationError() }
                let samples = try Self.extract16kMonoFloats(from: buffer)
                guard !samples.isEmpty else {
                    await tinyASRSessions.endOperation(token)
                    return
                }
                let update = await Task.detached(priority: .userInitiated) {
                    session.push(samples)
                }.value
                if !update.text.isEmpty {
                    tinyASRPartialCallback?(update.text)
                }
                await tinyASRSessions.endOperation(token)
            } catch {
                if beganOperation { await tinyASRSessions.endOperation(token) }
                await cancelRealtimeSession(token)
                throw error
            }
            return
        }
        let manager = try await loadedStreamingManager(progress: nil)
        _ = try await manager.process(audioBuffer: buffer)
    }

    func finishRealtimeSession() async throws -> String {
        if selectedModel == .nemotron35 {
            guard let token = realtimeNemotronSessionID else { throw CancellationError() }
            var beganOperation = false
            do {
                try await nemotronSessions.beginOperation(token)
                beganOperation = true
                let manager = try await loadedNemotronManager(progress: nil)
                let text = try await manager.finish().trimmingCharacters(in: .whitespacesAndNewlines)
                await nemotronSessions.endOperation(token)
                await cancelRealtimeSession(token)
                return text
            } catch {
                if beganOperation { await nemotronSessions.endOperation(token) }
                await cancelRealtimeSession(token)
                throw error
            }
        }
        if selectedModel == .tinyASR {
            guard let token = realtimeTinyASRSessionID else { throw CancellationError() }
            var beganOperation = false
            do {
                try await tinyASRSessions.beginOperation(token)
                beganOperation = true
                guard let session = tinyASRStreamingSession else { throw CancellationError() }
                let result = await Task.detached(priority: .userInitiated) {
                    session.finish()
                }.value
                await tinyASRSessions.endOperation(token)
                await cancelRealtimeSession(token)
                return result.text.trimmingCharacters(in: .whitespacesAndNewlines)
            } catch {
                if beganOperation { await tinyASRSessions.endOperation(token) }
                await cancelRealtimeSession(token)
                throw error
            }
        }
        guard selectedModel.supportsRealtimeStreaming else {
            throw TranscriptionEngineError.unsupportedStreamingModel(selectedModel.shortName)
        }
        let manager = try await loadedStreamingManager(progress: nil)
        return try await manager.finish().trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Token-scoped cleanup cannot release a newer recording's ownership.
    func cancelRealtimeSession(_ token: UUID) async {
        if realtimeNemotronSessionID == token { realtimeNemotronSessionID = nil }
        await nemotronSessions.release(token)
        if realtimeTinyASRSessionID == token {
            realtimeTinyASRSessionID = nil
            tinyASRStreamingSession = nil
            tinyASRPartialCallback = nil
        }
        await tinyASRSessions.release(token)
    }

    func diarize(audioURL: URL) async throws -> [SpeakerDiarizationSegment] {
        let runtime = loadedDiarizationRuntime()
        let result = try await runtime.process(audioURL: audioURL)
        return result.segments.map {
            SpeakerDiarizationSegment(
                speakerID: $0.speakerId,
                startTime: TimeInterval($0.startTimeSeconds),
                endTime: TimeInterval($0.endTimeSeconds),
                qualityScore: $0.qualityScore
            )
        }
    }

    // Uses the same multilingual/2240ms artifact layout as macOS Nemotron35ModelStore.
    // FluidAudio's native streaming manager also supplies token timings for iOS meetings.
    private func loadedNemotronManager(progress: (@Sendable (Double, String?) -> Void)?) async throws -> StreamingNemotronMultilingualAsrManager {
        let generation = modelGeneration
        while isLoadingNemotron {
            try await Task.sleep(for: .milliseconds(150))
            guard generation == modelGeneration else { throw CancellationError() }
        }
        try Task.checkCancellation()
        guard selectedModel == .nemotron35, generation == modelGeneration else { throw CancellationError() }
        if let nemotronManager { return nemotronManager }
        isLoadingNemotron = true
        defer { if generation == modelGeneration { isLoadingNemotron = false } }
        let directory = try localModelDirectory(for: .nemotron35)
        progress?(0.9, "Loading downloaded model...")
        let manager = StreamingNemotronMultilingualAsrManager()
        try await manager.loadModels(from: directory)
        try Task.checkCancellation()
        guard generation == modelGeneration else { throw CancellationError() }
        nemotronManager = manager
        progress?(1, "Nemotron 3.5 ready")
        return manager
    }

    private func transcribeWithNemotron(audioURL: URL,
        progress: (@Sendable (TranscriptionProgressUpdate) -> Void)?) async throws -> DetailedTranscriptionResult {
        let generation = modelGeneration
        let token = try await nemotronSessions.acquire()
        do {
            guard generation == modelGeneration else { throw CancellationError() }
            let result = try await transcribeExclusiveNemotron(audioURL: audioURL, progress: progress)
            await nemotronSessions.release(token)
            return result
        } catch {
            await nemotronSessions.release(token)
            throw error
        }
    }

    private func transcribeExclusiveNemotron(audioURL: URL,
        progress: (@Sendable (TranscriptionProgressUpdate) -> Void)?) async throws -> DetailedTranscriptionResult {
        let manager = try await loadedNemotronManager { fraction, message in
            progress?(.init(fractionCompleted: fraction, message: message))
        }
        await manager.reset()
        await manager.setPartialCallback { _ in }
        let file = try AVAudioFile(forReading: audioURL)
        let duration = Double(file.length) / file.processingFormat.sampleRate
        while file.framePosition < file.length {
            try Task.checkCancellation()
            let frames = AVAudioFrameCount(min(16_000, file.length - file.framePosition))
            guard let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: frames) else {
                throw CocoaError(.fileReadCorruptFile)
            }
            try file.read(into: buffer, frameCount: frames)
            guard buffer.frameLength > 0 else { break }
            _ = try await manager.process(audioBuffer: buffer)
            progress?(.init(fractionCompleted: Double(file.framePosition) / Double(max(file.length, 1)), message: "Transcribing"))
        }
        try Task.checkCancellation()
        let result = try await manager.finishWithTokenTimings()
        try Task.checkCancellation()
        return DetailedTranscriptionResult(text: result.text.trimmingCharacters(in: .whitespacesAndNewlines), duration: duration,
            tokens: result.timings.map { TimedTranscriptToken(token: $0.token, startTime: $0.startTime, endTime: $0.endTime, confidence: $0.confidence) })
    }

    private func loadedUnifiedManager(progress: (@Sendable (Double, String?) -> Void)?) async throws -> UnifiedAsrManager {
        let generation = modelGeneration
        while isLoadingUnified {
            try await Task.sleep(for: .milliseconds(150))
            guard generation == modelGeneration else { throw CancellationError() }
        }
        try Task.checkCancellation()
        let model = selectedModel
        guard let family = model.unifiedFamily, generation == modelGeneration else { throw CancellationError() }
        if let unifiedManager { return unifiedManager }
        isLoadingUnified = true
        defer { if generation == modelGeneration { isLoadingUnified = false } }
        let directory = try localModelDirectory(for: model)
        progress?(0.9, "Loading downloaded model...")
        let configuration = MLModelConfiguration()
        configuration.computeUnits = .cpuAndNeuralEngine
        let manager = UnifiedAsrManager(
            configuration: configuration,
            config: UnifiedConfig(family: family),
            encoderPrecision: .int8
        )
        try await manager.loadModels(from: directory)
        try Task.checkCancellation()
        guard generation == modelGeneration else { throw CancellationError() }
        unifiedManager = manager
        progress?(1, "\(model.shortName) ready")
        return manager
    }

    @available(iOS 18, *)
    private func loadedCohereEngine(
        for model: LocalTranscriptionModel,
        generation: UUID,
        progress: (@Sendable (Double, String?) -> Void)?
    ) async throws -> CohereV2MLXEngine {
        while isLoadingCohere {
            try await Task.sleep(for: .milliseconds(150))
            guard generation == modelGeneration, selectedModel == model else { throw CancellationError() }
        }
        try Task.checkCancellation()
        guard let variant = model.cohereVariant,
              generation == modelGeneration,
              selectedModel == model
        else { throw CancellationError() }
        if let existing = cohereEngine as? CohereV2MLXEngine, loadedCohereModel == model {
            return existing
        }
        isLoadingCohere = true
        defer { if generation == modelGeneration { isLoadingCohere = false } }
        let directory = try localModelDirectory(for: model)
        progress?(0.9, "Loading downloaded model...")
        // Keep one copy of the model in memory.
        cohereMetal = nil
        // Load safetensors on CPU into Apple Silicon unified memory so loading
        // never submits Metal GPU commands if the app transitions to background.
        let engine = try Stream.withNewDefaultStream(device: .cpu) {
            try CohereV2MLXEngine(variant: variant, directory: directory)
        }
        try Task.checkCancellation()
        guard generation == modelGeneration, selectedModel == model else { throw CancellationError() }
        cohereEngine = engine
        loadedCohereModel = model
        progress?(1, "\(model.shortName) ready")
        return engine
    }

    @available(iOS 18, *)
    private func transcribeWithCohere(
        audioURL: URL,
        progress: (@Sendable (TranscriptionProgressUpdate) -> Void)?
    ) async throws -> DetailedTranscriptionResult {
        let model = selectedModel
        let generation = modelGeneration
        guard model.cohereVariant != nil else { throw CancellationError() }
        await MLXGPUExecutionPolicy.shared.refreshAndObserve()
        try Task.checkCancellation()
        guard generation == modelGeneration, selectedModel == model else { throw CancellationError() }
        let samples = try AudioConverter().resampleAudioFile(audioURL)
        let mode: CohereTranscribeMode = MuesliPreferences.fillerWordRemovalEnabled ? .clean : .verbatim
        if #available(iOS 26, *),
           let result = try await transcribeWithCohereMetal(samples: samples, model: model, generation: generation,
                                                            mode: mode, progress: progress) {
            return result
        }
        let engine = try await loadedCohereEngine(for: model, generation: generation) { fraction, message in
            progress?(.init(fractionCompleted: fraction, message: message))
        }
        try Task.checkCancellation()
        guard generation == modelGeneration, selectedModel == model else { throw CancellationError() }
        progress?(.init(fractionCompleted: 0, message: "Transcribing"))
        let started = ContinuousClock.now
        let gpuAtStart = MLXGPUExecutionPolicy.shared.allowsGPU
        let output = try engine.transcribe(
            samples: samples,
            language: .defaultLanguage,
            mode: mode,
            wordTiming: true,
            gpuPolicy: MLXGPUExecutionPolicy.shared
        ) { fraction in
            progress?(.init(fractionCompleted: fraction, message: "Transcribing"))
        }
        try Task.checkCancellation()
        guard generation == modelGeneration, selectedModel == model else { throw CancellationError() }
        // Same fields as `cohere.metal`, so the two runtimes can be compared.
        KeyboardDiagnosticsLog.record("cohere.mlx", [
            "outcome": "used",
            "ms": String(Self.milliseconds(started.duration(to: .now))),
            "audio_ms": String(Int(Double(samples.count) / 16)),
            "gpu": gpuAtStart ? "1" : "0",
        ])
        progress?(.init(fractionCompleted: 1, message: "Transcription complete"))
        return DetailedTranscriptionResult(
            text: output.text.trimmingCharacters(in: .whitespacesAndNewlines),
            duration: Double(samples.count) / 16_000,
            tokens: output.tokens
        )
    }

    /// Nano on the Metal engine, loaded and warmed. Nil when Muesli isn't
    /// active, the model isn't Nano, its Metal weights aren't downloaded yet,
    /// or the engine failed to load here; Cohere then uses MLX. Asking also
    /// starts the weights download when it's needed.
    @available(iOS 26, *)
    private func loadedCohereMetal(
        for model: LocalTranscriptionModel,
        generation: UUID,
        progress: (@Sendable (Double, String?) -> Void)?
    ) async throws -> CohereNanoMetalEngine? {
        guard model == .cohereTranscribe2Nano, CohereNanoMetalSupport.isEnabled, !cohereMetalFailed else { return nil }
        // A model switch cancels preparation; don't start a download for the old model.
        try Task.checkCancellation()
        guard generation == modelGeneration, selectedModel == model else { throw CancellationError() }
        await MainActor.run { CohereMetalModelStore.shared.downloadIfNeeded() }
        guard CohereMetalModelStore.isReady else { return nil }
        await MLXGPUExecutionPolicy.shared.refreshAndObserve()
        guard MLXGPUExecutionPolicy.shared.allowsGPU else { return nil }
        while isLoadingCohere {
            try await Task.sleep(for: .milliseconds(150))
            guard generation == modelGeneration, selectedModel == model else { throw CancellationError() }
        }
        try Task.checkCancellation()
        guard generation == modelGeneration, selectedModel == model else { throw CancellationError() }
        if let existing = cohereMetal as? CohereNanoMetalEngine, loadedCohereModel == model {
            return existing
        }
        isLoadingCohere = true
        defer { if generation == modelGeneration { isLoadingCohere = false } }
        progress?(0.9, "Loading downloaded model...")
        // Keep one copy of the model in memory.
        if cohereEngine != nil {
            cohereEngine = nil
            MLX.Memory.clearCache()
        }
        let started = ContinuousClock.now
        let engine: CohereNanoMetalEngine
        do {
            engine = try CohereNanoMetalEngine(directory: CohereMetalModelStore.directory)
            try MLXGPUExecutionPolicy.shared.withGPUPermission(synchronizeOnExit: {}) { try engine.warm() }
        } catch let error where error is CohereGPUInterruptedError || !MLXGPUExecutionPolicy.shared.allowsGPU {
            // Muesli left the foreground while loading; MLX takes this one.
            return nil
        } catch {
            cohereMetalFailed = true
            KeyboardDiagnosticsLog.record("cohere.metal", [
                "outcome": "load_failed",
                "error": String(describing: type(of: error)),
            ])
            return nil
        }
        try Task.checkCancellation()
        guard generation == modelGeneration, selectedModel == model else { throw CancellationError() }
        cohereMetal = engine
        loadedCohereModel = model
        KeyboardDiagnosticsLog.record("cohere.metal", [
            "outcome": "loaded",
            "load_ms": String(Self.milliseconds(started.duration(to: .now))),
        ])
        progress?(1, "\(model.shortName) ready")
        return engine
    }

    /// Transcribes with the Metal engine one chunk at a time, or returns nil
    /// when that engine can't be used. If Muesli leaves the foreground part
    /// way through, the rest of the file goes to MLX on the CPU, so a meeting
    /// or keyboard dictation still finishes.
    @available(iOS 26, *)
    private func transcribeWithCohereMetal(
        samples: [Float],
        model: LocalTranscriptionModel,
        generation: UUID,
        mode: CohereTranscribeMode,
        progress: (@Sendable (TranscriptionProgressUpdate) -> Void)?
    ) async throws -> DetailedTranscriptionResult? {
        // Held only here, so it can be released before MLX loads.
        var metal = try await loadedCohereMetal(for: model, generation: generation) { fraction, message in
            progress?(.init(fractionCompleted: fraction, message: message))
        }
        if metal == nil { return nil }
        let started = ContinuousClock.now
        progress?(.init(fractionCompleted: 0, message: "Transcribing"))
        let ranges = CohereTranscribeUtils.pauseAlignedChunkRanges(
            samples: samples, maxChunkSamples: CohereNanoMetalSupport.maxChunkSamples)
        let total = Double(max(samples.count, 1))
        var outputs: [(text: String, tokens: [TimedTranscriptToken]?)] = []
        var next = 0
        while next < ranges.count {
            try Task.checkCancellation()
            guard generation == modelGeneration, selectedModel == model else { throw CancellationError() }
            let range = ranges[next]
            guard let engine = metal else { break }
            do {
                // didEnterBackground waits for a chunk in flight, so Metal
                // never runs in the background.
                let output = try MLXGPUExecutionPolicy.shared.withGPUPermission(synchronizeOnExit: {}) {
                    try engine.transcribe(samples[range], startSample: range.lowerBound, language: .defaultLanguage,
                                          mode: mode, wordTiming: true)
                }
                outputs.append(output)
                next += 1
                progress?(.init(fractionCompleted: Double(range.upperBound) / total, message: "Transcribing"))
            } catch let error where error is CohereGPUInterruptedError || !MLXGPUExecutionPolicy.shared.allowsGPU {
                // Muesli left the foreground, before or during this chunk,
                // and iOS refuses GPU work in the background.
                break
            }
        }
        let metalMilliseconds = Self.milliseconds(started.duration(to: .now))
        if next < ranges.count {
            // Free the Metal copy before MLX loads, so only one is in memory.
            metal = nil
            let start = ranges[next].lowerBound
            let mlx = try await loadedCohereEngine(for: model, generation: generation, progress: nil)
            try Task.checkCancellation()
            guard generation == modelGeneration, selectedModel == model else { throw CancellationError() }
            let done = Double(start) / total
            let rest = try mlx.transcribe(
                samples: Array(samples[start...]),
                language: .defaultLanguage,
                mode: mode,
                wordTiming: true,
                gpuPolicy: MLXGPUExecutionPolicy.shared
            ) { fraction in
                progress?(.init(fractionCompleted: done + (1 - done) * fraction, message: "Transcribing"))
            }
            let offset = Double(start) / 16_000
            let shifted = rest.tokens.map {
                TimedTranscriptToken(token: $0.token, startTime: $0.startTime + offset,
                                     endTime: $0.endTime + offset, confidence: $0.confidence)
            }
            outputs.append((rest.text, shifted.isEmpty ? nil : shifted))
        }
        let joined = CohereTranscribeUtils.joinChunkTranscriptsWithTimings(outputs)
        KeyboardDiagnosticsLog.record("cohere.metal", [
            "outcome": next < ranges.count ? "moved_to_mlx" : "used",
            "ms": String(metalMilliseconds),
            "audio_ms": String(Int(Double(samples.count) / 16)),
            "chunks": String(ranges.count),
            "chunks_on_metal": String(next),
        ])
        progress?(.init(fractionCompleted: 1, message: "Transcription complete"))
        return DetailedTranscriptionResult(
            text: joined.text.trimmingCharacters(in: .whitespacesAndNewlines),
            duration: Double(samples.count) / 16_000,
            tokens: joined.tokens
        )
    }

    private static func milliseconds(_ duration: Duration) -> Int {
        Int(duration.components.seconds * 1_000 + duration.components.attoseconds / 1_000_000_000_000_000)
    }

    /// Canary transcribes in one language: the phone's preferred language, if
    /// Canary has it, otherwise English. `Locale.current` would always be
    /// English, because the app is only localized in English. Translation
    /// isn't offered on iOS yet.
    static func canaryLanguage(preferredLanguages: [String] = Locale.preferredLanguages) -> CanaryLanguage {
        preferredLanguages.first
            .flatMap { Locale.Language(identifier: $0).languageCode }
            .flatMap { CanaryLanguage(rawValue: $0.identifier) } ?? .english
    }

    private func loadedCanaryManager(progress: (@Sendable (Double, String?) -> Void)?) async throws -> CanaryManager {
        let generation = modelGeneration
        while isLoadingCatalogModel {
            try await Task.sleep(for: .milliseconds(150))
            guard generation == modelGeneration else { throw CancellationError() }
        }
        try Task.checkCancellation()
        guard selectedModel == .canary1bV2, generation == modelGeneration else { throw CancellationError() }
        if let canaryManager { return canaryManager }
        isLoadingCatalogModel = true
        defer { if generation == modelGeneration { isLoadingCatalogModel = false } }
        let directory = try localModelDirectory(for: .canary1bV2)
        progress?(0.9, "Loading downloaded model...")
        let language = Self.canaryLanguage()
        let manager = try CanaryManager(models: CanaryModels.load(from: directory), source: language, target: language)
        try Task.checkCancellation()
        guard generation == modelGeneration else { throw CancellationError() }
        canaryManager = manager
        progress?(1, "Canary ready")
        return manager
    }

    private func transcribeWithCanary(audioURL: URL,
        progress: (@Sendable (TranscriptionProgressUpdate) -> Void)?) async throws -> DetailedTranscriptionResult {
        let manager = try await loadedCanaryManager { fraction, message in
            progress?(.init(fractionCompleted: fraction, message: message))
        }
        progress?(.init(fractionCompleted: 0, message: "Transcribing"))
        let samples = try AudioConverter().resampleAudioFile(audioURL)
        let text = try await manager.transcribe(audio: samples)
        try Task.checkCancellation()
        progress?(.init(fractionCompleted: 1, message: "Transcription complete"))
        return DetailedTranscriptionResult(
            text: text.trimmingCharacters(in: .whitespacesAndNewlines),
            duration: Double(samples.count) / 16_000,
            tokens: []
        )
    }

    private func loadedFluidSpeech(onCPU: Bool, progress: (@Sendable (Double, String?) -> Void)?) async throws -> FluidSpeechMLX {
        let generation = modelGeneration
        while isLoadingCatalogModel {
            try await Task.sleep(for: .milliseconds(150))
            guard generation == modelGeneration else { throw CancellationError() }
        }
        try Task.checkCancellation()
        guard selectedModel == .fluidSpeechPro, generation == modelGeneration else { throw CancellationError() }
        if let fluidSpeech { return fluidSpeech }
        isLoadingCatalogModel = true
        defer { if generation == modelGeneration { isLoadingCatalogModel = false } }
        let directory = try localModelDirectory(for: .fluidSpeechPro)
        progress?(0.9, "Loading downloaded model...")
        let model = try Stream.withNewDefaultStream(device: onCPU ? .cpu : .gpu) {
            try FluidSpeechMLX(directory: directory)
        }
        try Task.checkCancellation()
        guard generation == modelGeneration else { throw CancellationError() }
        fluidSpeech = model
        progress?(1, "Fluid Speech Pro ready")
        return model
    }

    /// Fluid Speech Pro decodes up to a minute at a time. Longer audio is split
    /// into one-minute windows that overlap by two seconds, and the words the
    /// next window repeats are dropped, as on the Mac.
    private func transcribeWithFluidSpeech(audioURL: URL,
        progress: (@Sendable (TranscriptionProgressUpdate) -> Void)?) async throws -> DetailedTranscriptionResult {
        let onCPU = await Self.isInBackground()
        let samples = try AudioConverter().resampleAudioFile(audioURL)
        let model = try await loadedFluidSpeech(onCPU: onCPU) { fraction, message in
            progress?(.init(fractionCompleted: fraction, message: message))
        }
        progress?(.init(fractionCompleted: 0, message: "Transcribing"))
        let window = 16_000 * 60
        let hop = window - 16_000 * 2
        var parts: [String] = []
        var previous = ""
        var start = 0
        repeat {
            try Task.checkCancellation()
            let end = min(start + window, samples.count)
            // Checked per window: if Muesli leaves the foreground, the rest
            // runs on the CPU, since iOS blocks GPU work in the background.
            let next = try Stream.withNewDefaultStream(device: GPUForeground.isActive ? .gpu : .cpu) {
                try model.transcribe(samples: Array(samples[start..<end]))
            }
            let addition = Self.removingOverlap(previous: previous, next: next)
            if !addition.isEmpty { parts.append(addition) }
            previous = String(next.suffix(400))
            progress?(.init(fractionCompleted: Double(end) / Double(max(samples.count, 1)), message: "Transcribing"))
            if end == samples.count { break }
            start += hop
        } while true
        let text = parts.joined(separator: " ")
        MLX.Memory.clearCache()
        return DetailedTranscriptionResult(
            text: text.trimmingCharacters(in: .whitespacesAndNewlines),
            duration: Double(samples.count) / 16_000,
            tokens: []
        )
    }

    /// Drops the start of `next` that repeats the end of `previous`, comparing
    /// up to 16 whole words while ignoring case and punctuation.
    static func removingOverlap(previous: String, next: String) -> String {
        func key(_ word: Substring) -> String {
            word.lowercased().filter { $0.isLetter || $0.isNumber }
        }
        let old = previous.split(whereSeparator: \.isWhitespace).suffix(16).map(key)
        let new = next.split(whereSeparator: \.isWhitespace)
        for count in stride(from: min(16, old.count, new.count), through: 1, by: -1) {
            let prefix = new.prefix(count).map(key)
            guard prefix.contains(where: { !$0.isEmpty }), Array(old.suffix(count)) == prefix else { continue }
            return new.dropFirst(count).joined(separator: " ")
        }
        return next
    }

    /// Also starts keeping `GPUForeground` current, which the window loop
    /// reads before each window.
    @MainActor private static func isInBackground() -> Bool {
        GPUForeground.startObserving()
        return !GPUForeground.isActive
    }

    // Redux avoids its unsupported 2-bit ANE path, as on macOS. Phonon uses
    // CPU on iPhone: macOS's GPU warmup was terminated on-device, and GPU
    // inference is unavailable when dictating from the keyboard in another app.
    static func encoderComputeUnits(for model: LocalTranscriptionModel) -> MLComputeUnits? {
        model == .parakeetRedux || model == .phonon25 ? .cpuOnly : nil
    }

    private func loadedManager(progress: (@Sendable (Double, String?) -> Void)?) async throws -> AsrManager {
        let generation = modelGeneration
        while isLoadingManager {
            try await Task.sleep(for: .milliseconds(150))
            guard generation == modelGeneration else { throw CancellationError() }
        }
        try Task.checkCancellation()
        guard generation == modelGeneration else { throw CancellationError() }
        if let manager { return manager }
        isLoadingManager = true
        defer { if generation == modelGeneration { isLoadingManager = false } }

        let model = selectedModel
        guard let asrVersion = model.asrVersion else {
            throw TranscriptionEngineError.unsupportedOfflineModel(model.shortName)
        }
        let modelDirectory = try localModelDirectory(for: model)
        progress?(0.88, "Loading downloaded model...")
        let models = try await Self.loadLocalAsrModels(from: modelDirectory, version: asrVersion, encoderComputeUnits: Self.encoderComputeUnits(for: model))
        progress?(1.0, "Preparing model for this \(DeviceKind.name)...")
        let manager = AsrManager(config: .default)
        let loadHeartbeat = Self.modelLoadHeartbeatTask(
            progress: progress,
            message: "Preparing model for this \(DeviceKind.name)..."
        )
        defer {
            loadHeartbeat?.cancel()
        }
        try await manager.loadModels(models)
        // Match macOS's readiness contract: complete the first inference before recording.
        if model == .phonon25 {
            var state = TdtDecoderState.make(decoderLayers: await manager.decoderLayerCount)
            _ = try await manager.transcribe([Float](repeating: 0, count: 16_000), decoderState: &state)
        }
        try Task.checkCancellation()
        guard generation == modelGeneration else { throw CancellationError() }
        self.manager = manager
        progress?(1.0, "\(model.shortName) ready")
        return manager
    }

    private func loadedStreamingManager(
        progress: (@Sendable (Double, String?) -> Void)?
    ) async throws -> StreamingEouAsrManager {
        if let streamingManager {
            return streamingManager
        }

        while isLoadingStreamingManager {
            try await Task.sleep(for: .milliseconds(150))
            if let streamingManager {
                return streamingManager
            }
        }

        isLoadingStreamingManager = true
        defer {
            isLoadingStreamingManager = false
        }

        let model = selectedModel
        guard let variant = model.streamingVariant, let chunkSize = variant.eouChunkSize else {
            throw TranscriptionEngineError.unsupportedStreamingModel(model.shortName)
        }
        let modelDirectory = try localModelDirectory(for: model)

        let manager = StreamingEouAsrManager(chunkSize: chunkSize)
        progress?(0.9, "Loading downloaded model...")
        try await manager.loadModels(from: modelDirectory)
        self.streamingManager = manager
        progress?(1.0, "\(model.shortName) ready")
        return manager
    }

    private func loadedWhisperRuntime(
        progress: (@Sendable (Double, String?) -> Void)?
    ) async throws -> WhisperKitTranscriptionRuntime {
        if let whisperRuntime, loadedWhisperModel == selectedModel {
            return whisperRuntime
        }

        while isLoadingWhisperRuntime {
            try await Task.sleep(for: .milliseconds(150))
            if let whisperRuntime, loadedWhisperModel == selectedModel {
                return whisperRuntime
            }
        }

        let model = selectedModel
        guard let variant = model.whisperVariant else {
            throw TranscriptionEngineError.unsupportedOfflineModel(model.shortName)
        }
        _ = try localModelDirectory(for: model)

        isLoadingWhisperRuntime = true
        defer {
            isLoadingWhisperRuntime = false
        }

        let runtime = WhisperKitTranscriptionRuntime()
        do {
            try await runtime.load(variant: variant, progress: progress)
            try Task.checkCancellation()
            guard selectedModel == model else { throw CancellationError() }
            whisperRuntime = runtime
            loadedWhisperModel = model
            return runtime
        } catch {
            await runtime.unload()
            throw error
        }
    }

    private func loadedTinyASRRuntime(
        progress: (@Sendable (Double, String?) -> Void)?
    ) async throws -> TinyASRRuntime {
        let generation = modelGeneration
        let pack = TinyASRPreferences.selectedPack()
        while isLoadingTinyASR {
            try await Task.sleep(for: .milliseconds(100))
            guard generation == modelGeneration else { throw CancellationError() }
        }
        try Task.checkCancellation()
        guard selectedModel == .tinyASR, generation == modelGeneration else { throw CancellationError() }
        if let tinyASRRuntime, loadedTinyASRPackID == pack.id {
            return tinyASRRuntime
        }
        isLoadingTinyASR = true
        defer { if generation == modelGeneration { isLoadingTinyASR = false } }
        let directory = try localModelDirectory(for: .tinyASR)
        progress?(0.9, "Loading TinyASR (\(pack.id))...")
        let runtime = try await Task.detached(priority: .userInitiated) {
            try TinyASRModelLoader.loadRuntime(from: directory, packID: pack.id)
        }.value
        try Task.checkCancellation()
        guard generation == modelGeneration else { throw CancellationError() }
        tinyASRRuntime = runtime
        loadedTinyASRPackID = pack.id
        progress?(1.0, "TinyASR ready")
        return runtime
    }

    private func transcribeWithTinyASR(
        audioURL: URL,
        progress: (@Sendable (TranscriptionProgressUpdate) -> Void)?
    ) async throws -> DetailedTranscriptionResult {
        let generation = modelGeneration
        let token = try await tinyASRSessions.acquire()
        do {
            guard generation == modelGeneration else { throw CancellationError() }
            let result = try await transcribeExclusiveTinyASR(audioURL: audioURL, progress: progress)
            await tinyASRSessions.release(token)
            return result
        } catch {
            await tinyASRSessions.release(token)
            throw error
        }
    }

    private func transcribeExclusiveTinyASR(
        audioURL: URL,
        progress: (@Sendable (TranscriptionProgressUpdate) -> Void)?
    ) async throws -> DetailedTranscriptionResult {
        let runtime = try await loadedTinyASRRuntime { fraction, message in
            progress?(.init(fractionCompleted: fraction, message: message))
        }
        try Task.checkCancellation()
        let samples = try AudioConverter().resampleAudioFile(audioURL)
        let pack = TinyASRPreferences.selectedPack()
        let languageOverride = TinyASRPreferences.languageOverride(for: pack)
        let context = Self.tinyASRCustomDictionaryContext()
        progress?(.init(fractionCompleted: 0, message: "Transcribing"))
        let cancelFlag = TinyASRCancelFlag()
        let result: TinyASRTranscription = try await withTaskCancellationHandler {
            try await Task.detached(priority: .userInitiated) {
                try runtime.transcribeFile(
                    samples: samples,
                    language: languageOverride,
                    beam: 0,
                    context: context,
                    isCancelled: { cancelFlag.isCancelled },
                    progress: { fraction in
                        progress?(.init(fractionCompleted: Double(fraction), message: "Transcribing"))
                    }
                )
            }.value
        } onCancel: {
            cancelFlag.cancel()
        }
        try Task.checkCancellation()
        progress?(.init(fractionCompleted: 1, message: "Transcription complete"))
        return DetailedTranscriptionResult(
            text: result.text.trimmingCharacters(in: .whitespacesAndNewlines),
            duration: Double(samples.count) / Double(TinyASRRuntime.sampleRate),
            tokens: Self.timedTokens(from: result.words)
        )
    }

    /// Converts TinyASR word outputs into `TimedTranscriptToken`s matching
    /// `MeetingTranscriptFormatter`'s leading-whitespace word-boundary contract.
    /// Paragraph/line break tokens are omitted and force a word boundary on the next word;
    /// joined sub-word units (e.g. CJK characters, Khmer syllables) omit the leading space.
    nonisolated static func timedTokens(from words: [TinyASRWord]) -> [TimedTranscriptToken] {
        var tokens: [TimedTranscriptToken] = []
        tokens.reserveCapacity(words.count)
        var forceNewWord = true

        for word in words {
            let trimmed = word.text.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty {
                forceNewWord = true
                continue
            }
            let tokenText = (!word.join || forceNewWord) ? " \(word.text)" : word.text
            tokens.append(TimedTranscriptToken(
                token: tokenText,
                startTime: word.start,
                endTime: word.end,
                confidence: 1.0
            ))
            forceNewWord = false
        }
        return tokens
    }

    private nonisolated static func tinyASRCustomDictionaryContext() -> TinyASRContext? {
        guard MuesliPreferences.customDictionaryEnabled,
              let words = try? SharedStore().customWords() else { return nil }
        return TinyASRModelLoader.contextBiasing(from: words, enabled: true)
    }

    private nonisolated static func extract16kMonoFloats(from buffer: AVAudioPCMBuffer) throws -> [Float] {
        guard buffer.frameLength > 0 else { return [] }
        if buffer.format.sampleRate == Double(TinyASRRuntime.sampleRate),
           buffer.format.channelCount == 1,
           buffer.format.commonFormat == .pcmFormatFloat32,
           let channel = buffer.floatChannelData?[0] {
            return Array(UnsafeBufferPointer(start: channel, count: Int(buffer.frameLength)))
        }
        return try AudioConverter().resampleBuffer(buffer)
    }

    private func localModelDirectory(for model: LocalTranscriptionModel) throws -> URL {
        guard ModelBackgroundDownloadService.isModelDownloaded(model),
              let directory = ModelBackgroundDownloadService.storageDirectory(for: model)
        else {
            throw TranscriptionEngineError.modelNotDownloaded(model.shortName)
        }
        return directory
    }

    private static func loadLocalAsrModels(
        from directory: URL,
        version: AsrModelVersion,
        encoderComputeUnits: MLComputeUnits? = nil
    ) async throws -> AsrModels {
        do {
            return try await ParakeetModelLoading.loadAsrModels(
                from: directory,
                version: version,
                encoderComputeUnits: encoderComputeUnits
            )
        } catch ParakeetModelLoading.LoadError.unsupportedVersion {
            throw TranscriptionEngineError.unsupportedOfflineModel("Parakeet")
        } catch ParakeetModelLoading.LoadError.invalidVocabulary {
            throw TranscriptionEngineError.invalidLocalVocabulary
        }
    }

    static func decodeParakeetVocabulary(_ data: Data) throws -> [Int: String] {
        do {
            return try ParakeetModelLoading.decodeVocabulary(data)
        } catch ParakeetModelLoading.LoadError.invalidVocabulary {
            throw TranscriptionEngineError.invalidLocalVocabulary
        }
    }

    private func transcribeWithWhisperKit(
        audioURL: URL,
        progress: (@Sendable (TranscriptionProgressUpdate) -> Void)?
    ) async throws -> DetailedTranscriptionResult {
        let runtime = try await loadedWhisperRuntime { fraction, message in
            progress?(.init(fractionCompleted: fraction, message: message))
        }
        progress?(.init(fractionCompleted: 0, message: "Transcribing with WhisperKit"))
        let text = try await runtime.transcribe(audioURL: audioURL)
        let duration: TimeInterval
        if let audioFile = try? AVAudioFile(forReading: audioURL),
           audioFile.fileFormat.sampleRate > 0 {
            duration = Double(audioFile.length) / audioFile.fileFormat.sampleRate
        } else {
            duration = 0
        }
        progress?(.init(fractionCompleted: 1, message: "Transcription complete"))
        return DetailedTranscriptionResult(text: text, duration: duration, tokens: [])
    }

    private func transcribeWithStreamingManager(
        audioURL: URL,
        progress: (@Sendable (TranscriptionProgressUpdate) -> Void)? = nil
    ) async throws -> DetailedTranscriptionResult {
        let manager = try await loadedStreamingManager { fraction, status in
            progress?(.init(fractionCompleted: fraction, message: status))
        }
        await manager.reset()

        let audioFile = try AVAudioFile(forReading: audioURL)
        let duration = audioFile.fileFormat.sampleRate > 0
            ? Double(audioFile.length) / audioFile.fileFormat.sampleRate
            : 0
        let framesPerRead: AVAudioFrameCount = 16_000

        while audioFile.framePosition < audioFile.length {
            let remaining = audioFile.length - audioFile.framePosition
            let framesToRead = AVAudioFrameCount(min(Int64(framesPerRead), remaining))
            guard framesToRead > 0,
                  let buffer = AVAudioPCMBuffer(
                    pcmFormat: audioFile.processingFormat,
                    frameCapacity: framesToRead
                  )
            else {
                break
            }
            try audioFile.read(into: buffer, frameCount: framesToRead)
            guard buffer.frameLength > 0 else { break }
            _ = try await manager.process(audioBuffer: buffer)
            let fraction = audioFile.length > 0
                ? Double(audioFile.framePosition) / Double(audioFile.length)
                : nil
            progress?(.init(fractionCompleted: fraction, message: "Processing audio"))
            try Task.checkCancellation()
        }

        let text = try await manager.finish()
        progress?(.init(fractionCompleted: 1, message: "Transcription complete"))
        return DetailedTranscriptionResult(
            text: text.trimmingCharacters(in: .whitespacesAndNewlines),
            duration: duration,
            tokens: []
        )
    }

    private func loadedDiarizationRuntime() -> FluidAudioDiarizationRuntime {
        if let diarizationRuntime {
            return diarizationRuntime
        }
        let runtime = FluidAudioDiarizationRuntime()
        diarizationRuntime = runtime
        return runtime
    }

    private nonisolated static func modelLoadHeartbeatTask(
        progress: (@Sendable (Double, String?) -> Void)?,
        message: String
    ) -> Task<Void, Never>? {
        guard let progress else { return nil }
        return Task.detached(priority: .utility) {
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(10))
                guard !Task.isCancelled else { return }
                progress(1, message)
            }
        }
    }

    private nonisolated static func shouldObserveOfflineProgress(for audioURL: URL) -> Bool {
        guard let audioFile = try? AVAudioFile(forReading: audioURL),
              audioFile.fileFormat.sampleRate > 0 else {
            return true
        }
        return Double(audioFile.length) / audioFile.fileFormat.sampleRate > 15
    }
}

private final class TinyASRCancelFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false

    var isCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancelled
    }

    func cancel() {
        lock.lock()
        cancelled = true
        lock.unlock()
    }
}

private enum TranscriptionEngineError: LocalizedError {
    case invalidLocalVocabulary
    case modelNotDownloaded(String)
    case unsupportedOfflineModel(String)
    case unsupportedStreamingModel(String)

    var errorDescription: String? {
        switch self {
        case .invalidLocalVocabulary:
            "The downloaded transcription vocabulary is invalid. Download the model again."
        case .modelNotDownloaded(let modelName):
            "\(modelName) is still downloading. Open Models to check its progress."
        case .unsupportedOfflineModel(let modelName):
            "\(modelName) does not support offline transcription."
        case .unsupportedStreamingModel(let modelName):
            "\(modelName) does not support realtime streaming."
        }
    }
}

private actor FluidAudioDiarizationRuntime {
    nonisolated(unsafe) private var manager: OfflineDiarizerManager?

    func process(audioURL: URL) async throws -> DiarizationResult {
        let manager = try await loadedManager()
        return try await manager.process(audioURL)
    }

    private func loadedManager() async throws -> OfflineDiarizerManager {
        if let manager {
            return manager
        }
        let manager = OfflineDiarizerManager()
        try await manager.prepareModels()
        self.manager = manager
        return manager
    }
}

struct DetailedTranscriptionResult: Sendable, Equatable {
    let text: String
    let duration: TimeInterval
    let tokens: [TimedTranscriptToken]
}

struct TimedTranscriptToken: Codable, Sendable, Equatable {
    let token: String
    let startTime: TimeInterval
    let endTime: TimeInterval
    let confidence: Float
}

struct SpeakerDiarizationSegment: Codable, Sendable, Equatable {
    let speakerID: String
    let startTime: TimeInterval
    let endTime: TimeInterval
    let qualityScore: Float
}

/// Gates Metal GPU command submission against iOS app lifecycle transitions.
/// Every GPU `eval` runs inside `withGPUPermission`, which atomically checks
/// foreground state and tracks in-flight GPU work. `willResignActive` revokes new
/// submissions immediately, and `didEnterBackground` waits for any in-flight GPU
/// step to finish and synchronize before returning so Metal never runs in the background.
final class MLXGPUExecutionPolicy: @unchecked Sendable {
    static let shared = MLXGPUExecutionPolicy()

    private let condition = NSCondition()
    private var isGPUAllowed = false
    private var inFlightGPUOps = 0
    @MainActor private var isObserving = false

    init(initialAllowsGPU: Bool = false) {
        self.isGPUAllowed = initialAllowsGPU
    }

    var allowsGPU: Bool {
        #if targetEnvironment(simulator)
        return false
        #else
        condition.lock()
        defer { condition.unlock() }
        return isGPUAllowed
        #endif
    }

    /// Executes `body` only while foreground GPU work is permitted, keeping
    /// `didEnterBackground` blocked until the GPU step finishes and synchronizes.
    func withGPUPermission<T>(
        synchronizeOnExit: () -> Void = {
            Stream.gpu.synchronize()
            MLX.Memory.clearCache()
        },
        _ body: () throws -> T
    ) throws -> T {
        condition.lock()
        guard isGPUAllowed else {
            condition.unlock()
            throw CohereGPUInterruptedError()
        }
        inFlightGPUOps += 1
        condition.unlock()

        defer {
            condition.lock()
            let shouldDrain = !isGPUAllowed
            condition.unlock()
            if shouldDrain {
                synchronizeOnExit()
            }
            condition.lock()
            inFlightGPUOps -= 1
            if inFlightGPUOps == 0 {
                condition.broadcast()
            }
            condition.unlock()
        }

        return try body()
    }

    func revokeGPU() {
        condition.lock()
        isGPUAllowed = false
        condition.unlock()
    }

    func revokeGPUAndDrain() {
        condition.lock()
        isGPUAllowed = false
        while inFlightGPUOps > 0 {
            condition.wait()
        }
        condition.unlock()
    }

    func allowGPU() {
        condition.lock()
        isGPUAllowed = true
        condition.unlock()
    }

    @MainActor
    func refreshAndObserve() {
        #if targetEnvironment(simulator)
        revokeGPU()
        #else
        if !isObserving {
            isObserving = true
            let center = NotificationCenter.default
            center.addObserver(
                forName: UIApplication.willResignActiveNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                self?.revokeGPU()
            }
            center.addObserver(
                forName: UIApplication.didEnterBackgroundNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                self?.revokeGPUAndDrain()
            }
            center.addObserver(
                forName: UIApplication.didBecomeActiveNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                self?.allowGPU()
            }
        }
        if UIApplication.shared.applicationState == .active {
            allowGPU()
        } else {
            revokeGPU()
        }
        #endif
    }
}
