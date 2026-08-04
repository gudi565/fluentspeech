import Foundation

// OpenAI-compatible adapter: DeepSeek / OpenAI / Ollama / OpenRouter / any OpenAI-compatible endpoint.
// Structured output via response_format json_schema strict. temperature: 0.

public struct OpenAICompatAdapter: Provider {
    public let config: ProviderConfig
    public init(config: ProviderConfig) { self.config = config }

    public func makeURLRequest(for request: StructuredRequest, apiKey: String) throws -> URLRequest {
        guard let url = URL(string: config.endpoint.isEmpty ? config.providerKind.defaultEndpoint : config.endpoint) else {
            throw ProviderError.badEndpoint(config.endpoint)
        }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")

        // embed the JSON Schema verbatim
        let schemaObject: Any
        do { schemaObject = try JSONSerialization.jsonObject(with: request.schemaJSON) }
        catch { throw ProviderError.invalidResponse("schema is not valid JSON") }

        let body: [String: Any] = [
            "model": config.model,
            "messages": [
                ["role": "system", "content": request.systemPrompt],
                ["role": "user", "content": request.userMessage],
            ],
            "temperature": request.temperature,
            "max_tokens": request.maxTokens,
            "response_format": [
                "type": "json_schema",
                "json_schema": [
                    "name": request.schemaName,
                    "strict": true,
                    "schema": schemaObject,
                ],
            ],
        ]
        req.httpBody = try JSONCoding.encode(body)
        return req
    }

    /// Tier-3 fallback (ARCHITECTURE.md §6.3): json_object mode with the schema inlined into the
    /// user message, for providers whose strict-json_schema support is unreliable on nested schemas.
    public func makeJSONObjectRequest(for request: StructuredRequest, apiKey: String) throws -> URLRequest {
        guard let url = URL(string: config.endpoint.isEmpty ? config.providerKind.defaultEndpoint : config.endpoint) else {
            throw ProviderError.badEndpoint(config.endpoint)
        }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")

        let schemaText = String(data: request.schemaJSON, encoding: .utf8) ?? "{}"
        let inlined = "\(request.userMessage)\n\n请严格按如下 JSON Schema 输出（仅返回 JSON 对象）：\n\(schemaText)"

        let body: [String: Any] = [
            "model": config.model,
            "messages": [
                ["role": "system", "content": request.systemPrompt],
                ["role": "user", "content": inlined],
            ],
            "temperature": request.temperature,
            "max_tokens": request.maxTokens,
            "response_format": ["type": "json_object"],
        ]
        req.httpBody = try JSONCoding.encode(body)
        return req
    }

    public func extractStructuredObject(from body: Data) throws -> [String: Any] {
        let root = try JSONCoding.decodeObject(body)
        guard let choices = root["choices"] as? [[String: Any]],
              let message = choices.first?["message"] as? [String: Any] else {
            throw ProviderError.invalidResponse("missing choices[0].message")
        }
        // DeepSeek/OpenAI strict: content is a JSON string. Ollama may return an object directly.
        if let obj = message["content"] as? [String: Any] { return obj }
        guard let content = message["content"] as? String else {
            throw ProviderError.invalidResponse("message.content missing")
        }
        guard let data = content.data(using: .utf8) else { throw ProviderError.invalidResponse("content not utf8") }
        // tolerant parse: strip code fences if present
        let cleaned = content
            .replacingOccurrences(of: "^```json\\s*", with: "", options: .regularExpression)
            .replacingOccurrences(of: "\\s*```$", with: "", options: .regularExpression)
        if let d = cleaned.data(using: .utf8), let obj = try? JSONCoding.decodeObject(d) { return obj }
        return try JSONCoding.decodeObject(data)
    }
}
