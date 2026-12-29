import Foundation

/// A second pass for words the touch decoder left alone. Search the mapped lexicon
/// directly so two nearby substitutions do not require two off-centre taps.
@MainActor struct KeyboardSpellingDecoder {
    struct Proposal {
        let word: String
        let features: [Double]
        let suggestOnly: Bool

        var shouldCommit: Bool {
            !suggestOnly && KeyboardCorrectionConfidence.accepts(features)
        }
    }

    private struct Candidate {
        let id: Int
        let cost: Double
        let likelihood: Double
        var score: Double { likelihood - cost }
    }

    let model: KeyboardWordModel

    /// Costs expressed in natural log units. A second edit must fit within the
    /// remaining budget. Visit the exact branch first, including after an edit.
    func propose(_ key: String, logProbability: (Int) -> Double) -> Proposal? {
        let letters = Array(key.utf8)
        guard (3...20).contains(letters.count), letters.allSatisfy({ (97...122).contains($0) }) else { return nil }
        var costs = [Int: Double]()
        var remaining = 2500
        let limit = letters.count >= 5 ? 5.5 : 4.0

        func visit(_ range: Range<Int>, _ depth: Int, _ i: Int, _ edits: Int, _ cost: Double) {
            guard remaining > 0, cost <= limit else { return }
            remaining -= 1
            if i == letters.count {
                let id = range.lowerBound
                // Trailing additions belong to completions, never to automatic repairs.
                if edits > 0, model.bytes(of: id).count == depth, model.count(of: id) >= 6,
                   cost < costs[id, default: .infinity] {
                    costs[id] = cost
                }
                return
            }
            let letter = letters[i]
            if let same = model.child(letter, of: range, depth: depth) {
                visit(same, depth + 1, i + 1, edits, cost)
            }
            guard edits < 2, cost + 1.6 <= limit else { return }
            if i + 1 < letters.count, letters[i + 1] != letter,
               let first = model.child(letters[i + 1], of: range, depth: depth),
               let second = model.child(letter, of: first, depth: depth + 1) {
                visit(second, depth + 2, i + 2, edits + 1, cost + 1.6)
            }
            if letters.count > 3 {
                let duplicate = i > 0 && letters[i - 1] == letter
                visit(range, depth, i + 1, edits + 1, cost + (duplicate ? 1.8 : 3.2))
            }
            model.eachChild(of: range, depth: depth) { child in
                let other = model.bytes(of: child.lowerBound)[depth] | 32
                if other != letter {
                    let nearby = Self.neighbors[Int(letter - 97)].contains(other)
                    visit(child, depth + 1, i + 1, edits + 1, cost + (nearby ? 2.0 : 4.0))
                }
                if cost + 2.7 <= limit, let next = model.child(letter, of: child, depth: depth + 1) {
                    visit(next, depth + 2, i + 1, edits + 1, cost + 2.7)
                }
            }
        }

        visit(1..<model.wordCount, 0, 0, 0, 0)
        var best: Candidate?
        var runner = -Double.infinity
        for (id, cost) in costs {
            let candidate = Candidate(id: id, cost: cost, likelihood: logProbability(id))
            if let previous = best {
                if (candidate.score, -id) > (previous.score, -previous.id) {
                    runner = previous.score
                    best = candidate
                } else {
                    runner = max(runner, candidate.score)
                }
            } else {
                best = candidate
            }
        }
        guard let best else { return nil }
        let word = model.text(of: best.id)
        let lower = word.lowercased()
        let lengthDelta = lower.utf8.count - letters.count
        let frequency = log(Double(model.count(of: best.id)))
        let features: [Double] = [
            Double(letters.count), best.cost, best.likelihood, frequency,
            min(10, best.score - runner), log(Double(costs.count)),
            lower.first == key.first ? 1 : 0, lower.last == key.last ? 1 : 0,
            lengthDelta > 0 ? 1 : 0, lengthDelta < 0 ? 1 : 0,
            best.cost > 4 ? 1 : 0, best.cost == 2 ? 1 : 0,
            best.cost == 4 && lengthDelta == 0 ? 1 : 0
        ]
        // A short token with a distant substitution can easily be an initialism.
        // Offer the candidate but leave committing it to the user.
        return Proposal(word: word, features: features, suggestOnly: letters.count == 3 && best.cost >= 4)
    }

    private static let neighbors: [Set<UInt8>] = (UInt8(97)...122).map { a in
        Set((UInt8(97)...122).filter { b in
            KeyboardSuggestionEngine.areNeighbours(Character(UnicodeScalar(a)), Character(UnicodeScalar(b)))
        })
    }
}
