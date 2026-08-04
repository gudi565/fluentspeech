# 真机验证清单（Real-Machine Release Checklist）

> 这份清单里的每一项**都无法在无头沙箱里验证**——它们依赖真实麦克风 TCC 授权、物理音频设备、Apple Silicon GPU、设备端普通话听写模型、真人人声、真实网络与 API Key。**每次发版前必须在一台干净的真实 Mac 上跑完一遍**，全部 PASS 才能打 tag。
>
> 配套依据：`README.md`（上线前必绿验证）、`docs/ARCHITECTURE.md` §12 风险 + §11.5 首启、`Sources/FluentSpeechApp/FluentSpeechApp.swift`（引擎接线）。
>
> 沙箱里已绿、**不**在本清单重复的内容：59 项单测（`swift test`）、`WhisperSmokeTest` 的 RTF、`ASRABHarness` 的评分逻辑、`SecretScrubber` key 防泄漏单测、离线评分确定性。

---

## 0. 发版前统一前置（每轮验证只做一次）

```bash
# 0.1 干净 Mac（强烈建议：与本机开发环境隔离）
#     - 已退登 iCloud / 不挂代理 / 不预装模型、不预授权麦克风
#     - 记录: 机型、芯片、macOS 版本、Xcode 版本、构建 commit
sw_vers                 # 预期: macOS 14.0+（Sonoma 及以上）
uname -m                # 预期: arm64（本清单 §1–§10 默认 Apple Silicon；§11 单列 Intel）
xcodebuild -version     # 预期: Xcode 26 / Swift 6.3

# 0.2 源码侧：全绿门槛（沙箱也能跑，确认没回归再上真机）
cd "/Users/serein/三猫产品 流畅对话"
swift test                                              # 59 项全绿
swift run WhisperSmokeTest /tmp/t.wav                   # 端到端真转写 + RTF≈0.07(M1)
```

```text
[ ] 0.1  干净 Mac 环境就绪（机型/系统/芯片已记录）
[ ] 0.2  swift test 59 项全绿；WhisperSmokeTest RTF 正常
```

> 下文每一条都是「步骤 → 预期 → `[ ] PASS / FAIL`」的格式，可直接复制到 issue/PR 里勾选。
> 诊断通用命令：运行期日志写在 `/tmp/fsdiag.log`（App 每次启动会先删后建）。出问题先 `tail -f /tmp/fsdiag.log`。

---

## 1. 公网一行脚本干净安装（Gatekeeper 不拦）

**目的**：确认陌生用户那条 `curl|bash` 真能装上、`xattr -cr` 后双击能开（ad-hoc 签名、未公证版的命门）。对应 README「安装」+ `Distribution/install.sh`。

**前置**：一台**未**装过 FluentSpeech 的 Mac；不挂代理；`/Applications/FluentSpeech.app` 不存在。

**步骤**
```bash
# 1.1 跑公开一行脚本（和陌生用户跑的是同一条）
curl -fsSL https://raw.githubusercontent.com/gudi565/fluentspeech/main/Distribution/install.sh | bash
#     预期: ①检测 arm64 通过 ②查询最新 Release ③下载 DMG（直连或国内镜像任一可达）
#           ④挂载→拷到 /Applications ⑤"xattr -cr" 剥离隔离 ⑥打印 "✔ 安装完成！"

# 1.2 确认隔离属性已被剥干净
xattr "/Applications/FluentSpeech.app"
#     预期: 无输出（或只剩 com.apple.provenance 等无害项；绝不能有 com.apple.quarantine）

# 1.3 首次启动
open -a FluentSpeech
#     预期: App 正常起窗、Dock 图标出现、三栏界面显示。
#     ▶ 若弹「无法验证开发者/包含恶意软件」= FAIL：记下文案，右键→打开→仍要打开应能放行；
#       xattr -cr 后仍拦=签名/权限问题，回看 install.sh 第 5 步是否执行成功。
```

**预期结果**：陌生用户路径无需任何额外命令即可开窗；`com.apple.quarantine` 已被剥离。

```text
[ ] 1. PASS / FAIL   —— curl|bash 装上、xattr 干净、open 不被 Gatekeeper 拦
      备注: ____________________________________________________
```

---

## 2. 麦克风授权弹窗 → 授予 → 字幕出现

**目的**：确认 TCC 麦克风授权按预期弹出、授予后音频真正进管线。对应 `FluentSpeechApp.swift` `start()` → `AudioCapture.requestMicPermission()`。

**前置**：§1 已装好；首启向导可跳过；先**不**在「系统设置 → 隐私与安全性 → 麦克风」里预授权。

