@preconcurrency import ActivityKit
import XCTest
@testable import Muesli

final class LiveActivityCleanupPolicyTests: XCTestCase {
    /// TestFlight crashes on 0.1.11 and 0.1.12: an Action Button meeting created a
    /// "Preparing" activity, then the follow-up start ended it as inactive while the
    /// intent was returning that activity's identifier. iOS asserted in
    /// `verifySystemPolicyWith(intent:output:)`.
    func testStartingSessionKeepsItsOwnPreparingActivity() {
        let sessionID = UUID()
        XCTAssertFalse(LiveActivityCleanupPolicy.shouldEndBeforeStarting(
            activitySessionID: sessionID.uuidString,
            phase: "Preparing",
            startingSessionID: sessionID
        ))
    }

    func testLeftoverActivityFromAnotherSessionIsStillCleared() {
        XCTAssertTrue(LiveActivityCleanupPolicy.shouldEndBeforeStarting(
            activitySessionID: UUID().uuidString,
            phase: "Preparing",
            startingSessionID: UUID()
        ))
        XCTAssertTrue(LiveActivityCleanupPolicy.shouldEndBeforeStarting(
            activitySessionID: UUID().uuidString,
            phase: "Failed",
            startingSessionID: nil
        ))
    }

    func testActiveActivitiesFromOtherSessionsAreLeftAlone() {
        for phase in ["Ready", "Listening", "Recording", "Notepad", "Long voice note", "Transcribing"] {
            XCTAssertFalse(LiveActivityCleanupPolicy.shouldEndBeforeStarting(
                activitySessionID: UUID().uuidString,
                phase: phase,
                startingSessionID: UUID()
            ), phase)
        }
    }
}

/// Runs against real ActivityKit in the simulator-hosted test app.
final class MeetingLiveActivityReuseTests: XCTestCase {
    func testRecordingStartKeepsThePreparingActivityTheIntentReturned() async throws {
        try XCTSkipUnless(ActivityAuthorizationInfo().areActivitiesEnabled, "Live Activities unavailable on this destination")
        try XCTSkipUnless(MuesliPreferences.liveActivitiesEnabled(for: .meeting), "Meeting Live Activities disabled")
        let controller = MuesliLiveActivityController()
        await controller.endAllActivities()
        let session = Muesli.RecordingSession(kind: .meeting, title: "Action Button meeting")

        let preparing = await controller.start(session: session, requestID: nil, phase: "Preparing", detail: "Preparing a meeting recording")
        XCTAssertTrue(preparing)
        let identifier = await controller.activeIdentifier(for: session.id)
        let returnedToIntent = try XCTUnwrap(identifier)

        // The pre-fix follow-up start ended "Preparing" as inactive and requested a new activity.
        _ = await controller.start(session: session, requestID: nil, phase: "Recording", detail: "Meeting recording in progress")

        let current = Activity<MuesliLiveActivityAttributes>.activities.filter { $0.attributes.sessionID == session.id.uuidString }
        XCTAssertEqual(current.map(\.id), [returnedToIntent], "The activity returned to iOS must stay the session's only activity")
        XCTAssertEqual(current.first?.activityState, .active)
        var phase = current.first?.content.state.phase
        for _ in 0..<20 where phase != "Recording" {
            try await Task.sleep(for: .milliseconds(100))
            phase = Activity<MuesliLiveActivityAttributes>.activities.first { $0.id == returnedToIntent }?.content.state.phase
        }
        XCTAssertEqual(phase, "Recording")
        await controller.endAllActivities()
    }
}
