import UIKit

enum KeyboardPage: Equatable {
    case letters, numbers, symbols, emoji
}

enum KeyboardShift: Equatable {
    case off, on, locked
}

struct KeyboardKey: Equatable {
    enum Action: Equatable {
        case character(String)
        case shift
        case delete
        case page(KeyboardPage)
        case nextKeyboard
        case space
        case enter
    }

    let action: Action
    /// Share of the row, in letter-key widths.
    var width: CGFloat = 1
}

/// The keys for the kind of field being typed in, laid out as on Apple's English keyboard.
enum KeyboardLayout {
    enum Field: Equatable {
        case text, email, web, twitter
    }

    static let columns: CGFloat = 10

    static func rows(page: KeyboardPage, field: Field, showsNextKeyboard: Bool) -> [[KeyboardKey]] {
        let top: [[KeyboardKey]]
        switch page {
        case .letters:
            top = [
                characters("qwertyuiop"),
                characters("asdfghjkl"),
                [.init(action: .shift, width: 1.5)] + characters("zxcvbnm") + [.init(action: .delete, width: 1.5)],
            ]
        case .numbers:
            top = [characters("1234567890"), characters("-/:;()$&@\""), punctuation(other: .symbols)]
        case .emoji:
            // A scrolling grid fills the top three rows. Keep the control
            // strip in UIKit for repeat-delete and spacebar cursor control.
            top = []
        case .symbols:
            top = [characters("[]{}#%^*+="), characters("_\\|~<>€£¥•"), punctuation(other: .numbers)]
        }
        return top + [bottom(page: page, field: field, showsNextKeyboard: showsNextKeyboard)]
    }

    private static func characters(_ text: String, width: CGFloat = 1) -> [KeyboardKey] {
        text.map { .init(action: .character(String($0)), width: width) }
    }

    private static func punctuation(other page: KeyboardPage) -> [KeyboardKey] {
        [.init(action: .page(page), width: 1.5)] + characters(".,?!'", width: 1.4) + [.init(action: .delete, width: 1.5)]
    }

    private static func bottom(page: KeyboardPage, field: Field, showsNextKeyboard: Bool) -> [KeyboardKey] {
        let toggle: KeyboardPage = page == .letters ? .numbers : .letters
        var leading = [
            KeyboardKey(action: .page(toggle), width: 1.25),
            KeyboardKey(action: .page(page == .emoji ? .numbers : .emoji), width: 1.25),
        ]
        if showsNextKeyboard { leading.append(.init(action: .nextKeyboard)) }
        if page == .emoji {
            return leading + [.init(action: .space, width: showsNextKeyboard ? 5 : 6),
                              .init(action: .delete, width: 1.5)]
        }
        let extras: [KeyboardKey] = switch field {
        case .text: []
        case .email: characters("@.")
        case .web: characters("/.")
        case .twitter: characters("@#")
        }
        return leading + [.init(action: .space, width: (showsNextKeyboard ? 4.5 : 5) - CGFloat(extras.count))] + extras + [.init(action: .enter, width: showsNextKeyboard ? 2 : 2.5)]
    }

    /// Letters offered when a key is held, the plain one first.
    static func alternates(for character: String) -> [String] {
        let alternates: [String: String] = [
            "a": "àáâäæãåā", "c": "çćč", "e": "èéêëēėę", "i": "ìíîïīį", "l": "ł", "n": "ñń",
            "o": "òóôöœøōõ", "s": "ßśš", "u": "ùúûüū", "y": "ÿ", "z": "žźż",
            "0": "°", "-": "–—•", "/": "\\", "$": "€£¥₹₩", "&": "§", "\"": "“”„»«",
            ".": "…", "?": "¿", "!": "¡", "'": "‘’`", "%": "‰", "=": "≠≈",
        ]
        guard let more = alternates[character.lowercased()] else { return [] }
        let isUppercase = character != character.lowercased()
        return [character] + more.map { isUppercase && $0 != "ß" ? String($0).uppercased() : String($0) }
    }
}

/// Sizes for the current width and orientation.
struct KeyboardMetrics: Equatable {
    var rowHeight: CGFloat = 54
    var rowGap: CGFloat = 11
    var keyGap: CGFloat = 6
    var sideInset: CGFloat = 3
    var barHeight: CGFloat = 44
    var letterSize: CGFloat = 24
    /// A bubble above the pressed key. iPad keys are large enough to do without.
    var showsKeyPreview = true

    static let phone = KeyboardMetrics()
    static let phoneLandscape = KeyboardMetrics(
        rowHeight: 38, rowGap: 6, barHeight: 40, letterSize: 21, showsKeyPreview: false
    )
    static let pad = KeyboardMetrics(
        rowHeight: 64, rowGap: 10, keyGap: 10, sideInset: 5, barHeight: 50,
        letterSize: 26, showsKeyPreview: false
    )

    /// The floating iPad keyboard is phone-sized, so the width decides.
    static func current(width: CGFloat, verticalSizeClass: UIUserInterfaceSizeClass) -> KeyboardMetrics {
        if verticalSizeClass == .compact { return .phoneLandscape }
        return width >= 600 ? .pad : .phone
    }

    static let topPadding: CGFloat = 4
    static let bottomPadding: CGFloat = 3

    var keysHeight: CGFloat { rowHeight * 4 }
    var totalHeight: CGFloat {
        Self.topPadding + barHeight + keysHeight + Self.bottomPadding
    }

    /// Where each key is drawn. Rows narrower than ten keys are centred.
    func frames(for rows: [[KeyboardKey]], width: CGFloat) -> [[CGRect]] {
        let unit = (width - sideInset * 2) / KeyboardLayout.columns
        return rows.enumerated().map { row, keys in
            var x = (width - keys.reduce(0) { $0 + $1.width } * unit) / 2
            return keys.map { key in
                defer { x += key.width * unit }
                return CGRect(
                    x: x + keyGap / 2, y: CGFloat(row) * rowHeight + rowGap / 2,
                    width: key.width * unit - keyGap, height: rowHeight - rowGap
                )
            }
        }
    }
}
