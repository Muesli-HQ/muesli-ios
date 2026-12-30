import CryptoKit
import Foundation
import TinyASR
import XCTest
import zlib
#if canImport(MuesliDev)
@testable import MuesliDev
private typealias AppTinyASRPackCatalog = MuesliDev.TinyASRPackCatalog
#else
@testable import Muesli
private typealias AppTinyASRPackCatalog = Muesli.TinyASRPackCatalog
#endif

final class TinyASRTests: XCTestCase {
    func testLibraryLinksAndReportsVersion10() {
        XCTAssertEqual(TinyASRRuntime.libraryVersion, 10)
    }

    func testCatalogCoversAll38PacksWithUniqueIDsAndExpectedFiles() {
        let packs = TinyASRPackCatalog.allPacks
        XCTAssertEqual(packs.count, 38)
        XCTAssertEqual(Set(packs.map(\.id)).count, 38)
        XCTAssertGreaterThanOrEqual(TinyASRPackCatalog.allLanguageNames.count, 70)
        for pack in packs {
            XCTAssertFalse(pack.title.isEmpty, pack.id)
            XCTAssertFalse(pack.languageCodes.isEmpty, pack.id)
            XCTAssertFalse(pack.languageNames.isEmpty, pack.id)
            XCTAssertTrue(pack.compressedFiles.contains("\(pack.id).tzf.gz"))
            XCTAssertTrue(pack.compressedFiles.contains(TinyASRPackCatalog.vadCompressedFileName))
            XCTAssertTrue(pack.compressedFiles.contains(TinyASRPackCatalog.lidCompressedFileName))
            XCTAssertTrue(pack.compressedFiles.contains(TinyASRPackCatalog.paraCompressedFileName))
            XCTAssertTrue(pack.installedFiles.contains("\(pack.id).tzf"))
            XCTAssertTrue(pack.installedFiles.contains(TinyASRPackCatalog.vadFileName))
            XCTAssertTrue(pack.installedFiles.contains(TinyASRPackCatalog.lidFileName))
            XCTAssertTrue(pack.installedFiles.contains(TinyASRPackCatalog.paraFileName))
        }
    }

    func testRecommendedPackMatchesPreferredLocales() {
        XCTAssertEqual(TinyASRPackCatalog.recommendedPack(for: ["en-US"]).id, "en-ru-uk")
        XCTAssertEqual(TinyASRPackCatalog.recommendedPack(for: ["hi-IN", "en-US"]).id, "hi-mr-ur")
        XCTAssertEqual(TinyASRPackCatalog.recommendedPack(for: ["ta-IN"]).id, "ta-te-kn-ml")
        XCTAssertEqual(TinyASRPackCatalog.recommendedPack(for: ["es-ES"]).id, "en-es-it-pt")
        XCTAssertEqual(TinyASRPackCatalog.recommendedPack(for: ["de-DE"]).id, "fr-de")
        XCTAssertEqual(TinyASRPackCatalog.recommendedPack(for: ["ja-JP"]).id, "ja")
        XCTAssertEqual(TinyASRPackCatalog.recommendedPack(for: ["nb-NO"]).id, "nl-sv-no-da-is-af")
        XCTAssertEqual(TinyASRPackCatalog.recommendedPack(for: ["yue-Hant-HK"]).id, "yue")
        XCTAssertEqual(TinyASRPackCatalog.recommendedPack(for: ["xx-ZZ"]).id, TinyASRPackCatalog.defaultPackID)
    }

    func testPackSearchMatchesLanguageNameCodeAndID() {
        let dravidian = try! XCTUnwrap(TinyASRPackCatalog.pack(id: "ta-te-kn-ml"))
        XCTAssertTrue(dravidian.matches(query: "Tamil"))
        XCTAssertTrue(dravidian.matches(query: "malayalam"))
        XCTAssertTrue(dravidian.matches(query: "kn"))
        XCTAssertTrue(dravidian.matches(query: "ta-te"))
        XCTAssertFalse(dravidian.matches(query: "Japanese"))
    }

