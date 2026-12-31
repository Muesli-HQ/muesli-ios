import UIKit
import XCTest
@testable import Muesli

@MainActor
final class KeyboardTypingTests: XCTestCase {
    private final class Field: KeyboardTextTarget {
        var documentID: UUID? = UUID()
        var before = ""
        var after = ""
        var hasSelection = false
        var capitalization = UITextAutocapitalizationType.sentences
        var autocorrection = UITextAutocorrectionType.default
        var fieldType = UIKeyboardType.default
        var returnKey = UIReturnKeyType.default
        var textBeforeCursor: String { before }
        var textAfterCursor: String { after }
        func insert(_ text: String) { before += text }
        func deleteBackward() { _ = before.popLast() }
        func moveCursor(by offset: Int) {
            if offset > 0 {
                let moved = after.prefix(offset)
                before += moved
                after.removeFirst(moved.count)
            } else {
                let moved = before.suffix(-offset)
                after = moved + after
                before.removeLast(moved.count)
            }
        }
    }

    private var field: Field!
    private var typing: KeyboardTypingController!
    private var clock = Date(timeIntervalSince1970: 0)

    override func setUp() async throws {
        field = Field()
        typing = KeyboardTypingController(engine: try engine())
        typing.target = field
        typing.suggestionsEnabled = { true }
        typing.autocorrectEnabled = { true }
        typing.now = { [unowned self] in clock }
        typing.begin()
    }

    private func engine() throws -> KeyboardSuggestionEngine {
        KeyboardSuggestionEngine(
            model: try XCTUnwrap(KeyboardWordModel.bundled),
            isSpelledCorrectly: KeyboardSpelling.isCorrect, spellingGuesses: KeyboardSpelling.guesses
        )
    }

    /// Types like a person: the shift state decides the case, and presses are apart.
    private func press(_ text: String) {
        for character in text {
            clock += 1
            switch character {
            case " ": typing.space()
            case "\n": typing.enter()
            case "<": typing.delete()
            default: typing.type(typing.shift == .off ? String(character) : character.uppercased())
            }
        }
    }

    private func suggested(_ text: String, engine: KeyboardSuggestionEngine? = nil) throws -> [String] {
        try (engine ?? self.engine()).output(before: text, autocorrects: true).suggestions.map(\.text)
    }

    private func correction(_ text: String) throws -> String? {
        try engine().output(before: text, autocorrects: true).correction
    }

    // MARK: - Typing

    func testCapitalizesSentencesAndReturnsToLowercase() {
        press("hello there. how are you?\nfine")
        XCTAssertEqual(field.before, "Hello there. How are you?\nFine")
    }

    func testCapitalizationFollowsTheField() {
        field.capitalization = .none
        typing.begin()
        press("hello. there")
        XCTAssertEqual(field.before, "hello. there")
    }

    func testShiftTapsOnceAndLocksOnDoubleTap() {
        press("a")
        typing.tapShift()
        XCTAssertEqual(typing.shift, .on)
        clock += 0.1
        typing.tapShift()
        XCTAssertEqual(typing.shift, .locked)
        press("bc")
        XCTAssertEqual(field.before, "ABC")
        clock += 1
        typing.tapShift()
        XCTAssertEqual(typing.shift, .off)
    }

    func testAManualShiftSurvivesTheAppReportingNoChange() {
        press("a")
        typing.tapShift()
        typing.documentChanged()
        XCTAssertEqual(typing.shift, .on)
    }

    func testTwoQuickSpacesEndTheSentence() {
        press("hello")
        typing.space()
        clock += 0.2
        typing.space()
        XCTAssertEqual(field.before, "Hello. ")
        XCTAssertEqual(typing.shift, .on)
    }

    func testTwoSlowSpacesStaySpaces() {
        press("hello  ")
        XCTAssertEqual(field.before, "Hello  ")
    }

    func testSpaceAndApostropheReturnToLetters() {
        typing.show(.numbers)
        press("5 ")
        XCTAssertEqual(typing.page, .letters)
        press("don")
        typing.show(.numbers)
        press("'")
        XCTAssertEqual(typing.page, .letters)
    }

    func testDeletingAWordAtATime() {
        press("hello there ")
        typing.deleteWord()
        XCTAssertEqual(field.before, "Hello ")
        typing.deleteWord()
        XCTAssertEqual(field.before, "")
    }

    // MARK: - Correction

