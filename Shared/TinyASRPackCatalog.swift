import Foundation

/// A downloadable regional TinyASR INT4 model pack from `TelegramMessenger/TinyASR`.
struct TinyASRPack: Identifiable, Hashable, Codable, Sendable {
    /// Stable pack identifier matching the `.tzf` stem (e.g. `"en-ru-uk"`).
    let id: String
    /// Concise human-readable title shown in Settings and the pack picker.
    let title: String
    /// Language and script codes inside the `.tzf` file (in upstream order).
    let languageCodes: [String]
    /// Human-readable language names for search, badges, and model cards.
    let languageNames: [String]
    /// Approximate compressed `.tzf.gz` size in MB (excluding the ~6.5 MB shared VAD/LID/para assets).
    let modelSizeMB: Double

    /// Uncompressed model filename on disk (e.g. `"en-ru-uk.tzf"`).
    var modelFileName: String { "\(id).tzf" }
    /// Compressed archive filename on Hugging Face (`models/<id>.tzf.gz`).
    var compressedModelFileName: String { "\(id).tzf.gz" }
    /// Total compressed download size including Silero VAD, TinyLID, and TinyPar (~6.5 MB).
    var totalDownloadSizeMB: Int { Int((modelSizeMB + TinyASRPackCatalog.sharedAssetsSizeMB).rounded()) }
    var estimatedSizeLabel: String { "~\(totalDownloadSizeMB) MB" }

    /// Required compressed files downloaded from `TelegramMessenger/TinyASR/models/`.
    var compressedFiles: Set<String> {
        [
            compressedModelFileName,
            TinyASRPackCatalog.vadCompressedFileName,
            TinyASRPackCatalog.lidCompressedFileName,
            TinyASRPackCatalog.paraCompressedFileName,
        ]
    }

    /// Required uncompressed files expected on disk after verified gunzip-on-install.
    var installedFiles: Set<String> {
        [
            modelFileName,
            TinyASRPackCatalog.vadFileName,
            TinyASRPackCatalog.lidFileName,
            TinyASRPackCatalog.paraFileName,
        ]
    }

    /// True if `query` matches the pack ID, title, or any language name/code.
    func matches(query: String) -> Bool {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return true }
        let needle = trimmed.lowercased()
        if id.lowercased().contains(needle) || title.lowercased().contains(needle) {
            return true
        }
        if languageNames.contains(where: { $0.lowercased().contains(needle) }) {
            return true
        }
        if languageCodes.contains(where: { $0.lowercased().contains(needle) }) {
            return true
        }
        return false
    }
}

/// Complete catalog of all 38 TinyASR packs (covering 75 languages and script variants)
/// hosted on Hugging Face under `TelegramMessenger/TinyASR`.
enum TinyASRPackCatalog {
    static let repository = "TelegramMessenger/TinyASR"
    /// Pinned Hugging Face revision matching Apache-2.0 licensed weights.
    static let revision = "72d3693c9cebc8e41cdcf687e4d3c7f7dab0c92e"
    static let remoteSubPath = "models"

    static let vadFileName = "silero_vad.onnx"
    static let vadCompressedFileName = "silero_vad.onnx.gz"
    static let lidFileName = "tinylid.bin"
    static let lidCompressedFileName = "tinylid.bin.gz"
    static let paraFileName = "tinypar.tpar"
    static let paraCompressedFileName = "tinypar.tpar.gz"

    /// Combined compressed size of `silero_vad.onnx.gz` (1.9 MB), `tinylid.bin.gz` (3.9 MB),
    /// and `tinypar.tpar.gz` (0.7 MB).
    static let sharedAssetsSizeMB: Double = 6.5

    static let defaultPackID = "en-ru-uk"

