import Foundation
import Hub
import MLX
import MLXLLM
import MLXLMCommon
import Qwen35Metal
import Tokenizers
import os
import UIKit

/// Runs the Muesli cleanup fine-tune on the macOS Metal engine, or on MLX when
/// that engine can't load. The model loads on first use and stays in memory
/// until `unload()` or a memory warning.
actor QwenCleanupEngine {
    static let shared = QwenCleanupEngine()

    struct Output: Sendable {
        let raw: String
        let text: String
        let didFallback: Bool
        let seconds: Double
        let loadSeconds: Double
        let inputTokens: Int
        let outputTokens: Int
        /// "metal" or "mlx".
        let runtime: String
    }

    private var container: ModelContainer?
    private var loadedFrom: URL?
    /// A load that's still running, so prewarm and cleanup share it instead
    /// of each loading the 800 MB model.
    private var loading: (directory: URL, task: Task<ModelContainer, Error>)?
    /// Bumped by `unload()`, so work that started before it doesn't put the
    /// model back afterwards.
    private var generation = 0
    /// The model's state after reading the fixed instructions that start
    /// every prompt, so each cleanup only processes the dictated text.
    private var prefix: PrefixCache?
    /// The Metal engine and the directory it was loaded from. Used instead of
    /// MLX whenever it loads.
    private var metal: (directory: URL, engine: QwenCleanupMetal)?
    /// The directory the Metal engine failed to load from, so later cleanups
    /// go straight to MLX.
    private var metalFailed: URL?

    /// Longest generation, in tokens. Matches macOS.
    private let maxTokens = 1024

    func unload() {
        generation += 1
        loading = nil
        container = nil
        loadedFrom = nil
        prefix = nil
        metal = nil
        metalFailed = nil
        MLX.Memory.clearCache()
    }

    /// Loads the model and reads the fixed instructions, if not done yet.
    func prepare(directory: URL) async throws {
        if try await metalEngine(directory) != nil { return }
        let container = try await loadIfNeeded(directory)
        _ = try await prefixCache(container)
    }

    /// Thrown when Muesli leaves the foreground, where iOS refuses GPU work
    /// and MLX would stop the app.
    struct LeftForeground: Error {}

    func clean(_ text: String, directory: URL) async throws -> Output {
        let start = Date()
        if let metal = try await metalEngine(directory) {
            let loadSeconds = Date().timeIntervalSince(start)
            guard GPUForeground.isActive else { throw LeftForeground() }
            let generated: QwenCleanupMetal.Generation
            do {
                generated = try metal.generate(text, maxTokens: maxTokens)
            } catch Qwen35MetalError.commandBufferFailed where !GPUForeground.isActive {
                // iOS refuses GPU work once Muesli leaves the foreground.
                throw LeftForeground()
            }
            try Task.checkCancellation()
            let verdict = TranscriptCleanupPrompt.check(generated.raw, input: text, generationCompleted: generated.completed)
            return Output(raw: generated.raw, text: verdict.text, didFallback: verdict.didFallback,
                          seconds: Date().timeIntervalSince(start), loadSeconds: loadSeconds,
                          inputTokens: generated.inputTokens, outputTokens: generated.outputTokens,
                          runtime: "metal")
        }
        let container = try await loadIfNeeded(directory)
        let prefix = try await prefixCache(container)
        let loadSeconds = Date().timeIntervalSince(start)
        let prompt = TranscriptCleanupPrompt.modelInput(text)
        let maxTokens = maxTokens
        let generated = try await container.perform { context in
            let ids = context.tokenizer.encode(text: prompt, addSpecialTokens: false)
            let parameters = GenerateParameters(maxTokens: maxTokens, temperature: 0, topK: 1)
            // Reuse the instructions' state when the prompt starts with exactly
            // those tokens; otherwise read the whole prompt.
            let input: [Int]
            let cache: [any KVCache]
            if ids.count > prefix.ids.count, Array(ids.prefix(prefix.ids.count)) == prefix.ids {
                input = Array(ids[prefix.ids.count...])
                cache = prefix.cache.map { $0.copy() }
            } else {
                input = ids
                cache = try context.model.newCache(parameters: parameters)
            }
            let stream = try MLXLMCommon.generateTokens(
                input: LMInput(tokens: MLXArray(input)), cache: cache, parameters: parameters, context: context)
            var tokens: [Int] = []
            var completion: GenerateCompletionInfo?
            for await event in stream {
                guard GPUForeground.isActive else { throw LeftForeground() }
                switch event {
                case .token(let id): tokens.append(id)
                case .info(let info): completion = info
                }
            }
            try Task.checkCancellation()
            let raw = context.tokenizer.decode(tokenIds: tokens, skipSpecialTokens: false)
            return (raw, input.count, tokens.count, completion?.stopReason == .stop)
        }
        let (raw, inputTokens, outputTokens, completed) = generated
        let verdict = TranscriptCleanupPrompt.check(raw, input: text, generationCompleted: completed)
        return Output(raw: raw, text: verdict.text, didFallback: verdict.didFallback,
                      seconds: Date().timeIntervalSince(start), loadSeconds: loadSeconds,
                      inputTokens: inputTokens, outputTokens: outputTokens, runtime: "mlx")
    }

    /// The Metal engine, loaded and warmed on first use. Nil when it can't load
    /// here, or `MUESLI_CLEANUP_RUNTIME=mlx` asks for MLX (same switch as
    /// macOS); cleanup then uses MLX.
    private func metalEngine(_ directory: URL) async throws -> QwenCleanupMetal? {
        if let metal, metal.directory == directory { return metal.engine }
        guard metalFailed != directory,
              ProcessInfo.processInfo.environment["MUESLI_CLEANUP_RUNTIME"]?.lowercased() != "mlx"
        else { return nil }
        guard GPUForeground.isActive else { throw LeftForeground() }
        let started = generation
        let engine: QwenCleanupMetal
        do {
            let tokenizer = try await CleanupTokenizerLoader().load(from: directory)
            try Task.checkCancellation()
            guard generation == started else { throw CancellationError() }
            // Prewarm and a cleanup can both get here; the engine loads
            // without suspending, so only the first one builds it.
            if let metal, metal.directory == directory { return metal.engine }
            engine = try QwenCleanupMetal(directory: directory, tokenizer: tokenizer)
            guard GPUForeground.isActive else { throw LeftForeground() }
            try engine.warm()
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as LeftForeground {
            throw error
        } catch Qwen35MetalError.commandBufferFailed where !GPUForeground.isActive {
            throw LeftForeground()
        } catch {
            if generation == started { metalFailed = directory }
            KeyboardDiagnosticsLog.record("cleanup.qwen", [
                "outcome": "metal_unavailable",
                "error": String(describing: type(of: error)),
            ])
            return nil
        }
        guard generation == started else { throw CancellationError() }
        // Free the MLX copy if one was loaded earlier.
        container = nil
        loadedFrom = nil
        prefix = nil
        MLX.Memory.clearCache()
        metal = (directory, engine)
        return engine
    }

    private func prefixCache(_ container: ModelContainer) async throws -> PrefixCache {
        if let prefix { return prefix }
        guard GPUForeground.isActive else { throw LeftForeground() }
        let started = generation
        let built = try await container.perform { context in
            let ids = context.tokenizer.encode(text: TranscriptCleanupPrompt.sharedPrefix, addSpecialTokens: false)
            let cache = try context.model.newCache(parameters: GenerateParameters())
            _ = context.model(MLXArray(ids).reshaped(1, -1), cache: cache)
            eval(cache)
            return PrefixCache(ids: ids, cache: cache)
        }
        if generation == started { prefix = built }
        return built
    }

    private func loadIfNeeded(_ directory: URL) async throws -> ModelContainer {
        if let container, loadedFrom == directory { return container }
        guard GPUForeground.isActive else { throw LeftForeground() }
        if let loading, loading.directory == directory {
            return try await loading.task.value
        }
        container = nil
        prefix = nil
        let started = generation
        let task = Task {
            let loaded = try await LLMModelFactory.shared.loadContainer(from: directory, using: CleanupTokenizerLoader())
            await loaded.update { context in
                context.configuration.extraEOSTokens.insert(TranscriptCleanupPrompt.stopToken)
            }
            return loaded
        }
        loading = (directory, task)
        defer { if generation == started { loading = nil } }
        let loaded = try await task.value
        if generation == started {
            container = loaded
            loadedFrom = directory
        }
        return loaded
    }
}

/// Model state after the shared instructions. Only read or copied inside the
/// engine actor, one cleanup at a time.
private final class PrefixCache: @unchecked Sendable {
    let ids: [Int]
    let cache: [any KVCache]

    init(ids: [Int], cache: [any KVCache]) {
        self.ids = ids
        self.cache = cache
    }
}

/// Loads the model's tokenizer without a chat template; Muesli builds the
/// training prompt itself. Same adjustments as macOS.
private struct CleanupTokenizerLoader: TokenizerLoader {
    func load(from directory: URL) async throws -> any MLXLMCommon.Tokenizer {
        let decoder = JSONDecoder()
        let config = try decoder.decode(Config.self, from: Data(contentsOf: directory.appendingPathComponent("tokenizer_config.json")))
        var values = config.dictionary(or: [:])
        // Keep the model's spacing; the output check handles cleanup.
        values["clean_up_tokenization_spaces"] = false
        // Qwen3.5 uses Qwen2's byte-level BPE; the pinned tokenizer doesn't know the new class name.
        if values["tokenizer_class"]?.string() == "Qwen3_5Tokenizer" {
            values["tokenizer_class"] = "Qwen2Tokenizer"
        }
        let data = try decoder.decode(Config.self, from: Data(contentsOf: directory.appendingPathComponent("tokenizer.json")))
        return CleanupTokenizer(tokenizer: try AutoTokenizer.from(tokenizerConfig: Config(values), tokenizerData: data))
    }
}

private struct CleanupTokenizer: MLXLMCommon.Tokenizer {
    let tokenizer: any Tokenizers.Tokenizer
    func encode(text: String, addSpecialTokens: Bool) -> [Int] { tokenizer.encode(text: text, addSpecialTokens: addSpecialTokens) }
    func decode(tokenIds: [Int], skipSpecialTokens: Bool) -> String { tokenizer.decode(tokens: tokenIds, skipSpecialTokens: skipSpecialTokens) }
    func convertTokenToId(_ token: String) -> Int? { tokenizer.convertTokenToId(token) }
    func convertIdToToken(_ id: Int) -> String? { tokenizer.convertIdToToken(id) }
    var bosToken: String? { tokenizer.bosToken }
    var eosToken: String? { tokenizer.eosToken }
    var unknownToken: String? { tokenizer.unknownToken }
    func applyChatTemplate(messages: [[String: any Sendable]], tools: [[String: any Sendable]]?,
                           additionalContext: [String: any Sendable]?) throws -> [Int] {
        throw MLXLMCommon.TokenizerError.missingChatTemplate
    }
}

/// Cleans finished transcripts when the user turned cleanup on and the model
/// is downloaded. Any failure or timeout keeps the original text.
@MainActor
enum TranscriptCleaner {
    /// Longest we hold back a transcript for cleanup before using it as is.
    static let timeout: Duration = .seconds(10)

    private static var observers: [NSObjectProtocol] = []

    /// Returns the cleaned text, or nil when cleanup is off, the model isn't
    /// downloaded, Muesli isn't in the foreground, or cleanup failed, timed
    /// out, or was rejected. Records the time and outcome (never the text) in
    /// diagnostics.
    static func clean(_ text: String, source: String) async -> String? {
        guard TranscriptCleanupPreferences.isEnabled(),
              !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        let store = CleanupModelStore.shared
        guard store.isReady else {
            KeyboardDiagnosticsLog.record("cleanup.qwen", ["source": source, "outcome": "not_downloaded"])
            return nil
        }
        // iOS doesn't allow GPU work in the background.
        observeAppState()
        guard GPUForeground.isActive else {
            KeyboardDiagnosticsLog.record("cleanup.qwen", ["source": source, "outcome": "background"])
            return nil
        }
        let directory = store.directory
        let start = ContinuousClock.now
        let work = Task.detached(priority: .userInitiated) {
            try await QwenCleanupEngine.shared.clean(text, directory: directory)
        }
        let output: QwenCleanupEngine.Output
        do {
            output = try await withTimeout(timeout, work)
        } catch {
            work.cancel()
            let elapsed = start.duration(to: .now)
            KeyboardDiagnosticsLog.record("cleanup.qwen", [
                "source": source,
                "ms": String(Int(elapsed.components.seconds * 1_000 + elapsed.components.attoseconds / 1_000_000_000_000_000)),
                "outcome": error is CleanupTimeout ? "timeout"
                    : error is QwenCleanupEngine.LeftForeground ? "background"
                    : "error:\(String(describing: error).prefix(60))",
            ])
            return nil
        }
        KeyboardDiagnosticsLog.record("cleanup.qwen", [
            "source": source,
            "ms": String(Int(output.seconds * 1_000)),
            "load_ms": String(Int(output.loadSeconds * 1_000)),
            "outcome": output.didFallback ? "rejected" : (output.text == text ? "unchanged" : "used"),
            "tokens_in": String(output.inputTokens),
            "tokens_out": String(output.outputTokens),
            "runtime": output.runtime,
        ])
        return output.didFallback ? nil : output.text
    }

    /// Loads the model and reads the fixed instructions while the user is
    /// still recording, so the real cleanup doesn't pay for either. Does
    /// nothing once they're ready.
    static func prewarm() {
        guard TranscriptCleanupPreferences.isEnabled(), CleanupModelStore.shared.isReady else { return }
        observeAppState()
        guard GPUForeground.isActive else { return }
        let directory = CleanupModelStore.shared.directory
        Task.detached(priority: .utility) {
            try? await QwenCleanupEngine.shared.prepare(directory: directory)
        }
    }

    /// Unloads the model on a memory warning, and keeps `GPUForeground`
    /// current so cleanup stops before Muesli loses the GPU.
    private static func observeAppState() {
        GPUForeground.startObserving()
        guard observers.isEmpty else { return }
        observers = [
            NotificationCenter.default.addObserver(
                forName: UIApplication.didReceiveMemoryWarningNotification, object: nil, queue: .main
            ) { _ in
                Task { await QwenCleanupEngine.shared.unload() }
            },
        ]
    }

    private struct CleanupTimeout: Error {}

    /// Returns whichever finishes first: `work` or the time limit. Doesn't wait
    /// for `work` to stop after a timeout.
    private static func withTimeout<T: Sendable>(_ limit: Duration, _ work: Task<T, Error>) async throws -> T {
        let race = CleanupRace<T>()
        return try await withCheckedThrowingContinuation { continuation in
            race.set(continuation)
            Task { race.finish(await work.result) }
            Task {
                try? await Task.sleep(for: limit)
                race.finish(.failure(CleanupTimeout()))
            }
        }
    }
}

/// Resumes a continuation once, with the first result to arrive.
private final class CleanupRace<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<T, Error>?

    func set(_ continuation: CheckedContinuation<T, Error>) {
        lock.withLock { self.continuation = continuation }
    }

    func finish(_ result: Result<T, Error>) {
        let continuation = lock.withLock {
            defer { self.continuation = nil }
            return self.continuation
        }
        continuation?.resume(with: result)
    }
}

/// Whether Muesli is active, readable from any thread. MLX work checks it
/// before each GPU step, because iOS doesn't allow GPU work in the background.
enum GPUForeground {
    private static let state = OSAllocatedUnfairLock(initialState: false)
    @MainActor private static var observers: [NSObjectProtocol] = []

    static var isActive: Bool {
        get { state.withLock { $0 } }
        set { state.withLock { $0 = newValue } }
    }

    /// Sets `isActive` from the app state and keeps it current. Resigning
    /// active comes before the background, while the GPU is still allowed, so
    /// work stops in time.
    @MainActor static func startObserving() {
        isActive = UIApplication.shared.applicationState == .active
        guard observers.isEmpty else { return }
        let center = NotificationCenter.default
        observers = [
            center.addObserver(forName: UIApplication.willResignActiveNotification, object: nil, queue: .main) { _ in
                isActive = false
            },
            center.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { _ in
                isActive = true
            },
        ]
    }
}
