//! Port of `FluentSpeechCore/Analysis/LocalRules.swift` (ARCHITECTURE.md §6.2).
//!
//! The two LOCAL rules run on EVERY finalized segment. Rule 1 (filler burst) uses a rolling 60s
//! window over the already-ported [`FillerTracker`]; Rule 2 (repetition) runs the already-ported
//! [`RepetitionDetector`] over linguistic sentences. The 9 LLM rules live elsewhere (LLM module).
//!
//! This module COMPOSES the existing ports ([`crate::fillers`], [`crate::vague_word`],
//! [`crate::repetition`], [`crate::tokenizer`]) — it adds no new matching math, only the
//! orchestration that mirrors Swift `LocalRuleEngine.evaluate`.
//!
//! P0 tokenizer note: Rust has no `NLTokenizer`. [`LinguisticSentences`] is a simple punctuation
//! splitter; the P1 upgrade is `jieba-rs` sentence splitting (see the comment on [`LinguisticSentences`]).

use std::cmp::Ordering;
use std::collections::HashMap;

use crate::fillers::{AnalyzedToken, FillerHit, FillerMatcher, FillerSegment, FillerTracker};
use crate::repetition::{
    RepetitionDetector, RuleKind, RuleTrigger, SentenceRing, Severity, Simhash64,
};
use crate::tokenizer::{atoms_of, Token};
use crate::vague_word::{VagueMatch, VagueWordEngine};

// ─────────────────────────── Sentence splitter (P0) ───────────────────────────

/// P0 linguistic-sentence splitter — the `NLTokenizer(.sentence)` substitute for the pure-Rust
/// port. Splits on Chinese + ASCII sentence/clause terminators (`。！？；!?\\\n`) and drops empty /
/// whitespace-only fragments.
///
/// **P1 upgrade:** swap this for `jieba-rs` sentence segmentation (the production boundary that
/// matches `NLTokenizer(.sentence)`). The repetition detector consumes whatever sentence spans this
/// produces, so the upgrade is a drop-in: re-implement [`LinguisticSentences::all`] and the rest of
/// the pipeline is unchanged.
pub struct LinguisticSentences;

impl LinguisticSentences {
    /// All non-empty linguistic sentences in `text`, in order. (Swift: `LinguisticSentences.all(in:)`.)
    pub fn all(text: &str) -> Vec<String> {
        let mut out: Vec<String> = Vec::new();
        let mut cur = String::new();
        for c in text.chars() {
            if is_sentence_terminator(c) {
                let trimmed = cur.trim();
                if !trimmed.is_empty() {
                    out.push(trimmed.to_string());
                }
                cur.clear();
            } else {
                cur.push(c);
            }
        }
        let trimmed = cur.trim();
        if !trimmed.is_empty() {
            out.push(trimmed.to_string());
        }
        out
    }

    /// The first linguistic sentence, if any. (Swift: `LinguisticSentences.first(in:)`.)
    pub fn first(text: &str) -> Option<String> {
        Self::all(text).into_iter().next()
    }
}

#[inline]
fn is_sentence_terminator(c: char) -> bool {
    matches!(c, '。' | '！' | '？' | '；' | '!' | '?' | '\n')
}

// ─────────────────────────── Content-token gate (Swift: ContentTokens.extract) ───────────────────────────

/// Strip fillers / particles / standalone 对 from an atom list to get "content tokens" for the
/// repetition gate. Port of Swift `ContentTokens.extract(_:fillerSet:)`. Mirrors the Swift filter
/// exactly: an atom is content iff it is NOT a discourse filler, NOT a particle, and NOT "对".
///
/// NOTE: under the P0 [`crate::tokenizer::CharTokenizer`] each CJK char is its own atom, so a
/// multi-char filler entry (e.g. 这个) appears here as separate 这/个 atoms and is therefore NOT
/// stripped. This only means the gate is slightly more permissive at P0; the upgrade path is the
/// P1 `jieba-rs` tokenizer, which emits 这个 as a single atom (then this filter strips it, exactly
/// like Swift `NLTokenizer`).
fn extract_content_tokens(atoms: &[Token], matcher: &FillerMatcher) -> Vec<String> {
    atoms
        .iter()
        .map(|t| t.text.clone())
        .filter(|tok| {
            !matcher.set.discourse_fillers.contains(tok)
                && !matcher.set.particles.contains(tok)
                && tok != "对"
        })
        .collect()
}

// ─────────────────────────── Word replacement (Swift: WordReplacement) ───────────────────────────

/// A vague-word replacement suggestion tied to the segment where it was found. Minimal Rust mirror
/// of Swift `WordReplacement` (Swift `UUID` → `Option<String>` segment id; the persistent `id` lives
/// at the DB boundary in [`crate::db::WordReplacementRecord`]).
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct WordReplacement {
    pub original: String,
    pub suggestions: Vec<String>,
    pub segment_id: Option<String>,
    pub timestamp_ms: i64,
}

// ─────────────────────────── Result (Swift: LocalRuleResult) ───────────────────────────