    func testSpaceCorrectsATypoAndDeleteUndoesIt() {
        press("see teh ")
        XCTAssertEqual(field.before, "See the ")
        press("<")
        XCTAssertEqual(field.before, "See teh ")
        press("teh ")
        XCTAssertEqual(field.before, "See teh teh ", "A correction the user undid must not come back")
    }

    func testUndoStaysAtOriginalInsertionPoint() {
        press("see the and teh ")
        XCTAssertEqual(field.before, "See the and the ")
        field.before = "See the "
        field.after = "and the "
        typing.documentChanged()
        typing.delete()
        XCTAssertEqual(field.before, "See the")
    }

    func testUndoDoesNotCrossDocumentsWithIdenticalText() {
        press("see teh ")
        field.documentID = UUID()
        typing.delete()
        XCTAssertEqual(field.before, "See the")
    }

    func testProtectsIdentifiersAndContractions() {
        field.capitalization = .none
        typing.begin()
        let text = "dont.com @dont #dont 123dont dont@example.com "
        press(text)
        XCTAssertEqual(field.before, text)
        for suffix in ["'t", "’t", "42", ".com"] {
            field.before = "don"
            field.after = suffix
            typing.documentChanged()
            XCTAssertTrue(typing.suggestions.isEmpty)
        }
    }

    func testCompletionRespectsExistingSeparator() throws {
        for suffix in [", hi", "\nagain", "\tagain"] {
            field.before = "see you tomo"
            field.after = suffix
            typing.documentChanged()
            typing.accept(try XCTUnwrap(typing.suggestions.first { $0.text == "tomorrow" }))
            XCTAssertEqual(field.before, "see you tomorrow")
            XCTAssertEqual(field.after, suffix)
        }
    }

    func testReusedSpaceKeepsPunctuationNextToCompletion() throws {
        for suffix in [" ", " again", "  again"] {
            field.before = "see you tomo"
            field.after = suffix
            typing.begin()
            typing.accept(try XCTUnwrap(typing.suggestions.first { $0.text == "tomorrow" }))
            typing.type(",")
            XCTAssertEqual(field.before, "see you tomorrow,")
            XCTAssertEqual(field.after, suffix)
        }
    }

    func testHostSelectionInvalidatesUndoEvenWithIdenticalProxyContext() {
        press("see teh ")
        XCTAssertEqual(field.before, "See the ")
        typing.hostSelectionChanged()
        typing.delete()
        XCTAssertEqual(field.before, "See the")
    }

    func testHostSelectionInvalidatesReusedSpace() {
        field.before = "see tomo"
        field.after = " again"
        typing.begin()
        typing.accept(.init(text: "tomorrow", kind: .word))
        typing.hostSelectionChanged()
        typing.type(",")
        XCTAssertEqual(field.before, "see tomorrow ,")
    }

    func testPeriodWaitsForSpaceAndKeepsUndo() {
        press("i dont.")
        XCTAssertEqual(field.before, "I dont.")
        typing.space()
        XCTAssertEqual(field.before, "I don't. ")
        typing.delete()
        XCTAssertEqual(field.before, "I dont. ")
        XCTAssertTrue(typing.engine.declined.contains("dont"))
    }

    func testPeriodCorrectionExpiresOnHostMoveOrDomainContinuation() {
        press("i dont.com ")
        XCTAssertEqual(field.before, "I dont.com ")
        press("dont.")
        typing.hostSelectionChanged()
        typing.space()
        XCTAssertEqual(field.before, "I dont.com dont. ")
    }

    func testCustomApostropheKeysPreservePreferredSpelling() throws {
        var engine = try engine()
        engine.personal = KeyboardPersonalWords(customWords: ["Vor’flux"])
        for prefix in ["vor’", "vor'"] {
            let choices = engine.output(before: "open " + prefix, autocorrects: true)
            XCTAssertTrue(choices.suggestions.contains { $0.text == "Vor’flux" })
        }
        XCTAssertTrue(engine.isKnown("Vor’flux"))
    }

    func testDecliningCurlyApostropheAlsoBlocksStraightShortcut() {
        typing.engine.replacements = ["x'y": "expanded"]
        field.before = "say x’y"
        typing.begin()
        typing.space()
        XCTAssertEqual(field.before, "say expanded ")
        typing.delete()
        XCTAssertEqual(field.before, "say x’y ")
        press("x'y ")
        XCTAssertEqual(field.before, "say x’y x'y ")
        typing.engine.declined = []
        field.before = "say x’y"
        typing.begin()
        typing.accept(.init(text: "x’y", kind: .literal))
        XCTAssertTrue(typing.engine.declined.contains("x'y"))
    }

