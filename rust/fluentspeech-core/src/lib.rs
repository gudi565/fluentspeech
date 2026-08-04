//! FluentSpeech core (Rust port). See `rust/README.md`.
//!
//! Pure-logic Swift→Rust port modules (zero Apple dependencies):
//! - `scoring` — published scoring weights (ARCHITECTURE.md §8.4)
//! - `tokenizer` — shared `Token` / `Tokenizer` / `CharTokenizer` / `AdjacencyMerger<Payload>`
//!   (host of the types reused by `fillers`, `vague_word`, and other analyzers)
//! - `fillers` — discourse-filler / 对-with-silence matching + rolling 60s tracker
//! - `vague_word` — curated vague→precise map, matched over the token stream
//! - `db` — SQLite persistence port: `SCHEMA` (byte-faithful to
//!   `AppDatabase.migrationSQL`), record structs, and a sync `Database` trait.
//!   The `rusqlite` impl is gated as `TODO(rusqlite)` until crates.io is reachable.
//! - `repetition` — repeated-word / n-gram detection
//! - `llm` — provider config + OpenAI/Anthropic structured-output adapters + 3-tier caller
//!   (std-only; serde_json/reqwest hot-swap in once crates.io is reachable)

pub mod scoring;
pub mod tokenizer;
pub mod fillers;
pub mod repetition;
pub mod vague_word;
pub mod db;
pub mod llm;
