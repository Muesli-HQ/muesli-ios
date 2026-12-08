import Accelerate
import Foundation
import MLX
import MLXNN

// MARK: - Testable Utilities

enum CohereTranscribeUtils {
    /// Merge transcripts from overlapping audio chunks by deduplicating shared content.
    /// Builds a trigram index from the tail of chunk N, then scans the head of chunk N+1
    /// to locate where the overlap ends while preserving unique words before the anchor.
    static func mergeOverlappingTranscripts(_ transcripts: [String]) -> String {
        guard transcripts.count > 1 else {
            return transcripts.first ?? ""
        }

        var merged = transcripts[0]
        for i in 1..<transcripts.count {
            let prevWords = merged.split(separator: " ").map(String.init)
            let nextWords = transcripts[i].split(separator: " ").map(String.init)
            guard !prevWords.isEmpty, !nextWords.isEmpty else {
                if !transcripts[i].isEmpty {
                    merged += " " + transcripts[i]
                }
                continue
            }

            let normalize: (String) -> String = { $0.lowercased().filter(\.isLetter) }

            let tailSize = min(prevWords.count, 40)
            let tail = prevWords.suffix(tailSize).map { normalize($0) }
            var trigramIndex: [String: Int] = [:]
            if tail.count >= 3 {
                for j in 0...(tail.count - 3) {
                    let key = "\(tail[j])|\(tail[j + 1])|\(tail[j + 2])"
                    trigramIndex[key] = j
                }
            }

            let headSize = min(nextWords.count, 40)
            let head = nextWords.prefix(headSize).map { normalize($0) }
            var bestAnchorStart = -1
            var bestRunEnd = 0

            if head.count >= 3 {
                for j in 0...(head.count - 3) {
                    let key = "\(head[j])|\(head[j + 1])|\(head[j + 2])"
                    if let tailPos = trigramIndex[key] {
                        var run = 3
                        var ti = tailPos + 3
                        var hi = j + 3
                        while ti < tail.count && hi < head.count && tail[ti] == head[hi] {
                            run += 1
                            ti += 1
                            hi += 1
                        }
                        if bestAnchorStart < 0 {
                            bestAnchorStart = j
                            bestRunEnd = j + run
                        }
                    }
                }
            }

            if bestAnchorStart >= 0 {
                let preAnchor = nextWords.prefix(bestAnchorStart).joined(separator: " ")
                let postOverlap = nextWords.dropFirst(bestRunEnd).joined(separator: " ")
                let newContent = [preAnchor, postOverlap].filter { !$0.isEmpty }.joined(separator: " ")
                if !newContent.isEmpty {
                    merged += " " + newContent
                }
            } else {
                merged += " " + transcripts[i]
            }
        }

        return merged
    }

