import Foundation

enum MuesliPreferences {
    static let appearanceModeKey = "muesli.appearance.mode"
    static let accentThemeKey = "muesli.appearance.accent"
    static let liveActivitiesForDictationsKey = "muesli.liveActivities.dictations"
    static let liveActivitiesForMeetingsKey = "muesli.liveActivities.meetings"

    static let keyboardSessionModeKey = "muesli.keyboardSession.enabled"
    static let retiredKeyboardSessionModeKey = "muesli.keyboardSession.keepReadyBetweenDictations"

    static func migrateKeyboardSessionPreference(in defaults: UserDefaults = .standard) {
        // The experimental build's choice is newer than the original stored value.
        if let choice = defaults.object(forKey: retiredKeyboardSessionModeKey) as? Bool {
            defaults.set(choice, forKey: keyboardSessionModeKey)
            defaults.removeObject(forKey: retiredKeyboardSessionModeKey)
        }
    }
    static let fillerWordRemovalKey = "muesli.transcription.fillerWordRemoval"
    static let customDictionaryKey = "muesli.transcription.customDictionary"
    static let transcriptionModelKey = "muesli.transcription.localModel"
    static let manuallyRemovedTranscriptionModelKey = "muesli.transcription.manuallyRemovedModel"
    static let keepDictationAudioRecordingsKey = "muesli.dictations.keepAudioRecordings"
    static let longVoiceNoteModeEnabledKey = "muesli.dictations.longVoiceNoteMode.enabled"
    static let longVoiceNoteThresholdSecondsKey = "muesli.dictations.longVoiceNoteMode.thresholdSeconds"
    static let keepMeetingAudioRecordingsKey = "muesli.meetings.keepAudioRecordings"
    static let recordingMicrophonePreferenceKey = "muesli.recording.microphonePreference"
    static let meetingSummariesEnabledKey = "muesli.meetings.summaries.enabled"
    static let meetingSummaryBackendKey = "muesli.meetings.summary.backend"
    static let openRouterModelKey = "muesli.meetings.summary.openRouter.model"
    static let openAIModelKey = "muesli.meetings.summary.openAI.model"
    static let anthropicModelKey = "muesli.meetings.summary.anthropic.model"
    static let chatGPTModelKey = "muesli.meetings.summary.chatGPT.model"
    static let customLLMURLKey = "muesli.meetings.summary.customLLM.url"
    static let customLLMFormatKey = "muesli.meetings.summary.customLLM.format"
    static let customLLMModelKey = "muesli.meetings.summary.customLLM.model"
    static let meetingTemplateKey = "muesli.meetings.template"
    static let iCloudSyncEnabledKey = "muesli.sync.icloud.enabled"
    static let pinnedSectionsKey = "muesli.navigation.pinnedSections"
    static let actionButtonOnboardingCompletedKey = "muesli.actionButton.onboarding.completed"
    static let actionButtonSelectedModeKey = "muesli.actionButton.selectedMode"
    static let actionButtonVerifiedModePrefix = "muesli.actionButton.verified."
    static let actionButtonInvitationDismissedKey = "muesli.actionButton.invitation.dismissed"

    static var appearanceMode: MuesliAppearanceMode {
        MuesliAppearanceMode(
            rawValue: UserDefaults.standard.string(forKey: appearanceModeKey) ?? ""
        ) ?? .system
    }

    static var accentTheme: MuesliAccentTheme {
        MuesliAccentTheme.resolved(
            rawValue: UserDefaults.standard.string(forKey: accentThemeKey) ?? ""
        )
    }

    static var liveActivitiesForDictationsEnabled: Bool {
        bool(for: liveActivitiesForDictationsKey, defaultValue: true)
    }

    static var liveActivitiesForMeetingsEnabled: Bool {
        bool(for: liveActivitiesForMeetingsKey, defaultValue: true)
    }

    /// Keeps Muesli's mic on between keyboard dictations, so the keyboard can
    /// use the app's models. Off by default: the keyboard records by itself.
    static var keyboardSessionModeEnabled: Bool {
        bool(for: keyboardSessionModeKey, defaultValue: false)
    }

    static var fillerWordRemovalEnabled: Bool {
        bool(for: fillerWordRemovalKey, defaultValue: true)
    }

    static var customDictionaryEnabled: Bool {
        bool(for: customDictionaryKey, defaultValue: true)
    }

    static var transcriptionModel: LocalTranscriptionModel {
        let model = LocalTranscriptionModel(
            rawValue: UserDefaults.standard.string(forKey: transcriptionModelKey) ?? ""
        ) ?? .defaultModel
        return model.isAvailable ? model : .defaultModel
    }

