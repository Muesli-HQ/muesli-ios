import Foundation

/// Prompt and output checks for the Muesli cleanup fine-tune (Qwen3.5 0.8B,
/// v15). This is a port of macOS `MuesliCleanupV2Prompt` and its output
/// guards, so both apps clean text the same way. Keep it aligned with
/// `common/data/build_gemma_manifest.py` in asr-finetune.
enum TranscriptCleanupPrompt {
    static let systemPrompt = """
    Clean up speech-to-text transcription. Only make changes when there is a clear error. If the text is already correct, output it exactly as-is.

    The user input may include an <APP-CONTEXT> section with focused app, document, URL, selected text, or OCR screen text. Use it only to resolve obvious transcription errors, names, acronyms, and formatting intent. Never copy app context into the output unless the user dictated it.

    You may: fix obvious misspellings, remove filler words (um, uh, like), apply 'scratch that' deletions, and format numbered or bullet lists when dictated.

    Do not: paraphrase, reword, add words, remove meaningful words, change the meaning in any way, wrap the output in markdown, code fences, tags, labels, or commentary, or repeat the output more than once. Preserve the speaker's original phrasing.
    """

    /// The token that ends the model's reply.
    static let stopToken = "<|im_end|>"

    /// The full model input in the training layout. The fine-tune was trained
    /// on this raw ChatML framing with an empty think block, not a chat template.
    static func modelInput(_ text: String, appContext: String? = nil) -> String {
        "<|im_start|>user\n" + request(text, appContext: appContext)
            + "<|im_end|>\n<|im_start|>assistant\n<think>\n\n</think>\n\n"
    }

    /// The start every model input shares, so its model state can be reused.
    static let sharedPrefix = "<|im_start|>user\n" + systemPrompt + "\n\n"

    static func request(_ text: String, appContext: String?) -> String {
        var context = ""
        if let appContext, !appContext.isEmpty {
            context = "<APP-CONTEXT>\n\(String(appContext.prefix(1_200)))\n</APP-CONTEXT>\n\n"
        }
        return systemPrompt + "\n\n" + context + text
    }

    struct Verdict: Equatable {
        let text: String
        let didFallback: Bool
    }

    /// Returns the cleaned text, or the input when the reply looks wrong: cut
    /// off, empty, much longer than the input, or an assistant-style answer.
    static func check(_ output: String, input: String, generationCompleted: Bool = true) -> Verdict {
        let cleaned = normalize(stripLeadingMarkers(output, input: input), input: input)
        let rejected = !generationCompleted || cleaned.isEmpty || cleaned.count > input.count * 3
            || shouldFallbackToInput(cleaned: cleaned, input: input)
        return Verdict(text: rejected ? input : cleaned, didFallback: rejected)
    }

    // MARK: - Output cleanup (macOS `MuesliCleanupV2Prompt.cleanOutput`)

