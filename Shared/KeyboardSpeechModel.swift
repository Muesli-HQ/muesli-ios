import Foundation

/// Contract between the app and the keyboard for running a Parakeet model
/// inside the keyboard extension.
///
/// The keyboard cannot read the app's private model folder. The app clones
/// every downloaded model the keyboard can run into the App Group
/// (`KeyboardModels/<id>`) and lists them in `keyboard-models.json`. APFS
/// clones share blocks, so this costs no extra disk until either copy changes.
/// The keyboard loads whichever model is selected in the keyboard model
/// catalog, so a model picked in the keyboard switches at once, without the
/// app. The keyboard reports its memory limit and whether its copy is loaded.
enum KeyboardSpeechModel {
    /// The keyboard's memory limit must be at least this for Core ML models.
    /// iOS 26 gives keyboards about 177 MB on recent iPhones. A loaded Parakeet
    /// model plus recording has been measured at about 91 MB in another keyboard
    /// (Hex PR #2390), and this adds headroom for Muesli's UI and WebKit.
    static let requiredMemoryLimitBytes: UInt64 = 131 * 1_024 * 1_024
    /// TinyASR keeps INT4 weights packed on the CPU with zero Core ML / ANE
    /// compiler overhead and a bounded ~2–3 MiB audio window.
    static let requiredTinyASRMemoryLimitBytes: UInt64 = 96 * 1_024 * 1_024
    /// Free memory the keyboard needs right before loading or transcribing.
    static let requiredAvailableBytes: UInt64 = 60 * 1_024 * 1_024
    static let requiredTinyASRAvailableBytes: UInt64 = 48 * 1_024 * 1_024
    /// Longest recording a keyboard model transcribes. Longer ones use Apple
    /// Speech's transcript, which reads audio as it arrives.
    static let maximumDurationSeconds: Double = 180
    /// Models whose encoder runs on the CPU (Redux, Phonon) hold far more in
    /// the keyboard's own memory than Neural Engine models, so they stop
    /// sooner, as Hex's keyboard does for all its models.
    static let maximumCPUModelDurationSeconds: Double = 90
    /// Free memory a transcription needs beyond the audio itself. Hex measured
    /// a Parakeet transcription in a keyboard rising 9-16 MB.
    static let transcriptionHeadroomBytes: UInt64 = 24 * 1_024 * 1_024
    static let tinyASRTranscriptionHeadroomBytes: UInt64 = 12 * 1_024 * 1_024
    /// What FluidAudio holds per second of audio while transcribing (Hex
    /// measured 0.42 MB; rounded up).
    static let transcriptionBytesPerSecond: UInt64 = 512 * 1_024
    /// TinyASR drains audio behind a sliding window (~2–3 MiB), so per-second
    /// growth is only raw 16 kHz Int16 PCM (~32 KB/s) when buffered.
    static let tinyASRTranscriptionBytesPerSecond: UInt64 = 32 * 1_024

    static func maximumDurationSeconds(for version: Version) -> Double {
        switch version {
        case .redux, .phonon: maximumCPUModelDurationSeconds
        default: maximumDurationSeconds
        }
    }

    static func requiredMemoryLimitBytes(for version: Version) -> UInt64 {
        switch version {
        case .tinyASR: requiredTinyASRMemoryLimitBytes
        default: requiredMemoryLimitBytes
        }
    }

    static func requiredAvailableBytes(for version: Version) -> UInt64 {
        switch version {
        case .tinyASR: requiredTinyASRAvailableBytes
        default: requiredAvailableBytes
        }
    }

    /// Free memory needed to transcribe this much audio without iOS ending
    /// the keyboard.
    static func requiredBytesToTranscribe(seconds: Double, version: Version = .v3) -> UInt64 {
        let headroom = version == .tinyASR ? tinyASRTranscriptionHeadroomBytes : transcriptionHeadroomBytes
        let perSecond = version == .tinyASR ? tinyASRTranscriptionBytesPerSecond : transcriptionBytesPerSecond
        return headroom + UInt64((max(seconds, 0) * Double(perSecond)).rounded(.up))
    }

