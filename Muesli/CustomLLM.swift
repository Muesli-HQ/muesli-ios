import Foundation

/// The wire format a Custom LLM server speaks. Matches the Mac's `custom_llm_format` values.
enum CustomLLMFormat: String, CaseIterable, Identifiable {
    case openAI = "openai"
    case anthropic = "anthropic"

    var id: String { rawValue }

    var label: String {
        switch self {
        case .openAI: "OpenAI-compatible"
        case .anthropic: "Anthropic Messages"
        }
    }

    /// Anthropic's Messages API always needs a key; an OpenAI-compatible server on a private network may not.
    var requiresAPIKey: Bool { self == .anthropic }

    var endpointPlaceholder: String {
        switch self {
        case .openAI: "https://host.example.ts.net/v1"
        case .anthropic: "https://api.anthropic.com"
        }
    }

    var apiKeyPlaceholder: String {
        switch self {
        case .openAI: "Optional for local servers"
        case .anthropic: "Required for Anthropic API"
        }
    }

    var modelPlaceholder: String {
        switch self {
        case .openAI: "custom-model-id"
        case .anthropic: MeetingSummaryBackend.anthropic.defaultModel
        }
    }

    fileprivate var endpointSuffix: [String] {
        switch self {
        case .openAI: ["v1", "chat", "completions"]
        case .anthropic: ["v1", "messages"]
        }
    }
}

/// Resolves the Custom LLM endpoint the same way the Mac does, but only over https:
/// iOS App Transport Security blocks plain http, and transcripts should not travel in the clear.
enum CustomLLMEndpoint {
    /// Accepts a bare host (`https://host`), a base path (`https://host/v1`) or a pasted full
    /// endpoint, and returns the request URL for `format`.
    static func url(from value: String, format: CustomLLMFormat) -> URL? {
        guard var components = URLComponents(string: value.trimmingCharacters(in: .whitespacesAndNewlines)),
              components.scheme?.lowercased() == "https",
              let host = components.host, !host.isEmpty
        else { return nil }

        let suffix = format.endpointSuffix
        var parts = components.percentEncodedPath.split(separator: "/").map(String.init)
        if parts.isEmpty {
            parts = suffix
        } else if parts.last == suffix.first {
            parts = parts.dropLast() + suffix
        } else if !isCompleteEndpointPath(parts, suffix: suffix) {
            parts += suffix
        }
        components.percentEncodedPath = "/" + parts.joined(separator: "/")
        return components.url
    }

    private static func isCompleteEndpointPath(_ parts: [String], suffix: [String]) -> Bool {
        if parts.suffix(suffix.count).elementsEqual(suffix) { return true }
        if suffix == ["v1", "chat", "completions"] {
            return parts.suffix(2).elementsEqual(["chat", "completions"])
        }
        if suffix == ["v1", "messages"] {
            return parts.count >= suffix.count && parts.last == "messages"
        }
        return false
    }
}

struct CustomLLMRequestHeader: Codable, Equatable, Identifiable, Sendable {
    var id: String
    var name: String
    var value: String

    init(id: String = UUID().uuidString, name: String = "", value: String = "") {
        self.id = id
        self.name = name
        self.value = value
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = UUID().uuidString
        name = try container.decodeIfPresent(String.self, forKey: .name) ?? ""
        value = try container.decodeIfPresent(String.self, forKey: .value) ?? ""
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(name, forKey: .name)
        try container.encode(value, forKey: .value)
    }

    private enum CodingKeys: String, CodingKey {
        case name
        case value
    }
}

enum CustomLLMRequestHeaderError: LocalizedError, Equatable {
    case tooManyHeaders(maximum: Int)
    case missingName
    case invalidName(String)
    case reservedName(String)
    case duplicateName(String)
    case invalidValue(String)