    func testPreferencesPersistPackAndLanguageOverride() throws {
        let suite = "tinyasr-prefs-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let pack = try XCTUnwrap(TinyASRPackCatalog.pack(id: "hi-mr-ur"))
        TinyASRPreferences.setSelectedPack(pack, in: defaults)
        XCTAssertEqual(TinyASRPreferences.selectedPack(in: defaults).id, "hi-mr-ur")

        XCTAssertNil(TinyASRPreferences.languageOverride(for: pack, in: defaults))
        TinyASRPreferences.setLanguageOverride("hi-Deva", for: pack, in: defaults)
        XCTAssertEqual(TinyASRPreferences.languageOverride(for: pack, in: defaults), "hi-Deva")

        // Invalid language codes for a pack are ignored.
        TinyASRPreferences.setLanguageOverride("ja", for: pack, in: defaults)
        XCTAssertNil(TinyASRPreferences.languageOverride(for: pack, in: defaults))
    }

    func testModelDownloadSpecForTinyASRTargetsSelectedPackAndPinnedRevision() throws {
        let pack = try XCTUnwrap(AppTinyASRPackCatalog.pack(id: "fr-de"))
        let spec = try XCTUnwrap(ModelDownloadSpec(model: .tinyASR, tinyASRPack: pack))
        XCTAssertEqual(spec.remotePath, "TelegramMessenger/TinyASR")
        XCTAssertEqual(spec.subPath, "models")
        XCTAssertEqual(spec.revision, TinyASRPackCatalog.revision)
        XCTAssertTrue(spec.requiredModels.isEmpty)
        XCTAssertTrue(spec.shouldDownloadFile("models/fr-de.tzf.gz"))
        XCTAssertTrue(spec.shouldDownloadFile("models/silero_vad.onnx.gz"))
        XCTAssertTrue(spec.shouldDownloadFile("models/tinylid.bin.gz"))
        XCTAssertTrue(spec.shouldDownloadFile("models/tinypar.tpar.gz"))
        XCTAssertFalse(spec.shouldDownloadFile("models/en-ru-uk.tzf.gz"))
        XCTAssertEqual(spec.localPath(forRemotePath: "models/fr-de.tzf.gz"), "fr-de.tzf.gz")
    }

