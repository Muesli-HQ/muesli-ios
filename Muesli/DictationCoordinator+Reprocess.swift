import Foundation
import UIKit

enum ReprocessError: Error, LocalizedError, Equatable {
    case audioUnavailable
    case emptyTranscript

    var errorDescription: String? {
        switch self {
        case .audioUnavailable:
            "The saved audio file is no longer available on this \(DeviceKind.name)."
        case .emptyTranscript:
            "No speech was detected in the saved recording. The existing transcript was kept."
        }
    }
}

extension DictationCoordinator {
    // MARK: - Meeting Title & Summary Helpers

    nonisolated static func isDefaultMeetingTitle(_ title: String?) -> Bool {
        let trimmed = title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !trimmed.isEmpty else { return true }
        let normalized = trimmed.lowercased()
        return normalized == "meeting"
            || normalized == "untitled meeting"
            || normalized == RecordingSessionKind.meeting.title.lowercased()
    }

    nonisolated static func hasValidMeetingSummary(_ transcript: Transcript?) -> Bool {
        guard let transcript,
              let text = transcript.summaryText?.trimmingCharacters(in: .whitespacesAndNewlines),
              !text.isEmpty
        else { return false }
        if transcript.summaryState == .failed && text.hasPrefix("## Summary failed") {
            return false
        }
        return true
    }

