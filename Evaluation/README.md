# ASR A/B 测试脚手架

> **这是上线前最重要的 gate**（[ARCHITECTURE.md §2.1](../docs/ARCHITECTURE.md)）。
> 在真实 messy 中文片段上，按口音分别报告填充词的 **recall 与 precision**。precision 是当前最容易崩的（§7.4：`对/啊` 子串匹配会误报 `电话/对话`）。

## 为什么与 ASR 解耦

评分逻辑是纯函数，**不依赖任何 ASR 引擎**。你可以用任意识别器（进程内 Whisper/Apple、离线 `whisper-cli`、云端 API）产出预测，再用本工具打分。这样沙箱里（无麦克风/无模型）也能完整跑通。

## 用法

```bash
swift run ASRABHarness score \
  --manifest Evaluation/Sample/manifest.json \
  --predictions Evaluation/Sample/predictions.json
```

样本已内置（`Evaluation/Sample/`），直接可跑。输出（示例）：

```
| 口音 | 片段数 | Recall | Precision | F1 | VAD漏检段 |
| code-switch | 1 | 33.3% | 50.0% | 40.0% | 1 |
| standard    | 2 | 100.0% | 66.7% | 80.0% | 0 |
...
```

任一口音 recall 或 precision < 0.80 时，进程以非零码退出（CI 可直接 gating）。

## 数据格式

**manifest.json**（每条 = 一个真实片段 + 人工标注）：
```json
{ "clips": [
  { "id": "c01", "file": "c01.wav", "accent": "southern",
    "reference": "然后我们其实需要更快。",
    "referenceFillers": ["然后", "其实"] }
]}
```
- `accent`：`standard` / `southern`（南方普通话）/ `taiwanese` / `code-switch`（中英夹杂）…
- `referenceFillers`：人工标注的真实填充词（multiset）。留空 `[]` 则从 `reference` 文本用生产同一套 `FillerMatcher` 推导（近似）。

**predictions.json**（任意 ASR 的输出）：
```json
[ { "clipId": "c01", "transcript": "然后我们需要更快。",
    "vadFalseNegativeSegments": 0 } ]
```
- `vadFalseNegativeSegments`：VAD 误丢的语音段数——**单独成列**，避免把“分段漏了语音”误读成“填充词 recall 低”。

## 指标

multiset 匹配（按词计多重集）：
- TP = Σ_word min(ref, hyp)，FP = Σ max(0, hyp−ref)，FN = Σ max(0, ref−hyp)
- recall = TP/(TP+FN)，precision = TP/(TP+FP)，per-accent 微平均。
- 0/0 ⇒ 1.0（没有可找的填充词，引擎正确地一个没报）。

## 真实运行（在用户机器）

1. 录制/收集 25–35 段 messy 中文（含中英夹杂、≥2 口音、大小声）。
2. 用你要评测的引擎（Whisper small / Apple 设备端 / 云端）逐段转写，写进 `predictions.json`。
3. `swift run ASRABHarness score …`，读 per-accent recall+precision。
4. 若接入了进程内引擎，可直接在 harness 里加 `predict` 子命令（`AVAudioFile` → `AudioChunk` → `VADSegmenter` → `WhisperEngine`），省去离线步骤。
