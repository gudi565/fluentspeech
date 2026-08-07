//! End-to-end pipeline wiring (Tauri P2c): capture → whisper → analysis.
//!
//! Composes the three P2 crates into the one call the Tauri shell makes per
//! finalized segment:
//! 1. [`fluentspeech_audio::capture_samples`] — cpal→ring→rubato→16 kHz mono f32.
//! 2. [`fluentspeech_whisper::WhisperEngine::transcribe`] → text + RTF, then
//!    [`fluentspeech_whisper::rejoin_acronyms`] to undo Whisper's 、-split acronyms.
//! 3. [`fluentspeech_core::fillers::FillerMatcher::match_segment`] for discourse
//!    fillers + [`fluentspeech_core::vague_word::VagueWordEngine::find`] for
//!    vague→precise replacement suggestions.
//!
//! This mirrors the Swift `AudioPipeline → CWhisperBackend.decode →
//! LocalRuleEngine.evaluate` chain (ARCHITECTURE.md §2), minus the rolling Rule 1/2
//! state and the LLM tier — those layer on top in P3.
//!
//! The 对-with-silence filler rule is intentionally inert here: Whisper token
//! timestamps aren't plumbed through yet (the silence map is empty), so the safe
//! default holds — miss rather than false-positive. Mirrors the Swift contract
//! documented on [`fluentspeech_core::fillers::FillerMatcher::match_segment`].

use std::collections::HashMap;

use anyhow::{Context, Result};
use fluentspeech_audio::capture_samples;
use fluentspeech_core::fillers::{FillerHit, FillerMatcher, FillerSegment};
use fluentspeech_core::tokenizer::atoms_of;
use fluentspeech_core::vague_word::{VagueMatch, VagueWordEngine};
use fluentspeech_whisper::{rejoin_acronyms, WhisperEngine};

/// Output of analyzing one recorded segment. The text is post-`rejoin_acronyms`;
/// `filler_hits`/`vague_matches` are the raw matcher outputs; `rtf` is the whisper
/// real-time factor (processSec / audioSec).
#[derive(Debug, Clone)]
pub struct AnalysisResult {
    pub text: String,
    pub filler_hits: Vec<FillerHit>,
    pub vague_matches: Vec<VagueMatch>,
    pub rtf: f64,
}

/// End-to-end pipeline: a [`WhisperEngine`] (loaded once, reused per segment)
/// plus the stateless filler/vague analyzers. Mirrors the Swift ownership model
/// where `CWhisperBackend` lives for the app lifetime and `LocalRuleEngine`'s
/// matchers are cheap to hold.
pub struct Pipeline {
    whisper: WhisperEngine,
    filler_matcher: FillerMatcher,
    vague_engine: VagueWordEngine,
}

impl Pipeline {
    /// Load the whisper model from `model_path` (same `ggml-*.bin` the Swift app uses)
    /// and build the default filler/vague analyzers. The model parse (~2s) happens
    /// once here; [`Self::record_and_analyze`] reuses it per segment.
    pub fn new(model_path: &str) -> Result<Self> {
        let whisper = WhisperEngine::new(model_path)
            .with_context(|| format!("loading whisper model from {model_path}"))?;
        Ok(Self {
            whisper,
            filler_matcher: FillerMatcher::default(),
            vague_engine: VagueWordEngine::curated(),
        })
    }

    /// Record `seconds` from the default mic → transcribe → analyze.
    ///
    /// Returns the post-`rejoin_acronyms` text, the filler hits, the vague-word
    /// matches, and the transcription RTF. Real mic capture is NOT run in CI (this
    /// method is exercised end-to-end by hand via the `pipeline` bin); the pure
    /// presentation helper [`format_analysis_summary`] is what the unit test covers.
    #[allow(clippy::missing_errors_doc)]
    pub fn record_and_analyze(&mut self, seconds: f64) -> Result<AnalysisResult> {
        let samples = capture_samples(seconds).context("capturing audio")?;

        let transcription = self
            .whisper
            .transcribe(&samples)
            .context("transcribing captured samples")?;
        let text = rejoin_acronyms(&transcription.text);

        // Filler matching over the token stream. The trailing-silence map is empty
        // (no Whisper token timestamps plumbed through yet), so the 对 rule stays
        // inert — the documented safe default.
        let segment = FillerSegment::new(text.as_str(), 0, "session-1", "segment-1");
        let silence: HashMap<usize, i64> = HashMap::new();
        let fill = self.filler_matcher.match_segment(&segment, &silence);

        // Vague-word suggestions need the same atom stream the filler matcher sees.
        let atoms = atoms_of(&text);
        let vague_matches = self.vague_engine.find(&atoms);

        Ok(AnalysisResult {
            text,
            filler_hits: fill.hits,
            vague_matches,
            rtf: transcription.rtf,
        })
    }
}

