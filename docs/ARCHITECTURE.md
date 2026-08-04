# 流畅对话 — Final Bulletproof Architecture Design

> **Status:** Post-review, implementation-ready. Every valid issue from three adversarial critiques is integrated. Where a critique was rejected, the reason is given inline. All decisions are pinned to a specific library/API/version.

---

## 1. RECOMMENDED TECH STACK

| Layer | Choice | Justification |
|---|---|---|
| **Min OS target** | macOS 14.0 (Sonoma) | Gates on `AVAudioApplication` (per-instance mic permission API), Swift 6 strict concurrency, and Swift Charts. The macOS 14 floor is **not** justified by any Whisper-hallucination claim (hallucination is a property of model+VAD, not the OS — that folklore has been removed). Apple's published adoption data plus the natural Aug-2026 progression puts macOS 14+ at ~85–90% of active Macs; treat the figure as an estimate, not a guarantee. The real hard gating constraint is on-device zh-CN dictation availability (§2.3), which is itself not guaranteed on a fresh install. |
| **Architecture scope** | Universal 2 (Apple Silicon + Intel) | Intel Macs on macOS 14 exist (2020 models). A first-launch benchmark (§2.3) gates the Whisper tier: if RTF > 0.8, Whisper is disabled and Apple SFSpeech becomes the permanent engine with an explicit notice. No silent degradation. |
| **UI framework** | SwiftUI (AppKit-hosted `NSWindow` via `WindowGroup`) | Native, declarative, Swift Charts built in; AppKit interop for menu bar / window control. |
| **Language / concurrency** | Swift 6 (strict concurrency), async/await, actors | Real-time audio safety requires data-race-free isolation. **Critical correction:** CPU/GPU-bound inference (whisper.cpp) runs on a **custom `SerialExecutor` backed by a `DispatchQueue`**, NOT on the cooperative default executor, so it cannot starve the pool (§4.1). |
| **Audio capture** | AVAudioEngine (`inputNode.installTap`) + device-change/interruption observers | Correct lightweight path for own-mic capture. **Added:** `AVAudioEngine.deviceChangeNotification` + `mediaServicesResetNotification` + interruption handling (§4.1). |
| **RT-safe ring buffer** | TPCircularBuffer (TheAmazingAudioEngine) | Battle-tested lock-free SPSC ring; memcpy-only on the RT thread. |
| **Default ASR (Tier 1)** | Apple SFSpeechRecognizer (`requiresOnDeviceRecognition=true`, `taskHint=.dictation`) | Instant-on bridge **only when on-device zh-CN is already available**. Probed at first launch; if unavailable, the Record button stays disabled until the user enables the Mandarin dictation pack OR Whisper finishes downloading (§2.3, §11.5). |
| **Default ASR (Tier 2, the real default)** | whisper.cpp (pinned release, see below) via statically-linked XCFramework; `ggml-small.bin` (466 MiB), **no forced `-l`** (auto-detect for code-switching), VAD-segmented one-shot calls, **no in-flight partials** | Filler-word verbatim fidelity is THE core feature. Overlapping-window "partials" are dropped — they hallucinate, repeat, and contradict themselves (whisper.cpp issues #137/#571/#860). Only finalized VAD-bounded segments are emitted. |
| **whisper.cpp pin** | `whisper.cpp` release tag **v1.7.4** (or latest 1.7.x at lock-in); model format version stored alongside SHA256 and refused on mismatch | The GGML format and C API change between releases; an unpinned model can crash or mis-report as "corrupt". |
| **ASR (Tier 3, opt-in High Accuracy)** | whisper.cpp `large-v3-turbo-q5_0` (547 MiB) + matching CoreML encoder `.mlmodelc` — **both downloaded** as separate artifacts with own URLs + SHA256 + resume logic (§11.4) | The CoreML encoder is now a specified download, not a hand-wave. |
| **ASR (Tier 4, future premium)** | iFlytek RTASR WebSocket (16 kHz / PCM16) | Best Mandarin + dialect accuracy; opt-in for power users. |
| **Segmentation** | `NLTokenizer(unit: .word)` as the **atom of truth** + adjacency-merge overlay (§3.4); `NLTagger(unit: .sentence)` for linguistic sentence boundaries (§6, §8) | NLTokenizer tokens are never split by the trie; only adjacent tokens whose concatenation **exactly equals** a lexicon entry are merged. NLTagger sentence pass fixes the "30s window = one run-on sentence" bug. |
| **Persistence** | GRDB.swift (`DatabasePool` + FTS5) | First-class FTS5 with `bm25()` + `highlight()`/`snippet()`. |
| **Collections / atomics** | apple/swift-collections (`Deque`), apple/swift-atomics (`ManagedAtomic`) | Ring buffers for sentence/claim fingerprints; lock-free counters. |
| **LLM client** | Hand-rolled 2-adapter `Provider` protocol (OpenAICompat + Anthropic-tool-use) | Two wire formats. Adapter is an **explicit user-selected dropdown**, never inferred from the URL (§9.2). |
| **Realtime LLM tier (default)** | DeepSeek `deepseek-chat` via OpenAI-compatible adapter | Cheapest hosted option for the **simpler** realtime schema (§6.4); honors `json_schema` with a repair/fallback pass (§6.3). |
| **Report LLM tier (default)** | GPT-4o-mini / Claude Haiku 4.5 (user-chosen) | The deep report schema (5+ levels nested) is reserved for a stronger model where the cost is amortized over a single call; DeepSeek is permitted but flagged as lower-conformance. |
| **Structured output** | OpenAI-compat: `response_format: json_schema, strict:true`. **Anthropic: `tool_use` with `tool_choice:{type:'tool'}` + strict `input_schema`** (battle-tested default). | Native Anthropic JSON-output is a fallback only after live-API verification; the two adapters do **not** share one envelope (§9.2). |
| **Auto-update** | Sparkle 2 (EdDSA), `ditto -c -k --keepParent` zipping, clean-VM integration test before ship | UTF-8 bundle name handled; xattrs preserved by ditto. |
| **Distribution** | Developer ID + Hardened Runtime + `notarytool` + `stapler`; **statically-linked whisper.cpp XCFramework** so `disable-library-validation=false` | Unsandboxed; no unsigned dylibs; leaf-first signing; no `--deep`. |
| **Charts** | Swift Charts | Native, accessible. |
| **Markdown export** | `Foundation` + `NSSavePanel` | Trivial. |

**Explicitly REJECTED:** jieba, LangChain, LiteLLM, mlx-whisper, SwiftData. **Newly retracted from v1:** raw-substring filler matching, overlapping-window Whisper partials, `disable-library-validation`, NTUSD bundling without license verification, `-l zh` forcing.

---

## 2. ASR STRATEGY

### 2.1 The Decision (unchanged in spirit, hardened in execution)

`[DECISION]` **whisper.cpp `small` (466 MiB, VAD-segmented one-shot, auto-language) is the DEFAULT engine.** Apple SFSpeechRecognizer is the bridge **when on-device zh-CN is already present**, and the fallback if the user declines the download.

**Validation gate (pre-launch, now blocking on precision):** Controlled A/B test on 25–35 real messy zh-CN clips rich in 然后/就是/呃/那个, scored on filler **recall AND precision** (precision is what currently breaks — §7.4), across (a) Apple SFSpeech on-device, (b) whisper.cpp small + auto-lang + VAD, (c) one cloud stream. The test set **must include**: code-switched zh/en clips, ≥2 non-standard accents (Southern Mandarin / Taiwanese Mandarin), and quiet-vs-loud recordings. Report recall AND precision **per accent**. If Apple SpeechAnalyzer (macOS 26+) matches Whisper on filler recall **and** precision, it becomes the preferred Tier 1 for those users.

### 2.2 Tier Ladder

| Tier | Engine | When active | Filler fidelity |
|---|---|---|---|
| **Tier 1 (bridge)** | Apple SFSpeechRecognizer, on-device zh-CN only | On-device zh-CN available AND Whisper not yet ready, OR user "low resource" mode. **If on-device zh-CN unavailable: Record disabled until Whisper downloads or user enables the Mandarin dictation pack.** | Medium |
| **Tier 2 (DEFAULT)** | whisper.cpp `small` (466 MiB) + VAD one-shot + auto-lang | After model download (auto-switch). **Gated by first-launch RTF benchmark (§2.3): if RTF > 0.8 on the device, this tier is disabled.** | High |
| **Tier 3 (upgrade)** | whisper.cpp `large-v3-turbo-q5_0` (547 MiB) **+ matching CoreML `.mlmodelc` encoder** — both downloaded as separate artifacts (§11.4) | User opts in. CoreML encoder accelerates on ANE where present; degrades to CPU/Metal path otherwise (explicitly stated). | Highest |
| **Tier 4 (future)** | iFlytek RTASR WebSocket | User pastes key | High |

All implement one `TranscriptionEngine` protocol.

### 2.3 Streaming / Chunking — the corrected model

**whisper.cpp (Tier 2+): one-shot VAD-segmented, NO in-flight partials.**
- Capture: `inputNode.installTap` at hardware format → lock-free ring → consumer `Task` resamples to 16 kHz mono Float32 via `AVAudioConverter`.
- **VAD (adaptive):** noise-floor estimated from the first 2 s of mic input (rolling RMS percentile); sensitivity slider in Settings (default auto). Voice activity = RMS exceeds `noiseFloor + adaptiveMargin`. **VAD false negatives (dropped speech) are logged separately from ASR errors** so they are diagnosable in the A/B test. The fixed magic number `0.6` is gone.
- **Segmentation:** accumulate speech frames; on ≥700 ms of continuous silence, finalize the segment. Only then call `whisper_full` once on the bounded buffer. **No overlapping windows. No in-flight partials.** The commit lands ~1–2 s after utterance end — this is honest and matches Whisper's strengths.
- **No `-l zh` forcing:** language auto-detected per segment to support code-switching (我们的 project deadline 很紧…). Filler fidelity is unaffected (Whisper drops fillers based on acoustic context, not language flag).
- Metal-enabled encoder on Apple Silicon; CoreML encoder on ANE where the Tier 3 `.mlmodelc` is downloaded; pure-CPU fallback on Intel — **benchmarked at first launch** (see below).
- **First-launch RTF benchmark (gates Tier 2/3 eligibility):** run `whisper_full` on a bundled 5 s calibration clip; measure RTF. If RTF > 0.8 → disable Whisper tier, default to Apple SFSpeech with a visible notice "此 Mac 运行 Whisper 较慢，已切换至 Apple 语音引擎；如需高精度模式仍可手动开启。" Do not silently degrade.

**Apple SFSpeechRecognizer (Tier 1) — the only source of live partials:**
- `SFSpeechAudioBufferRecognitionRequest` fed from the same ring consumer.
- `requiresOnDeviceRecognition = true`. **Guard:** `isOnDeviceRecognitionAvailable(for: Locale(identifier: "zh-CN"))` probed at first launch AND on every engine start. If false → **do not start Apple recognition, do not fall back to Apple cloud** (privacy + 60 s cap). Surface a one-tap deep-link to System Settings → Keyboard → Dictation → Add Mandarin, and keep Record disabled until (a) the user enables the pack or (b) Whisper finishes downloading.
- Partials stream via `resultHandler` with `[weak self]` capture (retain-cycle fix, §4.2).
- **Tap-failure / permission-lost handler:** if `installTap` throws or the stream goes silent with zero RMS for >3 s while "recording", stop the session and surface a visible error rather than recording silence (mic-revoked-mid-session fix, §11.5).

### 2.4 Latency Handling in the UI (now honest)

| Source | Latency | UI treatment |
|---|---|---|
| **Whisper final** (utterance boundary) | ~1–2 s after speech ends | Commit to transcript with full styling (fillers red, vague words underlined, golden lines highlighted). Trigger local analysis immediately. **No Whisper partials exist.** |
| Apple partial (Tier 1 only) | ~200–500 ms | Muted gray italic in center pane; throttled 4 Hz. Not analyzed. |
| Apple final | ~1 s after speech ends | Commit + style + analyze. |
| Local rule nudge | <5 ms after commit | Right panel — but **severity-gated** (§10.1): LOW/MED never surface during active recording; only HIGH shows, and only at end-of-utterance. |
| LLM semantic nudge | ~1–3 s after throttle window | Right panel, slide-in, severity-gated, coalesced with local nudges. |

**Anti-jitter:** partials update ≤4 Hz via `Combine.throttle(.milliseconds(250), latest:true)`. Local analysis runs only on finalized segments. Rolling stats refresh on a 1 Hz timer.

---

## 3. EMOTION LEXICON + LICENSING

### 3.1 The Compliance Decision (hardened — NTUSD claim retracted)

`[DECISION]` **NOTHING from academic sources is bundled unless its LICENSE file has been opened and quoted verbatim in this doc.**

- **DLUT (27,466 words): NEVER bundled.** First-launch importer surfaces the verbatim DUTIR 5-clause license, requires explicit acceptance, ingests a user-obtained `情感词汇本体.xlsx` into local SQLite. User-import only.
- **NTUSD: license claim was UNVERIFIED and retracted.** The general pattern for NTU NLP Lab resources is academic-research-only or CC-BY-SA, not MIT. **The zero-risk out-of-box polarity baseline is now a hand-curated ~300–500 word polarity wordlist authored from scratch** (same provenance pattern as the §7.3 vague_word table). A one-line provenance note in the repo confirms entries are authored from general linguistic knowledge, not derived from 同义词词林 or any copyrighted thesaurus. NTUSD is demoted to an **optional user-import** (like DLUT) only after the user accepts its displayed license text at import time.
- **If commercial by any measure:** email `irlab@dlut.edu.cn` (DLUT) before launch; retain the written reply.

**HowNet / BosonNLP / 清华李军词典: do NOT ship** — upstream licenses unverified.

### 3.2 The 7 Categories (unchanged)

乐 (joy) · 好 (like) · 怒 (anger) · 哀 (sorrow) · 惧 (fear) · 恶 (disgust) · 惊 (surprise). 21 小类 with codes PA/PE/PD/PH/PG/PB/PK/NA/NB/NJ/NH/PF/NI/NC/NG/NE/ND/NN/NK/NL/PC. Intensity 1/3/5/7/9. Polarity 0/1/2/3.

### 3.3 Local SQLite Schema (unchanged, plus a `claim` table for §6 Rule 6)

The `emotion_word`, `emotion_category`, `lexicon_meta` tables stand as before. **Added** for the self-contradiction claim ledger (§6.2 Rule 6):

```sql
CREATE TABLE session_claim (
  id          TEXT PRIMARY KEY,
  session_id  TEXT NOT NULL,
  segment_id  TEXT NOT NULL,
  summary     TEXT NOT NULL,   -- <=80 char locally-extracted claim fingerprint
  created_at  INTEGER NOT NULL,
  FOREIGN KEY (session_id) REFERENCES session_record(id) ON DELETE CASCADE
);
CREATE INDEX idx_sc_session ON session_claim(session_id);
```

### 3.4 Custom-Tokenization Injection (corrected: token-stream atoms, not character-stream)

`[DECISION]` **NLTokenizer tokens are atoms and are NEVER split.** The Aho-Corasick automaton runs over the **token stream**, not the raw character stream.

1. Build an `AhoCorasick` automaton from the union of: DLUT/hand-curated emotion words ∪ multi-char filler phrases ∪ vague words.
2. NLTokenizer produces first-pass tokens (atoms).
3. Walk the token stream; find sequences of **adjacent** tokens whose concatenation **EXACTLY equals** a lexicon entry. Greedy longest-match. **Merge those adjacent tokens into one atomic token** tagged with its lexicon source / `emotion_code` / `intensity` / `polarity` / vague-word suggestion list.
4. **Tie-break:** longest adjacency match wins; ties broken by leftmost. An automaton hit can never split an NLTokenizer token — only clean adjacency merges are allowed.

This removes the character-trie-fights-NLTokenizer ambiguity that reintroduced jieba-style problems. The automaton is rebuilt at lexicon-load time.

---

## 4. REAL-TIME PIPELINE ARCHITECTURE

### 4.1 Thread / Actor Topology (corrected)

```
┌─────────────────────────────────────────────────────────┐
│  CoreAudio RT Thread (priority: real-time)              │
│  inputNode.installTap { buffer, time in                 │
│      ringBuffer.push(buffer.floatData)  // memcpy ONLY  │
│  }   // NO alloc, NO lock, NO I/O, NO continuation.yield│
└──────────────────┬──────────────────────────────────────┘
                   │ lock-free SPSC ring (TPCircularBuffer)
                   ▼
┌─────────────────────────────────────────────────────────┐
│  AudioConsumer Task (Priority.userInitiated)            │
│  - drains ring; AVAudioConverter(hardwareFormat→16k f32)│
│  - feeds ASR engine via AsyncStream                     │
└──────────────────┬──────────────────────────────────────┘
                   │ AsyncStream<AudioChunk> (.bufferingNewest(8))
                   ▼
┌─────────────────────────────────────────────────────────┐
│  TranscriptionEngine                                    │
│  - **NOT a default-cooperative-pool actor for compute** │
│  - whisper_full runs on a custom SerialExecutor backed  │
│    by a dedicated DispatchQueue (off the cooperative    │
│    pool) — mailbox of chunks in, results out            │
│  - Apple SFSpeech path: resultHandler with [weak self]  │
│  - emits TranscriptFinal (NO Whisper partials)          │
└──────────────────┬──────────────────────────────────────┘
                   │ AsyncStream<TranscriptEvent> (.bufferingNewest(64))
                   ▼
┌─────────────────────────────────────────────────────────┐
│  AnalysisActor (the brain)                              │
│  - NLTokenizer atoms + adjacency-merge overlay (§3.4)   │
│  - NLTagger(.sentence) pass → linguistic sentences      │
│  - LocalRuleEngine on EVERY final segment               │
│  - updates FillerTracker, WordFreqMap, SentenceRing,    │
│    SessionClaimRing (§6 Rule 6)                         │
│  - emits AnalysisUpdate + DroppedAudio events           │
│  - flushes TranscriptSegmentRecord in a transaction on  │
│    every finalization (crash-safe, §5)                  │
│  - signals SemanticRuleEngine when throttle opens       │
└──────┬───────────────────────────┬──────────────────────┘
       │                           │
       ▼ AsyncStream<AnalysisUpdate>   ▼ async call (throttled)
┌────────────────┐              ┌─────────────────────────┐
│  ViewModel     │              │  SemanticRuleEngine     │
│  (@Observable, │              │  (actor)                │
│   MainActor)   │              │  - batches ALL LLM      │
│                │              │    rules into ONE call  │
│                │              │  - ≥10s AND ≥3 NEW      │
│                │              │    final segments;      │
│                │              │    forced-fire ≥30s ONLY│
│                │              │    if newFinalSegments>0│
└────────────────┘              └──────────┬──────────────┘
                                           │ AsyncStream<RuleTrigger>
                                           ▼
                                    back into AnalysisActor → ViewModel
```

**Device-change / interruption handling (NEW):**
- Observe `AVAudioEngine.deviceChangeNotification`, `mediaServicesResetNotification`, and `AVAudioSession.interruptionNotification` (where applicable on macOS).
- On device change / media-services reset: **pause** recording (freeze stats clock, finalize in-flight segment), show "设备变更 — 正在重连", re-init `inputNode` on the new default device, resume into the **same** `SessionRecord` with a noted gap marker.
- On interruption (another app seizes the mic): treat as pause/resume.

### 4.2 Concurrency Contracts (corrected)

| Component | Isolation | Allowed | Forbidden |
|---|---|---|---|
| **RT tap closure** | None (C callback) | `memcpy` into ring only | Allocation, locking, I/O, `continuation.yield`, `AsyncStream` |
| **AudioConsumer Task** | `Task` (userInitiated) | Ring drain, `AVAudioConverter`, `continuation.yield` | Direct UI update |
| **TranscriptionEngine (compute)** | **Custom `SerialExecutor` over a dedicated `DispatchQueue`** — explicitly OFF the cooperative pool | `whisper_full` C call (hundreds of ms), result emission via mailbox | Touching the cooperative pool; UI access |
| **TranscriptionEngine (control)** | `actor` (lightweight: only config + lifecycle, no compute) | Engine start/stop, config swaps | Blocking inference |
| **AnalysisActor** | `actor` | Tokenization, local rules, freq-map/sentence-ring/claim-ring mutation, DB flush | Raw audio; UI blocking |
| **SemanticRuleEngine** | `actor` | LLM HTTP, JSON parse + repair pass, throttle state, health re-probe | Direct freq-map mutation |
| **ViewModel** | `@Observable` final class (MainActor) | SwiftUI binding, display mapping | Background work |

**Retain-cycle hygiene:** all `SFSpeechRecognizer` result handlers and `AsyncStream` continuations capture `[weak self]`; engine teardown explicitly `finish()`s the continuation and `cancel()`s the `recognitionTask`. A leak test asserts both are nil after teardown.

### 4.3 Backpressure / Drop Policy (now observable)

- **RT → ring:** if full, drop oldest audio frames. **NEW: emit a `DroppedAudio(amountMs)` event** the UI surfaces as "录音过载，丢失 0.3 秒" and inserts an explicit `[gap]` marker in the transcript. No silent loss.
- **Stream sizing by wall-clock, not chunk count:** `AsyncStream(.bufferingNewest(capacityMs:))` capacities are expressed in wall-clock seconds of audio (e.g., keep newest ~3 s), so committed-but-untranscribed audio is never silently discarded by a chunk-count mismatch.
- **ASR → Analysis:** `.bufferingNewest(64)`; superseded partials coalesced.
- **Analysis → UI:** `.bufferingNewest(4)`; 4 Hz / 1 Hz throttle.
- **SemanticRuleEngine:** in-flight check blocks new fires (no queueing).

### 4.4 Debounce / Throttle Points (corrected)

| Point | Mechanism | Window |
|---|---|---|
| Apple partial → UI | `Combine.throttle(.milliseconds(250), latest:true)` | 4 Hz |
| Final segment → local analysis | Immediate | <5 ms |
| Final segments → LLM semantic check | `Task.sleep + deadline` in SemanticRuleEngine | **`(now-lastCheck ≥ 10s AND newFinalSegments ≥ 3) OR (now-lastCheck ≥ 30s AND newFinalSegments > 0)`** — the zero-segment forced-fire is killed |
| Rolling stats | `Timer.publish(every:1.0)` on MainActor | 1 Hz |
| Filler/min | Sliding 60 s window over `FillerTracker` (bucketed by second) | 60 s |

### 4.5 Engine Change-in-Flight (corrected — "no data lost" retracted)

1. **Stop the tap** (not just the consumer) so the ring stops filling.
2. Drain the current engine's pending results with a **hard 3 s timeout**; anything unfinished is abandoned.
3. Finalize all partial segments (one VAD window may be lost — documented).
4. Reinitialize the new engine; re-init the tap.
5. Resume.

User sees a 1–2 s "正在切换引擎…" overlay. **Claim retracted:** "up to one VAD window may be lost during a switch" — stated honestly in the UI.

---

## 5. DATA MODEL

### 5.1 Core GRDB Records (additions: `SessionClaimRecord`, `SessionNoteRecord`, crash-safe flush)

`SessionRecord`, `TranscriptSegmentRecord`, `FillerHitRecord`, `RuleTriggerRecord`, `WordReplacementRecord` stand as before, with these additions:

- **`SessionClaimRecord`** — persists the in-memory `SessionClaimRing` so contradictions survive restarts (§3.3 schema).
- **`SessionNoteRecord`** — stores `topic_estimate` and `overall_assessment` from each realtime check (the previously dead schema fields), so they render in the PersuasionStructureCard (topic) and as a session-status banner (assessment).
- **`TranscriptSegmentRecord.emotionTagsJSON`** — lexicon-tagged emotion codes per segment, feeding the report's new `emotional_tone` section.
- **`SessionRecord.editedTranscript`** — stores the user-edited transcript after the pre-report edit step (§8.1); `text` (raw) is preserved alongside.

**Crash-safe flush (NEW):** every finalized segment is flushed inside a single GRDB transaction at finalization time (not batched). On launch, detect sessions with `endedAt == nil` and offer **Resume / Save / Discard**.

### 5.2 FTS5 Search — unchanged.

### 5.3 Relationships — unchanged, plus `SessionRecord 1──* SessionClaimRecord` and `1──* SessionNoteRecord`, both `ON DELETE CASCADE`.

---

## 6. RULE ENGINE DESIGN

### 6.1 Two-Tier Architecture — unchanged, with a live-health-gated `LLMAvailability`.

`LLMAvailability` is **no longer startup-only**. The SemanticRuleEngine re-probes health on transient failure with exponential backoff (1s → 2s → 4s → … 60s cap), flips `llmAvailable=false` after 3 consecutive failures (surfaces a "实时 AI 已离线 — 仅使用本地规则" indicator), and re-probes on a 60 s timer, restoring when a probe succeeds.

### 6.2 The 11 Rules — corrected

| # | Rule | Type | Algorithm (corrected) |
|---|---|---|---|
| 1 | **Filler-word burst** | **LOCAL** | Rolling 60 s window over `FillerTracker`. **Filler matching is now token-stream + timestamp based (§7.4):** multi-char discourse fillers matched over NLTokenizer tokens via the trie; single-char particles DROPPED from the filler set; `对` counted only as a standalone token with ≥300 ms trailing silence via Whisper token timestamps. Per-word sub-rule fires if any single filler > 5/min. Default burst threshold 15/min (configurable). |
| 2 | **Repetition detection** | **LOCAL** | Two-stage. (a) Simhash 64-bit per **linguistic sentence** (NLTagger `.sentence`, not Whisper window). **Min content length gate:** ≥4 non-filler content tokens, else routed to Rule 1. `Hamming ≤ 3` → candidate (recall-biased). (b) Confirm: **per-Unicode-codepoint (character) Levenshtein**, punctuation stripped first, ≥0.85 → fire. Validate threshold on a Mandarin test set pre-launch. |
| 3 | Missing-conclusion | LLM | unchanged |
| 4 | Missing-example | LLM | unchanged |
| 5 | Listener-perspective | LLM | unchanged |
| 6 | **Self-contradiction** | **LLM** | **Now implementable:** maintains a `SessionClaimRing` (last 30 locally-extracted claim summaries, each ≤80 chars). Each finalized segment's claim summary = the segment's first linguistic sentence (or whole segment if <80 chars). The contradiction prompt includes **all 30 claims + the current rolling window**, so a minute-2 claim is still visible at minute 12. |
| 7 | Time-awareness | LLM | unchanged |
| 8 | Golden-line | LLM | unchanged |
| 9 | Metaphor | LLM | unchanged |
| 10 | Topic-drift | LLM + LOCAL | unchanged |
| 11 | Vague-stance | LLM | **Now also handles 那个 / unclear reference** (the dangling `unclear_reference` is folded into this rule — see §7.3). Prompt extended: "Is the speaker using unclear deictic references (那个, 这个) without a clear antecedent?" |

**Split: 2 LOCAL, 1 hybrid, 8 LLM. No phantom 12th rule.**

### 6.3 LLM Throttle / Batch / Repair Strategy

- **Batching:** all 9 LLM rules in ONE structured-output call.
- **Trigger:** `(now-lastCheck ≥ 10s AND newFinalSegments ≥ 3) OR (now-lastCheck ≥ 30s AND newFinalSegments > 0)`. In-flight blocks new fires.
- **Window:** last ~800 tokens of transcript + all `SessionClaimRing` claims + session topic + compact rubric (~400 tok) ≈ 1.5K input tok.
- **Prompt cache:** frozen prefix re-sent **verbatim** (no re-serialization) across calls. **Verified cache minimums:** Haiku 2048 tok; Sonnet/Opus 1024 tok. Actual cache-read counts measured in CI, not assumed.

**DeepSeek strict-json repair pass (NEW):** DeepSeek's `json_schema` support is weaker than OpenAI's for deeply-nested schemas. Three-tier fallback:
1. `response_format: {json_schema, strict:true}` — try once.
2. On JSON parse failure: one retry with `"return ONLY valid JSON matching the schema"` nudge + larger `max_tokens`.
3. Second fallback: `response_format: {type:'json_object'}` with the schema inlined in the prompt.
Per-provider conformance rate tracked in CI and surfaced in Settings. **DeepSeek reserved for the simpler realtime schema; the deep report (§8.3) defaults to a stronger model.**

### 6.4 Realtime Structured Output (Anthropic path corrected to tool_use)

The realtime result schema is unchanged in shape (`triggers[]`, `topic_estimate`, `overall_assessment`), now all three are **rendered** (topic → PersuasionStructureCard; assessment → session-status banner; triggers → severity-gated nudges) and persisted in `SessionNoteRecord`.

- **OpenAI-compat adapter:** `response_format: {type:'json_schema', strict:true}`.
- **Anthropic adapter:** `tools: [{name:"emit_realtime_result", input_schema: <schema>, strict:true}], tool_choice: {type:'tool', name:'emit_realtime_result'}` — the battle-tested path. Native JSON output is a fallback only after live-API verification; the adapter carries its **own** schema wrapper.

---

## 7. WORD-PRECISION ENGINE

### 7.1 Concept — unchanged (local, no LLM).

### 7.2 Data Flow — NLTokenizer atoms + adjacency merge (§3.4).

### 7.3 Curated Vague-Word Map (representative)

The table stands as before. **The 那个 row is corrected:** "那个 → resolved by **Rule 11 (vague_stance)**, prompt-extended to detect unclear deictic references." No phantom `unclear_reference` rule. Provenance note added to the repo: all entries authored from general linguistic knowledge, not derived from any copyrighted thesaurus.

### 7.4 Filler-Word Set (corrected — the core-feature fix)

**The single most important correction in this review.** Raw-substring matching of single characters (`对`, `话`, `啊`, `嘛`, `呢`, `吧`) in Mandarin is catastrophic — it matches 电话/对话/对于/讲话/话题 and normal grammatical particles, firing on fluent speech.

```swift
// Multi-char DISCOURSE fillers — matched ONLY over NLTokenizer token stream
// via the adjacency-merge trie (§3.4). Never raw-substring.
let FILLER_WORDS: Set<String> = [
    "然后", "就是", "那个", "这个", "对吧", "其实",
    "基本上", "反正", "就是说", "然后呢", "你怎么说呢",
    // code-switching English fillers (NLTokenizer splits these as Latin tokens)
    "so", "like", "you know", "okay", "right", "basically", "actually", "I mean"
]

// SINGLE-CHAR particles (啊/嘛/呢/吧/呃/嗯) are NOT in the filler set.
// They are tracked separately as low-severity "particle frequency"
// (informational, never triggers Rule 1).

// 对: counted as filler ONLY when (a) standalone single-char NLTokenizer token
// AND (b) followed by >=300ms silence per Whisper token timestamps.
```

**Dialect variants (region setting, opt-in):** Cantonese-influenced 啦/咩/嘞 added when the user selects the relevant region in Settings. These are multi-char-safe (none collide with common compounds). The A/B test (§2.1) reports filler recall/precision per accent.

Substring scan over raw ASR text is **removed**. The "ASR merges fillers into one blob" problem is instead handled by the adjacency-merge: if NLTokenizer emits `[然, 后]` as two tokens but the trie has `然后`, they merge into one filler token. If ASR produces `然后就是那个` as a single token, NLTokenizer splits it and adjacency-merge reassembles the fillers.

---

## 8. REPORT GENERATION

### 8.1 When + Pre-Report Edit + Cancel/Regenerate

- User clicks "结束并分析". **NEW: a pre-report transcript-edit step renders the committed transcript as editable text**; the user fixes ASR errors (homophones, proper nouns, hallucinations); both raw and edited versions are stored. The report runs on the **edited** transcript.
- The LLM call streams; **NEW: a Cancel button discards the partial stream**, and a **Regenerate** action re-runs with the current or an alternate provider (storing `model_id` per attempt for trend comparability).
- **Minimum analyzable session (NEW):** `< 60 s OR < 150 characters` → refuse with "会话过短，至少录制 1 分钟后再分析"; skip the LLM call; every rate calculation guards its denominator.

### 8.2 Input Packing + Long-Session Compaction

| Field | Size |
|---|---|
| System prompt (rubric + section instructions + few-shot) | ~1.5K tok (cached) |
| JSON schema | ~800 tok (cached) |
| Precomputed stats JSON | ~300 tok |
| Per-rule local counts | ~200 tok |

**Transcript handling (context-window-safe):**
- Let `context_budget = min(model_context_limit - 3K, 60_000)` tokens.
- If `transcript_tokens ≤ context_budget`: send full transcript.
- **Else (summarize-then-report):** split transcript into ~4K-token chunks; summarize each to ~400 tok via one LLM call per chunk (parallelizable, cached rubric); concatenate summaries; run the report on summaries + a representative-sentence sample (top-N by local emotion-intensity / length / non-filler density). Document this explicitly per model.

### 8.3 Report JSON Schema (additions: `emotional_tone`, dual pace units)

All previous fields stand. **Added / corrected:**

```json
"emotional_tone": {
  "type": "object", "additionalProperties": false,
  "required": ["dominant_categories","intensity_distribution","polarity_balance","evidence"],
  "properties": {
    "dominant_categories": { "type": "array", "maxItems": 3, "items": { "type": "string" } },
    "intensity_distribution": { "type": "object" },
    "polarity_balance": { "type": "string" },
    "evidence": { "type": "string" }
  }
}
```
(Computed from lexicon-tagged tokens; degrades gracefully — polarity-only — when just the hand-curated baseline is present.)

In `data_stats`, **both** pace units are present and documented:
```json
"speech_rate_chars_per_min": { "type": "number" },   // primary Mandarin pace metric
"speech_rate_wpm":          { "type": "number" }     // NLTokenizer word count / min
```
`data_stats` is still locally overwritten post-generation.

### 8.4 Prompt Structure + Published Scoring Weights

System prompt stands. **Scoring weights are now published (both online and offline use them):**

| Subscore | Weight | Online source | Offline proxy |
|---|---|---|---|
| clarity | 0.25 | LLM | `1 - normalized(vagueRatio)` |
| precision | 0.25 | LLM | `1 - normalized(fillerRate)` |
| structure | 0.20 | LLM (persuasion_structure) | `1 - normalized(sentenceLengthVariance)` |
| engagement | 0.15 | LLM | `normalized(emotionIntensityMean)` |
| pace | 0.15 | LLM | `1 - normalized(abs(charsPerMin - 250) / 250)` |

`total = round(100 * Σ weight · subscore)`. Mandarin ideal pace band: 200–300 chars/min.

**Offline penalty curves (concrete, reproducible):**
- `fillerPenalty = clamp(fillerRatePerMin / 30, 0, 1)` (30/min → full penalty)
- `repetitionPenalty = clamp(repetitionCount / 10, 0, 1)`
- `vaguePenalty = clamp(vagueWordRatio / 0.15, 0, 1)` (ratio of vague tokens to content tokens)
- `pacePenalty = clamp(abs(charsPerMin - 250) / 250, 0, 1)`
- `variancePenalty = clamp(sentenceLengthStd / 20, 0, 1)`

### 8.5 Determinism (corrected — Anthropic temperature claim fixed)

- Pin exact `model_id` + `schema_version` per report.
- **OpenAI/DeepSeek: `temperature: 0`** (optionally `seed`).
- **Anthropic: `temperature: 0` on standard (non-extended-thinking) requests — the Messages API accepts it; the earlier "returns 400" claim was wrong and is retracted.** Both adapter claims (temperature support, structured-output shape) are verified against the live API in CI before lock-in.
- Determinism is **not** relied upon for any number: `data_stats` is locally overwritten, and all LLM prose/quotes are treated as advisory.

### 8.6 Offline / No-Key — honest description

When `LLMAvailability == false`:
- `data_stats`, `scoring` (offline formula above), `positioning` (template), `highlights` (local heuristics), `emotional_tone` (lexicon tags) — all filled locally.
- `per_sentence_rewrites`, `persuasion_structure`, `next_practice_focus`, `behavior_patterns` — null/empty, rendered as a disabled card.

**Honest copy (onboarding + UI):** "录音、转录、填充词/重复检测、用词精炼建议完全离线可用。语义辅导（缺失结论/例子/立场检测、句子改写、说服结构分析、练习重点）需要网络连接和 API Key。"

### 8.7 Rendering + Export — unchanged.

---

## 9. LLM PROVIDER ABSTRACTION

### 9.1 Protocol — unchanged, with explicit Custom scope.

`Custom` is **scoped to OpenAI-compatible endpoints only**. At settings-save, validate: if the user named a provider known to need a distinct wire format (Gemini, Bedrock, Azure-Non-OAI), surface "Custom 仅支持 OpenAI 兼容接口；Gemini/Bedrock 请使用代理。"

### 9.2 Two Adapters (corrected)

- **`OpenAICompatAdapter`** — DeepSeek, OpenAI, Ollama, OpenRouter, any OpenAI-compatible endpoint. `response_format: json_schema strict`.
- **`AnthropicAdapter`** — native Claude, **`tool_use` + strict `input_schema` as the default structured-output path** (its own schema wrapper; does NOT share the OpenAI envelope). `temperature: 0` on standard requests; `cache_control: ephemeral` on the verbatim frozen prefix. `messages.stream`.
- **Adapter is an explicit user-selected dropdown** (OpenAI-compatible / Anthropic native), stored alongside baseURL. **Auto-detection from the URL string is demoted to a first-guess default the user confirms** — a proxy whose hostname contains "anthropic" no longer silently gets the wrong auth shape.

### 9.3 Settings UX + Security (hardened)

```
Settings → LLM
  ☐ Enable AI analysis (requires API key)
  Wire format: [OpenAI-compatible ▾] / [Anthropic native]   ← explicit, not URL-inferred
  Provider:    [DeepSeek ▾]
  Base URL:    [...]
  API Key:     [••••]   [Test Connection]
  Model:       [...]
  ☐ I understand that when AI analysis is on, my transcript text is sent to
     {provider} ({jurisdiction}) for processing.   ← consent flag, required
```

**Key security (hardened, enforceable):**
- API key + baseURL in **Keychain**: `kSecClassGenericPassword`, fixed `kSecAttrService = "com.liuchangduihua.llm"`, `kSecAttrAccount = <provider>`, `kSecAttrAccessible = .afterFirstUnlockThisDeviceOnly` (background realtime works; never iCloud-synced off-device).
- **A single `redacted(request:)` helper that ALL networking and ALL error/log paths route through** (scrubs `Authorization`, `x-api-key` from `URLRequest.debugDescription`, `URLSessionTask.taskDescription`, custom `Error.description`, MetricKit/crash payloads). A **unit test asserts no logged request/error payload contains the key.**
- **Invariant: no build embeds a provider key of any kind.** Enforced by a CI grep for known key prefixes.
- Consent flag (boolean) recorded alongside the key; the first time realtime analysis turns on, the egress notice is repeated briefly.

### 9.4 Feature Flag (live, not startup-only)

```swift
@Observable final class AppCapabilities {
    var llmAvailable: Bool = false   // single source of truth; LIVE
}
```
Re-probed on transient failure (exponential backoff), flipped false after 3 consecutive failures (with UI indicator), re-probed on a 60 s timer, restored on success.

---

## 10. UI MODULE BREAKDOWN

### 10.1 Main Window — Three Panes (corrected: Pause, severity-gating, DND, drop indicator)

```
Toolbar: [● Record / ⏸ Pause / ■ Stop]  Session: "练习3"  12:34  Engine: Whisper ▾
                                                                  [🎓 Coach/DND: ON]
```

**NEW — Pause state:** stops the `inputNode` tap, freezes the rolling-stats clock, finalizes any in-flight segment; on Resume, re-inits the tap into the **same** `SessionRecord` with a noted gap.

**NEW — Severity-gated nudges (the flow-preserving fix):**
- **LOW / MED triggers NEVER surface during active recording** — logged silently, surfaced only in the post-session report.
- **Only HIGH shows live, and only at end-of-utterance pauses** (keyed off the ≥700 ms VAD silence the engine already detects).
- **Coach/DND mode** (default **ON for the first 3 sessions**): suppresses ALL real-time LLM nudges, keeping only the peripheral, glance-friendly local filler-counter; defers everything else to the report. Plus "snooze all nudges for N minutes" and per-rule "don't show during recording" preferences. The right panel is designed for **pause-glances, not talk-time reading**.

**NEW — Observable drop indicator:** on a `DroppedAudio` event, show "录音过载，丢失 0.3 秒" and a `[gap]` marker in the transcript.

### 10.2 View Tree (additions)

- `OnboardingView` rewritten (§11.5).
- `AboutTab` now **enumerates every bundled item with license + source URL**: whisper.cpp (MIT), hand-curated polarity wordlist (original authorship), Sparkle (MIT), GRDB (MIT), TPCircularBuffer (MIT), swift-collections + swift-atomics (Apache 2.0). License text rendered on demand.
- `PersuasionStructureCard` renders `topic_estimate` (detected topic) from `SessionNoteRecord`.
- Session-status banner renders `overall_assessment`.
- `HistoryView` badges cross-provider sessions ("不同模型") for trend honesty.

### 10.3 Key Bindings — unchanged pattern; ViewModel observes the corrected streams.

---

## 11. DISTRIBUTION & PERMISSIONS

### 11.1 Sandbox Decision

`[DECISION]` **Ship UNSANDBOXED with Hardened Runtime.** Keeps MAS option open via clean entitlement structure.

### 11.2 Entitlements (hardened — library validation ON)

```xml
<key>com.apple.security.cs.allow-jit</key>              <true/>   <!-- REQUIRED by whisper.cpp GGML inference; justified inline -->
<key>com.apple.security.cs.disable-library-validation</key> <false/>  <!-- was true; whisper.cpp is now a STATICALLY-linked XCFramework, all dylibs signed -->
<key>com.apple.security.device.audio-input</key>        <true/>
<key>com.apple.security.network.client</key>            <true/>
<key>com.apple.security.files.user-selected.read-write</key> <true/>
```

`allow-jit` kept with an inline comment justifying GGML; verified at lock-in whether the Metal/CPU path actually needs it (drop if not). `disable-library-validation` is now **false** — the dual-integrity framing is no longer oversold.

### 11.3 Code Signing + Notarization + Sparkle (corrected)

- **whisper.cpp built as a statically-linked XCFramework** → no unsigned dylibs → `disable-library-validation=false`.
- **Sign leaf-first per-framework; `--deep` dropped** (deprecated/unreliable).
- Full chain validated on a **clean VM** before claiming it works: notarize → staple → `spctl --assess`.
- **Sparkle:** zip with **`ditto -c -k --keepParent`** (preserves xattrs/signatures). Integration test: actual Sparkle update from an old appcast entry to a new one on a clean VM, **with a model already downloaded**, before shipping auto-update. A test enforces the model download path never lands inside the `.app` bundle.

### 11.4 Model Download (hardened)

- `URLSessionConfiguration.backgroundDownloadConfiguration`. `allowsCellularAccess = false`.
- **Primary: HuggingFace LFS. Fallback mirror: ModelScope** (PRC-reachable). On primary failure, auto-fallback to mirror. **Plus a manual "import model .bin file" path** (paralleling the DLUT importer) so a user behind the GFW can supply the model out-of-band.
- Tier 3 downloads **two** artifacts: the larger GGML `.bin` **and** the matching CoreML `.mlmodelc` package, each with its own URL + SHA256 + resume logic.
- **SHA256 + model-format-version verified before marking usable**; on mismatch, refuse to load with "模型与当前 whisper.cpp 版本不匹配，请重新下载" (not a misleading "corrupt").
- **Cross-volume safety:** verify `temporaryDirectory` and destination are same-volume at runtime; on mismatch, fall back to an async copy on a background queue (never block the URLSession delegate queue with a 466 MB copy). Move wrapped in do/catch; hash-mismatch/IO errors surfaced to UI.
- Resumability via `cancel(byProducingResumeData:)`.

### 11.5 First-Launch Onboarding (corrected — honest, no instant-on fiction)

```
Step 1: Welcome + Mic Permission
  AVAudioApplication.requestRecordPermission()  // ASYNC variant
  → TCC prompt → granted → proceed

Step 2: ASR Engine  (the honest version)
  Probe isOnDeviceRecognitionAvailable(zh-CN).
  ◉ 推荐：Whisper Small (466 MB) — 最佳填充词识别 [Download]
     [progress; Record stays DISABLED until download completes]
  ○ 快速启动：Apple 语音 (无下载)
     — only selectable if on-device zh-CN is available;
       if not, shows [前往系统设置添加普通话听写…] deep-link
  "下载完成前无法开始录音（除非 Apple 离线普通话已启用）。"
  Record button is DISABLED until an engine is actually ready.

Step 3: LLM (honest)
  "连接 AI 以解锁深度语义分析。无 Key 时仅可用填充词计数、转录、用词建议。"
  Wire format: [OpenAI-compatible / Anthropic native]
  Provider / Base URL / Key / [Test]
  ☐ 我了解：开启 AI 分析后，转录文本将发送至 {provider}（{司法辖区}）处理。
  [Skip]

Step 4: Emotion Lexicon (optional) — DLUT/NTUSD user-import flow, unchanged.
```

**Mic lifecycle (hardened):** on every Record press, re-check `AVAudioApplication.shared.recordPermission == .granted` and re-request if revoked. Tap-failure handler stops the session and surfaces a visible error on mic loss (no silent silence).

---

## 12. RISKS & MITIGATIONS (updated)

| # | Risk | Severity | Mitigation |
|---|---|---|---|
| 1 | ASR filler-word accuracy/precision engine-dependent | Critical | Whisper default; **A/B now scores precision AND recall, per accent, with code-switched clips**; filler matching is token-stream + timestamp based (§7.4). |
| 2 | LLM nagging / hallucinated nudges | High | Throttle; batch; severity-gating (LOW/MED deferred to report); Coach/DND default ON first 3 sessions; dismiss suppresses rule for session; evidence must match transcript. |
| 3 | DLUT/NTUSD license | Critical | DLUT never bundled; **NTUSD claim retracted — hand-curated polarity wordlist bundled instead**; NTUSD is user-import only; commercial email pre-launch. |
| 4 | Whisper hallucination in silence | High | VAD-segmented one-shot (no overlap, no partials); macOS 14+; adaptive VAD with sensitivity slider. |
| 5 | RT-thread glitch | Critical | memcpy-only tap; off-cooperative-pool inference (custom SerialExecutor); XCTest + os_signpost budget asserting no cooperative worker held > tens of ms. |
| 6 | LLM cost runaway / long-session context overflow | High | Throttle (no zero-segment forced-fire); DeepSeek $0.036/hr; **long-session summarize-then-report compaction (§8.2)**; >2 hr reduces check frequency. |
| 7 | On-device zh-CN unavailable | High | Probe; disable Record; deep-link to Settings; never silent cloud fallback. |
| 8 | Prompt cache / Haiku threshold | Low | Verified 2048 (Haiku) / 1024 (Sonnet/Opus) minimums; verbatim prefix re-send; measure in CI. |
| 9 | Cross-provider score comparability | Medium | Pin model_id + schema_version; warn on switch; "不同模型" badge. |
| 10 | DeepSeek region unreachability | Low | Health check at save; "无法连接 DeepSeek" with alternatives. |
| 11 | DeepSeek strict-json reliability | Major | Three-tier repair/fallback; conformance tracked in CI; DeepSeek reserved for simpler realtime schema. |
| 12 | Audio device disconnect / interruption | Critical | device-change + media-services-reset + interruption observers; pause/reconnect into same session; tap-failure handler. |
| 13 | Intel CPU-only RTF too high | Critical | First-launch RTF benchmark; disable Whisper tier if RTF > 0.8 with visible notice. |
| 14 | Silent audio drops | Major | Observable `DroppedAudio` events; wall-clock stream sizing; `[gap]` markers. |
| 15 | Mid-session network loss | Major | Live `llmAvailable` with backoff + 60 s re-probe + UI indicator. |
| 16 | Whisper.cpp version/model format drift | Major | Pinned tag; format-version check on load; clear mismatch error. |

---

## 13. OPEN DECISIONS FOR THE USER

Unchanged in structure. Recommendations updated to reflect the integrated design:

- **13.1 Free vs Paid:** Recommend (A) Free + open-source, BYO-key.
- **13.2 Min macOS:** Recommend (A) macOS 14 (justified by AVAudioApplication + reach, NOT hallucination folklore; SpeechAnalyzer offered via `if #available(macOS 26)` after A/B).
- **13.3 Default ASR out-of-box:** Recommend the **honest** version — Apple bridge only if on-device zh-CN is already present; otherwise Record stays disabled until Whisper downloads. Instant-on is no longer promised.
- **13.4 Default LLM:** DeepSeek suggested for realtime; report tier defaults to a stronger model.
- **13.5 Bundled Whisper:** Small default; turbo-q5_0 opt-in.
- **13.6 DLUT commercial outreach:** Email before launch.
- **13.7 Report provider:** User-chosen with cross-provider badge.
- **13.8 (NEW) Polarity baseline:** Hand-curated wordlist (zero-risk) vs verify-then-bundle NTUSD. Recommend hand-curated.

---

## CHANGES FROM REVIEW

**Critical issues fixed (15):**
1. **ASR bridge reality** — on-device zh-CN probed; Record disabled if unavailable; deep-link to Settings; no instant-on fiction (§2.3, §11.5, §13.3).
2. **Whisper streaming model** — dropped overlapping-window partials entirely; VAD-segmented one-shot calls; honest latency table (§2.3, §2.4).
3. **Filler-word detection** — token-stream + timestamp matching; single-char particles dropped; `对` requires standalone token + silence; English fillers added; precision scored in A/B (§7.4, §6.2 Rule 1).
4. **Swift 6 cooperative-pool starvation** — TranscriptionEngine compute moved to a custom SerialExecutor over a DispatchQueue, off the cooperative pool; Instruments audit mandated (§4.1, §4.2).
5. **Report context overflow** — summarize-then-report compaction for long sessions; per-model budget (§8.2).
6. **Intel CPU-only RTF** — first-launch benchmark; Whisper disabled if RTF > 0.8 with notice (§2.3).
7. **Code-switching** — `-l zh` forcing dropped; English fillers + vague words; per-span language via NLTagger (§2.3, §7).
8. **Audio device-change/interruption** — observers + pause/reconnect into same session (§4.1).
9. **Minimum session length** — ≥60 s AND ≥150 chars; denominator guards (§8.1).
10. **NTUSD license risk** — MIT claim retracted; hand-curated polarity wordlist bundled instead; NTUSD demoted to user-import (§3.1).

**Major issues fixed (19):** Anthropic temperature claim corrected + tool_use default; DeepSeek JSON three-tier repair/fallback; AC overlay now token-stream adjacency-merge only; observable drops + wall-clock stream sizing + hard drain timeout + "no data lost" retracted; static XCFramework + `disable-library-validation=false` + leaf-first signing; self-contradiction `SessionClaimRing`; live `llmAvailable` with backoff/re-probe; published scoring weights + offline formula; Pause/resume state; pre-report transcript edit + Cancel/Regenerate; `unclear_reference` folded into vague_stance (no phantom rule); zero-segment forced-fire killed; CoreML encoder specified as download; crash-safe flush + resume prompt; `emotional_tone` report section; dialect filler variants + accent coverage; NLTagger `.sentence` segmentation; whisper.cpp tag pin + format-version check; topic_estimate/overall_assessment rendered + persisted.

**Minor issues fixed (14):** ditto zipping + Sparkle integration test; async mic permission + revocation handling + tap-failure handler; adaptive VAD + sensitivity slider + false-negative logging; Haiku 2048-token cache minimum; per-codepoint Levenshtein + punctuation strip + min-content-length for repetition; `[weak self]` + teardown finish/cancel + leak test; min-OS justification corrected (no hallucination folklore); cross-volume download move; dual pace units (chars/min + wpm); Gemini/Custom scope validated; severity-gated nudges + Coach/DND mode; offline honesty copy; API-key `redacted()` helper + unit test + Keychain accessibility class + consent flag + jurisdiction note; explicit adapter dropdown (no URL inference); ModelScope mirror + manual model import; full attribution in AboutTab; vague-word provenance note.

**Rejected critiques (2):** (a) "Forced-fire every 30 s" — kept the 30 s ceiling but added the `newFinalSegments > 0` guard rather than removing the ceiling entirely (long silences still benefit from a single re-check, but never on zero new content). (b) Adding a Gemini adapter — rejected as out of v1 scope; instead `Custom` is explicitly scoped to OpenAI-compatible with a validation error pointing users to a proxy.