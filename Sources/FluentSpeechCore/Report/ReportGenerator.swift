import Foundation

// ARCHITECTURE.md §8 — report generation: precompute local stats → (optionally compact long
// sessions) → LLM structured call → decode → LOCALLY overwrite data_stats + recompute total from
// published weights. Offline/no-key path fills local sections and nils the LLM sections.

public enum ReportError: Error, LocalizedError {
    case tooShort(minSec: Double, minChars: Int)
    public var errorDescription: String? {
        switch self {
        case .tooShort(let s, let c): return "会话过短，至少录制 \(Int(s)) 秒且 \(c) 字后再分析"
        }
    }
}

public struct ReportInputs: Sendable {
    public let segments: [TranscriptSegment]
    public let fillerHits: [FillerHit]
    public let repetitionCount: Int
    public let replacements: [WordReplacement]
    public let vagueWordCount: Int
    public let emotionIntensityMean: Double
    public init(segments: [TranscriptSegment], fillerHits: [FillerHit], repetitionCount: Int,
                replacements: [WordReplacement], vagueWordCount: Int, emotionIntensityMean: Double = 0) {
        self.segments = segments; self.fillerHits = fillerHits; self.repetitionCount = repetitionCount
        self.replacements = replacements; self.vagueWordCount = vagueWordCount
        self.emotionIntensityMean = emotionIntensityMean
    }
}

public enum ReportGenerator {
    /// Context budget: keep well under typical 128k limits; summarize-then-report above this.
    public static let transcriptCharBudget: Int = 60_000
    public static let chunkCharSize: Int = 4_000
    public static let maxChunks: Int = 16

    // MARK: Offline / no-key report

    public static func makeOffline(inputs: ReportInputs, now: Int64, engineId: String) -> Report {
        let stats = StatsAggregator.aggregate(
            segments: inputs.segments,
            fillerCount: inputs.fillerHits.count,
            repetitionCount: inputs.repetitionCount,
            vagueWordCount: inputs.vagueWordCount,
            emotionIntensityMean: inputs.emotionIntensityMean
        )
        let dataStats = makeDataStats(stats: stats, inputs: inputs)
        let scores = Scoring.offlineScores(stats)
        let positioning = offlinePositioning(scores: scores)
        return Report(
            total_score: Int(scores.total.rounded()),
            positioning: positioning,
            highlights: offlineHighlights(inputs: inputs),
            per_sentence_rewrites: [],
            word_replacements: inputs.replacements.map { ReportWordReplacement(original: $0.original, suggestions: $0.suggestions) },
            behavior_patterns: offlineBehavior(inputs: inputs, stats: stats),
            persuasion_structure: nil,
            data_stats: dataStats,
            emotional_tone: nil,
            scoring: ReportScoring(clarity: scores.clarity, precision: scores.precision,
                                   structure: scores.structure, engagement: scores.engagement, pace: scores.pace),
            next_practice_focus: offlineNextPractice(scores: scores),
            model_id: nil,
            schema_version: ReportSchemaVersion.current,
            generated_at_ms: now,
            offline: true
        )
    }

    // MARK: LLM report

    public static func generate(inputs: ReportInputs, provider: Provider, apiKey: String, now: Int64) async throws -> Report {
        let stats = StatsAggregator.aggregate(
            segments: inputs.segments, fillerCount: inputs.fillerHits.count,
            repetitionCount: inputs.repetitionCount, vagueWordCount: inputs.vagueWordCount,
            emotionIntensityMean: inputs.emotionIntensityMean
        )
        guard Scoring.isAnalyzable(stats) else { throw ReportError.tooShort(minSec: Scoring.minSessionSec, minChars: Scoring.minSessionChars) }
        let dataStats = makeDataStats(stats: stats, inputs: inputs)
        let fullTranscript = inputs.segments.map { $0.effectiveText }.joined(separator: "\n")

        let (effectiveTranscript, compacted) = await compactIfNeeded(fullTranscript, provider: provider, apiKey: apiKey)
        let userMessage = buildUserMessage(transcript: effectiveTranscript, stats: dataStats, inputs: inputs, compacted: compacted)

        let request = StructuredRequest(
            systemPrompt: ReportPrompt.systemPrompt,
            userMessage: userMessage,
            schemaJSON: try ReportSchema.encode(),
            schemaName: "report",
            temperature: 0,
            maxTokens: 4096
        )
        let caller = StructuredCaller(provider: provider)
        let object = try await caller.call(request, apiKey: apiKey)
        var report = try Report.decode(fromJSONObject: object)
        // Source-of-truth overwrites (ARCHITECTURE.md §8.3/§8.4)
        report.data_stats = dataStats
        report.total_score = recomputeTotal(scoring: report.scoring)
        report.model_id = provider.config.model
        report.schema_version = ReportSchemaVersion.current
        report.generated_at_ms = now
        report.offline = false
        return report
    }

