import SwiftUI
import AppKit
import UniformTypeIdentifiers
import FluentSpeechCore

// ARCHITECTURE.md §10 — three-pane main window. The recording pipeline (mic → Whisper → AnalysisActor)
// is wired on the user's machine; this shell renders the layout, settings, and a session view model
// that the real pipeline will feed. Severity-gated nudges + Coach/DND are surfaced here.

@main
struct FluentSpeechApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @StateObject private var store = SettingsStore()
    @StateObject private var capabilities = AppCapabilitiesWrapper()
    @StateObject private var database = DatabaseStore()
    @StateObject private var modelStore = ModelStore()

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(store)
                .environmentObject(capabilities)
                .environmentObject(database)
                .environmentObject(modelStore)
                .frame(minWidth: 980, minHeight: 600)
                .sheet(isPresented: $store.needsOnboarding) {
                    OnboardingView().environmentObject(store).environmentObject(modelStore)
                }
        }
        .commands {
            CommandGroup(replacing: .appSettings) {
                Button("设置…") { NSApp.sendAction(Selector(("showSettingsWindow:")), to: nil, from: nil) }
            }
        }
        // Read-only history browser — separate window so it doesn't entangle with live recording.
        WindowGroup("历史会话", id: "history") {
            HistoryView().environmentObject(database)
        }
        Settings {
            SettingsView().environmentObject(store).environmentObject(capabilities)
        }
    }
}

// `swift run` launches a bare executable (no .app bundle), so macOS doesn't auto-activate it as a
// regular GUI app — no Dock icon, no Cmd-Tab, window hidden behind the terminal. Force a regular
// activation policy + bring to front on launch.
final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationWillFinishLaunching(_ notification: Notification) {
        // Ensure the documented "small (recommended)" model default is honored at runtime — @AppStorage's
        // in-memory default doesn't call register(defaults:), so a raw UserDefaults read pre-Settings
        // returned nil → engine silently built base/null instead of small.
        UserDefaults.standard.register(defaults: ["whisperModel": "small", "engineChoice": "whisper"])
        NSApp?.setActivationPolicy(.regular)   // register Dock icon / Cmd-Tab before launch completes
    }
    func applicationDidFinishLaunching(_ notification: Notification) {
        try? FileManager.default.removeItem(atPath: "/tmp/fsdiag.log")   // fresh diag log per launch
        Diag.log("[app] launched pid=\(ProcessInfo.processInfo.processIdentifier)")
        NSApp?.activate(ignoringOtherApps: true)   // force to front
        // Auto-update: no-op until Sparkle is linked (#if canImport(Sparkle) in UpdaterController).
        MainActor.assumeIsolated { UpdaterController.start() }
    }
}

// MARK: - Capabilities bridge (AppCapabilities is @MainActor in core)

@MainActor
final class AppCapabilitiesWrapper: ObservableObject {
    @Published var llmAvailable = false
    @Published var realtimeAIOffline = false
    private var cancellable: Any?

    init() { refresh() }
    func refresh() {
        // Reflects whether a usable API key + provider are configured.
        llmAvailable = false
        realtimeAIOffline = true
    }
}

// MARK: - Content (three panes)

struct ContentView: View {
    @EnvironmentObject var store: SettingsStore
    @EnvironmentObject var database: DatabaseStore
    @EnvironmentObject var modelStore: ModelStore
    @Environment(\.openWindow) private var openWindow
    @StateObject private var session = SessionViewModel()

    var body: some View {
        VStack(spacing: 0) {
            toolbar
            Divider()
            HStack(spacing: 0) {
                CaptionPane(segments: session.segments, segmentTokens: session.segmentTokens)
                    .frame(maxWidth: .infinity)
                Divider()
                AnalysisPane(fillerCount: session.fillerCount, perMin: session.fillerPerMin, duration: session.durationText)
                    .frame(width: 260)
                Divider()
                FeedbackPane(triggers: session.liveTriggers, dnd: store.coachDND)
                    .frame(width: 300)
            }
            banner
        }
        .navigationTitle(session.title)
        .toolbar { ToolbarItem(placement: .navigation) { enginePicker } }
        .sheet(isPresented: Binding(get: { session.report != nil },
                                    set: { if !$0 { session.report = nil } })) {
            if let r = session.report {
                ReportSheet(report: r,
                            onExport: { session.exportReport() },
                            onClose: { session.report = nil })
            }
        }
        .onAppear { session.db = database.db }
    }

