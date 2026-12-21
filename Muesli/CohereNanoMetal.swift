import CohereMetal
import Foundation
import Observation

// Cohere Transcribe 2 Nano on the macOS Metal 4 engine (`Packages/MuesliMetal`).
//
// iOS refuses GPU work in the background, so the Metal engine only runs while
// Muesli is active. Nano keeps its MLX files for background transcription on
// the CPU, and the Metal weights download next to them.

extension CleanupModelRelease {
    /// Nano's weights for the Metal engine: 8-bit encoder, 4-bit decoder. The
    /// revision macOS ships.
    static let cohereNanoMetal = CleanupModelRelease(
        name: "Cohere Transcribe 2 Nano (Metal)",
        repo: "Muesli-HQ/cohere-transcribe-2.0-nano-metal-q8q4",
        revision: "042544cad3afbb6f2a87b1b892d0ca0bb5d420c8",
        files: [
            File(path: "index.json", size: 93_690, sha256: "de8e0889760a76b8f28f29ce78341ef1bde7f123b2ca338f1ef4935d7de87bb3"),
            File(path: "vocab.json", size: 170_589, sha256: "71fdbd5e26b07d5310d59ab46e3dda6e2bc9f143e9ed21a4c47b14ab1604517e"),
            File(path: "alignment.json", size: 599_106, sha256: "8d9588869cf05c4244e33fd797fafb38677d30ff9fc18f27f50a805d228551f3"),
            File(path: "weights.bin", size: 484_884_480, sha256: "c32f944353bd0b442c26bc0d7d7488d3707e336854e6038283236fb64047bd91"),
        ],
        root: FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("FluidAudio", isDirectory: true)
            .appendingPathComponent("Models", isDirectory: true)
            .appendingPathComponent("Cohere", isDirectory: true)
    )
}

extension CleanupModelDownloader {
    static let cohereNanoMetalSessionIdentifier =
        "\(Bundle.main.bundleIdentifier ?? "com.phequals7.muesli.ios").cohere-metal-downloads"
    static let cohereNanoMetal = CleanupModelDownloader(
        release: .cohereNanoMetal, sessionIdentifier: cohereNanoMetalSessionIdentifier)
}

/// Downloads Nano's Metal weights once Nano is in use, on phones that can run
/// the Metal engine. There's no separate setting: the files come and go with
/// Nano, and Nano uses MLX until they're ready.
@MainActor @Observable
final class CohereMetalModelStore {
    static let shared = CohereMetalModelStore()

    private(set) var isDownloading = false
    private let downloader = CleanupModelDownloader.cohereNanoMetal
    /// Whether the device check that runs before a download is in progress.
    private var isCheckingDevice = false
    /// Changes when Nano is removed, so a device check that finishes later
    /// can't start a download for it.
    private var removals = 0

    private init() {
        downloader.onEvent = { event in
            Task { @MainActor in CohereMetalModelStore.shared.apply(event) }
        }
        downloader.reportCurrentState()
    }

    nonisolated static var directory: URL { CleanupModelFiles.directory(for: .cohereNanoMetal) }
    nonisolated static var isReady: Bool { CleanupModelFiles.isInstalled(.cohereNanoMetal) }

    /// Starts the download if this phone can run the engine and the files
    /// aren't there yet. Safe to call often.
    func downloadIfNeeded() {
        guard !isCheckingDevice, !isDownloading, !Self.isReady else { return }
        isCheckingDevice = true
        let removalsAtStart = removals
        Task {
            let canRun = await CohereNanoMetalSupport.deviceCanRun()
            guard removals == removalsAtStart else { return }
            isCheckingDevice = false
            guard canRun, !isDownloading, !Self.isReady else { return }
            isDownloading = true
            downloader.start()
        }
    }

    /// Called when Nano is removed.
    func remove() {
        removals += 1
        isCheckingDevice = false
        downloader.cancel(removingInstalledFiles: true)
        CleanupModelFiles.removeAll(for: .cohereNanoMetal)
        isDownloading = false
    }

    private func apply(_ event: CleanupModelDownloader.Event) {
        switch event {
        case .progress, .verifying:
            isDownloading = true
        case .installed, .cancelled:
            isDownloading = false
        case .failed:
            // Tried again the next time Nano loads.
            isDownloading = false
            KeyboardDiagnosticsLog.record("cohere.metal", ["outcome": "download_failed"])
        }
    }
}

