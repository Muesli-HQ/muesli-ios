import Foundation

struct KeyboardSuggestion: Equatable, Identifiable {
    enum Kind: Equatable {
        /// Finishes the word being typed, or is the next word.
        case word
        /// Replaces the typed word when the user types a space.
        case correction
        /// Keeps the typed word as it is.
        case literal
    }

    let text: String
    let kind: Kind
    var id: String { "\(kind)-\(text)" }
}

/// What the user has said and saved: their dictations and their dictionary.
/// Built on the device from history already in the App Group. Typed text is
/// never stored.
struct KeyboardPersonalWords: Sendable {
    /// Use the same lookup key for dictations, custom words and correction decisions.
    static func key(_ word: String) -> String {
        word.lowercased().replacingOccurrences(of: "\u{2019}", with: "'")
    }

    private(set) var forms: [String: String] = [:]
    private(set) var counts: [String: Int] = [:]
    private(set) var followers: [String: [String: Int]] = [:]
    private(set) var total = 0
    private(set) var byInitial = [Character: [String]]()
    /// Added by the user, so trusted after a single appearance.
    private(set) var dictionary: Set<String> = []

    init(dictations: [String] = [], customWords: [String] = []) {
        for text in dictations {
            if Task.isCancelled { return }
            for sentence in text.split(whereSeparator: { ".!?\n".contains($0) }) {
                var previous: String?
                for piece in sentence.split(separator: " ") {
                    let word = piece.trimmingCharacters(in: .punctuationCharacters)
                        .replacingOccurrences(of: "\u{2019}", with: "'")
                    guard !word.isEmpty, word.allSatisfy({ $0.isLetter || $0 == "'" }) else { previous = nil; continue }
                    let key = KeyboardPersonalWords.key(word)
                    counts[key, default: 0] += 1
                    total += 1
                    // The first word of a sentence has a capital of its own.
                    if previous != nil || forms[key] == nil { forms[key] = previous == nil ? key : word }
                    if let previous { followers[previous, default: [:]][key, default: 0] += 1 }
                    previous = piece.last?.isPunctuation == true ? nil : key
                }
            }
        }
        for word in customWords where !word.isEmpty && !word.contains(" ") {
            if Task.isCancelled { return }
            let key = KeyboardPersonalWords.key(word)
            dictionary.insert(key)
            forms[key] = word
            counts[key, default: 0] += 5
            total += 5
        }
        for key in counts.keys where isKnown(key) {
            if let first = key.first { byInitial[first, default: []].append(key) }
        }
    }

    /// A word heard once may be a transcription mistake.
    func isKnown(_ key: String) -> Bool { dictionary.contains(key) || counts[key, default: 0] >= 2 }
}

/// Suggests words from what comes before the cursor. Runs on every keystroke,
/// on the main thread, without a network or a loaded model.
@MainActor
struct KeyboardSuggestionEngine {
    struct Output: Equatable {
        /// Left to right; the best guess is in the middle, as on Apple's keyboard.
        var suggestions: [KeyboardSuggestion] = []
        /// What a space turns the typed word into.
        var correction: String?
        var odds = [Character: Double]()
    }

    let model: KeyboardWordModel?
    var personal = KeyboardPersonalWords()
    /// Text replacements from iOS Settings, by lowercase shortcut.
    var replacements: [String: String] = [:]
    /// Names from Contacts and iOS's own word list, lowercase.
    var lexicon: Set<String> = []
    /// Corrections the user undid or declined.
    var declined: Set<String> = []
    /// iOS's spelling dictionary. Only consulted for words the model doesn't know well.
    var isSpelledCorrectly: @MainActor (String) -> Bool = { _ in false }
    /// iOS's own corrections, best first, for words more than one slip away.
    var spellingGuesses: @MainActor (String) -> [String] = { _ in [] }

    var dictionaryCompletions: @MainActor (String) -> [String] = { _ in [] }
    var neural: KeyboardContextModel.Scores?
    var chimeScores = [Int: Double]()
    var taps = [KeyboardTouch.Tap]()

    private static let shown = 3
    /// The model's source has some typos of its own; rarer words also need iOS to agree.
    private static let trustedCount = 40
    /// Swapped, doubled, missed or neighbouring letters cost this or less.
    private static let commonSlipCost = 2.5

    func output(before text: String, autocorrects: Bool) -> Output {
        guard let model else { return Output() }
        let context = Context(text, model: model)
        return output(context: context, model: model, autocorrects: autocorrects)
    }