    func testUnpackTinyASRArtifactsValidatesGzipAndRewritesVerifiedManifest() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("tinyasr-unpack-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let pack = try XCTUnwrap(AppTinyASRPackCatalog.pack(id: "ko"))
        let spec = try XCTUnwrap(ModelDownloadSpec(model: .tinyASR, tinyASRPack: pack, repoRootOverride: tempDir))
        let rawPayloads: [(String, Data)] = [
            ("ko.tzf", Data("TZF-MOCK-MODEL-PAYLOAD-1234567890".utf8)),
            ("silero_vad.onnx", Data("ONNX-MOCK-VAD-PAYLOAD".utf8)),
            ("tinylid.bin", Data("TLID-MOCK-LID-PAYLOAD".utf8)),
            ("tinypar.tpar", Data("TPAR-MOCK-PARA-PAYLOAD".utf8)),
        ]

        var compressedFiles: [ModelDownloadFile] = []
        for (plainName, plainData) in rawPayloads {
            let gzName = plainName + ".gz"
            let gzData = try gzipCompress(plainData)
            let gzURL = tempDir.appendingPathComponent(gzName)
            try gzData.write(to: gzURL)
            compressedFiles.append(ModelDownloadFile(
                remotePath: "models/\(gzName)",
                localPath: gzName,
                remoteURL: URL(string: "https://huggingface.co/TelegramMessenger/TinyASR/resolve/\(TinyASRPackCatalog.revision)/models/\(gzName)")!,
                size: Int64(gzData.count),
                model: .tinyASR,
                sha256: sha256Hex(gzData)
            ))
        }

        let downloadManifest = ModelDownloadManifest(
            source: .huggingFace,
            version: TinyASRPackCatalog.revision,
            files: compressedFiles
        )
        try ModelDownloadManifest.validateCoverage(downloadManifest.files, spec: spec)

        // Call the production installer helper directly.
        let installedManifest = try ModelBackgroundDownloadService.unpackTinyASRArtifacts(
            manifest: downloadManifest,
            spec: spec
        )

        // Before the receipt is written, TinyASR must NOT report as downloaded.
        XCTAssertFalse(ModelBackgroundDownloadService.isModelDownloaded(spec: spec))

        for (plainName, plainData) in rawPayloads {
            XCTAssertFalse(FileManager.default.fileExists(atPath: tempDir.appendingPathComponent(plainName + ".gz").path))
            let unpackedURL = tempDir.appendingPathComponent(plainName)
            XCTAssertEqual(try Data(contentsOf: unpackedURL), plainData)
            let record = try XCTUnwrap(installedManifest.files.first { $0.localPath == plainName })
            XCTAssertEqual(record.size, Int64(plainData.count))
            XCTAssertEqual(record.sha256, sha256Hex(plainData))
        }

        // Interrupted-install recovery: calling unpack again when .gz files are already gone still succeeds.
        let recoveredManifest = try ModelBackgroundDownloadService.unpackTinyASRArtifacts(
            manifest: downloadManifest,
            spec: spec
        )
        XCTAssertEqual(recoveredManifest.files.count, rawPayloads.count)

        // Writing the receipt makes TinyASR report as downloaded.
        try JSONEncoder().encode(installedManifest)
            .write(to: tempDir.appendingPathComponent(".muesli-verified-manifest.json"), options: .atomic)
        XCTAssertTrue(ModelBackgroundDownloadService.isModelDownloaded(spec: spec))
    }

    func testSpokenLanguageKeysKeepKurdishVariantsDistinctWhileGroupingScripts() {
        let kurdish = TinyASRRuntime.distinctSpokenLanguageKeys(in: ["ku-Kurmanji", "ku-Sorani"])
        XCTAssertEqual(kurdish, ["ku-kurmanji", "ku-sorani"])

        let chinese = TinyASRRuntime.distinctSpokenLanguageKeys(in: ["zh-Hans", "zh-Hant"])
        XCTAssertEqual(chinese, ["zh"])

        let arabic = TinyASRRuntime.distinctSpokenLanguageKeys(in: ["ar", "ar-EG", "ar-Gulf"])
        XCTAssertEqual(arabic, ["ar"])

        let hindiPack = TinyASRRuntime.distinctSpokenLanguageKeys(in: ["hi", "hi-Deva", "mr", "mr-Deva", "ur"])
        XCTAssertEqual(hindiPack, ["hi", "mr", "ur"])
    }

    func testPreferredLanguagePreservesScriptAndDialectSubtags() {
        XCTAssertEqual(
            TinyASRRuntime.preferredLanguage(from: ["zh-Hans", "zh-Hant"], preferredLocales: ["zh-Hant-TW"]),
            "zh-Hant"
        )
        XCTAssertEqual(
            TinyASRRuntime.preferredLanguage(from: ["zh-Hans", "zh-Hant"], preferredLocales: ["zh-Hans-CN"]),
            "zh-Hans"
        )
        XCTAssertEqual(
            TinyASRRuntime.preferredLanguage(from: ["bg", "sr", "sr_latn", "hr"], preferredLocales: ["sr-Latn-RS"]),
            "sr_latn"
        )
        XCTAssertEqual(
            TinyASRRuntime.preferredLanguage(from: ["uz-Latn", "uz-Latin-Russian", "uz-Cyrl"], preferredLocales: ["uz-Cyrl-UZ"]),
            "uz-Cyrl"
        )
        XCTAssertEqual(
            TinyASRRuntime.preferredLanguage(from: ["ku-Kurmanji", "ku-Sorani"], preferredLocales: ["ckb-IQ"]),
            "ku-Sorani"
        )
    }

