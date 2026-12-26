import SwiftUI

struct KeyboardRootView: View {
    private static let activeStatusWidth: CGFloat = 92
    private static let activeWaveformBarCount = 22

    @Bindable var controller: KeyboardController
    let typing: KeyboardTypingController

    var body: some View {
        VStack(spacing: 0) {
            keyboardBar
                .frame(height: typing.metrics.barHeight)
                .padding(.horizontal, MuesliTheme.spacing8)
            if typing.page == .emoji {
                EmojiGrid(rowHeight: typing.metrics.rowHeight) { emoji in
                    controller.haptics.play(.emoji)
                    UIDevice.current.playInputClick()
                    typing.type(emoji)
                }
                .frame(height: typing.metrics.rowHeight * 3)
            }
            KeyboardKeys(typing: typing, haptics: controller.haptics) {
                controller.switchInputMode()
            }
            .frame(height: typing.page == .emoji ? typing.metrics.rowHeight : typing.metrics.keysHeight)
        }
        .padding(.top, KeyboardMetrics.topPadding)
        .padding(.bottom, KeyboardMetrics.bottomPadding)
        .frame(maxWidth: .infinity)
        .frame(height: typing.metrics.totalHeight, alignment: .bottom)
        .transaction { transaction in
            if !controller.isLaunchSettled {
                transaction.animation = nil
            }
        }
        .background(
            LinearGradient(
                colors: [
                    MuesliTheme.backgroundRaised.opacity(0.98),
                    MuesliTheme.backgroundDeep.opacity(0.99)
                ],
                startPoint: .top,
                endPoint: .bottom
            )
        )
        // iOS temporarily hosts third-party keyboards at full-screen and at
        // an intermediate height. Keep those extra host regions transparent;
        // only the final keyboard envelope should paint Muesli's surface.
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
    }


    // MARK: - Voice

    private var keyboardBar: some View {
        Group {
            if controller.showsActiveWaveform {
                activeRecorder
            } else if controller.hasPendingSetupVerification {
                verifySetupButton
            } else {
                readyRecorder
            }
        }
        .transition(.opacity)
        .animation(.snappy(duration: 0.22), value: controller.showsActiveWaveform)
        .animation(.snappy(duration: 0.22), value: controller.primaryButtonRole)
    }

    private var readyRecorder: some View {
        HStack(spacing: 4) {
            keyboardMenu
            if controller.dictationPhase == .failed && !typing.isTypingWord {
                Text(controller.statusText)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(MuesliTheme.textSecondary)
                    .lineLimit(2)
                    .minimumScaleFactor(0.8)
                    .frame(maxWidth: .infinity)
            } else if typing.suggestions.isEmpty {
                Spacer(minLength: 0)
            } else {
                suggestionBar
            }
            primaryActionButton
        }
    }

