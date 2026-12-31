import AVFoundation
import Foundation
import WatchShared
import XCTest
@testable import Muesli

@MainActor
final class MeetingAndVoiceNoteReprocessTests: XCTestCase {
    private typealias Transcript = Muesli.Transcript
    private typealias RecordingSession = Muesli.RecordingSession
    private typealias DictationResult = Muesli.DictationResult

    // MARK: - Meeting Re-summarize / Generate Summary

    func testGenerateSummaryFromNotStartedPopulatesSummaryUpdatesDefaultTitleAndMarksSyncDirty() async throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let store = Muesli.SharedStore(containerURL: directory)
        let sessionID = UUID()
        let transcript = Transcript(
            sessionID: sessionID,
            text: "We decided to launch Watch Companion Build 4 this Friday.",
            engineIdentifier: "parakeet",
            speakerTranscript: "[00:00] Speaker 1: We decided to launch Watch Companion Build 4 this Friday.",
            summaryText: nil,
            diarizationState: .completed,
            summaryState: .notStarted
        )
        let session = RecordingSession(
            id: sessionID,
            kind: .meeting,
            title: "Untitled Meeting",
            createdAt: Date(timeIntervalSince1970: 1_000),
            startedAt: Date(timeIntervalSince1970: 1_000),
            endedAt: Date(timeIntervalSince1970: 1_060),
            phase: .completed,
            transcriptID: transcript.id,
            engineIdentifier: "parakeet",
            manualNotes: "Confirm TestFlight notes"
        )
        try store.saveTranscript(transcript)
        try store.saveSession(session)

        let capturedInput = LockedBox<(transcript: String, manualNotes: String?)?>(nil)
        let coordinator = DictationCoordinator(store: store, watchRuntime: makeNoopWatchRuntime(store: store))
        coordinator.meetingSummarizerOverride = { source, _, manualNotes, _ in
            capturedInput.withLock { $0 = (source, manualNotes) }
            return MeetingSummaryResult(
                notes: "## Decisions\n- Launch Watch Companion Build 4 Friday.",
                title: "Watch Build 4 Launch Plan",
                backend: .openRouter,
                model: "openrouter/free"
            )
        }

        XCTAssertTrue(coordinator.canResummarizeMeeting(session))
        coordinator.resummarizeMeeting(sessionID: sessionID)

        try await waitUntil {
            !coordinator.isResummarizingMeeting(sessionID)
                && (try? store.transcript(for: sessionID))?.summaryState == .completed
        }

        let input = try XCTUnwrap(capturedInput.withLock { $0 })
        XCTAssertTrue(input.transcript.contains("Speaker 1"))
        XCTAssertEqual(input.manualNotes, "Confirm TestFlight notes")

        let updatedTranscript = try XCTUnwrap(try store.transcript(for: sessionID))
        XCTAssertEqual(updatedTranscript.summaryState, .completed)
        XCTAssertEqual(updatedTranscript.summaryText, "## Decisions\n- Launch Watch Companion Build 4 Friday.")
        XCTAssertEqual(updatedTranscript.summaryBackend, MeetingSummaryBackend.openRouter.rawValue)
        XCTAssertEqual(updatedTranscript.summaryModel, "openrouter/free")
        XCTAssertNil(updatedTranscript.summaryErrorMessage)

