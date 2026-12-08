import Accelerate
import CryptoKit
import Foundation
import MLX
import MLXNN

/// Cohere Transcribe 2 Nano (450M, 8-bit MLX), ported from the Mac app's
/// `CohereTranscribeBackend`. App only. It detects the spoken language and
/// writes clean text with punctuation. Word timings and live previews, which
/// the Mac also offers, aren't ported. The engine actor serializes calls and
/// owns the loaded weights; each chunk runs on the GPU only while Muesli is
/// in the foreground.
final class CohereTranscribeMLX: @unchecked Sendable {
    /// The files the graph below needs, with their SHA-256 at the pinned revision.
    static let hashes = [
        "config.json": "a3b4aa508cda4d7b0e69fb06875e8f3c6d5bf6c49e65ed901f21b2a3711088da",
        "tokenizer.json": "e1d0e811976d86979b8d4320d26b52c626b45588b1d9bb39846613bdb054fee5",
        "cohere_mel_filterbank.bin": "eb5cf9eb93b8038062ebc849b14ec85098abe1c915bc22262be8ad336bcf563a",
        "cohere_mel_window.bin": "6a66c2c694505b41b8987c4885a618e1a32612b43a4935a208a3c9c956b22d02",
        "model.safetensors": "5f7d07f825a565bcca76a8707da17f15c9271585f152f0c8a3529163f75b6615",
    ]
    static let files: Set<String> = Set(hashes.keys).union(["LICENSE"])

    /// Spoken languages, as on the Mac. The model detects which one is used.
    static let languageCodes = ["ar", "de", "el", "en", "es", "fr", "it", "ja", "ko", "nl", "pl", "pt", "vi", "zh"]

    enum LoadError: LocalizedError {
        case checksumMismatch(String)
        case badFile(String)
        var errorDescription: String? {
            switch self {
            case .checksumMismatch(let file): "\(file) doesn't match Cohere Transcribe 2 Nano. Download the model again."
            case .badFile(let file): "\(file) couldn't be read. Download the model again."
            }
        }
    }

    private enum Config {
        // Prompt: prefix, start of context, start of transcript, punctuation,
        // clean mode (not verbatim), auto-detect language.
        static let prompt: [Int32] = [13764, 7, 4, 5, 222, 21]
        static let maxTokens = 512
        static let sampleRate = 16_000
        static let chunkSamples = 35 * 16_000
        static let overlapSamples = 5 * 16_000
    }

    private struct Meta: Decodable {
        struct Encoder: Decodable {
            let hidden_size: Int
            let num_hidden_layers: Int
            let num_attention_heads: Int
            let rms_norm_eps: Float
            let rope_theta: Float
            let conv_kernel_size: Int
            let subsampling_conv_channels: Int
            let num_mel_bins: Int
        }
        struct Decoder: Decodable {
            let hidden_size: Int
            let num_hidden_layers: Int
            let num_attention_heads: Int
            let num_key_value_heads: Int
            let head_dim: Int
            let rms_norm_eps: Float
            let rope_theta: Float
            let eos_token_id: Int
        }
        struct Quant: Decodable {
            let bits: Int
            let group_size: Int
        }
        let encoder: Encoder
        let decoder: Decoder
        let quantization: Quant?
    }

    private typealias KV = (MLXArray, MLXArray)

    private let meta: Meta
    private let w: [String: MLXArray]
    private let mel: CohereMel
    private let tokenizer: CohereTokenizer

    init(directory: URL) throws {
        for (name, hash) in Self.hashes {
            try Self.verify(directory.appendingPathComponent(name), sha256: hash)
        }
        meta = try JSONDecoder().decode(Meta.self, from: Data(contentsOf: directory.appendingPathComponent("config.json")))
        mel = try CohereMel(directory: directory)
        tokenizer = try CohereTokenizer(url: directory.appendingPathComponent("tokenizer.json"))
        // The word-timing head isn't used on iOS; leave it out of memory.
        w = try loadArrays(url: directory.appendingPathComponent("model.safetensors"))
            .filter { !$0.key.hasPrefix("align.") }
        try withError { eval(Array(w.values)) }
    }

    deinit {
        MLX.Memory.clearCache()
    }