    static var manuallyRemovedTranscriptionModel: LocalTranscriptionModel? {
        LocalTranscriptionModel(
            rawValue: UserDefaults.standard.string(forKey: manuallyRemovedTranscriptionModelKey) ?? ""
        )
    }

    static var keepDictationAudioRecordingsEnabled: Bool {
        bool(for: keepDictationAudioRecordingsKey, defaultValue: false)
    }

    static var longVoiceNoteModeEnabled: Bool {
        bool(for: longVoiceNoteModeEnabledKey, defaultValue: true)
    }

    static var longVoiceNoteThresholdSeconds: Int {
        clampedLongVoiceNoteThreshold(
            UserDefaults.standard.object(forKey: longVoiceNoteThresholdSecondsKey) as? Int ?? 60
        )
    }

    static func clampedLongVoiceNoteThreshold(_ value: Int) -> Int {
        min(max(value, 30), 600)
    }

    static func longVoiceNoteThresholdLabel(_ value: Int) -> String {
        let seconds = clampedLongVoiceNoteThreshold(value)
        if seconds == 60 { return "1 min" }
        if seconds % 60 == 0 { return "\(seconds / 60) min" }
        if seconds > 60 { return "\(seconds / 60)m \(seconds % 60)s" }
        return "\(seconds) sec"
    }

    static var keepMeetingAudioRecordingsEnabled: Bool {
        bool(for: keepMeetingAudioRecordingsKey, defaultValue: false)
    }

    static var recordingMicrophonePreference: RecordingMicrophonePreference {
        RecordingMicrophonePreference(
            rawValue: UserDefaults.standard.string(forKey: recordingMicrophonePreferenceKey) ?? ""
        ) ?? .automatic
    }

    static var meetingSummariesEnabled: Bool {
        bool(for: meetingSummariesEnabledKey, defaultValue: false)
    }

    static var iCloudSyncEnabled: Bool {
        bool(for: iCloudSyncEnabledKey, defaultValue: false)
    }

    static var meetingSummaryBackend: MeetingSummaryBackend {
        MeetingSummaryBackend(
            rawValue: UserDefaults.standard.string(forKey: meetingSummaryBackendKey) ?? ""
        ) ?? .openRouter
    }

    static var meetingTemplate: MeetingTemplateChoice {
        MeetingTemplateChoice.resolve(
            UserDefaults.standard.string(forKey: meetingTemplateKey) ?? "",
            syncedTemplates: MeetingTemplateChoice.loadSyncedTemplates()
        )
    }

    static var openRouterModel: String {
        let value = UserDefaults.standard.string(forKey: openRouterModelKey) ?? ""
        let trimmedValue = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedValue.isEmpty else { return MeetingSummaryBackend.defaultOpenRouterModel }
        return trimmedValue
    }

    static var chatGPTModel: String {
        let value = UserDefaults.standard.string(forKey: chatGPTModelKey) ?? ""
        let trimmedValue = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedValue.isEmpty else { return MeetingSummaryBackend.defaultChatGPTModel }
        return trimmedValue
    }