    func output(context: Context, model: KeyboardWordModel, autocorrects: Bool) -> Output {
        let probability = Probability(context: context, model: model, personal: personal, neural: neural, chimeScores: chimeScores)
        var mass = [Double](repeating: 0, count: 26)
        let key = KeyboardPersonalWords.key(context.partial)
        let candidates = completions(of: key, probability, mass: &mass)
        let floor = mass.reduce(0, +) * 0.0005
        var odds = [Character: Double]()
        if floor > 0 {
            for i in mass.indices { odds[Character(UnicodeScalar(97 + i)!)] = log1p(mass[i] / floor) }
        }
        var result = suggestions(context, probability, autocorrects, candidates)
        if autocorrects, result.suggestions.count < Self.shown {
            addAlternatives(to: &result, partial: context.partial, probability: probability)
        }
        if autocorrects {
            rankAlternatives(&result, partial: context.partial, probability: probability)
        }
        result.odds = odds
        return result
    }

    /// Only fill unused places after prefix, dictionary and correction selection.
    /// Neither the spacebar decision nor next-key hit targets use these alternatives.
    private func addAlternatives(to result: inout Output, partial: String, probability: Probability) {
        let key = KeyboardPersonalWords.key(partial)
        guard (2...24).contains(taps.count), key.elementsEqual(taps.map(\.letter)),
              partial.dropFirst().allSatisfy(\.isLowercase),
              !declined.contains(key), replacements[key] == nil,
              !personal.isKnown(key), !lexicon.contains(key) else { return }

        // Longer unknown words already went through one-edit search unless we
        // chose a correction. Real words can still be one key off ("foe"/"for").
        guard taps.count == 2 || result.correction != nil || isKnown(partial) else { return }
        let originalCount = result.suggestions.count
        for repair in repairs(of: partial, probability, forDisplay: true) {
            let lower = repair.text.lowercased()
            guard lower != key, !result.suggestions.contains(where: { $0.text.lowercased() == lower }) else { continue }
            result.suggestions.append(.init(text: Self.matchCase(repair.text, of: partial), kind: .word))
            if result.suggestions.count == Self.shown { break }
        }
        if originalCount < 2 { result.suggestions = Self.centred(result.suggestions) }
    }

    /// Rescore same-length spelling alternatives after generation. Never evict
    /// a completion or override a touch-based decision at a key boundary.
    private func rankAlternatives(_ output: inout Output, partial: String, probability: Probability) {
        guard let model, (2...24).contains(taps.count), !output.suggestions.isEmpty,
              partial.dropFirst().allSatisfy(\.isLowercase),
              taps.allSatisfy({ max(abs($0.offset.x), abs($0.offset.y)) <= 0.18 }) else { return }
        let key = KeyboardPersonalWords.key(partial)
        guard key.elementsEqual(taps.map(\.letter)), !declined.contains(key),
              replacements[key] == nil, !personal.isKnown(key), !lexicon.contains(key) else { return }
        let primary = output.suggestions.count > 1 ? 1 : 0
        let original = output.correction?.lowercased()
        if let original, original == key || original.count != taps.count { return }
        let hasCompletion = output.suggestions.contains {
            let word = $0.text.lowercased()
            return word != key && word.hasPrefix(key)
        }
        if hasCompletion {
            // Keep the prefix and spacebar behavior intact. Move a spelling
            // alternative to the center only with strong contextual support.
            guard original == nil, output.suggestions.count > 1, !probability.chimeScores.isEmpty,
                  output.suggestions[primary].text.lowercased().hasPrefix(key) else { return }
            let completion = output.suggestions[primary].text.lowercased()
            let baseline = probability.of(word: model.word(for: completion), key: completion)
            var best = baseline * 100
            var winner = primary
            for (index, suggestion) in output.suggestions.enumerated() where index != primary {
                let word = suggestion.text.lowercased()
                guard word != key, word.count == taps.count, let id = model.word(for: word),
                      (probability.chimeScores[id] ?? 0) >= 0.05 else { continue }
                let score = probability.of(word: id, key: word)
                if score > best {
                    best = score
                    winner = index
                }
            }
            output.suggestions.swapAt(primary, winner)
            return
        }
        let literal = model.word(for: key)
        let literalScore = log(probability.of(word: literal, key: key))
        var ranked = [(index: Int, score: Double)]()
        for (index, suggestion) in output.suggestions.enumerated() {
            let word = suggestion.text.lowercased()
            guard word != key else { continue }
            guard word.count == taps.count, let id = model.word(for: word),
                  model.count(of: id) >= 20 else { continue }
            let edits = zip(key, word).filter { $0 != $1 }
            guard edits.count == 1, let edit = edits.first, Self.areNeighbours(edit.0, edit.1) else { continue }
            let likelihood = log(probability.of(word: id, key: word))
            let features: [Double] = [
                Double(taps.count), taps.count == 2 ? 1 : 0, taps.count == 3 ? 1 : 0,
                key.first == word.first ? 1 : 0, key.last == word.last ? 1 : 0,
                likelihood, log(Double(model.count(of: id))), likelihood - literalScore,
                log1p(Double(literal.map { model.count(of: $0) } ?? 0)),
                log1p(1000 * (probability.chimeScores[id] ?? 0)),
                log(probability.neural?.boost(id) ?? 1),
                index == primary ? 1 : 0, original == word ? 1 : 0,
                Double(output.suggestions.count)
            ]
            let score = KeyboardCandidateRanker.score(features)
            ranked.append((index, score))
        }
        guard !ranked.isEmpty else { return }
        applyRanking(ranked, to: &output, partial: partial, primary: primary, literal: literal)
    }