    private var toolbar: some View {
        HStack(spacing: 12) {
            Button { session.toggleRecording(preferredEngine: store.preferredEngine) } label: {
                Label(session.isRecording ? "停止" : "开始", systemImage: session.isRecording ? "stop.fill" : "record.circle.fill")
            }
            .tint(session.isRecording ? .red : .accentColor)
            .buttonStyle(.borderedProminent)
            .disabled(!store.hasUsableEngine || session.generatingReport)

            Toggle(isOn: $store.coachDND) { Label("专注模式", systemImage: "graduationcap.fill") }
                .toggleStyle(.button)

            Button { session.generateReport(llm: store.makeProvider()) } label: {
                Label(session.generatingReport ? "生成中…" : "生成报告", systemImage: "doc.text.magnifyingglass")
            }
            .disabled(session.isRecording || session.segments.isEmpty || session.generatingReport)

            Button { openWindow(id: "history") } label: {
                Label("历史", systemImage: "clock.arrow.circlepath")
            }

            Spacer()
            Text(session.durationText).monospacedDigit().foregroundStyle(.secondary)
            Text("·").foregroundStyle(.tertiary)
            Text("\(session.fillerCount) 填充词").foregroundStyle(.secondary)
        }
        .padding(10)
    }

    private var enginePicker: some View {
        Picker("引擎", selection: $store.preferredEngine) {
            Text("Whisper（需下载）").tag(SettingsStore.EngineChoice.whisper)
            Text("Apple 语音（设备端）").tag(SettingsStore.EngineChoice.apple)
        }
        .pickerStyle(.menu)
        .labelsHidden()
    }

    @ViewBuilder private var banner: some View {
        if let err = session.lastError {
            HStack(spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.red)
                Text(err).font(.footnote).foregroundStyle(.red).lineLimit(2)
                Spacer()
                Button("清除") { session.lastError = nil }.font(.footnote)
            }
            .padding(10).background(.red.opacity(0.08))
        } else if store.preferredEngine == .whisper && store.whisperModelPath == nil {
            HStack(spacing: 10) {
                Image(systemName: "arrow.down.circle.fill").foregroundStyle(.tint)
                Text("Whisper 模型未下载（\(store.whisperModel)，约 \(store.whisperModel == "tiny" ? "74" : store.whisperModel == "base" ? "142" : "466") MB）").foregroundStyle(.secondary).lineLimit(1)
                Spacer()
                inlineDownloadControl
            }
            .padding(10).background(.thinMaterial)
            .onAppear { modelStore.refresh() }
        } else if !store.hasUsableEngine {
            HStack {
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                Text("尚未就绪：Whisper 模型未下载，且设备端普通话未启用。请在设置或首启向导中完成。")
                Spacer()
            }
            .padding(10).background(.thinMaterial)
        } else if !session.isRecording && session.segments.isEmpty {
            HStack {
                Image(systemName: "mic.fill").foregroundStyle(.secondary)
                Text("点「开始」录制一段表达，结束时可生成分析报告。").foregroundStyle(.secondary)
                Spacer()
            }
            .padding(10)
        }
    }

    /// Compact download/progress control for the selected Whisper model (lives in the banner).
    @ViewBuilder private var inlineDownloadControl: some View {
        let m = store.whisperModel
        switch modelStore.status[m] ?? .notDownloaded {
        case .ready:
            Label("已就绪", systemImage: "checkmark.circle.fill").foregroundStyle(.green).font(.footnote)
        case .downloading(let p):
            HStack(spacing: 6) {
                ProgressView(value: p).frame(width: 110)
                Text("\(Int(p * 100))%").font(.caption2).monospacedDigit().frame(width: 36, alignment: .trailing)
            }
        case .failed(let reason):
            Button("重试") { modelStore.download(m) }.controlSize(.small)
                .help(reason)
        case .notDownloaded:
            Button("下载") { modelStore.download(m) }.controlSize(.small)
        }
    }
}

// MARK: - Panes

struct CaptionPane: View {
    let segments: [TranscriptSegment]
    /// Per-segment-id analyzed tokens (filler/particle/vague/…), kept by SessionViewModel from each
    /// `.committed` update. Segments without an entry (e.g. legacy/DB-loaded) render as plain text.
    var segmentTokens: [UUID: [AnalyzedToken]] = [:]
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                if segments.isEmpty {
                    Text("实时字幕将显示在这里。").foregroundStyle(.tertiary).padding()
                    Spacer()
                } else {
                    ForEach(segments) { seg in
                        CaptionSegmentView(text: seg.effectiveText, tokens: segmentTokens[seg.id] ?? [])
                    }
                }
            }.padding()
        }
    }
}

