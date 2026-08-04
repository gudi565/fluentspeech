import SwiftUI
import Charts
import FluentSpeechCore

// A rich, native SwiftUI rendering of `Report` — replaces the plain-Markdown `ReportSheet`.
// Covers the SAME sections as `MarkdownExporter.render` (总评 / 亮点 / 逐句 / 词汇 / 行为 / 说服力 /
// 情感 / 数据 / 五维 / 下次重点 / 逐字稿). LLM-only sections that are nil in offline mode
// (`behavior_patterns`, `persuasion_structure`, `emotional_tone`, `next_practice_focus`) degrade
// to a disabled "需联网 AI 分析" card instead of disappearing, so the user sees what they're missing.
//
// Self-contained: imports SwiftUI + Charts + FluentSpeechCore only. macOS 14+ (Package.swift).
// Swift-6-clean: `Report` is `Sendable`; the view lives its life on the MainActor like any SwiftUI view.

struct ReportView: View {
    let report: Report
    var transcript: String?
    var onExport: (() -> Void)?
    var onClose: (() -> Void)?

    @State private var expandedRewrites: Set<Int> = []

    init(report: Report, transcript: String? = nil,
         onExport: (() -> Void)? = nil, onClose: (() -> Void)? = nil) {
        self.report = report
        self.transcript = transcript
        self.onExport = onExport
        self.onClose = onClose
    }

    var body: some View {
        VStack(spacing: 0) {
            headerBar
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    headerCard
                    subScoresCard
                    if !report.highlights.isEmpty { highlightsCard }
                    if !report.per_sentence_rewrites.isEmpty { rewritesCard }
                    if !report.word_replacements.isEmpty { wordReplacementsCard }
                    behaviorSection
                    persuasionSection
                    toneSection
                    dataStatsCard
                    nextPracticeSection
                    if let t = transcript, !t.isEmpty { transcriptCard(t) }
                }
                .padding(16)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .frame(minWidth: 720, minHeight: 560)
    }

    // MARK: - Toolbar

    private var headerBar: some View {
        HStack {
            Text("深度报告").font(.headline)
            Spacer()
            if let onExport {
                Button("导出 .md", systemImage: "square.and.arrow.up") { onExport() }
            }
            if let onClose {
                Button("关闭") { onClose() }.keyboardShortcut(.cancelAction)
            }
        }
        .padding(12)
    }

    // MARK: - Header (total score + positioning + offline/model badge)

    private var headerCard: some View {
        HStack(alignment: .firstTextBaseline, spacing: 18) {
            VStack(spacing: 0) {
                Text("\(report.total_score)")
                    .font(.system(size: 56, weight: .heavy, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(scoreColor(report.total_score))
                Text("/ 100").font(.caption).foregroundStyle(.secondary)
            }
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    Text(ratingLabel)
                        .font(.callout.bold())
                        .padding(.horizontal, 10).padding(.vertical, 3)
                        .background(scoreColor(report.total_score).opacity(0.15), in: Capsule())
                    if report.offline {
                        badge("离线模式", systemImage: "wifi.slash")
                    } else {
                        badge("AI 分析", systemImage: "sparkles")
                    }
                    if let mid = report.model_id, !mid.isEmpty {
                        badge(mid, systemImage: "cpu")
                    }
                }
                Text(report.positioning.isEmpty ? "—" : report.positioning)
                    .font(.body)
                    .fixedSize(horizontal: false, vertical: true)
                Text("生成于 \(formatTimestamp(report.generated_at_ms)) · schema \(report.schema_version)")
                    .font(.caption2).foregroundStyle(.tertiary)
            }
            Spacer(minLength: 0)
        }
        .cardStyle()
    }

    // MARK: - Five sub-scores (clarity / precision / structure / engagement / pace, 0..1)

