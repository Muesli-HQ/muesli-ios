import SwiftUI

struct DictionaryView: View {
    var body: some View {
        NavigationStack {
            ScrollView {
                DictionarySettingsContent()
                    .padding(.horizontal, MuesliTheme.spacing20)
                    .padding(.top, MuesliTheme.spacing24)
                    .padding(.bottom, MuesliTheme.spacing24)
            }
            .background(MuesliTheme.backgroundBase)
            .toolbar(.hidden, for: .navigationBar)
        }
    }
}

struct DictionarySettingsContent: View {
    @AppStorage(MuesliPreferences.fillerWordRemovalKey) private var fillerWordRemoval = true
    @AppStorage(MuesliPreferences.customDictionaryKey) private var customDictionary = true
    @State private var customWords: [CustomWord] = []
    @State private var newKind: CustomWord.Kind = .vocabulary
    @State private var newWord = ""
    @State private var newReplacement = ""
    @State private var dictionaryError: String?

    var body: some View {
        VStack(alignment: .leading, spacing: MuesliTheme.spacing20) {
            header
            cleanupPanel
            dictionaryPanel
        }
        .onAppear(perform: loadCustomWords)
        // Words and shortcuts can arrive from the Mac through iCloud sync.
        .onReceive(NotificationCenter.default.publisher(for: .muesliCKSyncRemoteChanges)) { _ in
            loadCustomWords()
        }
        .onChange(of: fillerWordRemoval) { _, _ in mirrorForKeyboard() }
        .onChange(of: customDictionary) { _, _ in mirrorForKeyboard() }
    }

