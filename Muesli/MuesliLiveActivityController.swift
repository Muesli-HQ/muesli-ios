@preconcurrency import ActivityKit
import Foundation

actor MuesliLiveActivityController {
    private var activity: Activity<MuesliLiveActivityAttributes>?
    private var stoppedSessionIDs = BoundedRecentSessionIDs(capacity: 256)
    private var endedSessionIDs = BoundedRecentSessionIDs(capacity: 256)

    /// App Intents needs the ActivityKit identifier, not our recording UUID.
    func activeIdentifier(for sessionID: UUID) -> String? {
        guard let activity,
              activity.attributes.sessionID == sessionID.uuidString,
              activity.activityState == .active || activity.activityState == .stale
        else { return nil }
        return activity.id
    }

    @discardableResult
    func start(session: RecordingSession, requestID: UUID?, phase: String, detail: String) async -> Bool {
        guard !endedSessionIDs.contains(session.id) else {
            KeyboardDiagnosticsLog.record("liveActivity.skipped", [
                "kind": session.kind.title, "reason": "sessionAlreadyEnded"
            ])
            return false
        }
        guard MuesliPreferences.liveActivitiesEnabled(for: session.kind) else {
            KeyboardDiagnosticsLog.record("liveActivity.skipped", [
                "kind": session.kind.title, "reason": "disabledInSettings"
            ])
            await endActivities(for: session.kind, phase: "Off", detail: "Live Activities disabled")
            return false
        }
        guard ActivityAuthorizationInfo().areActivitiesEnabled else {
            KeyboardDiagnosticsLog.record("liveActivity.skipped", [
                "kind": session.kind.title, "reason": "disabledBySystem"
            ])
            return false
        }

        await endInactiveActivities(keeping: session.id)
        guard !endedSessionIDs.contains(session.id) else { return false }
        activity = resolvedActivity(for: session)
        if activity != nil {
            await update(phase: phase, detail: detail, session: session)
            return true
        }

        let attributes = MuesliLiveActivityAttributes(
            sessionID: session.id.uuidString,
            requestID: requestID?.uuidString,
            kind: session.kind.title,
            offersStopControl: session.kind.liveActivityOffersStopControl,
            // Action Button captures run with Muesli in the background, so the
            // Island is the only sign the mic is on. Meetings get it too.
            showsDictationWaveform: ActionButtonCaptureSource.isActionButton(session.source)
        )
        let content = ActivityContent(
            state: contentState(phase: phase, detail: detail, session: session),
            staleDate: nil
        )

        do {
            activity = try Activity.request(attributes: attributes, content: content, pushType: nil)
            KeyboardDiagnosticsLog.record("liveActivity.started", ["kind": session.kind.title])
            return true
        } catch {
            // iOS refuses Activity.request from a backgrounded app. A keyboard
            // dictation starts while the host app is in front, so this is the
            // expected failure if that restriction applies.
            KeyboardDiagnosticsLog.record("liveActivity.failed", [
                "kind": session.kind.title,
                "error": String(describing: error)
            ])
            await AppTelemetry.failure(
                "live_activity_failed",
                domain: .liveActivity,
                stage: "request",
                error: error,
                parameters: ["session_kind": session.kind.title]
            )
            return false
        }
    }

    func update(phase: String, detail: String, session: RecordingSession) async {
        guard MuesliPreferences.liveActivitiesEnabled(for: session.kind) else {
            await endActivities(for: session.kind, phase: "Off", detail: "Live Activities disabled")
            return
        }
        activity = resolvedActivity(for: session)
        guard let activity else { return }
        var state = contentState(phase: phase, detail: detail, session: session)
        // Keep the live envelope when a dictation becomes a long voice note.
        // Processing and terminal states deliberately discard it.
        if state.isCapturingAudio && activity.content.state.isCapturingAudio {
            state.waveform = activity.content.state.waveform
        }
        await activity.update(ActivityContent(state: state, staleDate: nil))
    }

    /// Publish the acknowledged Stop before the LiveActivityIntent returns to
    /// SpringBoard. Do not replace a newer completion/copy state.
    func finishCapturePresentation(sessionID: UUID) async {
        stoppedSessionIDs.insert(sessionID)
        guard let activity,
              activity.attributes.sessionID == sessionID.uuidString,
              activity.content.state.isCapturingAudio else { return }
        var state = activity.content.state
        state.phase = "Transcribing"
        state.detail = "Processing recording"
        state.accent = "blue"
        state.waveform = nil
        await activity.update(ActivityContent(state: state, staleDate: nil))
    }

    /// Meter updates only change the current recording's envelope. A late meter
    /// task cannot restore Listening after Stop, transcription, or cancellation.
    func updateWaveform(_ samples: [Double], sessionID: UUID) async {
        guard !Task.isCancelled,
              !endedSessionIDs.contains(sessionID),
              !stoppedSessionIDs.contains(sessionID),
              let activity,
              activity.attributes.sessionID == sessionID.uuidString,
              activity.attributes.showsDictationWaveform == true,
              activity.activityState == .active || activity.activityState == .stale,
              activity.content.state.isCapturingAudio
        else { return }
        var state = activity.content.state
        state.waveform = MuesliLiveActivityWaveform.bars(samples)
        await activity.update(ActivityContent(state: state, staleDate: nil))
    }

    /// Show an actionable completion briefly in the Island, then retain it on
    /// the Lock Screen. No transcript text is put in the URL or widget state.
    func offerForegroundCopy(
        session: RecordingSession,
        requestID: UUID,
        displayDuration: Duration = .seconds(10),
        onPublished: (@MainActor @Sendable () -> Void)? = nil
    ) async {
        guard !endedSessionIDs.contains(session.id),
              let current = resolvedActivity(for: session),
              let url = URL(string: "\(MuesliAppConstants.urlScheme)://copy-dictation/\(requestID.uuidString)") else { return }
        var state = contentState(phase: "Ready to copy", detail: "Open Muesli to copy, then paste", session: session)
        state.copyURL = url
        let content = ActivityContent(state: state, staleDate: Date.now.addingTimeInterval(120))
        await current.update(content)
        // A caller can release its background allowance and acknowledge
        // publication without waiting through the presentation window.
        await onPublished?()
        // Production callers retain their transcription allowance during the
        // default short window; the simulator releases its allowance above.
        try? await Task.sleep(for: displayDuration)
        guard !endedSessionIDs.contains(session.id), current.activityState == .active else { return }
        endedSessionIDs.insert(session.id)
        await current.end(content, dismissalPolicy: .after(Date.now.addingTimeInterval(120)))
        if activity?.id == current.id { activity = nil }
    }

    func end(phase: String, detail: String, session: RecordingSession, dismissal: ActivityUIDismissalPolicy = .default) async {
        endedSessionIDs.insert(session.id)
        guard let resolvedActivity = resolvedActivity(for: session) else { return }
        await resolvedActivity.end(
            ActivityContent(
                state: contentState(phase: phase, detail: detail, session: session),
                staleDate: nil
            ),
            dismissalPolicy: dismissal
        )
        if activity?.attributes.sessionID == session.id.uuidString {
            activity = nil
        }
    }

    /// Clear leftovers from earlier sessions. The session being started keeps
    /// its own activity: an Action Button intent may already have returned that
    /// activity's identifier, and ending it makes iOS's policy check assert.
    func endInactiveActivities(keeping sessionID: UUID? = nil) async {
        for visibleActivity in Activity<MuesliLiveActivityAttributes>.activities
            where LiveActivityCleanupPolicy.shouldEndBeforeStarting(
                activitySessionID: visibleActivity.attributes.sessionID,
                phase: visibleActivity.content.state.phase,
                startingSessionID: sessionID
            ) {
            await visibleActivity.end(
                ActivityContent(
                    state: MuesliLiveActivityAttributes.ContentState(
                        title: visibleActivity.content.state.title,
                        phase: "Ended",
                        detail: "Session ended",
                        startedAt: visibleActivity.content.state.startedAt,
                        accent: "blue"
                    ),
                    staleDate: nil
                ),
                dismissalPolicy: .immediate
            )

            if visibleActivity.id == activity?.id {
                activity = nil
            }
        }
    }

    func endAllActivities(phase: String = "Ended", detail: String = "Session ended") async {
        for visibleActivity in Activity<MuesliLiveActivityAttributes>.activities {
            await visibleActivity.end(
                ActivityContent(
                    state: MuesliLiveActivityAttributes.ContentState(
                        title: visibleActivity.content.state.title,
                        phase: phase,
                        detail: detail,
                        startedAt: visibleActivity.content.state.startedAt,
                        accent: "blue"
                    ),
                    staleDate: nil
                ),
                dismissalPolicy: .immediate
            )

            if visibleActivity.id == activity?.id {
                activity = nil
            }
        }
    }

    func endDisabledActivities() async {
        if !MuesliPreferences.liveActivitiesForDictationsEnabled {
            await endActivities(forKinds: [.quickDictation, .keyboardDictation])
        }
        if !MuesliPreferences.liveActivitiesForMeetingsEnabled {
            await endActivities(forKinds: [.meeting])
        }
    }

    private func endActivities(for kind: RecordingSessionKind, phase: String, detail: String) async {
        await endActivities(forKinds: [kind], phase: phase, detail: detail)
    }

    private func endActivities(
        forKinds kinds: [RecordingSessionKind],
        phase: String = "Off",
        detail: String = "Live Activities disabled"
    ) async {
        let enabledKindTitles = Set(kinds.map(\.title))
        for visibleActivity in Activity<MuesliLiveActivityAttributes>.activities
            where enabledKindTitles.contains(visibleActivity.attributes.kind) {
            await visibleActivity.end(
                ActivityContent(
                    state: MuesliLiveActivityAttributes.ContentState(
                        title: visibleActivity.attributes.kind,
                        phase: phase,
                        detail: detail,
                        startedAt: .now,
                        accent: "blue"
                    ),
                    staleDate: nil
                ),
                dismissalPolicy: .immediate
            )

            if visibleActivity.id == activity?.id {
                activity = nil
            }
        }
    }

    private func contentState(phase: String, detail: String, session: RecordingSession) -> MuesliLiveActivityAttributes.ContentState {
        var state = MuesliLiveActivityAttributes.ContentState(
            title: session.title ?? session.kind.title,
            phase: phase,
            detail: detail,
            startedAt: session.startedAt ?? session.createdAt,
            accent: accent(for: phase)
        )
        if session.kind == .meeting {
            state.openURL = URL(string: "\(MuesliAppConstants.urlScheme)://\(MuesliAppConstants.meetingHost)/\(session.id.uuidString)")
        }
        return state
    }

    private func existingActivity(for session: RecordingSession) -> Activity<MuesliLiveActivityAttributes>? {
        Activity<MuesliLiveActivityAttributes>.activities.first {
            $0.attributes.sessionID == session.id.uuidString
        }
    }

    private func resolvedActivity(for session: RecordingSession) -> Activity<MuesliLiveActivityAttributes>? {
        if let activity, activity.attributes.sessionID == session.id.uuidString {
            return activity
        }

        return existingActivity(for: session)
    }

    private func accent(for phase: String) -> String {
        switch phase.lowercased() {
        case "listening", "recording":
            "blue"
        case "transcribing":
            "green"
        default:
            "blue"
        }
    }
}

