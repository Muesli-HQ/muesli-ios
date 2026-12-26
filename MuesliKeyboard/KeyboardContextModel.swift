import Accelerate
import Foundation

/// A three-word feed-forward model trained by train-keyboard-context.py.
/// Produces log frequency adjustments, not replacements for the personal dictionary.
final class KeyboardContextModel: Sendable {
    static let bundled: KeyboardContextModel? = Bundle(for: KeyboardWordModel.self)
        .url(forResource: "KeyboardContext", withExtension: "bin")
        .flatMap { try? Data(contentsOf: $0) }.flatMap(KeyboardContextModel.init)

    private let tokens: [Int: Int]
    private let weights: [Float]

    init?(data: Data) {
        let size = 4097 * 16 + 48 * 32 + 32 + 4097 * 32
        guard data.count == (4097 + size) * 4, data.prefix(4) == Data("MKC1".utf8) else { return nil }
        var tokens = [Int: Int]()
        for i in 1...4096 {
            let word = data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 4 * i, as: UInt32.self) }
            tokens[Int(word)] = i
        }
        guard tokens.count == 4096, tokens[0] != nil else { return nil }
        self.tokens = tokens
        weights = data.dropFirst(4097 * 4).withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
    }

    struct Scores: Sendable {
        let model: KeyboardContextModel
        let values: [Float]

        func boost(_ word: Int) -> Double {
            guard let index = model.tokens[word] else { return 1 }
            return exp(0.35 * min(4, max(-4, Double(values[index]))))
        }
    }

    func predict(_ history: [Int]) -> Scores {
        precondition(history.count == 3)
        var input = [Float]()
        for word in history {
            let offset = (tokens[word] ?? 0) * 16
            input.append(contentsOf: weights[offset..<(offset + 16)])
        }
        let matrix = 4097 * 16
        let bias = matrix + 48 * 32
        var hidden = [Float](repeating: 0, count: 32)
        var scores = [Float](repeating: 0, count: 4097)
        weights.withUnsafeBufferPointer { buffer in
            let base = buffer.baseAddress!
            vDSP_mmul(base + matrix, 1, input, 1, &hidden, 1, 32, 1, 48)
            for i in hidden.indices { hidden[i] = tanhf(hidden[i] + weights[bias + i]) }
            vDSP_mmul(base + bias + 32, 1, hidden, 1, &scores, 1, 4097, 1, 32)
        }
        return Scores(model: self, values: scores)
    }
}
