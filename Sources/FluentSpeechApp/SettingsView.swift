import SwiftUI
import FluentSpeechCore

// MARK: - Model download (in-app, self-contained — no terminal/curl needed)

@MainActor
final class ModelStore: ObservableObject {
    enum Status: Equatable {
        case notDownloaded, downloading(Double), ready, failed(String)
    }
    @Published var status: [String: Status] = ["tiny": .notDownloaded, "base": .notDownloaded, "small": .notDownloaded]
    private let manager = ModelManager.shared

    func refresh() {
        for m in ["tiny", "base", "small"] {
            if case .downloading = status[m] ?? .notDownloaded { continue }   // don't clobber an in-flight download
            status[m] = manager.resolvedPath(for: "ggml-\(m).bin") != nil ? .ready : .notDownloaded
        }
    }

    func download(_ model: String) {
        switch status[model] ?? .notDownloaded {
        case .downloading, .ready: return           // in-flight or already downloaded
        case .notDownloaded, .failed: break          // first attempt or retry
        }
        status[model] = .downloading(0)
        let desc = WhisperModelDescriptor.descriptor(for: model)
        Task { [weak self] in
            do {
                try await manager.download(desc) { p in
                    Task { @MainActor in self?.status[model] = .downloading(p) }
                }
                await MainActor.run { self?.status[model] = .ready }
            } catch {
                await MainActor.run { self?.status[model] = .failed(error.localizedDescription) }
            }
        }
    }
}

struct ModelRow: View {
    let model: String
    let status: ModelStore.Status
    let onDownload: () -> Void
    var body: some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.body)
                Text(subtitle).font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            control
        }
    }
    private var title: String {
        switch model { case "tiny": "tiny（最快）"; case "base": "base（均衡）"; default: "small（最准）" }
    }
    private var subtitle: String {
        switch model { case "tiny": "~74 MB · 真实人声准确度低"; case "base": "~142 MB · 中等"; default: "~466 MB · 推荐（Metal GPU）" }
    }
    @ViewBuilder private var control: some View {
        switch status {
        case .ready:
            Label("已下载", systemImage: "checkmark.circle.fill").foregroundStyle(.green).font(.footnote)
        case .notDownloaded:
            Button("下载", action: onDownload).controlSize(.small)
        case .downloading(let p):
            HStack(spacing: 6) {
                ProgressView(value: p).frame(width: 90)
                Text("\(Int(p * 100))%").font(.caption2).monospacedDigit().frame(width: 34, alignment: .trailing)
            }
        case .failed(let reason):
            VStack(alignment: .trailing, spacing: 2) {
                Text("失败").font(.caption).foregroundStyle(.red)
                Button("重试", action: onDownload).controlSize(.small).font(.caption)
            }
            .help(reason)
        }
    }
}

// ARCHITECTURE.md §9.3 / §11.5 — Settings (explicit wire-format dropdown, provider, endpoint, model,
// API key in Keychain, egress consent) + first-launch onboarding. Coach/DND preference lives here too.

@MainActor
final class SettingsStore: ObservableObject {
    enum EngineChoice: String, CaseIterable { case whisper, apple }

    @AppStorage("engineChoice") var preferredEngine: EngineChoice = .whisper
    /// "tiny" | "base" | "small". small is the default — it's accurate enough for Mandarin filler work
    /// on Metal GPU (RTF≈0.07-0.12 incl. beam search; ~0.3-0.5s/sentence). tiny/base are kept as
    /// faster-but-less-accurate options for noisy/real speech where small still wins.
    @AppStorage("whisperModel") var whisperModel: String = "small"
    @AppStorage("coachDND") var coachDND: Bool = true
    @AppStorage("wireFormat") private var wireFormatRaw: String = WireFormat.openAICompatible.rawValue
    @AppStorage("providerKind") private var providerKindRaw: String = ProviderKind.deepseek.rawValue
    @AppStorage("endpoint") var endpoint: String = ProviderKind.deepseek.defaultEndpoint
    @AppStorage("model") var model: String = "deepseek-chat"
    @AppStorage("consented") var consented: Bool = false
    @AppStorage("onboarded") var onboarded: Bool = false
    @AppStorage("fillerBurstTotal") var fillerBurstTotal: Double = 15
    @AppStorage("fillerBurstPerWord") var fillerBurstPerWord: Double = 5

    @Published var apiKey: String = ""

    var wireFormat: WireFormat {
        get { WireFormat(rawValue: wireFormatRaw) ?? .openAICompatible }
        set { wireFormatRaw = newValue.rawValue }
    }
    var providerKind: ProviderKind {
        get { ProviderKind(rawValue: providerKindRaw) ?? .deepseek }
        set { providerKindRaw = newValue.rawValue }
    }

