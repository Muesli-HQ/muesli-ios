import SwiftUI

@main
struct MuesliApp: App {
    @UIApplicationDelegateAdaptor(MuesliAppDelegate.self) private var appDelegate
    @State private var coordinator: DictationCoordinator
    @Environment(\.scenePhase) private var scenePhase

    private var isUITesting: Bool {
        #if DEBUG
        ProcessInfo.processInfo.arguments.contains(MuesliAppConstants.uiTestingLaunchArgument)
            || (Bundle.main.bundleIdentifier == "com.phequals7.muesli.ios.dev"
                && ProcessInfo.processInfo.arguments.contains("--muesli-validate-models"))
        #else
        false
        #endif
    }

    init() {
        _coordinator = State(initialValue: DictationCoordinator())
        AppTelemetry.configure()
        InKeyboardDictationPreferences.mirrorPostProcessing(
            fillerWordRemoval: MuesliPreferences.fillerWordRemovalEnabled,
            customDictionary: MuesliPreferences.customDictionaryEnabled
        )
    }

    var body: some Scene {
        WindowGroup {
            LaunchWarmupContainer(coordinator: coordinator) {
                #if DEBUG
                if ProcessInfo.processInfo.arguments.contains("--muesli-ui-testing-keyboard-permissions") {
                    OnboardingView(coordinator: coordinator)
                } else {
                    RootView(coordinator: coordinator)
                }
                #else
                RootView(coordinator: coordinator)
                #endif
            }
                #if DEBUG
                .safeAreaInset(edge: .top, spacing: 0) {
                    if Bundle.main.bundleIdentifier == "com.phequals7.muesli.ios.dev",
                       ProcessInfo.processInfo.arguments.contains("--muesli-validate-models") {
                        ModelValidationProgressView()
                    }
                    if AppleCleanupBench.isRequested {
                        AppleCleanupBenchProgressView()
                    }
                }
                #endif
                .task {
                    if !isUITesting {
                        // A cold launch may not report a scene-phase change.
                        KeyboardSpeechModelSync.sync()
                    }
                    #if DEBUG
                    await ModelDownloadDeviceValidation.runIfRequested()
                    await AppleCleanupBench.runIfRequested()
                    #endif
                    #if DEBUG && targetEnvironment(simulator)
                    coordinator.startLiveActivityWaveformPreviewIfRequested()
                    #endif
                }
                #if DEBUG && targetEnvironment(simulator)
                .overlay(alignment: .top) {
                    if ProcessInfo.processInfo.arguments.contains("--muesli-ui-testing-island-waveform"), coordinator.isRecording {
                        Text("Waveform preview ready").accessibilityIdentifier("islandPreview.ready")
                    } else if coordinator.waveformPreviewCopyPublished {
                        Text("Preview copy state published")
                            .accessibilityIdentifier("islandPreview.copyPublished")
                    } else if coordinator.waveformPreviewIsProcessing {
                        Button("Finish preview transcription") {
                            coordinator.finishWaveformPreview?()
                        }
                        .accessibilityIdentifier("islandPreview.finish")
                    } else if let finish = coordinator.finishMeetingSummaryPreview {
                        Button("Finish meeting summary preview", action: finish)
                            .accessibilityIdentifier("meetingPreview.finish")
                    } else if let failure = coordinator.waveformPreviewFailure {
                        Text(failure).accessibilityIdentifier("islandPreview.failure")
                    }
                }
                #endif
                .alert("Copied to clipboard", isPresented: $coordinator.showsDictationCopyConfirmation) {
                    Button("OK", role: .cancel) { }
                } message: {
                    Text("Return to your app and paste. Select the Muesli keyboard to insert future dictations automatically.")
                }
                .onOpenURL { url in
                    coordinator.handleOpenURL(url)
                }
                .onChange(of: scenePhase) { _, phase in
                    coordinator.recordCaptureLifecycle("scene.\(phase)")
                    if phase == .active {
                        coordinator.refreshAudioImports()
                        coordinator.refreshDownloadedModels()
                        coordinator.copyPendingDictationIfActive()
                        #if DEBUG && targetEnvironment(simulator)
                        coordinator.startLiveActivityWaveformPreviewIfRequested()
                        #endif
                    }
                    if phase == .active, !isUITesting {
                        coordinator.refreshInlineKeyboardHistory()
                        coordinator.reconcileMeetingRuntime(reason: "foreground")
                        coordinator.prewarmModelIfNeeded(reason: "foreground")
                        coordinator.syncICloudTextIfEnabled(reason: "foreground")
                        coordinator.recoverLongVoiceNotesIfNeeded()
                        KeyboardSpeechModelSync.sync()
                        if coordinator.hasCompletedOnboarding {
                            InKeyboardDictationPermissionPrompt.requestIfNeeded { coordinator.isAudioCaptureActive }
                        }
                    }
                }
        }
    }
}