    func testOrderedCandidatesPromotesPreferredWritingVariantPerSpokenGroup() {
        let nordic = ["nl", "sv", "no-Bokmål", "no-Nynorsk", "da", "is", "af"]
        XCTAssertEqual(
            TinyASRRuntime.orderedCandidates(nordic, preferredLocales: ["nn-NO"]),
            ["nl", "sv", "no-Nynorsk", "no-Bokmål", "da", "is", "af"]
        )
        XCTAssertEqual(
            TinyASRRuntime.orderedCandidates(nordic, preferredLocales: ["en-US", "nn-NO"]),
            ["nl", "sv", "no-Nynorsk", "no-Bokmål", "da", "is", "af"]
        )
        XCTAssertEqual(
            TinyASRRuntime.orderedCandidates(nordic, preferredLocales: ["nb-NO"]),
            nordic
        )

        let southSlavic = ["bg", "sr", "sr_latn", "hr", "bs", "sl", "mk"]
        XCTAssertEqual(
            TinyASRRuntime.orderedCandidates(southSlavic, preferredLocales: ["sr-Latn-RS"]),
            ["bg", "sr_latn", "sr", "hr", "bs", "sl", "mk"]
        )
        XCTAssertEqual(
            TinyASRRuntime.orderedCandidates(southSlavic, preferredLocales: ["sr-Cyrl-RS"]),
            southSlavic
        )

        let indic = ["hi", "hi-Deva", "mr", "mr-Deva", "ur"]
        XCTAssertEqual(
            TinyASRRuntime.orderedCandidates(indic, preferredLocales: ["hi-Deva-IN", "mr-Deva-IN"]),
            ["hi-Deva", "hi", "mr-Deva", "mr", "ur"]
        )

        XCTAssertEqual(
            TinyASRRuntime.orderedCandidates(["zh-Hans", "zh-Hant"], preferredLocales: ["zh-Hant-TW"]),
            ["zh-Hant", "zh-Hans"]
        )

        // Kurdish variants are distinct spoken classes and are not collapsed into one group.
        XCTAssertEqual(
            TinyASRRuntime.orderedCandidates(["ku-Kurmanji", "ku-Sorani"], preferredLocales: ["ckb-IQ"]),
            ["ku-Kurmanji", "ku-Sorani"]
        )
    }

    func testTinyASRTimedTokensPreserveWordBoundariesAndSpeakerSeparationInMeetings() {
        let words: [TinyASRWord] = [
            TinyASRWord(text: "Hello,", start: 0.1, end: 0.4, join: false),
            TinyASRWord(text: "world.", start: 0.5, end: 0.9, join: false),
            TinyASRWord(text: "\n\n", start: 0.9, end: 0.9, join: true),
            TinyASRWord(text: "Next", start: 2.0, end: 2.3, join: true),
            TinyASRWord(text: "speaker.", start: 2.4, end: 2.8, join: false),
        ]
        let tokens = FluidAudioTranscriptionEngine.timedTokens(from: words)
        let speakers = [
            SpeakerDiarizationSegment(speakerID: "s1", startTime: 0.0, endTime: 1.5, qualityScore: 1.0),
            SpeakerDiarizationSegment(speakerID: "s2", startTime: 1.6, endTime: 3.2, qualityScore: 1.0),
        ]
        let formatted = MeetingTranscriptFormatter.speakerTranscript(
            transcription: DetailedTranscriptionResult(
                text: "Hello, world.\n\nNext speaker.",
                duration: 3.2,
                tokens: tokens
            ),
            diarizationSegments: speakers,
            meetingStart: Date(timeIntervalSince1970: 0)
        )
        XCTAssertTrue(formatted.contains("Speaker 1"), "Unexpected formatted transcript: \(formatted)")
        XCTAssertTrue(formatted.contains("Hello, world."), "Unexpected formatted transcript: \(formatted)")
        XCTAssertTrue(formatted.contains("Speaker 2"), "Unexpected formatted transcript: \(formatted)")
        XCTAssertTrue(formatted.contains("Next speaker."), "Unexpected formatted transcript: \(formatted)")
    }

