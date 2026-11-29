import Foundation

/// Whether a dictation may start while the selected model is not loaded.
///
/// Recording needs only the microphone. iOS unloads the model while Muesli sits
/// in the background, so refusing until it reloads made the first Action Button
/// press after a while always fail. A downloaded model now loads while the user
/// speaks; transcription at stop waits for that load.
enum RecordingModelGate: Equatable {
    case ready
    case recordWhileLoading
    case refuse(String)

    static func decide(
        isReady: Bool,
        isDownloaded: Bool,
        isRemoving: Bool,
        modelName: String
    ) -> RecordingModelGate {
        if isRemoving { return .refuse("Muesli is removing \(modelName). Try again in a moment.") }
        if isReady { return .ready }
        if !isDownloaded { return .refuse("Download \(modelName) in Muesli before recording.") }
        // An earlier failed load is retried too: the audio is kept either way, and
        // a failed transcription leaves the saved recording available to retry.
        return .recordWhileLoading
    }

    var diagnosticsValue: String {
        switch self {
        case .ready: "ready"
        case .recordWhileLoading: "recordWhileLoading"
        case .refuse: "refused"
        }
    }
}
