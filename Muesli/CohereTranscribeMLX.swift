import Accelerate
import Foundation
import MLX
import MLXNN

// MARK: - Testable Utilities

struct CohereTranscriptionOutput: Sendable, Equatable {
    let text: String
    let tokens: [TimedTranscriptToken]
}

struct CohereGPUInterruptedError: Error {}

enum CohereTranscribeUtils {
    /// Allowance for encoder-frame quantization when deciding whether a repeated phrase
    /// falls inside the chunks' shared audio window.
    private static let overlapTimingTolerance: TimeInterval = 0.5

    private static func isUnspacedScriptScalar(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x3040...0x30FF, // Hiragana & Katakana
             0x3400...0x4DBF, // CJK Unified Ideographs Extension A
             0x4E00...0x9FFF, // CJK Unified Ideographs
             0xF900...0xFAFF, // CJK Compatibility Ideographs
             0x20000...0x2A6DF, // CJK Unified Ideographs Extension B
             0x0E00...0x0E7F, // Thai
             0x0E80...0x0EFF, // Lao
             0x1000...0x109F, // Myanmar
             0x1780...0x17FF: // Khmer
            true
        default:
            false
        }
    }

    private static func containsUnspacedScript(_ text: String) -> Bool {
        text.unicodeScalars.contains(where: isUnspacedScriptScalar)
    }

    private static func isUnspacedBoundary(_ lhs: String, _ rhs: String) -> Bool {
        guard let leftChar = lhs.last(where: { !$0.isWhitespace }),
              let rightChar = rhs.first(where: { !$0.isWhitespace }) else {
            return false
        }
        return containsUnspacedScript(String(leftChar)) || containsUnspacedScript(String(rightChar))
    }

    private static func appendTranscriptPiece(_ lhs: String, _ rhs: String) -> String {
        guard !rhs.isEmpty else { return lhs }
        guard !lhs.isEmpty else { return rhs }
        return isUnspacedBoundary(lhs, rhs) ? (lhs + rhs) : (lhs + " " + rhs)
    }

    /// Character-level trailing-seam deduplication for unspaced scripts (e.g. Japanese, Chinese, Thai).
    private static func mergeUnspacedOverlap(merged: String, next: String) -> String? {
        struct NormChar {
            let index: String.Index
            let norm: Character
            let isDigit: Bool
            let isASCIILetter: Bool
        }

        func extractNormChars(from text: String, maxCount: Int, fromEnd: Bool) -> [NormChar] {
            var collected: [NormChar] = []
            if fromEnd {
                var idx = text.endIndex
                while idx > text.startIndex && collected.count < maxCount {
                    idx = text.index(before: idx)
                    let ch = text[idx]
                    if ch.isLetter || ch.isNumber {
                        let lowered = Character(ch.lowercased())
                        let isASCII = ch.unicodeScalars.allSatisfy(\.isASCII)
                        collected.append(NormChar(
                            index: idx,
                            norm: lowered,
                            isDigit: isASCII && ch.isNumber,
                            isASCIILetter: isASCII && ch.isLetter
                        ))
                    }
                }
                collected.reverse()
            } else {
                var idx = text.startIndex
                while idx < text.endIndex && collected.count < maxCount {
                    let ch = text[idx]
                    if ch.isLetter || ch.isNumber {
                        let lowered = Character(ch.lowercased())
                        let isASCII = ch.unicodeScalars.allSatisfy(\.isASCII)
                        collected.append(NormChar(
                            index: idx,
                            norm: lowered,
                            isDigit: isASCII && ch.isNumber,
                            isASCIILetter: isASCII && ch.isLetter
                        ))
                    }
                    idx = text.index(after: idx)
                }
            }
            return collected
        }

        let tail = extractNormChars(from: merged, maxCount: 80, fromEnd: true)
        let head = extractNormChars(from: next, maxCount: 80, fromEnd: false)
        let minOverlap = 4
        guard tail.count >= minOverlap, head.count >= minOverlap else { return nil }

        let maxLen = min(tail.count, head.count)
        for len in stride(from: maxLen, through: minOverlap, by: -1) {
            let tailStart = tail.count - len
            // Never split a multi-digit number or ASCII word at the tail seam.
            if tailStart > 0 {
                if tail[tailStart].isDigit && tail[tailStart - 1].isDigit { continue }
                if tail[tailStart].isASCIILetter && tail[tailStart - 1].isASCIILetter { continue }
            }
            for headStart in 0...(head.count - len) {
                if headStart > 0 {
                    if head[headStart].isDigit && head[headStart - 1].isDigit { continue }
                    if head[headStart].isASCIILetter && head[headStart - 1].isASCIILetter { continue }
                }
                let headEnd = headStart + len
                if headEnd < head.count {
                    if head[headEnd - 1].isDigit && head[headEnd].isDigit { continue }
                    if head[headEnd - 1].isASCIILetter && head[headEnd].isASCIILetter { continue }
                }
                var matches = true
                for k in 0..<len where tail[tailStart + k].norm != head[headStart + k].norm {
                    matches = false
                    break
                }
                if matches {
                    let preAnchor = String(next[..<head[headStart].index])
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    var afterMatch = next.index(after: head[headEnd - 1].index)
                    let mergedEndsWithPunctuation = merged.last(where: { !$0.isWhitespace })
                        .map { !$0.isLetter && !$0.isNumber } ?? false
                    if mergedEndsWithPunctuation {
                        while afterMatch < next.endIndex {
                            let ch = next[afterMatch]
                            if ch.isLetter || ch.isNumber { break }
                            afterMatch = next.index(after: afterMatch)
                        }
                    }
                    let postOverlap = String(next[afterMatch...])
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    // Text before the matched run was spoken before the overlap, so it
                    // must be spliced in ahead of it rather than appended after it.
                    let anchorIndex = tail[tailStart].index
                    let prefix = String(merged[..<anchorIndex])
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    let overlap = String(merged[anchorIndex...])
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    var result = appendTranscriptPiece(prefix, preAnchor)
                    result = appendTranscriptPiece(result, overlap)
                    result = appendTranscriptPiece(result, postOverlap)
                    return result
                }
            }
        }
        return nil
    }

    /// Merge transcripts from overlapping audio chunks by deduplicating shared content.
    /// Evaluates candidate matches against the trailing boundary of chunk N so only true
    /// seam overlaps are deduplicated while preserving distinct numbers and non-overlap text.
    /// Falls back to script-aware character matching for unspaced scripts (e.g. CJK).
    static func mergeOverlappingTranscripts(_ transcripts: [String]) -> String {
        mergeOverlappingTranscriptsWithTimings(
            transcripts.map { (text: $0, tokens: nil) }
        ).text
    }

    /// Merge chunk texts and optional word-aligned tokens in lockstep so surviving tokens
    /// always match the merged transcript word-for-word. Drops all timings (returning `[]`)
    /// if any non-empty chunk lacks aligned timings or uses character-level unspaced merging.
    static func mergeOverlappingTranscriptsWithTimings(
        _ chunks: [(text: String, tokens: [TimedTranscriptToken]?)]
    ) -> CohereTranscriptionOutput {
        guard !chunks.isEmpty else {
            return CohereTranscriptionOutput(text: "", tokens: [])
        }
        if chunks.count == 1 {
            let first = chunks[0]
            let words = first.text.split(whereSeparator: \.isWhitespace)
            if let tokens = first.tokens, tokens.count == words.count {
                return CohereTranscriptionOutput(text: first.text, tokens: tokens)
            }
            return CohereTranscriptionOutput(text: first.text, tokens: [])
        }

        let normalize: (String) -> String = { $0.lowercased().filter { $0.isLetter || $0.isNumber } }

        var merged = ""
        var mergedTokens: [TimedTranscriptToken] = []
        var timingsValid = true

        for chunk in chunks {
            let nextChunk = chunk.text
            guard !nextChunk.isEmpty else { continue }

            let nextWords = nextChunk.split(whereSeparator: \.isWhitespace).map(String.init)
            let chunkTokens: [TimedTranscriptToken]?
            if timingsValid, let tokens = chunk.tokens, tokens.count == nextWords.count {
                chunkTokens = tokens
            } else {
                timingsValid = false
                chunkTokens = nil
            }

            guard !merged.isEmpty else {
                merged = nextChunk
                if let chunkTokens {
                    mergedTokens = chunkTokens
                }
                continue
            }

            let prevWords = merged.split(whereSeparator: \.isWhitespace).map(String.init)

            let prevTokens: [(index: Int, norm: String)] = prevWords.enumerated().compactMap { idx, word in
                let norm = normalize(word)
                return norm.isEmpty ? nil : (idx, norm)
            }
            let nextNormTokens: [(index: Int, norm: String)] = nextWords.enumerated().compactMap { idx, word in
                let norm = normalize(word)
                return norm.isEmpty ? nil : (idx, norm)
            }

            let tail = Array(prevTokens.suffix(40))
            let head = Array(nextNormTokens.prefix(40))

            let previousChunkEnd = (timingsValid && chunkTokens != nil) ? mergedTokens.last?.endTime : nil

            var bestHeadStart = -1
            var bestHeadEnd = 0
            var bestTailStart = 0

            let spacedMergeAllowed = !containsUnspacedScript(merged) && !containsUnspacedScript(nextChunk)
            if spacedMergeAllowed, tail.count >= 3, head.count >= 3 {
                let maxLen = min(tail.count, head.count)
                for len in stride(from: maxLen, through: 3, by: -1) {
                    let tailStart = tail.count - len
                    var foundHeadStart: Int?
                    for headStart in 0...(head.count - len) {
                        var matches = true
                        for k in 0..<len where tail[tailStart + k].norm != head[headStart + k].norm {
                            matches = false
                            break
                        }
                        guard matches else { continue }
                        // A repeated phrase spoken after the previous chunk's audio ends
                        // is new speech, not overlap, so it must be kept.
                        if let chunkTokens, let previousChunkEnd {
                            let matchedStart = chunkTokens[head[headStart].index].startTime
                            guard matchedStart <= previousChunkEnd + overlapTimingTolerance else { continue }
                        }
                        foundHeadStart = headStart
                        break
                    }
                    if let foundHeadStart {
                        bestHeadStart = foundHeadStart
                        bestHeadEnd = foundHeadStart + len
                        bestTailStart = tailStart
                        break
                    }
                }
            }

            if bestHeadStart >= 0 {
                let anchorWordIndex = head[bestHeadStart].index
                let dropEndWordIndex = head[bestHeadEnd - 1].index + 1
                let prevAnchorWordIndex = prevTokens[bestTailStart].index

                let preAnchor = nextWords[..<anchorWordIndex].joined(separator: " ")
                let postOverlap = nextWords[dropEndWordIndex...].joined(separator: " ")

                // Words before the matched run were spoken before the overlap, so splice
                // them in ahead of it instead of appending them after it.
                let prefix = prevWords[..<prevAnchorWordIndex].joined(separator: " ")
                let overlap = prevWords[prevAnchorWordIndex...].joined(separator: " ")
                var spliced = appendTranscriptPiece(prefix, preAnchor)
                spliced = appendTranscriptPiece(spliced, overlap)
                merged = appendTranscriptPiece(spliced, postOverlap)

                if timingsValid, let chunkTokens, mergedTokens.count == prevWords.count {
                    let preTokens = Array(chunkTokens[..<anchorWordIndex])
                    let postTokens = Array(chunkTokens[dropEndWordIndex...])
                    let newTokens = Array(mergedTokens[..<prevAnchorWordIndex])
                        + preTokens
                        + Array(mergedTokens[prevAnchorWordIndex...])
                        + postTokens
                    if zip(newTokens, newTokens.dropFirst()).allSatisfy({ $0.startTime <= $1.startTime }) {
                        mergedTokens = newTokens
                    } else {
                        timingsValid = false
                    }
                } else {
                    timingsValid = false
                }
            } else if (containsUnspacedScript(String(merged.suffix(80))) || containsUnspacedScript(String(nextChunk.prefix(80)))),
                      let unspacedMerged = mergeUnspacedOverlap(merged: merged, next: nextChunk) {
                merged = unspacedMerged
                timingsValid = false
            } else {
                let joinedUnspaced = isUnspacedBoundary(merged, nextChunk)
                merged = appendTranscriptPiece(merged, nextChunk)
                if timingsValid, !joinedUnspaced, let chunkTokens,
                   mergedTokens.last.map({ last in chunkTokens.first.map { $0.startTime >= last.startTime } ?? true }) ?? true {
                    mergedTokens.append(contentsOf: chunkTokens)
                } else {
                    timingsValid = false
                }
            }
        }

        let finalWords = merged.split(whereSeparator: \.isWhitespace)
        let isMonotonic = zip(mergedTokens, mergedTokens.dropFirst()).allSatisfy { $0.startTime <= $1.startTime }
        if !timingsValid || mergedTokens.count != finalWords.count || !isMonotonic {
            return CohereTranscriptionOutput(text: merged, tokens: [])
        }
        return CohereTranscriptionOutput(text: merged, tokens: mergedTokens)
    }

    /// Align the decoder's generated words onto CTC word timestamps using monotonic LCS.
    /// Preserves the exact generated wording, punctuation, and `.clean`/`.verbatim` output.
    /// Returns `nil` when alignment coverage is too low or the text is unspaced, allowing
    /// callers to fall back to unlabeled transcript text rather than altering words.
    static func alignGeneratedWords(
        _ text: String,
        to ctcWords: [TimedTranscriptToken],
        chunkStart: TimeInterval,
        chunkEnd: TimeInterval
    ) -> [TimedTranscriptToken]? {
        let genWords = text.split(whereSeparator: \.isWhitespace).map(String.init)
        guard !genWords.isEmpty, !ctcWords.isEmpty else { return nil }
        if containsUnspacedScript(text), genWords.count < 3 {
            return nil
        }

        let normalize: (String) -> String = { $0.lowercased().filter { $0.isLetter || $0.isNumber } }
        let genNorms = genWords.map(normalize)
        let ctcNorms = ctcWords.map { normalize($0.token) }
        let nonEmptyGenCount = genNorms.filter { !$0.isEmpty }.count
        guard nonEmptyGenCount > 0 else { return nil }

        let m = genWords.count
        let n = ctcWords.count
        let cols = n + 1
        var dp = [Int32](repeating: 0, count: (m + 1) * cols)
        for i in stride(from: m - 1, through: 0, by: -1) {
            let gn = genNorms[i]
            for j in stride(from: n - 1, through: 0, by: -1) {
                if !gn.isEmpty && gn == ctcNorms[j] {
                    dp[i * cols + j] = dp[(i + 1) * cols + (j + 1)] + 1
                } else {
                    dp[i * cols + j] = max(dp[(i + 1) * cols + j], dp[i * cols + (j + 1)])
                }
            }
        }

        var matched: [(genIdx: Int, ctcIdx: Int)] = []
        matched.reserveCapacity(Int(dp[0]))
        var i = 0
        var j = 0
        while i < m && j < n {
            if !genNorms[i].isEmpty && genNorms[i] == ctcNorms[j],
               dp[i * cols + j] == dp[(i + 1) * cols + (j + 1)] + 1 {
                matched.append((i, j))
                i += 1
                j += 1
            } else if dp[(i + 1) * cols + j] >= dp[i * cols + (j + 1)] {
                i += 1
            } else {
                j += 1
            }
        }

        let minMatches = max(1, (nonEmptyGenCount + 1) / 2)
        guard matched.count >= minMatches else { return nil }

        var starts = [TimeInterval](repeating: 0, count: m)
        var ends = [TimeInterval](repeating: 0, count: m)
        var isAnchored = [Bool](repeating: false, count: m)

        for pair in matched {
            let timing = ctcWords[pair.ctcIdx]
            starts[pair.genIdx] = timing.startTime
            ends[pair.genIdx] = max(timing.endTime, timing.startTime)
            isAnchored[pair.genIdx] = true
        }

        // Interpolate timestamps smoothly for unmatched generated words (e.g. "6." vs "six").
        var idx = 0
        while idx < m {
            if isAnchored[idx] {
                idx += 1
                continue
            }
            let runStart = idx
            while idx < m && !isAnchored[idx] {
                idx += 1
            }
            let runEnd = idx
            let count = runEnd - runStart
            let spanStart: TimeInterval
            if runStart > 0 {
                spanStart = ends[runStart - 1]
            } else {
                let firstAnchorStart = starts[runEnd]
                spanStart = min(ctcWords[0].startTime, firstAnchorStart)
            }
            let spanEnd: TimeInterval
            if runEnd < m {
                spanEnd = max(spanStart, starts[runEnd])
            } else {
                let ctcEnd = ctcWords[n - 1].endTime
                spanEnd = max(spanStart, min(chunkEnd, max(spanStart, ctcEnd)))
            }
            let step = (spanEnd - spanStart) / Double(count)
            for offset in 0..<count {
                let wStart = spanStart + step * Double(offset)
                let wEnd = spanStart + step * Double(offset + 1)
                starts[runStart + offset] = wStart
                ends[runStart + offset] = max(wEnd, wStart)
            }
        }

        return (0..<m).map { k in
            TimedTranscriptToken(
                token: " " + genWords[k],
                startTime: starts[k],
                endTime: max(ends[k], starts[k]),
                confidence: 1.0
            )
        }
    }

    static func cleanTranscript(_ text: String, mode: CohereTranscribeMode = .clean) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard mode == .clean else { return trimmed }
        return trimRepeatedSuffix(trimmed).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Trim consecutive repeated sentence loops at the end of a transcript without
    /// deleting unique speech that follows an earlier repeated sentence.
    static func trimRepeatedSuffix(_ text: String) -> String {
        let sentences = text.components(separatedBy: ". ")
        guard sentences.count >= 4 else { return text }

        let normalized = sentences.map { sentence -> String in
            var s = sentence.trimmingCharacters(in: .whitespacesAndNewlines)
            if s.hasSuffix(".") {
                s.removeLast()
            }
            return s.trimmingCharacters(in: .whitespacesAndNewlines)
        }

        let n = normalized.count
        for period in 1...3 {
            let minCopies = period == 1 ? 3 : 2
            guard n >= period * minCopies else { continue }
            let block = Array(normalized[(n - period)..<n])
            guard block.allSatisfy({ !$0.isEmpty }) else { continue }

            var copies = 1
            var start = n - period
            while start >= period {
                if Array(normalized[(start - period)..<start]) == block {
                    copies += 1
                    start -= period
                } else {
                    break
                }
            }
            if copies >= minCopies {
                let keepCount = start + period
                let kept = sentences[0..<keepCount].joined(separator: ". ")
                if !kept.hasSuffix(".") && !kept.hasSuffix("!") && !kept.hasSuffix("?") {
                    return kept + "."
                }
                return kept
            }
        }
        return text
    }

    /// Decode CTC alignment frame IDs into word-level `TimedTranscriptToken` entries
    /// formatted with a leading space so `MeetingTranscriptFormatter` preserves word boundaries.
    static func decodeCTCWordTimings(
        frames: [Int32],
        blankId: Int32,
        frameSeconds: Double,
        chunkOffsetSeconds: Double,
        pieceForId: (Int) -> String?
    ) -> [TimedTranscriptToken] {
        var words: [TimedTranscriptToken] = []
        var curText = ""
        var curStartFrame = -1
        var curEndFrame = -1
        var prevId: Int32 = -1

        func flushWord() {
            let decoded = decodeByteFallback(curText)
                .replacingOccurrences(of: "\u{2581}", with: "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !decoded.isEmpty && curStartFrame >= 0 {
                let start = chunkOffsetSeconds + Double(curStartFrame) * frameSeconds
                let end = chunkOffsetSeconds + Double(curEndFrame + 1) * frameSeconds
                words.append(TimedTranscriptToken(
                    token: " " + decoded,
                    startTime: start,
                    endTime: max(end, start + frameSeconds),
                    confidence: 1.0
                ))
            }
            curText = ""
            curStartFrame = -1
            curEndFrame = -1
        }

        for (frameIdx, id) in frames.enumerated() {
            if id == blankId {
                prevId = id
                continue
            }
            if id == prevId {
                if curStartFrame >= 0 { curEndFrame = frameIdx }
                continue
            }
            prevId = id
            guard let piece = pieceForId(Int(id)), !piece.isEmpty else { continue }
            if piece.hasPrefix("\u{2581}") {
                flushWord()
                curText = piece
                curStartFrame = frameIdx
                curEndFrame = frameIdx
            } else {
                if curStartFrame < 0 { curStartFrame = frameIdx }
                curText += piece
                curEndFrame = frameIdx
            }
        }
        flushWord()
        return words
    }

    /// Execute a transcription chunk on GPU when permitted, falling back to CPU immediately
    /// if GPU execution is revoked mid-chunk (for example when the app resigns active).
    static func executeWithGPUFallback<T>(
        shouldUseGPU: () -> Bool,
        run: (_ useGPU: Bool) throws -> T
    ) throws -> T {
        if shouldUseGPU() {
            do {
                return try run(true)
            } catch is CohereGPUInterruptedError {
                return try run(false)
            }
        }
        return try run(false)
    }

    /// Decode SentencePiece `<0xXX>` byte-fallback runs into UTF-8 text.
    static func decodeByteFallback(_ text: String) -> String {
        guard text.contains("<0x") else { return text }
        var output = ""
        output.reserveCapacity(text.count)
        let chars = Array(text)
        var i = 0
        var pendingBytes: [UInt8] = []

        func flushBytes() {
            if !pendingBytes.isEmpty {
                output += String(decoding: pendingBytes, as: UTF8.self)
                pendingBytes.removeAll(keepingCapacity: true)
            }
        }

        while i < chars.count {
            if i + 5 < chars.count,
               chars[i] == "<", chars[i + 1] == "0", chars[i + 2] == "x", chars[i + 5] == ">",
               let byte = UInt8(String(chars[(i + 3)...(i + 4)]), radix: 16) {
                pendingBytes.append(byte)
                i += 6
            } else {
                flushBytes()
                output.append(chars[i])
                i += 1
            }
        }
        flushBytes()
        return output
    }
}

