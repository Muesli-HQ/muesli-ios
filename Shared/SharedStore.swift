import Foundation
import SQLite3

enum SharedStoreError: Error, LocalizedError {
    case appGroupUnavailable(String)
    case requestInProgress

    var errorDescription: String? {
        switch self {
        case .requestInProgress:
            "Muesli is already handling another dictation."
        case .appGroupUnavailable(let identifier):
            "App Group container is unavailable for \(identifier)."
        }
    }
}

struct SharedStoreHistorySnapshot: Sendable, Equatable {
    let deletedResultSessionIDs: Set<UUID>
    let history: [DictationResult]
    let sessions: [RecordingSession]
    let transcripts: [Transcript]
}

struct SharedStore: Sendable {
    private let appGroupIdentifier: String
    private let overrideContainerURL: URL?
    private let eventPoster: any CrossProcessEventPosting
    private let encoder: JSONEncoder
    private let decoder: JSONDecoder

    init(
        appGroupIdentifier: String = MuesliAppConstants.appGroupIdentifier,
        containerURL: URL? = nil,
        eventPoster: any CrossProcessEventPosting = DarwinCrossProcessEventBus.shared
    ) {
        self.appGroupIdentifier = appGroupIdentifier
        self.overrideContainerURL = containerURL
        self.eventPoster = eventPoster
        self.encoder = JSONEncoder()
        self.decoder = JSONDecoder()
    }

    /// Atomically acquires the existing handoff and pending-request slot.
    /// Re-adopting the current request is idempotent; competing starts fail.
    func claimRequest(_ request: DictationRequest) throws {
        try database().claimRequest(request)
    }

    /// Resumes only the current owner, pinning it before any async recovery work.
    func claimRecovery(_ request: DictationRequest) throws {
        try database().claimRecovery(request)
    }

    func clearPendingCommand(ifMatching command: DictationCommand) throws {
        try database().clearPendingCommand(ifMatching: command)
    }

    func pendingRequest() throws -> DictationRequest? {
        try database().value(DictationRequest.self, key: .pendingRequest)
    }

    func clearPendingRequest(matching requestID: UUID) throws {
        try database().clearPendingRequest(matching: requestID)
    }

    func saveCommand(_ command: DictationCommand) throws {
        try database().saveCommand(command)
        eventPoster.post(.commandChanged)
    }

    func pendingCommand() throws -> DictationCommand? {
        try database().value(DictationCommand.self, key: .pendingCommand)
    }

    func clearPendingCommand(matching requestID: UUID? = nil) throws {
        if let requestID {
            try database().clearPendingCommand(matching: requestID)
        } else {
            try database().clearValue(key: .pendingCommand)
        }
    }

    func saveKeyboardHandoffState(_ state: KeyboardHandoffState) throws {
        try database().saveKeyboardHandoffState(state)
        eventPoster.post(.handoffStatusChanged)
    }

    func keyboardHandoffState() throws -> KeyboardHandoffState {
        try database().value(KeyboardHandoffState.self, key: .keyboardHandoffState) ?? .idle
    }

    func clearKeyboardHandoffState() throws {
        try database().clearValue(key: .keyboardHandoffState)
        eventPoster.post(.handoffStatusChanged)
    }

    func saveStatus(_ status: DictationStatus) throws {
        try database().saveValue(status, key: .dictationStatus)
        eventPoster.post(.ownershipChanged)
    }

    func status() throws -> DictationStatus {
        try database().value(DictationStatus.self, key: .dictationStatus) ?? .idle
    }

    func saveResult(_ result: DictationResult) throws {
        try database().saveResult(result)
        eventPoster.post(.resultChanged)
    }

    /// Records a transcript produced inside the keyboard (in-keyboard
    /// dictation) in history only. It deliberately writes no dictation status,
    /// result pickup, or keyboard delivery: the keyboard already inserted the
    /// text, and the app's capture state machine never owned this request.
    func saveKeyboardInlineResult(_ result: DictationResult) throws {
        try database().saveHistoryOnlyResult(result)
        eventPoster.post(.resultChanged)
    }

    /// Updates an existing history entry in place (marking it dirty for iCloud sync)
    /// without overwriting keyboard dictation pickup or dictation handoff status.
    func updateHistoryResult(_ result: DictationResult) throws {
        try database().saveHistoryOnlyResult(result)
        eventPoster.post(.resultChanged)
    }

    func pendingKeyboardDeliveries() throws -> [DictationResult] {
        try database().pendingKeyboardDeliveries()
    }

    func acknowledgeKeyboardDelivery(for requestID: UUID) throws {
        try database().acknowledgeKeyboardDelivery(for: requestID)
        eventPoster.post(.handoffStatusChanged)
    }

    func result(for requestID: UUID) throws -> DictationResult? {
        try database().result(for: requestID)
    }

    /// Durable completion survives consumption of the one-shot Shortcut pickup.
    func completedResult(for requestID: UUID) throws -> DictationResult? {
        try database().completedResult(for: requestID)
    }

    /// True if `result_history` already has any row (live or soft-deleted tombstone)
    /// for `requestID` or `sessionID`. Used by Watch crash recovery so a crash between
    /// `saveSession` and `saveResult` backfills the missing history row without ever
    /// resurrecting a note the user deleted.
    func hasAnyResultHistoryRow(requestID: UUID, sessionID: UUID) throws -> Bool {
        try database().hasAnyResultHistoryRow(requestID: requestID, sessionID: sessionID)
    }

    func resultsHistory() throws -> [DictationResult] {
        try database().resultsHistory()
    }

    /// The newest dictations, without decoding the whole history (the keyboard has little memory).
    func recentResults(limit: Int) throws -> [DictationResult] {
        try database().recentResults(limit: limit)
    }

    /// Reads every persisted input to the voice-note presentation from one
    /// SQLite snapshot so the UI never observes a result page paired with an
    /// older session or transcript inventory.
    func historySnapshot() throws -> SharedStoreHistorySnapshot {
        try database().historySnapshot()
    }

    func deleteResult(_ result: DictationResult) throws {
        try database().deleteResult(id: result.id, requestID: result.requestID)
        eventPoster.post(.resultChanged)
    }

    func clearResult(for requestID: UUID) throws {
        try database().clearResult(for: requestID)
        eventPoster.post(.resultChanged)
    }

    func saveKeyboardExtensionStatus(_ status: KeyboardExtensionStatus) throws {
        try database().saveValue(status, key: .keyboardExtensionStatus)
    }

    func keyboardExtensionStatus() throws -> KeyboardExtensionStatus? {
        try database().value(KeyboardExtensionStatus.self, key: .keyboardExtensionStatus)
    }

    func saveKeyboardRuntimeStatus(_ status: KeyboardRuntimeStatus) throws {
        try database().saveValue(status, key: .keyboardRuntimeStatus)
        eventPoster.post(.runtimeStatusChanged)
    }

    func keyboardRuntimeStatus() throws -> KeyboardRuntimeStatus? {
        try database().value(KeyboardRuntimeStatus.self, key: .keyboardRuntimeStatus)
    }

    func clearKeyboardRuntimeStatus() throws {
        try database().clearValue(key: .keyboardRuntimeStatus)
        eventPoster.post(.runtimeStatusChanged)
    }

    func saveKeyboardLiveTranscript(_ transcript: KeyboardLiveTranscript) throws {
        try database().saveValue(transcript, key: .keyboardLiveTranscript)
        eventPoster.post(.liveTranscriptChanged)
    }

    func keyboardLiveTranscript() throws -> KeyboardLiveTranscript? {
        try database().value(KeyboardLiveTranscript.self, key: .keyboardLiveTranscript)
    }

    func clearKeyboardLiveTranscript() throws {
        try database().clearValue(key: .keyboardLiveTranscript)
        eventPoster.post(.liveTranscriptChanged)
    }

    func saveKeyboardModelCatalog(_ catalog: KeyboardTranscriptionModelCatalog) throws {
        try database().saveValue(catalog, key: .keyboardModelCatalog)
        eventPoster.post(.modelCatalogChanged)
    }

    func keyboardModelCatalog() throws -> KeyboardTranscriptionModelCatalog? {
        try database().value(KeyboardTranscriptionModelCatalog.self, key: .keyboardModelCatalog)
    }

    func saveKeyboardModelSelectionRequest(
        _ request: KeyboardTranscriptionModelSelectionRequest
    ) throws {
        try database().saveValue(request, key: .keyboardModelSelectionRequest)
        eventPoster.post(.modelSelectionRequested)
    }

    func keyboardModelSelectionRequest() throws -> KeyboardTranscriptionModelSelectionRequest? {
        try database().value(
            KeyboardTranscriptionModelSelectionRequest.self,
            key: .keyboardModelSelectionRequest
        )
    }

    func clearKeyboardModelSelectionRequest() throws {
        try database().clearValue(key: .keyboardModelSelectionRequest)
    }

    /// Clears the request only while it is still `id`, so a newer pick the
    /// keyboard saved in the meantime survives. Returns whether it cleared.
    @discardableResult
    func clearKeyboardModelSelectionRequest(id: UUID) throws -> Bool {
        try database().clearKeyboardModelSelectionRequest(matching: id)
    }

    func saveSession(_ session: RecordingSession) throws {
        try database().saveSession(session)
    }

    @discardableResult
    func saveMeetingDraftTranscript(
        _ transcript: Transcript,
        expectedOperationID: UUID
    ) throws -> Bool {
        try database().saveMeetingDraftTranscript(
            transcript,
            expectedOperationID: expectedOperationID
        )
    }

    @discardableResult
    func transitionMeetingSession(
        id: UUID,
        expectedPhases: Set<RecordingSessionPhase>,
        expectedOperationID: UUID? = nil,
        update: (inout RecordingSession) -> Void
    ) throws -> RecordingSession? {
        let session = try database().transitionMeetingSession(
            id: id,
            expectedPhases: expectedPhases,
            expectedOperationID: expectedOperationID,
            update: update
        )
        if session != nil {
            eventPoster.post(.ownershipChanged)
        }
        return session
    }

    @discardableResult
    func completeMeetingSession(
        _ completedSession: RecordingSession,
        transcript: Transcript,
        expectedPhase: RecordingSessionPhase = .transcribing,
        expectedOperationID: UUID
    ) throws -> Bool {
        let didComplete = try database().completeMeetingSession(
            completedSession,
            transcript: transcript,
            expectedPhase: expectedPhase,
            expectedOperationID: expectedOperationID
        )
        if didComplete {
            eventPoster.post(.ownershipChanged)
        }
        return didComplete
    }

    func recordingSessions() throws -> [RecordingSession] {
        try database().recordingSessions()
    }

    func recordingSession(id: UUID) throws -> RecordingSession? {
        try database().recordingSession(id: id)
    }

    func activeRecordingSession(id: UUID) throws -> RecordingSession? {
        try database().activeRecordingSession(id: id)
    }

    func recordingSession(requestID: UUID) throws -> RecordingSession? {
        try database().recordingSession(requestID: requestID)
    }

    func deleteRecordingSession(id: UUID) throws {
        try database().deleteRecordingSession(id: id)
        eventPoster.post(.ownershipChanged)
    }

    @discardableResult
    func updateMeetingManualNotes(sessionID: UUID, manualNotes: String) throws -> Bool {
        try database().updateMeetingManualNotes(sessionID: sessionID, manualNotes: manualNotes)
    }

    func saveTranscript(_ transcript: Transcript) throws {
        try database().saveTranscript(transcript)
    }

    func transcripts() throws -> [Transcript] {
        try database().transcripts()
    }

    func transcript(for sessionID: UUID) throws -> Transcript? {
        try database().transcript(for: sessionID)
    }

    func deleteTranscript(for sessionID: UUID) throws {
        try database().deleteTranscript(for: sessionID)
    }

    func customWords() throws -> [CustomWord] {
        try database().customWords()
    }

    func saveCustomWords(_ customWords: [CustomWord]) throws {
        try database().saveCustomWords(customWords)
    }

    func addCustomWord(_ customWord: CustomWord) throws {
        try database().addCustomWord(customWord)
    }

    func updateCustomWord(_ customWord: CustomWord) throws {
        try database().updateCustomWord(customWord)
    }

    func removeCustomWord(id: UUID) throws {
        try database().removeCustomWord(id: id)
    }

    // MARK: iCloud settings sync (docs/icloud-settings-sync.md)

    /// Records dictionary edits made by any writer, including legacy migrations.
    func reconcileSettingsSyncOutbox() throws {
        try database().reconcileSettingsSyncOutbox()
    }

    func settingsItemsNeedingSync(limit: Int = 200) throws -> [SyncSettingsItem] {
        try database().settingsItemsNeedingSync(limit: limit)
    }

    func hasSettingsItemsNeedingSync() throws -> Bool {
        try !database().settingsItemsNeedingSync(limit: 1).isEmpty
    }

    func settingsItemsForSync(recordNames: [String]) throws -> [String: SyncSettingsItem] {
        try database().settingsItemsForSync(recordNames: recordNames)
    }

    func settingsItemForSync(recordName: String) throws -> SyncSettingsItem? {
        try database().settingsItemsForSync(recordNames: [recordName])[recordName]
    }

    /// Applies fetched items (last writer wins per item), merges duplicate words and
    /// updates the dictionary in the same transaction. Returns the applied names.
    @discardableResult
    func upsertSyncedSettingsItems(_ items: [SyncSettingsItem], now: Date = Date()) throws -> Set<String> {
        try database().upsertSyncedSettingsItems(items, now: now)
    }

    @discardableResult
    func markSettingsItemSynced(
        recordName: String,
        changeTag: String?,
        systemFields: Data?,
        recordUpdatedAt: Date
    ) throws -> Bool {
        try database().markSettingsItemSynced(
            recordName: recordName,
            changeTag: changeTag,
            systemFields: systemFields,
            recordUpdatedAt: recordUpdatedAt
        )
    }

    func updateSettingsItemCloudMetadata(recordName: String, changeTag: String?, systemFields: Data?) throws {
        try database().updateSettingsItemCloudMetadata(
            recordName: recordName,
            changeTag: changeTag,
            systemFields: systemFields
        )
    }

    /// Custom meeting templates synced from the Mac, oldest first.
    func syncedMeetingTemplates() throws -> [SyncedMeetingTemplate] {
        try database().syncedMeetingTemplates()
    }

    /// Content-free counts for diagnostics.
    func settingsSyncCounts() throws -> (live: Int, dirty: Int) {
        try database().settingsSyncCounts()
    }

    func textRecordsNeedingSync(limit: Int = 200) throws -> [SyncTextRecord] {
        try database().textRecordsNeedingSync(limit: limit)
    }

    func hasTextRecordsNeedingSync() throws -> Bool {
        try database().hasTextRecordsNeedingSync()
    }

    func textRecordsForSync(recordNames: [String]) throws -> [String: SyncTextRecord] {
        try database().textRecordsForSync(recordNames: recordNames)
    }

    /// Row counts for diagnostics, without decoding any payloads.
    ///
    /// The dirty counts match what the uploader will send. Only meetings
    /// upload as sessions; a dictation's session stays flagged forever while
    /// its text uploads as a result, so counting raw session flags reports a
    /// backlog that does not exist.
    func syncRecordCounts() throws -> (results: Int, sessions: Int, dirtyResults: Int, dirtyMeetings: Int) {
        try database().syncRecordCounts()
    }

    func textRecordsForSyncMigration(limit: Int = 5_000) throws -> [SyncTextRecord] {
        try database().textRecordsForSyncMigration(limit: limit)
    }

    /// Stable record names that prove this library has completed CloudKit sync
    /// before. The names stay in process and are used only for an account-bound
    /// existence check; authored text is never read for that check.
    func textRecordNamesRequiringAccountVerification() throws -> Set<String> {
        try database().textRecordNamesRequiringAccountVerification()
    }

    @discardableResult
    func upsertSyncedTextRecord(_ record: SyncTextRecord) throws -> Bool {
        try database().upsertSyncedTextRecord(record)
    }

    @discardableResult
    func upsertSyncedTextRecords(_ records: [SyncTextRecord]) throws -> [SyncTextRecord] {
        try database().upsertSyncedTextRecords(records)
    }

    @discardableResult
    func markTextRecordSynced(
        kind: SyncTextRecordKind,
        recordName: String,
        changeTag: String?,
        systemFields: Data? = nil,
        recordUpdatedAt: Date,
        syncedAt: Date = Date()
    ) throws -> Bool {
        try database().markTextRecordSynced(
            kind: kind,
            recordName: recordName,
            changeTag: changeTag,
            systemFields: systemFields,
            recordUpdatedAt: recordUpdatedAt,
            syncedAt: syncedAt
        )
    }

    func updateTextRecordCloudMetadata(
        kind: SyncTextRecordKind,
        recordName: String,
        changeTag: String?,
        systemFields: Data?
    ) throws {
        try database().updateTextRecordCloudMetadata(
            kind: kind,
            recordName: recordName,
            changeTag: changeTag,
            systemFields: systemFields
        )
    }

    /// Claims this local dataset for a privacy-preserving CloudKit account scope.
    ///
    /// The first scope wins. A later account can observe only a mismatch; it
    /// cannot replace the owner and accidentally upload this dataset.
    func claimCloudSyncAccountScope(_ scope: String, forKey key: String) throws -> Bool {
        try database().claimCloudSyncAccountScope(scope, forKey: key)
    }

    /// Requeues text records after their same-account custom zone is recreated.
    /// Authored content and stable record names are preserved.
    func resetTextRecordCloudMetadataForZoneRecreation() throws {
        try database().resetTextRecordCloudMetadataForZoneRecreation()
    }

    func cloudSyncStateData(forKey key: String) throws -> Data? {
        try database().cloudSyncStateData(forKey: key)
    }

    func saveCloudSyncStateData(_ data: Data, forKey key: String) throws {
        try database().saveCloudSyncStateData(data, forKey: key)
    }

    @discardableResult
    func requeueDictationsWithRecoverableTimingIfNeeded(repairKey: String) throws -> Int {
        try database().requeueDictationsWithRecoverableTimingIfNeeded(repairKey: repairKey)
    }

    func clearCloudSyncStateData(forKey key: String) throws {
        try database().clearCloudSyncStateData(forKey: key)
    }

    func newAudioFileURL(sessionID: UUID) throws -> URL {
        let fileName = audioFileName(sessionID: sessionID)
        return try audioFileURL(fileName: fileName)
    }

    func newDictationAudioFileURL(startedAt: Date) throws -> URL {
        let fileName = audioFileName(prefix: "dictation", date: startedAt)
        return try uniqueAudioFileURL(fileName: fileName)
    }

    func audioFileURL(fileName: String) throws -> URL {
        let directory = try recordingsDirectoryURL()
        return directory.appendingPathComponent(fileName)
    }

    func deleteAudioFile(fileName: String) throws {
        let url = try audioFileURL(fileName: fileName)
        if FileManager.default.fileExists(atPath: url.path) {
            try FileManager.default.removeItem(at: url)
        }
        try? deleteExportedAudioFile(fileName: fileName)
    }