    private var subScoresCard: some View {
        let items: [(String, Double)] = [
            ("清晰", report.scoring.clarity),
            ("精炼", report.scoring.precision),
            ("结构", report.scoring.structure),
            ("感染力", report.scoring.engagement),
            ("节奏", report.scoring.pace),
        ]
        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                sectionTitle("五维评分")
                Spacer()
                Text("各维度等权 20%").font(.caption2).foregroundStyle(.tertiary)
            }
            Chart(items, id: \.0) { dim, val in
                BarMark(
                    x: .value("得分", val),
                    y: .value("维度", dim)
                )
                .foregroundStyle(barColor(val))
                .cornerRadius(3)
                .annotation(position: .trailing) {
                    Text("\(Int((val * 100).rounded()))%")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }
            .chartXScale(domain: 0...1)
            .chartXAxis {
                AxisMarks(values: [0, 0.25, 0.5, 0.75, 1.0]) { value in
                    AxisGridLine()
                    AxisValueLabel {
                        if let d = value.as(Double.self) { Text("\(Int(d * 100))%") }
                    }
                }
            }
            .chartYAxis {
                AxisMarks(values: items.map { $0.0 }) { AxisValueLabel().font(.callout) }
            }
            .chartLegend(.hidden)
            .frame(height: 190)
        }
        .cardStyle()
    }

    // MARK: - Highlights (type chip + quote + reason)

    private var highlightsCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            sectionTitle("亮点")
            ForEach(Array(report.highlights.enumerated()), id: \.offset) { _, h in
                VStack(alignment: .leading, spacing: 6) {
                    chip(h.type, tint: .green)
                    Text("“\(h.quote)”")
                        .font(.callout)
                        .fixedSize(horizontal: false, vertical: true)
                    if !h.reason.isEmpty {
                        Text(h.reason)
                            .font(.footnote).foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(10)
                .background(Color.green.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
            }
        }
        .cardStyle()
    }

    // MARK: - Per-sentence rewrites (collapsible: original -> rewrite -> reason)

    private var rewritesCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            sectionTitle("逐句分析（\(report.per_sentence_rewrites.count)）")
            ForEach(Array(report.per_sentence_rewrites.enumerated()), id: \.offset) { idx, r in
                VStack(alignment: .leading, spacing: 6) {
                    Button {
                        if expandedRewrites.contains(idx) {
                            expandedRewrites.remove(idx)
                        } else {
                            expandedRewrites.insert(idx)
                        }
                    } label: {
                        HStack(alignment: .top, spacing: 8) {
                            Image(systemName: expandedRewrites.contains(idx) ? "chevron.down" : "chevron.right")
                                .font(.caption).foregroundStyle(.secondary)
                                .frame(width: 12, alignment: .center)
                            VStack(alignment: .leading, spacing: 4) {
                                Text(r.original)
                                    .foregroundStyle(.secondary)
                                    .strikethrough(true, color: .secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                                HStack(alignment: .firstTextBaseline, spacing: 4) {
                                    Image(systemName: "arrow.turn.down.right")
                                        .font(.caption2).foregroundStyle(.tint)
                                    Text(r.rewrite)
                                        .foregroundStyle(.primary)
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                            }
                            Spacer(minLength: 0)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    if expandedRewrites.contains(idx), !r.reason.isEmpty {
                        Text("原因：\(r.reason)")
                            .font(.footnote).foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.leading, 20)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .padding(10)
                .background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
            }
        }
        .cardStyle()
    }

    // MARK: - Word replacements (original -> suggestion chips)

    private var wordReplacementsCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            sectionTitle("词汇替换建议")
            ForEach(Array(report.word_replacements.enumerated()), id: \.offset) { _, w in
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 6) {
                        Image(systemName: "xmark.circle.fill")
                            .font(.caption).foregroundStyle(.red)
                        Text(w.original)
                            .strikethrough(true, color: .red)
                            .font(.callout)
                        Spacer(minLength: 0)
                    }
                    HStack(spacing: 6) {
                        Image(systemName: "checkmark.circle.fill")
                            .font(.caption).foregroundStyle(.green)
                        ForEach(w.suggestions, id: \.self) { s in
                            chip(s, tint: .accentColor)
                        }
                        Spacer(minLength: 0)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(10)
                .background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
            }
        }
        .cardStyle()
    }

    // MARK: - Behavior patterns (optional)

    @ViewBuilder private var behaviorSection: some View {
        if let bp = report.behavior_patterns {
            VStack(alignment: .leading, spacing: 12) {
                sectionTitle("行为模式分析")
                HStack(spacing: 12) {
                    metricTile("填充词", "\(bp.filler.count) 次")
                    metricTile("频率", String(format: "%.1f", bp.filler.per_min), subtitle: "次 / 分钟")
                    metricTile("直接性", "\(bp.directness_score)", subtitle: "/ 100")
                }
                if !bp.filler.peak_when.isEmpty {
                    labeledRow("高发场景", bp.filler.peak_when)
                }
                if !bp.filler.by_word.isEmpty {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("分词频次").font(.caption).foregroundStyle(.secondary)
                        fillerByWordChart(bp.filler.by_word)
                    }
                }
                if !bp.avoidance.isEmpty { labeledRow("回避 / 间接", bp.avoidance) }
                if !bp.hesitation.isEmpty { labeledRow("犹豫模式", bp.hesitation) }
                directnessBar(bp.directness_score)
            }
            .cardStyle()
        } else {
            disabledCard("行为模式分析")
        }
    }

    // MARK: - Persuasion structure (optional)

    @ViewBuilder private var persuasionSection: some View {
        if let ps = report.persuasion_structure {
            VStack(alignment: .leading, spacing: 10) {
                sectionTitle("说服力结构")
                labeledRow("主题", ps.topic)
                if !ps.core_point.isEmpty { labeledRow("核心观点", ps.core_point) }
                HStack(spacing: 10) {
                    checkmark("钩子", ps.has_hook)
                    checkmark("论据", ps.has_argument)
                    checkmark("号召收尾", ps.has_cta)
                    Spacer(minLength: 0)
                }
                if !ps.note.isEmpty {
                    Text(ps.note)
                        .font(.footnote).foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(8)
                        .background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .cardStyle()
        } else {
            disabledCard("说服力结构")
        }
    }

    // MARK: - Emotional tone (optional)

    @ViewBuilder private var toneSection: some View {
        if let tone = report.emotional_tone {
            VStack(alignment: .leading, spacing: 10) {
                sectionTitle("情感色彩")
                if !tone.dominant_categories.isEmpty {
                    HStack(spacing: 6) {
                        ForEach(tone.dominant_categories, id: \.self) { cat in
                            chip(cat, tint: .purple)
                        }
                        Spacer(minLength: 0)
                    }
                }
                if !tone.polarity_balance.isEmpty { labeledRow("情感倾向", tone.polarity_balance) }
                if !tone.evidence.isEmpty { labeledRow("证据", tone.evidence) }
            }
            .cardStyle()
        } else {
            disabledCard("情感色彩")
        }
    }

    // MARK: - Data stats (always present)

    private var dataStatsCard: some View {
        let d = report.data_stats
        return VStack(alignment: .leading, spacing: 10) {
            sectionTitle("数据")
            LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible()), GridItem(.flexible())],
                      spacing: 8) {
                stat("时长", String(format: "%.0f 秒", d.duration_sec))
                stat("字数", "\(d.char_count)")
                stat("词数", "\(d.word_count)")
                stat("语速", String(format: "%.0f", d.speech_rate_chars_per_min), subtitle: "字 / 分钟")
                stat("WPM", String(format: "%.0f", d.speech_rate_wpm))
                stat("表达密度", String(format: "%.2f", d.expression_density))
                stat("填充词", "\(d.filler_count)")
                stat("重复", "\(d.repetition_count)")
                stat("笼统词", "\(d.vague_word_count)")
            }
        }
        .cardStyle()
    }

    // MARK: - Next practice focus (optional)

    @ViewBuilder private var nextPracticeSection: some View {
        if let next = report.next_practice_focus {
            VStack(alignment: .leading, spacing: 10) {
                sectionTitle("下次练习重点")
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Image(systemName: "target").foregroundStyle(.tint)
                    Text(next.core_direction).font(.body.bold())
                    Spacer(minLength: 0)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(10)
                .background(Color.accentColor.opacity(0.1), in: RoundedRectangle(cornerRadius: 8))
                ForEach(Array(next.actions.enumerated()), id: \.offset) { _, a in
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Image(systemName: "arrow.right.circle.fill")
                            .font(.caption).foregroundStyle(.tint)
                        Text(a).font(.footnote)
                            .fixedSize(horizontal: false, vertical: true)
                        Spacer(minLength: 0)
                    }
                }
            }
            .cardStyle()
        } else {
            disabledCard("下次练习重点")
        }
    }

    // MARK: - Transcript (optional)

    private func transcriptCard(_ t: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            sectionTitle("逐字稿")
            Text(t)
                .font(.callout).foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
        }
        .cardStyle()
    }

    // MARK: - Building blocks

    private func sectionTitle(_ s: String) -> some View {
        Text(s).font(.headline)
    }

    private func badge(_ text: String, systemImage: String) -> some View {
        HStack(spacing: 4) {
            Image(systemName: systemImage).font(.caption2)
            Text(text).font(.caption2)
        }
        .padding(.horizontal, 8).padding(.vertical, 3)
        .background(Color.secondary.opacity(0.15), in: Capsule())
    }

    private func chip(_ text: String, tint: Color = .secondary) -> some View {
        Text(text)
            .font(.caption2.weight(.medium))
            .padding(.horizontal, 8).padding(.vertical, 3)
            .background(tint.opacity(0.15), in: Capsule())
    }

    private func metricTile(_ title: String, _ value: String, subtitle: String? = nil) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).font(.caption2).foregroundStyle(.secondary)
            Text(value).font(.title3.bold().monospacedDigit())
            if let subtitle { Text(subtitle).font(.caption2).foregroundStyle(.tertiary) }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(10)
        .background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
    }

    private func stat(_ title: String, _ value: String, subtitle: String? = nil) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).font(.caption2).foregroundStyle(.secondary)
            Text(value).font(.callout.bold().monospacedDigit())
            if let subtitle { Text(subtitle).font(.caption2).foregroundStyle(.tertiary) }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(8)
        .background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
    }

    private func labeledRow(_ label: String, _ content: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(label)
                .font(.caption).foregroundStyle(.secondary)
                .frame(width: 84, alignment: .leading)
            Text(content)
                .font(.footnote)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
    }

    private func checkmark(_ label: String, _ on: Bool) -> some View {
        HStack(spacing: 4) {
            Image(systemName: on ? "checkmark.circle.fill" : "xmark.circle")
                .foregroundStyle(on ? .green : .red)
            Text(label).font(.caption)
        }
        .padding(.horizontal, 10).padding(.vertical, 6)
        .background((on ? Color.green : Color.red).opacity(0.1), in: RoundedRectangle(cornerRadius: 8))
    }

    private func directnessBar(_ score: Int) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text("直接性").font(.caption).foregroundStyle(.secondary)
                Spacer()
                Text("\(score) / 100")
                    .font(.caption.bold().monospacedDigit())
                    .foregroundStyle(scoreColor(score))
            }
            ProgressView(value: Double(score), total: 100)
                .tint(scoreColor(score))
        }
    }

    private func disabledCard(_ title: String) -> some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(.headline)
                Text("需联网 AI 分析")
                    .font(.footnote).foregroundStyle(.tertiary)
            }
            Spacer()
            Image(systemName: "lock.fill")
                .imageScale(.large)
                .foregroundStyle(.tertiary)
        }
        .padding(16)
        .background(Color.gray.opacity(0.15), in: RoundedRectangle(cornerRadius: 12))
        .overlay(
            RoundedRectangle(cornerRadius: 12)
                .strokeBorder(Color.gray.opacity(0.3),
                              style: StrokeStyle(lineWidth: 1, dash: [4, 3]))
        )
    }

    // MARK: - Filler by-word chart

    private func fillerByWordChart(_ byWord: [String: Int]) -> some View {
        let entries = byWord.sorted { $0.value > $1.value }.prefix(8)
        let height = CGFloat(max(60, entries.count * 26))
        return Chart(Array(entries), id: \.key) { word, count in
            BarMark(
                x: .value("次数", count),
                y: .value("词", word)
            )
            .foregroundStyle(.orange)
            .cornerRadius(3)
            .annotation(position: .trailing) {
                Text("\(count)")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
        }
        .chartXAxis { AxisMarks() }
        .chartLegend(.hidden)
        .frame(height: height)
    }

    // MARK: - Formatting helpers

    private var ratingLabel: String {
        switch report.total_score {
        case 85...: return "优秀"
        case 70..<85: return "良好"
        case 55..<70: return "中等"
        default: return "待提升"
        }
    }

    private func scoreColor(_ v: Int) -> Color {
        switch v {
        case 80...: return .green
        case 60..<80: return .orange
        default: return .red
        }
    }

    private func barColor(_ v: Double) -> Color { scoreColor(Int(v * 100)) }

    private func formatTimestamp(_ ms: Int64) -> String {
        let date = Date(timeIntervalSince1970: TimeInterval(ms) / 1000)
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH:mm"
        return f.string(from: date)
    }
}

// MARK: - Card background

private extension View {
    func cardStyle() -> some View {
        self
            .padding(16)
            .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 12))
    }
}
