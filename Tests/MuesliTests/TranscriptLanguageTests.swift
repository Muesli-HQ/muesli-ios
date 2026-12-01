@preconcurrency import WhisperKit
import XCTest
@testable import Muesli

/// Issue #32: German speech came back as English text and English summaries.
final class TranscriptLanguageTests: XCTestCase {
    func testMultilingualWhisperDetectsTheSpokenLanguage() throws {
        let options = try XCTUnwrap(WhisperKitTranscriptionRuntime.decodingOptions(isMultilingual: true))
        XCTAssertTrue(options.detectLanguage)
        XCTAssertNil(options.language, "A fixed language would override detection")
        XCTAssertEqual(options.task, .transcribe, "Never translate to English")
    }

    func testEnglishOnlyWhisperKeepsTheDefaultOptions() {
        XCTAssertNil(WhisperKitTranscriptionRuntime.decodingOptions(isMultilingual: false))
    }

    func testSummaryAndTitleFollowTheTranscriptLanguage() {
        XCTAssertTrue(MeetingSummaryClient.baseSummaryInstructions.contains("same language as the transcript"))
        XCTAssertTrue(MeetingSummaryClient.titleInstructions.contains("same language as the transcript"))
        // Headings and the empty-section placeholder must not stay English.
        XCTAssertTrue(MeetingSummaryClient.baseSummaryInstructions.contains("translate them"))
        XCTAssertTrue(MeetingSummaryClient.baseSummaryInstructions.contains("\"None noted.\" in that language"))
    }
}
