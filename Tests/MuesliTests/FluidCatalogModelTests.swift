import FluidAudio
import XCTest
#if canImport(MuesliDev)
@testable import MuesliDev
#else
@testable import Muesli
#endif

/// Bark 3.0 Clean, Nemotron Unified, Canary 1B v2 and Fluid Speech Pro, the
/// Mac's catalog models under 1 GB.
final class FluidCatalogModelTests: XCTestCase {
    private let catalog: [LocalTranscriptionModel] = [.barkClean, .nemotronUnified, .canary1bV2, .fluidSpeechPro]

    func testDownloadsArePinnedToTheMacsValidatedRevisions() throws {
        let expected: [LocalTranscriptionModel: (repo: String, revision: String)] = [
            .barkClean: ("FluidInference/bark-3.0-coreml", "73b0c0da665d29ea0332e9f0d32da8e26a4cdb38"),
            .nemotronUnified: ("FluidInference/nemotron-labs-unified-asr-0.6b-coreml", "bd13ddde81d3134719c520845346b3252daf3175"),
            .canary1bV2: ("FluidInference/canary-1b-v2-coreml", "224631d3724c8f34c2d4d99b92e7e26cd6d2f93b"),
            .fluidSpeechPro: ("FluidVoice-Labs/fluid-speech-pro-mlx", "aeb1d4e43487586b15d86c0a1dd4511e1cf6b7a0"),
        ]
        for model in catalog {
            let spec = try XCTUnwrap(ModelDownloadSpec(model: model), model.rawValue)
            XCTAssertEqual(spec.remotePath, expected[model]?.repo)
            XCTAssertEqual(spec.revision, expected[model]?.revision)
            XCTAssertTrue(ModelBackgroundDownloadService.supportsBackgroundDownload(model))
        }
    }

    func testDownloadsOnlyTheFilesEachRuntimeLoads() throws {
        let bark = try XCTUnwrap(ModelDownloadSpec(model: .barkClean))
        XCTAssertEqual(bark.localPath(forRemotePath: "bark-3.0-clean/Encoder.mlmodelc/coremldata.bin"), "Encoder.mlmodelc/coremldata.bin")
        XCTAssertFalse(bark.shouldDownloadFile("bark-3.0-clean/Encoder_lut3.mlmodelc/coremldata.bin"))
        XCTAssertTrue(bark.shouldDownloadFile("bark-3.0-clean/NOTICE"))

        let unified = try XCTUnwrap(ModelDownloadSpec(model: .nemotronUnified))
        XCTAssertTrue(unified.shouldDownloadFile("coreml/nemotron_unified_encoder_int8.mlmodelc/weights/weight.bin"))
        XCTAssertFalse(unified.shouldDownloadFile("coreml/nemotron_unified_encoder.mlmodelc/weights/weight.bin"))
        XCTAssertFalse(unified.shouldDownloadFile("coreml/nemotron_unified_encoder_streaming_70_13_13_int8.mlmodelc/weights/weight.bin"))

        let canary = try XCTUnwrap(ModelDownloadSpec(model: .canary1bV2))
        XCTAssertTrue(canary.shouldDownloadFile("EncoderInt4.mlmodelc/weights/weight.bin"))
        XCTAssertFalse(canary.shouldDownloadFile("projection_weights.npz"))

        let speech = try XCTUnwrap(ModelDownloadSpec(model: .fluidSpeechPro))
        XCTAssertTrue(speech.requiredModels.isEmpty)
        XCTAssertTrue(speech.shouldDownloadFile("model.8bit.safetensors"))
        XCTAssertTrue(speech.shouldDownloadFile("clean-mode.safetensors"))
        XCTAssertTrue(speech.shouldDownloadFile("LICENSE"))
        XCTAssertFalse(speech.shouldDownloadFile("model.safetensors"), "the 2.5 GB full-precision weights")
        XCTAssertFalse(speech.shouldDownloadFile("fluid_speech_mlx.py"))
    }

    @MainActor func testCatalogModelsAreAppOnlyAndOfflineOnly() {
        for model in catalog {
            XCTAssertNil(KeyboardSpeechModelSync.keyboardVersion(for: model), model.rawValue)
            XCTAssertFalse(model.supportsRealtimeStreaming, model.rawValue)
            XCTAssertNil(model.whisperVariant)
        }
        XCTAssertEqual(LocalTranscriptionModel.barkClean.asrVersion, .bark3Clean)
        XCTAssertNotNil(LocalTranscriptionModel.nemotronUnified.unifiedFamily)
        XCTAssertNotNil(LocalTranscriptionModel.parakeetUnified.unifiedFamily)
        XCTAssertNil(LocalTranscriptionModel.canary1bV2.unifiedFamily)
    }

    func testCardsListEachModelsLanguages() {
        XCTAssertEqual(LocalTranscriptionModel.barkClean.inputLanguages.count, 1)
        XCTAssertEqual(LocalTranscriptionModel.nemotronUnified.inputLanguages.count, 25)
        XCTAssertEqual(LocalTranscriptionModel.fluidSpeechPro.inputLanguages.count, 25)
        XCTAssertEqual(LocalTranscriptionModel.canary1bV2.inputLanguages.count, 25)
        for model in catalog {
            XCTAssertNotNil(model.license, model.rawValue)
        }
    }

    func testCanaryUsesThePhonesLanguageOrEnglish() {
        XCTAssertEqual(FluidAudioTranscriptionEngine.canaryLanguage(preferredLanguages: ["de-DE", "en-US"]), .german)
        XCTAssertEqual(FluidAudioTranscriptionEngine.canaryLanguage(preferredLanguages: ["pt-BR"]), .portuguese)
        XCTAssertEqual(FluidAudioTranscriptionEngine.canaryLanguage(preferredLanguages: ["ja-JP", "de-DE"]), .english)
        XCTAssertEqual(FluidAudioTranscriptionEngine.canaryLanguage(preferredLanguages: ["en-IN"]), .english)
        XCTAssertEqual(FluidAudioTranscriptionEngine.canaryLanguage(preferredLanguages: []), .english)
    }

    func testWindowSeamsDropRepeatedWords() {
        XCTAssertEqual(
            FluidAudioTranscriptionEngine.removingOverlap(previous: "we should ship it on Friday.", next: "on Friday, then rest."),
            "then rest."
        )
        XCTAssertEqual(
            FluidAudioTranscriptionEngine.removingOverlap(previous: "First part", next: "something new"),
            "something new"
        )
        XCTAssertEqual(FluidAudioTranscriptionEngine.removingOverlap(previous: "", next: "Hello there"), "Hello there")
    }
}