**步骤**
1. 启动 App，点工具栏「开始」。
2. 观察是否弹出系统麦克风授权弹窗（含 FluentSpeech 图标 + 「不允许 / 好的」）。
3. 点「好的」。
4. 对着麦克风说一句完整中文，例如「大家好，今天我想聊一下时间管理。」
5. `tail -f /tmp/fsdiag.log` 应看到 `[mic] permission granted` 和后续 `[engine] ...` 日志。

**预期**：授权弹窗只在点「开始」后出现一次；授予后中栏字幕区在 1–2 秒内出现转写文本；拒绝时界面显示「未授权麦克风…」红条（不静默录空）。

```text
[ ] 2. PASS / FAIL   —— 弹窗出现 + 授予后字幕出现 + 拒绝路径有可见错误
      备注: ____________________________________________________
```

> 反向回归：授权后到「系统设置」里把 FluentSpeech 的麦克风开关关掉，再点「开始」——应**立刻**报错而非录静音（ARCHITECTURE §2.3 tap-failure handler）。

---

## 3. Whisper 466MB 模型首启下载（进度 + 转写可用）

**目的**：确认 `ModelManager`/`ModelStore` 在首启或横幅里下载 `ggml-small.bin`（466MB）有进度、下载完「开始」按钮自动解锁、转写可用。对应 README「集成点 4」。

**前置**：`~/Library/Application Support/FluentSpeech/models/ggml-small.bin` **不存在**（先 `rm` 掉）。

**步骤**
```bash
# 3.1 清掉已下模型，制造首启场景
rm -f "$HOME/Library/Application Support/FluentSpeech/models/ggml-small.bin"
```
1. 启动 App。横幅应显示「Whisper 模型未下载（small，约 466 MB）[下载]」。
2. 引擎选 Whisper，点横幅「下载」。
3. 观察进度条从 0% 走到 100%（`modelStore.status[...] = .downloading(p)`）。
4. 下载完成后横幅消失 / 显示「已就绪」，「开始」按钮由灰转亮。
5. 校验文件落位与 SHA256：
```bash
ls -lh "$HOME/Library/Application Support/FluentSpeech/models/ggml-small.bin"
shasum -a 256 "$HOME/Library/Application Support/FluentSpeech/models/ggml-small.bin"
#     预期: 1be3a9b2...ea987b（与 README 实测哈希一致）
```
6. 点「开始」说一句中文，确认转写正常、为简体（非繁体）。

**预期**：进度条平滑（无卡 0%/卡 100%）；哈希一致；落位路径正确；转写是简体中文。

```text
[ ] 3. PASS / FAIL   —— 模型下载进度可见 + 哈希一致 + 转写简体可用
      备注: ____________________________________________________
```

> 回归 A：断网中点「下载」→ 应可重连后继续/重试，不崩。
> 回归 B（国内网络）：主源（HuggingFace）失败时应自动回落 hf-mirror；若仍失败，验证「手动导入 .bin」（设置里的 `setManualImport` 跨卷 copy + 校验）路径。

---

## 4. 流式 partial 在 ~1 秒内出现

**目的**：确认 `VADPartialSegmenter` + `WhisperSerialExecutor` 的流式 partial 真在说话**进行中**出字（边说边出），而不是等句尾定稿才一次性出现。

**步骤**
1. 引擎 Whisper，点「开始」。
2. **缓慢、连续**说一段约 10 秒的中文（中间不停顿超过 1 秒），例如慢慢讲一个故事。
3. 同时盯中栏字幕和 `/tmp/fsdiag.log` 里的 `[ui] apply .partial '...'` 行。

**预期**：说话进行中（开口后约 0.5–1 秒）就能看到灰色/实时字在累加更新（`.partial`），句尾静音后再固化成定稿段（`.committed`）；日志里 `.partial` 时间戳的间隔在百毫秒级。

```text
[ ] 4. PASS / FAIL   —— partial 在 ~1s 内出现、说话中持续累加
      备注: ____________________________________________________
```

> CPU-only/慢机回归：若 draft 堆积，按 README 把 `partialEveryMs/partialMinMs` 调到 700、`partialWindowMs` 调到 2500 复测。

---

## 5. Apple 混合首字接力（授权 + 设备端 zh）与优雅退化

**目的**：确认 `HybridCaptionEngine` 在**条件满足时**自动启用（Apple 出即时 `.partial` ~0.3 秒、Whisper 出权威 `.final`），在**条件不满足时**优雅退化为纯 Whisper。对应 `FluentSpeechApp.swift` `AppleSpeechEngine.isAlreadyReady()` 分支。

