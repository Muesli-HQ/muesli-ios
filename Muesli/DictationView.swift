import SwiftUI
import UniformTypeIdentifiers
import WatchShared
#if canImport(UIKit)
import CoreText
import UIKit
#endif

private enum DashboardCaptureMode: String, CaseIterable, Identifiable {
    case quickNote
    case notepad

    var id: Self { self }

    var title: String {
        switch self {
        case .quickNote: "Quick Note"
        case .notepad: "Notepad"
        }
    }
}

struct DictationView: View {
    @Bindable var coordinator: DictationCoordinator
    var isActive = true
    @Environment(\.openURL) private var openURL
    @Environment(\.scenePhase) private var scenePhase
    @AppStorage(MuesliPreferences.iCloudSyncEnabledKey) private var iCloudSyncEnabled = false
    @AppStorage(MuesliPreferences.recordingMicrophonePreferenceKey) private var microphonePreference = RecordingMicrophonePreference.automatic.rawValue
    @AppStorage(MuesliPreferences.actionButtonOnboardingCompletedKey) private var actionButtonSetupCompleted = false
    @State private var sourceFilter: DictationSourceFilter = .all
    @State private var isSyncSetupPromptPresented = false
    @State private var shouldShowKeyboardSetupRow = false
    @State private var showsInsights = false
    @State private var dashboardStats = DictationDashboardStats.empty
    @State private var navigationPath = NavigationPath()
    @State private var captureMode: DashboardCaptureMode = .quickNote
    @Namespace private var recordControlsNamespace
    @State private var isActionButtonOnboardingPresented = false

