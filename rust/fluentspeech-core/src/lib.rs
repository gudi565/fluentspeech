//! FluentSpeech core (Rust port). See `rust/README.md`.
//!
//! Pure-logic Swift→Rust port modules (zero Apple dependencies):
//! - `scoring` — published scoring weights (ARCHITECTURE.md §8.4)
//! - `tokenizer` — shared `Token` / `Tokenizer` / `CharTokenizer` / `AdjacencyMerger<Payload>`
//!   (host of the types reused by `fillers`, `vague_word`, and other analyzers)
//! - `fillers` — discourse-filler / 对-with-silence matching + rolling 60s tracker
//! - `vague_word` — curated vague→precise map, matched over the token stream
//! - `repetition` — repeated-word / n-gram detection

pub mod scoring;
pub mod tokenizer;
pub mod fillers;
pub mod repetition;
pub mod vague_word;
