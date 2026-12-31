import Foundation

enum DictationPhase: String, Codable, Sendable, Equatable {
    case idle
    case requested
    case recording
    case transcribing
    case finished
    case failed
}

enum DictationCommandAction: String, Codable, Sendable, Equatable {
    case start
    case stop
    case cancel
}

enum KeyboardHandoffPhase: String, Codable, Sendable, Equatable {
    case idle
    case startRequested
    case startAcknowledged
    case recordingStarted
    case stopRequested
    case cancelRequested
    case stopAcknowledged
    case audioSaved
    case transcribingStarted
    case resultReady
    case inserted
    case copyRequired
    case recoveryRequested
    case failed
    case cancelled

    var dictationPhase: DictationPhase {
        switch self {
        case .idle, .inserted, .copyRequired, .cancelled:
            .idle
        case .startRequested, .startAcknowledged:
            .requested
        case .recordingStarted, .stopRequested, .cancelRequested:
            .recording
        case .stopAcknowledged, .audioSaved, .transcribingStarted, .resultReady:
            .transcribing
        case .recoveryRequested, .failed:
            .failed
        }
    }
}

enum RecordingSessionKind: String, Codable, Sendable, Equatable, CaseIterable {
    case quickDictation
    case keyboardDictation
    case meeting

    var title: String {
        switch self {
        case .quickDictation:
            "Quick Dictation"
        case .keyboardDictation:
            "Keyboard Dictation"
        case .meeting:
            "Meeting"
        }
    }
}

enum RecordingSessionPhase: String, Codable, Sendable, Equatable, Hashable {
    case recording
    case transcriptionQueued
    case transcribing
    case completed
    case failed
    case cancelled
}

enum VoiceNoteTranscriptionFailureReason: String, Codable, Sendable, Equatable {
    case timeout
    case interrupted
    case engineFailure
    case audioUnavailable
    case checkpointFailure
    case unknown
}

enum VoiceNoteDurabilityEvidence: Sendable, Equatable {
    case durableCheckpoint
    case audioReferenceOnly
    case unavailable
}

enum MeetingProcessingState: String, Codable, Sendable, Equatable {
    case notStarted
    case processing
    case completed
    case failed
    case unavailable
}

enum SyncTextRecordKind: String, Codable, Sendable, Equatable {
    case dictation
    case meeting
}

struct SyncTextRecord: Codable, Sendable, Equatable, Identifiable {
    let id: String
    let kind: SyncTextRecordKind
    var title: String?
    var text: String
    var speakerTranscript: String?
    var summaryText: String?
    var manualNotes: String?
    var source: String?
    var localSource: String? = nil
    var engineIdentifier: String?
    var createdAt: Date
    var updatedAt: Date
    var manualNotesUpdatedAt: Date? = nil
    var startedAt: Date?
    var endedAt: Date?
    var durationSeconds: Double
    var wordCount: Int
    var isDeleted: Bool
    var cloudChangeTag: String?
    var cloudSystemFields: Data? = nil
}

enum SyncOrigin: Sendable, Equatable {
    case thisIPhone
    case thisAppleWatch
    case fromMac

    static func classify(
        source: String?,
        engineIdentifier: String? = nil,
        cloudRecordName: String? = nil,
        importedFromCloud: Bool = false
    ) -> SyncOrigin {
        if isMacGeneratedCloudRecordName(cloudRecordName) {
            return .fromMac
        }

        if let source = normalized(source) {
            if isWatchSource(source) {
                return .thisAppleWatch
            }
            return isLocalSource(source) ? .thisIPhone : .fromMac
        }

        if normalized(engineIdentifier) == "icloud" || importedFromCloud {
            return .fromMac
        }

        return .thisIPhone
    }

    static func isWatchSource(_ value: String?) -> Bool {
        guard let source = normalized(value) else { return false }
        return source == "watch" || source == "watch-remote-iphone"
    }

    private static func normalized(_ value: String?) -> String? {
        let normalized = value?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return normalized?.isEmpty == false ? normalized : nil
    }

    private static func isLocalSource(_ source: String) -> Bool {
        switch source {
        case "ios", "iphone", "app", "keyboard", "keyboard_inline", "action_button", "action_button_clipboard":
            true
        default:
            false
        }
    }

    private static func isMacGeneratedCloudRecordName(_ cloudRecordName: String?) -> Bool {
        guard let cloudRecordName = normalized(cloudRecordName) else { return false }
        return cloudRecordName.hasPrefix("dictation-") || cloudRecordName.hasPrefix("meeting-")
    }
}

