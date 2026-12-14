import XCTest
#if canImport(MuesliDev)
@testable import MuesliDev
#else
@testable import Muesli
#endif

final class CohereTranscribeTests: XCTestCase {
    func testCohereAndParakeetUnifiedLeadTheModelList() {
        XCTAssertEqual(Array(LocalTranscriptionModelFamily.allCases.prefix(3)), [.cohere, .parakeet, .phonon])
        XCTAssertEqual(LocalTranscriptionModelFamily.parakeet.models.first, .parakeetUnified)
    }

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

    func testPauseAlignedChunkRangesHandleEmptyAndShortAudio() {
        XCTAssertTrue(CohereTranscribeUtils.pauseAlignedChunkRanges(samples: [], maxChunkSamples: 1000).isEmpty)
        let short = [Float](repeating: 0.5, count: 800)
        XCTAssertEqual(CohereTranscribeUtils.pauseAlignedChunkRanges(samples: short, maxChunkSamples: 1000), [0..<800])
    }

    func testPauseAlignedChunkRangesCutAtTheQuietestPauseWithoutOverlap() {
        let sampleRate = 1_000
        var samples = [Float](repeating: 0.5, count: 60 * sampleRate)
        // A 400-sample pause centred on 29 s, inside the [25 s, 35 s] search window.
        let valley = 28_800..<29_200
        for i in valley { samples[i] = 0 }
        let ranges = CohereTranscribeUtils.pauseAlignedChunkRanges(
            samples: samples,
            maxChunkSamples: 35 * sampleRate,
            searchSamples: 10 * sampleRate,
            energyWindowSamples: sampleRate / 10
        )
        XCTAssertEqual(ranges.count, 2)
        XCTAssertEqual(ranges[0].lowerBound, 0)
        XCTAssertTrue(valley.contains(ranges[0].upperBound) || ranges[0].upperBound == valley.upperBound)
        XCTAssertEqual(ranges[1].lowerBound, ranges[0].upperBound)
        XCTAssertEqual(ranges[1].upperBound, samples.count)
        XCTAssertTrue(ranges.allSatisfy { $0.count <= 35 * sampleRate })
    }

    func testPauseAlignedChunkRangesCoverLongAudioContiguously() {
        let samples = [Float](repeating: 0.25, count: 10_000)
        let ranges = CohereTranscribeUtils.pauseAlignedChunkRanges(
            samples: samples,
            maxChunkSamples: 3_500,
            searchSamples: 1_000,
            energyWindowSamples: 100
        )
        XCTAssertGreaterThanOrEqual(ranges.count, 3)
        XCTAssertEqual(ranges.first?.lowerBound, 0)
        XCTAssertEqual(ranges.last?.upperBound, samples.count)
        for idx in ranges.indices {
            XCTAssertGreaterThan(ranges[idx].count, 0)
            XCTAssertLessThanOrEqual(ranges[idx].count, 3_500)
            if idx > 0 { XCTAssertEqual(ranges[idx].lowerBound, ranges[idx - 1].upperBound) }
        }
    }

    func testJoinChunkTranscriptsKeepsRepeatedPhrasesAndNumbers() {
        XCTAssertEqual(CohereTranscribeUtils.joinChunkTranscripts([]), "")
        XCTAssertEqual(CohereTranscribeUtils.joinChunkTranscripts(["Hello world"]), "Hello world")
        XCTAssertEqual(
            CohereTranscribeUtils.joinChunkTranscripts(["Ship 10 boxes.", "Ship 20 boxes.", "Ship 20 boxes."]),
            "Ship 10 boxes. Ship 20 boxes. Ship 20 boxes."
        )
    }

    func testJoinChunkTranscriptsOmitsSpacesBetweenChineseAndJapanese() {
        XCTAssertEqual(
            CohereTranscribeUtils.joinChunkTranscripts(["今天天气很好。", "我们去公园吧。"]),
            "今天天气很好。我们去公园吧。"
        )
        XCTAssertEqual(
            CohereTranscribeUtils.joinChunkTranscripts(["今日はいい天気です。", "公園に行きましょう。"]),
            "今日はいい天気です。公園に行きましょう。"
        )
        XCTAssertEqual(
            CohereTranscribeUtils.joinChunkTranscripts(["Intro.", "切符を買います。"]),
            "Intro.切符を買います。"
        )
        // Japanese first, English later: English chunks still get a space.
        XCTAssertEqual(
            CohereTranscribeUtils.joinChunkTranscripts(["切符を買います。", "We should ship today.", "We should ship today."]),
            "切符を買います。We should ship today. We should ship today."
        )
    }

