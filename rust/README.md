# FluentSpeech — Rust core (Tauri/Windows port thesis)

This is the **P1 thesis** for the cross-platform port (see `Distribution/` cross-platform strategy):
prove the Swift `FluentSpeechCore` pure logic ports 1:1 to Rust, gated by ported unit tests.
If this scales cleanly, the ~3,000-LOC core is on track for the Tauri v2 Windows+macOS app.

**Status:** `Scoring` module ported + **`cargo test` green (4/4)** — the smallest, zero-Apple-dependency,
well-tested module. This proves the Swift→Rust port is mechanical: structs/impl/tests map directly,
identical formulas + expected values (e.g. `precision == 0.5`). The ~3,000-LOC core is on track.
Everything that depends on Apple frameworks (`NLTokenizer`, `AVAudioEngine`, `Security`) is deferred
to later phases and replaced with Rust crates (`jieba-rs`, `cpal`, `keyring`).

```bash
cargo test        # → 4 passed; 0 failed  (the correctness gate)
```

> Rust toolchain install slow on a throttled link? Use the China mirror — it's instant here:
> `RUSTUP_DIST_SERVER=https://rsproxy.cn RUSTUP_UPDATE_ROOT=https://rsproxy.cn/rustup rustup toolchain install stable --profile minimal`

## Port map (Swift → Rust)

| Swift module | Rust | Status | Replacement for Apple deps |
|---|---|---|---|
| `Analysis/Scoring.swift` | `scoring.rs` | ✅ ported + tests green | (none — pure math) |
| `Analysis/{Fillers,VagueWord,Repetition,Claims,...}` | — | P1 | `jieba-rs` for `NLTokenizer` |
| `Transcription/…CWhisperBackend` | — | P2 | `whisper-rs` (same 9 C functions, 1:1) |
| `Audio/AudioCapture` | — | P2 | `cpal` + `rtrb` + `rubato` |
| `LLM/*Adapter` | — | P1 | `reqwest` + `serde_json` |
| `Persistence/AppDatabase` | — | P1 | `rusqlite` (same sqlite3) |
| `LLM/KeychainStore` | — | P1 | `keyring` crate |

The `sentence_length_stddev` here takes `&[usize]` (tokenizer-agnostic) so the scoring math is
testable before `jieba-rs` is wired — the sentence-splitting boundary is the P1 port job.
