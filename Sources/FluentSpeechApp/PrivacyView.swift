import SwiftUI

// Public-release privacy note. Honest about what stays local and what egresses.
// Mirrors the consent flag in SettingsStore and the LLM redaction contract (SecretScrubber).

struct PrivacyView: View {
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Image(systemName: "lock.shield.fill").foregroundStyle(.tint)
                Text("隐私说明").font(.title3.bold())
                Spacer()
            }
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    row("麦克风音频", "仅在本机处理。录音实时转写为文字，**音频不上传**，关闭App或重启后不再保留（转写文字按你的会话历史留在本机）。")
                    row("转写文字", "存在本机数据库（~/Library/Application Support）。不发送给任何服务器，除非你显式开启「AI 分析」。")
                    row("AI 分析（可选）", "填入 API Key 并开启后，最近一段**文字**会发送到你选择的服务商（如 DeepSeek/OpenAI/Anthropic）做语义分析。厂商与司法辖区在设置里标注。不开启则全程离线。")
                    row("API Key", "存在系统钥匙串（Keychain，仅本机、不同步到 iCloud），不出现在日志或错误信息中。")
                    row("情感词典", "大连理工 DLUT 等学术词典**不内置**；仅在你主动导入时读取，保存在本机。")
                    row("遥测/统计", "**无**。不收集任何使用数据，不含任何崩溃/埋点 SDK。")
                    row("模型文件", "Whisper 模型从 HuggingFace（hf-mirror 兜底）下载到本机，校验 SHA256 后使用。")
                }
            }
            HStack { Spacer(); Button("知道了") { dismiss() }.buttonStyle(.borderedProminent) }
        }
        .padding(22)
        .frame(width: 460, height: 480)
    }

    @ViewBuilder private func row(_ title: String, _ body: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title).font(.headline)
            Text(.init(body)).font(.callout).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