    private func applyRanking(_ ranked: [(index: Int, score: Double)], to output: inout Output,
                              partial: String, primary: Int, literal: Int?) {
        guard let top = ranked.max(by: { $0.score < $1.score }) else { return }
        if output.correction != nil {
            // Only reconsider an existing correction if the ranker evaluated it.
            guard let current = ranked.first(where: { $0.index == primary }) else { return }
            if current.score < KeyboardCandidateRanker.keep {
                output.correction = nil
                output.suggestions[primary] = .init(text: output.suggestions[primary].text, kind: .word)
            }
            return
        }

        let choice = output.suggestions[top.index]
        let margin = top.score - (ranked.filter { $0.index != top.index }.map(\.score).max() ?? -.infinity)
        if margin >= 1, top.index != primary, ranked.contains(where: { $0.index == primary }) {
            output.suggestions.swapAt(primary, top.index)
        }
        guard top.score >= KeyboardCandidateRanker.promote, margin >= 1,
              literal == nil, !isKnown(partial), output.suggestions.count < Self.shown else { return }
        let others = output.suggestions.filter { $0 != choice }
        output.correction = choice.text
        output.suggestions = [.init(text: partial, kind: .literal),
                              .init(text: choice.text, kind: .correction)] + others
    }

    private func suggestions(_ context: Context, _ probability: Probability, _ autocorrects: Bool, _ candidates: [String]) -> Output {
        guard !context.partial.isEmpty else {
            let ranked = nextWords(probability)
            // No usable followers, e.g. after an unfamiliar name. Only offer
            // standalone common words when there is no partial word to replace.
            let words = ranked.isEmpty ? ["the", "I", "and"] : ranked
            return Output(suggestions: Self.centred(words.prefix(Self.shown).map { .init(text: $0, kind: .word) }))
        }

        let partial = context.partial
        var correction = autocorrects ? self.correction(for: partial, probability) : nil
        let proposal = autocorrects && correction == nil ? spellingProposal(for: partial, probability) : nil
        if let proposal, proposal.shouldCommit {
            correction = Self.matchCase(proposal.word, of: partial)
        }
        var completions = candidates
            .filter { $0.caseInsensitiveCompare(partial) != .orderedSame || $0 != partial && correction == nil }
            .map { Self.matchCase($0, of: partial) }
            .filter { $0 != partial && $0 != correction }
        // A final letter on the way to a longer word is weak evidence of
        // an extra tap. Prefer the completion over silently trimming the stem.
        if let correction, partial.count >= 3, correction.lowercased() == partial.dropLast().lowercased(),
           replacements[KeyboardPersonalWords.key(partial)] == nil,
           partial.lowercased().elementsEqual(taps.map(\.letter)),
           taps.allSatisfy({ max(abs($0.offset.x), abs($0.offset.y)) <= 0.18 }),
           let first = completions.first, first.lowercased().hasPrefix(partial.lowercased()) {
            let choices = (completions + [correction]).prefix(Self.shown)
            return Output(suggestions: Self.centred(choices.map { .init(text: $0, kind: .word) }))
        }
        if let correction {
            return Output(suggestions: [.init(text: partial, kind: .literal), .init(text: correction, kind: .correction)]
                + completions.prefix(1).map { .init(text: $0, kind: .word) }, correction: correction)
        }
        if let proposal, completions.count < Self.shown {
            let alternative = Self.matchCase(proposal.word, of: partial)
            if !completions.contains(alternative) { completions.append(alternative) }
        }
        if completions.count < Self.shown, !isKnown(partial) {
            for candidate in repairs(of: partial, probability).prefix(Self.shown) {
                let text = Self.matchCase(candidate.text, of: partial)
                if !completions.contains(text), text != partial { completions.append(text) }
            }
        }
        let fallback = completions.isEmpty
        if fallback, let model, (2...32).contains(partial.count) {
            // Try the system dictionary only after local prefixes and repairs
            // run out. Never promote these to automatic corrections.
            let key = KeyboardPersonalWords.key(partial)
            let known = isKnown(partial)
            func add(_ word: String, prefix: Bool) {
                let lower = word.lowercased()
                guard lower != key, !prefix || lower.hasPrefix(key),
                      word.allSatisfy(Context.isWordCharacter),
                      !completions.contains(where: { $0.lowercased() == lower }) else { return }
                if let id = model.word(for: lower), model.count(of: id) <= 1 { return }
                completions.append(Self.matchCase(word, of: partial))
            }
            for word in dictionaryCompletions(partial).prefix(12) { add(word, prefix: true) }
            if completions.isEmpty, !known, !declined.contains(key), partial.count >= 3 {
                for word in spellingGuesses(partial).prefix(6) { add(word, prefix: false) }
            }
        }
        return Output(suggestions: Self.centred(completions.prefix(Self.shown).map { .init(text: $0, kind: .word) }))
    }

