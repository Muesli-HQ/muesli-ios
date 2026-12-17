import XCTest
@testable import Muesli

final class CustomLLMBackendTests: XCTestCase {
    private func resolved(_ value: String, _ format: CustomLLMFormat = .openAI) -> String? {
        CustomLLMEndpoint.url(from: value, format: format)?.absoluteString
    }

    // MARK: Endpoint, same rules as the Mac's resolveEndpointURL

    func testOpenAIEndpointCompletesABareHostOrBasePath() {
        XCTAssertEqual(resolved("https://studio.example.ts.net"), "https://studio.example.ts.net/v1/chat/completions")
        XCTAssertEqual(resolved("https://studio.example.ts.net/v1"), "https://studio.example.ts.net/v1/chat/completions")
        XCTAssertEqual(resolved("  https://studio.example.ts.net/v1/  "), "https://studio.example.ts.net/v1/chat/completions")
        XCTAssertEqual(resolved("https://host.example/api"), "https://host.example/api/v1/chat/completions")
    }

    func testOpenAIEndpointKeepsAPastedFullPath() {
        XCTAssertEqual(resolved("https://studio.example.ts.net/v1/chat/completions"),
                       "https://studio.example.ts.net/v1/chat/completions")
        XCTAssertEqual(resolved("https://host.example/openai/chat/completions"),
                       "https://host.example/openai/chat/completions")
    }

    func testAnthropicEndpointResolvesToMessages() {
        XCTAssertEqual(resolved("https://api.anthropic.com", .anthropic), "https://api.anthropic.com/v1/messages")
        XCTAssertEqual(resolved("https://gateway.example/v1", .anthropic), "https://gateway.example/v1/messages")
        XCTAssertEqual(resolved("https://gateway.example/v1/messages", .anthropic), "https://gateway.example/v1/messages")
        XCTAssertEqual(resolved("https://gateway.example/proxy/messages", .anthropic), "https://gateway.example/proxy/messages")
    }

    func testEndpointKeepsPercentEncodingQueriesAndAcceptsAnUppercaseScheme() {
        XCTAssertEqual(resolved("https://host.example/proxy/team%2Fmodel/v1"),
                       "https://host.example/proxy/team%2Fmodel/v1/chat/completions")
        XCTAssertEqual(resolved("https://studio.example.ts.net/v1?route=local"),
                       "https://studio.example.ts.net/v1/chat/completions?route=local")
        XCTAssertNotNil(resolved("HTTPS://studio.example.ts.net/v1"))
    }

    func testEndpointRejectsEmptyHTTPAndUnparseableValues() {
        for value in ["", "   ", "http://studio.example.ts.net/v1", "studio.example.ts.net/v1", "https://"] {
            XCTAssertNil(resolved(value), value)
            XCTAssertNil(resolved(value, .anthropic), value)
        }
    }

    // MARK: Identity and preferences

    func testBackendUsesTheMacNameAndTelemetryNeverCarriesTheModelName() {
        XCTAssertEqual(MeetingSummaryBackend(rawValue: "custom_llm"), .customLLM)
        XCTAssertEqual(MeetingSummaryBackend.customLLM.label, "Custom LLM")
        XCTAssertEqual(CustomLLMFormat.openAI.label, "OpenAI-compatible")
        XCTAssertEqual(CustomLLMFormat.anthropic.label, "Anthropic Messages")
        XCTAssertEqual(SummaryModelPreset.telemetryIdentifier(for: "private-model-name", backend: .customLLM), "custom")
    }

