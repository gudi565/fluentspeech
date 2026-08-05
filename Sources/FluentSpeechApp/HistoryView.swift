import SwiftUI
import Charts
import AppKit
import FluentSpeechCore

// Separate read-only "历史会话" window (second WindowGroup). Deliberately NOT folded into the live
// three-pane window: the live FeedbackPane/AnalysisPane have no meaning for a past session, and
// entangling live-recording state with read-only state is a Swift 6 + UX hazard. Opened from the main
// window's "历史" toolbar button via @Environment(\.openWindow).

struct HistoryView: View {
    @EnvironmentObject var database: DatabaseStore
    @State private var selected: SessionSummary.ID?
    @State private var stats: [SessionStat] = []

    var body: some View {
        NavigationSplitView {
            List(database.sessions, selection: $selected) { s in
                SessionRow(summary: s).tag(s.id)
            }
            .navigationTitle("历史会话")
            .navigationSplitViewColumnWidth(min: 220, ideal: 260)
        } detail: {
            if let id = selected {
                SessionDetailView(sessionId: id).environmentObject(database)
            } else {
                // Default landing view: the "am I improving?" trend across all past sessions. Drilling
                // into a specific session (sidebar selection) swaps to SessionDetailView.
                TrendView(stats: stats)
            }
        }
        .frame(minWidth: 760, minHeight: 480)
        .task(id: database.ready) {
            await database.reload()
            await reloadStats()
        }
    }

    private func reloadStats() async {
        guard let db = database.db else { return }
        stats = (try? await db.recentSessionStats(limit: 50)) ?? []
    }
}

/// The "am I improving?" overview — the history window's default detail content (no session
/// selected). Two Swift Charts lines: filler rate (/min, lower is better) and total score (0–100,
/// higher is better). Cross-engine/model sessions are coloured so the reader can spot comparability
/// breaks (不同模型/引擎的分数不完全可比 — ARCHITECTURE.md §12 risk #9), with a footnote that fires
/// only when the plotted data actually spans more than one source.
struct TrendView: View {
    let stats: [SessionStat]

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                Text("趋势").font(.title2.bold())
                Text("跨会话的填充词频率与总评得分。同一引擎/模型内的纵向对比最有意义。")
                    .font(.callout).foregroundStyle(.secondary)

                if stats.isEmpty {
                    ContentUnavailableView("还没有历史数据",
                                           systemImage: "chart.xyaxis.line",
                                           description: Text("录制并生成报告后，这里会显示你的进步曲线。"))
                } else {
                    fillerRateChart
                    scoreChart
                    comparabilityFootnote
                }
            }.padding()
        }
    }

    // MARK: - Charts

    private var fillerRateChart: some View {
        let points = ratePoints
        return VStack(alignment: .leading, spacing: 6) {
            Text("填充词频率（越低越好）").font(.headline)
            if points.isEmpty {
                Text("暂无有效时长的会话。").font(.footnote).foregroundStyle(.tertiary)
            } else {
                Chart(points) { p in
                    LineMark(x: .value("时间", p.date), y: .value("填充词/分钟", p.perMin))
                        .foregroundStyle(by: .value("来源", p.source))
                        .interpolationMethod(.catmullRom)
                    PointMark(x: .value("时间", p.date), y: .value("填充词/分钟", p.perMin))
                        .foregroundStyle(by: .value("来源", p.source))
                }
                .chartXAxis {
                    AxisMarks(values: .automatic(desiredCount: 6)) { _ in
                        AxisGridLine(); AxisTick()
                        AxisValueLabel(format: .dateTime.month().day())
                    }
                }
                .frame(height: 200)
            }
        }
    }

    private var scoreChart: some View {
        let points = scorePoints
        return VStack(alignment: .leading, spacing: 6) {
            Text("总评得分（越高越好）").font(.headline)
            if points.isEmpty {
                Text("还没有生成过深度报告。").font(.footnote).foregroundStyle(.tertiary)
            } else {
                Chart(points) { p in
                    LineMark(x: .value("时间", p.date), y: .value("总评", p.score))
                        .foregroundStyle(by: .value("来源", p.source))
                        .interpolationMethod(.catmullRom)
                    PointMark(x: .value("时间", p.date), y: .value("总评", p.score))
                        .foregroundStyle(by: .value("来源", p.source))
                }
                .chartYScale(domain: 0 ... 100)
                .chartXAxis {
                    AxisMarks(values: .automatic(desiredCount: 6)) { _ in
                        AxisGridLine(); AxisTick()
                        AxisValueLabel(format: .dateTime.month().day())
                    }
                }
                .frame(height: 200)
            }
        }
    }

    /// Fires the "不同模型" honesty note only when the history actually mixes sources.
    private var comparabilityFootnote: some View {
        let distinct = Set(stats.map { sourceLabel($0) })
        return HStack(alignment: .top, spacing: 6) {
            if distinct.count > 1 { Image(systemName: "info.circle").foregroundStyle(.secondary) }
            Text(distinct.count > 1
                 ? "图中含多种引擎/模型（\(sortedSources)），跨来源的分数不完全可比，请重点看同一来源内的纵向变化。"
                 : "所有会话均来自同一引擎/模型（\(sortedSources)），纵向可比。")
                .font(.footnote).foregroundStyle(.secondary)
        }
        .padding(8)
        .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 8))
    }

    private var sortedSources: String { Set(stats.map { sourceLabel($0) }).sorted().joined(separator: "、") }

    // MARK: - Plot-point shaping

    private struct RatePoint: Identifiable {
        let id: Int64; let date: Date; let perMin: Double; let source: String
    }
    private struct ScorePoint: Identifiable {
        let id: Int64; let date: Date; let score: Int; let source: String
    }

    /// Only sessions that actually recorded something (duration > 0) carry a meaningful rate.
    private var ratePoints: [RatePoint] {
        stats.filter { $0.durationSec > 0 }.map {
            RatePoint(id: $0.startedAt,
                      date: Date(timeIntervalSince1970: TimeInterval($0.startedAt) / 1000),
                      perMin: $0.fillerRatePerMin, source: sourceLabel($0))
        }
    }
    /// Only sessions with a saved report carry a score.
    private var scorePoints: [ScorePoint] {
        stats.compactMap {
            guard let score = $0.totalScore else { return nil }
            return ScorePoint(id: $0.startedAt,
                              date: Date(timeIntervalSince1970: TimeInterval($0.startedAt) / 1000),
                              score: score, source: sourceLabel($0))
        }
    }

    /// One bucket per engine+model so the legend only splits when something actually differs.
    private func sourceLabel(_ s: SessionStat) -> String {
        let engine = s.engineId == "apple" ? "Apple" : "Whisper"
        if let m = s.modelId, !m.isEmpty { return "\(engine) · \(m)" }
        return engine
    }
}