    static let catalogFileName = "keyboard-models.json"
    static let memoryLimitKey = "muesli.keyboard.memoryLimitBytes"
    static let unsupportedModelsKey = "muesli.keyboard.unsupportedModels.v2"
    /// Model ID -> fingerprint for each load in progress, one per model.
    static let loadingModelsKey = "muesli.keyboard.loadingModels.v2"

    /// Model families the keyboard loads. All use the ANE/CPU, never the GPU.
    enum Version: String, Codable, Sendable {
        case tdtCtc110m
        case v3
        /// Its encoder runs on the CPU only, as in the app (no 2-bit ANE path).
        case redux
        /// Phonon 2.5: a v3-family model; encoder on the CPU, as in the app.
        case phonon
        case unified
        /// Nemotron 3.5 streaming multilingual.
        case nemotron
        /// Parakeet Realtime (EOU) with 320 ms chunks.
        case eou320
        /// A WhisperKit model; its tokenizer is shared in the same folder.
        case whisper
        /// TinyASR INT4 CPU SIMD model pack (`.tzf` + Silero VAD + optional TinyLID/TinyPar).
        case tinyASR
    }

    struct Manifest: Codable, Equatable, Sendable {
        var modelID: String
        var displayName: String
        var engineIdentifier: String
        var version: Version
        /// Identifies the app's verified download, so a re-download is re-shared.
        var sourceFingerprint: String
        /// For `.tinyASR`, identifies the active regional pack (e.g. `"en-ru-uk"`).
        var tinyASRPackID: String? = nil
    }

    static var containerURL: URL? {
        FileManager.default.containerURL(
            forSecurityApplicationGroupIdentifier: MuesliAppConstants.appGroupIdentifier
        )
    }

    static func rootDirectory(in container: URL? = containerURL) -> URL? {
        container?.appendingPathComponent("KeyboardModels", isDirectory: true)
    }

    static func modelDirectory(for modelID: String, in container: URL? = containerURL) -> URL? {
        rootDirectory(in: container)?.appendingPathComponent(modelID, isDirectory: true)
    }

    /// Every model shared with the keyboard.
    struct Catalog: Codable, Equatable, Sendable {
        var models: [Manifest]
    }

    static func readCatalog(in container: URL? = containerURL) -> Catalog? {
        guard let url = rootDirectory(in: container)?.appendingPathComponent(catalogFileName),
              let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(Catalog.self, from: data)
    }

    /// The shared copy of `modelID`, if the keyboard can run it.
    static func readManifest(for modelID: String?, in container: URL? = containerURL) -> Manifest? {
        guard let modelID else { return nil }
        return readCatalog(in: container)?.models.first { $0.modelID == modelID }
    }

    // MARK: - Keyboard reports

    static func reportedMemoryLimit(in defaults: UserDefaults? = InKeyboardDictationPreferences.sharedDefaults) -> UInt64? {
        guard let value = defaults?.object(forKey: memoryLimitKey) as? NSNumber else { return nil }
        return value.uint64Value
    }

    static func recordMemoryLimit(_ bytes: UInt64, in defaults: UserDefaults? = InKeyboardDictationPreferences.sharedDefaults) {
        defaults?.set(NSNumber(value: bytes), forKey: memoryLimitKey)
    }

    // MARK: - Crash guard

    /// Unfinished loads in a row before a model counts as one the keyboard
    /// can't run. One isn't enough: iOS also ends a keyboard that was simply
    /// closed while a long first load was running.
    static let unfinishedLoadLimit = 2

    /// Marks a load as started. If iOS ends the keyboard before `endLoad`,
    /// the marker remains and the next `beginLoad` of the same download counts
    /// it. Kept per model, so loading another model never erases this record.
    static func beginLoad(
        _ manifest: Manifest,
        in defaults: UserDefaults? = InKeyboardDictationPreferences.sharedDefaults
    ) {
        let attempts = unfinishedLoads(manifest: manifest, in: defaults) + 1
        var loading = defaults?.dictionary(forKey: loadingModelsKey) as? [String: String] ?? [:]
        loading[manifest.modelID] = "\(manifest.sourceFingerprint)#\(attempts)"
        defaults?.set(loading, forKey: loadingModelsKey)
    }

