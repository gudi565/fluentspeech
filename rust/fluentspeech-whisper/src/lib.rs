//! whisper-rs inference wrapper — mirrors Swift `CWhisperBackend.decode` (ARCHITECTURE.md §2.3).
//!
//! Same anti-hallucination parameters: `single_segment` + `suppress_blank` + `language="zh"` +
//! a rich initial_prompt (simplified bias + filler tokens + 汉字 number forms + English tech terms).
//! The same ggml-small.bin model the Swift app downloads at
//! `~/Library/Application Support/FluentSpeech/models/` works here unchanged.

use anyhow::{anyhow, Result};
use std::time::Instant;
use whisper_rs::{
    FullParams, SamplingStrategy, WhisperContext, WhisperContextParameters,
};

/// The rich initial prompt mirroring Swift `CWhisperBackend.decode` — simplified-Chinese bias +
/// discourse filler tokens + 汉字 number forms (anti-digit verbalization) + English tech terms
/// (anti code-switch corruption: Python→pthon, API→a,p,i).
const INITIAL_PROMPT: &str = "以下是普通话的句子。日常对话里然后、那个、就是说这些口语词很常见。\
    二零二四年十一月三十一日三点十五分百分之二十。\
    中文里常夹带英文技术词，如 Python、API、Server、Laptop、Deadline、Project、Team、\
    Code、Bug、App、GitHub、AI、GPU、CPU、Token、Prompt、Model、OpenAI、Claude。";

/// The result of one transcription call.
pub struct Transcription {
    pub text: String,
    pub rtf: f64, // real-time factor (processSec / audioSec); <1 = faster than realtime
}

/// whisper-rs-backed transcription engine. Load once (model parse ~2s), reuse for every segment.
/// Mirrors Swift `CWhisperBackend` (context held for the app lifetime; `transcribe` called per segment).
pub struct WhisperEngine {
    ctx: WhisperContext,
}

impl WhisperEngine {
    /// Load the ggml model from `model_path` (same ggml-*.bin as the Swift app).
    pub fn new(model_path: &str) -> Result<Self> {
        let params = WhisperContextParameters::default();
        let ctx = WhisperContext::new_with_params(model_path, params)
            .map_err(|e| anyhow!("whisper model load failed: {e}"))?;
        Ok(Self { ctx })
    }

    /// Transcribe `samples` (16 kHz mono f32) to text. Uses beam search (high accuracy for the
    /// authoritative final; mirrors Swift `transcribe`). For a faster greedy decode (streaming
    /// partials), use [`Self::transcribe_greedy`].
    pub fn transcribe(&mut self, samples: &[f32]) -> Result<Transcription> {
        self.decode(samples, false)
    }

    /// Greedy decode — ~2× faster than beam, for live partials (transient, superseded by the
    /// beam final). Mirrors Swift `transcribePartial`.
    pub fn transcribe_greedy(&mut self, samples: &[f32]) -> Result<Transcription> {
        self.decode(samples, true)
    }

    fn decode(&mut self, samples: &[f32], greedy: bool) -> Result<Transcription> {
        let mut state = self
            .ctx
            .create_state()
            .map_err(|e| anyhow!("whisper create_state: {e}"))?;

        let mut params = if greedy {
            FullParams::new(SamplingStrategy::Greedy { best_of: 1 })
        } else {
            FullParams::new(SamplingStrategy::BeamSearch {
                beam_size: 5,
                patience: -1.0,
            })
        };
        params.set_language(Some("zh"));
        params.set_initial_prompt(INITIAL_PROMPT);
        params.set_single_segment(true);
        params.set_suppress_blank(true);
        params.set_n_threads(num_cpus());
        params.set_print_progress(false);
        params.set_print_special(false);
        params.set_print_realtime(false);
        params.set_print_timestamps(false);

        let t0 = Instant::now();
        state
            .full(params, samples)
            .map_err(|e| anyhow!("whisper_full: {e}"))?;
        let process_sec = t0.elapsed().as_secs_f64();

        let n = state
            .full_n_segments()
            .map_err(|e| anyhow!("whisper n_segments: {e}"))?;
        let mut text = String::new();
        for i in 0..n {
            let seg = state
                .full_get_segment_text(i)
                .map_err(|e| anyhow!("whisper segment_text[{i}]: {e}"))?;
            text.push_str(&seg);
        }

        let audio_sec = (samples.len() as f64 / 16_000.0).max(1e-6);
        let rtf = process_sec / audio_sec;

        Ok(Transcription {
            text: text.trim().to_string(),
            rtf,
        })
    }
}

/// Rejoin spelled-out acronyms that Whisper splits with 、 between uppercase letters: "A、P、I" → "API".
/// Also strips 、 between CJK and a following English word. Mirrors Swift `CWhisperBackend.rejoinAcronyms`.
/// NOTE: uses a hand-rolled scanner (no regex crate) to keep deps minimal — the two patterns are
/// simple enough.
pub fn rejoin_acronyms(text: &str) -> String {
    let chars: Vec<char> = text.chars().collect();
    let mut out = String::with_capacity(chars.len());
    let mut i = 0;
    while i < chars.len() {
        // Pattern: [A-Z]、[A-Z] → remove the 、
        if i + 2 < chars.len()
            && chars[i].is_ascii_uppercase()
            && chars[i + 1] == '、'
            && chars[i + 2].is_ascii_uppercase()
        {
            out.push(chars[i]);
            i += 2; // skip the 、
            continue;
        }
        // Pattern: <Han>、<ASCII-letter> → remove the 、 (顿号 before English is never valid zh)
        if i + 2 < chars.len()
            && is_han(chars[i])
            && chars[i + 1] == '、'
            && chars[i + 2].is_ascii_alphabetic()
        {
            out.push(chars[i]);
            i += 2;
            continue;
        }
        out.push(chars[i]);
        i += 1;
    }
    out
}

fn is_han(c: char) -> bool {
    matches!(c as u32, 0x4E00..=0x9FFF | 0x3400..=0x4DBF | 0xF900..=0xFAFF)
}

fn num_cpus() -> std::os::raw::c_int {
    std::thread::available_parallelism()
        .map(|n| n.get() as std::os::raw::c_int)
        .unwrap_or(4)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn rejoin_acronyms_basic() {
        assert_eq!(rejoin_acronyms("A、P、I"), "API");
        assert_eq!(rejoin_acronyms("了一个、API"), "了一个API");
        // No change when 、 separates non-uppercase or non-CJK-to-English.
        assert_eq!(rejoin_acronyms("苹果、橘子"), "苹果、橘子");
        assert_eq!(rejoin_acronyms("Python、Server"), "Python、Server");
    }

    #[test]
    fn rejoin_preserves_clean_text() {
        assert_eq!(rejoin_acronyms("大家好，这是测试。"), "大家好，这是测试。");
    }
}