    private static func verify(_ url: URL, sha256 expected: String) throws {
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        var hash = SHA256()
        while let data = try file.read(upToCount: 4 * 1_024 * 1_024), !data.isEmpty {
            hash.update(data: data)
        }
        let actual = hash.finalize().map { String(format: "%02x", $0) }.joined()
        guard actual == expected else { throw LoadError.checksumMismatch(url.lastPathComponent) }
    }

    /// Transcribes 16 kHz mono audio. Audio over 35 seconds is split into
    /// chunks that overlap by 5 seconds, merged as on the Mac. Each chunk
    /// runs on the GPU while Muesli is in the foreground, otherwise the CPU.
    func transcribe(samples: [Float], progress: ((Double) -> Void)? = nil) throws -> String {
        defer { MLX.Memory.clearCache() }
        guard !samples.isEmpty else { return "" }
        var starts = [0]
        while starts.last! + Config.chunkSamples < samples.count {
            starts.append(starts.last! + Config.chunkSamples - Config.overlapSamples)
        }
        var texts: [String] = []
        for start in starts {
            try Task.checkCancellation()
            let end = min(start + Config.chunkSamples, samples.count)
            let chunk = samples[start..<end]
            if !Self.isSilent(chunk) {
                let text = try Stream.withNewDefaultStream(device: GPUForeground.isActive ? .gpu : .cpu) {
                    try transcribeChunk(Array(chunk))
                }
                if !text.isEmpty { texts.append(text) }
            }
            progress?(Double(end) / Double(samples.count))
        }
        return CohereTranscriptMerge.merge(texts)
    }