    func testCompletionMovesPastOneExistingSpace() throws {
        field.before = "see you tomo"
        field.after = " again"
        typing.documentChanged()
        typing.accept(try XCTUnwrap(typing.suggestions.first { $0.text == "tomorrow" }))
        XCTAssertEqual(field.before, "see you tomorrow ")
        XCTAssertEqual(field.after, "again")
        press("thanks ")
        XCTAssertEqual(field.before + field.after, "see you tomorrow thanks again")
    }

    func testLiteralMovesPastOnlyOneSpace() throws {
        field.before = "see teh"
        field.after = "  again"
        typing.documentChanged()
        typing.accept(try XCTUnwrap(typing.suggestions.first { $0.kind == .literal }))
        XCTAssertEqual(field.before, "see teh ")
        XCTAssertEqual(field.after, " again")
    }

    func testShiftRerendersSuggestionsAndTracksFieldTraits() {
        field.capitalization = .none
        typing.documentChanged()
        XCTAssertEqual(typing.shift, .off)
        press("thank ")
        XCTAssertTrue(typing.suggestions.contains { $0.text == "you" })
        typing.tapShift()
        XCTAssertTrue(typing.suggestions.contains { $0.text == "You" })
        typing.tapShift()
        XCTAssertTrue(typing.suggestions.contains { $0.text == "YOU" })
    }

    func testPredictionPrefixStartsFreshAfterReturn() {
        XCTAssertEqual(KeyboardTypingController.predictionPrefix(before: "thank you\n", partial: ""), "")
        XCTAssertEqual(KeyboardTypingController.predictionPrefix(before: "thank you\nsee you to", partial: "to"), "see you")
    }

    func testDictionaryPreferenceOrderAndFallback() {
        XCTAssertEqual(KeyboardSpelling.orderedLanguages(
            available: ["en_US", "fr_FR", "en_GB"], preferred: ["fr-FR", "en-GB", "en-GB"]
        ), ["en_GB", "en_US"])
    }

    private func assertTouchOddsEqual(
        _ actual: [Character: Double], _ expected: [Character: Double],
        file: StaticString = #filePath, line: UInt = #line
    ) throws {
        XCTAssertEqual(actual.keys, expected.keys, file: file, line: line)
        // Recomputing probability sums can change the last bits of the log odds.
        for (letter, score) in expected {
            let value = try XCTUnwrap(actual[letter], file: file, line: line)
            XCTAssertEqual(value, score, accuracy: 1e-12, "Touch odds for \(letter)", file: file, line: line)
        }
    }

    func testCurlyQuoteMatchesStraightQuoteTouchOdds() throws {
        let engine = try engine()
        let odds = engine.output(before: "don'", autocorrects: true).odds
        XCTAssertNotNil(odds["t"])
        try assertTouchOddsEqual(engine.output(before: "don’", autocorrects: true).odds, odds)
    }

    func testPunctuationCorrectsToo() {
        press("i dont, ok")
        XCTAssertEqual(field.before, "I don't, ok")
    }

    func testKnownNamesOverrideContractionsButNotExplicitReplacements() throws {
        var engine = try engine()
        XCTAssertEqual(engine.output(before: "Cant", autocorrects: true).correction, "Can't")
        engine.lexicon = ["cant"]
        XCTAssertNil(engine.output(before: "Cant", autocorrects: true).correction)
        engine.lexicon = []
        engine.personal = KeyboardPersonalWords(dictations: ["Call Cant", "Ask Cant"])
        XCTAssertNil(engine.output(before: "Cant", autocorrects: true).correction)
        engine.replacements = ["cant": "Canterbury"]
        XCTAssertEqual(engine.output(before: "Cant", autocorrects: true).correction, "Canterbury")
    }

    func testCommonSlips() throws {
        for (typed, expected) in [
            "I dont": "don't", "youre": "you're", "I cant": "can't", "i": "I", "and i": "I", "im": "I'm",
            "in teh": "the", "I recieve": "receive", "see you tommorow": "tomorrow", "it is definately": "definitely",
            "becuase": "because", "what is yoir": "your", "on monday": "Monday", "Teh": "The",
        ] {
            XCTAssertEqual(try correction(typed), expected, typed)
        }
    }

    func testLeavesRealWordsNamesAndCodesAlone() throws {
        for typed in [
            "well", "we were", "I feel ill", "its", "the", "lol", "Tom", "Pranav", "NASA", "iPhone", "xQz",
            "colour", "kubectl", "what the fuck", "muesli", "ok", "a", "x", "hte1", "see the dog tomo", "defin",
        ] {
            XCTAssertNil(try correction(typed), typed)
        }
    }