    // MARK: Helpers

    public static func recomputeTotal(scoring: ReportScoring) -> Int {
        let w = Scoring.weights
        let total = 100 * (w.clarity * scoring.clarity + w.precision * scoring.precision
                           + w.structure * scoring.structure + w.engagement * scoring.engagement
                           + w.pace * scoring.pace)
        return Int(total.rounded())
    }

    public static func makeDataStats(stats: LocalStats, inputs: ReportInputs) -> ReportDataStats {
        let density = {
            let denom = max(1, stats.wordCount)
            let nonContent = inputs.fillerHits.count + inputs.vagueWordCount
            return Double(max(0, stats.wordCount - nonContent)) / Double(denom)
        }()
        return ReportDataStats(
            duration_sec: stats.durationSec,
            char_count: stats.charCount,
            word_count: stats.wordCount,
            speech_rate_chars_per_min: Scoring.charsPerMin(stats),
            speech_rate_wpm: Scoring.wpm(stats),
            filler_count: inputs.fillerHits.count,
            repetition_count: inputs.repetitionCount,
            vague_word_count: inputs.vagueWordCount,
            expression_density: density
        )
    }

    /// Summarize-then-report compaction for long sessions (ARCHITECTURE.md §8.2).
    static func compactIfNeeded(_ transcript: String, provider: Provider, apiKey: String) async -> (String, Bool) {
        guard transcript.count > transcriptCharBudget else { return (transcript, false) }
        let chars = Array(transcript)
        var chunks: [String] = []
        var i = 0
        while i < chars.count && chunks.count < maxChunks {
            let end = min(i + chunkCharSize, chars.count)
            chunks.append(String(chars[i..<end]))
            i = end
        }
        let caller = StructuredCaller(provider: provider)
        var summaries: [String] = []
        for chunk in chunks {
            let req = StructuredRequest(
                systemPrompt: "将这段口语转录压缩为要点摘要，保留关键观点、金句与明显的表达问题。≤200字。",
                userMessage: chunk,
                schemaJSON: (try? Schema.encode(Schema.object(["summary": Schema.string()], required: ["summary"]))) ?? Data(),
                schemaName: "chunk_summary",
                maxTokens: 512
            )
            if let obj = try? await caller.call(req, apiKey: apiKey),
               let s = obj["summary"] as? String {
                summaries.append(s)
            }
        }
        return (summaries.joined(separator: "\n\n"), true)
    }

    static func buildUserMessage(transcript: String, stats: ReportDataStats, inputs: ReportInputs, compacted: Bool) -> String {
        let byWord = Dictionary(grouping: inputs.fillerHits, by: { $0.word }).mapValues { $0.count }
        let fillerList = byWord.isEmpty ? "（无）" : byWord.map { "\($0.key) ×\($0.value)" }.joined(separator: "，")
        let replaceList = inputs.replacements.isEmpty ? "（无）" : inputs.replacements.map { "\($0.original) → \($0.suggestions.joined(separator: "/"))" }.joined(separator: "；")
        let statsLine = "时长\(String(format: "%.0f", stats.duration_sec))秒 / \(stats.char_count)字 / \(String(format: "%.0f", stats.speech_rate_chars_per_min))字每分钟 / 填充词\(stats.filler_count)次 / 重复\(stats.repetition_count)次"
        return """
        \(compacted ? "【注意】转录过长，已先按块摘要后分析。以下是摘要：" : "以下是转录文本：")

        \(transcript)

        ——
        本地预计算统计（参考）：\(statsLine)
        填充词分布：\(fillerList)
        已检测的笼统词替换建议：\(replaceList)
        """
    }