    var body: some View {
        NavigationStack(path: $navigationPath) {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: MuesliTheme.spacing16) {
                    Button { showsInsights = true } label: { homeStatsRow }
                        .buttonStyle(.plain)
                        .accessibilityHint("Opens activity insights")
                        .accessibilityIdentifier("dashboard.insights")
                    if shouldShowActionButtonInvitation {
                        actionButtonInvitation
                    }
                    recorderPanel
                    voiceNoteHistorySection
                }
                .padding(.horizontal, MuesliTheme.spacing20)
                .padding(.top, MuesliTheme.spacing24)
                .padding(.bottom, 112)
            }
            .sheet(isPresented: $showsInsights) {
                InsightsView(history: displayHistory,
                             sessions: coordinator.voiceNoteHistoryPresentation.sessions,
                             source: sourceFilter)
            }
            .refreshable {
                triggerHomeSync()
            }
            .background(MuesliTheme.backgroundBase)
            .toolbar(.hidden, for: .navigationBar)
            .confirmationDialog(
                "Turn on private iCloud sync?",
                isPresented: $isSyncSetupPromptPresented,
                titleVisibility: .visible
            ) {
                Button("Open Sync Setup") {
                    coordinator.requestSyncSetup(source: "home_sync")
                }
                Button("Not Now", role: .cancel) {
                    coordinator.iCloudSyncStatusText = nil
                }
            } message: {
                Text("Muesli will sync voice note text, meeting transcripts, notes, and summaries with your Mac through your private iCloud account. Audio stays local.")
            }
            .onAppear {
                coordinator.ensureModelReadyForRecording()
                refreshVisibleStateIfNeeded()
                if Self.hasDebugSimulatorLaunchArgument("--muesli-ui-testing-action-button-onboarding") {
                    isActionButtonOnboardingPresented = true
                }
            }
            .onChange(of: isActive) { _, active in
                guard active else { return }
                coordinator.ensureModelReadyForRecording()
                refreshVisibleStateIfNeeded()
            }
            .onChange(of: coordinator.voiceNoteHistoryPresentation.revision) { _, _ in
                guard isActive else { return }
                updateDashboardStats()
            }
            .onChange(of: sourceFilter) { _, _ in
                guard isActive else { return }
                updateDashboardStats()
            }
            .onChange(of: scenePhase) { _, phase in
                guard phase == .active, isActive else { return }
                coordinator.ensureModelReadyForRecording()
                refreshVisibleStateIfNeeded()
            }
            .onChange(of: microphonePreference) { _, _ in
                guard isActive else { return }
                coordinator.refreshAudioInputRoute()
            }
            .navigationDestination(for: UUID.self) { resultID in
                if let result = coordinator.voiceNoteHistoryPresentation.history.first(
                    where: { $0.id == resultID }
                ),
                   let session = coordinator.recordingSession(for: result),
                   let audioURL = coordinator.audioFileURL(for: result) {
                    DictationAudioDetailView(
                        text: result.text,
                        createdAt: result.createdAt,
                        session: session,
                        audioURL: audioURL,
                        canDeleteAudio: !coordinator.isCapturingVoiceNote(sessionID: session.id),
                        isRecording: coordinator.isAudioCaptureActive,
                        isRetranscribing: coordinator.isRetranscribing(sessionID: session.id),
                        canRetranscribe: coordinator.canRetranscribeVoiceNote(session),
                        modelName: coordinator.selectedTranscriptionModel.shortName,
                        retranscribeError: coordinator.reprocessErrorBySessionID[session.id],
                        onCopy: { coordinator.copyToClipboard(result) },
                        onRetranscribe: { coordinator.retranscribeVoiceNote(sessionID: session.id) },
                        onDismissRetranscribeError: { coordinator.clearReprocessError(for: session.id) },
                        onDeleteAudio: { coordinator.deleteDictationAudio(sessionID: session.id) }
                    )
                } else {
                    DictationAudioMissingView()
                }
            }
        }
        .fullScreenCover(isPresented: $isActionButtonOnboardingPresented) {
            ActionButtonOnboardingView(coordinator: coordinator)
        }
    }

    private var shouldShowActionButtonInvitation: Bool {
        guard #available(iOS 18.0, *) else { return false }
        return ActionButtonHardware.isSupported && !actionButtonSetupCompleted
    }

    private var actionButtonInvitation: some View {
        Button {
            isActionButtonOnboardingPresented = true
            AppTelemetry.signal("action_button_invitation_opened")
        } label: {
            HStack(spacing: MuesliTheme.spacing12) {
                Image(systemName: "button.programmable")
                    .font(.system(size: 22, weight: .medium))
                    .foregroundStyle(MuesliTheme.accent)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 3) {
                    Text("Action Button").font(MuesliTheme.headline())
                        .foregroundStyle(MuesliTheme.textPrimary)
                    Text("Dictation or a meeting note")
                        .font(MuesliTheme.caption()).foregroundStyle(MuesliTheme.textSecondary)
                }
                Spacer(minLength: 8)
                Text("Set Up")
                    .font(MuesliTheme.headline()).foregroundStyle(MuesliTheme.accent)
            }
            .padding(14)
            .frame(maxWidth: .infinity, minHeight: 64)
            .background(MuesliTheme.backgroundRaised, in: RoundedRectangle(cornerRadius: 16))
            .overlay { RoundedRectangle(cornerRadius: 16).strokeBorder(MuesliTheme.surfaceBorder) }
        }
        .buttonStyle(MuesliPressableButtonStyle())
        .accessibilityIdentifier("dictation.actionButtonInvitation")
    }

    @ViewBuilder
    private var homeStatsRow: some View {
        let stats = dashboardStats
        HStack(spacing: MuesliTheme.spacing8) {
            DictationHomeStatTile(
                value: stats.streak,
                label: "streak",
                systemImage: "flame.fill",
                tint: sourceFilter.statTint(default: Color(hex: 0xFF9F2D))
            )
            DictationHomeStatTile(
                value: stats.words,
                label: "words",
                systemImage: "waveform",
                tint: sourceFilter.statTint(default: MuesliTheme.accent)
            )
            DictationHomeStatTile(
                value: stats.wpm,
                label: "WPM",
                systemImage: "speedometer",
                tint: sourceFilter.statTint(default: MuesliTheme.success)
            )
            DictationHomeStatTile(
                value: stats.meetings,
                label: "meetings",
                systemImage: "person.2",
                tint: sourceFilter.statTint(default: MuesliTheme.accent)
            )
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(
            "\(sourceFilter.title) stats: \(stats.streak) day streak, \(stats.words) words, \(stats.wpm) words per minute, \(stats.meetings) meetings"
        )
    }

    private func updateDashboardStats() {
        let history = statsHistory
        let sessions = statsSessions
        let snapshot = InsightsSnapshot(history: history, sessions: sessions, range: .allTime)
        dashboardStats = DictationDashboardStats(
            words: formattedCompactCount(snapshot.words),
            wpm: snapshot.averageWPM.map { "\(Int($0.rounded()))" } ?? "—",
            meetings: formattedCompactCount(snapshot.meetings),
            streak: "\(snapshot.currentStreak)"
        )
    }

    private func formattedCompactCount(_ value: Int) -> String {
        if value >= 1_000_000 {
            return String(format: "%.1fM", Double(value) / 1_000_000)
        }
        if value >= 10_000 {
            return String(format: "%.1fk", Double(value) / 1_000)
        }
        if value >= 1_000 {
            return "\(value.formatted())"
        }
        return "\(value)"
    }

    private var recorderPanel: some View {
        MuesliSurface(
            cornerRadius: MuesliTheme.cornerLarge,
            tint: statusColor,
            isInteractive: true
        ) {
            VStack(spacing: MuesliTheme.spacing12) {
                Picker("Capture mode", selection: $captureMode) {
                    ForEach(DashboardCaptureMode.allCases) { mode in
                        Text(mode.title).tag(mode)
                    }
                }
                .pickerStyle(.segmented)
                .accessibilityIdentifier("dictation.captureMode")
                .frame(maxWidth: 240)
                .disabled(coordinator.isRecording || isTranscribing)

                if !coordinator.isRecording && !isTranscribing {
                    ModelReadinessView(state: coordinator.modelPreparation,
                                       modelName: coordinator.selectedTranscriptionModel.shortName,
                                       retry: coordinator.prepareModel)
                }

                Group {
                    if isWaveformActive {
                        VStack(spacing: MuesliTheme.spacing4) {
                            HStack {
                                Spacer(minLength: 0)

                                if coordinator.isRecording {
                                    VoiceNoteElapsedBadge(
                                        liveState: coordinator.voiceNoteLiveState,
                                        color: statusColor,
                                        isActive: isActive
                                    )
                                    .accessibilityIdentifier("dictation.elapsedBadge")
                                }
                            }
                            .frame(height: 22)
                            .padding(.horizontal, MuesliTheme.spacing8)

                            VoiceNoteWaveformLeaf(
                                liveState: coordinator.voiceNoteLiveState,
                                mode: recorderWaveformMode,
                                color: statusColor,
                                isActive: isActive,
                                barCount: 40,
                                usesPreviewSignal: isPreviewWaveformActive
                            )
                            .frame(maxWidth: .infinity)
                            .frame(height: 42)
                            .padding(.horizontal, MuesliTheme.spacing12)
                            .accessibilityIdentifier("dictation.waveformBars")

                            Text(recorderWaveformStatus)
                                .font(MuesliTheme.captionMedium())
                                .foregroundStyle(MuesliTheme.textSecondary)
                        }
                        .frame(maxWidth: .infinity)
                        .frame(height: 104)
                        .muesliGlassSurface(
                            cornerRadius: MuesliTheme.cornerMedium,
                            tint: statusColor
                        )
                        .accessibilityIdentifier("dictation.waveform")
                        .transition(.opacity.combined(with: .scale(scale: 0.98)))
                    } else {
                        VStack(spacing: MuesliTheme.spacing8) {
                            HStack(spacing: MuesliTheme.spacing8) {
                                transcriptionModelMenu
                                Spacer(minLength: MuesliTheme.spacing8)
                                microphoneMenu
                            }

                            if let idleRecorderStatusMessage {
                                Text(idleRecorderStatusMessage)
                                    .font(MuesliTheme.caption())
                                    .foregroundStyle(statusColor)
                                    .multilineTextAlignment(.center)
                                    .transition(.opacity)
                            }
                        }
                        .frame(maxWidth: .infinity)
                        .frame(minHeight: 44)
                        .transition(.opacity)
                    }
                }
                .animation(.easeInOut(duration: 0.20), value: isWaveformActive)

                if shouldReserveRealtimeTranscript {
                    VoiceNoteLiveTranscriptRegion(liveState: coordinator.voiceNoteLiveState)
                }

                MuesliGlassGroup(spacing: MuesliTheme.spacing24) {
                    if coordinator.isRecording {
                        HStack(spacing: MuesliTheme.spacing24) {
                            Button(role: .destructive) {
                                coordinator.cancelActiveRecording()
                            } label: {
                                VoiceNoteRecordingActionLabel(
                                    title: "Discard",
                                    systemImage: "xmark",
                                    color: MuesliTheme.destructive,
                                    glassID: "discard",
                                    namespace: recordControlsNamespace
                                )
                            }
                            .buttonStyle(MuesliPressableButtonStyle(scale: 0.92))
                            .transition(.scale(scale: 0.6).combined(with: .opacity))
                            .accessibilityElement(children: .ignore)
                            .accessibilityLabel("Discard Recording")
                            .accessibilityAddTraits(.isButton)
                            .accessibilityIdentifier("dictation.cancelButton")

                            Button {
                                toggleCapture()
                            } label: {
                                VoiceNoteRecordingActionLabel(
                                    title: "Stop Recording",
                                    systemImage: "stop.fill",
                                    color: MuesliTheme.recordingStop,
                                    glassID: "primary",
                                    namespace: recordControlsNamespace,
                                    pulses: true
                                )
                            }
                            .buttonStyle(MuesliPressableButtonStyle(scale: 0.92))
                            .sensoryFeedback(.impact, trigger: coordinator.isRecording)
                            .accessibilityElement(children: .ignore)
                            .accessibilityLabel("Stop Recording")
                            .accessibilityAddTraits(.isButton)
                            .accessibilityIdentifier("dictation.primaryButton")
                        }
                        .frame(maxWidth: .infinity)
                    } else if coordinator.canStopVoiceNoteTranscription {
                        Button {
                            coordinator.stopVoiceNoteTranscription()
                        } label: {
                            VoiceNoteRecordingActionLabel(
                                title: "Stop Transcription",
                                systemImage: "stop.fill",
                                color: MuesliTheme.accent,
                                glassID: "primary",
                                namespace: recordControlsNamespace
                            )
                        }
                        .buttonStyle(MuesliPressableButtonStyle(scale: 0.92))
                        .accessibilityLabel("Stop Transcription")
                        .accessibilityHint("Keeps your recording so you can retry later")
                        .accessibilityIdentifier("dictation.stopTranscriptionButton")
                    } else {
                        Button {
                            toggleCapture()
                        } label: {
                            VoiceNoteRecordButtonLabel(
                                title: dictationButtonTitle,
                                systemImage: dictationButtonIcon,
                                color: statusColor,
                                isStopState: false,
                                isDisabled: isDictationButtonDisabled,
                                glassID: "primary",
                                namespace: recordControlsNamespace
                            )
                        }
                        .buttonStyle(MuesliPressableButtonStyle())
                        .disabled(isDictationButtonDisabled)
                        .sensoryFeedback(.impact, trigger: coordinator.isRecording)
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel(dictationButtonTitle)
                        .accessibilityAddTraits(.isButton)
                        .accessibilityIdentifier("dictation.primaryButton")
                    }
                }
                .padding(.top, 0)
                .animation(.spring(response: 0.42, dampingFraction: 0.78), value: coordinator.isRecording)
                .animation(.spring(response: 0.42, dampingFraction: 0.78), value: coordinator.canStopVoiceNoteTranscription)

                if shouldShowKeyboardSetupRow && !shouldHideKeyboardSetupRowForMockPreview {
                    keyboardShortcutRow
                        .opacity(coordinator.isRecording ? 0 : 1)
                        .allowsHitTesting(!coordinator.isRecording)
                }
            }
            .padding(MuesliTheme.spacing16)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("dictation.recorderPanel")
    }

    private func toggleCapture() {
        if coordinator.isRecording {
            coordinator.toggleRecording()
        } else if captureMode == .notepad {
            coordinator.startNotepadRecording()
        } else {
            coordinator.toggleRecording()
        }
    }

    private var transcriptionModelMenu: some View {
        Menu {
            Section("Ready models") {
                ForEach(LocalTranscriptionModel.allCases.filter(\.isDownloaded)) { model in
                    Button {
                        coordinator.selectTranscriptionModel(model)
                    } label: {
                        Label(
                            model.displayName,
                            systemImage: model == coordinator.selectedTranscriptionModel
                                ? "checkmark"
                                : "circle"
                        )
                    }
                }
            }
        } label: {
            HStack(spacing: 5) {
                Circle()
                    .fill(MuesliTheme.success)
                    .frame(width: 7, height: 7)
                Text(coordinator.selectedTranscriptionModel.shortName)
                    .font(MuesliTheme.captionMedium())
                    .lineLimit(1)
                    .minimumScaleFactor(0.78)
                Image(systemName: "chevron.down")
                    .font(.system(size: 9, weight: .bold))
            }
            .foregroundStyle(MuesliTheme.textPrimary)
            .padding(.horizontal, MuesliTheme.spacing8)
            .frame(height: 36)
            .background(MuesliTheme.accent.opacity(0.10), in: Capsule())
            .overlay(Capsule().strokeBorder(MuesliTheme.accent.opacity(0.28), lineWidth: 1))
            .contentShape(Capsule())
        }
        .menuOrder(.fixed)
        .accessibilityLabel("Transcription model")
        .accessibilityValue(coordinator.selectedTranscriptionModel.displayName)
    }

    private var microphoneMenu: some View {
        Menu {
            Section("Recording Microphone") {
                ForEach(microphonePreferenceOptions) { option in
                    Button {
                        microphonePreference = option.rawValue
                        coordinator.refreshAudioInputRoute()
                    } label: {
                        Label(
                            option.label,
                            systemImage: option.rawValue == microphonePreference ? "checkmark" : "mic"
                        )
                    }
                }
            }
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "mic")
                    .font(.system(size: 13, weight: .semibold))
                Text(coordinator.audioInputRouteText)
                    .font(MuesliTheme.captionMedium())
                    .lineLimit(1)
                    .minimumScaleFactor(0.72)
            }
            .foregroundStyle(MuesliTheme.textSecondary)
            .padding(.horizontal, MuesliTheme.spacing8)
            .frame(height: 36)
            .background(MuesliTheme.surfacePrimary)
            .clipShape(Capsule())
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .menuOrder(.fixed)
        .disabled(coordinator.isRecording)
        .accessibilityLabel("Recording microphone")
        .accessibilityValue(coordinator.audioInputRouteText)
    }

    private var microphonePreferenceOptions: [RecordingMicrophonePreference] {
        let options = AudioInputRouteManager.availablePreferenceOptions()
        let currentPreference = RecordingMicrophonePreference(rawValue: microphonePreference) ?? .automatic
        guard !options.contains(currentPreference) else { return options }
        return options + [currentPreference]
    }

    private var keyboardShortcutRow: some View {
        HStack(spacing: MuesliTheme.spacing12) {
            Image(systemName: "keyboard")
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(MuesliTheme.accent)
                .frame(width: 32, height: 32)
                .background(MuesliTheme.accentSubtle)
                .clipShape(Circle())

            VStack(alignment: .leading, spacing: 2) {
                Text("Use from keyboard")
                    .font(MuesliTheme.captionMedium())
                    .foregroundStyle(MuesliTheme.textPrimary)
                Text("Add Muesli Keyboard, enable Full Access, then tap mic in any text field.")
                    .font(MuesliTheme.caption())
                    .foregroundStyle(MuesliTheme.textTertiary)
                    .lineLimit(2)
            }

            Spacer(minLength: MuesliTheme.spacing8)

            Button("Setup", action: openKeyboardSettings)
                .font(MuesliTheme.captionMedium())
                .buttonStyle(.plain)
                .foregroundStyle(MuesliTheme.accent)
        }
        .padding(MuesliTheme.spacing12)
        .muesliGlassSurface(cornerRadius: MuesliTheme.cornerMedium, tint: MuesliTheme.accent)
    }

    @ViewBuilder
    private var voiceNoteHistorySection: some View {
        let timeline = visibleVoiceNoteTimeline
        historyHeader(timeline: timeline)
        historyRows(timeline: timeline)
    }

    private func historyHeader(timeline: [VoiceNoteTimelineItem]) -> some View {
        VStack(alignment: .leading, spacing: MuesliTheme.spacing12) {
            HStack(alignment: .center) {
                VStack(alignment: .leading, spacing: MuesliTheme.spacing4) {
                    Text("Recent Voice Notes")
                        .font(MuesliTheme.title3())
                        .foregroundStyle(MuesliTheme.textPrimary)
                    Text("\(timeline.count) saved")
                        .font(MuesliTheme.caption())
                        .foregroundStyle(MuesliTheme.textTertiary)
                }

                Spacer()

                CoordinatorICloudSyncStatusButton(
                    coordinator: coordinator,
                    isEnabled: iCloudSyncEnabled,
                    action: triggerHomeSync
                )

                if let status = coordinator.clipboardStatusText {
                    Label(status, systemImage: "checkmark")
                        .font(MuesliTheme.captionMedium())
                        .foregroundStyle(MuesliTheme.success)
                }
            }

            if sourceFilter != .all || !timeline.isEmpty || !pendingWatchVoiceNoteJobs(excluding: timeline).isEmpty {
                DictationSourceFilterPicker(selection: $sourceFilter)
            }
        }
    }

    private func pendingWatchVoiceNoteJobs(excluding timeline: [VoiceNoteTimelineItem]) -> [WatchImportJob] {
        let timelineSessionIDs: Set<UUID> = Set(timeline.compactMap { item in
            switch item {
            case .recoverable(let session):
                session.id
            case .completed(let result, let session):
                session?.id ?? result.sessionID ?? result.requestID
            }
        })
        return coordinator.queuedWatchVoiceNoteJobs(
            matching: sourceFilter,
            excludingSessionIDs: timelineSessionIDs
        )
    }

    @ViewBuilder
    private func historyRows(timeline: [VoiceNoteTimelineItem]) -> some View {
        let pendingWatchJobs = pendingWatchVoiceNoteJobs(excluding: timeline)
        Group {
            if timeline.isEmpty && pendingWatchJobs.isEmpty {
                emptyHistory
            } else {
                LazyVStack(spacing: MuesliTheme.spacing12) {
                    ForEach(pendingWatchJobs, id: \.captureID) { job in
                        WatchSyncingVoiceNoteRow(
                            captureID: job.captureID,
                            createdAt: job.manifest?.startedAt ?? job.updatedAt,
                            isTranscribing: coordinator.activeWatchImportCaptureID == job.captureID
                        )
                    }
                    ForEach(timeline) { item in
                        switch item {
                        case .recoverable(let session):
                            let isWatchInFlight = session.syncOrigin == .thisAppleWatch
                                && (
                                    [.transcriptionQueued, .transcribing].contains(session.phase)
                                    || coordinator.isWatchImportActive(session.id)
                                )
                            if isWatchInFlight {
                                WatchSyncingVoiceNoteRow(
                                    captureID: session.id,
                                    createdAt: session.createdAt,
                                    isTranscribing: session.phase == .transcribing
                                        || coordinator.activeWatchImportCaptureID == session.id
                                )
                            } else {
                                RecoverableVoiceNoteRow(
                                    session: session,
                                    // A capture that is actually running still
                                    // appears here; deleting it underneath the
                                    // recorder would fail the work in flight.
                                    canDelete: !coordinator.isCapturingVoiceNote(sessionID: session.id),
                                    hasRecoverableAudio: session.audioFileName != nil
                                        || coordinator.hasStagedWatchAudioForRetry(captureID: session.id),
                                    canRetry: (coordinator.canRetrySavedVoiceNote && session.canRetryVoiceNoteTranscription)
                                        || coordinator.canRetryFailedWatchImport(captureID: session.id),
                                    action: { coordinator.recoverVoiceNoteFromDashboard(session) },
                                    onDelete: { Task { await coordinator.deleteRecoverableVoiceNote(session) } }
                                )
                            }
                        case .completed(let result, let session):
                            let isNotepad = session?.startedAsNotepad == true
                            let hasPlayableAudio = !isNotepad
                                && session?.keepsAudioRecording == true
                                && (
                                    session.flatMap { coordinator.audioFileURL(for: $0) } != nil
                                    || shouldUseMockDictations
                                )
                            let canOpen = session?.isLongForm == true || hasPlayableAudio

                            let hasRetainedAudio = session.map {
                                coordinator.hasRetainedAudioForRetranscription($0)
                            } ?? false
                            let isRetranscribingRow = session.map {
                                coordinator.isRetranscribing(sessionID: $0.id)
                            } ?? false
                            let canRetranscribeRow = session.map {
                                coordinator.canRetranscribeVoiceNote($0)
                            } ?? false

                            DictationHistoryRow(
                                result: result,
                                session: session,
                                isRetranscribing: isRetranscribingRow,
                                canRetranscribe: canRetranscribeRow,
                                retranscribeModelName: coordinator.selectedTranscriptionModel.shortName,
                                onOpen: canOpen ? {
                                    openCompletedVoiceNote(
                                        result: result,
                                        session: session,
                                        hasPlayableAudio: hasPlayableAudio
                                    )
                                } : nil,
                                onPlay: hasPlayableAudio ? {
                                    navigationPath.append(result.id)
                                } : nil,
                                onRetranscribe: (hasRetainedAudio && !shouldUseMockDictations) ? {
                                    if let session {
                                        coordinator.retranscribeVoiceNote(sessionID: session.id)
                                    }
                                } : nil,
                                onCopy: { coordinator.copyToClipboard(result) },
                                onDelete: { Task { await coordinator.deleteDictation(result) } }
                            )
                        }
                    }
                }
                .animation(
                    nil,
                    value: coordinator.voiceNoteHistoryPresentation.revision
                )
            }
        }
    }

    private var visibleVoiceNoteTimeline: [VoiceNoteTimelineItem] {
        #if DEBUG
        if shouldUseMockDictations {
            return VoiceNoteTimelineBuilder.build(from: .init(
                history: Self.mockDictationHistory,
                sessions: Self.mockRecordingSessions,
                sourceFilter: sourceFilter
            ))
        }
        #endif

        return coordinator.voiceNoteHistoryPresentation.timeline(for: sourceFilter)
    }

    private func openCompletedVoiceNote(
        result: DictationResult,
        session: RecordingSession?,
        hasPlayableAudio: Bool
    ) {
        if let session, session.isLongForm {
            coordinator.openLongVoiceNote(session)
        } else if hasPlayableAudio {
            navigationPath.append(result.id)
        }
    }

    private var statsHistory: [DictationResult] {
        displayHistory.filter { sourceFilter.includes($0.syncOrigin) }
    }

    private var statsSessions: [RecordingSession] {
        coordinator.voiceNoteHistoryPresentation.sessions.filter {
            sourceFilter.includes($0.syncOrigin)
        }
    }

    private var displayHistory: [DictationResult] {
        #if DEBUG
        if shouldUseMockDictations {
            return Self.mockDictationHistory
        }
        #endif

        return coordinator.voiceNoteHistoryPresentation.history
    }

    private var shouldUseMockDictations: Bool {
        Self.hasDebugSimulatorLaunchArgument("--muesli-mock-dictations")
    }

    private var isPreviewWaveformActive: Bool {
        Self.hasDebugSimulatorLaunchArgument("--muesli-preview-waveform")
    }

    private var shouldHideKeyboardSetupRowForMockPreview: Bool {
        shouldUseMockDictations || isPreviewWaveformActive
    }

    private var emptyHistory: some View {
        MuesliSurface {
            VStack(alignment: .leading, spacing: MuesliTheme.spacing12) {
                Image(systemName: "text.badge.plus")
                    .font(.system(size: 22, weight: .semibold))
                    .foregroundStyle(MuesliTheme.accent)

                Text(emptyHistoryTitle)
                    .font(MuesliTheme.headline())
                    .foregroundStyle(MuesliTheme.textPrimary)

                Text(emptyHistoryDetail)
                    .font(MuesliTheme.body())
                    .foregroundStyle(MuesliTheme.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(MuesliTheme.spacing16)
        }
    }

    private var emptyHistoryTitle: String {
        displayHistory.isEmpty ? "No voice notes yet" : "No \(sourceFilter.title.lowercased()) voice notes"
    }

    private var emptyHistoryDetail: String {
        if displayHistory.isEmpty {
            return "Recorded voice notes from the app will appear here as a timeline."
        }
        return "Switch filters to see the complete voice note history."
    }

    private var statusColor: Color {
        if coordinator.isRecording {
            MuesliTheme.recording
        } else if isTranscribing {
            MuesliTheme.transcribing
        } else {
            MuesliTheme.accent
        }
    }

    private var isWaveformActive: Bool {
        isListeningWaveformActive || isTranscribing
    }

    private var isListeningWaveformActive: Bool {
        isPreviewWaveformActive || coordinator.isRecording
    }

    /// Also true while the cleanup model works on the transcript.
    private var isTranscribing: Bool {
        coordinator.statusText == "Transcribing" || coordinator.statusText == "Cleaning up"
    }

    private var recorderWaveformMode: MuesliFloatingWaveformMode {
        if isListeningWaveformActive {
            .level
        } else if isTranscribing {
            .waiting
        } else {
            .idle
        }
    }

    private var recorderWaveformStatus: String {
        if isListeningWaveformActive {
            "Listening"
        } else if isTranscribing {
            coordinator.statusText
        } else {
            "Ready"
        }
    }

    private var idleRecorderStatusMessage: String? {
        let status = coordinator.statusText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !status.isEmpty,
              status != "Ready",
              !status.lowercased().hasSuffix(" ready")
        else { return nil }
        return status
    }

    private var shouldReserveRealtimeTranscript: Bool {
        isActive
            && coordinator.selectedTranscriptionModel.supportsRealtimeStreaming
            && isWaveformActive
    }

    private var isDictationButtonDisabled: Bool {
        isTranscribing || !coordinator.isTranscriptionModelReady
    }

    private var dictationButtonTitle: String {
        if coordinator.isRecording {
            "Stop Recording"
        } else if isTranscribing {
            coordinator.statusText
        } else {
            captureMode == .notepad ? "Start Notepad" : "Start Quick Note"
        }
    }

    private var dictationButtonIcon: String {
        if coordinator.isRecording {
            "stop.fill"
        } else if isTranscribing {
            "waveform"
        } else {
            "mic.fill"
        }
    }

    private func triggerHomeSync() {
        if !iCloudSyncEnabled {
            coordinator.iCloudSyncStatusText = nil
            isSyncSetupPromptPresented = true
            return
        }
        coordinator.syncICloudTextIfEnabled(reason: "home_manual")
    }

    private func refreshVisibleStateIfNeeded() {
        guard isActive else { return }
        coordinator.refreshHistory()
        coordinator.refreshAudioInputRoute()
        refreshKeyboardSetupPromptVisibility()
        updateDashboardStats()
    }

    private func openKeyboardSettings() {
        #if canImport(UIKit)
        if let url = URL(string: UIApplication.openSettingsURLString) {
            openURL(url)
        }
        #endif
    }

    private func refreshKeyboardSetupPromptVisibility() {
        let extensionStatus = try? SharedStore().keyboardExtensionStatus()
        let keyboardConfirmed = UserDefaults.standard.bool(forKey: OnboardingPreferenceKeys.keyboardEnabledConfirmed)
        let fullAccessConfirmed = UserDefaults.standard.bool(forKey: OnboardingPreferenceKeys.fullAccessConfirmed)
        shouldShowKeyboardSetupRow = extensionStatus?.hasOpenAccess != true && !(keyboardConfirmed && fullAccessConfirmed)
    }

    private static func hasDebugSimulatorLaunchArgument(_ argument: String) -> Bool {
        #if DEBUG && targetEnvironment(simulator)
        ProcessInfo.processInfo.arguments.contains(argument)
        #else
        false
        #endif
    }

    #if DEBUG
    private static let mockLongVoiceNoteSessionID = UUID(uuidString: "B5D51EAA-7A0A-42CE-B25A-E01F71000001")!
    private static let mockNotesSessionID = UUID(uuidString: "B5D51EAA-7A0A-42CE-B25A-E01F71000002")!

    private static let mockDictationHistory: [DictationResult] = {
        let calendar = Calendar.current
        let baseDate = calendar.date(from: DateComponents(year: 2026, month: 6, day: 30, hour: 13, minute: 30)) ?? .now
        let samples: [(String, String?, UUID?)] = [
            (
                "A longer voice note should stay easy to scan in the timeline even when the transcript contains several paragraphs. The preview needs a predictable height so one recording cannot take over the entire screen. Keep the first four lines visible, preserve the full transcript, and let the reader expand it only when they want the additional context.",
                "ios",
                mockLongVoiceNoteSessionID
            ),
            ("The capture screen should feel like a local first console, fast enough to open and start speaking without thinking about folders or setup.", "ios", mockNotesSessionID),
            ("Currently bleeding talent to the inference giants", "macOS", nil),
            ("We should test the magnified top note while scrolling because this is the exact state people will read after recording a quick thought.", "ios", nil),
            ("The Mac companion app can stay focused on longer workflows while the phone stays optimized for immediate capture.", "macOS", nil),
            ("Meeting notes need the same private sync language, but the voice note screen should remain lighter and faster.", "ios", nil),
            ("If a note is imported from the Mac, keep the provenance visible but do not let the chip overpower the transcript.", "macOS", nil),
            ("The tab bar should feel stable and tappable, with blue as the active state and green reserved for sync confidence.", "ios", nil),
            ("Keep the interface blue black white and green so the product feels consistent across phone and Mac.", "ios", nil),
            ("When the top card grows, the surrounding cards should stay quiet so the reading focus feels intentional rather than busy.", "macOS", nil)
        ]

        return samples.enumerated().map { index, sample in
            DictationResult(
                requestID: UUID(),
                sessionID: sample.2,
                text: sample.0,
                createdAt: calendar.date(byAdding: .minute, value: -index * 47, to: baseDate) ?? baseDate,
                engineIdentifier: sample.1 == "macOS" ? "icloud" : "parakeet",
                source: sample.1
            )
        }
    }()

    private static let mockRecordingSessions: [RecordingSession] = {
        let now = Date.now
        return [
            RecordingSession(
                id: mockLongVoiceNoteSessionID,
                kind: .quickDictation,
                createdAt: now,
                startedAt: now.addingTimeInterval(-185),
                endedAt: now,
                phase: .completed,
                audioFileName: "mock-long-voice-note.wav",
                keepsAudioRecording: true,
                source: "ios",
                isLongForm: true,
                longFormActivatedAt: now.addingTimeInterval(-125),
                longFormThresholdSeconds: 60,
                scratchpadText: "Follow up on the timeline design."
            ),
            RecordingSession(
                id: mockNotesSessionID,
                kind: .quickDictation,
                createdAt: now.addingTimeInterval(-47 * 60),
                startedAt: now.addingTimeInterval(-48 * 60),
                endedAt: now.addingTimeInterval(-47 * 60),
                phase: .completed,
                source: "ios",
                manualNotes: "Check the capture flow with the team."
            )
        ]
    }()
    #endif
}

private struct DictationDashboardStats {
    static let empty = DictationDashboardStats(words: "0", wpm: "0", meetings: "0", streak: "0")

    let words: String
    let wpm: String
    let meetings: String
    let streak: String
}

private struct DictationHomeStatTile: View {
    let value: String
    let label: String
    let systemImage: String
    let tint: Color

    var body: some View {
        VStack(spacing: MuesliTheme.spacing4) {
            Image(systemName: systemImage)
                .font(.system(size: 16, weight: .semibold))
                .symbolRenderingMode(.hierarchical)
                .foregroundStyle(tint)
                .frame(height: 17)

            VStack(spacing: 1) {
                Text(value)
                    .font(MuesliTheme.font(size: 21, weight: .semibold, relativeTo: .title3))
                    .monospacedDigit()
                    .contentTransition(.numericText())
                    .animation(.snappy, value: value)
                    .minimumScaleFactor(0.76)
                    .lineLimit(1)
                    .foregroundStyle(MuesliTheme.textPrimary)

                Text(label)
                    .font(MuesliTheme.caption())
                    .lineLimit(1)
                    .minimumScaleFactor(0.78)
                    .foregroundStyle(MuesliTheme.textSecondary)
            }
        }
        .frame(maxWidth: .infinity)
        .frame(height: 68)
        .padding(.horizontal, 6)
        .padding(.vertical, 6)
        .background(MuesliTheme.backgroundRaised,
                    in: RoundedRectangle(cornerRadius: MuesliTheme.cornerMedium, style: .continuous))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(value) \(label)")
    }
}

private struct WatchSyncingVoiceNoteRow: View {
    let captureID: UUID
    let createdAt: Date
    let isTranscribing: Bool

    var body: some View {
        HStack(spacing: MuesliTheme.spacing12) {
            Image(systemName: "applewatch")
                .font(.system(size: 17, weight: .medium))
                .foregroundStyle(MuesliTheme.brandBlue)
                .frame(width: 36, height: 36)
                .background(MuesliTheme.brandBlue.opacity(0.14))
                .clipShape(Circle())

            VStack(alignment: .leading, spacing: MuesliTheme.spacing4) {
                Text("From Apple Watch")
                    .font(MuesliTheme.headline())
                    .foregroundStyle(MuesliTheme.textPrimary)
                Text(isTranscribing ? "Transcribing…" : "Queued — waiting to finish")
                    .font(MuesliTheme.caption())
                    .foregroundStyle(MuesliTheme.textSecondary)
                Text(createdAt.formatted(date: .abbreviated, time: .shortened))
                    .font(MuesliTheme.caption())
                    .foregroundStyle(MuesliTheme.textTertiary)
            }

            Spacer(minLength: MuesliTheme.spacing8)

            ProgressView()
                .controlSize(.small)
                .tint(MuesliTheme.brandBlue)
        }
        .padding(MuesliTheme.spacing16)
        .background(MuesliTheme.surfacePrimary)
        .clipShape(RoundedRectangle(cornerRadius: MuesliTheme.cornerMedium, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: MuesliTheme.cornerMedium, style: .continuous)
                .strokeBorder(MuesliTheme.surfaceBorder, lineWidth: 1)
        }
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("dictation.watchSyncing.\(captureID.uuidString)")
    }
}

private struct RecoverableVoiceNoteRow: View {
    let session: RecordingSession
    let canDelete: Bool
    let hasRecoverableAudio: Bool
    let canRetry: Bool
    let action: () -> Void
    let onDelete: () -> Void
    @State private var isConfirmingDelete = false

    private var deleteMessage: String {
        !hasRecoverableAudio
            ? "The audio for this voice note is gone, so it cannot be transcribed. This removes it from local history."
            : "This removes the voice note, and its audio, from local history."
    }

    var body: some View {
        HStack(spacing: MuesliTheme.spacing8) {
        Button(action: action) {
            HStack(spacing: MuesliTheme.spacing12) {
                Image(systemName: !hasRecoverableAudio ? "waveform.slash" : "waveform.badge.exclamationmark")
                    .font(.system(size: 18, weight: .medium))
                    .foregroundStyle(!hasRecoverableAudio ? MuesliTheme.destructive : MuesliTheme.accent)
                    .frame(width: 36, height: 36)
                    .background(MuesliTheme.accentSubtle)
                    .clipShape(Circle())

                VStack(alignment: .leading, spacing: MuesliTheme.spacing4) {
                    Text(!hasRecoverableAudio ? "Audio unavailable"
                         : (!session.isLongForm && [.transcriptionQueued, .transcribing].contains(session.phase))
                            ? "Transcribing"
                            : session.isLongForm ? "Needs transcription" : "Retry Transcription")
                        .font(MuesliTheme.headline())
                        .foregroundStyle(MuesliTheme.textPrimary)
                    Text(session.createdAt.formatted(date: .abbreviated, time: .shortened))
                        .font(MuesliTheme.caption())
                        .foregroundStyle(MuesliTheme.textTertiary)
                    if let scratchpad = session.scratchpadText?.trimmingCharacters(in: .whitespacesAndNewlines),
                       !scratchpad.isEmpty {
                        Text(scratchpad)
                            .font(MuesliTheme.callout())
                            .foregroundStyle(MuesliTheme.textSecondary)
                            .lineLimit(2)
                    }
                }

                Spacer(minLength: MuesliTheme.spacing8)
                Image(systemName: session.isLongForm ? "chevron.right" : "arrow.clockwise")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(MuesliTheme.textTertiary)
            }
            .padding(MuesliTheme.spacing16)
            .background(MuesliTheme.surfacePrimary)
            .clipShape(RoundedRectangle(cornerRadius: MuesliTheme.cornerMedium, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: MuesliTheme.cornerMedium, style: .continuous)
                    .strokeBorder(MuesliTheme.surfaceBorder, lineWidth: 1)
            }
            .contentShape(RoundedRectangle(cornerRadius: MuesliTheme.cornerMedium, style: .continuous))
        }
        .buttonStyle(.plain)
        .disabled(!session.isLongForm && !canRetry)
        .accessibilityHint(session.isLongForm ? "Opens retry actions" : "Retries transcription here on the dashboard")
        .accessibilityIdentifier("dictation.recover.\(session.id.uuidString)")
        if canDelete {
            Button(role: .destructive) { isConfirmingDelete = true } label: {
                Image(systemName: "trash")
                    .frame(width: 44, height: 44)
            }
            .buttonStyle(.plain)
            .foregroundStyle(MuesliTheme.destructive)
            .accessibilityLabel("Delete Voice Note")
            .accessibilityIdentifier("dictation.recover.delete.\(session.id.uuidString)")
        }
        }
        .accessibilityElement(children: .contain)
        .contextMenu {
            if canDelete {
                Button("Delete Voice Note", systemImage: "trash", role: .destructive) {
                    isConfirmingDelete = true
                }
            }
        }
        .accessibilityAction(named: "Delete voice note") {
            if canDelete { isConfirmingDelete = true }
        }
        .confirmationDialog(
            "Delete this voice note?",
            isPresented: $isConfirmingDelete,
            titleVisibility: .visible
        ) {
            Button("Delete Voice Note", role: .destructive, action: onDelete)
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(deleteMessage)
        }
    }
}

private struct VoiceNoteRecordButtonLabel: View {
    let title: String
    let systemImage: String
    let color: Color
    let isStopState: Bool
    let isDisabled: Bool
    var glassID: String? = nil
    var namespace: Namespace.ID? = nil

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: MuesliTheme.cornerMedium, style: .continuous)
        let label = HStack(spacing: MuesliTheme.spacing12) {
            Image(systemName: systemImage)
                .font(.system(size: 20, weight: .semibold))
                .contentTransition(.symbolEffect(.replace))
            Text(title)
                .font(MuesliTheme.headline())
                .multilineTextAlignment(.center)
        }
        .foregroundStyle(isDisabled ? MuesliTheme.textSecondary : (isStopState ? .white : MuesliTheme.onAccent))
        .padding(.horizontal, MuesliTheme.spacing20)
        .padding(.vertical, MuesliTheme.spacing16)
        .frame(maxWidth: .infinity, minHeight: 56)

        Group {
            if isDisabled {
                label.background(MuesliTheme.surfacePrimary, in: shape)
            } else {
                label.muesliProminentGlass(
                    shape,
                    tint: isStopState ? MuesliTheme.recordingStop : color,
                    id: glassID,
                    in: namespace
                )
            }
        }
        .contentShape(shape)
    }
}