struct DictationRequest: Codable, Sendable, Equatable, Identifiable {
    let id: UUID
    let createdAt: Date
    let sourceBundleIdentifier: String?

    init(
        id: UUID = UUID(),
        createdAt: Date = .now,
        sourceBundleIdentifier: String? = nil
    ) {
        self.id = id
        self.createdAt = createdAt
        self.sourceBundleIdentifier = sourceBundleIdentifier
    }
}

struct DictationCommand: Codable, Sendable, Equatable {
    let requestID: UUID
    let action: DictationCommandAction
    let createdAt: Date

    init(
        requestID: UUID,
        action: DictationCommandAction,
        createdAt: Date = .now
    ) {
        self.requestID = requestID
        self.action = action
        self.createdAt = createdAt
    }
}

struct KeyboardHandoffState: Codable, Sendable, Equatable {
    let requestID: UUID?
    let phase: KeyboardHandoffPhase
    let message: String?
    let recoveryAttemptCount: Int
    let recoveryAction: DictationCommandAction?
    let createdAt: Date
    let updatedAt: Date

    init(
        requestID: UUID?,
        phase: KeyboardHandoffPhase,
        message: String? = nil,
        recoveryAttemptCount: Int = 0,
        recoveryAction: DictationCommandAction? = nil,
        createdAt: Date = .now,
        updatedAt: Date = .now
    ) {
        self.requestID = requestID
        self.phase = phase
        self.message = message
        self.recoveryAttemptCount = recoveryAttemptCount
        self.recoveryAction = recoveryAction
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }

    /// Stop retains capture ownership: finish startup, then consume the pending
    /// command to save and transcribe audio. Cancellation must abort startup.
    func permitsCaptureStartup(for requestID: UUID) -> Bool {
        self.requestID == requestID
            && [.startRequested, .startAcknowledged, .stopRequested].contains(phase)
            && recoveryAction != .cancel
    }

    /// Saved results no longer reserve capture ownership. Recovery and
    /// cancellation-in-progress retain ownership until they settle.
    var canReleaseRequest: Bool {
        [.idle, .resultReady, .inserted, .cancelled, .copyRequired, .failed].contains(phase)
    }

    /// Shared by both writers; ordinary progress can skip stages but cannot
    /// reverse them. Recovery remains an explicit escape path in existing states.
    func accepts(_ next: KeyboardHandoffState) -> Bool {
        guard requestID == next.requestID else { return true }
        if phase == .inserted || phase == .cancelled { return next.phase == phase }
        if phase == .copyRequired { return [.copyRequired, .inserted].contains(next.phase) }
        if phase == .resultReady {
            return [.resultReady, .copyRequired, .inserted, .cancelRequested, .cancelled].contains(next.phase)
                || (next.phase == .recoveryRequested && next.recoveryAction == .cancel)
        }
        if phase == .cancelRequested || (phase == .recoveryRequested && recoveryAction == .cancel) {
            return [.cancelRequested, .cancelled, .failed].contains(next.phase)
                || (next.phase == .recoveryRequested && next.recoveryAction == .cancel)
        }
        if next.phase == .cancelRequested || next.phase == .cancelled { return true }
        if next.phase == .failed || next.phase == .recoveryRequested { return true }
        if phase == .failed || phase == .recoveryRequested { return true }
        let progress: [KeyboardHandoffPhase] = [
            .idle, .startRequested, .startAcknowledged, .recordingStarted,
            .stopRequested, .stopAcknowledged, .audioSaved, .transcribingStarted,
            .resultReady, .copyRequired, .inserted
        ]
        guard let currentIndex = progress.firstIndex(of: phase),
              let nextIndex = progress.firstIndex(of: next.phase) else { return false }
        return nextIndex >= currentIndex
    }

    func advanced(
        to phase: KeyboardHandoffPhase,
        message: String? = nil,
        recoveryAttemptCount: Int? = nil,
        recoveryAction: DictationCommandAction? = nil,
        updatedAt: Date = .now
    ) -> KeyboardHandoffState {
        KeyboardHandoffState(
            requestID: requestID,
            phase: phase,
            message: message,
            recoveryAttemptCount: recoveryAttemptCount ?? self.recoveryAttemptCount,
            recoveryAction: recoveryAction ?? self.recoveryAction,
            createdAt: createdAt,
            updatedAt: updatedAt
        )
    }

    static let idle = KeyboardHandoffState(requestID: nil, phase: .idle)
}

enum KeyboardHandoffRecoveryAction: Sendable, Equatable {
    case none
    case retry(DictationCommandAction, KeyboardHandoffState)
    case recover(KeyboardHandoffState)
}

