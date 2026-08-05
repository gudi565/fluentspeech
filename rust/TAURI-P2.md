# Tauri P2 —— 跨平台音频 + 转写（真正 Windows 可用）

P2 是 Tauri 跨平台路线的重头：用 `cpal` 采麦、`whisper-rs` 推理，**复用已 100% 对齐的 `fluentspeech-core`** 做分析。目标：一个 Tauri app 在 macOS + Windows 上跑同样的"实时转写 → 填充词标红 → 报告"。

> 前置：先按 `PROD-DEPS.md` 接上 crates.io（cpal/whisper-rs/tauri 都要走 crates.io）。当前被 7897 代理挡，P2 在代理恢复/网络通畅机器上启动。

## 新工程结构（建议）
```
rust/
  fluentspeech-core/      # 已完成，std-only，Tauri 复用
  fluentspeech-tauri/     # 新：Tauri app（Rust 后端 + web 前端）
    Cargo.toml            # deps: fluentspeech-core, tauri, cpal, whisper-rs, rubato, rtrb, tokio
    src/
      main.rs             # tauri::Builder + commands
      audio.rs            # cpal 麦采集 → 16k mono f32 环（镜像 Swift AudioCapture）
      vad.rs              # 自适应 VAD（移植 Swift AdaptiveVAD）
      whisper_engine.rs   # whisper-rs：VAD 分段一次性 + 流式 partial（镜像 WhisperEngine/CWhisperBackend）
      pipeline.rs         # 串 audio → vad → whisper → core::local_rules → 事件
    tauri.conf.json
    src-html/             # web 前端（P3，独立：三栏 + 报告页）
```

## P2 分步（每步独立可验）

**P2a · cpal 麦采集（先 Mac，复用到 Windows）**
- `cpal::default_input_device` → stream 回调推 `rtrb`（无锁 SPSC 环，对应 Swift AudioRing）。
- 消费 Task 排空 + `rubato` 重采样到 16k mono f32。
- Mac 先跑通（cpal CoreAudio），Windows 复用同一代码（cpal WASAPI）——这是选 cpal 的回报。
- 验证：录 5s → 写 wav → 听得到。

**P2b · whisper-rs 推理**
- `whisper-rs::WhisperContext::new(model_path)` + `FullParams`（`sampling_strategy=Greedy` for partial / Beam for final；`set_language("zh")`；initial_prompt 带简体偏置 + 英文技术词 + 汉字数字，对齐 Swift CWhisperBackend.decode）。
- VAD 分段一次性（final）+ 流式 greedy partial（draft），完全镜像 Swift `VADPartialSegmenter` + `WhisperEngine.run` 的语义。
- Metal：whisper-rs 默认在 Mac 用 Metal；Windows 用 CPU/CUDA（whisper-rs 支持 CUDA feature）。
- 验证：喂 P2a 的 16k 流 → 出简体中文 final；RTF 记日志。

**P2c · 接 core 分析**
- 每段 final → `fluentspeech_core::local_rules::LocalRuleEngine::evaluate`（已移植）→ trigger/hit/replacement。
- 报告走 `fluentspeech_core::report::{make_offline_report, recompute_total, MarkdownExporter}`；联网时 `llm` 模块（P1 接 reqwest 后）出深度报告。
- Tauri command `start_record`/`stop`/`events`（流式推 partial/committed）→ 前端。

**P3 · web 前端**（独立，最大工作量）：三栏 + 填充词标红（HTML `<span class=filler>`）+ 报告页。可先 React/Svelte 极简版。

**P4 · Windows 构建**：`cargo tauri build` 出 .exe/.msi；whisper.cpp CUDA（可选）。**最大风险点**：whisper-rs 在 Windows 的编译（需要 C++ 工具链 + 可能 CUDA SDK）。

**P5 · 签名**：Windows 代码签名（EV/OV cert，约 $200/年，比 Apple 贵且更影响 SmartScreen）；或先发布未签名 + SmartScreen"仍要运行"引导。

## 诚实风险
- **Windows 无 Apple 首字接力**（无 SFSpeech 等价物）：只有 Whisper 流式 partial，首字 ~0.5–0.75s（仍亚秒）。
- **无 N 卡的 Windows 笔记本 whisper 慢 3–5 倍**（RTF ~0.3–0.5）：partial 节奏要调慢（`partial_every_ms`/`partial_window_ms` 调大），或默认 tiny/base 模型。
- **cpal WASAPI 偶发设备兼容**问题（Windows 音频驱动差异），需真机验收。
- **whisper-rs Windows 编译链**是 P4 的硬骨头，预留时间。

## 工作量估算（单人）
P2a+P2b+P2c ≈ 2–3 周；P3 前端 ≈ 2–3 周；P4+P5 ≈ 1–2 周。合计 ~1.5–2 个月到 Windows 可用 MVP。
