import Foundation

// ARCHITECTURE.md §9 — two wire formats behind one Provider protocol. The adapter is an EXPLICIT
// user-selected dropdown (never inferred from URL). JSON Schema is the common input; each adapter
// wraps it appropriately (OpenAI: response_format json_schema strict; Anthropic: tool_use + strict
// input_schema). StructuredRequest carries schema as JSON bytes (Sendable).

public enum WireFormat: String, Sendable, CaseIterable, Identifiable {
    case openAICompatible
    case anthropic
    public var id: String { rawValue }
    public var localizedTitle: String {
        switch self {
        case .openAICompatible: "OpenAI 兼容 (DeepSeek / OpenAI / Ollama / OpenRouter)"
        case .anthropic: "Anthropic 原生 (Claude)"
        }
    }
}

public enum ProviderKind: String, Sendable, CaseIterable, Identifiable {
    case deepseek, openai, anthropic, ollama, openrouter, custom
    public var id: String { rawValue }
    public var localizedTitle: String {
        switch self {
        case .deepseek: "DeepSeek"
        case .openai: "OpenAI"
        case .anthropic: "Anthropic Claude"
        case .ollama: "Ollama (本地)"
        case .openrouter: "OpenRouter"
        case .custom: "自定义"
        }
    }
    public var defaultWire: WireFormat {
        self == .anthropic ? .anthropic : .openAICompatible
    }
    public var defaultEndpoint: String {
        switch self {
        case .deepseek: "https://api.deepseek.com/chat/completions"
        case .openai: "https://api.openai.com/v1/chat/completions"
        case .anthropic: "https://api.anthropic.com/v1/messages"
        case .ollama: "http://localhost:11434/v1/chat/completions"
        case .openrouter: "https://openrouter.ai/api/v1/chat/completions"
        case .custom: ""
        }
    }
    /// DeepSeek/Ollama: local or PRC-reachable; OpenAI/Anthropic: US-hosted. Used for the egress notice.
    public var jurisdictionNote: String {
        switch self {
        case .deepseek, .ollama, .custom: "本地或中国大陆"
        case .openai, .anthropic, .openrouter: "美国/海外"
        }
    }
}

public struct ProviderConfig: Sendable, Equatable, Identifiable {
    public let id: UUID
    public var wireFormat: WireFormat
    public var providerKind: ProviderKind
    public var endpoint: String            // full chat-completions / messages URL
    public var model: String
    public var keychainAccount: String     // key under which the API key is stored
    public init(id: UUID = UUID(), wireFormat: WireFormat, providerKind: ProviderKind,
                endpoint: String, model: String, keychainAccount: String) {
        self.id = id; self.wireFormat = wireFormat; self.providerKind = providerKind
        self.endpoint = endpoint; self.model = model; self.keychainAccount = keychainAccount
    }
    public static func defaults(for kind: ProviderKind, model: String) -> ProviderConfig {
        ProviderConfig(
            wireFormat: kind.defaultWire,
            providerKind: kind,
            endpoint: kind.defaultEndpoint,
            model: model,
            keychainAccount: "provider-\(kind.rawValue)"
        )
    }
}

public struct StructuredRequest: Sendable {
    public let systemPrompt: String
    public let userMessage: String
    public let schemaJSON: Data            // JSON-encoded JSON Schema (the object schema)
    public let schemaName: String          // "realtime_result" | "report"
    public let temperature: Double
    public let maxTokens: Int
    public init(systemPrompt: String, userMessage: String, schemaJSON: Data,
                schemaName: String, temperature: Double = 0, maxTokens: Int = 2048) {
        self.systemPrompt = systemPrompt; self.userMessage = userMessage
        self.schemaJSON = schemaJSON; self.schemaName = schemaName
        self.temperature = temperature; self.maxTokens = maxTokens
    }
}

public protocol Provider: Sendable {
    var config: ProviderConfig { get }
    /// Build the HTTP request. The API key appears ONLY in an Authorization/x-api-key header.
    func makeURLRequest(for request: StructuredRequest, apiKey: String) throws -> URLRequest
    /// Extract the structured object from the provider's response body.
    func extractStructuredObject(from body: Data) throws -> [String: Any]
}

public enum ProviderError: Error, LocalizedError {
    case badEndpoint(String)
    case invalidResponse(String)
    case http(status: Int, body: String)
    case noStructuredOutput

    public var errorDescription: String? {
        switch self {
        case .badEndpoint(let s): return "无效的接口地址：\(s)"
        case .invalidResponse(let s): return "响应无法解析：\(s)"
        case .http(let s, _): return "HTTP \(s)"
        case .noStructuredOutput: return "模型未返回结构化输出"
        }
    }
}

public protocol HTTPClient: Sendable {
    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse)
}

public struct URLSessionHTTPClient: HTTPClient {
    public init() {}
    public func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw ProviderError.invalidResponse("non-HTTP response") }
        return (data, http)
    }
}

public enum JSONCoding {
    public static func encode(_ object: Any) throws -> Data {
        try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
    }
    public static func decode(_ data: Data) throws -> Any {
        try JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])
    }
    public static func decodeObject(_ data: Data) throws -> [String: Any] {
        guard let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw ProviderError.invalidResponse("not a JSON object")
        }
        return obj
    }
}

/// Factory: explicit wire-format selection (ARCHITECTURE.md §9.2 — never inferred from URL).
public enum Providers {
    public static func make(config: ProviderConfig) -> Provider {
        switch config.wireFormat {
        case .openAICompatible: return OpenAICompatAdapter(config: config)
        case .anthropic: return AnthropicAdapter(config: config)
        }
    }
}
