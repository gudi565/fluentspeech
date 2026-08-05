//! Port of `FluentSpeechCore/Analysis/Repetition.swift` (ARCHITECTURE.md §3.x repetition).
//!
//! Two-stage repetition detector: Simhash64 recall (stable FNV-1a over UTF-8, popcount hamming)
//! → per-codepoint Levenshtein confirmation over punctuation-stripped text. Pure logic — zero
//! Apple dependencies, zero external crates — mirrors the Swift source line-for-line so the
//! ported unit tests are the cross-platform (Tauri) correctness gate.
//!
//! IDs use `String` (Swift used `UUID`); a process-local counter stands in for UUID generation
//! so this module is self-contained. Swap in the `uuid` crate at the FFI boundary later.

// ─────────────────────────── minimal self-contained rule types ───────────────────────────

/// String-backed rule kind. Only the LOCAL rules are modeled here (this is the repetition port);
/// the LLM-only cases live on the Swift side and are out of scope. Mirrors `RuleKind` (local subset).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum RuleKind {
    FillerBurst,
    Repetition,
}

impl RuleKind {
    /// Mirrors Swift `RuleKind.rawValue` (the enum is `: String`).
    pub fn as_str(&self) -> &'static str {
        match self {
            Self::FillerBurst => "fillerBurst",
            Self::Repetition => "repetition",
        }
    }
}

/// Mirrors Swift `Severity: Int` (low=0, med=1, high=2). `Ord` matches Swift's `Comparable`.
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord)]
pub enum Severity {
    Low = 0,
    Med = 1,
    High = 2,
}

/// A fired rule. Mirrors Swift `RuleTrigger`. `id` is a process-unique stand-in for `UUID`.
#[derive(Debug, Clone, PartialEq)]
pub struct RuleTrigger {
    pub id: String,
    pub session_id: String,
    pub segment_id: Option<String>,
    pub rule_kind: RuleKind,
    pub severity: Severity,
    pub message: String,
    pub evidence: String,
    pub timestamp_ms: i64,
}

use std::sync::atomic::{AtomicU64, Ordering};

static TRIGGER_ID_COUNTER: AtomicU64 = AtomicU64::new(1);

/// Monotonic process-unique id (no `uuid` dep). Format mirrors a short opaque handle.
fn fresh_trigger_id() -> String {
    let n = TRIGGER_ID_COUNTER.fetch_add(1, Ordering::Relaxed);
    format!("rt-{n}")
}

impl RuleTrigger {
    pub fn new(
        session_id: impl Into<String>,
        segment_id: Option<impl Into<String>>,
        rule_kind: RuleKind,
        severity: Severity,
        message: impl Into<String>,
        evidence: impl Into<String>,
        timestamp_ms: i64,
    ) -> Self {
        Self {
            id: fresh_trigger_id(),
            session_id: session_id.into(),
            segment_id: segment_id.map(Into::into),
            rule_kind,
            severity,
            message: message.into(),
            evidence: evidence.into(),
            timestamp_ms,
        }
    }
}

// ─────────────────────────── Simhash (64-bit) recall stage ───────────────────────────

/// 64-bit Simhash for recall-biased near-duplicate sentence candidates.
/// Port of Swift `enum Simhash64`.
pub struct Simhash64;

impl Simhash64 {
    /// Compute the 64-bit simhash of a token list. Each token-bigram feature contributes one
    /// vote per bit of its stable hash; bits whose weighted vote sum is positive are set.
    pub fn hash(tokens: &[String]) -> u64 {
        let mut v = [0i64; 64];
        for f in features(tokens) {
            let h = stable_hash(&f);
            for i in 0..64 {
                // Swift: `(h >> UInt64(i)) & 1 == 1` → +1 else -1.
                if ((h >> i) & 1) == 1 {
                    v[i] += 1;
                } else {
                    v[i] -= 1;
                }
            }
        }
        let mut out: u64 = 0;
        for i in 0..64 {
            // Swift: `where v[i] > 0 { out |= 1 << UInt64(i) }`.
            if v[i] > 0 {
                out |= 1u64 << i;
            }
        }
        out
    }

