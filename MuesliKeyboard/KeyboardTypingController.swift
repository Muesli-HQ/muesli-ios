import Foundation
import Observation
import UIKit

/// The text field being typed into.
@MainActor
protocol KeyboardTextTarget: AnyObject {
    var documentID: UUID? { get }
    var textBeforeCursor: String { get }
    var textAfterCursor: String { get }
    var hasSelection: Bool { get }
    var capitalization: UITextAutocapitalizationType { get }
    var autocorrection: UITextAutocorrectionType { get }
    var fieldType: UIKeyboardType { get }
    var returnKey: UIReturnKeyType { get }
    func insert(_ text: String)
    func deleteBackward()
    func moveCursor(by offset: Int)
}

/// Turns key presses into edits: shift, capitals, punctuation shortcuts,
/// autocorrection and suggestions. Dictation is `KeyboardController`'s job.
@MainActor
@Observable
final class KeyboardTypingController {
    private(set) var page = KeyboardPage.letters
    private(set) var shift = KeyboardShift.off
    private(set) var suggestions: [KeyboardSuggestion] = []
    private(set) var field = KeyboardLayout.Field.text
    private(set) var returnKey = UIReturnKeyType.default
    private(set) var isTypingWord = false
    var showsNextKeyboard = false
    var metrics = KeyboardMetrics.phone

    @ObservationIgnored var waitingForSpeech = false

    func retryAfterSpeech() {
        guard waitingForSpeech, !predictionContext.isEmpty else { return }
        waitingForSpeech = false
        // Re-read the live proxy and rerun eligibility checks. Never install a cached result.
        predictionContext = ""
        documentChanged()
    }
    @ObservationIgnored var touch = KeyboardTouch()
    @ObservationIgnored private var history = [Int]()
    /// Tests can make inference synchronous to measure the full cost of a word boundary.
    @ObservationIgnored var immediatePrediction: (([Int]) -> KeyboardContextModel.Scores?)?
    @ObservationIgnored var predictWords: ((String, KeyboardWordModel) async -> [Int: Double])?
    @ObservationIgnored private var predictionContext = ""
    @ObservationIgnored private var prediction: Task<Void, Never>?
    @ObservationIgnored weak var target: (any KeyboardTextTarget)?
    @ObservationIgnored var engine: KeyboardSuggestionEngine
    @ObservationIgnored var suggestionsEnabled: () -> Bool = { KeyboardTypingPreferences.suggestionsEnabled() }
    @ObservationIgnored var autocorrectEnabled: () -> Bool = { KeyboardTypingPreferences.autocorrectEnabled() }
    @ObservationIgnored var now: () -> Date = { .now }

    /// Applied when the typed word ends.
    @ObservationIgnored private var correction: String?
    /// The last correction, while Delete can still undo it.
    @ObservationIgnored private var undoable: (typed: String, separator: String, result: String)?
    /// Delay a dot until we can distinguish a sentence ending from a domain.
    @ObservationIgnored private var pendingPeriod: (typed: String, correction: String)?
    private enum SuggestionSpace { case inserted, reused }
    @ObservationIgnored private var suggestionSpace: SuggestionSpace?
    @ObservationIgnored private var lastSpace: Date?
    @ObservationIgnored private var lastShiftTap: Date?
    // Scope space shortcuts and undo to the document and caret where we made the edit.
    private struct EditLocation: Equatable {
        let document: UUID?
        let before: String
        let after: String

        @MainActor init(_ target: any KeyboardTextTarget) {
            document = target.documentID
            before = target.textBeforeCursor
            after = target.textAfterCursor
        }
    }

    @ObservationIgnored private var editLocation: EditLocation?
    @ObservationIgnored private var capitalizationMode: UITextAutocapitalizationType?
    /// The text shift was last set for, so a manual shift survives until something is typed.
    @ObservationIgnored private var capitalizedFor: String?

    private static let doubleTapInterval: TimeInterval = 0.35
    private static let doubleSpaceInterval: TimeInterval = 0.9