// MARK: - Model & Language Configuration

enum CohereTranscribeMode: String, Sendable {
    case clean
    case verbatim

    var tokenId: Int32 {
        switch self {
        case .clean: 222
        case .verbatim: 221
        }
    }
}

enum CohereTranscribeVariant: String, CaseIterable, Sendable {
    case standard
    case nano

    var repository: String {
        switch self {
        case .standard: "Muesli-HQ/cohere-transcribe-2.0-mlx-8bit"
        case .nano: "Muesli-HQ/cohere-transcribe-2.0-nano-mlx-8bit"
        }
    }

    var revision: String {
        switch self {
        case .standard: "e5b639f03a38bd7c001d0c586724822cbd8740b9"
        case .nano: "9bd937936d9fedc146260b06459d912168f26ed0"
        }
    }

    var cacheFolderName: String {
        switch self {
        case .standard: "cohere-transcribe-2.0-mlx-8bit"
        case .nano: "cohere-transcribe-2.0-nano-mlx-8bit"
        }
    }

    static let requiredSupportingFiles: Set<String> = [
        "config.json",
        "model.safetensors",
        "tokenizer.json",
        "alignment_tokenizer.json",
        "cohere_mel_filterbank.bin",
        "cohere_mel_window.bin",
        "LICENSE",
    ]
}

