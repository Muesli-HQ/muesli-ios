import XCTest
import AppIntents
import AVFoundation
#if canImport(MuesliDev)
@testable import MuesliDev
private typealias AppSharedStore = MuesliDev.SharedStore
private typealias AppActionButtonCaptureMode = MuesliDev.ActionButtonCaptureMode
#else
@testable import Muesli
private typealias AppSharedStore = Muesli.SharedStore
private typealias AppActionButtonCaptureMode = Muesli.ActionButtonCaptureMode
#endif

@MainActor
final class ActionButtonDictationTests: XCTestCase {
    func testActionButtonDeliveryUsesVisibleFreshKeyboardAndPreservesClipboardOutput() throws {
        // Keep freshness independent of coordinator startup and CI scheduling.
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let cases: [(status: KeyboardExtensionStatus?, shouldInsert: Bool)] = [
            (.init(lastSeenAt: now, hasOpenAccess: true), true),
            (.init(lastSeenAt: now.addingTimeInterval(-3.499), hasOpenAccess: true), true),
            (.init(lastSeenAt: now.addingTimeInterval(-3.5), hasOpenAccess: true), false),
            (.init(lastSeenAt: now, hasOpenAccess: true, isVisible: false), false),
            (.init(lastSeenAt: now.addingTimeInterval(-10), hasOpenAccess: true), false),
            (.init(lastSeenAt: now, hasOpenAccess: false), false),
            (nil, false)
        ]
        for (status, shouldInsert) in cases {
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: directory) }
            let bus = ActionButtonStubEventBus()
            let store = SharedStore(containerURL: directory, eventPoster: bus)
            let request = DictationRequest()
            try store.claimRequest(request)
            let session = RecordingSession(requestID: request.id, kind: .keyboardDictation, phase: .completed,
                                           source: ActionButtonCaptureSource.clipboard)
            try store.saveSession(session)
            try store.saveResult(.init(requestID: request.id, sessionID: session.id, text: "Both destinations",
                                       engineIdentifier: "test", source: session.source))
            if let status { try store.saveKeyboardExtensionStatus(status) }
            let coordinator = DictationCoordinator(store: AppSharedStore(containerURL: directory))
            coordinator.deliverKeyboardTranscript("Both destinations", requestID: request.id, now: now)
            XCTAssertEqual(try store.pendingKeyboardDeliveries().count, shouldInsert ? 1 : 0)
            // Reopening after clipboard-only completion must not retroactively insert.
            try store.saveKeyboardExtensionStatus(.init(lastSeenAt: .now, hasOpenAccess: true))
            var inserted: [String] = []
            for _ in 0..<2 {
                let keyboard = KeyboardController(store: store, eventBus: bus)
                keyboard.textInserter = { inserted.append($0) }
                keyboard.prepareInitialPresentationState()
            }
            XCTAssertEqual(inserted, shouldInsert ? ["Both destinations"] : [])
            XCTAssertEqual(try store.result(for: request.id)?.text, "Both destinations")
        }
    }

    private var transientEngineError: Error {
        AudioRecorder.RecordingError.recorderSetupFailed(
            stage: "realtime dictation (audio engine)",
            underlying: NSError(domain: "com.apple.coreaudio.avfaudio", code: 2003329396))
    }

    func testStartupRecoversTwoFailuresWithoutPublishingActivityEarly() async throws {
        var attempts = 0
        var cleanups = 0
        var waits: [Duration] = []
        var published = false
        var retryFlags: [Bool] = []
        try await ActionButtonCaptureStartup.run(validateOwnership: {}) {
            try await AudioEngineStartupRecovery.run(validate: {}) {
                attempts += 1
                XCTAssertFalse(published)
                if attempts < 3 { throw self.transientEngineError }
            } hasReceivedAudio: { false } cleanup: { willRetry in
                cleanups += 1
                retryFlags.append(willRetry)
            } wait: { waits.append($0) }
        } publishActivity: { published = true } cancelAudio: { XCTFail("Unexpected cancellation") }
        XCTAssertEqual(attempts, 3)
        XCTAssertEqual(cleanups, 2)
        // Both failed attempts were followed by another, so audio stays active.
        XCTAssertEqual(retryFlags, [true, true])
        XCTAssertEqual(waits, [.milliseconds(250), .milliseconds(500)])
        XCTAssertTrue(published)
    }

    func testRetryableEngineFailureIsRecognizedFromTheRecorderError() {
        XCTAssertTrue(AudioEngineStartupRecovery.isRetryable(transientEngineError))
        // Action Button meetings hit the same first-start failure on picophone.
        XCTAssertTrue(AudioEngineStartupRecovery.isRetryable(AudioRecorder.RecordingError.recorderSetupFailed(
            stage: "meeting recording (audio engine)",
            underlying: NSError(domain: "com.apple.coreaudio.avfaudio", code: 2003329396))))
        XCTAssertFalse(AudioEngineStartupRecovery.isRetryable(AudioRecorder.RecordingError.recorderSetupFailed(
            stage: "realtime dictation (input tap)",
            underlying: NSError(domain: "com.apple.coreaudio.avfaudio", code: 2003329396))))
    }

    func testCancellationDuringRetryWaitReleasesTheRetainedSession() async {
        var released = 0
        do {
            try await AudioEngineStartupRecovery.run(validate: {}) {
                throw self.transientEngineError
            } hasReceivedAudio: { false } cleanup: { willRetry in
                XCTAssertTrue(willRetry)
            } wait: { _ in
                throw CancellationError()
            } releaseRetainedSession: {
                released += 1
            }
            XCTFail("Expected cancellation")
        } catch {
            XCTAssertTrue(error is CancellationError)
        }
        XCTAssertEqual(released, 1)
    }

    func testStartupRetriesAreBoundedAndExcludeAudioAlreadyReceived() async {
        for received in [false, true] {
            var attempts = 0
            var cleanups = 0
            var retryFlags: [Bool] = []
            do {
                try await AudioEngineStartupRecovery.run(validate: {}) {
                    attempts += 1
                    throw self.transientEngineError
                } hasReceivedAudio: { received } cleanup: { willRetry in
                    cleanups += 1
                    retryFlags.append(willRetry)
                } wait: { _ in }
                XCTFail("Expected failure")
            } catch {
                XCTAssertEqual(attempts, received ? 1 : 3)
                XCTAssertEqual(cleanups, attempts)
                // Only the final cleanup releases the audio session.
                XCTAssertEqual(retryFlags.last, false)
                XCTAssertEqual(retryFlags.dropLast().allSatisfy { $0 }, true)
            }
        }
    }

    func testStartupCancellationDuringBackoffPreventsAnotherAttempt() async {
        var ownsRequest = true
        var attempts = 0
        do {
            try await AudioEngineStartupRecovery.run(validate: {
                guard ownsRequest else { throw CancellationError() }
            }) {
                attempts += 1
                throw self.transientEngineError
            } hasReceivedAudio: { false } cleanup: { _ in } wait: { _ in ownsRequest = false }
            XCTFail("Expected cancellation")
        } catch is CancellationError {
            XCTAssertEqual(attempts, 1)
        } catch { XCTFail("Unexpected error: \(error)") }
    }

    func testStartupDoesNotRetryPermissionOrUnrelatedFailures() async {
        for error in [AudioRecorder.RecordingError.microphonePermissionDenied,
                      AudioRecorder.RecordingError.startFailed(stage: "microphone input readiness")] {
            var attempts = 0
            do {
                try await AudioEngineStartupRecovery.run(validate: {}) {
                    attempts += 1
                    throw error
                } hasReceivedAudio: { false } cleanup: { _ in } wait: { _ in XCTFail("Must not retry") }
                XCTFail("Expected failure")
            } catch { XCTAssertEqual(attempts, 1) }
        }
    }

    func testRecorderCapturesSamplesWithPlaybackDisabled() async throws {
        guard AVCaptureDevice.authorizationStatus(for: .audio) == .authorized else {
            throw XCTSkip("Grant microphone permission to the simulator host before running the hardware capture test.")
        }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let recorder = StreamingMeetingRecorder()
        let samples = expectation(description: "Microphone samples reach the consumer")
        samples.assertForOverFulfill = false
        recorder.onAudioSamples = { buffer in
            if !buffer.isEmpty { samples.fulfill() }
        }
        try recorder.start(chunksDirectory: directory, retainedAudioURL: nil)
        defer { recorder.cancel() }
        XCTAssertFalse(recorder.isPlaybackEnabled)
        await fulfillment(of: [samples], timeout: 5)
        XCTAssertTrue(recorder.isCapturingAudio)
        XCTAssertFalse(recorder.isPlaybackEnabled)
    }


    func testStartProducesNoShortcutOutputItem() {
        XCTAssertNil(ActionButtonShortcutOutput.intentResult(nil).value)
        XCTAssertNil(ActionButtonShortcutOutput.intentResult("").value)
        XCTAssertNil(ActionButtonShortcutOutput.intentResult(" \n ").value)
    }

    func testDictationIntentAssociatesRecordingWithItsLiveActivity() async throws {
        guard #available(iOS 18.0, *) else { return }
        let sessionID = UUID()
        ActionButtonCaptureDispatcher.register { _ in
            .started(sessionID: sessionID, activityID: "activitykit-dictation-id")
        }
        defer { ActionButtonCaptureDispatcher.register(toggleHandler: nil) }
        let output = try await ToggleMuesliDictationIntent().perform()
        let result = try XCTUnwrap(output as? IntentResultContainer<String, Never, Never, Never>)
        XCTAssertEqual(result.activityIdentifier, "activitykit-dictation-id")
        XCTAssertNil(result.value, "Starting must still skip the clipboard shortcut actions.")
    }

    func testMeetingIntentAssociatesRecordingWithItsLiveActivity() async throws {
        guard #available(iOS 18.0, *) else { return }
        ActionButtonCaptureDispatcher.register { _ in
            .started(sessionID: UUID(), activityID: "activitykit-meeting-id")
        }
        defer { ActionButtonCaptureDispatcher.register(toggleHandler: nil) }
        let output = try await ToggleMuesliMeetingIntent().perform()
        let result = try XCTUnwrap(output as? IntentResultContainer<Never, Never, Never, Never>)
        XCTAssertEqual(result.activityIdentifier, "activitykit-meeting-id")
    }

    func testStoppedMeetingDoesNotReturnAnEndedActivity() async throws {
        guard #available(iOS 18.0, *) else { return }
        ActionButtonCaptureDispatcher.register { _ in .stopped(sessionID: UUID()) }
        defer { ActionButtonCaptureDispatcher.register(toggleHandler: nil) }
        let output = try await ToggleMuesliMeetingIntent().perform()
        let result = try XCTUnwrap(output as? IntentResultContainer<Never, Never, Never, Never>)
        XCTAssertNil(result.activityIdentifier)
    }

    func testCompletedTranscriptRemainsShortcutOutput() {
        XCTAssertEqual(ActionButtonShortcutOutput.intentResult("Hello Pico").value, "Hello Pico")
    }

    func testEmptyConfirmationIsSuppressed() {
        XCTAssertNil(ActionButtonClipboardConfirmation.nonemptyTranscript(" \n"))
        XCTAssertEqual(ActionButtonClipboardConfirmation.nonemptyTranscript("Hello Pico"), "Hello Pico")
    }

    func testStartupOwnershipLossStopsCaptureAtEachBoundary() async {
        for boundary in ["beforeAudio", "afterAudio", "afterActivity"] {
            var ownsRequest = boundary != "beforeAudio"
            var recording = false
            var published = false
            var committed = false
            var cleanups = 0
            do {
                try await ActionButtonCaptureStartup.run(validateOwnership: {
                    guard ownsRequest else { throw CancellationError() }
                }) {
                    recording = true
                    await Task.yield()
                    if boundary == "afterAudio" { ownsRequest = false }
                } publishActivity: {
                    published = true
                    await Task.yield()
                    if boundary == "afterActivity" { ownsRequest = false }
                } cancelAudio: {
                    recording = false
                    cleanups += 1
                }
                committed = true
                XCTFail("Ownership loss must abort at \(boundary)")
            } catch is CancellationError {
                XCTAssertFalse(recording, boundary)
                XCTAssertFalse(committed)
                XCTAssertEqual(cleanups, 1)
                XCTAssertEqual(published, boundary == "afterActivity")
            } catch { XCTFail("Unexpected error: \(error)") }
        }
    }

    func testStopDuringStartupPreservesCaptureAndPendingStop() async throws {
        for boundary in ["beforeAudio", "afterAudio", "afterActivity"] {
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: directory) }
            let store = SharedStore(containerURL: directory, eventPoster: ActionButtonStubEventBus())
            let request = DictationRequest()
            try store.claimRequest(request)
            try store.saveKeyboardHandoffState(.init(requestID: request.id, phase: .startAcknowledged))
            let stop = DictationCommand(requestID: request.id, action: .stop)
            let requestStop = {
                try store.saveCommand(stop)
                try store.saveKeyboardHandoffState(.init(requestID: request.id, phase: .stopRequested))
            }
            var recording = false
            var cleanups = 0
            if boundary == "beforeAudio" { try requestStop() }
            try await ActionButtonCaptureStartup.run(validateOwnership: {
                guard try store.keyboardHandoffState().permitsCaptureStartup(for: request.id) else {
                    throw CancellationError()
                }
            }) {
                recording = true
                await Task.yield()
                if boundary == "afterAudio" { try requestStop() }
            } publishActivity: {
                await Task.yield()
                if boundary == "afterActivity" { try requestStop() }
            } cancelAudio: {
                recording = false
                cleanups += 1
            }
            XCTAssertTrue(recording, boundary)
            XCTAssertEqual(cleanups, 0, boundary)
            // Startup publication cannot rewind Stop, and its command remains
            // available to the coordinator's existing stop/transcribe path.
            try store.saveKeyboardHandoffState(.init(requestID: request.id, phase: .recordingStarted))
            XCTAssertEqual(try store.keyboardHandoffState().phase, .stopRequested)
            XCTAssertEqual(try store.pendingCommand(), stop)
            XCTAssertFalse(KeyboardCommandArbitration.shouldDeferUntilRecorderStarts(
                action: .stop, activeRequestMatches: true, hasActiveSession: true, isRecording: recording
            ))
        }
    }

    func testStartupHandoffRejectsCancellationAndReplacedOwners() {
        let id = UUID()
        for phase: KeyboardHandoffPhase in [.cancelRequested, .cancelled, .failed, .resultReady, .stopAcknowledged] {
            XCTAssertFalse(KeyboardHandoffState(requestID: id, phase: phase).permitsCaptureStartup(for: id))
        }
        XCTAssertFalse(KeyboardHandoffState(requestID: UUID(), phase: .stopRequested).permitsCaptureStartup(for: id))
        XCTAssertFalse(KeyboardHandoffState(requestID: id, phase: .stopRequested, recoveryAction: .cancel)
            .permitsCaptureStartup(for: id))
    }

    func testCaptureStartsBeforePublishingLiveActivity() async throws {
        var events: [String] = []
        try await ActionButtonCaptureStartup.run(validateOwnership: {}) {
            events.append("audio")
        } publishActivity: {
            events.append("activity")
        } cancelAudio: { events.append("cancel") }
        XCTAssertEqual(events, ["audio", "activity"])
    }

    func testLiveActivityFailureStopsAudioWithoutRetry() async {
        var events: [String] = []
        do {
            try await ActionButtonCaptureStartup.run(validateOwnership: {}) {
                events.append("audio")
            } publishActivity: {
                events.append("activity")
                throw CancellationError()
            } cancelAudio: { events.append("cancel") }
            XCTFail("Expected failure")
        } catch {
            XCTAssertEqual(events, ["audio", "activity", "cancel"])
        }
    }

    func testAudioFailureDoesNotPublishListeningActivity() async {
        var events: [String] = []
        do {
            try await ActionButtonCaptureStartup.run(validateOwnership: {}) {
                events.append("audio")
                throw CancellationError()
            } publishActivity: {
                events.append("activity")
            } cancelAudio: { events.append("cancel") }
            XCTFail("Expected failure")
        } catch { XCTAssertEqual(events, ["audio", "cancel"]) }
    }

    func testShortcutWaitsForItsCompletedTranscript() async throws {
        var reads = 0
        let text = try await ActionButtonShortcutOutput.waitForTranscript(pollInterval: .milliseconds(1)) {
            reads += 1
            return reads == 3 ? "Ready for the system clipboard" : nil
        }
        XCTAssertEqual(text, "Ready for the system clipboard")
        XCTAssertEqual(reads, 3)
    }

    func testMissingModelReleasesActionButtonHandoff() async throws {
        guard let model = LocalTranscriptionModel.allCases.first(where: { !$0.isDownloaded && $0 != .appleSpeech }) else {
            throw XCTSkip("Requires an undownloaded model")
        }
        let defaults = UserDefaults.standard
        let keys = [MuesliPreferences.transcriptionModelKey,
                    MuesliPreferences.manuallyRemovedTranscriptionModelKey,
                    MuesliPreferences.keyboardSessionModeKey]
        let previous = keys.map { defaults.object(forKey: $0) }
        defer {
            for (key, value) in zip(keys, previous) {
                if let value { defaults.set(value, forKey: key) }
                else { defaults.removeObject(forKey: key) }
            }
        }
        defaults.set(model.rawValue, forKey: keys[0])
        defaults.set(model.rawValue, forKey: keys[1]) // No network download in this test.
        defaults.set(false, forKey: keys[2])
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = AppSharedStore(containerURL: directory)
        let coordinator = DictationCoordinator(store: store)
        // The coordinator may substitute an unavailable selection with a downloaded
        // model, which now records while it loads instead of being refused.
        guard coordinator.selectedTranscriptionModel == model else {
            throw XCTSkip("\(model.shortName) is not selectable on this destination")
        }
        guard case .failed = await coordinator.toggleActionButtonDictation() else {
            return XCTFail("Missing model must reject capture")
        }
        XCTAssertFalse(coordinator.isRecording)
        XCTAssertFalse(coordinator.isKeyboardHandoffActive)
        XCTAssertEqual(try store.keyboardModelCatalog()?.canSelectModels, true)
        XCTAssertEqual(try store.keyboardHandoffState().phase, .failed)
    }

    func testActionButtonHardwareExcludesUnsupportedDevices() {
        for identifier in ["iPhone16,1", "iPhone16,2", "iPhone17,1", "iPhone17,5", "iPhone18,3"] {
            XCTAssertTrue(ActionButtonHardware.supports(identifier: identifier), identifier)
        }
        for identifier in ["iPhone15,4", "iPhone15,5", "iPhone14,6", "iPad16,1", "arm64", "", "iPhone99,1"] {
            XCTAssertFalse(ActionButtonHardware.supports(identifier: identifier), identifier)
        }
    }

    func testHealthyTranscriptionCanOutliveFiveMinutes() async throws {
        let start = ContinuousClock().now
        var elapsed = Duration.zero
        var reads = 0
        let text = try await ActionButtonShortcutOutput.waitForTranscript(
            pollInterval: .milliseconds(1), now: { start.advanced(by: elapsed) }
        ) {
            reads += 1
            elapsed += .seconds(120)
            return reads == 4 ? "A longer transcription" : nil
        }
        XCTAssertEqual(text, "A longer transcription")
        XCTAssertEqual(reads, 4)
    }

    func testTranscriptionFailureEndsUnboundedShortcutWait() async {
        do {
            _ = try await ActionButtonShortcutOutput.waitForTranscript {
                throw ActionButtonCaptureError.unavailable("Transcription failed")
            }
            XCTFail("A failed job must end the shortcut")
        } catch { XCTAssertEqual(error.localizedDescription, "Transcription failed") }
    }

    func testShortcutRejectsEmptyCompletedTranscript() async {
        for emptyText in ["", " \n\t"] {
            do {
                _ = try await ActionButtonShortcutOutput.waitForTranscript { emptyText }
                XCTFail("An empty completion must not look like a successful clipboard copy")
            } catch {
                XCTAssertTrue(error.localizedDescription.contains("Nothing was copied"))
            }
        }
    }

    func testShortcutTimeoutDoesNotReturnAnOldTranscript() async {
        do {
            _ = try await ActionButtonShortcutOutput.waitForTranscript(timeout: .zero) { nil }
            XCTFail("An unfinished result must not masquerade as a completed transcript")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("saved in Muesli"))
        }
    }

    private func isolatedVerificationStore() -> (SetupVerificationStore, UserDefaults, String) {
        let suiteName = "muesli-setup-verification-tests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        return (SetupVerificationStore(defaults: defaults), defaults, suiteName)
    }

    func testDispatcherForwardsToggleResult() async {
        defer { ActionButtonCaptureDispatcher.register(toggleHandler: nil) }
        var callCount = 0
        var receivedMode: AppActionButtonCaptureMode?
        let sessionID = UUID()
        ActionButtonCaptureDispatcher.register { mode in
            receivedMode = mode
            callCount += 1
            return .started(sessionID: sessionID, activityID: "test-live-activity")
        }

        let result = await ActionButtonCaptureDispatcher.toggle(.meeting)
        XCTAssertEqual(result, .started(sessionID: sessionID, activityID: "test-live-activity"))
        XCTAssertEqual(receivedMode, .meeting)
        XCTAssertEqual(callCount, 1)
    }

    func testDispatcherIsUnavailableWithoutAppRuntime() async {
        defer { ActionButtonCaptureDispatcher.register(toggleHandler: nil) }
        ActionButtonCaptureDispatcher.register(toggleHandler: nil)

        let result = await ActionButtonCaptureDispatcher.toggle(.meeting)
        XCTAssertEqual(result, .unavailable)
    }

    func testLegacyKeyboardStatusDecodesAsVisible() throws {
        struct LegacyStatus: Encodable {
            let lastSeenAt: Date
            let hasOpenAccess: Bool
        }

        let encoded = try JSONEncoder().encode(LegacyStatus(lastSeenAt: .now, hasOpenAccess: true))
        let decoded = try JSONDecoder().decode(KeyboardExtensionStatus.self, from: encoded)

        XCTAssertTrue(decoded.hasOpenAccess)
        XCTAssertTrue(decoded.isVisible)
    }

    func testKeyboardControllerPublishesVisibilityLifecycle() throws {
        let directory = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("action-button-keyboard-status-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let eventBus = ActionButtonStubEventBus()
        let store = SharedStore(containerURL: directory, eventPoster: eventBus)
        let controller = KeyboardController(store: store, eventBus: eventBus)
        controller.startObservingSharedState(hasOpenAccess: false)

        XCTAssertEqual(try store.keyboardExtensionStatus()?.isVisible, true)
        XCTAssertEqual(try store.keyboardExtensionStatus()?.hasOpenAccess, false)

        controller.stopObservingSharedState()

        XCTAssertEqual(try store.keyboardExtensionStatus()?.isVisible, false)
    }

    func testKeyboardProofRequiresTheCurrentNonce() {
        let (verificationStore, defaults, suiteName) = isolatedVerificationStore()
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let first = verificationStore.beginKeyboardChallenge()
        let second = verificationStore.beginKeyboardChallenge()

        verificationStore.saveKeyboardReceipt(for: first, hasFullAccess: true)

        XCTAssertNil(verificationStore.keyboardReceipt(for: second))
    }

    func testKeyboardControllerInsertsNonceAndReportsFullAccess() throws {
        let directory = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("action-button-keyboard-proof-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let (verificationStore, defaults, suiteName) = isolatedVerificationStore()
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let challenge = verificationStore.beginKeyboardChallenge()
        let eventBus = ActionButtonStubEventBus()
        let controller = KeyboardController(
            store: SharedStore(containerURL: directory, eventPoster: eventBus),
            eventBus: eventBus,
            setupVerificationStore: verificationStore
        )
        var insertedText: String?
        controller.textInserter = { insertedText = $0 }
        controller.startObservingSharedState(hasOpenAccess: true)
        defer { controller.stopObservingSharedState() }

        controller.verifyKeyboardSetup()

        XCTAssertEqual(insertedText, challenge.responseToken)
        XCTAssertEqual(
            verificationStore.keyboardReceipt(for: challenge)?.hasFullAccess,
            true
        )
    }

    func testKeyboardWithoutFullAccessCannotCreateFullAccessReceipt() throws {
        let directory = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("action-button-keyboard-read-only-proof-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let (verificationStore, defaults, suiteName) = isolatedVerificationStore()
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let challenge = verificationStore.beginKeyboardChallenge()
        let eventBus = ActionButtonStubEventBus()
        let controller = KeyboardController(
            store: SharedStore(containerURL: directory, eventPoster: eventBus),
            eventBus: eventBus,
            setupVerificationStore: verificationStore
        )
        var insertedText: String?
        controller.textInserter = { insertedText = $0 }
        controller.startObservingSharedState(hasOpenAccess: false)
        defer { controller.stopObservingSharedState() }

        controller.verifyKeyboardSetup()

        XCTAssertEqual(insertedText, challenge.responseToken)
        XCTAssertNil(verificationStore.keyboardReceipt(for: challenge))
    }

    func testActionButtonProofRequiresStartThenStop() {
        let (verificationStore, defaults, suiteName) = isolatedVerificationStore()
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let challenge = verificationStore.beginActionButtonChallenge()

        verificationStore.recordActionButtonEvent(.stopped)
        XCTAssertNil(verificationStore.actionButtonReceipt(for: challenge))

        verificationStore.recordActionButtonEvent(.started)
        XCTAssertFalse(verificationStore.actionButtonReceipt(for: challenge)?.isVerified ?? true)

        verificationStore.recordActionButtonEvent(.stopped)
        XCTAssertTrue(verificationStore.actionButtonReceipt(for: challenge)?.isVerified == true)
    }

    func testClipboardResultCannotInsertBeforeFinalHandoffArrives() throws {
        let directory = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("muesli-clipboard-race-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = SharedStore(containerURL: directory, eventPoster: ActionButtonStubEventBus())
        let requestID = UUID()
        let session = RecordingSession(requestID: requestID, kind: .keyboardDictation, phase: .completed, source: ActionButtonCaptureSource.clipboard)
        try store.saveSession(session)
        try store.saveKeyboardHandoffState(.init(requestID: requestID, phase: .transcribingStarted))
        try store.saveResult(.init(requestID: requestID, sessionID: session.id, text: "Clipboard only", engineIdentifier: "test", source: ActionButtonCaptureSource.clipboard))
        let controller = KeyboardController(store: store, eventBus: ActionButtonStubEventBus())
        var inserted = ""
        controller.textInserter = { inserted += $0 }
        controller.startObservingSharedState(hasOpenAccess: true)
        defer { controller.stopObservingSharedState() }
        XCTAssertEqual(inserted, "")
        // Explicitly choosing Insert Latest remains a user-authorized action.
        controller.insertLatestDictation()
        XCTAssertEqual(inserted, "Clipboard only")
    }

    func testMeetingVerificationRejectsDictationEvents() {
        let (store, defaults, suiteName) = isolatedVerificationStore()
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let challenge = store.beginActionButtonChallenge(mode: .meeting)
        let sessionID = UUID()
        store.recordActionButtonEvent(.started, mode: .dictation, sessionID: sessionID)
        store.recordActionButtonEvent(.stopped, mode: .dictation, sessionID: sessionID)
        XCTAssertNil(store.actionButtonReceipt(for: challenge))
        store.recordActionButtonEvent(.started, mode: .meeting, sessionID: sessionID)
        store.recordActionButtonEvent(.stopped, mode: .meeting, sessionID: sessionID)
        XCTAssertEqual(store.actionButtonReceipt(for: challenge)?.isVerified, true)
    }

    func testVerificationRejectsStopFromAnotherRecording() {
        let (store, defaults, suiteName) = isolatedVerificationStore()
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let challenge = store.beginActionButtonChallenge()
        let sessionID = UUID()
        store.recordActionButtonEvent(.started, sessionID: sessionID)
        store.recordActionButtonEvent(.stopped, sessionID: UUID())
        XCTAssertEqual(store.actionButtonReceipt(for: challenge)?.isVerified, false)
        store.recordActionButtonEvent(.stopped, sessionID: sessionID)
        XCTAssertEqual(store.actionButtonReceipt(for: challenge)?.isVerified, true)
    }

    func testChangingModeInvalidatesPreviousVerification() {
        let (store, defaults, suiteName) = isolatedVerificationStore()
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let old = store.beginActionButtonChallenge()
        store.recordActionButtonEvent(.started)
        store.recordActionButtonEvent(.stopped)
        let current = store.beginActionButtonChallenge(mode: .meeting)
        XCTAssertNil(store.actionButtonReceipt(for: old))
        XCTAssertNil(store.actionButtonReceipt(for: current))
    }

    func testLegacyChallengeRetainsDictationMeaning() throws {
        struct LegacyChallenge: Encodable {
            let id: UUID
            let createdAt: Date
            let expiresAt: Date
        }
        let data = try JSONEncoder().encode(LegacyChallenge(id: UUID(), createdAt: .now, expiresAt: .distantFuture))
        let decoded = try JSONDecoder().decode(ActionButtonSetupVerificationChallenge.self, from: data)
        XCTAssertEqual(decoded.captureMode, .dictation)
    }

    func testStopWithEarlierTimestampDoesNotVerify() {
        let (store, defaults, suiteName) = isolatedVerificationStore()
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let now = Date.now
        let challenge = store.beginActionButtonChallenge(now: now)
        store.recordActionButtonEvent(.started, now: now.addingTimeInterval(2))
        store.recordActionButtonEvent(.stopped, now: now.addingTimeInterval(1))
        XCTAssertEqual(store.actionButtonReceipt(for: challenge)?.isVerified, false)
    }

    func testExpiredChallengesAreNotAccepted() {
        let (verificationStore, defaults, suiteName) = isolatedVerificationStore()
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let start = Date(timeIntervalSince1970: 100)
        let keyboard = verificationStore.beginKeyboardChallenge(now: start, lifetime: 1)
        let actionButton = verificationStore.beginActionButtonChallenge(now: start, lifetime: 1)

        verificationStore.saveKeyboardReceipt(
            for: keyboard,
            hasFullAccess: true,
            now: start.addingTimeInterval(2)
        )
        verificationStore.recordActionButtonEvent(.started, now: start.addingTimeInterval(2))

        XCTAssertNil(verificationStore.activeKeyboardChallenge(now: start.addingTimeInterval(2)))
        XCTAssertNil(verificationStore.keyboardReceipt(for: keyboard))
        XCTAssertNil(verificationStore.activeActionButtonChallenge(now: start.addingTimeInterval(2)))
        XCTAssertNil(verificationStore.actionButtonReceipt(for: actionButton))
    }
}

private final class ActionButtonStubEventBus: CrossProcessEventStreaming, @unchecked Sendable {
    func post(_ event: CrossProcessEvent) {}

    func events() -> AsyncStream<CrossProcessEvent> {
        AsyncStream { _ in }
    }
}