private struct VoiceNoteRecordingActionLabel: View {
    let title: String
    let systemImage: String
    let color: Color
    var glassID: String? = nil
    var namespace: Namespace.ID? = nil
    var pulses = false

    var body: some View {
        VStack(spacing: MuesliTheme.spacing8) {
            Image(systemName: systemImage)
                .font(.system(size: 21, weight: .bold))
                .foregroundStyle(.white)
                .symbolEffect(.pulse, options: .repeating, isActive: pulses)
                .frame(width: 64, height: 64)
                .muesliProminentGlass(Circle(), tint: color, id: glassID, in: namespace)

            Text(title)
                .font(MuesliTheme.captionMedium())
                .foregroundStyle(MuesliTheme.textPrimary)
                .lineLimit(1)
        }
        .frame(width: 128, height: 92)
        .contentShape(Rectangle())
    }
}

private struct CoordinatorICloudSyncStatusButton: View {
    @Bindable var coordinator: DictationCoordinator
    let isEnabled: Bool
    let action: () -> Void

    var body: some View {
        ICloudSyncStatusButton(
            isEnabled: isEnabled,
            isSyncing: coordinator.isICloudSyncInProgress,
            hasError: coordinator.iCloudSyncStatusText?
                .localizedCaseInsensitiveContains("sync failed") == true,
            action: action
        )
    }
}