struct KeyboardHandoffRecoveryPolicy: Sendable, Equatable {
    let staleStartInterval: TimeInterval
    let staleRecordingInterval: TimeInterval
    let staleStopRequestInterval: TimeInterval
    let staleTranscribingInterval: TimeInterval
    let runtimeFreshnessInterval: TimeInterval

    static let keyboardDefaults = KeyboardHandoffRecoveryPolicy(
        staleStartInterval: 10,
        staleRecordingInterval: 45,
        staleStopRequestInterval: 8,
        staleTranscribingInterval: 120,
        runtimeFreshnessInterval: 15
    )

    func action(
        for state: KeyboardHandoffState,
        latestRuntimeStatus: KeyboardRuntimeStatus?,
        canUseRuntimeStart: Bool,
        now: Date = .now
    ) -> KeyboardHandoffRecoveryAction {
        guard let requestID = state.requestID else { return .none }

        if let latestRuntimeStatus,
           latestRuntimeStatus.activeRequestID == requestID,
           now.timeIntervalSince(latestRuntimeStatus.updatedAt) < runtimeFreshnessInterval,
           [.recording, .transcribing].contains(latestRuntimeStatus.phase),
           state.phase != .stopRequested
        {
            return .none
        }

        let threshold: TimeInterval
        let retryAction: DictationCommandAction?
        let recoveryMessage: String

        switch state.phase {
        case .startRequested, .startAcknowledged:
            threshold = staleStartInterval
            retryAction = .start
            recoveryMessage = "Open Muesli to start"
        case .recordingStarted:
            threshold = staleRecordingInterval
            retryAction = nil
            recoveryMessage = "Open Muesli to continue"
        case .stopRequested:
            threshold = staleStopRequestInterval
            retryAction = .stop
            recoveryMessage = "Open Muesli to finish"
        case .cancelRequested:
            threshold = staleStopRequestInterval
            retryAction = .cancel
            recoveryMessage = "Open Muesli to cancel"
        case .stopAcknowledged, .audioSaved, .transcribingStarted:
            threshold = staleTranscribingInterval
            retryAction = nil
            recoveryMessage = "Open Muesli to finish"
        case .recoveryRequested:
            return .recover(state)
        default:
            return .none
        }

        guard now.timeIntervalSince(state.updatedAt) > threshold else {
            return .none
        }

        if let retryAction, state.recoveryAttemptCount == 0, canUseRuntimeStart {
            let retryMessage = switch retryAction {
            case .start: "Retrying start"
            case .stop: "Retrying stop"
            case .cancel: "Retrying cancellation"
            }
            let retrying = state.advanced(
                to: state.phase,
                message: retryMessage,
                recoveryAttemptCount: 1,
                updatedAt: now
            )
            return .retry(retryAction, retrying)
        }

        let recovery = state.advanced(
            to: .recoveryRequested,
            message: recoveryMessage,
            recoveryAttemptCount: max(state.recoveryAttemptCount, 1),
            recoveryAction: retryAction,
            updatedAt: now
        )
        return .recover(recovery)
    }
}

struct DictationResult: Codable, Sendable, Equatable, Identifiable {
    let id: UUID
    let requestID: UUID
    let sessionID: UUID?
    let text: String
    let createdAt: Date
    let engineIdentifier: String
    let source: String?

    init(
        id: UUID = UUID(),
        requestID: UUID,
        sessionID: UUID? = nil,
        text: String,
        createdAt: Date = .now,
        engineIdentifier: String,
        source: String? = nil
    ) {
        self.id = id
        self.requestID = requestID
        self.sessionID = sessionID
        self.text = text
        self.createdAt = createdAt
        self.engineIdentifier = engineIdentifier
        self.source = source
    }

    var syncOrigin: SyncOrigin {
        SyncOrigin.classify(source: source, engineIdentifier: engineIdentifier)
    }

    var isWatchRemoteIPhone: Bool {
        source?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "watch-remote-iphone"
    }
}

struct RecordingSession: Codable, Sendable, Equatable, Identifiable {
    let id: UUID
    let requestID: UUID?
    let kind: RecordingSessionKind
    var title: String?
    let createdAt: Date
    var startedAt: Date?
    var endedAt: Date?
    var phase: RecordingSessionPhase
    var audioFileName: String?
    var keepsAudioRecording: Bool
    var transcriptID: UUID?
    var engineIdentifier: String?
    var source: String?
    var cloudRecordName: String?
    var manualNotes: String?
    var errorMessage: String?
    var isLongForm: Bool
    var longFormActivatedAt: Date?
    var longFormThresholdSeconds: Int?
    var hasDurableAudioCheckpoint: Bool
    var protectedAudioUntilTranscriptCompletes: Bool
    var transcriptionRetryCount: Int
    var lastTranscriptionAttemptAt: Date?
    var lastTranscriptionFailureReason: VoiceNoteTranscriptionFailureReason?
    var scratchpadText: String?
    var longFormRecoveryValidatedAt: Date?
    var meetingOperationID: UUID?

