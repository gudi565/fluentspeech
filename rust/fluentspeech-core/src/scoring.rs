//! Port of `FluentSpeechCore/Analysis/Scoring.swift` (ARCHITECTURE.md §8.4).
//!
//! Published scoring weights; the SAME formula is used online (LLM subscores when available) and
//! offline (local proxies). Ideal Mandarin pace band: 200–300 chars/min. Pure math — zero Apple
//! dependencies — so this is the first Swift→Rust port-thesis module. The ported unit tests are the
//! correctness gate for the whole cross-platform (Tauri) effort.

#[derive(Debug, Clone, Copy, PartialEq)]
pub struct LocalStats {
    pub duration_sec: f64,
    pub char_count: usize,
    pub word_count: usize, // tokenizer atom count (jieba-rs in the full port)
    pub filler_count: usize,
    pub repetition_count: usize,
    pub vague_word_count: usize,
    pub sentence_length_std: f64,
    pub emotion_intensity_mean: f64, // 0 if no lexicon; scale 0–9
}

impl LocalStats {
    pub fn new(
        duration_sec: f64,
        char_count: usize,
        word_count: usize,
        filler_count: usize,
        repetition_count: usize,
        vague_word_count: usize,
        sentence_length_std: f64,
        emotion_intensity_mean: f64,
    ) -> Self {
        Self {
            duration_sec,
            char_count,
            word_count,
            filler_count,
            repetition_count,
            vague_word_count,
            sentence_length_std,
            emotion_intensity_mean,
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq)]
pub struct PenaltyCurves {
    pub filler: f64,
    pub repetition: f64,
    pub vague: f64,
    pub pace: f64,
    pub variance: f64,
}

#[derive(Debug, Clone, Copy, PartialEq)]
pub struct OfflineScores {
    pub clarity: f64,    // 1 - vaguePenalty
    pub precision: f64,  // 1 - fillerPenalty
    pub structure: f64,  // 1 - variancePenalty
    pub engagement: f64, // emotionIntensityMean / 9
    pub pace: f64,       // 1 - pacePenalty
    pub total: f64,      // 0–100
    pub penalties: PenaltyCurves,
}

#[derive(Debug, Clone, Copy)]
pub struct Weights {
    pub clarity: f64,
    pub precision: f64,
    pub structure: f64,
    pub engagement: f64,
    pub pace: f64,
}

pub struct Scoring;

impl Scoring {
    pub const WEIGHTS: Weights = Weights {
        clarity: 0.25,
        precision: 0.25,
        structure: 0.20,
        engagement: 0.15,
        pace: 0.15,
    };
    pub const IDEAL_CHARS_PER_MIN: f64 = 250.0;
    pub const MIN_SESSION_SEC: f64 = 60.0;
    pub const MIN_SESSION_CHARS: usize = 150;

    pub fn clamp(x: f64, lo: f64, hi: f64) -> f64 {
        x.max(lo).min(hi)
    }
    pub fn clamp01(x: f64) -> f64 {
        Self::clamp(x, 0.0, 1.0)
    }

    pub fn chars_per_min(s: &LocalStats) -> f64 {
        if s.duration_sec > 0.0 {
            s.char_count as f64 / s.duration_sec * 60.0
        } else {
            0.0
        }
    }
    pub fn wpm(s: &LocalStats) -> f64 {
        if s.duration_sec > 0.0 {
            s.word_count as f64 / s.duration_sec * 60.0
        } else {
            0.0
        }
    }
    pub fn filler_rate_per_min(s: &LocalStats) -> f64 {
        if s.duration_sec > 0.0 {
            s.filler_count as f64 / s.duration_sec * 60.0
        } else {
            0.0
        }
    }

    /// True if the session is long enough to analyze (< 60s OR < 150 chars → refuse).
    pub fn is_analyzable(s: &LocalStats) -> bool {
        s.duration_sec >= Self::MIN_SESSION_SEC && s.char_count >= Self::MIN_SESSION_CHARS
    }