struct ICloudSyncStatusButton: View {
    let isEnabled: Bool
    let isSyncing: Bool
    let hasError: Bool
    let action: () -> Void

    private var tint: Color {
        if hasError {
            return MuesliTheme.transcribing
        }
        if isEnabled {
            return MuesliTheme.accent
        }
        return MuesliTheme.textTertiary
    }

    private var accessibilityLabel: String {
        if isSyncing {
            return "Syncing with iCloud"
        }
        if hasError {
            return "Retry iCloud sync"
        }
        if isEnabled {
            return "Sync with iCloud"
        }
        return "Turn on iCloud sync"
    }

    var body: some View {
        Button(action: action) {
            ZStack {
                Image(systemName: hasError ? "icloud.slash" : "icloud")
                    .font(.system(size: 22, weight: .semibold))
                RotatingSyncGlyph(isAnimating: isSyncing)
                    .font(.system(size: 10, weight: .bold))
                    .offset(y: 1)
                    .opacity(hasError ? 0 : 1)
            }
            .foregroundStyle(tint)
            .frame(width: 44, height: 44)
            .muesliGlassButton(cornerRadius: 22, tint: tint)
        }
        .buttonStyle(.plain)
        .disabled(isSyncing)
        .accessibilityLabel(accessibilityLabel)
        .accessibilityHint("Double tap to sync text with your Mac through private iCloud.")
    }
}

