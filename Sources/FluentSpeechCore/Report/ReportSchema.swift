import Foundation

// ARCHITECTURE.md §8 — report JSON schema (deep, 5+ levels) + the rubric prompt. data_stats is
// requested from the LLM but LOCALLY overwritten afterwards (the source of truth for numbers).

public enum ReportSchema {
    public static let highlight = Schema.object([
        "type": Schema.string("亮点类型", allowed: ["hook", "example", "authority", "contrast", "structure", "rhetoric", "other"]),
        "quote": Schema.string("原文片段"),
        "reason": Schema.string("为什么是亮点"),
    ], required: ["type", "quote", "reason"])

    public static let rewrite = Schema.object([
        "original": Schema.string("原文句子"),
        "rewrite": Schema.string("更干练的改写"),
        "reason": Schema.string("改写原因（如去掉填充词后更直接）"),
    ], required: ["original", "rewrite", "reason"])

    public static let wordReplacement = Schema.object([
        "original": Schema.string("笼统词"),
        "suggestions": Schema.array(Schema.string(), minItems: 1, description: "更精确的替换词"),
    ], required: ["original", "suggestions"])

    public static let fillerPattern = Schema.object([
        "count": Schema.integer("填充词总次数"),
        "per_min": Schema.number("每分钟频率"),
        "peak_when": Schema.string("何时爆发最多，如 过渡/举例/自我确认/卡顿"),
        "by_word": Schema.object([:], required: [], additionalProperties: true),
    ], required: ["count", "per_min", "peak_when", "by_word"])

    public static let behaviorPatterns = Schema.object([
        "filler": fillerPattern,
        "avoidance": Schema.string("回避/间接表达模式"),
        "hesitation": Schema.string("犹豫模式"),
        "directness_score": Schema.integer("直接性评分 0-100"),
    ], required: ["filler", "avoidance", "hesitation", "directness_score"])

    public static let persuasionStructure = Schema.object([
        "topic": Schema.string("识别出的主题"),
        "has_hook": Schema.bool("是否有有效钩子"),
        "core_point": Schema.string("核心观点"),
        "has_argument": Schema.bool("是否有论据"),
        "has_cta": Schema.bool("是否有号召性收尾"),
        "note": Schema.string("结构点评"),
    ], required: ["topic", "has_hook", "core_point", "has_argument", "has_cta", "note"])

    public static let dataStats = Schema.object([
        "duration_sec": Schema.number(),
        "char_count": Schema.integer(),
        "word_count": Schema.integer(),
        "speech_rate_chars_per_min": Schema.number(),
        "speech_rate_wpm": Schema.number(),
        "filler_count": Schema.integer(),
        "repetition_count": Schema.integer(),
        "vague_word_count": Schema.integer(),
        "expression_density": Schema.number(),
    ], required: ["duration_sec", "char_count", "word_count", "speech_rate_chars_per_min",
                  "speech_rate_wpm", "filler_count", "repetition_count", "vague_word_count", "expression_density"])

    public static let emotionalTone = Schema.object([
        "dominant_categories": Schema.array(Schema.string(), maxItems: 3),
        "polarity_balance": Schema.string(),
        "evidence": Schema.string(),
    ], required: ["dominant_categories", "polarity_balance", "evidence"])

    public static let scoring = Schema.object([
        "clarity": Schema.number("0-1"),
        "precision": Schema.number("0-1"),
        "structure": Schema.number("0-1"),
        "engagement": Schema.number("0-1"),
        "pace": Schema.number("0-1"),
    ], required: ["clarity", "precision", "structure", "engagement", "pace"])

    public static let nextPractice = Schema.object([
        "core_direction": Schema.string("核心改进方向"),
        "actions": Schema.array(Schema.string(), minItems: 1, description: "可执行的下次练习重点"),
    ], required: ["core_direction", "actions"])

    public static let schema: [String: Any] = Schema.object([
        "total_score": Schema.integer("0-100 总分"),
        "positioning": Schema.string("一句定位"),
        "highlights": Schema.array(highlight, description: "亮点；可为空数组"),
        "per_sentence_rewrites": Schema.array(rewrite, description: "逐句拆解；可为空数组"),
        "word_replacements": Schema.array(wordReplacement, description: "所有可替换的笼统词"),
        "behavior_patterns": behaviorPatterns,
        "persuasion_structure": persuasionStructure,
        "data_stats": dataStats,
        "emotional_tone": emotionalTone,
        "scoring": scoring,
        "next_practice_focus": nextPractice,
    ], required: ["total_score", "positioning", "highlights", "per_sentence_rewrites",
                  "word_replacements", "behavior_patterns", "persuasion_structure", "data_stats",
                  "emotional_tone", "scoring", "next_practice_focus"])

    public static func encode() throws -> Data { try Schema.encode(schema) }
}

public extension Schema {
    static func array(_ items: [String: Any], maxItems: Int) -> [String: Any] {
        var d: [String: Any] = ["type": "array", "items": items]; d["maxItems"] = maxItems; return d
    }
}

public enum ReportPrompt {
    public static let systemPrompt: String = """
    你是一位资深的中文表达教练，为一段口语录音生成结构化分析报告。你会得到：转录文本（可能已由用户修订）、
    本地预计算的统计数据（作为参考，但 data_stats 字段会被本地覆写，你只需尽力填写）、填充词清单与替换建议清单。

    要求：
    1) total_score：0-100，基于清晰度/精炼度/结构/感染力/节奏五维（权重 0.25/0.25/0.20/0.15/0.15）。
       理想中文语速 200-300 字/分钟；填充词每分钟超过约 15 次明显扣分。
    2) positioning：一句话定位说话人的表达画像（优点+主要拖后腿的问题）。
    3) highlights：做得好的地方（钩子/举例/权威引用/结构/修辞），必须引用原文片段。
    4) per_sentence_rewrites：把所有有问题的句子拆解为「原文→更干练的改写→原因」。
    5) word_replacements：列出所有可替换的笼统词及更精确的替换（如 想→渴望/期待/向往）。
    6) behavior_patterns：填充词模式（次数/每分钟/何时爆发/分词统计）、回避与犹豫模式、直接性评分 0-100。
    7) persuasion_structure：钩子/核心观点/论据/号召性收尾 是否完整，给一句点评。
    8) emotional_tone：基于情感色彩的主导类别、正负极性平衡、证据。
    9) scoring：五维分项 0-1。
    10) next_practice_focus：一条核心方向 + 多条可执行的下一次练习重点。

    严格、克制、就事论事；不要编造未在转录中出现的内容；引用必须能在原文中找到。
    """
}