**两条路径都要验：**

### 5A. 条件满足 → 混合启用
**前置**：「系统设置 → 隐私与安全性 → 语音识别」授权 FluentSpeech；且设备端普通话听写已启用（`isOnDeviceRecognitionAvailable(zh-CN)==true`，可在「系统设置 → 键盘 → 听写」里确认已下载普通话包并勾选」）。

**步骤**
1. 引擎选 Whisper，点「开始」。
2. `tail -f /tmp/fsdiag.log`，应看到一行：
   `[engine] hybrid: Apple live partials + Whisper authoritative finals`
3. 开口说话，观察首字延迟是否明显比纯 Whisper（§4）更短（目标 ~0.3 秒级别出 partial）。

### 5B. 条件不满足 → 优雅退化（无弹窗、不回退云端）
**前置**：把上面 5A 的「语音识别」授权关掉，或未装设备端普通话包。

**步骤**
1. 引擎选 Whisper，点「开始」。
2. 日志应出现：
   `[engine] pure Whisper (Apple on-device zh not authorized/installed)`
3. **不应**弹 Speech 授权弹窗（混合是静默探测，不主动索取），**不应**走 Apple 云端识别；功能退化为 §4 的纯 Whisper 流式。

**预期**：5A 出混合日志且首字更快；5B 出纯 Whisper 日志、无弹窗、无云端回退、Whisper 字幕正常。

```text
[ ] 5A. PASS / FAIL   —— 混合启用、Apple 即时 partial + Whisper 权威 final
[ ] 5B. PASS / FAIL   —— 优雅退化纯 Whisper、不主动弹 Speech 授权、不回退云端
      备注: ____________________________________________________
```

---

## 6. 填充词高亮：真声命中 + 电话/对话零误报

**目的**：这是产品的核心特征，也是最容易崩 precision 的地方（ARCHITECTURE §7.4）。必须用**真人人声**验，TTS 测不出。对应 `Sources/FluentSpeechCore/Analysis/Fillers.swift` + `AhoCorasickTrie` 在 NLTokenizer token 流上的匹配。

**前置**：引擎 Whisper 已就绪；准备两句对照口播（必须真人开口，不要用 `say` TTS）。

**步骤**
1. 点「开始」，自然地说**填充词句**：
   「那个……就是……我觉得基本上还行吧，然后我们再看。」
   - 预期：`那个 / 就是 / 基本上 / 然后` 被标红计入「填充词」计数（右侧「表达分析」面板数字应 ≥4）。
2. 停止，再开一段，自然地说**陷阱句**（绝不能被标红）：
   「打电话的时候对话很多，对于这件事我没有意见。」
   - 预期：填充词计数为 0（`对 / 话 / 啊 / 嘛 / 呢 / 吧` 单字语气词不计；`电话/对话/对于` 不得误报）。
3. 可选：说一个独立「对」+ 明显停顿（≥300ms 静音）→ 应计 1 次；连续「对对对」无停顿 → 不计。

**预期**：填充词句命中≥4；陷阱句 0 误报；独立「对」+静音才计。

```text
[ ] 6. PASS / FAIL   —— 真声填充词命中 + 电话/对话/对于 零误报
      备注: ____________________________________________________
```

> 这一条 FAIL 必须修到 PASS 才能发版（直接卡 §12 风险 #1）。

---

## 7. 报告：离线路径 + 带 Key 路径

**目的**：确认 `ReportGenerator` 在无 Key 时离线即时出报告、有 Key 时走 LLM 出深度报告并在失败时回落离线。对应 `FluentSpeechApp.swift` `generateReport()`。

**前置**：已录到一段 ≥60 秒 **且** 转写字数 ≥150 的会话（否则触发「会话过短」拒绝）。

### 7A. 离线（不配 Key）
1. 设置 → LLM：**不**填 Key（「启用 AI 分析」关）。
2. 点「生成报告」。
3. **预期**：几乎瞬间弹出报告 sheet；含 `data_stats / scoring（离线公式）/ positioning（模板）/ highlights / emotional_tone`；`per_sentence_rewrites / persuasion_structure / next_practice_focus` 为空或禁用卡片（ARCHITECTURE §8.6 诚实文案）。

