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

    func testMergeOverlappingTranscriptsPreservesNumbersAndTrailingSeam() {
        XCTAssertEqual(
            CohereTranscribeUtils.mergeOverlappingTranscripts([
                "We chose room 10.",
                "We chose room 20. The meeting is at nine.",
            ]),
            "We chose room 10. We chose room 20. The meeting is at nine."
        )
        XCTAssertEqual(
            CohereTranscribeUtils.mergeOverlappingTranscripts([
                "Sales were 100 in January",
                "Sales were 200 in February",
            ]),
            "Sales were 100 in January Sales were 200 in February"
        )
        XCTAssertEqual(
            CohereTranscribeUtils.mergeOverlappingTranscripts([
                "I think the price changed",
                "I think the team is ready",
            ]),
            "I think the price changed I think the team is ready"
        )
        XCTAssertEqual(
            CohereTranscribeUtils.mergeOverlappingTranscripts([
                "I think the price changed. We should ship today.",
                "I think the team is ready. We should ship today and celebrate.",
            ]),
            "I think the price changed. I think the team is ready. We should ship today. and celebrate."
        )
    }

    func testMergeOverlappingTranscriptsDeduplicatesUnspacedScripts() {
        XCTAssertEqual(
            CohereTranscribeUtils.mergeOverlappingTranscripts([
                "まず駅に行きます。切符を買います。",
                "切符を買います。それから電車に乗ります。",
            ]),
            "まず駅に行きます。切符を買います。それから電車に乗ります。"
        )
        XCTAssertEqual(
            CohereTranscribeUtils.mergeOverlappingTranscripts([
                "我们选了10号房间。",
                "我们选了20号房间。会议九点开始。",
            ]),
            "我们选了10号房间。我们选了20号房间。会议九点开始。"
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

    func testMergeOverlappingTranscriptsWithTimingsKeepsExactWordParity() {
        let chunk1Words = ["We", "ship", "the", "new", "model", "Friday."]
        let chunk1Tokens = chunk1Words.enumerated().map { idx, word in
            TimedTranscriptToken(token: " " + word, startTime: Double(idx), endTime: Double(idx) + 0.8, confidence: 1)
        }
        let chunk2Words = ["the", "new", "model", "Friday", "and", "test", "it."]
        let chunk2Tokens = chunk2Words.enumerated().map { idx, word in
            TimedTranscriptToken(token: " " + word, startTime: Double(idx) + 2, endTime: Double(idx) + 2.8, confidence: 1)
        }

        let merged = CohereTranscribeUtils.mergeOverlappingTranscriptsWithTimings([
            (text: chunk1Words.joined(separator: " "), tokens: chunk1Tokens),
            (text: chunk2Words.joined(separator: " "), tokens: chunk2Tokens),
        ])
        XCTAssertEqual(merged.text, "We ship the new model Friday. and test it.")
        XCTAssertEqual(
            merged.tokens.map { $0.token.trimmingCharacters(in: .whitespaces) }.joined(separator: " "),
            merged.text
        )

        // Pre-anchor words whose timestamps precede the previous chunk's tail must drop timings
        // rather than emitting out-of-order token start times.
        let prevTokens = ["We", "should", "ship", "today."].enumerated().map { idx, word in
            TimedTranscriptToken(token: " " + word, startTime: 32.0 + Double(idx) * 0.5, endTime: 32.4 + Double(idx) * 0.5, confidence: 1)
        }
        let nextTokens = [
            TimedTranscriptToken(token: " New", startTime: 30.5, endTime: 30.9, confidence: 1),
            TimedTranscriptToken(token: " item.", startTime: 31.0, endTime: 31.4, confidence: 1),
            TimedTranscriptToken(token: " We", startTime: 32.0, endTime: 32.4, confidence: 1),
            TimedTranscriptToken(token: " should", startTime: 32.5, endTime: 32.9, confidence: 1),
            TimedTranscriptToken(token: " ship", startTime: 33.0, endTime: 33.4, confidence: 1),
            TimedTranscriptToken(token: " today.", startTime: 33.5, endTime: 33.9, confidence: 1),
        ]
        // Words recovered before the overlap keep their spoken order and their timings.
        let outOfOrder = CohereTranscribeUtils.mergeOverlappingTranscriptsWithTimings([
            (text: "We should ship today.", tokens: prevTokens),
            (text: "New item. We should ship today.", tokens: nextTokens),
        ])
        XCTAssertEqual(outOfOrder.text, "New item. We should ship today.")
        XCTAssertEqual(outOfOrder.tokens.map(\.token), [" New", " item.", " We", " should", " ship", " today."])
        XCTAssertEqual(outOfOrder.tokens.map(\.startTime), [30.5, 31.0, 32.0, 32.5, 33.0, 33.5])
    }

    func testMergeOverlappingTranscriptsKeepsRepetitionOutsideSharedWindow() {
        let prevTokens = ["We", "should", "ship", "today."].enumerated().map { idx, word in
            TimedTranscriptToken(token: " " + word, startTime: 25.0 + Double(idx) * 0.5, endTime: 25.4 + Double(idx) * 0.5, confidence: 1)
        }
        let nextTokens = [
            TimedTranscriptToken(token: " Okay", startTime: 39.0, endTime: 39.4, confidence: 1),
            TimedTranscriptToken(token: " then.", startTime: 39.5, endTime: 39.9, confidence: 1),
            TimedTranscriptToken(token: " We", startTime: 40.0, endTime: 40.4, confidence: 1),
            TimedTranscriptToken(token: " should", startTime: 40.5, endTime: 40.9, confidence: 1),
            TimedTranscriptToken(token: " ship", startTime: 41.0, endTime: 41.4, confidence: 1),
            TimedTranscriptToken(token: " today.", startTime: 41.5, endTime: 41.9, confidence: 1),
        ]
        let merged = CohereTranscribeUtils.mergeOverlappingTranscriptsWithTimings([
            (text: "We should ship today.", tokens: prevTokens),
            (text: "Okay then. We should ship today.", tokens: nextTokens),
        ])
        XCTAssertEqual(merged.text, "We should ship today. Okay then. We should ship today.")
        XCTAssertEqual(merged.tokens.count, 10)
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
