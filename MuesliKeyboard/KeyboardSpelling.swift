import UIKit

/// iOS's spelling dictionary, for the English the user reads.
@MainActor
enum KeyboardSpelling {
    private static let checker = UITextChecker()
    private static let languages = orderedLanguages(available: UITextChecker.availableLanguages,
                                                    preferred: Locale.preferredLanguages)

    static func orderedLanguages(available: [String], preferred: [String]) -> [String] {
        var result = [String]()
        for language in preferred + ["en_US"] {
            let key = language.replacingOccurrences(of: "-", with: "_")
            if key.hasPrefix("en"), (available.contains(key) || key == "en_US"), !result.contains(key) {
                result.append(key)
            }
        }
        return result
    }

    static func completions(for prefix: String) -> [String] {
        checker.completions(forPartialWordRange: NSRange(location: 0, length: prefix.utf16.count),
                            in: prefix, language: languages[0]) ?? []
    }

    static func guesses(for word: String) -> [String] {
        checker.guesses(forWordRange: NSRange(location: 0, length: word.utf16.count), in: word, language: languages[0]) ?? []
    }

    static func isCorrect(_ word: String) -> Bool {
        let range = NSRange(location: 0, length: word.utf16.count)
        return languages.contains {
            checker.rangeOfMisspelledWord(in: word, range: range, startingAt: 0, wrap: false, language: $0).location == NSNotFound
        }
    }
}