    init(
        id: UUID = UUID(),
        requestID: UUID? = nil,
        kind: RecordingSessionKind,
        title: String? = nil,
        createdAt: Date = .now,
        startedAt: Date? = nil,
        endedAt: Date? = nil,
        phase: RecordingSessionPhase = .recording,
        audioFileName: String? = nil,
        keepsAudioRecording: Bool = false,
        transcriptID: UUID? = nil,
        engineIdentifier: String? = nil,
        source: String? = nil,
        cloudRecordName: String? = nil,
        manualNotes: String? = nil,
        errorMessage: String? = nil,
        isLongForm: Bool = false,
        longFormActivatedAt: Date? = nil,
        longFormThresholdSeconds: Int? = nil,
        hasDurableAudioCheckpoint: Bool = false,
        protectedAudioUntilTranscriptCompletes: Bool = false,
        transcriptionRetryCount: Int = 0,
        lastTranscriptionAttemptAt: Date? = nil,
        lastTranscriptionFailureReason: VoiceNoteTranscriptionFailureReason? = nil,
        scratchpadText: String? = nil,
        longFormRecoveryValidatedAt: Date? = nil,
        meetingOperationID: UUID? = nil
    ) {
        self.id = id
        self.requestID = requestID
        self.kind = kind
        self.title = title ?? kind.title
        self.createdAt = createdAt
        self.startedAt = startedAt
        self.endedAt = endedAt
        self.phase = phase
        self.audioFileName = audioFileName
        self.keepsAudioRecording = keepsAudioRecording
        self.transcriptID = transcriptID
        self.engineIdentifier = engineIdentifier
        self.source = source
        self.cloudRecordName = cloudRecordName
        self.manualNotes = manualNotes
        self.errorMessage = errorMessage
        self.isLongForm = isLongForm
        self.longFormActivatedAt = longFormActivatedAt
        self.longFormThresholdSeconds = longFormThresholdSeconds
        self.hasDurableAudioCheckpoint = hasDurableAudioCheckpoint
        self.protectedAudioUntilTranscriptCompletes = protectedAudioUntilTranscriptCompletes
        self.transcriptionRetryCount = transcriptionRetryCount
        self.lastTranscriptionAttemptAt = lastTranscriptionAttemptAt
        self.lastTranscriptionFailureReason = lastTranscriptionFailureReason
        self.scratchpadText = scratchpadText
        self.longFormRecoveryValidatedAt = longFormRecoveryValidatedAt
        self.meetingOperationID = meetingOperationID
    }

    var duration: TimeInterval? {
        guard let startedAt else { return nil }
        return (endedAt ?? .now).timeIntervalSince(startedAt)
    }

