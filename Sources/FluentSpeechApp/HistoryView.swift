import SwiftUI
import AppKit
import FluentSpeechCore

// Separate read-only "历史会话" window (second WindowGroup). Deliberately NOT folded into the live
// three-pane window: the live FeedbackPane/AnalysisPane have no meaning for a past session, and
// entangling live-recording state with read-only state is a Swift 6 + UX hazard. Opened from the main
// window's "历史" toolbar button via @Environment(\.openWindow).

struct HistoryView: View {
    @EnvironmentObject var database: DatabaseStore
    @State private var selected: SessionSummary.ID?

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
                ContentUnavailableView("选择左侧一个会话", systemImage: "sidebar.left")
            }
        }
        .frame(minWidth: 760, minHeight: 480)
        .task(id: database.ready) { await database.reload() }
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