    static var customLLMURL: String {
        (UserDefaults.standard.string(forKey: customLLMURLKey) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static var customLLMFormat: CustomLLMFormat {
        CustomLLMFormat(rawValue: UserDefaults.standard.string(forKey: customLLMFormatKey) ?? "") ?? .openAI
    }

    static func summaryModel(for backend: MeetingSummaryBackend) -> String {
        switch backend {
        case .chatGPT: return chatGPTModel
        case .openRouter: return openRouterModel
        case .openAI, .anthropic, .customLLM:
            let value = UserDefaults.standard.string(forKey: backend.modelPreferenceKey)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return value.isEmpty ? backend.defaultModel : value
        }
    }

    static func liveActivitiesEnabled(for kind: RecordingSessionKind) -> Bool {
        switch kind {
        case .quickDictation, .keyboardDictation:
            liveActivitiesForDictationsEnabled
        case .meeting:
            liveActivitiesForMeetingsEnabled
        }
    }

    private static func bool(for key: String, defaultValue: Bool) -> Bool {
        let defaults = UserDefaults.standard
        guard defaults.object(forKey: key) != nil else { return defaultValue }
        return defaults.bool(forKey: key)
    }
}

enum MeetingSummaryBackend: String, CaseIterable, Identifiable {
    case openRouter = "openrouter"
    case chatGPT = "chatgpt"
    case openAI = "openai"
    case anthropic = "anthropic"
    case customLLM = "custom_llm"

    static let defaultOpenRouterModel = "openrouter/free"
    static let defaultChatGPTModel = "gpt-6.1-sol"

    var id: String { rawValue }

    var label: String {
        switch self {
        case .openRouter:
            "OpenRouter"
        case .chatGPT:
            "ChatGPT"
        case .openAI: "OpenAI API"
        case .anthropic: "Anthropic"
        case .customLLM: "Custom LLM"
        }
    }

    var modelPreferenceKey: String {
        switch self {
        case .chatGPT: MuesliPreferences.chatGPTModelKey
        case .openRouter: MuesliPreferences.openRouterModelKey
        case .openAI: MuesliPreferences.openAIModelKey
        case .anthropic: MuesliPreferences.anthropicModelKey
        case .customLLM: MuesliPreferences.customLLMModelKey
        }
    }

    var presets: [SummaryModelPreset] {
        switch self {
        case .chatGPT: SummaryModelPreset.chatGPTModels
        case .openRouter: SummaryModelPreset.openRouterModels
        case .openAI: SummaryModelPreset.openAIModels
        case .anthropic: SummaryModelPreset.anthropicModels
        // A custom server's model names are the user's own, so telemetry reports them as "custom".
        case .customLLM: []
        }
    }

    var defaultModel: String {
        switch self {
        case .openRouter:
            Self.defaultOpenRouterModel
        case .chatGPT:
            Self.defaultChatGPTModel
        case .openAI: "gpt-6.1-sol"
        case .anthropic: "claude-sonnet-5-5"
        case .customLLM: ""
        }
    }
}

struct SummaryModelPreset: Identifiable, Hashable {
    let id: String
    let label: String

    // Aligned with macOS Models.swift; subscription and public API catalogs differ.
    static let chatGPTModels: [SummaryModelPreset] = [
        .init(id: "gpt-6.1-sol", label: "GPT-6.1 Sol"),
        .init(id: "gpt-6-astra", label: "GPT-6 Astra"),
        .init(id: "gpt-6-sol", label: "GPT-6 Sol"),
        .init(id: "gpt-6-luna", label: "GPT-6 Luna"),
    ]
    static let openAIModels = chatGPTModels + [.init(id: "chat-latest", label: "Chat Latest")]
    static let anthropicModels: [SummaryModelPreset] = [
        .init(id: "claude-sonnet-5-5", label: "Claude Sonnet 5.5"),
        .init(id: "claude-opus-5-5", label: "Claude Opus 5.5"),
        .init(id: "claude-fable-5-1", label: "Claude Fable 5.1"),
        .init(id: "claude-haiku-4-5-20251001", label: "Claude Haiku 4.5"),
    ]

    static let openRouterModels: [SummaryModelPreset] = [
        .init(id: "openrouter/free", label: "Auto (free models)"),
        SummaryModelPreset(id: "stepfun/step-3.5-flash:free", label: "Step 3.5 Flash (256k ctx)"),
        SummaryModelPreset(id: "nvidia/nemotron-3-super-120b-a12b:free", label: "Nemotron 3 Super 120B (262k ctx)"),
        SummaryModelPreset(id: "nvidia/nemotron-3-nano-30b-a3b:free", label: "Nemotron 3 Nano 30B (256k ctx)"),
        SummaryModelPreset(id: "arcee-ai/trinity-large-preview:free", label: "Trinity Large (131k ctx)"),
    ]

    static func menuPresets(
        _ presets: [SummaryModelPreset],
        currentModel: String,
        preserveCustomValue: Bool = true
    ) -> [SummaryModelPreset] {
        let trimmedModel = currentModel.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedModel.isEmpty else { return presets }
        guard !presets.contains(where: { $0.id == trimmedModel }) else { return presets }
        guard preserveCustomValue else { return presets }
        return presets + [SummaryModelPreset(id: trimmedModel, label: "Custom: \(trimmedModel)")]
    }

    static func telemetryIdentifier(for model: String, backend: MeetingSummaryBackend) -> String {
        let trimmedModel = model.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedModel.isEmpty else { return "unknown" }

        let presets = backend.presets
        return presets.contains(where: { $0.id == trimmedModel }) ? trimmedModel : "custom"
    }
}

/// A template the summary can follow: one that ships with the app, or a custom
/// template synced from the Mac. Its `id` is the value stored in preferences.
struct MeetingTemplateChoice: Identifiable, Equatable {
    static let syncedPrefix = "mac:"
    static let general = MeetingTemplateChoice(preset: .general)

    let id: String
    let label: String
    let detail: String
    let instructions: String
    let isFromMac: Bool

    init(preset: MeetingTemplatePreset) {
        id = preset.rawValue
        label = preset.label
        detail = preset.detail
        instructions = preset.instructions
        isFromMac = false
    }

    init(synced template: SyncedMeetingTemplate) {
        id = Self.syncedPrefix + template.id
        label = template.name
        detail = "From your Mac"
        instructions = template.prompt
        isFromMac = true
    }

    /// Telemetry never carries a template's name or id.
    var telemetryValue: String { isFromMac ? "mac_custom" : id }

    static func available(syncedTemplates: [SyncedMeetingTemplate]) -> [MeetingTemplateChoice] {
        MeetingTemplatePreset.allCases.map(Self.init(preset:)) + syncedTemplates.map(Self.init(synced:))
    }

    /// Falls back to the general preset when a Mac template was deleted.
    static func resolve(_ selection: String, syncedTemplates: [SyncedMeetingTemplate]) -> MeetingTemplateChoice {
        available(syncedTemplates: syncedTemplates).first { $0.id == selection } ?? .general
    }

    static func loadSyncedTemplates() -> [SyncedMeetingTemplate] {
        (try? SharedStore().syncedMeetingTemplates()) ?? []
    }
}

enum MeetingTemplatePreset: String, CaseIterable, Identifiable {
    case general
    case oneOnOne
    case standup
    case interview
    case lecture
    case customerCall
    case planning

    var id: String { rawValue }

    var label: String {
        switch self {
        case .general:
            "General Meeting"
        case .oneOnOne:
            "1:1"
        case .standup:
            "Standup"
        case .interview:
            "Interview"
        case .lecture:
            "Lecture"
        case .customerCall:
            "Customer Call"
        case .planning:
            "Planning"
        }
    }

    var detail: String {
        switch self {
        case .general:
            "Balanced notes, decisions, and action items."
        case .oneOnOne:
            "Feedback, blockers, follow-ups, and commitments."
        case .standup:
            "Progress, next work, blockers, and owners."
        case .interview:
            "Signals, strengths, concerns, and follow-up questions."
        case .lecture:
            "Concepts, examples, questions, and study follow-ups."
        case .customerCall:
            "Pain points, requirements, objections, and next steps."
        case .planning:
            "Goals, scope, risks, milestones, and open questions."
        }
    }

    var instructions: String {
        switch self {
        case .general:
            """
            Follow this note template exactly:

            ## Meeting Summary
            A 2-3 sentence overview of what was discussed.

            ## Key Discussion Points
            - Bullet points of the main topics discussed

            ## Decisions Made
            - Bullet points of any decisions reached

            ## Action Items
            - [ ] Bullet points of tasks assigned or agreed upon, with owners if mentioned

            ## Notable Quotes
            - Any important or notable statements, if applicable
            """
        case .oneOnOne:
            """
            Follow this note template exactly:

            ## 1:1 Summary
            A concise overview of the conversation and current context.

            ## Wins and Progress
            - Bullet points of progress, positive signals, and completed work

            ## Blockers and Concerns
            - Bullet points of blockers, risks, or concerns discussed

            ## Feedback
            - Bullet points of feedback given or requested

            ## Action Items
            - [ ] Follow-up tasks, owners, and timing if mentioned
            """
        case .standup:
            """
            Follow this note template exactly:

            ## Standup Summary
            A concise overview of team status.

            ## Progress
            - What was completed or moved forward

            ## Next Up
            - What people plan to work on next

            ## Blockers
            - Blockers, dependencies, or risks

            ## Action Items
            - [ ] Follow-up tasks with owners if mentioned
            """
        case .interview:
            """
            Follow this note template exactly:

            ## Interview Summary
            A concise overview of the interview discussion.

            ## Key Signals
            - Evidence, examples, and signals observed

            ## Strengths
            - Strengths or positive indicators

            ## Concerns
            - Concerns, gaps, or unclear areas

            ## Follow-up Questions
            - Questions or topics to revisit
            """
        case .lecture:
            """
            Follow this note template exactly:

            ## Lecture Summary
            A concise overview of the session.

            ## Core Concepts
            - Main concepts and definitions

            ## Examples and Evidence
            - Examples, cases, formulas, or references mentioned

            ## Questions
            - Questions raised or unclear points

            ## Follow-ups
            - [ ] Study tasks, readings, or practice items
            """
        case .customerCall:
            """
            Follow this note template exactly:

            ## Customer Call Summary
            A concise overview of the customer conversation.

            ## Customer Goals
            - Desired outcomes, priorities, and success criteria

            ## Pain Points
            - Problems, blockers, or frustrations mentioned

            ## Requirements
            - Feature, workflow, technical, or commercial requirements

            ## Objections and Risks
            - Concerns, objections, or adoption risks

            ## Next Steps
            - [ ] Follow-up tasks, owners, and timing if mentioned
            """
        case .planning:
            """
            Follow this note template exactly:

            ## Planning Summary
            A concise overview of the plan discussed.

            ## Goals
            - Outcomes and priorities

            ## Scope
            - In-scope work, out-of-scope work, and dependencies

            ## Risks and Open Questions
            - Risks, unknowns, and decisions still needed

            ## Milestones
            - Dates, phases, or checkpoints if mentioned

            ## Action Items
            - [ ] Follow-up tasks with owners if mentioned
            """
        }
    }
}