    func testNoCorrectionWhereTheFieldRefusesIt() {
        field.autocorrection = .no
        typing.begin()
        press("teh ")
        XCTAssertEqual(field.before, "Teh ")
        XCTAssertEqual(typing.suggestions, [])
    }

    func testNothingIsChangedInsideAWord() {
        field.before = "te"
        field.after = "h"
        typing.documentChanged()
        XCTAssertEqual(typing.suggestions, [])
    }

    func testTurningAutocorrectOffKeepsSuggestions() {
        typing.autocorrectEnabled = { false }
        press("see teh")
        XCTAssertTrue(typing.suggestions.contains { $0.text == "the" })
        press(" ")
        XCTAssertEqual(field.before, "See teh ")
    }

    // MARK: - Suggestions

    func testFinishesTheWordFromContext() throws {
        XCTAssertTrue(try suggested("thank y").contains("you"))
        XCTAssertTrue(try suggested("see you tomo").contains("tomorrow"))
        XCTAssertTrue(try suggested("I'm looking forw").contains("forward"))
        XCTAssertTrue(try suggested("Tomo").contains("Tomorrow"))
    }

    func testSuggestsTheNextWord() throws {
        XCTAssertTrue(try suggested("thank ").contains("you"))
        XCTAssertTrue(try suggested("I am looking forward ").contains("to"))
        XCTAssertEqual(try suggested("").count, 3)
        XCTAssertTrue(try suggested("ok. ").contains("I"))
    }

    func testNeverOffersProfanity() throws {
        let model = try XCTUnwrap(KeyboardWordModel.bundled)
        for prefix in ["fuc", "shi", "bitc", "what the f"] {
            for text in try suggested(prefix) {
                XCTAssertNotEqual(model.word(for: text).map(model.count(of:)), 0, text)
            }
        }
    }

    func testAcceptingASuggestionReplacesTheWordAndPunctuationTakesItsSpace() throws {
        press("see you tomo")
        typing.accept(try XCTUnwrap(typing.suggestions.first { $0.text == "tomorrow" }))
        XCTAssertEqual(field.before, "See you tomorrow ")
        press(".")
        XCTAssertEqual(field.before, "See you tomorrow.")
    }

    func testAcceptingTheTypedWordKeepsIt() throws {
        press("see teh")
        typing.accept(try XCTUnwrap(typing.suggestions.first { $0.kind == .literal }))
        XCTAssertEqual(field.before, "See teh ")
    }

    func testLearnsFromDictationsAndTheDictionary() throws {
        var engine = try engine()
        engine.personal = KeyboardPersonalWords(
            dictations: ["Ship the Vorflux build today.", "The Vorflux build is ready."], customWords: ["Ghostty"]
        )
        XCTAssertTrue(try suggested("the vorf", engine: engine).contains("Vorflux"))
        XCTAssertTrue(try suggested("the Vorflux ", engine: engine).contains("build"))
        XCTAssertTrue(try suggested("open gho", engine: engine).contains("Ghostty"))
        XCTAssertNil(engine.output(before: "Vorflux", autocorrects: true).correction)
    }

    func testTextReplacementsApply() throws {
        var engine = try engine()
        engine.replacements = ["omw": "On my way!"]
        XCTAssertEqual(engine.output(before: "omw", autocorrects: true).correction, "On my way!")
    }

    func testSuggestionsKeepUpWithTyping() throws {
        let engine = try engine()
        let texts = ["", "I ", "s", "I s", "the c", "teh", "definately", "I was thinking about the pos", "xqzjkw"]
        let start = ContinuousClock.now
        for _ in 0..<20 { for text in texts { _ = engine.output(before: text, autocorrects: true) } }
        let average = (ContinuousClock.now - start) / (20 * texts.count)
        print("KEYBOARD_SUGGESTION_AVERAGE \(average)")
        XCTAssertLessThan(average, .milliseconds(30))
    }

    func testTouchOddsAndCentreProtection() {
        press("th")
        let pitch = CGSize(width: 40, height: 54)
        func read(_ x: Double) -> Character? {
            typing.touch.resolve("r", offset: CGPoint(x: x, y: 0), pitch: pitch, time: 10)?.letter
        }
        XCTAssertEqual(read(-0.49), "e")
        XCTAssertEqual(read(0), "r")
        typing.autocorrectEnabled = { false }
        typing.documentChanged()
        XCTAssertNil(read(-0.49))
    }