    /// Hamming distance via popcount of the XOR. Swift uses `(a ^ b).nonzeroBitCount`.
    #[inline]
    pub fn hamming(a: u64, b: u64) -> usize {
        (a ^ b).count_ones() as usize
    }
}

/// Token bigrams when ≥2 tokens, else character-bigram fallback over the joined input.
/// Joins with a NUL separator (`"\u{0}"`) exactly like the Swift source.
fn features(tokens: &[String]) -> Vec<String> {
    if tokens.len() >= 2 {
        (0..tokens.len() - 1)
            .map(|i| format!("{}\0{}", tokens[i], tokens[i + 1]))
            .collect()
    } else {
        char_bigrams(&tokens.join(""))
    }
}

/// Character bigrams of `s`; if `s` has fewer than 2 chars, returns each char as its own feature.
fn char_bigrams(s: &str) -> Vec<String> {
    let chars: Vec<char> = s.chars().collect();
    if chars.len() >= 2 {
        (0..chars.len() - 1)
            .map(|i| format!("{}{}", chars[i], chars[i + 1]))
            .collect()
    } else {
        chars.iter().map(|c| c.to_string()).collect()
    }
}

/// FNV-1a 64-bit over UTF-8 bytes. Stable across processes (unlike Swift `String.hashValue`).
/// Swift's `&*` (wrapping multiply) → Rust `wrapping_mul`.
fn stable_hash(s: &str) -> u64 {
    let mut h: u64 = 0xcbf_29ce_4842_2325;
    for &b in s.as_bytes() {
        h ^= b as u64;
        h = h.wrapping_mul(0x0000_0100_0000_01b3);
    }
    h
}

// ─────────────────────────── Levenshtein confirmation stage ───────────────────────────

/// Character-level Levenshtein over normalized (punctuation-stripped) text.
/// Port of Swift `enum TextDistance`.
pub struct TextDistance;

impl TextDistance {
    /// Keep alphanumerics and CJK ideographs; drop everything else (punctuation, whitespace, …).
    /// Swift strips via `CharacterSet.alphanumerics.contains || isCJK`; `char::is_alphanumeric`
    /// covers the same Unicode Letter/Number categories (CJK ideographs are `Lo`).
    pub fn normalize(s: &str) -> String {
        s.chars()
            .filter(|&c| c.is_alphanumeric() || Self::is_cjk(c))
            .collect()
    }

    /// CJK ideograph ranges, identical to the Swift source.
    pub fn is_cjk(c: char) -> bool {
        let v = c as u32;
        (0x4E00..=0x9FFF).contains(&v)      // CJK Unified Ideographs
            || (0x3400..=0x4DBF).contains(&v)  // CJK Extension A
            || (0x20000..=0x2A6DF).contains(&v)// Extension B
            || (0xF900..=0xFAFF).contains(&v) // Compatibility Ideographs
    }

    /// Similarity in `[0.0, 1.0]` (1.0 = identical) over normalized strings.
    pub fn similarity(a: &str, b: &str) -> f64 {
        let x: Vec<char> = Self::normalize(a).chars().collect();
        let y: Vec<char> = Self::normalize(b).chars().collect();
        if x.is_empty() && y.is_empty() {
            return 1.0;
        }
        let denom = x.len().max(y.len());
        if denom == 0 {
            return 0.0;
        }
        1.0 - Self::levenshtein(&x, &y) as f64 / denom as f64
    }

    /// Per-codepoint edit distance. Two-row DP, identical recurrence to the Swift source.
    pub fn levenshtein(a: &[char], b: &[char]) -> usize {
        let m = a.len();
        let n = b.len();
        if m == 0 {
            return n;
        }
        if n == 0 {
            return m;
        }
        let mut prev: Vec<usize> = (0..=n).collect();
        let mut curr: Vec<usize> = vec![0; n + 1];
        for i in 1..=m {
            curr[0] = i;
            for j in 1..=n {
                let cost = if a[i - 1] == b[j - 1] { 0 } else { 1 };
                curr[j] = (prev[j] + 1).min(curr[j - 1] + 1).min(prev[j - 1] + cost);
            }
            std::mem::swap(&mut prev, &mut curr);
        }
        prev[n]
    }
}

