import XCTest
#if canImport(MuesliDev)
@testable import MuesliDev
#else
@testable import Muesli
#endif

final class CohereTranscribeTests: XCTestCase {
    func testPromptIdsMatchExpectedModeAndLanguageTokens() {
        XCTAssertEqual(CohereTranscribeLanguage.auto.promptIds(mode: .clean), [13764, 7, 4, 5, 222, 21])
        XCTAssertEqual(CohereTranscribeLanguage.auto.promptIds(mode: .verbatim), [13764, 7, 4, 5, 221, 21])
        XCTAssertEqual(CohereTranscribeLanguage.english.promptIds(mode: .clean), [13764, 7, 4, 5, 222, 62])
        XCTAssertEqual(CohereTranscribeLanguage.japanese.promptIds(mode: .verbatim), [13764, 7, 4, 5, 221, 98])
        XCTAssertEqual(CohereTranscribeLanguage.chinese.promptIds(mode: .clean), [13764, 7, 4, 5, 222, 50])
    }

    func testDecodeByteFallbackReconstructsUTF8Sequences() {
        XCTAssertEqual(CohereTranscribeUtils.decodeByteFallback("plain text"), "plain text")
        XCTAssertEqual(CohereTranscribeUtils.decodeByteFallback("<0x48><0x69>!"), "Hi!")
        // UTF-8 bytes for "日本" (E6 97 A5 E6 9C AC)
        XCTAssertEqual(
            CohereTranscribeUtils.decodeByteFallback("Hello <0xE6><0x97><0xA5><0xE6><0x9C><0xAC>"),
            "Hello 日本"
        )
    }

    func testMergeOverlappingTranscriptsDeduplicatesSharedWindow() {
        let chunks = [
            "We should ship the new transcription model before Friday afternoon.",
            "the new transcription model before Friday afternoon and test it on iPhone.",
        ]
        XCTAssertEqual(
            CohereTranscribeUtils.mergeOverlappingTranscripts(chunks),
            "We should ship the new transcription model before Friday afternoon. and test it on iPhone."
        )
        XCTAssertEqual(CohereTranscribeUtils.mergeOverlappingTranscripts(["Single chunk"]), "Single chunk")
        XCTAssertEqual(CohereTranscribeUtils.mergeOverlappingTranscripts([]), "")
    }

    func testCleanTranscriptTrimsImmediateRepeatedSentenceLoops() {
        let looped = "First sentence. Second sentence. Third sentence. Second sentence. Third sentence."
        XCTAssertEqual(
            CohereTranscribeUtils.cleanTranscript(looped),
            "First sentence. Second sentence. Third sentence."
        )
    }

    func testCohereDownloadSpecsUsePinnedRevisionsAndAllRequiredAssets() throws {
        let standard = try XCTUnwrap(ModelDownloadSpec(model: .cohereTranscribe2))
        let nano = try XCTUnwrap(ModelDownloadSpec(model: .cohereTranscribe2Nano))

        XCTAssertEqual(standard.remotePath, "Muesli-HQ/cohere-transcribe-2.0-mlx-8bit")
        XCTAssertEqual(standard.revision, "e5b639f03a38bd7c001d0c586724822cbd8740b9")
        XCTAssertEqual(nano.remotePath, "Muesli-HQ/cohere-transcribe-2.0-nano-mlx-8bit")
        XCTAssertEqual(nano.revision, "9bd937936d9fedc146260b06459d912168f26ed0")
        XCTAssertNotEqual(standard.repoRoot, nano.repoRoot)
        XCTAssertTrue(standard.requiredModels.isEmpty)
        XCTAssertTrue(nano.requiredModels.isEmpty)

        for spec in [standard, nano] {
            XCTAssertEqual(spec.requiredSupportingFiles, CohereTranscribeVariant.requiredSupportingFiles)
            XCTAssertTrue(spec.shouldDownloadFile("model.safetensors"))
            XCTAssertTrue(spec.shouldDownloadFile("cohere_mel_filterbank.bin"))
            XCTAssertTrue(spec.shouldDownloadFile("cohere_mel_window.bin"))
            XCTAssertTrue(spec.shouldDownloadFile("config.json"))
            XCTAssertTrue(spec.shouldDownloadFile("tokenizer.json"))
            XCTAssertTrue(spec.shouldDownloadFile("LICENSE"))
            XCTAssertFalse(spec.shouldDownloadFile("README.md"))
            XCTAssertThrowsError(try ModelDownloadManifest.validateCoverage([], spec: spec))

            let completeFiles = spec.requiredSupportingFiles.sorted().map { name in
                ModelDownloadFile(
                    remotePath: name,
                    localPath: name,
                    remoteURL: URL(string: "https://huggingface.co/\(spec.remotePath)/resolve/\(spec.revision)/\(name)")!,
                    size: 1024,
                    model: spec.model,
                    sha256: String(repeating: "a", count: 64)
                )
            }
            XCTAssertNoThrow(try ModelDownloadManifest.validateCoverage(completeFiles, spec: spec))
        }
    }

    func testCohereStandardMemoryGateRequiresEightGigabyteClassDevice() {
        let fourGB: UInt64 = 4_000_000_000
        let sixGB: UInt64 = 6_000_000_000
        let eightGB: UInt64 = 8_000_000_000
        let sixteenGB: UInt64 = 16_000_000_000

        XCTAssertFalse(LocalTranscriptionModel.isCohereStandardSupported(physicalMemory: fourGB))
        XCTAssertFalse(LocalTranscriptionModel.isCohereStandardSupported(physicalMemory: sixGB))
        XCTAssertTrue(LocalTranscriptionModel.isCohereStandardSupported(physicalMemory: eightGB))
        XCTAssertTrue(LocalTranscriptionModel.isCohereStandardSupported(physicalMemory: sixteenGB))
        XCTAssertEqual(LocalTranscriptionModel.cohereTranscribe2.family, .cohere)
        XCTAssertEqual(LocalTranscriptionModel.cohereTranscribe2Nano.family, .cohere)
        XCTAssertEqual(LocalTranscriptionModel.cohereTranscribe2.cohereVariant, .standard)
        XCTAssertEqual(LocalTranscriptionModel.cohereTranscribe2Nano.cohereVariant, .nano)
        XCTAssertFalse(LocalTranscriptionModel.cohereTranscribe2.supportsRealtimeStreaming)
        XCTAssertFalse(LocalTranscriptionModel.cohereTranscribe2Nano.supportsRealtimeStreaming)
    }
}