    var errorDescription: String? {
        switch self {
        case let .tooManyHeaders(maximum):
            "Custom LLM supports at most \(maximum) additional headers."
        case .missingName:
            "Enter a name for each Custom LLM header."
        case let .invalidName(name):
            "\(name) is not a valid HTTP header name."
        case let .reservedName(name):
            "\(name) is managed by Muesli and cannot be overridden."
        case let .duplicateName(name):
            "\(name) is configured more than once."
        case let .invalidValue(name):
            "\(name) contains an invalid header value."
        }
    }
}

/// Optional authentication or routing headers sent to a Custom LLM server. Same rules as the Mac.
enum CustomLLMRequestHeaders {
    static let maximumCount = 20

    private static let reservedNames: Set<String> = [
        "authorization",
        "connection",
        "content-length",
        "content-type",
        "host",
        "proxy-authorization",
        "te",
        "transfer-encoding",
        "upgrade",
        "x-api-key",
        "anthropic-version",
    ]

    static func validated(_ headers: [CustomLLMRequestHeader]) throws -> [String: String] {
        let configured = headers.filter {
            !$0.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !$0.value.isEmpty
        }
        guard configured.count <= maximumCount else {
            throw CustomLLMRequestHeaderError.tooManyHeaders(maximum: maximumCount)
        }

        var result: [String: String] = [:]
        var normalizedNames = Set<String>()
        for header in configured {
            let name = header.name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty else { throw CustomLLMRequestHeaderError.missingName }
            guard isValidHeaderName(name) else { throw CustomLLMRequestHeaderError.invalidName(name) }
            let normalizedName = name.lowercased()
            guard !reservedNames.contains(normalizedName) else {
                throw CustomLLMRequestHeaderError.reservedName(name)
            }
            guard normalizedNames.insert(normalizedName).inserted else {
                throw CustomLLMRequestHeaderError.duplicateName(name)
            }
            let containsInvalidControl = header.value.unicodeScalars.contains {
                ($0.value < 32 && $0.value != 9) || $0.value == 127
            }
            guard !containsInvalidControl else { throw CustomLLMRequestHeaderError.invalidValue(name) }
            result[name] = header.value
        }
        return result
    }

    private static func isValidHeaderName(_ name: String) -> Bool {
        let punctuation = Set("!#$%&'*+-.^_`|~".unicodeScalars.map(\.value))
        return !name.isEmpty && name.unicodeScalars.allSatisfy { scalar in
            let value = scalar.value
            return (48...57).contains(value)
                || (65...90).contains(value)
                || (97...122).contains(value)
                || punctuation.contains(value)
        }
    }
}

/// Explains transport failures without including endpoint URLs or credentials.
enum CustomLLMConnectionGuidance {
    static let endpointHelp = "Use HTTPS. iOS blocks plain HTTP, even on your own network."

    static func message(for error: Error) -> String? {
        guard let error = error as? URLError else { return nil }
        let device = DeviceKind.name
        switch error.code {
        case .appTransportSecurityRequiresSecureConnection:
            return "iOS blocked this connection because it requires HTTPS. Enable TLS on your Custom LLM server or use an HTTPS reverse proxy such as Caddy, then update the endpoint in Settings. The certificate must be trusted by your \(device)."
        case .serverCertificateHasBadDate, .serverCertificateUntrusted,
             .serverCertificateHasUnknownRoot, .serverCertificateNotYetValid:
            return "The Custom LLM server's HTTPS certificate could not be verified. Use a valid certificate trusted by your \(device) that matches the endpoint hostname, then try again."
        case .secureConnectionFailed:
            return "A secure connection to the Custom LLM server could not be established. Check the server's TLS configuration and use an HTTPS endpoint with a valid certificate trusted by your \(device)."
        default:
            return nil
        }
    }
}

/// A snapshot of the Custom LLM settings taken when a summary starts.
struct CustomLLMSettings: Equatable {
    var url = ""
    var format = CustomLLMFormat.openAI
    var headers: [CustomLLMRequestHeader] = []
}

