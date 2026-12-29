import XCTest
import SQLite3
@testable import Muesli

final class SharedStoreTests: XCTestCase {
    func testActionButtonInsertionAcknowledgementPreservesShortcutPickup() throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = Muesli.SharedStore(containerURL: directory)
        for source in [ActionButtonCaptureSource.standard, ActionButtonCaptureSource.clipboard] {
            let request = Muesli.DictationRequest()
            try store.claimRequest(request)
            try store.saveResult(.init(requestID: request.id, text: "Clipboard speech", engineIdentifier: "test", source: source))
            // Explicit delivery queues insertion without consuming clipboard output.
            try store.saveKeyboardHandoffState(.init(requestID: request.id, phase: .resultReady))
            XCTAssertEqual(try store.pendingKeyboardDeliveries().map(\.requestID), [request.id])
            try store.acknowledgeKeyboardDelivery(for: request.id)
            XCTAssertTrue(try store.pendingKeyboardDeliveries().isEmpty)
            XCTAssertEqual(try store.result(for: request.id)?.text, "Clipboard speech")
        }
    }

    func testPendingDeliveriesSurviveNewOwnersAndPickupConsumption() throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = Muesli.SharedStore(containerURL: directory)
        var ids: [UUID] = []
        for text in ["First", "Second"] {
            let request = Muesli.DictationRequest()
            ids.append(request.id)
            try store.claimRequest(request)
            try store.saveResult(.init(requestID: request.id, text: text, engineIdentifier: "test"))
            try store.saveKeyboardHandoffState(.init(requestID: request.id, phase: .resultReady))
            try store.clearResult(for: request.id)
        }
        let next = Muesli.DictationRequest()
        try store.claimRequest(next)
        try store.saveKeyboardHandoffState(.init(requestID: next.id, phase: .recordingStarted))
        let stop = Muesli.DictationCommand(requestID: next.id, action: .stop)
        try store.saveCommand(stop)
        let reopened = Muesli.SharedStore(containerURL: directory)
        XCTAssertEqual(try reopened.pendingKeyboardDeliveries().map(\.requestID), ids)
        for id in ids { try reopened.acknowledgeKeyboardDelivery(for: id) }
        XCTAssertTrue(try reopened.pendingKeyboardDeliveries().isEmpty)
        XCTAssertEqual(try reopened.keyboardHandoffState().requestID, next.id)
        XCTAssertEqual(try reopened.keyboardHandoffState().phase, .recordingStarted)
        XCTAssertEqual(try reopened.pendingRequest()?.id, next.id)
        XCTAssertEqual(try reopened.pendingCommand(), stop)
        XCTAssertEqual(try reopened.resultsHistory().count, 2)
    }

    func testOnlyExplicitAutomaticDeliveryIsQueued() throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = Muesli.SharedStore(containerURL: directory)
        let request = Muesli.DictationRequest()
        try store.claimRequest(request)
        let result = Muesli.DictationResult(requestID: request.id, text: "Speech", engineIdentifier: "test")
        try store.saveResult(result)
        XCTAssertTrue(try store.pendingKeyboardDeliveries().isEmpty)
        try store.saveKeyboardHandoffState(.init(requestID: request.id, phase: .resultReady))
        XCTAssertEqual(try store.pendingKeyboardDeliveries().count, 1)
        try store.deleteResult(result)
        XCTAssertTrue(try store.pendingKeyboardDeliveries().isEmpty)
    }

    func testCancelledPendingDeliveryDoesNotReplay() throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = Muesli.SharedStore(containerURL: directory)
        let request = Muesli.DictationRequest()
        try store.claimRequest(request)
        try store.saveResult(.init(requestID: request.id, text: "Speech", engineIdentifier: "test"))
        try store.saveKeyboardHandoffState(.init(requestID: request.id, phase: .resultReady))
        try store.saveKeyboardHandoffState(.init(requestID: request.id, phase: .cancelRequested))
        XCTAssertTrue(try store.pendingKeyboardDeliveries().isEmpty)
        XCTAssertEqual(try store.resultsHistory().count, 1)
    }

    func testExplicitRetryPinsFailedOwnerBeforeAppStartup() throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let app = Muesli.SharedStore(containerURL: directory)
        let keyboard = Muesli.SharedStore(containerURL: directory)
        let request = Muesli.DictationRequest()
        try app.claimRequest(request)
        try app.saveKeyboardHandoffState(.init(requestID: request.id, phase: .failed))
        try app.claimRequest(request)
        XCTAssertEqual(try keyboard.keyboardHandoffState().phase, .startRequested)
        XCTAssertThrowsError(try keyboard.claimRequest(.init()))
    }

    func testStaleCommandsCannotReplaceCurrentOwnersCancel() throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = Muesli.SharedStore(containerURL: directory)
        let old = Muesli.DictationRequest()
        try store.claimRequest(old)
        try store.saveCommand(.init(requestID: old.id, action: .start))
        try store.saveKeyboardHandoffState(.init(requestID: old.id, phase: .failed))
        let next = Muesli.DictationRequest()
        try store.claimRequest(next)
        XCTAssertNil(try store.pendingCommand())
        let cancel = Muesli.DictationCommand(requestID: next.id, action: .cancel)
        try store.saveKeyboardHandoffState(.init(requestID: next.id, phase: .cancelRequested))
        try store.saveCommand(cancel)
        try store.saveCommand(.init(requestID: old.id, action: .stop))
        try store.saveCommand(.init(requestID: next.id, action: .start))
        try store.saveCommand(.init(requestID: next.id, action: .stop))
        XCTAssertEqual(try store.pendingCommand(), cancel)
    }

    func testUndeliveredResultReleasesCaptureWithoutLosingTranscript() throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = Muesli.SharedStore(containerURL: directory)
        let first = Muesli.DictationRequest()
        try store.claimRequest(first)
        try store.saveResult(.init(requestID: first.id, text: "Saved speech", engineIdentifier: "test"))
        try store.saveKeyboardHandoffState(.init(requestID: first.id, phase: .resultReady))
        try store.saveKeyboardHandoffState(.init(requestID: first.id, phase: .failed))
        try store.saveKeyboardHandoffState(.init(requestID: first.id, phase: .recoveryRequested))
        XCTAssertEqual(try store.keyboardHandoffState().phase, .resultReady)
        let next = Muesli.DictationRequest(sourceBundleIdentifier: "muesli.action-button")
        try store.claimRequest(next)
        XCTAssertEqual(try store.pendingRequest()?.id, next.id)
        XCTAssertEqual(try store.result(for: first.id)?.text, "Saved speech")
        XCTAssertEqual(try store.resultsHistory().first?.requestID, first.id)
        XCTAssertThrowsError(try store.claimRecovery(first))
        try store.saveKeyboardHandoffState(.init(requestID: first.id, phase: .inserted))
        XCTAssertEqual(try store.keyboardHandoffState().requestID, next.id)
    }

    func testRecoveryAndNewCaptureRespectWhicheverAcquiresOwnershipFirst() throws {
        for recoverFirst in [true, false] {
            let directory = try makeTemporaryDirectory()
            defer { try? FileManager.default.removeItem(at: directory) }
            let app = Muesli.SharedStore(containerURL: directory)
            let keyboard = Muesli.SharedStore(containerURL: directory)
            let old = Muesli.DictationRequest()
            let next = Muesli.DictationRequest()
            try app.claimRequest(old)
            try app.saveKeyboardHandoffState(.init(requestID: old.id, phase: .failed))
            if recoverFirst {
                try app.claimRecovery(old)
                XCTAssertThrowsError(try keyboard.claimRequest(next))
                XCTAssertEqual(try app.keyboardHandoffState().phase, .transcribingStarted)
            } else {
                try keyboard.claimRequest(next)
                XCTAssertThrowsError(try app.claimRecovery(old))
                XCTAssertEqual(try app.keyboardHandoffState().requestID, next.id)
            }
        }
    }

    func testAcknowledgingStartDoesNotConsumeNewerStopOrCancel() throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = Muesli.SharedStore(containerURL: directory)
        let request = Muesli.DictationRequest()
        try store.claimRequest(request)
        let start = Muesli.DictationCommand(requestID: request.id, action: .start)
        for action: Muesli.DictationCommandAction in [.stop, .cancel] {
            try store.saveCommand(start)
            let newer = Muesli.DictationCommand(requestID: request.id, action: action)
            try store.saveCommand(newer)
            try store.clearPendingCommand(ifMatching: start)
            XCTAssertEqual(try store.pendingCommand(), newer)
            try store.clearPendingCommand(ifMatching: newer)
            XCTAssertNil(try store.pendingCommand())
        }
    }

    func testFailedCancellationStaysCancelledAfterStoreRecreation() throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = Muesli.SharedStore(containerURL: directory)
        let request = Muesli.DictationRequest()
        try store.claimRequest(request)
        try store.saveKeyboardHandoffState(.init(requestID: request.id, phase: .cancelRequested))
        try store.saveKeyboardHandoffState(.init(requestID: request.id, phase: .failed))
        let recreated = Muesli.SharedStore(containerURL: directory)
        try recreated.saveKeyboardHandoffState(.init(requestID: request.id, phase: .resultReady))
        XCTAssertEqual(try recreated.keyboardHandoffState().phase, .cancelled)
        XCTAssertThrowsError(try recreated.claimRecovery(request))
        XCTAssertNoThrow(try recreated.claimRequest(.init()))
    }

    @MainActor
    func testOldStopLinkCannotChangeNewKeyboardOwnerOrItsStatus() throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = Muesli.SharedStore(containerURL: directory)
        let old = Muesli.DictationRequest()
        try store.claimRequest(old)
        try store.saveStatus(.init(requestID: old.id, phase: .recording))
        try store.saveKeyboardHandoffState(.init(requestID: old.id, phase: .failed))
        let next = Muesli.DictationRequest()
        try store.claimRequest(next)
        let coordinator = DictationCoordinator(store: store)
        var url = URLComponents()
        url.scheme = Muesli.MuesliAppConstants.urlScheme
        url.host = Muesli.MuesliAppConstants.dictateHost
        url.queryItems = [
            .init(name: Muesli.MuesliAppConstants.requestQueryItem, value: old.id.uuidString),
            .init(name: Muesli.MuesliAppConstants.actionQueryItem, value: Muesli.MuesliAppConstants.stopAction)
        ]
        let before = try store.status()
        coordinator.handleOpenURL(try XCTUnwrap(url.url))
        XCTAssertEqual(try store.pendingRequest()?.id, next.id)
        XCTAssertEqual(try store.keyboardHandoffState().requestID, next.id)
        XCTAssertEqual(try store.status(), before)
        XCTAssertFalse(coordinator.isRecording)
    }

    @MainActor
    func testStopAfterRelaunchWithoutAudioReleasesInterruptedRequest() throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = Muesli.SharedStore(containerURL: directory)
        let request = Muesli.DictationRequest()
        try store.claimRequest(request)
        try store.saveStatus(.init(requestID: request.id, phase: .recording))
        try store.saveKeyboardHandoffState(.init(requestID: request.id, phase: .recoveryRequested, recoveryAction: .stop))
        let coordinator = DictationCoordinator(store: store)
        var url = URLComponents()
        url.scheme = Muesli.MuesliAppConstants.urlScheme
        url.host = Muesli.MuesliAppConstants.dictateHost
        url.queryItems = [
            .init(name: Muesli.MuesliAppConstants.requestQueryItem, value: request.id.uuidString),
            .init(name: Muesli.MuesliAppConstants.actionQueryItem, value: Muesli.MuesliAppConstants.stopAction)
        ]
        coordinator.handleOpenURL(try XCTUnwrap(url.url))
        XCTAssertEqual(try store.keyboardHandoffState().phase, .failed)
        XCTAssertNil(try store.pendingRequest())
        XCTAssertFalse(coordinator.isRecording)
        XCTAssertNoThrow(try store.claimRequest(.init()))
    }

    func testCompetingStartsPreserveFirstOwnerInBothArrivalOrders() throws {
        let activePhases: [Muesli.KeyboardHandoffPhase] = [
            .startRequested, .startAcknowledged, .recordingStarted, .stopRequested,
            .stopAcknowledged, .audioSaved, .transcribingStarted,
            .cancelRequested, .recoveryRequested
        ]
        for actionButtonFirst in [false, true] {
            for phase in activePhases {
                let directory = try makeTemporaryDirectory()
                defer { try? FileManager.default.removeItem(at: directory) }
                let keyboard = Muesli.SharedStore(containerURL: directory)
                let app = Muesli.SharedStore(containerURL: directory)
                let winner = Muesli.DictationRequest(sourceBundleIdentifier: actionButtonFirst ? "muesli.action-button" : nil)
                let loser = Muesli.DictationRequest(sourceBundleIdentifier: actionButtonFirst ? nil : "muesli.action-button")
                try keyboard.claimRequest(winner)
                try keyboard.saveKeyboardHandoffState(.init(requestID: winner.id, phase: phase))
                XCTAssertThrowsError(try app.claimRequest(loser), "Must retain ownership during \(phase)")
                try app.clearPendingRequest(matching: loser.id)
                try app.saveKeyboardHandoffState(.init(requestID: loser.id, phase: .failed))
                XCTAssertEqual(try app.pendingRequest()?.id, winner.id)
                XCTAssertEqual(try app.keyboardHandoffState().requestID, winner.id)
                XCTAssertEqual(try app.keyboardHandoffState().phase, phase)
            }
        }
    }

    func testConcurrentRequestAcquisitionHasExactlyOneWinner() async throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let winners = await withTaskGroup(of: UUID?.self, returning: [UUID].self) { group in
            for _ in 0..<12 {
                group.addTask {
                    let store = Muesli.SharedStore(containerURL: directory)
                    let request = Muesli.DictationRequest()
                    do { try store.claimRequest(request); return request.id }
                    catch { return nil }
                }
            }
            var winners: [UUID] = []
            for await id in group { if let id { winners.append(id) } }
            return winners
        }
        XCTAssertEqual(winners.count, 1)
        let store = Muesli.SharedStore(containerURL: directory)
        XCTAssertEqual(try store.pendingRequest()?.id, winners.first)
        XCTAssertEqual(try store.keyboardHandoffState().requestID, winners.first)
    }

    func testAcquisitionIsIdempotentAndOldCleanupCannotEraseNextOwner() throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let app = Muesli.SharedStore(containerURL: directory)
        let keyboard = Muesli.SharedStore(containerURL: directory)
        let first = Muesli.DictationRequest()
        try keyboard.claimRequest(first)
        try app.saveKeyboardHandoffState(.init(requestID: first.id, phase: .recordingStarted))
        try app.claimRequest(first)
        XCTAssertEqual(try app.keyboardHandoffState().phase, .recordingStarted)
        try keyboard.saveKeyboardHandoffState(.init(requestID: first.id, phase: .inserted))
        XCTAssertThrowsError(try app.claimRequest(first), "A delayed URL cannot restart delivered speech")
        let next = Muesli.DictationRequest()
        try keyboard.claimRequest(next)
        try keyboard.saveCommand(.init(requestID: next.id, action: .start))
        try app.clearPendingCommand(matching: first.id)
        XCTAssertEqual(try app.pendingCommand()?.requestID, next.id)
        try app.clearPendingRequest(matching: first.id)
        XCTAssertThrowsError(try app.claimRequest(first))
        XCTAssertEqual(try app.pendingRequest()?.id, next.id)
        XCTAssertEqual(try app.keyboardHandoffState().requestID, next.id)
    }

    func testHandoffProgressCannotRegressAcrossIndependentWriters() throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let app = Muesli.SharedStore(containerURL: directory)
        let keyboard = Muesli.SharedStore(containerURL: directory)
        let id = UUID()
        let phases: [Muesli.KeyboardHandoffPhase] = [.startRequested, .startAcknowledged,
            .recordingStarted, .stopRequested, .stopAcknowledged, .audioSaved,
            .transcribingStarted, .resultReady, .inserted]
        for (index, phase) in phases.enumerated() {
            try app.saveKeyboardHandoffState(.init(requestID: id, phase: phase))
            for stale in phases.prefix(index) {
                try keyboard.saveKeyboardHandoffState(.init(requestID: id, phase: stale))
                XCTAssertEqual(try app.keyboardHandoffState().phase, phase)
            }
        }
    }

    func testOldRequestsCannotReplaceTerminalHandoffAfterPendingCleanup() throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let app = Muesli.SharedStore(containerURL: directory)
        let keyboard = Muesli.SharedStore(containerURL: directory)
        for terminal: Muesli.KeyboardHandoffPhase in [.inserted, .cancelled, .copyRequired] {
            if let pending = try app.pendingRequest() { try app.clearPendingRequest(matching: pending.id) }
            try app.clearKeyboardHandoffState()
            let old = Muesli.DictationRequest()
            let current = Muesli.DictationRequest()
            try app.claimRequest(old)
            try app.saveKeyboardHandoffState(.init(requestID: old.id, phase: .inserted))
            try keyboard.claimRequest(current)
            try keyboard.saveKeyboardHandoffState(.init(requestID: current.id, phase: terminal))
            try keyboard.clearPendingRequest(matching: current.id)
            for stale: Muesli.KeyboardHandoffPhase in [.startAcknowledged, .transcribingStarted, .resultReady, .recoveryRequested] {
                try app.saveKeyboardHandoffState(.init(requestID: old.id, phase: stale))
                XCTAssertEqual(try keyboard.keyboardHandoffState().requestID, current.id)
                XCTAssertEqual(try keyboard.keyboardHandoffState().phase, terminal)
            }
            let next = Muesli.DictationRequest()
            try keyboard.claimRequest(next)
            try keyboard.saveKeyboardHandoffState(.init(requestID: next.id, phase: .startRequested))
            XCTAssertEqual(try app.keyboardHandoffState().requestID, next.id)
        }
    }

    func testCancellationAndCopyDeliverySurviveLateProgress() throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = Muesli.SharedStore(containerURL: directory)
        for terminal: Muesli.KeyboardHandoffPhase in [.cancelRequested, .cancelled, .copyRequired] {
            let id = UUID()
            try store.clearKeyboardHandoffState()
            try store.saveKeyboardHandoffState(.init(requestID: id, phase: terminal))
            for stale: Muesli.KeyboardHandoffPhase in [.recordingStarted, .transcribingStarted, .resultReady] {
                try store.saveKeyboardHandoffState(.init(requestID: id, phase: stale))
                XCTAssertEqual(try store.keyboardHandoffState().phase, terminal)
            }
        }
    }

    func testRecoveryAndNewRequestRemainPossible() throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = Muesli.SharedStore(containerURL: directory)
        let first = Muesli.DictationRequest()
        try store.claimRequest(first)
        try store.saveKeyboardHandoffState(.init(requestID: first.id, phase: .recoveryRequested, recoveryAction: .start))
        try store.saveKeyboardHandoffState(.init(requestID: first.id, phase: .startAcknowledged))
        XCTAssertEqual(try store.keyboardHandoffState().phase, .startAcknowledged)
        let next = Muesli.DictationRequest()
        try store.saveKeyboardHandoffState(.init(requestID: first.id, phase: .inserted))
        try store.claimRequest(next)
        try store.saveKeyboardHandoffState(.init(requestID: next.id, phase: .startRequested))
        try store.saveKeyboardHandoffState(.init(requestID: first.id, phase: .resultReady))
        XCTAssertEqual(try store.keyboardHandoffState().requestID, next.id)
    }

    @MainActor
    func testDiscardingFirstNotepadBurstPreservesManuallyTypedDocument() throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let store = Muesli.SharedStore(containerURL: directory)
        let requestID = UUID()
        let startedAt = Date(timeIntervalSinceReferenceDate: 1_000)
        let session = Muesli.RecordingSession(
            requestID: requestID,
            kind: .quickDictation,
            startedAt: startedAt,
            endedAt: startedAt.addingTimeInterval(2),
            phase: .cancelled,
            keepsAudioRecording: false,
            engineIdentifier: "test",
            source: "app",
            isLongForm: true,
            longFormActivatedAt: startedAt,
            longFormThresholdSeconds: 60,
            scratchpadText: ""
        )
        try store.saveSession(session)

        let coordinator = DictationCoordinator(store: store)
        coordinator.preserveNotepadDocumentAfterDiscardingBurst(
            sessionID: session.id,
            text: "Manually typed Notepad text"
        )

        let reopenedStore = Muesli.SharedStore(containerURL: directory)
        let persistedSession = try XCTUnwrap(try reopenedStore.activeRecordingSession(id: session.id))
        XCTAssertEqual(persistedSession.phase, .completed)
        XCTAssertEqual(persistedSession.scratchpadText, "Manually typed Notepad text")
        XCTAssertNil(persistedSession.audioFileName)
        XCTAssertFalse(persistedSession.keepsAudioRecording)

        let reopenedResult = try XCTUnwrap(try reopenedStore.resultsHistory().first)
        XCTAssertEqual(reopenedResult.sessionID, session.id)
        XCTAssertEqual(reopenedResult.requestID, requestID)
        XCTAssertEqual(reopenedResult.text, "Manually typed Notepad text")
    }

    @MainActor
    func testDiscardingEmptyFirstNotepadBurstDoesNotCreateDocument() throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let store = Muesli.SharedStore(containerURL: directory)
        let startedAt = Date(timeIntervalSinceReferenceDate: 2_000)
        let session = Muesli.RecordingSession(
            requestID: UUID(),
            kind: .quickDictation,
            startedAt: startedAt,
            endedAt: startedAt.addingTimeInterval(2),
            phase: .cancelled,
            isLongForm: true,
            longFormActivatedAt: startedAt,
            longFormThresholdSeconds: 60,
            scratchpadText: ""
        )
        try store.saveSession(session)

        let coordinator = DictationCoordinator(store: store)
        coordinator.preserveNotepadDocumentAfterDiscardingBurst(
            sessionID: session.id,
            text: "  \n"
        )

        let persistedSession = try XCTUnwrap(try store.activeRecordingSession(id: session.id))
        XCTAssertEqual(persistedSession.phase, .cancelled)
        XCTAssertTrue(try store.resultsHistory().isEmpty)
    }

    @MainActor
    func testDiscardNotepadRemovesEveryBurstAndPersistedDocument() async throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let store = Muesli.SharedStore(containerURL: directory)
        let firstRequestID = UUID()
        let secondRequestID = UUID()
        let firstSession = Muesli.RecordingSession(
            requestID: firstRequestID,
            kind: .quickDictation,
            phase: .completed,
            isLongForm: true,
            scratchpadText: "First burst"
        )
        let secondSession = Muesli.RecordingSession(
            requestID: secondRequestID,
            kind: .quickDictation,
            phase: .cancelled,
            isLongForm: true,
            scratchpadText: "First burst"
        )
        try store.saveSession(firstSession)
        try store.saveSession(secondSession)
        try store.saveResult(Muesli.DictationResult(
            requestID: firstRequestID,
            sessionID: firstSession.id,
            text: "First burst",
            engineIdentifier: "test"
        ))
        try store.saveResult(Muesli.DictationResult(
            requestID: secondRequestID,
            sessionID: secondSession.id,
            text: "First burst",
            engineIdentifier: "test"
        ))

        let coordinator = DictationCoordinator(store: store)
        await coordinator.discardNotepad(sessionIDs: [firstSession.id, secondSession.id])

        XCTAssertNil(try store.activeRecordingSession(id: firstSession.id))
        XCTAssertNil(try store.activeRecordingSession(id: secondSession.id))
        XCTAssertTrue(try store.resultsHistory().isEmpty)
    }

    func testDurableResultSurvivesPickupConsumptionButNotDeletion() throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = SharedStore(containerURL: directory)
        let result = DictationResult(requestID: UUID(), text: "Saved words", engineIdentifier: "test", source: ActionButtonCaptureSource.clipboard)
        try store.saveResult(result)
        try store.clearResult(for: result.requestID)
        XCTAssertNil(try store.result(for: result.requestID))
        XCTAssertEqual(try store.completedResult(for: result.requestID)?.text, result.text)
        XCTAssertNil(try store.completedResult(for: UUID()))
        try store.deleteResult(result)
        XCTAssertNil(try store.completedResult(for: result.requestID))
    }

    @MainActor
    func testBackgroundDatabaseAccessDoesNotWaitForMainQueue() throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        // Use the app module's store and its installed UIKit assertion factory.
        let store = Muesli.SharedStore(containerURL: directory)
        let finished = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            defer { finished.signal() }
            do { _ = try store.status() }
            catch { XCTFail("Background database access failed: \(error)") }
        }
        // Deliberately occupy main: an unnecessary main.sync makes this fail.
        XCTAssertEqual(finished.wait(timeout: .now() + 2), .success)
    }

    func testExpiredDatabaseAccessRejectsNewWorkAndClosesConnection() throws {
        let access = SharedStoreDatabaseAccess()
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(":memory:", &db), SQLITE_OK)
        let database = try XCTUnwrap(db)
        access.expire()
        XCTAssertThrowsError(try access.attach(database))
        access.finish()
    }

    func testDatabaseExpiryInterruptsQueriesAndReleasesFileLock() throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let path = directory.appendingPathComponent("expiry.sqlite").path
        let access = SharedStoreDatabaseAccess()
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(path, &db), SQLITE_OK)
        let database = try XCTUnwrap(db)
        try access.attach(database)
        XCTAssertEqual(sqlite3_exec(database, "CREATE TABLE t (id INTEGER); BEGIN IMMEDIATE; INSERT INTO t VALUES(1)", nil, nil, nil), SQLITE_OK)
        access.expire()
        XCTAssertEqual(sqlite3_exec(database, "WITH RECURSIVE n(x) AS (VALUES(1) UNION ALL SELECT x+1 FROM n WHERE x<100000) SELECT sum(x) FROM n", nil, nil, nil), SQLITE_INTERRUPT)
        access.finish()
        var reopened: OpaquePointer?
        XCTAssertEqual(sqlite3_open(path, &reopened), SQLITE_OK)
        defer { sqlite3_close(reopened) }
        XCTAssertEqual(sqlite3_exec(reopened, "BEGIN IMMEDIATE; ROLLBACK", nil, nil, nil), SQLITE_OK)
    }

    func testEventStreamBuffersEventPostedAfterSubscriptionBeforeConsumption() async {
        let bus = TestCrossProcessEventBus()
        let stream = bus.events()

        bus.post(.ownershipChanged)

        var iterator = stream.makeAsyncIterator()
        let event = await iterator.next()
        XCTAssertEqual(event, .ownershipChanged)
    }

    func testDarwinEventBusDeliversPayloadFreeInvalidation() async {
        let bus = DarwinCrossProcessEventBus.shared
        let delivered = expectation(description: "Darwin event delivered")
        // Creating the stream registers its continuation synchronously. Yielding
        // a task does not guarantee that its subscription has been installed.
        let events = bus.events()
        let observation = Task {
            for await event in events where event == .ownershipChanged {
                delivered.fulfill()
                return
            }
        }
        bus.post(.ownershipChanged)

        await fulfillment(of: [delivered], timeout: 1)
        observation.cancel()
    }

    func testSharedStorePostsCommandEventAfterCommandIsReadableBySecondStore() async throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let bus = TestCrossProcessEventBus()
        let writer = SharedStore(containerURL: directory, eventPoster: bus)
        let reader = SharedStore(containerURL: directory, eventPoster: bus)
        let requestID = UUID()

        let observedCommand = Task { () throws -> DictationCommand? in
            for await event in bus.events() where event == .commandChanged {
                return try reader.pendingCommand()
            }
            return nil
        }
        await Task.yield()
        try writer.saveCommand(.init(requestID: requestID, action: .start))

        let command = try await observedCommand.value
        XCTAssertEqual(command?.requestID, requestID)
        XCTAssertEqual(command?.action, .start)
    }

    @MainActor
    func testWarmAppObservesInlineKeyboardHistoryWithoutTakingOverHandoff() async throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let bus = Muesli.DarwinCrossProcessEventBus.shared
        let store = Muesli.SharedStore(containerURL: directory, eventPoster: bus)
        let writer = Muesli.SharedStore(containerURL: directory, eventPoster: bus)
        let appResult = Muesli.DictationResult(
            requestID: UUID(),
            text: "App result",
            createdAt: .distantPast,
            engineIdentifier: "test"
        )
        try store.saveResult(appResult)
        let handoff = Muesli.KeyboardHandoffState(requestID: UUID(), phase: .startRequested)
        try store.saveKeyboardHandoffState(handoff)
        let coordinator = DictationCoordinator(store: store, eventBus: bus)
        XCTAssertEqual(coordinator.dictationHistory, [appResult])

        await Task.yield()
        let inlineResult = Muesli.DictationResult(
            requestID: UUID(),
            text: "Keyboard result",
            engineIdentifier: "apple-speech-keyboard",
            source: "keyboard_inline"
        )
        try writer.saveKeyboardInlineResult(inlineResult)

        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(2))
        while coordinator.dictationHistory.first != inlineResult, clock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(coordinator.dictationHistory, [inlineResult, appResult])
        XCTAssertEqual(coordinator.lastTranscript, inlineResult.text)
        XCTAssertEqual(try store.keyboardHandoffState(), handoff)
        XCTAssertNil(try store.result(for: inlineResult.requestID))
    }

    func testSharedStoreDoesNotPostWhenDatabaseMutationFails() throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let invalidContainer = root.appendingPathComponent("not-a-directory")
        try Data("file".utf8).write(to: invalidContainer)
        let bus = TestCrossProcessEventBus()
        let store = SharedStore(containerURL: invalidContainer, eventPoster: bus)

        XCTAssertThrowsError(try store.saveCommand(.init(requestID: UUID(), action: .start)))
        XCTAssertTrue(bus.postedEvents.isEmpty)
    }

    func testDuplicateCommandEventsDoNotDuplicatePersistedCommand() throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let bus = TestCrossProcessEventBus()
        let store = SharedStore(containerURL: directory, eventPoster: bus)
        let command = DictationCommand(requestID: UUID(), action: .stop)

        try store.saveCommand(command)
        bus.post(.commandChanged)
        bus.post(.commandChanged)

        XCTAssertEqual(try store.pendingCommand(), command)
    }

    func testPreparingRequestDoesNotSignalCommandBeforeCommandIsPersisted() throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let bus = TestCrossProcessEventBus()
        let store = SharedStore(containerURL: directory, eventPoster: bus)

        try store.claimRequest(DictationRequest())

        XCTAssertFalse(bus.postedEvents.contains(.commandChanged))
    }

    func testFreshSQLiteStoreCreatesV5Schema() throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let store = SharedStore(containerURL: directory)
        XCTAssertEqual(try store.resultsHistory(), [])

        XCTAssertEqual(try sqliteInt("PRAGMA user_version", in: directory), 7)
        XCTAssertTrue(try sqliteColumnNames(table: "watch_import_jobs", in: directory).isSuperset(of: [
            "capture_id",
            "kind",
            "source",
            "state",
            "expected_segment_count",
            "session_id",
            "manifest_payload",
            "result_payload",
            "failure_reason",
            "updated_at",
            "payload"
        ]))
        XCTAssertTrue(try sqliteColumnNames(table: "watch_import_segments", in: directory).isSuperset(of: [
            "capture_id",
            "segment_index",
            "file_name",
            "byte_count",
            "sha256_hex",
            "descriptor_payload",
            "verified_at"
        ]))
        XCTAssertTrue(try sqliteColumnNames(table: "result_history", in: directory).isSuperset(of: [
            "session_id",
            "text",
            "engine_identifier",
            "updated_at",
            "deleted_at",
            "cloud_record_name",
            "cloud_change_tag",
            "cloud_system_fields",
            "last_synced_at",
            "sync_dirty"
        ]))
        XCTAssertTrue(try sqliteColumnNames(table: "recording_sessions", in: directory).contains("audio_file_name"))
        XCTAssertTrue(try sqliteColumnNames(table: "recording_sessions", in: directory).contains("manual_notes"))
        XCTAssertTrue(try sqliteColumnNames(table: "recording_sessions", in: directory).contains("manual_notes_updated_at"))
        XCTAssertTrue(try sqliteColumnNames(table: "recording_sessions", in: directory).contains("cloud_system_fields"))
        XCTAssertTrue(try sqliteColumnNames(table: "transcripts", in: directory).contains("summary_model"))
        XCTAssertTrue(try sqliteColumnNames(table: "custom_words", in: directory).contains("matching_threshold"))
        XCTAssertEqual(try sqliteInt("SELECT COUNT(*) FROM cloud_sync_state", in: directory), 0)
    }

    func testLegacyJSONFilesMigrateIntoSQLiteStore() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("muesli-store-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

        let encoder = JSONEncoder()
        let requestID = UUID()
        let result = DictationResult(
            requestID: requestID,
            text: "migrated dictation",
            createdAt: Date(timeIntervalSince1970: 200),
            engineIdentifier: "parakeet-v3"
        )
        let command = DictationCommand(
            requestID: requestID,
            action: .stop,
            createdAt: Date(timeIntervalSince1970: 250)
        )
        let customWord = CustomWord(
            word: "muesli",
            replacement: "Muesli",
            createdAt: Date(timeIntervalSince1970: 300)
        )

        try encoder.encode([result]).write(
            to: directory.appendingPathComponent("dictation-history.json")
        )
        try encoder.encode(result).write(
            to: directory.appendingPathComponent("result-\(requestID.uuidString).json")
        )
        try encoder.encode(command).write(
            to: directory.appendingPathComponent("pending-command.json")
        )
        try encoder.encode([customWord]).write(
            to: directory.appendingPathComponent("custom-words.json")
        )

        let store = SharedStore(containerURL: directory)

        XCTAssertEqual(try store.resultsHistory(), [result])
        XCTAssertEqual(try store.result(for: requestID), result)
        XCTAssertEqual(try store.pendingCommand(), command)
        XCTAssertEqual(try store.customWords(), [customWord])
        XCTAssertTrue(FileManager.default.fileExists(atPath: directory.appendingPathComponent("Muesli.sqlite").path))
        XCTAssertEqual(try sqliteString("SELECT text FROM result_history LIMIT 1", in: directory), "migrated dictation")
        XCTAssertEqual(try sqliteString("SELECT engine_identifier FROM result_history LIMIT 1", in: directory), "parakeet-v3")
        XCTAssertEqual(try sqliteString("SELECT replacement FROM custom_words LIMIT 1", in: directory), "Muesli")
        XCTAssertEqual(try sqliteInt("PRAGMA user_version", in: directory), 7)
    }

    func testResultsHistoryPersistsSortedResultsAfterOneOffResultIsCleared() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("muesli-store-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let store = SharedStore(containerURL: directory)
        let olderRequestID = UUID()
        let newerRequestID = UUID()
        let older = DictationResult(
            requestID: olderRequestID,
            text: "older dictation",
            createdAt: Date(timeIntervalSince1970: 100),
            engineIdentifier: "test"
        )
        let newer = DictationResult(
            requestID: newerRequestID,
            text: "newer dictation",
            createdAt: Date(timeIntervalSince1970: 200),
            engineIdentifier: "test"
        )

        try store.saveResult(older)
        try store.saveResult(newer)
        try store.clearResult(for: newerRequestID)

        XCTAssertNil(try store.result(for: newerRequestID))
        XCTAssertEqual(try store.resultsHistory().map(\.text), ["newer dictation", "older dictation"])
    }

    func testKeyboardHandoffStatePersistsAndClears() throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let store = SharedStore(containerURL: directory)
        let requestID = UUID()
        let started = KeyboardHandoffState(
            requestID: requestID,
            phase: .startRequested,
            message: "Starting"
        )
        let acknowledged = started.advanced(
            to: .startAcknowledged,
            message: "Starting",
            recoveryAttemptCount: 1
        )

        XCTAssertEqual(try store.keyboardHandoffState(), .idle)

        try store.saveKeyboardHandoffState(started)
        XCTAssertEqual(try store.keyboardHandoffState(), started)

        try store.saveKeyboardHandoffState(acknowledged)
        let retrieved = try store.keyboardHandoffState()
        XCTAssertEqual(retrieved.requestID, requestID)
        XCTAssertEqual(retrieved.phase, .startAcknowledged)
        XCTAssertEqual(retrieved.message, "Starting")
        XCTAssertEqual(retrieved.recoveryAttemptCount, 1)

        try store.clearKeyboardHandoffState()
        XCTAssertEqual(try store.keyboardHandoffState(), .idle)
    }

    func testKeyboardHandoffRecoveryPolicyRetriesStaleStartOnce() throws {
        let requestID = UUID()
        let now = Date(timeIntervalSince1970: 1_000)
        let staleStart = KeyboardHandoffState(
            requestID: requestID,
            phase: .startRequested,
            message: "Starting",
            recoveryAttemptCount: 0,
            createdAt: now.addingTimeInterval(-11),
            updatedAt: now.addingTimeInterval(-11)
        )

        let action = KeyboardHandoffRecoveryPolicy.keyboardDefaults.action(
            for: staleStart,
            latestRuntimeStatus: nil,
            canUseRuntimeStart: true,
            now: now
        )

        guard case let .retry(retryAction, retryingState) = action else {
            return XCTFail("Expected stale start to retry once")
        }
        XCTAssertEqual(retryAction, .start)
        XCTAssertEqual(retryingState.phase, .startRequested)
        XCTAssertEqual(retryingState.message, "Retrying start")
        XCTAssertEqual(retryingState.recoveryAttemptCount, 1)
    }

    func testKeyboardHandoffRecoveryPolicyRecoversStaleStartAfterRetry() throws {
        let requestID = UUID()
        let now = Date(timeIntervalSince1970: 1_000)
        let staleStart = KeyboardHandoffState(
            requestID: requestID,
            phase: .startRequested,
            message: "Retrying start",
            recoveryAttemptCount: 1,
            createdAt: now.addingTimeInterval(-20),
            updatedAt: now.addingTimeInterval(-20)
        )

        let action = KeyboardHandoffRecoveryPolicy.keyboardDefaults.action(
            for: staleStart,
            latestRuntimeStatus: nil,
            canUseRuntimeStart: true,
            now: now
        )

        guard case let .recover(recoveryState) = action else {
            return XCTFail("Expected stale retried start to request recovery")
        }
        XCTAssertEqual(recoveryState.phase, .recoveryRequested)
        XCTAssertEqual(recoveryState.message, "Open Muesli to start")
        XCTAssertEqual(recoveryState.recoveryAttemptCount, 1)
    }

    func testKeyboardHandoffRecoveryPolicyRecoversStaleRecordingWithoutRetry() throws {
        let requestID = UUID()
        let now = Date(timeIntervalSince1970: 1_000)
        let staleRecording = KeyboardHandoffState(
            requestID: requestID,
            phase: .recordingStarted,
            message: "Listening",
            createdAt: now.addingTimeInterval(-46),
            updatedAt: now.addingTimeInterval(-46)
        )

        let action = KeyboardHandoffRecoveryPolicy.keyboardDefaults.action(
            for: staleRecording,
            latestRuntimeStatus: nil,
            canUseRuntimeStart: true,
            now: now
        )

        guard case let .recover(recoveryState) = action else {
            return XCTFail("Expected stale recording to request recovery")
        }
        XCTAssertEqual(recoveryState.phase, .recoveryRequested)
        XCTAssertEqual(recoveryState.message, "Open Muesli to continue")
        XCTAssertEqual(recoveryState.recoveryAttemptCount, 1)
    }

    func testKeyboardHandoffRecoveryPolicyRetriesCancellationIntent() throws {
        let requestID = UUID()
        let now = Date(timeIntervalSince1970: 1_000)
        let staleCancellation = KeyboardHandoffState(
            requestID: requestID,
            phase: .cancelRequested,
            message: "Cancelling",
            createdAt: now.addingTimeInterval(-9),
            updatedAt: now.addingTimeInterval(-9)
        )

        let action = KeyboardHandoffRecoveryPolicy.keyboardDefaults.action(
            for: staleCancellation,
            latestRuntimeStatus: nil,
            canUseRuntimeStart: true,
            now: now
        )

        guard case let .retry(retryAction, retryingState) = action else {
            return XCTFail("Expected stale cancellation to retry once")
        }
        XCTAssertEqual(retryAction, .cancel)
        XCTAssertEqual(retryingState.phase, .cancelRequested)
        XCTAssertEqual(retryingState.recoveryAttemptCount, 1)
    }

    func testKeyboardHandoffRecoveryPolicyIgnoresFreshActiveRuntimeStatus() throws {
        let requestID = UUID()
        let now = Date(timeIntervalSince1970: 1_000)
        let staleRecording = KeyboardHandoffState(
            requestID: requestID,
            phase: .recordingStarted,
            message: "Listening",
            createdAt: now.addingTimeInterval(-60),
            updatedAt: now.addingTimeInterval(-60)
        )
        let freshRuntimeStatus = KeyboardRuntimeStatus(
            isActive: true,
            activeRequestID: requestID,
            phase: .recording,
            message: "Listening",
            supportsBackgroundStart: true,
            updatedAt: now.addingTimeInterval(-2)
        )

        let action = KeyboardHandoffRecoveryPolicy.keyboardDefaults.action(
            for: staleRecording,
            latestRuntimeStatus: freshRuntimeStatus,
            canUseRuntimeStart: true,
            now: now
        )

        XCTAssertEqual(action, .none)
    }

    func testResultsHistoryReplacesResultForSameRequest() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("muesli-store-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let store = SharedStore(containerURL: directory)
        let requestID = UUID()

        try store.saveResult(.init(
            requestID: requestID,
            text: "first",
            createdAt: Date(timeIntervalSince1970: 100),
            engineIdentifier: "test"
        ))
        try store.saveResult(.init(
            requestID: requestID,
            text: "replacement",
            createdAt: Date(timeIntervalSince1970: 200),
            engineIdentifier: "test"
        ))

        XCTAssertEqual(try store.resultsHistory().map(\.text), ["replacement"])
    }

    func testResultsHistoryIsNotPruned() throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let store = SharedStore(containerURL: directory)
        for index in 0..<205 {
            try store.saveResult(.init(
                requestID: UUID(),
                text: "dictation \(index)",
                createdAt: Date(timeIntervalSince1970: TimeInterval(index)),
                engineIdentifier: "test"
            ))
        }

        XCTAssertEqual(try store.resultsHistory().count, 205)
        XCTAssertEqual(try sqliteInt("SELECT COUNT(*) FROM result_history", in: directory), 205)
    }

    func testHistorySnapshotReadsResultsSessionsAndTranscriptsTogether() throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let store = SharedStore(containerURL: directory)
        let session = RecordingSession(
            kind: .meeting,
            createdAt: Date(timeIntervalSince1970: 100),
            phase: .completed
        )
        let transcript = Transcript(
            sessionID: session.id,
            text: "Persisted transcript",
            createdAt: session.createdAt,
            engineIdentifier: "test"
        )
        let result = DictationResult(
            requestID: UUID(),
            sessionID: session.id,
            text: "Persisted voice note",
            createdAt: session.createdAt,
            engineIdentifier: "test"
        )
        try store.saveSession(session)
        try store.saveTranscript(transcript)
        try store.saveResult(result)

        let snapshot = try store.historySnapshot()

        XCTAssertEqual(snapshot.history, [result])
        XCTAssertEqual(snapshot.sessions.map(\.id), [session.id])
        XCTAssertEqual(snapshot.sessions.first?.phase, session.phase)
        XCTAssertEqual(snapshot.sessions.first?.cloudRecordName, session.id.uuidString)
        XCTAssertEqual(snapshot.transcripts, [transcript])
    }

    func testResultWritesPopulateNormalizedSyncColumns() throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let store = SharedStore(containerURL: directory)
        let result = DictationResult(
            id: UUID(),
            requestID: UUID(),
            sessionID: UUID(),
            text: "sync me",
            createdAt: Date(timeIntervalSince1970: 123),
            engineIdentifier: "parakeet-v3"
        )

        try store.saveResult(result)

        XCTAssertEqual(try sqliteString("SELECT session_id FROM result_history LIMIT 1", in: directory), result.sessionID?.uuidString)
        XCTAssertEqual(try sqliteString("SELECT text FROM result_history LIMIT 1", in: directory), "sync me")
        XCTAssertEqual(try sqliteString("SELECT engine_identifier FROM result_history LIMIT 1", in: directory), "parakeet-v3")
        XCTAssertEqual(try sqliteString("SELECT cloud_record_name FROM result_history LIMIT 1", in: directory), result.id.uuidString)
        XCTAssertEqual(try sqliteInt("SELECT sync_dirty FROM result_history LIMIT 1", in: directory), 1)
        XCTAssertGreaterThan(try sqliteDouble("SELECT updated_at FROM result_history LIMIT 1", in: directory), 0)
    }

    func testDirtyDictationSyncRecordPreservesPayloadSource() throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let store = SharedStore(containerURL: directory)
        let result = DictationResult(
            id: UUID(),
            requestID: UUID(),
            text: "synced mac edit",
            createdAt: Date(timeIntervalSince1970: 123),
            engineIdentifier: "icloud",
            source: "macos"
        )

        try store.saveResult(result)

        let record = try XCTUnwrap(try store.textRecordsNeedingSync().first { $0.kind == .dictation })
        XCTAssertEqual(record.source, "macos")
    }

    func testCloudSyncEngineStateRoundTripsAndClears() throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = SharedStore(containerURL: directory)
        let state = Data([0x43, 0x4B, 0x53, 0x45])

        XCTAssertNil(try store.cloudSyncStateData(forKey: "private-zone"))
        try store.saveCloudSyncStateData(state, forKey: "private-zone")
        XCTAssertEqual(try store.cloudSyncStateData(forKey: "private-zone"), state)
        try store.clearCloudSyncStateData(forKey: "private-zone")
        XCTAssertNil(try store.cloudSyncStateData(forKey: "private-zone"))
    }

    func testCloudSyncAccountScopeCanBeClaimedButNotReassigned() throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = SharedStore(containerURL: directory)

        XCTAssertTrue(try store.claimCloudSyncAccountScope("scope-a", forKey: "account-owner"))
        XCTAssertTrue(try store.claimCloudSyncAccountScope("scope-a", forKey: "account-owner"))
        XCTAssertFalse(try store.claimCloudSyncAccountScope("scope-b", forKey: "account-owner"))
        XCTAssertEqual(
            try store.cloudSyncStateData(forKey: "account-owner"),
            Data("scope-a".utf8)
        )
    }

    func testAccountVerificationNamesExcludeLocalOnlyRowsAndIncludeSyncedRows() throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = SharedStore(containerURL: directory)
        try store.saveResult(DictationResult(
            requestID: UUID(),
            text: "private local text",
            engineIdentifier: "test"
        ))
        let local = try XCTUnwrap(try store.textRecordsNeedingSync().first)

        XCTAssertTrue(try store.textRecordNamesRequiringAccountVerification().isEmpty)

        XCTAssertTrue(try store.markTextRecordSynced(
            kind: local.kind,
            recordName: local.id,
            changeTag: "server-change-tag",
            systemFields: Data([1, 2, 3]),
            recordUpdatedAt: local.updatedAt
        ))
        XCTAssertEqual(
            try store.textRecordNamesRequiringAccountVerification(),
            Set([local.id])
        )
    }

    func testDictationSyncRecordsIncludeLinkedSessionTiming() throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = SharedStore(containerURL: directory)
        let startedAt = Date(timeIntervalSince1970: 100)
        let endedAt = Date(timeIntervalSince1970: 145)
        let session = RecordingSession(
            kind: .quickDictation,
            startedAt: startedAt,
            endedAt: endedAt,
            phase: .completed,
            source: "ios"
        )
        try store.saveSession(session)
        let result = DictationResult(
            requestID: UUID(),
            sessionID: session.id,
            text: "timed sync record",
            engineIdentifier: "test"
        )
        try store.saveResult(result)

        let dirty = try XCTUnwrap(try store.textRecordsNeedingSync().first)
        let current = try XCTUnwrap(
            try store.textRecordsForSync(recordNames: [dirty.id])[dirty.id]
        )
        let migration = try XCTUnwrap(
            try store.textRecordsForSyncMigration().first { $0.id == dirty.id }
        )

        for record in [dirty, current, migration] {
            XCTAssertEqual(record.startedAt, startedAt)
            XCTAssertEqual(record.endedAt, endedAt)
            XCTAssertEqual(record.durationSeconds, 45, accuracy: 0.001)
        }
    }

    func testDictationTimingRepairRequeuesOnlyRecoverableRowsOnce() throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = SharedStore(containerURL: directory)
        let session = RecordingSession(
            kind: .quickDictation,
            startedAt: Date(timeIntervalSince1970: 100),
            endedAt: Date(timeIntervalSince1970: 130),
            phase: .completed,
            source: "ios"
        )
        try store.saveSession(session)
        let timed = DictationResult(
            requestID: UUID(),
            sessionID: session.id,
            text: "recoverable timing",
            engineIdentifier: "test"
        )
        let legacy = DictationResult(
            requestID: UUID(),
            text: "no linked timing",
            engineIdentifier: "test"
        )
        try store.saveResult(timed)
        try store.saveResult(legacy)

        for record in try store.textRecordsNeedingSync() where record.kind == .dictation {
            XCTAssertTrue(try store.markTextRecordSynced(
                kind: .dictation,
                recordName: record.id,
                changeTag: "saved-tag",
                systemFields: Data([1]),
                recordUpdatedAt: record.updatedAt
            ))
        }
        XCTAssertFalse(try store.hasTextRecordsNeedingSync())

        XCTAssertEqual(
            try store.requeueDictationsWithRecoverableTimingIfNeeded(repairKey: "timing-v1"),
            1
        )
        let requeued = try store.textRecordsNeedingSync()
        XCTAssertEqual(requeued.map(\.id), [timed.id.uuidString])
        XCTAssertEqual(try XCTUnwrap(requeued.first).durationSeconds, 30, accuracy: 0.001)

        XCTAssertEqual(
            try store.requeueDictationsWithRecoverableTimingIfNeeded(repairKey: "timing-v1"),
            0
        )
        XCTAssertEqual(try store.textRecordsNeedingSync().map(\.id), [timed.id.uuidString])
    }

    func testSyncRecordBatchLookupIncludesCloudSystemFields() throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = SharedStore(containerURL: directory)
        let recordID = UUID().uuidString
        let systemFields = Data([1, 2, 3, 4])
        let record = SyncTextRecord(
            id: recordID,
            kind: .dictation,
            title: nil,
            text: "server text",
            speakerTranscript: nil,
            summaryText: nil,
            manualNotes: nil,
            source: "ios",
            engineIdentifier: "icloud",
            createdAt: Date(timeIntervalSince1970: 100),
            updatedAt: Date(timeIntervalSince1970: 200),
            startedAt: nil,
            endedAt: nil,
            durationSeconds: 0,
            wordCount: 2,
            isDeleted: false,
            cloudChangeTag: "tag-1",
            cloudSystemFields: systemFields
        )

        XCTAssertTrue(try store.upsertSyncedTextRecord(record))
        let fetched = try XCTUnwrap(try store.textRecordsForSync(recordNames: [recordID])[recordID])
        XCTAssertEqual(fetched.cloudChangeTag, "tag-1")
        XCTAssertEqual(fetched.cloudSystemFields, systemFields)
        XCTAssertEqual(fetched.text, "server text")
    }

    func testUploadAcknowledgementDoesNotClearNewerLocalDictationEdit() throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = SharedStore(containerURL: directory)
        let id = UUID()
        let requestID = UUID()
        try store.saveResult(DictationResult(
            id: id,
            requestID: requestID,
            text: "version one",
            engineIdentifier: "test"
        ))
        let uploaded = try XCTUnwrap(try store.textRecordsNeedingSync().first)

        Thread.sleep(forTimeInterval: 0.01)
        try store.saveResult(DictationResult(
            id: id,
            requestID: requestID,
            text: "version two",
            engineIdentifier: "test"
        ))

        XCTAssertFalse(try store.markTextRecordSynced(
            kind: .dictation,
            recordName: id.uuidString,
            changeTag: "stale-upload-tag",
            systemFields: Data([9]),
            recordUpdatedAt: uploaded.updatedAt
        ))
        XCTAssertTrue(try store.hasTextRecordsNeedingSync())
        let pending = try XCTUnwrap(try store.textRecordsNeedingSync().first)
        XCTAssertEqual(pending.text, "version two")
        XCTAssertNil(pending.cloudSystemFields)
    }

    func testEqualTimestampFetchedRecordCannotOverwriteDirtyLocalDictation() throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = SharedStore(containerURL: directory)
        try store.saveResult(DictationResult(
            requestID: UUID(),
            text: "local value",
            engineIdentifier: "test"
        ))
        let local = try XCTUnwrap(try store.textRecordsNeedingSync().first)
        var remote = local
        remote.text = "different server value"
        remote.cloudSystemFields = Data([1])

        XCTAssertFalse(try store.upsertSyncedTextRecord(remote))
        XCTAssertEqual(try store.textRecordsNeedingSync().first?.text, "local value")
    }

    func testUploadAcknowledgementPersistsMetadataAndClearsExactLocalVersion() throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = SharedStore(containerURL: directory)
        let result = DictationResult(
            requestID: UUID(),
            text: "ready to acknowledge",
            engineIdentifier: "test"
        )
        try store.saveResult(result)
        let uploaded = try XCTUnwrap(try store.textRecordsNeedingSync().first)
        let systemFields = Data([5, 6, 7])

        XCTAssertTrue(try store.markTextRecordSynced(
            kind: .dictation,
            recordName: uploaded.id,
            changeTag: "saved-tag",
            systemFields: systemFields,
            recordUpdatedAt: uploaded.updatedAt
        ))
        XCTAssertFalse(try store.hasTextRecordsNeedingSync())
        let stored = try XCTUnwrap(try store.textRecordsForSync(recordNames: [uploaded.id])[uploaded.id])
        XCTAssertEqual(stored.cloudChangeTag, "saved-tag")
        XCTAssertEqual(stored.cloudSystemFields, systemFields)
    }

    func testZoneRecreationResetPreservesTextAndRequeuesRecordsWithoutStaleMetadata() throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = SharedStore(containerURL: directory)
        let result = DictationResult(
            requestID: UUID(),
            text: "must survive zone recreation",
            engineIdentifier: "test"
        )
        try store.saveResult(result)
        let uploaded = try XCTUnwrap(try store.textRecordsNeedingSync().first)
        XCTAssertTrue(try store.markTextRecordSynced(
            kind: .dictation,
            recordName: uploaded.id,
            changeTag: "deleted-zone-tag",
            systemFields: Data([8]),
            recordUpdatedAt: uploaded.updatedAt
        ))

        try store.resetTextRecordCloudMetadataForZoneRecreation()

        XCTAssertEqual(try store.resultsHistory().first?.text, "must survive zone recreation")
        let requeued = try XCTUnwrap(try store.textRecordsNeedingSync().first)
        XCTAssertNil(requeued.cloudChangeTag)
        XCTAssertNil(requeued.cloudSystemFields)
    }

    func testMeetingUploadAcknowledgementDoesNotClearNewerTranscriptEdit() throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = SharedStore(containerURL: directory)
        let transcriptID = UUID()
        let session = RecordingSession(
            id: UUID(),
            kind: .meeting,
            title: "Sync race",
            phase: .completed,
            transcriptID: transcriptID,
            engineIdentifier: "test",
            source: "ios"
        )
        try store.saveSession(session)
        try store.saveTranscript(Transcript(
            id: transcriptID,
            sessionID: session.id,
            text: "first transcript",
            engineIdentifier: "test"
        ))
        let uploaded = try XCTUnwrap(
            try store.textRecordsNeedingSync().first { $0.kind == .meeting }
        )

        Thread.sleep(forTimeInterval: 0.01)
        try store.saveTranscript(Transcript(
            id: transcriptID,
            sessionID: session.id,
            text: "newer transcript",
            engineIdentifier: "test"
        ))

        XCTAssertFalse(try store.markTextRecordSynced(
            kind: .meeting,
            recordName: uploaded.id,
            changeTag: "stale-meeting-tag",
            systemFields: Data([4]),
            recordUpdatedAt: uploaded.updatedAt
        ))
        let pending = try XCTUnwrap(
            try store.textRecordsNeedingSync().first { $0.kind == .meeting }
        )
        XCTAssertEqual(pending.text, "newer transcript")
        XCTAssertNil(pending.cloudSystemFields)
    }

    func testFetchedMeetingChecksTranscriptTimestampBeforeOverwriting() throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = SharedStore(containerURL: directory)
        let transcriptID = UUID()
        let session = RecordingSession(
            id: UUID(),
            kind: .meeting,
            title: "Transcript race",
            phase: .completed,
            transcriptID: transcriptID,
            engineIdentifier: "test",
            source: "ios"
        )
        try store.saveSession(session)
        try store.saveTranscript(Transcript(
            id: transcriptID,
            sessionID: session.id,
            text: "initial local transcript",
            engineIdentifier: "test"
        ))
        let initial = try XCTUnwrap(
            try store.textRecordsNeedingSync().first { $0.kind == .meeting }
        )

        Thread.sleep(forTimeInterval: 0.02)
        try store.saveTranscript(Transcript(
            id: transcriptID,
            sessionID: session.id,
            text: "newest local transcript",
            engineIdentifier: "test"
        ))
        var remote = initial
        remote.text = "intermediate server transcript"
        remote.updatedAt = initial.updatedAt.addingTimeInterval(0.001)

        XCTAssertFalse(try store.upsertSyncedTextRecord(remote))
        XCTAssertEqual(try store.transcript(for: session.id)?.text, "newest local transcript")
        XCTAssertTrue(try store.hasTextRecordsNeedingSync())
    }

    func testSyncedDictationPreservesLocalSessionLink() throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let store = SharedStore(containerURL: directory)
        let resultID = UUID()
        let requestID = UUID()
        let sessionID = UUID()
        let result = DictationResult(
            id: resultID,
            requestID: requestID,
            sessionID: sessionID,
            text: "local text",
            createdAt: Date(timeIntervalSince1970: 100),
            engineIdentifier: "parakeet-v3"
        )
        try store.saveResult(result)

        try store.upsertSyncedTextRecord(SyncTextRecord(
            id: resultID.uuidString,
            kind: .dictation,
            title: nil,
            text: "synced text",
            speakerTranscript: nil,
            summaryText: nil,
            manualNotes: nil,
            source: "ios",
            engineIdentifier: "parakeet-v3",
            createdAt: Date(timeIntervalSince1970: 100),
            updatedAt: Date(timeIntervalSinceNow: 60),
            startedAt: nil,
            endedAt: nil,
            durationSeconds: 0,
            wordCount: 2,
            isDeleted: false,
            cloudChangeTag: "server-tag"
        ))

        let synced = try XCTUnwrap(store.resultsHistory().first)
        XCTAssertEqual(synced.id, resultID)
        XCTAssertEqual(synced.requestID, requestID)
        XCTAssertEqual(synced.sessionID, sessionID)
        XCTAssertEqual(synced.text, "synced text")
        XCTAssertEqual(try sqliteString("SELECT session_id FROM result_history LIMIT 1", in: directory), sessionID.uuidString)
    }

    func testPendingCommandRoundTripsAndClears() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("muesli-store-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let store = SharedStore(containerURL: directory)
        let requestID = UUID()
        let command = DictationCommand(
            requestID: requestID,
            action: .stop,
            createdAt: Date(timeIntervalSince1970: 300)
        )

        try store.saveCommand(command)

        XCTAssertEqual(try store.pendingCommand(), command)

        try store.clearPendingCommand()

        XCTAssertNil(try store.pendingCommand())
    }

    func testKeyboardRuntimeStatusRoundTripsAndClears() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("muesli-store-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let store = SharedStore(containerURL: directory)
        let requestID = UUID()
        let status = KeyboardRuntimeStatus(
            isActive: true,
            activeRequestID: requestID,
            phase: .recording,
            message: "Listening",
            updatedAt: Date(timeIntervalSince1970: 500)
        )

        try store.saveKeyboardRuntimeStatus(status)

        XCTAssertEqual(try store.keyboardRuntimeStatus(), status)

        try store.clearKeyboardRuntimeStatus()

        XCTAssertNil(try store.keyboardRuntimeStatus())
    }

    func testKeyboardLiveTranscriptRoundTripsAndClears() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("muesli-store-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let store = SharedStore(containerURL: directory)
        let requestID = UUID()
        let transcript = KeyboardLiveTranscript(
            requestID: requestID,
            text: "partial dictation",
            updatedAt: Date(timeIntervalSince1970: 700)
        )

        try store.saveKeyboardLiveTranscript(transcript)

        XCTAssertEqual(try store.keyboardLiveTranscript(), transcript)

        try store.clearKeyboardLiveTranscript()

        XCTAssertNil(try store.keyboardLiveTranscript())
    }

    func testKeyboardModelCatalogAndSelectionRequestRoundTrip() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("muesli-store-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let bus = TestCrossProcessEventBus()
        let store = SharedStore(containerURL: directory, eventPoster: bus)
        let parakeet = KeyboardTranscriptionModelOption(
            rawValue: "parakeet-tdt-ctc-110m",
            displayName: "Parakeet 110M",
            shortName: "Parakeet 110M",
            capabilityLabel: "English only",
            isReady: true
        )
        let catalog = KeyboardTranscriptionModelCatalog(
            selectedRawValue: parakeet.rawValue,
            models: [parakeet],
            canSelectModels: true,
            updatedAt: Date(timeIntervalSince1970: 800)
        )
        let request = KeyboardTranscriptionModelSelectionRequest(
            modelRawValue: parakeet.rawValue,
            createdAt: Date(timeIntervalSince1970: 801)
        )

        try store.saveKeyboardModelCatalog(catalog)
        try store.saveKeyboardModelSelectionRequest(request)

        XCTAssertEqual(try store.keyboardModelCatalog(), catalog)
        XCTAssertEqual(try store.keyboardModelSelectionRequest(), request)
        XCTAssertTrue(bus.postedEvents.contains(.modelCatalogChanged))
        XCTAssertTrue(bus.postedEvents.contains(.modelSelectionRequested))

        try store.clearKeyboardModelSelectionRequest()
        XCTAssertNil(try store.keyboardModelSelectionRequest())
    }

    func testSavingPendingRequestDoesNotOverwriteStatus() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("muesli-store-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let store = SharedStore(containerURL: directory)
        let activeRequestID = UUID()

        try store.saveStatus(.init(requestID: activeRequestID, phase: .recording))
        try store.claimRequest(.init())

        XCTAssertEqual(try store.status().requestID, activeRequestID)
        XCTAssertEqual(try store.status().phase, .recording)
    }

    func testRecordingSessionsPersistSortedAndReplaceByID() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("muesli-store-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let store = SharedStore(containerURL: directory)
        let sessionID = UUID()
        let older = RecordingSession(
            id: sessionID,
            kind: .meeting,
            createdAt: Date(timeIntervalSince1970: 100),
            phase: .recording
        )
        var replacement = older
        replacement.phase = .transcriptionQueued
        let newer = RecordingSession(
            kind: .quickDictation,
            createdAt: Date(timeIntervalSince1970: 200),
            phase: .completed
        )

        try store.saveSession(older)
        try store.saveSession(replacement)
        try store.saveSession(newer)

        let sessions = try store.recordingSessions()
        XCTAssertEqual(sessions.map(\.id), [newer.id, sessionID])
        XCTAssertEqual(try store.recordingSession(id: sessionID)?.phase, .transcriptionQueued)
    }

    func testRecordingSessionsAreNotPruned() throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let store = SharedStore(containerURL: directory)
        for index in 0..<505 {
            try store.saveSession(.init(
                kind: .meeting,
                createdAt: Date(timeIntervalSince1970: TimeInterval(index)),
                phase: .completed
            ))
        }

        XCTAssertEqual(try store.recordingSessions().count, 505)
        XCTAssertEqual(try sqliteInt("SELECT COUNT(*) FROM recording_sessions", in: directory), 505)
    }

    func testSessionAndTranscriptWritesPopulateNormalizedSyncColumns() throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let store = SharedStore(containerURL: directory)
        let session = RecordingSession(
            id: UUID(),
            requestID: UUID(),
            kind: .meeting,
            title: "Team sync",
            createdAt: Date(timeIntervalSince1970: 100),
            startedAt: Date(timeIntervalSince1970: 90),
            endedAt: Date(timeIntervalSince1970: 120),
            phase: .completed,
            audioFileName: "meeting.wav",
            keepsAudioRecording: true,
            transcriptID: UUID(),
            engineIdentifier: "parakeet-v3"
        )
        let transcript = Transcript(
            id: try XCTUnwrap(session.transcriptID),
            sessionID: session.id,
            text: "hello",
            createdAt: Date(timeIntervalSince1970: 121),
            engineIdentifier: "parakeet-v3",
            speakerTranscript: "Speaker 1: hello",
            summaryText: "A greeting.",
            diarizationState: .completed,
            summaryState: .completed,
            summaryBackend: "chatgpt",
            summaryModel: "gpt-5.4-mini"
        )

        try store.saveSession(session)
        try store.saveTranscript(transcript)

        XCTAssertEqual(try sqliteString("SELECT title FROM recording_sessions LIMIT 1", in: directory), "Team sync")
        XCTAssertEqual(try sqliteString("SELECT audio_file_name FROM recording_sessions LIMIT 1", in: directory), "meeting.wav")
        XCTAssertEqual(try sqliteInt("SELECT keeps_audio_recording FROM recording_sessions LIMIT 1", in: directory), 1)
        XCTAssertEqual(try sqliteString("SELECT cloud_record_name FROM recording_sessions LIMIT 1", in: directory), session.id.uuidString)
        XCTAssertEqual(try sqliteInt("SELECT sync_dirty FROM recording_sessions LIMIT 1", in: directory), 1)

        XCTAssertEqual(try sqliteString("SELECT text FROM transcripts LIMIT 1", in: directory), "hello")
        XCTAssertEqual(try sqliteString("SELECT speaker_transcript FROM transcripts LIMIT 1", in: directory), "Speaker 1: hello")
        XCTAssertEqual(try sqliteString("SELECT summary_text FROM transcripts LIMIT 1", in: directory), "A greeting.")
        XCTAssertEqual(try sqliteString("SELECT summary_model FROM transcripts LIMIT 1", in: directory), "gpt-5.4-mini")
        XCTAssertEqual(try sqliteString("SELECT cloud_record_name FROM transcripts LIMIT 1", in: directory), transcript.id.uuidString)
        XCTAssertEqual(try sqliteInt("SELECT sync_dirty FROM transcripts LIMIT 1", in: directory), 1)
    }

    func testDirtyMeetingSyncRecordPreservesPayloadSource() throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let store = SharedStore(containerURL: directory)
        let session = RecordingSession(
            id: UUID(),
            requestID: UUID(),
            kind: .meeting,
            title: "Mac meeting",
            createdAt: Date(timeIntervalSince1970: 100),
            startedAt: Date(timeIntervalSince1970: 90),
            endedAt: Date(timeIntervalSince1970: 150),
            phase: .completed,
            transcriptID: UUID(),
            engineIdentifier: "icloud",
            source: "macos"
        )
        let transcript = Transcript(
            id: try XCTUnwrap(session.transcriptID),
            sessionID: session.id,
            text: "meeting transcript",
            createdAt: Date(timeIntervalSince1970: 151),
            engineIdentifier: "icloud"
        )

        try store.saveSession(session)
        try store.saveTranscript(transcript)

        let record = try XCTUnwrap(try store.textRecordsNeedingSync().first { $0.kind == .meeting })
        XCTAssertEqual(record.source, "macos")
    }

    func testMeetingSyncDecodersAgreeAcrossDirtyLookupAndMigrationQueries() throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = SharedStore(containerURL: directory)
        let transcriptID = UUID()
        let session = RecordingSession(
            id: UUID(),
            kind: .meeting,
            title: "Decoder contract",
            createdAt: Date(timeIntervalSince1970: 100),
            startedAt: Date(timeIntervalSince1970: 110),
            endedAt: Date(timeIntervalSince1970: 170),
            phase: .completed,
            transcriptID: transcriptID,
            engineIdentifier: "test",
            source: "ios"
        )
        try store.saveSession(session)
        try store.saveTranscript(Transcript(
            id: transcriptID,
            sessionID: session.id,
            text: "shared transcript",
            createdAt: Date(timeIntervalSince1970: 171),
            engineIdentifier: "test",
            speakerTranscript: "Speaker 1: shared transcript",
            summaryText: "Shared summary"
        ))
        try store.updateMeetingManualNotes(
            sessionID: session.id,
            manualNotes: "Shared notes"
        )

        let dirty = try XCTUnwrap(
            try store.textRecordsNeedingSync().first { $0.kind == .meeting }
        )
        let lookup = try XCTUnwrap(
            try store.textRecordsForSync(recordNames: [dirty.id])[dirty.id]
        )
        let migration = try XCTUnwrap(
            try store.textRecordsForSyncMigration().first { $0.id == dirty.id }
        )

        for record in [dirty, lookup, migration] {
            XCTAssertEqual(record.id, session.id.uuidString)
            XCTAssertEqual(record.title, "Decoder contract")
            XCTAssertEqual(record.text, "shared transcript")
            XCTAssertEqual(record.speakerTranscript, "Speaker 1: shared transcript")
            XCTAssertEqual(record.summaryText, "Shared summary")
            XCTAssertEqual(record.manualNotes, "Shared notes")
            XCTAssertEqual(record.startedAt, Date(timeIntervalSince1970: 110))
            XCTAssertEqual(record.endedAt, Date(timeIntervalSince1970: 170))
            XCTAssertEqual(record.durationSeconds, 60, accuracy: 0.001)
        }
    }

    func testMeetingManualNotesPersistAndSync() throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let store = SharedStore(containerURL: directory)
        let session = RecordingSession(
            id: UUID(),
            requestID: UUID(),
            kind: .meeting,
            title: "Design review",
            createdAt: Date(timeIntervalSince1970: 100),
            phase: .recording,
            source: "ios"
        )
        try store.saveSession(session)
        try store.updateMeetingManualNotes(sessionID: session.id, manualNotes: "Follow up with Alex.")

        let saved = try XCTUnwrap(try store.recordingSession(id: session.id))
        XCTAssertEqual(saved.manualNotes, "Follow up with Alex.")
        XCTAssertEqual(
            try sqliteString("SELECT manual_notes FROM recording_sessions WHERE id = '\(session.id.uuidString)'", in: directory),
            "Follow up with Alex."
        )

        XCTAssertNil(try store.textRecordsNeedingSync().first { $0.kind == .meeting })
        var completedSession = saved
        completedSession.phase = .completed
        try store.saveSession(completedSession)
        let record = try XCTUnwrap(try store.textRecordsNeedingSync().first { $0.kind == .meeting })
        XCTAssertEqual(record.manualNotes, "Follow up with Alex.")
    }

    func testMeetingTransitionCompareAndSetRejectsStaleOperation() throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = SharedStore(containerURL: directory)
        let operationID = UUID()
        var session = RecordingSession(kind: .meeting, phase: .recording)
        session.meetingOperationID = operationID
        try store.saveSession(session)

        XCTAssertNil(try store.transitionMeetingSession(
            id: session.id,
            expectedPhases: [.recording],
            expectedOperationID: UUID(),
            update: { $0.phase = .transcriptionQueued }
        ))
        XCTAssertEqual(try store.recordingSession(id: session.id)?.phase, .recording)

        let transitioned = try store.transitionMeetingSession(
            id: session.id,
            expectedPhases: [.recording],
            expectedOperationID: operationID,
            update: {
                $0.phase = .transcriptionQueued
                $0.meetingOperationID = nil
            }
        )
        XCTAssertEqual(transitioned?.phase, .transcriptionQueued)
    }

    func testMeetingDraftTranscriptPersistsWithoutChangingRecordingLifecycle() throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = SharedStore(containerURL: directory)
        let operationID = UUID()
        var session = RecordingSession(kind: .meeting, phase: .recording)
        session.meetingOperationID = operationID
        try store.saveSession(session)

        let draft = Transcript(
            sessionID: session.id,
            text: "First live segment",
            engineIdentifier: "test"
        )
        XCTAssertTrue(try store.saveMeetingDraftTranscript(
            draft,
            expectedOperationID: operationID
        ))

        let persistedSession = try XCTUnwrap(try store.recordingSession(id: session.id))
        XCTAssertEqual(persistedSession.phase, .recording)
        XCTAssertEqual(persistedSession.meetingOperationID, operationID)
        XCTAssertEqual(persistedSession.transcriptID, draft.id)
        XCTAssertEqual(try store.transcript(for: session.id)?.text, "First live segment")
    }

    func testLateMeetingDraftCannotOverwriteTranscriptAfterRecordingStops() throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = SharedStore(containerURL: directory)
        let operationID = UUID()
        var session = RecordingSession(kind: .meeting, phase: .recording)
        session.meetingOperationID = operationID
        try store.saveSession(session)

        let acceptedDraft = Transcript(
            sessionID: session.id,
            text: "Accepted while recording",
            engineIdentifier: "test"
        )
        XCTAssertTrue(try store.saveMeetingDraftTranscript(
            acceptedDraft,
            expectedOperationID: operationID
        ))
        _ = try store.transitionMeetingSession(
            id: session.id,
            expectedPhases: [.recording],
            expectedOperationID: operationID,
            update: {
                $0.phase = .transcriptionQueued
                $0.meetingOperationID = nil
            }
        )

        let lateDraft = Transcript(
            sessionID: session.id,
            text: "Late stale segment",
            engineIdentifier: "test"
        )
        XCTAssertFalse(try store.saveMeetingDraftTranscript(
            lateDraft,
            expectedOperationID: operationID
        ))
        XCTAssertEqual(try store.transcript(for: session.id)?.text, "Accepted while recording")
        XCTAssertEqual(try store.recordingSession(id: session.id)?.phase, .transcriptionQueued)
    }

    func testAtomicMeetingCompletionRejectsLateCallbackAfterCancellation() throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = SharedStore(containerURL: directory)
        let operationID = UUID()
        var session = RecordingSession(kind: .meeting, phase: .transcribing)
        session.meetingOperationID = operationID
        try store.saveSession(session)
        _ = try store.transitionMeetingSession(
            id: session.id,
            expectedPhases: [.transcribing],
            expectedOperationID: operationID,
            update: {
                $0.phase = .cancelled
                $0.meetingOperationID = nil
            }
        )

        var staleCompletion = session
        staleCompletion.phase = .completed
        staleCompletion.meetingOperationID = nil
        let transcript = Transcript(sessionID: session.id, text: "stale", engineIdentifier: "test")
        XCTAssertFalse(try store.completeMeetingSession(
            staleCompletion,
            transcript: transcript,
            expectedOperationID: operationID
        ))
        XCTAssertEqual(try store.recordingSession(id: session.id)?.phase, .cancelled)
        XCTAssertNil(try store.transcript(for: session.id))
    }

    func testAtomicMeetingCompletionCommitsTranscriptAndTerminalPhaseTogether() throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = SharedStore(containerURL: directory)
        let operationID = UUID()
        var session = RecordingSession(kind: .meeting, phase: .transcribing)
        session.meetingOperationID = operationID
        try store.saveSession(session)

        let transcript = Transcript(sessionID: session.id, text: "complete", engineIdentifier: "test")
        var completion = session
        completion.phase = .completed
        completion.meetingOperationID = nil
        completion.transcriptID = transcript.id
        XCTAssertTrue(try store.completeMeetingSession(
            completion,
            transcript: transcript,
            expectedOperationID: operationID
        ))
        XCTAssertEqual(try store.recordingSession(id: session.id)?.phase, .completed)
        XCTAssertEqual(try store.transcript(for: session.id)?.text, "complete")
    }

    func testNewerRemoteMeetingCannotOverwriteLocallyActiveLifecycle() throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = SharedStore(containerURL: directory)
        var session = RecordingSession(
            kind: .meeting,
            title: "Local live meeting",
            createdAt: Date(timeIntervalSince1970: 100),
            phase: .recording,
            source: "ios"
        )
        session.meetingOperationID = UUID()
        try store.saveSession(session)

        try store.upsertSyncedTextRecord(SyncTextRecord(
            id: session.id.uuidString,
            kind: .meeting,
            title: "Remote completed meeting",
            text: "remote transcript",
            speakerTranscript: nil,
            summaryText: "remote summary",
            manualNotes: nil,
            source: "macos",
            engineIdentifier: "icloud",
            createdAt: Date(timeIntervalSince1970: 100),
            updatedAt: Date().addingTimeInterval(3_600),
            startedAt: Date(timeIntervalSince1970: 100),
            endedAt: Date(timeIntervalSince1970: 200),
            durationSeconds: 100,
            wordCount: 4,
            isDeleted: false,
            cloudChangeTag: "remote-newer"
        ))

        let preserved = try XCTUnwrap(try store.recordingSession(id: session.id))
        XCTAssertEqual(preserved.phase, .recording)
        XCTAssertEqual(preserved.title, "Local live meeting")
        XCTAssertEqual(preserved.meetingOperationID, session.meetingOperationID)
        XCTAssertNil(try store.transcript(for: session.id))
    }

    func testUpdateMeetingManualNotesReportsMissingOrNonMeetingSession() throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let store = SharedStore(containerURL: directory)
        let dictationSession = RecordingSession(
            id: UUID(),
            requestID: UUID(),
            kind: .quickDictation,
            title: "Voice note",
            createdAt: Date(timeIntervalSince1970: 100),
            phase: .completed,
            source: "ios"
        )
        try store.saveSession(dictationSession)

        XCTAssertFalse(try store.updateMeetingManualNotes(sessionID: UUID(), manualNotes: "Missing"))
        XCTAssertFalse(try store.updateMeetingManualNotes(sessionID: dictationSession.id, manualNotes: "Wrong kind"))

        let saved = try XCTUnwrap(try store.recordingSession(id: dictationSession.id))
        XCTAssertNil(saved.manualNotes)
    }

    func testSyncedMeetingPreservesManualNotes() throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let store = SharedStore(containerURL: directory)
        let recordID = UUID().uuidString
        try store.upsertSyncedTextRecord(SyncTextRecord(
            id: recordID,
            kind: .meeting,
            title: "Mac sync",
            text: "Transcript",
            speakerTranscript: nil,
            summaryText: "Summary",
            manualNotes: "Mac-side written notes",
            source: "macos",
            engineIdentifier: "icloud",
            createdAt: Date(timeIntervalSince1970: 100),
            updatedAt: Date(timeIntervalSince1970: 150),
            startedAt: Date(timeIntervalSince1970: 90),
            endedAt: Date(timeIntervalSince1970: 140),
            durationSeconds: 50,
            wordCount: 4,
            isDeleted: false,
            cloudChangeTag: "tag"
        ))

        let sessionID = try XCTUnwrap(UUID(uuidString: recordID))
        let session = try XCTUnwrap(try store.recordingSession(id: sessionID))
        XCTAssertEqual(session.manualNotes, "Mac-side written notes")
        XCTAssertEqual(session.source, "macos")
        XCTAssertEqual(session.cloudRecordName, recordID)
    }

    func testSyncedMeetingDoesNotClobberNewerLocalManualNotesWithStaleRemoteNotes() throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let store = SharedStore(containerURL: directory)
        let session = RecordingSession(
            id: UUID(),
            requestID: nil,
            kind: .meeting,
            title: "Conflict sync",
            createdAt: Date(timeIntervalSince1970: 100),
            phase: .completed,
            transcriptID: UUID(),
            engineIdentifier: "icloud",
            source: "ios",
            cloudRecordName: nil
        )
        try store.saveSession(session)
        try store.saveTranscript(Transcript(
            id: try XCTUnwrap(session.transcriptID),
            sessionID: session.id,
            text: "Old transcript",
            createdAt: Date(timeIntervalSince1970: 100),
            engineIdentifier: "icloud",
            summaryText: "Old summary"
        ))
        try store.updateMeetingManualNotes(sessionID: session.id, manualNotes: "New local notes")

        try store.upsertSyncedTextRecord(SyncTextRecord(
            id: session.id.uuidString,
            kind: .meeting,
            title: "Conflict sync",
            text: "New remote transcript",
            speakerTranscript: nil,
            summaryText: "New remote summary",
            manualNotes: "Stale remote notes",
            source: "macos",
            engineIdentifier: "icloud",
            createdAt: Date(timeIntervalSince1970: 100),
            updatedAt: Date().addingTimeInterval(60),
            manualNotesUpdatedAt: Date(timeIntervalSince1970: 120),
            startedAt: Date(timeIntervalSince1970: 90),
            endedAt: Date(timeIntervalSince1970: 140),
            durationSeconds: 50,
            wordCount: 6,
            isDeleted: false,
            cloudChangeTag: "newer-transcript-tag"
        ))

        let syncedSession = try XCTUnwrap(try store.recordingSession(id: session.id))
        let syncedTranscript = try XCTUnwrap(try store.transcript(for: session.id))
        XCTAssertEqual(syncedSession.manualNotes, "New local notes")
        XCTAssertEqual(syncedTranscript.text, "New remote transcript")
        XCTAssertEqual(syncedTranscript.summaryText, "New remote summary")
    }

    func testStaleSyncedMeetingWithoutManualNotesDoesNotOverwriteNewerLocalState() throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let store = SharedStore(containerURL: directory)
        let transcriptID = UUID()
        let session = RecordingSession(
            id: UUID(),
            requestID: nil,
            kind: .meeting,
            title: "Local completed meeting",
            createdAt: Date(timeIntervalSince1970: 1_000),
            phase: .completed,
            transcriptID: transcriptID,
            engineIdentifier: "local-engine",
            source: "ios",
            cloudRecordName: nil
        )
        try store.saveSession(session)
        try store.saveTranscript(Transcript(
            id: transcriptID,
            sessionID: session.id,
            text: "Local completed transcript",
            createdAt: Date(timeIntervalSince1970: 1_000),
            engineIdentifier: "local-engine",
            summaryText: "Local summary"
        ))

        try store.upsertSyncedTextRecord(SyncTextRecord(
            id: session.id.uuidString,
            kind: .meeting,
            title: "Stale remote title",
            text: "Stale remote transcript",
            speakerTranscript: nil,
            summaryText: "Stale remote summary",
            manualNotes: nil,
            source: "macos",
            engineIdentifier: "icloud",
            createdAt: Date(timeIntervalSince1970: 900),
            updatedAt: Date(timeIntervalSince1970: 950),
            manualNotesUpdatedAt: nil,
            startedAt: Date(timeIntervalSince1970: 900),
            endedAt: Date(timeIntervalSince1970: 940),
            durationSeconds: 40,
            wordCount: 3,
            isDeleted: false,
            cloudChangeTag: "stale-tag"
        ))

        let syncedSession = try XCTUnwrap(try store.recordingSession(id: session.id))
        let syncedTranscript = try XCTUnwrap(try store.transcript(for: session.id))
        XCTAssertEqual(syncedSession.title, "Local completed meeting")
        XCTAssertEqual(syncedSession.phase, .completed)
        XCTAssertEqual(syncedSession.engineIdentifier, "local-engine")
        XCTAssertEqual(syncedTranscript.text, "Local completed transcript")
        XCTAssertEqual(syncedTranscript.summaryText, "Local summary")
    }

    func testSyncedMeetingWithoutSourceDefaultsToMacOrigin() throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let store = SharedStore(containerURL: directory)
        let recordID = UUID().uuidString
        try store.upsertSyncedTextRecord(SyncTextRecord(
            id: recordID,
            kind: .meeting,
            title: "Legacy Mac sync",
            text: "Transcript",
            speakerTranscript: nil,
            summaryText: nil,
            manualNotes: nil,
            source: nil,
            engineIdentifier: nil,
            createdAt: Date(timeIntervalSince1970: 100),
            updatedAt: Date(timeIntervalSince1970: 150),
            startedAt: Date(timeIntervalSince1970: 90),
            endedAt: Date(timeIntervalSince1970: 140),
            durationSeconds: 50,
            wordCount: 1,
            isDeleted: false,
            cloudChangeTag: "tag"
        ))

        let sessionID = try XCTUnwrap(UUID(uuidString: recordID))
        let session = try XCTUnwrap(try store.recordingSession(id: sessionID))
        XCTAssertEqual(session.source, "macos")
        XCTAssertEqual(session.cloudRecordName, recordID)
    }

    func testSyncedMacMeetingWithStaleIOSSourceClassifiesFromCloudRecordName() throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let store = SharedStore(containerURL: directory)
        let recordID = "meeting-\(UUID().uuidString)"
        try store.upsertSyncedTextRecord(SyncTextRecord(
            id: recordID,
            kind: .meeting,
            title: "Legacy source sync",
            text: "Transcript",
            speakerTranscript: nil,
            summaryText: nil,
            manualNotes: nil,
            source: "ios",
            engineIdentifier: nil,
            createdAt: Date(timeIntervalSince1970: 100),
            updatedAt: Date(timeIntervalSince1970: 150),
            startedAt: Date(timeIntervalSince1970: 90),
            endedAt: Date(timeIntervalSince1970: 140),
            durationSeconds: 50,
            wordCount: 1,
            isDeleted: false,
            cloudChangeTag: "tag"
        ))

        let session = try XCTUnwrap(try store.recordingSessions().first { $0.cloudRecordName == recordID })
        XCTAssertEqual(session.source, "ios")
        XCTAssertEqual(SyncOrigin.classify(source: session.source, cloudRecordName: session.cloudRecordName), .fromMac)
    }

    func testRecordingSessionDecodesLegacyPayloadWithoutAudioRetentionFlag() throws {
        let session = RecordingSession(
            kind: .meeting,
            createdAt: Date(timeIntervalSince1970: 100),
            phase: .completed,
            audioFileName: "session.wav"
        )
        let data = try JSONEncoder().encode(session)
        var payload = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        payload.removeValue(forKey: "keepsAudioRecording")
        let legacyData = try JSONSerialization.data(withJSONObject: payload)

        let decoded = try JSONDecoder().decode(RecordingSession.self, from: legacyData)

        XCTAssertFalse(decoded.keepsAudioRecording)
        XCTAssertEqual(decoded.audioFileName, "session.wav")
    }

    func testDeleteAudioFileRemovesRecordingFile() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("muesli-store-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let store = SharedStore(containerURL: directory)
        let url = try store.audioFileURL(fileName: "session.wav")
        try Data("audio".utf8).write(to: url)

        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))

        try store.deleteAudioFile(fileName: "session.wav")

        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
    }

    func testDictationAudioFileNameUsesTimestamp() throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let store = SharedStore(containerURL: directory)
        var components = DateComponents()
        components.calendar = Calendar(identifier: .gregorian)
        components.timeZone = .current
        components.year = 2026
        components.month = 6
        components.day = 21
        components.hour = 9
        components.minute = 7
        components.second = 5
        let date = try XCTUnwrap(components.date)

        let url = try store.newDictationAudioFileURL(startedAt: date)

        XCTAssertEqual(url.lastPathComponent, "dictation-20260621-090705.wav")
    }

    func testTranscriptReplacesExistingTranscriptForSession() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("muesli-store-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let store = SharedStore(containerURL: directory)
        let sessionID = UUID()

        try store.saveTranscript(.init(
            sessionID: sessionID,
            text: "first",
            createdAt: Date(timeIntervalSince1970: 100),
            engineIdentifier: "test"
        ))
        try store.saveTranscript(.init(
            sessionID: sessionID,
            text: "replacement",
            createdAt: Date(timeIntervalSince1970: 200),
            engineIdentifier: "test"
        ))

        XCTAssertEqual(try store.transcripts().map(\.text), ["replacement"])
        XCTAssertEqual(try store.transcript(for: sessionID)?.text, "replacement")
    }

    func testTranscriptDecodesLegacyPayloadWithoutMeetingProcessingFields() throws {
        let transcript = Transcript(
            sessionID: UUID(),
            text: "legacy transcript",
            createdAt: Date(timeIntervalSince1970: 100),
            engineIdentifier: "test"
        )
        let data = try JSONEncoder().encode(transcript)
        var payload = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        payload.removeValue(forKey: "speakerTranscript")
        payload.removeValue(forKey: "summaryText")
        payload.removeValue(forKey: "diarizationState")
        payload.removeValue(forKey: "summaryState")
        let legacyData = try JSONSerialization.data(withJSONObject: payload)

        let decoded = try JSONDecoder().decode(Transcript.self, from: legacyData)

        XCTAssertEqual(decoded.text, "legacy transcript")
        XCTAssertEqual(decoded.diarizationState, .notStarted)
        XCTAssertEqual(decoded.summaryState, .notStarted)
        XCTAssertNil(decoded.summaryText)
    }

    func testCustomWordsPersistAndRemove() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("muesli-store-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let store = SharedStore(containerURL: directory)
        let entry = CustomWord(
            word: "Parakeet v3",
            replacement: "Parakeet v3",
            createdAt: Date(timeIntervalSince1970: 700)
        )

        try store.saveCustomWords([])
        try store.addCustomWord(entry)

        XCTAssertEqual(try store.customWords(), [entry])

        try store.removeCustomWord(id: entry.id)

        XCTAssertEqual(try store.customWords(), [])
        XCTAssertEqual(try sqliteInt("SELECT COUNT(*) FROM custom_words WHERE id = '\(entry.id.uuidString)'", in: directory), 1)
        XCTAssertNotNil(try sqliteOptionalDouble("SELECT deleted_at FROM custom_words WHERE id = '\(entry.id.uuidString)'", in: directory))
        XCTAssertEqual(try sqliteInt("SELECT sync_dirty FROM custom_words WHERE id = '\(entry.id.uuidString)'", in: directory), 1)
    }

    func testLegacyV1SQLiteRowsMigrateIntoNormalizedColumns() throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let encoder = JSONEncoder()
        let result = DictationResult(
            id: UUID(),
            requestID: UUID(),
            sessionID: UUID(),
            text: "legacy sqlite dictation",
            createdAt: Date(timeIntervalSince1970: 10),
            engineIdentifier: "parakeet-v3"
        )
        let session = RecordingSession(
            id: UUID(),
            requestID: UUID(),
            kind: .meeting,
            title: "Legacy meeting",
            createdAt: Date(timeIntervalSince1970: 20),
            startedAt: Date(timeIntervalSince1970: 19),
            phase: .completed,
            audioFileName: "legacy.wav",
            keepsAudioRecording: true,
            engineIdentifier: "parakeet-v3"
        )
        let transcript = Transcript(
            id: UUID(),
            sessionID: session.id,
            text: "legacy transcript",
            createdAt: Date(timeIntervalSince1970: 30),
            engineIdentifier: "parakeet-v3",
            summaryText: "Legacy notes",
            summaryState: .completed,
            summaryBackend: "openrouter",
            summaryModel: "gpt-5.5"
        )
        let customWord = CustomWord(
            id: UUID(),
            word: "muesli",
            replacement: "Muesli",
            matchingThreshold: 0.9,
            createdAt: Date(timeIntervalSince1970: 40)
        )

        try createLegacyV1Database(
            in: directory,
            result: (result, try encoder.encode(result)),
            session: (session, try encoder.encode(session)),
            transcript: (transcript, try encoder.encode(transcript)),
            customWord: (customWord, try encoder.encode(customWord))
        )

        let store = SharedStore(containerURL: directory)
        var expectedSession = session
        expectedSession.cloudRecordName = session.id.uuidString

        XCTAssertEqual(try store.resultsHistory(), [result])
        XCTAssertEqual(try store.recordingSessions(), [expectedSession])
        XCTAssertEqual(try store.transcript(for: session.id), transcript)
        XCTAssertEqual(try store.customWords(), [customWord])
        XCTAssertEqual(try sqliteInt("PRAGMA user_version", in: directory), 7)
        XCTAssertEqual(try sqliteString("SELECT text FROM result_history LIMIT 1", in: directory), "legacy sqlite dictation")
        XCTAssertEqual(try sqliteString("SELECT audio_file_name FROM recording_sessions LIMIT 1", in: directory), "legacy.wav")
        XCTAssertEqual(try sqliteString("SELECT summary_text FROM transcripts LIMIT 1", in: directory), "Legacy notes")
        XCTAssertEqual(try sqliteDouble("SELECT matching_threshold FROM custom_words LIMIT 1", in: directory), 0.9, accuracy: 0.001)
    }

    func testClearingAModelPickLeavesANewerOne() throws {
        let directory = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("model-pick-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = Muesli.SharedStore(containerURL: directory)
        let older = Muesli.KeyboardTranscriptionModelSelectionRequest(modelRawValue: "parakeet-redux")
        let newer = Muesli.KeyboardTranscriptionModelSelectionRequest(modelRawValue: "nemotron-3.5")
        try store.saveKeyboardModelSelectionRequest(newer)

        XCTAssertFalse(try store.clearKeyboardModelSelectionRequest(id: older.id))
        XCTAssertEqual(try store.keyboardModelSelectionRequest()?.id, newer.id)
        XCTAssertTrue(try store.clearKeyboardModelSelectionRequest(id: newer.id))
        XCTAssertNil(try store.keyboardModelSelectionRequest())
    }

    /// The app clears an older pick while the keyboard (another process, here
    /// another store on the same file) saves a newer one. The newer pick must
    /// survive every interleaving.
    func testClearingAModelPickRacingANewerSaveKeepsTheNewerOne() throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let app = Muesli.SharedStore(containerURL: directory)
        let keyboard = Muesli.SharedStore(containerURL: directory)

        for _ in 0..<100 {
            let older = Muesli.KeyboardTranscriptionModelSelectionRequest(modelRawValue: "parakeet-redux")
            let newer = Muesli.KeyboardTranscriptionModelSelectionRequest(modelRawValue: "nemotron-3.5")
            try app.saveKeyboardModelSelectionRequest(older)
            DispatchQueue.concurrentPerform(iterations: 2) { index in
                if index == 0 {
                    _ = try? app.clearKeyboardModelSelectionRequest(id: older.id)
                } else {
                    try? keyboard.saveKeyboardModelSelectionRequest(newer)
                }
            }
            XCTAssertEqual(try app.keyboardModelSelectionRequest()?.id, newer.id)
        }
    }

    func testWatchImportJobsAndSegmentsPersistAndCascadeDelete() throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = SharedStore(containerURL: directory)
        let captureID = UUID()

        // Segment arriving before manifest creates stub parent job safely without FK failure.
        let segment0 = PersistedWatchImportSegment(
            captureID: captureID,
            segmentIndex: 0,
            fileName: "000000.m4a",
            byteCount: 1024,
            sha256Hex: "abc123",
            descriptorPayload: Data("seg0".utf8),
            verifiedAt: Date(timeIntervalSince1970: 1_000)
        )
        try store.saveWatchImportSegment(segment0)
        XCTAssertEqual(try store.watchImportSegments(captureID: captureID), [segment0])
        XCTAssertEqual(try store.watchImportJob(captureID: captureID)?.state, "receiving")

        let job = PersistedWatchImportJob(
            captureID: captureID,
            kind: "meeting",
            source: "watch",
            state: "staged",
            expectedSegmentCount: 2,
            sessionID: captureID,
            manifestPayload: Data("manifest".utf8),
            resultPayload: nil,
            failureReason: nil,
            updatedAt: Date(timeIntervalSince1970: 1_050),
            payload: Data("job-payload".utf8)
        )
        try store.saveWatchImportJob(job)

        let segment1 = PersistedWatchImportSegment(
            captureID: captureID,
            segmentIndex: 1,
            fileName: "000001.m4a",
            byteCount: 2048,
            sha256Hex: "def456",
            descriptorPayload: Data("seg1".utf8),
            verifiedAt: Date(timeIntervalSince1970: 1_060)
        )
        try store.saveWatchImportSegment(segment1)

        XCTAssertEqual(try store.watchImportJob(captureID: captureID), job)
        XCTAssertEqual(try store.watchImportJobs(), [job])
        XCTAssertEqual(try store.watchImportSegments(captureID: captureID), [segment0, segment1])

        // Deleting parent job cascades to segments via foreign key.
        try store.deleteWatchImportJob(captureID: captureID)
        XCTAssertNil(try store.watchImportJob(captureID: captureID))
        XCTAssertEqual(try store.watchImportSegments(captureID: captureID), [])
    }

    func testRecentWatchResultSummariesFilterLimitAndBoundPreviews() throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = SharedStore(containerURL: directory)

        // Unrelated iOS and Mac records must never appear in Watch summaries.
        let phoneSession = RecordingSession(
            requestID: UUID(),
            kind: .quickDictation,
            createdAt: Date(timeIntervalSince1970: 10_000),
            startedAt: Date(timeIntervalSince1970: 9_990),
            endedAt: Date(timeIntervalSince1970: 10_000),
            phase: .completed,
            source: "ios"
        )
        try store.saveSession(phoneSession)
        try store.saveResult(DictationResult(
            requestID: phoneSession.requestID!,
            sessionID: phoneSession.id,
            text: "Phone only note",
            createdAt: phoneSession.createdAt,
            engineIdentifier: "parakeet",
            source: "ios"
        ))

        let longVoiceText = String(repeating: "w", count: 700)
        for index in 0..<22 {
            let timestamp = Date(timeIntervalSince1970: Double(1_000 + index * 10))
            let isMeeting = index == 21
            let requestID = isMeeting ? nil : UUID()
            let session = RecordingSession(
                requestID: requestID,
                kind: isMeeting ? .meeting : .quickDictation,
                title: isMeeting ? "Watch Standup" : "Quick Dictation",
                createdAt: timestamp,
                startedAt: timestamp.addingTimeInterval(-30),
                endedAt: timestamp,
                phase: .completed,
                source: isMeeting ? "watch-remote-iphone" : "watch"
            )
            try store.saveSession(session)
            if isMeeting {
                try store.saveTranscript(Transcript(
                    sessionID: session.id,
                    text: "One two three four five",
                    createdAt: timestamp,
                    engineIdentifier: "parakeet"
                ))
            } else {
                try store.saveResult(DictationResult(
                    requestID: requestID!,
                    sessionID: session.id,
                    text: index == 20 ? longVoiceText : "Watch note \(index)",
                    createdAt: timestamp,
                    engineIdentifier: "parakeet",
                    source: "watch"
                ))
            }
        }

        let summaries = try store.recentWatchResultSummaries(limit: 20)
        XCTAssertEqual(summaries.count, 20)
        XCTAssertTrue(summaries.allSatisfy { SyncOrigin.isWatchSource($0.source) })

        let newestMeeting = try XCTUnwrap(summaries.first)
        XCTAssertEqual(newestMeeting.kind, .meeting)
        XCTAssertEqual(newestMeeting.source, "watch-remote-iphone")
        XCTAssertEqual(newestMeeting.resolvedTitle, "Watch Standup")
        XCTAssertEqual(newestMeeting.wordCount, 5)
        XCTAssertEqual(newestMeeting.transcriptPreview, "")
        XCTAssertEqual(newestMeeting.durationSeconds, 30, accuracy: 0.01)

        let boundedVoiceNote = summaries[1]
        XCTAssertEqual(boundedVoiceNote.kind, .quickDictation)
        XCTAssertEqual(boundedVoiceNote.transcriptPreview.count, PersistedWatchHistorySummary.transcriptPreviewLimit)
    }

    func testWatchStagingDirectoryExcludesBackupAndIsIgnoredByAudioFileAudit() throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = SharedStore(containerURL: directory)
        let captureID = UUID()

        let segmentURL = try store.watchStagedSegmentURL(captureID: captureID, index: 0)
        try Data("fake-aac".utf8).write(to: segmentURL)

        let stagingDir = try store.watchStagingDirectoryURL(captureID: captureID)
        let values = try stagingDir.resourceValues(forKeys: [.isExcludedFromBackupKey])
        XCTAssertEqual(values.isExcludedFromBackup, true)

        let audit = try store.audioFileAudit()
        XCTAssertEqual(audit.onDisk, 0)
        XCTAssertEqual(audit.orphaned, 0)

        try store.deleteWatchStagingDirectory(captureID: captureID)
        XCTAssertFalse(FileManager.default.fileExists(atPath: stagingDir.path))
    }

    func testCloudKitSyncRoundTripPreservesWatchLocalSource() throws {
        let sourceDir = try makeTemporaryDirectory()
        let destDir = try makeTemporaryDirectory()
        defer {
            try? FileManager.default.removeItem(at: sourceDir)
            try? FileManager.default.removeItem(at: destDir)
        }

        let sourceStore = SharedStore(containerURL: sourceDir)
        let destStore = SharedStore(containerURL: destDir)

        let dictationReqID = UUID()
        try sourceStore.saveResult(DictationResult(
            requestID: dictationReqID,
            text: "Synced from watch",
            createdAt: Date(timeIntervalSince1970: 500),
            engineIdentifier: "parakeet",
            source: "watch"
        ))

        let meetingSession = RecordingSession(
            kind: .meeting,
            title: "Watch Meeting",
            createdAt: Date(timeIntervalSince1970: 600),
            startedAt: Date(timeIntervalSince1970: 550),
            endedAt: Date(timeIntervalSince1970: 600),
            phase: .completed,
            source: "watch-remote-iphone"
        )
        try sourceStore.saveSession(meetingSession)
        try sourceStore.saveTranscript(Transcript(
            sessionID: meetingSession.id,
            text: "Meeting transcript from watch remote mic",
            createdAt: Date(timeIntervalSince1970: 600),
            engineIdentifier: "parakeet"
        ))

        let records = try sourceStore.textRecordsNeedingSync()
        XCTAssertEqual(records.count, 2)
        for record in records {
            XCTAssertEqual(record.source, "ios")
            XCTAssertTrue(SyncOrigin.isWatchSource(record.localSource))
            XCTAssertTrue(try destStore.upsertSyncedTextRecord(record))
        }

        let syncedResult = try XCTUnwrap(try destStore.resultsHistory().first)
        XCTAssertEqual(syncedResult.source, "watch")
        XCTAssertEqual(syncedResult.syncOrigin, .thisAppleWatch)

        let syncedMeeting = try XCTUnwrap(try destStore.recordingSessions().first { $0.kind == .meeting })
        XCTAssertEqual(syncedMeeting.source, "watch-remote-iphone")
        XCTAssertEqual(syncedMeeting.syncOrigin, .thisAppleWatch)
    }
}

