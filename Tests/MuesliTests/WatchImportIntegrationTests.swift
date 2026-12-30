import AVFoundation
import Foundation
import WatchShared
import XCTest
@testable import Muesli

@MainActor
final class WatchImportIntegrationTests: XCTestCase {
    func testWatchVoiceNoteEndToEndStagesVerifiesDeduplicatesTranscribesAndCleansAudio() async throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let defaults = UserDefaults.standard
        let priorKeepDictation = defaults.object(forKey: MuesliPreferences.keepDictationAudioRecordingsKey)
        defaults.set(false, forKey: MuesliPreferences.keepDictationAudioRecordingsKey)
        defer { restoreDefault(priorKeepDictation, forKey: MuesliPreferences.keepDictationAudioRecordingsKey) }

        let store = Muesli.SharedStore(containerURL: directory)
        let hub = MockWatchTransportHub()
        let runtime = WatchSessionRuntime(
            store: store,
            transportSink: hub.makePhoneSink(),
            usesLiveWCSession: false
        )
        hub.phoneReceiver = runtime.importSession

        let segmentData = try makeAACSegmentData(durationSeconds: 0.35, frequency: 440)
        let deletedWatchAudio = LockedBox<[UUID]>([])
        let watchSession = WatchTransferSession(
            sink: hub.makeWatchSink(),
            segmentDataProvider: { _, _ in segmentData },
            persist: { _ in },
            audioDeletion: { id in deletedWatchAudio.withLock { $0.append(id) } }
        )
        hub.watchReceiver = watchSession

        let coordinator = DictationCoordinator(store: store, watchRuntime: runtime)
        coordinator.watchSegmentTranscriberOverride = { _ in
            DetailedTranscriptionResult(
                text: "um remember to ship watch sync",
                duration: 0.35,
                tokens: []
            )
        }

        let record = watchSession.startCapture(kind: .quickDictation, title: "Wrist Note")
        let badDescriptor = WatchAudioSegmentDescriptor(
            captureID: record.id,
            index: 0,
            byteCount: segmentData.count,
            sha256Hex: String(repeating: "0", count: 64),
            format: WatchAudioFormat(sampleRateHz: 16_000, channelCount: 1, bitRatebps: 32_000),
            isFinal: true
        )
        // Corrupt descriptor must be rejected before valid delivery succeeds.
        let badEnvelope = try WatchTransportEnvelope.encode(badDescriptor, type: .segmentDescriptor)
        runtime.importSession.receiveFile(
            WatchFilePayload(suggestedName: "000000.m4a", data: segmentData),
            envelope: badEnvelope
        )
        XCTAssertTrue(runtime.job(captureID: record.id)?.verifiedSegments.isEmpty ?? true)

        let goodDescriptor = WatchAudioSegmentDescriptor(
            captureID: record.id,
            index: 0,
            byteCount: segmentData.count,
            sha256Hex: WatchIntegrity.sha256Hex(segmentData),
            format: WatchAudioFormat(sampleRateHz: 16_000, channelCount: 1, bitRatebps: 32_000),
            isFinal: true
        )
        watchSession.apply(.segmentFinalized(goodDescriptor), captureID: record.id)
        // Duplicate segment delivery must dedupe cleanly.
        let goodEnvelope = try WatchTransportEnvelope.encode(goodDescriptor, type: .segmentDescriptor)
        runtime.importSession.receiveFile(
            WatchFilePayload(suggestedName: "000000.m4a", data: segmentData),
            envelope: goodEnvelope
        )
        watchSession.apply(
            .recordingFinished(expectedSegmentCount: 1, endedAt: .now, durationSeconds: 0.35),
            captureID: record.id
        )

        try await waitUntil {
            runtime.job(captureID: record.id)?.state == .completed
        }

        // Durable SQLite job + segment rows persisted.
        XCTAssertEqual(try store.watchImportJob(captureID: record.id)?.state, "completed")
        XCTAssertEqual(try store.watchImportSegments(captureID: record.id).count, 1)

        // Normal Muesli RecordingSession + DictationResult persisted with Watch origin & CloudKit dirty flag.
        let session = try XCTUnwrap(try store.recordingSession(id: record.id))
        XCTAssertEqual(session.kind, .quickDictation)
        XCTAssertEqual(session.source, "watch")
        XCTAssertEqual(session.syncOrigin, .thisAppleWatch)
        XCTAssertEqual(session.phase, .completed)
        XCTAssertNil(session.audioFileName, "Non-retained Watch dictation audio should be removed after success")

        let result = try XCTUnwrap(try store.result(for: record.id))
        XCTAssertEqual(result.source, "watch")
        XCTAssertEqual(result.syncOrigin, .thisAppleWatch)
        XCTAssertFalse(result.text.isEmpty)

        let syncRecords = try store.textRecordsNeedingSync()
        XCTAssertTrue(syncRecords.contains { $0.localSource == "watch" })

        // Watch received durable import receipt (deleting Watch audio) and terminal result summary.
        let watchRecord = try XCTUnwrap(watchSession.snapshot[record.id])
        XCTAssertTrue(watchRecord.importReceiptReceived)
        XCTAssertEqual(watchRecord.state, .completed)
        XCTAssertEqual(watchRecord.result?.terminalState, .completed)
        XCTAssertEqual(deletedWatchAudio.withLock { $0 }, [record.id])

