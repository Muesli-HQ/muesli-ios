import Foundation

enum MeetingSummaryError: Error, LocalizedError {
    case missingCredentials(MeetingSummaryBackend)
    case backendFailed(backend: String, statusCode: Int?, message: String)
    case emptyResponse(String)
    case requestFailed(backend: String, underlying: Error)

    var errorDescription: String? {
        switch self {
        case .missingCredentials(let backend):
            "\(backend.label) is not configured."
        case let .backendFailed(backend, statusCode, message):
            "\(backend) could not generate meeting notes\(statusCode.map { " (HTTP \($0))" } ?? ""). \(message)"
        case .emptyResponse(let backend):
            "\(backend) returned an empty meeting summary."
        case let .requestFailed(backend, underlying):
            if backend == MeetingSummaryBackend.customLLM.label,
               let guidance = CustomLLMConnectionGuidance.message(for: underlying) {
                "\(backend) could not be reached. \(guidance)"
            } else {
                "\(backend) could not be reached. \(underlying.localizedDescription)"
            }
        }
    }
}

enum MeetingSummaryClient {
    static let openRouterAPIKeyAccount = "openrouter_api_key"

    private static let openRouterURL = URL(string: "https://openrouter.ai/api/v1/chat/completions")!
    private static let maxOutputTokens = 16_384
    private static let keychain = KeychainStore(service: "\(MuesliAppConstants.bundleIdentifier).summary")

    static let baseSummaryInstructions = """
    You are a meeting notes assistant. Given a raw meeting transcript, produce concise, professional markdown notes.
    Do not invent facts. Prefer concrete takeaways over filler. Capture owners only when they are actually mentioned.
    Write the notes in the same language as the transcript. If it mixes languages, use the main one.
    This includes the template's section headings: translate them, keeping their order and markdown.
    If a requested section has no content, write "None noted." in that language.
    """

    static let titleInstructions = """
    Generate a short, descriptive meeting title (3-7 words) from this transcript.
    Return only the title text, with no quotes, prefix, or explanation.
    Write the title in the same language as the transcript.
    """

    static func storedAPIKey(for backend: MeetingSummaryBackend) -> String {
        (try? keychain.string(for: "\(backend.rawValue)_api_key")) ?? ""
    }

    static func saveAPIKey(_ apiKey: String, for backend: MeetingSummaryBackend) throws {
        let trimmed = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        let account = "\(backend.rawValue)_api_key"
        if trimmed.isEmpty { try keychain.delete(account: account) }
        else { try keychain.set(trimmed, for: account) }
    }

    private static let customLLMHeadersAccount = "custom_llm_headers"

    /// Headers can carry credentials, so they live in the Keychain with the API keys.
    static func storedCustomLLMHeaders() -> [CustomLLMRequestHeader] {
        guard let json = try? keychain.string(for: customLLMHeadersAccount),
              let headers = try? JSONDecoder().decode([CustomLLMRequestHeader].self, from: Data(json.utf8))
        else { return [] }
        return headers
    }

    static func saveCustomLLMHeaders(_ headers: [CustomLLMRequestHeader]) throws {
        guard !headers.isEmpty else {
            try keychain.delete(account: customLLMHeadersAccount)
            return
        }
        let data = try JSONEncoder().encode(headers)
        try keychain.set(String(decoding: data, as: UTF8.self), for: customLLMHeadersAccount)
    }

    static func storedOpenRouterAPIKey() -> String { storedAPIKey(for: .openRouter) }
    static func saveOpenRouterAPIKey(_ key: String) throws { try saveAPIKey(key, for: .openRouter) }

    static func summarize(
        transcript: String,
        meetingTitle: String,
        manualNotesToRetain: String? = nil,
        configuration: MeetingSummaryConfiguration = .current()
    ) async throws -> MeetingSummaryResult {
        // Snapshot the user's choices before the first suspension point. A settings
        // change during generation must not send the title to a different provider.
        let backend = configuration.backend
        let model = configuration.model
        let template = configuration.template
        let apiKey = configuration.apiKey
        let customLLM = configuration.customLLM
        try Task.checkCancellation()
        let notes = try await generate(backend: backend, model: model, apiKey: apiKey, customLLM: customLLM,
            systemPrompt: baseSummaryInstructions,
            userPrompt: summaryPrompt(transcript: transcript, meetingTitle: meetingTitle,
                                      manualNotesToRetain: manualNotesToRetain, template: template), maxTokens: maxOutputTokens)
        try Task.checkCancellation()
        let title: String
        do {
            title = try await generate(backend: backend, model: model, apiKey: apiKey, customLLM: customLLM,
                systemPrompt: titleInstructions, userPrompt: String(transcript.prefix(6000)) + optionalNotesSection(header: "Written notes:", notes: manualNotesToRetain), maxTokens: 1024)
                .trimmingCharacters(in: .whitespacesAndNewlines.union(.init(charactersIn: "\"")))
        } catch {
            try Task.checkCancellation()
            if error is CancellationError { throw error }
            title = meetingTitle
        }
        try Task.checkCancellation()
        return MeetingSummaryResult(notes: notes, title: title.isEmpty ? meetingTitle : title, backend: backend, model: model)
    }

