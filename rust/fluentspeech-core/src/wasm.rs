//! WASM bindings so the Web app (`web/index.html`) calls the SAME Rust analysis as the native
//! apps — one logic base, three platforms (macOS Swift / Tauri native / Web WASM) — instead of
//! the current hand-ported JS rewrite.
//!
//! This module is gated behind the `wasm` feature so the default native build carries no
//! `wasm-bindgen` dependency. On top of that, several native-only deps (jieba-rs, rusqlite,
//! reqwest, tokio) are target-gated in `Cargo.toml` via `cfg(not(target_arch = "wasm32"))` and
//! the corresponding modules (`llm`, the `RusqliteDatabase` impl) are cfg-gated in `lib.rs` /
//! `db.rs`. The wasm build therefore needs NO C toolchain: it compiles with stock rustc +
//! `wasm-bindgen` only.
//!
//! Build for the browser (one-time: `rustup target add wasm32-unknown-unknown`):
//!
//! ```sh
//! # 1. Compile the crate to a wasm32 rlib (verified on this machine):
//! cargo build --release -p fluentspeech-core --features wasm --target wasm32-unknown-unknown
//! # 2. Generate the final .wasm + JS glue (one-time: `cargo install wasm-bindgen-cli`):
//! wasm-bindgen --target web --out-dir ../../web/wasm \
//!   target/wasm32-unknown-unknown/release/fluentspeech_core.wasm
//! ```
//!
//! Then in `web/index.html`:
//! ```js
//! import init, { analyze_fillers, analyze_vague, score_offline } from './wasm/fluentspeech_core.js';
//! await init();
//! const { hits } = JSON.parse(analyze_fillers(transcriptText));
//! ```
//!
//! Tokenizer parity: on wasm32 the analyzers use the pure-Rust `CharTokenizer` (jieba-rs pulls
//! zstd-sys → real C, which needs a wasm-capable clang absent from this build machine). The
//! `AdjacencyMerger` reassembles multi-char lexicon entries from char atoms AND registers each
//! entry as a single literal token, so filler / vague-word DETECTION is equivalent to native;
//! only standalone word-token granularity (jieba "东西" vs char "东"+"西") differs.
//!
//! All functions return a JSON string inside a [`JsValue`] (`JsValue::from_str`), so the JS side
//! does `JSON.parse(...)` — no `serde-wasm-bindgen` dependency needed.

use wasm_bindgen::prelude::*;

use crate::fillers::{FillerMatcher, FillerSegment};
use crate::scoring::{LocalStats, Scoring};
use crate::tokenizer::{DefaultTokenizer, Tokenizer};
use crate::vague_word::VagueWordEngine;

/// Serialize `value` and wrap the JSON string in a [`JsValue`]. All payload types here are
/// hand-built `serde_json::Value`s, which cannot fail to serialize, so the `expect` is
/// unreachable in practice.
fn json_jsvalue(value: &serde_json::Value) -> JsValue {
    JsValue::from_str(&serde_json::to_string(value).expect("serde_json::Value always serializes"))
}

/// Analyze filler words in `text` with the production [`FillerMatcher`] (default Mandarin set,
/// default target tokenizer, adjacency-merge trie).
///
/// There are no Whisper timestamps in the browser path, so the trailing-silence map is empty and
/// the 对-with-silence rule never fires (same "safer to miss than to false-positive" contract as
/// the native analyzer).
///
/// Returns JSON: `{ "tokens": [{ "text", "start_offset", "end_offset", "kind", "filler_word" }],
/// "hits": [{ "word", "kind", "timestamp_ms" }] }` where `kind` ∈ `"word" | "filler" |
/// "particle"` (tokens) and `"discourse" | "dui" | "english"` (hits).
#[wasm_bindgen]
pub fn analyze_fillers(text: &str) -> JsValue {
    let matcher = FillerMatcher::default();
    let segment = FillerSegment::new(text, 0, "web", "web");
    let result = matcher.match_segment(&segment, &Default::default());

    let tokens: Vec<serde_json::Value> = result
        .tokens
        .iter()
        .map(|t| {
            serde_json::json!({
                "text": t.text,
                "start_offset": t.start_offset,
                "end_offset": t.end_offset,
                "kind": match t.kind {
                    crate::fillers::TokenKind::Word => "word",
                    crate::fillers::TokenKind::Filler => "filler",
                    crate::fillers::TokenKind::Particle => "particle",
                },
                "filler_word": t.filler_word,
            })
        })
        .collect();
    let hits: Vec<serde_json::Value> = result
        .hits
        .iter()
        .map(|h| {
            serde_json::json!({
                "word": h.word,
                "kind": match h.kind {
                    crate::fillers::FillerKind::Discourse => "discourse",
                    crate::fillers::FillerKind::Dui => "dui",
                    crate::fillers::FillerKind::English => "english",
                },
                "timestamp_ms": h.timestamp_ms,
            })
        })
        .collect();

    json_jsvalue(&serde_json::json!({ "tokens": tokens, "hits": hits }))
}

/// Detect vague words in `text` with the production curated [`VagueWordEngine`] and return the
/// precise-alternative suggestions.
///
/// Returns JSON: `[{ "text", "start_offset", "end_offset", "suggestions": [..] }]`.
#[wasm_bindgen]
pub fn analyze_vague(text: &str) -> JsValue {
    let engine = VagueWordEngine::curated();
    let atoms = DefaultTokenizer::default().atoms(text);
    let matches: Vec<serde_json::Value> = engine
        .find(&atoms)
        .iter()
        .map(|m| {
            serde_json::json!({
                "text": m.text,
                "start_offset": m.start_offset,
                "end_offset": m.end_offset,
                "suggestions": m.suggestions,
            })
        })
        .collect();
    json_jsvalue(&serde_json::Value::Array(matches))
}

/// Offline 5-dimension score via the published-weight [`Scoring`] formula — the SAME math as the
/// native offline path. `word_count` is the caller's token count (pass the length of the token
/// array from [`analyze_fillers`] so JS/Rust agree); repetition count, sentence-length stddev, and
/// emotion mean are 0 in the browser MVP (structure stays at 1.0, matching the current JS).
///
/// Returns JSON: `{ "clarity", "precision", "structure", "engagement", "pace", "total",
/// "penalties": { "filler", "repetition", "vague", "pace", "variance" } }`
/// (subscores 0–1, `total` 0–100).
#[wasm_bindgen]
pub fn score_offline(
    duration_sec: f64,
    char_count: usize,
    word_count: usize,
    filler_count: usize,
    vague_count: usize,
) -> JsValue {
    let stats = LocalStats::new(
        duration_sec,
        char_count,
        word_count,
        filler_count,
        0, // repetition_count: no browser repetition detector yet
        vague_count,
        0.0, // sentence_length_std: browser MVP → structure = 1.0 (JS parity)
        0.0, // emotion_intensity_mean: no lexicon in the browser MVP
    );
    let s = Scoring::offline_scores(&stats);
    json_jsvalue(&serde_json::json!({
        "clarity": s.clarity,
        "precision": s.precision,
        "structure": s.structure,
        "engagement": s.engagement,
        "pace": s.pace,
        "total": s.total,
        "penalties": {
            "filler": s.penalties.filler,
            "repetition": s.penalties.repetition,
            "vague": s.penalties.vague,
            "pace": s.penalties.pace,
            "variance": s.penalties.variance,
        },
    }))
}