        // Staging folder cleaned after completion.
        let stagingDir = directory
            .appendingPathComponent("Recordings", isDirectory: true)
            .appendingPathComponent("WatchImportStaging", isDirectory: true)
            .appendingPathComponent(record.id.uuidString, isDirectory: true)
        XCTAssertFalse(FileManager.default.fileExists(atPath: stagingDir.path))
    }

    func testWatchMeetingOutOfOrderSegmentsMergeInOrderAndRetainAudioWhenEnabled() async throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let defaults = UserDefaults.standard
        let priorKeepMeeting = defaults.object(forKey: MuesliPreferences.keepMeetingAudioRecordingsKey)
        let priorSummaries = defaults.object(forKey: MuesliPreferences.meetingSummariesEnabledKey)
        defaults.set(true, forKey: MuesliPreferences.keepMeetingAudioRecordingsKey)
        defaults.set(false, forKey: MuesliPreferences.meetingSummariesEnabledKey)
        defer {
            restoreDefault(priorKeepMeeting, forKey: MuesliPreferences.keepMeetingAudioRecordingsKey)
            restoreDefault(priorSummaries, forKey: MuesliPreferences.meetingSummariesEnabledKey)
        }

        let store = Muesli.SharedStore(containerURL: directory)
        let hub = MockWatchTransportHub()
        let runtime = WatchSessionRuntime(
            store: store,
            transportSink: hub.makePhoneSink(),
            usesLiveWCSession: false
        )
        hub.phoneReceiver = runtime.importSession

        let seg0 = try makeAACSegmentData(durationSeconds: 0.3, frequency: 440)
        let seg1 = try makeAACSegmentData(durationSeconds: 0.3, frequency: 550)
        let seg2 = try makeAACSegmentData(durationSeconds: 0.3, frequency: 660)
        let segmentMap = [0: seg0, 1: seg1, 2: seg2]

        let watchSession = WatchTransferSession(
            sink: hub.makeWatchSink(),
            segmentDataProvider: { _, index in segmentMap[index] },
            persist: { _ in },
            audioDeletion: { _ in }
        )
        hub.watchReceiver = watchSession

        let observedOrder = LockedBox<[String]>([])
        let coordinator = DictationCoordinator(store: store, watchRuntime: runtime)
        coordinator.watchSegmentTranscriberOverride = { url in
            let name = url.lastPathComponent
            observedOrder.withLock { $0.append(name) }
            let word = switch name {
            case "000000.m4a": "alpha"
            case "000001.m4a": "beta"
            default: "gamma"
            }
            return DetailedTranscriptionResult(
                text: word,
                duration: 0.3,
                tokens: [TimedTranscriptToken(token: word, startTime: 0.05, endTime: 0.25, confidence: 0.99)]
            )
        }
        coordinator.watchDiarizerOverride = { _ in [] }

        let captureID = UUID()
        let manifest = WatchCaptureManifest(
            captureID: captureID,
            kind: .meeting,
            captureDevice: .watchMicrophone,
            title: "Watch Planning",
            startedAt: Date(timeIntervalSince1970: 2_000),
            endedAt: Date(timeIntervalSince1970: 2_000.9),
            durationSeconds: 0.9,
            source: .watch,
            expectedFinalSegmentCount: 3,
            isFinal: true
        )

        // Deliver out of order: manifest, segment 2, segment 0, then finally segment 1.
        runtime.importSession.receive(try WatchTransportEnvelope.encode(manifest, type: .manifest))
        for index in [2, 0] {
            let data = segmentMap[index]!
            let desc = WatchAudioSegmentDescriptor(
                captureID: captureID,
                index: index,
                byteCount: data.count,
                sha256Hex: WatchIntegrity.sha256Hex(data),
                format: WatchAudioFormat(sampleRateHz: 16_000, channelCount: 1, bitRatebps: 32_000),
                isFinal: index == 2
            )
            runtime.importSession.receiveFile(
                WatchFilePayload(suggestedName: WatchAudioConcatenator.segmentFileName(index: index), data: data),
                envelope: try WatchTransportEnvelope.encode(desc, type: .segmentDescriptor)
            )
        }
        // Must NOT start transcribing before segment 1 arrives.
        XCTAssertEqual(runtime.job(captureID: captureID)?.state, .receiving)
        XCTAssertNil(coordinator.activeWatchImportCaptureID)

        let desc1 = WatchAudioSegmentDescriptor(
            captureID: captureID,
            index: 1,
            byteCount: seg1.count,
            sha256Hex: WatchIntegrity.sha256Hex(seg1),
            format: WatchAudioFormat(sampleRateHz: 16_000, channelCount: 1, bitRatebps: 32_000),
            isFinal: false
        )
        runtime.importSession.receiveFile(
            WatchFilePayload(suggestedName: "000001.m4a", data: seg1),
            envelope: try WatchTransportEnvelope.encode(desc1, type: .segmentDescriptor)
        )

        try await waitUntil {
            runtime.job(captureID: captureID)?.state == .completed
        }

        XCTAssertEqual(observedOrder.withLock { $0 }, ["000000.m4a", "000001.m4a", "000002.m4a"])

        let session = try XCTUnwrap(try store.recordingSession(id: captureID))
        XCTAssertEqual(session.kind, .meeting)
        XCTAssertEqual(session.source, "watch")
        XCTAssertEqual(session.syncOrigin, .thisAppleWatch)
        XCTAssertEqual(session.phase, .completed)
        XCTAssertTrue(session.keepsAudioRecording)
        let retainedName = try XCTUnwrap(session.audioFileName)
        let retainedURL = try store.audioFileURL(fileName: retainedName)
        XCTAssertTrue(FileManager.default.fileExists(atPath: retainedURL.path))

        let transcript = try XCTUnwrap(try store.transcript(for: captureID))
        XCTAssertTrue(transcript.text.lowercased().contains("alpha"))
        XCTAssertTrue(transcript.text.lowercased().contains("beta"))
        XCTAssertTrue(transcript.text.lowercased().contains("gamma"))

        let summary = try XCTUnwrap(runtime.job(captureID: captureID)?.result)
        XCTAssertEqual(summary.kind, .meeting)
        XCTAssertEqual(summary.transcriptPreview, "", "Meetings must not send transcript body to Watch")
        XCTAssertEqual(summary.wordCount, 3)
    }

    func testWatchImportQueueSerializesBehindActiveRecordingAndModelRemoval() async throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let store = Muesli.SharedStore(containerURL: directory)
        let hub = MockWatchTransportHub()
        let runtime = WatchSessionRuntime(
            store: store,
            transportSink: hub.makePhoneSink(),
            usesLiveWCSession: false
        )
        hub.phoneReceiver = runtime.importSession

        let coordinator = DictationCoordinator(store: store, watchRuntime: runtime)
        coordinator.watchSegmentTranscriberOverride = { _ in
            DetailedTranscriptionResult(text: "queued note", duration: 0.3, tokens: [])
        }
        // Hold engine busy via active recording and model removal.
        coordinator.isRecording = true
        coordinator.isRemovingTranscriptionModel = true

        let captureID = UUID()
        let data = try makeAACSegmentData(durationSeconds: 0.3, frequency: 440)
        try deliverSingleSegmentCapture(captureID: captureID, data: data, kind: .quickDictation, to: runtime)

        // Allow MainActor enqueue Task to run.
        try await Task.sleep(for: .milliseconds(80))
        XCTAssertEqual(runtime.job(captureID: captureID)?.state, .queued)
        XCTAssertNil(coordinator.activeWatchImportCaptureID)

        // Releasing busy state drains queued Watch capture cleanly.
        coordinator.isRecording = false
        coordinator.isRemovingTranscriptionModel = false
        coordinator.drainWatchImportQueueIfIdle()

        try await waitUntil {
            runtime.job(captureID: captureID)?.state == .completed
        }
        XCTAssertEqual(try store.recordingSession(id: captureID)?.phase, .completed)
    }

    func testWatchImportFailurePreservesAudioForRetry() async throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let defaults = UserDefaults.standard
        let priorKeepDictation = defaults.object(forKey: MuesliPreferences.keepDictationAudioRecordingsKey)
        defaults.set(false, forKey: MuesliPreferences.keepDictationAudioRecordingsKey)
        defer { restoreDefault(priorKeepDictation, forKey: MuesliPreferences.keepDictationAudioRecordingsKey) }

        let store = Muesli.SharedStore(containerURL: directory)
        let hub = MockWatchTransportHub()
        let runtime = WatchSessionRuntime(
            store: store,
            transportSink: hub.makePhoneSink(),
            usesLiveWCSession: false
        )
        hub.phoneReceiver = runtime.importSession

        struct SimulatedEngineError: LocalizedError {
            var errorDescription: String? { "Simulated model crash" }
        }

        let coordinator = DictationCoordinator(store: store, watchRuntime: runtime)
        coordinator.watchSegmentTranscriberOverride = { (_: URL) async throws -> DetailedTranscriptionResult in
            throw SimulatedEngineError()
        }

        let captureID = UUID()
        let data = try makeAACSegmentData(durationSeconds: 0.3, frequency: 440)
        try deliverSingleSegmentCapture(captureID: captureID, data: data, kind: .quickDictation, to: runtime)

        try await waitUntil {
            runtime.job(captureID: captureID)?.state == .failed
        }

        let session = try XCTUnwrap(try store.recordingSession(id: captureID))
        XCTAssertEqual(session.phase, .failed)
        XCTAssertTrue(session.protectedAudioUntilTranscriptCompletes)
        XCTAssertTrue(session.canRetryVoiceNoteTranscription)
        let audioFileName = try XCTUnwrap(session.audioFileName)
        let audioURL = try store.audioFileURL(fileName: audioFileName)
        XCTAssertTrue(FileManager.default.fileExists(atPath: audioURL.path))
    }

    func testRemoteIPhoneMicCommandsRefuseWhenBusyAndDeduplicateByCommandID() async throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let store = Muesli.SharedStore(containerURL: directory)
        let hub = MockWatchTransportHub()
        let runtime = WatchSessionRuntime(
            store: store,
            transportSink: hub.makePhoneSink(),
            usesLiveWCSession: false
        )
        let coordinator = DictationCoordinator(store: store, watchRuntime: runtime)
        coordinator.watchReadinessOverride = {
            WatchPhoneAvailability(isReachable: true, microphoneReadiness: .ready)
        }

        // Busy refusal while recording.
        coordinator.isRecording = true
        let busyStart = WatchRemoteCommand(
            captureID: UUID(),
            kind: .quickDictation,
            action: .startRecording
        )
        let busyAck = await runtime.importSession.handleRemoteCommand(busyStart)
        XCTAssertFalse(busyAck.accepted)
        XCTAssertEqual(busyAck.reason, .phoneBusy)

        // Unknown capture stop returns captureNotFound.
        coordinator.isRecording = false
        let unknownStop = WatchRemoteCommand(
            captureID: UUID(),
            kind: .quickDictation,
            action: .stopRecording
        )
        let stopAck = await runtime.importSession.handleRemoteCommand(unknownStop)
        XCTAssertFalse(stopAck.accepted)
        XCTAssertEqual(stopAck.reason, .captureNotFound)

        // Model removal blocks remote start cleanly.
        coordinator.isRemovingTranscriptionModel = true
        let modelBusyStart = WatchRemoteCommand(
            captureID: UUID(),
            kind: .meeting,
            action: .startRecording
        )
        let modelBusyAck = await runtime.importSession.handleRemoteCommand(modelBusyStart)
        XCTAssertFalse(modelBusyAck.accepted)
        XCTAssertEqual(modelBusyAck.reason, .engineUnavailable)

        // Duplicate commandID deduplicates without re-executing handler.
        let invocations = LockedBox<Int>(0)
        let cmdID = UUID()
        let captureID = UUID()
        runtime.setRemoteCommandHandler { cmd in
            invocations.withLock { $0 += 1 }
            return WatchRemoteCommandAck(
                commandID: cmd.commandID,
                captureID: cmd.captureID,
                action: cmd.action,
                accepted: true,
                reason: .started
            )
        }
        let command = WatchRemoteCommand(
            commandID: cmdID,
            captureID: captureID,
            kind: .quickDictation,
            action: .startRecording
        )
        let first = await runtime.importSession.handleRemoteCommand(command)
        let second = await runtime.importSession.handleRemoteCommand(command)
        XCTAssertTrue(first.accepted)
        XCTAssertEqual(first.reason, .started)
        XCTAssertTrue(second.accepted)
        XCTAssertEqual(second.reason, .duplicateAccepted)
        XCTAssertEqual(invocations.withLock { $0 }, 1)
    }

    func testWatchSessionRuntimeHydratesStagedJobsAcrossProcessRelaunch() throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let store = Muesli.SharedStore(containerURL: directory)
        let hub = MockWatchTransportHub()
        let firstRuntime = WatchSessionRuntime(
            store: store,
            transportSink: hub.makePhoneSink(),
            usesLiveWCSession: false
        )
        let captureID = UUID()
        let data = try makeAACSegmentData(durationSeconds: 0.3, frequency: 440)
        try deliverSingleSegmentCapture(captureID: captureID, data: data, kind: .quickDictation, to: firstRuntime)
        XCTAssertEqual(firstRuntime.job(captureID: captureID)?.state, .staged)

        // Simulate app relaunch with a fresh runtime reading SQLite.
        let relaunchedRuntime = WatchSessionRuntime(
            store: store,
            transportSink: hub.makePhoneSink(),
            usesLiveWCSession: false
        )
        XCTAssertEqual(relaunchedRuntime.pendingImportCaptureIDs(), [captureID])
        XCTAssertEqual(relaunchedRuntime.job(captureID: captureID)?.allExpectedSegmentsVerified, true)
    }

    func testBackgroundWatchRemoteCaptureReusesArmedMicSessionWithoutKeyboardHandoff() {
        let existingID = UUID()
        var beginNewCount = 0

        // Watch remote iPhone capture reusing an already-armed standby session keeps the
        // existing mic session ID and never rotates it or triggers keyboard handoff.
        let watchMicID = DictationCoordinator.resolvePersistentMicSessionID(
            usesPersistentKeyboardSession: true,
            deliversToKeyboard: false,
            existingMicSessionID: existingID,
            beginNew: {
                beginNewCount += 1
                return UUID()
            }
        )
        XCTAssertEqual(watchMicID, existingID)
        XCTAssertEqual(beginNewCount, 0)

        // Keyboard-initiated capture still allocates a fresh mic session when requested.
        let keyboardMicID = DictationCoordinator.resolvePersistentMicSessionID(
            usesPersistentKeyboardSession: true,
            deliversToKeyboard: true,
            existingMicSessionID: existingID,
            beginNew: {
                beginNewCount += 1
                return UUID()
            }
        )
        XCTAssertNotEqual(keyboardMicID, existingID)
        XCTAssertEqual(beginNewCount, 1)

        // Verify an armed keyboard session stays out of handoff when Watch capture runs.
        var state = KeyboardSessionState()
        state = KeyboardSessionReducer.reduce(state, event: .startSucceeded)
        XCTAssertTrue(state.isArmed)
        XCTAssertFalse(state.isKeyboardHandoffActive)
    }

    func testWatchVoiceNoteCleanupRestoresStatusTextWhenDone() async throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let store = Muesli.SharedStore(containerURL: directory)
        let hub = MockWatchTransportHub()
        let runtime = WatchSessionRuntime(
            store: store,
            transportSink: hub.makePhoneSink(),
            usesLiveWCSession: false
        )
        let coordinator = DictationCoordinator(store: store, watchRuntime: runtime)
        coordinator.statusText = "Ready"

        let cleaned = await coordinator.cleanUpWatchVoiceNoteTranscript("raw watch note") { text in
            coordinator.statusText = "Cleaning up"
            return text.capitalized
        }

        XCTAssertEqual(cleaned, "Raw Watch Note")
        XCTAssertEqual(coordinator.statusText, "Ready")
    }

    func testForegroundGPUModelDefersWatchImportInBackgroundAndAutoDrainsOnForeground() async throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let defaults = UserDefaults.standard
        let priorModel = defaults.object(forKey: MuesliPreferences.transcriptionModelKey)
        let priorRemoved = defaults.object(forKey: MuesliPreferences.manuallyRemovedTranscriptionModelKey)
        defer {
            restoreDefault(priorModel, forKey: MuesliPreferences.transcriptionModelKey)
            restoreDefault(priorRemoved, forKey: MuesliPreferences.manuallyRemovedTranscriptionModelKey)
        }

        let store = Muesli.SharedStore(containerURL: directory)
        let hub = MockWatchTransportHub()
        let runtime = WatchSessionRuntime(
            store: store,
            transportSink: hub.makePhoneSink(),
            usesLiveWCSession: false
        )
        hub.phoneReceiver = runtime.importSession

        let transcribeCalls = LockedBox<Int>(0)
        var appState: UIApplication.State = .background

        let coordinator = DictationCoordinator(store: store, watchRuntime: runtime)
        coordinator.selectedTranscriptionModel = .cohereTranscribe2
        coordinator.watchApplicationStateProvider = { appState }
        coordinator.watchSegmentTranscriberOverride = { _ in
            transcribeCalls.withLock { $0 += 1 }
            return DetailedTranscriptionResult(text: "deferred gpu watch note", duration: 0.3, tokens: [])
        }

        let captureID = UUID()
        let data = try makeAACSegmentData(durationSeconds: 0.3, frequency: 440)
        try deliverSingleSegmentCapture(captureID: captureID, data: data, kind: .quickDictation, to: runtime)

        // Allow MainActor enqueue task to run.
        try await Task.sleep(for: .milliseconds(100))

        XCTAssertEqual(runtime.job(captureID: captureID)?.state, .queued)
        XCTAssertNil(coordinator.activeWatchImportCaptureID)
        XCTAssertEqual(transcribeCalls.withLock { $0 }, 0)
        XCTAssertNil(
            try store.recordingSession(id: captureID),
            "Background GPU deferral must not create a premature .transcribing or .failed RecordingSession"
        )
        XCTAssertTrue(coordinator.isWatchImportActive(captureID))
        XCTAssertEqual(
            coordinator.queuedWatchVoiceNoteJobs(matching: .all, excludingSessionIDs: []).map(\.captureID),
            [captureID]
        )

        // Returning to foreground auto-drains the deferred Watch import cleanly.
        appState = .active
        coordinator.refreshWatchConnectivityState()

        try await waitUntil {
            runtime.job(captureID: captureID)?.state == .completed
        }

        XCTAssertEqual(transcribeCalls.withLock { $0 }, 1)
        XCTAssertEqual(try store.recordingSession(id: captureID)?.phase, .completed)
        XCTAssertNotNil(try store.result(for: captureID))
    }

    func testBackgroundSafeModelCompletesWatchVoiceNoteInBackgroundSkippingMetalCleanup() async throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let defaults = UserDefaults.standard
        let priorModel = defaults.object(forKey: MuesliPreferences.transcriptionModelKey)
        let priorRemoved = defaults.object(forKey: MuesliPreferences.manuallyRemovedTranscriptionModelKey)
        defer {
            restoreDefault(priorModel, forKey: MuesliPreferences.transcriptionModelKey)
            restoreDefault(priorRemoved, forKey: MuesliPreferences.manuallyRemovedTranscriptionModelKey)
        }

        let store = Muesli.SharedStore(containerURL: directory)
        let hub = MockWatchTransportHub()
        let runtime = WatchSessionRuntime(
            store: store,
            transportSink: hub.makePhoneSink(),
            usesLiveWCSession: false
        )
        hub.phoneReceiver = runtime.importSession

        var appState: UIApplication.State = .background
        let coordinator = DictationCoordinator(store: store, watchRuntime: runtime)
        coordinator.selectedTranscriptionModel = .tinyASR
        coordinator.watchApplicationStateProvider = { appState }
        coordinator.watchSegmentTranscriberOverride = { _ in
            DetailedTranscriptionResult(text: "background cpu watch note", duration: 0.3, tokens: [])
        }

        // Metal/MLX QwenCleanupEngine must be skipped while backgrounded.
        var cleanerCalls = 0
        let backgroundCleaned = await coordinator.cleanUpWatchVoiceNoteTranscript("background cpu watch note") { text in
            cleanerCalls += 1
            return text.uppercased()
        }
        XCTAssertEqual(backgroundCleaned, "background cpu watch note")
        XCTAssertEqual(cleanerCalls, 0)

        let captureID = UUID()
        let data = try makeAACSegmentData(durationSeconds: 0.3, frequency: 440)
        try deliverSingleSegmentCapture(captureID: captureID, data: data, kind: .quickDictation, to: runtime)

        try await waitUntil {
            runtime.job(captureID: captureID)?.state == .completed
        }

        let session = try XCTUnwrap(try store.recordingSession(id: captureID))
        XCTAssertEqual(session.phase, .completed)
        XCTAssertEqual(session.syncOrigin, .thisAppleWatch)
        XCTAssertNotNil(try store.result(for: captureID))

        // Cleanup still runs when foreground active.
        appState = .active
        let foregroundCleaned = await coordinator.cleanUpWatchVoiceNoteTranscript("foreground note") { text in
            cleanerCalls += 1
            return text.uppercased()
        }
        XCTAssertEqual(foregroundCleaned, "FOREGROUND NOTE")
        XCTAssertEqual(cleanerCalls, 1)
    }

    func testMidFlightGPUInterruptionDefersWatchImportToQueuedWithoutFailing() async throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let defaults = UserDefaults.standard
        let priorModel = defaults.object(forKey: MuesliPreferences.transcriptionModelKey)
        let priorRemoved = defaults.object(forKey: MuesliPreferences.manuallyRemovedTranscriptionModelKey)
        defer {
            restoreDefault(priorModel, forKey: MuesliPreferences.transcriptionModelKey)
            restoreDefault(priorRemoved, forKey: MuesliPreferences.manuallyRemovedTranscriptionModelKey)
        }

        let store = Muesli.SharedStore(containerURL: directory)
        let hub = MockWatchTransportHub()
        let runtime = WatchSessionRuntime(
            store: store,
            transportSink: hub.makePhoneSink(),
            usesLiveWCSession: false
        )
        hub.phoneReceiver = runtime.importSession

        var appState: UIApplication.State = .active
        let attempts = LockedBox<Int>(0)

        let coordinator = DictationCoordinator(store: store, watchRuntime: runtime)
        coordinator.selectedTranscriptionModel = .cohereTranscribe2
        coordinator.watchApplicationStateProvider = { appState }
        coordinator.watchSegmentTranscriberOverride = { _ in
            let attempt = attempts.withLock { count -> Int in
                count += 1
                return count
            }
            if attempt == 1 {
                throw CohereGPUInterruptedError()
            }
            return DetailedTranscriptionResult(text: "recovered after gpu pause", duration: 0.3, tokens: [])
        }

        let captureID = UUID()
        let data = try makeAACSegmentData(durationSeconds: 0.3, frequency: 440)
        try deliverSingleSegmentCapture(captureID: captureID, data: data, kind: .quickDictation, to: runtime)

        // Wait for the first attempt to run and defer cleanly back into the queue.
        try await waitUntil {
            attempts.withLock { $0 } == 1
                && coordinator.activeWatchImportCaptureID == nil
                && coordinator.watchImportQueue.contains(captureID)
        }

        XCTAssertNotEqual(runtime.job(captureID: captureID)?.state, .failed)
        let deferredSession = try XCTUnwrap(try store.recordingSession(id: captureID))
        XCTAssertEqual(deferredSession.phase, .transcriptionQueued)
        XCTAssertNil(deferredSession.errorMessage)
        XCTAssertTrue(coordinator.isWatchImportActive(captureID))

        // Foreground refresh resumes and completes the deferred Watch capture.
        appState = .active
        coordinator.refreshWatchConnectivityState()

        try await waitUntil {
            runtime.job(captureID: captureID)?.state == .completed
        }

        XCTAssertEqual(attempts.withLock { $0 }, 2)
        XCTAssertEqual(try store.recordingSession(id: captureID)?.phase, .completed)
        XCTAssertNotNil(try store.result(for: captureID))
    }

    func testModelBackgroundWatchTranscriptionClassification() {
        XCTAssertFalse(LocalTranscriptionModel.fluidSpeechPro.supportsBackgroundWatchTranscription)
        XCTAssertFalse(LocalTranscriptionModel.cohereTranscribe2.supportsBackgroundWatchTranscription)
        XCTAssertFalse(LocalTranscriptionModel.cohereTranscribe2Nano.supportsBackgroundWatchTranscription)

        XCTAssertTrue(LocalTranscriptionModel.tinyASR.supportsBackgroundWatchTranscription)
        XCTAssertTrue(LocalTranscriptionModel.appleSpeech.supportsBackgroundWatchTranscription)
        XCTAssertTrue(LocalTranscriptionModel.parakeetUnified.supportsBackgroundWatchTranscription)
        XCTAssertTrue(LocalTranscriptionModel.parakeetV3.supportsBackgroundWatchTranscription)
        XCTAssertTrue(LocalTranscriptionModel.whisperSmallEnglish.supportsBackgroundWatchTranscription)
        XCTAssertTrue(LocalTranscriptionModel.whisperLargeTurbo.supportsBackgroundWatchTranscription)
    }

    func testWatchFastFileFrameDeliveryStagesVerifiesAndRepliesWithReceipt() async throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let store = Muesli.SharedStore(containerURL: directory)
        let hub = MockWatchTransportHub()
        let runtime = WatchSessionRuntime(
            store: store,
            transportSink: hub.makePhoneSink(),
            usesLiveWCSession: false
        )
        hub.phoneReceiver = runtime.importSession

        let coordinator = DictationCoordinator(store: store, watchRuntime: runtime)
        coordinator.watchSegmentTranscriberOverride = { _ in
            DetailedTranscriptionResult(text: "fast path watch note", duration: 0.3, tokens: [])
        }

        let captureID = UUID()
        let segmentData = try makeAACSegmentData(durationSeconds: 0.3, frequency: 440)

        // Corrupted fast-path frame must reply with rejected integrityMismatch receipt.
        let badDescriptor = WatchAudioSegmentDescriptor(
            captureID: captureID,
            index: 0,
            byteCount: segmentData.count,
            sha256Hex: String(repeating: "0", count: 64),
            format: WatchAudioFormat(sampleRateHz: 16_000, channelCount: 1, bitRatebps: 32_000),
            isFinal: true
        )
        let badFrame = try WatchFastFileFrame.encode(
            envelope: try WatchTransportEnvelope.encode(badDescriptor, type: .segmentDescriptor),
            fileData: segmentData
        )
        let badReplyData = runtime.receiveFastFileData(badFrame)
        let badReplyEnvelope = try XCTUnwrap(WatchFastFileFrame.decodeEnvelope(badReplyData))
        let badReceipt = try badReplyEnvelope.decode(WatchTransferReceipt.self)
        XCTAssertEqual(badReceipt.verdict, .rejected)
        XCTAssertEqual(badReceipt.reason, .integrityMismatch)
        XCTAssertTrue(runtime.job(captureID: captureID)?.verifiedSegments.isEmpty ?? true)

        // Valid fast-path frame must stage, verify SHA-256, and reply with accepted verified receipt.
        let goodDescriptor = WatchAudioSegmentDescriptor(
            captureID: captureID,
            index: 0,
            byteCount: segmentData.count,
            sha256Hex: WatchIntegrity.sha256Hex(segmentData),
            format: WatchAudioFormat(sampleRateHz: 16_000, channelCount: 1, bitRatebps: 32_000),
            isFinal: true
        )
        let goodFrame = try WatchFastFileFrame.encode(
            envelope: try WatchTransportEnvelope.encode(goodDescriptor, type: .segmentDescriptor),
            fileData: segmentData
        )
        let goodReplyData = runtime.receiveFastFileData(goodFrame)
        let goodReplyEnvelope = try XCTUnwrap(WatchFastFileFrame.decodeEnvelope(goodReplyData))
        let goodReceipt = try goodReplyEnvelope.decode(WatchTransferReceipt.self)
        XCTAssertEqual(goodReceipt.verdict, .accepted)
        XCTAssertEqual(goodReceipt.reason, .verified)
        XCTAssertNotNil(runtime.job(captureID: captureID)?.verifiedSegments[0])

        let manifest = WatchCaptureManifest(
            captureID: captureID,
            kind: .quickDictation,
            captureDevice: .watchMicrophone,
            title: "Fast Note",
            startedAt: Date(timeIntervalSince1970: 3_000),
            endedAt: Date(timeIntervalSince1970: 3_000.3),
            durationSeconds: 0.3,
            source: .watch,
            expectedFinalSegmentCount: 1,
            isFinal: true
        )
        runtime.importSession.receive(try WatchTransportEnvelope.encode(manifest, type: .manifest))

        try await waitUntil {
            runtime.job(captureID: captureID)?.state == .completed
        }

        let result = try XCTUnwrap(try store.result(for: captureID))
        XCTAssertEqual(result.text.lowercased(), "fast path watch note")
    }

    func testOnWatchTranscriptTextOnlyCompletesInstantlyWhileBackgroundedWithGPUModel() async throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let defaults = UserDefaults.standard
        let priorModel = defaults.object(forKey: MuesliPreferences.transcriptionModelKey)
        let priorRemoved = defaults.object(forKey: MuesliPreferences.manuallyRemovedTranscriptionModelKey)
        defer {
            restoreDefault(priorModel, forKey: MuesliPreferences.transcriptionModelKey)
            restoreDefault(priorRemoved, forKey: MuesliPreferences.manuallyRemovedTranscriptionModelKey)
        }

        let store = Muesli.SharedStore(containerURL: directory)
        let hub = MockWatchTransportHub()
        let runtime = WatchSessionRuntime(
            store: store,
            transportSink: hub.makePhoneSink(),
            usesLiveWCSession: false
        )
        hub.phoneReceiver = runtime.importSession

        let coordinator = DictationCoordinator(store: store, watchRuntime: runtime)
        coordinator.selectedTranscriptionModel = .cohereTranscribe2
        coordinator.watchApplicationStateProvider = { .background }
        XCTAssertFalse(coordinator.isTranscriptionModelReady)
        XCTAssertNil(coordinator.watchSegmentTranscriberOverride)

        let captureID = UUID()
        let manifest = WatchCaptureManifest(
            captureID: captureID,
            kind: .quickDictation,
            captureDevice: .watchMicrophone,
            title: "Instant Wrist Note",
            startedAt: Date(timeIntervalSince1970: 4_000),
            endedAt: Date(timeIntervalSince1970: 4_003.2),
            durationSeconds: 3.2,
            source: .watch,
            expectedFinalSegmentCount: 0,
            isFinal: true,
            onWatchTranscript: "buy oat milk on the way home",
            onWatchEngineIdentifier: "tinyasr-watch"
        )
        runtime.importSession.receive(try WatchTransportEnvelope.encode(manifest, type: .manifest))

        try await waitUntil {
            runtime.job(captureID: captureID)?.state == .completed
        }

        let session = try XCTUnwrap(try store.recordingSession(id: captureID))
        XCTAssertEqual(session.phase, .completed)
        XCTAssertEqual(session.source, "watch")
        XCTAssertEqual(session.syncOrigin, .thisAppleWatch)
        XCTAssertEqual(session.engineIdentifier, "tinyasr-watch")
        XCTAssertNil(session.audioFileName)
        XCTAssertFalse(session.keepsAudioRecording)

        let transcript = try XCTUnwrap(try store.transcript(for: captureID))
        XCTAssertEqual(transcript.engineIdentifier, "tinyasr-watch")
        XCTAssertTrue(transcript.text.lowercased().contains("buy oat milk"))

        let result = try XCTUnwrap(try store.result(for: captureID))
        XCTAssertEqual(result.engineIdentifier, "tinyasr-watch")
        XCTAssertEqual(result.syncOrigin, .thisAppleWatch)

        let syncRecords = try store.textRecordsNeedingSync()
        XCTAssertTrue(syncRecords.contains { $0.localSource == "watch" })

        let summary = try XCTUnwrap(runtime.job(captureID: captureID)?.result)
        XCTAssertEqual(summary.terminalState, .completed)
        XCTAssertFalse(summary.transcriptPreview.isEmpty)
    }

    func testOnWatchTranscriptHybridRetainsAudioWhenEnabledAndSkipsIPhoneASR() async throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let defaults = UserDefaults.standard
        let priorKeepDictation = defaults.object(forKey: MuesliPreferences.keepDictationAudioRecordingsKey)
        let priorModel = defaults.object(forKey: MuesliPreferences.transcriptionModelKey)
        let priorRemoved = defaults.object(forKey: MuesliPreferences.manuallyRemovedTranscriptionModelKey)
        defaults.set(true, forKey: MuesliPreferences.keepDictationAudioRecordingsKey)
        defer {
            restoreDefault(priorKeepDictation, forKey: MuesliPreferences.keepDictationAudioRecordingsKey)
            restoreDefault(priorModel, forKey: MuesliPreferences.transcriptionModelKey)
            restoreDefault(priorRemoved, forKey: MuesliPreferences.manuallyRemovedTranscriptionModelKey)
        }

        let store = Muesli.SharedStore(containerURL: directory)
        let hub = MockWatchTransportHub()
        let runtime = WatchSessionRuntime(
            store: store,
            transportSink: hub.makePhoneSink(),
            usesLiveWCSession: false
        )
        hub.phoneReceiver = runtime.importSession

        let asrCalls = LockedBox<Int>(0)
        let coordinator = DictationCoordinator(store: store, watchRuntime: runtime)
        coordinator.selectedTranscriptionModel = .cohereTranscribe2
        coordinator.watchApplicationStateProvider = { .background }
        coordinator.watchSegmentTranscriberOverride = { _ in
            asrCalls.withLock { $0 += 1 }
            return DetailedTranscriptionResult(text: "should not run", duration: 0.3, tokens: [])
        }

        // First enqueue an audio-only Watch capture that must defer in background on GPU model.
        let deferredID = UUID()
        let audioData = try makeAACSegmentData(durationSeconds: 0.3, frequency: 440)
        try deliverSingleSegmentCapture(captureID: deferredID, data: audioData, kind: .quickDictation, to: runtime)
        try await Task.sleep(for: .milliseconds(80))
        XCTAssertEqual(runtime.job(captureID: deferredID)?.state, .queued)

        // Now deliver a hybrid Watch capture (1 AAC segment + onWatchTranscript) via fast-path frame.
        let hybridID = UUID()
        let descriptor = WatchAudioSegmentDescriptor(
            captureID: hybridID,
            index: 0,
            byteCount: audioData.count,
            sha256Hex: WatchIntegrity.sha256Hex(audioData),
            format: WatchAudioFormat(sampleRateHz: 16_000, channelCount: 1, bitRatebps: 32_000),
            isFinal: true
        )
        let frame = try WatchFastFileFrame.encode(
            envelope: try WatchTransportEnvelope.encode(descriptor, type: .segmentDescriptor),
            fileData: audioData
        )
        _ = runtime.receiveFastFileData(frame)

        let hybridManifest = WatchCaptureManifest(
            captureID: hybridID,
            kind: .quickDictation,
            captureDevice: .watchMicrophone,
            title: "Hybrid Watch Note",
            startedAt: Date(timeIntervalSince1970: 5_000),
            endedAt: Date(timeIntervalSince1970: 5_000.3),
            durationSeconds: 0.3,
            source: .watch,
            expectedFinalSegmentCount: 1,
            isFinal: true,
            onWatchTranscript: "ship watch build four",
            onWatchEngineIdentifier: "tinyasr-watch"
        )
        runtime.importSession.receive(try WatchTransportEnvelope.encode(hybridManifest, type: .manifest))

        try await waitUntil {
            runtime.job(captureID: hybridID)?.state == .completed
        }

        // Instant hybrid job bypassed the deferred audio-only job and never ran iPhone ASR.
        XCTAssertEqual(asrCalls.withLock { $0 }, 0)
        XCTAssertEqual(runtime.job(captureID: deferredID)?.state, .queued)

        let session = try XCTUnwrap(try store.recordingSession(id: hybridID))
        XCTAssertEqual(session.phase, .completed)
        XCTAssertEqual(session.engineIdentifier, "tinyasr-watch")
        XCTAssertTrue(session.keepsAudioRecording)
        let retainedName = try XCTUnwrap(session.audioFileName)
        let retainedURL = try store.audioFileURL(fileName: retainedName)
        XCTAssertTrue(FileManager.default.fileExists(atPath: retainedURL.path))

        let result = try XCTUnwrap(try store.result(for: hybridID))
        XCTAssertTrue(result.text.lowercased().contains("ship watch build four"))
        XCTAssertEqual(result.engineIdentifier, "tinyasr-watch")

        // Staging directory removed after completion.
        let stagingDir = directory
            .appendingPathComponent("Recordings", isDirectory: true)
            .appendingPathComponent("WatchImportStaging", isDirectory: true)
            .appendingPathComponent(hybridID.uuidString, isDirectory: true)
        XCTAssertFalse(FileManager.default.fileExists(atPath: stagingDir.path))
    }

    // MARK: - Helpers

    private func deliverSingleSegmentCapture(
        captureID: UUID,
        data: Data,
        kind: WatchCaptureKind,
        to runtime: WatchSessionRuntime
    ) throws {
        let descriptor = WatchAudioSegmentDescriptor(
            captureID: captureID,
            index: 0,
            byteCount: data.count,
            sha256Hex: WatchIntegrity.sha256Hex(data),
            format: WatchAudioFormat(sampleRateHz: 16_000, channelCount: 1, bitRatebps: 32_000),
            isFinal: true
        )
        runtime.importSession.receiveFile(
            WatchFilePayload(suggestedName: "000000.m4a", data: data),
            envelope: try WatchTransportEnvelope.encode(descriptor, type: .segmentDescriptor)
        )
        let manifest = WatchCaptureManifest(
            captureID: captureID,
            kind: kind,
            captureDevice: .watchMicrophone,
            title: kind.defaultTitle,
            startedAt: Date(timeIntervalSince1970: 1_000),
            endedAt: Date(timeIntervalSince1970: 1_000.3),
            durationSeconds: 0.3,
            source: .watch,
            expectedFinalSegmentCount: 1,
            isFinal: true
        )
        runtime.importSession.receive(try WatchTransportEnvelope.encode(manifest, type: .manifest))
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
        XCTFail("Timed out waiting for Watch import condition")
    }

    private func makeTemporaryDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("muesli-watch-integration-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func makeAACSegmentData(durationSeconds: Double, frequency: Double) throws -> Data {
        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("watch-test-\(UUID().uuidString).m4a")
        defer { try? FileManager.default.removeItem(at: tempURL) }
        let sampleRate: Double = 16_000
        let frameCount = AVAudioFrameCount(sampleRate * durationSeconds)
        let pcmFormat = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 1))
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: pcmFormat, frameCapacity: frameCount))
        buffer.frameLength = frameCount
        let channelData = buffer.floatChannelData![0]
        for frame in 0..<Int(frameCount) {
            channelData[frame] = Float(sin(2.0 * .pi * frequency * Double(frame) / sampleRate) * 0.25)
        }
        do {
            let file = try AVAudioFile(
                forWriting: tempURL,
                settings: [
                    AVFormatIDKey: kAudioFormatMPEG4AAC,
                    AVSampleRateKey: sampleRate,
                    AVNumberOfChannelsKey: 1,
                    AVEncoderBitRateKey: 32_000
                ],
                commonFormat: .pcmFormatFloat32,
                interleaved: false
            )
            try file.write(from: buffer)
        }
        return try Data(contentsOf: tempURL)
    }

    private func restoreDefault(_ value: Any?, forKey key: String) {
        if let value {
            UserDefaults.standard.set(value, forKey: key)
        } else {
            UserDefaults.standard.removeObject(forKey: key)
        }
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