// ─────────────────────────── Sentence ring ───────────────────────────

/// One entry in the recent-sentence ring. Swift tracks `(hash, segmentId, text)`.
#[derive(Debug, Clone)]
struct RingEntry {
    hash: u64,
    segment_id: String,
    text: String,
}

/// A recall candidate returned by [`SentenceRing::candidates`].
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct RingCandidate {
    pub segment_id: String,
    pub text: String,
    pub hamming: usize,
}

/// Capacity-bounded ring of recent linguistic sentences for repetition lookup.
/// Port of Swift `struct SentenceRing`.
#[derive(Debug, Clone)]
pub struct SentenceRing {
    entries: Vec<RingEntry>,
    pub capacity: usize,
}

impl Default for SentenceRing {
    fn default() -> Self {
        Self::new()
    }
}

impl SentenceRing {
    /// Default capacity 50, matching the Swift default.
    pub fn new() -> Self {
        Self::with_capacity(50)
    }

    pub fn with_capacity(capacity: usize) -> Self {
        Self {
            entries: Vec::new(),
            capacity,
        }
    }

    /// Append an entry, evicting the oldest when over capacity (FIFO, like Swift `removeFirst`).
    pub fn push(&mut self, hash: u64, segment_id: impl Into<String>, text: impl Into<String>) {
        self.entries.push(RingEntry {
            hash,
            segment_id: segment_id.into(),
            text: text.into(),
        });
        if self.entries.len() > self.capacity {
            let drop_n = self.entries.len() - self.capacity;
            self.entries.drain(0..drop_n);
        }
    }

    /// All entries whose hamming distance to `hash` is `<= hamming_threshold`.
    /// (Swift default for `hammingThreshold` is 3; pass it explicitly from the detector.)
    pub fn candidates(&self, hash: u64, hamming_threshold: usize) -> Vec<RingCandidate> {
        self.entries
            .iter()
            .filter_map(|e| {
                let h = Simhash64::hamming(e.hash, hash);
                if h <= hamming_threshold {
                    Some(RingCandidate {
                        segment_id: e.segment_id.clone(),
                        text: e.text.clone(),
                        hamming: h,
                    })
                } else {
                    None
                }
            })
            .collect()
    }

    pub fn count(&self) -> usize {
        self.entries.len()
    }
}

// ─────────────────────────── Two-stage detector ───────────────────────────

/// Simhash recall → Levenshtein confirm. Port of Swift `struct RepetitionDetector`.
#[derive(Debug, Clone)]
pub struct RepetitionDetector {
    /// ≥ this many non-filler content tokens, else the sentence is routed to Rule 1.
    pub min_content_tokens: usize,
    pub hamming_threshold: usize,
    pub levenshtein_confirm: f64,
}

impl Default for RepetitionDetector {
    fn default() -> Self {
        Self {
            min_content_tokens: 4,
            hamming_threshold: 3,
            levenshtein_confirm: 0.85,
        }
    }
}

impl RepetitionDetector {
    pub fn new(
        min_content_tokens: usize,
        hamming_threshold: usize,
        levenshtein_confirm: f64,
    ) -> Self {
        Self {
            min_content_tokens,
            hamming_threshold,
            levenshtein_confirm,
        }
    }

    /// Returns `Some(trigger)` if a near-duplicate (recall + confirm) is found in `ring`,
    /// else `None`. Port of Swift `evaluate(...)`.
    pub fn evaluate(
        &self,
        sentence: &str,
        content_tokens: &[String],
        hash: u64,
        ring: &SentenceRing,
        session_id: &str,
        segment_id: &str,
        timestamp_ms: i64,
    ) -> Option<RuleTrigger> {
        if content_tokens.len() < self.min_content_tokens {
            return None;
        }
        for c in ring.candidates(hash, self.hamming_threshold) {
            if TextDistance::similarity(sentence, &c.text) >= self.levenshtein_confirm {
                return Some(RuleTrigger::new(
                    session_id,
                    Some(segment_id),
                    RuleKind::Repetition,
                    Severity::Med,
                    "这句话似乎已经说过了",
                    c.text.clone(),
                    timestamp_ms,
                ));
            }
        }
        None
    }
}

