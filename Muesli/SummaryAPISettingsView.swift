import SwiftUI

struct SummaryAPISettingsView: View {
    let backend: MeetingSummaryBackend
    @State private var apiKey: String
    @State private var model: String
    @State private var saveError: String?
    // Custom LLM has several fields that only work together, so it edits a draft and saves on demand.
    @State private var customDraft: CustomLLMDraft
    @State private var customSaved: CustomLLMDraft
    @State private var showsSavedConfirmation = false

    init(backend: MeetingSummaryBackend) {
        self.backend = backend
        _apiKey = State(initialValue: MeetingSummaryClient.storedAPIKey(for: backend))
        _model = State(initialValue: MuesliPreferences.summaryModel(for: backend))
        let stored = backend == .customLLM ? CustomLLMDraft.stored() : CustomLLMDraft()
        _customDraft = State(initialValue: stored)
        _customSaved = State(initialValue: stored)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if backend == .customLLM {
                customLLMFields
            } else {
                SettingsTextFieldRow(icon: "key", title: "\(backend.label) API Key", placeholder: "API key", text: $apiKey, isSecure: true)
                SettingsModelPickerRow(icon: "cpu", title: "Model", selection: $model, presets: backend.presets)
            }
            Text(disclosure)
                .font(MuesliTheme.callout()).foregroundStyle(.secondary)
            if let saveError { Text(saveError).font(MuesliTheme.callout()).foregroundStyle(.red) }
        }
        // Single-field backends keep saving as you type.
        .onChange(of: apiKey) { _, value in
            guard backend != .customLLM else { return }
            do { try MeetingSummaryClient.saveAPIKey(value, for: backend); saveError = nil }
            catch { saveError = error.localizedDescription }
        }
        .onChange(of: model) { _, value in
            guard backend != .customLLM else { return }
            UserDefaults.standard.set(value, forKey: backend.modelPreferenceKey)
        }
        // Reloading after Save gives headers new ids, so compare stored values, not draft identity.
        .onChange(of: customDraft) { _, _ in
            if hasUnsavedChanges { showsSavedConfirmation = false }
        }
    }

    private var hasUnsavedChanges: Bool { customDraft.hasChanges(from: customSaved) }

    // Same fields, names and order as the Mac's Custom LLM settings. The Mac's API Key Command runs a
    // shell command, which iOS cannot do, so it is left out.
    @ViewBuilder private var customLLMFields: some View {
        VStack(alignment: .leading, spacing: MuesliTheme.spacing8) {
            fieldTitle(icon: "arrow.left.arrow.right", title: "API Format")
            Picker("API Format", selection: $customDraft.format) {
                ForEach(CustomLLMFormat.allCases) { format in
                    Text(format.label).tag(format)
                }
            }
            .pickerStyle(.segmented)
        }
        VStack(alignment: .leading, spacing: MuesliTheme.spacing4) {
            SettingsTextFieldRow(icon: "link", title: "Endpoint", placeholder: customDraft.format.endpointPlaceholder,
                                 text: $customDraft.url)
                .keyboardType(.URL)
            Text(CustomLLMConnectionGuidance.endpointHelp)
                .font(MuesliTheme.caption()).foregroundStyle(.secondary)
        }
        SettingsTextFieldRow(icon: "key", title: "API Key", placeholder: customDraft.format.apiKeyPlaceholder,
                             text: $customDraft.apiKey, isSecure: true)
        headersEditor
        SettingsTextFieldRow(icon: "cpu", title: "Model", placeholder: customDraft.format.modelPlaceholder,
                             text: $customDraft.model)
        saveSection
    }

    private var saveSection: some View {
        let blocker = customDraft.saveBlocker
        let canSave = hasUnsavedChanges && blocker == nil
        return VStack(alignment: .leading, spacing: MuesliTheme.spacing8) {
            Button(action: saveCustomLLM) {
                Label("Save", systemImage: "checkmark")
                    .font(MuesliTheme.headline())
                    .frame(maxWidth: .infinity)
                    .frame(height: 44)
                    .foregroundStyle(canSave ? .white : MuesliTheme.textTertiary)
                    .muesliProminentGlass(
                        RoundedRectangle(cornerRadius: MuesliTheme.cornerMedium, style: .continuous),
                        tint: canSave ? MuesliTheme.accent : MuesliTheme.surfacePrimary
                    )
                    .contentShape(RoundedRectangle(cornerRadius: MuesliTheme.cornerMedium, style: .continuous))
            }
            .buttonStyle(MuesliPressableButtonStyle())
            .disabled(!canSave)
            .accessibilityIdentifier("customLLM.save")

            Group {
                if showsSavedConfirmation && !hasUnsavedChanges {
                    Label("Saved", systemImage: "checkmark.circle.fill").foregroundStyle(MuesliTheme.success)
                } else if hasUnsavedChanges, let blocker {
                    Label(blocker, systemImage: "exclamationmark.circle").foregroundStyle(MuesliTheme.textSecondary)
                } else if hasUnsavedChanges {
                    Label("Unsaved changes", systemImage: "circle.dashed").foregroundStyle(MuesliTheme.textSecondary)
                }
            }
            .font(MuesliTheme.callout())
            .accessibilityIdentifier("customLLM.saveStatus")
        }
    }

    private func saveCustomLLM() {
        do {
            try customDraft.save()
            let stored = CustomLLMDraft.stored()
            customDraft = stored
            customSaved = stored
            saveError = nil
            showsSavedConfirmation = true
        } catch {
            saveError = error.localizedDescription
        }
    }

    private var headersEditor: some View {
        VStack(alignment: .leading, spacing: MuesliTheme.spacing8) {
            fieldTitle(icon: "list.bullet.rectangle", title: "Headers")
            Text("Optional authentication or routing headers. Stored in the Keychain.")
                .font(MuesliTheme.caption()).foregroundStyle(.secondary)
            ForEach($customDraft.headers) { $header in
                HStack(spacing: MuesliTheme.spacing8) {
                    headerField("Header name", text: $header.name)
                    headerField("Value", text: $header.value)
                    Button {
                        customDraft.headers.removeAll { $0.id == header.id }
                    } label: {
                        Image(systemName: "trash")
                            .foregroundStyle(MuesliTheme.textSecondary)
                            .frame(width: 32, height: 42)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Remove header")
                }
            }
            Button {
                customDraft.headers.append(CustomLLMRequestHeader())
            } label: {
                Label("Add Header", systemImage: "plus")
                    .font(MuesliTheme.body())
            }
            .disabled(customDraft.headers.count >= CustomLLMRequestHeaders.maximumCount)
        }
    }

    private func fieldTitle(icon: String, title: String) -> some View {
        HStack(spacing: MuesliTheme.spacing12) {
            Image(systemName: icon)
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(MuesliTheme.accent)
                .frame(width: 22)
            Text(title)
                .font(MuesliTheme.headline())
                .foregroundStyle(MuesliTheme.textPrimary)
        }
    }

    private func headerField(_ placeholder: String, text: Binding<String>) -> some View {
        TextField(placeholder, text: text)
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
            .font(MuesliTheme.body())
            .foregroundStyle(MuesliTheme.textPrimary)
            .padding(.horizontal, MuesliTheme.spacing12)
            .frame(height: 42)
            .background(MuesliTheme.surfacePrimary)
            .clipShape(RoundedRectangle(cornerRadius: MuesliTheme.cornerSmall))
    }

    private var disclosure: String {
        if backend == .customLLM {
            return "Transcripts are sent only to this endpoint, such as your own server on Tailscale."
        }
        return "Transcripts are sent to \(backend.label) for summaries. API usage is billed separately."
    }
}
