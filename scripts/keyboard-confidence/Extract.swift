import UIKit

// Standalone simulator target only. Replay one isolated word with known left
// context, a new touch profile and synchronous access to the shipped models.
@MainActor var currentProposal: KeyboardSpellingDecoder.Proposal?

@MainActor var options = [[Any]]()

@main enum Extract {
    @MainActor static func main() throws {
        let model = KeyboardWordModel.bundled!
        let url = Bundle.main.bundleURL.appendingPathComponent("cifg_int8.bin")
        let chime = try ChimeModel(data: Data(contentsOf: url))
        while let line = readLine() {
            try autoreleasepool {
                let fields = line.components(separatedBy: "\t")
                let prefix = fields[2] == "_" ? "" : fields[2]
                let typed = fields.dropFirst(3).map { $0.first! }
                var engine = KeyboardSuggestionEngine(
                    model: model, isSpelledCorrectly: KeyboardSpelling.isCorrect,
                    spellingGuesses: KeyboardSpelling.guesses
                )
                engine.dictionaryCompletions = KeyboardSpelling.completions
                let context = KeyboardSuggestionEngine.Context(String((prefix + String(typed)).suffix(200)), model: model)
                guard context.partial == String(typed) else { return }
                engine.neural = KeyboardContextModel.bundled?.predict(context.history)
                let left = String(prefix.suffix(160)).trimmingCharacters(in: .whitespaces)
                if !left.isEmpty { engine.chimeScores = chime.predict(left, words: model) }
                var touch = KeyboardTouch()
                touch.enabled = true
                for (i, letter) in typed.enumerated() {
                    let tap = touch.resolve(letter, offset: .zero, pitch: CGSize(width: 40, height: 54),
                                            time: 1000 + Double(i) * 0.16)
                    touch.append(tap)
                }
                engine.taps = touch.trace
                options.removeAll()
                currentProposal = nil
                _ = engine.output(context: context, model: model, autocorrects: true)
                if CommandLine.arguments.contains("--rank") {
                    if !options.isEmpty {
                        let record: [Any] = [fields[0], fields[1], String(typed), options]
                        print(String(decoding: try JSONSerialization.data(withJSONObject: record), as: UTF8.self))
                    }
                    return
                }
                guard let proposal = currentProposal else { return }
                let label = proposal.word.lowercased() == fields[1] ? 1 : 0
                let record: [Any] = [fields[0], label, proposal.features]
                print(String(decoding: try JSONSerialization.data(withJSONObject: record), as: UTF8.self))
            }
        }
    }
}