private struct RotatingSyncGlyph: View {
    let isAnimating: Bool
    @State private var animationStartedAt: Date?

    var body: some View {
        // Keep this rotation time-driven: a repeatForever animation transaction
        // can leak into sibling updates and replay the voice-note status transition.
        TimelineView(.animation(paused: !isAnimating)) { context in
            Image(systemName: "arrow.triangle.2.circlepath")
                .rotationEffect(.degrees(ICloudSyncGlyphRotation.degrees(
                    at: context.date,
                    startedAt: animationStartedAt,
                    isAnimating: isAnimating
                )))
                .animation(.easeOut(duration: 0.15), value: isAnimating)
        }
        .onAppear {
            animationStartedAt = isAnimating ? .now : nil
        }
        .onChange(of: isAnimating) { _, isAnimating in
            animationStartedAt = isAnimating ? .now : nil
        }
    }
}

enum ICloudSyncGlyphRotation {
    static let period: TimeInterval = 0.9

    static func degrees(at date: Date, startedAt: Date?, isAnimating: Bool) -> Double {
        guard isAnimating, let startedAt else { return 0 }
        let elapsed = max(date.timeIntervalSince(startedAt), 0)
        let phase = elapsed.truncatingRemainder(dividingBy: period) / period
        return phase * 360
    }
}