    private var verifySetupButton: some View {
        Button(action: controller.verifyKeyboardSetup) {
            VStack(spacing: 0) {
                Label("Verify Muesli Keyboard", systemImage: "checkmark.shield.fill")
                Text(controller.setupVerificationDetail).font(.system(size: 11))
            }
                .font(.system(size: 15, weight: .bold))
                .foregroundStyle(.white)
                .frame(maxWidth: .infinity)
                .frame(height: 38)
                .background(MuesliTheme.accent, in: Capsule())
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("keyboard.verifySetup")
    }

    private var showsTranscript: Bool {
        controller.isInKeyboardCaptureActive && !controller.isStartingCapture
            && controller.showsInKeyboardLiveTranscript && controller.showsLiveTranscript
    }

    @ViewBuilder private var cancelButton: some View {
        if controller.canCancelActiveDictation {
            KeyboardIconKey(systemImage: "xmark", accessibilityLabel: "Cancel") {
                controller.cancelActiveDictation()
            }
        }
    }

    @ViewBuilder private var recorderAction: some View {
        if controller.primaryButtonRole != .transcribing { primaryActionButton }
    }

    private var activeRecorder: some View {
        Group {
            if controller.isPreparingInKeyboardModel || showsTranscript {
                HStack(spacing: MuesliTheme.spacing8) {
                    cancelButton
                    activeTextStrip
                    recorderAction
                }
            } else {
                GeometryReader { geometry in
                    // Equal side columns keep the meter centered even when Stop disappears.
                    let side = min(132, max(104, geometry.size.width * 0.33))
                    let width = max(0, geometry.size.width - 2 * side - 12)
                    HStack(spacing: 6) {
                        HStack(spacing: 4) {
                            cancelButton
                            recordingStatus
                        }
                        .frame(width: side, alignment: .leading)
                        waveform(width: width)
                            .frame(width: width)
                            .clipped()
                        Color.clear
                            .frame(width: side)
                            .overlay(alignment: .trailing) { recorderAction }
                    }
                    .frame(width: geometry.size.width, height: geometry.size.height)
                }
            }
        }
    }

    private var recordingStatus: some View {
        HStack(spacing: 6) {
            if showsStatusSpinner {
                ProgressView()
                    .controlSize(.mini)
                    .tint(activeStatusColor)
                    .accessibilityHidden(true)
            }

            Text(activeStatusText)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(activeStatusColor)
                .lineLimit(1)
                .minimumScaleFactor(0.82)
        }
    }

    private func waveform(width: CGFloat) -> some View {
        MuesliInlineWaveformView(
            mode: controller.waveformMode,
            color: activeStatusColor,
            level: controller.waveformLevel,
            style: .monochrome,
            barCount: min(Self.activeWaveformBarCount, max(12, Int(width / 4.2))),
            spacing: 2.2,
            framesPerSecond: 30,
            refreshDriver: .inputLevel
        )
        .frame(height: 24)
        // Grey and flat until the mic is actually listening.
        .opacity(controller.isStartingCapture ? 0.35 : 1)
    }

    // MARK: - Suggestions

    private var suggestionBar: some View {
        HStack(spacing: 0) {
            ForEach(Array(typing.suggestions.enumerated()), id: \.offset) { index, suggestion in
                if index > 0 {
                    Rectangle()
                        .fill(MuesliTheme.textTertiary.opacity(0.5))
                        .frame(width: 1, height: 18)
                }
                KeyboardSuggestionButton(suggestion: suggestion) {
                    controller.haptics.play(.suggestion)
                    typing.accept(suggestion)
                }
            }
        }
        .frame(maxWidth: .infinity)
    }

    private var keyboardMenu: some View {
        Menu {
            if controller.canInsertLatest {
                Button("Insert latest", systemImage: "text.insert") { controller.insertLatestDictation() }
            }
            Button("Dismiss keyboard", systemImage: "keyboard.chevron.compact.down") { controller.dismissKeyboard() }
            Section("Transcription model") {
                ForEach(controller.readyTranscriptionModels) { model in
                    Button {
                        controller.selectTranscriptionModel(model)
                    } label: {
                        Label(
                            "\(model.displayName) · \(model.capabilityLabel)",
                            systemImage: model.rawValue == controller.modelCatalog?.selectedRawValue
                                ? "checkmark"
                                : "circle"
                        )
                    }
                    .disabled(!controller.canSelectTranscriptionModel)
                }
            }

            if let settingsURL = controller.settingsURL {
                Divider()
                Link(destination: settingsURL) {
                    Label("Muesli settings", systemImage: "gearshape")
                }
            }
        } label: {
            Group {
                if controller.isModelSelectionPending {
                    ProgressView().controlSize(.small)
                } else {
                    Image("MuesliAppIcon")
                        .resizable()
                        .scaledToFit()
                        .frame(width: 30, height: 30)
                        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                }
            }
            .frame(width: 44, height: typing.metrics.barHeight)
            .contentShape(Rectangle())
        }
        .menuOrder(.fixed)
        .accessibilityLabel("Muesli keyboard options and transcription model")
        .accessibilityValue(controller.modelChipTitle)
    }

    private var activeTextStrip: some View {
        HStack(spacing: MuesliTheme.spacing8) {
            recordingStatus
                .frame(width: Self.activeStatusWidth, alignment: .leading)

            HStack(spacing: MuesliTheme.spacing4) {
                if controller.isPreparingInKeyboardModel {
                    Text(controller.statusText)
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(MuesliTheme.textSecondary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .accessibilityIdentifier("keyboard.preparingModel")
                } else {
                    Text(controller.liveTranscript)
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(MuesliTheme.textPrimary)
                        .lineLimit(1)
                        .truncationMode(.head)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .accessibilityIdentifier("keyboard.liveTranscript")
                }
            }
            .frame(maxWidth: .infinity)
        }
        .frame(height: 36)
        .padding(.horizontal, 6)
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(MuesliTheme.surfacePrimary.opacity(0.30))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(activeStatusColor.opacity(0.12), lineWidth: 1)
        )
    }

    @ViewBuilder
    private var primaryActionButton: some View {
        if controller.opensMuesliFromPrimaryButton, let launchURL = controller.launchURL {
            Link(destination: launchURL) {
                primaryActionLabel
            }
            .simultaneousGesture(TapGesture().onEnded {
                controller.primaryLaunchAction()
            })
            .buttonStyle(.plain)
            .disabled(controller.isPrimaryButtonDisabled)
        } else {
            Button {
                controller.primaryAction()
            } label: {
                primaryActionLabel
            }
            .buttonStyle(.plain)
            .disabled(controller.isPrimaryButtonDisabled)
        }
    }

    private var primaryActionLabel: some View {
        let compact = !controller.showsActiveWaveform
        return HStack(spacing: 6) {
            Image(systemName: controller.primaryButtonIcon)
                .font(.system(size: 15, weight: .bold))
            if !compact {
                Text(primaryActionTitle)
                    .font(.system(size: 16, weight: .bold))
                    .lineLimit(1)
                    .minimumScaleFactor(0.72)
            }
        }
        .foregroundStyle(primaryForeground)
        .padding(.horizontal, compact ? 0 : 14)
        .frame(minWidth: compact ? 36 : 96)
        .frame(height: 36)
        .background(primaryBackground, in: Capsule())
        .overlay(Capsule().strokeBorder(primaryBorder, lineWidth: 1))
        .opacity(controller.isPrimaryButtonDisabled ? 0.55 : 1)
        .frame(minWidth: 44, minHeight: typing.metrics.barHeight)
        .contentShape(Rectangle())
        .accessibilityLabel(primaryActionTitle)
    }

    private var activeStatusText: String {
        switch controller.dictationPhase {
        case .transcribing where controller.isPreparingInKeyboardModel:
            "Preparing"
        case .transcribing:
            "Transcribing"
        case .requested:
            "Starting"
        case _ where controller.isStartingCapture:
            "Starting"
        default:
            controller.statusText == "Stopping" ? "Stopping" : "Listening"
        }
    }

    private var activeStatusColor: Color {
        if controller.isStartingCapture { return MuesliTheme.textSecondary }
        return controller.dictationPhase == .transcribing ? MuesliTheme.transcribing : Color(hex: 0x39D7FF)
    }

    /// A small loader in place of a status dot while nothing is being heard yet.
    private var showsStatusSpinner: Bool {
        controller.isStartingCapture || controller.dictationPhase == .transcribing
    }

    private var primaryActionTitle: String {
        switch controller.primaryButtonRole {
        case .record:
            controller.needsForegroundStart ? "Open Muesli" : "Start"
        case .stop:
            controller.statusText == "Stopping" ? "Stopping" : "Stop"
        case .openMuesliRequested:
            "Start"
        default:
            controller.primaryButtonTitle
        }
    }

    private var primaryForeground: Color {
        if controller.isPrimaryButtonDisabled {
            return MuesliTheme.textTertiary
        }

        return .white
    }

    private var primaryBackground: LinearGradient {
        let colors: [Color]
        if controller.isPrimaryButtonDisabled {
            colors = [MuesliTheme.surfacePrimary, MuesliTheme.surfacePrimary.opacity(0.78)]
        } else if controller.stylesPrimaryButtonAsStop {
            colors = [MuesliTheme.destructive.opacity(0.82), MuesliTheme.destructive.opacity(0.62)]
        } else {
            colors = [Color(hex: 0x4F88FF), MuesliTheme.recording]
        }

        return LinearGradient(colors: colors, startPoint: .topLeading, endPoint: .bottomTrailing)
    }

    private var primaryBorder: Color {
        if controller.stylesPrimaryButtonAsStop {
            return MuesliTheme.destructive.opacity(0.55)
        }

        return Color.white.opacity(0.18)
    }

}

private struct KeyboardSuggestionButton: View {
    let suggestion: KeyboardSuggestion
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Text(suggestion.kind == .literal ? "\u{201C}\(suggestion.text)\u{201D}" : suggestion.text)
                .font(.system(size: 17, weight: suggestion.kind == .correction ? .semibold : .regular))
                .foregroundStyle(MuesliTheme.textPrimary)
                .lineLimit(1)
                .minimumScaleFactor(0.7)
                .padding(.horizontal, 6)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background {
                    if suggestion.kind == .correction {
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .fill(MuesliTheme.surfacePrimary)
                            .padding(.vertical, 3)
                    }
                }
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityHint(suggestion.kind == .literal ? "Keeps what you typed" : "Inserts this word")
        .accessibilityIdentifier("keyboard.suggestion")
    }
}