    private func transcribeChunk(_ audio: [Float]) throws -> String {
        let (melData, frames) = mel.compute(audio: audio)
        guard frames > 0 else { return "" }
        let cross = crossKV(try encode(melData, frames: frames))
        let eos = Int32(meta.decoder.eos_token_id)
        var (logits, cache) = decodeStep(Config.prompt, offset: 0, cross: cross, cache: nil)
        var next = argMax(logits, axis: -1).item(Int32.self)
        var offset = Config.prompt.count
        var generated: [Int32] = []
        while next != eos && generated.count < Config.maxTokens {
            try Task.checkCancellation()
            generated.append(next)
            (logits, cache) = decodeStep([next], offset: offset, cross: cross, cache: cache)
            offset += 1
            next = argMax(logits, axis: -1).item(Int32.self)
        }
        return CohereTranscriptMerge.trimRepeatedSuffix(tokenizer.decode(generated))
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func isSilent(_ slice: ArraySlice<Float>) -> Bool {
        var sumSq: Float = 0
        slice.withUnsafeBufferPointer { vDSP_svesq($0.baseAddress!, 1, &sumSq, vDSP_Length($0.count)) }
        let rms = sqrt(sumSq / Float(slice.count))
        return !rms.isFinite || rms < 1e-4
    }

    // MARK: - Graph (same as the Mac's CohereV2MLXEngine)

    private func linear(_ x: MLXArray, _ prefix: String, hasBias: Bool = false) -> MLXArray {
        let y: MLXArray
        if let quant = meta.quantization, let scales = w[prefix + ".scales"], let biases = w[prefix + ".biases"] {
            y = quantizedMM(x, w[prefix + ".weight"]!, scales: scales, biases: biases,
                            transpose: true, groupSize: quant.group_size, bits: quant.bits)
        } else {
            y = matmul(x, w[prefix + ".weight"]!.T)
        }
        return hasBias ? y + w[prefix + ".bias"]! : y
    }

    private func rmsNorm(_ x: MLXArray, _ prefix: String, eps: Float) -> MLXArray {
        MLXFast.rmsNorm(x, weight: w[prefix + ".weight"]!, eps: eps)
    }

    private func encode(_ melData: [Float], frames: Int) throws -> MLXArray {
        let ec = meta.encoder
        let eps = ec.rms_norm_eps
        let heads = ec.num_attention_heads
        let headDim = ec.hidden_size / heads
        let scale = Float(1.0 / sqrt(Double(headDim)))
        let groups = ec.subsampling_conv_channels

        var x = MLXArray(melData, [1, frames, ec.num_mel_bins, 1]).asType(.float16)
        x = silu(conv2d(x, w["enc.sub.conv.0.weight"]!, stride: [2, 2], padding: [1, 1]) + w["enc.sub.conv.0.bias"]!)
        x = conv2d(x, w["enc.sub.conv.2.weight"]!, stride: [2, 2], padding: [1, 1], groups: groups) + w["enc.sub.conv.2.bias"]!
        x = silu(conv2d(x, w["enc.sub.conv.3.weight"]!, stride: [1, 1], padding: [0, 0]) + w["enc.sub.conv.3.bias"]!)
        x = conv2d(x, w["enc.sub.conv.5.weight"]!, stride: [2, 2], padding: [1, 1], groups: groups) + w["enc.sub.conv.5.bias"]!
        x = silu(conv2d(x, w["enc.sub.conv.6.weight"]!, stride: [1, 1], padding: [0, 0]) + w["enc.sub.conv.6.bias"]!)

        let tOut = x.dim(1)
        x = x.transposed(0, 1, 3, 2).reshaped(1, tOut, -1)
        x = linear(x, "enc.sub.out", hasBias: true)

        for i in 0..<ec.num_hidden_layers {
            try Task.checkCancellation()
            let p = "enc.layers.\(i)"

            let n1 = rmsNorm(x, p + ".norm_ff1", eps: eps)
            let ff1 = linear(silu(linear(n1, p + ".ff1.gate_proj", hasBias: true)) * linear(n1, p + ".ff1.up_proj", hasBias: true),
                             p + ".ff1.down_proj", hasBias: true)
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
            let halves = linear(nc, p + ".conv.pw1", hasBias: true).split(parts: 2, axis: -1)
            var h = halves[0] * sigmoid(halves[1])
            let pad = (ec.conv_kernel_size - 1) / 2
            h = conv1d(h, w[p + ".conv.dw.weight"]!, stride: 1, padding: pad, groups: ec.hidden_size) + w[p + ".conv.dw.bias"]!
            x = x + linear(silu(h), p + ".conv.pw2", hasBias: true)

            let n2 = rmsNorm(x, p + ".norm_ff2", eps: eps)
            let ff2 = linear(silu(linear(n2, p + ".ff2.gate_proj", hasBias: true)) * linear(n2, p + ".ff2.up_proj", hasBias: true),
                             p + ".ff2.down_proj", hasBias: true)
            x = x + Float(0.5) * ff2

            // Submit several layers together and surface GPU errors here.
            if (i + 1) % 8 == 0 { try withError { eval(x) } }
        }

        let projected = linear(rmsNorm(x, "enc.final_norm", eps: eps), "enc.bridge")
        try withError { eval(projected) }
        return projected
    }

    private func crossKV(_ encOut: MLXArray) -> [KV] {
        let dc = meta.decoder
        let srcLen = encOut.dim(1)
        let cross: [KV] = (0..<dc.num_hidden_layers).map { i in
            let p = "dec.layers.\(i).cross_attn"
            let k = rmsNorm(linear(encOut, p + ".k_proj").reshaped(1, srcLen, dc.num_attention_heads, dc.head_dim),
                            p + ".k_norm", eps: dc.rms_norm_eps).transposed(0, 2, 1, 3)
            let v = linear(encOut, p + ".v_proj").reshaped(1, srcLen, dc.num_attention_heads, dc.head_dim).transposed(0, 2, 1, 3)
            return (k, v)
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
            let sa = MLXFast.scaledDotProductAttention(queries: q, keys: k, values: v, scale: scale,
                                                       mask: seqLen > 1 ? .causal : .none)
                .transposed(0, 2, 1, 3).reshaped(1, seqLen, dc.hidden_size)
            x = x + linear(sa, p + ".self_attn.o_proj")

            let nc = rmsNorm(x, p + ".cross_norm", eps: eps)
            let cq = rmsNorm(linear(nc, p + ".cross_attn.q_proj").reshaped(1, seqLen, heads, headDim), p + ".cross_attn.q_norm", eps: eps).transposed(0, 2, 1, 3)
            let ca = MLXFast.scaledDotProductAttention(queries: cq, keys: cross[i].0, values: cross[i].1, scale: scale, mask: .none)
                .transposed(0, 2, 1, 3).reshaped(1, seqLen, dc.hidden_size)
            x = x + linear(ca, p + ".cross_attn.o_proj")

            let nf = rmsNorm(x, p + ".ffn_norm", eps: eps)
            x = x + linear(silu(linear(nf, p + ".ffn.gate_proj")) * linear(nf, p + ".ffn.up_proj"), p + ".ffn.down_proj")
        }

        let lastHidden = rmsNorm(x[0..., (seqLen - 1)..<seqLen, 0...], "dec.final_norm", eps: eps)
        let logits = matmul(lastHidden, embed.T).squeezed(axes: [0, 1])
        return (logits, nextCache)
    }
}

/// Text helpers from the Mac's `CohereTranscribeUtils`.
enum CohereTranscriptMerge {
    /// Joins the text of overlapping chunks, dropping the words a chunk repeats
    /// from the end of the previous one. Matches word trigrams in the last 40
    /// words of the text so far against the first 40 of the next chunk.
    static func merge(_ transcripts: [String]) -> String {
        guard var merged = transcripts.first else { return "" }
        let normalize: (String) -> String = { $0.lowercased().filter(\.isLetter) }
        for next in transcripts.dropFirst() {
            let prevWords = merged.split(separator: " ").map(String.init)
            let nextWords = next.split(separator: " ").map(String.init)
            guard !prevWords.isEmpty, !nextWords.isEmpty else {
                if !next.isEmpty { merged += " " + next }
                continue
            }
            let tail = prevWords.suffix(40).map(normalize)
            var trigrams: [String: Int] = [:]
            if tail.count >= 3 {
                for j in 0...(tail.count - 3) { trigrams["\(tail[j])|\(tail[j + 1])|\(tail[j + 2])"] = j }
            }
            let head = nextWords.prefix(40).map(normalize)
            var anchor = -1
            var runEnd = 0
            if head.count >= 3 {
                for j in 0...(head.count - 3) {
                    guard let tailPos = trigrams["\(head[j])|\(head[j + 1])|\(head[j + 2])"] else { continue }
                    var run = 3
                    while tailPos + run < tail.count, j + run < head.count, tail[tailPos + run] == head[j + run] { run += 1 }
                    anchor = j
                    runEnd = j + run
                    break
                }
            }
            if anchor >= 0 {
                let added = (nextWords.prefix(anchor) + nextWords.dropFirst(runEnd)).joined(separator: " ")
                if !added.isEmpty { merged += " " + added }
            } else {
                merged += " " + next
            }
        }
        return merged
    }