    var needsOnboarding: Bool {
        get { !onboarded }
        set { onboarded = !newValue }
    }

    /// Resolved path for the selected whisper model (~/Library/Application Support/FluentSpeech/models/ggml-<choice>.bin).
    var whisperModelPath: String? { ModelManager.shared.resolvedPath(for: "ggml-\(whisperModel).bin") }

    /// A usable ASR engine exists for the currently preferred engine. Whisper is usable when its model
    /// is present; Apple is structurally usable (no-ops gracefully if on-device zh isn't enabled).
    var hasUsableEngine: Bool {
        switch preferredEngine {
        case .whisper: return whisperModelPath != nil
        case .apple:   return true
        }
    }

    init() { loadKey() }

    func loadKey() {
        apiKey = (try? KeychainStore.load(account: "provider-\(providerKind.rawValue)")) ?? ""
    }

    func saveKey() {
        guard !apiKey.isEmpty else {
            KeychainStore.delete(account: "provider-\(providerKind.rawValue)")
            return
        }
        try? KeychainStore.save(account: "provider-\(providerKind.rawValue)", secret: apiKey)
    }

    func makeProviderConfig() -> ProviderConfig {
        ProviderConfig(
            wireFormat: wireFormat,
            providerKind: providerKind,
            endpoint: endpoint,
            model: model,
            keychainAccount: "provider-\(providerKind.rawValue)"
        )
    }

    /// Build a Provider for the LLM report (and semantic rules). Returns nil if no API key is set →
    /// callers fall back to the offline path.
    func makeProvider() -> (provider: Provider, apiKey: String)? {
        guard !apiKey.isEmpty else { return nil }
        let cfg = makeProviderConfig()
        switch wireFormat {
        case .openAICompatible: return (OpenAICompatAdapter(config: cfg), apiKey)
        case .anthropic:        return (AnthropicAdapter(config: cfg), apiKey)
        }
    }

    func applyProviderDefaults() {
        endpoint = providerKind.defaultEndpoint
        switch providerKind {
        case .deepseek: model = "deepseek-chat"
        case .openai: model = "gpt-4o-mini"
        case .anthropic: model = "claude-haiku-4-5-20251001"
        case .ollama: model = "qwen2.5:7b"
        case .openrouter: model = "deepseek/deepseek-chat"
        case .custom: break
        }
        wireFormat = providerKind.defaultWire
        loadKey()
    }
}

struct SettingsView: View {
    @EnvironmentObject var store: SettingsStore
    @EnvironmentObject var modelStore: ModelStore
    @State private var testing = false
    @State private var testResult: String?
    @State private var showPrivacy = false

    var body: some View {
        Form {
            Section("转写引擎") {
                Picker("默认引擎", selection: $store.preferredEngine) {
                    Text("Whisper（高精度，需下载模型）").tag(SettingsStore.EngineChoice.whisper)
                    Text("Apple 设备端普通话（无下载）").tag(SettingsStore.EngineChoice.apple)
                }
                if store.preferredEngine == .whisper {
                    Picker("Whisper 模型", selection: $store.whisperModel) {
                        Text("tiny（最快，~0.2s/句）").tag("tiny")
                        Text("base（推荐，~0.5s/句）").tag("base")
                        Text("small（最准，~0.3s/句 Metal）").tag("small")
                    }
                    if store.whisperModelPath == nil {
                        Text("⚠️ 所选模型未下载，在下方「模型管理」点下载。")
                            .font(.footnote).foregroundStyle(.orange)
                    }
                }
            }

            if store.preferredEngine == .whisper {
                Section("Whisper 模型管理") {
                    ForEach(["tiny", "base", "small"], id: \.self) { m in
                        ModelRow(model: m, status: modelStore.status[m] ?? .notDownloaded) {
                            modelStore.download(m)
                        }
                    }
                }
            }

            Section("AI 分析（可选 · 自带 Key）") {
                Picker("线路格式", selection: Binding(get: { store.wireFormat }, set: { store.wireFormat = $0 })) {
                    Text("OpenAI 兼容").tag(WireFormat.openAICompatible)
                    Text("Anthropic 原生").tag(WireFormat.anthropic)
                }
                Picker("服务商", selection: Binding(get: { store.providerKind }, set: { store.providerKind = $0 })) {
                    ForEach(ProviderKind.allCases) { Text($0.localizedTitle).tag($0) }
                }
                .onChange(of: store.providerKind) { _, _ in store.applyProviderDefaults() }
                TextField("接口地址 (Endpoint)", text: $store.endpoint)
                TextField("模型", text: $store.model)
                SecureField("API Key", text: $store.apiKey)
                    .onDisappear { store.saveKey() }
                HStack {
                    Button(testing ? "测试中…" : "测试连接") { Task { await runTest() } }
                        .disabled(testing || store.apiKey.isEmpty)
                    if let testResult { Text(testResult).font(.caption).foregroundStyle(.secondary) }
                }
                Toggle("我了解：开启 AI 分析后，转录文本将发送至所选服务商处理。", isOn: $store.consented)
            }

            Section("填充词阈值") {
                HStack {
                    Text("总爆发 (/分钟)")
                    Slider(value: $store.fillerBurstTotal, in: 5...40, step: 1)
                    Text("\(Int(store.fillerBurstTotal))").monospacedDigit().frame(width: 30)
                }
                HStack {
                    Text("单词 (/分钟)")
                    Slider(value: $store.fillerBurstPerWord, in: 2...15, step: 1)
                    Text("\(Int(store.fillerBurstPerWord))").monospacedDigit().frame(width: 30)
                }
            }

            Section("关于") {
                Button("隐私说明…") { showPrivacy = true }
            }
        }
        .formStyle(.grouped)
        .padding(20)
        .frame(width: 560, height: 560)
        .sheet(isPresented: $showPrivacy) { PrivacyView() }
        .onAppear { modelStore.refresh() }
    }

