import XCTest

@testable import Muesli

final class MeetingChunkTranscriptMergerTests: XCTestCase {
    func testMergeSortsChunksAndOffsetsTokenTiming() {
        let later = MeetingChunkTranscription(
            chunk: MeetingAudioChunk(
                index: 1,
                url: URL(fileURLWithPath: "/tmp/chunk-1.wav"),
                startTime: 12,
                duration: 4
            ),
            result: DetailedTranscriptionResult(
                text: "second chunk",
                duration: 4,
                tokens: [
                    TimedTranscriptToken(token: "second", startTime: 0.5, endTime: 1.0, confidence: 0.9)
                ]
            )
        )
        let earlier = MeetingChunkTranscription(
            chunk: MeetingAudioChunk(
                index: 0,
                url: URL(fileURLWithPath: "/tmp/chunk-0.wav"),
                startTime: 3,
                duration: 5
            ),
            result: DetailedTranscriptionResult(
                text: "first chunk",
                duration: 5,
                tokens: [
                    TimedTranscriptToken(token: "first", startTime: 1.0, endTime: 1.5, confidence: 0.95)
                ]
            )
        )

        let merged = MeetingChunkTranscriptMerger.merge([later, earlier])

        XCTAssertEqual(merged.text, "first chunk second chunk")
        XCTAssertEqual(merged.duration, 16)
        XCTAssertEqual(merged.tokens.map(\.token), ["first", "second"])
        XCTAssertEqual(merged.tokens[0].startTime, 4)
        XCTAssertEqual(merged.tokens[0].endTime, 4.5)
        XCTAssertEqual(merged.tokens[1].startTime, 12.5)
        XCTAssertEqual(merged.tokens[1].endTime, 13)
    }

    func testMergeDropsPartialTokensWhenAnyNonEmptyChunkLacksTimings() {
        let timedChunk = MeetingChunkTranscription(
            chunk: MeetingAudioChunk(
                index: 0,
                url: URL(fileURLWithPath: "/tmp/chunk-0.wav"),
                startTime: 0,
                duration: 10
            ),
            result: DetailedTranscriptionResult(
                text: "First section.",
                duration: 10,
                tokens: [
                    TimedTranscriptToken(token: " First", startTime: 0.5, endTime: 1.0, confidence: 1),
                    TimedTranscriptToken(token: " section.", startTime: 1.1, endTime: 1.6, confidence: 1),
                ]
            )
        )
        let untimedChunk = MeetingChunkTranscription(
            chunk: MeetingAudioChunk(
                index: 1,
                url: URL(fileURLWithPath: "/tmp/chunk-1.wav"),
                startTime: 10,
                duration: 10
            ),
            result: DetailedTranscriptionResult(
                text: "Second section.",
                duration: 10,
                tokens: []
            )
        )

        let merged = MeetingChunkTranscriptMerger.merge([timedChunk, untimedChunk])
        XCTAssertEqual(merged.text, "First section. Second section.")
        XCTAssertTrue(merged.tokens.isEmpty)

        let formatted = MeetingTranscriptFormatter.speakerTranscript(
            transcription: merged,
            diarizationSegments: [
                SpeakerDiarizationSegment(speakerID: "A", startTime: 0, endTime: 10, qualityScore: 1),
                SpeakerDiarizationSegment(speakerID: "B", startTime: 10, endTime: 20, qualityScore: 1),
            ],
            meetingStart: Date(timeIntervalSince1970: 0)
        )
        XCTAssertEqual(formatted, "First section. Second section.")
    }
}
