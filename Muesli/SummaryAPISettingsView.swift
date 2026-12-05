import SwiftUI

struct SummaryAPISettingsView: View {
    let backend: MeetingSummaryBackend
    @State private var apiKey: String
    @State private var model: String
    @State private var saveError: String?
    @AppStorage(MuesliPreferences.customLLMBaseURLKey) private var customLLMBaseURL = ""

    init(backend: MeetingSummaryBackend) {
        self.backend = backend
        _apiKey = State(initialValue: MeetingSummaryClient.storedAPIKey(for: backend))
        _model = State(initialValue: MuesliPreferences.summaryModel(for: backend))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if backend == .customLLM {
                customServerFields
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
    }

    @ViewBuilder private var customServerFields: some View {
        SettingsTextFieldRow(icon: "link", title: "Server URL", placeholder: "https://host.example.ts.net/v1", text: $customLLMBaseURL)
            .keyboardType(.URL)
        SettingsTextFieldRow(icon: "cpu", title: "Model", placeholder: "Model name on the server", text: $model)
        SettingsTextFieldRow(icon: "key", title: "API Key (optional)", placeholder: "Bearer token", text: $apiKey, isSecure: true)
    }

    private var disclosure: String {
        if backend == .customLLM {
            return "Any OpenAI-compatible server over https, such as your own on Tailscale. Transcripts are sent only to this address."
        }
        return "Transcripts are sent to \(backend.label) for summaries. API usage is billed separately."
    }
}