    /// In-keyboard dictation post-processes in the keyboard process, which
    /// can only read App Group defaults.
    private func mirrorForKeyboard() {
        InKeyboardDictationPreferences.mirrorPostProcessing(
            fillerWordRemoval: fillerWordRemoval,
            customDictionary: customDictionary
        )
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: MuesliTheme.spacing4) {
            Text("Dictionary")
                .font(MuesliTheme.title1())
                .foregroundStyle(MuesliTheme.textPrimary)
            Text("Tune post-processing for names, brands, acronyms, and repeated transcription mistakes.")
                .font(MuesliTheme.callout())
                .foregroundStyle(MuesliTheme.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var cleanupPanel: some View {
        MuesliSurface {
            VStack(alignment: .leading, spacing: MuesliTheme.spacing12) {
                DictionaryToggleRow(
                    icon: "text.word.spacing",
                    title: "Remove Filler Words",
                    detail: "Remove common speech fillers before voice notes and meeting transcripts are saved.",
                    isOn: $fillerWordRemoval
                )
                Divider().overlay(MuesliTheme.surfaceBorder)
                DictionaryToggleRow(
                    icon: "character.book.closed",
                    title: "Use Custom Dictionary",
                    detail: "Apply your word and phrase corrections after local transcription.",
                    isOn: $customDictionary
                )
            }
            .padding(MuesliTheme.spacing16)
        }
    }

    private var dictionaryPanel: some View {
        MuesliSurface {
            VStack(alignment: .leading, spacing: MuesliTheme.spacing16) {
                HStack(alignment: .firstTextBaseline) {
                    VStack(alignment: .leading, spacing: MuesliTheme.spacing4) {
                        Text("Custom Words")
                            .font(MuesliTheme.title3())
                            .foregroundStyle(MuesliTheme.textPrimary)
                        Text("\(customWords.count) saved")
                            .font(MuesliTheme.caption())
                            .foregroundStyle(MuesliTheme.textTertiary)
                    }

                    Spacer()
                }

                VStack(alignment: .leading, spacing: MuesliTheme.spacing8) {
                    Picker("Entry type", selection: $newKind) {
                        Text("Word").tag(CustomWord.Kind.vocabulary)
                        Text("Shortcut").tag(CustomWord.Kind.shortcut)
                    }
                    .pickerStyle(.segmented)
                    TextField(newKind == .shortcut ? "When I say" : "Word or phrase", text: $newWord)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .textFieldStyle(.roundedBorder)
                    if newKind == .shortcut {
                        TextField("Insert", text: $newReplacement, axis: .vertical)
                            .lineLimit(1...4)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .textFieldStyle(.roundedBorder)
                    } else {
                        TextField("Often heard as (optional)", text: $newReplacement)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .textFieldStyle(.roundedBorder)
                    }
                    Button {
                        addCustomWord()
                    } label: {
                        Label("Add Dictionary Entry", systemImage: "plus")
                            .font(MuesliTheme.headline())
                            .frame(maxWidth: .infinity)
                            .frame(height: 44)
                            .foregroundStyle(.white)
                            .background(canAdd ? MuesliTheme.accent : MuesliTheme.surfacePrimary)
                            .clipShape(RoundedRectangle(cornerRadius: MuesliTheme.cornerSmall))
                            .contentShape(RoundedRectangle(cornerRadius: MuesliTheme.cornerSmall))
                    }
                    .buttonStyle(.plain)
                    .disabled(!canAdd)
                }

                if let dictionaryError {
                    Text(dictionaryError)
                        .font(MuesliTheme.caption())
                        .foregroundStyle(MuesliTheme.destructive)
                }

                if customWords.isEmpty {
                    emptyState
                } else {
                    LazyVStack(spacing: MuesliTheme.spacing8) {
                        ForEach(customWords) { customWord in
                            CustomWordRow(customWord: customWord) {
                                removeCustomWord(id: customWord.id)
                            }
                        }
                    }
                }
            }
            .padding(MuesliTheme.spacing16)
        }
    }

    private var emptyState: some View {
        VStack(alignment: .leading, spacing: MuesliTheme.spacing8) {
            Image(systemName: "character.book.closed")
                .font(.system(size: 22, weight: .semibold))
                .foregroundStyle(MuesliTheme.accent)
            Text("No custom entries yet")
                .font(MuesliTheme.headline())
                .foregroundStyle(MuesliTheme.textPrimary)
            Text("Add terms like product names, people, acronyms, or phrases that the model often mishears.")
                .font(MuesliTheme.body())
                .foregroundStyle(MuesliTheme.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(MuesliTheme.spacing16)
        .background(MuesliTheme.surfacePrimary)
        .clipShape(RoundedRectangle(cornerRadius: MuesliTheme.cornerSmall))
    }

    private func loadCustomWords() {
        do {
            customWords = try SharedStore().customWords()
            dictionaryError = nil
        } catch {
            dictionaryError = error.localizedDescription
        }
    }

    private var canAdd: Bool {
        let hasWord = !newWord.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        guard newKind == .shortcut else { return hasWord }
        return hasWord && !newReplacement.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private func addCustomWord() {
        guard canAdd else { return }
        let trimmedWord = newWord.trimmingCharacters(in: .whitespacesAndNewlines)
        let entry: CustomWord
        if newKind == .shortcut {
            // A shortcut's expansion is inserted exactly as typed.
            entry = CustomWord(word: trimmedWord, replacement: newReplacement, kind: .shortcut)
        } else {
            let heardAs = newReplacement.trimmingCharacters(in: .whitespacesAndNewlines)
            entry = CustomWord(word: trimmedWord, aliases: heardAs.isEmpty ? [] : [heardAs], kind: .vocabulary)
        }

        do {
            try SharedStore().addCustomWord(entry)
            newWord = ""
            newReplacement = ""
            loadCustomWords()
        } catch {
            dictionaryError = error.localizedDescription
        }
    }

    private func removeCustomWord(id: UUID) {
        do {
            try SharedStore().removeCustomWord(id: id)
            loadCustomWords()
        } catch {
            dictionaryError = error.localizedDescription
        }
    }
}

private struct DictionaryToggleRow: View {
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

private struct CustomWordRow: View {
    let customWord: CustomWord
    let onDelete: () -> Void

    var body: some View {
        HStack(alignment: .center, spacing: MuesliTheme.spacing12) {
            VStack(alignment: .leading, spacing: MuesliTheme.spacing4) {
                Text(customWord.word)
                    .font(MuesliTheme.headline())
                    .foregroundStyle(MuesliTheme.textPrimary)
                Text(subtitle)
                    .font(MuesliTheme.caption())
                    .foregroundStyle(MuesliTheme.textSecondary)
            }

            Spacer()

            Button(role: .destructive, action: onDelete) {
                Image(systemName: "trash")
                    .font(.system(size: 15, weight: .semibold))
                    .frame(width: 36, height: 36)
                    .foregroundStyle(MuesliTheme.destructive)
                    .muesliGlassButton(cornerRadius: MuesliTheme.cornerMedium, tint: MuesliTheme.destructive)
            }
            .buttonStyle(MuesliPressableButtonStyle())
            .accessibilityLabel("Delete dictionary entry")
        }
        .padding(MuesliTheme.spacing12)
        .background(MuesliTheme.surfacePrimary)
        .clipShape(RoundedRectangle(cornerRadius: MuesliTheme.cornerSmall))
    }

    private var subtitle: String {
        if customWord.kind == .shortcut {
            let expansion = (customWord.replacement ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            return expansion.isEmpty ? "Shortcut: removes this phrase" : "Shortcut: inserts \(expansion)"
        }
        if !customWord.aliases.isEmpty {
            return "Also heard as \(customWord.aliases.joined(separator: ", "))"
        }
        guard let replacement = customWord.replacement,
              !replacement.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              replacement != customWord.word else {
            return "Keep spelling as \(customWord.word)"
        }
        return "Replace with \(replacement)"
    }
}
