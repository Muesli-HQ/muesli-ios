import XCTest

final class DictationModelsTests: XCTestCase {
    func testDictationResultRoundTripsThroughJSON() throws {
        let requestID = UUID()
        let result = DictationResult(
            requestID: requestID,
            text: "Hello from Muesli",
            engineIdentifier: "test-engine",
            source: "macos"
        )

        let data = try JSONEncoder().encode(result)
        let decoded = try JSONDecoder().decode(DictationResult.self, from: data)

        XCTAssertEqual(decoded.requestID, requestID)
        XCTAssertEqual(decoded.text, "Hello from Muesli")
        XCTAssertEqual(decoded.engineIdentifier, "test-engine")
        XCTAssertEqual(decoded.source, "macos")
    }

    func testDictationResultDecodesWithoutSource() throws {
        let requestID = UUID()
        let data = """
        {
          "id": "\(UUID().uuidString)",
          "requestID": "\(requestID.uuidString)",
          "text": "Legacy dictation",
          "createdAt": 740000000,
          "engineIdentifier": "icloud"
        }
        """.data(using: .utf8)!

        let decoded = try JSONDecoder().decode(DictationResult.self, from: data)

        XCTAssertEqual(decoded.requestID, requestID)
        XCTAssertEqual(decoded.text, "Legacy dictation")
        XCTAssertNil(decoded.source)
    }

    func testSyncOriginClassifiesLocalSourcesAsThisIPhone() {
        XCTAssertEqual(SyncOrigin.classify(source: nil), .thisIPhone)
        XCTAssertEqual(SyncOrigin.classify(source: "ios"), .thisIPhone)
        XCTAssertEqual(SyncOrigin.classify(source: "iPhone"), .thisIPhone)
        XCTAssertEqual(SyncOrigin.classify(source: "app"), .thisIPhone)
        XCTAssertEqual(SyncOrigin.classify(source: "keyboard"), .thisIPhone)
        XCTAssertEqual(SyncOrigin.classify(source: "keyboard_inline"), .thisIPhone)
        for source in ["action_button", "action_button_clipboard"] {
            XCTAssertEqual(SyncOrigin.classify(source: source), .thisIPhone)
            XCTAssertEqual(SyncOrigin.classify(source: source, importedFromCloud: true), .thisIPhone)
            let result = DictationResult(requestID: UUID(), text: "Test", engineIdentifier: "local", source: source)
            XCTAssertEqual(result.syncOrigin, .thisIPhone)
        }
    }

    func testSyncOriginClassifiesRemoteSourcesAsFromMac() {
        let macMeetingRecordName = "meeting-\(UUID().uuidString)"
        XCTAssertEqual(SyncOrigin.classify(source: "macos"), .fromMac)
        XCTAssertEqual(SyncOrigin.classify(source: "meeting"), .fromMac)
        XCTAssertEqual(SyncOrigin.classify(source: nil, engineIdentifier: "icloud"), .fromMac)
        XCTAssertEqual(SyncOrigin.classify(source: nil, cloudRecordName: "meeting-123"), .fromMac)
        XCTAssertEqual(SyncOrigin.classify(source: "ios", cloudRecordName: macMeetingRecordName), .fromMac)
        XCTAssertEqual(SyncOrigin.classify(source: nil, importedFromCloud: true), .fromMac)
    }

    func testRecordingSessionSyncOriginUsesCloudRecordNameBeforeStaleSource() {
        let session = RecordingSession(
            kind: .meeting,
            engineIdentifier: nil,
            source: "ios",
            cloudRecordName: "meeting-\(UUID().uuidString)"
        )

        XCTAssertEqual(session.syncOrigin, .fromMac)
    }

    func testSyncOriginClassifiesWatchSourcesAsThisAppleWatch() {
        for source in ["watch", "WATCH", " watch-remote-iphone ", "watch-remote-iphone"] {
            XCTAssertEqual(SyncOrigin.classify(source: source), .thisAppleWatch)
            XCTAssertEqual(SyncOrigin.classify(source: source, importedFromCloud: true), .thisAppleWatch)
            let result = DictationResult(requestID: UUID(), text: "Watch note", engineIdentifier: "local", source: source)
            XCTAssertEqual(result.syncOrigin, .thisAppleWatch)
            let session = RecordingSession(kind: .meeting, source: source)
            XCTAssertEqual(session.syncOrigin, .thisAppleWatch)
        }

        let watchMicSession = RecordingSession(kind: .meeting, source: "watch")
        let remoteMicSession = RecordingSession(kind: .meeting, source: "watch-remote-iphone")
        XCTAssertFalse(watchMicSession.isWatchRemoteIPhone)
        XCTAssertTrue(remoteMicSession.isWatchRemoteIPhone)

        let remoteResult = DictationResult(requestID: UUID(), text: "Remote", engineIdentifier: "local", source: "watch-remote-iphone")
        XCTAssertTrue(remoteResult.isWatchRemoteIPhone)

        let longText = String(repeating: "a", count: 750)
        XCTAssertEqual(
            PersistedWatchHistorySummary.boundedPreview(longText, kind: .quickDictation).count,
            PersistedWatchHistorySummary.transcriptPreviewLimit
        )
        XCTAssertEqual(
            PersistedWatchHistorySummary.boundedPreview(longText, kind: .meeting),
            ""
        )
    }