    /// Cuts text where a sentence repeats one of the three before it, which
    /// the decoder sometimes does at the end of a chunk.
    static func trimRepeatedSuffix(_ text: String) -> String {
        let sentences = text.components(separatedBy: ". ")
        guard sentences.count >= 4 else { return text }
        for i in 1..<sentences.count {
            let current = sentences[i].trimmingCharacters(in: .whitespacesAndNewlines)
            guard !current.isEmpty else { continue }
            for j in max(0, i - 3)..<i where current == sentences[j].trimmingCharacters(in: .whitespacesAndNewlines) {
                let kept = sentences[0..<i].joined(separator: ". ")
                return kept.hasSuffix(".") || kept.hasSuffix("!") || kept.hasSuffix("?") ? kept : kept + "."
            }
        }
        return text
    }

    /// Decodes SentencePiece `<0xXX>` byte-fallback runs into UTF-8 text.
    static func decodeByteFallback(_ text: String) -> String {
        guard text.contains("<0x") else { return text }
        var output = ""
        let chars = Array(text)
        var i = 0
        var bytes: [UInt8] = []
        func flush() {
            if !bytes.isEmpty { output += String(decoding: bytes, as: UTF8.self); bytes.removeAll() }
        }
        while i < chars.count {
            if i + 5 < chars.count, chars[i] == "<", chars[i + 1] == "0", chars[i + 2] == "x", chars[i + 5] == ">",
               let byte = UInt8(String(chars[(i + 3)...(i + 4)]), radix: 16) {
                bytes.append(byte)
                i += 6
            } else {
                flush()
                output.append(chars[i])
                i += 1
            }
        }
        flush()
        return output
    }
}

/// SentencePiece id-to-text table from `tokenizer.json`.
private final class CohereTokenizer {
    private let idToToken: [String]
    private let specialIDs: Set<Int>