    private static func centred(_ ranked: [KeyboardSuggestion]) -> [KeyboardSuggestion] {
        ranked.count < 2 ? ranked : [ranked[1], ranked[0]] + ranked.dropFirst(2)
    }

    // MARK: - Candidates

    private func nextWords(_ probability: Probability) -> [String] {
        guard let model else { return [] }
        var scores: [String: Double] = [:]
        for word in probability.likelyWords {
            let text = model.text(of: word)
            scores[text] = probability.of(word: word, key: text.lowercased())
        }
        for key in probability.personalFollowers.keys where personal.isKnown(key) {
            if let word = model.word(for: key), model.count(of: word) == 0 { continue }
            let text = form(of: key)
            scores[text] = probability.of(word: model.word(for: key), key: key)
        }
        return Self.ranked(scores)
    }

    private func completions(of prefix: String, _ probability: Probability, mass: inout [Double]) -> [String] {
        guard let model else { return [] }
        let key = prefix
        let length = key.utf8.count
        var scores = [String: Double]()
        var leaders = [(Int, Double)]()
        if length == 0 {
            for word in probability.likelyWords {
                guard let c = model.bytes(of: word).first else { continue }
                let i = Int(c | 32) - 97
                if mass.indices.contains(i) { mass[i] += probability.of(word: word, key: model.text(of: word).lowercased()) }
            }
            return []
        }
        for word in model.words(startingWith: key) where model.count(of: word) > 0 {
            let bytes = model.bytes(of: word)
            let score = probability.of(word: word, key: personal.total == 0 ? "" : model.text(of: word).lowercased())
            if bytes.count > length {
                let i = Int(bytes[length] | 32) - 97
                if mass.indices.contains(i) { mass[i] += score }
            }
            if leaders.count == 4 && score <= leaders[3].1 { continue }
            let index = leaders.firstIndex { $0.1 < score } ?? leaders.count
            leaders.insert((word, score), at: index)
            if leaders.count > 4 { leaders.removeLast() }
        }
        for (word, score) in leaders { scores[model.text(of: word)] = score }
        for candidate in personal.byInitial[key.first!, default: []] where candidate.hasPrefix(key) {
            let word = model.word(for: candidate)
            if let word, model.count(of: word) == 0 { continue }
            if let word { scores[model.text(of: word)] = nil }
            let score = probability.of(word: word, key: candidate)
            scores[form(of: candidate)] = score
            if word == nil, let c = candidate.utf8.dropFirst(length).first, (97...122).contains(c) {
                mass[Int(c) - 97] += score
            }
        }
        return Self.ranked(scores)
    }

    private static func ranked(_ scores: [String: Double]) -> [String] {
        scores.sorted { ($0.value, $1.key) > ($1.value, $0.key) }.prefix(shown + 1).map(\.key)
    }

    /// How the word is written: the user's own way, else the model's.
    private func form(of key: String) -> String {
        if personal.dictionary.contains(key), let form = personal.forms[key] { return form }
        if let word = model?.word(for: key), model?.count(of: word) ?? 0 > 1 { return model?.text(of: word) ?? key }
        return personal.forms[key] ?? key
    }

    // MARK: - Correction

    func isKnown(_ word: String) -> Bool {
        let key = KeyboardPersonalWords.key(word)
        if personal.isKnown(key) || lexicon.contains(key) { return true }
        if let index = model?.word(for: key) {
            // 0 and 1 are the builder's "known, but don't push it" marks.
            let count = model?.count(of: index) ?? 0
            if count <= 1 || count >= Self.trustedCount { return true }
        }
        return isSpelledCorrectly(word)
    }

    /// Keep valid words, contact names, shortcuts and deliberate spellings intact.
    /// Only reconsider a complete set of local keypresses, never restored host text.
    private func spellingProposal(for partial: String, _ probability: Probability) -> KeyboardSpellingDecoder.Proposal? {
        let key = KeyboardPersonalWords.key(partial)
        guard let model, key.count >= 3, key.elementsEqual(taps.map(\.letter)),
              partial.dropFirst().allSatisfy(\.isLowercase), !declined.contains(key),
              !isKnown(partial), model.word(for: key) == nil else { return nil }
        return KeyboardSpellingDecoder(model: model).propose(key) { id in
            log(probability.of(word: id, key: personal.total == 0 ? "" : model.text(of: id).lowercased()))
        }
    }