    static func offlinePositioning(scores: OfflineScores) -> String {
        let p = scores.penalties
        let worst = [("填充词与笼统词", Swift.max(p.filler, p.vague)),
                     ("重复", p.repetition),
                     ("句子节奏", p.variance),
                     ("语速", p.pace)].max(by: { $0.1 < $1.1 })?.0
        return "一个有潜力的表达者，当前主要被\(worst ?? "细节")拖了后腿；这是离线快速评估，连接 AI 可获得更细致分析。"
    }

    static func offlineBehavior(inputs: ReportInputs, stats: LocalStats) -> ReportBehaviorPatterns? {
        let byWord = Dictionary(grouping: inputs.fillerHits, by: { $0.word }).mapValues { $0.count }
        let peakPhase = peakFillerPhase(inputs: inputs)
        let pattern = ReportFillerPattern(
            count: inputs.fillerHits.count,
            per_min: Scoring.fillerRatePerMin(stats),
            peak_when: peakPhase,
            by_word: byWord
        )
        return ReportBehaviorPatterns(
            filler: pattern,
            avoidance: "（离线模式：需 AI 分析回避/间接表达模式）",
            hesitation: "（离线模式：需 AI 分析犹豫模式）",
            directness_score: Int((Scoring.offlineScores(stats).precision * 100).rounded())
        )
    }

    /// Temporal-phase heuristic for when fillers burst most: 开场 / 展开 / 收尾.
    static func peakFillerPhase(inputs: ReportInputs) -> String {
        guard !inputs.segments.isEmpty else { return "（数据不足）" }
        let n = inputs.segments.count
        guard n >= 3 else { return "全程" }
        let cuts = [n / 3, 2 * n / 3]
        var phaseCounts = [0, 0, 0]
        for (idx, seg) in inputs.segments.enumerated() {
            let phase = idx < cuts[0] ? 0 : (idx < cuts[1] ? 1 : 2)
            phaseCounts[phase] += inputs.fillerHits.filter { $0.segmentId == seg.id }.count
        }
        let labels = ["开场", "展开", "收尾"]
        let maxIdx = phaseCounts.firstIndex(of: phaseCounts.max() ?? 0) ?? 0
        return "\(labels[maxIdx])阶段较多"
    }

    static func offlineHighlights(inputs: ReportInputs) -> [ReportHighlight] {
        // Local heuristic: the opening sentence is a candidate "hook".
        guard let first = inputs.segments.first else { return [] }
        guard let firstSentence = LinguisticSentences.first(in: first.effectiveText) else { return [] }
        let opener = String(firstSentence.prefix(60))
        guard !opener.isEmpty else { return [] }
        return [ReportHighlight(type: "hook", quote: opener, reason: "开场首句（自动识别；连接 AI 可获得更准的亮点分析）")]
    }

    static func offlineNextPractice(scores: OfflineScores) -> ReportNextPractice {
        let p = scores.penalties
        var actions: [String] = []
        var core: String
        if p.filler >= p.vague && p.filler >= 0.3 {
            core = "减少填充词：思想卡顿时停下来不说话，而不是用「然后/就是」填补。"
            actions.append("录前设定一句口头禅替代：把「然后」换成停顿。")
        } else if p.vague >= 0.3 {
            core = "提升用词精确度：把笼统词换成更具体的表达。"
            actions.append("自检每个「想/很多/厉害」，尝试给出更精确的同义词。")
        } else if p.variance >= 0.3 {
            core = "改善句子节奏：长句拆短，长短交替。"
        } else if p.pace >= 0.3 {
            core = "调整语速至 200-300 字/分钟的舒适区间。"
        } else {
            core = "保持当前节奏，继续打磨结构与例证。"
        }
        if actions.isEmpty { actions = ["下次录音时专注执行核心方向。"] }
        return ReportNextPractice(core_direction: core, actions: actions)
    }
}