    static func failureNotes(
        transcript: String,
        meetingTitle: String,
        error: Error,
        manualNotes: String? = nil
    ) -> String {
        let writtenNotesSection = optionalNotesSection(
            header: "## Written Notes",
            notes: manualNotes,
            separatesHeaderAndBody: true
        )
        return """
        ## Summary failed

        Meeting: \(meetingTitle)

        Muesli could not generate structured meeting notes.

        \(error.localizedDescription)
        \(writtenNotesSection)

        ## Raw Transcript

        \(transcript)
        """
    }

    private static func generate(backend: MeetingSummaryBackend, model: String, apiKey: String, customLLM: CustomLLMSettings,
                                 systemPrompt: String, userPrompt: String, maxTokens: Int) async throws -> String {
        try Task.checkCancellation()
        if backend == .chatGPT {
            return try await callChatGPT(systemPrompt: systemPrompt, userPrompt: userPrompt, model: model)
        }
        if backend == .customLLM {
            return try await generateWithCustomLLM(settings: customLLM, model: model, apiKey: apiKey,
                systemPrompt: systemPrompt, userPrompt: userPrompt, maxTokens: maxTokens)
        }
        guard !apiKey.isEmpty else { throw MeetingSummaryError.missingCredentials(backend) }
        if backend == .openRouter {
            return try await callChatCompletions(url: openRouterURL, backend: backend.label, apiKey: apiKey,
                model: model, systemPrompt: systemPrompt, userPrompt: userPrompt, maxTokens: maxTokens,
                extraHeaders: ["X-OpenRouter-Title": "Muesli"])
        }
        let limit: Int
        if backend == .anthropic {
            let metadataSession = URLSession(configuration: ChatGPTResponsesTransport.sessionConfiguration())
            defer { metadataSession.invalidateAndCancel() }
            limit = try await AnthropicSummaryPolicy.maximum(model: model, apiKey: apiKey, session: metadataSession)
        } else {
            limit = maxTokens
        }
        let streaming = backend == .anthropic && limit > 21_333
        let session = URLSession(configuration: ChatGPTResponsesTransport.sessionConfiguration(streaming: streaming))
        defer { session.invalidateAndCancel() }
        let request = try publicAPIRequest(backend: backend, model: model, apiKey: apiKey,
                                          systemPrompt: systemPrompt, userPrompt: userPrompt, maxTokens: limit)
        if streaming {
            let (bytes, response) = try await session.bytes(for: request)
            guard (response as? HTTPURLResponse)?.statusCode == 200 else {
                throw MeetingSummaryError.backendFailed(backend: backend.label, statusCode: (response as? HTTPURLResponse)?.statusCode,
                                                       message: "Check your API key and model access, then retry.")
            }
            var stream = AnthropicSummaryStream()
            for try await line in bytes.lines {
                try Task.checkCancellation()
                try stream.consume(line: line)
                if stream.finished { break }
            }
            try Task.checkCancellation()
            return try stream.result()
        }
        let (data, response) = try await session.data(for: request)
        try Task.checkCancellation()
        try validateHTTPResponse(response, data: data, backend: backend.label)
        return try publicAPIText(data, backend: backend)
    }