enum CohereTranscribeLanguage: String, CaseIterable, Codable, Sendable {
    case auto = "auto"
    case english = "en"
    case french = "fr"
    case german = "de"
    case spanish = "es"
    case italian = "it"
    case portuguese = "pt"
    case dutch = "nl"
    case polish = "pl"
    case greek = "el"
    case arabic = "ar"
    case japanese = "ja"
    case chinese = "zh"
    case chineseTraditional = "zh-TW"
    case vietnamese = "vi"
    case korean = "ko"

    static let defaultLanguage: Self = .auto

    var promptTokenId: Int32 {
        switch self {
        case .auto: 21
        case .english: 62
        case .french: 69
        case .german: 76
        case .spanish: 169
        case .italian: 97
        case .portuguese: 149
        case .dutch: 60
        case .polish: 148
        case .greek: 77
        case .arabic: 28
        case .japanese: 98
        case .chinese, .chineseTraditional: 50
        case .vietnamese: 194
        case .korean: 110
        }
    }

    func promptIds(mode: CohereTranscribeMode = .clean) -> [Int32] {
        [
            CohereTranscribeConfig.promptPrefixTokenId,
            CohereTranscribeConfig.startOfContextTokenId,
            CohereTranscribeConfig.startOfTranscriptTokenId,
            CohereTranscribeConfig.punctuationTokenId,
            mode.tokenId,
            promptTokenId,
        ]
    }
}