    func testTinyASREventParsingAndTextFormattingRespectsJoinAndParagraphs() {
        let json = """
        [
          {"type":"commit","words":[{"text":"Hello,","start":0.10,"end":0.40},{"text":"world.","start":0.45,"end":0.90},{"text":"\\n\\n","start":0.90,"end":0.90,"join":true},{"text":"Next","start":1.20,"end":1.50}]},
          {"type":"partial","open":[{"text":"你","start":2.00,"end":2.10},{"text":"好","start":2.10,"end":2.20,"join":true}],"tail":[{"text":"！","start":2.20,"end":2.30,"join":true}]},
          {"type":"eou","at":2.50,"p":0.94}
        ]
        """
        let events = TinyASRTextFormatting.parseEvents(json: json)
        XCTAssertEqual(events.count, 3)

        guard case .commit(let committed) = events[0],
              case .partial(let open, let tail) = events[1],
              case .eou(let at, let prob) = events[2] else {
            return XCTFail("Unexpected event types: \(events)")
        }

        XCTAssertEqual(TinyASRTextFormatting.format(committed), "Hello, world.\n\nNext")
        XCTAssertEqual(TinyASRTextFormatting.format(open + tail), "你好！")
        XCTAssertEqual(at, 2.50, accuracy: 0.001)
        XCTAssertEqual(prob, 0.94, accuracy: 0.001)
    }

    func testTinyASRRuntimeReturnsErrorInsteadOfCrashingOnInvalidFiles() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("tinyasr-invalid-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let badASR = tempDir.appendingPathComponent("bad.tzf")
        let badVAD = tempDir.appendingPathComponent("silero_vad.onnx")
        try Data("not a model".utf8).write(to: badASR)
        try Data("not a vad".utf8).write(to: badVAD)

        XCTAssertThrowsError(try TinyASRRuntime(asrURL: badASR, vadURL: badVAD)) { error in
            XCTAssertTrue(error is TinyASRError, "Expected TinyASRError, got \(error)")
        }
    }

    func testContextBiasingIncludesEnabledVocabularyOnly() {
        let words = [
            CustomWord(word: "Muesli", kind: .vocabulary, isEnabled: true),
            CustomWord(word: "DisabledTerm", kind: .vocabulary, isEnabled: false),
            CustomWord(word: "my email", replacement: "a@b.com", kind: .shortcut, isEnabled: true),
        ]
        let ctx = TinyASRModelLoader.contextBiasing(from: words, enabled: true)
        XCTAssertEqual(ctx?.title, "Muesli")
        XCTAssertNil(TinyASRModelLoader.contextBiasing(from: words, enabled: false))
    }

    @MainActor
    func testFakeStreamingKeyboardModelConformsToLiveStreamingProtocol() async throws {
        let fake = FakeStreamingKeyboardModel()
        XCTAssertTrue(fake.supportsLiveStreaming)
        var partials: [String] = []
        XCTAssertTrue(fake.startStreamingSession { partials.append($0) })
        XCTAssertTrue(fake.appendStreamingSamples([0.1, 0.2, 0.3]))
        XCTAssertEqual(partials, ["hello"])
        fake.acceptsMoreAudio = false
        XCTAssertFalse(fake.appendStreamingSamples([0.4]))
        let result = try await fake.finishStreamingSession()
        XCTAssertEqual(result.text, "Hello world.")
        XCTAssertEqual(result.engineIdentifier, "tinyasr-keyboard")
    }