    private func correction(for partial: String, _ probability: Probability) -> String? {
        let key = KeyboardPersonalWords.key(partial)
        guard !declined.contains(key) else { return nil }
        if let replacement = replacements[key] { return replacement }
        guard let model, !personal.dictionary.contains(key) else { return nil }

        // "i", "i'm", "monday": the only way these are written.
        if let word = model.word(for: key), Self.alwaysCapitalized(key), partial == key {
            return model.text(of: word)
        }
        // Acronyms and names like "iPhone" are typed on purpose.
        guard partial.dropFirst().allSatisfy({ !$0.isUppercase }) else { return nil }
        if let contraction = contraction(of: key) { return Self.matchCase(contraction, of: partial) }
        guard key.count >= 2, !personal.isKnown(key), !lexicon.contains(key) else { return nil }

        if let spatial = spatialCorrection(key, probability) {
            return spatial.lowercased() == key ? nil : Self.matchCase(spatial, of: partial)
        }
        guard !isKnown(partial) else { return nil }
        let repairs = repairs(of: partial, probability)
        if repairs.isEmpty { return distantCorrection(of: key).map { Self.matchCase($0, of: partial) } }
        guard let best = repairs.first, best.score > -18,
              repairs.count < 2 || best.score - repairs[1].score >= 0.7 else { return nil }
        // An unusual slip needs iOS to agree, in a word long enough to be sure of:
        // "tomo" is the start of "tomorrow", not a mistyped "too".
        guard best.cost <= Self.commonSlipCost
            || key.count >= 6 && spellingGuesses(key).first?.lowercased() == best.text.lowercased() else { return nil }
        return Self.matchCase(best.text, of: partial)
    }

    private static func alwaysCapitalized(_ key: String) -> Bool {
        key == "i" || key.hasPrefix("i'")
            || ["monday", "tuesday", "wednesday", "thursday", "friday", "saturday", "sunday"].contains(key)
    }

    /// "dont", "cant", "youre": far more often written with the apostrophe.
    private func contraction(of key: String) -> String? {
        guard let model, key.count >= 2, !key.contains("'") else { return nil }
        let plain = model.word(for: key).map(model.count(of:)) ?? 0
        guard plain != 1 else { return nil }
        for offset in 1..<key.count {
            var candidate = key
            candidate.insert("'", at: candidate.index(candidate.startIndex, offsetBy: offset))
            if let word = model.word(for: candidate), model.count(of: word) >= 200,
               model.count(of: word) > plain * 100 {
                return model.text(of: word)
            }
        }
        return nil
    }

    /// "tommorow": two slips, so only for longer words and only a common word close to it.
    private func distantCorrection(of key: String) -> String? {
        guard let model, key.count >= 6, let guess = spellingGuesses(key).first,
              guess.first?.lowercased() == key.first?.lowercased(), abs(guess.count - key.count) <= 2,
              let word = model.word(for: guess), model.count(of: word) >= 100 else { return nil }
        return model.text(of: word)
    }

    /// A path points at a range of the sorted vocabulary. Keep at most one
    /// structural edit per word, in addition to any number of adjacent misses.
    private struct Path {
        var prefix: Range<Int>
        var depth = 0
        var edited = false
        var cost = 0.0
    }

    private struct Reading {
        let word: Int
        let cost: Double
    }