struct AnalysisPane: View {
    let fillerCount: Int
    let perMin: Double
    let duration: String
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("表达分析").font(.headline)
            StatTile(title: "填充词", value: "\(fillerCount)", subtitle: String(format: "%.1f/分钟", perMin))
            StatTile(title: "时长", value: duration)
            Spacer()
        }.padding()
    }
}

struct FeedbackPane: View {
    let triggers: [RuleTrigger]
    let dnd: Bool
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("实时反馈").font(.headline)
                Spacer()
                if dnd { Text("专注").font(.caption).padding(.horizontal, 8).padding(.vertical, 2).background(.secondary.opacity(0.15), in: Capsule()) }
            }
            if dnd {
                Text("专注模式已开启：实时轻推被静默，仅记录到报告。").font(.footnote).foregroundStyle(.secondary)
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(triggers.filter { dnd ? false : $0.severity == .high }) { t in
                        FeedbackCard(trigger: t)
                    }
                }
            }
        }.padding()
    }
}

struct FeedbackCard: View {
    let trigger: RuleTrigger
    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(trigger.ruleKind.localizedTitle).font(.caption.bold())
                Spacer()
                Text(severityLabel).font(.caption2).foregroundStyle(severityColor)
            }
            Text(trigger.message).font(.callout)
            if !trigger.evidence.isEmpty {
                Text("“\(trigger.evidence)”").font(.caption).foregroundStyle(.secondary).italic()
            }
        }
        .padding(8)
        .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 8))
    }
    private var severityLabel: String { switch trigger.severity { case .high: "警告"; case .med: "建议"; case .low: "提示" } }
    private var severityColor: Color { switch trigger.severity { case .high: .red; case .med: .orange; case .low: .gray } }
}

struct StatTile: View {
    let title: String; let value: String; var subtitle: String? = nil
    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).font(.caption).foregroundStyle(.secondary)
            Text(value).font(.title3.bold().monospacedDigit())
            if let subtitle { Text(subtitle).font(.caption2).foregroundStyle(.tertiary) }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(10).background(.thinMaterial, in: RoundedRectangle(cornerRadius: 8))
    }
}

struct ReportSheet: View {
    let report: Report
    let onExport: () -> Void
    let onClose: () -> Void
    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("深度报告").font(.headline)
                Spacer()
                Button("导出 .md") { onExport() }
                Button("关闭") { onClose() }.keyboardShortcut(.cancelAction)
            }.padding(12)
            Divider()
            ScrollView {
                ReportView(report: report)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding()
            }
        }
        .frame(minWidth: 760, minHeight: 600)
    }
}

// MARK: - Session view model
//
// 总装接线：Record → AudioCapture → WhisperEngine → AnalysisActor → 这里的 @Published 状态。
// AnalysisActor 是 actor，跨边界用 AsyncStream<AnalysisUpdate> 回灌；@MainActor 这里只做展示映射。
// Whisper 默认用 NullWhisperBackend（模型未就绪时诚实停机，见 CWhisper/README）；接入 XCFramework
// 后 CWhisperBackend 自动接管。严重度门控：录音期只浮现 HIGH（§10.1）。

@MainActor
final class SessionViewModel: ObservableObject {
    @Published var isRecording = false
    @Published var title = "新练习"
    @Published var segments: [TranscriptSegment] = []
    @Published var fillerCount = 0
    @Published var liveTriggers: [RuleTrigger] = []
    @Published var currentPartial: String?
    /// Per-segment analyzed tokens that drive caption coloring (filler red, particle gray, vague
    /// underlined). Keyed by segment id so a `ForEach(segments)` can look up each segment's tokens.
    @Published var segmentTokens: [UUID: [AnalyzedToken]] = [:]
    @Published var droppedNotices = 0
    @Published var lastError: String?
    @Published var reportMarkdown: String?       // raw markdown, used by exportReport()
    @Published var report: Report?               // structured report, rendered via ReportView
    @Published var reportError: String?
    @Published var generatingReport = false       // true while the LLM report call is in flight

