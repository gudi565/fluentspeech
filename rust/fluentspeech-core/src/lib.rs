//! FluentSpeech core (Rust port). See `rust/README.md`.
//!
//! Pure-logic Swift→Rust port modules (zero Apple dependencies):
//! - `scoring` — published scoring weights (ARCHITECTURE.md §8.4)
//! - `tokenizer` — shared `Token` / `Tokenizer` / `CharTokenizer` / `JiebaTokenizer` /
//!   `AdjacencyMerger<Payload>` (host of the types reused by `fillers`, `vague_word`, and other
//!   analyzers)
//! - `fillers` — discourse-filler / 对-with-silence matching + rolling 60s tracker
//! - `vague_word` — curated vague→precise map, matched over the token stream
//! - `db` — SQLite persistence port: `SCHEMA` (byte-faithful to
//!   `AppDatabase.migrationSQL`), record structs, a sync `Database` trait, and a concrete
//!   `rusqlite`-backed `RusqliteDatabase` (bundled SQLite).
//! - `repetition` — repeated-word / n-gram detection
//! - `local_rules` — the two LOCAL rules (filler-burst + repetition) composed over `fillers` /
//!   `vague_word` / `repetition`, plus the P0 sentence splitter (jieba-rs is the word tokenizer)
//! - `report` — the deep `Report` types, offline report builder, published-weight `recompute_total`,
//!   `MarkdownExporter`, and the report JSON `SCHEMA` (LLM `generate` is still a TODO stub)
//! - `llm` (native only) — provider config + OpenAI/Anthropic structured-output adapters + async
//!   3-tier caller (serde_json bodies; reqwest+rustls transport; tokio runtime). Gated off wasm:
//!   the browser does HTTP in JS (fetch), never from WASM.
//! - `wasm` (feature `wasm`, wasm32 only) — wasm-bindgen wrappers so `web/index.html` calls the
//!   SAME Rust analysis (`analyze_fillers` / `analyze_vague` / `score_offline`) instead of the
//!   hand-ported JS rewrite.

// Scoped clippy allows for DELIBERATE Swift-mirror patterns, so the strict CI gate (`-D warnings`)
// stays honest about everything else:
// - too_many_arguments: LocalStats (8 stat fields) + RepetitionDetector::evaluate mirror the Swift
//   init/param surface 1:1; a builder would obscure the correspondence.
// - needless_range_loop: the Simhash bit-walk reads clearer as an index loop against the Swift source.
#![allow(clippy::too_many_arguments, clippy::needless_range_loop)]

pub mod db;
pub mod fillers;
#[cfg(not(target_arch = "wasm32"))]
pub mod llm;
pub mod local_rules;
pub mod repetition;
pub mod report;
pub mod scoring;
pub mod tokenizer;
pub mod vague_word;
#[cfg(feature = "wasm")]
pub mod wasm;
