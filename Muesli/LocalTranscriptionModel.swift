import FluidAudio
import Foundation
import Speech
import WhisperKit

enum LocalTranscriptionModel: String, CaseIterable, Identifiable, Codable, Sendable {
    case appleSpeech = "apple-speech"
    case parakeetTdtCtc110m = "parakeet-tdt-ctc-110m"
    case parakeetRealtimeEou120m = "parakeet-realtime-eou-120m"
    case parakeetV3 = "parakeet-v3"
    case parakeetRedux = "parakeet-redux"
    case phonon25 = "phonon-2.5"
    case nemotron35 = "nemotron-3.5"
    case parakeetUnified = "parakeet-unified"
    case whisperTinyEnglish = "whisper-tiny-en"
    case whisperSmallEnglish = "whisper-small-en"
    case whisperMediumEnglish = "whisper-medium-en"
    case whisperLargeTurbo = "whisper-large-turbo"
    case cohereTranscribe2 = "cohere-transcribe-2"
    case cohereTranscribe2Nano = "cohere-transcribe-2-nano"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .parakeetRedux: "Parakeet Redux"
        case .phonon25: "Phonon-2.5"
        case .nemotron35: "Nemotron 3.5"
        case .appleSpeech: "Apple Speech"
        case .parakeetUnified:
            "Parakeet Unified"
        case .parakeetTdtCtc110m:
            "Parakeet Compact"
        case .parakeetRealtimeEou120m:
            "Parakeet Realtime"
        case .parakeetV3:
            "Parakeet v3"
        case .whisperTinyEnglish:
            "Whisper Tiny English"
        case .whisperSmallEnglish:
            "Whisper Small English"
        case .whisperMediumEnglish:
            "Whisper Medium English"
        case .whisperLargeTurbo:
            "Whisper Large Turbo"
        case .cohereTranscribe2:
            "Cohere Transcribe 2"
        case .cohereTranscribe2Nano:
            "Cohere Transcribe 2 Nano"
        }
    }

    var shortName: String {
        switch self {
        case .parakeetRedux: "Parakeet Redux"
        case .phonon25: "Phonon-2.5"
        case .nemotron35: "Nemotron 3.5"
        case .appleSpeech: "Apple Speech"
        case .parakeetUnified:
            "Parakeet Unified"
        case .parakeetTdtCtc110m:
            "Parakeet Compact"
        case .parakeetRealtimeEou120m:
            "Parakeet Realtime"
        case .parakeetV3:
            "Parakeet v3"
        case .whisperTinyEnglish:
            "Whisper Tiny"
        case .whisperSmallEnglish:
            "Whisper Small"
        case .whisperMediumEnglish:
            "Whisper Medium"
        case .whisperLargeTurbo:
            "Whisper Turbo"
        case .cohereTranscribe2:
            "Cohere 2"
        case .cohereTranscribe2Nano:
            "Cohere 2 Nano"
        }
    }

    var keyboardCatalogOption: KeyboardTranscriptionModelOption {
        KeyboardTranscriptionModelOption(
            rawValue: rawValue,
            displayName: displayName,
            shortName: shortName,
            capabilityLabel: capabilityLabel,
            isReady: isDownloaded
        )
    }

    /// One line on what the model is for, worded like the Mac's model cards.
    var detail: String {
        switch self {
        case .parakeetRedux: "A smaller download for dictation in 25 languages."
        case .phonon25: "Compact multilingual transcription in 25 languages."
        case .nemotron35: "Live text as you speak in 32 languages, with language detection and punctuation."
        case .appleSpeech: "Private, on-device transcription in your \(DeviceKind.name)’s language. Language assets are managed by iOS."
        case .parakeetUnified:
            "The best English dictation, with punctuation and capitalization. Text appears after you stop."
        case .parakeetTdtCtc110m:
            "English dictation with the fastest setup and a small download."
        case .parakeetRealtimeEou120m:
            "Live English text as you speak, for voice notes and meetings."
        case .parakeetV3:
            "Fast, reliable dictation in 25 languages."
        case .whisperTinyEnglish:
            "The quickest English-only Whisper option for lightweight notes."
        case .whisperSmallEnglish:
            "A balanced English-only Whisper option for everyday dictation."
        case .whisperMediumEnglish:
            "A larger English-only Whisper option for difficult accents and noisy recordings."
        case .whisperLargeTurbo:
            "Whisper's strongest multilingual option, for mixed languages and difficult audio."
        case .cohereTranscribe2:
            "High-accuracy 2B multilingual model across 14 languages with automatic language detection and disfluency cleanup."
        case .cohereTranscribe2Nano:
            "Fast, lightweight 450M multilingual model across 14 languages with automatic language detection and disfluency cleanup."
        }
    }

    /// Spoken languages the model transcribes, as display names. Empty for
    /// Apple Speech, whose languages come from iOS.
    var inputLanguages: [String] {
        let codes: [String]
        switch self {
        case .appleSpeech:
            return []
        case .parakeetUnified, .parakeetTdtCtc110m, .parakeetRealtimeEou120m,
             .whisperTinyEnglish, .whisperSmallEnglish, .whisperMediumEnglish:
            codes = ["en"]
        case .parakeetV3, .parakeetRedux, .phonon25:
            // https://huggingface.co/nvidia/parakeet-tdt-0.6b-v3#description
            codes = ["bg", "hr", "cs", "da", "nl", "en", "et", "fi", "fr", "de", "el", "hu", "it",
                     "lv", "lt", "mt", "pl", "pt", "ro", "sk", "sl", "es", "sv", "ru", "uk"]
        case .nemotron35:
            // NVIDIA's transcription-ready and broad-coverage locales, as on the Mac.
            codes = ["ar", "bg", "zh", "hr", "cs", "da", "nl", "en", "en-GB", "et", "fi", "fr", "fr-CA",
                     "de", "hi", "hu", "it", "ja", "ko", "nb", "pl", "pt", "pt-BR", "ro", "ru", "sk",
                     "es", "es-ES", "sv", "tr", "uk", "vi"]
        case .cohereTranscribe2, .cohereTranscribe2Nano:
            codes = ["ar", "zh", "nl", "en", "fr", "de", "el", "it", "ja", "ko", "pl", "pt", "es", "vi"]
        case .whisperLargeTurbo:
            codes = Array(Set(Constants.languages.values))
        }
        let names = codes.map { Locale.current.localizedString(forIdentifier: $0) ?? $0 }
        return codes.count == 1 ? names : names.sorted()
    }

    /// Who made the model and its license, as Markdown links.
    var credits: String? {
        switch self {
        case .parakeetRedux:
            "[Moondream](https://huggingface.co/moondream/parakeet-redux) · [Core ML by FluidInference](https://huggingface.co/FluidInference/parakeet-redux-coreml) · [CC BY 4.0](https://creativecommons.org/licenses/by/4.0/)"
        case .phonon25:
            "[Fermion Research](https://huggingface.co/FermionResearch/Phonon-2.5) · [Core ML conversion](https://huggingface.co/Muesli-HQ/phonon-2.5-coreml) · [CC BY 4.0](https://creativecommons.org/licenses/by/4.0/)"
        case .cohereTranscribe2:
            "[Cohere](https://huggingface.co/CohereLabs) · [MLX 8-bit conversion](https://huggingface.co/Muesli-HQ/cohere-transcribe-2.0-mlx-8bit) · [Apache 2.0](https://www.apache.org/licenses/LICENSE-2.0)"
        case .cohereTranscribe2Nano:
            "[Cohere](https://huggingface.co/CohereLabs) · [MLX 8-bit conversion](https://huggingface.co/Muesli-HQ/cohere-transcribe-2.0-nano-mlx-8bit) · [Apache 2.0](https://www.apache.org/licenses/LICENSE-2.0)"
        default:
            nil
        }
    }

    var capabilityLabel: String {
        switch self {
        case .parakeetRedux, .phonon25: "Multilingual"
        case .nemotron35: "Multilingual realtime"
        case .appleSpeech: Locale.current.localizedString(forIdentifier: Locale.current.identifier) ?? Locale.current.identifier
        case .parakeetUnified:
            "English only"
        case .parakeetTdtCtc110m:
            "English only"
        case .parakeetRealtimeEou120m:
            "English realtime"
        case .parakeetV3:
            "Multilingual"
        case .whisperTinyEnglish, .whisperSmallEnglish, .whisperMediumEnglish:
            "English only"
        case .whisperLargeTurbo, .cohereTranscribe2, .cohereTranscribe2Nano:
            "Multilingual"
        }
    }

    var estimatedSizeLabel: String {
        switch self {
        case .parakeetRedux: "~220 MB"
        case .phonon25: "~290 MB"
        case .nemotron35: "~665 MB"
        case .appleSpeech: "Managed by iOS"
        case .parakeetUnified:
            "~614 MB"
        case .parakeetTdtCtc110m:
            "~227 MB"
        case .parakeetRealtimeEou120m:
            "~224 MB"
        case .parakeetV3:
            "~450 MB"
        case .whisperTinyEnglish:
            "~153 MB"
        case .whisperSmallEnglish:
            "~250 MB"
        case .whisperMediumEnglish:
            "~1.5 GB"
        case .whisperLargeTurbo:
            "~626 MB"
        case .cohereTranscribe2:
            "~2.2 GB"
        case .cohereTranscribe2Nano:
            "~480 MB"
        }
    }

    var engineIdentifier: String {
        switch self {
        case .parakeetRedux: "parakeet-redux"
        case .phonon25: "phonon-2.5"
        case .nemotron35: "nemotron-3.5"
        case .appleSpeech: "apple-speech"
        case .parakeetUnified:
            "parakeet-unified"
        case .parakeetTdtCtc110m:
            "parakeet-tdt-ctc-110m"
        case .parakeetRealtimeEou120m:
            "parakeet-realtime-eou-120m"
        case .parakeetV3:
            "parakeet-v3"
        case .whisperTinyEnglish:
            "whisper-tiny-en"
        case .whisperSmallEnglish:
            "whisper-small-en"
        case .whisperMediumEnglish:
            "whisper-medium-en"
        case .whisperLargeTurbo:
            "whisper-large-turbo"
        case .cohereTranscribe2:
            "cohere-transcribe-2"
        case .cohereTranscribe2Nano:
            "cohere-transcribe-2-nano"
        }
    }

    var asrVersion: AsrModelVersion? {
        switch self {
        case .parakeetRedux: .redux
        case .phonon25: .v3
        case .nemotron35: nil
        case .appleSpeech: nil
        case .parakeetUnified:
            nil
        case .parakeetTdtCtc110m:
            .tdtCtc110m
        case .parakeetRealtimeEou120m:
            nil
        case .parakeetV3:
            .v3
        case .whisperTinyEnglish, .whisperSmallEnglish, .whisperMediumEnglish, .whisperLargeTurbo,
             .cohereTranscribe2, .cohereTranscribe2Nano:
            nil
        }
    }

    var streamingVariant: StreamingModelVariant? {
        switch self {
        case .parakeetRedux, .phonon25, .nemotron35, .cohereTranscribe2, .cohereTranscribe2Nano: nil
        case .appleSpeech: nil
        case .parakeetRealtimeEou120m:
            .parakeetEou320ms
        case .parakeetUnified, .parakeetTdtCtc110m, .parakeetV3,
             .whisperTinyEnglish, .whisperSmallEnglish, .whisperMediumEnglish, .whisperLargeTurbo:
            nil
        }
    }

    var supportsRealtimeStreaming: Bool {
        self == .nemotron35 || streamingVariant != nil
    }

    var family: LocalTranscriptionModelFamily {
        switch self {
        case .parakeetRedux: .parakeet
        case .phonon25: .phonon
        case .nemotron35: .nemotron
        case .appleSpeech: .apple
        case .parakeetUnified, .parakeetTdtCtc110m, .parakeetRealtimeEou120m, .parakeetV3:
            .parakeet
        case .whisperTinyEnglish, .whisperSmallEnglish, .whisperMediumEnglish, .whisperLargeTurbo:
            .whisper
        case .cohereTranscribe2, .cohereTranscribe2Nano:
            .cohere
        }
    }

    var cohereVariant: CohereTranscribeVariant? {
        switch self {
        case .cohereTranscribe2: .standard
        case .cohereTranscribe2Nano: .nano
        default: nil
        }
    }

    var whisperVariant: String? {
        switch self {
        case .parakeetRedux, .phonon25, .nemotron35, .cohereTranscribe2, .cohereTranscribe2Nano: nil
        case .appleSpeech: nil
        case .whisperTinyEnglish:
            "tiny.en"
        case .whisperSmallEnglish:
            "small.en"
        case .whisperMediumEnglish:
            "medium.en"
        case .whisperLargeTurbo:
            "large-v3-v20240930_626MB"
        case .parakeetUnified, .parakeetTdtCtc110m, .parakeetRealtimeEou120m, .parakeetV3:
            nil
        }
    }

    var isDownloaded: Bool {
        if self == .appleSpeech { return AppleSpeechAssetState.shared.isPrepared }
        return ModelBackgroundDownloadService.isModelDownloaded(self)
    }

    /// Cohere Transcribe 2 (2B, ~2.3 GB peak RSS) requires an 8 GB+ device to avoid Jetsam kills.
    static let cohereStandardMinimumMemoryBytes: UInt64 = 7_500_000_000

    static func isCohereStandardSupported(
        physicalMemory: UInt64 = ProcessInfo.processInfo.physicalMemory
    ) -> Bool {
        physicalMemory >= cohereStandardMinimumMemoryBytes
    }

    var isAvailable: Bool {
        if self == .cohereTranscribe2 {
            if #available(iOS 18, *) { return Self.isCohereStandardSupported() }
            return false
        }
        if self == .parakeetRedux || self == .phonon25 || self == .nemotron35 || self == .cohereTranscribe2Nano {
            if #available(iOS 18, *) { return true }
            return false
        }
        if self != .appleSpeech { return true }
        if #available(iOS 26, *) { return SpeechTranscriber.isAvailable }
        return false
    }
    static var availableModels: [Self] { allCases.filter(\.isAvailable) }

    static let parakeetModels = allCases.filter { $0.family == .parakeet }
    static let whisperModels = allCases.filter { $0.family == .whisper }

    static let defaultModel: LocalTranscriptionModel = .parakeetTdtCtc110m
}

