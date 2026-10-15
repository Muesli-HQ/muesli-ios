import Foundation
@preconcurrency import WhisperKit

actor WhisperKitTranscriptionRuntime {
    private static let completionMarkerName = ".muesli-download-complete"
    private static let requiredModelComponents = [
        "MelSpectrogram",
        "AudioEncoder",
        "TextDecoder",
    ]

    private var whisperKit: WhisperKit?
    private var loadedVariant: String?

    func load(
        variant: String,
        progress: (@Sendable (Double, String?) -> Void)? = nil
    ) async throws {
        if loadedVariant == variant, whisperKit != nil { return }

        try Self.prepareDownloadStorage()

        guard Self.isModelDownloaded(variant) else {
            throw WhisperKitRuntimeError.incompleteDownload
        }
        progress?(0.92, "Loading downloaded Whisper model...")
        let modelFolder = Self.modelDirectory(for: variant)

        try ModelSetupStorage.check(at: modelFolder, downloadBytes: 0,
                                    modelBytes: Self.estimatedDownloadBytes(for: variant))

        progress?(0.94, "Loading Whisper model...")
        #if DEBUG
        let validationLogging = Bundle.main.bundleIdentifier == "com.phequals7.muesli.ios.dev"
            && ProcessInfo.processInfo.arguments.contains("--muesli-validate-models")
        if validationLogging {
            Logging.shared.loggingCallback = { print("MUESLI_WHISPER \($0)") }
        }
        #else
        let validationLogging = false
        #endif
        let configuration = WhisperKitConfig(
            model: nil,
            modelFolder: modelFolder.path,
            computeOptions: ModelComputeOptions(
                audioEncoderCompute: .cpuAndNeuralEngine,
                textDecoderCompute: .cpuAndNeuralEngine
            ),
            logLevel: validationLogging ? .debug : .info
        )
        // This marker certifies downloaded files, not device optimization.
        // Keep completed assets on failure so retrying does not redownload them.
        // SuspendingClock stops while the app is suspended, so a load that straddles a backgrounding reports
        // the time it spent running. WhisperKit's own timings are wall-clock and can include the suspension.
        let loadStart = SuspendingClock.now
        let wallStart = Date()
        let prepared = try await WhisperKit(configuration)
        try Task.checkCancellation()
        whisperKit = prepared
        loadedVariant = variant
        Self.recordLoadTimings(
            variant: variant, kit: prepared,
            total: SuspendingClock.now - loadStart, wall: Date().timeIntervalSince(wallStart)
        )
        progress?(1, "Whisper model ready")
    }

    /// Specialization is the Neural Engine compile. It is slow when the system's cache for this model is cold
    /// (after a reboot, an OS update or a cache purge) and near zero when it is warm, so the diagnostics log
    /// shows which of the two a slow launch was.
    private static func recordLoadTimings(variant: String, kit: WhisperKit, total: Duration, wall: TimeInterval) {
        let timings = kit.currentTimings
        func seconds(_ value: Double) -> String { String(format: "%.2f", value) }
        KeyboardDiagnosticsLog.record("whisper.loaded", [
            "variant": variant,
            "total_s": seconds(Double(total.components.seconds) + Double(total.components.attoseconds) / 1e18),
            "wall_s": seconds(wall),
            "encoder_load_s": seconds(timings.encoderLoadTime),
            "encoder_specialization_s": seconds(timings.encoderSpecializationTime),
            "decoder_load_s": seconds(timings.decoderLoadTime),
            "decoder_specialization_s": seconds(timings.decoderSpecializationTime),
        ])
    }

    func transcribe(audioURL: URL) async throws -> String {
        guard let whisperKit else {
            throw WhisperKitRuntimeError.notLoaded
        }
        try Task.checkCancellation()
        let results = try await whisperKit.transcribe(
            audioPath: audioURL.path,
            decodeOptions: Self.decodingOptions(isMultilingual: whisperKit.modelVariant.isMultilingual)
        )
        try Task.checkCancellation()
        return results
            .map(\.text)
            .joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// WhisperKit's defaults turn language detection off (it follows
    /// `!usePrefillPrompt`) and then decode as English, so German speech came
    /// back as English text (issue #32). Multilingual models detect the spoken
    /// language; English-only models keep the default.
    static func decodingOptions(isMultilingual: Bool) -> DecodingOptions? {
        isMultilingual ? DecodingOptions(task: .transcribe, detectLanguage: true) : nil
    }

    func unload() async {
        await whisperKit?.unloadModels()
        whisperKit = nil
        loadedVariant = nil
    }

    static func isModelDownloaded(_ variant: String) -> Bool {
        isModelDownloaded(at: modelDirectory(for: variant))
    }

    static func isModelDownloaded(at directory: URL) -> Bool {
        let marker = directory.appendingPathComponent(completionMarkerName)
        guard FileManager.default.fileExists(atPath: marker.path) else { return false }
        return requiredModelComponents.allSatisfy { modelComponentExists(named: $0, in: directory) }
    }

    static func modelDirectory(for variant: String) -> URL {
        let fullName = variant.hasPrefix("openai_whisper-")
            ? variant
            : "openai_whisper-\(variant)"
        return FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("huggingface", isDirectory: true)
            .appendingPathComponent("models", isDirectory: true)
            .appendingPathComponent("argmaxinc", isDirectory: true)
            .appendingPathComponent("whisperkit-coreml", isDirectory: true)
            .appendingPathComponent(fullName, isDirectory: true)
    }

    static func markDownloadComplete(at directory: URL) throws {
        guard requiredModelComponents.allSatisfy({ modelComponentExists(named: $0, in: directory) }) else {
            throw WhisperKitRuntimeError.incompleteDownload
        }
        try Data().write(
            to: directory.appendingPathComponent(completionMarkerName),
            options: .atomic
        )
    }

    private static func prepareDownloadStorage() throws {
        try FileManager.default.createDirectory(
            at: downloadStorageDirectory,
            withIntermediateDirectories: true
        )
        try excludeDownloadStorageFromBackup()
    }

    private static var downloadStorageDirectory: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("huggingface", isDirectory: true)
    }

    private static func excludeDownloadStorageFromBackup() throws {
        var directory = downloadStorageDirectory
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try directory.setResourceValues(values)
    }

    static func estimatedDownloadBytes(for variant: String) -> Int64 {
        switch variant {
        case "tiny.en": 153_000_000
        case "small.en": 500_000_000
        case "medium.en": 1_550_000_000
        case "large-v3-v20240930_626MB": 626_000_000
        default: 250_000_000
        }
    }

    private static func modelComponentExists(named name: String, in directory: URL) -> Bool {
        let compiled = directory.appendingPathComponent("\(name).mlmodelc", isDirectory: true)
        if directoryContainsNonemptyFile(compiled) {
            return true
        }

        let packagedModel = directory
            .appendingPathComponent("\(name).mlpackage", isDirectory: true)
            .appendingPathComponent("Data/com.apple.CoreML/model.mlmodel")
        guard let values = try? packagedModel.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]) else {
            return false
        }
        return values.isRegularFile == true && (values.fileSize ?? 0) > 0
    }

    private static func directoryContainsNonemptyFile(_ directory: URL) -> Bool {
        guard let enumerator = FileManager.default.enumerator(
            at: directory,
            includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey],
            options: [.skipsHiddenFiles]
        ) else {
            return false
        }

        for case let fileURL as URL in enumerator {
            guard let values = try? fileURL.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]) else {
                continue
            }
            if values.isRegularFile == true, (values.fileSize ?? 0) > 0 {
                return true
            }
        }
        return false
    }

}

private enum WhisperKitRuntimeError: LocalizedError {
    case notLoaded
    case incompleteDownload

    var errorDescription: String? {
        switch self {
        case .notLoaded:
            "WhisperKit model is not loaded."
        case .incompleteDownload:
            "The WhisperKit model download is incomplete."
        }
    }
}
