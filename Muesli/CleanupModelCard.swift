import SwiftUI

/// Settings card for the cleanup model: what it does, and its download.
struct CleanupModelCard: View {
    private var store: CleanupModelStore { .shared }
    @State private var isRemoveConfirmationPresented = false

    var body: some View {
        VStack(alignment: .leading, spacing: MuesliTheme.spacing12) {
            VStack(alignment: .leading, spacing: MuesliTheme.spacing4) {
                Label("Cleanup", systemImage: "wand.and.sparkles")
                    .font(MuesliTheme.headline())
                    .foregroundStyle(MuesliTheme.textPrimary)
                Text("Optional pass after transcription that removes filler words, follows spoken corrections, formats lists, and fixes obvious dictation errors. Turn it on in Keyboard and Voice Notes.")
                    .font(MuesliTheme.caption())
                    .foregroundStyle(MuesliTheme.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Divider().overlay(MuesliTheme.surfaceBorder)
            VStack(alignment: .leading, spacing: MuesliTheme.spacing4) {
                Text(store.release.name)
                    .font(MuesliTheme.headline())
                    .foregroundStyle(MuesliTheme.textPrimary)
                Text("Fine-tuned from Qwen3.5 0.8B. Runs on this \(DeviceKind.name), so nothing you say leaves it.")
                    .font(MuesliTheme.caption())
                    .foregroundStyle(MuesliTheme.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            status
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

    @ViewBuilder
    private var status: some View {
        switch store.state {
        case .notDownloaded:
            Button("Download · \(Self.size(store.release.totalBytes))", systemImage: "arrow.down.circle") {
                store.download()
            }
            .buttonStyle(.bordered)
            .tint(MuesliTheme.accent)
            .frame(minHeight: 44)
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
            HStack {
                Label("Downloaded · \(Self.size(store.release.totalBytes))", systemImage: "checkmark.circle.fill")
                    .font(MuesliTheme.caption())
                    .foregroundStyle(MuesliTheme.textSecondary)
                Spacer()
                Button("Delete", role: .destructive) { isRemoveConfirmationPresented = true }
                    .font(MuesliTheme.caption())
                    .frame(minHeight: 44)
            }
        case .failed(let message):
            VStack(alignment: .leading, spacing: MuesliTheme.spacing8) {
                Text(message)
                    .font(MuesliTheme.caption())
                    .foregroundStyle(MuesliTheme.destructive)
                Button("Try again", systemImage: "arrow.clockwise") { store.download() }
                    .buttonStyle(.bordered)
                    .tint(MuesliTheme.accent)
                    .frame(minHeight: 44)
            }
        }
    }

    private static func size(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }
}
