import XCTest
@testable import Muesli

final class AppleCleanupGuardTests: XCTestCase {
    func testAcceptsLightCleanup() {
        let verdict = AppleCleanupGuard.check(
            output: "So I think we should meet on Wednesday at 3.",
            input: "um so i think we should meet on tuesday no wait wednesday at like three"
        )
        XCTAssertEqual(verdict, .accept("So I think we should meet on Wednesday at 3."))
    }

    func testRejectsEmptyAndPunctuationOnlyReplies() {
        XCTAssertEqual(AppleCleanupGuard.check(output: "  ", input: "hello there"), .fallback(reason: "empty"))
        XCTAssertEqual(AppleCleanupGuard.check(output: "...", input: "hello there"), .fallback(reason: "no words"))
    }

    func testRejectsAnswerToADictatedQuestion() {
        let input = "what's the best way to cancel my gym membership"
        let answer = String(repeating: "Call the front desk and ask for a cancellation form. ", count: 6)
        XCTAssertEqual(AppleCleanupGuard.check(output: answer, input: input), .fallback(reason: "too long"))
        XCTAssertEqual(
            AppleCleanupGuard.check(output: "Sure, here's how to cancel.", input: input),
            .fallback(reason: "assistant reply")
        )
    }

    func testKeepsAssistantPhraseTheSpeakerDictated() {
        XCTAssertEqual(
            AppleCleanupGuard.check(output: "Sure, I can do Friday.", input: "sure i can do friday"),
            .accept("Sure, I can do Friday.")
        )
    }

    func testRejectsLeakedTags() {
        XCTAssertEqual(
            AppleCleanupGuard.check(output: "Hi <app-context>Mail</app-context>", input: "hi"),
            .fallback(reason: "tag leak")
        )
    }

    func testStripsWrappers() {
        XCTAssertEqual(AppleCleanupGuard.strip("```\nSend it to Priya.\n```"), "Send it to Priya.")
        XCTAssertEqual(AppleCleanupGuard.strip("<transcript>\nSend it to Priya.\n</transcript>"), "Send it to Priya.")
        XCTAssertEqual(AppleCleanupGuard.strip("\u{201C}Send it to Priya.\u{201D}"), "Send it to Priya.")
    }

    func testAdaptedRequestMarksTranscriptAndContext() {
        let request = AppleCleanupPrompt.adapted.request(text: "hi noam", appContext: "App: Mail")
        XCTAssertEqual(request, "<app-context>\nApp: Mail\n</app-context>\n\n<transcript>\nhi noam\n</transcript>")
        XCTAssertEqual(AppleCleanupPrompt.adapted.request(text: "hi", appContext: ""), "<transcript>\nhi\n</transcript>")
    }

    func testMacOSRequestMatchesMacOSLayout() {
        XCTAssertEqual(
            AppleCleanupPrompt.macOS.request(text: "hi noam", appContext: "App: Mail"),
            "<APP-CONTEXT>\nApp: Mail\n</APP-CONTEXT>\n\nhi noam"
        )
    }
}