    /// Search in tap order. An omitted letter consumes no tap, an accidental
    /// tap consumes no letter and a swap advances two positions in reverse.
    /// The same search supplies the two halves of a missing-space candidate.
    private func decode(_ trace: ArraySlice<KeyboardTouch.Tap>, model: KeyboardWordModel,
                        edits: Bool, limit: Double) -> [Reading] {
        if limit == 0 {
            let bytes = trace.compactMap { $0.letter.asciiValue }
            guard let id = model.word(bytes: bytes), model.count(of: id) >= 6 else { return [] }
            return [Reading(word: id, cost: 0)]
        }
        var beam = [Path(prefix: 1..<model.wordCount)]
        var pending = [Path]()
        var next = [Path]()
        var answers = [Int: Double]()
        // Bound the work on the keyboard's main thread. A swap feeds the
        // next iteration via pending instead of advancing one tap twice.
        let width = edits ? 64 : 16
        // Normalize against the closest key so a slightly off-centre
        // touch does not make deleting that tap artificially attractive.
        let costs = trace.map { tap in
            let minimum = tap.candidates.reduce(Double.infinity) { min($0, $1.1) }
            return tap.candidates.compactMap { letter, distance in
                letter.asciiValue.map { ($0, min(distance - minimum, 7)) }
            }
        }
        func finish(_ path: Path) {
            let id = path.prefix.lowerBound
            guard path.depth > 0, model.bytes(of: id).count == path.depth,
                  model.count(of: id) >= 6 else { return }
            if path.cost < answers[id, default: .infinity] { answers[id] = path.cost }
        }
        func advance(_ path: Path, _ index: Int, into result: inout [Path]) {
            for (letter, delta) in costs[index] {
                let cost = path.cost + delta
                guard cost <= limit,
                      let prefix = model.child(letter, of: path.prefix, depth: path.depth) else { continue }
                result.append(Path(prefix: prefix, depth: path.depth + 1, edited: path.edited, cost: cost))
            }
        }
        var swapped = [Path]()
        for i in costs.indices {
            let index = trace.startIndex + i
            let tap = trace[index]
            let duplicate = (index > trace.startIndex && trace[index - 1].raw == tap.raw)
                || (index + 1 < trace.endIndex && trace[index + 1].raw == tap.raw)
            next.removeAll(keepingCapacity: true)
            next.append(contentsOf: pending)
            pending.removeAll(keepingCapacity: true)
            for path in beam {
                advance(path, i, into: &next)
                guard edits, !path.edited, path.cost + 2 <= limit else { continue }
                var changed = path
                changed.edited = true
                changed.cost = path.cost + (duplicate ? 2.5 : 5.8)
                // Dropping one of three distinct taps turns short words
                // and names into very common two-letter words too easily.
                if changed.cost <= limit && (duplicate || costs.count >= 4) { next.append(changed) }
                if i + 1 < costs.count {
                    changed.cost = path.cost + 3.6
                    swapped.removeAll(keepingCapacity: true)
                    advance(changed, i + 1, into: &swapped)
                    for first in swapped { advance(first, i, into: &pending) }
                }
                changed.cost = path.cost + 4.4
                if changed.cost <= limit {
                    model.eachChild(of: path.prefix, depth: path.depth) { child in
                        changed.prefix = child
                        changed.depth = path.depth + 1
                        advance(changed, i, into: &next)
                    }
                }
            }
            if next.count > width {
                next.sort {
                    if $0.cost != $1.cost { return $0.cost < $1.cost }
                    return ($0.prefix.lowerBound, $0.depth) < ($1.prefix.lowerBound, $1.depth)
                }
                next.removeLast(next.count - width)
            }
            swap(&beam, &next)
            if beam.isEmpty && pending.isEmpty { return [] }
        }
        for path in beam {
            finish(path)
            if edits && !path.edited && path.cost + 5 <= limit {
                model.eachChild(of: path.prefix, depth: path.depth) { child in
                    finish(Path(prefix: child, depth: path.depth + 1, edited: true, cost: path.cost + 5))
                }
            }
        }
        return answers.map { Reading(word: $0.key, cost: $0.value) }
    }

    private func spatialCorrection(_ key: String, _ probability: Probability) -> String? {
        guard let model, taps.count >= 2, key.elementsEqual(taps.map(\.letter)) else { return nil }
        let typedWord = model.word(for: key)
        let known = typedWord != nil
        if let typedWord, model.count(of: typedWord) <= 1 { return key }
        if !known && isSpelledCorrectly(key) { return key }
        let border = taps.contains { max(abs($0.offset.x), abs($0.offset.y)) > (known ? 0.30 : 0.18) }
        if known && !border { return key }
        // Clean short strings include initials, abbreviations and names.
        // Use the ordinary single-slip policy unless the taps show a miss.
        if !border && taps.count < 5 { return nil }
        let budget = known ? 6.0 : min(16, 6 + Double(taps.count) * 1.7)
        var best = -Double.infinity, runner = best, literal = best
        var winner: String?
        var winningCost = Double.infinity
        func consider(_ text: String, _ score: Double, _ cost: Double) {
            if score > best {
                runner = best
                best = score
                winner = text
                winningCost = cost
            } else { runner = max(runner, score) }
        }
        let singles = border ? decode(taps[...], model: model, edits: !known && taps.count >= 3, limit: budget) : []
        for path in singles {
            let text = model.text(of: path.word)
            let score = log(probability.of(word: path.word, key: text.lowercased())) - path.cost
            if path.word == typedWord { literal = score }
            consider(text, score, path.cost)
        }
        if !known && taps.count >= 5 && winningCost > 3 {
            for split in 1..<taps.count {
                // Try a missing space plus one structural error on either
                // side. Require a plausible clean half before expanding.
                var left = decode(taps[..<split], model: model, edits: false, limit: border ? 5 : 0)
                var right = decode(taps[split...], model: model, edits: false, limit: border ? 5 : 0)
                // Do not invent a one-letter word and edit its neighbour
                // at the same time. With centred taps require a longer pair.
                let canEdit = split >= 2 && taps.count - split >= 2 && (border || taps.count >= 8)
                if canEdit && left.isEmpty && right.contains(where: { $0.cost < 1 }) && split >= 3 {
                    left = decode(taps[..<split], model: model, edits: true, limit: 7)
                } else if canEdit && right.isEmpty && left.contains(where: { $0.cost < 1 }) && taps.count - split >= 3 {
                    right = decode(taps[split...], model: model, edits: true, limit: 7)
                }
                guard !left.isEmpty, !right.isEmpty else { continue }
                for a in left {
                    let first = model.text(of: a.word)
                    guard first.count > 1 || ["a", "I"].contains(first) else { continue }
                    let prior = log(probability.of(word: a.word, key: first.lowercased()))
                    let followers = model.followers(of: a.word)
                    for b in right {
                        let second = model.text(of: b.word)
                        guard second.count > 1 || ["a", "I"].contains(second) else { continue }
                        let cost = a.cost + b.cost + 3
                        let pair = followers.first { $0.word == b.word }?.times ?? 0
                        if !border && pair < 5 { continue }
                        if min(first.count, second.count) == 1 && pair == 0 { continue }
                        let p = 0.7 * Double(pair) / Double(model.count(of: a.word))
                            + 0.3 * Double(model.count(of: b.word)) / Double(model.count(of: 0) * 7)
                        let score = prior + log(p) - cost
                        consider(first + " " + second, score, cost)
                    }
                }
            }
        }
        guard let winner else { return nil }
        if winner.lowercased() == key { return key }
        if known && (!literal.isFinite || best - literal < 2.2 || best - runner < 1.3) { return key }
        guard best > -25, best - runner >= 0.45 else { return key }
        return winner
    }

