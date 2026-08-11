# CLAUDE.md — 流畅对话 (FluentSpeech)

## 项目一句话

macOS 实时中文表达训练：麦克风转写 → 填充词标红/本地规则+节流 LLM 语义检查 → 三栏实时反馈 → 结束生成深度报告 → 导出 Markdown。离线可用，BYO API Key。

## 三端结构

| 端 | 目录 | 说明 |
|---|---|---|
| Swift Mac app | `Sources/` `Tests/` | 权威实现。`FluentSpeechCore`（分析/规则/报告/LLM/持久化/音频）+ `FluentSpeechApp`（SwiftUI 三栏）+ CLI 工具 |
| Rust 核心库 | `rust/` | 跨平台移植 workspace：`fluentspeech-core/-audio/-whisper/-pipeline`（`fluentspeech-tauri` 被 workspace exclude，单独构建） |
| Web 浏览器 | `web/` | 零依赖三栏 demo：`index.html` + `server.py` 本地后端 |

**权威设计文档是 `docs/ARCHITECTURE.md`**（§号即该文档小节）。改行为前先查它；改决策必须同步改它。

## 铁律（不可违反）

1. **填充词只在 NLTokenizer token 流上匹配多字词**（然后/就是/那个/其实…），经邻接合并 trie；单字语气词（啊/嘛/呢/吧）不算填充词；`对` 仅当独立 token 且后接 ≥300ms 静音才计。否则「电话/对话/对于」灾难性误报（§7.4）。
2. **DLUT/NTUSD 永不内置**（学术许可）— 只能用户导入并展示许可证；内置极性词表为手写原创。
3. **音频 RT 线程只 memcpy**：installTap 回调内禁止分配/锁/IO/`continuation.yield`。
4. **whisper 推理跑自定义 SerialExecutor**（独立 DispatchQueue，脱离 Swift 协作线程池），否则饿死全进程 async 任务。
5. **LLM API key 只存 Keychain**，所有网络/错误/日志路径必须过 `SecretScrubber`/`redacted()` 擦除；禁止任何 key 进代码或日志（有单测 + CI grep 守着）。
6. **Swift→Rust 移植用移植单测锁定正确性**：同一输入两端输出必须一致，改 Rust 逻辑前先把对应 Swift 行为固化为 `cargo test` 用例。

其他硬约束：Whisper 不出 in-flight 权威 partial（流式 draft 仅字幕展示，分析只认 `.final`）；LOW/MED 提示录音中不浮现；whisper.cpp 版本/模型 SHA256 钉死，不匹配即拒载。

## 构建 / 测试

```bash
swift build && swift test            # Swift 端：59 项单测（要求 Swift 6.3 / Xcode 26 / macOS 14+）
cd rust && cargo test --workspace    # Rust 端：核心 + 移植单测
swift run FluentSpeechApp            # 起 App（需麦克风 + ggml-small.bin 模型才有字幕）
python3 web/server.py                # Web 端本地预览
```

模型默认在 `~/Library/Application Support/FluentSpeech/models/ggml-small.bin`；缺它 `WhisperEngine` 诚实停机。重建 C 库：`scripts/build-whisper-xcframework.sh`（需 cmake，vendored 在 `vendor/.tools/`）。

## 发布

```bash
scripts/build-app.sh    # 打 .app（ad-hoc 签名，含图标/资源）
scripts/build-dmg.sh    # 出可挂载 DMG
scripts/notarize.sh     # Dev ID 公证版（需凭证）
```

然后传 GitHub Release（`gudi565/fluentspeech`）。发版全流程见 `Distribution/RELEASE.md`；Sparkle 接线见 `Distribution/SPARKLE.md`。

## 新 contributor 先看哪里

1. `README.md` — 状态、安装、已验证/待办清单
2. `docs/ARCHITECTURE.md` — 权威设计（每条决策有理由和驳回记录）
3. `Sources/FluentSpeechCore/Analysis/Pipeline.swift` — AnalysisActor 总装（全链路大脑）
4. `Sources/FluentSpeechCore/Analysis/` — Tokenizer/Fillers/LocalRules（核心功能的正确性都在这）
5. `rust/fluentspeech-core/` — Rust 侧对应实现 + 移植单测
6. `Evaluation/` — A/B 评分 gate（上线前必绿，filler recall+precision 按口音）
