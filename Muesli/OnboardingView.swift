import AVFoundation
import Combine
import SwiftUI
import UIKit

struct OnboardingView: View {
    private enum BridgeState {
        case notConfigured
        case checkingICloud
        case readyToEnable
        case syncing
        case active
        case needsICloud
        case error
    }

    @Environment(\.scenePhase) private var scenePhase
    @Bindable var coordinator: DictationCoordinator
    /// Steps slide in from the trailing edge going forward, leading going back.
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isMovingForward = true
    @State private var currentStep: OnboardingStep = OnboardingStep(
        rawValue: UserDefaults.standard.integer(forKey: OnboardingPreferenceKeys.currentStep)
    ) ?? .profile
    @State private var nameDraft = ""
    @State private var useCaseDraft: OnboardingUseCase = .keyboardDictation
    @State private var microphoneAuthorizationStatus = AVCaptureDevice.authorizationStatus(for: .audio)
    @State private var keyboardEnabledConfirmed = UserDefaults.standard.bool(forKey: OnboardingPreferenceKeys.keyboardEnabledConfirmed)
    @State private var fullAccessConfirmed = UserDefaults.standard.bool(forKey: OnboardingPreferenceKeys.fullAccessConfirmed)
    @State private var meetingSummariesEnabled = UserDefaults.standard.object(
        forKey: MuesliPreferences.meetingSummariesEnabledKey
    ) == nil ? true : UserDefaults.standard.bool(forKey: MuesliPreferences.meetingSummariesEnabledKey)
    @State private var summaryBackend = MuesliPreferences.meetingSummaryBackend
    @State private var chatGPTSignedIn = ChatGPTAuthManager.shared.isAuthenticated
    @State private var summaryStatusText: String?
    @State private var isChatGPTSignInPresented = false
    @AppStorage(MuesliPreferences.iCloudSyncEnabledKey) private var iCloudSyncEnabled = false
    @State private var appleSyncSnapshot = AppleSyncAccountSnapshot.checking
    @State private var appleSyncStatusText: String?
    @State private var pinnedSyncSetupStatusText: String?
    @State private var activeSyncSetupSource: String?
    @State private var activeSyncSetupPromptID: UUID?
    @State private var bridgePromptSeenTokens: Set<String> = []
    @State private var isSyncQRCodeScannerPresented = false

    private var orderedSteps: [OnboardingStep] {
        OnboardingStep.orderedSteps(for: useCaseDraft)
    }

    private var stepTransition: AnyTransition {
        if reduceMotion { return .opacity }
        return .asymmetric(
            insertion: .move(edge: isMovingForward ? .trailing : .leading).combined(with: .opacity),
            removal: .opacity
        )
    }

    private var stepAnimation: Animation {
        reduceMotion ? .easeInOut(duration: 0.2) : .spring(response: 0.45, dampingFraction: 0.86)
    }

    private var currentSyncSetupSource: String {
        activeSyncSetupSource ?? "onboarding"
    }