    private struct Repair {
        let text: String
        let score: Double
        let cost: Double
    }

    /// Words one slip away from what was typed, best first: a neighbouring
    /// key, two letters swapped, one missed or one too many.
    private func repairs(of partial: String, _ probability: Probability, forDisplay: Bool = false) -> [Repair] {
        guard let model else { return [] }
        let typed = Array(partial.lowercased().utf8)
        guard typed.count >= 2, typed.count <= 24, typed.allSatisfy({ (97...122).contains($0) || $0 == 39 }) else { return [] }
        guard !forDisplay || taps.count == typed.count else { return [] }
        var best: [Int: (score: Double, cost: Double)] = [:]
        func consider(_ letters: [UInt8], _ cost: Double) {
            guard let word = model.word(bytes: letters), model.count(of: word) >= 20 else { return }
            let text = model.text(of: word)
            let score = log(probability.of(word: word, key: text.lowercased())) - cost
            if score > best[word]?.score ?? -.infinity { best[word] = (score, cost) }
        }
        let alphabet = UInt8(97)...UInt8(122)
        for index in typed.indices {
            let firstLetter = index == 0 ? 2.0 : 0
            if index + 1 < typed.count, typed[index] != typed[index + 1] {
                var letters = typed
                letters.swapAt(index, index + 1)
                consider(letters, 1.5 + firstLetter)
            }
            // Short substitutions can be shown for manual selection only.
            guard typed.count >= 3 || forDisplay else { continue }
            var shorter = typed
            shorter.remove(at: index)
            let doubled = index > 0 && typed[index - 1] == typed[index]
            // Avoid offering arbitrary truncations of correctly typed words.
            if typed.count >= 3, !forDisplay || doubled {
                consider(shorter, (doubled ? 1.5 : 3.5) + firstLetter)
            }
            let tap = forDisplay ? taps[index] : nil
            let minimum = tap?.candidates.reduce(Double.infinity) { min($0, $1.1) } ?? 0
            for letter in alphabet where letter != typed[index] {
                var letters = typed
                letters[index] = letter
                let target = Character(UnicodeScalar(letter))
                let nearby = Self.areNeighbours(Character(UnicodeScalar(typed[index])), target)
                if let tap {
                    guard nearby else { continue }
                    // Discount a neighbour near the touch boundary. Retain the
                    // usual neighbour cost when the tap was squarely centred.
                    let distance = tap.candidates.first { $0.0 == target }?.1 ?? .infinity
                    consider(letters, min(2, distance - minimum))
                } else {
                    consider(letters, (nearby ? 2 : 5) + firstLetter)
                }
            }
        }
        if typed.count >= 3, !forDisplay {
            for index in 0...typed.count {
                for letter in alphabet {
                    var letters = typed
                    letters.insert(letter, at: index)
                    let doubles = index > 0 && typed[index - 1] == letter
                    // A letter missing at the end is usually a word still being typed.
                    consider(letters, doubles ? 2 : index == typed.count ? 4 : index == 0 ? 4.5 : 2.5)
                }
            }
        }
        return best.sorted { ($0.value.score, $1.key) > ($1.value.score, $0.key) }.prefix(Self.shown + 1).map {
            Repair(text: model.text(of: $0.key), score: $0.value.score, cost: $0.value.cost)
        }
    }

    nonisolated static let keyPositions: [Character: (x: Double, y: Double)] = {
        var positions: [Character: (x: Double, y: Double)] = [:]
        for (row, (letters, inset)) in [("qwertyuiop", 0.0), ("asdfghjkl", 0.5), ("zxcvbnm", 1.5)].enumerated() {
            for (column, letter) in letters.enumerated() { positions[letter] = (Double(column) + inset, Double(row)) }
        }
        return positions
    }()

