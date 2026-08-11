//! Port of `FluentSpeechCore/Analysis/Fillers.swift`.
//!
//! ARCHITECTURE.md §7.4 — the most important correctness fix in the whole design: single-char
//! substring matching of 对/啊/嘛/呢/吧 is catastrophic (matches 电话/对话/对于/话题). The filler set
//! contains ONLY multi-char discourse fillers, matched over the token stream via the adjacency-merge
//! trie. Single-char particles are tracked separately as informational "particle frequency" and never
//! trigger Rule 1.
//!
//! `对` is counted ONLY when a standalone token is followed by >=300ms silence (Whisper timestamps).
//! When the silence map is absent the 对 rule never fires — safer to miss than to false-positive.

use std::collections::{HashMap, HashSet};

use crate::tokenizer::{AdjacencyMerger, DefaultTokenizer, Tokenizer};

// ---- Filler set (Swift: `FillerSet`) ----

#[derive(Debug, Clone)]
pub struct FillerSet {
    /// zh multi-char + en, matched via the adjacency-merge trie.
    pub discourse_fillers: HashSet<String>,
    /// 啊/嘛/呢/吧/呃/嗯 — informational only; never triggers Rule 1.
    pub particles: HashSet<String>,
}

impl FillerSet {
    pub fn new<I, J>(discourse_fillers: I, particles: J) -> Self
    where
        I: IntoIterator<Item = String>,
        J: IntoIterator<Item = String>,
    {
        Self {
            discourse_fillers: discourse_fillers.into_iter().collect(),
            particles: particles.into_iter().collect(),
        }
    }

    /// Mandarin discourse fillers (multi-char zh + code-switching en) + 啊/嘛/呢/吧/呃/嗯 particles.
    /// (Swift: `FillerSet.default`.)
    pub fn default_mandarin() -> Self {
        let discourse = [
            // Mandarin discourse fillers
            "然后",
            "就是",
            "那个",
            "这个",
            "对吧",
            "其实",
            "基本上",
            "反正",
            "就是说",
            "然后呢",
            "你怎么说呢",
            "所以说",
            "那什么",
            "也就是说",
            "等于说",
            "等于是",
            "那个啥",
            "怎么说呢",
            "这么说吧",
            // code-switching English fillers (NLTokenizer splits these as Latin tokens)
            "so",
            "like",
            "you know",
            "okay",
            "right",
            "basically",
            "actually",
            "i mean",
            "you see",
            "kind of",
            "sort of",
            "or something",
        ];
        let particles = ["啊", "嘛", "呢", "吧", "呃", "嗯"];
        Self {
            discourse_fillers: discourse.iter().map(|s| s.to_string()).collect(),
            particles: particles.iter().map(|s| s.to_string()).collect(),
        }
    }

    /// Opt-in region variants. Cantonese-influenced; none collide with common compounds.
    /// (Swift: `FillerSet.cantonese`.)
    pub fn cantonese() -> HashSet<String> {
        ["啦", "咩", "嘞", "咯"]
            .iter()
            .map(|s| s.to_string())
            .collect()
    }
}

impl Default for FillerSet {
    fn default() -> Self {
        Self::default_mandarin()
    }
}