private enum CohereTranscribeConfig {
    static let melFilterFile = "cohere_mel_filterbank.bin"
    static let melWindowFile = "cohere_mel_window.bin"
    static let tokenizerFile = "tokenizer.json"
    static let alignmentTokenizerFile = "alignment_tokenizer.json"

    static let promptPrefixTokenId: Int32 = 13764
    static let startOfContextTokenId: Int32 = 7
    static let startOfTranscriptTokenId: Int32 = 4
    static let punctuationTokenId: Int32 = 5
    static let maxSeqLen = 512

    static let sampleRate = 16_000
    static let nFFT = 512
    static let hopLength = 160
    static let nMels = 128
    static let winLength = 400
    static let maxAudioSamples = 35 * 16_000
    static let chunkOverlapSamples = 5 * 16_000
    static let encoderFrameSeconds = 0.08 // 8x subsampling * 10ms hop
    static let mlxCacheLimitBytes = 128 * 1024 * 1024
}

// MARK: - Mel Spectrogram

/// NeMo-style log-mel extractor returning row-major `[nFrames, 128]` float32.
private final class CohereMelSpectrogram {
    private let filterBank: [Float] // [128, 257]
    private let window: [Float]     // [400]
    private let nMels = CohereTranscribeConfig.nMels
    private let nFFT = CohereTranscribeConfig.nFFT
    private let nBins = CohereTranscribeConfig.nFFT / 2 + 1
    private let hop = CohereTranscribeConfig.hopLength
    private let winLength = CohereTranscribeConfig.winLength
    private let fftSetup: FFTSetup
    private let fftLog2n: vDSP_Length = 9
    private static let preemph: Float = 0.97
    private static let logZeroGuard: Float = 5.960464477539063e-08 // 2^-24
    private static let ditherConstant: Float = 1e-05

    init(directory: URL) throws {
        let fbURL = directory.appendingPathComponent(CohereTranscribeConfig.melFilterFile)
        let fbData = try Data(contentsOf: fbURL)
        let fbCount = nMels * nBins
        let expectedFBBytes = fbCount * MemoryLayout<Float>.stride
        guard fbData.count >= expectedFBBytes else {
            throw NSError(domain: "CohereTranscribe", code: 21, userInfo: [
                NSLocalizedDescriptionKey: "Mel filterbank file too small: \(fbData.count) < \(expectedFBBytes)",
            ])
        }
        self.filterBank = fbData.withUnsafeBytes { raw in
            Array(raw.bindMemory(to: Float.self).prefix(fbCount))
        }

        let winURL = directory.appendingPathComponent(CohereTranscribeConfig.melWindowFile)
        let winData = try Data(contentsOf: winURL)
        let winCount = winLength
        let expectedWinBytes = winCount * MemoryLayout<Float>.stride
        guard winData.count >= expectedWinBytes else {
            throw NSError(domain: "CohereTranscribe", code: 22, userInfo: [
                NSLocalizedDescriptionKey: "Mel window file too small: \(winData.count) < \(expectedWinBytes)",
            ])
        }
        self.window = winData.withUnsafeBytes { raw in
            Array(raw.bindMemory(to: Float.self).prefix(winCount))
        }

        guard let setup = vDSP_create_fftsetup(fftLog2n, FFTRadix(kFFTRadix2)) else {
            throw NSError(domain: "CohereTranscribe", code: 23, userInfo: [
                NSLocalizedDescriptionKey: "Failed to create FFT setup for nFFT=\(nFFT)",
            ])
        }
        self.fftSetup = setup
    }

    deinit {
        vDSP_destroy_fftsetup(fftSetup)
    }