    init(engine: KeyboardSuggestionEngine) {
        self.engine = engine
    }

    /// Call when the keyboard appears.
    func clearPredictions() {
        waitingForSpeech = false
        prediction?.cancel()
        history.removeAll()
        predictionContext = ""
        engine.chimeScores = [:]
        engine.neural = nil
    }

    func begin() {
        clearPredictions()
        touch.sync("")
        page = .letters
        shift = .off
        clearPendingEdits()
        capitalizedFor = nil
        documentChanged()
    }

    private func validateLocation(_ target: any KeyboardTextTarget) {
        guard let editLocation, target.hasSelection || editLocation != EditLocation(target) else { return }
        clearPendingEdits()
    }

    // The proxy can report identical surrounding text at different positions.
    // A host selection change invalidates even an apparently matching edit.
    func hostSelectionChanged() {
        clearPendingEdits()
        touch.sync("")
        documentChanged()
    }

    private func clearPendingEdits() {
        editLocation = nil
        pendingPeriod = nil
        undoable = nil
        suggestionSpace = nil
        lastSpace = nil
    }

    /// Call after any change to the text or the cursor, by this keyboard or the app.
    func documentChanged() {
        guard let target else { return }
        validateLocation(target)
        update(\.field, Self.field(for: target.fieldType))
        update(\.returnKey, target.returnKey)
        let before = target.textBeforeCursor
        updateShift(before: before)
        updateSuggestions(before: before)
    }

    // MARK: - Keys

    func type(_ character: String, tap: KeyboardTouch.Tap? = nil) {
        touch.append(tap)
        guard let target else { return }
        validateLocation(target)
        let space = suggestionSpace
        clearPendingEdits()
        if character == ".", let correction, !target.hasSelection {
            let typed = KeyboardSuggestionEngine.Context.trailingWord(of: target.textBeforeCursor)
            if !typed.isEmpty { pendingPeriod = (typed, correction) }
        }
        if let first = character.first, !KeyboardSuggestionEngine.Context.isWordCharacter(first), !first.isNumber {
            // A dot or @ may be the start of a domain or address.
            if ",!?:;)".contains(first) { applyCorrection() }
            if ".,!?:;)".contains(first), let space, target.textBeforeCursor.hasSuffix(" ") {
                switch space {
                case .inserted: target.deleteBackward()
                case .reused: target.moveCursor(by: -1)
                }
            }
        }
        target.insert(character)
        if pendingPeriod != nil { editLocation = EditLocation(target) }
        if shift == .on { shift = .off }
        // Apple's keyboard goes back to letters after an apostrophe ("don't").
        if page != .letters, character == "'" { page = .letters }
        documentChanged()
    }

    func space() {
        guard let target else { return }
        validateLocation(target)
        undoable = nil
        let before = target.textBeforeCursor
        let period = pendingPeriod
        pendingPeriod = nil
        if let period, before.hasSuffix(period.typed + "."), !target.hasSelection,
           autocorrectEnabled(), suggestionsEnabled(), target.autocorrection != .no {
            replaceLast(period.typed.count + 1, with: period.correction + ". ")
            undoable = (period.typed, ". ", period.correction + ". ")
            lastSpace = now()
        } else if let lastSpace, now().timeIntervalSince(lastSpace) < Self.doubleSpaceInterval,
           before.hasSuffix(" "), let last = before.dropLast().last, last.isLetter || last.isNumber {
            target.deleteBackward()
            target.insert(". ")
            self.lastSpace = nil
        } else {
            let typed = KeyboardSuggestionEngine.Context.trailingWord(of: before)
            if correction == nil, !touch.trace.isEmpty, engine.isKnown(typed) { touch.learn(typed) }
            applyCorrection(followedBy: " ")
            target.insert(" ")
            lastSpace = now()
        }
        editLocation = lastSpace == nil ? nil : EditLocation(target)
        suggestionSpace = nil
        page = .letters
        documentChanged()
    }