    // Accumulated across the session for the end-of-session report (from each .committed).
    private var allFillerHits: [FillerHit] = []
    private var allReplacements: [WordReplacement] = []
    private var repetitionCount = 0

    private var capture: AudioCapture?
    private var analysis: AnalysisActor?
    private var updateTask: Task<Void, Never>?
    var db: AppDatabase?                       // set by ContentView; powers session/report persistence
    private var currentSessionId: UUID?

    var fillerPerMin: Double {
        guard let first = segments.first, let last = segments.last, last.endMs > first.startMs else { return 0 }
        let mins = Double(last.endMs - first.startMs) / 60_000
        return mins > 0 ? Double(fillerCount) / mins : 0
    }
    var durationText: String {
        guard let first = segments.first?.startMs, let last = segments.last?.endMs else { return "00:00" }
        let secs = Int((last - first) / 1000)
        return String(format: "%02d:%02d", secs / 60, secs % 60)
    }

    func toggleRecording(preferredEngine: SettingsStore.EngineChoice) {
        Diag.log("[ui] toggleRecording engine=\(preferredEngine) isRecording=\(isRecording)")
        isRecording ? stop() : start(preferredEngine: preferredEngine)
    }

    private func start(preferredEngine: SettingsStore.EngineChoice) {
        let sid = UUID()
        let capture = AudioCapture()
        self.capture = capture
        self.currentSessionId = sid
        lastError = nil
        allFillerHits = []; allReplacements = []; repetitionCount = 0
        segmentTokens = [:]
        reportMarkdown = nil; report = nil; reportError = nil

        updateTask?.cancel()
        updateTask = Task { [weak self] in
            guard let self else { return }
            // Mic permission: request explicitly up front. inputNode access alone doesn't reliably
            // prompt (esp. for the unsigned swift-run binary); without this, capture.start() throws
            // .notAuthorized and nothing records.
            guard await AudioCapture.requestMicPermission() else {
                self.lastError = "未授权麦克风。请到「系统设置 → 隐私与安全性 → 麦克风」启用 FluentSpeechApp 后重试。"
                Diag.log("[mic] permission DENIED")
                return
            }
            Diag.log("[mic] permission granted")
            // Build the chosen engine. Apple requests Speech authorization first; Whisper resolves the
            // model path (nil → honest shutdown via NullWhisperBackend, no fake transcription).
            let engine: TranscriptionEngine
            switch preferredEngine {
            case .apple:
                await AppleSpeechEngine.requestAuthorizationIfNeeded()
                engine = AppleSpeechEngine()
            case .whisper:
                let choice = UserDefaults.standard.string(forKey: "whisperModel") ?? "small"
                let whisper = WhisperEngine(
                    sessionId: sid, modelName: "ggml-\(choice).bin",
                    modelPath: ModelManager.shared.resolvedPath(for: "ggml-\(choice).bin")
                )
                // Hybrid: Apple on-device partials give an instant first word (~0.3 s); Whisper beam
                // finals commit the authoritative text that analysis runs on. Probed WITHOUT prompting
                // — only engages if Speech is already authorized + a zh-CN recognizer is installed.
                if AppleSpeechEngine.isAlreadyReady() {
                    engine = HybridCaptionEngine(live: AppleSpeechEngine(), authoritative: whisper)
                    Diag.log("[engine] hybrid: Apple live partials + Whisper authoritative finals")
                } else {
                    engine = whisper
                    Diag.log("[engine] pure Whisper (Apple on-device zh not authorized/installed)")
                }
            }
            // Create the session row BEFORE any flushSegment (FK requirement), and wire the DB into the
            // actor so segments/fillers persist crash-safe as they finalize.
            try? await self.db?.createSession(SessionSummary(
                id: sid, title: self.title,
                startedAt: Int64(Date().timeIntervalSince1970 * 1000),
                engineId: preferredEngine.rawValue))
            let analysis = AnalysisActor(sessionId: sid, db: self.db, capabilities: AppCapabilities.shared)
            self.analysis = analysis
            let pipeline = RecordingPipeline(engine: engine, analysis: analysis)
            do {
                try capture.start()
                self.isRecording = true
            } catch {
                self.lastError = error.localizedDescription
                self.stop()
                return
            }
            let updates = await pipeline.start(chunks: capture.chunks)
            for await u in updates { self.apply(u) }
        }
    }