### 7B. 在线（配 DeepSeek / OpenAI / Anthropic Key）
1. 设置 → LLM：选「线格式」（OpenAI-compatible 或 Anthropic native）、Provider、Base URL、贴 Key、「测试连接」通过、勾选知情同意。
2. 重新点「生成报告」。
3. **预期**：sheet 先显示「生成中… 正在调用 {model}」；数十秒内出深度报告（含 persuasion_structure、句子改写、练习重点等 LLM 字段）。
4. 断网/故意填错 Key 复测：应回落离线报告并显示「LLM 报告失败（…），已退回离线报告。」（不白屏、不崩）。
5. 验证 Key 不泄漏：`grep -iE 'sk-|Bearer |x-api-key' /tmp/fsdiag.log` 应无 Key 明文（`SecretScrubber` 路径）。

**预期**：离线即时且字段诚实留空；在线出深度报告；失败优雅回落；日志无 Key。

```text
[ ] 7A. PASS / FAIL   —— 离线即时报告 + 字段诚实留空
[ ] 7B. PASS / FAIL   —— 在线深度报告 + 失败回落 + 日志无 Key 明文
      备注（测过的 Provider/模型）: ___________________________
```

---

## 8. Markdown 导出 + 桌面保存

**目的**：确认 `exportReport()` 的 `NSSavePanel` 路径写得出 UTF-8 `.md`、内容与 sheet 一致。

**步骤**
1. 在 §7 生成的报告 sheet 里点「导出 .md」。
2. 在 `NSSavePanel` 里选「桌面」，文件名保留默认 `流畅对话-{标题}.md`，存盘。
3. `open "$HOME/Desktop/流畅对话-"*.md`（或用编辑器打开）。

**预期**：存盘成功；文件为 UTF-8 Markdown；标题、统计、评分、转写全文都在；中文字符无乱码；文件名中文正常（Sparkle `ditto` 那条同理，关联 §11.3）。

```text
[ ] 8. PASS / FAIL   —— 导出 .md 到桌面、内容完整无乱码
      备注: ____________________________________________________
```

---

## 9. 录音中热插拔耳机 → 同会话重连

**目的**：确认 `AVAudioEngine.deviceChangeNotification` / `mediaServicesResetNotification` 观察者生效，切设备不丢会话、不崩。对应 ARCHITECTURE §4.1 + §12 风险 #12。

**步骤**
1. 用**内置麦克风**开始录音，说两句确认字幕在出。
2. **录音进行中**插入蓝牙耳机或有线耳机（或拔出再插回）。
3. 观察界面：应出现「设备变更 — 正在重连」提示并自动续录到**同一个**会话（标题/计时/已录字幕不重置）。
4. 继续说话，确认新设备上录到的字继续追加到同一字幕流。
5. `tail -f /tmp/fsdiag.log` 应看到设备变更/重连相关日志，无异常退出。

**预期**：不崩、不新建会话、字幕流连续；中途可有 `[gap]` 标记但不静默丢段（§4.3）。

```text
[ ] 9. PASS / FAIL   —— 热插拔后重连进同一会话、字幕连续
      备注: ____________________________________________________
```

---

## 10. 录音中强制退出 → 重启 Resume / Save / Discard

**目的**：确认每段定稿即事务刷库（ARCHITECTURE §5.1 crash-safe flush），崩溃/强退后再启能恢复未结束的会话。对应 §12 风险（crash-safe）+ §5.1。

**步骤**
1. 开始录音，说够几句让中栏有 ≥2 条已定稿段落（这些应已落库）。
2. **不点停止**，直接 `Cmd+Q` 或活动监视器「强制退出」App（模拟崩溃/断电）。
3. 重新 `open -a FluentSpeech`。
4. **预期**：App 侦测到 `endedAt == nil` 的会话，弹出三选一：**Resume（继续）/ Save（保存为已结束）/ Discard（丢弃）**。
5. 选 Resume：应回到该会话，已录字幕还在；选 Save：历史里多一条已结束会话可出报告；选 Discard：该会话被清掉。
6. （可选）三选一各跑一遍。

**预期**：恢复弹窗出现；三个分支行为各自正确；已定稿段落不丢。

```text
[ ] 10. PASS / FAIL   —— 强退后重启出现 Resume/Save/Discard 且三分支行为正确
      备注: ____________________________________________________
```

---

## 11. Intel Mac 路径（universal 构建就绪后）

**目的**：当前发布仅 arm64；一旦 `scripts/build-app.sh` 产出 universal/Intel 构建，必须在真 Intel Mac（或 Rosetta 不参与的纯 Intel 进程）上跑首启 RTF 门槛。对应 ARCHITECTURE §2.3 first-launch benchmark + §12 风险 #13。

**前置**：已用 `scripts/build-app.sh` 出 universal `.app` 并装到 Intel Mac。

