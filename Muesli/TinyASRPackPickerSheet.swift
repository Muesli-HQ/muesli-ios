import SwiftUI

/// Searchable picker over all 38 TinyASR regional packs (75 languages).
struct TinyASRPackPickerSheet: View {
    @Environment(\.dismiss) private var dismiss
    let selectedPack: TinyASRPack
    let activePack: TinyASRPack?
    let downloadedPacks: Set<TinyASRPack>
    let onSelect: (TinyASRPack) -> Void

    @State private var searchText = ""

    private var filteredPacks: [TinyASRPack] {
        TinyASRPackCatalog.allPacks.filter { $0.matches(query: searchText) }
    }

    private var downloadedFilteredPacks: [TinyASRPack] {
        filteredPacks.filter { downloadedPacks.contains($0) }
    }

    private var availableFilteredPacks: [TinyASRPack] {
        filteredPacks.filter { !downloadedPacks.contains($0) }
    }

    var body: some View {
        NavigationStack {
            List {
                if !downloadedFilteredPacks.isEmpty {
                    Section("Downloaded") {
                        ForEach(downloadedFilteredPacks) { pack in
                            packRow(pack)
                        }
                    }
                }
                Section(downloadedFilteredPacks.isEmpty ? "Language Packs (\(filteredPacks.count))" : "More Packs (\(availableFilteredPacks.count))") {
                    ForEach(downloadedFilteredPacks.isEmpty ? filteredPacks : availableFilteredPacks) { pack in
                        packRow(pack)
                    }
                }
            }
            .navigationTitle("TinyASR Language Packs")
            .navigationBarTitleDisplayMode(.inline)
            .searchable(text: $searchText, placement: .navigationBarDrawer(displayMode: .always), prompt: "Search 75 languages or 38 packs")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
    }

    private func packRow(_ pack: TinyASRPack) -> some View {
        let isActive = activePack?.id == pack.id
        let isDownloaded = downloadedPacks.contains(pack)
        let isSelected = selectedPack.id == pack.id
        return Button {
            onSelect(pack)
            dismiss()
        } label: {
            HStack(alignment: .center, spacing: MuesliTheme.spacing12) {
                Image(systemName: isActive ? "checkmark.circle.fill" : (isDownloaded ? "arrow.down.circle.fill" : "arrow.down.circle"))
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(isActive ? MuesliTheme.success : (isDownloaded ? MuesliTheme.accent : MuesliTheme.textTertiary))
                    .frame(width: 22)

                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: MuesliTheme.spacing8) {
                        Text(pack.title)
                            .font(MuesliTheme.headline())
                            .foregroundStyle(MuesliTheme.textPrimary)
                            .fixedSize(horizontal: false, vertical: true)
                        if isSelected && !isActive {
                            Text("Viewing")
                                .font(MuesliTheme.captionMedium())
                                .foregroundStyle(MuesliTheme.accent)
                        }
                    }
                    Text("\(pack.id) · \(pack.estimatedSizeLabel)")
                        .font(MuesliTheme.caption())
                        .foregroundStyle(MuesliTheme.textTertiary)
                }

                Spacer(minLength: MuesliTheme.spacing8)

                if isActive {
                    Text("Active")
                        .font(MuesliTheme.captionMedium())
                        .foregroundStyle(MuesliTheme.success)
                } else if isDownloaded {
                    Text("Ready")
                        .font(MuesliTheme.captionMedium())
                        .foregroundStyle(MuesliTheme.textSecondary)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("tinyasr.pack.\(pack.id)")
    }
}

enum TinyASRLanguageCodeDisplay {
    static func label(for code: String) -> String {
        switch code {
        case "zh-Hans": return "Chinese (Simplified)"
        case "zh-Hant": return "Chinese (Traditional)"
        case "hi-Deva": return "Hindi (Pure Devanagari)"
        case "mr-Deva": return "Marathi (Pure Devanagari)"
        case "sr": return "Serbian (Cyrillic)"
        case "sr_latn": return "Serbian (Latin)"
        case "no-Bokmål": return "Norwegian (Bokmål)"
        case "no-Nynorsk": return "Norwegian (Nynorsk)"
        case "ja": return "Japanese (Standard)"
        case "ja-Hira": return "Japanese (Hiragana)"
        case "ja-Kana": return "Japanese (Katakana)"
        case "uz-Latn": return "Uzbek (Latin)"
        case "uz-Latin-Russian": return "Uzbek (Mixed)"
        case "uz-Cyrl": return "Uzbek (Cyrillic)"
        case "ku-Kurmanji": return "Kurdish (Kurmanji)"
        case "ku-Sorani": return "Kurdish (Sorani)"
        case "ar": return "Arabic (Standard)"
        case "ar-EG": return "Arabic (Egyptian)"
        case "ar-Levantine": return "Arabic (Levantine)"
        case "ar-Gulf": return "Arabic (Gulf)"
        case "ar-IQ": return "Arabic (Iraqi)"
        case "ar-MA": return "Arabic (Moroccan)"
        case "ar-DZ": return "Arabic (Algerian)"
        case "ar-TN": return "Arabic (Tunisian)"
        case "ar-LY": return "Arabic (Libyan)"
        case "ar-SD": return "Arabic (Sudanese)"
        case "ar-YE": return "Arabic (Yemeni)"
        case "ar-MR": return "Arabic (Mauritanian)"
        default:
            return Locale.current.localizedString(forIdentifier: code) ?? code
        }
    }
}