private extension SyncOrigin {
    var title: String {
        switch self {
        case .thisIPhone:
            "This \(DeviceKind.name)"
        case .thisAppleWatch:
            "Apple Watch"
        case .fromMac:
            "From Mac"
        }
    }

    var detail: String {
        switch self {
        case .thisIPhone:
            "Recorded locally"
        case .thisAppleWatch:
            "Recorded on Apple Watch"
        case .fromMac:
            "Synced via iCloud"
        }
    }

    var systemImage: String {
        switch self {
        case .thisIPhone:
            DeviceKind.symbol
        case .thisAppleWatch:
            "applewatch"
        case .fromMac:
            "macbook"
        }
    }

    var accentColor: Color {
        switch self {
        case .thisIPhone:
            MuesliTheme.accent
        case .thisAppleWatch:
            MuesliTheme.brandBlue
        case .fromMac:
            MuesliTheme.success
        }
    }
}

private struct DictationSourceFilterPicker: View {
    @Binding var selection: DictationSourceFilter
    @Namespace private var selectionNamespace

    var body: some View {
        HStack(spacing: MuesliTheme.spacing4) {
            ForEach(DictationSourceFilter.allCases) { filter in
                Button {
                    withAnimation(.snappy(duration: 0.18)) {
                        selection = filter
                    }
                } label: {
                    Text(filter.title)
                        .font(MuesliTheme.captionMedium())
                        .foregroundStyle(selection == filter ? MuesliTheme.textPrimary : MuesliTheme.textSecondary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.82)
                        .frame(maxWidth: .infinity)
                        .frame(height: 32)
                        .background {
                            if selection == filter {
                                RoundedRectangle(cornerRadius: MuesliTheme.cornerSmall, style: .continuous)
                                    .fill(MuesliTheme.accent.opacity(0.13))
                                    .matchedGeometryEffect(id: "dictationSourceFilter.selection", in: selectionNamespace)
                            }
                        }
                        .frame(maxWidth: .infinity)
                        .frame(height: 44)
                        .contentShape(RoundedRectangle(cornerRadius: MuesliTheme.cornerSmall, style: .continuous))
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Show \(filter.title.lowercased()) voice notes")
            }
        }
        .padding(3)
        .muesliGlassSurface(cornerRadius: MuesliTheme.cornerMedium, tint: MuesliTheme.accent)
    }
}

private struct DictationHistoryRow: View {
    let result: DictationResult
    let session: RecordingSession?
    var isRetranscribing = false
    var canRetranscribe = false
    var retranscribeModelName = ""
    let onOpen: (() -> Void)?
    let onPlay: (() -> Void)?
    var onRetranscribe: (() -> Void)? = nil
    let onCopy: () -> Void
    let onDelete: () -> Void
    @State private var isConfirmingDelete = false
    @State private var isConfirmingRetranscribe = false