    /// Same checks and order as the Mac's Custom LLM backend. The API key command is Mac-only.
    private static func generateWithCustomLLM(settings: CustomLLMSettings, model: String, apiKey: String,
                                              systemPrompt: String, userPrompt: String, maxTokens: Int) async throws -> String {
        let label = MeetingSummaryBackend.customLLM.label
        let format = settings.format
        guard let url = CustomLLMEndpoint.url(from: settings.url, format: format) else {
            throw MeetingSummaryError.backendFailed(backend: label, statusCode: nil,
                message: "Invalid custom URL. Enter an HTTPS endpoint in Settings.")
        }
        guard !model.isEmpty else {
            throw MeetingSummaryError.backendFailed(backend: label, statusCode: nil,
                message: "No model selected. Enter a model in Settings.")
        }
        if format.requiresAPIKey && apiKey.isEmpty {
            throw MeetingSummaryError.backendFailed(backend: label, statusCode: nil,
                message: "Enter an API key for the selected Custom LLM format.")
        }
        let extraHeaders: [String: String]
        do {
            extraHeaders = try CustomLLMRequestHeaders.validated(settings.headers)
        } catch {
            throw MeetingSummaryError.backendFailed(backend: label, statusCode: nil, message: error.localizedDescription)
        }
        // A server may echo the key, a header or its own address in an error body. That text is shown and
        // saved with the meeting, so these values are blanked out of it.
        let secrets = [apiKey, settings.url, url.absoluteString, url.host ?? ""] + Array(extraHeaders.values)

        switch format {
        case .openAI:
            return try await callChatCompletions(url: url, backend: label, apiKey: apiKey, model: model,
                systemPrompt: systemPrompt, userPrompt: userPrompt, maxTokens: maxTokens,
                extraHeaders: extraHeaders, waitsForConnectivity: true, redacting: secrets)
        case .anthropic:
            let request = try anthropicMessagesRequest(url: url, model: model, apiKey: apiKey,
                systemPrompt: systemPrompt, userPrompt: userPrompt, maxTokens: maxTokens, extraHeaders: extraHeaders)
            do {
                let session = URLSession(configuration: customLLMSessionConfiguration())
                defer { session.invalidateAndCancel() }
                let (data, response) = try await session.data(for: request)
                try Task.checkCancellation()
                try validateHTTPResponse(response, data: data, backend: label, redacting: secrets)
                return try anthropicText(data, label: label)
            } catch {
                try Task.checkCancellation()
                if error is CancellationError || error is MeetingSummaryError { throw error }
                throw MeetingSummaryError.requestFailed(backend: label, underlying: error)
            }
        }
    }

    /// A server on the local network triggers iOS's local network prompt on first use, and the first
    /// connection can fail before the user answers it. Waiting for connectivity lets the request go
    /// through once access is allowed instead of saving a failed summary. The resource timeout still caps it.
    static func customLLMSessionConfiguration() -> URLSessionConfiguration {
        let configuration = ChatGPTResponsesTransport.sessionConfiguration(streaming: false)
        configuration.waitsForConnectivity = true
        return configuration
    }

    static func publicAPIRequest(backend: MeetingSummaryBackend, model: String, apiKey: String,
                                 systemPrompt: String, userPrompt: String, maxTokens: Int) throws -> URLRequest {
        if backend == .anthropic {
            return try anthropicMessagesRequest(url: URL(string: "https://api.anthropic.com/v1/messages")!, model: model,
                apiKey: apiKey, systemPrompt: systemPrompt, userPrompt: userPrompt, maxTokens: maxTokens, extraHeaders: [:])
        }
        var request = URLRequest(url: URL(string: "https://api.openai.com/v1/responses")!)
        request.httpMethod = "POST"
        request.timeoutInterval = 300
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        // Avoid arbitrary output caps consuming a reasoning model's whole budget.
        let body: [String: Any] = ["model": model, "store": false, "instructions": systemPrompt, "input": userPrompt]
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        return request
    }

    static func anthropicMessagesRequest(url: URL, model: String, apiKey: String, systemPrompt: String,
                                         userPrompt: String, maxTokens: Int, extraHeaders: [String: String]) throws -> URLRequest {
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = maxTokens > 21_333 ? 120 : 300
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        // Extra headers go first so they can never replace the ones Muesli manages (they are also validated).
        for (key, value) in extraHeaders {
            request.setValue(value, forHTTPHeaderField: key)
        }
        request.setValue(apiKey, forHTTPHeaderField: "x-api-key")
        request.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
        let body: [String: Any] = ["model": model, "max_tokens": maxTokens, "stream": maxTokens > 21_333, "system": systemPrompt,
                                   "messages": [["role": "user", "content": userPrompt]]]
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        return request
    }