    init(url: URL) throws {
        guard let root = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any],
              let model = root["model"] as? [String: Any],
              let vocab = model["vocab"] as? [String: Int] else {
            throw CohereTranscribeMLX.LoadError.badFile("tokenizer.json")
        }
        let added = root["added_tokens"] as? [[String: Any]] ?? []
        let maxID = max(vocab.values.max() ?? 0, added.compactMap { $0["id"] as? Int }.max() ?? 0)
        var table = [String](repeating: "", count: maxID + 1)
        for (token, id) in vocab where id >= 0 && id < table.count { table[id] = token }
        var specials = Set<Int>()
        for item in added {
            guard let id = item["id"] as? Int, id >= 0, id < table.count else { continue }
            if let content = item["content"] as? String { table[id] = content }
            if (item["special"] as? Bool) == true { specials.insert(id) }
        }
        idToToken = table
        specialIDs = specials
    }

    func decode(_ ids: [Int32]) -> String {
        let raw = ids.reduce(into: "") { text, id in
            let index = Int(id)
            if index >= 0, index < idToToken.count, !specialIDs.contains(index) { text += idToToken[index] }
        }
        return CohereTranscriptMerge.decodeByteFallback(raw)
            .replacingOccurrences(of: "\u{2581}", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

/// NeMo-style log-mel features, row-major `[frames, 128]`, as on the Mac.
private final class CohereMel {
    private let filterBank: [Float] // [128, 257]
    private let window: [Float]     // [400]
    private let nMels = 128
    private let nFFT = 512
    private let nBins = 257
    private let hop = 160
    private let winLength = 400
    private let fftSetup: FFTSetup
    private let fftLog2n: vDSP_Length = 9

    init(directory: URL) throws {
        func floats(_ name: String, count: Int) throws -> [Float] {
            let data = try Data(contentsOf: directory.appendingPathComponent(name))
            guard data.count >= count * MemoryLayout<Float>.stride else {
                throw CohereTranscribeMLX.LoadError.badFile(name)
            }
            return data.withUnsafeBytes { Array($0.bindMemory(to: Float.self).prefix(count)) }
        }
        filterBank = try floats("cohere_mel_filterbank.bin", count: nMels * nBins)
        window = try floats("cohere_mel_window.bin", count: winLength)
        guard let setup = vDSP_create_fftsetup(fftLog2n, FFTRadix(kFFTRadix2)) else {
            throw CohereTranscribeMLX.LoadError.badFile("FFT setup")
        }
        fftSetup = setup
    }

    deinit {
        vDSP_destroy_fftsetup(fftSetup)
    }

    func compute(audio: [Float]) -> (data: [Float], frames: Int) {
        let count = audio.count
        guard count > 0 else { return ([], 0) }
        // Pre-emphasis 0.97.
        var preemph = [Float](repeating: 0, count: count)
        preemph[0] = audio[0]
        if count > 1 {
            var negCoeff: Float = -0.97
            audio.withUnsafeBufferPointer { a in
                preemph.withUnsafeMutableBufferPointer { o in
                    vDSP_vsmul(a.baseAddress!, 1, &negCoeff, o.baseAddress! + 1, 1, vDSP_Length(count - 1))
                    vDSP_vadd(o.baseAddress! + 1, 1, a.baseAddress! + 1, 1, o.baseAddress! + 1, 1, vDSP_Length(count - 1))
                }
            }
        }
        let pad = nFFT / 2
        var padded = [Float](repeating: 0, count: pad + count + pad)
        padded.replaceSubrange(pad..<(pad + count), with: preemph)

        let frames = min(1 + (padded.count - nFFT) / hop, 3500)
        let halfN = nFFT / 2
        var frame = [Float](repeating: 0, count: nFFT)
        var realPart = [Float](repeating: 0, count: halfN)
        var imagPart = [Float](repeating: 0, count: halfN)
        var power = [Float](repeating: 0, count: frames * nBins)
        var reSq = [Float](repeating: 0, count: halfN - 1)
        var imSq = [Float](repeating: 0, count: halfN - 1)

        padded.withUnsafeBufferPointer { paddedBuf in
            for f in 0..<frames {
                frame.withUnsafeMutableBufferPointer { frameBuf in
                    vDSP_vmul(paddedBuf.baseAddress! + f * hop, 1, window, 1, frameBuf.baseAddress!, 1, vDSP_Length(winLength))
                    vDSP_vclr(frameBuf.baseAddress! + winLength, 1, vDSP_Length(nFFT - winLength))
                }
                realPart.withUnsafeMutableBufferPointer { r in
                    imagPart.withUnsafeMutableBufferPointer { im in
                        var split = DSPSplitComplex(realp: r.baseAddress!, imagp: im.baseAddress!)
                        frame.withUnsafeBufferPointer { frameBuf in
                            frameBuf.baseAddress!.withMemoryRebound(to: DSPComplex.self, capacity: halfN) {
                                vDSP_ctoz($0, 2, &split, 1, vDSP_Length(halfN))
                            }
                        }
                        vDSP_fft_zrip(fftSetup, &split, 1, fftLog2n, FFTDirection(kFFTDirection_Forward))
                        // vDSP scales by 2, so power is 4x torch.stft's.
                        var quarter: Float = 0.25
                        power.withUnsafeMutableBufferPointer { ps in
                            let dst = ps.baseAddress! + f * nBins
                            dst[0] = r[0] * r[0] * 0.25
                            dst[halfN] = im[0] * im[0] * 0.25
                            vDSP_vsq(r.baseAddress! + 1, 1, &reSq, 1, vDSP_Length(halfN - 1))
                            vDSP_vsq(im.baseAddress! + 1, 1, &imSq, 1, vDSP_Length(halfN - 1))
                            vDSP_vadd(reSq, 1, imSq, 1, dst + 1, 1, vDSP_Length(halfN - 1))
                            vDSP_vsmul(dst + 1, 1, &quarter, dst + 1, 1, vDSP_Length(halfN - 1))
                        }
                    }
                }
            }
        }

        var powerT = [Float](repeating: 0, count: nBins * frames)
        vDSP_mtrans(power, 1, &powerT, 1, vDSP_Length(nBins), vDSP_Length(frames))
        var melRaw = [Float](repeating: 0, count: nMels * frames)
        vDSP_mmul(filterBank, 1, powerT, 1, &melRaw, 1, vDSP_Length(nMels), vDSP_Length(frames), vDSP_Length(nBins))

        var zeroGuard: Float = 5.960464477539063e-08 // 2^-24
        var logMel = [Float](repeating: 0, count: nMels * frames)
        vDSP_vsadd(melRaw, 1, &zeroGuard, &logMel, 1, vDSP_Length(nMels * frames))
        var length = Int32(nMels * frames)
        vvlogf(&logMel, logMel, &length)

        // Normalize each mel band to zero mean and unit variance.
        var normMel = [Float](repeating: 0, count: nMels * frames)
        let n = vDSP_Length(frames)
        let invNm1 = 1.0 / Float(max(frames - 1, 1))
        var centered = [Float](repeating: 0, count: frames)
        for m in 0..<nMels {
            let offset = m * frames
            var mean: Float = 0
            logMel.withUnsafeBufferPointer { vDSP_meanv($0.baseAddress! + offset, 1, &mean, n) }
            var negMean = -mean
            logMel.withUnsafeBufferPointer { vDSP_vsadd($0.baseAddress! + offset, 1, &negMean, &centered, 1, n) }
            var sumSq: Float = 0
            vDSP_dotpr(centered, 1, centered, 1, &sumSq, n)
            var invStd = 1.0 / (sqrtf(sumSq * invNm1) + 1e-05)
            normMel.withUnsafeMutableBufferPointer { vDSP_vsmul(centered, 1, &invStd, $0.baseAddress! + offset, 1, n) }
        }
        var out = [Float](repeating: 0, count: frames * nMels)
        vDSP_mtrans(normMel, 1, &out, 1, vDSP_Length(frames), vDSP_Length(nMels))
        return (out, frames)
    }
}