        let updatedSession = try XCTUnwrap(try store.recordingSession(id: sessionID))
        XCTAssertEqual(updatedSession.title, "Watch Build 4 Launch Plan")
        XCTAssertFalse((try store.textRecordsNeedingSync()).isEmpty)
    }

    func testRetrySummaryFromFailedClearsErrorAndCompletes() async throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let store = Muesli.SharedStore(containerURL: directory)
        let sessionID = UUID()
        let transcript = Transcript(
            sessionID: sessionID,
            text: "Follow up on billing migration next Tuesday.",
            engineIdentifier: "tinyasr",
            summaryText: "## Summary failed\n\nMeeting: Meeting\n\nOffline.",
            summaryState: .failed,
            summaryBackend: MeetingSummaryBackend.openAI.rawValue,
            summaryModel: "gpt-6.1-sol",
            summaryErrorMessage: "Network offline"
        )
        let session = RecordingSession(
            id: sessionID,
            kind: .meeting,
            title: "Meeting",
            phase: .completed,
            transcriptID: transcript.id,
            engineIdentifier: "tinyasr"
        )
        try store.saveTranscript(transcript)
        try store.saveSession(session)

        XCTAssertFalse(DictationCoordinator.hasValidMeetingSummary(transcript))

        let coordinator = DictationCoordinator(store: store, watchRuntime: makeNoopWatchRuntime(store: store))
        coordinator.meetingSummarizerOverride = { _, _, _, _ in
            MeetingSummaryResult(
                notes: "## Action Items\n- Follow up on billing migration Tuesday.",
                title: "Billing Migration Follow-Up",
                backend: .openAI,
                model: "gpt-6.1-sol"
            )
        }

        coordinator.resummarizeMeeting(sessionID: sessionID)

        try await waitUntil {
            !coordinator.isResummarizingMeeting(sessionID)
                && (try? store.transcript(for: sessionID))?.summaryState == .completed
        }

        let updated = try XCTUnwrap(try store.transcript(for: sessionID))
        XCTAssertEqual(updated.summaryState, .completed)
        XCTAssertNil(updated.summaryErrorMessage)
        XCTAssertTrue(DictationCoordinator.hasValidMeetingSummary(updated))
        XCTAssertEqual(try store.recordingSession(id: sessionID)?.title, "Billing Migration Follow-Up")
    }

    func testResummarizeFromCompletedPreservesCustomTitleAndPreservesPriorSummaryOnFailure() async throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let store = Muesli.SharedStore(containerURL: directory)
        let sessionID = UUID()
        let initialSummary = "## Initial Notes\n- Shipped v1."
        let transcript = Transcript(
            sessionID: sessionID,
            text: "We reviewed Q4 goals and added mobile onboarding tasks.",
            engineIdentifier: "parakeet",
            summaryText: initialSummary,
            summaryState: .completed,
            summaryBackend: MeetingSummaryBackend.anthropic.rawValue,
            summaryModel: "claude-sonnet-5-5"
        )
        let session = RecordingSession(
            id: sessionID,
            kind: .meeting,
            title: "My Custom Q4 Sync",
            phase: .completed,
            transcriptID: transcript.id,
            engineIdentifier: "parakeet"
        )
        try store.saveTranscript(transcript)
        try store.saveSession(session)

        let coordinator = DictationCoordinator(store: store, watchRuntime: makeNoopWatchRuntime(store: store))

        // 1. Failing regeneration must preserve existing valid summaryText & custom title.
        struct SimulatedSummaryError: LocalizedError {
            var errorDescription: String? { "Rate limit exceeded" }
        }
        coordinator.meetingSummarizerOverride = { _, _, _, _ in
            throw SimulatedSummaryError()
        }

        coordinator.resummarizeMeeting(sessionID: sessionID)
        try await waitUntil {
            !coordinator.isResummarizingMeeting(sessionID)
                && (try? store.transcript(for: sessionID))?.summaryState == .failed
        }

        let failedTranscript = try XCTUnwrap(try store.transcript(for: sessionID))
        XCTAssertEqual(failedTranscript.summaryState, .failed)
        XCTAssertEqual(failedTranscript.summaryErrorMessage, "Rate limit exceeded")
        XCTAssertEqual(
            failedTranscript.summaryText,
            initialSummary,
            "Failed re-summarize must preserve previously valid summary notes"
        )
        XCTAssertEqual(try store.recordingSession(id: sessionID)?.title, "My Custom Q4 Sync")

        // 2. Successful regeneration updates summaryText while STILL preserving user-edited title.
        coordinator.meetingSummarizerOverride = { _, _, _, _ in
            MeetingSummaryResult(
                notes: "## Updated Notes\n- Reviewed Q4 goals.\n- Added mobile onboarding.",
                title: "AI Suggested Title That Must Not Overwrite",
                backend: .anthropic,
                model: "claude-sonnet-5-5"
            )
        }

        coordinator.resummarizeMeeting(sessionID: sessionID)
        try await waitUntil {
            !coordinator.isResummarizingMeeting(sessionID)
                && (try? store.transcript(for: sessionID))?.summaryState == .completed
        }

        let regenerated = try XCTUnwrap(try store.transcript(for: sessionID))
        XCTAssertEqual(regenerated.summaryText, "## Updated Notes\n- Reviewed Q4 goals.\n- Added mobile onboarding.")
        XCTAssertNil(regenerated.summaryErrorMessage)
        XCTAssertEqual(
            try store.recordingSession(id: sessionID)?.title,
            "My Custom Q4 Sync",
            "User-customized meeting title must never be overwritten by re-summarize"
        )
    }

    // MARK: - Meeting Retranscription with Retained Audio

    func testRetranscribeWatchMeetingReplacesTranscriptPreservesRetainedAudioAndPushesWatchSummary() async throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let defaults = UserDefaults.standard
        let priorSummaries = defaults.object(forKey: MuesliPreferences.meetingSummariesEnabledKey)
        defaults.set(true, forKey: MuesliPreferences.meetingSummariesEnabledKey)
        defer { restoreDefault(priorSummaries, forKey: MuesliPreferences.meetingSummariesEnabledKey) }

        let store = Muesli.SharedStore(containerURL: directory)
        let hub = MockWatchTransportHub()
        let runtime = WatchSessionRuntime(
            store: store,
            transportSink: hub.makePhoneSink(),
            usesLiveWCSession: false
        )
        let capturedWatchEnvelopes = LockedBox<[WatchTransportEnvelope]>([])
        hub.watchReceiver = ClosureWatchReceiver { envelope in
            capturedWatchEnvelopes.withLock { $0.append(envelope) }
        }

        let sessionID = UUID()
        let audioURL = try store.newWatchAudioFileURL(sessionID: sessionID)
        try writeSampleM4A(to: audioURL, durationSeconds: 0.35)

        let originalTranscript = Transcript(
            sessionID: sessionID,
            text: "old rough transcript",
            engineIdentifier: "old-engine",
            summaryText: "## Old Notes",
            summaryState: .completed
        )
        let session = RecordingSession(
            id: sessionID,
            kind: .meeting,
            title: "Watch Design Review",
            createdAt: Date(timeIntervalSince1970: 2_000),
            startedAt: Date(timeIntervalSince1970: 2_000),
            endedAt: Date(timeIntervalSince1970: 2_000.35),
            phase: .completed,
            audioFileName: audioURL.lastPathComponent,
            keepsAudioRecording: true,
            transcriptID: originalTranscript.id,
            engineIdentifier: "old-engine",
            source: "watch",
            manualNotes: "Keep design tokens aligned"
        )
        try store.saveTranscript(originalTranscript)
        try store.saveSession(session)

        let coordinator = DictationCoordinator(store: store, watchRuntime: runtime)
        coordinator.retranscriptionOverride = { url in
            XCTAssertEqual(url.lastPathComponent, audioURL.lastPathComponent)
            return DetailedTranscriptionResult(
                text: "new accurate meeting transcript from watch audio",
                duration: 0.35,
                tokens: [
                    TimedTranscriptToken(token: "new", startTime: 0.05, endTime: 0.15, confidence: 0.99),
                    TimedTranscriptToken(token: " accurate", startTime: 0.15, endTime: 0.3, confidence: 0.99),
                ]
            )
        }
        coordinator.retranscriptionDiarizerOverride = { _ in
            [SpeakerDiarizationSegment(speakerID: "Speaker 1", startTime: 0, endTime: 0.35, qualityScore: 1)]
        }
        coordinator.meetingSummarizerOverride = { _, _, manualNotes, _ in
            XCTAssertEqual(manualNotes, "Keep design tokens aligned")
            return MeetingSummaryResult(
                notes: "## Refreshed Notes\n- Accurate transcript summarized.",
                title: "Ignored AI Title",
                backend: .openRouter,
                model: "openrouter/free"
            )
        }

        XCTAssertTrue(coordinator.canRetranscribeMeeting(session))
        coordinator.retranscribeMeeting(sessionID: sessionID)

        try await waitUntil {
            !coordinator.isRetranscribing(sessionID: sessionID)
                && (try? store.transcript(for: sessionID))?.text.lowercased().contains("new accurate meeting transcript") == true
        }

        let updatedTranscript = try XCTUnwrap(try store.transcript(for: sessionID))
        XCTAssertTrue(updatedTranscript.text.lowercased().contains("new accurate meeting transcript"))
        XCTAssertEqual(updatedTranscript.diarizationState, .completed)
        XCTAssertNotNil(updatedTranscript.speakerTranscript)
        XCTAssertEqual(updatedTranscript.summaryState, .completed)
        XCTAssertEqual(updatedTranscript.summaryText, "## Refreshed Notes\n- Accurate transcript summarized.")

        let updatedSession = try XCTUnwrap(try store.recordingSession(id: sessionID))
        XCTAssertEqual(updatedSession.phase, .completed)
        XCTAssertEqual(updatedSession.title, "Watch Design Review")
        XCTAssertTrue(updatedSession.keepsAudioRecording)
        XCTAssertEqual(updatedSession.audioFileName, audioURL.lastPathComponent)
        XCTAssertTrue(
            FileManager.default.fileExists(atPath: audioURL.path),
            "Retained meeting audio file must never be deleted during retranscription"
        )

        let pushedSummaries = capturedWatchEnvelopes.withLock { envelopes in
            envelopes
                .filter { $0.type == .resultSummary }
                .compactMap { try? $0.decode(WatchResultSummary.self) }
        }
        XCTAssertTrue(pushedSummaries.contains { $0.captureID == sessionID && $0.terminalState == .completed })
    }

    func testRetranscribeMeetingRefusesWhenAudioMissingOrBusyAndPreservesTranscriptOnFailure() async throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let store = Muesli.SharedStore(containerURL: directory)
        let coordinator = DictationCoordinator(store: store, watchRuntime: makeNoopWatchRuntime(store: store))
        coordinator.retranscriptionOverride = { _ in
            DetailedTranscriptionResult(text: "   ", duration: 0.3, tokens: [])
        }

        // 1. Missing audio file on disk → refuses cleanly.
        let missingID = UUID()
        let missingSession = RecordingSession(
            id: missingID,
            kind: .meeting,
            title: "Missing Audio",
            phase: .completed,
            audioFileName: "does-not-exist.wav",
            keepsAudioRecording: true
        )
        try store.saveSession(missingSession)
        XCTAssertFalse(coordinator.hasRetainedAudioForRetranscription(missingSession))
        XCTAssertFalse(coordinator.canRetranscribeMeeting(missingSession))

        // 2. Existing audio file but busy recording → refuses cleanly.
        let busyID = UUID()
        let audioURL = try store.audioFileURL(fileName: store.audioFileName(sessionID: busyID))
        try writeSampleWAV(to: audioURL, durationSeconds: 0.3)
        let originalTranscript = Transcript(
            sessionID: busyID,
            text: "original completed transcript",
            engineIdentifier: "parakeet"
        )
        let busySession = RecordingSession(
            id: busyID,
            kind: .meeting,
            title: "Busy Meeting",
            phase: .completed,
            audioFileName: audioURL.lastPathComponent,
            keepsAudioRecording: true,
            transcriptID: originalTranscript.id,
            engineIdentifier: "parakeet"
        )
        try store.saveTranscript(originalTranscript)
        try store.saveSession(busySession)

        coordinator.isRecording = true
        XCTAssertFalse(coordinator.canRetranscribeMeeting(busySession))
        coordinator.isRecording = false
        coordinator.isRemovingTranscriptionModel = true
        XCTAssertFalse(coordinator.canRetranscribeMeeting(busySession))
        coordinator.isRemovingTranscriptionModel = false

        // 3. Empty retranscription output preserves original completed transcript and sets inline error.
        XCTAssertTrue(coordinator.canRetranscribeMeeting(busySession))
        coordinator.retranscribeMeeting(sessionID: busyID)

        try await waitUntil {
            !coordinator.isRetranscribing(sessionID: busyID)
                && coordinator.reprocessErrorBySessionID[busyID] != nil
        }

        XCTAssertEqual(try store.transcript(for: busyID)?.text, "original completed transcript")
        XCTAssertEqual(try store.recordingSession(id: busyID)?.phase, .completed)
        XCTAssertTrue(FileManager.default.fileExists(atPath: audioURL.path))
    }

    // MARK: - Voice Note Retranscription with Retained Audio

    func testRetranscribeWatchVoiceNoteUpdatesResultInPlacePreservesAudioAndNotifiesWatch() async throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let store = Muesli.SharedStore(containerURL: directory)
        let hub = MockWatchTransportHub()
        let runtime = WatchSessionRuntime(
            store: store,
            transportSink: hub.makePhoneSink(),
            usesLiveWCSession: false
        )
        let capturedWatchEnvelopes = LockedBox<[WatchTransportEnvelope]>([])
        hub.watchReceiver = ClosureWatchReceiver { envelope in
            capturedWatchEnvelopes.withLock { $0.append(envelope) }
        }

        let sessionID = UUID()
        let audioURL = try store.newWatchAudioFileURL(sessionID: sessionID)
        try writeSampleM4A(to: audioURL, durationSeconds: 0.35)

        let originalTranscript = Transcript(
            sessionID: sessionID,
            text: "old wrist note",
            createdAt: Date(timeIntervalSince1970: 3_000),
            engineIdentifier: "tinyasr-watch"
        )
        let session = RecordingSession(
            id: sessionID,
            requestID: sessionID,
            kind: .quickDictation,
            title: "Quick Note",
            createdAt: Date(timeIntervalSince1970: 3_000),
            startedAt: Date(timeIntervalSince1970: 3_000),
            endedAt: Date(timeIntervalSince1970: 3_000.35),
            phase: .completed,
            audioFileName: audioURL.lastPathComponent,
            keepsAudioRecording: true,
            transcriptID: originalTranscript.id,
            engineIdentifier: "tinyasr-watch",
            source: "watch"
        )
        let originalResult = DictationResult(
            id: UUID(),
            requestID: sessionID,
            sessionID: sessionID,
            text: "old wrist note",
            createdAt: Date(timeIntervalSince1970: 3_000),
            engineIdentifier: "tinyasr-watch",
            source: "watch"
        )
        try store.saveTranscript(originalTranscript)
        try store.saveSession(session)
        try store.saveResult(originalResult)

        let coordinator = DictationCoordinator(store: store, watchRuntime: runtime)
        coordinator.retranscriptionOverride = { url in
            XCTAssertEqual(url.lastPathComponent, audioURL.lastPathComponent)
            return DetailedTranscriptionResult(
                text: "refined wrist note transcript",
                duration: 0.35,
                tokens: []
            )
        }

        XCTAssertTrue(coordinator.canRetranscribeVoiceNote(session))
        coordinator.retranscribeVoiceNote(sessionID: sessionID)

        try await waitUntil {
            !coordinator.isRetranscribing(sessionID: sessionID)
                && (try? store.completedResult(for: sessionID))?.text.lowercased() == "refined wrist note transcript"
        }

        // Result updated in place without duplicating history rows.
        let history = try store.historySnapshot().history
        XCTAssertEqual(history.filter { $0.sessionID == sessionID }.count, 1)
        let updatedResult = try XCTUnwrap(try store.completedResult(for: sessionID))
        XCTAssertEqual(updatedResult.id, originalResult.id)
        XCTAssertEqual(updatedResult.text, "Refined wrist note transcript")
        XCTAssertEqual(updatedResult.source, "watch")
        XCTAssertEqual(updatedResult.syncOrigin, .thisAppleWatch)

        let updatedTranscript = try XCTUnwrap(try store.transcript(for: sessionID))
        XCTAssertEqual(updatedTranscript.text, "Refined wrist note transcript")

        let updatedSession = try XCTUnwrap(try store.recordingSession(id: sessionID))
        XCTAssertEqual(updatedSession.phase, .completed)
        XCTAssertTrue(updatedSession.keepsAudioRecording)
        XCTAssertEqual(updatedSession.audioFileName, audioURL.lastPathComponent)
        XCTAssertTrue(
            FileManager.default.fileExists(atPath: audioURL.path),
            "Retained voice-note audio must stay intact after retranscription"
        )

        let syncRecords = try store.textRecordsNeedingSync()
        XCTAssertTrue(syncRecords.contains { $0.localSource == "watch" })

        let pushedSummaries = capturedWatchEnvelopes.withLock { envelopes in
            envelopes
                .filter { $0.type == .resultSummary }
                .compactMap { try? $0.decode(WatchResultSummary.self) }
        }
        XCTAssertTrue(pushedSummaries.contains {
            $0.captureID == sessionID
                && $0.terminalState == .completed
                && $0.transcriptPreview == "Refined wrist note transcript"
        })
    }

    func testRetranscribeVoiceNoteRefusesWithoutRetainedAudioAndPreservesTextOnFailure() async throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let store = Muesli.SharedStore(containerURL: directory)
        let coordinator = DictationCoordinator(store: store, watchRuntime: makeNoopWatchRuntime(store: store))

        // 1. Voice note without retained audio refuses cleanly.
        let noAudioID = UUID()
        let noAudioSession = RecordingSession(
            id: noAudioID,
            requestID: noAudioID,
            kind: .quickDictation,
            phase: .completed,
            audioFileName: nil,
            keepsAudioRecording: false
        )
        try store.saveSession(noAudioSession)
        XCTAssertFalse(coordinator.canRetranscribeVoiceNote(noAudioSession))

        // 2. Failure during retranscription keeps original DictationResult and retained WAV intact.
        let wavID = UUID()
        let wavURL = try store.audioFileURL(fileName: store.audioFileName(sessionID: wavID))
        try writeSampleWAV(to: wavURL, durationSeconds: 0.3)

        let originalTranscript = Transcript(sessionID: wavID, text: "keep original note", engineIdentifier: "parakeet")
        let wavSession = RecordingSession(
            id: wavID,
            requestID: wavID,
            kind: .quickDictation,
            phase: .completed,
            audioFileName: wavURL.lastPathComponent,
            keepsAudioRecording: true,
            transcriptID: originalTranscript.id,
            engineIdentifier: "parakeet"
        )
        let originalResult = DictationResult(
            requestID: wavID,
            sessionID: wavID,
            text: "keep original note",
            engineIdentifier: "parakeet"
        )
        try store.saveTranscript(originalTranscript)
        try store.saveSession(wavSession)
        try store.saveResult(originalResult)

        struct SimulatedRetranscribeError: LocalizedError {
            var errorDescription: String? { "Engine failed" }
        }
        coordinator.retranscriptionOverride = { _ in
            throw SimulatedRetranscribeError()
        }

        XCTAssertTrue(coordinator.canRetranscribeVoiceNote(wavSession))
        coordinator.retranscribeVoiceNote(sessionID: wavID)

        try await waitUntil {
            !coordinator.isRetranscribing(sessionID: wavID)
                && coordinator.reprocessErrorBySessionID[wavID] == "Engine failed"
        }

        XCTAssertEqual(try store.completedResult(for: wavID)?.text, "keep original note")
        XCTAssertEqual(try store.transcript(for: wavID)?.text, "keep original note")
        XCTAssertTrue(FileManager.default.fileExists(atPath: wavURL.path))
    }

    func testActiveRetranscriptionBlocksModelRemovalImportsAndNewCaptures() throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let store = Muesli.SharedStore(containerURL: directory)
        let coordinator = DictationCoordinator(store: store, watchRuntime: makeNoopWatchRuntime(store: store))
        coordinator.modelPreparation = ModelPreparationState(phase: .ready, progress: 1, status: "Ready", detail: "")

        let activeID = UUID()
        coordinator.retranscribingSessionIDs.insert(activeID)
        defer { coordinator.retranscribingSessionIDs.remove(activeID) }

        XCTAssertFalse(coordinator.canRemoveInactiveModels)
        XCTAssertFalse(coordinator.canSelectTranscriptionModelsFromKeyboard)
        XCTAssertFalse(coordinator.canAcceptWatchImport)
        XCTAssertFalse(coordinator.canRetrySavedVoiceNote)
        XCTAssertNil(coordinator.startMeetingRecording(title: "Blocked Meeting"))
    }

    func testRetranscribeMeetingPreservesConcurrentTitleAndManualNotesEdits() async throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let defaults = UserDefaults.standard
        let priorSummaries = defaults.object(forKey: MuesliPreferences.meetingSummariesEnabledKey)
        defaults.set(true, forKey: MuesliPreferences.meetingSummariesEnabledKey)
        defer { restoreDefault(priorSummaries, forKey: MuesliPreferences.meetingSummariesEnabledKey) }

        let store = Muesli.SharedStore(containerURL: directory)
        let sessionID = UUID()
        let audioURL = try store.audioFileURL(fileName: store.audioFileName(sessionID: sessionID))
        try writeSampleWAV(to: audioURL, durationSeconds: 0.35)

        let originalTranscript = Transcript(sessionID: sessionID, text: "old transcript", engineIdentifier: "parakeet")
        let session = RecordingSession(
            id: sessionID,
            kind: .meeting,
            title: "Untitled Meeting",
            phase: .completed,
            audioFileName: audioURL.lastPathComponent,
            keepsAudioRecording: true,
            transcriptID: originalTranscript.id,
            engineIdentifier: "parakeet",
            manualNotes: "Initial note"
        )
        try store.saveTranscript(originalTranscript)
        try store.saveSession(session)

        let summaryGate = LockedBox<CheckedContinuation<MeetingSummaryResult, Error>?>(nil)

        let coordinator = DictationCoordinator(store: store, watchRuntime: makeNoopWatchRuntime(store: store))
        coordinator.retranscriptionOverride = { _ in
            DetailedTranscriptionResult(text: "fresh retranscribed speech", duration: 0.35, tokens: [])
        }
        coordinator.retranscriptionDiarizerOverride = { _ in [] }
        coordinator.meetingSummarizerOverride = { _, _, _, _ in
            try await withCheckedThrowingContinuation { continuation in
                summaryGate.withLock { $0 = continuation }
            }
        }

        coordinator.retranscribeMeeting(sessionID: sessionID)
        try await waitUntil { summaryGate.withLock { $0 != nil } }

        // User concurrently edits BOTH title and manual notes while summarization is in flight.
        coordinator.updateMeetingTitle(sessionID: sessionID, title: "User Renamed Mid-Flight")
        coordinator.updateMeetingManualNotes(sessionID: sessionID, notes: "Edited mid-flight note")

        let continuation = try XCTUnwrap(summaryGate.withLock { gate -> CheckedContinuation<MeetingSummaryResult, Error>? in
            let current = gate
            gate = nil
            return current
        })
        continuation.resume(returning: MeetingSummaryResult(
            notes: "## Fresh Summary\n- Refreshed.",
            title: "AI Title That Must Not Overwrite User Edit",
            backend: .openRouter,
            model: "openrouter/free"
        ))

        try await waitUntil {
            !coordinator.isRetranscribing(sessionID: sessionID)
                && (try? store.transcript(for: sessionID))?.summaryState == .completed
        }

        let finalSession = try XCTUnwrap(try store.recordingSession(id: sessionID))
        XCTAssertEqual(finalSession.title, "User Renamed Mid-Flight")
        XCTAssertEqual(finalSession.manualNotes, "Edited mid-flight note")
        XCTAssertEqual(try store.transcript(for: sessionID)?.summaryText, "## Fresh Summary\n- Refreshed.")
    }

    func testResummarizeSyncedMacMeetingPreservesCloudRecordName() async throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let store = Muesli.SharedStore(containerURL: directory)
        let macCloudID = "mac-meeting-cloud-42"
        let macRecord = Muesli.SyncTextRecord(
            id: macCloudID,
            kind: .meeting,
            title: "Mac Synced Standup",
            text: "We synced on iOS Watch companion release readiness.",
            speakerTranscript: "[00:00] Speaker 1: We synced on iOS Watch companion release readiness.",
            summaryText: nil,
            manualNotes: "Check release archive",
            source: "macos",
            localSource: "macos",
            engineIdentifier: "parakeet",
            createdAt: Date(timeIntervalSince1970: 1_400),
            updatedAt: Date(timeIntervalSince1970: 1_500),
            manualNotesUpdatedAt: Date(timeIntervalSince1970: 1_500),
            startedAt: Date(timeIntervalSince1970: 1_400),
            endedAt: Date(timeIntervalSince1970: 1_500),
            durationSeconds: 100,
            wordCount: 8,
            isDeleted: false
        )
        _ = try store.upsertSyncedTextRecords([macRecord])

        let syncedSession = try XCTUnwrap(
            (try store.recordingSessions()).first { $0.cloudRecordName == macCloudID }
        )
        XCTAssertEqual(syncedSession.syncOrigin, .fromMac)

        let coordinator = DictationCoordinator(store: store, watchRuntime: makeNoopWatchRuntime(store: store))
        coordinator.meetingSummarizerOverride = { _, _, _, _ in
            MeetingSummaryResult(
                notes: "## Standup Summary\n- Watch companion ready.",
                title: "Ignored AI Title",
                backend: .openRouter,
                model: "openrouter/free"
            )
        }

        coordinator.resummarizeMeeting(sessionID: syncedSession.id)
        try await waitUntil {
            !coordinator.isResummarizingMeeting(syncedSession.id)
                && (try? store.transcript(for: syncedSession.id))?.summaryState == .completed
        }

        let updatedSession = try XCTUnwrap(try store.recordingSession(id: syncedSession.id))
        XCTAssertEqual(updatedSession.cloudRecordName, macCloudID)
        XCTAssertEqual(updatedSession.title, "Mac Synced Standup")
        XCTAssertEqual(updatedSession.syncOrigin, .fromMac)

        let dirtySyncRecords = try store.textRecordsNeedingSync()
        XCTAssertTrue(
            dirtySyncRecords.contains { $0.id == macCloudID && $0.kind == .meeting },
            "Re-summarizing a synced Mac meeting must preserve its original cloudRecordName for CloudKit sync"
        )
    }

    func testResummarizeMeetingDiscardsStaleSummaryWhenTranscriptChangesMidFlight() async throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let store = Muesli.SharedStore(containerURL: directory)
        let macCloudID = "mac-meeting-cloud-99"
        let initialRecord = Muesli.SyncTextRecord(
            id: macCloudID,
            kind: .meeting,
            title: "Architecture Sync",
            text: "Original transcript v1.",
            speakerTranscript: "[00:00] Speaker 1: Original transcript v1.",
            summaryText: nil,
            manualNotes: "Initial notes",
            source: "macos",
            localSource: "macos",
            engineIdentifier: "parakeet",
            createdAt: Date(timeIntervalSince1970: 2_000),
            updatedAt: Date(timeIntervalSince1970: 2_100),
            manualNotesUpdatedAt: Date(timeIntervalSince1970: 2_100),
            startedAt: Date(timeIntervalSince1970: 2_000),
            endedAt: Date(timeIntervalSince1970: 2_100),
            durationSeconds: 100,
            wordCount: 3,
            isDeleted: false
        )
        _ = try store.upsertSyncedTextRecords([initialRecord])

        let syncedSession = try XCTUnwrap(
            (try store.recordingSessions()).first { $0.cloudRecordName == macCloudID }
        )

        let summaryGate = LockedBox<CheckedContinuation<MeetingSummaryResult, Error>?>(nil)
        let coordinator = DictationCoordinator(store: store, watchRuntime: makeNoopWatchRuntime(store: store))
        coordinator.meetingSummarizerOverride = { _, _, _, _ in
            try await withCheckedThrowingContinuation { continuation in
                summaryGate.withLock { $0 = continuation }
            }
        }

        coordinator.resummarizeMeeting(sessionID: syncedSession.id)
        try await waitUntil { summaryGate.withLock { $0 != nil } }

        // While summarization is in flight, a newer synced Mac record replaces the transcript + summary.
        let newerRecord = Muesli.SyncTextRecord(
            id: macCloudID,
            kind: .meeting,
            title: "Architecture Sync v2",
            text: "Updated transcript v2 with new decisions.",
            speakerTranscript: "[00:00] Speaker 1: Updated transcript v2 with new decisions.",
            summaryText: "## Newer Mac Summary\n- Authoritative v2 notes.",
            manualNotes: "Initial notes",
            source: "macos",
            localSource: "macos",
            engineIdentifier: "parakeet",
            createdAt: Date(timeIntervalSince1970: 2_000),
            updatedAt: Date(timeIntervalSince1970: 2_500),
            manualNotesUpdatedAt: Date(timeIntervalSince1970: 2_100),
            startedAt: Date(timeIntervalSince1970: 2_000),
            endedAt: Date(timeIntervalSince1970: 2_100),
            durationSeconds: 100,
            wordCount: 6,
            isDeleted: false
        )
        _ = try store.upsertSyncedTextRecords([newerRecord])

        let continuation = try XCTUnwrap(summaryGate.withLock { gate -> CheckedContinuation<MeetingSummaryResult, Error>? in
            let current = gate
            gate = nil
            return current
        })
        continuation.resume(returning: MeetingSummaryResult(
            notes: "## Stale v1 Summary\n- Must be discarded.",
            title: "Stale v1 Title",
            backend: .openRouter,
            model: "openrouter/free"
        ))

        try await waitUntil { !coordinator.isResummarizingMeeting(syncedSession.id) }

        let finalTranscript = try XCTUnwrap(try store.transcript(for: syncedSession.id))
        XCTAssertEqual(finalTranscript.text, "Updated transcript v2 with new decisions.")
        XCTAssertEqual(finalTranscript.summaryText, "## Newer Mac Summary\n- Authoritative v2 notes.")
        XCTAssertEqual(try store.recordingSession(id: syncedSession.id)?.title, "Architecture Sync v2")
    }

    // MARK: - Helpers

    private func makeNoopWatchRuntime(store: Muesli.SharedStore) -> WatchSessionRuntime {
        WatchSessionRuntime(store: store, usesLiveWCSession: false)
    }

    private func waitUntil(
        timeout: TimeInterval = 5,
        condition: @MainActor () -> Bool
    ) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTFail("Timed out waiting for reprocess condition")
    }

    private func makeTemporaryDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("muesli-reprocess-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func writeSampleM4A(to destinationURL: URL, durationSeconds: Double) throws {
        try FileManager.default.createDirectory(
            at: destinationURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        let sampleRate: Double = 16_000
        let frameCount = AVAudioFrameCount(sampleRate * durationSeconds)
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 1))
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frameCount))
        buffer.frameLength = frameCount
        let channel = buffer.floatChannelData![0]
        for frame in 0..<Int(frameCount) {
            channel[frame] = Float(sin(2.0 * .pi * 440.0 * Double(frame) / sampleRate) * 0.25)
        }
        let file = try AVAudioFile(
            forWriting: destinationURL,
            settings: [
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVSampleRateKey: sampleRate,
                AVNumberOfChannelsKey: 1,
                AVEncoderBitRateKey: 32_000,
            ],
            commonFormat: .pcmFormatFloat32,
            interleaved: false
        )
        try file.write(from: buffer)
    }

    private func writeSampleWAV(to destinationURL: URL, durationSeconds: Double) throws {
        try FileManager.default.createDirectory(
            at: destinationURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        let sampleRate: Double = 16_000
        let frameCount = AVAudioFrameCount(sampleRate * durationSeconds)
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 1))
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frameCount))
        buffer.frameLength = frameCount
        let channel = buffer.floatChannelData![0]
        for frame in 0..<Int(frameCount) {
            channel[frame] = Float(sin(2.0 * .pi * 440.0 * Double(frame) / sampleRate) * 0.25)
        }
        let file = try AVAudioFile(
            forWriting: destinationURL,
            settings: [
                AVFormatIDKey: kAudioFormatLinearPCM,
                AVSampleRateKey: sampleRate,
                AVNumberOfChannelsKey: 1,
                AVLinearPCMBitDepthKey: 16,
                AVLinearPCMIsFloatKey: false,
                AVLinearPCMIsBigEndianKey: false,
            ],
            commonFormat: .pcmFormatFloat32,
            interleaved: false
        )
        try file.write(from: buffer)
    }

    private func restoreDefault(_ value: Any?, forKey key: String) {
        if let value {
            UserDefaults.standard.set(value, forKey: key)
        } else {
            UserDefaults.standard.removeObject(forKey: key)
        }
    }
}

private final class ClosureWatchReceiver: WatchTransportReceiver, @unchecked Sendable {
    let onEnvelope: @Sendable (WatchTransportEnvelope) -> Void

    init(_ onEnvelope: @escaping @Sendable (WatchTransportEnvelope) -> Void) {
        self.onEnvelope = onEnvelope
    }

    func receive(_ envelope: WatchTransportEnvelope) {
        onEnvelope(envelope)
    }

    func receiveFile(_ file: WatchFilePayload, envelope: WatchTransportEnvelope) {
        onEnvelope(envelope)
    }
}

private final class LockedBox<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value

    init(_ value: Value) {
        self.value = value
    }

    func withLock<T>(_ body: (inout Value) -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body(&value)
    }
}