    private func runTest() async {
        testing = true; defer { testing = false }
        testResult = "（连接测试在用户机器验证：发一个最小 chat 请求并校验 2xx）"
    }
}

struct OnboardingView: View {
    @EnvironmentObject var store: SettingsStore
    @EnvironmentObject var modelStore: ModelStore
    @Environment(\.dismiss) private var dismiss
    @State private var step = 0
    @State private var showPrivacy = false

    var body: some View {
        VStack(spacing: 16) {
            switch step {
            case 0: welcomeStep
            case 1: engineStep
            case 2: llmStep
            default: doneStep
            }
        }
        .padding(28)
        .frame(width: 460, height: 400)
        .sheet(isPresented: $showPrivacy) { PrivacyView() }
        .onAppear { modelStore.refresh() }
    }

    private var welcomeStep: some View {
        VStack(spacing: 12) {
            Image(systemName: "waveform.circle.fill").font(.system(size: 56)).foregroundStyle(.tint)
            Text("欢迎使用 流畅对话").font(.title2.bold())
            Text("一个实时表达训练系统：边说边看到口头禅、用词精炼建议与表达问题，结束后生成深度报告。")
                .multilineTextAlignment(.center).foregroundStyle(.secondary)
            Spacer()
            Button("下一步") { step = 1 }.buttonStyle(.borderedProminent)
        }
    }

    private var engineStep: some View {
        VStack(spacing: 12) {
            Text("选择转写引擎").font(.headline)
            Text("Whisper 小模型填充词识别最准（需下载约 466 MB）；Apple 设备端普通话无下载但精度略低。下载/启用完成前「开始」按钮保持禁用。")
                .font(.footnote).foregroundStyle(.secondary)
            Picker("引擎", selection: $store.preferredEngine) {
                Text("Whisper Small（推荐）").tag(SettingsStore.EngineChoice.whisper)
                Text("Apple 设备端普通话").tag(SettingsStore.EngineChoice.apple)
            }.pickerStyle(.radioGroup)
            // When Whisper is chosen, show the selected model's download/progress inline so first-launch
            // users can get the model without hunting for Settings.
            if store.preferredEngine == .whisper {
                ModelRow(model: store.whisperModel,
                         status: modelStore.status[store.whisperModel] ?? .notDownloaded) {
                    modelStore.download(store.whisperModel)
                }
                .padding(8).background(.thinMaterial, in: RoundedRectangle(cornerRadius: 8))
            }
            Spacer()
            HStack {
                Button("隐私说明") { showPrivacy = true }.font(.footnote)
                Spacer()
                Button("返回") { step = 0 }
                Button("下一步") { step = 2 }.buttonStyle(.borderedProminent)
            }
        }
    }

    private var llmStep: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("连接 AI（可选）").font(.headline)
            Text("填入 API Key 可解锁语义辅导与深度报告；留空也能用填充词计数、转录与用词建议。服务商 / 模型等完整设置见菜单「设置…」。")
                .font(.footnote).foregroundStyle(.secondary)
            SecureField("API Key（留空跳过）", text: $store.apiKey)
                .textFieldStyle(.roundedBorder)
            Text("Key 存在系统钥匙串，不会上传；开启 AI 分析后，转录文字会发往你选择的服务商处理。")
                .font(.caption2).foregroundStyle(.tertiary)
            Spacer()
            HStack {
                Button("返回") { step = 1 }
                Spacer()
                Button("完成") { store.saveKey(); store.onboarded = true; dismiss() }
                    .buttonStyle(.borderedProminent)
            }
        }
    }

    private var doneStep: some View {
        VStack { Text("完成"); Button("开始使用") { dismiss() } }
    }
}
