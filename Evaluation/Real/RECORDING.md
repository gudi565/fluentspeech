# 真人人声 A/B 数据集（上线前 #1 gate）

`manifest.json` 已给出 8 条参考文本（standard / taiwanese / code-switch 各几条），但**没有对应的 `.wav`**——这一步必须由真人录制。TTS（`say`）生成的语音太干净、无真实填充词习惯，不能替代真人人声；它只能用来跑通管线，不能作为验收数据。

## 为什么必须真人

填充词的 **precision** 是当前最容易崩的（`对/啊` 子串匹配会误报 `电话/对话`；§7.4）。TTS 不会带真实停顿、口头禅、含混咬字，测不出 precision。只有真人 messy 中文 + 人工标注的填充词，才能给出可信的 recall/precision。

## 录制步骤

1. **录音频**：用手机/麦克风自然朗读每条 `reference`——**保留你真实的口语习惯**（口头禅、停顿、重复都可以，不要刻意念稿）。每条导出 16kHz 单声道 WAV，文件名对应 `file` 字段（`s1.wav`、`t1.wav`…），放进本目录。
   - 至少覆盖 `standard` / `southern`（南方普通话）/ `taiwanese` / `code-switch`（中英夹杂）**各 ≥2 条**；
   - 含真实填充词的片段（如 `那个，就是…`）尤其珍贵；
   - 大声 / 小声各录几条（测 VAD 鲁棒性）。
2. **校对 `reference`**：把**你实际说出口的话**逐字转写进 `reference`（可能和原稿不同——例如你多说了个"然后"）。
3. **标注 `referenceFillers`**：把这段里**真实出现的填充词**按 multiset 填进数组（如 `["那个", "就是", "然后"]`）。留空 `[]` 会用生产同一套 `FillerMatcher` 从 `reference` 自动推导（近似，不如人工准）。

`manifest.json` 每条字段：
```json
{ "id": "s2", "file": "s2.wav", "accent": "standard",
  "reference": "那个，我觉得，就是这个方案，其实还可以再优化，然后我们再决定。",
  "referenceFillers": ["那个", "就是", "其实", "然后"] }
```

## 跑 gate（用真 Whisper 当 ASR）

```bash
# 1) 用进程内真 Whisper 跑出预测（metal 加速；首次会加载模型）
swift run ASRABGenerate                         # 读 Evaluation/Real/manifest.json，写 predictions.json

# 2) 打分：按口音分别报告 recall/precision/F1
swift run ASRABHarness score \
    --manifest Evaluation/Real/manifest.json \
    --predictions Evaluation/Real/predictions.json
```

**通过线**：每个口音 recall **和** precision 均 ≥ 0.80（任一低于则进程非零退出，可作 CI gate）。

## 只想先跑通管线（TTS 占位，非验收数据）

```bash
# 用系统 TTS 把每条 reference 合成成 wav（仅验证脚手架，不算真数据）
cd Evaluation/Real
for f in s1 s2 s3 t1 t2 c1 c2 c3; do
  ref="$(python3 -c "import json;print(next(c for c in json.load(open('manifest.json'))['clips'] if c['id']=='$f')['reference'])")"
  say -v Tingting -o "$f.aiff" "$ref" && afconvert -f WAVE -d LEI16@16000 -c 1 "$f.aiff" "$f.wav" && rm "$f.aiff"
done
```
跑完即可 `swift run ASRABGenerate` + 打分——但记住：TTS 干净语音 recall/precision 都会虚高，**不能用来签字验收**。