    func testTouchLearnsDirectionOnlyFromMatchingLetters() {
        var touch = KeyboardTouch()
        touch.enabled = true
        let pitch = CGSize(width: 40, height: 54)
        for i in 1...30 {
            let tap = touch.resolve("e", offset: CGPoint(x: 0.28, y: 0), pitch: pitch, time: Double(i))
            touch.append(tap)
            touch.learn("e")
        }
        XCTAssertEqual(touch.resolve("r", offset: CGPoint(x: -0.47, y: 0), pitch: pitch, time: 33)?.letter, "e")
        XCTAssertEqual(touch.resolve("r", offset: .zero, pitch: pitch, time: 34)?.letter, "r")
    }

    func testSpatialRepairsAndTraceReset() {
        for c in "thw" {
            let offset = CGPoint(x: c == "w" ? 0.49 : 0, y: 0)
            typing.touch.odds = [:]
            let tap = typing.touch.resolve(c, offset: offset, pitch: CGSize(width: 40, height: 54), time: 10)
            typing.type(String(c), tap: tap)
        }
        XCTAssertEqual(typing.touch.trace.count, 3)
        typing.space()
        XCTAssertEqual(field.before, "the ")
        XCTAssertTrue(typing.touch.trace.isEmpty)
        typing.delete()
        XCTAssertEqual(field.before, "thw ")
    }

    /// Replay the literal key under each tap. Disable next-letter claims
    /// so the decoder has to resolve all the errors in the word itself.
    private func tapWord(_ literal: String, offsets: [Int: Double] = [:]) {
        for (index, letter) in literal.enumerated() {
            typing.touch.odds = [:]
            let tap = typing.touch.resolve(
                letter, offset: CGPoint(x: offsets[index] ?? 0, y: 0),
                pitch: CGSize(width: 40, height: 54), time: 10 + Double(index) * 0.16
            )
            typing.type(String(letter), tap: tap)
        }
    }

    func testMixedEditsUseTheActualTapCoordinates() {
        for literal in ["timorow", "timorrrow", "timorrqow", "timororw", "timirrow"] {
            field.before = "see you "
            typing.begin()
            // The i taps landed near o. Other mistakes include a missed r,
            // a duplicate, an unrelated extra key and a swapped pair.
            tapWord(literal, offsets: [1: 0.42, 3: literal == "timirrow" ? 0.42 : 0])
            typing.space()
            XCTAssertEqual(field.before, "see you tomorrow ", literal)
        }
    }

    func testMissedSpaceAndNeighborUndoAsOneEdit() {
        field.capitalization = .none
        typing.begin()
        tapWord("thankuou", offsets: [5: -0.42])
        typing.space()
        XCTAssertEqual(field.before, "thank you ")
        typing.delete()
        XCTAssertEqual(field.before, "thankuou ")
        XCTAssertTrue(typing.engine.declined.contains("thankuou"))
    }

    func testMixedEditsRespectPersonalWordsAndDisabledCorrections() {
        field.before = "see you "
        typing.engine.personal = KeyboardPersonalWords(customWords: ["timorow"])
        typing.begin()
        tapWord("timorow", offsets: [1: 0.42])
        typing.space()
        XCTAssertEqual(field.before, "see you timorow ")
        typing.autocorrectEnabled = { false }
        tapWord("timororw", offsets: [1: 0.42])
        typing.space()
        XCTAssertEqual(field.before, "see you timorow timororw ")
    }

    func testThreeBorderMissesAndOmittedLetter() throws {
        for edge in [0.0, 0.42] {
            let typing = KeyboardTypingController(engine: try engine())
            typing.target = field
            typing.suggestionsEnabled = { true }
            typing.autocorrectEnabled = { true }
            typing.immediatePrediction = { KeyboardContextModel.bundled?.predict($0) }
            field.capitalization = .none
            field.before = ""
            typing.begin()
            let prefix = "i really like "
            for (i, letter) in (prefix + "yoa").enumerated() {
                if letter == " " {
                    typing.space()
                    continue
                }
                // The edges of Y, O and A facing T, I and S. H is missing.
                let x = i < prefix.count ? 0.0 : (letter == "a" ? edge : -edge)
                let tap = typing.touch.resolve(letter, offset: CGPoint(x: x, y: 0),
                                               pitch: CGSize(width: 39.6, height: 54),
                                               time: 1000 + Double(i) * 0.16)
                typing.type(String(tap?.letter ?? letter), tap: tap)
            }
            typing.space()
            XCTAssertEqual(field.before.lowercased(), prefix + (edge == 0 ? "yoa " : "this "))
        }
    }