    func testFillerWordFilterRemovesCommonDisfluencies() {
        let filtered = FillerWordFilter.apply("um you know, muesli is kind of working")

        XCTAssertEqual(filtered, "Muesli is kind of working")
    }

    func testFillerWordFilterHandlesPunctuationAroundFillers() {
        XCTAssertEqual(FillerWordFilter.apply("Um, so we should, uh, meet tomorrow."), "So we should meet tomorrow.")
        XCTAssertEqual(FillerWordFilter.apply("It works. Um, let's ship it."), "It works. Let's ship it.")
        XCTAssertEqual(FillerWordFilter.apply("And then, um."), "And then.")
        XCTAssertEqual(FillerWordFilter.apply("Is that right, uh?"), "Is that right?")
        XCTAssertEqual(FillerWordFilter.apply("Hmm, umm, I mean, let's go"), "Let's go")
    }

    func testFillerWordFilterRemovesCommaPhrasesOnly() {
        XCTAssertEqual(FillerWordFilter.apply("It was, like, huge and I like it."), "It was huge and I like it.")
        XCTAssertEqual(FillerWordFilter.apply("Do you know where it is?"), "Do you know where it is?")
        XCTAssertEqual(FillerWordFilter.apply("What I mean is simple."), "What I mean is simple.")
    }

    func testFillerWordFilterKeepsContentWords() {
        XCTAssertEqual(FillerWordFilter.apply("What kind of car is it, sort of red?"), "What kind of car is it, sort of red?")
        XCTAssertEqual(FillerWordFilter.apply("Uh-huh, that's right. Mhm."), "Uh-huh, that's right. Mhm.")
        XCTAssertEqual(FillerWordFilter.apply("Take him to the ER near UM hospital."), "Take him to the ER near UM hospital.")
        XCTAssertEqual(FillerWordFilter.apply("The drummer said ahoy to Umar."), "The drummer said ahoy to Umar.")
    }

    func testFillerWordFilterKeepsMeasurementsAndListCommas() {
        XCTAssertEqual(FillerWordFilter.apply("Cut it to 5 mm."), "Cut it to 5 mm.")
        XCTAssertEqual(FillerWordFilter.apply("Mmm, that works."), "That works.")
        XCTAssertEqual(FillerWordFilter.apply("Invite Alice, um, Bob, and Carol."), "Invite Alice, Bob, and Carol.")
        XCTAssertEqual(FillerWordFilter.apply("We should, uh, meet tomorrow, then rest."), "We should meet tomorrow, then rest.")
    }

    func testFillerWordFilterRemovesRepeatedAndAdjacentPhrases() {
        XCTAssertEqual(FillerWordFilter.apply("You know, you know, you know, you know, go."), "Go.")
        XCTAssertEqual(FillerWordFilter.apply("It was, um, like, huge."), "It was huge.")
        XCTAssertEqual(FillerWordFilter.apply("It was, you know, I mean, fine."), "It was fine.")
    }

    func testFillerWordFilterKeepsLineBreaks() {
        XCTAssertEqual(FillerWordFilter.apply("First line\num, second line"), "First line\nSecond line")
    }

    func testCustomWordMatcherAppliesPhraseReplacement() {
        // Same rules as the Mac: one-edit slips are fixed, two-edit ones need an alias.
        let fuzzy = [CustomWord(word: "muesli")]
        XCTAssertEqual(CustomWordMatcher.apply(text: "I use muesly on iOS", customWords: fuzzy), "I use muesli on iOS")
        XCTAssertEqual(CustomWordMatcher.apply(text: "I use musely on iOS", customWords: fuzzy), "I use musely on iOS")

        let seeded = [CustomWord(word: "muesli", aliases: ["musely"])]
        XCTAssertEqual(CustomWordMatcher.apply(text: "I use musely on iOS", customWords: seeded), "I use muesli on iOS")
    }

    func testCustomWordMatcherPreservesPhrasePunctuation() {
        let corrected = CustomWordMatcher.apply(
            text: "This uses parakeet v three.",
            customWords: [
                CustomWord(word: "parakeet v three", replacement: "Parakeet v3")
            ]
        )

        XCTAssertEqual(corrected, "This uses Parakeet v3.")
    }
}