    /// All 38 regional packs from `TelegramMessenger/TinyASR/models/`.
    static let allPacks: [TinyASRPack] = [
        TinyASRPack(
            id: "en-ru-uk",
            title: "English, Russian, Ukrainian",
            languageCodes: ["en", "ru", "uk"],
            languageNames: ["English", "Russian", "Ukrainian"],
            modelSizeMB: 33.4
        ),
        TinyASRPack(
            id: "en-es-it-pt",
            title: "Spanish, Italian, Portuguese",
            languageCodes: ["es", "it", "pt"],
            languageNames: ["Spanish", "Italian", "Portuguese"],
            modelSizeMB: 32.2
        ),
        TinyASRPack(
            id: "fr-de",
            title: "French, German",
            languageCodes: ["fr", "de"],
            languageNames: ["French", "German"],
            modelSizeMB: 32.3
        ),
        TinyASRPack(
            id: "hi-mr-ur",
            title: "Hindi, Marathi, Urdu",
            languageCodes: ["hi", "hi-Deva", "mr", "mr-Deva", "ur"],
            languageNames: ["Hindi", "Marathi", "Urdu"],
            modelSizeMB: 31.8
        ),
        TinyASRPack(
            id: "zh",
            title: "Chinese (Simplified & Traditional)",
            languageCodes: ["zh-Hans", "zh-Hant"],
            languageNames: ["Chinese (Simplified)", "Chinese (Traditional)"],
            modelSizeMB: 37.2
        ),
        TinyASRPack(
            id: "ja",
            title: "Japanese",
            languageCodes: ["ja", "ja-Hira", "ja-Kana"],
            languageNames: ["Japanese", "Japanese (Hiragana)", "Japanese (Katakana)"],
            modelSizeMB: 37.0
        ),
        TinyASRPack(
            id: "ko",
            title: "Korean",
            languageCodes: ["ko"],
            languageNames: ["Korean"],
            modelSizeMB: 36.0
        ),
        TinyASRPack(
            id: "ar",
            title: "Arabic (Standard + 11 dialects)",
            languageCodes: ["ar", "ar-EG", "ar-Levantine", "ar-Gulf", "ar-IQ", "ar-MA", "ar-DZ", "ar-TN", "ar-LY", "ar-SD", "ar-YE", "ar-MR"],
            languageNames: ["Arabic"],
            modelSizeMB: 31.3
        ),
        TinyASRPack(
            id: "nl-sv-no-da-is-af",
            title: "Dutch, Swedish, Norwegian, Danish, Icelandic, Afrikaans",
            languageCodes: ["nl", "sv", "no-Bokmål", "no-Nynorsk", "da", "is", "af"],
            languageNames: ["Dutch", "Swedish", "Norwegian (Bokmål)", "Norwegian (Nynorsk)", "Danish", "Icelandic", "Afrikaans"],
            modelSizeMB: 36.5
        ),
        TinyASRPack(
            id: "pl-cs-sk",
            title: "Polish, Czech, Slovak",
            languageCodes: ["pl", "cs", "sk"],
            languageNames: ["Polish", "Czech", "Slovak"],
            modelSizeMB: 31.8
        ),
        TinyASRPack(
            id: "bg-sr-hr-bs-sl-mk",
            title: "Bulgarian, Serbian, Croatian, Bosnian, Slovenian, Macedonian",
            languageCodes: ["bg", "sr", "sr_latn", "hr", "bs", "sl", "mk"],
            languageNames: ["Bulgarian", "Serbian (Cyrillic)", "Serbian (Latin)", "Croatian", "Bosnian", "Slovenian", "Macedonian"],
            modelSizeMB: 35.8
        ),
        TinyASRPack(
            id: "tr-az",
            title: "Turkish, Azerbaijani",
            languageCodes: ["tr", "az"],
            languageNames: ["Turkish", "Azerbaijani"],
            modelSizeMB: 31.3
        ),
        TinyASRPack(
            id: "id-ms",
            title: "Indonesian, Malay",
            languageCodes: ["id", "ms"],
            languageNames: ["Indonesian", "Malay"],
            modelSizeMB: 31.3
        ),
        TinyASRPack(
            id: "vi",
            title: "Vietnamese",
            languageCodes: ["vi"],
            languageNames: ["Vietnamese"],
            modelSizeMB: 35.1
        ),
        TinyASRPack(
            id: "th-lo",
            title: "Thai, Lao",
            languageCodes: ["th", "lo"],
            languageNames: ["Thai", "Lao"],
            modelSizeMB: 35.1
        ),
        TinyASRPack(
            id: "ta-te-kn-ml",
            title: "Tamil, Telugu, Kannada, Malayalam",
            languageCodes: ["ta", "te", "kn", "ml"],
            languageNames: ["Tamil", "Telugu", "Kannada", "Malayalam"],
            modelSizeMB: 37.0
        ),
        TinyASRPack(
            id: "gu-bn-pa-si-or-as",
            title: "Gujarati, Bengali, Punjabi, Sinhala, Odia, Assamese",
            languageCodes: ["gu", "bn", "pa", "si", "or", "as"],
            languageNames: ["Gujarati", "Bengali", "Punjabi", "Sinhala", "Odia", "Assamese"],
            modelSizeMB: 36.5
        ),
        TinyASRPack(
            id: "bn",
            title: "Bengali (Dedicated)",
            languageCodes: ["bn"],
            languageNames: ["Bengali"],
            modelSizeMB: 34.2
        ),
        TinyASRPack(
            id: "fa",
            title: "Persian",
            languageCodes: ["fa"],
            languageNames: ["Persian"],
            modelSizeMB: 35.8
        ),
        TinyASRPack(
            id: "en-fa",
            title: "English, Persian",
            languageCodes: ["en", "fa"],
            languageNames: ["English", "Persian"],
            modelSizeMB: 30.1
        ),
        TinyASRPack(
            id: "he",
            title: "Hebrew",
            languageCodes: ["he"],
            languageNames: ["Hebrew"],
            modelSizeMB: 36.1
        ),
        TinyASRPack(
            id: "el",
            title: "Greek",
            languageCodes: ["el"],
            languageNames: ["Greek"],
            modelSizeMB: 34.2
        ),
        TinyASRPack(
            id: "hu-fi-et",
            title: "Hungarian, Finnish, Estonian",
            languageCodes: ["hu", "fi", "et"],
            languageNames: ["Hungarian", "Finnish", "Estonian"],
            modelSizeMB: 36.2
        ),
        TinyASRPack(
            id: "ro-sq",
            title: "Romanian, Albanian",
            languageCodes: ["ro", "sq"],
            languageNames: ["Romanian", "Albanian"],
            modelSizeMB: 35.1
        ),
        TinyASRPack(
            id: "lt-lv",
            title: "Lithuanian, Latvian",
            languageCodes: ["lt", "lv"],
            languageNames: ["Lithuanian", "Latvian"],
            modelSizeMB: 35.1
        ),
        TinyASRPack(
            id: "yue",
            title: "Cantonese",
            languageCodes: ["yue"],
            languageNames: ["Cantonese"],
            modelSizeMB: 37.9
        ),
        TinyASRPack(
            id: "uz",
            title: "Uzbek",
            languageCodes: ["uz-Latn", "uz-Latin-Russian", "uz-Cyrl"],
            languageNames: ["Uzbek (Latin)", "Uzbek (Mixed)", "Uzbek (Cyrillic)"],
            modelSizeMB: 34.2
        ),
        TinyASRPack(
            id: "kk-ky",
            title: "Kazakh, Kyrgyz",
            languageCodes: ["kk", "ky"],
            languageNames: ["Kazakh", "Kyrgyz"],
            modelSizeMB: 36.0
        ),
        TinyASRPack(
            id: "ka-hy",
            title: "Georgian, Armenian",
            languageCodes: ["ka", "hy"],
            languageNames: ["Georgian", "Armenian"],
            modelSizeMB: 35.1
        ),
        TinyASRPack(
            id: "ku",
            title: "Kurdish (Kurmanji & Sorani)",
            languageCodes: ["ku-Kurmanji", "ku-Sorani"],
            languageNames: ["Kurdish (Kurmanji)", "Kurdish (Sorani)"],
            modelSizeMB: 35.1
        ),
        TinyASRPack(
            id: "tt-ba",
            title: "Tatar, Bashkir",
            languageCodes: ["tt", "ba"],
            languageNames: ["Tatar", "Bashkir"],
            modelSizeMB: 36.0
        ),
        TinyASRPack(
            id: "be",
            title: "Belarusian",
            languageCodes: ["be"],
            languageNames: ["Belarusian"],
            modelSizeMB: 35.1
        ),
        TinyASRPack(
            id: "am",
            title: "Amharic",
            languageCodes: ["am"],
            languageNames: ["Amharic"],
            modelSizeMB: 35.0
        ),
        TinyASRPack(
            id: "my",
            title: "Burmese",
            languageCodes: ["my"],
            languageNames: ["Burmese"],
            modelSizeMB: 34.2
        ),
        TinyASRPack(
            id: "en-km",
            title: "Khmer",
            languageCodes: ["km"],
            languageNames: ["Khmer"],
            modelSizeMB: 30.1
        ),
        TinyASRPack(
            id: "mn",
            title: "Mongolian",
            languageCodes: ["mn"],
            languageNames: ["Mongolian"],
            modelSizeMB: 35.0
        ),
        TinyASRPack(
            id: "tg",
            title: "Tajik",
            languageCodes: ["tg"],
            languageNames: ["Tajik"],
            modelSizeMB: 35.0
        ),
        TinyASRPack(
            id: "tk",
            title: "Turkmen",
            languageCodes: ["tk"],
            languageNames: ["Turkmen"],
            modelSizeMB: 35.0
        ),
    ]