    var hasUserAuthoredNotes: Bool {
        [manualNotes, scratchpadText].contains { value in
            guard let value else { return false }
            return !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
    }

    /// Notepad capture promotes to long form immediately, before the normal
    /// duration threshold. This keeps that distinction recoverable from the
    /// existing persisted fields without adding a new storage column.
    var startedAsNotepad: Bool {
        guard kind == .quickDictation,
              isLongForm,
              scratchpadText != nil,
              let startedAt,
              let longFormActivatedAt,
              let longFormThresholdSeconds,
              longFormThresholdSeconds > 0
        else { return false }

        return longFormActivatedAt.timeIntervalSince(startedAt) < Double(longFormThresholdSeconds)
    }

    var isKeyboardOwnedVoiceNote: Bool {
        kind == .keyboardDictation
            || source?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "keyboard"
    }

    var hasActiveVoiceNoteWork: Bool {
        kind != .meeting
            && [.recording, .transcriptionQueued, .transcribing].contains(phase)
    }

    var voiceNoteDurabilityEvidence: VoiceNoteDurabilityEvidence {
        if hasDurableAudioCheckpoint {
            return .durableCheckpoint
        }
        return audioFileName == nil ? .unavailable : .audioReferenceOnly
    }

    var canRetryVoiceNoteTranscription: Bool {
        kind != .meeting
            && phase == .failed
            && (protectedAudioUntilTranscriptCompletes || (isLongForm && voiceNoteDurabilityEvidence == .durableCheckpoint))
            && audioFileName != nil
    }

    var syncOrigin: SyncOrigin {
        SyncOrigin.classify(
            source: source,
            engineIdentifier: engineIdentifier,
            cloudRecordName: cloudRecordName
        )
    }

    var isWatchRemoteIPhone: Bool {
        source?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "watch-remote-iphone"
    }

    enum CodingKeys: String, CodingKey {
        case id
        case requestID
        case kind
        case title
        case createdAt
        case startedAt
        case endedAt
        case phase
        case audioFileName
        case keepsAudioRecording
        case transcriptID
        case engineIdentifier
        case source
        case cloudRecordName
        case manualNotes
        case errorMessage
        case isLongForm
        case longFormActivatedAt
        case longFormThresholdSeconds
        case hasDurableAudioCheckpoint
        case protectedAudioUntilTranscriptCompletes
        case transcriptionRetryCount
        case lastTranscriptionAttemptAt
        case lastTranscriptionFailureReason
        case scratchpadText
        case longFormRecoveryValidatedAt
        case meetingOperationID
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        requestID = try container.decodeIfPresent(UUID.self, forKey: .requestID)
        kind = try container.decode(RecordingSessionKind.self, forKey: .kind)
        title = try container.decodeIfPresent(String.self, forKey: .title) ?? kind.title
        createdAt = try container.decodeIfPresent(Date.self, forKey: .createdAt) ?? .now
        startedAt = try container.decodeIfPresent(Date.self, forKey: .startedAt)
        endedAt = try container.decodeIfPresent(Date.self, forKey: .endedAt)
        phase = try container.decodeIfPresent(RecordingSessionPhase.self, forKey: .phase) ?? .recording
        audioFileName = try container.decodeIfPresent(String.self, forKey: .audioFileName)
        keepsAudioRecording = try container.decodeIfPresent(Bool.self, forKey: .keepsAudioRecording) ?? false
        transcriptID = try container.decodeIfPresent(UUID.self, forKey: .transcriptID)
        engineIdentifier = try container.decodeIfPresent(String.self, forKey: .engineIdentifier)
        source = try container.decodeIfPresent(String.self, forKey: .source)
        cloudRecordName = try container.decodeIfPresent(String.self, forKey: .cloudRecordName)
        manualNotes = try container.decodeIfPresent(String.self, forKey: .manualNotes)
        errorMessage = try container.decodeIfPresent(String.self, forKey: .errorMessage)
        isLongForm = try container.decodeIfPresent(Bool.self, forKey: .isLongForm) ?? false
        longFormActivatedAt = try container.decodeIfPresent(Date.self, forKey: .longFormActivatedAt)
        longFormThresholdSeconds = try container.decodeIfPresent(Int.self, forKey: .longFormThresholdSeconds)
        hasDurableAudioCheckpoint = try container.decodeIfPresent(
            Bool.self,
            forKey: .hasDurableAudioCheckpoint
        ) ?? false
        protectedAudioUntilTranscriptCompletes = try container.decodeIfPresent(
            Bool.self,
            forKey: .protectedAudioUntilTranscriptCompletes
        ) ?? false
        transcriptionRetryCount = try container.decodeIfPresent(Int.self, forKey: .transcriptionRetryCount) ?? 0
        lastTranscriptionAttemptAt = try container.decodeIfPresent(Date.self, forKey: .lastTranscriptionAttemptAt)
        lastTranscriptionFailureReason = try container.decodeIfPresent(
            VoiceNoteTranscriptionFailureReason.self,
            forKey: .lastTranscriptionFailureReason
        )
        scratchpadText = try container.decodeIfPresent(String.self, forKey: .scratchpadText)
        longFormRecoveryValidatedAt = try container.decodeIfPresent(
            Date.self,
            forKey: .longFormRecoveryValidatedAt
        )
        meetingOperationID = try container.decodeIfPresent(UUID.self, forKey: .meetingOperationID)
    }
}

struct Transcript: Codable, Sendable, Equatable, Identifiable {
    let id: UUID
    let sessionID: UUID
    let text: String
    let createdAt: Date
    let engineIdentifier: String
    let speakerTranscript: String?
    let summaryText: String?
    let diarizationState: MeetingProcessingState
    let diarizationErrorMessage: String?
    let summaryState: MeetingProcessingState
    let summaryBackend: String?
    let summaryModel: String?
    let summaryErrorMessage: String?