    func voiceNoteCheckpointDirectoryURL(sessionID: UUID) throws -> URL {
        let root = try recordingsDirectoryURL()
            .appendingPathComponent("VoiceNoteCheckpoints", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        var mutableRoot = root
        try? mutableRoot.setResourceValues(values)

        let directory = root.appendingPathComponent(sessionID.uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    func deleteVoiceNoteCheckpoints(sessionID: UUID) throws {
        let directory = try recordingsDirectoryURL()
            .appendingPathComponent("VoiceNoteCheckpoints", isDirectory: true)
            .appendingPathComponent(sessionID.uuidString, isDirectory: true)
        guard FileManager.default.fileExists(atPath: directory.path) else { return }
        try FileManager.default.removeItem(at: directory)
    }

    func voiceNoteCheckpointSessionIDs() throws -> [UUID] {
        let root = try recordingsDirectoryURL()
            .appendingPathComponent("VoiceNoteCheckpoints", isDirectory: true)
        guard FileManager.default.fileExists(atPath: root.path) else { return [] }
        return try FileManager.default.contentsOfDirectory(
            at: root,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ).compactMap { UUID(uuidString: $0.lastPathComponent) }
    }

    // MARK: - Apple Watch import persistence & staging

    func watchImportJobs() throws -> [PersistedWatchImportJob] {
        try database().watchImportJobs()
    }

    func watchImportJob(captureID: UUID) throws -> PersistedWatchImportJob? {
        try database().watchImportJob(captureID: captureID)
    }

    func saveWatchImportJob(_ job: PersistedWatchImportJob) throws {
        try database().saveWatchImportJob(job)
    }

    @discardableResult
    func saveWatchImportJobAndSegments(
        _ job: PersistedWatchImportJob,
        segments: [PersistedWatchImportSegment]
    ) throws -> Bool {
        try database().saveWatchImportJobAndSegments(job, segments: segments)
    }

    func deleteWatchImportJob(captureID: UUID) throws {
        try database().deleteWatchImportJob(captureID: captureID)
    }

    func watchImportSegments(captureID: UUID) throws -> [PersistedWatchImportSegment] {
        try database().watchImportSegments(captureID: captureID)
    }

    func saveWatchImportSegment(_ segment: PersistedWatchImportSegment) throws {
        try database().saveWatchImportSegment(segment)
    }

    func deleteWatchImportSegments(captureID: UUID) throws {
        try database().deleteWatchImportSegments(captureID: captureID)
    }

    func recentWatchResultSummaries(limit: Int = 20) throws -> [PersistedWatchHistorySummary] {
        try database().recentWatchResultSummaries(limit: limit)
    }

    func watchStagingDirectoryURL(captureID: UUID) throws -> URL {
        let root = try recordingsDirectoryURL()
            .appendingPathComponent("WatchImportStaging", isDirectory: true)
        try FileManager.default.createDirectory(
            at: root,
            withIntermediateDirectories: true,
            attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication]
        )
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        var mutableRoot = root
        try? mutableRoot.setResourceValues(values)

        let directory = root.appendingPathComponent(captureID.uuidString, isDirectory: true)
        try FileManager.default.createDirectory(
            at: directory,
            withIntermediateDirectories: true,
            attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication]
        )
        var mutableDirectory = directory
        try? mutableDirectory.setResourceValues(values)
        return directory
    }

    func watchStagedSegmentURL(captureID: UUID, index: Int) throws -> URL {
        try watchStagingDirectoryURL(captureID: captureID)
            .appendingPathComponent(String(format: "%06d.m4a", index))
    }

    func deleteWatchStagingDirectory(captureID: UUID) throws {
        let directory = try recordingsDirectoryURL()
            .appendingPathComponent("WatchImportStaging", isDirectory: true)
            .appendingPathComponent(captureID.uuidString, isDirectory: true)
        guard FileManager.default.fileExists(atPath: directory.path) else { return }
        try FileManager.default.removeItem(at: directory)
    }

    func newWatchAudioFileURL(sessionID: UUID) throws -> URL {
        try audioFileURL(fileName: "session-\(sessionID.uuidString).m4a")
    }

    @discardableResult
    func exportAudioFileToDocuments(fileName: String) throws -> URL {
        let sourceURL = try audioFileURL(fileName: fileName)
        let destinationURL = try exportedRecordingsDirectoryURL().appendingPathComponent(fileName)

        if FileManager.default.fileExists(atPath: destinationURL.path) {
            try FileManager.default.removeItem(at: destinationURL)
        }
        try FileManager.default.copyItem(at: sourceURL, to: destinationURL)
        return destinationURL
    }

    func audioFileName(sessionID: UUID) -> String {
        "session-\(sessionID.uuidString).wav"
    }

    func audioFileName(prefix: String, date: Date) -> String {
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = .current
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        return "\(prefix)-\(formatter.string(from: date)).wav"
    }

    private func uniqueAudioFileURL(fileName: String) throws -> URL {
        let directory = try recordingsDirectoryURL()
        let proposedURL = directory.appendingPathComponent(fileName)
        guard FileManager.default.fileExists(atPath: proposedURL.path) else {
            return proposedURL
        }

        let baseName = proposedURL.deletingPathExtension().lastPathComponent
        let pathExtension = proposedURL.pathExtension
        for suffix in 1...999 {
            let candidateName = "\(baseName)-\(suffix).\(pathExtension)"
            let candidateURL = directory.appendingPathComponent(candidateName)
            if !FileManager.default.fileExists(atPath: candidateURL.path) {
                return candidateURL
            }
        }

        return directory.appendingPathComponent("\(baseName)-\(UUID().uuidString).\(pathExtension)")
    }

    private func database() throws -> SharedStoreDatabase {
        try SharedStoreDatabase(containerURL: containerURL(), encoder: encoder, decoder: decoder)
    }

    /// Counts audio files on disk against the sessions that claim to own one.
    ///
    /// Deleting a voice note removes a file and a database row, and there is no
    /// way to do both as one all-or-nothing operation. A failure between the
    /// two leaves an audio file nothing points at. This reports whether that
    /// has actually happened, so a cleanup is only built if it is needed.
    func audioFileAudit() throws -> (onDisk: Int, owned: Int, orphaned: Int) {
        let directory = try recordingsDirectoryURL()
        // Files only, and only audio. The recordings folder also holds the
        // VoiceNoteCheckpoints directory, which matches no session's
        // audioFileName and was being counted as an orphan.
        let audioExtensions: Set<String> = ["wav", "caf", "m4a"]
        let onDisk = Set(
            try FileManager.default
                .contentsOfDirectory(
                    at: directory,
                    includingPropertiesForKeys: [.isDirectoryKey],
                    options: [.skipsHiddenFiles]
                )
                .filter { url in
                    let isDirectory = (try? url.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory
                    return isDirectory != true
                        && audioExtensions.contains(url.pathExtension.lowercased())
                }
                .map(\.lastPathComponent)
        )
        let claimed = Set(try recordingSessions().compactMap(\.audioFileName))
        let owned = onDisk.intersection(claimed)
        return (onDisk.count, owned.count, onDisk.subtracting(claimed).count)
    }

    private func recordingsDirectoryURL() throws -> URL {
        let directory = try containerURL().appendingPathComponent("Recordings", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    private func exportedRecordingsDirectoryURL() throws -> URL {
        guard let documentsURL = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first else {
            throw SharedStoreError.appGroupUnavailable("Documents")
        }

        let directory = documentsURL.appendingPathComponent("Muesli Recordings", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    private func deleteExportedAudioFile(fileName: String) throws {
        let url = try exportedRecordingsDirectoryURL().appendingPathComponent(fileName)
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        try FileManager.default.removeItem(at: url)
    }

    private func containerURL() throws -> URL {
        if let overrideContainerURL {
            try FileManager.default.createDirectory(at: overrideContainerURL, withIntermediateDirectories: true)
            return overrideContainerURL
        }

        guard let url = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: appGroupIdentifier) else {
            throw SharedStoreError.appGroupUnavailable(appGroupIdentifier)
        }
        return url
    }
}

private enum SharedStoreKey: String {
    case pendingRequest = "pending_request"
    case pendingCommand = "pending_command"
    case keyboardHandoffState = "keyboard_handoff_state"
    case dictationStatus = "dictation_status"
    case keyboardExtensionStatus = "keyboard_extension_status"
    case keyboardRuntimeStatus = "keyboard_runtime_status"
    case keyboardLiveTranscript = "keyboard_live_transcript"
    case keyboardModelCatalog = "keyboard_model_catalog"
    case keyboardModelSelectionRequest = "keyboard_model_selection_request"
    case legacyJSONMigrated = "legacy_json_migrated_v1"
    case customWordsInitialized = "custom_words_initialized"
}

private enum SharedStoreDatabaseError: Error, LocalizedError {
    case openFailed(String)
    case prepareFailed(String)
    case stepFailed(String)
    case bindFailed(String)

    var errorDescription: String? {
        switch self {
        case .openFailed(let message):
            "Could not open Muesli data store: \(message)"
        case .prepareFailed(let message):
            "Could not prepare Muesli data query: \(message)"
        case .stepFailed(let message):
            "Could not update Muesli data store: \(message)"
        case .bindFailed(let message):
            "Could not bind Muesli data query: \(message)"
        }
    }
}

private struct SharedStoreDatabase {
    private static let databaseFileName = "Muesli.sqlite"
    private static let schemaVersion = 7

    private static let syncMeetingLookupColumns = """
    s.cloud_record_name, s.title, s.created_at, s.started_at, s.ended_at,
    s.engine_identifier, s.updated_at, s.deleted_at, s.cloud_change_tag,
    s.payload, t.text, t.speaker_transcript, t.summary_text, t.updated_at,
    t.deleted_at, s.manual_notes, s.manual_notes_updated_at, s.cloud_system_fields
    """
    private static let syncMeetingDetailedColumns = """
    s.cloud_record_name, s.id, s.title, s.kind, s.phase, s.created_at,
    s.started_at, s.ended_at, s.engine_identifier, s.error_message,
    s.updated_at, s.deleted_at, s.cloud_change_tag, s.payload,
    t.text, t.speaker_transcript, t.summary_text, t.summary_backend,
    t.summary_model, t.updated_at, t.deleted_at, s.manual_notes,
    s.manual_notes_updated_at, s.cloud_system_fields
    """

    private struct SyncMeetingColumnLayout {
        let recordName: Int32
        let title: Int32
        let createdAt: Int32
        let startedAt: Int32
        let endedAt: Int32
        let engineIdentifier: Int32
        let updatedAt: Int32
        let deletedAt: Int32
        let cloudChangeTag: Int32
        let payload: Int32
        let text: Int32
        let speakerTranscript: Int32
        let summaryText: Int32
        let transcriptUpdatedAt: Int32
        let transcriptDeletedAt: Int32
        let manualNotes: Int32
        let manualNotesUpdatedAt: Int32
        let cloudSystemFields: Int32
    }

    private static let syncMeetingLookupLayout = SyncMeetingColumnLayout(
        recordName: 0, title: 1, createdAt: 2, startedAt: 3, endedAt: 4,
        engineIdentifier: 5, updatedAt: 6, deletedAt: 7, cloudChangeTag: 8,
        payload: 9, text: 10, speakerTranscript: 11, summaryText: 12,
        transcriptUpdatedAt: 13, transcriptDeletedAt: 14, manualNotes: 15,
        manualNotesUpdatedAt: 16, cloudSystemFields: 17
    )
    private static let syncMeetingDetailedLayout = SyncMeetingColumnLayout(
        recordName: 0, title: 2, createdAt: 5, startedAt: 6, endedAt: 7,
        engineIdentifier: 8, updatedAt: 10, deletedAt: 11, cloudChangeTag: 12,
        payload: 13, text: 14, speakerTranscript: 15, summaryText: 16,
        transcriptUpdatedAt: 19, transcriptDeletedAt: 20, manualNotes: 21,
        manualNotesUpdatedAt: 22, cloudSystemFields: 23
    )

    private static let initializationLock = NSLock()
    nonisolated(unsafe) private static var initializedDatabasePaths: Set<String> = []

    private let containerURL: URL
    private let databaseURL: URL
    private let encoder: JSONEncoder
    private let decoder: JSONDecoder

    init(containerURL: URL, encoder: JSONEncoder, decoder: JSONDecoder) {
        self.containerURL = containerURL
        self.databaseURL = containerURL.appendingPathComponent(Self.databaseFileName)
        self.encoder = encoder
        self.decoder = decoder
    }

    func saveValue<T: Encodable>(_ value: T, key: SharedStoreKey) throws {
        let data = try encoder.encode(value)
        try withDatabase { db in
            try upsertValue(data, key: key, db: db)
        }
    }

    func saveCommand(_ command: DictationCommand) throws {
        try withDatabase { db in
            try transaction(db: db) {
                if let data = try valueData(key: .keyboardHandoffState, db: db) {
                    let owner = try decoder.decode(KeyboardHandoffState.self, from: data)
                    guard owner.requestID == command.requestID, !owner.canReleaseRequest else { return }
                    if command.action == .start {
                        guard [.startRequested, .startAcknowledged].contains(owner.phase)
                            || (owner.phase == .recoveryRequested && owner.recoveryAction == .start) else { return }
                    }
                    if command.action != .cancel,
                       owner.phase == .cancelRequested || owner.recoveryAction == .cancel { return }
                }
                if let data = try valueData(key: .pendingCommand, db: db) {
                    let pending = try decoder.decode(DictationCommand.self, from: data)
                    if pending.requestID == command.requestID, pending.action == .cancel,
                       command.action != .cancel { return }
                }
                try upsertValue(encoder.encode(command), key: .pendingCommand, db: db)
            }
        }
    }

    func claimRecovery(_ request: DictationRequest) throws {
        try withDatabase { db in
            try transaction(db: db) {
                guard let data = try valueData(key: .keyboardHandoffState, db: db) else {
                    throw SharedStoreError.requestInProgress
                }
                let current = try decoder.decode(KeyboardHandoffState.self, from: data)
                guard current.requestID == request.id,
                      ![.idle, .resultReady, .inserted, .copyRequired, .cancelled, .cancelRequested].contains(current.phase),
                      current.recoveryAction != .cancel else { throw SharedStoreError.requestInProgress }
                try upsertValue(encoder.encode(request), key: .pendingRequest, db: db)
                try upsertValue(encoder.encode(current.advanced(to: .transcribingStarted)),
                                key: .keyboardHandoffState, db: db)
            }
        }
    }

    func clearPendingCommand(ifMatching command: DictationCommand) throws {
        try withDatabase { db in
            try transaction(db: db) {
                guard let data = try valueData(key: .pendingCommand, db: db),
                      try decoder.decode(DictationCommand.self, from: data) == command else { return }
                try execute("DELETE FROM key_values WHERE key = ?", db: db) { statement in
                    try bind(SharedStoreKey.pendingCommand.rawValue, to: statement, at: 1)
                }
            }
        }
    }

    func claimRequest(_ request: DictationRequest) throws {
        try withDatabase { db in
            try transaction(db: db) {
                let current = try valueData(key: .keyboardHandoffState, db: db)
                    .map { try decoder.decode(KeyboardHandoffState.self, from: $0) }
                if let current, current.requestID == request.id {
                    // Never restart a delivered or cancelled request from a delayed URL.
                    guard ![.inserted, .cancelled, .copyRequired, .resultReady,
                            .cancelRequested].contains(current.phase),
                          !(current.phase == .recoveryRequested && current.recoveryAction == .cancel)
                    else { throw SharedStoreError.requestInProgress }
                    try upsertValue(encoder.encode(request), key: .pendingRequest, db: db)
                    if current.phase == .failed || current.phase == .idle {
                        // Retrying the same ID must reserve it just as a new
                        // claim does, before another process can claim a start.
                        try upsertValue(encoder.encode(current.advanced(to: .startRequested)),
                                        key: .keyboardHandoffState, db: db)
                    }
                    return
                }
                if let current, current.requestID != nil {
                    guard current.canReleaseRequest else { throw SharedStoreError.requestInProgress }
                    if current.phase == .resultReady, let requestID = current.requestID {
                        try enqueueKeyboardDelivery(for: requestID, db: db)
                    }
                } else if let data = try valueData(key: .pendingRequest, db: db),
                          try decoder.decode(DictationRequest.self, from: data).id != request.id {
                    throw SharedStoreError.requestInProgress
                }
                try upsertValue(encoder.encode(request), key: .pendingRequest, db: db)
                try upsertValue(encoder.encode(KeyboardHandoffState(
                    requestID: request.id, phase: .startRequested
                )), key: .keyboardHandoffState, db: db)
                // Clear an earlier owner's command inside acquisition. Clearing
                // later in the keyboard could erase a new Stop/Cancel.
                try execute("DELETE FROM key_values WHERE key = ?", db: db) { statement in
                    try bind(SharedStoreKey.pendingCommand.rawValue, to: statement, at: 1)
                }
            }
        }
    }

    func clearPendingCommand(matching requestID: UUID) throws {
        try withDatabase { db in
            try transaction(db: db) {
                guard let data = try valueData(key: .pendingCommand, db: db),
                      try decoder.decode(DictationCommand.self, from: data).requestID == requestID else { return }
                try execute("DELETE FROM key_values WHERE key = ?", db: db) { statement in
                    try bind(SharedStoreKey.pendingCommand.rawValue, to: statement, at: 1)
                }
            }
        }
    }

    /// Compares and deletes in one transaction, so a pick the keyboard saves
    /// between the two steps can't be deleted.
    func clearKeyboardModelSelectionRequest(matching id: UUID) throws -> Bool {
        try withDatabase { db in
            var cleared = false
            try transaction(db: db) {
                guard let data = try valueData(key: .keyboardModelSelectionRequest, db: db),
                      try decoder.decode(KeyboardTranscriptionModelSelectionRequest.self, from: data).id == id
                else { return }
                try execute("DELETE FROM key_values WHERE key = ?", db: db) { statement in
                    try bind(SharedStoreKey.keyboardModelSelectionRequest.rawValue, to: statement, at: 1)
                }
                cleared = true
            }
            return cleared
        }
    }

    func clearPendingRequest(matching requestID: UUID) throws {
        try withDatabase { db in
            try transaction(db: db) {
                guard let data = try valueData(key: .pendingRequest, db: db),
                      try decoder.decode(DictationRequest.self, from: data).id == requestID else { return }
                try execute("DELETE FROM key_values WHERE key = ?", db: db) { statement in
                    try bind(SharedStoreKey.pendingRequest.rawValue, to: statement, at: 1)
                }
            }
        }
    }

    func saveKeyboardHandoffState(_ state: KeyboardHandoffState) throws {
        try withDatabase { db in
            // Both processes publish handoffs. Read and write under the same
            // SQLite transaction so a delayed app update cannot undo insertion.
            try transaction(db: db) {
                var state = state
                if let data = try valueData(key: .keyboardHandoffState, db: db) {
                    let current = try decoder.decode(KeyboardHandoffState.self, from: data)
                    if current.requestID != nil, current.requestID != state.requestID {
                        // Only claimRequest may transfer ownership. Progress from
                        // an old request can never acquire another request's slot.
                        return
                    }
                    if !current.accepts(state) {
                        return
                    }
                    if state.phase == .failed,
                       current.phase == .cancelRequested || current.recoveryAction == .cancel {
                        state = current.advanced(to: .cancelled, message: "Cancelled")
                    }
                }
                if let requestID = state.requestID {
                    if state.phase == .resultReady {
                        try enqueueKeyboardDelivery(for: requestID, db: db)
                    } else if [.inserted, .cancelRequested, .cancelled, .copyRequired].contains(state.phase)
                                || state.recoveryAction == .cancel {
                        try deleteKeyboardDelivery(for: requestID, db: db)
                    }
                }
                try upsertValue(encoder.encode(state), key: .keyboardHandoffState, db: db)
            }
        }
    }

    func value<T: Decodable>(_ type: T.Type, key: SharedStoreKey) throws -> T? {
        try withDatabase { db in
            guard let data = try valueData(key: key, db: db) else { return nil }
            return try decoder.decode(T.self, from: data)
        }
    }

    func clearValue(key: SharedStoreKey) throws {
        try withDatabase { db in
            try execute("DELETE FROM key_values WHERE key = ?", db: db) { statement in
                try bind(key.rawValue, to: statement, at: 1)
            }
        }
    }

    func saveHistoryOnlyResult(_ result: DictationResult) throws {
        try withDatabase { db in
            try transaction(db: db) {
                try upsertResultHistory(result, db: db)
            }
        }
    }

    func saveResult(_ result: DictationResult) throws {
        try withDatabase { db in
            try transaction(db: db) {
                try upsertResultPickup(result, db: db)
                try upsertResultHistory(result, db: db)
                let status = DictationStatus(requestID: result.requestID, phase: .finished)
                try upsertValue(try encoder.encode(status), key: .dictationStatus, db: db)
            }
        }
    }

    private func enqueueKeyboardDelivery(for requestID: UUID, db: OpaquePointer) throws {
        guard try querySingleBlob(
            "SELECT payload FROM result_history WHERE request_id = ? AND deleted_at IS NULL", db: db,
            bindValues: { try bind(requestID.uuidString, to: $0, at: 1) }
        ) != nil else { return }
        try execute("INSERT OR IGNORE INTO keyboard_deliveries (request_id, queued_at) VALUES (?, ?)", db: db) {
            try bind(requestID.uuidString, to: $0, at: 1)
            try bind(Date.now.timeIntervalSince1970, to: $0, at: 2)
        }
    }

    private func deleteKeyboardDelivery(for requestID: UUID, db: OpaquePointer) throws {
        try execute("DELETE FROM keyboard_deliveries WHERE request_id = ?", db: db) {
            try bind(requestID.uuidString, to: $0, at: 1)
        }
    }

    func pendingKeyboardDeliveries() throws -> [DictationResult] {
        try withDatabase { db in
            var results: [DictationResult] = []
            try transaction(db: db) {
                // Upgrade an existing resultReady without replaying old history.
                if let data = try valueData(key: .keyboardHandoffState, db: db) {
                    let state = try decoder.decode(KeyboardHandoffState.self, from: data)
                    if state.phase == .resultReady, let id = state.requestID {
                        try enqueueKeyboardDelivery(for: id, db: db)
                    }
                }
                results = try queryBlobs("""
                    SELECT h.payload FROM keyboard_deliveries d
                    JOIN result_history h ON h.request_id = d.request_id
                    WHERE h.deleted_at IS NULL ORDER BY d.queued_at, d.rowid
                    """, db: db) { _ in }
                    .map { try decoder.decode(DictationResult.self, from: $0) }
            }
            return results
        }
    }

    func acknowledgeKeyboardDelivery(for requestID: UUID) throws {
        try withDatabase { db in
            try transaction(db: db) {
                try deleteKeyboardDelivery(for: requestID, db: db)
                guard let data = try valueData(key: .keyboardHandoffState, db: db) else { return }
                let current = try decoder.decode(KeyboardHandoffState.self, from: data)
                let inserted = current.advanced(to: .inserted, message: "Inserted")
                guard current.requestID == requestID, current.phase == .resultReady,
                      current.accepts(inserted) else { return }
                try upsertValue(encoder.encode(inserted), key: .keyboardHandoffState, db: db)
            }
        }
    }

    func result(for requestID: UUID) throws -> DictationResult? {
        try withDatabase { db in
            try querySingleBlob(
                "SELECT payload FROM result_pickups WHERE request_id = ? LIMIT 1",
                db: db
            ) { statement in
                try bind(requestID.uuidString, to: statement, at: 1)
            }.map { try decoder.decode(DictationResult.self, from: $0) }
        }
    }

    func completedResult(for requestID: UUID) throws -> DictationResult? {
        try withDatabase { db in
            try querySingleBlob(
                "SELECT payload FROM result_history WHERE request_id = ? AND deleted_at IS NULL LIMIT 1",
                db: db
            ) { statement in
                try bind(requestID.uuidString, to: statement, at: 1)
            }.map { try decoder.decode(DictationResult.self, from: $0) }
        }
    }

    func hasAnyResultHistoryRow(requestID: UUID, sessionID: UUID) throws -> Bool {
        try withDatabase { db in
            try queryRows(
                "SELECT 1 FROM result_history WHERE request_id = ? OR session_id = ? LIMIT 1",
                db: db,
                bindValues: { statement in
                    try bind(requestID.uuidString, to: statement, at: 1)
                    try bind(sessionID.uuidString, to: statement, at: 2)
                },
                read: { _ in true }
            ).first ?? false
        }
    }

    func resultsHistory() throws -> [DictationResult] {
        try withDatabase { db in
            try resultsHistory(db: db)
        }
    }

    func recentResults(limit: Int) throws -> [DictationResult] {
        try withDatabase { db in
            try queryBlobs(
                "SELECT payload FROM result_history WHERE deleted_at IS NULL ORDER BY created_at DESC LIMIT ?",
                db: db
            ) { try bind(limit, to: $0, at: 1) }.map { try decoder.decode(DictationResult.self, from: $0) }
        }
    }

    func historySnapshot() throws -> SharedStoreHistorySnapshot {
        try withDatabase { db in
            try readTransaction(db: db) {
                SharedStoreHistorySnapshot(
                    deletedResultSessionIDs: try deletedResultSessionIDs(db: db),
                    history: try resultsHistory(db: db),
                    sessions: try recordingSessions(db: db),
                    transcripts: try transcripts(db: db)
                )
            }
        }
    }

    private func deletedResultSessionIDs(db: OpaquePointer) throws -> Set<UUID> {
        // Older results may identify their session only through the original request.
        let ids = try queryRows(
            """
            SELECT COALESCE(linked.id, s.id)
            FROM result_history r
            LEFT JOIN recording_sessions linked ON linked.id = r.session_id AND linked.deleted_at IS NULL
            LEFT JOIN recording_sessions s ON linked.id IS NULL AND r.request_id = s.request_id
            WHERE r.deleted_at IS NOT NULL
            """, db: db
        ) { _ in } read: { statement in
            sqliteColumnString(statement, 0).flatMap(UUID.init(uuidString:))
        }
        return Set(ids.compactMap { $0 })
    }

    private func resultsHistory(db: OpaquePointer) throws -> [DictationResult] {
        try queryBlobs(
            "SELECT payload FROM result_history WHERE deleted_at IS NULL ORDER BY created_at DESC",
            db: db
        ) { _ in }.map { try decoder.decode(DictationResult.self, from: $0) }
    }

    func deleteResult(id: UUID, requestID: UUID) throws {
        try withDatabase { db in
            try transaction(db: db) {
                let now = Date().timeIntervalSince1970
                try execute(
                    """
                    UPDATE result_history
                    SET deleted_at = ?, updated_at = ?, sync_dirty = 1
                    WHERE id = ? OR request_id = ?
                    """,
                    db: db
                ) { statement in
                    try bind(now, to: statement, at: 1)
                    try bind(now, to: statement, at: 2)
                    try bind(id.uuidString, to: statement, at: 3)
                    try bind(requestID.uuidString, to: statement, at: 4)
                }

                try deleteKeyboardDelivery(for: requestID, db: db)
                try execute(
                    "DELETE FROM result_pickups WHERE request_id = ?",
                    db: db
                ) { statement in
                    try bind(requestID.uuidString, to: statement, at: 1)
                }
            }
        }
    }

    func clearResult(for requestID: UUID) throws {
        try withDatabase { db in
            try execute("DELETE FROM result_pickups WHERE request_id = ?", db: db) { statement in
                try bind(requestID.uuidString, to: statement, at: 1)
            }
        }
    }

    func saveSession(_ session: RecordingSession) throws {
        try withDatabase { db in
            try transaction(db: db) {
                try upsertSession(session, db: db)
            }
        }
    }

    func saveMeetingDraftTranscript(
        _ transcript: Transcript,
        expectedOperationID: UUID
    ) throws -> Bool {
        try withDatabase { db in
            var didSave = false
            try transaction(db: db) {
                guard var session = try activeRecordingSession(id: transcript.sessionID, db: db),
                      session.kind == .meeting,
                      session.phase == .recording,
                      session.meetingOperationID == expectedOperationID
                else { return }

                try execute("DELETE FROM transcripts WHERE id = ? OR session_id = ?", db: db) { statement in
                    try bind(transcript.id.uuidString, to: statement, at: 1)
                    try bind(transcript.sessionID.uuidString, to: statement, at: 2)
                }
                try insertTranscript(transcript, db: db)
                session.transcriptID = transcript.id
                session.engineIdentifier = transcript.engineIdentifier
                try upsertSession(session, db: db)
                didSave = true
            }
            return didSave
        }
    }

    func transitionMeetingSession(
        id: UUID,
        expectedPhases: Set<RecordingSessionPhase>,
        expectedOperationID: UUID?,
        update: (inout RecordingSession) -> Void
    ) throws -> RecordingSession? {
        try withDatabase { db in
            var transitionedSession: RecordingSession?
            try transaction(db: db) {
                guard var session = try activeRecordingSession(id: id, db: db),
                      session.kind == .meeting,
                      expectedPhases.contains(session.phase),
                      expectedOperationID == nil || session.meetingOperationID == expectedOperationID
                else { return }

                update(&session)
                try upsertSession(session, db: db)
                transitionedSession = session
            }
            return transitionedSession
        }
    }

    func completeMeetingSession(
        _ completedSession: RecordingSession,
        transcript: Transcript,
        expectedPhase: RecordingSessionPhase,
        expectedOperationID: UUID
    ) throws -> Bool {
        try withDatabase { db in
            var didComplete = false
            try transaction(db: db) {
                guard let current = try activeRecordingSession(id: completedSession.id, db: db),
                      current.kind == .meeting,
                      current.phase == expectedPhase,
                      current.meetingOperationID == expectedOperationID
                else { return }

                var resolvedSession = completedSession
                resolvedSession.manualNotes = current.manualNotes
                resolvedSession.cloudRecordName = current.cloudRecordName
                try execute("DELETE FROM transcripts WHERE id = ? OR session_id = ?", db: db) { statement in
                    try bind(transcript.id.uuidString, to: statement, at: 1)
                    try bind(transcript.sessionID.uuidString, to: statement, at: 2)
                }
                try insertTranscript(transcript, db: db)
                try upsertSession(resolvedSession, db: db)
                didComplete = true
            }
            return didComplete
        }
    }

    func recordingSessions() throws -> [RecordingSession] {
        try withDatabase { db in
            try recordingSessions(db: db)
        }
    }

    private func recordingSessions(db: OpaquePointer) throws -> [RecordingSession] {
        try queryRows(
            "SELECT payload, cloud_record_name FROM recording_sessions WHERE deleted_at IS NULL ORDER BY created_at DESC",
            db: db
        ) { _ in } read: { statement in
            try decodeRecordingSession(statement)
        }
    }

    func recordingSession(id: UUID) throws -> RecordingSession? {
        try withDatabase { db in
            try queryRows(
                "SELECT payload, cloud_record_name FROM recording_sessions WHERE id = ? LIMIT 1",
                db: db
            ) { statement in
                try bind(id.uuidString, to: statement, at: 1)
            } read: { statement in
                try decodeRecordingSession(statement)
            }.first
        }
    }

    func activeRecordingSession(id: UUID) throws -> RecordingSession? {
        try withDatabase { db in
            try activeRecordingSession(id: id, db: db)
        }
    }

    private func activeRecordingSession(id: UUID, db: OpaquePointer) throws -> RecordingSession? {
        try queryRows(
            "SELECT payload, cloud_record_name FROM recording_sessions WHERE id = ? AND deleted_at IS NULL LIMIT 1",
            db: db
        ) { statement in
            try bind(id.uuidString, to: statement, at: 1)
        } read: { statement in
            try decodeRecordingSession(statement)
        }.first
    }

    func recordingSession(requestID: UUID) throws -> RecordingSession? {
        try withDatabase { db in
            try queryRows(
                "SELECT payload, cloud_record_name FROM recording_sessions WHERE request_id = ? LIMIT 1",
                db: db
            ) { statement in
                try bind(requestID.uuidString, to: statement, at: 1)
            } read: { statement in
                try decodeRecordingSession(statement)
            }.first
        }
    }

    func deleteRecordingSession(id: UUID) throws {
        try withDatabase { db in
            try transaction(db: db) {
                let now = Date().timeIntervalSince1970
                try execute(
                    """
                    UPDATE recording_sessions
                    SET deleted_at = ?, updated_at = ?, sync_dirty = 1
                    WHERE id = ?
                    """,
                    db: db
                ) { statement in
                    try bind(now, to: statement, at: 1)
                    try bind(now, to: statement, at: 2)
                    try bind(id.uuidString, to: statement, at: 3)
                }
            }
        }
    }

    func saveTranscript(_ transcript: Transcript) throws {
        try withDatabase { db in
            try transaction(db: db) {
                try execute("DELETE FROM transcripts WHERE id = ? OR session_id = ?", db: db) { statement in
                    try bind(transcript.id.uuidString, to: statement, at: 1)
                    try bind(transcript.sessionID.uuidString, to: statement, at: 2)
                }
                try insertTranscript(transcript, db: db)
            }
        }
    }

    func transcripts() throws -> [Transcript] {
        try withDatabase { db in
            try transcripts(db: db)
        }
    }

    private func transcripts(db: OpaquePointer) throws -> [Transcript] {
        try queryBlobs(
            "SELECT payload FROM transcripts WHERE deleted_at IS NULL ORDER BY created_at DESC",
            db: db
        ) { _ in }
            .map { try decoder.decode(Transcript.self, from: $0) }
    }

    func transcript(for sessionID: UUID) throws -> Transcript? {
        try withDatabase { db in
            try querySingleBlob(
                "SELECT payload FROM transcripts WHERE session_id = ? AND deleted_at IS NULL LIMIT 1",
                db: db
            ) { statement in
                try bind(sessionID.uuidString, to: statement, at: 1)
            }.map { try decoder.decode(Transcript.self, from: $0) }
        }
    }

    func deleteTranscript(for sessionID: UUID) throws {
        try withDatabase { db in
            try transaction(db: db) {
                let now = Date().timeIntervalSince1970
                try execute(
                    """
                    UPDATE transcripts
                    SET deleted_at = ?, updated_at = ?, sync_dirty = 1
                    WHERE session_id = ?
                    """,
                    db: db
                ) { statement in
                    try bind(now, to: statement, at: 1)
                    try bind(now, to: statement, at: 2)
                    try bind(sessionID.uuidString, to: statement, at: 3)
                }
            }
        }
    }

    func customWords() throws -> [CustomWord] {
        try withDatabase { db in
            let rows = try queryBlobs(
                "SELECT payload FROM custom_words WHERE deleted_at IS NULL ORDER BY created_at DESC",
                db: db
            ) { _ in }
                .map { try decoder.decode(CustomWord.self, from: $0) }
            if rows.isEmpty, try valueData(key: .customWordsInitialized, db: db) == nil {
                // "musely" is two edits away, beyond fuzzy matching, so it is an alias.
                return [CustomWord(word: "muesli", aliases: ["musely"])]
            }
            return rows
        }
    }

    func saveCustomWords(_ customWords: [CustomWord]) throws {
        try withDatabase { db in
            try transaction(db: db) {
                try softDeleteVisibleCustomWords(db: db)
                for customWord in customWords {
                    try insertCustomWord(customWord, db: db)
                }
                try upsertValue(try encoder.encode(true), key: .customWordsInitialized, db: db)
                try reconcileCustomWordsForSettingsSync(db: db)
            }
        }
    }

    func addCustomWord(_ customWord: CustomWord) throws {
        try withDatabase { db in
            try transaction(db: db) {
                try insertCustomWord(customWord, db: db)
                try upsertValue(try encoder.encode(true), key: .customWordsInitialized, db: db)
                try reconcileCustomWordsForSettingsSync(db: db)
            }
        }
    }

    func updateCustomWord(_ customWord: CustomWord) throws {
        try addCustomWord(customWord)
    }

    func removeCustomWord(id: UUID) throws {
        try withDatabase { db in
            try transaction(db: db) {
                let now = Date().timeIntervalSince1970
                try execute(
                    """
                    UPDATE custom_words
                    SET deleted_at = ?, updated_at = ?, sync_dirty = 1
                    WHERE id = ?
                    """,
                    db: db
                ) { statement in
                    try bind(now, to: statement, at: 1)
                    try bind(now, to: statement, at: 2)
                    try bind(id.uuidString, to: statement, at: 3)
                }
                try upsertValue(try encoder.encode(true), key: .customWordsInitialized, db: db)
                try reconcileCustomWordsForSettingsSync(db: db)
            }
        }
    }

    /// Counts only. The diagnostics summary runs on the main actor, and
    /// decoding a full history there is exactly the kind of harm a diagnostic
    /// must not do.
    func syncRecordCounts() throws -> (results: Int, sessions: Int, dirtyResults: Int, dirtyMeetings: Int) {
        try withDatabase { db in
            func count(_ sql: String) throws -> Int {
                try queryRows(sql, db: db) { _ in } read: { statement in
                    Int(sqlite3_column_int64(statement, 0))
                }.first ?? 0
            }

            let results = try count("SELECT COUNT(*) FROM result_history WHERE deleted_at IS NULL")
            let sessions = try count("SELECT COUNT(*) FROM recording_sessions WHERE deleted_at IS NULL")
            let pendingDictations = try count(
                "SELECT COUNT(*) FROM result_history WHERE sync_dirty = 1 AND cloud_record_name IS NOT NULL"
            )
            let pendingMeetings = try queryRows(
                """
                SELECT COUNT(DISTINCT s.id)
                FROM recording_sessions s
                LEFT JOIN transcripts t ON t.session_id = s.id
                WHERE (s.sync_dirty = 1 OR t.sync_dirty = 1)
                  AND s.cloud_record_name IS NOT NULL
                  AND s.kind = ?
                  AND (s.deleted_at IS NOT NULL OR s.phase IN ('completed', 'failed', 'cancelled'))
                """,
                db: db
            ) { statement in
                try bind(RecordingSessionKind.meeting.rawValue, to: statement, at: 1)
            } read: { statement in
                Int(sqlite3_column_int64(statement, 0))
            }.first ?? 0
            return (results, sessions, pendingDictations, pendingMeetings)
        }
    }

    func hasTextRecordsNeedingSync() throws -> Bool {
        try withDatabase { db in
            let sql = """
            SELECT 1
            FROM result_history
            WHERE sync_dirty = 1 AND cloud_record_name IS NOT NULL
            UNION ALL
            SELECT 1
            FROM recording_sessions s
            LEFT JOIN transcripts t ON t.session_id = s.id
            WHERE (s.sync_dirty = 1 OR t.sync_dirty = 1)
              AND s.cloud_record_name IS NOT NULL
              AND s.kind = ?
              AND (s.deleted_at IS NOT NULL OR s.phase IN ('completed', 'failed', 'cancelled'))
            LIMIT 1
            """
            return try queryRows(sql, db: db) { statement in
                try bind(RecordingSessionKind.meeting.rawValue, to: statement, at: 1)
            } read: { _ in true }.first ?? false
        }
    }

    func textRecordsForSync(recordNames: [String]) throws -> [String: SyncTextRecord] {
        let recordNames = Array(Set(recordNames.filter { !$0.isEmpty }))
        guard !recordNames.isEmpty else { return [:] }

        return try withDatabase { db in
            let placeholders = Array(repeating: "?", count: recordNames.count).joined(separator: ", ")
            var records: [String: SyncTextRecord] = [:]
            let bindRecordNames: (OpaquePointer) throws -> Void = { statement in
                for (offset, recordName) in recordNames.enumerated() {
                    try bind(recordName, to: statement, at: Int32(offset + 1))
                }
            }

            let dictations = try queryRows(
                """
                SELECT r.cloud_record_name, r.text, r.engine_identifier, r.created_at, r.updated_at,
                       r.deleted_at, r.cloud_change_tag, r.cloud_system_fields, r.payload,
                       s.started_at, s.ended_at
                FROM result_history r
                LEFT JOIN recording_sessions s ON s.id = r.session_id
                WHERE r.cloud_record_name IN (\(placeholders))
                """,
                db: db,
                bindValues: bindRecordNames,
                read: syncDictationRecord
            )
            for record in dictations { records[record.id] = record }

            let meetings = try queryRows(
                """
                SELECT \(Self.syncMeetingLookupColumns)
                FROM recording_sessions s
                LEFT JOIN transcripts t ON t.session_id = s.id
                WHERE s.cloud_record_name IN (\(placeholders))
                  AND s.kind = '\(RecordingSessionKind.meeting.rawValue)'
                """,
                db: db,
                bindValues: bindRecordNames,
                read: { syncMeetingRecord($0, layout: Self.syncMeetingLookupLayout) }
            )
            for record in meetings { records[record.id] = record }
            return records
        }
    }

    func cloudSyncStateData(forKey key: String) throws -> Data? {
        try withDatabase { db in
            try queryRows(
                "SELECT value FROM cloud_sync_state WHERE key = ? LIMIT 1",
                db: db
            ) { statement in
                try bind(key, to: statement, at: 1)
            } read: { statement in
                sqliteColumnData(statement, 0)
            }.first ?? nil
        }
    }

    func claimCloudSyncAccountScope(_ scope: String, forKey key: String) throws -> Bool {
        let scopeData = Data(scope.utf8)
        return try withDatabase { db in
            var matches = false
            try transaction(db: db) {
                let existing = try queryRows(
                    "SELECT value FROM cloud_sync_state WHERE key = ? LIMIT 1",
                    db: db
                ) { statement in
                    try bind(key, to: statement, at: 1)
                } read: { statement in
                    sqliteColumnData(statement, 0)
                }.first ?? nil

                if let existing {
                    matches = existing == scopeData
                    return
                }

                try execute(
                    "INSERT INTO cloud_sync_state (key, value, updated_at) VALUES (?, ?, ?)",
                    db: db
                ) { statement in
                    try bind(key, to: statement, at: 1)
                    try bind(scopeData, to: statement, at: 2)
                    try bind(Date().timeIntervalSince1970, to: statement, at: 3)
                }
                matches = true
            }
            return matches
        }
    }

    func saveCloudSyncStateData(_ data: Data, forKey key: String) throws {
        try withDatabase { db in
            try execute(
                """
                INSERT INTO cloud_sync_state (key, value, updated_at)
                VALUES (?, ?, ?)
                ON CONFLICT(key) DO UPDATE SET
                    value = excluded.value,
                    updated_at = excluded.updated_at
                """,
                db: db
            ) { statement in
                try bind(key, to: statement, at: 1)
                try bind(data, to: statement, at: 2)
                try bind(Date().timeIntervalSince1970, to: statement, at: 3)
            }
        }
    }

    func clearCloudSyncStateData(forKey key: String) throws {
        try withDatabase { db in
            try execute("DELETE FROM cloud_sync_state WHERE key = ?", db: db) { statement in
                try bind(key, to: statement, at: 1)
            }
        }
    }

    func watchImportJobs() throws -> [PersistedWatchImportJob] {
        try withDatabase { db in
            try queryRows(
                """
                SELECT capture_id, kind, source, state, expected_segment_count, session_id,
                       manifest_payload, result_payload, failure_reason, updated_at, payload, revision
                FROM watch_import_jobs
                ORDER BY updated_at DESC
                """,
                db: db,
                bindValues: { _ in },
                read: { try decodeWatchImportJob($0) }
            )
        }
    }

    func watchImportJob(captureID: UUID) throws -> PersistedWatchImportJob? {
        try withDatabase { db in
            try queryRows(
                """
                SELECT capture_id, kind, source, state, expected_segment_count, session_id,
                       manifest_payload, result_payload, failure_reason, updated_at, payload, revision
                FROM watch_import_jobs
                WHERE capture_id = ?
                LIMIT 1
                """,
                db: db,
                bindValues: { statement in
                    try bind(captureID.uuidString, to: statement, at: 1)
                },
                read: { try decodeWatchImportJob($0) }
            ).first
        }
    }

    func saveWatchImportJob(_ job: PersistedWatchImportJob) throws {
        try withDatabase { db in
            _ = try upsertWatchImportJob(job, db: db)
        }
    }

    @discardableResult
    func saveWatchImportJobAndSegments(
        _ job: PersistedWatchImportJob,
        segments: [PersistedWatchImportSegment]
    ) throws -> Bool {
        try withDatabase { db in
            var applied = false
            try transaction(db: db) {
                applied = try upsertWatchImportJob(job, db: db)
                guard applied else { return }
                for segment in segments {
                    try upsertWatchImportSegment(segment, db: db)
                }
            }
            return applied
        }
    }

    private func upsertWatchImportJob(_ job: PersistedWatchImportJob, db: OpaquePointer) throws -> Bool {
        try execute(
            """
            INSERT INTO watch_import_jobs (
                capture_id, kind, source, state, expected_segment_count, session_id,
                manifest_payload, result_payload, failure_reason, updated_at, revision, payload
            )
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(capture_id) DO UPDATE SET
                kind = excluded.kind,
                source = excluded.source,
                state = excluded.state,
                expected_segment_count = excluded.expected_segment_count,
                session_id = excluded.session_id,
                manifest_payload = excluded.manifest_payload,
                result_payload = excluded.result_payload,
                failure_reason = excluded.failure_reason,
                updated_at = excluded.updated_at,
                revision = excluded.revision,
                payload = excluded.payload
            WHERE excluded.revision > watch_import_jobs.revision
               OR (excluded.revision = 0 AND watch_import_jobs.revision = 0)
            """,
            db: db
        ) { statement in
            try bind(job.captureID.uuidString, to: statement, at: 1)
            try bind(job.kind, to: statement, at: 2)
            try bind(job.source, to: statement, at: 3)
            try bind(job.state, to: statement, at: 4)
            try bind(job.expectedSegmentCount, to: statement, at: 5)
            try bind(job.sessionID?.uuidString, to: statement, at: 6)
            try bind(job.manifestPayload, to: statement, at: 7)
            try bind(job.resultPayload, to: statement, at: 8)
            try bind(job.failureReason, to: statement, at: 9)
            try bind(job.updatedAt.timeIntervalSince1970, to: statement, at: 10)
            try bind(job.revision, to: statement, at: 11)
            try bind(job.payload, to: statement, at: 12)
        }
        return sqlite3_changes(db) > 0
    }

    private func upsertWatchImportSegment(_ segment: PersistedWatchImportSegment, db: OpaquePointer) throws {
        try execute(
            """
            INSERT INTO watch_import_segments (
                capture_id, segment_index, file_name, byte_count, sha256_hex,
                descriptor_payload, verified_at
            )
            VALUES (?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(capture_id, segment_index) DO UPDATE SET
                file_name = excluded.file_name,
                byte_count = excluded.byte_count,
                sha256_hex = excluded.sha256_hex,
                descriptor_payload = excluded.descriptor_payload,
                verified_at = excluded.verified_at
            """,
            db: db
        ) { statement in
            try bind(segment.captureID.uuidString, to: statement, at: 1)
            try bind(segment.segmentIndex, to: statement, at: 2)
            try bind(segment.fileName, to: statement, at: 3)
            try bind(segment.byteCount, to: statement, at: 4)
            try bind(segment.sha256Hex, to: statement, at: 5)
            try bind(segment.descriptorPayload, to: statement, at: 6)
            try bind(segment.verifiedAt.timeIntervalSince1970, to: statement, at: 7)
        }
    }

    func deleteWatchImportJob(captureID: UUID) throws {
        try withDatabase { db in
            try execute("DELETE FROM watch_import_jobs WHERE capture_id = ?", db: db) { statement in
                try bind(captureID.uuidString, to: statement, at: 1)
            }
        }
    }

    func watchImportSegments(captureID: UUID) throws -> [PersistedWatchImportSegment] {
        try withDatabase { db in
            try queryRows(
                """
                SELECT capture_id, segment_index, file_name, byte_count, sha256_hex,
                       descriptor_payload, verified_at
                FROM watch_import_segments
                WHERE capture_id = ?
                ORDER BY segment_index ASC
                """,
                db: db,
                bindValues: { statement in
                    try bind(captureID.uuidString, to: statement, at: 1)
                },
                read: { statement in
                    guard let idString = sqliteColumnString(statement, 0),
                          let id = UUID(uuidString: idString),
                          let fileName = sqliteColumnString(statement, 2),
                          let sha256Hex = sqliteColumnString(statement, 4)
                    else {
                        throw SharedStoreDatabaseError.stepFailed("Invalid watch_import_segments row")
                    }
                    return PersistedWatchImportSegment(
                        captureID: id,
                        segmentIndex: Int(sqlite3_column_int64(statement, 1)),
                        fileName: fileName,
                        byteCount: Int(sqlite3_column_int64(statement, 3)),
                        sha256Hex: sha256Hex,
                        descriptorPayload: sqliteColumnData(statement, 5) ?? Data(),
                        verifiedAt: Date(timeIntervalSince1970: sqlite3_column_double(statement, 6))
                    )
                }
            )
        }
    }

    func saveWatchImportSegment(_ segment: PersistedWatchImportSegment) throws {
        try withDatabase { db in
            try transaction(db: db) {
                // Ensure parent row exists when a segment arrives before the first manifest.
                try execute(
                    """
                    INSERT OR IGNORE INTO watch_import_jobs (
                        capture_id, kind, source, state, updated_at, payload
                    )
                    VALUES (?, 'quickDictation', 'watch', 'receiving', ?, ?)
                    """,
                    db: db
                ) { statement in
                    try bind(segment.captureID.uuidString, to: statement, at: 1)
                    try bind(segment.verifiedAt.timeIntervalSince1970, to: statement, at: 2)
                    try bind(Data(), to: statement, at: 3)
                }

                try execute(
                    """
                    INSERT INTO watch_import_segments (
                        capture_id, segment_index, file_name, byte_count, sha256_hex,
                        descriptor_payload, verified_at
                    )
                    VALUES (?, ?, ?, ?, ?, ?, ?)
                    ON CONFLICT(capture_id, segment_index) DO UPDATE SET
                        file_name = excluded.file_name,
                        byte_count = excluded.byte_count,
                        sha256_hex = excluded.sha256_hex,
                        descriptor_payload = excluded.descriptor_payload,
                        verified_at = excluded.verified_at
                    """,
                    db: db
                ) { statement in
                    try bind(segment.captureID.uuidString, to: statement, at: 1)
                    try bind(segment.segmentIndex, to: statement, at: 2)
                    try bind(segment.fileName, to: statement, at: 3)
                    try bind(segment.byteCount, to: statement, at: 4)
                    try bind(segment.sha256Hex, to: statement, at: 5)
                    try bind(segment.descriptorPayload, to: statement, at: 6)
                    try bind(segment.verifiedAt.timeIntervalSince1970, to: statement, at: 7)
                }
            }
        }
    }

    func deleteWatchImportSegments(captureID: UUID) throws {
        try withDatabase { db in
            try execute("DELETE FROM watch_import_segments WHERE capture_id = ?", db: db) { statement in
                try bind(captureID.uuidString, to: statement, at: 1)
            }
        }
    }

    func recentWatchResultSummaries(limit: Int = 20) throws -> [PersistedWatchHistorySummary] {
        guard limit > 0 else { return [] }
        return try withDatabase { db in
            var summariesByID: [UUID: PersistedWatchHistorySummary] = [:]

            let sessionRows = try queryRows(
                """
                SELECT s.payload, s.cloud_record_name, s.updated_at,
                       t.text, t.updated_at,
                       r.text, r.updated_at
                FROM recording_sessions s
                LEFT JOIN transcripts t ON t.session_id = s.id AND t.deleted_at IS NULL
                LEFT JOIN result_history r ON r.session_id = s.id AND r.deleted_at IS NULL
                WHERE s.deleted_at IS NULL
                  AND s.phase IN ('completed', 'failed')
                ORDER BY s.updated_at DESC
                """,
                db: db,
                bindValues: { _ in }
            ) { statement -> PersistedWatchHistorySummary? in
                guard let payload = sqliteColumnData(statement, 0),
                      var session = try? decoder.decode(RecordingSession.self, from: payload)
                else { return nil }
                session.cloudRecordName = sqliteColumnString(statement, 1)
                guard SyncOrigin.isWatchSource(session.source),
                      let normalizedSource = session.source?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                else { return nil }

                let sessionUpdatedAt = sqlite3_column_double(statement, 2)
                let transcriptText = sqliteColumnString(statement, 3)
                let transcriptUpdatedAt = sqlite3_column_type(statement, 4) != SQLITE_NULL
                    ? sqlite3_column_double(statement, 4) : 0
                let resultText = sqliteColumnString(statement, 5)
                let resultUpdatedAt = sqlite3_column_type(statement, 6) != SQLITE_NULL
                    ? sqlite3_column_double(statement, 6) : 0

                let resolvedText = [resultText, transcriptText]
                    .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
                    .first { !$0.isEmpty } ?? ""
                let durationSeconds: Double
                if let startedAt = session.startedAt, let endedAt = session.endedAt {
                    durationSeconds = max(endedAt.timeIntervalSince(startedAt), 0)
                } else {
                    durationSeconds = 0
                }
                let trimmedTitle = session.title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                let resolvedTitle = trimmedTitle.isEmpty ? session.kind.title : trimmedTitle
                let updatedTimestamp = max(sessionUpdatedAt, transcriptUpdatedAt, resultUpdatedAt, session.createdAt.timeIntervalSince1970)

                return PersistedWatchHistorySummary(
                    captureID: session.id,
                    kind: session.kind,
                    source: normalizedSource,
                    isCompleted: session.phase == .completed,
                    resolvedTitle: resolvedTitle,
                    durationSeconds: durationSeconds,
                    wordCount: Self.wordCount(resolvedText),
                    transcriptPreview: PersistedWatchHistorySummary.boundedPreview(resolvedText, kind: session.kind),
                    failureReason: session.phase == .failed ? session.errorMessage : nil,
                    updatedAt: Date(timeIntervalSince1970: updatedTimestamp)
                )
            }

            for summary in sessionRows.compactMap({ $0 }) {
                if let existing = summariesByID[summary.captureID], existing.updatedAt >= summary.updatedAt {
                    continue
                }
                summariesByID[summary.captureID] = summary
            }

            // Include terminal Watch import jobs that failed before creating a RecordingSession.
            let terminalJobs = try queryRows(
                """
                SELECT capture_id, kind, source, state, expected_segment_count, session_id,
                       manifest_payload, result_payload, failure_reason, updated_at, payload, revision
                FROM watch_import_jobs
                WHERE state IN ('completed', 'failed')
                ORDER BY updated_at DESC
                LIMIT ?
                """,
                db: db,
                bindValues: { statement in
                    try bind(limit * 2, to: statement, at: 1)
                },
                read: { try decodeWatchImportJob($0) }
            )
            for job in terminalJobs {
                let lookupID = job.sessionID ?? job.captureID
                guard summariesByID[job.captureID] == nil, summariesByID[lookupID] == nil else {
                    continue
                }
                // Exclude captures that already have ANY recording_sessions row
                // (including soft-deleted tombstones) so deleted Watch notes/meetings
                // never resurface in Watch history.
                let hasAnySessionRow = try queryRows(
                    "SELECT 1 FROM recording_sessions WHERE id = ? OR id = ? LIMIT 1",
                    db: db,
                    bindValues: { statement in
                        try bind(job.captureID.uuidString, to: statement, at: 1)
                        try bind(lookupID.uuidString, to: statement, at: 2)
                    },
                    read: { _ in true }
                ).first ?? false
                guard !hasAnySessionRow else { continue }
                let kind = RecordingSessionKind(rawValue: job.kind) ?? .quickDictation
                let source = SyncOrigin.isWatchSource(job.source) ? job.source.lowercased() : "watch"
                summariesByID[job.captureID] = PersistedWatchHistorySummary(
                    captureID: job.captureID,
                    kind: kind,
                    source: source,
                    isCompleted: job.state == "completed",
                    resolvedTitle: kind.title,
                    durationSeconds: 0,
                    wordCount: 0,
                    transcriptPreview: "",
                    failureReason: job.state == "failed" ? job.failureReason : nil,
                    updatedAt: job.updatedAt
                )
            }

            return summariesByID.values
                .sorted { $0.updatedAt > $1.updatedAt }
                .prefix(limit)
                .map { $0 }
        }
    }

    private func decodeWatchImportJob(_ statement: OpaquePointer) throws -> PersistedWatchImportJob {
        guard let idString = sqliteColumnString(statement, 0),
              let captureID = UUID(uuidString: idString),
              let kind = sqliteColumnString(statement, 1),
              let source = sqliteColumnString(statement, 2),
              let state = sqliteColumnString(statement, 3)
        else {
            throw SharedStoreDatabaseError.stepFailed("Invalid watch_import_jobs row")
        }
        let expectedCount: Int? = sqlite3_column_type(statement, 4) != SQLITE_NULL
            ? Int(sqlite3_column_int64(statement, 4))
            : nil
        let sessionID = sqliteColumnString(statement, 5).flatMap(UUID.init(uuidString:))
        return PersistedWatchImportJob(
            captureID: captureID,
            kind: kind,
            source: source,
            state: state,
            expectedSegmentCount: expectedCount,
            sessionID: sessionID,
            manifestPayload: sqliteColumnData(statement, 6),
            resultPayload: sqliteColumnData(statement, 7),
            failureReason: sqliteColumnString(statement, 8),
            updatedAt: Date(timeIntervalSince1970: sqlite3_column_double(statement, 9)),
            revision: sqlite3_column_int64(statement, 11),
            payload: sqliteColumnData(statement, 10) ?? Data()
        )
    }

    @discardableResult
    func requeueDictationsWithRecoverableTimingIfNeeded(repairKey: String) throws -> Int {
        try withDatabase { db in
            var requeued = 0
            try transaction(db: db) {
                let alreadyRepaired = try queryRows(
                    "SELECT 1 FROM cloud_sync_state WHERE key = ? LIMIT 1",
                    db: db
                ) { statement in
                    try bind(repairKey, to: statement, at: 1)
                } read: { _ in true }.first ?? false
                guard !alreadyRepaired else { return }

                try execute(
                    """
                    UPDATE result_history
                    SET sync_dirty = 1
                    WHERE cloud_record_name IS NOT NULL
                      AND deleted_at IS NULL
                      AND session_id IN (
                          SELECT id
                          FROM recording_sessions
                          WHERE started_at IS NOT NULL
                            AND ended_at IS NOT NULL
                            AND ended_at > started_at
                      )
                    """,
                    db: db
                ) { _ in }
                requeued = Int(sqlite3_changes(db))

                try execute(
                    """
                    INSERT INTO cloud_sync_state (key, value, updated_at)
                    VALUES (?, ?, ?)
                    """,
                    db: db
                ) { statement in
                    try bind(repairKey, to: statement, at: 1)
                    try bind(Data([1]), to: statement, at: 2)
                    try bind(Date().timeIntervalSince1970, to: statement, at: 3)
                }
            }
            return requeued
        }
    }

    func textRecordsNeedingSync(limit: Int = 200) throws -> [SyncTextRecord] {
        try withDatabase { db in
            var records: [SyncTextRecord] = []
            let dictationRows = try queryRows(
                """
                SELECT r.cloud_record_name, r.text, r.engine_identifier, r.created_at, r.updated_at,
                       r.deleted_at, r.cloud_change_tag, r.cloud_system_fields, r.payload,
                       s.started_at, s.ended_at
                FROM result_history r
                LEFT JOIN recording_sessions s ON s.id = r.session_id
                WHERE r.sync_dirty = 1 AND r.cloud_record_name IS NOT NULL
                ORDER BY r.updated_at DESC
                LIMIT ?
                """,
                db: db
            ) { statement in
                try bind(limit, to: statement, at: 1)
            } read: { statement in
                syncDictationRecord(statement)
            }
            records.append(contentsOf: dictationRows)

            let remaining = max(limit - records.count, 0)
            guard remaining > 0 else { return records }

            let meetingRows = try queryRows(
                """
                SELECT \(Self.syncMeetingDetailedColumns)
                FROM recording_sessions s
                LEFT JOIN transcripts t ON t.session_id = s.id
                WHERE (s.sync_dirty = 1 OR t.sync_dirty = 1)
                  AND s.cloud_record_name IS NOT NULL
                  AND s.kind = ?
                  AND (s.deleted_at IS NOT NULL OR s.phase IN ('completed', 'failed', 'cancelled'))
                ORDER BY MAX(s.updated_at, COALESCE(t.updated_at, 0), s.manual_notes_updated_at) DESC
                LIMIT ?
                """,
                db: db
            ) { statement in
                try bind(RecordingSessionKind.meeting.rawValue, to: statement, at: 1)
                try bind(remaining, to: statement, at: 2)
            } read: { syncMeetingRecord($0, layout: Self.syncMeetingDetailedLayout) }
            records.append(contentsOf: meetingRows)
            return records
        }
    }

    func textRecordsForSyncMigration(limit: Int = 5_000) throws -> [SyncTextRecord] {
        try withDatabase { db in
            var records: [SyncTextRecord] = []
            let dictationRows = try queryRows(
                """
                SELECT r.cloud_record_name, r.text, r.engine_identifier, r.created_at, r.updated_at,
                       r.deleted_at, r.cloud_change_tag, r.cloud_system_fields, r.payload,
                       s.started_at, s.ended_at
                FROM result_history r
                LEFT JOIN recording_sessions s ON s.id = r.session_id
                WHERE r.cloud_record_name IS NOT NULL
                ORDER BY r.updated_at DESC
                LIMIT ?
                """,
                db: db
            ) { statement in
                try bind(limit, to: statement, at: 1)
            } read: { statement in
                syncDictationRecord(statement)
            }
            records.append(contentsOf: dictationRows)

            let remaining = max(limit - records.count, 0)
            guard remaining > 0 else { return records }

            let meetingRows = try queryRows(
                """
                SELECT \(Self.syncMeetingDetailedColumns)
                FROM recording_sessions s
                LEFT JOIN transcripts t ON t.session_id = s.id
                WHERE s.cloud_record_name IS NOT NULL
                  AND s.kind = ?
                ORDER BY MAX(s.updated_at, COALESCE(t.updated_at, 0), s.manual_notes_updated_at) DESC
                LIMIT ?
                """,
                db: db
            ) { statement in
                try bind(RecordingSessionKind.meeting.rawValue, to: statement, at: 1)
                try bind(remaining, to: statement, at: 2)
            } read: { syncMeetingRecord($0, layout: Self.syncMeetingDetailedLayout) }
            records.append(contentsOf: meetingRows)
            return records
        }
    }

    func textRecordNamesRequiringAccountVerification() throws -> Set<String> {
        try withDatabase { db in
            let names = try queryRows(
                """
                SELECT cloud_record_name
                FROM result_history
                WHERE cloud_record_name IS NOT NULL
                  AND (
                      cloud_change_tag IS NOT NULL
                      OR cloud_system_fields IS NOT NULL
                      OR last_synced_at IS NOT NULL
                      OR sync_dirty = 0
                  )
                UNION
                SELECT cloud_record_name
                FROM recording_sessions
                WHERE cloud_record_name IS NOT NULL
                  AND kind = ?
                  AND (
                      cloud_change_tag IS NOT NULL
                      OR cloud_system_fields IS NOT NULL
                      OR last_synced_at IS NOT NULL
                      OR sync_dirty = 0
                  )
                """,
                db: db
            ) { statement in
                try bind(RecordingSessionKind.meeting.rawValue, to: statement, at: 1)
            } read: { statement in
                sqliteColumnString(statement, 0)
            }
            return Set(names.compactMap { $0 })
        }
    }

    @discardableResult
    func upsertSyncedTextRecord(_ record: SyncTextRecord) throws -> Bool {
        try !upsertSyncedTextRecords([record]).isEmpty
    }

    @discardableResult
    func upsertSyncedTextRecords(_ records: [SyncTextRecord]) throws -> [SyncTextRecord] {
        guard !records.isEmpty else { return [] }
        return try withDatabase { db in
            var applied: [SyncTextRecord] = []
            try transaction(db: db) {
                for record in records {
                    let didApply: Bool
                    switch record.kind {
                    case .dictation:
                        didApply = try upsertSyncedDictation(record, db: db)
                    case .meeting:
                        didApply = try upsertSyncedMeeting(record, db: db)
                    }
                    if didApply { applied.append(record) }
                }
            }
            return applied
        }
    }

    @discardableResult
    func markTextRecordSynced(
        kind: SyncTextRecordKind,
        recordName: String,
        changeTag: String?,
        systemFields: Data?,
        recordUpdatedAt: Date,
        syncedAt: Date
    ) throws -> Bool {
        try withDatabase { db in
            let uploadedAt = recordUpdatedAt.timeIntervalSince1970
            let now = syncedAt.timeIntervalSince1970
            var didAcknowledge = false
            try transaction(db: db) {
                switch kind {
                case .dictation:
                    try execute(
                        """
                        UPDATE result_history
                        SET cloud_change_tag = ?, cloud_system_fields = ?, last_synced_at = ?, sync_dirty = 0
                        WHERE cloud_record_name = ? AND updated_at <= ?
                        """,
                        db: db
                    ) { statement in
                        try bind(changeTag, to: statement, at: 1)
                        try bind(systemFields, to: statement, at: 2)
                        try bind(now, to: statement, at: 3)
                        try bind(recordName, to: statement, at: 4)
                        try bind(uploadedAt, to: statement, at: 5)
                    }
                    didAcknowledge = sqlite3_changes(db) > 0

                case .meeting:
                    let sessionID = try queryRows(
                        """
                        SELECT s.id
                        FROM recording_sessions s
                        WHERE s.cloud_record_name = ?
                          AND s.updated_at <= ?
                          AND s.manual_notes_updated_at <= ?
                          AND NOT EXISTS (
                              SELECT 1 FROM transcripts t
                              WHERE t.session_id = s.id AND t.updated_at > ?
                          )
                        LIMIT 1
                        """,
                        db: db
                    ) { statement in
                        try bind(recordName, to: statement, at: 1)
                        try bind(uploadedAt, to: statement, at: 2)
                        try bind(uploadedAt, to: statement, at: 3)
                        try bind(uploadedAt, to: statement, at: 4)
                    } read: { statement in
                        sqliteColumnString(statement, 0)
                    }.first ?? nil
                    guard let sessionID else { return }

                    try execute(
                        """
                        UPDATE recording_sessions
                        SET cloud_change_tag = ?, cloud_system_fields = ?, last_synced_at = ?, sync_dirty = 0
                        WHERE id = ?
                        """,
                        db: db
                    ) { statement in
                        try bind(changeTag, to: statement, at: 1)
                        try bind(systemFields, to: statement, at: 2)
                        try bind(now, to: statement, at: 3)
                        try bind(sessionID, to: statement, at: 4)
                    }
                    try execute(
                        """
                        UPDATE transcripts
                        SET cloud_change_tag = ?, last_synced_at = ?, sync_dirty = 0
                        WHERE session_id = ?
                        """,
                        db: db
                    ) { statement in
                        try bind(changeTag, to: statement, at: 1)
                        try bind(now, to: statement, at: 2)
                        try bind(sessionID, to: statement, at: 3)
                    }
                    didAcknowledge = true
                }
            }
            return didAcknowledge
        }
    }

    func updateTextRecordCloudMetadata(
        kind: SyncTextRecordKind,
        recordName: String,
        changeTag: String?,
        systemFields: Data?
    ) throws {
        try withDatabase { db in
            let table = kind == .dictation ? "result_history" : "recording_sessions"
            try execute(
                """
                UPDATE \(table)
                SET cloud_change_tag = ?, cloud_system_fields = ?
                WHERE cloud_record_name = ?
                """,
                db: db
            ) { statement in
                try bind(changeTag, to: statement, at: 1)
                try bind(systemFields, to: statement, at: 2)
                try bind(recordName, to: statement, at: 3)
            }
        }
    }

    func resetTextRecordCloudMetadataForZoneRecreation() throws {
        try withDatabase { db in
            try transaction(db: db) {
                try exec(
                    """
                    UPDATE result_history
                    SET cloud_change_tag = NULL,
                        cloud_system_fields = NULL,
                        last_synced_at = NULL,
                        sync_dirty = 1
                    WHERE cloud_record_name IS NOT NULL
                    """,
                    db: db
                )
                try exec(
                    """
                    UPDATE recording_sessions
                    SET cloud_change_tag = NULL,
                        cloud_system_fields = NULL,
                        last_synced_at = NULL,
                        sync_dirty = 1
                    WHERE cloud_record_name IS NOT NULL
                      AND (deleted_at IS NOT NULL OR phase IN ('completed', 'failed', 'cancelled'))
                    """,
                    db: db
                )
                try exec(Self.requeueSettingsSyncItemsSQL, db: db)
                try exec(
                    """
                    UPDATE transcripts
                    SET cloud_change_tag = NULL,
                        last_synced_at = NULL,
                        sync_dirty = 1
                    WHERE session_id IN (
                        SELECT id FROM recording_sessions
                        WHERE cloud_record_name IS NOT NULL
                          AND (deleted_at IS NOT NULL OR phase IN ('completed', 'failed', 'cancelled'))
                    )
                    """,
                    db: db
                )
            }
        }
    }

    private func withDatabase<T>(_ body: (OpaquePointer) throws -> T) throws -> T {
        let access = try SharedStoreDatabaseAccess.begin()
        defer { access.finish() }
        var database: OpaquePointer?
        let flags = SQLITE_OPEN_CREATE | SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX
        guard sqlite3_open_v2(databaseURL.path, &database, flags, nil) == SQLITE_OK,
              let database else {
            let message = database.map { sqlite3ErrorMessage($0) } ?? "unknown error"
            if let database {
                sqlite3_close(database)
            }
            throw SharedStoreDatabaseError.openFailed(message)
        }
        try access.attach(database)

        try configure(database)
        try ensureInitialized(database)

        return try body(database)
    }

    private func configure(_ db: OpaquePointer) throws {
        try exec("PRAGMA busy_timeout = 5000", db: db)
        try exec("PRAGMA journal_mode = WAL", db: db)
        try exec("PRAGMA synchronous = NORMAL", db: db)
        try exec("PRAGMA foreign_keys = ON", db: db)
    }

    private func ensureInitialized(_ db: OpaquePointer) throws {
        Self.initializationLock.lock()
        defer { Self.initializationLock.unlock() }

        guard !Self.initializedDatabasePaths.contains(databaseURL.path) else { return }

        try exec(Self.schemaSQL, db: db)
        try migrateSchemaIfNeeded(db)
        try migrateLegacyJSONIfNeeded(db)
        try backfillNormalizedColumns(db)
        try setUserVersion(Self.schemaVersion, db: db)

        Self.initializedDatabasePaths.insert(databaseURL.path)
    }

    private func migrateSchemaIfNeeded(_ db: OpaquePointer) throws {
        _ = try userVersion(db)

        let migrations: [(table: String, column: String, sql: String)] = [
            ("result_history", "session_id", "ALTER TABLE result_history ADD COLUMN session_id TEXT"),
            ("result_history", "text", "ALTER TABLE result_history ADD COLUMN text TEXT NOT NULL DEFAULT ''"),
            ("result_history", "engine_identifier", "ALTER TABLE result_history ADD COLUMN engine_identifier TEXT NOT NULL DEFAULT ''"),
            ("result_history", "updated_at", "ALTER TABLE result_history ADD COLUMN updated_at REAL NOT NULL DEFAULT 0"),
            ("result_history", "deleted_at", "ALTER TABLE result_history ADD COLUMN deleted_at REAL"),
            ("result_history", "cloud_record_name", "ALTER TABLE result_history ADD COLUMN cloud_record_name TEXT"),
            ("result_history", "cloud_change_tag", "ALTER TABLE result_history ADD COLUMN cloud_change_tag TEXT"),
            ("result_history", "cloud_system_fields", "ALTER TABLE result_history ADD COLUMN cloud_system_fields BLOB"),
            ("result_history", "last_synced_at", "ALTER TABLE result_history ADD COLUMN last_synced_at REAL"),
            ("result_history", "sync_dirty", "ALTER TABLE result_history ADD COLUMN sync_dirty INTEGER NOT NULL DEFAULT 1"),

            ("recording_sessions", "title", "ALTER TABLE recording_sessions ADD COLUMN title TEXT"),
            ("recording_sessions", "started_at", "ALTER TABLE recording_sessions ADD COLUMN started_at REAL"),
            ("recording_sessions", "ended_at", "ALTER TABLE recording_sessions ADD COLUMN ended_at REAL"),
            ("recording_sessions", "audio_file_name", "ALTER TABLE recording_sessions ADD COLUMN audio_file_name TEXT"),
            ("recording_sessions", "keeps_audio_recording", "ALTER TABLE recording_sessions ADD COLUMN keeps_audio_recording INTEGER NOT NULL DEFAULT 0"),
            ("recording_sessions", "transcript_id", "ALTER TABLE recording_sessions ADD COLUMN transcript_id TEXT"),
            ("recording_sessions", "engine_identifier", "ALTER TABLE recording_sessions ADD COLUMN engine_identifier TEXT"),
            ("recording_sessions", "manual_notes", "ALTER TABLE recording_sessions ADD COLUMN manual_notes TEXT"),
            ("recording_sessions", "manual_notes_updated_at", "ALTER TABLE recording_sessions ADD COLUMN manual_notes_updated_at REAL NOT NULL DEFAULT 0"),
            ("recording_sessions", "error_message", "ALTER TABLE recording_sessions ADD COLUMN error_message TEXT"),
            ("recording_sessions", "updated_at", "ALTER TABLE recording_sessions ADD COLUMN updated_at REAL NOT NULL DEFAULT 0"),
            ("recording_sessions", "deleted_at", "ALTER TABLE recording_sessions ADD COLUMN deleted_at REAL"),
            ("recording_sessions", "cloud_record_name", "ALTER TABLE recording_sessions ADD COLUMN cloud_record_name TEXT"),
            ("recording_sessions", "cloud_change_tag", "ALTER TABLE recording_sessions ADD COLUMN cloud_change_tag TEXT"),
            ("recording_sessions", "cloud_system_fields", "ALTER TABLE recording_sessions ADD COLUMN cloud_system_fields BLOB"),
            ("recording_sessions", "last_synced_at", "ALTER TABLE recording_sessions ADD COLUMN last_synced_at REAL"),
            ("recording_sessions", "sync_dirty", "ALTER TABLE recording_sessions ADD COLUMN sync_dirty INTEGER NOT NULL DEFAULT 1"),

            ("transcripts", "text", "ALTER TABLE transcripts ADD COLUMN text TEXT NOT NULL DEFAULT ''"),
            ("transcripts", "speaker_transcript", "ALTER TABLE transcripts ADD COLUMN speaker_transcript TEXT"),
            ("transcripts", "summary_text", "ALTER TABLE transcripts ADD COLUMN summary_text TEXT"),
            ("transcripts", "diarization_state", "ALTER TABLE transcripts ADD COLUMN diarization_state TEXT NOT NULL DEFAULT 'notStarted'"),
            ("transcripts", "diarization_error_message", "ALTER TABLE transcripts ADD COLUMN diarization_error_message TEXT"),
            ("transcripts", "summary_state", "ALTER TABLE transcripts ADD COLUMN summary_state TEXT NOT NULL DEFAULT 'notStarted'"),
            ("transcripts", "summary_backend", "ALTER TABLE transcripts ADD COLUMN summary_backend TEXT"),
            ("transcripts", "summary_model", "ALTER TABLE transcripts ADD COLUMN summary_model TEXT"),
            ("transcripts", "summary_error_message", "ALTER TABLE transcripts ADD COLUMN summary_error_message TEXT"),
            ("transcripts", "updated_at", "ALTER TABLE transcripts ADD COLUMN updated_at REAL NOT NULL DEFAULT 0"),
            ("transcripts", "deleted_at", "ALTER TABLE transcripts ADD COLUMN deleted_at REAL"),
            ("transcripts", "cloud_record_name", "ALTER TABLE transcripts ADD COLUMN cloud_record_name TEXT"),
            ("transcripts", "cloud_change_tag", "ALTER TABLE transcripts ADD COLUMN cloud_change_tag TEXT"),
            ("transcripts", "last_synced_at", "ALTER TABLE transcripts ADD COLUMN last_synced_at REAL"),
            ("transcripts", "sync_dirty", "ALTER TABLE transcripts ADD COLUMN sync_dirty INTEGER NOT NULL DEFAULT 1"),

            ("custom_words", "replacement", "ALTER TABLE custom_words ADD COLUMN replacement TEXT"),
            ("custom_words", "matching_threshold", "ALTER TABLE custom_words ADD COLUMN matching_threshold REAL NOT NULL DEFAULT 0.85"),
            ("custom_words", "updated_at", "ALTER TABLE custom_words ADD COLUMN updated_at REAL NOT NULL DEFAULT 0"),
            ("custom_words", "deleted_at", "ALTER TABLE custom_words ADD COLUMN deleted_at REAL"),
            ("custom_words", "cloud_record_name", "ALTER TABLE custom_words ADD COLUMN cloud_record_name TEXT"),
            ("custom_words", "cloud_change_tag", "ALTER TABLE custom_words ADD COLUMN cloud_change_tag TEXT"),
            ("custom_words", "last_synced_at", "ALTER TABLE custom_words ADD COLUMN last_synced_at REAL"),
            ("custom_words", "sync_dirty", "ALTER TABLE custom_words ADD COLUMN sync_dirty INTEGER NOT NULL DEFAULT 1"),

            ("watch_import_jobs", "revision", "ALTER TABLE watch_import_jobs ADD COLUMN revision INTEGER NOT NULL DEFAULT 0")
        ]

        var columnCache: [String: Set<String>] = [:]
        for migration in migrations {
            let columns = try columnCache[migration.table] ?? tableColumns(migration.table, db: db)
            columnCache[migration.table] = columns
            if !columns.contains(migration.column) {
                try exec(migration.sql, db: db)
                columnCache[migration.table]?.insert(migration.column)
            }
        }

        try ensureSyncIndexes(db)
    }

    private func ensureSyncIndexes(_ db: OpaquePointer) throws {
        try exec(
            "CREATE UNIQUE INDEX IF NOT EXISTS idx_result_history_cloud_record_name ON result_history(cloud_record_name)",
            db: db
        )
        try exec(
            "CREATE UNIQUE INDEX IF NOT EXISTS idx_recording_sessions_cloud_record_name ON recording_sessions(cloud_record_name)",
            db: db
        )
        try exec(
            "CREATE UNIQUE INDEX IF NOT EXISTS idx_transcripts_cloud_record_name ON transcripts(cloud_record_name)",
            db: db
        )
    }

    private func tableColumns(_ table: String, db: OpaquePointer) throws -> Set<String> {
        var columns: Set<String> = []
        try forEachRow("PRAGMA table_info(\(table))", db: db) { statement in
            if let name = sqliteColumnString(statement, 1) {
                columns.insert(name)
            }
        }
        return columns
    }

    private func backfillNormalizedColumns(_ db: OpaquePointer) throws {
        try backfillResults(db)
        try backfillSessions(db)
        try backfillTranscripts(db)
        try backfillCustomWords(db)
    }

    private func backfillResults(_ db: OpaquePointer) throws {
        try forEachRow("SELECT request_id, id, created_at, payload FROM result_history", db: db) { statement in
            let requestID = sqliteColumnString(statement, 0)
            let fallbackID = sqliteColumnString(statement, 1)
            let fallbackCreatedAt = sqlite3_column_double(statement, 2)
            let payload = sqliteColumnData(statement, 3)
            let result = payload.flatMap { try? decoder.decode(DictationResult.self, from: $0) }
            let id = result?.id.uuidString ?? fallbackID ?? requestID
            let createdAt = result?.createdAt.timeIntervalSince1970 ?? fallbackCreatedAt
            try execute(
                """
                UPDATE result_history
                SET id = COALESCE(NULLIF(id, ''), ?),
                    session_id = COALESCE(session_id, ?),
                    text = CASE WHEN text = '' THEN ? ELSE text END,
                    engine_identifier = CASE WHEN engine_identifier = '' THEN ? ELSE engine_identifier END,
                    created_at = ?,
                    updated_at = CASE WHEN updated_at = 0 THEN ? ELSE updated_at END,
                    cloud_record_name = COALESCE(NULLIF(cloud_record_name, ''), ?),
                    sync_dirty = COALESCE(sync_dirty, 1)
                WHERE request_id = ?
                """,
                db: db
            ) { update in
                try bind(id, to: update, at: 1)
                try bind(result?.sessionID?.uuidString, to: update, at: 2)
                try bind(result?.text ?? "", to: update, at: 3)
                try bind(result?.engineIdentifier ?? "", to: update, at: 4)
                try bind(createdAt, to: update, at: 5)
                try bind(createdAt, to: update, at: 6)
                try bind(id, to: update, at: 7)
                try bind(requestID, to: update, at: 8)
            }
        }
    }

    private func backfillSessions(_ db: OpaquePointer) throws {
        try forEachRow("SELECT id, created_at, payload FROM recording_sessions", db: db) { statement in
            let rowID = sqliteColumnString(statement, 0)
            let fallbackCreatedAt = sqlite3_column_double(statement, 1)
            let payload = sqliteColumnData(statement, 2)
            let session = payload.flatMap { try? decoder.decode(RecordingSession.self, from: $0) }
            let id = session?.id.uuidString ?? rowID
            let createdAt = session?.createdAt.timeIntervalSince1970 ?? fallbackCreatedAt
            try execute(
                """
                UPDATE recording_sessions
                SET request_id = COALESCE(request_id, ?),
                    kind = CASE WHEN kind = '' THEN ? ELSE kind END,
                    title = COALESCE(title, ?),
                    phase = CASE WHEN phase = '' THEN ? ELSE phase END,
                    created_at = ?,
                    started_at = COALESCE(started_at, ?),
                    ended_at = COALESCE(ended_at, ?),
                    audio_file_name = COALESCE(audio_file_name, ?),
                    keeps_audio_recording = ?,
                    transcript_id = COALESCE(transcript_id, ?),
                    engine_identifier = COALESCE(engine_identifier, ?),
                    manual_notes = COALESCE(manual_notes, ?),
                    manual_notes_updated_at = CASE
                        WHEN manual_notes_updated_at = 0 AND manual_notes IS NOT NULL THEN updated_at
                        ELSE manual_notes_updated_at
                    END,
                    error_message = COALESCE(error_message, ?),
                    updated_at = CASE WHEN updated_at = 0 THEN ? ELSE updated_at END,
                    cloud_record_name = COALESCE(NULLIF(cloud_record_name, ''), ?),
                    sync_dirty = COALESCE(sync_dirty, 1)
                WHERE id = ?
                """,
                db: db
            ) { update in
                try bind(session?.requestID?.uuidString, to: update, at: 1)
                try bind(session?.kind.rawValue ?? RecordingSessionKind.quickDictation.rawValue, to: update, at: 2)
                try bind(session?.title, to: update, at: 3)
                try bind(session?.phase.rawValue ?? RecordingSessionPhase.completed.rawValue, to: update, at: 4)
                try bind(createdAt, to: update, at: 5)
                try bind(session?.startedAt?.timeIntervalSince1970, to: update, at: 6)
                try bind(session?.endedAt?.timeIntervalSince1970, to: update, at: 7)
                try bind(session?.audioFileName, to: update, at: 8)
                try bind(session?.keepsAudioRecording == true ? 1 : 0, to: update, at: 9)
                try bind(session?.transcriptID?.uuidString, to: update, at: 10)
                try bind(session?.engineIdentifier, to: update, at: 11)
                try bind(session?.manualNotes, to: update, at: 12)
                try bind(session?.errorMessage, to: update, at: 13)
                try bind(createdAt, to: update, at: 14)
                try bind(id, to: update, at: 15)
                try bind(rowID, to: update, at: 16)
            }
        }
    }

    private func backfillTranscripts(_ db: OpaquePointer) throws {
        try forEachRow("SELECT id, created_at, engine_identifier, payload FROM transcripts", db: db) { statement in
            let rowID = sqliteColumnString(statement, 0)
            let fallbackCreatedAt = sqlite3_column_double(statement, 1)
            let fallbackEngine = sqliteColumnString(statement, 2) ?? ""
            let payload = sqliteColumnData(statement, 3)
            let transcript = payload.flatMap { try? decoder.decode(Transcript.self, from: $0) }
            let id = transcript?.id.uuidString ?? rowID
            let createdAt = transcript?.createdAt.timeIntervalSince1970 ?? fallbackCreatedAt
            try execute(
                """
                UPDATE transcripts
                SET text = CASE WHEN text = '' THEN ? ELSE text END,
                    speaker_transcript = COALESCE(speaker_transcript, ?),
                    summary_text = COALESCE(summary_text, ?),
                    created_at = ?,
                    engine_identifier = CASE WHEN engine_identifier = '' THEN ? ELSE engine_identifier END,
                    diarization_state = CASE WHEN diarization_state = '' THEN ? ELSE diarization_state END,
                    diarization_error_message = COALESCE(diarization_error_message, ?),
                    summary_state = CASE WHEN summary_state = '' THEN ? ELSE summary_state END,
                    summary_backend = COALESCE(summary_backend, ?),
                    summary_model = COALESCE(summary_model, ?),
                    summary_error_message = COALESCE(summary_error_message, ?),
                    updated_at = CASE WHEN updated_at = 0 THEN ? ELSE updated_at END,
                    cloud_record_name = COALESCE(NULLIF(cloud_record_name, ''), ?),
                    sync_dirty = COALESCE(sync_dirty, 1)
                WHERE id = ?
                """,
                db: db
            ) { update in
                try bind(transcript?.text ?? "", to: update, at: 1)
                try bind(transcript?.speakerTranscript, to: update, at: 2)
                try bind(transcript?.summaryText, to: update, at: 3)
                try bind(createdAt, to: update, at: 4)
                try bind(transcript?.engineIdentifier ?? fallbackEngine, to: update, at: 5)
                try bind(transcript?.diarizationState.rawValue ?? MeetingProcessingState.notStarted.rawValue, to: update, at: 6)
                try bind(transcript?.diarizationErrorMessage, to: update, at: 7)
                try bind(transcript?.summaryState.rawValue ?? MeetingProcessingState.notStarted.rawValue, to: update, at: 8)
                try bind(transcript?.summaryBackend, to: update, at: 9)
                try bind(transcript?.summaryModel, to: update, at: 10)
                try bind(transcript?.summaryErrorMessage, to: update, at: 11)
                try bind(createdAt, to: update, at: 12)
                try bind(id, to: update, at: 13)
                try bind(rowID, to: update, at: 14)
            }
        }
    }

    private func backfillCustomWords(_ db: OpaquePointer) throws {
        try forEachRow("SELECT id, created_at, payload FROM custom_words", db: db) { statement in
            let rowID = sqliteColumnString(statement, 0)
            let fallbackCreatedAt = sqlite3_column_double(statement, 1)
            let payload = sqliteColumnData(statement, 2)
            let customWord = payload.flatMap { try? decoder.decode(CustomWord.self, from: $0) }
            let id = customWord?.id.uuidString ?? rowID
            let createdAt = customWord?.createdAt.timeIntervalSince1970 ?? fallbackCreatedAt
            try execute(
                """
                UPDATE custom_words
                SET replacement = COALESCE(replacement, ?),
                    matching_threshold = ?,
                    created_at = ?,
                    is_enabled = ?,
                    updated_at = CASE WHEN updated_at = 0 THEN ? ELSE updated_at END,
                    cloud_record_name = COALESCE(NULLIF(cloud_record_name, ''), ?),
                    sync_dirty = COALESCE(sync_dirty, 1)
                WHERE id = ?
                """,
                db: db
            ) { update in
                try bind(customWord?.replacement, to: update, at: 1)
                try bind(customWord?.matchingThreshold ?? 0.85, to: update, at: 2)
                try bind(createdAt, to: update, at: 3)
                try bind(customWord?.isEnabled == false ? 0 : 1, to: update, at: 4)
                try bind(createdAt, to: update, at: 5)
                try bind(id, to: update, at: 6)
                try bind(rowID, to: update, at: 7)
            }
        }
    }

    private func migrateLegacyJSONIfNeeded(_ db: OpaquePointer) throws {
        guard try valueData(key: .legacyJSONMigrated, db: db) == nil else { return }

        try transaction(db: db) {
            try migrateValue(DictationRequest.self, fileName: "pending-request.json", key: .pendingRequest, db: db)
            try migrateValue(DictationCommand.self, fileName: "pending-command.json", key: .pendingCommand, db: db)
            try migrateValue(DictationStatus.self, fileName: "status.json", key: .dictationStatus, db: db)
            try migrateValue(KeyboardExtensionStatus.self, fileName: "keyboard-status.json", key: .keyboardExtensionStatus, db: db)
            try migrateValue(KeyboardRuntimeStatus.self, fileName: "keyboard-runtime-status.json", key: .keyboardRuntimeStatus, db: db)

            if let results = legacyValue([DictationResult].self, fileName: "dictation-history.json") {
                for result in results {
                    try upsertResultHistory(result, db: db)
                }
            }

            for pickup in legacyResultPickups() {
                try upsertResultPickup(pickup, db: db)
            }

            if let sessions = legacyValue([RecordingSession].self, fileName: "recording-sessions.json") {
                for session in sessions {
                    try upsertSession(session, db: db)
                }
            }

            if let transcripts = legacyValue([Transcript].self, fileName: "transcripts.json") {
                for transcript in transcripts {
                    try insertTranscript(transcript, db: db)
                }
            }

            if let customWords = legacyValue([CustomWord].self, fileName: "custom-words.json") {
                try softDeleteVisibleCustomWords(db: db)
                for customWord in customWords {
                    try insertCustomWord(customWord, db: db)
                }
                try upsertValue(try encoder.encode(true), key: .customWordsInitialized, db: db)
            }

            try upsertValue(try encoder.encode(true), key: .legacyJSONMigrated, db: db)
        }
    }

    private func migrateValue<T: Codable>(
        _ type: T.Type,
        fileName: String,
        key: SharedStoreKey,
        db: OpaquePointer
    ) throws {
        guard let value = legacyValue(type, fileName: fileName) else { return }
        try upsertValue(try encoder.encode(value), key: key, db: db)
    }

    private func legacyValue<T: Decodable>(_ type: T.Type, fileName: String) -> T? {
        let url = containerURL.appendingPathComponent(fileName)
        guard FileManager.default.fileExists(atPath: url.path),
              let data = try? Data(contentsOf: url) else {
            return nil
        }
        return try? decoder.decode(type, from: data)
    }

    private func legacyResultPickups() -> [DictationResult] {
        guard let contents = try? FileManager.default.contentsOfDirectory(
            at: containerURL,
            includingPropertiesForKeys: nil
        ) else {
            return []
        }

        return contents
            .filter { $0.lastPathComponent.hasPrefix("result-") && $0.pathExtension == "json" }
            .compactMap { url in
                guard let data = try? Data(contentsOf: url) else { return nil }
                return try? decoder.decode(DictationResult.self, from: data)
            }
    }

    private func upsertValue(_ data: Data, key: SharedStoreKey, db: OpaquePointer) throws {
        try execute(
            """
            INSERT INTO key_values (key, payload, updated_at)
            VALUES (?, ?, ?)
            ON CONFLICT(key) DO UPDATE SET payload = excluded.payload, updated_at = excluded.updated_at
            """,
            db: db
        ) { statement in
            try bind(key.rawValue, to: statement, at: 1)
            try bind(data, to: statement, at: 2)
            try bind(Date().timeIntervalSince1970, to: statement, at: 3)
        }
    }

    private func valueData(key: SharedStoreKey, db: OpaquePointer) throws -> Data? {
        try querySingleBlob("SELECT payload FROM key_values WHERE key = ? LIMIT 1", db: db) { statement in
            try bind(key.rawValue, to: statement, at: 1)
        }
    }

    private func upsertResultPickup(_ result: DictationResult, db: OpaquePointer) throws {
        try execute(
            """
            INSERT INTO result_pickups (request_id, payload, updated_at)
            VALUES (?, ?, ?)
            ON CONFLICT(request_id) DO UPDATE SET payload = excluded.payload, updated_at = excluded.updated_at
            """,
            db: db
        ) { statement in
            try bind(result.requestID.uuidString, to: statement, at: 1)
            try bind(try encoder.encode(result), to: statement, at: 2)
            try bind(Date().timeIntervalSince1970, to: statement, at: 3)
        }
    }

    private func upsertResultHistory(_ result: DictationResult, db: OpaquePointer) throws {
        let now = Date().timeIntervalSince1970
        try execute(
            """
            INSERT INTO result_history (
                id, request_id, session_id, text, engine_identifier, created_at, updated_at,
                deleted_at, cloud_record_name, cloud_change_tag, last_synced_at, sync_dirty, payload
            )
            VALUES (?, ?, ?, ?, ?, ?, ?, NULL, ?, NULL, NULL, 1, ?)
            ON CONFLICT(request_id) DO UPDATE SET
                id = excluded.id,
                session_id = excluded.session_id,
                text = excluded.text,
                engine_identifier = excluded.engine_identifier,
                created_at = excluded.created_at,
                updated_at = excluded.updated_at,
                deleted_at = NULL,
                cloud_record_name = COALESCE(NULLIF(result_history.cloud_record_name, ''), excluded.cloud_record_name),
                sync_dirty = 1,
                payload = excluded.payload
            """,
            db: db
        ) { statement in
            try bind(result.id.uuidString, to: statement, at: 1)
            try bind(result.requestID.uuidString, to: statement, at: 2)
            try bind(result.sessionID?.uuidString, to: statement, at: 3)
            try bind(result.text, to: statement, at: 4)
            try bind(result.engineIdentifier, to: statement, at: 5)
            try bind(result.createdAt.timeIntervalSince1970, to: statement, at: 6)
            try bind(now, to: statement, at: 7)
            try bind(result.id.uuidString, to: statement, at: 8)
            try bind(try encoder.encode(result), to: statement, at: 9)
        }
    }

    private func upsertSession(_ session: RecordingSession, db: OpaquePointer) throws {
        let now = Date().timeIntervalSince1970
        try execute(
            """
            INSERT INTO recording_sessions (
                id, request_id, kind, title, phase, created_at, started_at, ended_at,
                audio_file_name, keeps_audio_recording, transcript_id, engine_identifier,
                manual_notes, manual_notes_updated_at, error_message, updated_at, deleted_at, cloud_record_name, cloud_change_tag,
                last_synced_at, sync_dirty, payload
            )
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, NULL, ?, NULL, NULL, 1, ?)
            ON CONFLICT(id) DO UPDATE SET
                request_id = excluded.request_id,
                kind = excluded.kind,
                title = excluded.title,
                phase = excluded.phase,
                created_at = excluded.created_at,
                started_at = excluded.started_at,
                ended_at = excluded.ended_at,
                audio_file_name = excluded.audio_file_name,
                keeps_audio_recording = excluded.keeps_audio_recording,
                transcript_id = excluded.transcript_id,
                engine_identifier = excluded.engine_identifier,
                manual_notes = excluded.manual_notes,
                manual_notes_updated_at = CASE
                    WHEN excluded.manual_notes IS NOT recording_sessions.manual_notes THEN excluded.manual_notes_updated_at
                    ELSE recording_sessions.manual_notes_updated_at
                END,
                error_message = excluded.error_message,
                updated_at = excluded.updated_at,
                deleted_at = NULL,
                cloud_record_name = COALESCE(NULLIF(recording_sessions.cloud_record_name, ''), excluded.cloud_record_name),
                sync_dirty = 1,
                payload = excluded.payload
            """,
            db: db
        ) { statement in
            try bind(session.id.uuidString, to: statement, at: 1)
            try bind(session.requestID?.uuidString, to: statement, at: 2)
            try bind(session.kind.rawValue, to: statement, at: 3)
            try bind(session.title, to: statement, at: 4)
            try bind(session.phase.rawValue, to: statement, at: 5)
            try bind(session.createdAt.timeIntervalSince1970, to: statement, at: 6)
            try bind(session.startedAt?.timeIntervalSince1970, to: statement, at: 7)
            try bind(session.endedAt?.timeIntervalSince1970, to: statement, at: 8)
            try bind(session.audioFileName, to: statement, at: 9)
            try bind(session.keepsAudioRecording ? 1 : 0, to: statement, at: 10)
            try bind(session.transcriptID?.uuidString, to: statement, at: 11)
            try bind(session.engineIdentifier, to: statement, at: 12)
            try bind(session.manualNotes, to: statement, at: 13)
            try bind(session.manualNotes == nil ? 0 : now, to: statement, at: 14)
            try bind(session.errorMessage, to: statement, at: 15)
            try bind(now, to: statement, at: 16)
            try bind(session.cloudRecordName ?? session.id.uuidString, to: statement, at: 17)
            try bind(try encoder.encode(session), to: statement, at: 18)
        }
    }

    @discardableResult
    func updateMeetingManualNotes(sessionID: UUID, manualNotes: String) throws -> Bool {
        try withDatabase { db in
            var didUpdate = false
            try transaction(db: db) {
                guard let data = try querySingleBlob(
                    "SELECT payload FROM recording_sessions WHERE id = ? AND deleted_at IS NULL LIMIT 1",
                    db: db,
                    bindValues: { statement in
                        try bind(sessionID.uuidString, to: statement, at: 1)
                    }
                ) else {
                    return
                }

                var session = try decoder.decode(RecordingSession.self, from: data)
                guard session.kind == .meeting else { return }
                session.manualNotes = manualNotes
                let now = Date().timeIntervalSince1970
                try execute(
                    """
                    UPDATE recording_sessions
                    SET manual_notes = ?, manual_notes_updated_at = ?, updated_at = ?, sync_dirty = 1, payload = ?
                    WHERE id = ? AND deleted_at IS NULL
                    """,
                    db: db
                ) { statement in
                    try bind(manualNotes, to: statement, at: 1)
                    try bind(now, to: statement, at: 2)
                    try bind(now, to: statement, at: 3)
                    try bind(try encoder.encode(session), to: statement, at: 4)
                    try bind(sessionID.uuidString, to: statement, at: 5)
                }
                didUpdate = true
            }
            return didUpdate
        }
    }

    private func insertTranscript(_ transcript: Transcript, db: OpaquePointer) throws {
        let now = Date().timeIntervalSince1970
        try execute(
            """
            INSERT INTO transcripts (
                id, session_id, text, speaker_transcript, summary_text, created_at,
                engine_identifier, diarization_state, diarization_error_message,
                summary_state, summary_backend, summary_model, summary_error_message,
                updated_at, deleted_at, cloud_record_name, cloud_change_tag, last_synced_at,
                sync_dirty, payload
            )
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, NULL, ?, NULL, NULL, 1, ?)
            """,
            db: db
        ) { statement in
            try bind(transcript.id.uuidString, to: statement, at: 1)
            try bind(transcript.sessionID.uuidString, to: statement, at: 2)
            try bind(transcript.text, to: statement, at: 3)
            try bind(transcript.speakerTranscript, to: statement, at: 4)
            try bind(transcript.summaryText, to: statement, at: 5)
            try bind(transcript.createdAt.timeIntervalSince1970, to: statement, at: 6)
            try bind(transcript.engineIdentifier, to: statement, at: 7)
            try bind(transcript.diarizationState.rawValue, to: statement, at: 8)
            try bind(transcript.diarizationErrorMessage, to: statement, at: 9)
            try bind(transcript.summaryState.rawValue, to: statement, at: 10)
            try bind(transcript.summaryBackend, to: statement, at: 11)
            try bind(transcript.summaryModel, to: statement, at: 12)
            try bind(transcript.summaryErrorMessage, to: statement, at: 13)
            try bind(now, to: statement, at: 14)
            try bind(transcript.id.uuidString, to: statement, at: 15)
            try bind(try encoder.encode(transcript), to: statement, at: 16)
        }
    }

    private func insertCustomWord(_ customWord: CustomWord, db: OpaquePointer) throws {
        let now = Date().timeIntervalSince1970
        try execute(
            """
            INSERT INTO custom_words (
                id, word, replacement, matching_threshold, created_at, is_enabled,
                updated_at, deleted_at, cloud_record_name, cloud_change_tag,
                last_synced_at, sync_dirty, payload
            )
            VALUES (?, ?, ?, ?, ?, ?, ?, NULL, ?, NULL, NULL, 1, ?)
            ON CONFLICT(id) DO UPDATE SET
                word = excluded.word,
                replacement = excluded.replacement,
                matching_threshold = excluded.matching_threshold,
                created_at = excluded.created_at,
                is_enabled = excluded.is_enabled,
                updated_at = excluded.updated_at,
                deleted_at = NULL,
                cloud_record_name = excluded.cloud_record_name,
                sync_dirty = 1,
                payload = excluded.payload
            """,
            db: db
        ) { statement in
            try bind(customWord.id.uuidString, to: statement, at: 1)
            try bind(customWord.word, to: statement, at: 2)
            try bind(customWord.replacement, to: statement, at: 3)
            try bind(customWord.matchingThreshold, to: statement, at: 4)
            try bind(customWord.createdAt.timeIntervalSince1970, to: statement, at: 5)
            try bind(customWord.isEnabled ? 1 : 0, to: statement, at: 6)
            try bind(now, to: statement, at: 7)
            try bind(customWord.id.uuidString, to: statement, at: 8)
            try bind(try encoder.encode(customWord), to: statement, at: 9)
        }
    }

    private func softDeleteVisibleCustomWords(db: OpaquePointer) throws {
        let now = Date().timeIntervalSince1970
        try execute(
            """
            UPDATE custom_words
            SET deleted_at = ?, updated_at = ?, sync_dirty = 1
            WHERE deleted_at IS NULL
            """,
            db: db
        ) { statement in
            try bind(now, to: statement, at: 1)
            try bind(now, to: statement, at: 2)
        }
    }

    private func upsertSyncedDictation(_ record: SyncTextRecord, db: OpaquePointer) throws -> Bool {
        if let local = try localSyncMetadata(
            table: "result_history",
            recordName: record.id,
            db: db
        ) {
            let remoteUpdatedAt = record.updatedAt.timeIntervalSince1970
            if local.updatedAt > remoteUpdatedAt
                || (local.updatedAt == remoteUpdatedAt && local.isDirty) {
                return false
            }
        }

        let existingLink = try queryRows(
            "SELECT id, request_id, session_id FROM result_history WHERE cloud_record_name = ? LIMIT 1",
            db: db
        ) { statement in
            try bind(record.id, to: statement, at: 1)
        } read: { statement in
            (
                id: sqliteColumnString(statement, 0),
                requestID: sqliteColumnString(statement, 1),
                sessionID: sqliteColumnString(statement, 2)
            )
        }.first ?? nil

        let resultID = existingLink?.id.flatMap(UUID.init(uuidString:)) ?? UUID(uuidString: record.id) ?? UUID()
        let requestID = existingLink?.requestID.flatMap(UUID.init(uuidString:)) ?? resultID
        let sessionID = existingLink?.sessionID.flatMap(UUID.init(uuidString:))
        let result = DictationResult(
            id: resultID,
            requestID: requestID,
            sessionID: sessionID,
            text: record.text,
            createdAt: record.createdAt,
            engineIdentifier: record.engineIdentifier ?? "icloud",
            source: Self.resolvedSyncedSource(
                source: record.source,
                localSource: record.localSource,
                fallback: nil
            )
        )
        try execute(
            """
            INSERT INTO result_history (
                id, request_id, session_id, text, engine_identifier, created_at, updated_at,
                deleted_at, cloud_record_name, cloud_change_tag, cloud_system_fields,
                last_synced_at, sync_dirty, payload
            )
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, 0, ?)
            ON CONFLICT(cloud_record_name) DO UPDATE SET
                id = excluded.id,
                request_id = excluded.request_id,
                session_id = COALESCE(result_history.session_id, excluded.session_id),
                text = excluded.text,
                engine_identifier = excluded.engine_identifier,
                created_at = excluded.created_at,
                updated_at = excluded.updated_at,
                deleted_at = excluded.deleted_at,
                cloud_record_name = excluded.cloud_record_name,
                cloud_change_tag = excluded.cloud_change_tag,
                cloud_system_fields = excluded.cloud_system_fields,
                last_synced_at = excluded.last_synced_at,
                sync_dirty = 0,
                payload = excluded.payload
            """,
            db: db
        ) { statement in
            try bind(resultID.uuidString, to: statement, at: 1)
            try bind(requestID.uuidString, to: statement, at: 2)
            try bind(sessionID?.uuidString, to: statement, at: 3)
            try bind(record.text, to: statement, at: 4)
            try bind(record.engineIdentifier ?? "icloud", to: statement, at: 5)
            try bind(record.createdAt.timeIntervalSince1970, to: statement, at: 6)
            try bind(record.updatedAt.timeIntervalSince1970, to: statement, at: 7)
            try bind(record.isDeleted ? record.updatedAt.timeIntervalSince1970 : nil, to: statement, at: 8)
            try bind(record.id, to: statement, at: 9)
            try bind(record.cloudChangeTag, to: statement, at: 10)
            try bind(record.cloudSystemFields, to: statement, at: 11)
            try bind(Date().timeIntervalSince1970, to: statement, at: 12)
            try bind(try encoder.encode(result), to: statement, at: 13)
        }
        return true
    }

    private func upsertSyncedMeeting(_ record: SyncTextRecord, db: OpaquePointer) throws -> Bool {
        let existingSession = try queryRows(
            """
            SELECT s.id, s.manual_notes, s.manual_notes_updated_at,
                   MAX(s.updated_at, s.manual_notes_updated_at, COALESCE(MAX(t.updated_at), 0)),
                   s.payload,
                   MAX(s.sync_dirty, COALESCE(MAX(t.sync_dirty), 0))
            FROM recording_sessions s
            LEFT JOIN transcripts t ON t.session_id = s.id
            WHERE s.cloud_record_name = ?
            GROUP BY s.id
            LIMIT 1
            """,
            db: db
        ) { statement in
            try bind(record.id, to: statement, at: 1)
        } read: { statement in
            (
                id: sqliteColumnString(statement, 0),
                manualNotes: sqliteColumnString(statement, 1),
                manualNotesUpdatedAt: sqlite3_column_double(statement, 2),
                updatedAt: sqlite3_column_double(statement, 3),
                payload: sqliteColumnData(statement, 4),
                isDirty: sqlite3_column_int(statement, 5) != 0
            )
        }.first ?? nil
        let existingManualNotesUpdatedAt = existingSession?.manualNotesUpdatedAt ?? 0
        let incomingManualNotesUpdatedAt = record.manualNotesUpdatedAt?.timeIntervalSince1970
            ?? ((existingSession == nil || record.manualNotes != nil) ? record.updatedAt.timeIntervalSince1970 : 0)
        let shouldUseIncomingManualNotes = existingSession == nil
            || incomingManualNotesUpdatedAt > existingManualNotesUpdatedAt
        let resolvedManualNotes = shouldUseIncomingManualNotes ? record.manualNotes : existingSession?.manualNotes
        let resolvedManualNotesUpdatedAt = shouldUseIncomingManualNotes
            ? incomingManualNotesUpdatedAt
            : existingManualNotesUpdatedAt
        let existingSessionIsLocallyActive = existingSession?.payload
            .flatMap { try? decoder.decode(RecordingSession.self, from: $0) }
            .map { [.recording, .transcriptionQueued, .transcribing].contains($0.phase) }
            ?? false

        let remoteUpdatedAt = record.updatedAt.timeIntervalSince1970
        if let existingSession,
           existingSessionIsLocallyActive
            || existingSession.updatedAt > remoteUpdatedAt
            || (existingSession.updatedAt == remoteUpdatedAt && existingSession.isDirty) {
            if shouldUseIncomingManualNotes, let existingID = existingSession.id {
                let encodedPayload: Data?
                if let payload = existingSession.payload,
                   var payloadSession = try? decoder.decode(RecordingSession.self, from: payload) {
                    payloadSession.manualNotes = resolvedManualNotes
                    encodedPayload = try encoder.encode(payloadSession)
                } else {
                    encodedPayload = nil
                }
                if let encodedPayload {
                    try execute(
                        """
                        UPDATE recording_sessions
                        SET manual_notes = ?, manual_notes_updated_at = ?, payload = ?
                        WHERE id = ? AND deleted_at IS NULL
                        """,
                        db: db
                    ) { statement in
                        try bind(resolvedManualNotes, to: statement, at: 1)
                        try bind(resolvedManualNotesUpdatedAt, to: statement, at: 2)
                        try bind(encodedPayload, to: statement, at: 3)
                        try bind(existingID, to: statement, at: 4)
                    }
                } else {
                    try execute(
                        """
                        UPDATE recording_sessions
                        SET manual_notes = ?, manual_notes_updated_at = ?
                        WHERE id = ? AND deleted_at IS NULL
                        """,
                        db: db
                    ) { statement in
                        try bind(resolvedManualNotes, to: statement, at: 1)
                        try bind(resolvedManualNotesUpdatedAt, to: statement, at: 2)
                        try bind(existingID, to: statement, at: 3)
                    }
                }
            }
            return false
        }

        let sessionID = existingSession?.id.flatMap(UUID.init(uuidString:)) ?? UUID(uuidString: record.id) ?? UUID()
        let transcriptID = UUID()
        let importedSource = Self.resolvedSyncedSource(
            source: record.source,
            localSource: record.localSource,
            fallback: "macos"
        ) ?? "macos"
        let session = RecordingSession(
            id: sessionID,
            requestID: nil,
            kind: .meeting,
            title: record.title ?? "Meeting",
            createdAt: record.createdAt,
            startedAt: record.startedAt,
            endedAt: record.endedAt,
            phase: record.isDeleted ? .cancelled : .completed,
            audioFileName: nil,
            keepsAudioRecording: false,
            transcriptID: transcriptID,
            engineIdentifier: record.engineIdentifier,
            source: importedSource,
            cloudRecordName: record.id,
            errorMessage: nil
        )
        var sessionWithManualNotes = session
        sessionWithManualNotes.manualNotes = resolvedManualNotes
        let transcript = Transcript(
            id: transcriptID,
            sessionID: sessionID,
            text: record.text,
            createdAt: record.createdAt,
            engineIdentifier: record.engineIdentifier ?? "icloud",
            speakerTranscript: record.speakerTranscript,
            summaryText: record.summaryText,
            diarizationState: .completed,
            summaryState: record.summaryText == nil ? .notStarted : .completed
        )

        try execute(
            """
            INSERT INTO recording_sessions (
                id, request_id, kind, title, phase, created_at, started_at, ended_at,
                audio_file_name, keeps_audio_recording, transcript_id, engine_identifier,
                manual_notes, manual_notes_updated_at, error_message, updated_at, deleted_at,
                cloud_record_name, cloud_change_tag, cloud_system_fields, last_synced_at, sync_dirty, payload
            )
            VALUES (?, NULL, ?, ?, ?, ?, ?, ?, NULL, 0, ?, ?, ?, ?, NULL, ?, ?, ?, ?, ?, ?, 0, ?)
            ON CONFLICT(id) DO UPDATE SET
                title = excluded.title,
                phase = excluded.phase,
                started_at = excluded.started_at,
                ended_at = excluded.ended_at,
                audio_file_name = NULL,
                keeps_audio_recording = 0,
                transcript_id = excluded.transcript_id,
                engine_identifier = excluded.engine_identifier,
                manual_notes = excluded.manual_notes,
                manual_notes_updated_at = excluded.manual_notes_updated_at,
                updated_at = excluded.updated_at,
                deleted_at = excluded.deleted_at,
                cloud_record_name = excluded.cloud_record_name,
                cloud_change_tag = excluded.cloud_change_tag,
                cloud_system_fields = excluded.cloud_system_fields,
                last_synced_at = excluded.last_synced_at,
                sync_dirty = 0,
                payload = excluded.payload
            """,
            db: db
        ) { statement in
            try bind(session.id.uuidString, to: statement, at: 1)
            try bind(session.kind.rawValue, to: statement, at: 2)
            try bind(session.title, to: statement, at: 3)
            try bind(session.phase.rawValue, to: statement, at: 4)
            try bind(session.createdAt.timeIntervalSince1970, to: statement, at: 5)
            try bind(session.startedAt?.timeIntervalSince1970, to: statement, at: 6)
            try bind(session.endedAt?.timeIntervalSince1970, to: statement, at: 7)
            try bind(transcriptID.uuidString, to: statement, at: 8)
            try bind(session.engineIdentifier, to: statement, at: 9)
            try bind(resolvedManualNotes, to: statement, at: 10)
            try bind(resolvedManualNotesUpdatedAt, to: statement, at: 11)
            try bind(record.updatedAt.timeIntervalSince1970, to: statement, at: 12)
            try bind(record.isDeleted ? record.updatedAt.timeIntervalSince1970 : nil, to: statement, at: 13)
            try bind(record.id, to: statement, at: 14)
            try bind(record.cloudChangeTag, to: statement, at: 15)
            try bind(record.cloudSystemFields, to: statement, at: 16)
            try bind(Date().timeIntervalSince1970, to: statement, at: 17)
            try bind(try encoder.encode(sessionWithManualNotes), to: statement, at: 18)
        }

        try execute("DELETE FROM transcripts WHERE session_id = ?", db: db) { statement in
            try bind(sessionID.uuidString, to: statement, at: 1)
        }
        try insertTranscript(transcript, db: db)
        try execute(
            """
            UPDATE transcripts
            SET updated_at = ?, deleted_at = ?, cloud_record_name = ?, cloud_change_tag = ?,
                last_synced_at = ?, sync_dirty = 0
            WHERE session_id = ?
            """,
            db: db
        ) { statement in
            try bind(record.updatedAt.timeIntervalSince1970, to: statement, at: 1)
            try bind(record.isDeleted ? record.updatedAt.timeIntervalSince1970 : nil, to: statement, at: 2)
            try bind("\(record.id)-transcript", to: statement, at: 3)
            try bind(record.cloudChangeTag, to: statement, at: 4)
            try bind(Date().timeIntervalSince1970, to: statement, at: 5)
            try bind(sessionID.uuidString, to: statement, at: 6)
        }
        return true
    }

    private func localSyncMetadata(
        table: String,
        recordName: String,
        db: OpaquePointer
    ) throws -> (updatedAt: Double, isDirty: Bool)? {
        try queryRows(
            "SELECT updated_at, sync_dirty FROM \(table) WHERE cloud_record_name = ? LIMIT 1",
            db: db
        ) { statement in
            try bind(recordName, to: statement, at: 1)
        } read: { statement in
            (
                updatedAt: sqlite3_column_double(statement, 0),
                isDirty: sqlite3_column_int(statement, 1) != 0
            )
        }.first ?? nil
    }

    private func transaction(db: OpaquePointer, _ body: () throws -> Void) throws {
        try exec("BEGIN IMMEDIATE TRANSACTION", db: db)
        do {
            try body()
            try exec("COMMIT", db: db)
        } catch {
            try? exec("ROLLBACK", db: db)
            throw error
        }
    }

    private func readTransaction<T>(db: OpaquePointer, _ body: () throws -> T) throws -> T {
        try exec("BEGIN DEFERRED TRANSACTION", db: db)
        do {
            let value = try body()
            try exec("COMMIT", db: db)
            return value
        } catch {
            try? exec("ROLLBACK", db: db)
            throw error
        }
    }

    private func userVersion(_ db: OpaquePointer) throws -> Int {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, "PRAGMA user_version", -1, &statement, nil) == SQLITE_OK,
              let statement else {
            throw SharedStoreDatabaseError.prepareFailed(sqlite3ErrorMessage(db))
        }
        defer { sqlite3_finalize(statement) }

        guard sqlite3_step(statement) == SQLITE_ROW else { return 0 }
        return Int(sqlite3_column_int64(statement, 0))
    }

    private func setUserVersion(_ version: Int, db: OpaquePointer) throws {
        try exec("PRAGMA user_version = \(version)", db: db)
    }

    private func querySingleBlob(
        _ sql: String,
        db: OpaquePointer,
        bindValues: (OpaquePointer) throws -> Void
    ) throws -> Data? {
        try queryBlobs(sql, db: db, bindValues: bindValues).first
    }

    private func queryBlobs(
        _ sql: String,
        db: OpaquePointer,
        bindValues: (OpaquePointer) throws -> Void
    ) throws -> [Data] {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK,
              let statement else {
            throw SharedStoreDatabaseError.prepareFailed(sqlite3ErrorMessage(db))
        }
        defer { sqlite3_finalize(statement) }

        try bindValues(statement)

        var rows: [Data] = []
        while true {
            let result = sqlite3_step(statement)
            if result == SQLITE_ROW {
                guard let bytes = sqlite3_column_blob(statement, 0) else {
                    rows.append(Data())
                    continue
                }
                rows.append(Data(bytes: bytes, count: Int(sqlite3_column_bytes(statement, 0))))
            } else if result == SQLITE_DONE {
                return rows
            } else {
                throw SharedStoreDatabaseError.stepFailed(sqlite3ErrorMessage(db))
            }
        }
    }

    private func queryRows<T>(
        _ sql: String,
        db: OpaquePointer,
        bindValues: (OpaquePointer) throws -> Void,
        read: (OpaquePointer) throws -> T
    ) throws -> [T] {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK,
              let statement else {
            throw SharedStoreDatabaseError.prepareFailed(sqlite3ErrorMessage(db))
        }
        defer { sqlite3_finalize(statement) }

        try bindValues(statement)

        var rows: [T] = []
        while true {
            let result = sqlite3_step(statement)
            if result == SQLITE_ROW {
                rows.append(try read(statement))
            } else if result == SQLITE_DONE {
                return rows
            } else {
                throw SharedStoreDatabaseError.stepFailed(sqlite3ErrorMessage(db))
            }
        }
    }

    private func decodeRecordingSession(_ statement: OpaquePointer) throws -> RecordingSession {
        guard let payload = sqliteColumnData(statement, 0) else {
            throw SharedStoreDatabaseError.stepFailed("Missing recording session payload")
        }
        var session = try decoder.decode(RecordingSession.self, from: payload)
        session.cloudRecordName = sqliteColumnString(statement, 1)
        return session
    }

    private func forEachRow(
        _ sql: String,
        db: OpaquePointer,
        body: (OpaquePointer) throws -> Void
    ) throws {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK,
              let statement else {
            throw SharedStoreDatabaseError.prepareFailed(sqlite3ErrorMessage(db))
        }
        defer { sqlite3_finalize(statement) }

        while true {
            let result = sqlite3_step(statement)
            if result == SQLITE_ROW {
                try body(statement)
            } else if result == SQLITE_DONE {
                return
            } else {
                throw SharedStoreDatabaseError.stepFailed(sqlite3ErrorMessage(db))
            }
        }
    }

    private func execute(
        _ sql: String,
        db: OpaquePointer,
        bindValues: (OpaquePointer) throws -> Void
    ) throws {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK,
              let statement else {
            throw SharedStoreDatabaseError.prepareFailed(sqlite3ErrorMessage(db))
        }
        defer { sqlite3_finalize(statement) }

        try bindValues(statement)

        guard sqlite3_step(statement) == SQLITE_DONE else {
            throw SharedStoreDatabaseError.stepFailed(sqlite3ErrorMessage(db))
        }
    }

    private func exec(_ sql: String, db: OpaquePointer) throws {
        var errorMessage: UnsafeMutablePointer<CChar>?
        let result = sqlite3_exec(db, sql, nil, nil, &errorMessage)
        if result != SQLITE_OK {
            let message = errorMessage.map { String(cString: $0) } ?? sqlite3ErrorMessage(db)
            sqlite3_free(errorMessage)
            throw SharedStoreDatabaseError.stepFailed(message)
        }
    }

    private func bind(_ value: String?, to statement: OpaquePointer, at index: Int32) throws {
        let result: Int32
        if let value {
            result = sqlite3_bind_text(statement, index, value, -1, SQLITE_TRANSIENT)
        } else {
            result = sqlite3_bind_null(statement, index)
        }
        guard result == SQLITE_OK else {
            throw SharedStoreDatabaseError.bindFailed("text at index \(index)")
        }
    }

    private func bind(_ value: Int, to statement: OpaquePointer, at index: Int32) throws {
        guard sqlite3_bind_int64(statement, index, sqlite3_int64(value)) == SQLITE_OK else {
            throw SharedStoreDatabaseError.bindFailed("integer at index \(index)")
        }
    }

    private func bind(_ value: Int64, to statement: OpaquePointer, at index: Int32) throws {
        guard sqlite3_bind_int64(statement, index, value) == SQLITE_OK else {
            throw SharedStoreDatabaseError.bindFailed("int64 at index \(index)")
        }
    }

    private func bind(_ value: Int?, to statement: OpaquePointer, at index: Int32) throws {
        let result: Int32
        if let value {
            result = sqlite3_bind_int64(statement, index, sqlite3_int64(value))
        } else {
            result = sqlite3_bind_null(statement, index)
        }
        guard result == SQLITE_OK else {
            throw SharedStoreDatabaseError.bindFailed("optional integer at index \(index)")
        }
    }

    private func bind(_ value: Double, to statement: OpaquePointer, at index: Int32) throws {
        guard sqlite3_bind_double(statement, index, value) == SQLITE_OK else {
            throw SharedStoreDatabaseError.bindFailed("double at index \(index)")
        }
    }

    private func bind(_ value: Double?, to statement: OpaquePointer, at index: Int32) throws {
        let result: Int32
        if let value {
            result = sqlite3_bind_double(statement, index, value)
        } else {
            result = sqlite3_bind_null(statement, index)
        }
        guard result == SQLITE_OK else {
            throw SharedStoreDatabaseError.bindFailed("optional double at index \(index)")
        }
    }

    private func bind(_ data: Data, to statement: OpaquePointer, at index: Int32) throws {
        let result = data.withUnsafeBytes { buffer -> Int32 in
            sqlite3_bind_blob(statement, index, buffer.baseAddress, Int32(data.count), SQLITE_TRANSIENT)
        }
        guard result == SQLITE_OK else {
            throw SharedStoreDatabaseError.bindFailed("blob at index \(index)")
        }
    }

    private func bind(_ data: Data?, to statement: OpaquePointer, at index: Int32) throws {
        guard let data else {
            guard sqlite3_bind_null(statement, index) == SQLITE_OK else {
                throw SharedStoreDatabaseError.bindFailed("optional blob at index \(index)")
            }
            return
        }
        try bind(data, to: statement, at: index)
    }

    private func sqlite3ErrorMessage(_ db: OpaquePointer) -> String {
        sqlite3_errmsg(db).map { String(cString: $0) } ?? "unknown SQLite error"
    }

    private func sqliteColumnString(_ statement: OpaquePointer, _ index: Int32) -> String? {
        guard sqlite3_column_type(statement, index) != SQLITE_NULL,
              let text = sqlite3_column_text(statement, index) else {
            return nil
        }
        return String(cString: text)
    }

    private func sqliteColumnData(_ statement: OpaquePointer, _ index: Int32) -> Data? {
        guard sqlite3_column_type(statement, index) != SQLITE_NULL,
              let bytes = sqlite3_column_blob(statement, index) else {
            return nil
        }
        return Data(bytes: bytes, count: Int(sqlite3_column_bytes(statement, index)))
    }

    private static func optionalDate(_ statement: OpaquePointer, _ index: Int32) -> Date? {
        guard sqlite3_column_type(statement, index) != SQLITE_NULL else { return nil }
        let value = sqlite3_column_double(statement, index)
        guard value > 0 else { return nil }
        return Date(timeIntervalSince1970: value)
    }

    private func syncDictationRecord(_ statement: OpaquePointer) -> SyncTextRecord {
        let text = sqliteColumnString(statement, 1) ?? ""
        let payload = sqliteColumnData(statement, 8)
        let result = payload.flatMap { try? decoder.decode(DictationResult.self, from: $0) }
        let startedAt = Self.optionalDate(statement, 9)
        let endedAt = Self.optionalDate(statement, 10)
        let durationSeconds: TimeInterval
        if let startedAt, let endedAt {
            durationSeconds = max(endedAt.timeIntervalSince(startedAt), 0)
        } else {
            durationSeconds = 0
        }
        return SyncTextRecord(
            id: sqliteColumnString(statement, 0) ?? UUID().uuidString,
            kind: .dictation,
            title: nil,
            text: text,
            speakerTranscript: nil,
            summaryText: nil,
            manualNotes: nil,
            source: Self.syncPlatformSource(result?.source),
            localSource: Self.syncSource(result?.source),
            engineIdentifier: sqliteColumnString(statement, 2),
            createdAt: Date(timeIntervalSince1970: sqlite3_column_double(statement, 3)),
            updatedAt: Date(timeIntervalSince1970: sqlite3_column_double(statement, 4)),
            startedAt: startedAt,
            endedAt: endedAt,
            durationSeconds: durationSeconds,
            wordCount: Self.wordCount(text),
            isDeleted: sqlite3_column_type(statement, 5) != SQLITE_NULL,
            cloudChangeTag: sqliteColumnString(statement, 6),
            cloudSystemFields: sqliteColumnData(statement, 7)
        )
    }

    private func syncMeetingRecord(
        _ statement: OpaquePointer,
        layout: SyncMeetingColumnLayout
    ) -> SyncTextRecord {
        let startedAt = Self.optionalDate(statement, layout.startedAt)
        let endedAt = Self.optionalDate(statement, layout.endedAt)
        let text = sqliteColumnString(statement, layout.text) ?? ""
        let summary = sqliteColumnString(statement, layout.summaryText)
        let manualNotesTimestamp = sqlite3_column_double(statement, layout.manualNotesUpdatedAt)
        let updatedTimestamp = max(
            sqlite3_column_double(statement, layout.updatedAt),
            sqlite3_column_double(statement, layout.transcriptUpdatedAt),
            manualNotesTimestamp
        )
        let payload = sqliteColumnData(statement, layout.payload)
        let session = payload.flatMap { try? decoder.decode(RecordingSession.self, from: $0) }
        let manualNotes = session?.manualNotes ?? sqliteColumnString(statement, layout.manualNotes)

        return SyncTextRecord(
            id: sqliteColumnString(statement, layout.recordName) ?? UUID().uuidString,
            kind: .meeting,
            title: sqliteColumnString(statement, layout.title),
            text: text,
            speakerTranscript: sqliteColumnString(statement, layout.speakerTranscript),
            summaryText: summary,
            manualNotes: manualNotes,
            source: Self.syncPlatformSource(session?.source),
            localSource: Self.syncSource(session?.source, fallback: "meeting"),
            engineIdentifier: sqliteColumnString(statement, layout.engineIdentifier),
            createdAt: Date(timeIntervalSince1970: sqlite3_column_double(statement, layout.createdAt)),
            updatedAt: Date(timeIntervalSince1970: updatedTimestamp),
            manualNotesUpdatedAt: manualNotesTimestamp > 0
                ? Date(timeIntervalSince1970: manualNotesTimestamp)
                : nil,
            startedAt: startedAt,
            endedAt: endedAt,
            durationSeconds: startedAt.map { (endedAt ?? Date()).timeIntervalSince($0) } ?? 0,
            wordCount: Self.wordCount(
                text + " " + (summary ?? "") + " " + (manualNotes ?? "")
            ),
            isDeleted: sqlite3_column_type(statement, layout.deletedAt) != SQLITE_NULL
                || sqlite3_column_type(statement, layout.transcriptDeletedAt) != SQLITE_NULL,
            cloudChangeTag: sqliteColumnString(statement, layout.cloudChangeTag),
            cloudSystemFields: sqliteColumnData(statement, layout.cloudSystemFields)
        )
    }

    private static func wordCount(_ text: String) -> Int {
        text.split(whereSeparator: \.isWhitespace).count
    }

    private static func syncSource(_ source: String?, fallback: String = "ios") -> String {
        guard let normalized = source?.trimmingCharacters(in: .whitespacesAndNewlines),
              !normalized.isEmpty else {
            return fallback
        }
        return normalized
    }

    private static func resolvedSyncedSource(
        source: String?,
        localSource: String?,
        fallback: String?
    ) -> String? {
        if SyncOrigin.isWatchSource(localSource) {
            return localSource?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        }
        if let source, !source.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return source
        }
        if let localSource, !localSource.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return localSource
        }
        return fallback
    }

    private static func syncPlatformSource(_ source: String?, fallback: String = "ios") -> String {
        guard let normalized = source?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !normalized.isEmpty else {
            return fallback
        }

        switch normalized {
        case "ios", "iphone", "app", "keyboard", "watch", "watch-remote-iphone":
            return "ios"
        case "macos", "mac", "dictation", "cua", "meeting", "audio_import":
            return "macos"
        default:
            return fallback
        }
    }

    private static let schemaSQL = """
    CREATE TABLE IF NOT EXISTS key_values (
        key TEXT PRIMARY KEY NOT NULL,
        payload BLOB NOT NULL,
        updated_at REAL NOT NULL
    );

    CREATE TABLE IF NOT EXISTS keyboard_deliveries (
        request_id TEXT PRIMARY KEY NOT NULL,
        queued_at REAL NOT NULL
    );

    CREATE TABLE IF NOT EXISTS result_pickups (
        request_id TEXT PRIMARY KEY NOT NULL,
        payload BLOB NOT NULL,
        updated_at REAL NOT NULL
    );

    CREATE TABLE IF NOT EXISTS result_history (
        id TEXT NOT NULL,
        request_id TEXT PRIMARY KEY NOT NULL,
        session_id TEXT,
        text TEXT NOT NULL DEFAULT '',
        engine_identifier TEXT NOT NULL DEFAULT '',
        created_at REAL NOT NULL,
        updated_at REAL NOT NULL DEFAULT 0,
        deleted_at REAL,
        cloud_record_name TEXT,
        cloud_change_tag TEXT,
        cloud_system_fields BLOB,
        last_synced_at REAL,
        sync_dirty INTEGER NOT NULL DEFAULT 1,
        payload BLOB NOT NULL
    );
    CREATE INDEX IF NOT EXISTS idx_result_history_created_at ON result_history(created_at DESC);

    CREATE TABLE IF NOT EXISTS recording_sessions (
        id TEXT PRIMARY KEY NOT NULL,
        request_id TEXT UNIQUE,
        kind TEXT NOT NULL,
        title TEXT,
        phase TEXT NOT NULL,
        created_at REAL NOT NULL,
        started_at REAL,
        ended_at REAL,
        audio_file_name TEXT,
        keeps_audio_recording INTEGER NOT NULL DEFAULT 0,
        transcript_id TEXT,
        engine_identifier TEXT,
        manual_notes TEXT,
        manual_notes_updated_at REAL NOT NULL DEFAULT 0,
        error_message TEXT,
        updated_at REAL NOT NULL DEFAULT 0,
        deleted_at REAL,
        cloud_record_name TEXT,
        cloud_change_tag TEXT,
        cloud_system_fields BLOB,
        last_synced_at REAL,
        sync_dirty INTEGER NOT NULL DEFAULT 1,
        payload BLOB NOT NULL
    );
    CREATE INDEX IF NOT EXISTS idx_recording_sessions_created_at ON recording_sessions(created_at DESC);
    CREATE INDEX IF NOT EXISTS idx_recording_sessions_request_id ON recording_sessions(request_id);

    CREATE TABLE IF NOT EXISTS transcripts (
        id TEXT PRIMARY KEY NOT NULL,
        session_id TEXT UNIQUE NOT NULL,
        created_at REAL NOT NULL,
        text TEXT NOT NULL DEFAULT '',
        speaker_transcript TEXT,
        summary_text TEXT,
        engine_identifier TEXT NOT NULL,
        diarization_state TEXT NOT NULL DEFAULT 'notStarted',
        diarization_error_message TEXT,
        summary_state TEXT NOT NULL DEFAULT 'notStarted',
        summary_backend TEXT,
        summary_model TEXT,
        summary_error_message TEXT,
        updated_at REAL NOT NULL DEFAULT 0,
        deleted_at REAL,
        cloud_record_name TEXT,
        cloud_change_tag TEXT,
        last_synced_at REAL,
        sync_dirty INTEGER NOT NULL DEFAULT 1,
        payload BLOB NOT NULL
    );
    CREATE INDEX IF NOT EXISTS idx_transcripts_session_id ON transcripts(session_id);
    CREATE INDEX IF NOT EXISTS idx_transcripts_created_at ON transcripts(created_at DESC);

    CREATE TABLE IF NOT EXISTS cloud_sync_state (
        key TEXT PRIMARY KEY NOT NULL,
        value BLOB NOT NULL,
        updated_at REAL NOT NULL
    );

    CREATE TABLE IF NOT EXISTS custom_words (
        id TEXT PRIMARY KEY NOT NULL,
        word TEXT NOT NULL,
        replacement TEXT,
        matching_threshold REAL NOT NULL DEFAULT 0.85,
        created_at REAL NOT NULL,
        is_enabled INTEGER NOT NULL,
        updated_at REAL NOT NULL DEFAULT 0,
        deleted_at REAL,
        cloud_record_name TEXT,
        cloud_change_tag TEXT,
        last_synced_at REAL,
        sync_dirty INTEGER NOT NULL DEFAULT 1,
        payload BLOB NOT NULL
    );
    CREATE INDEX IF NOT EXISTS idx_custom_words_created_at ON custom_words(created_at DESC);

    CREATE TABLE IF NOT EXISTS settings_sync_items (
        record_name TEXT PRIMARY KEY NOT NULL,
        item_type TEXT NOT NULL,
        item_id TEXT NOT NULL,
        payload BLOB,
        created_at REAL NOT NULL,
        updated_at REAL NOT NULL,
        deleted_at REAL,
        sync_dirty INTEGER NOT NULL DEFAULT 1,
        cloud_change_tag TEXT,
        cloud_system_fields BLOB,
        last_synced_at REAL
    );
    CREATE INDEX IF NOT EXISTS idx_settings_sync_items_dirty
        ON settings_sync_items(sync_dirty, updated_at);

    CREATE TABLE IF NOT EXISTS watch_import_jobs (
        capture_id TEXT PRIMARY KEY NOT NULL,
        kind TEXT NOT NULL,
        source TEXT NOT NULL,
        state TEXT NOT NULL,
        expected_segment_count INTEGER,
        session_id TEXT,
        manifest_payload BLOB,
        result_payload BLOB,
        failure_reason TEXT,
        updated_at REAL NOT NULL,
        revision INTEGER NOT NULL DEFAULT 0,
        payload BLOB NOT NULL
    );
    CREATE INDEX IF NOT EXISTS idx_watch_import_jobs_state_updated
        ON watch_import_jobs(state, updated_at DESC);

    CREATE TABLE IF NOT EXISTS watch_import_segments (
        capture_id TEXT NOT NULL,
        segment_index INTEGER NOT NULL,
        file_name TEXT NOT NULL,
        byte_count INTEGER NOT NULL,
        sha256_hex TEXT NOT NULL,
        descriptor_payload BLOB NOT NULL,
        verified_at REAL NOT NULL,
        PRIMARY KEY (capture_id, segment_index),
        FOREIGN KEY (capture_id) REFERENCES watch_import_jobs(capture_id) ON DELETE CASCADE
    );
    """
}

private let SQLITE_TRANSIENT = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

/// The app supplies an execution assertion; extensions leave the factory unset.
/// Keep it alive until SQLite has relinquished every connection lock.
final class SharedStoreDatabaseAccess: @unchecked Sendable {
    typealias Factory = @Sendable (@escaping @Sendable () -> Void) throws -> (@Sendable () -> Void)
    private static let factoryLock = NSLock()
    nonisolated(unsafe) private static var factory: Factory?
    private let lock = NSLock()
    private var database: OpaquePointer?
    private var expired = false
    private var endActivity: (@Sendable () -> Void)?

    static func install(_ factory: @escaping Factory) {
        factoryLock.lock()
        self.factory = factory
        factoryLock.unlock()
    }

    static func begin() throws -> SharedStoreDatabaseAccess {
        factoryLock.lock()
        let factory = self.factory
        factoryLock.unlock()
        let access = SharedStoreDatabaseAccess()
        access.endActivity = try factory? { [weak access] in access?.expire() }
        return access
    }

    func attach(_ database: OpaquePointer) throws {
        lock.lock()
        self.database = database
        let isExpired = expired
        lock.unlock()
        guard !isExpired else { throw CancellationError() }
        sqlite3_progress_handler(database, 1000, { context in
            guard let context else { return 0 }
            return Unmanaged<SharedStoreDatabaseAccess>.fromOpaque(context).takeUnretainedValue().isExpired ? 1 : 0
        }, Unmanaged.passUnretained(self).toOpaque())
    }

    private var isExpired: Bool {
        lock.lock()
        defer { lock.unlock() }
        return expired
    }

    func expire() {
        lock.lock()
        expired = true
        if let database { sqlite3_interrupt(database) }
        lock.unlock()
    }

    func finish() {
        lock.lock()
        if let database {
            sqlite3_progress_handler(database, 0, nil, nil)
            sqlite3_close(database)
            self.database = nil
        }
        lock.unlock()
        endActivity?()
        endActivity = nil
    }
}

// MARK: - iCloud settings sync (dictionary, shortcuts, meeting templates)

extension SharedStoreDatabase {
    static let requeueSettingsSyncItemsSQL = """
    UPDATE settings_sync_items
    SET cloud_change_tag = NULL,
        cloud_system_fields = NULL,
        last_synced_at = NULL,
        sync_dirty = 1
    """

    private static let settingsItemColumns = """
    record_name, item_type, item_id, payload, created_at, updated_at, deleted_at,
    cloud_change_tag, cloud_system_fields, sync_dirty
    """

    private func readSettingsItem(_ statement: OpaquePointer) -> (item: SyncSettingsItem, isDirty: Bool)? {
        guard let rawType = sqliteColumnString(statement, 1),
              let type = SyncSettingsItemType(rawValue: rawType),
              let itemID = sqliteColumnString(statement, 2) else { return nil }
        let item = SyncSettingsItem(
            itemType: type,
            itemID: itemID,
            payload: sqliteColumnData(statement, 3),
            createdAt: Date(timeIntervalSince1970: sqlite3_column_double(statement, 4)),
            updatedAt: Date(timeIntervalSince1970: sqlite3_column_double(statement, 5)),
            isDeleted: sqlite3_column_type(statement, 6) != SQLITE_NULL,
            cloudChangeTag: sqliteColumnString(statement, 7),
            cloudSystemFields: sqliteColumnData(statement, 8)
        )
        return (item, sqlite3_column_int(statement, 9) != 0)
    }

    private func settingsRows(
        where clause: String,
        db: OpaquePointer,
        bindValues: (OpaquePointer) throws -> Void = { _ in }
    ) throws -> [(item: SyncSettingsItem, isDirty: Bool)] {
        try queryRows(
            "SELECT \(Self.settingsItemColumns) FROM settings_sync_items WHERE \(clause)",
            db: db,
            bindValues: bindValues
        ) { readSettingsItem($0) }.compactMap { $0 }
    }

    func reconcileSettingsSyncOutbox() throws {
        try withDatabase { db in
            try transaction(db: db) {
                try reconcileCustomWordsForSettingsSync(db: db)
            }
        }
    }

    /// Diffs the live dictionary against the outbox by payload, so rewriting an
    /// unchanged word never counts as an edit (contract rule 1 relies on this).
    func reconcileCustomWordsForSettingsSync(db: OpaquePointer, now: Date = Date()) throws {
        let words = try queryBlobs(
            "SELECT payload FROM custom_words WHERE deleted_at IS NULL",
            db: db
        ) { _ in }.compactMap { try? decoder.decode(CustomWord.self, from: $0) }

        var rows: [String: SyncSettingsItem] = [:]
        for row in try settingsRows(where: "item_type = 'vocabulary'", db: db) {
            rows[row.item.recordName] = row.item
        }

        var seen = Set<String>()
        let nowSeconds = now.timeIntervalSince1970
        for word in words {
            let itemID = SettingsSyncContract.vocabularyItemID(word.id)
            let recordName = SettingsSyncContract.recordName(itemType: .vocabulary, itemID: itemID)
            guard seen.insert(recordName).inserted else { continue }
            let existing = rows[recordName]
            let payload = SettingsSyncContract.payload(
                known: SettingsSyncContract.vocabularyFields(word),
                base: existing?.payload
            )
            if let existing, !existing.isDeleted, existing.payload == payload { continue }
            try execute(
                """
                INSERT INTO settings_sync_items (
                    record_name, item_type, item_id, payload, created_at, updated_at,
                    deleted_at, sync_dirty
                ) VALUES (?, 'vocabulary', ?, ?, ?, ?, NULL, 1)
                ON CONFLICT(record_name) DO UPDATE SET
                    payload = excluded.payload,
                    updated_at = excluded.updated_at,
                    deleted_at = NULL,
                    sync_dirty = 1
                """,
                db: db
            ) { statement in
                try bind(recordName, to: statement, at: 1)
                try bind(itemID, to: statement, at: 2)
                try bind(payload, to: statement, at: 3)
                try bind(min(word.createdAt.timeIntervalSince1970, nowSeconds), to: statement, at: 4)
                try bind(nowSeconds, to: statement, at: 5)
            }
        }

        for (recordName, row) in rows where !row.isDeleted && !seen.contains(recordName) {
            try execute(
                """
                UPDATE settings_sync_items
                SET payload = NULL, updated_at = ?, deleted_at = ?, sync_dirty = 1
                WHERE record_name = ?
                """,
                db: db
            ) { statement in
                try bind(nowSeconds, to: statement, at: 1)
                try bind(nowSeconds, to: statement, at: 2)
                try bind(recordName, to: statement, at: 3)
            }
        }
    }

    func settingsItemsNeedingSync(limit: Int) throws -> [SyncSettingsItem] {
        try withDatabase { db in
            try settingsRows(where: "sync_dirty = 1 ORDER BY updated_at ASC LIMIT ?", db: db) {
                try bind(max(limit, 1), to: $0, at: 1)
            }.map(\.item)
        }
    }

    func settingsItemsForSync(recordNames: [String]) throws -> [String: SyncSettingsItem] {
        guard !recordNames.isEmpty else { return [:] }
        return try withDatabase { db in
            var result: [String: SyncSettingsItem] = [:]
            for start in stride(from: 0, to: recordNames.count, by: 500) {
                let chunk = Array(recordNames[start..<min(start + 500, recordNames.count)])
                let placeholders = Array(repeating: "?", count: chunk.count).joined(separator: ", ")
                let rows = try settingsRows(where: "record_name IN (\(placeholders))", db: db) { statement in
                    for (index, name) in chunk.enumerated() {
                        try bind(name, to: statement, at: Int32(index + 1))
                    }
                }
                for row in rows { result[row.item.recordName] = row.item }
            }
            return result
        }
    }

    func upsertSyncedSettingsItems(_ remoteItems: [SyncSettingsItem], now: Date) throws -> Set<String> {
        guard !remoteItems.isEmpty else { return [] }
        return try withDatabase { db in
            var applied = Set<String>()
            try transaction(db: db) {
                // Capture unsent dictionary edits first so they compete fairly.
                try reconcileCustomWordsForSettingsSync(db: db, now: now)
                var touchedWords = Set<String>()
                for remote in remoteItems {
                    if let local = try settingsRows(where: "record_name = ?", db: db, bindValues: {
                        try bind(remote.recordName, to: $0, at: 1)
                    }).first {
                        let wins = remote.updatedAt > local.item.updatedAt
                            || (remote.updatedAt == local.item.updatedAt && !local.isDirty)
                        guard wins else { continue }
                    }
                    try writeSettingsItem(remote, dirty: false, syncedAt: now, db: db)
                    applied.insert(remote.recordName)
                    if remote.itemType == .vocabulary { touchedWords.insert(remote.recordName) }
                }
                if !touchedWords.isEmpty {
                    touchedWords.formUnion(try mergeDuplicateVocabulary(involving: touchedWords, now: now, db: db))
                    try projectVocabulary(recordNames: touchedWords, db: db)
                }
            }
            return applied
        }
    }

    private func writeSettingsItem(_ item: SyncSettingsItem, dirty: Bool, syncedAt: Date?, db: OpaquePointer) throws {
        try execute(
            """
            INSERT INTO settings_sync_items (
                record_name, item_type, item_id, payload, created_at, updated_at, deleted_at,
                sync_dirty, cloud_change_tag, cloud_system_fields, last_synced_at
            ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(record_name) DO UPDATE SET
                payload = excluded.payload,
                created_at = excluded.created_at,
                updated_at = excluded.updated_at,
                deleted_at = excluded.deleted_at,
                sync_dirty = excluded.sync_dirty,
                cloud_change_tag = COALESCE(excluded.cloud_change_tag, settings_sync_items.cloud_change_tag),
                cloud_system_fields = COALESCE(excluded.cloud_system_fields, settings_sync_items.cloud_system_fields),
                last_synced_at = COALESCE(excluded.last_synced_at, settings_sync_items.last_synced_at)
            """,
            db: db
        ) { statement in
            try bind(item.recordName, to: statement, at: 1)
            try bind(item.itemType.rawValue, to: statement, at: 2)
            try bind(item.itemID, to: statement, at: 3)
            try bind(item.isDeleted ? nil : item.payload, to: statement, at: 4)
            try bind(item.createdAt.timeIntervalSince1970, to: statement, at: 5)
            try bind(item.updatedAt.timeIntervalSince1970, to: statement, at: 6)
            try bind(item.isDeleted ? item.updatedAt.timeIntervalSince1970 : nil, to: statement, at: 7)
            try bind(dirty ? 1 : 0, to: statement, at: 8)
            try bind(item.cloudChangeTag, to: statement, at: 9)
            try bind(item.cloudSystemFields, to: statement, at: 10)
            try bind(syncedAt?.timeIntervalSince1970, to: statement, at: 11)
        }
    }

    /// Contract rule 4. Returns the record names it changed.
    private func mergeDuplicateVocabulary(involving touched: Set<String>, now: Date, db: OpaquePointer) throws -> Set<String> {
        let live = try settingsRows(where: "item_type = 'vocabulary' AND deleted_at IS NULL", db: db).map(\.item)
        var groups: [String: [SyncSettingsItem]] = [:]
        for item in live {
            guard let payload = item.payload,
                  let key = SettingsSyncContract.vocabularyMergeKey(payload: payload) else { continue }
            groups[key, default: []].append(item)
        }
        var changed = Set<String>()
        for group in groups.values where group.count > 1 && group.contains(where: { touched.contains($0.recordName) }) {
            let candidates = group.compactMap { item in
                item.payload.map { SettingsSyncDuplicateResolver.Candidate(recordName: item.recordName, payload: $0, updatedAt: item.updatedAt) }
            }
            guard let resolution = SettingsSyncDuplicateResolver.resolve(candidates) else { continue }
            for var item in group {
                if item.recordName == resolution.survivorRecordName {
                    guard resolution.survivorChanged else { continue }
                    item.payload = resolution.survivorPayload
                } else if resolution.tombstonedRecordNames.contains(item.recordName) {
                    item.isDeleted = true
                    item.payload = nil
                } else {
                    continue
                }
                item.updatedAt = now
                try writeSettingsItem(item, dirty: true, syncedAt: nil, db: db)
                changed.insert(item.recordName)
            }
        }
        return changed
    }

    /// Writes synced vocabulary into the dictionary the app and keyboard read.
    private func projectVocabulary(recordNames: Set<String>, db: OpaquePointer) throws {
        let items = try settingsRows(where: "item_type = 'vocabulary'", db: db)
            .map(\.item)
            .filter { recordNames.contains($0.recordName) }
        let now = Date().timeIntervalSince1970
        for item in items {
            guard let id = UUID(uuidString: item.itemID) else { continue }
            if item.isDeleted {
                try execute(
                    "UPDATE custom_words SET deleted_at = ?, updated_at = ? WHERE id = ? AND deleted_at IS NULL",
                    db: db
                ) { statement in
                    try bind(now, to: statement, at: 1)
                    try bind(now, to: statement, at: 2)
                    try bind(id.uuidString, to: statement, at: 3)
                }
            } else if let payload = item.payload,
                      let word = SettingsSyncContract.customWord(fromPayload: payload, createdAt: item.createdAt),
                      word.id == id {
                try insertCustomWord(word, db: db)
            }
        }
        try upsertValue(try encoder.encode(true), key: .customWordsInitialized, db: db)
    }

    func markSettingsItemSynced(
        recordName: String,
        changeTag: String?,
        systemFields: Data?,
        recordUpdatedAt: Date
    ) throws -> Bool {
        try withDatabase { db in
            try execute(
                """
                UPDATE settings_sync_items
                SET cloud_change_tag = ?, cloud_system_fields = ?, last_synced_at = ?, sync_dirty = 0
                WHERE record_name = ? AND updated_at <= ?
                """,
                db: db
            ) { statement in
                try bind(changeTag, to: statement, at: 1)
                try bind(systemFields, to: statement, at: 2)
                try bind(Date().timeIntervalSince1970, to: statement, at: 3)
                try bind(recordName, to: statement, at: 4)
                try bind(recordUpdatedAt.timeIntervalSince1970, to: statement, at: 5)
            }
            return sqlite3_changes(db) > 0
        }
    }

    func updateSettingsItemCloudMetadata(recordName: String, changeTag: String?, systemFields: Data?) throws {
        try withDatabase { db in
            try execute(
                "UPDATE settings_sync_items SET cloud_change_tag = ?, cloud_system_fields = ? WHERE record_name = ?",
                db: db
            ) { statement in
                try bind(changeTag, to: statement, at: 1)
                try bind(systemFields, to: statement, at: 2)
                try bind(recordName, to: statement, at: 3)
            }
        }
    }

    func syncedMeetingTemplates() throws -> [SyncedMeetingTemplate] {
        try withDatabase { db in
            try settingsRows(
                where: "item_type = 'template' AND deleted_at IS NULL ORDER BY created_at ASC",
                db: db
            ).compactMap { row in
                row.item.payload.flatMap(SettingsSyncContract.template(fromPayload:))
            }
        }
    }

    func settingsSyncCounts() throws -> (live: Int, dirty: Int) {
        try withDatabase { db in
            try queryRows(
                "SELECT COALESCE(SUM(deleted_at IS NULL), 0), COALESCE(SUM(sync_dirty), 0) FROM settings_sync_items",
                db: db,
                bindValues: { _ in }
            ) { (Int(sqlite3_column_int($0, 0)), Int(sqlite3_column_int($0, 1))) }.first ?? (0, 0)
        }
    }
}
