import Accelerate
import CryptoKit
import Foundation
import os

/// Chime 2, Luke Steuber. Unmodified weights and vocabulary, CC BY-SA 4.0.
/// https://huggingface.co/lukeslp/chime — the pinned LTCF file is unmodified.
struct ChimeModel: Sendable {
    enum Failure: Error { case invalidModel, unavailable, memoryPressure, cooldown }
    private let embedding, wx, wr, bias, projection: [Float]
    private let tokens: [String: Int]
    private let vocabulary: [String]
    private static let digest = "55795f14a9cb11ee419e8b33bec749199811fc6fbefa1efbb89bdd6e22c39b53"

    init(data: Data) throws {
        // The digest pins the dimensions, scales, vocabulary and offsets below.
        guard SHA256.hash(data: data).map({ String(format: "%02x", $0) }).joined() == Self.digest else {
            throw Failure.invalidModel
        }
        var offset = 24
        func floats(_ count: Int) -> [Float] {
            defer { offset += count * 4 }
            return data.withUnsafeBytes { bytes in
                Array(UnsafeBufferPointer(start: bytes.baseAddress!.advanced(by: offset)
                    .assumingMemoryBound(to: Float.self), count: count))
            }
        }
        // Dequantize once off the main thread. Accelerate then uses FP32 GEMV.
        func matrix(_ rows: Int, _ cols: Int) -> [Float] {
            let scales = floats(rows)
            var result = [Float](repeating: 0, count: rows * cols)
            data.withUnsafeBytes { bytes in
                let src = bytes.baseAddress!.advanced(by: offset).assumingMemoryBound(to: Int8.self)
                result.withUnsafeMutableBufferPointer { out in
                    vDSP_vflt8(src, 1, out.baseAddress!, 1, vDSP_Length(rows * cols))
                    for i in 0..<rows {
                        let row = out.baseAddress! + i * cols
                        var scale = scales[i]
                        vDSP_vsmul(row, 1, &scale, row, 1, vDSP_Length(cols))
                    }
                }
            }
            offset += rows * cols
            return result
        }
        embedding = matrix(16384, 96)
        wx = matrix(96, 2010)
        wr = matrix(96, 2010)
        projection = matrix(670, 96)
        bias = floats(2010)
        let words = String(decoding: data[offset..<(data.count - 4)], as: UTF8.self)
            .split(separator: "\n").map(String.init)
        guard words.count == 16384, words[1] == "<s>" else { throw Failure.invalidModel }
        vocabulary = words
        tokens = Dictionary(uniqueKeysWithValues: words.enumerated().map { ($1, $0) })
    }

    // Input already excludes the word under the cursor. Keep the current sentence.
    func tokenIDs(_ context: String) -> [Int] {
        let sentence = context.suffix(from: context.lastIndex(where: {
            $0.isNewline || ".!?…".contains($0)
        }).map { context.index(after: $0) } ?? context.startIndex)
        let text = sentence.lowercased().replacingOccurrences(of: "’", with: "'")
        var ids = [Int]()
        var word = ""
        func finish() {
            guard !word.isEmpty else { return }
            ids.append(tokens[word] ?? (word.allSatisfy(\.isNumber) ? 4 : 3))
            word = ""
        }
        for c in text {
            if c.isLetter || c.isNumber || c == "'" || c == "-" { word.append(c) }
            else {
                finish()
                if !c.isWhitespace { ids.append(tokens[String(c)] ?? 5) }
            }
        }
        finish()
        let start = ids.count < 64 ? 0 : ((ids.count - 32) / 32) * 32
        return [1] + ids.dropFirst(start)
    }

    func logits(_ ids: [Int]) -> [Float] {
        var cell = [Float](repeating: 0, count: 670)
        var state = [Float](repeating: 0, count: 96)
        var h = cell
        for id in ids {
            var gates = bias
            embedding.withUnsafeBufferPointer { e in
                cblas_sgemv(CblasRowMajor, CblasTrans, 96, 2010, 1, wx, 2010, e.baseAddress! + id * 96, 1, 1, &gates, 1)
            }
            cblas_sgemv(CblasRowMajor, CblasTrans, 96, 2010, 1, wr, 2010, state, 1, 1, &gates, 1)
            for i in 0..<670 {
                let forget = 1 / (1 + expf(-gates[i]))
                cell[i] = forget * cell[i] + (1 - forget) * tanhf(gates[1340 + i])
                h[i] = tanhf(cell[i]) / (1 + expf(-gates[670 + i]))
            }
            cblas_sgemv(CblasRowMajor, CblasTrans, 670, 96, 1, projection, 96, h, 1, 0, &state, 1)
        }
        var row = [Float](repeating: 0, count: vocabulary.count)
        cblas_sgemv(CblasRowMajor, CblasNoTrans, 16384, 96, 1, embedding, 96, state, 1, 0, &row, 1)
        return row
    }

    func predict(_ context: String, words: KeyboardWordModel) -> [Int: Double] {
        let ids = tokenIDs(context)
        guard ids.count > 1 else { return [:] }
        var row = logits(ids)
        vDSP.add(-vDSP.maximum(row), row, result: &row)
        var count = Int32(row.count)
        row.withUnsafeMutableBufferPointer { v in vvexpf(v.baseAddress!, v.baseAddress!, &count) }
        let total = vDSP.sum(row)
        guard total.isFinite, total > 0 else { return [:] }
        var scores = [Int: Double]()
        for _ in 0..<48 {
            let (index, value) = vDSP.indexOfMaximum(row)
            row[Int(index)] = 0
            let token = vocabulary[Int(index)]
            guard let first = token.first, first.isLetter,
                  let word = words.word(for: token), words.count(of: word) > 1 else { continue }
            scores[word, default: 0] += Double(value / total)
            if scores.count == 16 { break }
        }
        return scores
    }
}

actor ChimePredictor {
    private var model: ChimeModel?
    private var resumeAfter: ContinuousClock.Instant?
    private var unavailable = false

    func memoryWarning() {
        unload()
        resumeAfter = .now + .seconds(120)
    }

    func unload() { model = nil }

    func predict(_ context: String, words: KeyboardWordModel) throws -> [Int: Double] {
        try Task.checkCancellation()
        guard !unavailable else { throw ChimeModel.Failure.unavailable }
        #if !targetEnvironment(simulator) && os(iOS)
        // About 8 MiB for the unpacked matrices, plus vocabulary, loading and safety margin.
        if let resumeAfter, resumeAfter > .now { throw ChimeModel.Failure.cooldown }
        if os_proc_available_memory() < (model == nil ? 28 : 12) * 1_048_576 {
            unload()
            throw ChimeModel.Failure.memoryPressure
        }
        #endif
        if model == nil {
            do {
                guard let url = Bundle(for: KeyboardWordModel.self).url(
                    forResource: "cifg_int8", withExtension: "bin", subdirectory: "Chime"
                ) else {
                    throw ChimeModel.Failure.unavailable
                }
                model = try ChimeModel(data: Data(contentsOf: url, options: .mappedIfSafe))
            } catch {
                unavailable = true
                throw error
            }
        }
        try Task.checkCancellation()
        guard let model else { throw ChimeModel.Failure.unavailable }
        return model.predict(context, words: words)
    }
}
