import Foundation

// ARCHITECTURE.md §8.7 — render a Report (+ transcript + filler annotations) to Markdown for
// Desktop save / Obsidian. Pure function, fully testable.

public enum MarkdownExporter {
    public static func render(report: Report, transcript: String?, title: String) -> String {
        var lines: [String] = []
        lines.append("# \(title)")
        lines.append("")
        lines.append("> 生成时间：\(formatTimestamp(report.generated_at_ms)) · 模型：\(report.model_id ?? (report.offline ? "离线" : "未知")) · schema \(report.schema_version)\(report.offline ? " · 离线模式" : "")")
        lines.append("")

        lines.append("## 总评")
        lines.append("")
        lines.append("**评分：\(report.total_score) / 100**")
        lines.append("")
        lines.append(report.positioning)
        lines.append("")

        if !report.highlights.isEmpty {
            lines.append("## 亮点")
            lines.append("")
            for h in report.highlights {
                lines.append("- **[\(h.type)]** “\(h.quote)” — \(h.reason)")
            }
            lines.append("")
        }

        if !report.per_sentence_rewrites.isEmpty {
            lines.append("## 逐句分析")
            lines.append("")
            for r in report.per_sentence_rewrites {
                lines.append("- 原文：\(r.original)")
                lines.append("  - 改写：\(r.rewrite)")
                lines.append("  - 原因：\(r.reason)")
            }
            lines.append("")
        }

        if !report.word_replacements.isEmpty {
            lines.append("## 词汇替换建议")
            lines.append("")
            for w in report.word_replacements {
                lines.append("- \(w.original) → \(w.suggestions.joined(separator: " / "))")
            }
            lines.append("")
        }

        if let bp = report.behavior_patterns {
            lines.append("## 行为模式分析")
            lines.append("")
            lines.append("- 填充词：\(bp.filler.count) 次（约 \(String(format: "%.1f", bp.filler.per_min))/分钟），\(bp.filler.peak_when)。分词：\(bp.filler.by_word.map { "\($0.key) ×\($0.value)" }.joined(separator: "、"))")
            lines.append("- 回避/间接表达：\(bp.avoidance)")
            lines.append("- 犹豫模式：\(bp.hesitation)")
            lines.append("- 直接性评分：\(bp.directness_score) / 100")
            lines.append("")
        }

        if let ps = report.persuasion_structure {
            lines.append("## 说服力结构")
            lines.append("")
            lines.append("- 主题：\(ps.topic)")
            lines.append("- 钩子：\(ps.has_hook ? "✅" : "❌") · 核心观点：\(ps.core_point)")
            lines.append("- 论据：\(ps.has_argument ? "✅" : "❌") · 号召性收尾：\(ps.has_cta ? "✅" : "❌")")
            lines.append("- 点评：\(ps.note)")
            lines.append("")
        }

        if let tone = report.emotional_tone {
            lines.append("## 情感色彩")
            lines.append("")
            lines.append("- 主导：\(tone.dominant_categories.joined(separator: "、")) · \(tone.polarity_balance)")
            lines.append("- 证据：\(tone.evidence)")
            lines.append("")
        }

        lines.append("## 数据")
        lines.append("")
        let d = report.data_stats
        lines.append("- 总时长：\(String(format: "%.0f", d.duration_sec)) 秒")
        lines.append("- 总字数：\(d.char_count) · 词数：\(d.word_count)")
        lines.append("- 语速：\(String(format: "%.0f", d.speech_rate_chars_per_min)) 字/分钟（\(String(format: "%.0f", d.speech_rate_wpm)) wpm）")
        lines.append("- 填充词 \(d.filler_count) · 重复 \(d.repetition_count) · 笼统词 \(d.vague_word_count)")
        lines.append("- 表达密度：\(String(format: "%.2f", d.expression_density))")
        lines.append("")

        lines.append("## 五维评分")
        lines.append("")
        let s = report.scoring
        lines.append("- 清晰 \(pct(s.clarity)) · 精炼 \(pct(s.precision)) · 结构 \(pct(s.structure)) · 感染力 \(pct(s.engagement)) · 节奏 \(pct(s.pace))")
        lines.append("")

        if let next = report.next_practice_focus {
            lines.append("## 下次练习重点")
            lines.append("")
            lines.append("**核心方向：\(next.core_direction)**")
            lines.append("")
            for a in next.actions { lines.append("- \(a)") }
            lines.append("")
        }

        if let transcript, !transcript.isEmpty {
            lines.append("## 逐字稿")
            lines.append("")
            lines.append("```text")
            lines.append(transcript)
            lines.append("```")
            lines.append("")
        }

        return lines.joined(separator: "\n")
    }

    private static func pct(_ x: Double) -> String { "\(Int((x * 100).rounded()))%" }

    private static func formatTimestamp(_ ms: Int64) -> String {
        let date = Date(timeIntervalSince1970: TimeInterval(ms) / 1000.0)
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH:mm"
        return f.string(from: date)
    }
}
