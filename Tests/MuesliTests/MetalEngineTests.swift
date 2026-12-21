import XCTest
#if canImport(MuesliDev)
@testable import MuesliDev
#else
@testable import Muesli
#endif

/// The parts of the Metal engines' wiring that don't need a GPU.
final class MetalEngineTests: XCTestCase {
    func testNanoMetalWordTimesMoveToTheFileStart() {
        let words = [(text: "Hello", start: 0.5, end: 0.9), (text: "there.", start: 1.0, end: 1.4)]
        let tokens = CohereNanoMetalSupport.timedTokens(words, text: "Hello there.", startSample: 30 * 16_000)
        XCTAssertEqual(tokens, [
            TimedTranscriptToken(token: " Hello", startTime: 30.5, endTime: 30.9, confidence: 1),
            TimedTranscriptToken(token: " there.", startTime: 31.0, endTime: 31.4, confidence: 1),
        ])
    }

    func testNanoMetalWordTimesAreDroppedWhenTheyDontMatchTheText() {
        let words = [(text: "Hello", start: 0.5, end: 0.9), (text: "there.", start: 1.0, end: 1.4)]
        // Cleanup trimmed a word, so the times no longer line up.
        XCTAssertNil(CohereNanoMetalSupport.timedTokens(words, text: "Hello", startSample: 0))
        XCTAssertNil(CohereNanoMetalSupport.timedTokens([], text: "", startSample: 0))
    }

    func testNanoMetalWordTimesNeverEndBeforeTheyStart() {
        let tokens = CohereNanoMetalSupport.timedTokens([(text: "Hi", start: 2, end: 1.5)], text: "Hi", startSample: 0)
        XCTAssertEqual(tokens?.first?.endTime, 2)
    }

    func testMetalChunksFitTheEngineWindowAndCoverTheFile() {
        let samples = (0..<(75 * 16_000)).map { Float(sin(Double($0) * 0.01)) * 0.5 }
        let ranges = CohereTranscribeUtils.pauseAlignedChunkRanges(
            samples: samples, maxChunkSamples: CohereNanoMetalSupport.maxChunkSamples)
        XCTAssertGreaterThan(ranges.count, 2)
        XCTAssertTrue(ranges.allSatisfy { $0.count <= 30 * 16_000 })
        XCTAssertEqual(ranges.first?.lowerBound, 0)
        XCTAssertEqual(ranges.last?.upperBound, samples.count)
        for (a, b) in zip(ranges, ranges.dropFirst()) { XCTAssertEqual(a.upperBound, b.lowerBound) }
    }

    func testCleanupModelStaysWhereItWas() {
        XCTAssertEqual(CleanupModelFiles.directory(for: .qwen08V15).path,
                       CleanupModelFiles.root.appendingPathComponent("qwen35-0.8b-muesli-cleanup-v15-mlx-8bit").path)
    }

    func testNanoMetalWeightsSitNextToNanosMLXFiles() throws {
        let mlx = try XCTUnwrap(ModelDownloadSpec(model: .cohereTranscribe2Nano)).repoRoot
        let metal = CleanupModelFiles.directory(for: .cohereNanoMetal)
        XCTAssertEqual(metal.deletingLastPathComponent().path, mlx.deletingLastPathComponent().path)
        XCTAssertEqual(metal.lastPathComponent, "cohere-transcribe-2.0-nano-metal-q8q4")
    }

    func testNanoMetalReleasePinsTheMacRevision() {
        let release = CleanupModelRelease.cohereNanoMetal
        XCTAssertEqual(release.revision, "042544cad3afbb6f2a87b1b892d0ca0bb5d420c8")
        XCTAssertEqual(Set(release.files.map(\.path)), ["weights.bin", "index.json", "vocab.json", "alignment.json"])
        XCTAssertTrue(release.files.allSatisfy { $0.sha256.count == 64 && $0.size > 0 })
        XCTAssertEqual(release.totalBytes, 485_747_865)
    }

    func testPromptLookupIsOnUnlessTurnedOff() {
        XCTAssertGreaterThan(QwenCleanupMetal.lookupConfig([:]).maxDraftTokens, 0)
        XCTAssertEqual(QwenCleanupMetal.lookupConfig(["MUESLI_CLEANUP_PLD": "0"]).maxDraftTokens, 0)
        XCTAssertEqual(QwenCleanupMetal.lookupConfig(["MUESLI_CLEANUP_PLD": " Off "]).maxDraftTokens, 0)
    }
}