    static func areNeighbours(_ a: Character, _ b: Character) -> Bool {
        guard let a = keyPositions[a], let b = keyPositions[b] else { return false }
        return abs(a.x - b.x) <= 1 && abs(a.y - b.y) <= 1
    }

    /// Gives a suggestion the capitals of what was typed.
    static func matchCase(_ word: String, of typed: String) -> String {
        guard let first = typed.first, first.isUppercase else { return word }
        if typed.count > 1, typed.allSatisfy({ !$0.isLowercase }) { return word.uppercased() }
        return word.prefix(1).uppercased() + word.dropFirst()
    }

    // MARK: - Context

    /// The word being typed and the one or two before it in the same sentence.
    struct Context {
        var partial = ""
        /// Nil where the sentence has a word the model doesn't know, or a comma.
        var previous: Int?
        var beforePrevious: Int?
        var previousKey: String?
        var history = [Int]()

        init(_ text: String, model: KeyboardWordModel) {
            partial = Self.trailingWord(of: text)
            var rest = text.dropLast(partial.count)
            (previous, previousKey) = Self.takeWord(from: &rest, model: model)
            beforePrevious = Self.takeWord(from: &rest, model: model).word
            let third = Self.takeWord(from: &rest, model: model).word
            history = [third ?? -1, beforePrevious ?? -1, previous ?? -1]
        }

        static func isWordCharacter(_ character: Character) -> Bool {
            character.isLetter || character == "'" || character == "\u{2019}"
        }

        static func trailingWord(of text: String) -> String {
            // An opening quote isn't part of the word.
            String(String(text.reversed().prefix(while: isWordCharacter).reversed()).drop { !$0.isLetter })
        }

        private static func takeWord(
            from text: inout Substring, model: KeyboardWordModel
        ) -> (word: Int?, key: String?) {
            while let last = text.last, last == " " || last == "\u{A0}" { text.removeLast() }
            guard let last = text.last, !last.isNewline, !".!?".contains(last) else {
                return (KeyboardWordModel.sentenceStart, nil)
            }
            let word = trailingWord(of: String(text.suffix(40)))
            guard !word.isEmpty else { return (nil, nil) }
            text.removeLast(word.count)
            return (model.word(for: word), KeyboardPersonalWords.key(word))
        }
    }

    /// How likely a word is here: after the last two words, after the last one,
    /// and overall, from the bundled counts and from the user's own dictations.
    private struct Probability {
        private let model: KeyboardWordModel
        private let personal: KeyboardPersonalWords
        let neural: KeyboardContextModel.Scores?
        let chimeScores: [Int: Double]
        private var afterOne: [Int: Double] = [:]
        private var afterTwo: [Int: Double] = [:]
        private let totalWords: Double
        let personalFollowers: [String: Int]
        private let personalFollowerTotal: Double

        init(context: Context, model: KeyboardWordModel, personal: KeyboardPersonalWords, neural: KeyboardContextModel.Scores?, chimeScores: [Int: Double]) {
            self.chimeScores = chimeScores
            self.neural = neural
            self.model = model
            self.personal = personal
            // Occurrences of the most common word stand for about 1/27 of all words.
            totalWords = Double(max(model.count(of: KeyboardWordModel.sentenceStart), 1)) * 7
            personalFollowers = context.previousKey.flatMap { personal.followers[$0] } ?? [:]
            personalFollowerTotal = Double(personalFollowers.values.reduce(0, +))
            guard let previous = context.previous else { return }
            let followers = model.followers(of: previous)
            let previousCount = Double(max(model.count(of: previous), 1))
            for follower in followers { afterOne[follower.word] = Double(follower.times) / previousCount }
            guard let beforePrevious = context.beforePrevious else { return }
            let triples = model.followers(of: beforePrevious, previous)
            let pairTimes = model.followers(of: beforePrevious).first { $0.word == previous }?.times
            let contextCount = Double(max(pairTimes ?? 0, triples.reduce(0) { $0 + $1.times }, 1))
            for triple in triples { afterTwo[triple.word] = Double(triple.times) / contextCount }
        }

        var likelyWords: Set<Int> { Set(afterOne.keys).union(afterTwo.keys).union(chimeScores.keys) }

        func of(word: Int?, key: String) -> Double {
            var result = 1e-9
            if let word {
                result += 0.6 * (afterTwo[word] ?? 0) + 0.3 * (afterOne[word] ?? 0)
                    + 0.1 * Double(model.count(of: word)) / totalWords
            }
            if let word, let neural { result *= neural.boost(word) }
            if let word, let value = chimeScores[word] { result += 1.5 * value }
            if personal.total > 0 {
                result += 0.05 * Double(personal.counts[key] ?? 0) / Double(max(personal.total, 2_000))
                // A handful of dictations shouldn't outweigh everything else.
                result += 0.4 * Double(personalFollowers[key] ?? 0) / (personalFollowerTotal + 5)
            }
            return result
        }
    }
}