    /// The load finished, failed, or was cancelled on purpose (memory warning,
    /// model switch). None of those is a crash.
    static func endLoad(
        _ manifest: Manifest,
        in defaults: UserDefaults? = InKeyboardDictationPreferences.sharedDefaults
    ) {
        var loading = defaults?.dictionary(forKey: loadingModelsKey) as? [String: String] ?? [:]
        guard loading.removeValue(forKey: manifest.modelID) != nil else { return }
        defaults?.set(loading, forKey: loadingModelsKey)
    }

    /// How many loads of this exact download in a row started and never
    /// finished, because iOS ended the keyboard during them.
    static func unfinishedLoads(
        manifest: Manifest,
        in defaults: UserDefaults? = InKeyboardDictationPreferences.sharedDefaults
    ) -> Int {
        let loading = defaults?.dictionary(forKey: loadingModelsKey) as? [String: String] ?? [:]
        guard let record = loading[manifest.modelID] else { return 0 }
        let parts = record.split(separator: "#", omittingEmptySubsequences: false)
        guard parts.count > 1, let count = Int(parts.last!) else {
            return record == manifest.sourceFingerprint ? 1 : 0
        }
        return parts.dropLast().joined(separator: "#") == manifest.sourceFingerprint ? count : 0
    }

    /// True when the keyboard started loading this exact download and never
    /// finished.
    static func previousLoadDidNotFinish(
        manifest: Manifest,
        in defaults: UserDefaults? = InKeyboardDictationPreferences.sharedDefaults
    ) -> Bool {
        unfinishedLoads(manifest: manifest, in: defaults) > 0
    }

    /// True once loads of this download were cut short `unfinishedLoadLimit`
    /// times in a row: most likely the model ends the keyboard.
    static func keepsEndingTheKeyboard(
        manifest: Manifest,
        in defaults: UserDefaults? = InKeyboardDictationPreferences.sharedDefaults
    ) -> Bool {
        unfinishedLoads(manifest: manifest, in: defaults) >= unfinishedLoadLimit
    }

    // MARK: - What the keyboard can run

    /// Records that this download can't run in the keyboard (its load failed
    /// or ended the keyboard), so the keyboard's model menu hides it. A new
    /// download of the model is tried again.
    static func markUnsupported(
        _ manifest: Manifest,
        in defaults: UserDefaults? = InKeyboardDictationPreferences.sharedDefaults
    ) {
        var unsupported = defaults?.dictionary(forKey: unsupportedModelsKey) as? [String: String] ?? [:]
        unsupported[manifest.modelID] = manifest.sourceFingerprint
        defaults?.set(unsupported, forKey: unsupportedModelsKey)
    }

    /// True once this download failed to load or ended the keyboard.
    static func isUnsupported(
        _ manifest: Manifest,
        in defaults: UserDefaults? = InKeyboardDictationPreferences.sharedDefaults
    ) -> Bool {
        let unsupported = defaults?.dictionary(forKey: unsupportedModelsKey) as? [String: String] ?? [:]
        return unsupported[manifest.modelID] == manifest.sourceFingerprint
    }

    /// Model IDs the keyboard can transcribe with itself: shared by the app,
    /// not known to fail, and only when the keyboard's memory limit allows that
    /// model family. Apple Speech isn't included; it always runs.
    static func runnableModelIDs(
        in container: URL? = containerURL,
        defaults: UserDefaults? = InKeyboardDictationPreferences.sharedDefaults
    ) -> Set<String> {
        let limit = reportedMemoryLimit(in: defaults)
        let unsupported = defaults?.dictionary(forKey: unsupportedModelsKey) as? [String: String] ?? [:]
        let models = readCatalog(in: container)?.models ?? []
        return Set(models.filter { manifest in
            if let limit, !canHoldModel(memoryLimit: limit, version: manifest.version) {
                return false
            }
            return unsupported[manifest.modelID] != manifest.sourceFingerprint
        }.map(\.modelID))
    }

    static func canHoldModel(memoryLimit: UInt64?, version: Version = .v3) -> Bool {
        guard let memoryLimit else { return false }
        return memoryLimit >= requiredMemoryLimitBytes(for: version)
    }
}
