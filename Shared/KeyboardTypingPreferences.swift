import Foundation

/// Typing settings, kept in the App Group so the app's Settings and the
/// keyboard see the same values.
enum KeyboardTypingPreferences {
    static let hapticsKey = "muesli.keyboard.typing.haptics"

    static func haptics(in defaults: UserDefaults? = InKeyboardDictationPreferences.sharedDefaults) -> KeyboardHapticMode {
        guard let defaults else { return .off }
        return defaults.string(forKey: hapticsKey).flatMap(KeyboardHapticMode.init(rawValue:)) ?? .essential
    }

    static let suggestionsKey = "muesli.keyboard.typing.suggestions"
    static let autocorrectKey = "muesli.keyboard.typing.autocorrect"

    static func suggestionsEnabled(in defaults: UserDefaults? = InKeyboardDictationPreferences.sharedDefaults) -> Bool {
        defaults?.object(forKey: suggestionsKey) as? Bool ?? true
    }

    static func autocorrectEnabled(in defaults: UserDefaults? = InKeyboardDictationPreferences.sharedDefaults) -> Bool {
        defaults?.object(forKey: autocorrectKey) as? Bool ?? true
    }
}

enum KeyboardHapticMode: String, CaseIterable {
    case off, essential, everyKey

    enum Event: CaseIterable {
        case key, emoji, suggestion, cursorMode, dictationStart, dictationStop
    }

    func allows(_ event: Event) -> Bool {
        switch event {
        case .key, .emoji: self == .everyKey
        case .suggestion, .cursorMode, .dictationStart, .dictationStop: self != .off
        }
    }
}