    func enter() {
        applyCorrection()
        clearPendingEdits()
        target?.insert("\n")
        page = .letters
        documentChanged()
    }

    func delete() {
        guard let target else { return }
        validateLocation(target)
        editLocation = nil
        pendingPeriod = nil
        lastSpace = nil
        suggestionSpace = nil
        if let undoable, !target.hasSelection, target.textBeforeCursor.hasSuffix(undoable.result) {
            engine.declined.insert(KeyboardPersonalWords.key(undoable.typed))
            replaceLast(undoable.result.count, with: undoable.typed + undoable.separator)
        } else {
            target.deleteBackward()
        }
        undoable = nil
        documentChanged()
    }

    /// Delete held down for a while.
    func deleteWord() {
        guard let target else { return }
        clearPendingEdits()
        let before = target.textBeforeCursor
        let trimmed = before.reversed().drop { $0 == " " }.drop { !$0.isWhitespace }
        for _ in 0..<max(before.count - trimmed.count, 1) { target.deleteBackward() }
        documentChanged()
    }

    func tapShift() {
        let isDoubleTap = lastShiftTap.map { now().timeIntervalSince($0) < Self.doubleTapInterval } ?? false
        lastShiftTap = isDoubleTap ? nil : now()
        shift = isDoubleTap ? .locked : shift == .off ? .on : .off
        if let target { updateSuggestions(before: target.textBeforeCursor) }
    }

    func show(_ page: KeyboardPage) {
        self.page = page
    }

    func moveCursor(by offset: Int) {
        guard offset != 0 else { return }
        clearPendingEdits()
        target?.moveCursor(by: offset)
    }

    func accept(_ suggestion: KeyboardSuggestion) {
        guard let target else { return }
        let typed = KeyboardSuggestionEngine.Context.trailingWord(of: target.textBeforeCursor)
        clearPendingEdits()
        if suggestion.text.count == typed.count { touch.learn(suggestion.text) }
        let next = target.textAfterCursor.first
        let separator = next?.isWhitespace == true || next?.isPunctuation == true ? "" : " "
        if suggestion.kind == .literal {
            engine.declined.insert(KeyboardPersonalWords.key(typed))
            if !separator.isEmpty { target.insert(separator) }
        } else {
            replaceLast(typed.count, with: suggestion.text + separator)
        }
        // Reuse one ordinary space without skipping punctuation, tabs or a line break.
        if next == " " {
            target.moveCursor(by: 1)
            suggestionSpace = .reused
        } else if !separator.isEmpty {
            suggestionSpace = .inserted
        }
        if suggestionSpace != nil { editLocation = EditLocation(target) }
        if shift == .on { shift = .off }
        documentChanged()
    }

    // MARK: - Edits

    private func applyCorrection(followedBy separator: String? = nil) {
        guard let target, let correction else { return }
        self.correction = nil
        let typed = KeyboardSuggestionEngine.Context.trailingWord(of: target.textBeforeCursor)
        guard !typed.isEmpty else { return }
        replaceLast(typed.count, with: correction)
        if let separator { undoable = (typed, separator, correction + separator) }
    }

    private func replaceLast(_ count: Int, with text: String) {
        for _ in 0..<count { target?.deleteBackward() }
        target?.insert(text)
    }

    // MARK: - State

    private func updateShift(before: String) {
        guard shift != .locked, let target,
              before != capitalizedFor || capitalizationMode != target.capitalization else { return }
        capitalizationMode = target.capitalization
        capitalizedFor = before
        update(\.shift, Self.startsWithCapital(after: before, target.capitalization) ? .on : .off)
    }

    static func startsWithCapital(after before: String, _ capitalization: UITextAutocapitalizationType) -> Bool {
        switch capitalization {
        case .none: return false
        case .allCharacters: return true
        case .words: return before.last?.isWhitespace ?? true
        default:
            guard let last = before.last else { return true }
            guard last.isWhitespace else { return false }
            let trimmed = before.reversed().drop { $0 == " " }
            guard let end = trimmed.first, !end.isNewline else { return true }
            return ".!?".contains(trimmed.first { !"\"')\u{201D}\u{2019}".contains($0) } ?? ".")
        }
    }