**步骤**
```bash
# 11.1 确认二进制含 x86_64 slice
lipo -info "/Applications/FluentSpeech.app/Contents/MacOS/FluentSpeech"
#     预期: arm64 x86_64（universal）
arch -x86_64 /Applications/FluentSpeech.app/Contents/MacOS/FluentSpeech  # 强制 Intel 跑
```
1. 在 Intel Mac 上首次启动，触发首启 RTF benchmark（bundled 5 秒校准片段）。
2. **预期 A（RTF ≤ 0.8）**：Whisper 可用，正常出字幕（可能比 Apple Silicon 慢，但 draft 不堆积）。
3. **预期 B（RTF > 0.8）**：Whisper 被禁用，自动切到 Apple SFSpeech，并显示可见提示「此 Mac 运行 Whisper 较慢，已切换至 Apple 语音引擎；如需高精度模式仍可手动开启。」——**不得静默降级**。
4. 确认 Intel 下 §2/§6/§7 基本流程也能跑通（即使速度不同）。

**预期**：universal 切片存在；首启门槛触发并按 RTF 分流；慢机有可见提示而非静默降级。

```text
[ ] 11. PASS / FAIL   —— Intel 上首启 RTF 门槛生效、按结果分流且可见
      备注（实测 RTF）: ________________________________________
```

---

## 12. ASR A/B：真人人声录音上跑 gate

**目的**：上线 #1 gate（README「上线前必绿验证 1」）。必须用真人人声验填充词 **recall 与 precision**（按口音分别达标）。对应 `Evaluation/Real/RECORDING.md` + ARCHITECTURE §2.1。

**前置**：按 `Evaluation/Real/RECORDING.md` 录制真人 WAV（16kHz 单声道），覆盖 `standard / southern / taiwanese / code-switch` **各 ≥2 条**，含真实填充词与大声/小声各几条；逐字校对 `reference` 并人工标注 `referenceFillers`。**不要用 `say` TTS 验收**（太干净，recall/precision 会虚高）。

**步骤**
```bash
cd "/Users/serein/三猫产品 流畅对话"

# 12.1 用进程内真 Whisper（Metal 加速）跑预测
swift run ASRABGenerate                         # 读 Evaluation/Real/manifest.json → 写 predictions.json

# 12.2 打分：按口音分别报告 recall / precision / F1
swift run ASRABHarness score \
    --manifest    Evaluation/Real/manifest.json \
    --predictions Evaluation/Real/predictions.json
```

**预期（通过线）**：每个口音 recall **和** precision **均 ≥ 0.80**；进程在未达线时**非零退出**（可作 CI gate）。重点抽看陷阱条（电话/对话/对于）是否 0 误报——这决定 precision。

```text
[ ] 12. PASS / FAIL   —— 真人 A/B 各口音 recall 且 precision ≥ 0.80、陷阱条零误报
      实测分值（按口音贴）: ___________________________________
```

> 若只想先跑通管线（非验收），可按 RECORDING.md 用 `say` 生成 TTS 占位 wav；但**签字验收只能用真人录音**。

---

## 发版签字（Sign-off）

全部勾完才算可发版：

```text
轮次: v____  commit: ____________  机型/芯片/macOS: ____________________
验证人: ____________  日期: ____________

[ ] 0.  前置（干净 Mac + 沙箱门槛全绿）
[ ] 1.  公网 curl|bash 干净安装、Gatekeeper 不拦
[ ] 2.  麦克风授权弹窗 + 授予后字幕出现（含拒绝/撤销路径）
[ ] 3.  Whisper 466MB 首启下载（进度 + 哈希 + 简体转写）
[ ] 4.  流式 partial ~1s 内出现
[ ] 5A. Apple 混合首字接力（授权 + 设备端 zh 满足）
[ ] 5B. 优雅退化纯 Whisper（条件不满足，不弹不回退云端）
[ ] 6.  真声填充词命中 + 电话/对话零误报
[ ] 7A. 离线报告即时 + 字段诚实留空
[ ] 7B. 在线深度报告 + 失败回落 + 日志无 Key
[ ] 8.  Markdown 导出 + 桌面保存（UTF-8 无乱码）
[ ] 9.  录音中热插拔耳机 → 同会话重连
[ ] 10. 强退 → 重启 Resume/Save/Discard
[ ] 11. Intel universal 路径 + 首启 RTF 门槛（universal 就绪后）
[ ] 12. ASR A/B 真人录音 recall 且 precision ≥ 0.80（按口音）
```

**任何一项 FAIL 都不得发版**；修复后该轮全部重跑（不要只复跑失败项——音频/权限路径互相耦合）。