    static let defaultPack: TinyASRPack = pack(id: defaultPackID)!

    static func pack(id: String) -> TinyASRPack? {
        allPacks.first { $0.id == id }
    }

    /// All distinct language/script names covered across all 38 packs.
    static var allLanguageNames: [String] {
        var seen = Set<String>()
        var result: [String] = []
        for pack in allPacks {
            for name in pack.languageNames where seen.insert(name).inserted {
                result.append(name)
            }
        }
        return result.sorted()
    }

    /// Chooses the best default pack for the user's preferred locales, falling back to `en-ru-uk`.
    static func recommendedPack(for preferredLanguages: [String] = Locale.preferredLanguages) -> TinyASRPack {
        for raw in preferredLanguages {
            let normalized = raw.replacingOccurrences(of: "_", with: "-").lowercased()
            let base = normalized.split(separator: "-").first.map(String.init) ?? normalized
            if base == "nb" || base == "nn" || base == "no" {
                if let nordic = pack(id: "nl-sv-no-da-is-af") { return nordic }
            }
            if base == "yue" {
                if let yue = pack(id: "yue") { return yue }
            }
            if base == "bn" {
                if let bn = pack(id: "bn") { return bn }
            }
            if base == "fa" {
                if let fa = pack(id: "fa") { return fa }
            }
            if let match = allPacks.first(where: { pack in
                pack.languageCodes.contains { code in
                    let c = code.replacingOccurrences(of: "_", with: "-").lowercased()
                    return c == normalized || c.split(separator: "-").first.map(String.init) == base
                }
            }) {
                return match
            }
        }
        return defaultPack
    }
}

