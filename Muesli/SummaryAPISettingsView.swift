import SwiftUI

struct SummaryAPISettingsView: View {
    let backend: MeetingSummaryBackend
    @State private var apiKey: String
    @State private var model: String
    @State private var customLLMHeaders: [CustomLLMRequestHeader]
    @State private var saveError: String?
    @AppStorage(MuesliPreferences.customLLMURLKey) private var customLLMURL = ""
    @AppStorage(MuesliPreferences.customLLMFormatKey) private var customLLMFormat = CustomLLMFormat.openAI.rawValue

    init(backend: MeetingSummaryBackend) {
        self.backend = backend
        _apiKey = State(initialValue: MeetingSummaryClient.storedAPIKey(for: backend))
        _model = State(initialValue: MuesliPreferences.summaryModel(for: backend))
        _customLLMHeaders = State(initialValue: backend == .customLLM ? MeetingSummaryClient.storedCustomLLMHeaders() : [])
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
        .onChange(of: apiKey) { _, value in
            do { try MeetingSummaryClient.saveAPIKey(value, for: backend); saveError = nil }
            catch { saveError = error.localizedDescription }
        }
        .onChange(of: model) { _, value in
            UserDefaults.standard.set(value, forKey: backend.modelPreferenceKey)
        }
        .onChange(of: customLLMHeaders) { _, value in
            do { try MeetingSummaryClient.saveCustomLLMHeaders(value); saveError = nil }
            catch { saveError = error.localizedDescription }
        }
    }

    private var format: CustomLLMFormat { CustomLLMFormat(rawValue: customLLMFormat) ?? .openAI }

    // Same fields, names and order as the Mac's Custom LLM settings. The Mac's API Key Command runs a
    // shell command, which iOS cannot do, so it is left out.
    @ViewBuilder private var customLLMFields: some View {
        VStack(alignment: .leading, spacing: MuesliTheme.spacing8) {
            fieldTitle(icon: "arrow.left.arrow.right", title: "API Format")
            Picker("API Format", selection: $customLLMFormat) {
                ForEach(CustomLLMFormat.allCases) { format in
                    Text(format.label).tag(format.rawValue)
                }
            }
            .pickerStyle(.segmented)
        }
        VStack(alignment: .leading, spacing: MuesliTheme.spacing4) {
            SettingsTextFieldRow(icon: "link", title: "Endpoint", placeholder: format.endpointPlaceholder, text: $customLLMURL)
                .keyboardType(.URL)
            Text(CustomLLMConnectionGuidance.endpointHelp)
                .font(MuesliTheme.caption()).foregroundStyle(.secondary)
        }
        SettingsTextFieldRow(icon: "key", title: "API Key", placeholder: format.apiKeyPlaceholder, text: $apiKey, isSecure: true)
        headersEditor
        SettingsTextFieldRow(icon: "cpu", title: "Model", placeholder: format.modelPlaceholder, text: $model)
    }

    private var headersEditor: some View {
        VStack(alignment: .leading, spacing: MuesliTheme.spacing8) {
            fieldTitle(icon: "list.bullet.rectangle", title: "Headers")
            Text("Optional authentication or routing headers. Stored in the Keychain.")
                .font(MuesliTheme.caption()).foregroundStyle(.secondary)
            ForEach($customLLMHeaders) { $header in
                HStack(spacing: MuesliTheme.spacing8) {
                    headerField("Header name", text: $header.name)
                    headerField("Value", text: $header.value)
                    Button {
                        customLLMHeaders.removeAll { $0.id == header.id }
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
                customLLMHeaders.append(CustomLLMRequestHeader())
            } label: {
                Label("Add Header", systemImage: "plus")
                    .font(MuesliTheme.body())
            }
            .disabled(customLLMHeaders.count >= CustomLLMRequestHeaders.maximumCount)
            if let message = headersValidationMessage {
                Text(message).font(MuesliTheme.callout()).foregroundStyle(.red)
            }
        }
    }

    private var headersValidationMessage: String? {
        do {
            _ = try CustomLLMRequestHeaders.validated(customLLMHeaders)
            return nil
        } catch {
            return error.localizedDescription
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
