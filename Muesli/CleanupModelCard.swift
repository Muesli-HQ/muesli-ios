import SwiftUI

/// Settings card for the cleanup model, in the same layout as the
/// transcription model cards.
struct CleanupModelCard: View {
    private var store: CleanupModelStore { .shared }
    @State private var isRemoveConfirmationPresented = false

    var body: some View {
        VStack(alignment: .leading, spacing: MuesliTheme.spacing12) {
            Text("Optional pass after transcription that removes filler words, follows spoken corrections, formats lists, and fixes obvious dictation errors. Turn it on in Keyboard and Voice Notes.")
                .font(MuesliTheme.caption())
                .foregroundStyle(MuesliTheme.textSecondary)
                .fixedSize(horizontal: false, vertical: true)

            ModelCard(
                title: store.release.name,
                size: Self.size(store.release.totalBytes),
                description: "Cleans up dictation on this \(DeviceKind.name), so nothing you say leaves it.",
                languagesNote: "Languages: English",
                credits: "Fine-tuned from [Qwen3.5 0.8B](https://huggingface.co/Qwen/Qwen3.5-0.8B) · [Apache 2.0](https://www.apache.org/licenses/LICENSE-2.0)",
                badge: store.state == .ready ? .downloaded : nil,
                logo: { logo },
                controls: { controls }
            )
            .accessibilityIdentifier("model.card.cleanup")
        }
        .confirmationDialog(
            "Delete the cleanup model?",
            isPresented: $isRemoveConfirmationPresented,
            titleVisibility: .visible
        ) {
            Button("Delete", role: .destructive) {
                Task { await store.remove() }
            }
        } message: {
            Text("Cleanup stops until you download it again.")
        }
    }

    private var logo: some View {
        Image(systemName: "wand.and.sparkles")
            .font(.system(size: 20, weight: .semibold))
            .foregroundStyle(MuesliTheme.accent)
            .frame(width: 40, height: 40)
            .background(MuesliTheme.accentSubtle)
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            .accessibilityHidden(true)
    }

    @ViewBuilder
    private var controls: some View {
        switch store.state {
        case .notDownloaded:
            ModelCardButton(title: "Download", systemImage: "arrow.down.circle") {
                store.download()
            }
        case .downloading(let received):
            VStack(alignment: .leading, spacing: MuesliTheme.spacing8) {
                ProgressView(value: store.progress)
                    .tint(MuesliTheme.accent)
                HStack {
                    Text("\(Self.size(received)) of \(Self.size(store.release.totalBytes))")
                        .font(MuesliTheme.caption())
                        .foregroundStyle(MuesliTheme.textSecondary)
                        .monospacedDigit()
                    Spacer()
                    Button("Cancel") { store.cancelDownload() }
                        .font(MuesliTheme.caption())
                        .frame(minHeight: 44)
                }
            }
        case .verifying:
            HStack(spacing: MuesliTheme.spacing8) {
                ProgressView()
                Text("Checking the download…")
                    .font(MuesliTheme.caption())
                    .foregroundStyle(MuesliTheme.textSecondary)
            }
            .frame(minHeight: 44)
        case .ready:
            ModelCardDeleteButton(modelName: store.release.name) {
                isRemoveConfirmationPresented = true
            }
            .accessibilityIdentifier("model.remove.cleanup")
        case .failed(let message):
            VStack(alignment: .leading, spacing: MuesliTheme.spacing8) {
                Text(message)
                    .font(MuesliTheme.caption())
                    .foregroundStyle(MuesliTheme.destructive)
                ModelCardButton(title: "Try again", systemImage: "arrow.clockwise") {
                    store.download()
                }
            }
        }
    }

    private static func size(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }
}