private struct KeyboardIconKey: View {
    let systemImage: String
    let accessibilityLabel: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            KeyboardIconLabel(systemImage: systemImage)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(accessibilityLabel)
    }
}

private struct KeyboardIconLabel: View {
    let systemImage: String

    var body: some View {
        Image(systemName: systemImage)
            .font(.system(size: 17, weight: .semibold))
            .foregroundStyle(MuesliTheme.textPrimary)
            .frame(width: 34, height: 34)
            .background(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(MuesliTheme.surfacePrimary.opacity(0.76))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(MuesliTheme.surfaceBorder, lineWidth: 1)
            )
            .contentShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
    }
}

/// Only the glyphs are visible. The full cell remains tappable and swipes
/// scroll the grid without typing the emoji under the finger.
private struct EmojiGrid: View {
    let rowHeight: CGFloat
    let insert: (String) -> Void

    private static let items = Array(
        "😀😂❤️🤣🥰👍😊😍🙏😭😘🔥😅😉🙃🤔😬😢😡🤯🥳😴👎👏👋🎉✅😎🥹" +
        "😄😁😆😇🙂😌🤩😋😜🤪🤗🤭🫣🫡🫠😐🙄😮😨🥺🤫🤐🤓🧐😷🤒🤧🥶🥵😈👻💀🤖💩" +
        "🤝🙌💪👌✌️🤞🫶✋🤚👊🤟👉👈☝️👇👀💯💥✨⭐️💫🌈☀️🌙⚡️💧❄️🌊🌸🌹🍀🌴" +
        "🧡💛💚💙💜🖤🤍🤎💔💕💖💘💌🐶🐱🐭🐰🦊🐻🐼🐯🦁🐸🐵🐥🦄🐝🦋🐢🐬" +
        "🍎🍉🍓🍒🥑🍕🍔🍟🌮🍜🍿🍰🎂🍫☕️🧋🍻🥂⚽️🏀🎾🏆🎯🎮🎧🎤🎶🎬📷🚀✈️🚗🏠" +
        "💡📱💻⌚️🎁🎈📝📍🚨⏰🔒🔑💰🔔💬❌⭕️⚠️❓❗️💤♻️🌍🏳️‍🌈"
    )

    var body: some View {
        let side = min(56, max(42, rowHeight - 8))
        ScrollView(.horizontal) {
            LazyHGrid(rows: Array(repeating: GridItem(.fixed(rowHeight), spacing: 0), count: 3), spacing: 0) {
                ForEach(Self.items.indices, id: \.self) { i in
                    let emoji = String(Self.items[i])
                    Button { insert(emoji) } label: {
                        Text(emoji)
                            .font(.system(size: min(34, rowHeight * 0.62)))
                            .frame(width: side, height: rowHeight)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 6)
        }
        .scrollIndicators(.hidden)
    }
}
