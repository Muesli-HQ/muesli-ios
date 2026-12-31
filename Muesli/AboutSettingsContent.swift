import SwiftUI

struct AboutSettingsContent: View {
    private let sourceURL = URL(string: "https://github.com/Muesli-HQ/muesli-ios")!
    private let libraries = OpenSourceLibrary.all

    @State private var copiedDiagnostics = false

    /// Stays under the 64 KiB at which cross-device copies have been cut.
    private static let reportByteLimit = 60_000

    /// The keyboard transition log, preceded by a count of audio files against
    /// the notes that own them. Filenames are never included -- only totals.
    /// Older entries are dropped first so the report fits `reportByteLimit`.
    private func diagnosticsReport() -> String {
        var header = ""
        let store = SharedStore()
        if let audit = try? store.audioFileAudit() {
            header += "audio: \(audit.onDisk) files, \(audit.owned) owned, \(audit.orphaned) orphaned\n"
        }
        header += ICloudTextSyncEngine.diagnosticsSummary(store: store) + "\n\n"
        let logBudget = max(Self.reportByteLimit - header.utf8.count, 0)
        return header + KeyboardDiagnosticsLog.newestLines(
            of: KeyboardDiagnosticsLog.exportText(),
            fittingIn: logBudget
        )
    }

    private var version: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "—"
    }

    private var build: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "—"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: MuesliTheme.spacing16) {
            MuesliSurface {
                VStack(alignment: .leading, spacing: MuesliTheme.spacing12) {
                    AboutValueRow(icon: "app.badge", title: "Version", value: "\(version) (\(build))")
                    Divider().overlay(MuesliTheme.surfaceBorder)
                    AboutValueRow(icon: "lock.shield", title: "Processing", value: "On device")
                    Divider().overlay(MuesliTheme.surfaceBorder)
                    AboutValueRow(icon: "externaldrive", title: "App data", value: "Local SQLite")
                    Divider().overlay(MuesliTheme.surfaceBorder)
                    Button {
                        // Keyboard state transitions only -- phases, short
                        // request IDs, timings. Never dictated text.
                        UIPasteboard.general.string = diagnosticsReport()
                        copiedDiagnostics = true
                        // Confirm the copy, then go back to showing the size of
                        // the buffer. Latching on "Copied" hid that permanently.
                        Task {
                            try? await Task.sleep(for: .seconds(2))
                            copiedDiagnostics = false
                        }
                    } label: {
                        HStack(spacing: MuesliTheme.spacing12) {
                            Image(systemName: "stethoscope")
                                .font(.system(size: 15, weight: .medium))
                                .foregroundStyle(MuesliTheme.accent)
                                .frame(width: 22)
                            Text("Copy keyboard diagnostics")
                                .font(MuesliTheme.headline())
                                .foregroundStyle(MuesliTheme.textPrimary)
                            Spacer()
                            Text(copiedDiagnostics ? "Copied" : "Last \(KeyboardDiagnosticsLog.entryLimit)")
                                .font(MuesliTheme.callout())
                                .foregroundStyle(MuesliTheme.accent)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    Divider().overlay(MuesliTheme.surfaceBorder)
                    Link(destination: sourceURL) {
                        HStack(spacing: MuesliTheme.spacing12) {
                            Image(systemName: "chevron.left.forwardslash.chevron.right")
                                .font(.system(size: 15, weight: .medium))
                                .foregroundStyle(MuesliTheme.accent)
                                .frame(width: 22)
                            Text("Source code")
                                .font(MuesliTheme.headline())
                                .foregroundStyle(MuesliTheme.textPrimary)
                            Spacer()
                            Text("GitHub")
                                .font(MuesliTheme.callout())
                                .foregroundStyle(MuesliTheme.accent)
                            Image(systemName: "arrow.up.right")
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(MuesliTheme.accent)
                        }
                        .contentShape(Rectangle())
                    }
                }
                .padding(MuesliTheme.spacing16)
            }

            VStack(alignment: .leading, spacing: MuesliTheme.spacing8) {
                Text("OPEN SOURCE LIBRARIES")
                    .font(MuesliTheme.captionMedium())
                    .foregroundStyle(MuesliTheme.textTertiary)
                    .tracking(0.8)
                    .padding(.leading, MuesliTheme.spacing4)

                MuesliSurface {
                    VStack(spacing: 0) {
                        ForEach(Array(libraries.enumerated()), id: \.element.id) { index, library in
                            OpenSourceLibraryRow(library: library)
                            if index < libraries.count - 1 {
                                Divider().overlay(MuesliTheme.surfaceBorder)
                            }
                        }
                    }
                    .padding(.horizontal, MuesliTheme.spacing16)
                }
            }

            MuesliSurface {
                VStack(alignment: .leading, spacing: MuesliTheme.spacing8) {
                    Label("Local-first by design", systemImage: "hand.raised.fill")
                        .font(MuesliTheme.headline())
                        .foregroundStyle(MuesliTheme.textPrimary)
                    Text("Voice recordings and downloaded speech models stay on this \(DeviceKind.name). Only text is eligible for private iCloud sync when you enable it.")
                        .font(MuesliTheme.body())
                        .foregroundStyle(MuesliTheme.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(MuesliTheme.spacing16)
            }
        }
    }
}

private struct AboutValueRow: View {
    let icon: String
    let title: String
    let value: String

    var body: some View {
        HStack(spacing: MuesliTheme.spacing12) {
            Image(systemName: icon)
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(MuesliTheme.accent)
                .frame(width: 22)
            Text(title)
                .font(MuesliTheme.headline())
                .foregroundStyle(MuesliTheme.textPrimary)
            Spacer()
            Text(value)
                .font(MuesliTheme.callout())
                .foregroundStyle(MuesliTheme.textSecondary)
                .multilineTextAlignment(.trailing)
        }
    }
}

private struct OpenSourceLibraryRow: View {
    let library: OpenSourceLibrary

    var body: some View {
        Link(destination: library.url) {
            HStack(alignment: .top, spacing: MuesliTheme.spacing12) {
                Image(systemName: library.icon)
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(MuesliTheme.accent)
                    .frame(width: 22, height: 22)

                VStack(alignment: .leading, spacing: MuesliTheme.spacing4) {
                    HStack(spacing: MuesliTheme.spacing8) {
                        Text(library.name)
                            .font(MuesliTheme.headline())
                            .foregroundStyle(MuesliTheme.textPrimary)
                        Text(library.license)
                            .font(MuesliTheme.captionMedium())
                            .foregroundStyle(MuesliTheme.textTertiary)
                    }
                    Text(library.detail)
                        .font(MuesliTheme.caption())
                        .foregroundStyle(MuesliTheme.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                Spacer(minLength: MuesliTheme.spacing8)

                Image(systemName: "arrow.up.right")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(MuesliTheme.textTertiary)
                    .padding(.top, MuesliTheme.spacing4)
            }
            .padding(.vertical, MuesliTheme.spacing12)
            .contentShape(Rectangle())
        }
        .accessibilityLabel("\(library.name), \(library.license), open project website")
    }
}

struct OpenSourceLibrary: Identifiable, Equatable {
    let id: String
    let name: String
    let license: String
    let detail: String
    let icon: String
    let url: URL

    static let all: [OpenSourceLibrary] = [
        OpenSourceLibrary(
            id: "fluidaudio",
            name: "FluidAudio",
            license: "Apache 2.0",
            detail: "CoreML speech inference, streaming recognition, VAD, and speaker diarization.",
            icon: "waveform",
            url: URL(string: "https://github.com/FluidInference/FluidAudio")!
        ),
        OpenSourceLibrary(
            id: "whisperkit",
            name: "WhisperKit",
            license: "MIT",
            detail: "Argmax's Swift runtime for OpenAI Whisper models on CoreML and the Apple Neural Engine.",
            icon: "quote.bubble",
            url: URL(string: "https://github.com/argmaxinc/WhisperKit")!
        ),
        OpenSourceLibrary(
            id: "mlx-swift",
            name: "MLX Swift and MLX Swift LM",
            license: "MIT",
            detail: "Apple's machine learning framework, used to run on-device speech recognition and transcript cleanup.",
            icon: "cpu",
            url: URL(string: "https://github.com/ml-explore/mlx-swift-lm")!
        ),
        OpenSourceLibrary(
            id: "swift-transformers",
            name: "Swift Transformers",
            license: "Apache 2.0",
            detail: "Hugging Face's tokenizers for the transcript cleanup model.",
            icon: "textformat",
            url: URL(string: "https://github.com/huggingface/swift-transformers")!
        ),
        OpenSourceLibrary(
            id: "qwen35",
            name: "Qwen3.5 0.8B",
            license: "Apache 2.0",
            detail: "Base model for Muesli Cleanup Lite, fine-tuned by Muesli for dictation cleanup.",
            icon: "wand.and.sparkles",
            url: URL(string: "https://huggingface.co/Qwen/Qwen3.5-0.8B")!
        ),
        OpenSourceLibrary(
            id: "parakeet-redux",
            name: "Parakeet Redux",
            license: "CC BY 4.0",
            detail: "Speech model by Moondream, converted to Core ML by FluidInference.",
            icon: "waveform",
            url: URL(string: "https://huggingface.co/moondream/parakeet-redux")!
        ),
        OpenSourceLibrary(
            id: "phonon-25",
            name: "Phonon 2.5",
            license: "CC BY 4.0",
            detail: "Speech model by Fermion Research, converted to Core ML by Muesli.",
            icon: "waveform",
            url: URL(string: "https://huggingface.co/FermionResearch/Phonon-2.5")!
        ),
        OpenSourceLibrary(
            id: "nemotron-unified",
            name: "NVIDIA Nemotron Labs Unified ASR",
            license: "OpenMDW 1.1",
            detail: "Speech model by NVIDIA, converted to Core ML by FluidInference.",
            icon: "waveform",
            url: URL(string: "https://huggingface.co/nvidia/nemotron-labs-unified-asr-0.6b")!
        ),
        OpenSourceLibrary(
            id: "fluid-speech-pro",
            name: "Fluid Speech Pro",
            license: "CC BY 4.0",
            detail: "Speech model by FluidVoice, built on NVIDIA Parakeet TDT 0.6B v3 and Moondream Parakeet Ultra.",
            icon: "waveform",
            url: URL(string: "https://huggingface.co/FluidVoice-Labs/fluid-speech-pro-mlx")!
        ),
        OpenSourceLibrary(
            id: "bark-3-clean",
            name: "Bark 3.0 Clean",
            license: "CC BY 4.0",
            detail: "Speech model by Conway Research, converted to Core ML by FluidInference.",
            icon: "waveform",
            url: URL(string: "https://huggingface.co/FluidInference/bark-3.0-coreml")!
        ),
        OpenSourceLibrary(
            id: "canary-1b-v2",
            name: "NVIDIA Canary 1B v2",
            license: "CC BY 4.0",
            detail: "Speech model by NVIDIA, converted to Core ML by FluidInference.",
            icon: "waveform",
            url: URL(string: "https://huggingface.co/nvidia/canary-1b-v2")!
        ),
        OpenSourceLibrary(
            id: "cohere-transcribe-2",
            name: "Cohere Transcribe 2",
            license: "Apache 2.0",
            detail: "Cohere's multilingual speech recognition models (2B and 450M Nano) across 14 languages.",
            icon: "waveform.circle",
            url: URL(string: "https://huggingface.co/CohereLabs")!
        ),
        OpenSourceLibrary(
            id: "tinyasr",
            name: "tinyasr",
            license: "Apache 2.0",
            detail: "Lightweight quantized INT4 streaming and full-context speech recognition and language identification across 75 languages by Dmytro Karaush.",
            icon: "bolt.horizontal",
            url: URL(string: "https://github.com/dkaraush/tinyasr")!
        ),
        OpenSourceLibrary(
            id: "silero-vad",
            name: "Silero VAD",
            license: "MIT",
            detail: "On-device voice activity detection used by tinyasr.",
            icon: "waveform.path.ecg",
            url: URL(string: "https://github.com/snakers4/silero-vad")!
        ),
        OpenSourceLibrary(
            id: "telemetrydeck",
            name: "TelemetryDeck Swift SDK",
            license: "MIT",
            detail: "Privacy-conscious product telemetry used to understand reliability and failures.",
            icon: "chart.bar",
            url: URL(string: "https://github.com/TelemetryDeck/SwiftSDK")!
        ),
        OpenSourceLibrary(
            id: "sqlite",
            name: "SQLite",
            license: "Public domain",
            detail: "Durable local storage for voice notes, meeting sessions, transcripts, and app state.",
            icon: "cylinder",
            url: URL(string: "https://sqlite.org")!
        ),
        OpenSourceLibrary(
            id: "chime",
            name: "Chime 2",
            license: "CC BY-SA 4.0",
            detail: "Luke Steuber’s on-device English typing model. The keyboard includes the original weights, vocabulary and training data credits.",
            icon: "keyboard",
            url: URL(string: "https://huggingface.co/lukeslp/chime")!
        ),
        OpenSourceLibrary(
            id: "aalto-ite",
            name: "Aalto ITE typing dataset",
            license: "CC BY 4.0",
            detail: "Correction confidence trained on English typing examples from Katri Leino’s Aalto ITE dataset.",
            icon: "keyboard",
            url: URL(string: "https://doi.org/10.5281/zenodo.12528163")!
        ),
        OpenSourceLibrary(
            id: "tatoeba",
            name: "Tatoeba",
            license: "CC BY 2.0 FR",
            detail: "Word statistics and neural context scoring for keyboard suggestions, trained on English sentences.",
            icon: "text.word.spacing",
            url: URL(string: "https://tatoeba.org")!
        ),
    ]
}