    init(
        id: UUID = UUID(),
        sessionID: UUID,
        text: String,
        createdAt: Date = .now,
        engineIdentifier: String,
        speakerTranscript: String? = nil,
        summaryText: String? = nil,
        diarizationState: MeetingProcessingState = .notStarted,
        diarizationErrorMessage: String? = nil,
        summaryState: MeetingProcessingState = .notStarted,
        summaryBackend: String? = nil,
        summaryModel: String? = nil,
        summaryErrorMessage: String? = nil
    ) {
        self.id = id
        self.sessionID = sessionID
        self.text = text
        self.createdAt = createdAt
        self.engineIdentifier = engineIdentifier
        self.speakerTranscript = speakerTranscript
        self.summaryText = summaryText
        self.diarizationState = diarizationState
        self.diarizationErrorMessage = diarizationErrorMessage
        self.summaryState = summaryState
        self.summaryBackend = summaryBackend
        self.summaryModel = summaryModel
        self.summaryErrorMessage = summaryErrorMessage
    }

    enum CodingKeys: String, CodingKey {
        case id
        case sessionID
        case text
        case createdAt
        case engineIdentifier
        case speakerTranscript
        case summaryText
        case diarizationState
        case diarizationErrorMessage
        case summaryState
        case summaryBackend
        case summaryModel
        case summaryErrorMessage
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        sessionID = try container.decode(UUID.self, forKey: .sessionID)
        text = try container.decode(String.self, forKey: .text)
        createdAt = try container.decodeIfPresent(Date.self, forKey: .createdAt) ?? .now
        engineIdentifier = try container.decode(String.self, forKey: .engineIdentifier)
        speakerTranscript = try container.decodeIfPresent(String.self, forKey: .speakerTranscript)
        summaryText = try container.decodeIfPresent(String.self, forKey: .summaryText)
        diarizationState = try container.decodeIfPresent(MeetingProcessingState.self, forKey: .diarizationState) ?? .notStarted
        diarizationErrorMessage = try container.decodeIfPresent(String.self, forKey: .diarizationErrorMessage)
        summaryState = try container.decodeIfPresent(MeetingProcessingState.self, forKey: .summaryState) ?? .notStarted
        summaryBackend = try container.decodeIfPresent(String.self, forKey: .summaryBackend)
        summaryModel = try container.decodeIfPresent(String.self, forKey: .summaryModel)
        summaryErrorMessage = try container.decodeIfPresent(String.self, forKey: .summaryErrorMessage)
    }
}

/// A dictionary word or a spoken shortcut. Mirrors muesli for Mac's `CustomWord`
/// so entries sync between devices without losing meaning
/// (see docs/icloud-settings-sync.md).
struct CustomWord: Codable, Sendable, Equatable, Identifiable {
    enum Kind: String, Codable, Sendable, CaseIterable {
        case vocabulary
        case shortcut
    }

    var id: UUID
    var kind: Kind
    /// The preferred spelling, or the spoken trigger for a shortcut.
    var word: String
    /// Other ways the word is heard; each is replaced with `word`.
    var aliases: [String]
    /// A shortcut's expansion, kept exactly, including whitespace and newlines.
    var replacement: String?
    var matchingThreshold: Double
    var createdAt: Date
    var isEnabled: Bool

    /// Matches muesli for Mac: the replacement when there is one, otherwise the word.
    var targetWord: String {
        replacement ?? word
    }

    var displayLabel: String {
        if kind == .vocabulary { return targetWord }
        if let replacement, !replacement.isEmpty {
            return "\(word) → \(replacement)"
        }
        return word
    }

    init(
        id: UUID = UUID(),
        word: String,
        replacement: String? = nil,
        matchingThreshold: Double = 0.85,
        aliases: [String] = [],
        kind: Kind? = nil,
        createdAt: Date = .now,
        isEnabled: Bool = true
    ) {
        self.id = id
        self.kind = kind ?? (replacement == "" ? .shortcut : .vocabulary)
        self.word = word
        self.aliases = aliases
        self.replacement = replacement
        self.matchingThreshold = Self.clampedThreshold(matchingThreshold)
        self.createdAt = createdAt
        self.isEnabled = isEnabled
    }

    enum CodingKeys: String, CodingKey {
        case id
        case kind
        case word
        case aliases
        case replacement
        case matchingThreshold = "matching_threshold"
        case createdAt = "created_at"
        case isEnabled = "is_enabled"
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = (try? container.decode(UUID.self, forKey: .id)) ?? UUID()
        word = try container.decode(String.self, forKey: .word)
        aliases = (try? container.decode([String].self, forKey: .aliases)) ?? []
        replacement = try container.decodeIfPresent(String.self, forKey: .replacement)
        kind = (try? container.decode(Kind.self, forKey: .kind)) ?? (replacement == "" ? .shortcut : .vocabulary)
        matchingThreshold = Self.clampedThreshold(
            (try? container.decode(Double.self, forKey: .matchingThreshold)) ?? 0.85
        )
        createdAt = (try? container.decode(Date.self, forKey: .createdAt)) ?? .now
        isEnabled = (try? container.decode(Bool.self, forKey: .isEnabled)) ?? true
    }