    func compute(audio: [Float]) -> (data: [Float], frames: Int) {
        let count = audio.count
        guard count > 0 else { return ([], 0) }
        var preemph = [Float](repeating: 0, count: count)
        preemph[0] = audio[0]
        if count > 1 {
            var negCoeff = -Self.preemph
            audio.withUnsafeBufferPointer { audioBuf in
                preemph.withUnsafeMutableBufferPointer { outBuf in
                    vDSP_vsmul(audioBuf.baseAddress!, 1, &negCoeff, outBuf.baseAddress! + 1, 1, vDSP_Length(count - 1))
                    vDSP_vadd(outBuf.baseAddress! + 1, 1, audioBuf.baseAddress! + 1, 1, outBuf.baseAddress! + 1, 1, vDSP_Length(count - 1))
                }
            }
        }

        let pad = nFFT / 2
        var padded = [Float](repeating: 0, count: pad + count + pad)
        _ = preemph.withUnsafeBufferPointer { src in
            padded.withUnsafeMutableBufferPointer { dst in
                memcpy(dst.baseAddress! + pad, src.baseAddress!, count * MemoryLayout<Float>.stride)
            }
        }

        let nRealFrames = min(1 + (padded.count - nFFT) / hop, 3500)
        var frame = [Float](repeating: 0, count: nFFT)
        let halfN = nFFT / 2
        var realPart = [Float](repeating: 0, count: halfN)
        var imagPart = [Float](repeating: 0, count: halfN)
        var powerSpec = [Float](repeating: 0, count: nRealFrames * nBins)
        var reSq = [Float](repeating: 0, count: halfN - 1)
        var imSq = [Float](repeating: 0, count: halfN - 1)

        padded.withUnsafeBufferPointer { paddedBuf in
            for f in 0..<nRealFrames {
                let start = f * hop
                frame.withUnsafeMutableBufferPointer { frameBuf in
                    vDSP_vmul(paddedBuf.baseAddress! + start, 1, window, 1, frameBuf.baseAddress!, 1, vDSP_Length(winLength))
                    vDSP_vclr(frameBuf.baseAddress! + winLength, 1, vDSP_Length(nFFT - winLength))
                }
                realPart.withUnsafeMutableBufferPointer { rBuf in
                    imagPart.withUnsafeMutableBufferPointer { iBuf in
                        var splitComplex = DSPSplitComplex(realp: rBuf.baseAddress!, imagp: iBuf.baseAddress!)
                        frame.withUnsafeBufferPointer { frameBuf in
                            frameBuf.baseAddress!.withMemoryRebound(to: DSPComplex.self, capacity: halfN) { complexPtr in
                                vDSP_ctoz(complexPtr, 2, &splitComplex, 1, vDSP_Length(halfN))
                            }
                        }
                        vDSP_fft_zrip(fftSetup, &splitComplex, 1, fftLog2n, FFTDirection(kFFTDirection_Forward))
                        // vDSP_fft_zrip scales output by 2.0, so power is 4x; divide by 4 to match torch.stft power.
                        var inv4: Float = 0.25
                        let psRow = f * nBins
                        powerSpec.withUnsafeMutableBufferPointer { psBuf in
                            let dst = psBuf.baseAddress! + psRow
                            dst[0] = rBuf[0] * rBuf[0] * 0.25
                            dst[halfN] = iBuf[0] * iBuf[0] * 0.25
                            vDSP_vsq(rBuf.baseAddress! + 1, 1, &reSq, 1, vDSP_Length(halfN - 1))
                            vDSP_vsq(iBuf.baseAddress! + 1, 1, &imSq, 1, vDSP_Length(halfN - 1))
                            vDSP_vadd(reSq, 1, imSq, 1, dst + 1, 1, vDSP_Length(halfN - 1))
                            vDSP_vsmul(dst + 1, 1, &inv4, dst + 1, 1, vDSP_Length(halfN - 1))
                        }
                    }
                }
            }
        }

        var powerSpecT = [Float](repeating: 0, count: nBins * nRealFrames)
        vDSP_mtrans(powerSpec, 1, &powerSpecT, 1, vDSP_Length(nBins), vDSP_Length(nRealFrames))

        var melRaw = [Float](repeating: 0, count: nMels * nRealFrames)
        vDSP_mmul(
            filterBank, 1, powerSpecT, 1, &melRaw, 1,
            vDSP_Length(nMels), vDSP_Length(nRealFrames), vDSP_Length(nBins)
        )

        var guardVal = Self.logZeroGuard
        var logMel = [Float](repeating: 0, count: nMels * nRealFrames)
        vDSP_vsadd(melRaw, 1, &guardVal, &logMel, 1, vDSP_Length(nMels * nRealFrames))
        var vecLen = Int32(nMels * nRealFrames)
        vvlogf(&logMel, logMel, &vecLen)

        var normMel = [Float](repeating: 0, count: nMels * nRealFrames)
        let nrf = vDSP_Length(nRealFrames)
        let invNm1 = 1.0 / Float(max(nRealFrames - 1, 1))
        var centered = [Float](repeating: 0, count: nRealFrames)
        for m in 0..<nMels {
            let offset = m * nRealFrames
            var mean: Float = 0
            logMel.withUnsafeBufferPointer { vDSP_meanv($0.baseAddress! + offset, 1, &mean, nrf) }
            var negMean = -mean
            logMel.withUnsafeBufferPointer { vDSP_vsadd($0.baseAddress! + offset, 1, &negMean, &centered, 1, nrf) }
            var sumSq: Float = 0
            vDSP_dotpr(centered, 1, centered, 1, &sumSq, nrf)
            var invStd = 1.0 / (sqrtf(sumSq * invNm1) + Self.ditherConstant)
            normMel.withUnsafeMutableBufferPointer { buf in
                vDSP_vsmul(centered, 1, &invStd, buf.baseAddress! + offset, 1, nrf)
            }
        }

        var out = [Float](repeating: 0, count: nRealFrames * nMels)
        vDSP_mtrans(normMel, 1, &out, 1, vDSP_Length(nRealFrames), vDSP_Length(nMels))
        return (out, nRealFrames)
    }
}

// MARK: - Tokenizer

final class CohereV2Tokenizer {
    private let idToToken: [String]
    private let specialIDs: Set<Int>

    init(url: URL) throws {
        let data = try Data(contentsOf: url)
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let model = root["model"] as? [String: Any],
              let vocab = model["vocab"] as? [String: Int] else {
            throw NSError(domain: "CohereTranscribe", code: 20, userInfo: [
                NSLocalizedDescriptionKey: "Failed to parse Cohere 2.0 tokenizer.json",
            ])
        }
        var maxID = vocab.values.max() ?? 0
        var specials = Set<Int>()
        let added = root["added_tokens"] as? [[String: Any]] ?? []
        for item in added {
            if let id = item["id"] as? Int {
                maxID = max(maxID, id)
                if (item["special"] as? Bool) == true {
                    specials.insert(id)
                }
            }
        }
        var table = [String](repeating: "", count: maxID + 1)
        for (tok, id) in vocab where id >= 0 && id < table.count {
            table[id] = tok
        }
        for item in added {
            if let id = item["id"] as? Int, let content = item["content"] as? String, id >= 0 && id < table.count {
                table[id] = content
            }
        }
        self.idToToken = table
        self.specialIDs = specials
    }

    func piece(for id: Int) -> String? {
        guard id >= 0 && id < idToToken.count, !specialIDs.contains(id) else { return nil }
        return idToToken[id]
    }