private struct SessionRow: View {
    let summary: SessionSummary
    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(summary.title.isEmpty ? "（无标题）" : summary.title).font(.body).lineLimit(1)
            HStack(spacing: 6) {
                Text(dateStr).font(.caption).foregroundStyle(.secondary)
                if let dur = durationStr { Text("· \(dur)").font(.caption).foregroundStyle(.secondary) }
                Text("· \(summary.engineId == "apple" ? "Apple" : "Whisper")").font(.caption).foregroundStyle(.tertiary)
            }
        }
        .padding(.vertical, 2)
    }
    private var dateStr: String {
        Date(timeIntervalSince1970: TimeInterval(summary.startedAt) / 1000)
            .formatted(.dateTime.month().day().hour().minute())
    }
    private var durationStr: String? {
        guard let end = summary.endedAt else { return nil }
        let secs = Int((end - summary.startedAt) / 1000)
        return String(format: "%02d:%02d", secs / 60, secs % 60)
    }
}

struct SessionDetailView: View {
    let sessionId: UUID
    @EnvironmentObject var database: DatabaseStore
    @State private var summary: SessionSummary?
    @State private var segments: [TranscriptSegment] = []
    @State private var fillerCount = 0
    @State private var reportMarkdown: String?
    @State private var loaded = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                if let summary {
                    Text(summary.title.isEmpty ? "（无标题）" : summary.title).font(.title2.bold())
                    Text(metaText(for: summary)).font(.caption).foregroundStyle(.secondary)
                }
                if loaded && segments.isEmpty {
                    Text("该会话没有字幕（可能未录音或未持久化）。").foregroundStyle(.tertiary)
                }
                if !segments.isEmpty {
                    Text("字幕").font(.headline)
                    ForEach(segments) { seg in
                        Text(seg.effectiveText).frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                if let reportMarkdown {
                    Divider()
                    HStack {
                        Text("深度报告").font(.headline)
                        Spacer()
                        Button("导出 .md") { exportMarkdownFile(reportMarkdown, title: summary?.title ?? "报告") }
                    }
                    Text(reportMarkdown)
                        .font(.system(.body, design: .monospaced))
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .textSelection(.enabled)
                } else if loaded {
                    Text("该会话未生成报告。").foregroundStyle(.tertiary).font(.footnote)
                }
            }.padding()
        }
        .task(id: sessionId) { await load() }
    }

    private func metaText(for s: SessionSummary) -> String {
        var parts = [Date(timeIntervalSince1970: TimeInterval(s.startedAt) / 1000)
            .formatted(.dateTime.year().month().day().hour().minute())]
        parts.append("\(fillerCount) 填充词")
        parts.append(s.engineId == "apple" ? "Apple 语音" : "Whisper")
        return parts.joined(separator: " · ")
    }

    private func load() async {
        guard let db = database.db else { return }
        let all = (try? await db.recentSessions(limit: 5000)) ?? []
        summary = all.first { $0.id == sessionId }
        segments = (try? await db.loadSegments(sessionId: sessionId)) ?? []
        fillerCount = ((try? await db.loadFillerHits(sessionId: sessionId)) ?? []).count
        if let report = try? await db.loadReport(sessionId) {
            let transcript = segments.map { $0.effectiveText }.joined(separator: "\n")
            reportMarkdown = MarkdownExporter.render(report: report, transcript: transcript, title: summary?.title ?? "")
        } else {
            reportMarkdown = nil
        }
        loaded = true
    }
}

/// Shared Markdown export (NSSavePanel). Used by both the live session and the history detail.
func exportMarkdownFile(_ md: String, title: String) {
    let panel = NSSavePanel()
    panel.title = "导出报告"
    panel.nameFieldStringValue = "流畅对话-\(title).md"
    guard panel.runModal() == .OK, let url = panel.url else { return }
    try? md.write(to: url, atomically: true, encoding: .utf8)
}
