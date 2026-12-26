import UIKit

/// iOS's spelling dictionary, for the English the user reads.
@MainActor
enum KeyboardSpelling {
    private static let checker = UITextChecker()
    private static let languages: [String] = {
        let english = UITextChecker.availableLanguages.filter { $0.hasPrefix("en") }
        let preferred = Locale.preferredLanguages.map { $0.replacingOccurrences(of: "-", with: "_") }
        return Array(Set(english.filter { preferred.contains($0) } + ["en_US"]))
    }()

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