/// Output of evaluating one finalized segment. Mirrors Swift `LocalRuleResult`.
#[derive(Debug, Clone)]
pub struct LocalRuleResult {
    pub analyzed_tokens: Vec<AnalyzedToken>,
    pub filler_hits: Vec<FillerHit>,
    pub replacements: Vec<WordReplacement>,
    pub triggers: Vec<RuleTrigger>,
    pub vague_matches: Vec<VagueMatch>,
}

// ─────────────────────────── Engine (Swift: LocalRuleEngine) ───────────────────────────

/// The two LOCAL rules, composed over the already-ported matcher / tracker / detector. Mirrors
/// Swift `LocalRuleEngine`. Stateful: [`Self::evaluate`] advances [`FillerTracker`] (Rule 1 rolling
/// 60s window) and [`SentenceRing`] (Rule 2 recall window) across segments.
pub struct LocalRuleEngine {
    pub filler_tracker: FillerTracker,
    pub sentence_ring: SentenceRing,
    pub repetition: RepetitionDetector,
    pub filler_matcher: FillerMatcher,
    /// Total-fillers-per-minute threshold for Rule 1 (Swift default 15).
    pub filler_burst_total: f64,
    /// Per-word-fillers-per-minute threshold for Rule 1 (Swift default 5).
    pub filler_burst_per_word: f64,
}

impl Default for LocalRuleEngine {
    fn default() -> Self {
        Self::new(
            15.0,
            5.0,
            RepetitionDetector::default(),
            FillerMatcher::default(),
            50,
        )
    }
}

impl LocalRuleEngine {
    /// Mirrors Swift `LocalRuleEngine.init(fillerBurstTotal:fillerBurstPerWord:repetition:fillerMatcher:sentenceRingCapacity:)`.
    pub fn new(
        filler_burst_total: f64,
        filler_burst_per_word: f64,
        repetition: RepetitionDetector,
        filler_matcher: FillerMatcher,
        sentence_ring_capacity: usize,
    ) -> Self {
        Self {
            filler_tracker: FillerTracker::new(),
            sentence_ring: SentenceRing::with_capacity(sentence_ring_capacity),
            repetition,
            filler_matcher,
            filler_burst_total,
            filler_burst_per_word,
        }
    }

    /// Run on a finalized segment. Returns filler hits (always), vague-word replacement
    /// suggestions, and any local-rule triggers. Also advances internal tracker/ring state.
    /// Mirrors Swift `LocalRuleEngine.evaluate(segment:vagueEngine:trailingSilenceMsByOffset:)`.
    pub fn evaluate(
        &mut self,
        segment: &FillerSegment,
        vague_engine: &VagueWordEngine,
        trailing_silence_ms_by_offset: &HashMap<usize, i64>,
    ) -> LocalRuleResult {
        let atoms = atoms_of(&segment.effective_text);
        let fill = self
            .filler_matcher
            .match_segment(segment, trailing_silence_ms_by_offset);

        // vague-word suggestions → WordReplacement list (Swift: vagueEngine.find(in:) → map)
        let vague_matches = vague_engine.find(&atoms);
        let replacements: Vec<WordReplacement> = vague_matches
            .iter()
            .map(|m| WordReplacement {
                original: m.text.clone(),
                suggestions: m.suggestions.clone(),
                segment_id: Some(segment.segment_id.clone()),
                timestamp_ms: segment.end_ms,
            })
            .collect();

        let mut triggers: Vec<RuleTrigger> = Vec::new();

        // Rule 1: filler burst (rolling 60s window). Swift: record every hit, snapshot, threshold.
        for h in &fill.hits {
            self.filler_tracker.record(h.word.clone(), h.timestamp_ms);
        }
        let snap = self.filler_tracker.snapshot(segment.end_ms);
        if snap.total_per_min > self.filler_burst_total
            || snap
                .per_word_per_min
                .values()
                .any(|&v| v > self.filler_burst_per_word)
        {
            // worst per-word rate (Swift: perWordPerMin.max { $0.value < $1.value })
            let worst = snap
                .per_word_per_min
                .iter()
                .max_by(|a, b| a.1.partial_cmp(b.1).unwrap_or(Ordering::Equal))
                .map(|(k, &v)| (k.clone(), v));
            let message = format!("填充词频率偏高（约 {}/分钟）", snap.total_per_min as i64);
            let evidence = worst
                .map(|(k, v)| format!("{k} 约{}/分钟", v as i64))
                .unwrap_or_default();
            triggers.push(RuleTrigger::new(
                segment.session_id.clone(),
                Some(segment.segment_id.clone()),
                RuleKind::FillerBurst,
                Severity::High,
                message,
                evidence,
                segment.end_ms,
            ));
        }

        // Rule 2: repetition — over linguistic sentences, content-token-gated.
        for sentence in LinguisticSentences::all(&segment.effective_text) {
            let sent_atoms = atoms_of(&sentence);
            let sent_content = extract_content_tokens(&sent_atoms, &self.filler_matcher);
            // Swift: hash content tokens, else fall back to raw atom texts when content is empty.
            let hash_tokens: Vec<String> = if sent_content.is_empty() {
                sent_atoms.iter().map(|t| t.text.clone()).collect()
            } else {
                sent_content.clone()
            };
            let hash = Simhash64::hash(&hash_tokens);
            if let Some(t) = self.repetition.evaluate(
                &sentence,
                &sent_content,
                hash,
                &self.sentence_ring,
                &segment.session_id,
                &segment.segment_id,
                segment.end_ms,
            ) {
                triggers.push(t);
            }
            self.sentence_ring
                .push(hash, segment.segment_id.clone(), sentence);
        }

        LocalRuleResult {
            analyzed_tokens: fill.tokens,
            filler_hits: fill.hits,
            replacements,
            triggers,
            vague_matches,
        }
    }
}

