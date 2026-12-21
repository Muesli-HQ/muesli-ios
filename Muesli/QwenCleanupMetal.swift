import Foundation
import MLXLMCommon
import PromptLookupDecoding
import Qwen35Metal

/// Runs the cleanup model on the same pure-Swift Metal engine as macOS
/// (`Packages/MuesliMetal`). It reads the MLX 8-bit weights already
/// downloaded for cleanup, so nothing extra is downloaded. Prompt lookup
/// decoding copies runs of the dictated text instead of generating them one
/// token at a time. Only used while Muesli is active, like MLX.
final class QwenCleanupMetal {
    struct Generation {
        let raw: String
        let inputTokens: Int
        let outputTokens: Int
        let completed: Bool
        let draftTokensAccepted: Int
    }

    private let engine: Qwen35MetalEngine
    private let tokenizer: any MLXLMCommon.Tokenizer
    private let stopTokenIDs: [Int]
    /// Tokens of the fixed instructions. The engine keeps its state after
    /// them, so each cleanup only reads the dictated text.
    private let prefixLength: Int
    private let lookup: PromptLookupConfig

    init(directory: URL, tokenizer: any MLXLMCommon.Tokenizer,
         environment: [String: String] = ProcessInfo.processInfo.environment) throws {
        engine = try Qwen35MetalEngine(directory: directory)
        self.tokenizer = tokenizer
        var stops: [Int] = []
        if let id = tokenizer.convertTokenToId(TranscriptCleanupPrompt.stopToken) { stops.append(id) }
        if !stops.contains(engine.eosTokenID) { stops.append(engine.eosTokenID) }
        stopTokenIDs = stops
        prefixLength = tokenizer.encode(text: TranscriptCleanupPrompt.sharedPrefix, addSpecialTokens: false).count
        lookup = Self.lookupConfig(environment)
    }

    /// `MUESLI_CLEANUP_PLD=0` turns prompt lookup off, for measuring it. Same switch as macOS.
    static func lookupConfig(_ environment: [String: String]) -> PromptLookupConfig {
        var config = PromptLookupConfig.default
        if let raw = environment["MUESLI_CLEANUP_PLD"]?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
           ["0", "false", "no", "off"].contains(raw) {
            config.maxDraftTokens = 0
        }
        return config
    }

    /// Reads the fixed instructions now, so the first cleanup doesn't.
    func warm() throws {
        _ = try generate("Hi", maxTokens: 1)
    }

    func generate(_ text: String, maxTokens: Int) throws -> Generation {
        let ids = tokenizer.encode(text: TranscriptCleanupPrompt.modelInput(text), addSpecialTokens: false)
        let draftSource = lookup.maxDraftTokens > 0 ? tokenizer.encode(text: text, addSpecialTokens: false) : []
        let result = try engine.generate(
            promptTokens: ids,
            stopTokenIDs: stopTokenIDs,
            maxTokens: maxTokens,
            cachePrefixLength: prefixLength,
            draftSourceTokens: draftSource,
            pldConfig: lookup
        )
        return Generation(
            raw: tokenizer.decode(tokenIds: result.tokens, skipSpecialTokens: false),
            // Like MLX, count only what follows the cached instructions.
            inputTokens: max(ids.count - prefixLength, 0),
            outputTokens: result.tokens.count,
            completed: result.stopReason == .stop,
            draftTokensAccepted: result.pldStats?.acceptedDraftTokens ?? 0
        )
    }
}