    func testSpellingSearchCanRepairTwoCenteredSubstitutions() throws {
        let decoder = try KeyboardSpellingDecoder(model: XCTUnwrap(KeyboardWordModel.bundled))
        let target = try XCTUnwrap(decoder.model.word(for: "keyboard"))
        let proposal = try XCTUnwrap(decoder.propose("keybozrf") { $0 == target ? -1 : -20 })
        XCTAssertEqual(proposal.word.lowercased(), "keyboard")
        XCTAssertTrue(proposal.shouldCommit)
        XCTAssertNil(decoder.propose("k3y") { _ in -1 })
        XCTAssertNil(decoder.propose("aa") { _ in -1 })
        XCTAssertFalse(KeyboardCorrectionConfidence.accepts([]))
    }

    func testCenteredSpellingRepairAndUndo() {
        field.before = "thank "
        typing.begin()
        tapWord("uou")
        XCTAssertTrue(typing.suggestions.contains { $0.kind == .correction && $0.text == "you" })
        typing.space()
        XCTAssertEqual(field.before, "thank you ")
        typing.delete()
        XCTAssertEqual(field.before, "thank uou ")
        tapWord("uou")
        typing.space()
        XCTAssertEqual(field.before, "thank uou uou ")
    }

    func testSpellingFallbackRespectsUserVocabularyAndDisabledCorrections() {
        for mode in 0...2 {
            field.before = "thank "
            typing.engine.lexicon = mode == 0 ? ["uou"] : []
            typing.engine.personal = KeyboardPersonalWords(customWords: mode == 1 ? ["uou"] : [])
            typing.autocorrectEnabled = { mode != 2 }
            typing.begin()
            tapWord("uou")
            typing.space()
            XCTAssertEqual(field.before, "thank uou ")
        }
    }

    func testNeighbourAlternativesKeepCompletionsAndSpaceDecision() throws {
        field.before = "waiting "
        typing.begin()
        tapWord("foe")
        let output = typing.engine.output(before: field.before, autocorrects: true)
        XCTAssertNil(output.correction)
        XCTAssertTrue(output.suggestions.contains { $0.kind == .word && $0.text == "for" })
        XCTAssertEqual(output.suggestions[1].text, "foes")
        try assertTouchOddsEqual(output.odds, typing.engine.output(before: field.before, autocorrects: false).odds)
        typing.space()
        XCTAssertEqual(field.before, "waiting foe ")
    }

    func testStrongContextCanReorderButNeverRemoveCompletions() throws {
        field.before = "waiting "
        typing.begin()
        tapWord("foe")
        var engine = typing.engine
        let id = try XCTUnwrap(engine.model?.word(for: "for"))
        let before = engine.output(before: field.before, autocorrects: true)
        engine.chimeScores = [id: 0.6]
        let after = engine.output(before: field.before, autocorrects: true)
        XCTAssertEqual(after.suggestions[1].text, "for")
        XCTAssertEqual(Set(after.suggestions.map(\.text)), Set(before.suggestions.map(\.text)))
        XCTAssertNil(after.correction)
        engine.declined = ["foe"]
        XCTAssertNil(engine.output(before: field.before, autocorrects: true).correction)
    }

    func testConfidentShortCorrectionKeepsLiteralAndSupportsUndo() throws {
        field.before = "going "
        typing.begin()
        let id = try XCTUnwrap(typing.engine.model?.word(for: "to"))
        typing.engine.chimeScores = [id: 0.7]
        tapWord("tk")
        XCTAssertTrue(typing.suggestions.contains { $0.text == "tk" && $0.kind == .literal })
        XCTAssertTrue(typing.suggestions.contains { $0.text == "to" && $0.kind == .correction })
        typing.space()
        XCTAssertEqual(field.before, "going to ")
        typing.delete()
        XCTAssertEqual(field.before, "going tk ")
        XCTAssertTrue(typing.engine.declined.contains("tk"))
    }

    func testContextCannotPromoteProtectedShortWords() throws {
        field.before = "going "
        typing.begin()
        tapWord("tk")
        var engine = typing.engine
        let id = try XCTUnwrap(engine.model?.word(for: "to"))
        engine.chimeScores = [id: 0.7]
        XCTAssertNil(engine.output(before: field.before, autocorrects: false).correction)
        engine.lexicon = ["tk"]
        XCTAssertNil(engine.output(before: field.before, autocorrects: true).correction)
        engine.lexicon = []
        engine.personal = KeyboardPersonalWords(customWords: ["tk"])
        XCTAssertNil(engine.output(before: field.before, autocorrects: true).correction)
        engine.personal = KeyboardPersonalWords()
        engine.declined = ["tk"]
        XCTAssertNil(engine.output(before: field.before, autocorrects: true).correction)
    }