// ─────────────────────────── tests ───────────────────────────

#[cfg(test)]
mod tests {
    use super::*;
    use crate::vague_word::VagueWordEngine;

    fn seg(text: &str, end_ms: i64) -> FillerSegment {
        FillerSegment::new(text, end_ms, "session-1", "segment-1")
    }

    /// Mirror of the LocalRules behavior: a segment containing a repeated sentence yields a
    /// repetition trigger. The first sentence seeds the ring; the identical second sentence recalls
    /// it (Simhash hamming 0) and confirms (Levenshtein similarity 1.0 ≥ 0.85).
    #[test]
    fn repeated_sentence_yields_repetition_trigger() {
        let mut engine = LocalRuleEngine::default();
        let vague = VagueWordEngine::curated();
        // Two identical linguistic sentences in one segment.
        let text = "我觉得这个产品真的很好用，值得购买。我觉得这个产品真的很好用，值得购买。";
        let result = engine.evaluate(&seg(text, 60_000), &vague, &HashMap::new());
        let rep = result
            .triggers
            .iter()
            .find(|t| t.rule_kind == RuleKind::Repetition);
        assert!(
            rep.is_some(),
            "expected a repetition trigger; got {:?}",
            result.triggers
        );
    }

    /// High filler density (≥16 然后within the 60s window → 16/min > 15 default) yields a
    /// filler-burst trigger (Rule 1, severity high).
    #[test]
    fn high_filler_density_yields_filler_burst_trigger() {
        let mut engine = LocalRuleEngine::default();
        let vague = VagueWordEngine::curated();
        // 16 然后in a row → adjacency-merge reassembles each 然+后 → 16 hits at end_ms.
        let text = format!("{}。", "然后".repeat(16));
        let result = engine.evaluate(&seg(&text, 60_000), &vague, &HashMap::new());
        let burst = result
            .triggers
            .iter()
            .find(|t| t.rule_kind == RuleKind::FillerBurst);
        assert!(
            burst.is_some(),
            "expected a fillerBurst trigger; got {:?}",
            result.triggers
        );
        assert_eq!(burst.unwrap().severity, Severity::High);
        // The 16 hits were all recorded against the filler tracker.
        assert!(!result.filler_hits.is_empty());
    }

    /// A clean segment (no fillers, no repeated sentence) yields NO triggers — but vague-word
    /// replacements may still be empty here too.
    #[test]
    fn clean_segment_yields_no_triggers() {
        let mut engine = LocalRuleEngine::default();
        let vague = VagueWordEngine::curated();
        // No filler words, no vague words, single sentence → no burst, no repetition.
        let text = "我们今天讨论产品路线图。";
        let result = engine.evaluate(&seg(text, 60_000), &vague, &HashMap::new());
        assert!(
            result.triggers.is_empty(),
            "expected no triggers for a clean segment; got {:?}",
            result.triggers
        );
        assert!(result.filler_hits.is_empty());
    }

    /// Vague words in the segment surface as replacement suggestions even when no rule fires.
    #[test]
    fn vague_words_surface_as_replacements() {
        let mut engine = LocalRuleEngine::default();
        let vague = VagueWordEngine::curated();
        // 厉害 is a curated vague word → replacement suggestion; no filler/repetition trigger.
        let text = "这个设计很厉害。";
        let result = engine.evaluate(&seg(text, 60_000), &vague, &HashMap::new());
        assert!(result.replacements.iter().any(|r| r.original == "厉害"));
        assert!(result.triggers.is_empty());
    }

    /// Sentence splitter sanity: terminators split, empties dropped, trailing fragment kept.
    #[test]
    fn sentence_splitter_basic() {
        let s = LinguisticSentences::all("第一句。第二句！第三句？");
        assert_eq!(s, vec!["第一句", "第二句", "第三句"]);
        // Trailing fragment without a terminator is kept.
        let s2 = LinguisticSentences::all("只有一句");
        assert_eq!(s2, vec!["只有一句"]);
        // Empty / whitespace fragments are dropped.
        let s3 = LinguisticSentences::all("。  ！？");
        assert!(s3.is_empty());
        assert_eq!(
            LinguisticSentences::first("甲。乙。"),
            Some("甲".to_string())
        );
    }
}