/// Unsaved Custom LLM settings. Settings edits this draft and writes it only when the user taps Save,
/// because the endpoint, format, key, headers and model only make sense together.
struct CustomLLMDraft: Equatable {
    var url = ""
    var format = CustomLLMFormat.openAI
    var apiKey = ""
    var headers: [CustomLLMRequestHeader] = []
    var model = ""

    static func stored() -> Self {
        Self(url: MuesliPreferences.customLLMURL, format: MuesliPreferences.customLLMFormat,
             apiKey: MeetingSummaryClient.storedAPIKey(for: .customLLM),
             headers: MeetingSummaryClient.storedCustomLLMHeaders(),
             model: MuesliPreferences.summaryModel(for: .customLLM))
    }

    /// What still has to be filled in before Save is allowed, in the order the fields appear.
    var saveBlocker: String? {
        if CustomLLMEndpoint.url(from: url, format: format) == nil { return "Enter an HTTPS endpoint." }
        if format.requiresAPIKey && apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return "Enter an API key for \(format.label)."
        }
        do { _ = try CustomLLMRequestHeaders.validated(headers) } catch { return error.localizedDescription }
        if model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return "Enter a model." }
        return nil
    }

    /// The draft as it will be stored: trimmed, with blank header rows dropped.
    var normalized: Self {
        Self(url: url.trimmingCharacters(in: .whitespacesAndNewlines), format: format,
             apiKey: apiKey.trimmingCharacters(in: .whitespacesAndNewlines),
             headers: headers.filter {
                 !$0.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !$0.value.isEmpty
             }.map { CustomLLMRequestHeader(id: $0.id, name: $0.name.trimmingCharacters(in: .whitespacesAndNewlines), value: $0.value) },
             model: model.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    /// Compares what would be stored, so trailing spaces or an empty header row don't count as a change.
    func hasChanges(from saved: Self) -> Bool {
        let a = normalized, b = saved.normalized
        return a.url != b.url || a.format != b.format || a.apiKey != b.apiKey || a.model != b.model
            || a.headers.map { [$0.name, $0.value] } != b.headers.map { [$0.name, $0.value] }
    }

    /// Saves all of the draft or none of it. The key and headers are written first; if either Keychain
    /// write fails, both are put back to their previous values and the endpoint, format and model are
    /// left alone. Otherwise a new key could be sent to the old server on the next summary.
    func save(defaults: UserDefaults = .standard, secrets: CustomLLMSecretStore = .keychain) throws {
        let value = normalized
        let previousKey = secrets.loadAPIKey()
        let previousHeaders = secrets.loadHeaders()
        do {
            try secrets.saveAPIKey(value.apiKey)
            try secrets.saveHeaders(value.headers)
        } catch {
            try? secrets.saveAPIKey(previousKey)
            try? secrets.saveHeaders(previousHeaders)
            throw error
        }
        defaults.set(value.url, forKey: MuesliPreferences.customLLMURLKey)
        defaults.set(value.format.rawValue, forKey: MuesliPreferences.customLLMFormatKey)
        defaults.set(value.model, forKey: MuesliPreferences.customLLMModelKey)
    }
}

/// Where the Custom LLM key and headers live. Tests swap in a store whose writes can fail.
struct CustomLLMSecretStore {
    var loadAPIKey: () -> String
    var saveAPIKey: (String) throws -> Void
    var loadHeaders: () -> [CustomLLMRequestHeader]
    var saveHeaders: ([CustomLLMRequestHeader]) throws -> Void

    static var keychain: CustomLLMSecretStore {
        CustomLLMSecretStore(
            loadAPIKey: { MeetingSummaryClient.storedAPIKey(for: .customLLM) },
            saveAPIKey: { try MeetingSummaryClient.saveAPIKey($0, for: .customLLM) },
            loadHeaders: { MeetingSummaryClient.storedCustomLLMHeaders() },
            saveHeaders: { try MeetingSummaryClient.saveCustomLLMHeaders($0) }
        )
    }
}