private extension SharedStoreTests {
    func makeTemporaryDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("muesli-store-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    func sqliteColumnNames(table: String, in directory: URL) throws -> Set<String> {
        Set(try sqliteStrings("PRAGMA table_info(\(table))", column: 1, in: directory))
    }

    func sqliteInt(_ sql: String, in directory: URL) throws -> Int {
        Int(try sqliteDouble(sql, in: directory))
    }

    func sqliteDouble(_ sql: String, in directory: URL) throws -> Double {
        try sqliteScalar(sql, in: directory) { statement in
            sqlite3_column_double(statement, 0)
        }
    }

    func sqliteOptionalDouble(_ sql: String, in directory: URL) throws -> Double? {
        try sqliteScalar(sql, in: directory) { statement in
            guard sqlite3_column_type(statement, 0) != SQLITE_NULL else { return nil }
            return sqlite3_column_double(statement, 0)
        }
    }

    func sqliteString(_ sql: String, in directory: URL) throws -> String? {
        try sqliteScalar(sql, in: directory) { statement in
            guard sqlite3_column_type(statement, 0) != SQLITE_NULL,
                  let text = sqlite3_column_text(statement, 0) else {
                return nil
            }
            return String(cString: text)
        }
    }

    func sqliteStrings(_ sql: String, column: Int32, in directory: URL) throws -> [String] {
        let database = try openSQLiteDatabase(in: directory)
        defer { sqlite3_close(database) }

        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK,
              let statement else {
            throw SQLiteTestError.prepare(sqliteError(database))
        }
        defer { sqlite3_finalize(statement) }

        var rows: [String] = []
        while sqlite3_step(statement) == SQLITE_ROW {
            guard let text = sqlite3_column_text(statement, column) else { continue }
            rows.append(String(cString: text))
        }
        return rows
    }