    var body: some View {
        Group {
            if let onOpen {
                rowSurface
                    .contentShape(RoundedRectangle(cornerRadius: MuesliTheme.cornerMedium, style: .continuous))
                    .onTapGesture(perform: onOpen)
                    .accessibilityElement(children: .contain)
                    .accessibilityAddTraits(.isButton)
                    .accessibilityAction(named: "Open voice note", onOpen)
            } else {
                rowSurface
            }
        }
        .contextMenu {
            Button("Copy", systemImage: "doc.on.doc", action: onCopy)
            if onRetranscribe != nil {
                Button("Re-transcribe", systemImage: "waveform") {
                    isConfirmingRetranscribe = true
                }
                .disabled(!canRetranscribe || isRetranscribing)
            }
            if !isRetranscribing {
                Button("Delete", systemImage: "trash", role: .destructive) {
                    isConfirmingDelete = true
                }
            }
        }
        .confirmationDialog(
            "Re-transcribe with \(retranscribeModelName)?",
            isPresented: $isConfirmingRetranscribe,
            titleVisibility: .visible
        ) {
            Button("Re-transcribe") {
                onRetranscribe?()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Replaces the current transcript from the saved recording. The saved audio stays in place.")
        }
        .confirmationDialog(
            "Delete this voice note?",
            isPresented: $isConfirmingDelete,
            titleVisibility: .visible
        ) {
            Button("Delete Voice Note", role: .destructive, action: onDelete)
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This removes the voice note from local history.")
        }
    }

    private var rowSurface: some View {
        MuesliSwipeActionRow(
            leadingAction: .init(
                title: "Delete",
                systemImage: "trash",
                tint: MuesliTheme.destructive,
                perform: { isConfirmingDelete = true }
            ),
            trailingAction: .init(
                title: "Copy",
                systemImage: "doc.on.doc",
                tint: MuesliTheme.success,
                perform: onCopy
            )
        ) {
            MuesliSurface {
                HStack(spacing: 0) {
                    RoundedRectangle(cornerRadius: 2)
                        .fill(origin.accentColor)
                        .frame(width: 3)
                        .padding(.vertical, MuesliTheme.spacing12)

                    rowContent
                        .padding(.vertical, MuesliTheme.spacing16)
                        .padding(.leading, MuesliTheme.spacing12)
                        .padding(.trailing, MuesliTheme.spacing16)
                }
            }
        }
    }

    private var rowContent: some View {
        VStack(alignment: .leading, spacing: MuesliTheme.spacing12) {
            HStack(alignment: .top, spacing: MuesliTheme.spacing12) {
                VStack(alignment: .leading, spacing: MuesliTheme.spacing4) {
                    Text(result.createdAt, formatter: Self.dateFormatter)
                        .font(MuesliTheme.captionMedium())
                        .foregroundStyle(MuesliTheme.textSecondary)
                    Text(originDetail)
                        .font(MuesliTheme.caption())
                        .foregroundStyle(origin.accentColor.opacity(0.9))
                        .lineLimit(1)
                }

                Spacer(minLength: MuesliTheme.spacing8)

                if let onPlay {
                    Button(action: onPlay) {
                        Image(systemName: "play.circle.fill")
                            .font(.system(size: 22, weight: .semibold))
                            .foregroundStyle(MuesliTheme.accent)
                            .frame(width: 24, height: 24)
                            .padding(10)
                            .contentShape(Circle())
                            .padding(-10)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Play saved audio")
                    .accessibilityIdentifier("voiceNote.playAudio")
                }

                if session?.hasUserAuthoredNotes == true,
                   session?.startedAsNotepad != true {
                    VoiceNoteAttributeIcon(
                        systemImage: "note.text",
                        accessibilityLabel: "Has manual notes",
                        identifier: "voiceNote.badge.notes",
                        tint: MuesliTheme.textSecondary
                    )
                }

                if session?.isLongForm == true {
                    VoiceNoteAttributeIcon(
                        systemImage: session?.startedAsNotepad == true ? "book.closed" : "clock",
                        accessibilityLabel: session?.startedAsNotepad == true ? "Notepad" : "Long voice note",
                        identifier: "voiceNote.badge.longForm",
                        tint: MuesliTheme.accent
                    )
                }

                DictationOriginChip(origin: origin)
            }

            if isRetranscribing {
                HStack(spacing: MuesliTheme.spacing8) {
                    ProgressView()
                        .controlSize(.mini)
                        .tint(MuesliTheme.accent)
                    Text("Re-transcribing…")
                        .font(MuesliTheme.captionMedium())
                        .foregroundStyle(MuesliTheme.textSecondary)
                }
            }

            ExpandableTranscriptPreview(text: result.text, resultID: result.id)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var origin: SyncOrigin {
        result.syncOrigin
    }

    private var originDetail: String {
        if origin == .thisAppleWatch, (result.isWatchRemoteIPhone || session?.isWatchRemoteIPhone == true) {
            return "Apple Watch · \(DeviceKind.name) mic"
        }
        return origin.detail
    }

    private static let dateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .short
        return formatter
    }()
}

private struct VoiceNoteAttributeIcon: View {
    let systemImage: String
    let accessibilityLabel: String
    let identifier: String
    let tint: Color

    var body: some View {
        Image(systemName: systemImage)
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(tint)
            .frame(width: 24, height: 24)
            .background(tint.opacity(0.10))
            .clipShape(Circle())
            .overlay(Circle().strokeBorder(tint.opacity(0.18), lineWidth: 0.7))
            .accessibilityLabel(accessibilityLabel)
            .accessibilityIdentifier(identifier)
    }
}

private struct ExpandableTranscriptPreview: View {
    let text: String
    let resultID: UUID
    @Environment(\.sizeCategory) private var sizeCategory
    @State private var isExpanded = false
    @State private var availableWidth: CGFloat = 0
    @State private var isTruncated = false

    var body: some View {
        VStack(alignment: .leading, spacing: MuesliTheme.spacing4) {
            transcript(lineLimit: isExpanded ? nil : 4)
                .background {
                    GeometryReader { proxy in
                        Color.clear
                            .onAppear {
                                updateOverflow(for: proxy.size.width)
                            }
                            .onChange(of: proxy.size.width) { _, width in
                                updateOverflow(for: width)
                            }
                    }
                }
                .textSelection(.enabled)

            if isTruncated {
                Button(isExpanded ? "Show less" : "Read more") {
                    withAnimation(.snappy(duration: 0.22)) {
                        isExpanded.toggle()
                    }
                }
                .font(MuesliTheme.captionMedium())
                .foregroundStyle(MuesliTheme.accent)
                .buttonStyle(.plain)
                .accessibilityIdentifier("dictation.readMore.\(resultID.uuidString)")
            }
        }
        .onChange(of: text) { _, _ in
            updateOverflow(for: availableWidth)
        }
        .onChange(of: sizeCategory) { _, _ in
            updateOverflow(for: availableWidth)
        }
    }

    private func transcript(lineLimit: Int?) -> some View {
        Text(text)
            .font(MuesliTheme.transcript())
            .foregroundStyle(MuesliTheme.textPrimary)
            .lineSpacing(2)
            .lineLimit(lineLimit)
            .frame(maxWidth: .infinity, alignment: .leading)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func updateOverflow(for width: CGFloat) {
        guard width > 0 else { return }
        if abs(availableWidth - width) > 0.5 {
            availableWidth = width
        }
        let overflow = TranscriptOverflowDetector.isTruncated(
            text,
            width: width,
            lineLimit: 4,
            sizeCategory: sizeCategory
        )
        if isTruncated != overflow {
            isTruncated = overflow
        }
    }
}

@MainActor
enum TranscriptOverflowDetector {
    private static let sampleCharacterLimit = 2_048

    static func isTruncated(
        _ text: String,
        width: CGFloat,
        lineLimit: Int,
        sizeCategory: ContentSizeCategory
    ) -> Bool {
        guard !text.isEmpty, width > 0, lineLimit > 0 else { return false }

        let traits = UITraitCollection(preferredContentSizeCategory: sizeCategory.uiKitCategory)
        let font = MuesliTheme.transcriptUIFont(compatibleWith: traits)
        let sampleEnd = text.index(
            text.startIndex,
            offsetBy: sampleCharacterLimit,
            limitedBy: text.endIndex
        ) ?? text.endIndex
        let omittedRemainder = sampleEnd < text.endIndex
        let attributedText = NSAttributedString(
            string: String(text[..<sampleEnd]),
            attributes: [.font: font]
        )
        let typesetter = CTTypesetterCreateWithAttributedString(attributedText)
        var location = 0

        for _ in 0..<lineLimit {
            guard location < attributedText.length else { return false }
            let lineLength = CTTypesetterSuggestLineBreak(typesetter, location, width)
            guard lineLength > 0 else { return true }
            location += lineLength
        }

        return location < attributedText.length || omittedRemainder
    }
}

private extension ContentSizeCategory {
    var uiKitCategory: UIContentSizeCategory {
        switch self {
        case .extraSmall: .extraSmall
        case .small: .small
        case .medium: .medium
        case .large: .large
        case .extraLarge: .extraLarge
        case .extraExtraLarge: .extraExtraLarge
        case .extraExtraExtraLarge: .extraExtraExtraLarge
        case .accessibilityMedium: .accessibilityMedium
        case .accessibilityLarge: .accessibilityLarge
        case .accessibilityExtraLarge: .accessibilityExtraLarge
        case .accessibilityExtraExtraLarge: .accessibilityExtraExtraLarge
        case .accessibilityExtraExtraExtraLarge: .accessibilityExtraExtraExtraLarge
        @unknown default: .large
        }
    }
}

struct DictationAudioDetailView: View {
    let text: String
    let createdAt: Date
    let session: RecordingSession
    let audioURL: URL
    var additionalText: [String] = []
    var canDeleteAudio = true
    let isRecording: Bool
    var isRetranscribing = false
    var canRetranscribe = false
    var modelName = ""
    var retranscribeError: String? = nil
    let onCopy: () -> Void
    var onRetranscribe: (() -> Void)? = nil
    var onDismissRetranscribeError: (() -> Void)? = nil
    let onDeleteAudio: () -> Bool

    @Environment(\.dismiss) private var dismiss
    @State private var filesExportStatus: String?
    @State private var isFilesExporterPresented = false
    @State private var isDeleteAudioConfirmationPresented = false
    @State private var isRetranscribeConfirmationPresented = false
    @State private var audioDocument: AudioFileDocument?

    private var uniqueAdditionalText: [String] {
        var seen: Set<String> = [text]
        return additionalText.filter { !$0.isEmpty && seen.insert($0).inserted }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: MuesliTheme.spacing20) {
                VStack(alignment: .leading, spacing: MuesliTheme.spacing4) {
                    Text(session.title ?? session.kind.title)
                        .font(MuesliTheme.title1())
                        .foregroundStyle(MuesliTheme.textPrimary)

                    Text(createdAt, formatter: Self.dateFormatter)
                        .font(MuesliTheme.callout())
                        .foregroundStyle(MuesliTheme.textSecondary)
                }

                if isRetranscribing {
                    MuesliSurface(cornerRadius: MuesliTheme.cornerMedium) {
                        HStack(spacing: MuesliTheme.spacing12) {
                            ProgressView()
                                .controlSize(.small)
                                .tint(MuesliTheme.accent)
                            Text(modelName.isEmpty ? "Re-transcribing…" : "Re-transcribing with \(modelName)…")
                                .font(MuesliTheme.captionMedium())
                                .foregroundStyle(MuesliTheme.textPrimary)
                            Spacer()
                        }
                        .padding(MuesliTheme.spacing12)
                    }
                }

                if let retranscribeError {
                    MuesliSurface(cornerRadius: MuesliTheme.cornerMedium) {
                        HStack(alignment: .top, spacing: MuesliTheme.spacing12) {
                            Image(systemName: "exclamationmark.triangle")
                                .font(.system(size: 14, weight: .semibold))
                                .foregroundStyle(MuesliTheme.destructive)
                                .padding(.top, 2)
                            Text(retranscribeError)
                                .font(MuesliTheme.caption())
                                .foregroundStyle(MuesliTheme.textPrimary)
                                .fixedSize(horizontal: false, vertical: true)
                            Spacer()
                            if let onDismissRetranscribeError {
                                Button(action: onDismissRetranscribeError) {
                                    Image(systemName: "xmark")
                                        .font(.system(size: 12, weight: .semibold))
                                        .foregroundStyle(MuesliTheme.textTertiary)
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel("Dismiss error")
                            }
                        }
                        .padding(MuesliTheme.spacing12)
                    }
                }

                MuesliSurface(cornerRadius: MuesliTheme.cornerLarge) {
                    VStack(alignment: .leading, spacing: MuesliTheme.spacing16) {
                        HStack(alignment: .firstTextBaseline) {
                            Text("Recording")
                                .font(MuesliTheme.title3())
                                .foregroundStyle(MuesliTheme.textPrimary)

                            Spacer()

                            if let duration = session.duration {
                                Text(formatTime(duration))
                                    .font(MuesliTheme.captionMedium())
                                    .monospacedDigit()
                                    .foregroundStyle(MuesliTheme.textTertiary)
                            }
                        }

                        SavedAudioPlayerView(audioURL: audioURL, isRecording: isRecording)

                        HStack(spacing: MuesliTheme.spacing12) {
                            ShareLink(item: audioURL) {
                                Label("Share", systemImage: "square.and.arrow.up")
                                    .font(MuesliTheme.captionMedium())
                            }
                            .foregroundStyle(MuesliTheme.accent)

                            Button(action: saveAudioToFiles) {
                                Label("Save to Files", systemImage: "folder")
                                    .font(MuesliTheme.captionMedium())
                            }
                            .buttonStyle(.plain)
                            .foregroundStyle(MuesliTheme.accent)

                            Spacer()

                            Button(role: .destructive) {
                                isDeleteAudioConfirmationPresented = true
                            } label: {
                                Label("Delete Audio", systemImage: "trash")
                                    .font(MuesliTheme.captionMedium())
                            }
                            .buttonStyle(.plain)
                            .disabled(!canDeleteAudio || isRetranscribing)
                        }

                        if onRetranscribe != nil {
                            Button {
                                isRetranscribeConfirmationPresented = true
                            } label: {
                                Label("Re-transcribe", systemImage: "waveform")
                                    .font(MuesliTheme.headline())
                                    .frame(maxWidth: .infinity)
                                    .frame(height: 42)
                                    .foregroundStyle(MuesliTheme.accent)
                                    .muesliGlassButton(cornerRadius: MuesliTheme.cornerMedium, tint: MuesliTheme.accent)
                            }
                            .buttonStyle(MuesliPressableButtonStyle())
                            .disabled(!canRetranscribe || isRetranscribing)
                            .accessibilityIdentifier("voiceNoteDetail.retranscribeButton")
                        }

                        VStack(alignment: .leading, spacing: MuesliTheme.spacing4) {
                            if let fileName = session.audioFileName {
                                Label(fileName, systemImage: DeviceKind.symbol)
                                    .font(MuesliTheme.caption())
                                    .foregroundStyle(MuesliTheme.textTertiary)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                            }

                            if let filesExportStatus {
                                Text(filesExportStatus)
                                    .font(MuesliTheme.caption())
                                    .foregroundStyle(MuesliTheme.textTertiary)
                            }
                        }
                    }
                    .padding(MuesliTheme.spacing16)
                }

                MuesliSurface(cornerRadius: MuesliTheme.cornerLarge) {
                    VStack(alignment: .leading, spacing: MuesliTheme.spacing12) {
                        HStack {
                            Text("Transcript")
                                .font(MuesliTheme.title3())
                                .foregroundStyle(MuesliTheme.textPrimary)
                            Spacer()
                            Button(action: onCopy) {
                                Label("Copy", systemImage: "doc.on.doc")
                                    .font(MuesliTheme.captionMedium())
                            }
                            .buttonStyle(.plain)
                            .foregroundStyle(MuesliTheme.accent)
                        }

                        Text(text.isEmpty ? "No speech detected." : text)
                            .font(MuesliTheme.body())
                            .foregroundStyle(text.isEmpty ? MuesliTheme.textTertiary : MuesliTheme.textPrimary)
                            .textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                        ForEach(uniqueAdditionalText, id: \.self) { text in
                            Text(text)
                                .font(MuesliTheme.body())
                                .textSelection(.enabled)
                        }
                    }
                    .padding(MuesliTheme.spacing16)
                }
            }
            .padding(.horizontal, MuesliTheme.spacing20)
            .padding(.top, MuesliTheme.spacing24)
            .padding(.bottom, MuesliTheme.spacing24)
        }
        .background(MuesliTheme.backgroundBase)
        .navigationTitle("Voice Note")
        .navigationBarTitleDisplayMode(.inline)
        .confirmationDialog(
            modelName.isEmpty ? "Re-transcribe saved recording?" : "Re-transcribe with \(modelName)?",
            isPresented: $isRetranscribeConfirmationPresented,
            titleVisibility: .visible
        ) {
            Button("Re-transcribe") {
                onRetranscribe?()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Replaces the current transcript from the saved recording. The saved audio stays in place.")
        }
        .alert(
            "Delete saved audio?",
            isPresented: $isDeleteAudioConfirmationPresented,
        ) {
            Button("Delete Audio Only", role: .destructive) {
                if onDeleteAudio() {
                    dismiss()
                } else {
                    filesExportStatus = "Audio delete failed"
                }
            }
            .disabled(!canDeleteAudio || isRetranscribing)
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This removes only the local audio recording. The transcript and voice note stay in history.")
        }
        .fileExporter(
            isPresented: $isFilesExporterPresented,
            document: audioDocument,
            contentType: audioDocument?.contentType ?? AudioFileDocument.contentType(for: audioURL),
            defaultFilename: audioURL.lastPathComponent
        ) { result in
            switch result {
            case .success:
                filesExportStatus = "Saved with Files"
            case .failure:
                filesExportStatus = "Files export failed"
            }
        }
    }

    private func formatTime(_ time: TimeInterval) -> String {
        guard time.isFinite, time > 0 else { return "0:00" }
        let totalSeconds = Int(time.rounded())
        let minutes = totalSeconds / 60
        let seconds = totalSeconds % 60
        return String(format: "%d:%02d", minutes, seconds)
    }

    private func saveAudioToFiles() {
        do {
            audioDocument = try AudioFileDocument(url: audioURL)
            isFilesExporterPresented = true
        } catch {
            filesExportStatus = "Files export failed"
        }
    }

    private static let dateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .short
        return formatter
    }()
}

private struct DictationAudioMissingView: View {
    var body: some View {
        VStack(spacing: MuesliTheme.spacing12) {
            Image(systemName: "waveform.slash")
                .font(.system(size: 28, weight: .semibold))
                .foregroundStyle(MuesliTheme.textTertiary)
            Text("Recording unavailable")
                .font(MuesliTheme.title3())
                .foregroundStyle(MuesliTheme.textPrimary)
            Text("This voice note either was not saved with audio or its local audio file has been removed.")
                .font(MuesliTheme.body())
                .foregroundStyle(MuesliTheme.textSecondary)
                .multilineTextAlignment(.center)
        }
        .padding(MuesliTheme.spacing24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(MuesliTheme.backgroundBase)
    }
}

struct AudioFileDocument: FileDocument {
    static var readableContentTypes: [UTType] { [.mpeg4Audio, .wav, .audio] }

    let contentType: UTType
    private var data: Data

    static func contentType(for url: URL) -> UTType {
        switch url.pathExtension.lowercased() {
        case "m4a":
            .mpeg4Audio
        case "wav":
            .wav
        default:
            UTType(filenameExtension: url.pathExtension) ?? .audio
        }
    }

    init(url: URL) throws {
        data = try Data(contentsOf: url)
        contentType = Self.contentType(for: url)
    }

    init(configuration: ReadConfiguration) throws {
        data = configuration.file.regularFileContents ?? Data()
        contentType = configuration.contentType
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: data)
    }
}

private struct DictationOriginChip: View {
    let origin: SyncOrigin

    var body: some View {
        Label {
            Text(origin.title)
                .lineLimit(1)
        } icon: {
            Image(systemName: origin.systemImage)
                .font(.system(size: 9, weight: .semibold))
        }
        .font(.system(size: 10, weight: .semibold))
        .foregroundStyle(origin.accentColor)
        .padding(.horizontal, 7)
        .padding(.vertical, 4)
        .background(origin.accentColor.opacity(0.13))
        .clipShape(Capsule())
        .overlay(
            Capsule()
                .strokeBorder(origin.accentColor.opacity(0.28), lineWidth: 1)
        )
        .accessibilityLabel(origin.title)
    }
}
