import XCTest
@testable import Muesli

final class CustomLLMBackendTests: XCTestCase {
    func testEndpointAppendsChatCompletionsToABaseURL() {
        XCTAssertEqual(
            CustomLLMEndpoint.chatCompletionsURL(from: "https://studio.example.ts.net/v1")?.absoluteString,
            "https://studio.example.ts.net/v1/chat/completions"
        )
        XCTAssertEqual(
            CustomLLMEndpoint.chatCompletionsURL(from: "  https://studio.example.ts.net/v1/  ")?.absoluteString,
            "https://studio.example.ts.net/v1/chat/completions"
        )
        XCTAssertEqual(
            CustomLLMEndpoint.chatCompletionsURL(from: "https://studio.example.ts.net")?.absoluteString,
            "https://studio.example.ts.net/chat/completions"
        )
    }

    func testEndpointAcceptsAPastedFullPathWithoutDoublingIt() {
        XCTAssertEqual(
            CustomLLMEndpoint.chatCompletionsURL(from: "https://studio.example.ts.net/v1/chat/completions")?.absoluteString,
            "https://studio.example.ts.net/v1/chat/completions"
        )
    }

    func testEndpointKeepsPercentEncodedPathSegments() {
        XCTAssertEqual(
            CustomLLMEndpoint.chatCompletionsURL(from: "https://host.example/proxy/team%2Fmodel/v1")?.absoluteString,
            "https://host.example/proxy/team%2Fmodel/v1/chat/completions"
        )
    }

    func testEndpointAcceptsAnUppercaseScheme() {
        XCTAssertNotNil(CustomLLMEndpoint.chatCompletionsURL(from: "HTTPS://studio.example.ts.net/v1"))
    }

    func testEndpointKeepsAQueryOnTheURL() {
        XCTAssertEqual(
            CustomLLMEndpoint.chatCompletionsURL(from: "https://studio.example.ts.net/v1?route=local")?.absoluteString,
            "https://studio.example.ts.net/v1/chat/completions?route=local"
        )
    }

    func testEndpointRejectsEmptyNonHTTPSAndUnparseableValues() {
        XCTAssertNil(CustomLLMEndpoint.chatCompletionsURL(from: ""))
        XCTAssertNil(CustomLLMEndpoint.chatCompletionsURL(from: "   "))
        XCTAssertNil(CustomLLMEndpoint.chatCompletionsURL(from: "http://studio.example.ts.net/v1"))
        XCTAssertNil(CustomLLMEndpoint.chatCompletionsURL(from: "studio.example.ts.net/v1"))
        XCTAssertNil(CustomLLMEndpoint.chatCompletionsURL(from: "https://"))
    }

    func testBackendIdentityAndTelemetryNeverCarryTheModelName() {
        XCTAssertEqual(MeetingSummaryBackend(rawValue: "custom_llm"), .customLLM)
        XCTAssertEqual(MeetingSummaryBackend.customLLM.label, "Custom server")
        XCTAssertEqual(
            SummaryModelPreset.telemetryIdentifier(for: "private-model-name", backend: .customLLM),
            "custom"
        )
    }

    func testRequestSendsAuthorizationOnlyWhenAKeyIsSet() throws {
        let url = try XCTUnwrap(CustomLLMEndpoint.chatCompletionsURL(from: "https://studio.example.ts.net/v1"))
        let keyless = try MeetingSummaryClient.chatCompletionsRequest(
            url: url, apiKey: "", model: "m", systemPrompt: "s", userPrompt: "u", extraHeaders: [:])
        XCTAssertNil(keyless.value(forHTTPHeaderField: "Authorization"))
        let keyed = try MeetingSummaryClient.chatCompletionsRequest(
            url: url, apiKey: "secret", model: "m", systemPrompt: "s", userPrompt: "u", extraHeaders: [:])
        XCTAssertEqual(keyed.value(forHTTPHeaderField: "Authorization"), "Bearer secret")
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(keyed.httpBody)) as? [String: Any])
        XCTAssertEqual(body["model"] as? String, "m")
    }

    func testPreferencesTrimTheStoredURLAndModel() {
        let defaults = UserDefaults.standard
        let keys = [MuesliPreferences.customLLMBaseURLKey, MuesliPreferences.customLLMModelKey]
        let originals = keys.map { defaults.object(forKey: $0) }
        defer {
            for (key, original) in zip(keys, originals) {
                if let original { defaults.set(original, forKey: key) } else { defaults.removeObject(forKey: key) }
            }
        }
        defaults.set("  https://studio.example.ts.net/v1 \n", forKey: MuesliPreferences.customLLMBaseURLKey)
        defaults.set(" some-model ", forKey: MuesliPreferences.customLLMModelKey)
        XCTAssertEqual(MuesliPreferences.customLLMBaseURL, "https://studio.example.ts.net/v1")
        XCTAssertEqual(MuesliPreferences.summaryModel(for: .customLLM), "some-model")
    }

    func testSummarizeRefusesBeforeAnyRequestWhenTheURLOrModelIsMissing() async {
        await assertNotConfigured(baseURL: "", model: "some-model")
        await assertNotConfigured(baseURL: "http://studio.example.ts.net/v1", model: "some-model")
        await assertNotConfigured(baseURL: "https://studio.example.ts.net/v1", model: "")
    }

    private func assertNotConfigured(
        baseURL: String, model: String, file: StaticString = #filePath, line: UInt = #line
    ) async {
        let configuration = MeetingSummaryConfiguration(
            backend: .customLLM, model: model, template: .general, apiKey: "", baseURL: baseURL)
        do {
            _ = try await MeetingSummaryClient.summarize(transcript: "hello", meetingTitle: "t", configuration: configuration)
            XCTFail("expected missingCredentials", file: file, line: line)
        } catch MeetingSummaryError.missingCredentials(let backend) {
            XCTAssertEqual(backend, .customLLM, file: file, line: line)
        } catch {
            XCTFail("wrong error: \(error)", file: file, line: line)
        }
    }
}