    private static func preferredSummarySource(for transcript: Transcript) -> String {
        if let speaker = transcript.speakerTranscript?.trimmingCharacters(in: .whitespacesAndNewlines),
           !speaker.isEmpty
        {
            return speaker
        }
        return transcript.text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func clearReprocessError(for sessionID: UUID) {
        reprocessErrorBySessionID[sessionID] = nil
    }

    // MARK: - Meeting Re-summarize / Generate Summary

    func isResummarizingMeeting(_ sessionID: UUID) -> Bool {
        resummarizingMeetingIDs.contains(sessionID)
    }

    func canResummarizeMeeting(_ session: RecordingSession) -> Bool {
        guard session.kind == .meeting,
              session.phase == .completed,
              !resummarizingMeetingIDs.contains(session.id),
              !retranscribingSessionIDs.contains(session.id),
              let transcript = transcript(for: session)
        else { return false }
        return !Self.preferredSummarySource(for: transcript).isEmpty
    }

    func resummarizeMeeting(sessionID: UUID) {
        guard !resummarizingMeetingIDs.contains(sessionID),
              !retranscribingSessionIDs.contains(sessionID),
              let session = try? store.activeRecordingSession(id: sessionID),
              session.kind == .meeting,
              session.phase == .completed,
              let existingTranscript = try? store.transcript(for: sessionID)
        else { return }

        let summarySource = Self.preferredSummarySource(for: existingTranscript)
        guard !summarySource.isEmpty else { return }

        reprocessErrorBySessionID[sessionID] = nil
        resummarizingMeetingIDs.insert(sessionID)
        let configuration = MeetingSummaryConfiguration.current()
        let promptTitle = Self.isDefaultMeetingTitle(session.title)
            ? session.kind.title
            : (session.title ?? session.kind.title)
        let manualNotes = session.manualNotes
        let bgTaskID = Self.beginDetachedBackgroundTask(name: "MuesliMeetingResummarize")

        resummarizeTasks[sessionID] = Task { @MainActor [weak self] in
            guard let self else {
                Self.endDetachedBackgroundTask(bgTaskID)
                return
            }
            defer {
                self.resummarizingMeetingIDs.remove(sessionID)
                self.resummarizeTasks[sessionID] = nil
                Self.endDetachedBackgroundTask(bgTaskID)
            }

            do {
                let summary: MeetingSummaryResult
                if let override = self.meetingSummarizerOverride {
                    summary = try await override(summarySource, promptTitle, manualNotes, configuration)
                } else {
                    summary = try await MeetingSummaryClient.summarize(
                        transcript: summarySource,
                        meetingTitle: promptTitle,
                        manualNotesToRetain: manualNotes,
                        configuration: configuration
                    )
                }
                try Task.checkCancellation()

                guard var latestSession = try? self.store.activeRecordingSession(id: sessionID),
                      let latestTranscript = try? self.store.transcript(for: sessionID),
                      Self.preferredSummarySource(for: latestTranscript) == summarySource
                else { return }

                let updatedTranscript = Transcript(
                    id: latestTranscript.id,
                    sessionID: latestTranscript.sessionID,
                    text: latestTranscript.text,
                    createdAt: latestTranscript.createdAt,
                    engineIdentifier: latestTranscript.engineIdentifier,
                    speakerTranscript: latestTranscript.speakerTranscript,
                    summaryText: summary.notes,
                    diarizationState: latestTranscript.diarizationState,
                    diarizationErrorMessage: latestTranscript.diarizationErrorMessage,
                    summaryState: .completed,
                    summaryBackend: summary.backend.rawValue,
                    summaryModel: summary.model,
                    summaryErrorMessage: nil
                )
                try self.store.saveTranscript(updatedTranscript)
                self.cacheTranscript(updatedTranscript)

                let candidateTitle = summary.title.trimmingCharacters(in: .whitespacesAndNewlines)
                if Self.isDefaultMeetingTitle(latestSession.title), !candidateTitle.isEmpty {
                    latestSession.title = candidateTitle
                }
                latestSession.transcriptID = updatedTranscript.id
                try self.store.saveSession(latestSession)
                self.refreshHistory()
                self.scheduleICloudSyncAfterLocalChange(reason: "meeting_resummarized")
                AppTelemetry.signal("meeting_resummarized", parameters: [
                    "backend": summary.backend.rawValue,
                    "model": SummaryModelPreset.telemetryIdentifier(
                        for: summary.model,
                        backend: summary.backend
                    ),
                ])
            } catch is CancellationError {
                return
            } catch {
                guard let latestTranscript = try? self.store.transcript(for: sessionID),
                      Self.preferredSummarySource(for: latestTranscript) == summarySource
                else { return }
                let preservedSummaryText: String? = Self.hasValidMeetingSummary(latestTranscript)
                    ? latestTranscript.summaryText
                    : nil
                let failedTranscript = Transcript(
                    id: latestTranscript.id,
                    sessionID: latestTranscript.sessionID,
                    text: latestTranscript.text,
                    createdAt: latestTranscript.createdAt,
                    engineIdentifier: latestTranscript.engineIdentifier,
                    speakerTranscript: latestTranscript.speakerTranscript,
                    summaryText: preservedSummaryText,
                    diarizationState: latestTranscript.diarizationState,
                    diarizationErrorMessage: latestTranscript.diarizationErrorMessage,
                    summaryState: .failed,
                    summaryBackend: configuration.backend.rawValue,
                    summaryModel: configuration.model,
                    summaryErrorMessage: error.localizedDescription
                )
                try? self.store.saveTranscript(failedTranscript)
                self.cacheTranscript(failedTranscript)
                self.refreshHistory()
                AppTelemetry.failure(
                    "meeting_resummarize_failed",
                    domain: .summary,
                    stage: "resummarize",
                    error: error,
                    parameters: [
                        "backend": configuration.backend.rawValue,
                        "model": SummaryModelPreset.telemetryIdentifier(
                            for: configuration.model,
                            backend: configuration.backend
                        ),
                    ]
                )
            }
        }
    }

    // MARK: - Retained-Audio Retranscription

    func isRetranscribing(sessionID: UUID) -> Bool {
        retranscribingSessionIDs.contains(sessionID)
    }

    func hasRetainedAudioForRetranscription(_ session: RecordingSession) -> Bool {
        guard session.keepsAudioRecording, !session.startedAsNotepad else { return false }
        return audioFileURL(for: session) != nil
    }

    private var isEngineIdleForRetranscription: Bool {
        (isTranscriptionModelReady || retranscriptionOverride != nil)
            && !isRecording
            && !hasMeetingRecordingInProgress
            && !isMeetingTranscribing
            && !voiceNoteLifecycleState.isWorkActive
            && !hasPendingNotepadTranscriptions
            && activeRequest == nil
            && activeWatchImportCaptureID == nil
            && !isImportingAudio
            && statusText != "Transcribing"
            && !recordingStartupInProgress
            && !isRemovingTranscriptionModel
            && retranscribingSessionIDs.isEmpty
    }

    func canRetranscribeMeeting(_ session: RecordingSession) -> Bool {
        guard session.kind == .meeting,
              session.phase == .completed || session.phase == .failed,
              hasRetainedAudioForRetranscription(session),
              !resummarizingMeetingIDs.contains(session.id)
        else { return false }
        return isEngineIdleForRetranscription
    }

    func canRetranscribeVoiceNote(_ session: RecordingSession) -> Bool {
        guard session.kind != .meeting,
              session.phase == .completed,
              hasRetainedAudioForRetranscription(session)
        else { return false }
        return isEngineIdleForRetranscription
    }

    func retranscribeMeeting(sessionID: UUID) {
        guard let initialSession = try? store.activeRecordingSession(id: sessionID),
              canRetranscribeMeeting(initialSession),
              let audioURL = audioFileURL(for: initialSession)
        else { return }

        reprocessErrorBySessionID[sessionID] = nil
        retranscribingSessionIDs.insert(sessionID)
        publishWatchAvailabilityIfChanged()
        let backgroundTaskID = beginTranscriptionBackgroundTask()

        retranscriptionTasks[sessionID] = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                self.endTranscriptionBackgroundTask(matching: backgroundTaskID)
                self.retranscribingSessionIDs.remove(sessionID)
                self.retranscriptionTasks[sessionID] = nil
                self.publishKeyboardModelCatalog()
                self.publishWatchAvailabilityIfChanged()
                self.drainWatchImportQueueIfIdle()
            }

            do {
                guard FileManager.default.fileExists(atPath: audioURL.path) else {
                    throw ReprocessError.audioUnavailable
                }
                let detailed = try await self.transcribeRetainedAudio(audioURL: audioURL)
                let usedEngineID = self.retranscriptionOverride == nil ? self.engine.identifier : "retranscribe-test-engine"
                let text = self.postProcessTranscript(detailed.text)
                guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    throw ReprocessError.emptyTranscript
                }
                try Task.checkCancellation()

                let detailedProcessed = DetailedTranscriptionResult(
                    text: text,
                    duration: detailed.duration,
                    tokens: detailed.tokens
                )

                var speakerTranscript: String?
                var diarizationState: MeetingProcessingState = .processing
                var diarizationErrorMessage: String?
                do {
                    let segments: [SpeakerDiarizationSegment]
                    if let override = self.retranscriptionDiarizerOverride {
                        segments = try await override(audioURL)
                    } else {
                        segments = try await self.engine.diarize(audioURL: audioURL)
                    }
                    try Task.checkCancellation()
                    speakerTranscript = MeetingTranscriptFormatter.speakerTranscript(
                        transcription: detailedProcessed,
                        diarizationSegments: segments,
                        meetingStart: initialSession.startedAt ?? initialSession.createdAt
                    )
                    diarizationState = .completed
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    speakerTranscript = nil
                    diarizationState = .failed
                    diarizationErrorMessage = error.localizedDescription
                }

                guard let preSummarySession = try? self.store.activeRecordingSession(id: sessionID) else {
                    return
                }
                let previousTranscript = try? self.store.transcript(for: sessionID)

                var summaryText = previousTranscript?.summaryText
                var summaryState = previousTranscript?.summaryState ?? .notStarted
                var summaryBackend = previousTranscript?.summaryBackend
                var summaryModel = previousTranscript?.summaryModel
                var summaryErrorMessage = previousTranscript?.summaryErrorMessage
                var candidateSummaryTitle: String?

                if MuesliPreferences.meetingSummariesEnabled {
                    try Task.checkCancellation()
                    let summarySource = speakerTranscript?.isEmpty == false ? speakerTranscript! : text
                    let configuration = MeetingSummaryConfiguration.current()
                    let promptTitle = Self.isDefaultMeetingTitle(preSummarySession.title)
                        ? preSummarySession.kind.title
                        : (preSummarySession.title ?? preSummarySession.kind.title)
                    do {
                        let summary: MeetingSummaryResult
                        if let override = self.meetingSummarizerOverride {
                            summary = try await override(
                                summarySource,
                                promptTitle,
                                preSummarySession.manualNotes,
                                configuration
                            )
                        } else {
                            summary = try await MeetingSummaryClient.summarize(
                                transcript: summarySource,
                                meetingTitle: promptTitle,
                                manualNotesToRetain: preSummarySession.manualNotes,
                                configuration: configuration
                            )
                        }
                        try Task.checkCancellation()
                        summaryText = summary.notes
                        summaryState = .completed
                        summaryBackend = summary.backend.rawValue
                        summaryModel = summary.model
                        summaryErrorMessage = nil
                        let trimmedTitle = summary.title.trimmingCharacters(in: .whitespacesAndNewlines)
                        if !trimmedTitle.isEmpty {
                            candidateSummaryTitle = trimmedTitle
                        }
                    } catch is CancellationError {
                        throw CancellationError()
                    } catch {
                        summaryText = Self.hasValidMeetingSummary(previousTranscript)
                            ? previousTranscript?.summaryText
                            : nil
                        summaryState = .failed
                        summaryBackend = configuration.backend.rawValue
                        summaryModel = configuration.model
                        summaryErrorMessage = error.localizedDescription
                    }
                }

                // Reload after all awaits so any concurrent user edits to title,
                // manualNotes, or cloudRecordName are strictly preserved.
                guard var freshSession = try? self.store.activeRecordingSession(id: sessionID) else {
                    return
                }
                let latestTranscript = try? self.store.transcript(for: sessionID)
                let updatedTranscript = Transcript(
                    id: latestTranscript?.id ?? previousTranscript?.id ?? UUID(),
                    sessionID: sessionID,
                    text: text,
                    createdAt: latestTranscript?.createdAt ?? previousTranscript?.createdAt ?? freshSession.createdAt,
                    engineIdentifier: usedEngineID,
                    speakerTranscript: speakerTranscript,
                    summaryText: summaryText,
                    diarizationState: diarizationState,
                    diarizationErrorMessage: diarizationErrorMessage,
                    summaryState: summaryState,
                    summaryBackend: summaryBackend,
                    summaryModel: summaryModel,
                    summaryErrorMessage: summaryErrorMessage
                )
                try self.store.saveTranscript(updatedTranscript)
                self.cacheTranscript(updatedTranscript)

                freshSession.phase = .completed
                if Self.isDefaultMeetingTitle(freshSession.title), let candidateSummaryTitle {
                    freshSession.title = candidateSummaryTitle
                }
                freshSession.transcriptID = updatedTranscript.id
                freshSession.engineIdentifier = usedEngineID
                freshSession.errorMessage = nil
                freshSession.meetingOperationID = nil
                // Retained audio is strictly preserved on retranscription.
                freshSession.keepsAudioRecording = true
                freshSession.audioFileName = initialSession.audioFileName
                try self.store.saveSession(freshSession)

                self.notifyWatchOfSessionTerminalState(session: freshSession, text: text)
                self.scheduleICloudSyncAfterLocalChange(reason: "meeting_retranscribed")
                self.refreshHistory()
                AppTelemetry.signal("meeting_retranscribed", parameters: ["engine": usedEngineID])
            } catch is CancellationError {
                return
            } catch {
                self.reprocessErrorBySessionID[sessionID] = error.localizedDescription
                self.refreshHistory()
                AppTelemetry.failure(
                    "meeting_retranscribe_failed",
                    domain: .transcription,
                    stage: "retranscribe",
                    error: error
                )
            }
        }
    }

    func retranscribeVoiceNote(sessionID: UUID) {
        guard let initialSession = try? store.activeRecordingSession(id: sessionID),
              canRetranscribeVoiceNote(initialSession),
              let audioURL = audioFileURL(for: initialSession)
        else { return }

        reprocessErrorBySessionID[sessionID] = nil
        retranscribingSessionIDs.insert(sessionID)
        publishWatchAvailabilityIfChanged()
        let backgroundTaskID = beginTranscriptionBackgroundTask()

        retranscriptionTasks[sessionID] = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                self.endTranscriptionBackgroundTask(matching: backgroundTaskID)
                self.retranscribingSessionIDs.remove(sessionID)
                self.retranscriptionTasks[sessionID] = nil
                self.publishKeyboardModelCatalog()
                self.publishWatchAvailabilityIfChanged()
                self.drainWatchImportQueueIfIdle()
            }

            do {
                guard FileManager.default.fileExists(atPath: audioURL.path) else {
                    throw ReprocessError.audioUnavailable
                }
                let detailed = try await self.transcribeRetainedAudio(audioURL: audioURL)
                let usedEngineID = self.retranscriptionOverride == nil ? self.engine.identifier : "retranscribe-test-engine"
                let postProcessed = self.postProcessTranscript(detailed.text)
                guard !postProcessed.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    throw ReprocessError.emptyTranscript
                }
                let cleaned = await self.cleanUpWatchVoiceNoteTranscript(postProcessed)
                try Task.checkCancellation()

                guard var latestSession = try? self.store.activeRecordingSession(id: sessionID) else {
                    return
                }
                let existingTranscript = try? self.store.transcript(for: sessionID)

                let updatedTranscript = Transcript(
                    id: existingTranscript?.id ?? UUID(),
                    sessionID: sessionID,
                    text: cleaned,
                    createdAt: existingTranscript?.createdAt ?? latestSession.createdAt,
                    engineIdentifier: usedEngineID
                )
                try self.store.saveTranscript(updatedTranscript)
                self.cacheTranscript(updatedTranscript)

                latestSession.phase = .completed
                latestSession.transcriptID = updatedTranscript.id
                latestSession.engineIdentifier = usedEngineID
                latestSession.errorMessage = nil
                latestSession.protectedAudioUntilTranscriptCompletes = false
                // Retained audio is strictly preserved on retranscription.
                latestSession.keepsAudioRecording = true
                latestSession.audioFileName = initialSession.audioFileName
                try self.store.saveSession(latestSession)

                let requestID = latestSession.requestID ?? latestSession.id
                let existingResult = (try? self.store.completedResult(for: requestID))
                    ?? (try? self.store.result(for: requestID))
                    ?? self.dictationHistory.first(where: { $0.sessionID == sessionID })
                let updatedResult = DictationResult(
                    id: existingResult?.id ?? UUID(),
                    requestID: existingResult?.requestID ?? requestID,
                    sessionID: sessionID,
                    text: cleaned,
                    createdAt: existingResult?.createdAt ?? latestSession.createdAt,
                    engineIdentifier: usedEngineID,
                    source: latestSession.source ?? existingResult?.source
                )
                try self.store.updateHistoryResult(updatedResult)

                self.notifyWatchOfSessionTerminalState(session: latestSession, text: cleaned)
                self.scheduleICloudSyncAfterLocalChange(reason: "voice_note_retranscribed")
                self.refreshHistory()
                AppTelemetry.signal("voice_note_retranscribed", parameters: ["engine": usedEngineID])
            } catch is CancellationError {
                return
            } catch {
                self.reprocessErrorBySessionID[sessionID] = error.localizedDescription
                self.refreshHistory()
                AppTelemetry.failure(
                    "voice_note_retranscribe_failed",
                    domain: .transcription,
                    stage: "retranscribe",
                    error: error
                )
            }
        }
    }

    // MARK: - Private Helpers

    private func transcribeRetainedAudio(audioURL: URL) async throws -> DetailedTranscriptionResult {
        if let override = retranscriptionOverride {
            return try await override(audioURL)
        }
        await engine.selectModel(selectedTranscriptionModel)
        let (wavURL, decodedDuration) = try await AudioFileImporter.convert(sourceURL: audioURL)
        defer { try? FileManager.default.removeItem(at: wavURL) }
        try Task.checkCancellation()
        let result = try await engine.transcribeDetailed(audioURL: wavURL)
        return DetailedTranscriptionResult(
            text: result.text,
            duration: max(decodedDuration, result.duration),
            tokens: result.tokens
        )
    }

    static func beginDetachedBackgroundTask(name: String) -> UIBackgroundTaskIdentifier {
        final class TokenBox: @unchecked Sendable {
            var id: UIBackgroundTaskIdentifier = .invalid
        }
        let box = TokenBox()
        box.id = UIApplication.shared.beginBackgroundTask(withName: name) {
            let expired = box.id
            box.id = .invalid
            if expired != .invalid {
                UIApplication.shared.endBackgroundTask(expired)
            }
        }
        return box.id
    }

    static func endDetachedBackgroundTask(_ identifier: UIBackgroundTaskIdentifier) {
        guard identifier != .invalid else { return }
        UIApplication.shared.endBackgroundTask(identifier)
    }
}