    var body: some View {
        VStack(spacing: 0) {
            progressHeader

            ScrollView {
                VStack(alignment: .leading, spacing: MuesliTheme.spacing24) {
                    switch currentStep {
                    case .profile:
                        profileStep
                    case .permissions:
                        permissionsStep
                    case .sync:
                        privateSyncStep
                    case .model:
                        modelStep
                    case .test:
                        testStep
                    case .summary:
                        meetingSummaryStep
                    }
                }
                .id(currentStep)
                .transition(stepTransition)
                .padding(.horizontal, MuesliTheme.spacing20)
                .padding(.top, MuesliTheme.spacing24)
                .padding(.bottom, MuesliTheme.spacing32 + 64)
            }
            // The footer floats over the step so content scrolls beneath its glass.
            .overlay(alignment: .bottom) {
                footer
            }
        }
        .background(MuesliTheme.backgroundBase)
        .tint(MuesliTheme.accent)
        .onAppear {
            nameDraft = coordinator.userName
            useCaseDraft = coordinator.selectedUseCase
            refreshPermissionStatus()
            refreshSummaryStatus()
            AppTelemetry.signal("onboarding_viewed")
            AppTelemetry.signal("onboarding_step_viewed", parameters: ["step": currentStep.telemetryName])
            if currentStep == .model {
                coordinator.prepareModelForOnboarding()
            }
            routeToSyncStepIfRequested()
            if currentStep == .sync {
                markBridgePromptSeen(source: currentSyncSetupSource, requestID: activeSyncSetupPromptID)
                refreshAppleSyncStatus()
            }
        }
        .onChange(of: currentStep) { _, step in
            UserDefaults.standard.set(step.rawValue, forKey: OnboardingPreferenceKeys.currentStep)
            AppTelemetry.signal("onboarding_step_viewed", parameters: ["step": step.telemetryName])
            if step == .sync {
                markBridgePromptSeen(source: currentSyncSetupSource, requestID: activeSyncSetupPromptID)
                refreshAppleSyncStatus()
            }
            if step == .model {
                coordinator.prepareModelForOnboarding()
            }
            if step == .summary {
                refreshSummaryStatus()
            }
            if step == .permissions {
                refreshPermissionStatus()
            }
        }
        .onChange(of: keyboardEnabledConfirmed) { _, confirmed in
            UserDefaults.standard.set(confirmed, forKey: OnboardingPreferenceKeys.keyboardEnabledConfirmed)
        }
        .onChange(of: fullAccessConfirmed) { _, confirmed in
            UserDefaults.standard.set(confirmed, forKey: OnboardingPreferenceKeys.fullAccessConfirmed)
        }
        .onChange(of: useCaseDraft) { _, useCase in
            if !OnboardingStep.orderedSteps(for: useCase).contains(currentStep) {
                currentStep = OnboardingStep.orderedSteps(for: useCase).first ?? .profile
            }
        }
        .onChange(of: iCloudSyncEnabled) { _, enabled in
            pinnedSyncSetupStatusText = nil
            AppTelemetry.signal(
                "onboarding_icloud_sync_toggled",
                parameters: ["enabled": enabled ? "true" : "false", "source": currentSyncSetupSource]
            )
            appleSyncStatusText = enabled
                ? "Syncing through your private iCloud account. Audio stays local."
                : "Sync is off. Voice notes and meetings stay local on this \(DeviceKind.name)."
            refreshAppleSyncStatus()
        }
        .onChange(of: coordinator.syncSetupRequestID) { _, _ in
            routeToSyncStepIfRequested()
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
                    enablePrivateICloudBridge()
                }
            )
        }
        .onChange(of: scenePhase) { _, phase in
            guard phase == .active else { return }
            refreshPermissionStatus()
        }
    }

    private var progressHeader: some View {
        VStack(alignment: .leading, spacing: MuesliTheme.spacing12) {
            HStack(spacing: MuesliTheme.spacing12) {
                Image("MuesliAppIcon")
                    .resizable()
                    .scaledToFit()
                    .frame(width: 42, height: 42)

                VStack(alignment: .leading, spacing: MuesliTheme.spacing4) {
                    Text("Set up muesli")
                        .font(MuesliTheme.title2())
                        .foregroundStyle(MuesliTheme.textPrimary)
                    Text(currentStep.subtitle)
                        .font(MuesliTheme.callout())
                        .foregroundStyle(MuesliTheme.textSecondary)
                }

                Spacer(minLength: MuesliTheme.spacing12)

                if shouldShowCompactModelPreparation {
                    CompactModelPreparationIndicator(state: coordinator.modelPreparation)
                }
            }

            HStack(spacing: MuesliTheme.spacing8) {
                ForEach(orderedSteps, id: \.self) { step in
                    Capsule()
                        .fill(
                            step.position(in: orderedSteps) <= currentStep.position(in: orderedSteps)
                                ? MuesliTheme.accent
                                : MuesliTheme.surfacePrimary
                        )
                        .frame(height: 4)
                }
            }
            .animation(.snappy(duration: 0.3), value: currentStep)
        }
        .padding(.horizontal, MuesliTheme.spacing20)
        .padding(.top, MuesliTheme.spacing20)
        .padding(.bottom, MuesliTheme.spacing12)
        .background(MuesliTheme.backgroundBase)
    }

    private var profileStep: some View {
        VStack(alignment: .leading, spacing: MuesliTheme.spacing20) {
            VStack(alignment: .leading, spacing: MuesliTheme.spacing8) {
                Text("Welcome")
                    .font(MuesliTheme.title1())
                    .foregroundStyle(MuesliTheme.textPrimary)
                Text("A few details help Muesli choose the right first-run setup.")
                    .font(MuesliTheme.body())
                    .foregroundStyle(MuesliTheme.textSecondary)
            }

            VStack(alignment: .leading, spacing: MuesliTheme.spacing8) {
                Text("Your name")
                    .font(MuesliTheme.captionMedium())
                    .foregroundStyle(MuesliTheme.textTertiary)
                TextField("Enter your name", text: $nameDraft)
                    .textInputAutocapitalization(.words)
                    .submitLabel(.next)
                    .padding(.horizontal, MuesliTheme.spacing12)
                    .frame(height: 46)
                    .background(MuesliTheme.backgroundRaised)
                    .clipShape(RoundedRectangle(cornerRadius: MuesliTheme.cornerSmall))
                    .overlay(
                        RoundedRectangle(cornerRadius: MuesliTheme.cornerSmall)
                            .strokeBorder(MuesliTheme.surfaceBorder, lineWidth: 1)
                    )
            }

            VStack(alignment: .leading, spacing: MuesliTheme.spacing12) {
                Text("What will you use Muesli for?")
                    .font(MuesliTheme.captionMedium())
                    .foregroundStyle(MuesliTheme.textTertiary)

                LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: MuesliTheme.spacing12) {
                    ForEach(OnboardingUseCase.allCases, id: \.self) { useCase in
                        useCaseCard(useCase)
                    }
                }
            }
        }
    }

    private func useCaseCard(_ useCase: OnboardingUseCase) -> some View {
        let selected = useCaseDraft == useCase
        return Button {
            useCaseDraft = useCase
        } label: {
            VStack(alignment: .leading, spacing: MuesliTheme.spacing8) {
                Image(systemName: useCase.icon)
                    .font(.system(size: 20, weight: .semibold))
                    .foregroundStyle(selected ? MuesliTheme.accent : MuesliTheme.textSecondary)
                Text(useCase.title)
                    .font(MuesliTheme.headline())
                    .foregroundStyle(MuesliTheme.textPrimary)
                Text(useCase.subtitle)
                    .font(MuesliTheme.caption())
                    .foregroundStyle(MuesliTheme.textTertiary)
                    .lineLimit(2)
            }
            .frame(maxWidth: .infinity, minHeight: 104, alignment: .topLeading)
            .padding(MuesliTheme.spacing12)
            .background(selected ? MuesliTheme.accent.opacity(0.10) : Color.clear)
            .muesliGlassSurface(
                cornerRadius: MuesliTheme.cornerMedium,
                tint: selected ? MuesliTheme.accent : nil,
                isInteractive: true
            )
            .overlay(
                RoundedRectangle(cornerRadius: MuesliTheme.cornerMedium, style: .continuous)
                    .strokeBorder(selected ? MuesliTheme.accent : MuesliTheme.surfaceBorder, lineWidth: selected ? 1.5 : 1)
            )
        }
        .buttonStyle(.plain)
    }

    private var permissionsStep: some View {
        VStack(alignment: .leading, spacing: MuesliTheme.spacing20) {
            VStack(alignment: .leading, spacing: MuesliTheme.spacing8) {
                Text("Permissions")
                    .font(MuesliTheme.title1())
                    .foregroundStyle(MuesliTheme.textPrimary)
                Text("Muesli needs microphone access. Keyboard setup is required only if you want voice notes from text fields.")
                    .font(MuesliTheme.body())
                    .foregroundStyle(MuesliTheme.textSecondary)
            }

            permissionRow(
                icon: "mic.fill",
                title: "Microphone",
                detail: microphonePermissionDetail,
                isComplete: microphoneGranted,
                buttonTitle: microphonePermissionButtonTitle
            ) {
                if microphonePermissionNeedsSettings {
                    openAppSettings()
                } else {
                    requestMicrophonePermission()
                }
            }

            if useCaseDraft.needsKeyboardSetup {
                KeyboardSetupVerificationView(
                    keyboardVerified: $keyboardEnabledConfirmed,
                    fullAccessVerified: $fullAccessConfirmed,
                    guidePlaybackAllowed: !coordinator.isRecording
                        && !coordinator.hasMeetingRecordingInProgress
                        && !coordinator.isKeyboardMicOn
                )
            }
        }
    }

    private func permissionRow(
        icon: String,
        title: String,
        detail: String,
        isComplete: Bool,
        buttonTitle: String,
        action: @escaping () -> Void
    ) -> some View {
        MuesliSurface {
            HStack(spacing: MuesliTheme.spacing12) {
                Image(systemName: isComplete ? "checkmark.circle.fill" : icon)
                    .font(.system(size: 20, weight: .semibold))
                    .foregroundStyle(isComplete ? MuesliTheme.success : MuesliTheme.accent)
                    .frame(width: 28)

                VStack(alignment: .leading, spacing: MuesliTheme.spacing4) {
                    Text(title)
                        .font(MuesliTheme.headline())
                        .foregroundStyle(MuesliTheme.textPrimary)
                    Text(detail)
                        .font(MuesliTheme.caption())
                        .foregroundStyle(MuesliTheme.textTertiary)
                        .lineLimit(3)
                        .fixedSize(horizontal: false, vertical: true)
                }

                Spacer()

                Button(action: action) {
                        Text(buttonTitle)
                            .font(MuesliTheme.captionMedium())
                            .foregroundStyle(isComplete ? MuesliTheme.success : .white)
                            .padding(.horizontal, MuesliTheme.spacing12)
                            .frame(minHeight: 44)
                            .modifier(PermissionButtonSurface(isComplete: isComplete))
                        .padding(.vertical, 5)
                        .contentShape(Capsule())
                }
                .buttonStyle(MuesliPressableButtonStyle())
                .animation(.spring(response: 0.35, dampingFraction: 0.7), value: isComplete)
                .disabled(isComplete)
            }
            .padding(MuesliTheme.spacing16)
        }
    }

    private var privateSyncStep: some View {
        VStack(alignment: .leading, spacing: MuesliTheme.spacing20) {
            VStack(alignment: .leading, spacing: MuesliTheme.spacing8) {
                Text("Sync with your Mac")
                    .font(MuesliTheme.title1())
                    .foregroundStyle(MuesliTheme.textPrimary)
                Text("Your Muesli history follows you through private iCloud. Voice notes, meeting transcripts, notes, and summaries sync as text. Audio stays local.")
                    .font(MuesliTheme.body())
                    .foregroundStyle(MuesliTheme.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            MuesliSurface(cornerRadius: MuesliTheme.cornerLarge) {
                VStack(alignment: .leading, spacing: MuesliTheme.spacing16) {
                    VStack(alignment: .leading, spacing: MuesliTheme.spacing4) {
                        Text(iCloudSyncEnabled ? "Private iCloud sync is on" : "Continue with private iCloud sync")
                            .font(MuesliTheme.headline())
                            .foregroundStyle(MuesliTheme.textPrimary)
                        Text("Muesli uses the iCloud account already signed in on this \(DeviceKind.name). No extra account sign-in is required.")
                            .font(MuesliTheme.caption())
                            .foregroundStyle(MuesliTheme.textTertiary)
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    Divider().overlay(MuesliTheme.surfaceBorder)

                    syncStatusRow(
                        icon: "icloud",
                        title: "iCloud",
                        value: appleSyncSnapshot.iCloudStatusLabel,
                        isComplete: appleSyncSnapshot.isICloudAvailable
                    )

                    Button {
                        pinnedSyncSetupStatusText = nil
                        isSyncQRCodeScannerPresented = true
                        AppTelemetry.signal("bridge_qr_scan_started", parameters: ["platform": "ios", "source": "onboarding"])
                    } label: {
                        Label("Scan Mac QR", systemImage: "qrcode.viewfinder")
                            .font(MuesliTheme.headline())
                            .frame(maxWidth: .infinity)
                            .frame(height: 48)
                            .foregroundStyle(MuesliTheme.accent)
                            .muesliGlassButton(cornerRadius: MuesliTheme.cornerMedium, tint: MuesliTheme.accent)
                    }
                    .buttonStyle(MuesliPressableButtonStyle())

                    Button {
                        enablePrivateICloudBridge()
                    } label: {
                        Label(bridgeSyncButtonTitle, systemImage: bridgeSyncButtonIcon)
                            .font(MuesliTheme.headline())
                            .frame(maxWidth: .infinity)
                            .frame(height: 48)
                            .foregroundStyle(bridgeActionDisabled ? MuesliTheme.textTertiary : .white)
                            .muesliProminentGlass(
                                RoundedRectangle(cornerRadius: MuesliTheme.cornerMedium, style: .continuous),
                                tint: bridgeActionDisabled ? MuesliTheme.surfacePrimary : MuesliTheme.accent
                            )
                            .contentShape(RoundedRectangle(cornerRadius: MuesliTheme.cornerMedium, style: .continuous))
                    }
                    .buttonStyle(MuesliPressableButtonStyle())
                    .disabled(bridgeActionDisabled)

                    Text(appleSyncStatusText ?? appleSyncSnapshot.detail)
                        .font(MuesliTheme.caption())
                        .foregroundStyle(MuesliTheme.textTertiary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(MuesliTheme.spacing16)
            }

            Text("You can skip this now and enable iCloud Sync later in Settings.")
                .font(MuesliTheme.caption())
                .foregroundStyle(MuesliTheme.textTertiary)
        }
    }

    private var bridgeState: BridgeState {
        let status = coordinator.iCloudSyncStatusText?.lowercased() ?? ""
        if appleSyncSnapshot.iCloudStatusLabel == "Checking" {
            return .checkingICloud
        }
        if status.contains("syncing") {
            return .syncing
        }
        if status.contains("failed") {
            return .error
        }
        if !appleSyncSnapshot.isICloudAvailable {
            return .needsICloud
        }
        if iCloudSyncEnabled {
            return .active
        }
        return .readyToEnable
    }

    private var bridgeSyncButtonTitle: String {
        switch bridgeState {
        case .active:
            return "Private iCloud sync on"
        case .checkingICloud:
            return "Checking iCloud"
        case .syncing:
            return "Syncing"
        case .needsICloud:
            return "Sign in to iCloud on this \(DeviceKind.name)"
        case .error:
            return "Try again"
        case .notConfigured, .readyToEnable:
            return "Continue with private iCloud sync"
        }
    }

    private var bridgeSyncButtonIcon: String {
        switch bridgeState {
        case .active:
            return "checkmark.icloud"
        case .checkingICloud, .syncing, .error:
            return "arrow.triangle.2.circlepath"
        case .needsICloud:
            return "exclamationmark.icloud"
        case .notConfigured, .readyToEnable:
            return "icloud"
        }
    }

    private var bridgeActionDisabled: Bool {
        switch bridgeState {
        case .checkingICloud, .syncing, .active, .needsICloud:
            return true
        case .notConfigured, .readyToEnable, .error:
            return false
        }
    }

    private func syncStatusRow(icon: String, title: String, value: String, isComplete: Bool) -> some View {
        HStack(spacing: MuesliTheme.spacing12) {
            Image(systemName: icon)
                .font(.system(size: 18, weight: .semibold))
                .foregroundStyle(isComplete ? MuesliTheme.success : MuesliTheme.accent)
                .frame(width: 24)

            Text(title)
                .font(MuesliTheme.headline())
                .foregroundStyle(MuesliTheme.textPrimary)

            Spacer(minLength: MuesliTheme.spacing12)

            Text(value)
                .font(MuesliTheme.callout())
                .foregroundStyle(isComplete ? MuesliTheme.success : MuesliTheme.textTertiary)
                .multilineTextAlignment(.trailing)
        }
    }

    private var modelStep: some View {
        VStack(alignment: .leading, spacing: MuesliTheme.spacing20) {
            VStack(alignment: .leading, spacing: MuesliTheme.spacing8) {
                Text("Setting Up Your Model")
                    .font(MuesliTheme.title1())
                    .foregroundStyle(MuesliTheme.textPrimary)
                Text("\(coordinator.selectedTranscriptionModel.shortName) will download and get ready automatically for this \(DeviceKind.name).")
                    .font(MuesliTheme.body())
                    .foregroundStyle(MuesliTheme.textSecondary)
                Text("You can continue setup while this runs in the background. Muesli will keep preparing the model as long as the app stays open.")
                    .font(MuesliTheme.callout())
                    .foregroundStyle(MuesliTheme.textTertiary)
            }

            modelPicker
            modelPanel
        }
    }

    private var modelPicker: some View {
        MuesliSurface(cornerRadius: MuesliTheme.cornerLarge) {
            TranscriptionModelSelector(
                selection: $coordinator.selectedTranscriptionModel,
                downloadedModels: coordinator.downloadedTranscriptionModels,
                presentsModelList: true,
                preparation: coordinator.modelPreparation,
                onSelect: { model in
                    coordinator.selectTranscriptionModel(model)
                    coordinator.prepareModelForOnboarding()
                }
            )
            .padding(MuesliTheme.spacing16)
        }
    }

    private var modelPanel: some View {
        MuesliSurface(cornerRadius: MuesliTheme.cornerLarge) {
            VStack(alignment: .leading, spacing: MuesliTheme.spacing16) {
                HStack(alignment: .top, spacing: MuesliTheme.spacing12) {
                    modelStatusIcon

                    VStack(alignment: .leading, spacing: MuesliTheme.spacing4) {
                        Text(coordinator.selectedTranscriptionModel.shortName)
                            .font(MuesliTheme.title3())
                            .foregroundStyle(MuesliTheme.textPrimary)
                        Text(coordinator.modelPreparation.status)
                            .font(MuesliTheme.callout())
                            .foregroundStyle(MuesliTheme.textSecondary)
                        Text(coordinator.modelPreparation.detail)
                            .font(MuesliTheme.caption())
                            .foregroundStyle(MuesliTheme.textTertiary)
                    }

                    Spacer()
                }

                modelBackgroundHint

                if coordinator.modelPreparation.phase == .failed {
                    Button {
                        coordinator.prepareModelForOnboarding()
                    } label: {
                        Label(modelActionTitle, systemImage: modelActionIcon)
                            .font(MuesliTheme.headline())
                            .frame(maxWidth: .infinity)
                            .frame(height: 48)
                            .foregroundStyle(.white)
                            .background(modelButtonColor)
                            .clipShape(RoundedRectangle(cornerRadius: MuesliTheme.cornerSmall))
                            .contentShape(RoundedRectangle(cornerRadius: MuesliTheme.cornerSmall))
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(MuesliTheme.spacing16)
        }
        .onAppear {
            coordinator.prepareModelForOnboarding()
        }
    }

    @ViewBuilder
    private var modelStatusIcon: some View {
        ZStack {
            RoundedRectangle(cornerRadius: MuesliTheme.cornerSmall)
                .fill(modelButtonColor.opacity(0.14))
                .frame(width: 46, height: 46)

            if coordinator.modelPreparation.isPreparing {
                ProgressView()
                    .controlSize(.regular)
            } else {
                Image(systemName: modelActionIcon)
                    .font(.system(size: 20, weight: .semibold))
                    .foregroundStyle(modelButtonColor)
            }
        }
    }

    @ViewBuilder
    private var modelProgress: some View {
        switch coordinator.modelPreparation.phase {
        case .idle:
            EmptyView()
        case .downloading:
            if let progress = coordinator.modelPreparation.progress {
                VStack(alignment: .leading, spacing: MuesliTheme.spacing8) {
                    ProgressView(value: progress, total: 1)
                    Text("\(Int((progress * 100).rounded()))% complete")
                        .font(MuesliTheme.caption())
                        .foregroundStyle(MuesliTheme.textTertiary)
                }
            }
        case .preparing:
            VStack(alignment: .leading, spacing: MuesliTheme.spacing8) {
                IndeterminatePreparationBar()
                    .frame(height: 7)
                RotatingPreparationHint(messages: [
                    "Compiling CoreML assets for this device.",
                    "First launch takes longer; later voice notes start faster.",
                    "Audio and transcripts stay on device."
                ])
            }
        case .ready:
            Label("Ready for voice notes", systemImage: "checkmark.circle.fill")
                .font(MuesliTheme.captionMedium())
                .foregroundStyle(MuesliTheme.success)
        case .failed:
            Label("Model setup needs another try", systemImage: "exclamationmark.triangle.fill")
                .font(MuesliTheme.captionMedium())
                .foregroundStyle(MuesliTheme.destructive)
        }
    }

    @ViewBuilder
    private var modelBackgroundHint: some View {
        switch coordinator.modelPreparation.phase {
        case .downloading, .preparing:
            Label("Model setup will continue after you leave this step.", systemImage: "arrow.down.circle")
                .font(MuesliTheme.captionMedium())
                .foregroundStyle(MuesliTheme.accent)
        case .ready:
            EmptyView()
        case .idle, .failed:
            Text("If your connection is slow, you can retry here or finish onboarding and prepare the model later from Settings.")
                .font(MuesliTheme.caption())
                .foregroundStyle(MuesliTheme.textTertiary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var testStep: some View {
        VStack(alignment: .leading, spacing: MuesliTheme.spacing20) {
            VStack(alignment: .leading, spacing: MuesliTheme.spacing8) {
                Text("Test Voice Note")
                    .font(MuesliTheme.title1())
                    .foregroundStyle(MuesliTheme.textPrimary)
                Text(coordinator.modelPreparation.isReady ? "Try saying: \"testing this one out\"" : "You can skip this test while the model finishes preparing in the background.")
                    .font(MuesliTheme.body())
                    .foregroundStyle(MuesliTheme.textSecondary)
            }

            MuesliSurface(cornerRadius: MuesliTheme.cornerLarge) {
                VStack(alignment: .leading, spacing: MuesliTheme.spacing16) {
                    if isOnboardingTestActive {
                        VStack(spacing: MuesliTheme.spacing8) {
                            MuesliInlineWaveformView(
                                mode: coordinator.isOnboardingTestRecording ? .level : .waiting,
                                color: onboardingTestColor,
                                level: coordinator.isOnboardingTestRecording ? coordinator.onboardingTestInputLevel : nil,
                                barCount: 32
                            )
                            .frame(maxWidth: .infinity)
                            .frame(height: 54)
                            .padding(.horizontal, MuesliTheme.spacing16)

                            Text(coordinator.isOnboardingTestRecording ? "Listening" : "Transcribing")
                                .font(MuesliTheme.captionMedium())
                                .foregroundStyle(MuesliTheme.textSecondary)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, MuesliTheme.spacing16)
                        .background(onboardingTestColor.opacity(0.08))
                        .clipShape(RoundedRectangle(cornerRadius: MuesliTheme.cornerSmall))
                    }

                    if coordinator.modelPreparation.isReady {
                        Text(coordinator.onboardingTestTranscript.isEmpty ? "Your transcription will appear here." : coordinator.onboardingTestTranscript)
                            .font(MuesliTheme.body())
                            .foregroundStyle(coordinator.onboardingTestTranscript.isEmpty ? MuesliTheme.textTertiary : MuesliTheme.textPrimary)
                            .frame(maxWidth: .infinity, minHeight: 96, alignment: .topLeading)
                    } else {
                        modelPreparationInlineStatus
                    }

                    if let error = coordinator.onboardingTestError {
                        Text(error)
                            .font(MuesliTheme.caption())
                            .foregroundStyle(MuesliTheme.destructive)
                    }

                    if coordinator.modelPreparation.isReady {
                        VStack(spacing: MuesliTheme.spacing8) {
                            Button {
                                if coordinator.isOnboardingTestRecording {
                                    coordinator.stopOnboardingTestDictation()
                                } else {
                                    coordinator.startOnboardingTestDictation()
                                }
                            } label: {
                                Label(
                                    onboardingTestButtonTitle,
                                    systemImage: onboardingTestButtonIcon
                                )
                                .font(MuesliTheme.headline())
                                .frame(maxWidth: .infinity)
                                .frame(height: 48)
                                .foregroundStyle(onboardingTestButtonTextColor)
                                .background(onboardingTestButtonBackground)
                                .overlay(onboardingTestButtonBorder)
                                .clipShape(RoundedRectangle(cornerRadius: MuesliTheme.cornerSmall))
                                .contentShape(RoundedRectangle(cornerRadius: MuesliTheme.cornerSmall))
                            }
                            .buttonStyle(.plain)
                            .disabled(coordinator.isOnboardingTestTranscribing)

                            if coordinator.isOnboardingTestRecording {
                                Button(role: .destructive) {
                                    coordinator.cancelOnboardingTestDictation()
                                } label: {
                                    Label("Discard Test", systemImage: "xmark")
                                        .font(MuesliTheme.captionMedium())
                                        .frame(maxWidth: .infinity)
                                        .frame(minHeight: 44)
                                        .foregroundStyle(MuesliTheme.destructive)
                                        .background(MuesliTheme.destructive.opacity(0.07))
                                        .overlay(
                                            RoundedRectangle(cornerRadius: MuesliTheme.cornerSmall)
                                                .strokeBorder(MuesliTheme.destructive.opacity(0.22), lineWidth: 1)
                                        )
                                        .clipShape(RoundedRectangle(cornerRadius: MuesliTheme.cornerSmall))
                                        .contentShape(RoundedRectangle(cornerRadius: MuesliTheme.cornerSmall))
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    } else if coordinator.modelPreparation.phase == .failed {
                        Button {
                            coordinator.prepareModelForOnboarding()
                        } label: {
                            Label("Retry Model Setup", systemImage: "arrow.clockwise")
                                .font(MuesliTheme.headline())
                                .frame(maxWidth: .infinity)
                                .frame(height: 48)
                                .foregroundStyle(.white)
                                .muesliProminentGlass(
                                    RoundedRectangle(cornerRadius: MuesliTheme.cornerMedium, style: .continuous),
                                    tint: MuesliTheme.accent
                                )
                                .contentShape(RoundedRectangle(cornerRadius: MuesliTheme.cornerMedium, style: .continuous))
                        }
                        .buttonStyle(MuesliPressableButtonStyle())
                    }
                }
                .padding(MuesliTheme.spacing16)
            }
        }
        .onAppear {
            if !coordinator.modelPreparation.isReady {
                coordinator.prepareModelForOnboarding()
            }
        }
    }

    private var modelPreparationInlineStatus: some View {
        VStack(alignment: .leading, spacing: MuesliTheme.spacing12) {
            HStack(alignment: .top, spacing: MuesliTheme.spacing12) {
                modelStatusIcon

                VStack(alignment: .leading, spacing: MuesliTheme.spacing4) {
                    Text(coordinator.modelPreparation.status)
                        .font(MuesliTheme.headline())
                        .foregroundStyle(MuesliTheme.textPrimary)
                    Text(coordinator.modelPreparation.detail)
                        .font(MuesliTheme.caption())
                        .foregroundStyle(MuesliTheme.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            Text("Finish onboarding now, or come back here when setup is ready to test voice notes.")
                .font(MuesliTheme.caption())
                .foregroundStyle(MuesliTheme.textTertiary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, minHeight: 96, alignment: .topLeading)
    }

    private var meetingSummaryStep: some View {
        VStack(alignment: .leading, spacing: MuesliTheme.spacing20) {
            VStack(alignment: .leading, spacing: MuesliTheme.spacing8) {
                Text("Meeting Summaries")
                    .font(MuesliTheme.title1())
                    .foregroundStyle(MuesliTheme.textPrimary)
                Text("Choose a provider for meeting summaries. Transcription stays on your \(DeviceKind.name); summaries send the transcript to your selected provider.")
                    .font(MuesliTheme.body())
                    .foregroundStyle(MuesliTheme.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            MuesliSurface(cornerRadius: MuesliTheme.cornerLarge) {
                VStack(alignment: .leading, spacing: MuesliTheme.spacing16) {
                    Toggle(isOn: $meetingSummariesEnabled) {
                        VStack(alignment: .leading, spacing: MuesliTheme.spacing4) {
                            Text("Generate Meeting Notes")
                                .font(MuesliTheme.headline())
                                .foregroundStyle(MuesliTheme.textPrimary)
                            Text("You can skip this and configure summaries later in Settings.")
                                .font(MuesliTheme.caption())
                                .foregroundStyle(MuesliTheme.textTertiary)
                        }
                    }
                    .tint(MuesliTheme.accent)

                    Divider().overlay(MuesliTheme.surfaceBorder)

                    Picker("Summary Provider", selection: $summaryBackend) {
                        ForEach(MeetingSummaryBackend.allCases) { backend in
                            Text(backend.label).tag(backend)
                        }
                    }
                    .pickerStyle(.menu)
                    .disabled(!meetingSummariesEnabled)

                    if summaryBackend == .chatGPT {
                        chatGPTSummarySetup
                    } else {
                        SummaryAPISettingsView(backend: summaryBackend)
                            .id(summaryBackend)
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
    }

    private var chatGPTSummarySetup: some View {
        VStack(alignment: .leading, spacing: MuesliTheme.spacing12) {
            HStack(spacing: MuesliTheme.spacing12) {
                Image(systemName: chatGPTSignedIn ? "checkmark.circle.fill" : "person.crop.circle")
                    .font(.system(size: 20, weight: .semibold))
                    .foregroundStyle(chatGPTSignedIn ? MuesliTheme.success : MuesliTheme.accent)

                VStack(alignment: .leading, spacing: MuesliTheme.spacing4) {
                    Text("ChatGPT")
                        .font(MuesliTheme.headline())
                        .foregroundStyle(MuesliTheme.textPrimary)
                    Text(chatGPTSignedIn ? "Signed in for meeting summaries" : "Use your ChatGPT subscription for summary generation")
                        .font(MuesliTheme.caption())
                        .foregroundStyle(MuesliTheme.textSecondary)
                }

                Spacer()
            }

            Button(action: toggleChatGPTSignIn) {
                HStack(spacing: MuesliTheme.spacing8) {
                    if isChatGPTSignInPresented {
                        ProgressView()
                            .tint(.white)
                    } else {
                        Image(systemName: chatGPTSignedIn ? "checkmark.circle.fill" : "person.crop.circle.badge.plus")
                    }
                    Text(chatGPTSignedIn ? "Signed in · Sign Out" : "Sign In with ChatGPT")
                }
                .font(MuesliTheme.headline())
                .frame(maxWidth: .infinity)
                .frame(height: 48)
                .foregroundStyle(.white)
                .muesliProminentGlass(
                    RoundedRectangle(cornerRadius: MuesliTheme.cornerMedium, style: .continuous),
                    tint: chatGPTSignedIn ? MuesliTheme.success : MuesliTheme.accent
                )
                .contentShape(RoundedRectangle(cornerRadius: MuesliTheme.cornerMedium, style: .continuous))
            }
            .buttonStyle(MuesliPressableButtonStyle())
            .disabled(!meetingSummariesEnabled || isChatGPTSignInPresented)

            SettingsModelPickerRow(
                icon: "cpu",
                title: "ChatGPT Model",
                selection: Binding(
                    get: { MuesliPreferences.chatGPTModel },
                    set: { UserDefaults.standard.set($0, forKey: MuesliPreferences.chatGPTModelKey) }
                ),
                presets: SummaryModelPreset.chatGPTModels,
                preserveCustomValue: true,
                fallbackSelection: MeetingSummaryBackend.defaultChatGPTModel
            )
            .disabled(!meetingSummariesEnabled)
        }
    }

    private var footer: some View {
        HStack(spacing: MuesliTheme.spacing12) {
            if currentStep != .profile {
                Button {
                    goBack()
                } label: {
                    Image(systemName: "chevron.left")
                        .font(.system(size: 15, weight: .semibold))
                        .frame(width: 44, height: 48)
                        .foregroundStyle(MuesliTheme.textSecondary)
                        .muesliGlassButton(cornerRadius: MuesliTheme.cornerMedium)
                        .contentShape(RoundedRectangle(cornerRadius: MuesliTheme.cornerMedium, style: .continuous))
                }
                .buttonStyle(.plain)
            }

            Button {
                primaryAction()
            } label: {
                HStack(spacing: MuesliTheme.spacing8) {
                    Image(systemName: currentStep == .test ? "checkmark" : "arrow.right")
                    Text(primaryButtonTitle)
                }
                .font(MuesliTheme.headline())
                .frame(maxWidth: .infinity)
                .frame(height: 48)
                .foregroundStyle(.white)
                .muesliProminentGlass(
                    RoundedRectangle(cornerRadius: MuesliTheme.cornerMedium, style: .continuous),
                    tint: canContinue ? MuesliTheme.accent : MuesliTheme.surfacePrimary
                )
                .overlay(
                    RoundedRectangle(cornerRadius: MuesliTheme.cornerMedium, style: .continuous)
                        .strokeBorder(MuesliTheme.glassHighlight, lineWidth: canContinue ? 0.8 : 0)
                )
                .contentShape(RoundedRectangle(cornerRadius: MuesliTheme.cornerMedium, style: .continuous))
            }
            .buttonStyle(MuesliPressableButtonStyle())
            .disabled(!canContinue)
        }
        .padding(.horizontal, MuesliTheme.spacing20)
        .padding(.top, MuesliTheme.spacing12)
        .padding(.bottom, MuesliTheme.spacing20)
    }

    private var primaryButtonTitle: String {
        switch currentStep {
        case .profile:
            "Continue"
        case .permissions:
            "Continue"
        case .sync:
            iCloudSyncEnabled ? "Continue" : "Skip for Now"
        case .model:
            coordinator.modelPreparation.isReady ? "Continue" : "Continue in Background"
        case .test:
            if coordinator.onboardingTestTranscript.isEmpty {
                "Skip Test"
            } else {
                isLastStep ? "Finish" : "Continue"
            }
        case .summary:
            isLastStep ? "Finish" : "Continue"
        }
    }

    private var canContinue: Bool {
        switch currentStep {
        case .profile:
            !nameDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        case .permissions:
            microphoneGranted && (!useCaseDraft.needsKeyboardSetup || (keyboardEnabledConfirmed && fullAccessConfirmed))
        case .sync:
            true
        case .model:
            true
        case .test:
            !isOnboardingTestActive
        case .summary:
            !isChatGPTSignInPresented
        }
    }

    private var microphoneGranted: Bool {
        microphoneAuthorizationStatus == .authorized
    }

    private var microphonePermissionNeedsSettings: Bool {
        switch microphoneAuthorizationStatus {
        case .denied, .restricted:
            true
        case .authorized, .notDetermined:
            false
        @unknown default:
            false
        }
    }

    private var microphonePermissionDetail: String {
        switch microphoneAuthorizationStatus {
        case .authorized:
            "Microphone access is enabled."
        case .denied:
            "Microphone access was denied. Open iOS Settings to enable recording."
        case .restricted:
            "Microphone access is restricted on this \(DeviceKind.name). Check iOS Settings."
        case .notDetermined:
            "Record speech for local transcription."
        @unknown default:
            "Check microphone access before continuing."
        }
    }

    private var microphonePermissionButtonTitle: String {
        switch microphoneAuthorizationStatus {
        case .authorized:
            "Granted"
        case .denied, .restricted:
            "Open Settings"
        case .notDetermined:
            "Grant"
        @unknown default:
            "Check"
        }
    }

    private var isLastStep: Bool {
        currentStep.position(in: orderedSteps) == orderedSteps.count - 1
    }

    private var isOnboardingTestActive: Bool {
        coordinator.isOnboardingTestRecording || coordinator.isOnboardingTestTranscribing
    }

    private var onboardingTestColor: Color {
        if coordinator.isOnboardingTestRecording {
            MuesliTheme.recording
        } else if coordinator.isOnboardingTestTranscribing {
            MuesliTheme.transcribing
        } else {
            MuesliTheme.accent
        }
    }

    private var onboardingTestButtonTextColor: Color {
        .white
    }

    private var onboardingTestButtonBackground: some View {
        RoundedRectangle(cornerRadius: MuesliTheme.cornerSmall, style: .continuous)
            .fill(coordinator.isOnboardingTestRecording ? MuesliTheme.destructive.opacity(0.32) : onboardingTestColor)
    }

    private var onboardingTestButtonBorder: some View {
        RoundedRectangle(cornerRadius: MuesliTheme.cornerSmall, style: .continuous)
            .strokeBorder(
                coordinator.isOnboardingTestRecording ? MuesliTheme.destructive.opacity(0.34) : .clear,
                lineWidth: 1
            )
    }

    private var onboardingTestButtonTitle: String {
        if coordinator.isOnboardingTestTranscribing {
            "Transcribing"
        } else if coordinator.isOnboardingTestRecording {
            "Stop Recording"
        } else {
            "Start Test"
        }
    }

    private var onboardingTestButtonIcon: String {
        if coordinator.isOnboardingTestTranscribing {
            "waveform"
        } else if coordinator.isOnboardingTestRecording {
            "stop.fill"
        } else {
            "mic.fill"
        }
    }

    private func primaryAction() {
        if currentStep == .profile {
            coordinator.saveOnboardingProfile(name: nameDraft, useCase: useCaseDraft)
        }

        if currentStep == .summary {
            saveSummaryConfiguration()
        }

        if currentStep == .sync {
            AppTelemetry.signal("onboarding_icloud_sync_configured", parameters: [
                "enabled": iCloudSyncEnabled ? "true" : "false",
                "icloud_available": appleSyncSnapshot.isICloudAvailable ? "true" : "false",
                "source": currentSyncSetupSource
            ])
            pinnedSyncSetupStatusText = nil
            activeSyncSetupSource = nil
            activeSyncSetupPromptID = nil
        }

        if isLastStep {
            OnboardingPreferenceKeys.clear()
            coordinator.completeOnboarding()
        } else if let nextStep = currentStep.next(in: orderedSteps) {
            isMovingForward = true
            withAnimation(stepAnimation) {
                currentStep = nextStep
            }
        }
    }

    private func goBack() {
        guard let previous = currentStep.previous(in: orderedSteps) else { return }
        isMovingForward = false
        withAnimation(stepAnimation) {
            currentStep = previous
        }
    }

    private func refreshPermissionStatus() {
        refreshMicrophoneStatus()
    }

    private func refreshMicrophoneStatus() {
        microphoneAuthorizationStatus = AVCaptureDevice.authorizationStatus(for: .audio)
    }


    private func requestMicrophonePermission() {
        AVCaptureDevice.requestAccess(for: .audio) { granted in
            Task { @MainActor in
                microphoneAuthorizationStatus = AVCaptureDevice.authorizationStatus(for: .audio)
                AppTelemetry.signal("onboarding_permission_result", parameters: [
                    "permission": "microphone",
                    "granted": granted ? "true" : "false"
                ])
            }
        }
    }

    private func openAppSettings() {
        guard let url = URL(string: UIApplication.openSettingsURLString) else { return }
        UIApplication.shared.open(url)
    }

    private func refreshSummaryStatus() {
        chatGPTSignedIn = ChatGPTAuthManager.shared.isAuthenticated
    }

    private func refreshAppleSyncStatus() {
        Task {
            appleSyncSnapshot = await AppleSyncAccountManager.shared.snapshot()
            if iCloudSyncEnabled && !appleSyncSnapshot.isICloudAvailable {
                pinnedSyncSetupStatusText = nil
                appleSyncStatusText = "Sign in to iCloud on this \(DeviceKind.name) before enabling Muesli sync."
            } else if iCloudSyncEnabled {
                pinnedSyncSetupStatusText = nil
                if let remoteDeviceName = MuesliBridgeDeviceIdentity.remoteDeviceDisplayName {
                    appleSyncStatusText = "Private iCloud sync is on with \(remoteDeviceName)."
                } else {
                    appleSyncStatusText = "Private iCloud sync is on. Open Muesli on your Mac to see the same text history."
                }
            } else if !appleSyncSnapshot.isICloudAvailable {
                pinnedSyncSetupStatusText = nil
                appleSyncStatusText = "Sign in to iCloud on this \(DeviceKind.name), then return to Muesli."
            } else if let pinnedSyncSetupStatusText {
                appleSyncStatusText = pinnedSyncSetupStatusText
            } else {
                appleSyncStatusText = nil
            }
        }
    }

    @discardableResult
    private func enablePrivateICloudBridge() -> Bool {
        pinnedSyncSetupStatusText = nil
        guard appleSyncSnapshot.isICloudAvailable else {
            appleSyncStatusText = "Sign in to iCloud on this \(DeviceKind.name), then return to Muesli."
            return false
        }
        AppTelemetry.signal("bridge_enable_started", parameters: ["platform": "ios", "source": currentSyncSetupSource])
        iCloudSyncEnabled = true
        appleSyncStatusText = "Syncing your text history through private iCloud..."
        coordinator.syncICloudTextIfEnabled(reason: "onboarding_bridge")
        refreshAppleSyncStatus()
        return true
    }

    private func markBridgePromptSeen(source: String, requestID: UUID?) {
        let token = requestID?.uuidString ?? "manual:\(source)"
        guard !bridgePromptSeenTokens.contains(token) else { return }
        bridgePromptSeenTokens.insert(token)
        AppTelemetry.signal("bridge_prompt_seen", parameters: ["platform": "ios", "source": source])
    }

    private func routeToSyncStepIfRequested() {
        guard let syncSetupRequest = coordinator.consumeSyncSetupRequest() else { return }
        activeSyncSetupSource = syncSetupRequest.source
        activeSyncSetupPromptID = syncSetupRequest.id
        currentStep = .sync
        pinnedSyncSetupStatusText = "Continue setup from your Mac with private iCloud sync."
        appleSyncStatusText = pinnedSyncSetupStatusText
        markBridgePromptSeen(source: syncSetupRequest.source, requestID: syncSetupRequest.id)
    }

    private func saveSummaryConfiguration() {
        UserDefaults.standard.set(meetingSummariesEnabled, forKey: MuesliPreferences.meetingSummariesEnabledKey)
        UserDefaults.standard.set(summaryBackend.rawValue, forKey: MuesliPreferences.meetingSummaryBackendKey)
        AppTelemetry.signal("onboarding_summary_configured", parameters: [
            "enabled": meetingSummariesEnabled ? "true" : "false",
            "backend": summaryBackend.rawValue,
            "chatgpt_signed_in": chatGPTSignedIn ? "true" : "false",
            "openrouter_key_present": MeetingSummaryClient.storedOpenRouterAPIKey().isEmpty ? "false" : "true"
        ])
    }

    private func toggleChatGPTSignIn() {
        if chatGPTSignedIn {
            ChatGPTAuthManager.shared.signOut()
            chatGPTSignedIn = false
            summaryStatusText = "Signed out of ChatGPT."
            return
        }

        summaryStatusText = nil
        isChatGPTSignInPresented = true
    }

    private var modelActionTitle: String {
        switch coordinator.modelPreparation.phase {
        case .idle:
            "Download & Prepare"
        case .downloading:
            "Downloading"
        case .preparing:
            "Preparing"
        case .ready:
            "Ready"
        case .failed:
            "Try Again"
        }
    }

    private var modelActionIcon: String {
        switch coordinator.modelPreparation.phase {
        case .idle:
            "square.and.arrow.down"
        case .downloading, .preparing:
            "arrow.triangle.2.circlepath"
        case .ready:
            "checkmark"
        case .failed:
            "arrow.clockwise"
        }
    }

    private var modelButtonColor: Color {
        switch coordinator.modelPreparation.phase {
        case .ready:
            MuesliTheme.success
        case .failed:
            MuesliTheme.destructive
        case .preparing:
            MuesliTheme.transcribing
        default:
            MuesliTheme.accent
        }
    }

    private var shouldShowCompactModelPreparation: Bool {
        switch coordinator.modelPreparation.phase {
        case .downloading, .preparing, .ready, .failed:
            true
        case .idle:
            false
        }
    }
}

private struct CompactModelPreparationIndicator: View {
    let state: ModelPreparationState

    var body: some View {
        ZStack {
            Circle()
                .fill(MuesliTheme.backgroundRaised.opacity(0.86))
                .frame(width: 38, height: 38)
                .overlay(
                    Circle()
                        .strokeBorder(MuesliTheme.surfaceBorder, lineWidth: 1)
                )

            switch state.phase {
            case .downloading:
                ModelPreparationPie(progress: state.progress ?? 0)
                    .fill(MuesliTheme.accent)
                    .frame(width: 24, height: 24)
                    .overlay(
                        Circle()
                            .stroke(MuesliTheme.accent.opacity(0.45), lineWidth: 1.5)
                    )
            case .preparing:
                ProgressView()
                    .controlSize(.small)
            case .ready:
                Image(systemName: "checkmark")
                    .font(.system(size: 14, weight: .bold))
                    .foregroundStyle(MuesliTheme.success)
            case .failed:
                Image(systemName: "exclamationmark")
                    .font(.system(size: 14, weight: .bold))
                    .foregroundStyle(MuesliTheme.destructive)
            case .idle:
                EmptyView()
            }
        }
        .accessibilityLabel(accessibilityLabel)
    }

    private var accessibilityLabel: String {
        switch state.phase {
        case .downloading:
            "Model downloading"
        case .preparing:
            "Model preparing"
        case .ready:
            "Model ready"
        case .failed:
            "Model setup failed"
        case .idle:
            "Model setup idle"
        }
    }
}

private struct ModelPreparationPie: Shape {
    var progress: Double

    func path(in rect: CGRect) -> Path {
        let normalized = min(max(progress, 0), 1)
        var path = Path()
        let center = CGPoint(x: rect.midX, y: rect.midY)
        let radius = min(rect.width, rect.height) / 2
        path.move(to: center)
        path.addArc(
            center: center,
            radius: radius,
            startAngle: .degrees(-90),
            endAngle: .degrees(-90 + normalized * 360),
            clockwise: false
        )
        path.closeSubpath()
        return path
    }
}

struct KeyboardSetupVerificationView: View {
    @Binding var keyboardVerified: Bool
    @Binding var fullAccessVerified: Bool
    var guidePlaybackAllowed = true

    @Environment(\.scenePhase) private var scenePhase
    @FocusState private var verificationFieldFocused: Bool
    @State private var challenge: KeyboardSetupVerificationChallenge?
    @State private var verificationText = ""
    private let verificationStore = SetupVerificationStore()

    var body: some View {
        MuesliSurface(cornerRadius: MuesliTheme.cornerLarge) {
            VStack(alignment: .leading, spacing: MuesliTheme.spacing16) {
                VStack(alignment: .leading, spacing: MuesliTheme.spacing4) {
                    Text("Verify the keyboard")
                        .font(MuesliTheme.headline())
                        .foregroundStyle(MuesliTheme.textPrimary)
                    Text("Enable Muesli in Settings, then try it here.")
                        .font(MuesliTheme.caption())
                        .foregroundStyle(MuesliTheme.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                if !fullAccessVerified {
                    KeyboardSetupGuideView(playbackAllowed: guidePlaybackAllowed) {
                        verificationFieldFocused = false
                    }

                    VStack(alignment: .leading, spacing: 8) {
                        Label("Open Keyboards in Muesli’s Settings", systemImage: "1.circle")
                        Label("Enable Muesli", systemImage: "2.circle")
                        Label("Turn on Allow Full Access", systemImage: "3.circle")
                    }
                    .font(MuesliTheme.caption())
                    .foregroundStyle(MuesliTheme.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                }

                if !fullAccessVerified {
                    DisclosureGroup("Can’t find Keyboards?") {
                        Text("In Settings, open General → Keyboard → Keyboards → Add New Keyboard, then choose Muesli.")
                            .font(MuesliTheme.caption())
                            .foregroundStyle(MuesliTheme.textSecondary)
                    }
                    .font(MuesliTheme.caption())
                }

                Text("Back here: tap below, hold the globe key, choose Muesli, then tap Verify on its keyboard.")
                    .font(MuesliTheme.caption())
                    .foregroundStyle(MuesliTheme.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)

                TextField("Tap to try Muesli Keyboard", text: $verificationText)
                    .font(MuesliTheme.body())
                    .foregroundStyle(MuesliTheme.textPrimary)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .focused($verificationFieldFocused)
                    .padding(.horizontal, MuesliTheme.spacing12)
                    .frame(height: 48)
                    .background(MuesliTheme.backgroundHover, in: RoundedRectangle(cornerRadius: MuesliTheme.cornerSmall))
                    .overlay(
                        RoundedRectangle(cornerRadius: MuesliTheme.cornerSmall)
                            .strokeBorder(
                                keyboardVerified ? MuesliTheme.success : MuesliTheme.surfaceBorder,
                                lineWidth: 1
                            )
                    )
                    .onChange(of: verificationText) { _, value in
                        acceptKeyboardResponse(value)
                    }
                    .accessibilityIdentifier("onboarding.keyboardVerificationField")

                HStack(spacing: MuesliTheme.spacing16) {
                    verificationStatus(
                        title: "Keyboard active",
                        verified: keyboardVerified
                    )
                    verificationStatus(
                        title: "Full Access",
                        verified: fullAccessVerified
                    )
                }

                if keyboardVerified || fullAccessVerified {
                    Button("Verify again") {
                        keyboardVerified = false
                        fullAccessVerified = false
                        beginVerification()
                    }
                    .accessibilityIdentifier("onboarding.verifyAgain")
                }

                Text(statusDetail)
                    .font(MuesliTheme.caption())
                    .foregroundStyle(fullAccessVerified ? MuesliTheme.success : MuesliTheme.textTertiary)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier(
                        fullAccessVerified ? "onboarding.keyboardVerificationStatus.verified"
                            : keyboardVerified ? "onboarding.keyboardVerificationStatus.keyboardOnly"
                            : "onboarding.keyboardVerificationStatus.pending"
                    )
            }
            .padding(MuesliTheme.spacing16)
        }
        .onAppear(perform: beginVerification)
        .onDisappear {
            if let challenge {
                verificationStore.clearKeyboardChallenge(challenge)
            }
        }
        .onChange(of: scenePhase) { _, phase in
            guard phase == .active, !fullAccessVerified else { return }
            refreshReceipt()
        }
        .task(id: challenge?.id) {
            while !Task.isCancelled, !fullAccessVerified {
                refreshReceipt()
                try? await Task.sleep(for: .milliseconds(350))
            }
        }
    }

    private var statusDetail: String {
        if fullAccessVerified {
            return "Keyboard and Full Access verified. Choose Verify again to check your current settings."
        }
        if keyboardVerified {
            return "Keyboard verified. Enable Full Access, then select Muesli and tap Verify once more."
        }
        return "Use Muesli’s Verify button to finish keyboard setup."
    }

    private func verificationStatus(title: String, verified: Bool) -> some View {
        Label(title, systemImage: verified ? "checkmark.circle.fill" : "circle")
            .font(MuesliTheme.captionMedium())
            .foregroundStyle(verified ? MuesliTheme.success : MuesliTheme.textSecondary)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func beginVerification() {
        guard !fullAccessVerified else {
            verificationText = "Muesli Keyboard + Full Access verified"
            return
        }
        // Preserve completed keyboard proof while obtaining Full Access proof.
        // Only the explicit Verify again action clears saved confirmations.
        verificationText = ""
        challenge = verificationStore.beginKeyboardChallenge()
    }

    private func acceptKeyboardResponse(_ value: String) {
        guard let challenge, value.contains(challenge.responseToken) else { return }
        keyboardVerified = true
        verificationText = "Muesli Keyboard verified"
        refreshReceipt()
    }

    private func refreshReceipt() {
        guard let challenge else { return }
        if !challenge.isActive() {
            beginVerification()
            return
        }
        guard let receipt = verificationStore.keyboardReceipt(for: challenge),
              receipt.hasFullAccess else { return }
        keyboardVerified = true
        fullAccessVerified = true
        verificationText = "Muesli Keyboard + Full Access verified"
        verificationFieldFocused = false
    }
}

private enum OnboardingStep: Int, CaseIterable {
    case profile
    case permissions
    case sync
    case model
    case test
    case summary

    var index: Int { rawValue }

    static func orderedSteps(for useCase: OnboardingUseCase) -> [OnboardingStep] {
        var steps: [OnboardingStep] = [.profile, .permissions, .sync, .model]
        if useCase.includesDictationTest {
            steps.append(.test)
        }
        if useCase.includesMeetingWorkflow {
            steps.append(.summary)
        }
        return steps
    }

    func position(in steps: [OnboardingStep]) -> Int {
        steps.firstIndex(of: self) ?? 0
    }

    func next(in steps: [OnboardingStep]) -> OnboardingStep? {
        let index = position(in: steps)
        guard index < steps.count - 1 else { return nil }
        return steps[index + 1]
    }

    func previous(in steps: [OnboardingStep]) -> OnboardingStep? {
        let index = position(in: steps)
        guard index > 0 else { return nil }
        return steps[index - 1]
    }

    var telemetryName: String {
        switch self {
        case .profile:
            "profile"
        case .permissions:
            "permissions"
        case .sync:
            "sync"
        case .model:
            "model"
        case .test:
            "test"
        case .summary:
            "summary"
        }
    }

    var subtitle: String {
        switch self {
        case .profile:
            "Tell Muesli how you plan to use it."
        case .permissions:
            "Grant only what the selected workflow needs."
        case .sync:
            "Optional private text sync."
        case .model:
            "Download and compile local transcription."
        case .test:
            "Confirm voice notes work on this device."
        case .summary:
            "Connect meeting summary providers."
        }
    }
}

private struct IndeterminatePreparationBar: View {
    @State private var isAnimating = false

    var body: some View {
        GeometryReader { geometry in
            let trackWidth = geometry.size.width
            let segmentWidth = max(trackWidth * 0.32, 64)
            let travel = max(trackWidth - segmentWidth, 0)

            ZStack(alignment: .leading) {
                Capsule()
                    .fill(MuesliTheme.surfaceBorder)

                Capsule()
                    .fill(MuesliTheme.textSecondary.opacity(0.9))
                    .frame(width: segmentWidth)
                    .offset(x: isAnimating ? travel : 0)
            }
        }
        .onAppear {
            withAnimation(.easeInOut(duration: 1.05).repeatForever(autoreverses: true)) {
                isAnimating = true
            }
        }
    }
}

private struct RotatingPreparationHint: View {
    let messages: [String]
    @State private var index = 0
    private let timer = Timer.publish(every: 6, on: .main, in: .common).autoconnect()

    var body: some View {
        Text(messages.isEmpty ? "" : messages[index % messages.count])
            .font(MuesliTheme.caption())
            .foregroundStyle(MuesliTheme.textTertiary)
            .lineLimit(2)
            .id(index)
            .transition(.opacity)
            .onReceive(timer) { _ in
                guard messages.count > 1 else { return }
                withAnimation(.easeInOut(duration: 0.2)) {
                    index = (index + 1) % messages.count
                }
            }
            .onChange(of: messages) { _, _ in
                index = 0
            }
    }
}


/// A granted permission settles into a quiet outline; one still needed is
/// tinted glass.
private struct PermissionButtonSurface: ViewModifier {
    let isComplete: Bool

    func body(content: Content) -> some View {
        if isComplete {
            content
                .background(Capsule().fill(MuesliTheme.success.opacity(0.13)))
                .overlay(Capsule().strokeBorder(MuesliTheme.success.opacity(0.45), lineWidth: 1))
        } else {
            content.muesliProminentGlass(Capsule(), tint: MuesliTheme.accent)
        }
    }
}