    func testPreferencesTrimTheEndpointAndModelAndDefaultToOpenAI() {
        let defaults = UserDefaults.standard
        let keys = [MuesliPreferences.customLLMURLKey, MuesliPreferences.customLLMModelKey, MuesliPreferences.customLLMFormatKey]
        let originals = keys.map { defaults.object(forKey: $0) }
        defer {
            for (key, original) in zip(keys, originals) {
                if let original { defaults.set(original, forKey: key) } else { defaults.removeObject(forKey: key) }
            }
        }
        defaults.set("  https://studio.example.ts.net/v1 \n", forKey: MuesliPreferences.customLLMURLKey)
        defaults.set(" some-model ", forKey: MuesliPreferences.customLLMModelKey)
        defaults.removeObject(forKey: MuesliPreferences.customLLMFormatKey)
        XCTAssertEqual(MuesliPreferences.customLLMURL, "https://studio.example.ts.net/v1")
        XCTAssertEqual(MuesliPreferences.summaryModel(for: .customLLM), "some-model")
        XCTAssertEqual(MuesliPreferences.customLLMFormat, .openAI)
        defaults.set("anthropic", forKey: MuesliPreferences.customLLMFormatKey)
        XCTAssertEqual(MuesliPreferences.customLLMFormat, .anthropic)
    }

    // MARK: Headers, same rules as the Mac

    func testHeadersIgnoreBlankRowsAndRejectReservedDuplicateAndInvalidEntries() throws {
        XCTAssertEqual(try CustomLLMRequestHeaders.validated([
            CustomLLMRequestHeader(name: " X-Route ", value: "lan"), CustomLLMRequestHeader(),
        ]), ["X-Route": "lan"])
        XCTAssertThrowsError(try CustomLLMRequestHeaders.validated([CustomLLMRequestHeader(name: "Authorization", value: "x")])) {
            XCTAssertEqual($0 as? CustomLLMRequestHeaderError, .reservedName("Authorization"))
        }
        XCTAssertThrowsError(try CustomLLMRequestHeaders.validated([CustomLLMRequestHeader(name: "x-api-key", value: "x")]))
        XCTAssertThrowsError(try CustomLLMRequestHeaders.validated([
            CustomLLMRequestHeader(name: "X-A", value: "1"), CustomLLMRequestHeader(name: "x-a", value: "2"),
        ])) { XCTAssertEqual($0 as? CustomLLMRequestHeaderError, .duplicateName("x-a")) }
        XCTAssertThrowsError(try CustomLLMRequestHeaders.validated([CustomLLMRequestHeader(name: "Bad Name", value: "1")]))
        XCTAssertThrowsError(try CustomLLMRequestHeaders.validated([CustomLLMRequestHeader(name: "", value: "1")])) {
            XCTAssertEqual($0 as? CustomLLMRequestHeaderError, .missingName)
        }
        XCTAssertThrowsError(try CustomLLMRequestHeaders.validated([CustomLLMRequestHeader(name: "X-A", value: "a\nb")]))
        let tooMany = (0...CustomLLMRequestHeaders.maximumCount).map { CustomLLMRequestHeader(name: "X-\($0)", value: "v") }
        XCTAssertThrowsError(try CustomLLMRequestHeaders.validated(tooMany))
    }

