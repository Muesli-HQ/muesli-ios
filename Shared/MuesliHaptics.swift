import UIKit

@MainActor
enum MuesliHaptics {
    static func dictationStart() {
        impact(.medium, intensity: 0.85)
    }

    static func dictationStop() {
        impact(.rigid, intensity: 0.9)
    }

    private static func impact(_ style: UIImpactFeedbackGenerator.FeedbackStyle, intensity: CGFloat) {
        let generator = UIImpactFeedbackGenerator(style: style)
        generator.prepare()
        generator.impactOccurred(intensity: intensity)
    }
}

/// One generator per keyboard presentation, shared by UIKit keys and the SwiftUI bar.
@MainActor
final class KeyboardHaptics {
    private var mode = KeyboardHapticMode.off
    private var light: UIImpactFeedbackGenerator?

    func configure(_ mode: KeyboardHapticMode) {
        self.mode = mode
        light = nil
        if mode == .everyKey { generator().prepare() }
    }

    private func generator() -> UIImpactFeedbackGenerator {
        if let light { return light }
        let feedback = UIImpactFeedbackGenerator(style: .light)
        light = feedback
        return feedback
    }

    func play(_ event: KeyboardHapticMode.Event) {
        guard mode.allows(event) else { return }
        switch event {
        case .dictationStart: MuesliHaptics.dictationStart()
        case .dictationStop: MuesliHaptics.dictationStop()
        case .suggestion, .cursorMode, .key, .emoji:
            let feedback = generator()
            feedback.impactOccurred(intensity: 0.55)
            if mode == .everyKey { feedback.prepare() }
        }
    }
}
