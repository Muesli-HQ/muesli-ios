import AVFoundation
import CloudKit
import SwiftUI

struct SettingsView: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Bindable var coordinator: DictationCoordinator
    var openSyncPrivacyRequest: UUID?
    var openInputRequest: UUID?
    var isActive = true
    var onSelectSection: ((AppSection) -> Void)?

    @AppStorage(MuesliPreferences.liveActivitiesForDictationsKey) private var liveActivitiesForDictations = true
    @AppStorage(MuesliPreferences.liveActivitiesForMeetingsKey) private var liveActivitiesForMeetings = true
    @AppStorage(MuesliPreferences.keyboardSessionModeKey) private var keyboardSessionMode = false
    @AppStorage(MuesliPreferences.recordingMicrophonePreferenceKey) private var microphonePreference = RecordingMicrophonePreference.automatic.rawValue
    @AppStorage(MuesliPreferences.keepDictationAudioRecordingsKey) private var keepDictationAudioRecordings = false
    @AppStorage(MuesliPreferences.longVoiceNoteModeEnabledKey) private var longVoiceNoteModeEnabled = true
    @AppStorage(MuesliPreferences.longVoiceNoteThresholdSecondsKey) private var longVoiceNoteThresholdSeconds = 60
    @AppStorage(MuesliPreferences.keepMeetingAudioRecordingsKey) private var keepMeetingAudioRecordings = false
    @AppStorage(MuesliPreferences.meetingSummariesEnabledKey) private var meetingSummariesEnabled = false
    @AppStorage(MuesliPreferences.meetingSummaryBackendKey) private var meetingSummaryBackend = MeetingSummaryBackend.openRouter.rawValue
    @AppStorage(MuesliPreferences.chatGPTModelKey) private var chatGPTModel = MeetingSummaryBackend.defaultChatGPTModel
    @AppStorage(MuesliPreferences.meetingTemplateKey) private var meetingTemplate = MeetingTemplatePreset.general.rawValue
    @AppStorage(MuesliPreferences.iCloudSyncEnabledKey) private var iCloudSyncEnabled = false
    @State private var keyboardStatusText = "Unknown"
    @State private var summaryStatusText: String?
    @State private var isChatGPTSignInPresented = false
    @State private var chatGPTSignedIn = false
    @State private var appleSyncSnapshot = AppleSyncAccountSnapshot.checking
    @State private var appleSyncStatusText: String?
    @State private var selectedSettingsSection: SettingsSection?
    @State private var isSyncQRCodeScannerPresented = false
    @State private var isApplyingQRCodeSyncEnable = false
    @State private var modelPendingRemoval: LocalTranscriptionModel?
    @State private var isModelRemovalConfirmationPresented = false
    @State private var modelBeingRemoved: LocalTranscriptionModel?
    @State private var modelRemovalErrorMessage: String?
    @State private var modelsTab: ModelsTab = .dictation
    @State private var shownModelVariants: [LocalTranscriptionModelFamily: LocalTranscriptionModel] = [:]
    @State private var shownTinyASRPack: TinyASRPack?
    @State private var isTinyASRPackPickerPresented = false
    @State private var tinyASRPackPendingRemoval: TinyASRPack?
    @State private var isTinyASRPackRemovalPresented = false
    @State private var tinyASRPackBeingRemoved: TinyASRPack?
    @State private var tinyASRLanguageOverrideRefresh = 0
    @State private var isActionButtonOnboardingPresented = false
    @AppStorage(
        InKeyboardDictationPreferences.liveTranscriptKey,
        store: InKeyboardDictationPreferences.sharedDefaults
    ) private var inKeyboardLiveTranscript = InKeyboardDictationPreferences.liveTranscriptByDefault
    @AppStorage(KeyboardTypingPreferences.hapticsKey, store: InKeyboardDictationPreferences.sharedDefaults)
    private var keyboardHaptics = KeyboardHapticMode.essential
    @AppStorage(KeyboardTypingPreferences.suggestionsKey, store: InKeyboardDictationPreferences.sharedDefaults)
    private var keyboardSuggestions = true
    @AppStorage(KeyboardTypingPreferences.autocorrectKey, store: InKeyboardDictationPreferences.sharedDefaults)
    private var keyboardAutocorrect = true
    @AppStorage(TranscriptCleanupPreferences.voiceNotesKey) private var cleanUpVoiceNotes = false
    private var cleanupModel: CleanupModelStore { .shared }


    var body: some View {
        NavigationStack {
            settingsContent
                .background(MuesliTheme.backgroundBase)
                .toolbar(.hidden, for: .navigationBar)
                .onAppear {
                    refreshVisibleSettingsIfNeeded()
                    openRequestedSyncPrivacySection()
                    openRequestedInputSection()
                }
                .onChange(of: isActive) { _, active in
                    guard active else { return }
                    refreshVisibleSettingsIfNeeded()
                    openRequestedSyncPrivacySection()
                    openRequestedInputSection()
                }
                .onChange(of: openSyncPrivacyRequest) { _, _ in
                    openRequestedSyncPrivacySection()
                }
                .onChange(of: openInputRequest) { _, _ in
                    openRequestedInputSection()
                }
                .sheet(isPresented: $isChatGPTSignInPresented) {
                    ChatGPTSignInView {
                        chatGPTSignedIn = ChatGPTAuthManager.shared.isAuthenticated
                        summaryStatusText = "Signed in to ChatGPT."
                    }
                }
                .sheet(isPresented: $isSyncQRCodeScannerPresented) {
                    SyncQRCodeScannerView(
                        isSyncAlreadyEnabled: iCloudSyncEnabled,
                        onOpenSyncURL: { url in
                            coordinator.handleOpenURL(url)
                        },
                        onEnableSyncURL: { _ in
                            enablePrivateICloudSyncFromQR()
                        }
                    )
                }
                .onChange(of: liveActivitiesForDictations) { _, _ in
                    coordinator.applyLiveActivityPreferences()
                }
                .onChange(of: liveActivitiesForMeetings) { _, _ in
                    coordinator.applyLiveActivityPreferences()
                }
                .onChange(of: microphonePreference) { _, newValue in
                    guard isActive else { return }
                    coordinator.refreshAudioInputRoute()
                    AppTelemetry.signal("recording_microphone_preference_changed", parameters: ["preference": newValue])
                }
                .onChange(of: iCloudSyncEnabled) { _, enabled in
                    if enabled && isApplyingQRCodeSyncEnable {
                        isApplyingQRCodeSyncEnable = false
                        return
                    }
                    AppTelemetry.signal(
                        "icloud_sync_toggled",
                        parameters: ["enabled": enabled ? "true" : "false"]
                    )
                    appleSyncStatusText = enabled
                        ? "Private iCloud sync is on. Open Muesli on your Mac to see the same text history."
                        : "iCloud sync is off. Your data stays local on this \(DeviceKind.name)."
                    if enabled {
                        AppTelemetry.signal("bridge_enable_started", parameters: ["platform": "ios", "source": "settings"])
                        coordinator.syncICloudTextIfEnabled(reason: "settings_toggle")
                    } else {
                        coordinator.disableICloudTextSync()
                    }
                    refreshAppleSyncSettings()
                }
        }
        .fullScreenCover(isPresented: $isActionButtonOnboardingPresented) {
            ActionButtonOnboardingView(coordinator: coordinator)
        }
        .alert(
            modelPendingRemoval.map { "Remove \($0.shortName)?" } ?? "Remove model?",
            isPresented: $isModelRemovalConfirmationPresented,
            presenting: modelPendingRemoval
        ) { model in
            Button("Remove Download", role: .destructive) {
                removeDownloadedModel(model)
                modelPendingRemoval = nil
            }
            Button("Cancel", role: .cancel) {
                modelPendingRemoval = nil
            }
        } message: { model in
            Text(modelRemovalConfirmationMessage(for: model))
        }
        .alert(
            tinyASRPackPendingRemoval.map { "Remove TinyASR (\($0.id))?" } ?? "Remove language pack?",
            isPresented: $isTinyASRPackRemovalPresented,
            presenting: tinyASRPackPendingRemoval
        ) { pack in
            Button("Remove Download", role: .destructive) {
                removeTinyASRPack(pack)
                tinyASRPackPendingRemoval = nil
            }
            Button("Cancel", role: .cancel) {
                tinyASRPackPendingRemoval = nil
            }
        } message: { pack in
            Text("This permanently removes the \(pack.title) TinyASR pack from this \(DeviceKind.name) and frees its local storage.")
        }
        .sheet(isPresented: $isTinyASRPackPickerPresented) {
            TinyASRPackPickerSheet(
                selectedPack: activeShownTinyASRPack,
                activePack: coordinator.selectedTranscriptionModel == .tinyASR ? coordinator.selectedTinyASRPack : nil,
                downloadedPacks: coordinator.downloadedTinyASRPacks
            ) { pack in
                shownTinyASRPack = pack
            }
        }
    }

    @ViewBuilder
    private var settingsContent: some View {
        if let selectedSettingsSection {
            ScrollView {
                VStack(alignment: .leading, spacing: MuesliTheme.spacing16) {
                    detailHeader(for: selectedSettingsSection)
                    settingsSectionContent(selectedSettingsSection)
                }
                .padding(MuesliTheme.spacing20)
            }
            .transition(reduceMotion ? .opacity : .move(edge: .trailing).combined(with: .opacity))
        } else {
            ScrollView {
                VStack(alignment: .leading, spacing: MuesliTheme.spacing16) {
                    settingsHeader

                    if #available(iOS 18.0, *), ActionButtonHardware.isSupported {
                        MuesliSurface {
                            SettingsNavigationRow(
                                icon: "button.programmable",
                                title: "Action Button",
                                detail: "Dictation and meeting-note shortcuts."
                            ) { isActionButtonOnboardingPresented = true }
                            .padding(MuesliTheme.spacing16)
                        }
                    }

                    MuesliSurface {
                        VStack(spacing: MuesliTheme.spacing4) {
                            ForEach(SettingsSection.allCases) { section in
                                SettingsSectionRow(section: section) {
                                    withAnimation(.snappy(duration: 0.22)) {
                                        selectedSettingsSection = section
                                    }
                                }
                                if section != SettingsSection.allCases.last {
                                    Divider().overlay(MuesliTheme.surfaceBorder)
                                }
                            }
                        }
                        .padding(MuesliTheme.spacing12)
                    }
                }
                .padding(MuesliTheme.spacing20)
            }
        }
    }

    private var settingsHeader: some View {
        VStack(alignment: .leading, spacing: MuesliTheme.spacing4) {
            Text("Settings")
                .font(MuesliTheme.title1())
                .foregroundStyle(MuesliTheme.textPrimary)
            Text("Voice notes, meetings, local models, and privacy.")
                .font(MuesliTheme.callout())
                .foregroundStyle(MuesliTheme.textSecondary)
        }
    }

    private func detailHeader(for section: SettingsSection) -> some View {
        VStack(alignment: .leading, spacing: MuesliTheme.spacing16) {
            Button {
                withAnimation(.snappy(duration: 0.22)) {
                    selectedSettingsSection = nil
                }
            } label: {
                Label("Settings", systemImage: "chevron.left")
                    .font(MuesliTheme.headline())
                    .foregroundStyle(MuesliTheme.accent)
                    .padding(.horizontal, MuesliTheme.spacing16)
                    .frame(height: 44)
                    .muesliGlassButton(cornerRadius: 22)
            }
            .buttonStyle(MuesliPressableButtonStyle())

            VStack(alignment: .leading, spacing: MuesliTheme.spacing4) {
                Text(section.title)
                    .font(MuesliTheme.title1())
                    .foregroundStyle(MuesliTheme.textPrimary)
                if section != .models {
                    Text(section.detail)
                        .font(MuesliTheme.callout())
                        .foregroundStyle(MuesliTheme.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    @ViewBuilder
    private func settingsSectionContent(_ section: SettingsSection) -> some View {
        switch section {
        case .about:
            AboutSettingsContent()
        case .appearance:
            appearanceSettings
        case .keyboard:
            keyboardSettings
        case .voiceNotes:
            voiceNoteSettings
        case .dictionary:
            DictionarySettingsContent(onEntriesChanged: { coordinator.syncAfterVocabularyEdit() })
        case .meetings:
            meetingSettings
        case .models:
            modelSettings
        case .syncPrivacy:
            syncPrivacySettings
        }
    }

    private var appearanceSettings: some View {
        AppearanceSettingsContent()
    }

    private var keyboardHapticsDescription: String {
        switch keyboardHaptics {
        case .off: "No vibration from the keyboard. Key sounds are unchanged."
        case .essential: "Feel suggestion taps, entering cursor mode, and starting or stopping dictation. Regular typing and emoji stay quiet."
        case .everyKey: "Adds a light tap for each key and emoji. Holding Delete won’t repeat the vibration."
        }
    }

    private var keyboardSettings: some View {
        VStack(alignment: .leading, spacing: MuesliTheme.spacing16) {
            if keyboardStatusText != "Enabled" {
                MuesliSurface {
                    VStack(alignment: .leading, spacing: MuesliTheme.spacing12) {
                        SettingsRow(icon: "keyboard", title: "Keyboard Extension", value: keyboardStatusText)
                        Divider().overlay(MuesliTheme.surfaceBorder)
                        Link(destination: URL(string: UIApplication.openSettingsURLString)!) {
                            HStack {
                                Text("Open Muesli Settings")
                                Spacer()
                                Image(systemName: "arrow.up.right")
                            }
                            .font(MuesliTheme.headline())
                            .foregroundStyle(MuesliTheme.accent)
                            .padding(.top, MuesliTheme.spacing4)
                        }
                    }
                    .padding(MuesliTheme.spacing16)
                }
            }

            MuesliSurface {
                VStack(alignment: .leading, spacing: MuesliTheme.spacing12) {
                    SettingsToggleRow(
                        icon: "text.word.spacing",
                        title: "Suggest words",
                        detail: "Suggests words as you type, using your dictionary and recent voice notes. Works on this device only.",
                        isOn: $keyboardSuggestions
                    )
                    Divider().overlay(MuesliTheme.surfaceBorder)
                    SettingsToggleRow(
                        icon: "text.badge.checkmark",
                        title: "Auto-correct",
                        detail: "Fixes typos when you press space. Press delete to undo. English only.",
                        isOn: $keyboardAutocorrect
                    )
                    .disabled(!keyboardSuggestions)
                    Divider().overlay(MuesliTheme.surfaceBorder)
                    Label("Keyboard haptics", systemImage: "waveform")
                        .font(MuesliTheme.headline())
                        .foregroundStyle(MuesliTheme.textPrimary)
                    Picker("Keyboard haptics", selection: $keyboardHaptics) {
                        Text("Off").tag(KeyboardHapticMode.off)
                        Text("Essential").tag(KeyboardHapticMode.essential)
                        Text("Every Key").tag(KeyboardHapticMode.everyKey)
                    }
                    .pickerStyle(.segmented)
                    Text(keyboardHapticsDescription)
                        .font(MuesliTheme.caption())
                        .foregroundStyle(MuesliTheme.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(MuesliTheme.spacing16)
            }

            MuesliSurface {
                VStack(alignment: .leading, spacing: MuesliTheme.spacing12) {
                    SettingsToggleRow(
                        icon: "text.bubble",
                        title: "Show live transcript",
                        detail: "Show words instead of the waveform.",
                        isOn: $inKeyboardLiveTranscript
                    )
                    Divider().overlay(MuesliTheme.surfaceBorder)
                    SettingsToggleRow(
                        icon: "keyboard.badge.ellipsis",
                        title: "Keep keyboard mic on",
                        detail: "The keyboard records through Muesli, so it can use models too large for the keyboard, like Cohere. Keeps the mic on in the background, which uses more battery.",
                        isOn: keyboardSessionBinding
                    )
                    if coordinator.isKeyboardMicOn {
                        Button("Turn mic off", systemImage: "mic.slash.fill") {
                            Task { await coordinator.turnOffKeyboardMic() }
                        }
                        .frame(minHeight: 44)
                    }
                }
                .padding(MuesliTheme.spacing16)
            }
        }
    }

    private var voiceNoteSettings: some View {
        MuesliSurface {
            VStack(alignment: .leading, spacing: MuesliTheme.spacing12) {
                SettingsMicrophonePicker(selection: $microphonePreference)
                Divider().overlay(MuesliTheme.surfaceBorder)
                cleanupToggle(title: "Clean up voice notes", detail: nil, isOn: $cleanUpVoiceNotes)
                Divider().overlay(MuesliTheme.surfaceBorder)
                SettingsToggleRow(
                    icon: "waveform.badge.mic",
                    title: "Voice Note Live Activities",
                    detail: "Show voice note progress on the Dynamic Island and Lock Screen.",
                    isOn: $liveActivitiesForDictations
                )
                Divider().overlay(MuesliTheme.surfaceBorder)
                SettingsToggleRow(
                    icon: "waveform.circle",
                    title: "Save Voice Note Audio",
                    detail: "Keep the original audio on this \(DeviceKind.name). Audio does not sync.",
                    isOn: $keepDictationAudioRecordings
                )
                Divider().overlay(MuesliTheme.surfaceBorder)
                LongVoiceNoteSettingsRow(
                    isEnabled: $longVoiceNoteModeEnabled,
                    thresholdSeconds: $longVoiceNoteThresholdSeconds
                )
            }
            .padding(MuesliTheme.spacing16)
        }
    }

    /// Cleanup is switched on per recording type; the model itself is shown in Models.
    private func cleanupToggle(title: String, detail: String?, isOn: Binding<Bool>) -> some View {
        let summary = cleanupModel.isReady
            ? "Remove fillers, follow spoken corrections and format lists on this \(DeviceKind.name)."
            : "Download the cleanup model in Models first."
        return SettingsToggleRow(
            icon: "wand.and.sparkles",
            title: title,
            detail: [summary, detail].compactMap { $0 }.joined(separator: " "),
            isOn: isOn
        )
        .disabled(!cleanupModel.isReady && !isOn.wrappedValue)
    }

    private var keyboardSessionBinding: Binding<Bool> {
        Binding(get: { keyboardSessionMode }, set: { keepOn in
            coordinator.setKeyboardSessionModeEnabled(keepOn)
        })
    }

    private var meetingSettings: some View {
        VStack(alignment: .leading, spacing: MuesliTheme.spacing16) {
            MuesliSurface {
                VStack(alignment: .leading, spacing: MuesliTheme.spacing12) {
                    SettingsToggleRow(
                        icon: "waveform.path.ecg.rectangle",
                        title: "Save Meeting Audio",
                        detail: "Keep the original meeting recording after delayed transcription finishes. Queued recordings are always kept until transcription completes.",
                        isOn: $keepMeetingAudioRecordings
                    )
                    Divider().overlay(MuesliTheme.surfaceBorder)
                    SettingsToggleRow(
                        icon: "person.2.wave.2",
                        title: "Meeting Live Activities",
                        detail: "Show active meeting recordings while Muesli is recording in the background.",
                        isOn: $liveActivitiesForMeetings
                    )
                    Divider().overlay(MuesliTheme.surfaceBorder)
                    SettingsMeetingTemplatePicker(selection: $meetingTemplate)
                }
                .padding(MuesliTheme.spacing16)
            }

            aiSummarySettings
        }
    }

    private enum ModelsTab: String, CaseIterable, Identifiable {
        case dictation = "Dictation"
        case cleanup = "Cleanup"
        var id: Self { self }
    }

    private var modelSettings: some View {
        VStack(alignment: .leading, spacing: MuesliTheme.spacing16) {
            Picker("Model type", selection: $modelsTab) {
                ForEach(ModelsTab.allCases) { tab in
                    Text(tab.rawValue).tag(tab)
                }
            }
            .pickerStyle(.segmented)
            .accessibilityIdentifier("models.tab")

            switch modelsTab {
            case .dictation:
                transcriptionModelCards
            case .cleanup:
                CleanupModelCard()
            }
        }
    }

    private var transcriptionModelCards: some View {
        VStack(alignment: .leading, spacing: MuesliTheme.spacing12) {
            if let modelRemovalErrorMessage {
                Label(modelRemovalErrorMessage, systemImage: "exclamationmark.triangle.fill")
                    .font(MuesliTheme.captionMedium())
                    .foregroundStyle(MuesliTheme.destructive)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if !coordinator.canRemoveInactiveModels, modelBeingRemoved == nil, !downloadedTranscriptionModels.isEmpty {
                Text("Finish the current recording or transcription before removing a model.")
                    .font(MuesliTheme.caption())
                    .foregroundStyle(MuesliTheme.textTertiary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            ForEach(LocalTranscriptionModelFamily.allCases.filter { !$0.models.isEmpty }) { family in
                transcriptionModelCard(family)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Transcription model")
    }

    /// The variant a family's card shows: the one picked in its menu, else the
    /// active model, else the first downloaded one, else the first.
    private func shownVariant(of family: LocalTranscriptionModelFamily) -> LocalTranscriptionModel {
        let models = family.models
        if let shown = shownModelVariants[family], models.contains(shown) { return shown }
        if models.contains(coordinator.selectedTranscriptionModel) { return coordinator.selectedTranscriptionModel }
        return models.first { coordinator.downloadedTranscriptionModels.contains($0) } ?? models[0]
    }

    /// One card per model family, like the Mac. Families with several
    /// variants get a Variant menu, and the card describes the chosen one.
    @ViewBuilder
    private func transcriptionModelCard(_ family: LocalTranscriptionModelFamily) -> some View {
        if family == .tinyASR {
            tinyASRModelCard
        } else {
            let variants = family.models
            let model = shownVariant(of: family)
            let isSelected = model == coordinator.selectedTranscriptionModel
            let isDownloaded = coordinator.downloadedTranscriptionModels.contains(model)
            let isActive = isSelected && coordinator.modelPreparation.isReady
            let badge: ModelCardBadge? =
                isActive ? .active : (isDownloaded && model != .appleSpeech ? .downloaded : nil)
            let hasVariants = variants.count > 1
            ModelCard(
                title: hasVariants ? family.title : model.displayName,
                size: hasVariants || model == .appleSpeech ? nil : model.estimatedSizeLabel,
                description: model.detail,
                languages: model.inputLanguages,
                languagesNote: model == .appleSpeech ? "Languages are provided by iOS." : nil,
                license: model.license,
                badge: badge,
                logo: { TranscriptionModelLogo(model: model, size: 40) },
                variantPicker: hasVariants ? { variantPicker(family, variants: variants, shown: model) } : nil,
                controls: { transcriptionModelControls(model, isSelected: isSelected, isDownloaded: isDownloaded) }
            )
            .accessibilityIdentifier("model.card.\(family.rawValue)")
        }
    }

    private var activeShownTinyASRPack: TinyASRPack {
        shownTinyASRPack ?? coordinator.selectedTinyASRPack
    }

    private var tinyASRModelCard: some View {
        let pack = activeShownTinyASRPack
        let isSelectedPack = coordinator.selectedTranscriptionModel == .tinyASR
            && coordinator.selectedTinyASRPack.id == pack.id
        let isDownloaded = coordinator.downloadedTinyASRPacks.contains(pack)
        let isActive = isSelectedPack && coordinator.modelPreparation.isReady
        let badge: ModelCardBadge? = isActive ? .active : (isDownloaded ? .downloaded : nil)
        let downloadedCount = coordinator.downloadedTinyASRPacks.count
        let footerDescription = downloadedCount > 1
            ? "\(LocalTranscriptionModel.tinyASR.detail) \(downloadedCount) packs downloaded."
            : LocalTranscriptionModel.tinyASR.detail

        return ModelCard(
            title: "TinyASR",
            size: pack.estimatedSizeLabel,
            description: footerDescription,
            languages: pack.languageNames,
            license: LocalTranscriptionModel.tinyASR.license,
            badge: badge,
            logo: { TranscriptionModelLogo(model: .tinyASR, size: 40) },
            variantPicker: { tinyASRPackControls(for: pack) },
            controls: { tinyASRCardControls(pack: pack, isSelectedPack: isSelectedPack, isDownloaded: isDownloaded) }
        )
        .accessibilityIdentifier("model.card.tinyASR")
    }

    private func tinyASRPackControls(for pack: TinyASRPack) -> AnyView {
        let _ = tinyASRLanguageOverrideRefresh
        let currentOverride = TinyASRPreferences.languageOverride(for: pack)
        return AnyView(
            VStack(alignment: .leading, spacing: MuesliTheme.spacing8) {
                HStack(spacing: MuesliTheme.spacing8) {
                    Text("Pack")
                        .font(MuesliTheme.caption())
                        .foregroundStyle(MuesliTheme.textSecondary)
                    Button {
                        isTinyASRPackPickerPresented = true
                    } label: {
                        HStack(spacing: MuesliTheme.spacing4) {
                            Text(pack.title)
                                .lineLimit(1)
                            Image(systemName: "chevron.up.chevron.down")
                                .font(.system(size: 10, weight: .semibold))
                        }
                        .font(MuesliTheme.captionMedium())
                        .foregroundStyle(MuesliTheme.accent)
                        .padding(.horizontal, MuesliTheme.spacing12)
                        .frame(minHeight: 32)
                        .background(MuesliTheme.accentSubtle)
                        .clipShape(RoundedRectangle(cornerRadius: MuesliTheme.cornerSmall, style: .continuous))
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("TinyASR language pack")
                    .accessibilityValue(pack.title)
                    .accessibilityIdentifier("model.variant.tinyASR")
                }

                if pack.languageCodes.count > 1 {
                    HStack(spacing: MuesliTheme.spacing8) {
                        Text("Language")
                            .font(MuesliTheme.caption())
                            .foregroundStyle(MuesliTheme.textSecondary)
                        Menu {
                            Button {
                                coordinator.setTinyASRLanguageOverride(nil, for: pack)
                                tinyASRLanguageOverrideRefresh &+= 1
                            } label: {
                                Label(
                                    "Auto-detect (TinyLID)",
                                    systemImage: currentOverride == nil ? "checkmark" : "wand.and.stars"
                                )
                            }
                            Divider()
                            ForEach(pack.languageCodes, id: \.self) { code in
                                Button {
                                    coordinator.setTinyASRLanguageOverride(code, for: pack)
                                    tinyASRLanguageOverrideRefresh &+= 1
                                } label: {
                                    Label(
                                        TinyASRLanguageCodeDisplay.label(for: code),
                                        systemImage: currentOverride == code ? "checkmark" : "globe"
                                    )
                                }
                            }
                        } label: {
                            HStack(spacing: MuesliTheme.spacing4) {
                                Text(currentOverride.map(TinyASRLanguageCodeDisplay.label(for:)) ?? "Auto-detect")
                                    .lineLimit(1)
                                Image(systemName: "chevron.up.chevron.down")
                                    .font(.system(size: 10, weight: .semibold))
                            }
                            .font(MuesliTheme.captionMedium())
                            .foregroundStyle(MuesliTheme.textPrimary)
                            .padding(.horizontal, MuesliTheme.spacing12)
                            .frame(minHeight: 30)
                            .background(MuesliTheme.surfacePrimary)
                            .clipShape(RoundedRectangle(cornerRadius: MuesliTheme.cornerSmall, style: .continuous))
                        }
                        .menuOrder(.fixed)
                        .accessibilityLabel("TinyASR recognition language")
                        .accessibilityIdentifier("model.language.tinyASR")
                    }
                }
            }
        )
    }

    @ViewBuilder
    private func tinyASRCardControls(
        pack: TinyASRPack,
        isSelectedPack: Bool,
        isDownloaded: Bool
    ) -> some View {
        if isSelectedPack {
            ModelReadinessView(
                state: coordinator.modelPreparation,
                modelName: "TinyASR (\(pack.id))",
                retry: coordinator.prepareModel
            )
        }
        let needsDownload = isSelectedPack && !isDownloaded && coordinator.modelPreparation.phase == .idle
        if needsDownload {
            ModelCardButton(title: "Download", systemImage: "arrow.down.circle") {
                coordinator.selectTinyASRPack(pack, activateModel: true)
            }
            .disabled(!coordinator.canSwitchTinyASRPack)
            .accessibilityIdentifier("model.download.tinyasr")
        }
        if !isSelectedPack || isDownloaded {
            HStack(spacing: MuesliTheme.spacing8) {
                if !isSelectedPack {
                    ModelCardButton(
                        title: isDownloaded ? "Set Active" : "Download",
                        systemImage: isDownloaded ? nil : "arrow.down.circle"
                    ) {
                        withAnimation(.snappy(duration: 0.18)) {
                            coordinator.selectTinyASRPack(pack, activateModel: true)
                        }
                    }
                    .disabled(!coordinator.canSwitchTinyASRPack)
                    .accessibilityIdentifier("model.select.tinyasr")
                }
                if isDownloaded {
                    if tinyASRPackBeingRemoved == pack {
                        ProgressView()
                            .tint(MuesliTheme.destructive)
                            .frame(width: 44, height: 44)
                            .accessibilityLabel("Removing TinyASR \(pack.title)")
                    } else {
                        ModelCardDeleteButton(modelName: "TinyASR (\(pack.title))") {
                            modelRemovalErrorMessage = nil
                            tinyASRPackPendingRemoval = pack
                            isTinyASRPackRemovalPresented = true
                        }
                        .disabled(!coordinator.canRemoveTinyASRPack(pack))
                        .accessibilityIdentifier("model.remove.tinyasr")
                    }
                }
            }
        }
    }

    private func variantPicker(
        _ family: LocalTranscriptionModelFamily,
        variants: [LocalTranscriptionModel],
        shown: LocalTranscriptionModel
    ) -> AnyView {
        AnyView(
            HStack(spacing: MuesliTheme.spacing8) {
                Text("Variant")
                    .font(MuesliTheme.caption())
                    .foregroundStyle(MuesliTheme.textSecondary)
                Menu {
                    Picker("Variant", selection: Binding(
                        get: { shown },
                        set: { shownModelVariants[family] = $0 }
                    )) {
                        ForEach(variants) { variant in
                            Label(variant.displayName, systemImage: variantIcon(variant))
                                .tag(variant)
                        }
                    }
                } label: {
                    HStack(spacing: MuesliTheme.spacing4) {
                        Text(shown.displayName)
                            .lineLimit(1)
                        Image(systemName: "chevron.up.chevron.down")
                            .font(.system(size: 10, weight: .semibold))
                    }
                    .font(MuesliTheme.captionMedium())
                    .foregroundStyle(MuesliTheme.accent)
                    .padding(.horizontal, MuesliTheme.spacing12)
                    .frame(minHeight: 32)
                    .background(MuesliTheme.accentSubtle)
                    .clipShape(RoundedRectangle(cornerRadius: MuesliTheme.cornerSmall, style: .continuous))
                }
                .menuOrder(.fixed)
                .accessibilityLabel("\(family.title) variant")
                .accessibilityValue(shown.displayName)
                .accessibilityIdentifier("model.variant.\(family.rawValue)")
                Text(shown.estimatedSizeLabel)
                    .font(MuesliTheme.caption())
                    .foregroundStyle(MuesliTheme.textTertiary)
            }
        )
    }

    /// Active, downloaded or not, so the menu shows what's on the phone.
    private func variantIcon(_ model: LocalTranscriptionModel) -> String {
        if model == coordinator.selectedTranscriptionModel { return "checkmark.circle.fill" }
        return coordinator.downloadedTranscriptionModels.contains(model) ? "arrow.down.circle.fill" : "arrow.down.circle"
    }

    @ViewBuilder
    private func transcriptionModelControls(
        _ model: LocalTranscriptionModel,
        isSelected: Bool,
        isDownloaded: Bool
    ) -> some View {
        if isSelected {
            ModelReadinessView(
                state: coordinator.modelPreparation,
                modelName: model.shortName,
                retry: coordinator.prepareModel
            )
        }
        let canDelete = isDownloaded && model != .appleSpeech
        // The active model can be idle and missing after it is deleted;
        // it then needs its own Download button.
        let needsDownload = isSelected && !isDownloaded && coordinator.modelPreparation.phase == .idle
        if needsDownload {
            ModelCardButton(title: "Download", systemImage: "arrow.down.circle") {
                coordinator.selectTranscriptionModel(model)
            }
            .accessibilityIdentifier("model.download.\(model.rawValue)")
        }
        if !isSelected || canDelete {
            HStack(spacing: MuesliTheme.spacing8) {
                if !isSelected {
                    ModelCardButton(
                        title: isDownloaded ? "Set Active" : "Download",
                        systemImage: isDownloaded ? nil : "arrow.down.circle"
                    ) {
                        withAnimation(.snappy(duration: 0.18)) {
                            coordinator.selectTranscriptionModel(model)
                        }
                    }
                    .disabled(!coordinator.canSwitchTranscriptionModel)
                    .accessibilityIdentifier("model.select.\(model.rawValue)")
                }
                if canDelete {
                    if modelBeingRemoved == model {
                        ProgressView()
                            .tint(MuesliTheme.destructive)
                            .frame(width: 44, height: 44)
                            .accessibilityLabel("Removing \(model.displayName)")
                    } else {
                        ModelCardDeleteButton(modelName: model.displayName) {
                            modelRemovalErrorMessage = nil
                            modelPendingRemoval = model
                            isModelRemovalConfirmationPresented = true
                        }
                        .disabled(!coordinator.canRemoveDownloadedModel(model))
                        .accessibilityIdentifier("model.remove.\(model.rawValue)")
                    }
                }
            }
        }
    }

    private var downloadedTranscriptionModels: [LocalTranscriptionModel] {
        LocalTranscriptionModel.allCases.filter { model in
            if model == .appleSpeech { return false }
            return coordinator.downloadedTranscriptionModels.contains(model)
        }
    }

    private func modelRemovalConfirmationMessage(for model: LocalTranscriptionModel) -> String {
        let storage = "This permanently removes \(model.displayName) from this \(DeviceKind.name) and frees its local storage."
        guard model == coordinator.selectedTranscriptionModel else { return storage }
        return "\(storage) It remains selected but unavailable until you select it again to download it."
    }

    private func removeDownloadedModel(_ model: LocalTranscriptionModel) {
        modelBeingRemoved = model
        modelRemovalErrorMessage = nil
        Task {
            do {
                try await coordinator.removeDownloadedModel(model)
            } catch {
                modelRemovalErrorMessage = error.localizedDescription
            }
            modelBeingRemoved = nil
        }
    }

    private func removeTinyASRPack(_ pack: TinyASRPack) {
        tinyASRPackBeingRemoved = pack
        modelRemovalErrorMessage = nil
        Task {
            do {
                try await coordinator.removeTinyASRPack(pack)
            } catch {
                modelRemovalErrorMessage = error.localizedDescription
            }
            tinyASRPackBeingRemoved = nil
        }
    }

    private var syncPrivacySettings: some View {
        MuesliSurface {
            VStack(alignment: .leading, spacing: MuesliTheme.spacing12) {
                SettingsToggleRow(
                    icon: "icloud",
                    title: "Sync with Mac",
                    detail: "Sync voice note text, meeting transcripts, notes, and summaries through your private iCloud account. Audio is never synced.",
                    isOn: $iCloudSyncEnabled
                )
                Divider().overlay(MuesliTheme.surfaceBorder)
                SettingsRow(
                    icon: "icloud",
                    title: "iCloud",
                    value: appleSyncSnapshot.iCloudStatusLabel,
                    iconColor: appleSyncSnapshot.isICloudAvailable ? MuesliTheme.success : MuesliTheme.accent,
                    valueColor: appleSyncSnapshot.isICloudAvailable ? MuesliTheme.success : MuesliTheme.textTertiary
                )

                Button {
                    isSyncQRCodeScannerPresented = true
                    AppTelemetry.signal("bridge_qr_scan_started", parameters: ["platform": "ios", "source": "settings"])
                } label: {
                    Label("Scan Mac QR", systemImage: "qrcode.viewfinder")
                        .font(MuesliTheme.headline())
                        .frame(maxWidth: .infinity)
                        .frame(height: 44)
                        .foregroundStyle(MuesliTheme.accent)
                        .muesliGlassButton(cornerRadius: MuesliTheme.cornerMedium, tint: MuesliTheme.accent)
                }
                .buttonStyle(MuesliPressableButtonStyle())

                Button {
                    coordinator.syncICloudTextIfEnabled(reason: "settings_manual")
                } label: {
                    Label("Sync now", systemImage: "arrow.triangle.2.circlepath")
                        .font(MuesliTheme.headline())
                        .frame(maxWidth: .infinity)
                        .frame(height: 44)
                        .foregroundStyle(iCloudSyncEnabled ? .white : MuesliTheme.textTertiary)
                        .muesliProminentGlass(
                            RoundedRectangle(cornerRadius: MuesliTheme.cornerMedium, style: .continuous),
                            tint: iCloudSyncEnabled ? MuesliTheme.accent : MuesliTheme.surfacePrimary
                        )
                        .contentShape(RoundedRectangle(cornerRadius: MuesliTheme.cornerMedium, style: .continuous))
                }
                .buttonStyle(MuesliPressableButtonStyle())
                .disabled(!iCloudSyncEnabled)

                Text(appleSyncStatusText ?? appleSyncSnapshot.detail)
                    .font(MuesliTheme.caption())
                    .foregroundStyle(MuesliTheme.textTertiary)
                    .fixedSize(horizontal: false, vertical: true)

                if let syncStatus = coordinator.iCloudSyncStatusText {
                    Text(syncStatus)
                        .font(MuesliTheme.caption())
                        .foregroundStyle(MuesliTheme.textTertiary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(MuesliTheme.spacing16)
        }
    }

    private var aiSummarySettings: some View {
        MuesliSurface {
            VStack(alignment: .leading, spacing: MuesliTheme.spacing12) {
                SettingsToggleRow(
                    icon: "sparkles",
                    title: "Meeting Summaries",
                    detail: "Generate structured notes after local transcription and speaker diarization.",
                    isOn: $meetingSummariesEnabled
                )

                Divider().overlay(MuesliTheme.surfaceBorder)

                Picker("Summary Backend", selection: $meetingSummaryBackend) {
                    ForEach(MeetingSummaryBackend.allCases) { backend in
                        Text(backend.label).tag(backend.rawValue)
                    }
                }
                .pickerStyle(.menu)
                .disabled(!meetingSummariesEnabled)

                if selectedSummaryBackend != .chatGPT {
                    SummaryAPISettingsView(backend: selectedSummaryBackend)
                        .id(selectedSummaryBackend)
                        .disabled(!meetingSummariesEnabled)
                } else {
                    SettingsRow(
                        icon: "person.crop.circle.badge.checkmark",
                        title: "ChatGPT",
                        value: chatGPTSignedIn ? "Signed in" : "Not signed in",
                        iconColor: chatGPTSignedIn ? MuesliTheme.success : MuesliTheme.accent,
                        valueColor: chatGPTSignedIn ? MuesliTheme.success : MuesliTheme.textTertiary
                    )

                    Button(action: toggleChatGPTSignIn) {
                        Label(
                            chatGPTSignedIn ? "Signed in · Sign Out" : "Sign In with ChatGPT",
                            systemImage: chatGPTSignedIn ? "checkmark.circle.fill" : "person.crop.circle"
                        )
                            .font(MuesliTheme.headline())
                            .frame(maxWidth: .infinity)
                            .frame(height: 44)
                            .foregroundStyle(.white)
                            .muesliProminentGlass(
                                RoundedRectangle(cornerRadius: MuesliTheme.cornerMedium, style: .continuous),
                                tint: chatGPTSignedIn ? MuesliTheme.success : MuesliTheme.accent
                            )
                            .contentShape(RoundedRectangle(cornerRadius: MuesliTheme.cornerMedium, style: .continuous))
                    }
                    .buttonStyle(MuesliPressableButtonStyle())
                    .disabled(!meetingSummariesEnabled)

                    SettingsModelPickerRow(
                        icon: "cpu",
                        title: "ChatGPT Model",
                        selection: $chatGPTModel,
                        presets: SummaryModelPreset.chatGPTModels,
                        preserveCustomValue: true,
                        fallbackSelection: MeetingSummaryBackend.defaultChatGPTModel
                    )
                    .disabled(!meetingSummariesEnabled)
                }

                if let summaryStatusText {
                    Text(summaryStatusText)
                        .font(MuesliTheme.caption())
                        .foregroundStyle(MuesliTheme.textTertiary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(MuesliTheme.spacing16)
        }
    }

    private func refreshKeyboardStatus() {
        let store = SharedStore()
        let extensionStatus = try? store.keyboardExtensionStatus()
        let confirmed = UserDefaults.standard.bool(forKey: OnboardingPreferenceKeys.keyboardEnabledConfirmed)
        let fullAccessConfirmed = UserDefaults.standard.bool(forKey: OnboardingPreferenceKeys.fullAccessConfirmed)

        if extensionStatus?.hasOpenAccess == true {
            keyboardStatusText = "Enabled"
        } else if confirmed && fullAccessConfirmed {
            keyboardStatusText = "Needs first use"
        } else if confirmed {
            keyboardStatusText = "Full Access needed"
        } else {
            keyboardStatusText = "Not confirmed"
        }
    }

    private var selectedSummaryBackend: MeetingSummaryBackend {
        MeetingSummaryBackend(rawValue: meetingSummaryBackend) ?? .openRouter
    }

    private func refreshSummarySettings() {
        chatGPTSignedIn = ChatGPTAuthManager.shared.isAuthenticated
    }

    private func refreshVisibleSettingsIfNeeded() {
        guard isActive else { return }
        coordinator.refreshDownloadedModels()
        refreshKeyboardStatus()
        refreshSummarySettings()
        refreshAppleSyncSettings()
    }

    private func toggleChatGPTSignIn() {
        if chatGPTSignedIn {
            ChatGPTAuthManager.shared.signOut()
            chatGPTSignedIn = false
            summaryStatusText = "Signed out of ChatGPT."
            return
        }

        isChatGPTSignInPresented = true
    }

    private func refreshAppleSyncSettings() {
        Task {
            guard isActive else { return }
            appleSyncSnapshot = await AppleSyncAccountManager.shared.snapshot()
            guard isActive else { return }
            if iCloudSyncEnabled && !appleSyncSnapshot.isICloudAvailable {
                appleSyncStatusText = "Sign in to iCloud on this \(DeviceKind.name) before enabling Muesli sync."
            } else if iCloudSyncEnabled {
                if let remoteDeviceName = MuesliBridgeDeviceIdentity.remoteDeviceDisplayName {
                    appleSyncStatusText = "Private iCloud sync is on with \(remoteDeviceName)."
                } else {
                    appleSyncStatusText = "Private iCloud sync is on. Your Muesli text history follows this \(DeviceKind.name) and Mac."
                }
            } else {
                appleSyncStatusText = nil
            }
        }
    }

    @discardableResult
    private func enablePrivateICloudSyncFromQR() -> Bool {
        guard appleSyncSnapshot.isICloudAvailable else {
            appleSyncStatusText = "Sign in to iCloud on this \(DeviceKind.name), then scan the Mac QR again."
            return false
        }
        AppTelemetry.signal("bridge_enable_started", parameters: ["platform": "ios", "source": "settings_qr"])
        if !iCloudSyncEnabled {
            isApplyingQRCodeSyncEnable = true
        }
        iCloudSyncEnabled = true
        appleSyncStatusText = "Syncing your text history through private iCloud..."
        coordinator.syncICloudTextIfEnabled(reason: "settings_qr")
        refreshAppleSyncSettings()
        return true
    }

    private func openRequestedSyncPrivacySection() {
        guard openSyncPrivacyRequest != nil else { return }
        selectedSettingsSection = .syncPrivacy
        coordinator.syncSetupRequestID = nil
    }

    private func openRequestedInputSection() {
        guard openInputRequest != nil else { return }
        selectedSettingsSection = .voiceNotes
        coordinator.inputSettingsNavigationRequestID = nil
    }

}

enum SettingsSection: String, CaseIterable, Identifiable {
    case keyboard
    case voiceNotes
    case meetings
    case dictionary
    case models
    case syncPrivacy
    case appearance
    case about

    var id: String { rawValue }

    var title: String {
        switch self {
        case .keyboard:
            "Keyboard"
        case .voiceNotes:
            "Voice Notes"
        case .meetings:
            "Meetings"
        case .dictionary:
            "Vocabulary"
        case .models:
            "Models"
        case .syncPrivacy:
            "Sync & Privacy"
        case .appearance:
            "Appearance"
        case .about:
            "About"
        }
    }

    var detail: String {
        switch self {
        case .keyboard:
            "Dictation from the Muesli keyboard in any app."
        case .voiceNotes:
            "Voice notes recorded in Muesli."
        case .meetings:
            "Recording, audio retention, live activities, templates, and AI summaries."
        case .dictionary:
            "Filler word removal, custom phrases, names, and acronyms."
        case .models:
            "Transcription and cleanup models."
        case .syncPrivacy:
            "Private iCloud sync between this \(DeviceKind.name) and your Mac."
        case .appearance:
            "Color theme, light and dark mode, and app accent."
        case .about:
            "Version, source code, privacy, and open-source acknowledgements."
        }
    }

    var icon: String {
        switch self {
        case .keyboard:
            "keyboard"
        case .voiceNotes:
            "waveform"
        case .meetings:
            "person.2.wave.2"
        case .dictionary:
            "character.book.closed"
        case .models:
            "cpu"
        case .syncPrivacy:
            "icloud"
        case .appearance:
            "paintpalette"
        case .about:
            "info.circle"
        }
    }

}

private struct LongVoiceNoteSettingsRow: View {
    @Binding var isEnabled: Bool
    @Binding var thresholdSeconds: Int
    @State private var customText = ""
    @FocusState private var isCustomFieldFocused: Bool

    private let commonValues = [30, 60, 90, 120]

    var body: some View {
        VStack(alignment: .leading, spacing: MuesliTheme.spacing12) {
            SettingsToggleRow(
                icon: "waveform.path.ecg",
                title: "Long Voice Note Mode",
                detail: "Open Long Voice Note after longer recordings.",
                isOn: $isEnabled
            )

            if isEnabled {
                HStack(spacing: MuesliTheme.spacing12) {
                    Text("Switch after")
                        .font(MuesliTheme.captionMedium())
                        .foregroundStyle(MuesliTheme.textSecondary)

                    Spacer()

                    Menu {
                        ForEach(commonValues, id: \.self) { value in
                            Button(MuesliPreferences.longVoiceNoteThresholdLabel(value)) {
                                thresholdSeconds = value
                                customText = String(value)
                            }
                        }
                    } label: {
                        HStack(spacing: 6) {
                            Text(MuesliPreferences.longVoiceNoteThresholdLabel(thresholdSeconds))
                            Image(systemName: "chevron.up.chevron.down")
                                .font(.system(size: 11, weight: .semibold))
                        }
                        .font(MuesliTheme.captionMedium())
                        .foregroundStyle(MuesliTheme.accent)
                        .frame(minHeight: 44)
                    }
                }

                HStack(spacing: MuesliTheme.spacing8) {
                    TextField("Seconds", text: $customText)
                        .keyboardType(.numberPad)
                        .focused($isCustomFieldFocused)
                        .font(MuesliTheme.body())
                        .foregroundStyle(MuesliTheme.textPrimary)
                        .padding(.horizontal, MuesliTheme.spacing12)
                        .frame(height: 44)
                        .background(MuesliTheme.surfacePrimary)
                        .clipShape(RoundedRectangle(cornerRadius: MuesliTheme.cornerSmall, style: .continuous))
                        .onSubmit(commitCustomValue)

                    Stepper("Threshold seconds", value: $thresholdSeconds, in: 30...600, step: 5)
                        .labelsHidden()
                }

                Text("30 seconds to 10 minutes")
                    .font(MuesliTheme.caption())
                    .foregroundStyle(MuesliTheme.textTertiary)
            }
        }
        .onAppear {
            thresholdSeconds = MuesliPreferences.clampedLongVoiceNoteThreshold(thresholdSeconds)
            customText = String(thresholdSeconds)
        }
        .onChange(of: thresholdSeconds) { _, value in
            let clamped = MuesliPreferences.clampedLongVoiceNoteThreshold(value)
            if thresholdSeconds != clamped {
                thresholdSeconds = clamped
                return
            }
            customText = String(clamped)
            signalThresholdChanged(clamped)
        }
        .onChange(of: isEnabled) { _, enabled in
            AppTelemetry.signal(
                "long_voice_note_mode_toggled",
                parameters: ["enabled": enabled ? "true" : "false"]
            )
        }
        .onChange(of: customText) { _, value in
            guard value.count > 4 else { return }
            customText = String(value.prefix(4))
        }
        .onChange(of: isCustomFieldFocused) { _, focused in
            if !focused {
                commitCustomValue()
            }
        }
    }

    private func commitCustomValue() {
        let value = Int(customText) ?? thresholdSeconds
        thresholdSeconds = MuesliPreferences.clampedLongVoiceNoteThreshold(value)
        customText = String(thresholdSeconds)
    }

    private func signalThresholdChanged(_ seconds: Int) {
        AppTelemetry.signal(
            "long_voice_note_threshold_changed",
            parameters: ["threshold_bucket": MuesliPreferences.longVoiceNoteThresholdLabel(seconds)]
        )
    }
}

private struct AppearanceSettingsContent: View {
    @AppStorage(MuesliPreferences.appearanceModeKey) private var appearanceMode = MuesliAppearanceMode.system.rawValue
    @AppStorage(MuesliPreferences.accentThemeKey) private var accentTheme = MuesliAccentTheme.blue.rawValue

    private var selectedAppearanceMode: MuesliAppearanceMode {
        MuesliAppearanceMode(rawValue: appearanceMode) ?? .system
    }

    private var selectedAccentTheme: MuesliAccentTheme {
        MuesliAccentTheme.resolved(rawValue: accentTheme)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: MuesliTheme.spacing16) {
            MuesliSurface {
                VStack(alignment: .leading, spacing: MuesliTheme.spacing12) {
                    SettingsAppearanceModePicker(selection: $appearanceMode)
                    Divider().overlay(MuesliTheme.surfaceBorder)
                    SettingsAccentThemePicker(selection: $accentTheme)
                }
                .padding(MuesliTheme.spacing16)
            }

            MuesliSurface {
                VStack(alignment: .leading, spacing: MuesliTheme.spacing12) {
                    Text("Preview")
                        .font(MuesliTheme.headline())
                        .foregroundStyle(MuesliTheme.textPrimary)

                    appearancePreviewSurface
                }
                .padding(MuesliTheme.spacing16)
            }
        }
    }

    private var appearancePreviewSurface: some View {
        VStack(alignment: .leading, spacing: MuesliTheme.spacing12) {
            HStack(spacing: MuesliTheme.spacing12) {
                MuesliTheme.accent
                    .frame(width: 44, height: 44)
                    .clipShape(Circle())
                    .overlay(Circle().strokeBorder(MuesliTheme.surfaceBorder, lineWidth: 1))

                VStack(alignment: .leading, spacing: MuesliTheme.spacing4) {
                    Text(selectedAccentTheme.label)
                        .font(MuesliTheme.headline())
                        .foregroundStyle(MuesliTheme.textPrimary)
                    Text("\(selectedAppearanceMode.label) appearance")
                        .font(MuesliTheme.caption())
                        .foregroundStyle(MuesliTheme.textSecondary)
                }

                Spacer()
            }

            HStack(spacing: MuesliTheme.spacing8) {
                previewMetric("3", "streak", tint: Color(hex: 0xFF9F2D))
                previewMetric("152", "WPM", tint: MuesliTheme.success)
                previewRecorderButton
            }
        }
        .padding(MuesliTheme.spacing12)
        .background(MuesliTheme.surfacePrimary)
        .clipShape(RoundedRectangle(cornerRadius: MuesliTheme.cornerSmall))
    }

    private func previewMetric(_ value: String, _ label: String, tint: Color) -> some View {
        VStack(spacing: 2) {
            Text(value)
                .font(MuesliTheme.headline())
                .monospacedDigit()
                .foregroundStyle(MuesliTheme.textPrimary)
            Text(label)
                .font(MuesliTheme.caption())
                .foregroundStyle(MuesliTheme.textSecondary)
        }
        .frame(maxWidth: .infinity)
        .frame(height: 52)
        .background(tint.opacity(0.10))
        .overlay(
            RoundedRectangle(cornerRadius: MuesliTheme.cornerSmall, style: .continuous)
                .strokeBorder(tint.opacity(0.28), lineWidth: 1)
        )
        .clipShape(RoundedRectangle(cornerRadius: MuesliTheme.cornerSmall, style: .continuous))
    }

    private var previewRecorderButton: some View {
        HStack(spacing: MuesliTheme.spacing8) {
            Image(systemName: "mic.fill")
                .font(.system(size: 15, weight: .semibold))
            Text("Record")
                .font(MuesliTheme.captionMedium())
        }
        .foregroundStyle(.white)
        .frame(maxWidth: .infinity)
        .frame(height: 52)
        .background(MuesliTheme.accent)
        .clipShape(RoundedRectangle(cornerRadius: MuesliTheme.cornerSmall, style: .continuous))
    }
}

private struct SettingsSectionRow: View {
    let section: SettingsSection
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(alignment: .top, spacing: MuesliTheme.spacing12) {
                Image(systemName: section.icon)
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(MuesliTheme.accent)
                    .frame(width: 28, height: 28)
                    .background(MuesliTheme.accentSubtle)
                    .clipShape(RoundedRectangle(cornerRadius: MuesliTheme.cornerSmall))

                VStack(alignment: .leading, spacing: MuesliTheme.spacing4) {
                    Text(section.title)
                        .font(MuesliTheme.headline())
                        .foregroundStyle(MuesliTheme.textPrimary)
                    Text(section.detail)
                        .font(MuesliTheme.caption())
                        .foregroundStyle(MuesliTheme.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                Spacer(minLength: MuesliTheme.spacing12)

                Image(systemName: "chevron.right")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(MuesliTheme.textTertiary)
                    .padding(.top, MuesliTheme.spacing4)
            }
            .padding(.horizontal, MuesliTheme.spacing4)
            .padding(.vertical, MuesliTheme.spacing8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(MuesliPressableButtonStyle(scale: 0.98))
    }
}

private struct SettingsNavigationRow: View {
    let icon: String
    let title: String
    let detail: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(alignment: .top, spacing: MuesliTheme.spacing12) {
                Image(systemName: icon)
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(MuesliTheme.accent)
                    .frame(width: 22)

                VStack(alignment: .leading, spacing: MuesliTheme.spacing4) {
                    Text(title)
                        .font(MuesliTheme.headline())
                        .foregroundStyle(MuesliTheme.textPrimary)
                    Text(detail)
                        .font(MuesliTheme.caption())
                        .foregroundStyle(MuesliTheme.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                Spacer(minLength: MuesliTheme.spacing12)

                Image(systemName: "chevron.right")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(MuesliTheme.textTertiary)
                    .padding(.top, 2)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(MuesliPressableButtonStyle(scale: 0.98))
    }
}

private struct SettingsRow: View {
    let icon: String
    let title: String
    let value: String
    var iconColor = MuesliTheme.accent
    var valueColor = MuesliTheme.textTertiary

    var body: some View {
        HStack(spacing: MuesliTheme.spacing12) {
            Image(systemName: icon)
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(iconColor)
                .frame(width: 22)
            Text(title)
                .font(MuesliTheme.headline())
                .foregroundStyle(MuesliTheme.textPrimary)
            Spacer()
            Text(value)
                .font(MuesliTheme.callout())
                .foregroundStyle(valueColor)
        }
    }
}

private struct SettingsToggleRow: View {
    let icon: String
    let title: String
    let detail: String
    @Binding var isOn: Bool

    var body: some View {
        HStack(alignment: .top, spacing: MuesliTheme.spacing12) {
            Image(systemName: icon)
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(MuesliTheme.accent)
                .frame(width: 22)

            VStack(alignment: .leading, spacing: MuesliTheme.spacing4) {
                Text(title)
                    .font(MuesliTheme.headline())
                    .foregroundStyle(MuesliTheme.textPrimary)
                Text(detail)
                    .font(MuesliTheme.caption())
                    .foregroundStyle(MuesliTheme.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Spacer(minLength: MuesliTheme.spacing12)

            Toggle(title, isOn: $isOn)
                .labelsHidden()
                .tint(MuesliTheme.accent)
        }
    }
}

private struct SettingsMicrophonePicker: View {
    @Binding var selection: String

    private var availableOptions: [RecordingMicrophonePreference] {
        let options = AudioInputRouteManager.availablePreferenceOptions()
        guard !options.contains(preference) else { return options }
        return options + [preference]
    }

    private var preference: RecordingMicrophonePreference {
        RecordingMicrophonePreference(rawValue: selection) ?? .automatic
    }

    var body: some View {
        HStack(alignment: .top, spacing: MuesliTheme.spacing12) {
            Image(systemName: "mic")
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(MuesliTheme.accent)
                .frame(width: 22)

            VStack(alignment: .leading, spacing: MuesliTheme.spacing4) {
                Text("Microphone")
                    .font(MuesliTheme.headline())
                    .foregroundStyle(MuesliTheme.textPrimary)
                Text(preference.detail)
                    .font(MuesliTheme.caption())
                    .foregroundStyle(MuesliTheme.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Spacer(minLength: MuesliTheme.spacing12)

            Picker("Microphone", selection: $selection) {
                ForEach(availableOptions) { option in
                    Text(option.label).tag(option.rawValue)
                }
            }
            .labelsHidden()
            .pickerStyle(.menu)
            .tint(MuesliTheme.accent)
        }
    }
}

struct SettingsTextFieldRow: View {
    let icon: String
    let title: String
    let placeholder: String
    @Binding var text: String
    var isSecure = false

    var body: some View {
        VStack(alignment: .leading, spacing: MuesliTheme.spacing8) {
            HStack(spacing: MuesliTheme.spacing12) {
                Image(systemName: icon)
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(MuesliTheme.accent)
                    .frame(width: 22)
                Text(title)
                    .font(MuesliTheme.headline())
                    .foregroundStyle(MuesliTheme.textPrimary)
            }

            Group {
                if isSecure {
                    SecureField(placeholder, text: $text)
                } else {
                    TextField(placeholder, text: $text)
                }
            }
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
            .font(MuesliTheme.body())
            .foregroundStyle(MuesliTheme.textPrimary)
            .padding(.horizontal, MuesliTheme.spacing12)
            .frame(height: 42)
            .background(MuesliTheme.surfacePrimary)
            .clipShape(RoundedRectangle(cornerRadius: MuesliTheme.cornerSmall))
        }
    }
}

struct SettingsModelPickerRow: View {
    let icon: String
    let title: String
    @Binding var selection: String
    let presets: [SummaryModelPreset]
    var preserveCustomValue = true
    var fallbackSelection: String?

    private var menuPresets: [SummaryModelPreset] {
        SummaryModelPreset.menuPresets(
            presets,
            currentModel: selection,
            preserveCustomValue: preserveCustomValue
        )
    }

    private var normalizedSelection: String {
        let trimmedSelection = selection.trimmingCharacters(in: .whitespacesAndNewlines)
        if presets.contains(where: { $0.id == trimmedSelection }) {
            return trimmedSelection
        }
        if preserveCustomValue, !trimmedSelection.isEmpty {
            return trimmedSelection
        }
        return fallbackSelection ?? presets.first?.id ?? selection
    }

    var body: some View {
        VStack(alignment: .leading, spacing: MuesliTheme.spacing8) {
            HStack(spacing: MuesliTheme.spacing12) {
                Image(systemName: icon)
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(MuesliTheme.accent)
                    .frame(width: 22)
                Text(title)
                    .font(MuesliTheme.headline())
                    .foregroundStyle(MuesliTheme.textPrimary)
            }

            Picker(title, selection: $selection) {
                ForEach(menuPresets) { preset in
                    Text(preset.label).tag(preset.id)
                }
            }
            .pickerStyle(.menu)
            .font(MuesliTheme.body())
            .tint(MuesliTheme.textPrimary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, MuesliTheme.spacing12)
            .frame(height: 42)
            .background(MuesliTheme.surfacePrimary)
            .clipShape(RoundedRectangle(cornerRadius: MuesliTheme.cornerSmall))
        }
        .onAppear(perform: normalizeSelectionIfNeeded)
        .onChange(of: selection) { _, _ in
            normalizeSelectionIfNeeded()
        }
    }

    private func normalizeSelectionIfNeeded() {
        let validSelection = normalizedSelection
        guard selection != validSelection else { return }
        selection = validSelection
    }
}

private struct SettingsAppearanceModePicker: View {
    @Binding var selection: String

    private var selectedMode: MuesliAppearanceMode {
        MuesliAppearanceMode(rawValue: selection) ?? .system
    }

    var body: some View {
        VStack(alignment: .leading, spacing: MuesliTheme.spacing8) {
            HStack(spacing: MuesliTheme.spacing12) {
                Image(systemName: "circle.lefthalf.filled")
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(MuesliTheme.accent)
                    .frame(width: 22)
                VStack(alignment: .leading, spacing: MuesliTheme.spacing4) {
                    Text("Color Scheme")
                        .font(MuesliTheme.headline())
                        .foregroundStyle(MuesliTheme.textPrimary)
                    Text("Currently \(selectedMode.label.lowercased()).")
                        .font(MuesliTheme.caption())
                        .foregroundStyle(MuesliTheme.textSecondary)
                }
            }

            Picker("Color Scheme", selection: $selection) {
                ForEach(MuesliAppearanceMode.allCases) { mode in
                    Text(mode.label).tag(mode.rawValue)
                }
            }
            .pickerStyle(.segmented)
        }
        .onAppear(perform: normalizeSelectionIfNeeded)
        .onChange(of: selection) { _, _ in
            normalizeSelectionIfNeeded()
        }
    }

    private func normalizeSelectionIfNeeded() {
        guard MuesliAppearanceMode(rawValue: selection) == nil else { return }
        selection = MuesliAppearanceMode.system.rawValue
    }
}

private struct SettingsAccentThemePicker: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Binding var selection: String

    private var selectedTheme: MuesliAccentTheme {
        MuesliAccentTheme.resolved(rawValue: selection)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: MuesliTheme.spacing12) {
            HStack(spacing: MuesliTheme.spacing12) {
                Image(systemName: "paintpalette")
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(MuesliTheme.accent)
                    .frame(width: 22)
                VStack(alignment: .leading, spacing: MuesliTheme.spacing4) {
                    Text("Accent")
                        .font(MuesliTheme.headline())
                        .foregroundStyle(MuesliTheme.textPrimary)
                    Text(selectedTheme.label)
                        .font(MuesliTheme.caption())
                        .foregroundStyle(MuesliTheme.textSecondary)
                }
            }

            HStack(spacing: MuesliTheme.spacing8) {
                ForEach(MuesliAccentTheme.allCases) { theme in
                    Button {
                        selection = theme.rawValue
                    } label: {
                        Color.clear
                            .frame(width: 44, height: 44)
                            .muesliProminentGlass(Circle(), tint: MuesliTheme.color(for: theme))
                            .overlay {
                                Circle()
                                    .strokeBorder(
                                        selectedTheme == theme ? MuesliTheme.textPrimary : MuesliTheme.surfaceBorder,
                                        lineWidth: selectedTheme == theme ? 2 : 1
                                    )
                            }
                            .overlay {
                                if selectedTheme == theme {
                                    Image(systemName: "checkmark")
                                        .font(.system(size: 14, weight: .bold))
                                        .foregroundStyle(.white)
                                        .transition(reduceMotion ? .opacity : .scale.combined(with: .opacity))
                                }
                            }
                            .animation(.spring(response: 0.3, dampingFraction: 0.6), value: selectedTheme)
                    }
                    .buttonStyle(MuesliPressableButtonStyle(scale: 0.9))
                    .accessibilityLabel("\(theme.label) accent")
                }
            }
            .sensoryFeedback(.selection, trigger: selection)
        }
        .onAppear(perform: normalizeSelectionIfNeeded)
        .onChange(of: selection) { _, _ in
            normalizeSelectionIfNeeded()
        }
    }

    private func normalizeSelectionIfNeeded() {
        let resolved = MuesliAccentTheme.resolved(rawValue: selection)
        guard selection != resolved.rawValue else { return }
        selection = resolved.rawValue
    }
}

private struct SettingsMeetingTemplatePicker: View {
    @Binding var selection: String
    @State private var syncedTemplates = MeetingTemplateChoice.loadSyncedTemplates()

    private var selectedTemplate: MeetingTemplateChoice {
        MeetingTemplateChoice.resolve(selection, syncedTemplates: syncedTemplates)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: MuesliTheme.spacing8) {
            HStack(spacing: MuesliTheme.spacing12) {
                Image(systemName: "doc.text.magnifyingglass")
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(MuesliTheme.accent)
                    .frame(width: 22)
                VStack(alignment: .leading, spacing: MuesliTheme.spacing4) {
                    Text("Meeting Template")
                        .font(MuesliTheme.headline())
                        .foregroundStyle(MuesliTheme.textPrimary)
                    Text(selectedTemplate.detail)
                        .font(MuesliTheme.caption())
                        .foregroundStyle(MuesliTheme.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            Picker("Meeting Template", selection: $selection) {
                ForEach(MeetingTemplateChoice.available(syncedTemplates: syncedTemplates)) { template in
                    Text(template.label).tag(template.id)
                }
            }
            .pickerStyle(.menu)
            .font(MuesliTheme.body())
            .tint(MuesliTheme.textPrimary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, MuesliTheme.spacing12)
            .frame(height: 42)
            .background(MuesliTheme.surfacePrimary)
            .clipShape(RoundedRectangle(cornerRadius: MuesliTheme.cornerSmall))
        }
        .onAppear(perform: normalizeSelectionIfNeeded)
        .onChange(of: selection) { _, _ in
            normalizeSelectionIfNeeded()
        }
        .onReceive(NotificationCenter.default.publisher(for: .muesliCKSyncRemoteChanges)) { _ in
            syncedTemplates = MeetingTemplateChoice.loadSyncedTemplates()
        }
    }

    private func normalizeSelectionIfNeeded() {
        guard selectedTemplate.id != selection else { return }
        selection = selectedTemplate.id
    }
}

struct AppleSyncAccountSnapshot: Equatable {
    let iCloudStatusLabel: String
    let detail: String
    let isICloudAvailable: Bool

    static let checking = AppleSyncAccountSnapshot(
        iCloudStatusLabel: "Checking",
        detail: "Checking iCloud status.",
        isICloudAvailable: false
    )
}

@MainActor
final class AppleSyncAccountManager {
    static let shared = AppleSyncAccountManager()

    private init() {}

    func snapshot() async -> AppleSyncAccountSnapshot {
        let cloud = await iCloudStatus()

        let detail: String
        if !cloud.isAvailable {
            detail = "Sign in to iCloud on this \(DeviceKind.name) to sync text with your Mac."
        } else {
            detail = "Ready for private iCloud text sync. Voice notes, transcripts, notes, and summaries will sync through your iCloud account."
        }

        return AppleSyncAccountSnapshot(
            iCloudStatusLabel: cloud.label,
            detail: detail,
            isICloudAvailable: cloud.isAvailable
        )
    }

    private func iCloudStatus() async -> (label: String, isAvailable: Bool) {
        // UI tests intentionally use an unsigned app bundle. CloudKit aborts
        // that process before invoking its completion handler because the
        // signed iCloud entitlements are absent.
        if ProcessInfo.processInfo.arguments.contains(MuesliAppConstants.uiTestingLaunchArgument) {
            return ("Unavailable", false)
        }

        return await withCheckedContinuation { continuation in
            CKContainer(identifier: ICloudTextSyncEngine.containerIdentifier)
                .accountStatus { status, error in
                    if error != nil {
                        continuation.resume(returning: ("Unavailable", false))
                        return
                    }
                    switch status {
                    case .available:
                        continuation.resume(returning: ("Available", true))
                    case .noAccount:
                        continuation.resume(returning: ("No iCloud account", false))
                    case .restricted:
                        continuation.resume(returning: ("Restricted", false))
                    case .couldNotDetermine:
                        continuation.resume(returning: ("Unknown", false))
                    case .temporarilyUnavailable:
                        continuation.resume(returning: ("Temporarily unavailable", false))
                    @unknown default:
                        continuation.resume(returning: ("Unknown", false))
                    }
                }
        }
    }
}
