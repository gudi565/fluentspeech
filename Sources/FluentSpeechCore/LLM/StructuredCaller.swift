import Foundation

// ARCHITECTURE.md §6.3 — DeepSeek strict-json three-tier repair/fallback:
//   1) json_schema strict  2) strict + "only valid JSON" nudge + larger max_tokens
//   3) json_object with the schema inlined into the prompt (OpenAI-compat only).
// Anthropic uses tool_use (reliable); on failure it retries once (tier 2) then surfaces the error.
// Inject HTTPClient for unit-testing request construction without network.

public struct StructuredCaller: Sendable {
    public let provider: Provider
    public let client: HTTPClient

    public init(provider: Provider, client: HTTPClient = URLSessionHTTPClient()) {
        self.provider = provider; self.client = client
    }

    public func call(_ request: StructuredRequest, apiKey: String) async throws -> [String: Any] {
        do {
            return try await attemptStrict(request, apiKey: apiKey)
        } catch {
            // tier 2: nudge
            if let r = try? await attemptStrict(request.nudged(), apiKey: apiKey) { return r }
            // tier 3: json_object (OpenAI-compat only)
            if let oa = provider as? OpenAICompatAdapter,
               let r = try? await attemptJSONObject(oa, request, apiKey: apiKey) {
                return r
            }
            throw error
        }
    }

    private func attemptStrict(_ request: StructuredRequest, apiKey: String) async throws -> [String: Any] {
        let urlReq = try provider.makeURLRequest(for: request, apiKey: apiKey)
        let (data, http) = try await client.send(urlReq)
        guard (200..<300).contains(http.statusCode) else {
            let body = String(data: data, encoding: .utf8) ?? ""
            // Scrub the key from any echoed error body before it reaches logs/UI.
            throw ProviderError.http(status: http.statusCode, body: SecretScrubber.scrub(body, secrets: [apiKey]))
        }
        return try provider.extractStructuredObject(from: data)
    }

    private func attemptJSONObject(_ adapter: OpenAICompatAdapter, _ request: StructuredRequest, apiKey: String) async throws -> [String: Any] {
        let urlReq = try adapter.makeJSONObjectRequest(for: request, apiKey: apiKey)
        let (data, http) = try await client.send(urlReq)
        guard (200..<300).contains(http.statusCode) else {
            let body = String(data: data, encoding: .utf8) ?? ""
            throw ProviderError.http(status: http.statusCode, body: SecretScrubber.scrub(body, secrets: [apiKey]))
        }
        let root = try JSONCoding.decodeObject(data)
        if let choices = root["choices"] as? [[String: Any]],
           let content = choices.first?["message"] as? [String: Any],
           let text = content["content"] as? String,
           let d = text.data(using: .utf8),
           let obj = try? JSONCoding.decodeObject(d) {
            return obj
        }
        throw ProviderError.noStructuredOutput
    }
}

public extension StructuredRequest {
    /// Tier-2 copy: append an explicit "only valid JSON" instruction and raise the token budget.
    func nudged() -> StructuredRequest {
        let extra = "\n\n[重要] 必须只返回符合 schema 的合法 JSON 对象，不要包含任何解释或代码围栏。"
        return StructuredRequest(
            systemPrompt: systemPrompt + extra,
            userMessage: userMessage,
            schemaJSON: schemaJSON,
            schemaName: schemaName,
            temperature: temperature,
            maxTokens: maxTokens + 1024
        )
    }
}