    pub fn offline_scores(s: &LocalStats) -> OfflineScores {
        let filler_penalty = Self::clamp01(Self::filler_rate_per_min(s) / 30.0); // 30/min → full penalty
        let repetition_penalty = Self::clamp01(s.repetition_count as f64 / 10.0);
        let vague_denom = (s.word_count as f64).max(1.0);
        let vague_penalty = Self::clamp01(s.vague_word_count as f64 / vague_denom / 0.15);
        let pace_penalty = Self::clamp01(
            (Self::chars_per_min(s) - Self::IDEAL_CHARS_PER_MIN).abs() / Self::IDEAL_CHARS_PER_MIN,
        );
        let variance_penalty = Self::clamp01(s.sentence_length_std / 20.0);

        let clarity = 1.0 - vague_penalty;
        let precision = 1.0 - filler_penalty;
        let structure = 1.0 - variance_penalty;
        let engagement = Self::clamp01(s.emotion_intensity_mean / 9.0);
        let pace = 1.0 - pace_penalty;

        let w = Self::WEIGHTS;
        let total = 100.0
            * (w.clarity * clarity
                + w.precision * precision
                + w.structure * structure
                + w.engagement * engagement
                + w.pace * pace);

        OfflineScores {
            clarity,
            precision,
            structure,
            engagement,
            pace,
            total,
            penalties: PenaltyCurves {
                filler: filler_penalty,
                repetition: repetition_penalty,
                vague: vague_penalty,
                pace: pace_penalty,
                variance: variance_penalty,
            },
        }
    }
}

/// Pure-math stddev of sentence lengths. Tokenizer-agnostic (takes char-lengths) so scoring math is
/// testable before `jieba-rs` sentence-splitting is wired (that boundary is the P1 port job).
pub fn sentence_length_stddev(lens: &[usize]) -> f64 {
    if lens.len() <= 1 {
        return 0.0;
    }
    let n = lens.len() as f64;
    let mean = lens.iter().map(|&x| x as f64).sum::<f64>() / n;
    let variance = lens
        .iter()
        .map(|&x| {
            let d = x as f64 - mean;
            d * d
        })
        .sum::<f64>()
        / n;
    variance.sqrt()
}

#[cfg(test)]
mod tests {
    use super::*;

    fn approx(a: f64, b: f64) -> bool {
        (a - b).abs() < 0.001
    }

    /// Mirror of ScoringAndReportTests.testIsAnalyzableThresholds
    #[test]
    fn analyzable_thresholds() {
        let short = LocalStats::new(30.0, 80, 40, 1, 0, 1, 5.0, 0.0);
        assert!(!Scoring::is_analyzable(&short));
        let ok = LocalStats::new(90.0, 400, 200, 5, 1, 10, 8.0, 0.0);
        assert!(Scoring::is_analyzable(&ok));
    }

    /// Mirror of testOfflineScoresDeterministicAndBounded (precision must equal 0.5).
    #[test]
    fn offline_scores_deterministic_and_bounded() {
        let s = LocalStats::new(120.0, 500, 250, 30, 2, 20, 12.0, 0.0);
        let a = Scoring::offline_scores(&s);
        let b = Scoring::offline_scores(&s);
        assert_eq!(a, b, "offline scoring must be deterministic");
        assert!((0.0..=100.0).contains(&a.total));
        // 30 fillers over 120s = 15/min → filler penalty 0.5 → precision 0.5
        assert!(approx(a.precision, 0.5));
    }

    /// Mirror of testPaceAtIdealIsZeroPenalty.
    #[test]
    fn pace_at_ideal_is_zero_penalty() {
        // 250 chars/min for 60s = 250 chars.
        let s = LocalStats::new(60.0, 250, 125, 0, 0, 0, 0.0, 0.0);
        assert!(approx(Scoring::chars_per_min(&s), 250.0));
        assert!(approx(Scoring::offline_scores(&s).penalties.pace, 0.0));
    }

    /// Pure-math stddev sanity: [2,4,4,4,5,5,7,9] → mean 5, variance 4, stddev 2.
    #[test]
    fn stddev_matches_manual() {
        assert!(approx(
            sentence_length_stddev(&[2, 4, 4, 4, 5, 5, 7, 9]),
            2.0
        ));
    }
}