enum LocalTranscriptionModelFamily: String, CaseIterable, Identifiable {
    case parakeet
    case phonon
    case nemotron
    case cohere
    case whisper
    case apple

    var id: String { rawValue }

    var title: String {
        switch self {
        case .phonon: "Phonon"
        case .nemotron: "Nemotron"
        case .cohere: "Cohere"
        case .parakeet:
            "Parakeet"
        case .apple: "Apple"
        case .whisper:
            "WhisperKit"
        }
    }

    var models: [LocalTranscriptionModel] {
        switch self {
        case .parakeet:
            LocalTranscriptionModel.parakeetModels.filter(\.isAvailable)
        case .phonon: LocalTranscriptionModel.availableModels.filter { $0.family == .phonon }
        case .nemotron: LocalTranscriptionModel.availableModels.filter { $0.family == .nemotron }
        case .cohere: LocalTranscriptionModel.availableModels.filter { $0.family == .cohere }
        case .apple: LocalTranscriptionModel.availableModels.filter { $0.family == .apple }
        case .whisper:
            LocalTranscriptionModel.whisperModels
        }
    }
}

/// iOS owns these assets. Never persist a filesystem-style "downloaded" flag across launches.
final class AppleSpeechAssetState: @unchecked Sendable {
    static let shared = AppleSpeechAssetState()
    private let lock = NSLock()
    private var localeIdentifier: String?
    var isPrepared: Bool {
        lock.lock(); defer { lock.unlock() }
        return localeIdentifier == Locale.current.identifier
    }
    func markPrepared() {
        lock.lock(); defer { lock.unlock() }
        localeIdentifier = Locale.current.identifier
    }
}