/// Persists the user's active TinyASR pack (and optional explicit language code within it)
/// in the App Group defaults so both the host app and `MuesliKeyboard` stay in sync.
enum TinyASRPreferences {
    static let selectedPackKey = "muesli.tinyasr.selectedPackID"
    static let languageOverridePrefix = "muesli.tinyasr.languageOverride."

    private static var store: UserDefaults {
        InKeyboardDictationPreferences.sharedDefaults ?? .standard
    }

    static func selectedPack(in defaults: UserDefaults? = nil) -> TinyASRPack {
        let resolvedDefaults = defaults ?? store
        if let savedID = resolvedDefaults.string(forKey: selectedPackKey),
           let pack = TinyASRPackCatalog.pack(id: savedID) {
            return pack
        }
        if defaults == nil,
           let fallbackID = UserDefaults.standard.string(forKey: selectedPackKey),
           let pack = TinyASRPackCatalog.pack(id: fallbackID) {
            return pack
        }
        return TinyASRPackCatalog.recommendedPack()
    }

    static func setSelectedPack(_ pack: TinyASRPack, in defaults: UserDefaults? = nil) {
        if let defaults {
            defaults.set(pack.id, forKey: selectedPackKey)
        } else {
            InKeyboardDictationPreferences.sharedDefaults?.set(pack.id, forKey: selectedPackKey)
            UserDefaults.standard.set(pack.id, forKey: selectedPackKey)
        }
    }

    /// Optional explicit language/script code for `pack` (nil means automatic via `tinylid`
    /// + locale preference).
    static func languageOverride(for pack: TinyASRPack, in defaults: UserDefaults? = nil) -> String? {
        let resolvedDefaults = defaults ?? store
        let key = languageOverridePrefix + pack.id
        let value = resolvedDefaults.string(forKey: key)
            ?? (defaults == nil ? UserDefaults.standard.string(forKey: key) : nil)
        guard let value, pack.languageCodes.contains(value) else { return nil }
        return value
    }

    static func setLanguageOverride(_ code: String?, for pack: TinyASRPack, in defaults: UserDefaults? = nil) {
        let key = languageOverridePrefix + pack.id
        let validCode = code.flatMap { pack.languageCodes.contains($0) ? $0 : nil }
        if let defaults {
            if let validCode { defaults.set(validCode, forKey: key) } else { defaults.removeObject(forKey: key) }
        } else {
            if let validCode {
                InKeyboardDictationPreferences.sharedDefaults?.set(validCode, forKey: key)
                UserDefaults.standard.set(validCode, forKey: key)
            } else {
                InKeyboardDictationPreferences.sharedDefaults?.removeObject(forKey: key)
                UserDefaults.standard.removeObject(forKey: key)
            }
        }
    }
}
