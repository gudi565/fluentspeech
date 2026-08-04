import Foundation

// ARCHITECTURE.md §6 — the 9 LLM rules, batched into ONE structured-output call, throttled:
//   fire when (now - lastCheck >= 10s AND newFinalSegments >= 3) OR
//              (now - lastCheck >= 30s AND newFinalSegments > 0).
// In-flight blocks new fires (no queueing). The zero-segment forced-fire was removed.

public struct RealtimeTrigger: Codable, Sendable, Equatable {
    public let rule: String        // RuleKind rawValue (one of the 9 LLM rules)
    public let severity: String    // low | med | high
    public let message: String
    public let evidence: String
}

public struct RealtimeResult: Codable, Sendable, Equatable {
    public let triggers: [RealtimeTrigger]
    public let topic_estimate: String
    public let overall_assessment: String
}

public enum SemanticRuleEngine {
    /// The 9 LLM rules (everything except the 2 local rules).
    public static let llmRules: [RuleKind] = RuleKind.allCases.filter { !$0.isLocal }

    public static let triggerSchema: [String: Any] = {
        let allowedRules = llmRules.map { $0.rawValue }
        return Schema.object([
            "rule": Schema.string(allowed: allowedRules),
            "severity": Schema.string(allowed: ["low", "med", "high"]),
            "message": Schema.string("面向用户的一句话提示"),
            "evidence": Schema.string("引用转录中实际出现的原文片段；若不匹配则不要产生该触发"),
        ], required: ["rule", "severity", "message", "evidence"])
    }()

    public static let realtimeSchema: [String: Any] = Schema.object([
        "triggers": Schema.array(triggerSchema, description: "本次窗口内检测到的问题；无问题则为空数组"),
        "topic_estimate": Schema.string("对当前主题的一句话估计，如'介绍一个表达训练产品'"),
        "overall_assessment": Schema.string("对这段表达的整体一句话评价"),
    ], required: ["triggers", "topic_estimate", "overall_assessment"])

    public static func realtimeSchemaJSON() throws -> Data { try Schema.encode(realtimeSchema) }

    public static let realtimeSystemPrompt: String = """
    你是一位严格、克制的中文表达教练，实时分析说话人的表达。你只会得到最近一段转录窗口、此前提取的主张摘要、以及当前主题。

    检测以下九类问题（仅在确有证据时触发，宁缺毋滥；每条触发必须能在窗口原文中找到证据片段，否则不要产生）：
    - missingConclusion：长时间陈述感受或细节但迟迟不给结论。
    - missingExample：抽象观点后长时间缺乏具体例子或画面感。
    - listenerPerspective：缺乏听众视角，没有让听众有代入感或画面。
    - selfContradiction：与此前主张摘要矛盾（你会看到历史主张）。
    - timeAwareness：节奏/时间感知问题（如严重拖沓或反复绕圈）。
    - goldenLine：出现值得高亮的金句（正向提示）。
    - metaphor：使用了贴切的比喻（正向提示）。
    - topicDrift：明显偏离当前主题。
    - vagueStance：立场模糊、观点摇摆，或大量使用"那个/这个"等指代不清的词而无明确所指。

    严重度：low=提示（轻），med=建议，high=警告。不要臆测，不要为了凑数而触发。
    同时给出 topic_estimate（当前主题）和 overall_assessment（整体评价）。
    """
}

// MARK: - Throttled runtime

public actor SemanticRuleRuntime {
    public let caller: StructuredCaller
    public let apiKey: String
    /// Armed lazily on the first `evaluateIfDue` call, so the throttle gates on REAL elapsed time
    /// regardless of whether `now` is session-relative or epoch ms. (A fixed negative sentinel made
    /// `now - lastCheck` enormous and fired the 30 s gate on the very first segment — a nagging bug.)
    private var lastCheckMs: Int64?
    private var newFinalSegments: Int = 0
    private var inFlight: Bool = false

    public init(caller: StructuredCaller, apiKey: String) {
        self.caller = caller; self.apiKey = apiKey
    }

    public func registerFinalSegment() { newFinalSegments += 1 }

    /// Returns the realtime result if a check is due and succeeds; nil if not due or in-flight.
    public func evaluateIfDue(
        now ms: Int64,
        window: String,
        claims: [SessionClaim],
        topic: String?
    ) async throws -> RealtimeResult? {
        if lastCheckMs == nil { lastCheckMs = ms }   // arm the clock on first observation
        let elapsed = ms - (lastCheckMs ?? ms)
        let due = (elapsed >= 10_000 && newFinalSegments >= 3)
               || (elapsed >= 30_000 && newFinalSegments > 0)
        guard due, !inFlight else { return nil }
        inFlight = true
        defer { inFlight = false }

        let claimsBlock = claims.isEmpty
            ? "（暂无历史主张）"
            : claims.enumerated().map { "#\($0.offset) \($0.element.summary)" }.joined(separator: "\n")
        let user = """
        当前主题：\(topic ?? "（未设定）")

        历史主张摘要：
        \(claimsBlock)

        最近转录窗口：
        \"\"\"
        \(window)
        \"\"\"
        """
        let request = StructuredRequest(
            systemPrompt: SemanticRuleEngine.realtimeSystemPrompt,
            userMessage: user,
            schemaJSON: try SemanticRuleEngine.realtimeSchemaJSON(),
            schemaName: "realtime_result",
            temperature: 0,
            maxTokens: 1024
        )
        do {
            let object = try await caller.call(request, apiKey: apiKey)
            lastCheckMs = ms
            newFinalSegments = 0
            return try RealtimeResult.decode(fromJSONObject: object)
        } catch {
            throw error
        }
    }

    public func reset() { lastCheckMs = nil; newFinalSegments = 0; inFlight = false }
}