    private func stop() {
        capture?.stop()
        capture = nil
        updateTask?.cancel()
        updateTask = nil
        let sid = currentSessionId
        let db = self.db
        Task { [analysis] in
            await analysis?.finish()
            if let sid, let db {
                try? await db.endSession(sid, endedAt: Int64(Date().timeIntervalSince1970 * 1000), modelId: nil)
            }
        }
        // NOTE: deliberately do NOT clear currentSessionId here — generateReport() runs AFTER stop()
        // and needs it to persist the report. It is overwritten at the top of start() on the next session.
        analysis = nil
        currentPartial = nil
        isRecording = false
    }

    @MainActor private func apply(_ u: AnalysisUpdate) {
        switch u {
        case .partial(let text, _):
            Diag.log("[ui] apply .partial '\(text)'")
            currentPartial = text
        case .committed(let c):
            Diag.log("[ui] apply .committed '\(c.segment.text)' fillers=\(c.fillerHits.count)")
            segments.append(c.segment)
            segmentTokens[c.segment.id] = c.analyzedTokens
            fillerCount += c.fillerHits.count
            allFillerHits.append(contentsOf: c.fillerHits)
            allReplacements.append(contentsOf: c.replacements)
            repetitionCount += c.localTriggers.filter { $0.ruleKind == .repetition }.count
            // §10.1: 录音期只浮现 HIGH；LOW/MED 进报告。
            liveTriggers.append(contentsOf: c.localTriggers.filter { $0.severity == .high })
        case .dropped:
            droppedNotices += 1
        case .semanticNote(let n):
            liveTriggers.append(contentsOf: n.triggers.filter { $0.severity == .high })
            if let topic = n.topicEstimate, !topic.isEmpty { title = topic }
        }
    }

    /// Generate the deep report. Uses the LLM when an API key is configured (persuasion structure,
    /// emotional tone, sentence rewrites); falls back to the offline (local-rules) report when there's
    /// no key OR the LLM call fails / the session is too short. Result lands in reportMarkdown (sheet).
    func generateReport(llm: (provider: Provider, apiKey: String)?) {
        guard !segments.isEmpty else { reportError = "还没有录音内容，先录一段再生成报告。"; return }
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        // Pin the just-finished session's identity up front: stop() keeps currentSessionId, but a NEW
        // recording could start during the LLM call — locals prevent mis-attributing the report.
        let sid = currentSessionId
        let reportTitle = title
        let db = self.db
        let inputs = ReportInputs(
            segments: segments, fillerHits: allFillerHits, repetitionCount: repetitionCount,
            replacements: allReplacements, vagueWordCount: allReplacements.count, emotionIntensityMean: 0
        )
        let transcript = segments.map { $0.effectiveText }.joined(separator: "\n")
        reportError = nil

        // No key → offline, instant.
        guard let llm else {
            let report = ReportGenerator.makeOffline(inputs: inputs, now: now, engineId: "whisper")
            reportMarkdown = MarkdownExporter.render(report: report, transcript: transcript, title: reportTitle)
            self.report = report
            if let sid, let db { Task { try? await db.saveReport(sid, report: report) } }
            return
        }

        // LLM path (async). Placeholder in the sheet while it runs; on failure, fall back to offline.
        generatingReport = true
        reportMarkdown = "# 生成中…\n\n正在调用 \(llm.provider.config.model)，请稍候。"
        Task { @MainActor [weak self] in
            guard let self else { return }
            let report: Report
            do {
                report = try await ReportGenerator.generate(
                    inputs: inputs, provider: llm.provider, apiKey: llm.apiKey, now: now)
            } catch {
                report = ReportGenerator.makeOffline(inputs: inputs, now: now, engineId: "whisper")
                self.reportError = "LLM 报告失败（\(error.localizedDescription)），已退回离线报告。"
            }
            self.reportMarkdown = MarkdownExporter.render(report: report, transcript: transcript, title: reportTitle)
            self.report = report
            if let sid, let db { try? await db.saveReport(sid, report: report) }
            self.generatingReport = false
        }
    }

    /// Write the last-generated report to a user-chosen .md file.
    func exportReport() {
        guard let md = reportMarkdown else { return }
        let panel = NSSavePanel()
        panel.title = "导出报告"
        panel.nameFieldStringValue = "流畅对话-\(title).md"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do { try md.write(to: url, atomically: true, encoding: .utf8) }
        catch { reportError = "导出失败：\(error.localizedDescription)" }
    }
}