    func sqliteScalar<T>(_ sql: String, in directory: URL, read: (OpaquePointer) throws -> T) throws -> T {
        let database = try openSQLiteDatabase(in: directory)
        defer { sqlite3_close(database) }

        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK,
              let statement else {
            throw SQLiteTestError.prepare(sqliteError(database))
        }
        defer { sqlite3_finalize(statement) }

        guard sqlite3_step(statement) == SQLITE_ROW else {
            throw SQLiteTestError.missingRow
        }
        return try read(statement)
    }

    func openSQLiteDatabase(in directory: URL) throws -> OpaquePointer {
        var database: OpaquePointer?
        let url = directory.appendingPathComponent("Muesli.sqlite")
        guard sqlite3_open_v2(url.path, &database, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK,
              let database else {
            throw SQLiteTestError.open("Could not open SQLite test database")
        }
        return database
    }

    func createLegacyV1Database(
        in directory: URL,
        result: (model: DictationResult, payload: Data),
        session: (model: RecordingSession, payload: Data),
        transcript: (model: Transcript, payload: Data),
        customWord: (model: CustomWord, payload: Data)
    ) throws {
        var database: OpaquePointer?
        let url = directory.appendingPathComponent("Muesli.sqlite")
        guard sqlite3_open_v2(url.path, &database, SQLITE_OPEN_CREATE | SQLITE_OPEN_READWRITE, nil) == SQLITE_OK,
              let database else {
            throw SQLiteTestError.open("Could not create SQLite test database")
        }
        defer { sqlite3_close(database) }

        try sqliteExec(
            """
            CREATE TABLE key_values (
                key TEXT PRIMARY KEY NOT NULL,
                payload BLOB NOT NULL,
                updated_at REAL NOT NULL
            );
            CREATE TABLE result_pickups (
                request_id TEXT PRIMARY KEY NOT NULL,
                payload BLOB NOT NULL,
                updated_at REAL NOT NULL
            );
            CREATE TABLE result_history (
                id TEXT NOT NULL,
                request_id TEXT PRIMARY KEY NOT NULL,
                created_at REAL NOT NULL,
                payload BLOB NOT NULL
            );
            CREATE TABLE recording_sessions (
                id TEXT PRIMARY KEY NOT NULL,
                request_id TEXT UNIQUE,
                kind TEXT NOT NULL,
                phase TEXT NOT NULL,
                created_at REAL NOT NULL,
                payload BLOB NOT NULL
            );
            CREATE TABLE transcripts (
                id TEXT PRIMARY KEY NOT NULL,
                session_id TEXT UNIQUE NOT NULL,
                created_at REAL NOT NULL,
                engine_identifier TEXT NOT NULL,
                payload BLOB NOT NULL
            );
            CREATE TABLE custom_words (
                id TEXT PRIMARY KEY NOT NULL,
                word TEXT NOT NULL,
                created_at REAL NOT NULL,
                is_enabled INTEGER NOT NULL,
                payload BLOB NOT NULL
            );
            PRAGMA user_version = 1;
            """,
            database
        )

        try sqliteInsertBlob(
            """
            INSERT INTO result_history (id, request_id, created_at, payload)
            VALUES (?, ?, ?, ?)
            """,
            database,
            values: [
                .text(result.model.id.uuidString),
                .text(result.model.requestID.uuidString),
                .double(result.model.createdAt.timeIntervalSince1970),
                .blob(result.payload)
            ]
        )
        try sqliteInsertBlob(
            """
            INSERT INTO recording_sessions (id, request_id, kind, phase, created_at, payload)
            VALUES (?, ?, ?, ?, ?, ?)
            """,
            database,
            values: [
                .text(session.model.id.uuidString),
                .text(session.model.requestID?.uuidString),
                .text(session.model.kind.rawValue),
                .text(session.model.phase.rawValue),
                .double(session.model.createdAt.timeIntervalSince1970),
                .blob(session.payload)
            ]
        )
        try sqliteInsertBlob(
            """
            INSERT INTO transcripts (id, session_id, created_at, engine_identifier, payload)
            VALUES (?, ?, ?, ?, ?)
            """,
            database,
            values: [
                .text(transcript.model.id.uuidString),
                .text(transcript.model.sessionID.uuidString),
                .double(transcript.model.createdAt.timeIntervalSince1970),
                .text(transcript.model.engineIdentifier),
                .blob(transcript.payload)
            ]
        )
        try sqliteInsertBlob(
            """
            INSERT INTO custom_words (id, word, created_at, is_enabled, payload)
            VALUES (?, ?, ?, ?, ?)
            """,
            database,
            values: [
                .text(customWord.model.id.uuidString),
                .text(customWord.model.word),
                .double(customWord.model.createdAt.timeIntervalSince1970),
                .int(customWord.model.isEnabled ? 1 : 0),
                .blob(customWord.payload)
            ]
        )
    }

    func sqliteExec(_ sql: String, _ database: OpaquePointer) throws {
        var errorMessage: UnsafeMutablePointer<CChar>?
        let result = sqlite3_exec(database, sql, nil, nil, &errorMessage)
        guard result == SQLITE_OK else {
            let message = errorMessage.map { String(cString: $0) } ?? sqliteError(database)
            sqlite3_free(errorMessage)
            throw SQLiteTestError.exec(message)
        }
    }

    func sqliteInsertBlob(_ sql: String, _ database: OpaquePointer, values: [SQLiteValue]) throws {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK,
              let statement else {
            throw SQLiteTestError.prepare(sqliteError(database))
        }
        defer { sqlite3_finalize(statement) }

        for (index, value) in values.enumerated() {
            let position = Int32(index + 1)
            let result: Int32
            switch value {
            case .text(let string):
                if let string {
                    result = sqlite3_bind_text(statement, position, string, -1, sqliteTransient)
                } else {
                    result = sqlite3_bind_null(statement, position)
                }
            case .double(let double):
                result = sqlite3_bind_double(statement, position, double)
            case .int(let int):
                result = sqlite3_bind_int64(statement, position, sqlite3_int64(int))
            case .blob(let data):
                result = data.withUnsafeBytes { buffer in
                    sqlite3_bind_blob(statement, position, buffer.baseAddress, Int32(data.count), sqliteTransient)
                }
            }
            guard result == SQLITE_OK else {
                throw SQLiteTestError.bind(sqliteError(database))
            }
        }

        guard sqlite3_step(statement) == SQLITE_DONE else {
            throw SQLiteTestError.exec(sqliteError(database))
        }
    }

    func sqliteError(_ database: OpaquePointer) -> String {
        sqlite3_errmsg(database).map { String(cString: $0) } ?? "unknown SQLite error"
    }
}

private enum SQLiteValue {
    case text(String?)
    case double(Double)
    case int(Int)
    case blob(Data)
}

private enum SQLiteTestError: Error {
    case open(String)
    case prepare(String)
    case bind(String)
    case exec(String)
    case missingRow
}

private let sqliteTransient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

private final class TestCrossProcessEventBus: CrossProcessEventStreaming, @unchecked Sendable {
    private let lock = NSLock()
    private var continuations: [UUID: AsyncStream<CrossProcessEvent>.Continuation] = [:]
    private var eventsStorage: [CrossProcessEvent] = []

    var postedEvents: [CrossProcessEvent] {
        lock.lock()
        defer { lock.unlock() }
        return eventsStorage
    }

    func post(_ event: CrossProcessEvent) {
        lock.lock()
        eventsStorage.append(event)
        let currentContinuations = Array(continuations.values)
        lock.unlock()
        for continuation in currentContinuations {
            continuation.yield(event)
        }
    }

    func events() -> AsyncStream<CrossProcessEvent> {
        let id = UUID()
        return AsyncStream { continuation in
            lock.lock()
            continuations[id] = continuation
            lock.unlock()
            continuation.onTermination = { [weak self] _ in
                guard let self else { return }
                self.lock.lock()
                self.continuations[id] = nil
                self.lock.unlock()
            }
        }
    }

}