    func testHeadersEncodeOnlyNameAndValue() throws {
        let data = try JSONEncoder().encode([CustomLLMRequestHeader(name: "X-Route", value: "lan")])
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [[String: String]])
        XCTAssertEqual(json, [["name": "X-Route", "value": "lan"]])
    }

    // MARK: Requests

    func testOpenAIRequestSendsAuthorizationOnlyWithAKeyAndCarriesExtraHeaders() throws {
        let url = try XCTUnwrap(CustomLLMEndpoint.url(from: "https://studio.example.ts.net/v1", format: .openAI))
        let keyless = try MeetingSummaryClient.chatCompletionsRequest(
            url: url, apiKey: "", model: "m", systemPrompt: "s", userPrompt: "u", extraHeaders: ["X-Route": "lan"])
        XCTAssertNil(keyless.value(forHTTPHeaderField: "Authorization"))
        XCTAssertEqual(keyless.value(forHTTPHeaderField: "X-Route"), "lan")
        let keyed = try MeetingSummaryClient.chatCompletionsRequest(
            url: url, apiKey: "secret", model: "m", systemPrompt: "s", userPrompt: "u", extraHeaders: [:])
        XCTAssertEqual(keyed.value(forHTTPHeaderField: "Authorization"), "Bearer secret")
        XCTAssertEqual(keyed.value(forHTTPHeaderField: "Content-Type"), "application/json")
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(keyed.httpBody)) as? [String: Any])
        XCTAssertEqual(body["model"] as? String, "m")
    }

    func testAnthropicRequestGoesToTheCustomEndpointWithManagedHeaders() throws {
        let url = try XCTUnwrap(CustomLLMEndpoint.url(from: "https://gateway.example", format: .anthropic))
        let request = try MeetingSummaryClient.anthropicMessagesRequest(
            url: url, model: "m", apiKey: "secret", systemPrompt: "s", userPrompt: "u", maxTokens: 1024,
            extraHeaders: ["X-Route": "lan"])
        XCTAssertEqual(request.url?.absoluteString, "https://gateway.example/v1/messages")
        XCTAssertEqual(request.value(forHTTPHeaderField: "x-api-key"), "secret")
        XCTAssertEqual(request.value(forHTTPHeaderField: "anthropic-version"), "2023-06-01")
        XCTAssertEqual(request.value(forHTTPHeaderField: "X-Route"), "lan")
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(request.httpBody)) as? [String: Any])
        XCTAssertEqual(body["system"] as? String, "s")
        XCTAssertEqual(body["max_tokens"] as? Int, 1024)
    }

    func testAnthropicTextUsesTheCustomLabelInErrors() {
        let interrupted = Data(#"{"stop_reason":"max_tokens","content":[{"type":"text","text":"x"}]}"#.utf8)
        XCTAssertThrowsError(try MeetingSummaryClient.anthropicText(interrupted, label: "Custom LLM")) {
            XCTAssertTrue(($0 as? LocalizedError)?.errorDescription?.hasPrefix("Custom LLM") == true)
        }
        let done = Data(#"{"stop_reason":"end_turn","content":[{"type":"text","text":" notes "}]}"#.utf8)
        XCTAssertEqual(try MeetingSummaryClient.anthropicText(done, label: "Custom LLM"), "notes")
    }

    func testCustomLLMRequestsWaitForLocalNetworkAccess() {
        XCTAssertTrue(MeetingSummaryClient.customLLMSessionConfiguration().waitsForConnectivity)
        XCTAssertFalse(ChatGPTResponsesTransport.sessionConfiguration(streaming: false).waitsForConnectivity)
    }

    // MARK: Errors

    func testConnectionGuidanceExplainsTLSFailuresWithoutTheEndpoint() {
        let error = MeetingSummaryError.requestFailed(
            backend: "Custom LLM", underlying: URLError(.serverCertificateUntrusted))
        let text = error.errorDescription ?? ""
        XCTAssertTrue(text.contains("certificate could not be verified"), text)
        XCTAssertFalse(text.contains("http"), text)
        XCTAssertNil(CustomLLMConnectionGuidance.message(for: URLError(.timedOut)))
    }

    func testSummarizeRefusesBeforeAnyRequestWhenSettingsAreIncomplete() async {
        await assertRefused(CustomLLMSettings(url: ""), model: "m", message: "Invalid custom URL")
        await assertRefused(CustomLLMSettings(url: "http://studio.example.ts.net/v1"), model: "m", message: "Invalid custom URL")
        await assertRefused(CustomLLMSettings(url: "https://studio.example.ts.net/v1"), model: "", message: "No model selected")
        await assertRefused(CustomLLMSettings(url: "https://gateway.example", format: .anthropic), model: "m",
                            message: "Enter an API key")
        await assertRefused(CustomLLMSettings(url: "https://studio.example.ts.net/v1",
                                              headers: [CustomLLMRequestHeader(name: "Host", value: "x")]),
                            model: "m", message: "Host is managed by Muesli")
    }

    private func assertRefused(
        _ settings: CustomLLMSettings, model: String, message: String,
        file: StaticString = #filePath, line: UInt = #line
    ) async {
        let configuration = MeetingSummaryConfiguration(
            backend: .customLLM, model: model, template: .general, apiKey: "", customLLM: settings)
        do {
            _ = try await MeetingSummaryClient.summarize(transcript: "hello", meetingTitle: "t", configuration: configuration)
            XCTFail("expected a refusal", file: file, line: line)
        } catch let MeetingSummaryError.backendFailed(backend, statusCode, text) {
            XCTAssertEqual(backend, "Custom LLM", file: file, line: line)
            XCTAssertNil(statusCode, file: file, line: line)
            XCTAssertTrue(text.contains(message), text, file: file, line: line)
        } catch {
            XCTFail("wrong error: \(error)", file: file, line: line)
        }
    }
}

final class CustomLLMRedactionTests: XCTestCase {
    func testServerErrorTextLosesTheKeyHeaderValuesAndEndpoint() {
        let body = "bad key sk-live-123456 for https://studio.example.ts.net/v1/chat/completions (studio.example.ts.net) token=hdr-secret-99"
        let text = MeetingSummaryClient.redacted(body, secrets: [
            "sk-live-123456", "https://studio.example.ts.net/v1/chat/completions", "studio.example.ts.net", "hdr-secret-99",
        ])
        XCTAssertEqual(text, "bad key [redacted] for [redacted] ([redacted]) token=[redacted]")
    }

    func testRedactionSkipsEmptyAndVeryShortValues() {
        XCTAssertEqual(MeetingSummaryClient.redacted("model not found", secrets: ["", "  ", "a", "not"]), "model not found")
    }
}

final class CustomLLMDraftTests: XCTestCase {
    private let complete = CustomLLMDraft(url: "https://studio.example.ts.net/v1", model: "qwen")

    func testSaveIsBlockedUntilTheRequiredFieldsAreFilledInFieldOrder() {
        XCTAssertEqual(CustomLLMDraft().saveBlocker, "Enter an HTTPS endpoint.")
        XCTAssertEqual(CustomLLMDraft(url: "http://studio.example.ts.net/v1", model: "m").saveBlocker,
                       "Enter an HTTPS endpoint.")
        XCTAssertEqual(CustomLLMDraft(url: "https://studio.example.ts.net/v1").saveBlocker, "Enter a model.")
        XCTAssertEqual(CustomLLMDraft(url: "https://gateway.example", format: .anthropic, model: "m").saveBlocker,
                       "Enter an API key for Anthropic Messages.")
        var badHeader = complete
        badHeader.headers = [CustomLLMRequestHeader(name: "Authorization", value: "x")]
        XCTAssertEqual(badHeader.saveBlocker, "Authorization is managed by Muesli and cannot be overridden.")
        XCTAssertNil(complete.saveBlocker)
        XCTAssertNil(CustomLLMDraft(url: "https://gateway.example", format: .anthropic, apiKey: "k", model: "m").saveBlocker)
    }

    func testWhitespaceAndBlankHeaderRowsAreNotUnsavedChanges() {
        var edited = complete
        edited.url = "  https://studio.example.ts.net/v1 "
        edited.model = "qwen\n"
        edited.headers = [CustomLLMRequestHeader()]
        XCTAssertFalse(edited.hasChanges(from: complete))
    }

    func testRealEditsAreUnsavedChanges() {
        for change in [
            { (d: inout CustomLLMDraft) in d.url = "https://other.example/v1" },
            { (d: inout CustomLLMDraft) in d.format = .anthropic },
            { (d: inout CustomLLMDraft) in d.apiKey = "k" },
            { (d: inout CustomLLMDraft) in d.model = "llama" },
            { (d: inout CustomLLMDraft) in d.headers = [CustomLLMRequestHeader(name: "X-Route", value: "lan")] },
        ] {
            var edited = complete
            change(&edited)
            XCTAssertTrue(edited.hasChanges(from: complete))
        }
    }

    func testNormalizedTrimsFieldsAndDropsBlankHeaderRows() {
        let draft = CustomLLMDraft(url: " https://h.example/v1 ", apiKey: " k ",
                                   headers: [CustomLLMRequestHeader(name: " X-A ", value: "v"), CustomLLMRequestHeader()],
                                   model: " m ")
        let value = draft.normalized
        XCTAssertEqual(value.url, "https://h.example/v1")
        XCTAssertEqual(value.apiKey, "k")
        XCTAssertEqual(value.model, "m")
        XCTAssertEqual(value.headers.map(\.name), ["X-A"])
    }
}

final class CustomLLMDraftSaveTests: XCTestCase {
    private struct WriteFailed: Error {}

    /// An in-memory secret store whose header write can be made to fail.
    private final class Secrets {
        var apiKey = "old-key"
        var headers = [CustomLLMRequestHeader(name: "X-Old", value: "1")]
        var failHeaderWrite = false

        var store: CustomLLMSecretStore {
            CustomLLMSecretStore(
                loadAPIKey: { self.apiKey },
                saveAPIKey: { self.apiKey = $0 },
                loadHeaders: { self.headers },
                saveHeaders: {
                    if self.failHeaderWrite { throw WriteFailed() }
                    self.headers = $0
                })
        }
    }

    private func makeDefaults() -> UserDefaults {
        let suite = "CustomLLMDraftSaveTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        addTeardownBlock { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        defaults.set("https://old.example/v1", forKey: MuesliPreferences.customLLMURLKey)
        defaults.set("old-model", forKey: MuesliPreferences.customLLMModelKey)
        return defaults
    }

    private let draft = CustomLLMDraft(url: "https://new.example/v1", apiKey: "new-key",
                                       headers: [CustomLLMRequestHeader(name: "X-New", value: "2")], model: "new-model")

    func testAFailedHeaderWriteRestoresTheOldKeyAndKeepsTheOldServer() {
        let secrets = Secrets()
        secrets.failHeaderWrite = true
        let defaults = makeDefaults()
        XCTAssertThrowsError(try draft.save(defaults: defaults, secrets: secrets.store))
        XCTAssertEqual(secrets.apiKey, "old-key")
        XCTAssertEqual(secrets.headers.map(\.name), ["X-Old"])
        XCTAssertEqual(defaults.string(forKey: MuesliPreferences.customLLMURLKey), "https://old.example/v1")
        XCTAssertEqual(defaults.string(forKey: MuesliPreferences.customLLMModelKey), "old-model")
    }

    func testASuccessfulSaveWritesEveryField() throws {
        let secrets = Secrets()
        let defaults = makeDefaults()
        try draft.save(defaults: defaults, secrets: secrets.store)
        XCTAssertEqual(secrets.apiKey, "new-key")
        XCTAssertEqual(secrets.headers.map(\.name), ["X-New"])
        XCTAssertEqual(defaults.string(forKey: MuesliPreferences.customLLMURLKey), "https://new.example/v1")
        XCTAssertEqual(defaults.string(forKey: MuesliPreferences.customLLMModelKey), "new-model")
        XCTAssertEqual(defaults.string(forKey: MuesliPreferences.customLLMFormatKey), "openai")
    }

    func testReloadedHeadersWithNewIdsAreNotAnUnsavedChange() {
        let saved = CustomLLMDraft(url: "https://h.example/v1", headers: [CustomLLMRequestHeader(name: "X-A", value: "1")], model: "m")
        var reloaded = saved
        reloaded.headers = [CustomLLMRequestHeader(name: "X-A", value: "1")]
        XCTAssertNotEqual(reloaded, saved)
        XCTAssertFalse(reloaded.hasChanges(from: saved))
    }
}