/// Nano on the Metal engine. Used for one chunk at a time, so a file can move
/// to MLX on the CPU part way through if Muesli leaves the foreground.
@available(iOS 26, *)
final class CohereNanoMetalEngine: @unchecked Sendable {
    private let engine: CohereMetal.Engine

    init(directory: URL) throws {
        engine = try CohereMetal.Engine(folder: directory)
    }

    /// Runs the model once on silence and compiles the word-timing kernels,
    /// so the first real transcription doesn't pay for either. Submits GPU
    /// work: call only while GPU work is allowed.
    func warm() throws {
        try engine.keepWarm()
        _ = try? engine.align([Float](repeating: 0.01, count: 1_600), text: "a", language: "en")
    }

    /// Transcribes one chunk of at most `CohereNanoMetalSupport.maxChunkSamples`. Word times are
    /// relative to the whole file. Throws when iOS refuses the GPU work.
    func transcribe(
        _ samples: ArraySlice<Float>,
        startSample: Int,
        language: CohereTranscribeLanguage,
        mode: CohereTranscribeMode,
        wordTiming: Bool
    ) throws -> (text: String, tokens: [TimedTranscriptToken]?) {
        let metalMode: CohereMetal.Engine.Mode = mode == .verbatim ? .verbatim : .clean
        let code = language == .chineseTraditional ? "zh" : language.rawValue
        let audio = Array(samples)
        // The engine's word timing doesn't support Chinese or Japanese yet.
        guard wordTiming, code != "zh", code != "ja" else {
            let (text, _) = try engine.transcribe(audio, mode: metalMode, language: code)
            return (CohereTranscribeUtils.cleanTranscript(text, mode: mode), nil)
        }
        let timed = try engine.transcribe(audio, mode: metalMode, language: code, timestamps: true)
        let text = CohereTranscribeUtils.cleanTranscript(timed.text, mode: mode)
        let words = timed.words.map { (text: $0.text, start: $0.start, end: $0.end) }
        return (text, CohereNanoMetalSupport.timedTokens(words, text: text, startSample: startSample))
    }
}

/// Whether Nano can use the Metal engine on this phone.
enum CohereNanoMetalSupport {
    /// Longest chunk the engine reads in one pass: its 35 s window less the
    /// 5 s overlap it keeps when it splits longer audio itself.
    static let maxChunkSamples = 30 * 16_000

    /// Whether this phone compiles the engine's Metal 4 kernels. Checked once
    /// per iOS version, before downloading anything.
    static func deviceCanRun() async -> Bool {
        #if targetEnvironment(simulator) || !arch(arm64)
        return false
        #else
        guard #available(iOS 26, *) else { return false }
        let key = "muesli.cohereMetal.kernelsCompile." + ProcessInfo.processInfo.operatingSystemVersionString
        if let known = UserDefaults.standard.object(forKey: key) as? Bool { return known }
        let compiles = await Task.detached(priority: .utility) { (try? CohereMetal.GPU()) != nil }.value
        UserDefaults.standard.set(compiles, forKey: key)
        return compiles
        #endif
    }

    /// One chunk's word times, moved from the chunk's start to the file's,
    /// in the form MLX produces. Nil unless they match `text` word for word,
    /// so a joined transcript never pairs words with the wrong times.
    static func timedTokens(
        _ words: [(text: String, start: Double, end: Double)],
        text: String,
        startSample: Int
    ) -> [TimedTranscriptToken]? {
        let offset = Double(startSample) / 16_000
        let tokens = words.map {
            TimedTranscriptToken(token: " " + $0.text, startTime: offset + $0.start,
                                 endTime: offset + max($0.end, $0.start), confidence: 1)
        }
        let wordCount = text.split(whereSeparator: \.isWhitespace).count
        return !tokens.isEmpty && tokens.count == wordCount ? tokens : nil
    }

    /// Whether Nano should use the Metal engine at all. `MUESLI_COHERE_RUNTIME=mlx`
    /// keeps it on MLX, for measuring. Same switch as macOS.
    static var isEnabled: Bool {
        ProcessInfo.processInfo.environment["MUESLI_COHERE_RUNTIME"]?.lowercased() != "mlx"
    }
}