/// Render an [`AnalysisResult`] as a human-readable multi-line summary. Pure:
/// no I/O, so it is unit-tested without a microphone or whisper model.
///
/// Format:
/// ```text
/// 文本: <text>
/// 填充词: <N> 个 (然后×3, 就是×1)   # word breakdown sorted by count desc then word asc
/// 模糊词: <M> 个 (厉害 → 强大/高效, 普通 → 常规/传统)
/// RTF: 2.20
/// ```
pub fn format_analysis_summary(result: &AnalysisResult) -> String {
    use std::fmt::Write as _;
    let mut out = String::new();

    let _ = writeln!(out, "文本: {}", result.text);

    // Filler breakdown: collapse hits to per-word counts for a compact report.
    let mut per_word: HashMap<&str, usize> = HashMap::new();
    for h in &result.filler_hits {
        *per_word.entry(h.word.as_str()).or_insert(0) += 1;
    }
    if result.filler_hits.is_empty() {
        let _ = writeln!(out, "填充词: 0 个");
    } else {
        let mut entries: Vec<(&str, usize)> = per_word.into_iter().collect();
        // Highest count first, then lexicographic word for deterministic output.
        entries.sort_by(|a, b| b.1.cmp(&a.1).then_with(|| a.0.cmp(b.0)));
        let parts: Vec<String> = entries.iter().map(|(w, c)| format!("{w}×{c}")).collect();
        let _ = writeln!(
            out,
            "填充词: {} 个 ({})",
            result.filler_hits.len(),
            parts.join(", ")
        );
    }

    // Vague-word breakdown: each match shown as 原词 → 建议1/建议2.
    if result.vague_matches.is_empty() {
        let _ = writeln!(out, "模糊词: 0 个");
    } else {
        let parts: Vec<String> = result
            .vague_matches
            .iter()
            .map(|m| format!("{} → {}", m.text, m.suggestions.join("/")))
            .collect();
        let _ = writeln!(
            out,
            "模糊词: {} 个 ({})",
            result.vague_matches.len(),
            parts.join(", ")
        );
    }

    let _ = writeln!(out, "RTF: {:.2}", result.rtf);

    out
}

#[cfg(test)]
mod tests {
    use super::*;
    use fluentspeech_core::fillers::FillerKind;

    fn hit(word: &str, kind: FillerKind) -> FillerHit {
        FillerHit {
            session_id: "session-1".into(),
            segment_id: "segment-1".into(),
            word: word.into(),
            kind,
            timestamp_ms: 0,
        }
    }

    #[test]
    fn summary_renders_filler_and_vague_breakdowns() {
        let result = AnalysisResult {
            text: "然后这个产品很好用。".into(),
            filler_hits: vec![
                hit("然后", FillerKind::Discourse),
                hit("就是", FillerKind::Discourse),
                hit("然后", FillerKind::Discourse),
            ],
            vague_matches: vec![VagueMatch::new(
                "好",
                6,
                7,
                vec!["出色".into(), "优异".into()],
            )],
            rtf: 2.2,
        };

        let summary = format_analysis_summary(&result);
        // Text line.
        assert!(
            summary.contains("文本: 然后这个产品很好用。"),
            "missing text line: {summary}"
        );
        // Filler total + per-word breakdown (3 total: 然后×2, 就是×1).
        assert!(
            summary.contains("填充词: 3 个"),
            "missing filler count: {summary}"
        );
        assert!(summary.contains("然后×2"), "missing 然后×2: {summary}");
        assert!(summary.contains("就是×1"), "missing 就是×1: {summary}");
        // Vague match with suggestion list.
        assert!(
            summary.contains("模糊词: 1 个"),
            "missing vague count: {summary}"
        );
        assert!(
            summary.contains("好 → 出色/优异"),
            "missing vague suggestion: {summary}"
        );
        // RTF rendered to 2 decimal places.
        assert!(summary.contains("RTF: 2.20"), "missing RTF: {summary}");
    }

    #[test]
    fn summary_handles_empty_hits_and_matches() {
        let result = AnalysisResult {
            text: "今天天气不错。".into(),
            filler_hits: Vec::new(),
            vague_matches: Vec::new(),
            rtf: 0.5,
        };

        let summary = format_analysis_summary(&result);
        assert!(summary.contains("填充词: 0 个"), "{summary}");
        assert!(summary.contains("模糊词: 0 个"), "{summary}");
        assert!(summary.contains("RTF: 0.50"), "{summary}");
        // No parenthetical breakdown when empty.
        assert!(
            !summary.contains("×"),
            "no × breakdown expected when empty: {summary}"
        );
    }
}
