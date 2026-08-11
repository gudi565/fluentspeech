# 流畅对话 (FluentSpeech)

> 🎙️ **v0.1.0 已发布** · [下载 Release](https://github.com/gudi565/fluentspeech/releases/latest)（macOS · Apple Silicon · 免费，未经 Apple 公证）
>
> **一行安装**（自动装到 `/Applications` 并剥离 Gatekeeper 隔离）：
> ```bash
> curl -fsSL https://raw.githubusercontent.com/gudi565/fluentspeech/main/Distribution/install.sh | bash
> ```
> 或 Homebrew：`brew tap gudi565/homebrew-tap && brew install --cask --no-quarantine fluentspeech`

一个 macOS 实时表达训练系统：麦克风实时转写 → 本地规则引擎 + 节流 LLM 语义检查 → 三栏实时反馈 → 结束生成深度报告 → 导出 Markdown。离线可用，用户自带 API Key。

> **状态：** 核心库（分析、规则、评分、报告、LLM 双适配器、SQLite 持久化、词典、音频/VAD）已实现并通过 **59 项单测**；**M1「麦克风 → Whisper → 字幕」全链已总装并端到端验证**（`AudioCapture` → `VADPartialSegmenter` → `WhisperEngine` → `AnalysisActor` → ViewModel）。**whisper.cpp 全程跑通 + Metal GPU 已启用**：`WhisperSmokeTest` 实测 Apple M1 Pro 上 **RTF≈0.07**（`ggml_metal_init: found device: Apple M1 Pro`，`using MTL0 backend`），一个 5 秒段落解码 ~0.35 秒；`language="zh"`+简体 initial_prompt 修正 `small` 默认繁体。**近乎无延迟的流式字幕已上线（§2.4）**：Whisper 流式 partial（边说边出字，首字 ~0.5–0.75 秒，greedy + 单段 + suppress_blank/nst + 去重）+ 可选 **Apple 首字接力**（`HybridCaptionEngine`：Speech 已授权且装了设备端普通话时自动启用，Apple 出即时 `.partial` ~0.3 秒、Whisper 出权威 `.final` 喂分析；未授权则退化为纯 Whisper）。核心闭环已验证：真 whisper 输出上填充词检测命中。**Apple SFSpeech 桥接已实现**（on-device zh，编译通过，运行时需真机+on-device 模型）。**A/B #1 gate 用真 whisper 跑通**。**待办**：用真机验收混合引擎（需 Speech 授权 + 设备端普通话）、补真人人声 A/B 数据集（`Evaluation/Real/RECORDING.md` 有录音清单）、用 `scripts/notarize.sh` + Dev ID 凭证出公证版分发。**发布前 UX 洞已补**：模型下载进度接入首启/横幅（`ModelStore` 全局共享，下载完成自动刷新「开始」按钮）、App 图标（`scripts/build-icon.sh` 程序化生成 icns 并打进 .app）、隐私说明页（首启 + 设置入口）。**分发工具就绪**：`scripts/build-dmg.sh`（已验证出可挂载 DMG，带 /Applications 软链）、Sparkle 自动更新接线已就位（`#if canImport(Sparkle)`，加一行 SPM 依赖即激活，见 `Distribution/SPARKLE.md`）。详见「集成点」。**双端策略**：Mac 版实时流式 partial（Metal）；Web 版批处理（录完转写）— 浏览器 CPU 限制。两者同一份分析逻辑，报告一致。

## 安装（免费·三种方式）

当前发布版为 **ad-hoc 签名**（未经 Apple 公证，**不花钱**），仅支持 **Apple Silicon（arm64）**。下面三种方式任选；都需在安装后剥离 Gatekeeper 隔离属性，否则首次打不开。

| 方式 | 命令 | 适合 |
|---|---|---|
| **一行脚本** | `curl -fsSL https://raw.githubusercontent.com/gudi565/fluentspeech/main/Distribution/install.sh \| bash` | 任何人（脚本自动下载→装 /Applications→剥离隔离） |
| **Homebrew** | `brew tap gudi565/homebrew-tap && brew install --cask --no-quarantine fluentspeech` | 技术用户 |
| **手动** | [Release](https://github.com/gudi565/fluentspeech/releases) 下 DMG → 拖进 /Applications → 终端跑 `xattr -cr /Applications/FluentSpeech.app` | 不愿跑命令的人 |

> 发版步骤见 [`Distribution/RELEASE.md`](Distribution/RELEASE.md)。
> 首次点「开始」会弹麦克风授权（音频仅本机处理）；深度报告需在设置里填自己的 API Key。

## 构建与测试

```bash
swift build          # 编译核心库 + App + ASRABHarness + WhisperSmokeTest
swift test           # 59 项单测全绿（含 AnalysisActor/VAD/WhisperEngine/A/B 评分）
swift run FluentSpeechApp   # 启动 SwiftUI 外壳（Record 接通真实管线，需麦克风+模型才有字幕）
swift run ASRABHarness score --manifest Evaluation/Sample/manifest.json \
                            --predictions Evaluation/Sample/predictions.json   # A/B gate
swift run WhisperSmokeTest <wav>   # 端到端真转写验证（WAV→whisper_full→简体中文文本+RTF+填充词）
swift run ASRABGenerate            # 真 whisper 当 ASR 跑 A/B gate（TTS→whisper→per-accent recall/precision）
# 端到端冒烟示例：用系统 TTS 造一句中文，转写看结果
say -v Tingting -o /tmp/t.aiff "大家好，这是一段测试。" && \
  afconvert -f WAVE -d LEI16@16000 -c 1 /tmp/t.aiff /tmp/t.wav && \
  swift run WhisperSmokeTest /tmp/t.wav
```

要求：Swift 6.3 / Xcode 26 / macOS 14+。模型默认存于 `~/Library/Application Support/FluentSpeech/models/ggml-small.bin`（缺它则 `WhisperEngine` 诚实停机）。重新构建 C 库需 cmake（无 Homebrew 时：下官方二进制到 `vendor/.tools/`，或 `scripts/build-whisper-xcframework.sh` 自行处理）。

## 架构

完整设计见 [`docs/ARCHITECTURE.md`](docs/ARCHITECTURE.md)（10 智能体调研 + 3 轮对抗性评审整合的「无懈可击」版，是实现的权威依据）。可执行计划见 `~/.claude/plans/twinkling-leaping-willow.md`。

### 几个决定成败的关键决策（与同类产品最容易做错的地方）

- **默认 ASR = whisper.cpp `small`（VAD 分段一次性调用，无 in-flight partial）**。填充词逐字保真是核心功能，重叠窗口 partial 会幻觉/自相矛盾。Apple Speech 仅作 on-device 普通话就绪时的桥接。
- **填充词检测只在 NLTokenizer token 流上匹配多字话语填充词**（然后/就是/那个/其实…），`对` 仅当独立 token 且后接 ≥300ms 静音才计；单字语气词（啊/嘛/呢/吧）不计填充词。这避免了「电话/对话/对于」式的灾难性误报。
- **情感词典合规**：大连理工 DLUT **永不内置**（学术许可证，内置有 DMCA 风险），首次启动用户导入 + 展示许可证；内置零风险手写极性词表作基线。
- **实时管线**：音频 RT 线程只 memcpy 进无锁环；whisper 推理跑在自定义 SerialExecutor（脱离协作线程池）。
- **防打扰**：LOW/MED 反馈录音中永不浮现，前 3 次会话默认开专注模式。

### 目录结构

```
Sources/FluentSpeechCore/
  Domain/         值类型：TranscriptSegment / FillerHit / RuleTrigger / Severity / RuleKind …
  Analysis/       Tokenizer(原子+邻接合并) · AhoCorasickTrie · Fillers · Repetition(Simhash+Levenshtein)
                  · Claims(SessionClaimRing) · VagueWordEngine · Scoring(离线罚分) · LocalRules(规则1/2)
                  · Pipeline(AnalysisActor 大脑 + AnalysisUpdate/Commit/SemanticNote) · RecordingPipeline(总装)
  LLM/            Provider 协议 · OpenAICompatAdapter · AnthropicAdapter(tool_use) · StructuredCaller(三级修复)
                  · KeychainStore · SecretScrubber(redacted) · AppCapabilities · Schema DSL · SemanticRuleEngine(9 LLM 规则)
  Lexicon/        PolarityLexicon(内置基线) · DLUTImporter(CSV/TSV/JSON) · EmotionCode
  Report/         Report 类型 · ReportSchema · ReportGenerator(打包/长会话压缩/离线回退) · MarkdownExporter
  Persistence/    AppDatabase(raw SQLite3 + FTS5, actor 串行, 段定稿事务刷库)
  Audio/          AudioMath · AdaptiveVAD · AudioRing(RT 安全环·脚手架) · AudioCapture(tap+重采样) · VADSegmenter
  Transcription/  TranscriptionEngine 协议 + WhisperEngine(真 VAD→一次性转录) + Apple stub
                  + WhisperSerialExecutor(独立 DispatchQueue) + WhisperBackend(可插拔, CWhisper link-ready)
  Evaluation/     ASRABScorer(filler recall+precision per accent, multiset 匹配) — 上线前 #1 gate
Sources/FluentSpeechApp/   SwiftUI 三栏外壳 + Settings + Onboarding（Record 已接通 AnalysisActor）
Sources/ASRABHarness/      A/B 评分 CLI（manifest + predictions → per-accent 报告）
Sources/CWhisper/          旧 systemLibrary 封装（已弃用，modulemap 现嵌入 xcframework；仅留文档）
Sources/WhisperSmokeTest/   端到端真转写 CLI（WAV → CWhisperBackend → 简体中文 + RTF）
scripts/build-whisper-xcframework.sh   产出静态 XCFramework（GGML_METAL=OFF，需 cmake）
Tests/FluentSpeechCoreTests/  59 项单测
Evaluation/                 A/B 样本数据 + README
```

## 集成点（whisper.cpp 已活；其余待办）

1. **whisper.cpp 推理**（`Transcription/TranscriptionEngine.swift` `WhisperEngine`）：**✅ 端到端跑通 + Metal GPU**。流式分段：`VADPartialSegmenter` 在说话进行中按 ~0.5 秒产出 `.draft`（滑窗 ~3 秒封顶，`currentDraft`）→ `WhisperSerialExecutor`（独立 `DispatchQueue`，脱离协作线程池）→ `transcribePartial`（greedy + 单段 + suppress_blank/nst，去重）→ `.partial`；VAD 静音时 `transcribe`（beam）→ `.final`。`WhisperSmokeTest` 实测 M1 Pro **RTF≈0.07**（Metal 已启用，`using MTL0 backend`；`GGML_METAL_NO_RESIDENCY=1` 规避 v1.9.1 residency-set 在 macOS 26 的 free-时断言）。本机 `scripts/build-whisper-xcframework.sh`（默认 `WHISPER_METAL=1`）产出 arm64 静态 XCFramework，`Package.swift` 以 `.binaryTarget(name:"CWhisper")` 接入。`language="zh"`+简体 initial_prompt 修正默认繁体。流式参数（`partialEveryMs`/`partialMinMs`/`partialWindowMs`）可在 `WhisperEngine.init` 调；CPU-only 机器建议调高（every/min 700、window 2500）避免 draft 堆积。`swift run WhisperSmokeTest` 已验证。`.gitignore` 已忽略 `Vendor/`。
2. **Apple SFSpeechRecognizer 桥接**（`AppleSpeechEngine`）：**✅ 已实现（编译通过）**。`SFSpeechAudioBufferRecognitionRequest` + `requiresOnDeviceRecognition=true`，非授权或无 on-device zh 即停机不回退云端；`AppleRecognitionCoordinator` actor 隔离非 Sendable 的 SFSpeech 对象；UI 引擎选择器已接通（选 Apple→`requestAuthorizationIfNeeded`→`AppleSpeechEngine`）。**运行时需**：Speech 授权 + on-device 普通话模型已启用 + 麦克风（本沙箱无，故仅编译验证）。
3. **音频采集 RT tap**（`Audio/AudioPipeline.swift` `AudioCapture`）：`installTap` → `AudioRing`（`os_unfair_lock` 守护，临界区仅拷贝，RT 路零分配）→ 消费 Task `AVAudioConverter` 重采样 16k。生产级零锁环 `TPCircularBuffer`（C target）作为后续 drop-in 替换，`os_signpost` RT 预算门（§5 风险#5）单独验证。
4. **模型下载**（`ModelManager`）：**✅ 已接**。`~/Library/Application Support/FluentSpeech/models/`，init 即探测 `small` 是否在位→`.ready`；流式 SHA256 校验（465MB 不入内存）；`download()` HuggingFace 主 + hf-mirror 备、`setManualImport()` 跨卷 copy + 校验。`small` 描述符已写入实测 SHA256 `1be3a9b2…ea987b`（本机已下）。UI 下载进度回调为后续 polish。
5. **AnalysisActor 总装**（`Analysis/Pipeline.swift`）：**已就位+单测**。mic → `WhisperEngine` → `AnalysisActor` → ViewModel 的 `AsyncStream` 已串通；每段定稿即事务刷库（crash-safe）；接 `LocalRuleEngine` + throttled `SemanticRuleRuntime`（修复了首段误触发的节流 bug）。
6. **分发**：Developer ID + Hardened Runtime + `notarytool` + `stapler` + Sparkle；`spctl --assess` 干净 VM 验证。

## 上线前必绿验证

1. ASR A/B：25–35 段真实 messy 中文，filler recall **与** precision 按口音分别达标（含中英夹杂、≥2 口音、大小声）。
2. RT 预算：os_signpost 断言录音期协作池无长占用、RT 线程零分配。
3. Key 防泄漏：单测断言日志/错误不含 key（已覆盖 `SecretScrubber`）；CI grep 无内置 key。
4. 公证：干净 VM `spctl --assess` 通过 + Sparkle 升级（含已下载模型）通过。
5. 离线评分确定性（已覆盖）；崩溃恢复 Resume/Save/Discard；设备热插拔重连。

## 许可

代码 MIT。内置极性词表为原创手写（非派生自任何版权词林）。DLUT/NTUSD 由用户自行导入并接受其各自许可。
