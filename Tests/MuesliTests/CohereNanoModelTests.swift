import XCTest
#if canImport(MuesliDev)
@testable import MuesliDev
#else
@testable import Muesli
#endif

/// Cohere Transcribe 2 Nano, the Mac's 450M Cohere model on MLX.
final class CohereNanoModelTests: XCTestCase {
    func testDownloadIsPinnedToTheMacsRevision() throws {
        let spec = try XCTUnwrap(ModelDownloadSpec(model: .cohereNano))
        XCTAssertEqual(spec.remotePath, "Muesli-HQ/cohere-transcribe-2.0-nano-mlx-8bit")
        XCTAssertEqual(spec.revision, "9bd937936d9fedc146260b06459d912168f26ed0")
        XCTAssertTrue(spec.requiredModels.isEmpty)
        XCTAssertTrue(ModelBackgroundDownloadService.supportsBackgroundDownload(.cohereNano))
    }

    func testDownloadsOnlyTheFilesTheGraphLoads() throws {
        let spec = try XCTUnwrap(ModelDownloadSpec(model: .cohereNano))
        for file in ["model.safetensors", "config.json", "tokenizer.json", "cohere_mel_filterbank.bin",
                     "cohere_mel_window.bin", "LICENSE"] {
            XCTAssertTrue(spec.shouldDownloadFile(file), file)
        }
        XCTAssertFalse(spec.shouldDownloadFile("README.md"))
        XCTAssertFalse(spec.shouldDownloadFile(".gitattributes"))
        XCTAssertEqual(Set(CohereTranscribeMLX.hashes.keys).subtracting(CohereTranscribeMLX.files), [])
    }

    @MainActor func testCardAndRuntimeFacts() {
        let model = LocalTranscriptionModel.cohereNano
        XCTAssertEqual(model.family, .cohere)
        XCTAssertEqual(LocalTranscriptionModelFamily.cohere.title, "Cohere")
        XCTAssertEqual(model.inputLanguages.count, 14)
        XCTAssertEqual(model.license, "Apache 2.0")
        XCTAssertEqual(model.estimatedSizeLabel, "~506 MB")
        XCTAssertNil(KeyboardSpeechModelSync.keyboardVersion(for: model))
        XCTAssertFalse(model.supportsRealtimeStreaming)
        XCTAssertNil(model.asrVersion)
    }

    func testCohereAndNemotronUnifiedLeadTheModelList() {
        XCTAssertEqual(Array(LocalTranscriptionModelFamily.allCases.prefix(3)), [.cohere, .nemotron, .parakeet])
        XCTAssertEqual(LocalTranscriptionModelFamily.nemotron.models.first, .nemotronUnified)
    }

    func testOverlappingChunksDropRepeatedWords() {
        XCTAssertEqual(
            CohereTranscriptMerge.merge([
                "we should ship the new build on Friday morning",
                "the new build on Friday morning and then rest",
            ]),
            "we should ship the new build on Friday morning and then rest"
        )
        XCTAssertEqual(CohereTranscriptMerge.merge(["First part.", "Something new."]), "First part. Something new.")
        XCTAssertEqual(CohereTranscriptMerge.merge([]), "")
    }

    func testRepeatedClosingSentenceIsCut() {
        XCTAssertEqual(
            CohereTranscriptMerge.trimRepeatedSuffix("One. Two. Three. Two. Two"),
            "One. Two. Three."
        )
        XCTAssertEqual(CohereTranscriptMerge.trimRepeatedSuffix("One. Two. Three."), "One. Two. Three.")
    }

    func testByteFallbackDecodesUTF8() {
        XCTAssertEqual(CohereTranscriptMerge.decodeByteFallback("caf<0xC3><0xA9>"), "café")
        XCTAssertEqual(CohereTranscriptMerge.decodeByteFallback("plain"), "plain")
    }
}