// ─────────────────────────── tests (mirror Tests/FluentSpeechCoreTests/RepetitionTests.swift) ─────

#[cfg(test)]
mod tests {
    use super::*;

    fn toks(words: &[&str]) -> Vec<String> {
        words.iter().map(|s| s.to_string()).collect()
    }

    /// Mirror of `testSimhashIdenticalHashesHaveZeroHamming`.
    #[test]
    fn simhash_identical_hashes_have_zero_hamming() {
        let tokens = toks(&["我", "觉得", "这个", "产品", "真的", "很好用"]);
        let a = Simhash64::hash(&tokens);
        let b = Simhash64::hash(&tokens);
        assert_eq!(Simhash64::hamming(a, b), 0);
    }

    /// Mirror of `testLevenshteinSimilarity`.
    #[test]
    fn levenshtein_similarity() {
        assert!(
            (TextDistance::similarity("我觉得这个产品很好用", "我觉得这个产品很好用") - 1.0).abs()
                < 0.001
        );
        // One-codepoint difference at the tail → similarity ≈ 10/11 ≈ 0.909 > 0.85.
        assert!(TextDistance::similarity("我觉得这个产品很好用", "我觉得这个产品很好吃") > 0.85);
        // Punctuation must not affect similarity.
        assert!((TextDistance::similarity("很好，很好。", "很好很好") - 1.0).abs() < 0.001);
    }

    /// Mirror of `testRepetitionFiresOnIdenticalSentence`.
    #[test]
    fn repetition_fires_on_identical_sentence() {
        let session_id = "session-1";
        let segment_id = "segment-1";
        let detector = RepetitionDetector::default();
        let mut ring = SentenceRing::new();
        let content = toks(&[
            "我",
            "觉得",
            "这个",
            "产品",
            "真的",
            "很好用",
            "值得",
            "购买",
        ]);
        let hash = Simhash64::hash(&content);
        let sentence = "我觉得这个产品真的很好用，值得购买。";
        ring.push(hash, segment_id, sentence);
        // Re-evaluating the same sentence → trigger.
        let trigger = detector.evaluate(
            sentence,
            &content,
            hash,
            &ring,
            session_id,
            "segment-2",
            2000,
        );
        assert!(trigger.is_some());
        assert_eq!(trigger.unwrap().rule_kind, RuleKind::Repetition);
    }

    /// Mirror of `testRepetitionDoesNotFireOnDistinctSentences`.
    #[test]
    fn repetition_does_not_fire_on_distinct_sentences() {
        let detector = RepetitionDetector::default();
        let mut ring = SentenceRing::new();
        let c1 = toks(&[
            "今天", "天气", "非常", "不错", "适合", "出门", "散步", "放松",
        ]);
        ring.push(
            Simhash64::hash(&c1),
            "seg-1",
            "今天天气非常不错，适合出门散步放松。",
        );
        let c2 = toks(&[
            "表达",
            "训练",
            "系统",
            "可以",
            "实时",
            "反馈",
            "口头禅",
            "问题",
        ]);
        let trigger = detector.evaluate(
            "表达训练系统可以实时反馈口头禅问题。",
            &c2,
            Simhash64::hash(&c2),
            &ring,
            "s",
            "seg-2",
            2000,
        );
        assert!(trigger.is_none());
    }

    /// Mirror of `testRepetitionGateOnShortContent`.
    #[test]
    fn repetition_gate_on_short_content() {
        let detector = RepetitionDetector::default(); // min_content_tokens = 4
        let mut ring = SentenceRing::new();
        let short = toks(&["好", "的"]); // below the 4-token gate
        let h = Simhash64::hash(&short);
        ring.push(h, "seg-1", "好的");
        let trigger = detector.evaluate("好的", &short, h, &ring, "s", "seg-2", 0);
        assert!(trigger.is_none());
    }
}