    func testCleanTranscriptTrimsRepeatedSuffixOnlyInCleanMode() {
        let looped = "First sentence. Second sentence. Third sentence. Second sentence. Third sentence."
        XCTAssertEqual(
            CohereTranscribeUtils.cleanTranscript(looped, mode: .clean),
            "First sentence. Second sentence. Third sentence."
        )
        XCTAssertEqual(
            CohereTranscribeUtils.cleanTranscript(looped, mode: .verbatim),
            looped
        )
        XCTAssertEqual(
            CohereTranscribeUtils.cleanTranscript("Start. Loop. Loop. Loop.", mode: .clean),
            "Start. Loop."
        )
        let nonSuffixRepeat = "Check the door. Call me. Check the door. Then leave."
        XCTAssertEqual(
            CohereTranscribeUtils.cleanTranscript(nonSuffixRepeat, mode: .clean),
            nonSuffixRepeat
        )
        let uniqueEnding = "Yes. No. Yes. Please call tomorrow."
        XCTAssertEqual(
            CohereTranscribeUtils.cleanTranscript(uniqueEnding, mode: .clean),
            uniqueEnding
        )
    }

    func testDecodeCTCWordTimingsSupportsMultiSpeakerFormatting() {
        // Vocab: 1 = "▁Hello", 2 = "▁world.", 3 = "▁Thanks", 4 = "▁everyone.", 9 = blank
        let vocab: [Int: String] = [
            1: "\u{2581}Hello",
            2: "\u{2581}world.",
            3: "\u{2581}Thanks",
            4: "\u{2581}everyone.",
        ]
        let frames: [Int32] = [9, 1, 1, 9, 2, 9, 9, 9, 9, 9, 9, 9, 9, 9, 9, 9, 9, 9, 9, 9, 9, 3, 9, 4]
        let tokens = CohereTranscribeUtils.decodeCTCWordTimings(
            frames: frames,
            blankId: 9,
            frameSeconds: 0.5,
            chunkOffsetSeconds: 0,
            pieceForId: { vocab[$0] }
        )
        XCTAssertEqual(tokens.map(\.token), [" Hello", " world.", " Thanks", " everyone."])

        let formatted = MeetingTranscriptFormatter.speakerTranscript(
            transcription: DetailedTranscriptionResult(
                text: "Hello world. Thanks everyone.",
                duration: 12,
                tokens: tokens
            ),
            diarizationSegments: [
                SpeakerDiarizationSegment(speakerID: "A", startTime: 0, endTime: 5, qualityScore: 1),
                SpeakerDiarizationSegment(speakerID: "B", startTime: 8, endTime: 13, qualityScore: 1),
            ],
            meetingStart: Date(timeIntervalSince1970: 0)
        )
        XCTAssertTrue(formatted.contains("Speaker 1: Hello world."))
        XCTAssertTrue(formatted.contains("Speaker 2: Thanks everyone."))

        let unlabeled = MeetingTranscriptFormatter.speakerTranscript(
            transcription: DetailedTranscriptionResult(
                text: "Hello world. Thanks everyone.",
                duration: 12,
                tokens: []
            ),
            diarizationSegments: [
                SpeakerDiarizationSegment(speakerID: "A", startTime: 0, endTime: 5, qualityScore: 1),
                SpeakerDiarizationSegment(speakerID: "B", startTime: 8, endTime: 13, qualityScore: 1),
            ],
            meetingStart: Date(timeIntervalSince1970: 0)
        )
        XCTAssertEqual(unlabeled, "Hello world. Thanks everyone.")
    }

    func testExecuteWithGPUFallbackRetriesOnCPUWhenInterrupted() throws {
        var attempts: [Bool] = []
        let result: String = try CohereTranscribeUtils.executeWithGPUFallback(
            shouldUseGPU: { true }
        ) { useGPU in
            attempts.append(useGPU)
            if useGPU {
                throw CohereGPUInterruptedError()
            }
            return "cpu-result"
        }
        XCTAssertEqual(attempts, [true, false])
        XCTAssertEqual(result, "cpu-result")
    }

