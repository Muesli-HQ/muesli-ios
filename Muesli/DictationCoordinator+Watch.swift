import AVFoundation
import Foundation
@preconcurrency import FluidAudio
import UIKit
import WatchShared

extension DictationCoordinator {
    // MARK: - Watch Connectivity Lifecycle

    func attachWatchRuntime() {
        watchRuntime.onStaged = { [weak self] captureID in
            Task { @MainActor [weak self] in
                self?.enqueueWatchImport(captureID)
            }
        }
        watchRuntime.onWatchStateChanged = { [weak self] isPaired, isInstalled, _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.publishWatchAvailabilityIfChanged(force: true)
                if isPaired && isInstalled && !self.hasSyncedInitialWatchHistory {
                    self.hasSyncedInitialWatchHistory = true
                    self.watchRuntime.publishRecentWatchHistory()
                }
            }
        }
        watchRuntime.setRemoteCommandHandler { [weak self] command in
            guard let self else {
                return WatchRemoteCommandAck(
                    commandID: command.commandID,
                    captureID: command.captureID,
                    action: command.action,
                    accepted: false,
                    reason: .engineUnavailable
                )
            }
            return await self.handleWatchRemoteCommand(command)
        }

        // Hydrate any jobs staged while the app was backgrounded or before launch.
        for captureID in watchRuntime.pendingImportCaptureIDs() {
            enqueueWatchImport(captureID)
        }
        publishWatchAvailabilityIfChanged(force: true)
        drainWatchImportQueueIfIdle()
    }

    func refreshWatchConnectivityState() {
        for captureID in watchRuntime.pendingImportCaptureIDs() {
            if !watchImportQueue.contains(captureID), activeWatchImportCaptureID != captureID {
                watchImportQueue.append(captureID)
            }
        }
        publishWatchAvailabilityIfChanged(force: true)
        if watchRuntime.isPaired && watchRuntime.isWatchAppInstalled {
            hasSyncedInitialWatchHistory = true
            watchRuntime.publishRecentWatchHistory()
        }
        if watchImportQueue.contains(where: { !canCompleteWatchImportInstantly(captureID: $0) }) {
            prepareModelForWatchImportIfNeeded()
        }
        drainWatchImportQueueIfIdle()
    }

    // MARK: - Truthful Availability Publishing

    func currentWatchPhoneAvailability(now: Date = .now) -> WatchPhoneAvailability {
        if let watchReadinessOverride {
            return watchReadinessOverride()
        }
        let reachable = watchRuntime.isReachable
        let readiness: WatchPhoneAvailability.MicrophoneReadiness
        if AVAudioApplication.shared.recordPermission != .granted {
            readiness = .microphoneUnauthorized
        } else if isRecording
            || hasMeetingRecordingInProgress
            || recordingStartupInProgress
            || keyboardSessionState.isWorkflowActive
            || activeRequest != nil
        {
            readiness = .recorderBusy
        } else if isMeetingTranscribing
            || voiceNoteLifecycleState.isWorkActive
            || activeWatchImportCaptureID != nil
            || !retranscribingSessionIDs.isEmpty
            || isImportingAudio
            || statusText == "Transcribing"
            || isRemovingTranscriptionModel
            || !selectedTranscriptionModel.isDownloaded
            || isSelectedModelDownloadSuppressed
        {
            readiness = .engineBusy
        } else if !isAppForegroundActiveForWatchImport && !isKeyboardHotMicEngineReady {
            readiness = .unavailable
        } else {
            readiness = .ready
        }

        return WatchPhoneAvailability(
            isReachable: reachable,
            microphoneReadiness: readiness,
            activeCaptureID: activeRemoteWatchCaptureID,
            updatedAt: now
        )
    }

    func publishWatchAvailabilityIfChanged(force: Bool = false) {
        let next = currentWatchPhoneAvailability()
        if !force, let previous = lastPublishedWatchAvailability,
           previous.isReachable == next.isReachable,
           previous.microphoneReadiness == next.microphoneReadiness,
           previous.activeCaptureID == next.activeCaptureID
        {
            return
        }
        lastPublishedWatchAvailability = next
        watchRuntime.publishAvailability(next)
    }

    // MARK: - Serialized Watch Import Queue

    var isAppForegroundActiveForWatchImport: Bool {
        watchApplicationStateProvider() == .active
    }

    var shouldDeferWatchImportForBackgroundGPU: Bool {
        !isAppForegroundActiveForWatchImport
            && !selectedTranscriptionModel.supportsBackgroundWatchTranscription
    }

    func isWatchImportActive(_ sessionID: UUID) -> Bool {
        activeWatchImportCaptureID == sessionID || watchImportQueue.contains(sessionID)
    }

    func queuedWatchVoiceNoteJobs(
        matching sourceFilter: DictationSourceFilter,
        excludingSessionIDs: Set<UUID>
    ) -> [WatchImportJob] {
        guard sourceFilter.includes(.thisAppleWatch) else { return [] }
        return watchImportQueue.compactMap { captureID -> WatchImportJob? in
            guard !excludingSessionIDs.contains(captureID),
                  let job = watchRuntime.job(captureID: captureID),
                  job.manifest?.kind == .quickDictation
            else { return nil }
            return job
        }
    }

    func canCompleteWatchImportInstantly(captureID: UUID) -> Bool {
        guard let job = watchRuntime.job(captureID: captureID),
              let manifest = job.manifest
        else { return false }
        return manifest.kind == .quickDictation && manifest.hasNonEmptyOnWatchTranscript
    }

    private func canStartWatchImport(captureID: UUID) -> Bool {
        if canCompleteWatchImportInstantly(captureID: captureID) {
            return activeWatchImportCaptureID == nil
        }
        return canAcceptWatchImport
    }

    var canAcceptWatchImport: Bool {
        !shouldDeferWatchImportForBackgroundGPU
            && (isTranscriptionModelReady || watchSegmentTranscriberOverride != nil)
            && canSelectTranscriptionModelsFromKeyboard
            && !recordingStartupInProgress
            && !isImportingAudio
            && activeWatchImportCaptureID == nil
            && retranscribingSessionIDs.isEmpty
    }

    func enqueueWatchImport(_ captureID: UUID) {
        guard activeWatchImportCaptureID != captureID,
              !watchImportQueue.contains(captureID)
        else { return }
        watchImportQueue.append(captureID)
        watchRuntime.importSession.markTranscriptionQueued(captureID: captureID)
        if !canCompleteWatchImportInstantly(captureID: captureID) {
            prepareModelForWatchImportIfNeeded()
        }
        drainWatchImportQueueIfIdle()
    }

    private func prepareModelForWatchImportIfNeeded() {
        guard !shouldDeferWatchImportForBackgroundGPU,
              !isTranscriptionModelReady,
              watchSegmentTranscriberOverride == nil,
              selectedTranscriptionModel.isDownloaded,
              !isSelectedModelDownloadSuppressed,
              !isRemovingTranscriptionModel,
              !modelPreparation.isPreparing,
              !isModelPrewarmInProgress
        else { return }
        prepareSelectedModel(reason: "watch_import")
    }

    func drainWatchImportQueueIfIdle() {
        guard activeWatchImportCaptureID == nil, !watchImportQueue.isEmpty else { return }
        guard let nextIndex = watchImportQueue.firstIndex(where: { canStartWatchImport(captureID: $0) }) else {
            return
        }
        let nextID = watchImportQueue.remove(at: nextIndex)
        startWatchImportTranscription(captureID: nextID)
    }

    private func startWatchImportTranscription(captureID: UUID) {
        let isInstantOnWatch = canCompleteWatchImportInstantly(captureID: captureID)
        guard isInstantOnWatch || !shouldDeferWatchImportForBackgroundGPU else {
            deferWatchImportForForeground(captureID: captureID)
            return
        }

        guard let job = watchRuntime.job(captureID: captureID),
              let manifest = job.manifest,
              job.allExpectedSegmentsVerified,
              let expectedCount = job.expectedSegmentCount,
              expectedCount > 0 || job.isTextOnlyOnWatchCapture
        else {
            watchRuntime.importSession.fail(captureID: captureID, reason: "Missing staged audio segments")
            drainWatchImportQueueIfIdle()
            return
        }

        activeWatchImportCaptureID = captureID
        if !isInstantOnWatch {
            watchRuntime.importSession.markTranscriptionStarted(captureID: captureID)
        }
        publishWatchAvailabilityIfChanged()

        // Acquire the transcription background task synchronously before releasing
        // any model-prepare background task so iOS has no gap to suspend in between.
        let backgroundTaskID = beginTranscriptionBackgroundTask()

        activeWatchImportTask = Task { @MainActor [weak self] in
            guard let self else { return }
            var deferredForBackground = false
            defer {
                endTranscriptionBackgroundTask(matching: backgroundTaskID)
                activeWatchImportCaptureID = nil
                activeWatchImportTask = nil
                publishWatchAvailabilityIfChanged()
                if !deferredForBackground {
                    drainWatchImportQueueIfIdle()
                }
            }

            do {
                if isInstantOnWatch {
                    try await completeWatchVoiceNoteWithOnWatchTranscript(
                        captureID: captureID,
                        manifest: manifest,
                        expectedSegmentCount: expectedCount
                    )
                    return
                }
                let segmentURLs = try (0..<expectedCount).map { index in
                    try store.watchStagedSegmentURL(captureID: captureID, index: index)
                }
                if watchSegmentTranscriberOverride == nil {
                    await engine.selectModel(selectedTranscriptionModel)
                }
                switch manifest.kind {
                case .quickDictation:
                    try await transcribeWatchVoiceNote(
                        captureID: captureID,
                        manifest: manifest,
                        segmentURLs: segmentURLs
                    )
                case .meeting:
                    try await transcribeWatchMeeting(
                        captureID: captureID,
                        manifest: manifest,
                        segmentURLs: segmentURLs
                    )
                }
            } catch is CancellationError {
                deferredForBackground = true
                deferWatchImportForForeground(captureID: captureID)
            } catch {
                if !isInstantOnWatch && shouldDeferWatchImportError(error) {
                    deferredForBackground = true
                    deferWatchImportForForeground(captureID: captureID)
                } else {
                    persistWatchImportFailure(
                        captureID: captureID,
                        manifest: manifest,
                        reason: error.localizedDescription
                    )
                }
            }
        }
    }

    private func completeWatchVoiceNoteWithOnWatchTranscript(
        captureID: UUID,
        manifest: WatchCaptureManifest,
        expectedSegmentCount: Int
    ) async throws {
        let rawOnWatchText = manifest.onWatchTranscript?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let postProcessed = postProcessTranscript(rawOnWatchText)
        let cleaned = await cleanUpWatchVoiceNoteTranscript(postProcessed)

        let keepsAudio = MuesliPreferences.keepDictationAudioRecordingsEnabled
        var retainedFileName: String?
        var resolvedDuration = manifest.durationSeconds

        if expectedSegmentCount > 0 && keepsAudio {
            let segmentURLs = try (0..<expectedSegmentCount).map { index in
                try store.watchStagedSegmentURL(captureID: captureID, index: index)
            }
            let retainedURL = try store.newWatchAudioFileURL(sessionID: captureID)
            let concatenation = try await WatchAudioConcatenator.concatenate(
                segmentURLs: segmentURLs,
                destinationURL: retainedURL
            )
            retainedFileName = retainedURL.lastPathComponent
            if resolvedDuration <= 0 {
                resolvedDuration = concatenation.totalDuration
            }
        }

        let endedAt = manifest.endedAt ?? manifest.startedAt.addingTimeInterval(max(resolvedDuration, 0))
        let rawEngineID = manifest.onWatchEngineIdentifier?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let engineID = rawEngineID.isEmpty ? "tinyasr-watch" : rawEngineID

        let transcript = Transcript(
            sessionID: captureID,
            text: cleaned,
            createdAt: manifest.startedAt,
            engineIdentifier: engineID
        )
        try store.saveTranscript(transcript)
        cacheTranscript(transcript)

        let session = RecordingSession(
            id: captureID,
            requestID: captureID,
            kind: .quickDictation,
            title: manifest.title ?? RecordingSessionKind.quickDictation.title,
            createdAt: manifest.startedAt,
            startedAt: manifest.startedAt,
            endedAt: endedAt,
            phase: .completed,
            audioFileName: retainedFileName,
            keepsAudioRecording: retainedFileName != nil,
            transcriptID: transcript.id,
            engineIdentifier: engineID,
            source: manifest.source.rawValue,
            hasDurableAudioCheckpoint: false,
            protectedAudioUntilTranscriptCompletes: false
        )
        try store.saveSession(session)
        exportRetainedAudioIfNeeded(for: session)

        let result = DictationResult(
            requestID: captureID,
            sessionID: session.id,
            text: cleaned,
            createdAt: session.createdAt,
            engineIdentifier: engineID,
            source: session.source
        )
        try store.saveResult(result)
        try? store.deleteWatchStagingDirectory(captureID: captureID)
        scheduleICloudSyncAfterLocalChange(reason: "watch_voice_note_completed")
        refreshHistory()

        let summary = WatchResultSummary(
            captureID: captureID,
            kind: .quickDictation,
            source: manifest.source,
            terminalState: .completed,
            resolvedTitle: session.title ?? manifest.resolvedTitle,
            durationSeconds: max(resolvedDuration, 0),
            wordCount: Self.watchWordCount(cleaned),
            transcriptPreview: cleaned,
            updatedAt: .now
        )
        watchRuntime.importSession.finishTranscription(summary)
    }

    private func shouldDeferWatchImportError(_ error: Error) -> Bool {
        if error is CohereGPUInterruptedError || error is QwenCleanupEngine.LeftForeground {
            return true
        }
        return shouldDeferWatchImportForBackgroundGPU
    }

    /// Returns a Watch import cleanly to `.queued` when background GPU access or
    /// background execution time is unavailable, keeping staged audio intact and
    /// never failing an existing session into `.failed` / "Retry Transcription".
    private func deferWatchImportForForeground(captureID: UUID) {
        if !watchImportQueue.contains(captureID) {
            watchImportQueue.insert(captureID, at: 0)
        }
        watchRuntime.importSession.markTranscriptionQueued(captureID: captureID)
        if var existing = try? store.recordingSession(id: captureID),
           existing.phase == .transcribing
        {
            existing.phase = .transcriptionQueued
            existing.errorMessage = nil
            existing.meetingOperationID = nil
            try? store.saveSession(existing)
            refreshHistory()
        }
    }

    private func transcribeWatchVoiceNote(
        captureID: UUID,
        manifest: WatchCaptureManifest,
        segmentURLs: [URL]
    ) async throws {
        let keepsAudio = MuesliPreferences.keepDictationAudioRecordingsEnabled
        let retainedURL = try store.newWatchAudioFileURL(sessionID: captureID)
        let concatenation = try await WatchAudioConcatenator.concatenate(
            segmentURLs: segmentURLs,
            destinationURL: retainedURL
        )
        let resolvedDuration = manifest.durationSeconds > 0 ? manifest.durationSeconds : concatenation.totalDuration
        let endedAt = manifest.endedAt ?? manifest.startedAt.addingTimeInterval(resolvedDuration)

        var session = RecordingSession(
            id: captureID,
            requestID: captureID,
            kind: .quickDictation,
            title: manifest.title ?? RecordingSessionKind.quickDictation.title,
            createdAt: manifest.startedAt,
            startedAt: manifest.startedAt,
            endedAt: endedAt,
            phase: .transcribing,
            audioFileName: retainedURL.lastPathComponent,
            keepsAudioRecording: keepsAudio,
            source: manifest.source.rawValue,
            hasDurableAudioCheckpoint: true,
            protectedAudioUntilTranscriptCompletes: true
        )
        try store.saveSession(session)
        refreshHistory()

        let merged = try await transcribeWatchOrderedSegments(segmentURLs: segmentURLs)
        let postProcessed = postProcessTranscript(merged.text)
        let cleaned = await cleanUpWatchVoiceNoteTranscript(postProcessed)

        let engineID = watchSegmentTranscriberOverride == nil ? engine.identifier : "watch-test-engine"
        let transcript = Transcript(
            sessionID: session.id,
            text: cleaned,
            createdAt: session.createdAt,
            engineIdentifier: engineID
        )
        try store.saveTranscript(transcript)
        cacheTranscript(transcript)

        session.phase = .completed
        session.transcriptID = transcript.id
        session.engineIdentifier = engineID
        session.errorMessage = nil
        session.protectedAudioUntilTranscriptCompletes = false
        session.hasDurableAudioCheckpoint = false
        cleanupNonRetainedAudio(for: &session)
        try store.saveSession(session)
        exportRetainedAudioIfNeeded(for: session)

        let result = DictationResult(
            requestID: captureID,
            sessionID: session.id,
            text: cleaned,
            createdAt: session.createdAt,
            engineIdentifier: engineID,
            source: session.source
        )
        try store.saveResult(result)
        try? store.deleteWatchStagingDirectory(captureID: captureID)
        scheduleICloudSyncAfterLocalChange(reason: "watch_voice_note_completed")
        refreshHistory()

        let summary = WatchResultSummary(
            captureID: captureID,
            kind: .quickDictation,
            source: manifest.source,
            terminalState: .completed,
            resolvedTitle: session.title ?? manifest.resolvedTitle,
            durationSeconds: resolvedDuration,
            wordCount: Self.watchWordCount(cleaned),
            transcriptPreview: cleaned,
            updatedAt: .now
        )
        watchRuntime.importSession.finishTranscription(summary)
    }

    private func transcribeWatchMeeting(
        captureID: UUID,
        manifest: WatchCaptureManifest,
        segmentURLs: [URL]
    ) async throws {
        let keepsAudio = MuesliPreferences.keepMeetingAudioRecordingsEnabled
        let retainedURL = try store.newWatchAudioFileURL(sessionID: captureID)
        let concatenation = try await WatchAudioConcatenator.concatenate(
            segmentURLs: segmentURLs,
            destinationURL: retainedURL
        )
        let resolvedDuration = manifest.durationSeconds > 0 ? manifest.durationSeconds : concatenation.totalDuration
        let endedAt = manifest.endedAt ?? manifest.startedAt.addingTimeInterval(resolvedDuration)
        let operationID = UUID()

        var session = RecordingSession(
            id: captureID,
            requestID: nil,
            kind: .meeting,
            title: manifest.title ?? RecordingSessionKind.meeting.title,
            createdAt: manifest.startedAt,
            startedAt: manifest.startedAt,
            endedAt: endedAt,
            phase: .transcribing,
            audioFileName: retainedURL.lastPathComponent,
            keepsAudioRecording: keepsAudio,
            source: manifest.source.rawValue,
            meetingOperationID: operationID
        )
        try store.saveSession(session)
        refreshHistory()

        let merged = try await transcribeWatchOrderedSegments(segmentURLs: segmentURLs)
        let text = postProcessTranscript(merged.text)
        let detailed = DetailedTranscriptionResult(
            text: text,
            duration: max(merged.duration, resolvedDuration),
            tokens: merged.tokens
        )

        let finalized = try await finalizeWatchMeetingTranscript(
            session: session,
            text: text,
            detailedTranscription: detailed,
            audioURL: retainedURL
        )
        let engineID = watchSegmentTranscriberOverride == nil ? engine.identifier : "watch-test-engine"
        session.phase = .completed
        session.meetingOperationID = nil
        session.title = finalized.resolvedTitle
        session.transcriptID = finalized.transcript.id
        session.engineIdentifier = engineID
        session.errorMessage = nil
        cleanupNonRetainedAudio(for: &session)
        exportRetainedAudioIfNeeded(for: session)
        guard try store.completeMeetingSession(
            session,
            transcript: finalized.transcript,
            expectedOperationID: operationID
        ) else {
            return
        }
        cacheTranscript(finalized.transcript)
        try? store.deleteWatchStagingDirectory(captureID: captureID)
        scheduleICloudSyncAfterLocalChange(reason: "watch_meeting_completed")
        refreshHistory()

        let summary = WatchResultSummary(
            captureID: captureID,
            kind: .meeting,
            source: manifest.source,
            terminalState: .completed,
            resolvedTitle: session.title ?? manifest.resolvedTitle,
            durationSeconds: resolvedDuration,
            wordCount: Self.watchWordCount(text),
            transcriptPreview: "",
            updatedAt: .now
        )
        watchRuntime.importSession.finishTranscription(summary)
    }

    private func transcribeWatchOrderedSegments(
        segmentURLs: [URL]
    ) async throws -> DetailedTranscriptionResult {
        var chunkTranscriptions: [MeetingChunkTranscription] = []
        chunkTranscriptions.reserveCapacity(segmentURLs.count)
        var runningOffset: TimeInterval = 0

        for (index, segmentURL) in segmentURLs.enumerated() {
            try Task.checkCancellation()
            let transcriptionResult: DetailedTranscriptionResult
            let chunkDuration: TimeInterval
            if let override = watchSegmentTranscriberOverride {
                let result = try await override(segmentURL)
                transcriptionResult = result
                chunkDuration = max(result.duration, 0)
            } else {
                let (wavURL, decodedDuration) = try await AudioFileImporter.convert(sourceURL: segmentURL)
                defer { try? FileManager.default.removeItem(at: wavURL) }
                try Task.checkCancellation()
                transcriptionResult = try await engine.transcribeDetailed(audioURL: wavURL)
                chunkDuration = max(decodedDuration, transcriptionResult.duration)
            }

            let chunk = MeetingAudioChunk(
                index: index,
                url: segmentURL,
                startTime: runningOffset,
                duration: chunkDuration
            )
            chunkTranscriptions.append(MeetingChunkTranscription(chunk: chunk, result: transcriptionResult))
            runningOffset += chunkDuration
        }

        return MeetingChunkTranscriptMerger.merge(chunkTranscriptions)
    }

    private func finalizeWatchMeetingTranscript(
        session: RecordingSession,
        text: String,
        detailedTranscription: DetailedTranscriptionResult,
        audioURL: URL
    ) async throws -> (transcript: Transcript, resolvedTitle: String?) {
        var speakerTranscript: String?
        var diarizationState: MeetingProcessingState = .processing
        var diarizationErrorMessage: String?

        do {
            try Task.checkCancellation()
            let segments: [SpeakerDiarizationSegment]
            if let override = watchDiarizerOverride {
                segments = try await override(audioURL)
            } else {
                segments = try await engine.diarize(audioURL: audioURL)
            }
            speakerTranscript = MeetingTranscriptFormatter.speakerTranscript(
                transcription: detailedTranscription,
                diarizationSegments: segments,
                meetingStart: session.startedAt ?? session.createdAt
            )
            diarizationState = .completed
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            speakerTranscript = nil
            diarizationState = .failed
            diarizationErrorMessage = error.localizedDescription
        }

        var summaryText: String?
        var summaryState: MeetingProcessingState = MuesliPreferences.meetingSummariesEnabled ? .processing : .notStarted
        var summaryBackend: String?
        var summaryModel: String?
        var summaryErrorMessage: String?
        var resolvedTitle = session.title

        if MuesliPreferences.meetingSummariesEnabled {
            try Task.checkCancellation()
            let summarySource = speakerTranscript?.isEmpty == false ? speakerTranscript! : text
            let configuration = MeetingSummaryConfiguration.current()
            do {
                let summary = try await MeetingSummaryClient.summarize(
                    transcript: summarySource,
                    meetingTitle: session.title ?? session.kind.title,
                    manualNotesToRetain: session.manualNotes,
                    configuration: configuration
                )
                summaryText = summary.notes
                summaryState = .completed
                summaryBackend = summary.backend.rawValue
                summaryModel = summary.model
                if !summary.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    resolvedTitle = summary.title
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                summaryText = MeetingSummaryClient.failureNotes(
                    transcript: summarySource,
                    meetingTitle: session.title ?? session.kind.title,
                    error: error,
                    manualNotes: session.manualNotes
                )
                summaryState = .failed
                summaryBackend = configuration.backend.rawValue
                summaryModel = configuration.model
                summaryErrorMessage = error.localizedDescription
            }
        }

        let engineID = watchSegmentTranscriberOverride == nil ? engine.identifier : "watch-test-engine"
        let transcript = Transcript(
            sessionID: session.id,
            text: text,
            engineIdentifier: engineID,
            speakerTranscript: speakerTranscript,
            summaryText: summaryText,
            diarizationState: diarizationState,
            diarizationErrorMessage: diarizationErrorMessage,
            summaryState: summaryState,
            summaryBackend: summaryBackend,
            summaryModel: summaryModel,
            summaryErrorMessage: summaryErrorMessage
        )
        return (transcript, resolvedTitle)
    }

    private func persistWatchImportFailure(
        captureID: UUID,
        manifest: WatchCaptureManifest,
        reason: String
    ) {
        if var existing = try? store.recordingSession(id: captureID) {
            existing.phase = .failed
            existing.errorMessage = reason
            existing.meetingOperationID = nil
            if existing.kind != .meeting {
                existing.protectedAudioUntilTranscriptCompletes = true
            }
            try? store.saveSession(existing)
        } else {
            let fallbackSession = RecordingSession(
                id: captureID,
                requestID: manifest.kind == .quickDictation ? captureID : nil,
                kind: manifest.kind == .meeting ? .meeting : .quickDictation,
                title: manifest.title ?? manifest.kind.defaultTitle,
                createdAt: manifest.startedAt,
                startedAt: manifest.startedAt,
                endedAt: manifest.endedAt,
                phase: .failed,
                keepsAudioRecording: manifest.kind == .meeting
                    ? MuesliPreferences.keepMeetingAudioRecordingsEnabled
                    : MuesliPreferences.keepDictationAudioRecordingsEnabled,
                source: manifest.source.rawValue,
                errorMessage: reason,
                protectedAudioUntilTranscriptCompletes: manifest.kind == .quickDictation
            )
            try? store.saveSession(fallbackSession)
        }
        refreshHistory()
        watchRuntime.importSession.fail(captureID: captureID, reason: reason)
    }

    // MARK: - Remote iPhone Mic Command Handling

    func handleWatchRemoteCommand(_ command: WatchRemoteCommand) async -> WatchRemoteCommandAck {
        switch command.action {
        case .startRecording:
            return await startRemoteWatchIPhoneCapture(command)
        case .stopRecording:
            return stopRemoteWatchIPhoneCapture(command)
        case .cancelRecording:
            return cancelRemoteWatchIPhoneCapture(command)
        }
    }

    private func startRemoteWatchIPhoneCapture(_ command: WatchRemoteCommand) async -> WatchRemoteCommandAck {
        let availability = currentWatchPhoneAvailability()

        if availability.microphoneReadiness == .microphoneUnauthorized {
            return WatchRemoteCommandAck(
                commandID: command.commandID,
                captureID: command.captureID,
                action: command.action,
                accepted: false,
                reason: .microphoneUnauthorized,
                availability: availability
            )
        }

        guard !recordingStartupInProgress,
              !isRecording,
              !hasMeetingRecordingInProgress,
              !isMeetingTranscribing,
              !voiceNoteLifecycleState.isWorkActive,
              !keyboardSessionState.isWorkflowActive,
              activeRequest == nil,
              activeWatchImportCaptureID == nil,
              retranscribingSessionIDs.isEmpty,
              !isImportingAudio,
              statusText != "Transcribing"
        else {
            return WatchRemoteCommandAck(
                commandID: command.commandID,
                captureID: command.captureID,
                action: command.action,
                accepted: false,
                reason: .phoneBusy,
                availability: availability
            )
        }

        guard !isRemovingTranscriptionModel,
              selectedTranscriptionModel.isDownloaded,
              !isSelectedModelDownloadSuppressed
        else {
            return WatchRemoteCommandAck(
                commandID: command.commandID,
                captureID: command.captureID,
                action: command.action,
                accepted: false,
                reason: .engineUnavailable,
                availability: availability
            )
        }

        let isForegroundActive = UIApplication.shared.applicationState == .active
        switch command.kind {
        case .quickDictation:
            guard isForegroundActive || isKeyboardHotMicEngineReady else {
                return WatchRemoteCommandAck(
                    commandID: command.commandID,
                    captureID: command.captureID,
                    action: command.action,
                    accepted: false,
                    reason: .backgroundUnavailable,
                    availability: availability
                )
            }
            let request = DictationRequest(
                id: command.captureID,
                sourceBundleIdentifier: "muesli.watch-remote-iphone"
            )
            let outcome = await withCheckedContinuation { continuation in
                startRecording(
                    for: request,
                    source: WatchCaptureSource.watchRemoteIPhone.rawValue,
                    sessionID: command.captureID
                ) { outcome in
                    continuation.resume(returning: outcome)
                }
            }
            switch outcome {
            case .started:
                activeRemoteWatchCaptureID = command.captureID
                activeRemoteWatchKind = .quickDictation
                publishWatchAvailabilityIfChanged(force: true)
                return WatchRemoteCommandAck(
                    commandID: command.commandID,
                    captureID: command.captureID,
                    action: command.action,
                    accepted: true,
                    reason: .started,
                    availability: currentWatchPhoneAvailability()
                )
            case .failed:
                return WatchRemoteCommandAck(
                    commandID: command.commandID,
                    captureID: command.captureID,
                    action: command.action,
                    accepted: false,
                    reason: isForegroundActive ? .engineUnavailable : .backgroundUnavailable,
                    availability: currentWatchPhoneAvailability()
                )
            }

        case .meeting:
            guard isForegroundActive else {
                return WatchRemoteCommandAck(
                    commandID: command.commandID,
                    captureID: command.captureID,
                    action: command.action,
                    accepted: false,
                    reason: .backgroundUnavailable,
                    availability: availability
                )
            }
            guard isTranscriptionModelReady,
                  let sessionID = startMeetingRecording(
                      title: command.title ?? "Untitled Meeting",
                      requiresLiveActivity: false,
                      source: WatchCaptureSource.watchRemoteIPhone.rawValue,
                      sessionID: command.captureID
                  )
            else {
                return WatchRemoteCommandAck(
                    commandID: command.commandID,
                    captureID: command.captureID,
                    action: command.action,
                    accepted: false,
                    reason: .engineUnavailable,
                    availability: currentWatchPhoneAvailability()
                )
            }
            await meetingLifecycleRunner?.startupTask?.value
            guard isMeetingRecording, activeSession?.id == sessionID else {
                return WatchRemoteCommandAck(
                    commandID: command.commandID,
                    captureID: command.captureID,
                    action: command.action,
                    accepted: false,
                    reason: .engineUnavailable,
                    availability: currentWatchPhoneAvailability()
                )
            }
            activeRemoteWatchCaptureID = sessionID
            activeRemoteWatchKind = .meeting
            publishWatchAvailabilityIfChanged(force: true)
            return WatchRemoteCommandAck(
                commandID: command.commandID,
                captureID: command.captureID,
                action: command.action,
                accepted: true,
                reason: .started,
                availability: currentWatchPhoneAvailability()
            )
        }
    }

    private func stopRemoteWatchIPhoneCapture(_ command: WatchRemoteCommand) -> WatchRemoteCommandAck {
        let isMatchingQuickDictation = isRecording
            && (activeRemoteWatchCaptureID == command.captureID || activeSession?.id == command.captureID)
            && activeRequest?.id == command.captureID
        let isMatchingMeeting = isMeetingRecording
            && (activeRemoteWatchCaptureID == command.captureID || activeSession?.id == command.captureID)

        if isMatchingQuickDictation {
            stopRecording(requestID: command.captureID)
            activeRemoteWatchCaptureID = nil
            activeRemoteWatchKind = nil
            watchRuntime.publishStandaloneStatusUpdate(
                WatchCaptureStatusUpdate(captureID: command.captureID, phase: .transcribing)
            )
            publishWatchAvailabilityIfChanged(force: true)
            return WatchRemoteCommandAck(
                commandID: command.commandID,
                captureID: command.captureID,
                action: command.action,
                accepted: true,
                reason: .stopped,
                availability: currentWatchPhoneAvailability()
            )
        }

        if isMatchingMeeting, stopCurrentMeetingRecording() {
            activeRemoteWatchCaptureID = nil
            activeRemoteWatchKind = nil
            watchRuntime.publishStandaloneStatusUpdate(
                WatchCaptureStatusUpdate(captureID: command.captureID, phase: .transcribing)
            )
            publishWatchAvailabilityIfChanged(force: true)
            return WatchRemoteCommandAck(
                commandID: command.commandID,
                captureID: command.captureID,
                action: command.action,
                accepted: true,
                reason: .stopped,
                availability: currentWatchPhoneAvailability()
            )
        }

        return WatchRemoteCommandAck(
            commandID: command.commandID,
            captureID: command.captureID,
            action: command.action,
            accepted: false,
            reason: .captureNotFound,
            availability: currentWatchPhoneAvailability()
        )
    }

    private func cancelRemoteWatchIPhoneCapture(_ command: WatchRemoteCommand) -> WatchRemoteCommandAck {
        let isMatchingQuickDictation = isRecording
            && (activeRemoteWatchCaptureID == command.captureID || activeSession?.id == command.captureID)
            && activeRequest?.id == command.captureID
        let isMatchingMeeting = isMeetingRecording
            && (activeRemoteWatchCaptureID == command.captureID || activeSession?.id == command.captureID)

        if isMatchingQuickDictation {
            cancelRecording(requestID: command.captureID)
            activeRemoteWatchCaptureID = nil
            activeRemoteWatchKind = nil
            publishWatchAvailabilityIfChanged(force: true)
            return WatchRemoteCommandAck(
                commandID: command.commandID,
                captureID: command.captureID,
                action: command.action,
                accepted: true,
                reason: .cancelled,
                availability: currentWatchPhoneAvailability()
            )
        }

        if isMatchingMeeting {
            cancelCurrentMeetingRecording()
            activeRemoteWatchCaptureID = nil
            activeRemoteWatchKind = nil
            publishWatchAvailabilityIfChanged(force: true)
            return WatchRemoteCommandAck(
                commandID: command.commandID,
                captureID: command.captureID,
                action: command.action,
                accepted: true,
                reason: .cancelled,
                availability: currentWatchPhoneAvailability()
            )
        }

        return WatchRemoteCommandAck(
            commandID: command.commandID,
            captureID: command.captureID,
            action: command.action,
            accepted: false,
            reason: .captureNotFound,
            availability: currentWatchPhoneAvailability()
        )
    }

    // MARK: - Terminal Session Notification to Watch

    /// Pushes updated terminal results back to the Watch whenever a Watch-originated
    /// capture finishes (including remote iPhone Mic captures and iPhone-side retries).
    func notifyWatchOfSessionTerminalState(session: RecordingSession, text: String) {
        guard SyncOrigin.isWatchSource(session.source),
              session.phase == .completed || session.phase == .failed
        else { return }

        let source: WatchCaptureSource = session.isWatchRemoteIPhone ? .watchRemoteIPhone : .watch
        let kind: WatchCaptureKind = session.kind == .meeting ? .meeting : .quickDictation
        let durationSeconds: Double
        if let startedAt = session.startedAt, let endedAt = session.endedAt {
            durationSeconds = max(endedAt.timeIntervalSince(startedAt), 0)
        } else {
            durationSeconds = 0
        }
        let trimmedTitle = session.title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let resolvedTitle = trimmedTitle.isEmpty ? kind.defaultTitle : trimmedTitle
        let summary = WatchResultSummary(
            captureID: session.id,
            kind: kind,
            source: source,
            terminalState: session.phase == .completed ? .completed : .failed,
            resolvedTitle: resolvedTitle,
            durationSeconds: durationSeconds,
            wordCount: Self.watchWordCount(text),
            transcriptPreview: kind == .quickDictation ? text : "",
            failureReason: session.phase == .failed ? session.errorMessage : nil,
            updatedAt: .now
        )

        if let existingJob = watchRuntime.job(captureID: session.id) {
            if existingJob.state == .failed && session.phase == .completed {
                watchRuntime.importSession.retryTranscription(captureID: session.id)
                watchRuntime.importSession.markTranscriptionStarted(captureID: session.id)
                watchRuntime.importSession.finishTranscription(summary)
                return
            }
            if !existingJob.state.isTerminal {
                watchRuntime.importSession.finishTranscription(summary)
                return
            }
        }
        watchRuntime.publishStandaloneResultSummary(summary)
    }

    private static func watchWordCount(_ text: String) -> Int {
        text.split(whereSeparator: \.isWhitespace).count
    }

    /// Reuses the existing armed standby mic session for non-keyboard callers (such as
    /// background `watch-remote-iphone` captures) so `keyboardMicActivity` and
    /// `keyboardSessionState` are not rotated or switched into keyboard handoff mode.
    static func resolvePersistentMicSessionID(
        usesPersistentKeyboardSession: Bool,
        deliversToKeyboard: Bool,
        existingMicSessionID: UUID?,
        beginNew: () -> UUID
    ) -> UUID? {
        guard usesPersistentKeyboardSession else { return nil }
        if !deliversToKeyboard, let existingMicSessionID {
            return existingMicSessionID
        }
        return beginNew()
    }

    /// Runs voice-note cleanup for Watch imports without leaving `statusText` stuck on
    /// `"Cleaning up"` after cleanup finishes. Skips Metal/MLX cleanup when backgrounded
    /// so iOS background GPU denial never aborts an otherwise-complete Watch transcription.
    func cleanUpWatchVoiceNoteTranscript(
        _ text: String,
        cleaner: ((String) async -> String)? = nil
    ) async -> String {
        guard isAppForegroundActiveForWatchImport else { return text }
        let priorStatusText = statusText
        defer {
            if statusText == "Cleaning up" {
                statusText = priorStatusText
            }
        }
        if let cleaner {
            return await cleaner(text)
        }
        return await cleanUpTranscript(text, fromKeyboard: false)
    }
}