    func testTinyASRModelMetadataAndDisplayName() {
        XCTAssertEqual(LocalTranscriptionModel.tinyASR.engineIdentifier, "tinyasr")
        XCTAssertEqual(LocalTranscriptionModel.tinyASR.license, "Apache 2.0")
        XCTAssertTrue(LocalTranscriptionModel.tinyASR.supportsRealtimeStreaming)
        XCTAssertTrue(LocalTranscriptionModel.tinyASR.isAvailable)
        XCTAssertEqual(TranscriptionDisplayName.engineName(for: "tinyasr"), "TinyASR")
        XCTAssertEqual(TranscriptionDisplayName.engineName(for: "tinyasr-keyboard"), "TinyASR")
        XCTAssertLessThan(
            KeyboardSpeechModel.requiredBytesToTranscribe(seconds: 60, version: .tinyASR),
            KeyboardSpeechModel.requiredBytesToTranscribe(seconds: 60, version: .v3)
        )
    }

    // MARK: - Helpers

    private func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private func gzipCompress(_ data: Data) throws -> Data {
        var stream = z_stream()
        let status = deflateInit2_(
            &stream,
            Z_DEFAULT_COMPRESSION,
            Z_DEFLATED,
            MAX_WBITS + 16,
            8,
            Z_DEFAULT_STRATEGY,
            ZLIB_VERSION,
            Int32(MemoryLayout<z_stream>.size)
        )
        guard status == Z_OK else { throw TinyASRError.gzipFailed("deflateInit2 failed") }
        defer { deflateEnd(&stream) }

        var output = Data()
        let bufferSize = 16_384
        var buffer = [UInt8](repeating: 0, count: bufferSize)

        try data.withUnsafeBytes { rawIn in
            if let base = rawIn.bindMemory(to: Bytef.self).baseAddress {
                stream.next_in = UnsafeMutablePointer(mutating: base)
                stream.avail_in = uInt(rawIn.count)
            }
            var ret: Int32 = Z_OK
            repeat {
                ret = buffer.withUnsafeMutableBytes { rawOut in
                    guard let outBase = rawOut.bindMemory(to: Bytef.self).baseAddress else {
                        return Z_MEM_ERROR
                    }
                    stream.next_out = outBase
                    stream.avail_out = uInt(bufferSize)
                    return deflate(&stream, Z_FINISH)
                }
                let produced = bufferSize - Int(stream.avail_out)
                if produced > 0 {
                    output.append(buffer, count: produced)
                }
            } while ret == Z_OK
            guard ret == Z_STREAM_END else {
                throw TinyASRError.gzipFailed("deflate failed with \(ret)")
            }
        }
        return output
    }
}

@MainActor
private final class FakeStreamingKeyboardModel: InKeyboardModelTranscribing {
    var canTranscribe: Bool { true }
    var isPreparing: Bool { false }
    var supportsLiveStreaming: Bool { true }
    var displayName: String? { "TinyASR" }
    var engineIdentifier: String? { "tinyasr-keyboard" }
    var acceptsMoreAudio = true
    private var partialHandler: (@MainActor (String) -> Void)?
    private(set) var receivedSampleCount = 0

    func transcribe(_ samples: [Float], requiresHeadroom: Bool) async throws -> InKeyboardModelTranscript {
        InKeyboardModelTranscript(text: "buffered", engineIdentifier: "tinyasr-keyboard")
    }

    func startStreamingSession(onPartial: @escaping @MainActor (String) -> Void) -> Bool {
        partialHandler = onPartial
        return true
    }

    @discardableResult
    func appendStreamingSamples(_ samples: [Float]) -> Bool {
        receivedSampleCount += samples.count
        partialHandler?("hello")
        return acceptsMoreAudio
    }

    func finishStreamingSession() async throws -> InKeyboardModelTranscript {
        InKeyboardModelTranscript(text: "Hello world.", engineIdentifier: "tinyasr-keyboard")
    }

    func cancelStreamingSession() {
        partialHandler = nil
    }
}