    static func cleanTranscript(_ text: String) -> String {
        trimRepeatedSuffix(text).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func trimRepeatedSuffix(_ text: String) -> String {
        let sentences = text.components(separatedBy: ". ")
        guard sentences.count >= 4 else { return text }

        for i in 1..<sentences.count {
            let current = sentences[i].trimmingCharacters(in: .whitespacesAndNewlines)
            guard !current.isEmpty else { continue }
            for j in 0..<i {
                let earlier = sentences[j].trimmingCharacters(in: .whitespacesAndNewlines)
                if current == earlier && i - j <= 3 {
                    let kept = sentences[0..<i].joined(separator: ". ")
                    if !kept.hasSuffix(".") && !kept.hasSuffix("!") && !kept.hasSuffix("?") {
                        return kept + "."
                    }
                    return kept
                }
            }
        }
        return text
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
    struct Quant: Decodable {
        let bits: Int
        let group_size: Int
        let mode: String
    }
    let encoder: Encoder
    let decoder: Decoder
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

    private func encode(_ melData: [Float], frames: Int) throws -> MLXArray {
        let ec = meta.encoder
        let eps = ec.rms_norm_eps
        let heads = ec.num_attention_heads
        let headDim = ec.hidden_size / heads
        let scale = Float(1.0 / sqrt(Double(headDim)))

        var x = MLXArray(melData, [1, frames, ec.num_mel_bins, 1]).asType(.float16)
        x = silu(conv2d(x, w["enc.sub.conv.0.weight"]!, stride: [2, 2], padding: [1, 1]) + w["enc.sub.conv.0.bias"]!)
        x = conv2d(x, w["enc.sub.conv.2.weight"]!, stride: [2, 2], padding: [1, 1], groups: ec.subsampling_conv_channels) + w["enc.sub.conv.2.bias"]!
        x = silu(conv2d(x, w["enc.sub.conv.3.weight"]!, stride: [1, 1], padding: [0, 0]) + w["enc.sub.conv.3.bias"]!)
        x = conv2d(x, w["enc.sub.conv.5.weight"]!, stride: [2, 2], padding: [1, 1], groups: ec.subsampling_conv_channels) + w["enc.sub.conv.5.bias"]!
        x = silu(conv2d(x, w["enc.sub.conv.6.weight"]!, stride: [1, 1], padding: [0, 0]) + w["enc.sub.conv.6.bias"]!)

        let tOut = x.dim(1)
        x = x.transposed(0, 1, 3, 2).reshaped(1, tOut, -1)
        x = linear(x, "enc.sub.out", hasBias: true)

        for i in 0..<ec.num_hidden_layers {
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

            if (i + 1) % 8 == 0 { eval(x) }
        }

        x = rmsNorm(x, "enc.final_norm", eps: eps)
        let projected = linear(x, "enc.bridge")
        eval(projected)
        return projected
    }

    private func precomputeCrossKV(_ encOut: MLXArray) -> [KV] {
        let dc = meta.decoder
        let heads = dc.num_attention_heads
        let headDim = dc.head_dim
        let eps = dc.rms_norm_eps
        let srcLen = encOut.dim(1)
        var cross: [KV] = []
        cross.reserveCapacity(dc.num_hidden_layers)
        for i in 0..<dc.num_hidden_layers {
            let p = "dec.layers.\(i).cross_attn"
            let k = rmsNorm(linear(encOut, p + ".k_proj").reshaped(1, srcLen, heads, headDim), p + ".k_norm", eps: eps).transposed(0, 2, 1, 3)
            let v = linear(encOut, p + ".v_proj").reshaped(1, srcLen, heads, headDim).transposed(0, 2, 1, 3)
            cross.append((k, v))
        }
        eval(cross.flatMap { [$0.0, $0.1] })
        return cross
    }

    private func decodeStep(_ ids: [Int32], offset: Int, cross: [KV], cache: [KV]?) -> (MLXArray, [KV]) {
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

        for i in 0..<dc.num_hidden_layers {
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

        let lastHidden = rmsNorm(x[0..., (seqLen - 1)..<seqLen, 0...], "dec.final_norm", eps: eps)
        let logits = matmul(lastHidden, embed.T).squeezed(axes: [0, 1])
        return (logits, nextCache)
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
        onChunkProgress: ((Double) -> Void)? = nil
    ) throws -> String {
        defer { MLX.Memory.clearCache() }
        guard !samples.isEmpty else { return "" }

        let maxSamples = CohereTranscribeConfig.maxAudioSamples
        let overlap = CohereTranscribeConfig.chunkOverlapSamples
        let stride = maxSamples - overlap
        var chunks: [(slice: ArraySlice<Float>, endSample: Int)] = []
        if samples.count <= maxSamples {
            chunks.append((samples[...], samples.count))
        } else {
            var pos = 0
            while pos < samples.count {
                let end = min(pos + maxSamples, samples.count)
                chunks.append((samples[pos..<end], end))
                if end == samples.count { break }
                pos += stride
            }
        }

        let prompt = language.promptIds(mode: mode)
        let eos = Int32(meta.decoder.eos_token_id)

        var chunkTexts: [String] = []
        for chunk in chunks {
            try Task.checkCancellation()
            if !Self.isSilentChunk(chunk.slice) {
                let (melData, frames) = mel.compute(audio: Array(chunk.slice))
                if frames > 0 {
                    let encOut = try encode(melData, frames: frames)
                    let cross = precomputeCrossKV(encOut)

                    var (logits, cache) = decodeStep(prompt, offset: 0, cross: cross, cache: nil)
                    var nextTok = argMax(logits, axis: -1).item(Int32.self)
                    var offset = prompt.count
                    var generated: [Int32] = []
                    while nextTok != eos && generated.count < CohereTranscribeConfig.maxSeqLen {
                        try Task.checkCancellation()
                        generated.append(nextTok)
                        let step = decodeStep([nextTok], offset: offset, cross: cross, cache: cache)
                        logits = step.0
                        cache = step.1
                        offset += 1
                        nextTok = argMax(logits, axis: -1).item(Int32.self)
                    }

                    let text = CohereTranscribeUtils.cleanTranscript(tokenizer.decode(generated))
                    if !text.isEmpty { chunkTexts.append(text) }
                    MLX.Memory.clearCache()
                }
            }
            onChunkProgress?(Double(chunk.endSample) / Double(max(samples.count, 1)))
        }

        return CohereTranscribeUtils.mergeOverlappingTranscripts(chunkTexts)
    }
}