    func testAlignGeneratedWordsPreservesCleanTranscriptAndDropsDivergentCTC() throws {
        // CTC raw predictions include fillers ("um", "uh") removed by `.clean` decoding.
        let ctcWords: [TimedTranscriptToken] = [
            TimedTranscriptToken(token: " um", startTime: 0.2, endTime: 0.5, confidence: 1),
            TimedTranscriptToken(token: " hello", startTime: 0.6, endTime: 1.0, confidence: 1),
            TimedTranscriptToken(token: " world", startTime: 1.1, endTime: 1.6, confidence: 1),
            TimedTranscriptToken(token: " uh", startTime: 8.0, endTime: 8.3, confidence: 1),
            TimedTranscriptToken(token: " thanks", startTime: 8.5, endTime: 9.0, confidence: 1),
            TimedTranscriptToken(token: " everyone", startTime: 9.1, endTime: 9.8, confidence: 1),
        ]
        let generated = "Hello world. Thanks everyone."
        let aligned = try XCTUnwrap(
            CohereTranscribeUtils.alignGeneratedWords(generated, to: ctcWords, chunkStart: 0, chunkEnd: 12)
        )
        XCTAssertEqual(aligned.map(\.token), [" Hello", " world.", " Thanks", " everyone."])
        guard aligned.count == 4 else {
            XCTFail("Expected 4 aligned tokens, got \(aligned.count)")
            return
        }
        XCTAssertEqual(aligned[0].startTime, 0.6, accuracy: 0.001)
        XCTAssertEqual(aligned[2].startTime, 8.5, accuracy: 0.001)

        let formatted = MeetingTranscriptFormatter.speakerTranscript(
            transcription: DetailedTranscriptionResult(text: generated, duration: 12, tokens: aligned),
            diarizationSegments: [
                SpeakerDiarizationSegment(speakerID: "A", startTime: 0, endTime: 5, qualityScore: 1),
                SpeakerDiarizationSegment(speakerID: "B", startTime: 7, endTime: 12, qualityScore: 1),
            ],
            meetingStart: Date(timeIntervalSince1970: 0)
        )
        XCTAssertTrue(formatted.contains("Speaker 1: Hello world."))
        XCTAssertTrue(formatted.contains("Speaker 2: Thanks everyone."))
        XCTAssertFalse(formatted.localizedCaseInsensitiveContains("um"))
        XCTAssertFalse(formatted.localizedCaseInsensitiveContains("uh"))

        // Divergent CTC predictions must fail closed to nil so wording is never altered.
        XCTAssertNil(
            CohereTranscribeUtils.alignGeneratedWords(
                "Completely different recognized sentence",
                to: ctcWords,
                chunkStart: 0,
                chunkEnd: 12
            )
        )
    }

    func testJoinChunkTranscriptsWithTimingsKeepsWordParity() {
        func tokens(_ words: [String], from start: Double) -> [TimedTranscriptToken] {
            words.enumerated().map { idx, word in
                TimedTranscriptToken(token: " " + word, startTime: start + Double(idx), endTime: start + Double(idx) + 0.8, confidence: 1)
            }
        }
        let first = ["We", "should", "ship", "today."]
        let second = ["We", "should", "ship", "today."]
        let joined = CohereTranscribeUtils.joinChunkTranscriptsWithTimings([
            (text: first.joined(separator: " "), tokens: tokens(first, from: 30)),
            (text: second.joined(separator: " "), tokens: tokens(second, from: 34)),
        ])
        // A phrase said twice either side of a cut is kept twice, in spoken order.
        XCTAssertEqual(joined.text, "We should ship today. We should ship today.")
        XCTAssertEqual(
            joined.tokens.map { $0.token.trimmingCharacters(in: .whitespaces) }.joined(separator: " "),
            joined.text
        )
        XCTAssertEqual(joined.tokens.map(\.startTime), [30, 31, 32, 33, 34, 35, 36, 37])

        // A chunk without timings means the transcript has none, rather than timings
        // that skip some of its words.
        let partial = CohereTranscribeUtils.joinChunkTranscriptsWithTimings([
            (text: "We should ship today.", tokens: tokens(first, from: 30)),
            (text: "New item.", tokens: nil),
        ])
        XCTAssertEqual(partial.text, "We should ship today. New item.")
        XCTAssertTrue(partial.tokens.isEmpty)
    }