    func decode(_ ids: [Int32]) -> String {
        var raw = ""
        raw.reserveCapacity(ids.count * 4)
        for id in ids {
            if let p = piece(for: Int(id)) {
                raw += p
            }
        }
        return CohereTranscribeUtils.decodeByteFallback(raw)
            .replacingOccurrences(of: "\u{2581}", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

// MARK: - MLX Metadata & Engine

private struct CohereV2Meta: Decodable {
    struct Encoder: Decodable {
        let hidden_size: Int
        let num_hidden_layers: Int
        let num_attention_heads: Int
        let intermediate_size: Int
        let rms_norm_eps: Float
        let rope_theta: Float
        let conv_kernel_size: Int
        let subsampling_factor: Int
        let subsampling_conv_channels: Int
        let num_mel_bins: Int
    }
    struct Decoder: Decodable {
        let vocab_size: Int
        let hidden_size: Int
        let num_hidden_layers: Int
        let num_attention_heads: Int
        let num_key_value_heads: Int
        let head_dim: Int
        let intermediate_size: Int
        let rms_norm_eps: Float
        let rope_theta: Float
        let eos_token_id: Int
        let bos_token_id: Int
        let pad_token_id: Int
        let decoder_start_token_id: Int
    }
    struct Alignment: Decodable {
        let word_timestamp_layer: Int
        let vocab_size: Int
    }
    struct Quant: Decodable {
        let bits: Int
        let group_size: Int
        let mode: String
    }
    let encoder: Encoder
    let decoder: Decoder
    let alignment: Alignment?
    let quantization: Quant?
}

/// Pure Swift MLX runtime for Cohere Transcribe 2 (2B) and Cohere Transcribe 2 Nano (450M).
/// Owned and serialized exclusively by `FluidAudioTranscriptionEngine`.
@available(iOS 18, *)
final class CohereV2MLXEngine: @unchecked Sendable {
    let variant: CohereTranscribeVariant
    private let meta: CohereV2Meta
    private let w: [String: MLXArray]
    private let qBits: Int
    private let qGroup: Int
    private let mel: CohereMelSpectrogram
    private let tokenizer: CohereV2Tokenizer
    private let alignmentTokenizer: CohereV2Tokenizer?
    private typealias KV = (MLXArray, MLXArray)

    init(variant: CohereTranscribeVariant, directory: URL) throws {
        MLX.Memory.cacheLimit = CohereTranscribeConfig.mlxCacheLimitBytes
        self.variant = variant
        let cfgData = try Data(contentsOf: directory.appendingPathComponent("config.json"))
        self.meta = try JSONDecoder().decode(CohereV2Meta.self, from: cfgData)
        self.qBits = meta.quantization?.bits ?? 0
        self.qGroup = meta.quantization?.group_size ?? 64
        self.mel = try CohereMelSpectrogram(directory: directory)
        self.tokenizer = try CohereV2Tokenizer(url: directory.appendingPathComponent(CohereTranscribeConfig.tokenizerFile))
        let alignTokURL = directory.appendingPathComponent(CohereTranscribeConfig.alignmentTokenizerFile)
        self.alignmentTokenizer = FileManager.default.fileExists(atPath: alignTokURL.path)
            ? try? CohereV2Tokenizer(url: alignTokURL)
            : nil
        self.w = try loadArrays(url: directory.appendingPathComponent("model.safetensors"))
        eval(Array(w.values))
    }

    deinit {
        MLX.Memory.clearCache()
    }

    @inline(__always)
    private func linear(_ x: MLXArray, _ prefix: String, hasBias: Bool = false) -> MLXArray {
        let y: MLXArray
        if qBits > 0, let scales = w[prefix + ".scales"], let biases = w[prefix + ".biases"] {
            y = quantizedMM(
                x, w[prefix + ".weight"]!, scales: scales, biases: biases,
                transpose: true, groupSize: qGroup, bits: qBits, mode: .affine
            )
        } else {
            y = matmul(x, w[prefix + ".weight"]!.T)
        }
        return hasBias ? (y + w[prefix + ".bias"]!) : y
    }

    @inline(__always)
    private func rmsNorm(_ x: MLXArray, _ prefix: String, eps: Float) -> MLXArray {
        MLXFast.rmsNorm(x, weight: w[prefix + ".weight"]!, eps: eps)
    }

    private func runGPUOrCPU<T>(
        usingGPU: Bool,
        gpuPolicy: MLXGPUExecutionPolicy?,
        _ body: () throws -> T
    ) throws -> T {
        guard usingGPU else { return try body() }
        guard let gpuPolicy else { throw CohereGPUInterruptedError() }
        return try gpuPolicy.withGPUPermission(body)
    }

    private func encode(
        _ melData: [Float],
        frames: Int,
        captureCTC: Bool,
        usingGPU: Bool,
        gpuPolicy: MLXGPUExecutionPolicy?
    ) throws -> (projected: MLXArray, ctcFrames: [Int32]?) {
        let ec = meta.encoder
        let eps = ec.rms_norm_eps
        let heads = ec.num_attention_heads
        let headDim = ec.hidden_size / heads
        let scale = Float(1.0 / sqrt(Double(headDim)))
        let tsLayer = captureCTC ? meta.alignment?.word_timestamp_layer : nil

        var x: MLXArray = try runGPUOrCPU(usingGPU: usingGPU, gpuPolicy: gpuPolicy) {
            var y = MLXArray(melData, [1, frames, ec.num_mel_bins, 1]).asType(.float16)
            y = silu(conv2d(y, w["enc.sub.conv.0.weight"]!, stride: [2, 2], padding: [1, 1]) + w["enc.sub.conv.0.bias"]!)
            y = conv2d(y, w["enc.sub.conv.2.weight"]!, stride: [2, 2], padding: [1, 1], groups: ec.subsampling_conv_channels) + w["enc.sub.conv.2.bias"]!
            y = silu(conv2d(y, w["enc.sub.conv.3.weight"]!, stride: [1, 1], padding: [0, 0]) + w["enc.sub.conv.3.bias"]!)
            y = conv2d(y, w["enc.sub.conv.5.weight"]!, stride: [2, 2], padding: [1, 1], groups: ec.subsampling_conv_channels) + w["enc.sub.conv.5.bias"]!
            y = silu(conv2d(y, w["enc.sub.conv.6.weight"]!, stride: [1, 1], padding: [0, 0]) + w["enc.sub.conv.6.bias"]!)
            let tOut = y.dim(1)
            y = y.transposed(0, 1, 3, 2).reshaped(1, tOut, -1)
            y = linear(y, "enc.sub.out", hasBias: true)
            if usingGPU { eval(y) }
            return y
        }
        let tOut = x.dim(1)

        var ctcFrames: [Int32]?
        let evalStride = usingGPU ? 1 : 8
        var layerStart = 0
        while layerStart < ec.num_hidden_layers {
            try Task.checkCancellation()
            let layerEnd = min(layerStart + evalStride, ec.num_hidden_layers)
            try runGPUOrCPU(usingGPU: usingGPU, gpuPolicy: gpuPolicy) {
                for i in layerStart..<layerEnd {
                    try Task.checkCancellation()
                    let p = "enc.layers.\(i)"

                    let n1 = rmsNorm(x, p + ".norm_ff1", eps: eps)
                    let ff1 = linear(
                        silu(linear(n1, p + ".ff1.gate_proj", hasBias: true)) * linear(n1, p + ".ff1.up_proj", hasBias: true),
                        p + ".ff1.down_proj",
                        hasBias: true
                    )
                    x = x + Float(0.5) * ff1

                    let na = rmsNorm(x, p + ".norm_attn", eps: eps)
                    var q = rmsNorm(linear(na, p + ".attn.q_proj").reshaped(1, tOut, heads, headDim), p + ".attn.q_norm", eps: eps).transposed(0, 2, 1, 3)
                    var k = rmsNorm(linear(na, p + ".attn.k_proj").reshaped(1, tOut, heads, headDim), p + ".attn.k_norm", eps: eps).transposed(0, 2, 1, 3)
                    let v = linear(na, p + ".attn.v_proj").reshaped(1, tOut, heads, headDim).transposed(0, 2, 1, 3)
                    q = MLXFast.RoPE(q, dimensions: headDim, traditional: false, base: ec.rope_theta, scale: 1.0, offset: 0)
                    k = MLXFast.RoPE(k, dimensions: headDim, traditional: false, base: ec.rope_theta, scale: 1.0, offset: 0)
                    let a = MLXFast.scaledDotProductAttention(queries: q, keys: k, values: v, scale: scale, mask: .none)
                        .transposed(0, 2, 1, 3).reshaped(1, tOut, ec.hidden_size)
                    x = x + linear(a, p + ".attn.o_proj", hasBias: true)

                    let nc = rmsNorm(x, p + ".norm_conv", eps: eps)
                    let pw1 = linear(nc, p + ".conv.pw1", hasBias: true)
                    let halves = pw1.split(parts: 2, axis: -1)
                    var h = halves[0] * sigmoid(halves[1])
                    let pad = (ec.conv_kernel_size - 1) / 2
                    h = conv1d(h, w[p + ".conv.dw.weight"]!, stride: 1, padding: pad, groups: ec.hidden_size) + w[p + ".conv.dw.bias"]!
                    h = silu(h)
                    x = x + linear(h, p + ".conv.pw2", hasBias: true)

                    let n2 = rmsNorm(x, p + ".norm_ff2", eps: eps)
                    let ff2 = linear(
                        silu(linear(n2, p + ".ff2.gate_proj", hasBias: true)) * linear(n2, p + ".ff2.up_proj", hasBias: true),
                        p + ".ff2.down_proj",
                        hasBias: true
                    )
                    x = x + Float(0.5) * ff2

                    if let tsLayer, i == tsLayer, w["align.ctc.weight"] != nil {
                        let logits = linear(x, "align.ctc", hasBias: true).squeezed(axis: 0)
                        let ids = argMax(logits, axis: -1).asType(.int32)
                        eval(ids)
                        ctcFrames = ids.asArray(Int32.self)
                    }
                }
                eval(x)
            }
            layerStart = layerEnd
        }

        let projected: MLXArray = try runGPUOrCPU(usingGPU: usingGPU, gpuPolicy: gpuPolicy) {
            let normed = rmsNorm(x, "enc.final_norm", eps: eps)
            let proj = linear(normed, "enc.bridge")
            eval(proj)
            return proj
        }
        return (projected, ctcFrames)
    }

    private func decodeWordTimings(from ctcFrames: [Int32], chunkOffsetSeconds: Double) -> [TimedTranscriptToken] {
        guard let alignCfg = meta.alignment, let alignTok = alignmentTokenizer else { return [] }
        return CohereTranscribeUtils.decodeCTCWordTimings(
            frames: ctcFrames,
            blankId: Int32(alignCfg.vocab_size - 1),
            frameSeconds: CohereTranscribeConfig.encoderFrameSeconds,
            chunkOffsetSeconds: chunkOffsetSeconds,
            pieceForId: { alignTok.piece(for: $0) }
        )
    }

    private func precomputeCrossKV(
        _ encOut: MLXArray,
        usingGPU: Bool,
        gpuPolicy: MLXGPUExecutionPolicy?
    ) throws -> [KV] {
        let dc = meta.decoder
        let heads = dc.num_attention_heads
        let headDim = dc.head_dim
        let eps = dc.rms_norm_eps
        let srcLen = encOut.dim(1)
        var cross: [KV] = []
        cross.reserveCapacity(dc.num_hidden_layers)
        for i in 0..<dc.num_hidden_layers {
            try Task.checkCancellation()
            let kv: KV = try runGPUOrCPU(usingGPU: usingGPU, gpuPolicy: gpuPolicy) {
                let p = "dec.layers.\(i).cross_attn"
                let k = rmsNorm(linear(encOut, p + ".k_proj").reshaped(1, srcLen, heads, headDim), p + ".k_norm", eps: eps).transposed(0, 2, 1, 3)
                let v = linear(encOut, p + ".v_proj").reshaped(1, srcLen, heads, headDim).transposed(0, 2, 1, 3)
                if usingGPU { eval(k, v) }
                return (k, v)
            }
            cross.append(kv)
        }
        if !usingGPU {
            eval(cross.flatMap { [$0.0, $0.1] })
        }
        return cross
    }

    private func decodeStep(
        _ ids: [Int32],
        offset: Int,
        cross: [KV],
        cache: [KV]?,
        usingGPU: Bool,
        gpuPolicy: MLXGPUExecutionPolicy?
    ) throws -> (token: Int32, cache: [KV]) {
        let dc = meta.decoder
        let heads = dc.num_attention_heads
        let kvHeads = dc.num_key_value_heads
        let headDim = dc.head_dim
        let eps = dc.rms_norm_eps
        let scale = Float(1.0 / sqrt(Double(headDim)))
        let seqLen = ids.count

        let embed = w["dec.embed_tokens.weight"]!
        var x = embed[MLXArray(ids, [1, seqLen])]
        var nextCache: [KV] = []
        nextCache.reserveCapacity(dc.num_hidden_layers)

        // Admit one decoder layer per GPU permit, matching the encoder, so a background
        // transition waits for a single layer instead of the whole eight-layer step.
        let evalStride = usingGPU ? 1 : 8
        var layerStart = 0
        while layerStart < dc.num_hidden_layers {
            try Task.checkCancellation()
            let layerEnd = min(layerStart + evalStride, dc.num_hidden_layers)
            try runGPUOrCPU(usingGPU: usingGPU, gpuPolicy: gpuPolicy) {
                for i in layerStart..<layerEnd {
                    let p = "dec.layers.\(i)"

                    let ns = rmsNorm(x, p + ".self_norm", eps: eps)
                    var q = rmsNorm(linear(ns, p + ".self_attn.q_proj").reshaped(1, seqLen, heads, headDim), p + ".self_attn.q_norm", eps: eps).transposed(0, 2, 1, 3)
                    var k = rmsNorm(linear(ns, p + ".self_attn.k_proj").reshaped(1, seqLen, kvHeads, headDim), p + ".self_attn.k_norm", eps: eps).transposed(0, 2, 1, 3)
                    var v = linear(ns, p + ".self_attn.v_proj").reshaped(1, seqLen, kvHeads, headDim).transposed(0, 2, 1, 3)
                    q = MLXFast.RoPE(q, dimensions: headDim, traditional: false, base: dc.rope_theta, scale: 1.0, offset: offset)
                    k = MLXFast.RoPE(k, dimensions: headDim, traditional: false, base: dc.rope_theta, scale: 1.0, offset: offset)
                    if let cache {
                        k = concatenated([cache[i].0, k], axis: 2)
                        v = concatenated([cache[i].1, v], axis: 2)
                    }
                    nextCache.append((k, v))
                    let sa = MLXFast.scaledDotProductAttention(
                        queries: q, keys: k, values: v, scale: scale,
                        mask: seqLen > 1 ? .causal : .none
                    )
                    .transposed(0, 2, 1, 3).reshaped(1, seqLen, dc.hidden_size)
                    x = x + linear(sa, p + ".self_attn.o_proj")

                    let nc = rmsNorm(x, p + ".cross_norm", eps: eps)
                    let cq = rmsNorm(linear(nc, p + ".cross_attn.q_proj").reshaped(1, seqLen, heads, headDim), p + ".cross_attn.q_norm", eps: eps).transposed(0, 2, 1, 3)
                    let ca = MLXFast.scaledDotProductAttention(queries: cq, keys: cross[i].0, values: cross[i].1, scale: scale, mask: .none)
                        .transposed(0, 2, 1, 3).reshaped(1, seqLen, dc.hidden_size)
                    x = x + linear(ca, p + ".cross_attn.o_proj")

                    let nf = rmsNorm(x, p + ".ffn_norm", eps: eps)
                    let ff = linear(silu(linear(nf, p + ".ffn.gate_proj")) * linear(nf, p + ".ffn.up_proj"), p + ".ffn.down_proj")
                    x = x + ff
                }
                if usingGPU { eval(x) }
            }
            layerStart = layerEnd
        }

        return try runGPUOrCPU(usingGPU: usingGPU, gpuPolicy: gpuPolicy) {
            let lastHidden = rmsNorm(x[0..., (seqLen - 1)..<seqLen, 0...], "dec.final_norm", eps: eps)
            let logits = matmul(lastHidden, embed.T).squeezed(axes: [0, 1])
            if usingGPU { eval(logits) }
            return (argMax(logits, axis: -1).item(Int32.self), nextCache)
        }
    }

    private static func isSilentChunk(_ slice: ArraySlice<Float>, thresholdRMS: Float = 1e-4) -> Bool {
        guard !slice.isEmpty else { return true }
        var sumSq: Float = 0
        slice.withUnsafeBufferPointer { buf in
            guard let base = buf.baseAddress else { return }
            vDSP_svesq(base, 1, &sumSq, vDSP_Length(buf.count))
        }
        let rms = sqrt(sumSq / Float(slice.count))
        return !rms.isFinite || rms < thresholdRMS
    }

    func transcribe(
        samples: [Float],
        language: CohereTranscribeLanguage = .defaultLanguage,
        mode: CohereTranscribeMode = .clean,
        wordTiming: Bool = true,
        gpuPolicy: MLXGPUExecutionPolicy? = nil,
        onChunkProgress: ((Double) -> Void)? = nil
    ) throws -> CohereTranscriptionOutput {
        defer { MLX.Memory.clearCache() }
        guard !samples.isEmpty else {
            return CohereTranscriptionOutput(text: "", tokens: [])
        }

        let maxSamples = CohereTranscribeConfig.maxAudioSamples
        let overlap = CohereTranscribeConfig.chunkOverlapSamples
        let stride = maxSamples - overlap
        var chunks: [(slice: ArraySlice<Float>, startSample: Int, endSample: Int)] = []
        if samples.count <= maxSamples {
            chunks.append((samples[...], 0, samples.count))
        } else {
            var pos = 0
            while pos < samples.count {
                let end = min(pos + maxSamples, samples.count)
                chunks.append((samples[pos..<end], pos, end))
                if end == samples.count { break }
                pos += stride
            }
        }

        let prompt = language.promptIds(mode: mode)
        let eos = Int32(meta.decoder.eos_token_id)

        var chunkOutputs: [(text: String, tokens: [TimedTranscriptToken]?)] = []
        for chunk in chunks {
            try Task.checkCancellation()
            if !Self.isSilentChunk(chunk.slice) {
                let (melData, frames) = mel.compute(audio: Array(chunk.slice))
                if frames > 0 {
                    let chunkResult: (text: String, ctcFrames: [Int32]?) = try CohereTranscribeUtils.executeWithGPUFallback(
                        shouldUseGPU: { gpuPolicy?.allowsGPU ?? false }
                    ) { useGPU in
                        try Stream.withNewDefaultStream(device: useGPU ? .gpu : .cpu) {
                            defer { MLX.Memory.clearCache() }
                            let (encOut, ctcFrames) = try encode(
                                melData,
                                frames: frames,
                                captureCTC: wordTiming,
                                usingGPU: useGPU,
                                gpuPolicy: gpuPolicy
                            )
                            let cross = try precomputeCrossKV(
                                encOut,
                                usingGPU: useGPU,
                                gpuPolicy: gpuPolicy
                            )

                            var (nextTok, cache) = try decodeStep(
                                prompt, offset: 0, cross: cross, cache: nil,
                                usingGPU: useGPU, gpuPolicy: gpuPolicy
                            )
                            var offset = prompt.count
                            var generated: [Int32] = []
                            while nextTok != eos && generated.count < CohereTranscribeConfig.maxSeqLen {
                                try Task.checkCancellation()
                                generated.append(nextTok)
                                let stepToken = nextTok
                                let stepOffset = offset
                                let currentCache = cache
                                let next = try decodeStep(
                                    [stepToken], offset: stepOffset, cross: cross, cache: currentCache,
                                    usingGPU: useGPU, gpuPolicy: gpuPolicy
                                )
                                nextTok = next.0
                                cache = next.1
                                offset += 1
                            }

                            let text = CohereTranscribeUtils.cleanTranscript(tokenizer.decode(generated), mode: mode)
                            return (text, ctcFrames)
                        }
                    }

                    if !chunkResult.text.isEmpty {
                        let alignedTokens: [TimedTranscriptToken]?
                        if wordTiming, let ctcFrames = chunkResult.ctcFrames {
                            let chunkStartSec = Double(chunk.startSample) / Double(CohereTranscribeConfig.sampleRate)
                            let chunkEndSec = Double(chunk.endSample) / Double(CohereTranscribeConfig.sampleRate)
                            let ctcWords = decodeWordTimings(from: ctcFrames, chunkOffsetSeconds: chunkStartSec)
                            alignedTokens = CohereTranscribeUtils.alignGeneratedWords(
                                chunkResult.text,
                                to: ctcWords,
                                chunkStart: chunkStartSec,
                                chunkEnd: chunkEndSec
                            )
                        } else {
                            alignedTokens = nil
                        }
                        chunkOutputs.append((text: chunkResult.text, tokens: alignedTokens))
                    }
                }
            }
            onChunkProgress?(Double(chunk.endSample) / Double(max(samples.count, 1)))
        }

        return CohereTranscribeUtils.mergeOverlappingTranscriptsWithTimings(chunkOutputs)
    }
}
