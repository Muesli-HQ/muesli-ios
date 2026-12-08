import Foundation

/// Removes spoken fillers ("um", "uh", "you know,") from a transcript without a
/// model. It only removes words that are never content, and phrases only where
/// commas set them off, so it never changes what the speaker meant.
enum FillerWordFilter {
    /// Stands in for a filler that sat between two commas, until `tidy`
    /// decides whether one comma should stay.
    private static let gap = "\u{1F}"

    /// uh, uhh, um, umm, uhm, erm, ah, ahh, hm, hmm, mmm. Hyphenated words like
    /// "uh-huh", all-caps words like "UM", and "mm" (millimetres) are left alone.
    private static let word = try! NSRegularExpression(
        pattern: #"([,\x{1F}][ \t]*)?(?<![\p{L}\p{N}'’\-])(u+h+|u+h*m+|erm|a+h+|h+m+|m{3,})(?![\p{L}\p{N}'’\-])([ \t]*,)?"#,
        options: [.caseInsensitive]
    )

    /// "you know,", "I mean,", "like," at the start of a sentence or between
    /// commas. "I like it" and "do you know where" are left alone.
    private static let phrase = try! NSRegularExpression(
        pattern: #"([,\x{1F}][ \t]*)?(?<![\p{L}\p{N}'’\-])(you know|i mean|like),[ \t]*"#,
        options: [.caseInsensitive]
    )

    static func apply(_ text: String) -> String {
        guard !text.isEmpty else { return text }
        var result = text
        // "Um, uh, so" and repeated phrases need more than one pass.
        for _ in 0..<8 {
            let previous = result
            result = removeWords(in: result)
            result = removePhrases(in: result)
            if result == previous { break }
        }
        return tidy(result)
    }

    private static func removeWords(in text: String) -> String {
        replace(word, in: text) { match, ns in
            let token = ns.substring(with: match.range(at: 2))
            // An all-caps "UM" or "HMM" is more likely a name or acronym.
            if token.count > 1, token == token.uppercased() { return nil }
            let betweenCommas = match.range(at: 1).location != NSNotFound && match.range(at: 3).location != NSNotFound
            return betweenCommas ? gap + " " : " "
        }
    }

    private static func removePhrases(in text: String) -> String {
        replace(phrase, in: text) { match, ns in
            let afterComma = match.range(at: 1).location != NSNotFound
            guard afterComma || isSentenceStart(ns, at: match.range.location) else { return nil }
            return afterComma ? gap + " " : " "
        }
    }

    /// Replaces each match with the returned text (nil keeps it). When the
    /// removed filler started a sentence, the next word gets a capital.
    private static func replace(
        _ regex: NSRegularExpression,
        in text: String,
        with replacement: (NSTextCheckingResult, NSString) -> String?
    ) -> String {
        let ns = text as NSString
        let result = NSMutableString(string: text)
        for match in regex.matches(in: text, range: NSRange(location: 0, length: ns.length)).reversed() {
            guard let new = replacement(match, ns) else { continue }
            let startsSentence = match.range(at: 1).location == NSNotFound
                && isSentenceStart(ns, at: match.range.location)
            result.replaceCharacters(in: match.range, with: new)
            if startsSentence {
                capitalizeNextLetter(in: result, from: match.range.location + (new as NSString).length)
            }
        }
        return result as String
    }

    private static func isSentenceStart(_ text: NSString, at location: Int) -> Bool {
        var index = location - 1
        while index >= 0 {
            let character = text.character(at: index)
            if character == 0x20 || character == 0x09 { index -= 1; continue }
            return [0x0A, 0x2E, 0x21, 0x3F].contains(character) // \n . ! ?
        }
        return true
    }

    private static func capitalizeNextLetter(in text: NSMutableString, from location: Int) {
        var index = location
        while index < text.length {
            let range = text.rangeOfComposedCharacterSequence(at: index)
            let character = text.substring(with: range)
            if character == " " || character == "\t" { index = NSMaxRange(range); continue }
            if character.first?.isLowercase == true {
                text.replaceCharacters(in: range, with: character.uppercased())
            }
            return
        }
    }

    /// A filler removed from between two commas leaves one comma when it
    /// separated list items ("Alice, um, Bob, and Carol"), and none when it was
    /// an aside ("we should, uh, meet").
    private static func closeGaps(_ text: String) -> String {
        guard text.contains(gap) else { return text }
        var output = ""
        var rest = Substring(text)
        while let index = rest.firstIndex(of: Character(gap)) {
            output += rest[..<index]
            let after = rest[rest.index(after: index)...]
            let sentence = after.prefix { !".!?\n".contains($0) }
            let isList = sentence.range(of: #",[ \t]+(and|or)[ \t]"#, options: [.regularExpression, .caseInsensitive]) != nil
            output += isList ? "," : ""
            rest = after
        }
        return output + rest
    }

    private static func tidy(_ text: String) -> String {
        var result = closeGaps(text)
        let rules: [(String, String)] = [
            (#"[ \t]{2,}"#, " "),
            (#"[ \t]+([,.;:!?])"#, "$1"),
            (#",+([,.;:!?])"#, "$1"),
            (#"(?m)^[ \t,;:]+"#, ""),
            (#"(?m)[ \t]+$"#, ""),
        ]
        for (pattern, template) in rules {
            result = result.replacingOccurrences(of: pattern, with: template, options: .regularExpression)
        }
        result = result.trimmingCharacters(in: .whitespaces)
        if let first = result.first, first.isLowercase {
            result = result.prefix(1).uppercased() + result.dropFirst()
        }
        return result
    }
}