// ---- Match output types (Swift: `FillerKind` / `FillerHit` / `TokenKind` / `AnalyzedToken`) ----

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum FillerKind {
    Discourse,
    Dui,
    English,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct FillerHit {
    pub session_id: String,
    pub segment_id: String,
    pub word: String,
    pub kind: FillerKind,
    pub timestamp_ms: i64,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum TokenKind {
    Word,
    Filler,
    Particle,
}

/// Minimal port of Swift's `AnalyzedToken` — only the fields the filler matcher populates.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct AnalyzedToken {
    pub text: String,
    pub start_offset: usize,
    pub end_offset: usize,
    pub kind: TokenKind,
    pub filler_word: Option<String>,
}

#[derive(Debug, Clone)]
pub struct FillerMatchResult {
    pub tokens: Vec<AnalyzedToken>,
    pub hits: Vec<FillerHit>,
}

/// Minimal segment input for filler matching (Swift: `TranscriptSegment`). Only the fields the
/// matcher actually consumes — `effective_text` (edited ?? raw), `end_ms`, and the two ids.
#[derive(Debug, Clone)]
pub struct FillerSegment {
    pub effective_text: String,
    pub end_ms: i64,
    pub session_id: String,
    pub segment_id: String,
}

impl FillerSegment {
    pub fn new(
        effective_text: impl Into<String>,
        end_ms: i64,
        session_id: impl Into<String>,
        segment_id: impl Into<String>,
    ) -> Self {
        Self {
            effective_text: effective_text.into(),
            end_ms,
            session_id: session_id.into(),
            segment_id: segment_id.into(),
        }
    }
}

// ---- Matching over a segment's token stream (Swift: `FillerMatcher`) ----

pub struct FillerMatcher {
    pub set: FillerSet,
    pub dui_silence_threshold_ms: i64,
    merger: AdjacencyMerger<String>, // payload = canonical filler word
}

impl Default for FillerMatcher {
    fn default() -> Self {
        Self::new(FillerSet::default(), 300)
    }
}

impl FillerMatcher {
    pub fn new(set: FillerSet, dui_silence_threshold_ms: i64) -> Self {
        let entries: Vec<(String, String)> = set
            .discourse_fillers
            .iter()
            .map(|w| (w.clone(), w.clone()))
            .collect();
        let tok = DefaultTokenizer::default();
        let merger = AdjacencyMerger::new(&entries, &tok);
        Self {
            set,
            dui_silence_threshold_ms,
            merger,
        }
    }

    /// `trailing_silence_ms_by_offset` maps a token's start offset → ms of silence after it
    /// (only available from Whisper token timestamps). When absent, the 对 rule never fires —
    /// safer to miss than to false-positive.
    pub fn match_segment(
        &self,
        segment: &FillerSegment,
        trailing_silence_ms_by_offset: &HashMap<usize, i64>,
    ) -> FillerMatchResult {
        let atoms = DefaultTokenizer::default().atoms(&segment.effective_text);
        let merged = self.merger.merge(&atoms);
        let mut tokens: Vec<AnalyzedToken> = Vec::new();
        let mut hits: Vec<FillerHit> = Vec::new();
        for m in &merged {
            // Lexicon hit → filler (discourse or english).
            if m.payload.is_some() {
                let word = m.text.clone();
                let fk = if is_english(&word) {
                    FillerKind::English
                } else {
                    FillerKind::Discourse
                };
                tokens.push(AnalyzedToken {
                    text: word.clone(),
                    start_offset: m.start_offset,
                    end_offset: m.end_offset,
                    kind: TokenKind::Filler,
                    filler_word: Some(word.clone()),
                });
                hits.push(FillerHit {
                    session_id: segment.session_id.clone(),
                    segment_id: segment.segment_id.clone(),
                    word,
                    kind: fk,
                    timestamp_ms: segment.end_ms,
                });
                continue;
            }
            // 对 rule: standalone token + >=300ms trailing silence.
            if m.text == "对" && m.atom_count == 1 {
                if let Some(&silence) = trailing_silence_ms_by_offset.get(&m.start_offset) {
                    if silence >= self.dui_silence_threshold_ms {
                        tokens.push(AnalyzedToken {
                            text: m.text.clone(),
                            start_offset: m.start_offset,
                            end_offset: m.end_offset,
                            kind: TokenKind::Filler,
                            filler_word: Some("对".to_string()),
                        });
                        hits.push(FillerHit {
                            session_id: segment.session_id.clone(),
                            segment_id: segment.segment_id.clone(),
                            word: "对".to_string(),
                            kind: FillerKind::Dui,
                            timestamp_ms: segment.end_ms,
                        });
                        continue;
                    }
                }
            }
            // Informational particle frequency; never triggers Rule 1.
            let kind = if self.set.particles.contains(&m.text) {
                TokenKind::Particle
            } else {
                TokenKind::Word
            };
            tokens.push(AnalyzedToken {
                text: m.text.clone(),
                start_offset: m.start_offset,
                end_offset: m.end_offset,
                kind,
                filler_word: None,
            });
        }
        FillerMatchResult { tokens, hits }
    }
}

/// ASCII-letters-only (+ space for multi-word fillers like "you know").
/// CharacterSet.letters includes CJK code points, so it can't tell English from Chinese — restrict
/// to ASCII Latin letters. (Swift: `FillerMatcher.isEnglish`.)
fn is_english(s: &str) -> bool {
    s.chars().all(|c| c.is_ascii_alphabetic() || c == ' ')
}

// ---- Rolling 60s filler window — Rule 1 input (Swift: `FillerWindowSnapshot` / `FillerTracker`) ----

#[derive(Debug, Clone, PartialEq)]
pub struct FillerWindowSnapshot {
    /// Count over the 60s window == per-minute rate.
    pub total_per_min: f64,
    pub per_word_per_min: HashMap<String, f64>,
}

#[derive(Debug, Clone, Default)]
pub struct FillerTracker {
    events: Vec<(i64, String)>,
}

impl FillerTracker {
    pub fn new() -> Self {
        Self::default()
    }

    pub fn record(&mut self, word: impl Into<String>, at_ms: i64) {
        self.events.push((at_ms, word.into()));
        self.prune(at_ms);
    }

    pub fn snapshot(&mut self, now_ms: i64) -> FillerWindowSnapshot {
        self.prune(now_ms);
        let mut per_word: HashMap<String, f64> = HashMap::new();
        for (_, w) in &self.events {
            *per_word.entry(w.clone()).or_insert(0.0) += 1.0;
        }
        FillerWindowSnapshot {
            total_per_min: self.events.len() as f64,
            per_word_per_min: per_word,
        }
    }

    pub fn total_count(&self) -> usize {
        self.events.len()
    }

    /// Drop events older than the 60s window. (Swift: `events.removeAll { $0.ts < cutoff }`;
    /// an event exactly at the cutoff is KEPT.)
    fn prune(&mut self, now_ms: i64) {
        let cutoff = now_ms - 60_000;
        self.events.retain(|(ts, _)| *ts >= cutoff);
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn seg(text: &str) -> FillerSegment {
        FillerSegment::new(text, 1000, "session-1", "segment-1")
    }

    fn words_of(hits: &[FillerHit]) -> HashSet<String> {
        hits.iter().map(|h| h.word.clone()).collect()
    }

    /// Mirror of FillerAndVagueTests.testDiscourseFillersMatchedOverTokenStream
    #[test]
    fn discourse_fillers_matched_over_token_stream() {
        let matcher = FillerMatcher::default();
        let r = matcher.match_segment(&seg("然后我就想说，这个东西其实很好用。"), &HashMap::new());
        let words = words_of(&r.hits);
        assert!(
            words.contains("然后"),
            "然后 should be detected; got {:?}",
            words
        );
        assert!(
            words.contains("其实") || words.contains("就是"),
            "expected a discourse filler; got {:?}",
            words
        );
    }

    /// Mirror of testSingleCharSubstringsDoNotFalsePositive:
    /// 电话/对话/对于 must NOT produce filler hits (raw-substring would be catastrophic).
    #[test]
    fn single_char_substrings_do_not_false_positive() {
        let matcher = FillerMatcher::default();
        let r = matcher.match_segment(
            &seg("打电话的时候对话很多，对于这件事我没有意见。"),
            &HashMap::new(),
        );
        assert!(
            r.hits.is_empty(),
            "no fillers expected from 电话/对话/对于; got {:?}",
            r.hits
        );
    }

    /// Mirror of testDuiOnlyCountsWhenFollowedBySilence.
    #[test]
    fn dui_only_counts_when_followed_by_silence() {
        let matcher = FillerMatcher::default();
        let s = seg("对，我同意你的看法。");
        // Without silence data → 对 must NOT count (safer to miss than false-positive).
        let r0 = matcher.match_segment(&s, &HashMap::new());
        assert_eq!(r0.hits.iter().filter(|h| h.word == "对").count(), 0);
        // With >=300ms silence after the 对 token (offset 0) → counts as Dui.
        let mut silence = HashMap::new();
        silence.insert(0usize, 500i64);
        let r1 = matcher.match_segment(&s, &silence);
        assert!(r1
            .hits
            .iter()
            .any(|h| h.word == "对" && h.kind == FillerKind::Dui));
    }

    /// Mirror of testEnglishFillers.
    #[test]
    fn english_fillers() {
        let matcher = FillerMatcher::default();
        let r = matcher.match_segment(
            &seg("so basically I think this is really good."),
            &HashMap::new(),
        );
        let words = words_of(&r.hits);
        assert!(
            words.contains("so") || words.contains("basically"),
            "English fillers; got {:?}",
            words
        );
    }

    /// Mirror of testFillerTrackerRollingWindow:
    /// 20 events within 60s → 20/min, then pruned to 0 at now=80s.
    #[test]
    fn filler_tracker_rolling_window() {
        let mut t = FillerTracker::new();
        for i in 0..20 {
            t.record("然后", (i * 1000) as i64);
        }
        let snap = t.snapshot(19_000);
        assert!((snap.total_per_min - 20.0).abs() < 0.001);
        assert!((snap.per_word_per_min.get("然后").copied().unwrap_or(0.0) - 20.0).abs() < 0.001,);
        // After >60s beyond the last event, all events prune.
        let snap2 = t.snapshot(80_000);
        assert!((snap2.total_per_min - 0.0).abs() < 0.001);
    }

    /// Mirror of testAdjacencyMergeReassemblesMultiTokenFiller.
    #[test]
    fn adjacency_merge_reassembles_multi_token_filler() {
        let set = FillerSet::new(vec!["然后就是".to_string()], Vec::<String>::new());
        let matcher = FillerMatcher::new(set, 300);
        let r = matcher.match_segment(&seg("然后就是我们要做的事情。"), &HashMap::new());
        assert!(
            r.hits.iter().any(|h| h.word == "然后就是"),
            "expected adjacency merge; got {:?}",
            r.hits
        );
    }

    /// Informational particles are tagged on the token stream but never become hits.
    #[test]
    fn particles_tagged_but_never_hits() {
        let matcher = FillerMatcher::default();
        let r = matcher.match_segment(&seg("好啊然后呢"), &HashMap::new());
        // "然后" is a discourse filler hit; 吧/呢/啊 particles must NOT produce hits.
        assert!(r
            .hits
            .iter()
            .all(|h| h.word != "啊" && h.word != "呢" && h.word != "吧"));
        // But the particle tokens are present and tagged.
        assert!(r
            .tokens
            .iter()
            .any(|t| t.text == "啊" && t.kind == TokenKind::Particle));
    }

    #[test]
    fn expanded_discourse_fillers_detected() {
        // The expanded multi-char discourse fillers must be caught; precision guard still holds.
        let m = FillerMatcher::default();
        let r = m.match_segment(&seg("也就是说，等于是那个啥，怎么说呢。"), &HashMap::new());
        let words = words_of(&r.hits);
        assert!(words.contains("也就是说"), "got {:?}", words);
        assert!(
            words.contains("等于是") || words.contains("等于说"),
            "got {:?}",
            words
        );
        assert!(words.contains("那个啥"), "got {:?}", words);
        assert!(words.contains("怎么说呢"), "got {:?}", words);
    }
}