struct BoundedRecentSessionIDs {
    private let capacity: Int
    private var membership = Set<UUID>()
    private var insertionOrder: [UUID] = []
    private var evictionIndex = 0

    init(capacity: Int) {
        precondition(capacity > 0)
        self.capacity = capacity
    }

    func contains(_ sessionID: UUID) -> Bool {
        membership.contains(sessionID)
    }

    mutating func insert(_ sessionID: UUID) {
        guard membership.insert(sessionID).inserted else { return }
        guard insertionOrder.count == capacity else {
            insertionOrder.append(sessionID)
            return
        }

        membership.remove(insertionOrder[evictionIndex])
        insertionOrder[evictionIndex] = sessionID
        evictionIndex = (evictionIndex + 1) % capacity
    }
}

enum LiveActivityCleanupPolicy {
    static func shouldEndBeforeStarting(activitySessionID: String, phase: String, startingSessionID: UUID?) -> Bool {
        if let startingSessionID, activitySessionID == startingSessionID.uuidString { return false }
        return !isActiveSessionPhase(phase)
    }

    static func isActiveSessionPhase(_ phase: String) -> Bool {
        switch phase.lowercased() {
        case "ready", "listening", "recording", "notepad", "long voice note", "transcribing":
            true
        default:
            false
        }
    }
}
