import Foundation

// Anthropic adapter: native Claude. Structured output via tool_use + strict input_schema
// (ARCHITECTURE.md §9.2 — battle-tested default; the two adapters do NOT share one envelope).
// temperature: 0 on standard requests; verbatim frozen system prefix gets cache_control ephemeral.

public struct AnthropicAdapter: Provider {
    public let config: ProviderConfig
    public init(config: ProviderConfig) { self.config = config }

    public func makeURLRequest(for request: StructuredRequest, apiKey: String) throws -> URLRequest {
        guard let url = URL(string: config.endpoint.isEmpty ? config.providerKind.defaultEndpoint : config.endpoint) else {
            throw ProviderError.badEndpoint(config.endpoint)
        }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue(apiKey, forHTTPHeaderField: "x-api-key")
        req.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")

        let schemaObject: Any
        do { schemaObject = try JSONSerialization.jsonObject(with: request.schemaJSON) }
        catch { throw ProviderError.invalidResponse("schema is not valid JSON") }

        let body: [String: Any] = [
            "model": config.model,
            "max_tokens": request.maxTokens,
            "temperature": request.temperature,
            "system": [
                ["type": "text", "text": request.systemPrompt, "cache_control": ["type": "ephemeral"]]
            ],
            "messages": [
                ["role": "user", "content": request.userMessage],
            ],
            "tools": [
                [
                    "name": request.schemaName,
                    "description": "Return the analysis result as a structured object.",
                    "input_schema": schemaObject,
                ]
            ],
            "tool_choice": ["type": "tool", "name": request.schemaName],
        ]
        req.httpBody = try JSONCoding.encode(body)
        return req
    }

    public func extractStructuredObject(from body: Data) throws -> [String: Any] {
        let root = try JSONCoding.decodeObject(body)
        guard let content = root["content"] as? [[String: Any]] else {
            throw ProviderError.invalidResponse("missing content[]")
        }
        for block in content {
            if block["type"] as? String == "tool_use",
               let input = block["input"] as? [String: Any] {
                return input
            }
        }
        throw ProviderError.noStructuredOutput
    }
}