    func testGPUExecutionPolicyDrainsInFlightWorkAndBlocksSubsequentOps() {
        let policy = MLXGPUExecutionPolicy(initialAllowsGPU: true)
        let enteredBody = DispatchSemaphore(value: 0)
        let allowBodyFinish = DispatchSemaphore(value: 0)
        let enteredSync = DispatchSemaphore(value: 0)
        let allowSyncFinish = DispatchSemaphore(value: 0)
        let drained = DispatchSemaphore(value: 0)

        DispatchQueue.global(qos: .userInitiated).async {
            try? policy.withGPUPermission(synchronizeOnExit: {
                enteredSync.signal()
                _ = allowSyncFinish.wait(timeout: .now() + 2)
            }) {
                enteredBody.signal()
                _ = allowBodyFinish.wait(timeout: .now() + 2)
            }
        }

        XCTAssertEqual(enteredBody.wait(timeout: .now() + 2), .success)

        DispatchQueue.global(qos: .userInitiated).async {
            policy.revokeGPUAndDrain()
            drained.signal()
        }

        // Wait for an observable revocation instead of assuming a fixed sleep scheduled
        // the drain worker. A revoked permit throws before incrementing in-flight work.
        var revoked = false
        let revokeDeadline = Date().addingTimeInterval(2)
        while Date() < revokeDeadline {
            if (try? policy.withGPUPermission(synchronizeOnExit: {}) { true }) == nil {
                revoked = true
                break
            }
            Thread.sleep(forTimeInterval: 0.002)
        }
        XCTAssertTrue(revoked, "GPU admission was not revoked before the body was released")

        // Drain must wait while the GPU op body is still running.
        XCTAssertEqual(drained.wait(timeout: .now() + 0.05), .timedOut)

        // Allow body to finish, then verify drain stays blocked until synchronizeOnExit completes.
        allowBodyFinish.signal()
        XCTAssertEqual(enteredSync.wait(timeout: .now() + 2), .success)
        XCTAssertEqual(drained.wait(timeout: .now() + 0.05), .timedOut)

        allowSyncFinish.signal()
        XCTAssertEqual(drained.wait(timeout: .now() + 2), .success)

        XCTAssertThrowsError(try policy.withGPUPermission(synchronizeOnExit: {}) { 1 }) { error in
            XCTAssertTrue(error is CohereGPUInterruptedError)
        }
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

        let expectedAssets: Set<String> = [
            "config.json",
            "model.safetensors",
            "tokenizer.json",
            "alignment_tokenizer.json",
            "cohere_mel_filterbank.bin",
            "cohere_mel_window.bin",
            "LICENSE",
        ]

        for spec in [standard, nano] {
            XCTAssertEqual(spec.repoRoot.deletingLastPathComponent().lastPathComponent, "Cohere")
            XCTAssertEqual(spec.requiredSupportingFiles, expectedAssets)
            XCTAssertTrue(spec.shouldDownloadFile("model.safetensors"))
            XCTAssertTrue(spec.shouldDownloadFile("cohere_mel_filterbank.bin"))
            XCTAssertTrue(spec.shouldDownloadFile("cohere_mel_window.bin"))
            XCTAssertTrue(spec.shouldDownloadFile("config.json"))
            XCTAssertTrue(spec.shouldDownloadFile("tokenizer.json"))
            XCTAssertTrue(spec.shouldDownloadFile("alignment_tokenizer.json"))
            XCTAssertTrue(spec.shouldDownloadFile("LICENSE"))
            XCTAssertFalse(spec.shouldDownloadFile("README.md"))
            XCTAssertThrowsError(try ModelDownloadManifest.validateCoverage([], spec: spec))

            let completeFiles = expectedAssets.sorted().map { name in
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

            let missingAlignment = completeFiles.filter { $0.localPath != "alignment_tokenizer.json" }
            XCTAssertThrowsError(try ModelDownloadManifest.validateCoverage(missingAlignment, spec: spec))
        }
    }

    func testCohereBackupExclusionMarksDedicatedParentDirectory() throws {
        let tempParent = FileManager.default.temporaryDirectory
            .appendingPathComponent("cohere-backup-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempParent) }

        try ModelBackgroundDownloadService.excludeDirectoryFromBackup(tempParent)
        let values = try tempParent.resourceValues(forKeys: [.isExcludedFromBackupKey])
        XCTAssertEqual(values.isExcludedFromBackup, true)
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
