import Foundation

/// English word and next-word counts, built by `scripts/build-keyboard-words.py`
/// (which documents the layout). The file is memory-mapped, so its pages don't
/// count towards the keyboard's memory limit, which the speech models need.
final class KeyboardWordModel: @unchecked Sendable {
    struct Follower: Equatable {
        let word: Int
        let times: Int
    }

    /// Word 0 is the start of a sentence.
    static let sentenceStart = 0

    let wordCount: Int
    private let data: NSData
    private let words: UnsafePointer<UInt32>
    private let text: UnsafePointer<UInt8>
    private let contextCount: Int
    // Offsets into `words`, in file order.
    private let counts, pairStart, pairWord, pairTimes: Int
    private let contextFirst, contextSecond, tripleStart, tripleWord, tripleTimes: Int

    static let bundled: KeyboardWordModel? = Bundle(for: KeyboardWordModel.self)
        .url(forResource: "KeyboardWords", withExtension: "bin")
        .flatMap { try? NSData(contentsOf: $0, options: .alwaysMapped) }
        .flatMap(KeyboardWordModel.init(data:))

    init?(data: NSData) {
        let headerWords = 6
        guard data.length >= headerWords * 4,
              data.subdata(with: NSRange(location: 0, length: 4)) == Data("MKW1".utf8) else { return nil }
        self.data = data
        words = data.bytes.assumingMemoryBound(to: UInt32.self)
        wordCount = Int(words[1])
        let pairs = Int(words[2]), contexts = Int(words[3]), triples = Int(words[4])
        contextCount = contexts
        counts = headerWords + wordCount + 1
        pairStart = counts + wordCount
        pairWord = pairStart + wordCount + 1
        pairTimes = pairWord + pairs
        contextFirst = pairTimes + pairs
        contextSecond = contextFirst + contexts
        tripleStart = contextSecond + contexts
        tripleWord = tripleStart + contexts + 1
        tripleTimes = tripleWord + triples
        let textStart = (tripleTimes + triples) * 4
        guard wordCount > 0, data.length == textStart + Int(words[5]) else { return nil }
        text = data.bytes.assumingMemoryBound(to: UInt8.self) + textStart
    }

    /// The word as it is normally written ("I'm", "Monday", "the").
    func text(of word: Int) -> String {
        String(decoding: bytes(of: word), as: UTF8.self)
    }

    /// 0 marks a word that is known but never offered.
    func count(of word: Int) -> Int { Int(words[counts + word]) }

    func word(for text: String) -> Int? {
        word(bytes: Self.key(text))
    }

    func word(bytes key: [UInt8]) -> Int? {
        guard !key.isEmpty else { return nil }
        let index = lowerBound(key)
        return index < wordCount && compare(index, key, prefixOnly: false) == 0 ? index : nil
    }

    /// Every word starting with `prefix`, itself included.
    func words(startingWith prefix: String) -> Range<Int> {
        let key = Self.key(prefix)
        guard !key.isEmpty else { return 0..<0 }
        let first = lowerBound(key)
        var low = first, high = wordCount
        while low < high {
            let middle = (low + high) / 2
            if compare(middle, key, prefixOnly: true) <= 0 { low = middle + 1 } else { high = middle }
        }
        return first..<low
    }

    func followers(of word: Int) -> [Follower] {
        (Int(words[pairStart + word])..<Int(words[pairStart + word + 1])).map {
            Follower(word: Int(words[pairWord + $0]), times: Int(words[pairTimes + $0]))
        }
    }

    func followers(of first: Int, _ second: Int) -> [Follower] {
        var low = 0, high = contextCount
        while low < high {
            let middle = (low + high) / 2
            let candidate = (Int(words[contextFirst + middle]), Int(words[contextSecond + middle]))
            if candidate < (first, second) { low = middle + 1 } else { high = middle }
        }
        guard low < contextCount, Int(words[contextFirst + low]) == first,
              Int(words[contextSecond + low]) == second else { return [] }
        return (Int(words[tripleStart + low])..<Int(words[tripleStart + low + 1])).map {
            Follower(word: Int(words[tripleWord + $0]), times: Int(words[tripleTimes + $0]))
        }
    }

    // MARK: - Lookup

    func bytes(of word: Int) -> UnsafeBufferPointer<UInt8> {
        let start = Int(words[6 + word]), end = Int(words[6 + word + 1])
        return UnsafeBufferPointer(start: text + start, count: end - start)
    }

    private static func key(_ text: String) -> [UInt8] {
        text.replacingOccurrences(of: "\u{2019}", with: "'").utf8.map(lowercase)
    }

    private static func lowercase(_ byte: UInt8) -> UInt8 {
        byte >= 65 && byte <= 90 ? byte + 32 : byte
    }

    // The lexical order of the mapped model gives us a trie without allocating
    // nodes. Every child is a contiguous subrange of its parent.
    private func code(_ word: Int, _ depth: Int) -> UInt8 {
        let value = bytes(of: word)
        return value.count > depth ? Self.lowercase(value[depth]) : 0
    }

    private func bound(_ byte: UInt8, in range: Range<Int>, depth: Int) -> Int {
        var low = range.lowerBound, high = range.upperBound
        while low < high {
            let mid = (low + high) / 2
            if code(mid, depth) < byte { low = mid + 1 } else { high = mid }
        }
        return low
    }

    func child(_ byte: UInt8, of range: Range<Int>, depth: Int) -> Range<Int>? {
        let first = bound(byte, in: range, depth: depth)
        guard first < range.upperBound, code(first, depth) == byte else { return nil }
        return first..<bound(byte + 1, in: first..<range.upperBound, depth: depth)
    }

    func eachChild(of range: Range<Int>, depth: Int, _ visit: (Range<Int>) -> Void) {
        var first = range.lowerBound
        while first < range.upperBound {
            let byte = code(first, depth)
            let end = bound(byte + 1, in: first..<range.upperBound, depth: depth)
            if (97...122).contains(byte) { visit(first..<end) }
            first = end
        }
    }

    private func lowerBound(_ key: [UInt8]) -> Int {
        var low = 1, high = wordCount
        while low < high {
            let middle = (low + high) / 2
            if compare(middle, key, prefixOnly: false) < 0 { low = middle + 1 } else { high = middle }
        }
        return low
    }

    /// Orders a stored word against `key`; with `prefixOnly`, a word that starts with it is equal.
    private func compare(_ word: Int, _ key: [UInt8], prefixOnly: Bool) -> Int {
        let stored = bytes(of: word)
        for index in 0..<min(stored.count, key.count) {
            let byte = Self.lowercase(stored[index])
            if byte != key[index] { return byte < key[index] ? -1 : 1 }
        }
        if stored.count == key.count || prefixOnly && stored.count > key.count { return 0 }
        return stored.count < key.count ? -1 : 1
    }
}