    func testCenteredPartialWordIsNotTrimmedOnSpace() {
        field.before = "next "
        typing.begin()
        tapWord("weeke")
        XCTAssertTrue(typing.suggestions.contains { $0.text.lowercased() == "weekend" })
        XCTAssertFalse(typing.suggestions.contains { $0.kind == .correction && $0.text == "week" })
        typing.space()
        XCTAssertEqual(field.before, "next weeke ")
    }

    func testShortNeighbourNeedsMatchingTapsAndPermission() {
        field.before = "one "
        typing.begin()
        tapWord("kf")
        var engine = typing.engine
        func offersOf(_ enabled: Bool = true) -> Bool {
            engine.output(before: "one kf", autocorrects: enabled).suggestions.contains { $0.text == "of" }
        }
        XCTAssertTrue(offersOf())
        XCTAssertFalse(offersOf(false))
        engine.declined = ["kf"]
        XCTAssertFalse(offersOf())
        engine.declined = []
        engine.personal = KeyboardPersonalWords(customWords: ["kf"])
        XCTAssertFalse(offersOf())
        engine.personal = KeyboardPersonalWords()
        engine.taps.removeAll()
        XCTAssertFalse(offersOf())
    }

    func testCenteredShortTokensSurviveSpace() {
        field.before = "on "
        typing.begin()
        tapWord("ios")
        typing.space()
        XCTAssertEqual(field.before, "on ios ")
    }

    func testContextScorerUsesPriorWords() throws {
        let model = try XCTUnwrap(KeyboardWordModel.bundled)
        let network = try XCTUnwrap(KeyboardContextModel.bundled)
        let a = KeyboardSuggestionEngine.Context("thank ", model: model)
        let b = KeyboardSuggestionEngine.Context("in the ", model: model)
        let you = try XCTUnwrap(model.word(for: "you"))
        XCTAssertGreaterThan(network.predict(a.history).boost(you), network.predict(b.history).boost(you))
        XCTAssertNil(KeyboardContextModel(data: Data()))
    }

    func testChimeCanAddANewSuggestionAndClearIt() throws {
        let model = try XCTUnwrap(KeyboardWordModel.bundled)
        let word = try XCTUnwrap(model.word(for: "computer"))
        let before = "let me know if "
        let fallback = typing.engine.output(before: before, autocorrects: true)
        typing.engine.chimeScores = [word: 0.9]
        let enhanced = typing.engine.output(before: before, autocorrects: true)
        XCTAssertTrue(enhanced.suggestions.contains { $0.text.lowercased() == "computer" })
        typing.clearPredictions()
        let cleared = typing.engine.output(before: before, autocorrects: true)
        XCTAssertEqual(cleared.suggestions, fallback.suggestions)
        XCTAssertEqual(cleared.correction, fallback.correction)
        try assertTouchOddsEqual(cleared.odds, fallback.odds)
    }

    func testBundledChimeCanScoreOfflineAndRejectsDamagedWeights() async throws {
        let bundle = Bundle(for: KeyboardWordModel.self)
        let url = try XCTUnwrap(bundle.url(forResource: "cifg_int8", withExtension: "bin", subdirectory: "Chime"))
        let data = try Data(contentsOf: url)
        XCTAssertThrowsError(try ChimeModel(data: data.dropLast()))
        let model = try ChimeModel(data: data)
        XCTAssertEqual(model.tokenIDs("test. I REALLY like"), model.tokenIDs("i really like"))
        let logits = model.logits(model.tokenIDs("What are you going to"))
        let top = logits.indices.sorted { logits[$0] > logits[$1] }.prefix(3)
        XCTAssertEqual(Array(top), [358, 450, 446])

        let predictor = ChimePredictor()
        let words = try XCTUnwrap(KeyboardWordModel.bundled)
        let scores = try await predictor.predict("let me know if", words: words)
        XCTAssertFalse(scores.isEmpty)
        await predictor.unload()
    }

    func testFallbackDoesNotSilentlyReplacePartialWords() throws {
        var engine = try engine()
        let partial = "zzqqxxzzqq"
        let common = engine.output(before: partial + " ", autocorrects: true)
        XCTAssertEqual(common.suggestions.count, 3)
        XCTAssertNil(common.correction)
        engine.dictionaryCompletions = { [$0, "unrelated", $0 + "x", $0 + "x"] }
        let output = engine.output(before: partial, autocorrects: false)
        XCTAssertEqual(output.suggestions.map(\.text), [partial + "x"])
        XCTAssertNil(output.correction)
    }

