import XCTest
@testable import FluentSpeechCore

final class LLMTests: XCTestCase {
    private func smallSchema() -> Data {
        (try? Schema.encode(SemanticRuleEngine.realtimeSchema)) ?? Data("{\"type\":\"object\"}".utf8)
    }

    func testOpenAIRequestShapeAndKeyIsolation() throws {
        let cfg = ProviderConfig.defaults(for: .deepseek, model: "deepseek-chat")
        let adapter = OpenAICompatAdapter(config: cfg)
        let req = StructuredRequest(systemPrompt: "sys", userMessage: "u", schemaJSON: smallSchema(), schemaName: "realtime_result")
        let urlReq = try adapter.makeURLRequest(for: req, apiKey: "sk-test-secret-123")

        XCTAssertEqual(urlReq.allHTTPHeaderFields?["Authorization"], "Bearer sk-test-secret-123")
        XCTAssertEqual(urlReq.value(forHTTPHeaderField: "Content-Type"), "application/json")
        let body = String(data: urlReq.httpBody ?? Data(), encoding: .utf8) ?? ""
        XCTAssertTrue(body.contains("response_format"))
        XCTAssertTrue(body.contains("json_schema"))
        XCTAssertTrue(body.contains("\"deepseek-chat\""))

        // The scrubbed dump MUST NOT contain the raw key.
        let dumped = SecretScrubber.redacted(urlReq)
        XCTAssertFalse(dumped.contains("sk-test-secret-123"))
        XCTAssertTrue(dumped.contains("<redacted>"))
    }

    func testAnthropicRequestShapeAndKeyIsolation() throws {
        let cfg = ProviderConfig.defaults(for: .anthropic, model: "claude-haiku-4-5")
        let adapter = AnthropicAdapter(config: cfg)
        let req = StructuredRequest(systemPrompt: "sys", userMessage: "u", schemaJSON: smallSchema(), schemaName: "realtime_result")
        let urlReq = try adapter.makeURLRequest(for: req, apiKey: "ant-key-secret-456")

        XCTAssertEqual(urlReq.value(forHTTPHeaderField: "x-api-key"), "ant-key-secret-456")
        XCTAssertEqual(urlReq.value(forHTTPHeaderField: "anthropic-version"), "2023-06-01")
        let body = String(data: urlReq.httpBody ?? Data(), encoding: .utf8) ?? ""
        XCTAssertTrue(body.contains("tools"))
        XCTAssertTrue(body.contains("input_schema"))
        XCTAssertTrue(body.contains("tool_choice"))

        let dumped = SecretScrubber.redacted(urlReq)
        XCTAssertFalse(dumped.contains("ant-key-secret-456"))
    }

    func testOpenAIExtractParsesContentString() throws {
        let adapter = OpenAICompatAdapter(config: ProviderConfig.defaults(for: .deepseek, model: "m"))
        let payload = #"{"choices":[{"message":{"content":"{\"triggers\":[],\"topic_estimate\":\"x\",\"overall_assessment\":\"y\"}"}}]}"#
        let obj = try adapter.extractStructuredObject(from: Data(payload.utf8))
        XCTAssertEqual(obj["topic_estimate"] as? String, "x")
        XCTAssertEqual(obj["overall_assessment"] as? String, "y")
    }

    func testAnthropicExtractParsesToolUseInput() throws {
        let adapter = AnthropicAdapter(config: ProviderConfig.defaults(for: .anthropic, model: "m"))
        let payload = #"{"content":[{"type":"tool_use","name":"realtime_result","input":{"triggers":[],"topic_estimate":"t","overall_assessment":"a"}}]}"#
        let obj = try adapter.extractStructuredObject(from: Data(payload.utf8))
        XCTAssertEqual(obj["topic_estimate"] as? String, "t")
    }

    func testStructuredRequestNudge() {
        let req = StructuredRequest(systemPrompt: "sys", userMessage: "u", schemaJSON: Data(), schemaName: "x", temperature: 0, maxTokens: 1024)
        let nudged = req.nudged()
        XCTAssertTrue(nudged.systemPrompt.contains("合法 JSON"))
        XCTAssertEqual(nudged.maxTokens, 2048)
    }

    func testScrubHelperRemovesSecretFromText() {
        let cleaned = SecretScrubber.scrub("error: invalid key sk-test-secret-123", secrets: ["sk-test-secret-123"])
        XCTAssertFalse(cleaned.contains("sk-test-secret-123"))
        XCTAssertTrue(cleaned.contains("<redacted>"))
    }

    func testRealtimeResultDecodesFromObject() throws {
        let obj: [String: Any] = [
            "triggers": [["rule": "missingConclusion", "severity": "med", "message": "去说结论", "evidence": "一直在描述"]],
            "topic_estimate": "介绍产品",
            "overall_assessment": "有干货但略啰嗦",
        ]
        let result = try RealtimeResult.decode(fromJSONObject: obj)
        XCTAssertEqual(result.topic_estimate, "介绍产品")
        XCTAssertEqual(result.triggers.count, 1)
        XCTAssertEqual(result.triggers.first?.rule, "missingConclusion")
    }

    func testLLMRulesAreExactlyNine() {
        XCTAssertEqual(SemanticRuleEngine.llmRules.count, 9)
        XCTAssertFalse(SemanticRuleEngine.llmRules.contains(.fillerBurst))
        XCTAssertFalse(SemanticRuleEngine.llmRules.contains(.repetition))
    }
}