    static func anthropicText(_ data: Data, label: String) throws -> String {
        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw MeetingSummaryError.emptyResponse(label)
        }
        guard ["end_turn", "stop_sequence"].contains(json["stop_reason"] as? String ?? "") else {
            throw MeetingSummaryError.backendFailed(backend: label, statusCode: nil, message: "The summary was interrupted. Please retry.")
        }
        let text = (json["content"] as? [[String: Any]] ?? []).filter { $0["type"] as? String == "text" }
            .compactMap { $0["text"] as? String }.joined(separator: "\n")
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw MeetingSummaryError.emptyResponse(label) }
        return trimmed
    }

    static func publicAPIText(_ data: Data, backend: MeetingSummaryBackend) throws -> String {
        if backend == .anthropic { return try anthropicText(data, label: backend.label) }
        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw MeetingSummaryError.emptyResponse(backend.label)
        }
        guard json["status"] as? String == "completed" else {
            throw MeetingSummaryError.backendFailed(backend: backend.label, statusCode: nil, message: "The summary was interrupted. Please retry.")
        }
        let text = SummaryResponseStream.outputText(json)
        guard let trimmed = text?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            throw MeetingSummaryError.emptyResponse(backend.label)
        }
        return trimmed
    }

    private static func summaryPrompt(
        transcript: String,
        meetingTitle: String,
        manualNotesToRetain: String?,
        template: MeetingTemplateChoice
    ) -> String {
        let manualNotesSection = optionalNotesSection(
            header: "User-written notes to retain:",
            notes: manualNotesToRetain
        )
        return """
        Meeting title: \(meetingTitle)

        Meeting note template: \(template.label)

        Template guidance:
        \(template.instructions)
        \(manualNotesSection)

        Raw transcript:
        \(transcript)
        """
    }

    private static func optionalNotesSection(
        header: String,
        notes: String?,
        separatesHeaderAndBody: Bool = false
    ) -> String {
        let trimmedNotes = notes?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !trimmedNotes.isEmpty else { return "" }
        let separator = separatesHeaderAndBody ? "\n\n" : "\n"
        return """

        \(header)\(separator)\(trimmedNotes)
        """
    }

    private static func callChatCompletions(
        url: URL,
        backend: String,
        apiKey: String,
        model: String,
        systemPrompt: String,
        userPrompt: String,
        maxTokens: Int,
        extraHeaders: [String: String],
        waitsForConnectivity: Bool = false,
        redacting secrets: [String] = []
    ) async throws -> String {
        let request = try chatCompletionsRequest(url: url, apiKey: apiKey, model: model,
            systemPrompt: systemPrompt, userPrompt: userPrompt, extraHeaders: extraHeaders)
        do {
            let session = URLSession(configuration: waitsForConnectivity
                ? customLLMSessionConfiguration()
                : ChatGPTResponsesTransport.sessionConfiguration(streaming: false))
            defer { session.invalidateAndCancel() }
            let (data, response) = try await session.data(for: request)
            try Task.checkCancellation()
            try validateHTTPResponse(response, data: data, backend: backend, redacting: secrets)
            guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let text = extractChatCompletionsText(from: json),
                  !text.isEmpty else {
                throw MeetingSummaryError.emptyResponse(backend)
            }
            return text
        } catch {
            try Task.checkCancellation()
            if error is CancellationError { throw error }
            if error is MeetingSummaryError {
                throw error
            }
            throw MeetingSummaryError.requestFailed(backend: backend, underlying: error)
        }
    }

    static func chatCompletionsRequest(url: URL, apiKey: String, model: String, systemPrompt: String,
                                       userPrompt: String, extraHeaders: [String: String]) throws -> URLRequest {
        let body: [String: Any] = [
            "model": model,
            "messages": [
                ["role": "system", "content": systemPrompt],
                ["role": "user", "content": userPrompt],
            ],
        ]
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 300
        // Extra headers go first so they can never replace the ones Muesli manages.
        for (key, value) in extraHeaders {
            request.setValue(value, forHTTPHeaderField: key)
        }
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if !apiKey.isEmpty {
            request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        }
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        return request
    }

    private static func callChatGPT(systemPrompt: String, userPrompt: String, model: String) async throws -> String {
        let (token, accountID) = try await ChatGPTAuthManager.shared.validAccessToken()
        try Task.checkCancellation()
        let body: [String: Any] = ["model": model, "store": false, "stream": true, "instructions": systemPrompt,
            "input": [["role": "user", "content": [["type": "input_text", "text": userPrompt]]]] as [[String: Any]]]
        let request = try ChatGPTResponsesTransport.makeRequest(body: body, token: token, accountID: accountID)
        let session = URLSession(configuration: ChatGPTResponsesTransport.sessionConfiguration())
        defer { session.invalidateAndCancel() }
        let (bytes, response) = try await session.bytes(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else {
            throw MeetingSummaryError.backendFailed(backend: "ChatGPT", statusCode: (response as? HTTPURLResponse)?.statusCode,
                                                   message: "Please check your ChatGPT access and try again.")
        }
        var stream = SummaryResponseStream()
        for try await line in bytes.lines {
            try Task.checkCancellation()
            try stream.consume(line: line)
            if stream.completedText != nil { break }
        }
        try Task.checkCancellation()
        return try stream.result()
    }

    private static func validateHTTPResponse(_ response: URLResponse, data: Data, backend: String,
                                             redacting secrets: [String] = []) throws {
        guard let httpResponse = response as? HTTPURLResponse else {
            throw MeetingSummaryError.backendFailed(backend: backend, statusCode: nil, message: "Invalid server response.")
        }
        guard (200..<300).contains(httpResponse.statusCode) else {
            let message = extractErrorMessage(from: data)
                ?? String(data: data, encoding: .utf8)
                ?? HTTPURLResponse.localizedString(forStatusCode: httpResponse.statusCode)
            throw MeetingSummaryError.backendFailed(
                backend: backend,
                statusCode: httpResponse.statusCode,
                message: String(redacted(message, secrets: secrets).prefix(800))
            )
        }
    }

    /// Replaces each secret with a placeholder before the text is shown or saved. Redacts before any
    /// truncation, and longest first, so a URL is removed whole rather than leaving its path around a
    /// redacted host. Values under 4 characters are skipped; they would mangle ordinary words.
    static func redacted(_ text: String, secrets: [String]) -> String {
        let values = Set(secrets.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { $0.count >= 4 })
        return values.sorted { $0.count > $1.count }.reduce(text) {
            $0.replacingOccurrences(of: $1, with: "[redacted]")
        }
    }

    static func extractChatCompletionsText(from payload: [String: Any]) -> String? {
        let choices = payload["choices"] as? [[String: Any]] ?? []
        guard choices.first?["finish_reason"] as? String == "stop",
              let message = choices.first?["message"] as? [String: Any] else { return nil }
        if let content = message["content"] as? String {
            return content.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if let content = message["content"] as? [[String: Any]] {
            let parts = content.compactMap { entry -> String? in
                guard (entry["type"] as? String) == "text",
                      let text = entry["text"] as? String else {
                    return nil
                }
                return text
            }
            return parts.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return nil
    }

    private static func extractErrorMessage(from data: Data) -> String? {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        if let error = json["error"] as? [String: Any] {
            return (error["message"] as? String) ?? (error["code"] as? String) ?? String(describing: error)
        }
        return (json["message"] as? String) ?? (json["detail"] as? String)
    }
}

struct MeetingSummaryResult {
    let notes: String
    let title: String
    let backend: MeetingSummaryBackend
    let model: String
}

struct MeetingSummaryConfiguration {
    let backend: MeetingSummaryBackend
    let model: String
    let template: MeetingTemplateChoice
    let apiKey: String
    var customLLM = CustomLLMSettings()

    static func current() -> Self {
        let backend = MuesliPreferences.meetingSummaryBackend
        let customLLM = backend == .customLLM
            ? CustomLLMSettings(url: MuesliPreferences.customLLMURL, format: MuesliPreferences.customLLMFormat,
                                headers: MeetingSummaryClient.storedCustomLLMHeaders())
            : CustomLLMSettings()
        return Self(backend: backend, model: MuesliPreferences.summaryModel(for: backend),
                    template: MuesliPreferences.meetingTemplate, apiKey: MeetingSummaryClient.storedAPIKey(for: backend),
                    customLLM: customLLM)
    }

    @MainActor
    var isConfigured: Bool {
        switch backend {
        case .chatGPT:
            ChatGPTAuthManager.shared.isAuthenticated
        case .openRouter, .openAI, .anthropic:
            !apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        case .customLLM:
            CustomLLMEndpoint.url(from: customLLM.url, format: customLLM.format) != nil
                && !model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                && (!customLLM.format.requiresAPIKey || !apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
    }
}