    private static func insideIdentifier(before: String, after: String) -> Bool {
        if let next = after.first,
           KeyboardSuggestionEngine.Context.isWordCharacter(next) || next.isNumber || "@_".contains(next) {
            return true
        }
        if after.first == ".", after.dropFirst().first?.isLetter == true { return true }
        let token = before.suffix(200).reversed().prefix { !$0.isWhitespace }
        return token.contains { $0.isNumber || "@#_/.".contains($0) }
    }

    static func predictionPrefix(before: String, partial: String) -> String {
        let prior = before.dropLast(partial.count).suffix(160)
        let start = prior.lastIndex(where: \.isNewline).map { prior.index(after: $0) } ?? prior.startIndex
        return String(prior[start...]).trimmingCharacters(in: .whitespaces)
    }

    private func updateSuggestions(before: String) {
        correction = nil
        guard let target else { return }
        update(\.isTypingWord, !KeyboardSuggestionEngine.Context.trailingWord(of: before).isEmpty)
        // In the middle of a word there is nothing to finish or correct, and
        // addresses, codes and names of accounts aren't words.
        guard let model = engine.model, suggestionsEnabled(), target.autocorrection != .no, field == .text || field == .twitter,
              !target.hasSelection, !Self.insideIdentifier(before: before, after: target.textAfterCursor) else {
            clearPredictions()
            touch.enabled = false
            touch.sync("")
            engine.taps = []
            update(\.suggestions, [])
            return
        }
        let context = KeyboardSuggestionEngine.Context(String(before.suffix(200)), model: model)
        let correct = autocorrectEnabled()
        touch.enabled = correct && target.fieldType == .default && shift != .locked
        touch.sync(context.partial)
        engine.taps = touch.trace
        let left = predictWords == nil ? "" : Self.predictionPrefix(before: before, partial: context.partial)
        if history != context.history || left != predictionContext {
            predictionContext = left
            engine.chimeScores = [:]
            history = context.history
            engine.neural = nil
            waitingForSpeech = false
            prediction?.cancel()
            let tokens = history
            if let immediatePrediction {
                engine.neural = immediatePrediction(tokens)
            } else {
                let predict = predictWords
                prediction = Task { [weak self] in
                    guard !Task.isCancelled else { return }
                    let scores = await Task.detached(priority: .userInitiated) {
                        KeyboardContextModel.bundled?.predict(tokens)
                    }.value
                    guard !Task.isCancelled, let self, self.history == tokens, let scores else { return }
                    self.engine.neural = scores
                    if !self.isTypingWord { self.documentChanged() }
                    guard !left.isEmpty, let predict, !Task.isCancelled else { return }
                    let contextual = await predict(left, model)
                    guard !Task.isCancelled, self.predictionContext == left, !contextual.isEmpty else { return }
                    self.engine.chimeScores = contextual
                    self.documentChanged()
                }
            }
        }
        var output = engine.output(context: context, model: model, autocorrects: correct)
        touch.odds = output.odds
        correction = output.correction
        if !isTypingWord, shift != .off {
            output.suggestions = output.suggestions.map {
                .init(text: shift == .locked ? $0.text.uppercased() : KeyboardSuggestionEngine.matchCase($0.text, of: "A"),
                      kind: $0.kind)
            }
        }
        update(\.suggestions, output.suggestions)
    }

    /// Avoids redrawing the keyboard for a value that didn't change.
    private func update<Value: Equatable>(_ path: ReferenceWritableKeyPath<KeyboardTypingController, Value>, _ value: Value) {
        if self[keyPath: path] != value { self[keyPath: path] = value }
    }

    private static func field(for type: UIKeyboardType) -> KeyboardLayout.Field {
        switch type {
        case .emailAddress: .email
        case .URL: .web
        case .twitter: .twitter
        default: .text
        }
    }
}