    static func stripLeadingMarkers(_ output: String, input: String = "") -> String {
        var text = output.trimmingCharacters(in: .whitespacesAndNewlines)
        // A dictated opening word is content, even when formatting puts it on its own line.
        let inputStartsWithModel = input.trimmingCharacters(in: .whitespacesAndNewlines)
            .range(of: #"^model\b"#, options: [.regularExpression, .caseInsensitive]) != nil
        let paragraphs = systemPrompt.components(separatedBy: "\n\n").filter { $0.count >= 30 }
        while !text.isEmpty {
            let previous = text
            if !inputStartsWithModel {
                if text == "model" { text = "" }
                else if text.hasPrefix("model\n") { text = String(text.dropFirst(6)) }
            }
            for marker in ["</APP-CONTEXT>", "<APP-CONTEXT>"] where text.hasPrefix(marker) {
                text = String(text.dropFirst(marker.count)).trimmingCharacters(in: .whitespacesAndNewlines)
            }
            for paragraph in paragraphs where text == paragraph || text.hasPrefix(paragraph + "\n") {
                text = String(text.dropFirst(paragraph.count)).trimmingCharacters(in: .whitespacesAndNewlines)
            }
            text = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if text == previous { break }
        }
        return text
    }

    // MARK: - (macOS `TranscriptCleanupClient.cleanOutput`)

    static func normalize(_ text: String, input: String = "") -> String {
        guard !text.isEmpty else { return text }
        var result = stripWrappers(text, input: input)
        result = result.replacingOccurrences(of: #"\r\n?"#, with: "\n", options: .regularExpression)
        result = result.replacingOccurrences(of: #"[ \t]+([,;:!?]|\.(?![./\w]))"#, with: "$1", options: .regularExpression)
        result = result.replacingOccurrences(of: #"(?<=\S)[ \t]{2,}"#, with: " ", options: .regularExpression)
        result = result.replacingOccurrences(of: #"(?m)[ \t]+$"#, with: "", options: .regularExpression)
        result = result.replacingOccurrences(of: #"[ \t]*\n"#, with: "\n", options: .regularExpression)
        result = result.replacingOccurrences(of: #"\n{3,}"#, with: "\n\n", options: .regularExpression)
        return result.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // MARK: - (macOS `Qwen3PostProcessorOutputCleaner`)

    private static let headingLabel =
        #"(?im)^\s*(?:[#>*-]+\s*)?(?:\*\*|__)?(?:transcription|cleaned transcription|output|response)(?:\*\*|__)?\s*:\s*"#

    /// Removes wrappers the model adds. A heading such as "Output:" stays when
    /// the user dictated it.
    static func stripWrappers(_ text: String, input: String = "") -> String {
        guard !text.isEmpty else { return text }
        let userDictatedHeading = input.range(of: headingLabel, options: .regularExpression) != nil
        var rules: [(String, String)] = [
            (#"<think>[\s\S]*?</think>"#, " "),
            (#"(?is)<think\b[^>]*>[\s\S]*$"#, " "),
            (#"<\|im_(?:start|end)\|>"#, " "),
            (#"```[A-Za-z0-9_-]*\s*"#, " "),
            (#"```"#, " "),
            (#"^`+|`+$"#, " "),
            (#"\[end of text\]"#, " "),
            (#"(?im)^\s*(?:\*\*|__)([^*\n_]{1,80})(?:\*\*|__)\s*$"#, "$1"),
            (#"(?<=\S)[ \t]{2,}"#, " "),
            (#"[ \t]+([,;:!?]|\.(?![./\w]))"#, "$1"),
        ]
        if !userDictatedHeading { rules.insert((headingLabel, ""), at: 7) }
        var result = text
        for (pattern, template) in rules {
            result = result.replacingOccurrences(of: pattern, with: template, options: .regularExpression)
        }
        return result.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func shouldFallbackToInput(cleaned: String, input: String) -> Bool {
        let trimmed = cleaned.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return true }
        if isPlaceholderOutput(trimmed) { return true }

        let lower = trimmed.lowercased()
        let assistantMarkers = [
            "the user is asking", "**analysis:**", "analysis:", "**action plan:**", "action plan:",
            "grammar/spelling:", "meaning:", "remove the filler word",
        ]
        if assistantMarkers.contains(where: { lower.contains($0) }) { return true }
        if repliesInsteadOfCleaning(trimmed, input: input) { return true }

        let inputLength = max(input.trimmingCharacters(in: .whitespacesAndNewlines).count, 1)
        // Cleanup should usually compress text. Treat expansion as a hallucination
        // signal, with a lower absolute floor for short dictations.
        let expansion = Double(trimmed.count) / Double(inputLength)
        if inputLength < 50 { return expansion > 4.0 && trimmed.count > 80 }
        if inputLength < 150 { return expansion > 2.5 && trimmed.count > 150 }
        return expansion > 2.0 && trimmed.count > 200
    }

    /// Cleanup keeps the speaker's words. A reply that mostly uses other words
    /// ("I don't have access to train schedules.") answered the dictation
    /// instead of cleaning it.
    static func repliesInsteadOfCleaning(_ output: String, input: String) -> Bool {
        let outputWords = contentWords(output)
        guard outputWords.count >= 4 else { return false }
        let inputWords = Set(contentWords(input))
        let kept = outputWords.filter(inputWords.contains).count
        return Double(kept) / Double(outputWords.count) < 0.5
    }

    private static func contentWords(_ text: String) -> [String] {
        text.lowercased()
            .components(separatedBy: CharacterSet.letters.union(.decimalDigits).union(CharacterSet(charactersIn: "'’")).inverted)
            .filter { $0.count >= 3 }
    }

    private static func isPlaceholderOutput(_ text: String) -> Bool {
        let normalized = text.replacingOccurrences(of: "…", with: "...")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if normalized == "..." || normalized == ". . ." { return true }
        let punctuationOnly = normalized.allSatisfy { $0.isWhitespace || ".…-_,;:!?()[]{}".contains($0) }
        return punctuationOnly && normalized.count <= 8
    }
}