    /// Older spelling pairs store the mishearing in `word` and the preferred spelling
    /// in `replacement`. The matcher treats them as a preferred word with an alias.
    var spellingCorrection: CustomWord? {
        guard kind == .vocabulary, let replacement else { return nil }
        let source = word.trimmingCharacters(in: .whitespacesAndNewlines)
        let target = replacement.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !source.isEmpty, !target.isEmpty, source.caseInsensitiveCompare(target) != .orderedSame else { return nil }
        var preferred = CustomWord(
            id: id,
            word: replacement,
            matchingThreshold: matchingThreshold,
            createdAt: createdAt,
            isEnabled: isEnabled
        )
        preferred.addAliases([source] + aliases)
        return preferred
    }

    mutating func addAliases(_ additional: [String]) {
        var known = Set(([word, targetWord] + aliases).map { $0.lowercased() })
        aliases += additional.filter { known.insert($0.lowercased()).inserted }
    }

    private static func clampedThreshold(_ value: Double) -> Double {
        min(max(value, 0.70), 0.95)
    }
}

struct DictationStatus: Codable, Sendable, Equatable {
    let requestID: UUID?
    let phase: DictationPhase
    let message: String?
    let updatedAt: Date

    init(
        requestID: UUID?,
        phase: DictationPhase,
        message: String? = nil,
        updatedAt: Date = .now
    ) {
        self.requestID = requestID
        self.phase = phase
        self.message = message
        self.updatedAt = updatedAt
    }

    static let idle = DictationStatus(requestID: nil, phase: .idle)
}

struct KeyboardExtensionStatus: Codable, Sendable, Equatable {
    let lastSeenAt: Date
    let hasOpenAccess: Bool
    let isVisible: Bool

    init(lastSeenAt: Date, hasOpenAccess: Bool, isVisible: Bool = true) {
        self.lastSeenAt = lastSeenAt
        self.hasOpenAccess = hasOpenAccess
        self.isVisible = isVisible
    }

    private enum CodingKeys: String, CodingKey {
        case lastSeenAt
        case hasOpenAccess
        case isVisible
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        lastSeenAt = try container.decode(Date.self, forKey: .lastSeenAt)
        hasOpenAccess = try container.decode(Bool.self, forKey: .hasOpenAccess)
        // Status records written before Action Button support only represented
        // a successful keyboard launch, so preserve that historical meaning.
        isVisible = try container.decodeIfPresent(Bool.self, forKey: .isVisible) ?? true
    }
}

struct KeyboardRuntimeStatus: Codable, Sendable, Equatable {
    let isActive: Bool
    let activeRequestID: UUID?
    let phase: DictationPhase
    let message: String?
    let supportsBackgroundStart: Bool
    let canAcceptStartCommand: Bool
    let inputLevel: Double
    let updatedAt: Date

    init(
        isActive: Bool,
        activeRequestID: UUID? = nil,
        phase: DictationPhase = .idle,
        message: String? = nil,
        supportsBackgroundStart: Bool = false,
        canAcceptStartCommand: Bool? = nil,
        inputLevel: Double = 0,
        updatedAt: Date = .now
    ) {
        self.isActive = isActive
        self.activeRequestID = activeRequestID
        self.phase = phase
        self.message = message
        self.supportsBackgroundStart = supportsBackgroundStart
        self.canAcceptStartCommand = canAcceptStartCommand ?? (isActive && supportsBackgroundStart)
        self.inputLevel = min(max(inputLevel, 0), 1)
        self.updatedAt = updatedAt
    }

    private enum CodingKeys: String, CodingKey {
        case isActive
        case activeRequestID
        case phase
        case message
        case supportsBackgroundStart
        case canAcceptStartCommand
        case inputLevel
        case updatedAt
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        isActive = try container.decode(Bool.self, forKey: .isActive)
        activeRequestID = try container.decodeIfPresent(UUID.self, forKey: .activeRequestID)
        phase = try container.decode(DictationPhase.self, forKey: .phase)
        message = try container.decodeIfPresent(String.self, forKey: .message)
        supportsBackgroundStart = try container.decodeIfPresent(Bool.self, forKey: .supportsBackgroundStart) ?? false
        canAcceptStartCommand = try container.decodeIfPresent(Bool.self, forKey: .canAcceptStartCommand) ?? (isActive && supportsBackgroundStart)
        inputLevel = try container.decodeIfPresent(Double.self, forKey: .inputLevel) ?? 0
        updatedAt = try container.decode(Date.self, forKey: .updatedAt)
    }
}

struct KeyboardLiveTranscript: Codable, Sendable, Equatable {
    let requestID: UUID
    let text: String
    let isFinal: Bool
    let updatedAt: Date