    func testKeyboardHapticsDefaultToEssential() {
        let suite = "test.haptics." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        XCTAssertEqual(KeyboardTypingPreferences.haptics(in: defaults), .essential)
        XCTAssertEqual(KeyboardTypingPreferences.haptics(in: nil), .off)
        for event in KeyboardHapticMode.Event.allCases {
            XCTAssertFalse(KeyboardHapticMode.off.allows(event))
            XCTAssertTrue(KeyboardHapticMode.everyKey.allows(event))
            XCTAssertEqual(KeyboardHapticMode.essential.allows(event), event != .key && event != .emoji)
        }
    }

    // MARK: - Layout

    func testCombinedBarHeight() {
        XCTAssertEqual(KeyboardMetrics.phone.barHeight, 44)
        XCTAssertEqual(KeyboardMetrics.phone.totalHeight, 267)
        XCTAssertEqual(KeyboardMetrics.phoneLandscape.totalHeight, 199)
        XCTAssertEqual(KeyboardMetrics.pad.totalHeight, 313)
    }

    func testEmojiAndGlobeAreIndependent() {
        for globe in [true, false] {
            for page in [KeyboardPage.letters, .numbers, .symbols, .emoji] {
                let rows = KeyboardLayout.rows(page: page, field: .text, showsNextKeyboard: globe)
                let actions = rows.last!.map(\.action)
                XCTAssertEqual(actions.contains(.nextKeyboard), globe)
                XCTAssertTrue(actions.contains(.page(page == .emoji ? .letters : .emoji)))
                if page == .emoji {
                    XCTAssertEqual(rows.count, 1)
                    XCTAssertTrue(actions.contains(.delete))
                }
                XCTAssertEqual(rows.last!.reduce(0) { $0 + $1.width }, KeyboardLayout.columns)
            }
        }
        typing.show(.emoji)
        typing.type("❤️")
        typing.type("😂")
        XCTAssertEqual(field.before, "❤️😂")
        typing.delete()
        XCTAssertEqual(field.before, "❤️")
        XCTAssertEqual(typing.page, .emoji)
    }

    func testHeldLetterSurvivesRelayoutButDoesNotBecomeANumber() {
        final class FirstKeyTouch: UITouch {
            override func location(in view: UIView?) -> CGPoint { CGPoint(x: 19, y: 24) }
        }
        let view = KeyboardKeysView(typing: typing, haptics: KeyboardHaptics(), onNextKeyboard: {})
        view.frame = CGRect(x: 0, y: 0, width: 393, height: 220)
        var content = KeyboardKeysView.Content(page: .letters, shift: typing.shift, field: .text,
                                               returnKey: .default, showsNextKeyboard: false, metrics: .phone)
        view.update(content)
        let touch = FirstKeyTouch()
        view.touchesBegan([touch], with: nil)
        view.bounds.size.width = 430
        view.layoutIfNeeded()
        content.returnKey = .send
        view.update(content)
        XCTAssertEqual(field.before, "")
        view.touchesEnded([touch], with: nil)
        XCTAssertEqual(field.before, "Q")

        let next = FirstKeyTouch()
        view.touchesBegan([next], with: nil)
        content.page = .numbers
        view.update(content)
        view.touchesEnded([next], with: nil)
        XCTAssertEqual(field.before, "Q")
    }

    func testKeysFillTheWidthWithoutGapsBetweenTouchAreas() {
        for metrics in [KeyboardMetrics.phone, .phoneLandscape, .pad] {
            for page in [KeyboardPage.letters, .numbers, .symbols, .emoji] {
                for field in [KeyboardLayout.Field.text, .email, .web, .twitter] {
                    let rows = KeyboardLayout.rows(page: page, field: field, showsNextKeyboard: true)
                    let frames = metrics.frames(for: rows, width: 393)
                    let areas = KeyboardKeysView.touchAreas(frames: frames, rowHeight: metrics.rowHeight, width: 393)
                    XCTAssertEqual(areas.reduce(0) { $0 + $1.width * $1.height }, 393 * metrics.rowHeight * CGFloat(rows.count), accuracy: 1)
                    XCTAssertTrue(frames.joined().allSatisfy { $0.minX >= 0 && $0.maxX <= 393 && $0.width > 20 })
                }
            }
        }
    }
}
