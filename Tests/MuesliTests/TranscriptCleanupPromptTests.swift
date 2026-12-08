import XCTest
@testable import Muesli

final class TranscriptCleanupPromptTests: XCTestCase {
    func testModelInputMatchesTrainingLayout() {
        let input = TranscriptCleanupPrompt.modelInput("hi noam")
        XCTAssertTrue(input.hasPrefix("<|im_start|>user\nClean up speech-to-text transcription."))
        XCTAssertTrue(input.hasSuffix("Preserve the speaker's original phrasing.\n\nhi noam<|im_end|>\n<|im_start|>assistant\n<think>\n\n</think>\n\n"))
    }

    func testEveryModelInputStartsWithTheSharedPrefix() {
        XCTAssertTrue(TranscriptCleanupPrompt.modelInput("hi").hasPrefix(TranscriptCleanupPrompt.sharedPrefix))
        XCTAssertTrue(TranscriptCleanupPrompt.modelInput("hi", appContext: "App: Mail").hasPrefix(TranscriptCleanupPrompt.sharedPrefix))
    }

    func testModelInputIncludesAppContext() {
        let input = TranscriptCleanupPrompt.modelInput("hi noam", appContext: "App: Mail")
        XCTAssertTrue(input.contains("<APP-CONTEXT>\nApp: Mail\n</APP-CONTEXT>\n\nhi noam<|im_end|>"))
    }

    func testAcceptsCleanedText() {
        let verdict = TranscriptCleanupPrompt.check(
            "So I think we should meet on Wednesday at 3.<|im_end|>",
            input: "um so i think we should meet on tuesday no wait wednesday at like three"
        )
        XCTAssertEqual(verdict, .init(text: "So I think we should meet on Wednesday at 3.", didFallback: false))
    }

    func testKeepsInputWhenGenerationWasCutOff() {
        let verdict = TranscriptCleanupPrompt.check("Send it", input: "send it to priya", generationCompleted: false)
        XCTAssertEqual(verdict, .init(text: "send it to priya", didFallback: true))
    }

    func testKeepsInputForEmptyOrPlaceholderReplies() {
        XCTAssertTrue(TranscriptCleanupPrompt.check("  ", input: "hello there").didFallback)
        XCTAssertTrue(TranscriptCleanupPrompt.check("...", input: "hello there").didFallback)
    }

    func testKeepsInputForAssistantStyleReplies() {
        let verdict = TranscriptCleanupPrompt.check(
            "The user is asking how to cancel a gym membership.",
            input: "how do i cancel my gym membership"
        )
        XCTAssertTrue(verdict.didFallback)
    }

    func testKeepsInputWhenReplyIsMuchLonger() {
        let answer = String(repeating: "Call the front desk and ask for a cancellation form. ", count: 6)
        XCTAssertTrue(TranscriptCleanupPrompt.check(answer, input: "cancel my gym membership").didFallback)
    }

    func testStripsThinkBlocksAndFences() {
        XCTAssertEqual(
            TranscriptCleanupPrompt.check("<think>\nhmm\n</think>\n```\nSend it to Priya.\n```", input: "send it to priya").text,
            "Send it to Priya."
        )
    }

    func testStripsLeakedModelMarker() {
        XCTAssertEqual(TranscriptCleanupPrompt.check("model\nSend it to Priya.", input: "send it to priya").text, "Send it to Priya.")
        XCTAssertEqual(
            TranscriptCleanupPrompt.check("model\nNumber two.", input: "model number two").text,
            "model\nNumber two."
        )
    }

    func testKeepsAHeadingTheUserDictated() {
        XCTAssertEqual(
            TranscriptCleanupPrompt.check("Output: Send the revised agenda.", input: "output: send the revised agenda").text,
            "Output: Send the revised agenda."
        )
        XCTAssertEqual(TranscriptCleanupPrompt.check("Output: Send it to Priya.", input: "send it to priya").text, "Send it to Priya.")
    }

    func testKeepsInputWhenTheModelAnswersInsteadOfCleaning() {
        let input = "what time is the next train to boston"
        XCTAssertTrue(TranscriptCleanupPrompt.check("I don't have access to train schedules.", input: input).didFallback)
        XCTAssertFalse(TranscriptCleanupPrompt.check("What time is the next train to Boston?", input: input).didFallback)
    }
}