    init(
        requestID: UUID,
        text: String,
        isFinal: Bool = false,
        updatedAt: Date = .now
    ) {
        self.requestID = requestID
        self.text = text
        self.isFinal = isFinal
        self.updatedAt = updatedAt
    }
}

/// The user's choice, independent of the audio's duration.
enum AudioImportDestination: Hashable {
    case voiceNote
    case meeting

    func session(id: UUID, title: String, duration: TimeInterval, audioFileName: String) -> RecordingSession {
        RecordingSession(id: id, requestID: self == .voiceNote ? id : nil,
            kind: self == .voiceNote ? .quickDictation : .meeting, title: title,
            startedAt: .now.addingTimeInterval(-duration), endedAt: .now,
            phase: .transcriptionQueued, audioFileName: audioFileName,
            keepsAudioRecording: true, source: "app",
            hasDurableAudioCheckpoint: true, protectedAudioUntilTranscriptCompletes: true)
    }
}

/// Durable SQLite representation of a Watch-originated import job (`watch_import_jobs`).
/// Kept free of `WatchShared` so app extensions sharing `Shared/` do not link watch contracts.
struct PersistedWatchImportJob: Codable, Sendable, Equatable, Identifiable {
    let captureID: UUID
    var kind: String
    var source: String
    var state: String
    var expectedSegmentCount: Int?
    var sessionID: UUID?
    var manifestPayload: Data?
    var resultPayload: Data?
    var failureReason: String?
    var updatedAt: Date
    var revision: Int64
    var payload: Data

    var id: UUID { captureID }

    init(
        captureID: UUID,
        kind: String,
        source: String,
        state: String,
        expectedSegmentCount: Int? = nil,
        sessionID: UUID? = nil,
        manifestPayload: Data? = nil,
        resultPayload: Data? = nil,
        failureReason: String? = nil,
        updatedAt: Date = .now,
        revision: Int64 = 0,
        payload: Data = Data()
    ) {
        self.captureID = captureID
        self.kind = kind
        self.source = source
        self.state = state
        self.expectedSegmentCount = expectedSegmentCount
        self.sessionID = sessionID
        self.manifestPayload = manifestPayload
        self.resultPayload = resultPayload
        self.failureReason = failureReason
        self.updatedAt = updatedAt
        self.revision = revision
        self.payload = payload
    }
}

/// Durable SQLite representation of a verified staged Watch audio segment (`watch_import_segments`).
struct PersistedWatchImportSegment: Codable, Sendable, Equatable {
    let captureID: UUID
    let segmentIndex: Int
    var fileName: String
    var byteCount: Int
    var sha256Hex: String
    var descriptorPayload: Data
    var verifiedAt: Date

    init(
        captureID: UUID,
        segmentIndex: Int,
        fileName: String,
        byteCount: Int,
        sha256Hex: String,
        descriptorPayload: Data,
        verifiedAt: Date = .now
    ) {
        self.captureID = captureID
        self.segmentIndex = segmentIndex
        self.fileName = fileName
        self.byteCount = byteCount
        self.sha256Hex = sha256Hex
        self.descriptorPayload = descriptorPayload
        self.verifiedAt = verifiedAt
    }
}

/// Compact summary of a Watch-originated capture stored on iPhone, ready to map
/// into `WatchResultSummary` (bounded to the 20 most recent Watch-originated items).
struct PersistedWatchHistorySummary: Codable, Sendable, Equatable, Identifiable {
    static let transcriptPreviewLimit = 600

    let captureID: UUID
    let kind: RecordingSessionKind
    let source: String
    let isCompleted: Bool
    let resolvedTitle: String
    let durationSeconds: Double
    let wordCount: Int
    let transcriptPreview: String
    let failureReason: String?
    let updatedAt: Date

    var id: UUID { captureID }

    static func boundedPreview(_ text: String, kind: RecordingSessionKind) -> String {
        guard kind != .meeting else { return "" }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count > transcriptPreviewLimit else { return trimmed }
        return String(trimmed.prefix(transcriptPreviewLimit))
    }
}
