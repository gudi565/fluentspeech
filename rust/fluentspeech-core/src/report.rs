//! Port of `FluentSpeechCore/Report/{Report,ReportSchema,ReportGenerator,MarkdownExporter}.swift`
//! (ARCHITECTURE.md §8). Pure-logic, std-only.
//!
//! The deep report's LLM-only sections ([`Report::behavior_patterns`],
//! [`Report::persuasion_structure`], [`Report::emotional_tone`], [`Report::next_practice_focus`])
//! are `Option<...>` so the offline / no-key path can produce a partial report with the local
//! sections filled and the LLM sections `None`. [`Report::data_stats`] is ALWAYS locally computed;
//! LLM numbers are advisory only.
//!
//! The LLM `generate()` path is a documented TODO stub — it needs the `reqwest` crate + the
//! structured-output caller from [`crate::llm`]. Until crates.io is reachable, only the offline
//! path ([`make_offline_report`]) is implemented.

use std::collections::HashMap;

use crate::fillers::FillerHit;
use crate::local_rules::{LinguisticSentences, WordReplacement};
use crate::scoring::{sentence_length_stddev, LocalStats, Scoring};
use crate::tokenizer::atoms_of;

// ─────────────────────────── Schema version ───────────────────────────

/// Current report schema version. Mirrors Swift `ReportSchemaVersion.current`.
pub const SCHEMA_VERSION: &str = "1.0.0";

// ─────────────────────────── Report section types (Swift: Report.swift) ───────────────────────────

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ReportHighlight {
    /// hook | example | authority | contrast | structure | rhetoric | other
    pub type_: String,
    pub quote: String,
    pub reason: String,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ReportSentenceRewrite {
    pub original: String,
    pub rewrite: String,
    pub reason: String,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ReportWordReplacement {
    pub original: String,
    pub suggestions: Vec<String>,
}

/// `Eq` is intentionally omitted: `per_min` is `f64`.
#[derive(Debug, Clone, PartialEq)]
pub struct ReportFillerPattern {
    pub count: usize,
    pub per_min: f64,
    /// When fillers burst most, e.g. "过渡与举例时" / "开场阶段较多".
    pub peak_when: String,
    pub by_word: HashMap<String, usize>,
}

#[derive(Debug, Clone, PartialEq)]
pub struct ReportBehaviorPatterns {
    pub filler: ReportFillerPattern,
    pub avoidance: String,
    pub hesitation: String,
    pub directness_score: i64, // 0–100
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ReportPersuasionStructure {
    pub topic: String,
    pub has_hook: bool,
    pub core_point: String,
    pub has_argument: bool,
    pub has_cta: bool,
    pub note: String,
}

#[derive(Debug, Clone, PartialEq)]
pub struct ReportDataStats {
    pub duration_sec: f64,
    pub char_count: usize,
    pub word_count: usize,
    pub speech_rate_chars_per_min: f64,
    pub speech_rate_wpm: f64,
    pub filler_count: usize,
    pub repetition_count: usize,
    pub vague_word_count: usize,
    pub expression_density: f64, // content tokens / total tokens
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ReportEmotionalTone {
    pub dominant_categories: Vec<String>,
    pub polarity_balance: String,
    pub evidence: String,
}

#[derive(Debug, Clone, PartialEq)]
pub struct ReportScoring {
    pub clarity: f64,
    pub precision: f64,
    pub structure: f64,
    pub engagement: f64,
    pub pace: f64,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ReportNextPractice {
    pub core_direction: String,
    pub actions: Vec<String>,
}

/// The deep report. Mirrors Swift `Report`. LLM-only sections are `Option<...>` so offline mode can
/// emit a partial report; [`Report::data_stats`] is always the locally-computed source of truth.
#[derive(Debug, Clone)]
pub struct Report {
    pub total_score: i64, // 0–100
    pub positioning: String,
    pub highlights: Vec<ReportHighlight>,
    pub per_sentence_rewrites: Vec<ReportSentenceRewrite>,
    pub word_replacements: Vec<ReportWordReplacement>,
    pub behavior_patterns: Option<ReportBehaviorPatterns>,
    pub persuasion_structure: Option<ReportPersuasionStructure>,
    pub data_stats: ReportDataStats,
    pub emotional_tone: Option<ReportEmotionalTone>,
    pub scoring: ReportScoring,
    pub next_practice_focus: Option<ReportNextPractice>,
    pub model_id: Option<String>,
    pub schema_version: String,
    pub generated_at_ms: i64,
    pub offline: bool,
}

// ─────────────────────────── Inputs (Swift: ReportInputs) ───────────────────────────

/// Minimal segment input for offline report aggregation. Mirrors the slice of Swift
/// `TranscriptSegment` the report generator actually consumes (`id`, `effectiveText`, `startMs`,
/// `endMs`).
#[derive(Debug, Clone)]
pub struct ReportSegment {
    pub id: String,
    pub effective_text: String,
    pub start_ms: i64,
    pub end_ms: i64,
}

/// Borrowed inputs to the report builder. Mirrors Swift `ReportInputs` (segments + filler hits +
/// repetition count + replacements + vague-word count + emotion-intensity mean).
#[derive(Debug, Clone, Copy)]
pub struct ReportInputs<'a> {
    pub segments: &'a [ReportSegment],
    pub filler_hits: &'a [FillerHit],
    pub repetition_count: usize,
    pub replacements: &'a [WordReplacement],
    pub vague_word_count: usize,
    pub emotion_intensity_mean: f64,
}

// ─────────────────────────── Errors ───────────────────────────

/// Mirrors Swift `ReportError` (`.tooShort`) plus the std-only `.llmUnavailable` for the
/// [`generate`] stub. `Eq` is intentionally omitted: `TooShort.min_sec` is `f64`.
#[derive(Debug, Clone, PartialEq)]
pub enum ReportError {
    TooShort {
        min_sec: f64,
        min_chars: usize,
    },
    /// The LLM `generate()` path is not wired yet (`reqwest` + structured-output caller needed).
    LlmUnavailable,
}

impl core::fmt::Display for ReportError {
    fn fmt(&self, f: &mut core::fmt::Formatter<'_>) -> core::fmt::Result {
        match self {
            ReportError::TooShort { min_sec, min_chars } => write!(
                f,
                "会话过短，至少录制 {} 秒且 {} 字后再分析",
                *min_sec as i64, min_chars
            ),
            ReportError::LlmUnavailable => write!(
                f,
                "LLM 报告生成不可用（reqwest + 结构化输出未接入；离线路径可用）"
            ),
        }
    }
}

impl std::error::Error for ReportError {}

// ─────────────────────────── StatsAggregator (Swift: StatsAggregator in Scoring.swift) ───────────────────────────

/// Aggregate [`LocalStats`] from a finished session. Mirrors Swift
/// `StatsAggregator.aggregate(segments:fillerCount:repetitionCount:vagueWordCount:emotionIntensityMean:)`.
pub fn aggregate(inputs: &ReportInputs<'_>) -> LocalStats {
    let text: String = inputs
        .segments
        .iter()
        .map(|s| s.effective_text.as_str())
        .collect();
    let duration_sec = match (inputs.segments.first(), inputs.segments.last()) {
        (Some(first), Some(last)) if last.end_ms > first.start_ms => {
            (last.end_ms - first.start_ms) as f64 / 1000.0
        }
        _ => 0.0,
    };
    let char_count = text.chars().count();
    let word_count = atoms_of(&text).len();
    // Sentence-length stddev over linguistic sentences across all segments (Swift parity).
    let lens: Vec<usize> = inputs
        .segments
        .iter()
        .flat_map(|s| LinguisticSentences::all(&s.effective_text))
        .map(|sent| sent.chars().count())
        .collect();
    let sentence_length_std = sentence_length_stddev(&lens);
    LocalStats::new(
        duration_sec,
        char_count,
        word_count,
        inputs.filler_hits.len(),
        inputs.repetition_count,
        inputs.vague_word_count,
        sentence_length_std,
        inputs.emotion_intensity_mean,
    )
}

// ─────────────────────────── Offline report (Swift: ReportGenerator.makeOffline) ───────────────────────────

/// Build an offline / no-key report: local sections filled, LLM-only sections `None` (except
/// `behavior_patterns` and `next_practice_focus`, which the offline heuristics CAN fill).
/// Mirrors Swift `ReportGenerator.makeOffline(inputs:now:engineId:)`.
pub fn make_offline_report(inputs: &ReportInputs<'_>, now: i64) -> Report {
    let stats = aggregate(inputs);
    let data_stats = make_data_stats(&stats, inputs);
    let scores = Scoring::offline_scores(&stats);
    let positioning = offline_positioning(&scores);
    Report {
        total_score: scores.total.round() as i64,
        positioning,
        highlights: offline_highlights(inputs),
        per_sentence_rewrites: Vec::new(),
        word_replacements: inputs
            .replacements
            .iter()
            .map(|r| ReportWordReplacement {
                original: r.original.clone(),
                suggestions: r.suggestions.clone(),
            })
            .collect(),
        behavior_patterns: offline_behavior(inputs, &stats),
        persuasion_structure: None,
        data_stats,
        emotional_tone: None,
        scoring: ReportScoring {
            clarity: scores.clarity,
            precision: scores.precision,
            structure: scores.structure,
            engagement: scores.engagement,
            pace: scores.pace,
        },
        next_practice_focus: Some(offline_next_practice(&scores)),
        model_id: None,
        schema_version: SCHEMA_VERSION.to_string(),
        generated_at_ms: now,
        offline: true,
    }
}

/// TODO(reqwest): LLM report generation — mirrors Swift `ReportGenerator.generate(inputs:provider:apiKey:now:)`.
///
/// The full path: aggregate stats → compact long transcripts → structured-output LLM call → decode →
/// LOCALLY overwrite `data_stats` + [`recompute_total`] from published weights. Needs the `reqwest`
/// crate + the structured-output caller from [`crate::llm`]. Until crates.io is reachable, only the
/// offline path ([`make_offline_report`]) is implemented; this stub returns [`ReportError::LlmUnavailable`].
pub fn generate(
    _inputs: &ReportInputs<'_>,
    _model_id: &str,
    _now: i64,
) -> Result<Report, ReportError> {
    Err(ReportError::LlmUnavailable)
}

// ─────────────────────────── Published-weight total (Swift: recomputeTotal) ───────────────────────────

/// Recompute `total_score` from the published 5-dim weights. The SAME formula online and offline;
/// the LLM's subscores are funneled through here so the total is always comparable across models
/// (ARCHITECTURE.md §8.4 / §12 risk #9). Mirrors Swift `ReportGenerator.recomputeTotal(scoring:)`.
pub fn recompute_total(scoring: &ReportScoring) -> i64 {
    let w = Scoring::WEIGHTS;
    let total = 100.0
        * (w.clarity * scoring.clarity
            + w.precision * scoring.precision
            + w.structure * scoring.structure
            + w.engagement * scoring.engagement
            + w.pace * scoring.pace);
    total.round() as i64
}

// ─────────────────────────── Data stats (Swift: makeDataStats) ───────────────────────────

/// Build the always-locally-computed [`ReportDataStats`]. Mirrors Swift
/// `ReportGenerator.makeDataStats(stats:inputs:)`. `expression_density` is the non-filler,
/// non-vague share of word tokens.
pub fn make_data_stats(stats: &LocalStats, inputs: &ReportInputs<'_>) -> ReportDataStats {
    let denom = (stats.word_count as f64).max(1.0);
    let non_content = (inputs.filler_hits.len() + inputs.vague_word_count) as f64;
    let density = (stats.word_count as f64 - non_content).max(0.0) / denom;
    ReportDataStats {
        duration_sec: stats.duration_sec,
        char_count: stats.char_count,
        word_count: stats.word_count,
        speech_rate_chars_per_min: Scoring::chars_per_min(stats),
        speech_rate_wpm: Scoring::wpm(stats),
        filler_count: inputs.filler_hits.len(),
        repetition_count: inputs.repetition_count,
        vague_word_count: inputs.vague_word_count,
        expression_density: density,
    }
}

// ─────────────────────────── Offline heuristics (Swift private helpers) ───────────────────────────

/// Mirrors Swift `offlinePositioning(scores:)` — picks the worst penalty bucket and wraps it in the
/// "离线快速评估" framing.
fn offline_positioning(scores: &crate::scoring::OfflineScores) -> String {
    let p = scores.penalties;
    // Swift: [("填充词与笼统词", max(filler,vague)), ("重复", repetition), ("句子节奏", variance), ("语速", pace)]
    //       .max(by: { $0.1 < $1.1 })?.0
    let candidates: [(&str, f64); 4] = [
        ("填充词与笼统词", p.filler.max(p.vague)),
        ("重复", p.repetition),
        ("句子节奏", p.variance),
        ("语速", p.pace),
    ];
    let worst = candidates
        .iter()
        .max_by(|a, b| a.1.partial_cmp(&b.1).unwrap_or(std::cmp::Ordering::Equal))
        .map(|(label, _)| *label);
    format!(
        "一个有潜力的表达者，当前主要被{}拖了后腿；这是离线快速评估，连接 AI 可获得更细致分析。",
        worst.unwrap_or("细节")
    )
}

/// Mirrors Swift `offlineBehavior(inputs:stats:)`. The offline path CAN fill behavior_patterns via
/// the temporal-phase heuristic + per-min filler rate.
fn offline_behavior(
    inputs: &ReportInputs<'_>,
    stats: &LocalStats,
) -> Option<ReportBehaviorPatterns> {
    let by_word = bucket_fillers_by_word(inputs.filler_hits);
    let peak_phase = peak_filler_phase(inputs);
    let pattern = ReportFillerPattern {
        count: inputs.filler_hits.len(),
        per_min: Scoring::filler_rate_per_min(stats),
        peak_when: peak_phase,
        by_word,
    };
    let directness_score = (Scoring::offline_scores(stats).precision * 100.0).round() as i64;
    Some(ReportBehaviorPatterns {
        filler: pattern,
        avoidance: "（离线模式：需 AI 分析回避/间接表达模式）".to_string(),
        hesitation: "（离线模式：需 AI 分析犹豫模式）".to_string(),
        directness_score: directness_score.clamp(0, 100),
    })
}

/// Mirrors Swift `peakFillerPhase(inputs:)` — temporal-phase heuristic (开场 / 展开 / 收尾) for
/// when fillers burst most.
fn peak_filler_phase(inputs: &ReportInputs<'_>) -> String {
    let n = inputs.segments.len();
    if n == 0 {
        return "（数据不足）".to_string();
    }
    if n < 3 {
        return "全程".to_string();
    }
    let cuts = [n / 3, 2 * n / 3];
    let mut phase_counts = [0usize; 3];
    for (idx, seg) in inputs.segments.iter().enumerate() {
        let phase = if idx < cuts[0] {
            0
        } else if idx < cuts[1] {
            1
        } else {
            2
        };
        phase_counts[phase] += inputs
            .filler_hits
            .iter()
            .filter(|h| h.segment_id == seg.id)
            .count();
    }
    let labels = ["开场", "展开", "收尾"];
    // Swift: firstIndex(of: phaseCounts.max()) — first-wins on ties.
    let max_val = *phase_counts.iter().max().unwrap_or(&0);
    let max_idx = phase_counts.iter().position(|&v| v == max_val).unwrap_or(0);
    format!("{}阶段较多", labels[max_idx])
}

/// Mirrors Swift `offlineHighlights(inputs:)` — the opening sentence is a candidate "hook".
fn offline_highlights(inputs: &ReportInputs<'_>) -> Vec<ReportHighlight> {
    let first = match inputs.segments.first() {
        Some(s) => s,
        None => return Vec::new(),
    };
    let first_sentence = match LinguisticSentences::first(&first.effective_text) {
        Some(s) => s,
        None => return Vec::new(),
    };
    let opener: String = first_sentence.chars().take(60).collect();
    if opener.is_empty() {
        return Vec::new();
    }
    vec![ReportHighlight {
        type_: "hook".to_string(),
        quote: opener,
        reason: "开场首句（自动识别；连接 AI 可获得更准的亮点分析）".to_string(),
    }]
}

/// Mirrors Swift `offlineNextPractice(scores:)` — penalty-driven core direction + actions.
fn offline_next_practice(scores: &crate::scoring::OfflineScores) -> ReportNextPractice {
    let p = scores.penalties;
    let mut actions: Vec<String> = Vec::new();
    let core: String;
    if p.filler >= p.vague && p.filler >= 0.3 {
        core = "减少填充词：思想卡顿时停下来不说话，而不是用「然后/就是」填补。".to_string();
        actions.push("录前设定一句口头禅替代：把「然后」换成停顿。".to_string());
    } else if p.vague >= 0.3 {
        core = "提升用词精确度：把笼统词换成更具体的表达。".to_string();
        actions.push("自检每个「想/很多/厉害」，尝试给出更精确的同义词。".to_string());
    } else if p.variance >= 0.3 {
        core = "改善句子节奏：长句拆短，长短交替。".to_string();
    } else if p.pace >= 0.3 {
        core = "调整语速至 200-300 字/分钟的舒适区间。".to_string();
    } else {
        core = "保持当前节奏，继续打磨结构与例证。".to_string();
    }
    if actions.is_empty() {
        actions = vec!["下次录音时专注执行核心方向。".to_string()];
    }
    ReportNextPractice {
        core_direction: core,
        actions,
    }
}

/// Count filler hits per word. (Swift: `Dictionary(grouping:by:).mapValues { $0.count }`.)
fn bucket_fillers_by_word(hits: &[FillerHit]) -> HashMap<String, usize> {
    let mut m: HashMap<String, usize> = HashMap::new();
    for h in hits {
        *m.entry(h.word.clone()).or_insert(0) += 1;
    }
    m
}

// ─────────────────────────── Markdown export (Swift: MarkdownExporter) ───────────────────────────

/// Render a [`Report`] (+ optional transcript + title) to Markdown. Pure function, fully testable.
/// Mirrors Swift `MarkdownExporter.render(report:transcript:title:)` and its section headers
/// (总评 / 亮点 / 逐句分析 / 词汇替换建议 / 行为模式分析 / 说服力结构 / 情感色彩 / 数据 /
/// 五维评分 / 下次练习重点 / 逐字稿).
pub struct MarkdownExporter;

impl MarkdownExporter {
    pub fn render(report: &Report, transcript: Option<&str>, title: &str) -> String {
        let mut lines: Vec<String> = Vec::new();
        lines.push(format!("# {title}"));
        lines.push(String::new());
        let model = report.model_id.clone().unwrap_or_else(|| {
            if report.offline {
                "离线".to_string()
            } else {
                "未知".to_string()
            }
        });
        let offline_suffix = if report.offline {
            " · 离线模式"
        } else {
            ""
        };
        lines.push(format!(
            "> 生成时间：{} · 模型：{} · schema {}{}",
            format_timestamp_ms(report.generated_at_ms),
            model,
            report.schema_version,
            offline_suffix
        ));
        lines.push(String::new());

        lines.push("## 总评".to_string());
        lines.push(String::new());
        lines.push(format!("**评分：{} / 100**", report.total_score));
        lines.push(String::new());
        lines.push(report.positioning.clone());
        lines.push(String::new());

        if !report.highlights.is_empty() {
            lines.push("## 亮点".to_string());
            lines.push(String::new());
            for h in &report.highlights {
                lines.push(format!("- **[{}]** “{}” — {}", h.type_, h.quote, h.reason));
            }
            lines.push(String::new());
        }

        if !report.per_sentence_rewrites.is_empty() {
            lines.push("## 逐句分析".to_string());
            lines.push(String::new());
            for r in &report.per_sentence_rewrites {
                lines.push(format!("- 原文：{}", r.original));
                lines.push(format!("  - 改写：{}", r.rewrite));
                lines.push(format!("  - 原因：{}", r.reason));
            }
            lines.push(String::new());
        }

        if !report.word_replacements.is_empty() {
            lines.push("## 词汇替换建议".to_string());
            lines.push(String::new());
            for w in &report.word_replacements {
                lines.push(format!("- {} → {}", w.original, w.suggestions.join(" / ")));
            }
            lines.push(String::new());
        }

        if let Some(bp) = &report.behavior_patterns {
            lines.push("## 行为模式分析".to_string());
            lines.push(String::new());
            let by_word_str = sorted_by_word_string(&bp.filler.by_word);
            lines.push(format!(
                "- 填充词：{} 次（约 {:.1}/分钟），{}。分词：{}",
                bp.filler.count, bp.filler.per_min, bp.filler.peak_when, by_word_str
            ));
            lines.push(format!("- 回避/间接表达：{}", bp.avoidance));
            lines.push(format!("- 犹豫模式：{}", bp.hesitation));
            lines.push(format!("- 直接性评分：{} / 100", bp.directness_score));
            lines.push(String::new());
        }

        if let Some(ps) = &report.persuasion_structure {
            lines.push("## 说服力结构".to_string());
            lines.push(String::new());
            lines.push(format!("- 主题：{}", ps.topic));
            lines.push(format!(
                "- 钩子：{} · 核心观点：{}",
                check(ps.has_hook),
                ps.core_point
            ));
            lines.push(format!(
                "- 论据：{} · 号召性收尾：{}",
                check(ps.has_argument),
                check(ps.has_cta)
            ));
            lines.push(format!("- 点评：{}", ps.note));
            lines.push(String::new());
        }

        if let Some(tone) = &report.emotional_tone {
            lines.push("## 情感色彩".to_string());
            lines.push(String::new());
            lines.push(format!(
                "- 主导：{} · {}",
                tone.dominant_categories.join("、"),
                tone.polarity_balance
            ));
            lines.push(format!("- 证据：{}", tone.evidence));
            lines.push(String::new());
        }

        lines.push("## 数据".to_string());
        lines.push(String::new());
        let d = &report.data_stats;
        lines.push(format!("- 总时长：{:.0} 秒", d.duration_sec));
        lines.push(format!(
            "- 总字数：{} · 词数：{}",
            d.char_count, d.word_count
        ));
        lines.push(format!(
            "- 语速：{:.0} 字/分钟（{:.0} wpm）",
            d.speech_rate_chars_per_min, d.speech_rate_wpm
        ));
        lines.push(format!(
            "- 填充词 {} · 重复 {} · 笼统词 {}",
            d.filler_count, d.repetition_count, d.vague_word_count
        ));
        lines.push(format!("- 表达密度：{:.2}", d.expression_density));
        lines.push(String::new());

        lines.push("## 五维评分".to_string());
        lines.push(String::new());
        let s = &report.scoring;
        lines.push(format!(
            "- 清晰 {} · 精炼 {} · 结构 {} · 感染力 {} · 节奏 {}",
            pct(s.clarity),
            pct(s.precision),
            pct(s.structure),
            pct(s.engagement),
            pct(s.pace)
        ));
        lines.push(String::new());

        if let Some(next) = &report.next_practice_focus {
            lines.push("## 下次练习重点".to_string());
            lines.push(String::new());
            lines.push(format!("**核心方向：{}**", next.core_direction));
            lines.push(String::new());
            for a in &next.actions {
                lines.push(format!("- {a}"));
            }
            lines.push(String::new());
        }

        if let Some(t) = transcript {
            if !t.is_empty() {
                lines.push("## 逐字稿".to_string());
                lines.push(String::new());
                lines.push("```text".to_string());
                lines.push(t.to_string());
                lines.push("```".to_string());
                lines.push(String::new());
            }
        }

        lines.join("\n")
    }
}

fn check(b: bool) -> &'static str {
    if b {
        "✅"
    } else {
        "❌"
    }
}

fn pct(x: f64) -> String {
    format!("{}%", (x * 100.0).round() as i64)
}

/// Deterministic `word ×n` join (keys sorted) so the rendered line is stable across runs.
fn sorted_by_word_string(by_word: &HashMap<String, usize>) -> String {
    let mut entries: Vec<(&String, &usize)> = by_word.iter().collect();
    entries.sort_by(|a, b| a.0.cmp(b.0));
    entries
        .iter()
        .map(|(k, v)| format!("{k} ×{v}"))
        .collect::<Vec<_>>()
        .join("、")
}

/// Format unix-ms as `YYYY-MM-DD HH:MM` in **UTC** (std-only: no `chrono` / timezone db). The Swift
/// original uses local time via `DateFormatter`; UTC is the documented std-only substitute — swap
/// for `chrono` at the FFI boundary if local-time parity is required.
fn format_timestamp_ms(ms: i64) -> String {
    let total_secs = ms / 1000;
    let days = total_secs.div_euclid(86_400);
    let rem = total_secs.rem_euclid(86_400);
    let (y, m, d) = civil_from_days(days);
    let hh = rem / 3600;
    let mm = (rem % 3600) / 60;
    format!("{y:04}-{m:02}-{d:02} {hh:02}:{mm:02}")
}

/// Civil date from days-since-Unix-epoch (Howard Hinnant's algorithm). Returns `(year, month, day)`.
fn civil_from_days(z: i64) -> (i64, u32, u32) {
    let z = z + 719_468;
    let era = if z >= 0 { z } else { z - 146_096 } / 146_097;
    let doe = z - era * 146_097; // [0, 146096]
    let yoe = (doe - doe / 1460 + doe / 36524 - doe / 146_096) / 365; // [0, 399]
    let y = yoe + era * 400;
    let doy = doe - (365 * yoe + yoe / 4 - yoe / 100); // [0, 365]
    let mp = (5 * doy + 2) / 153; // [0, 11]
    let d = (doy - (153 * mp + 2) / 5 + 1) as u32; // [1, 31]
    let m = if mp < 10 { mp + 3 } else { mp - 9 } as u32; // [1, 12]
    (if m <= 2 { y + 1 } else { y }, m, d)
}

// ─────────────────────────── Report JSON schema (Swift: ReportSchema.schema) ───────────────────────────

/// The report JSON Schema (draft-07) sent to the LLM structured-output call. Mirrors Swift
/// `ReportSchema.schema` (built programmatically there); here authored as a literal so it stays
/// std-only (no `Schema` encoder). `data_stats` is requested from the LLM but LOCALLY overwritten
/// afterwards (source of truth for numbers).
pub const SCHEMA: &str = r#"{
  "$schema": "http://json-schema.org/draft-07/schema#",
  "title": "report",
  "type": "object",
  "additionalProperties": false,
  "required": ["total_score", "positioning", "highlights", "per_sentence_rewrites", "word_replacements", "behavior_patterns", "persuasion_structure", "data_stats", "emotional_tone", "scoring", "next_practice_focus"],
  "properties": {
    "total_score": { "type": "integer", "description": "0-100 总分", "minimum": 0, "maximum": 100 },
    "positioning": { "type": "string", "description": "一句定位" },
    "highlights": {
      "type": "array",
      "description": "亮点；可为空数组",
      "items": {
        "type": "object",
        "additionalProperties": false,
        "required": ["type", "quote", "reason"],
        "properties": {
          "type": { "type": "string", "enum": ["hook", "example", "authority", "contrast", "structure", "rhetoric", "other"] },
          "quote": { "type": "string" },
          "reason": { "type": "string" }
        }
      }
    },
    "per_sentence_rewrites": {
      "type": "array",
      "description": "逐句拆解；可为空数组",
      "items": {
        "type": "object",
        "additionalProperties": false,
        "required": ["original", "rewrite", "reason"],
        "properties": {
          "original": { "type": "string" },
          "rewrite": { "type": "string" },
          "reason": { "type": "string" }
        }
      }
    },
    "word_replacements": {
      "type": "array",
      "description": "所有可替换的笼统词",
      "items": {
        "type": "object",
        "additionalProperties": false,
        "required": ["original", "suggestions"],
        "properties": {
          "original": { "type": "string" },
          "suggestions": { "type": "array", "minItems": 1, "items": { "type": "string" } }
        }
      }
    },
    "behavior_patterns": {
      "type": "object",
      "additionalProperties": false,
      "required": ["filler", "avoidance", "hesitation", "directness_score"],
      "properties": {
        "filler": {
          "type": "object",
          "additionalProperties": false,
          "required": ["count", "per_min", "peak_when", "by_word"],
          "properties": {
            "count": { "type": "integer" },
            "per_min": { "type": "number" },
            "peak_when": { "type": "string" },
            "by_word": { "type": "object", "additionalProperties": { "type": "integer" } }
          }
        },
        "avoidance": { "type": "string" },
        "hesitation": { "type": "string" },
        "directness_score": { "type": "integer", "minimum": 0, "maximum": 100 }
      }
    },
    "persuasion_structure": {
      "type": "object",
      "additionalProperties": false,
      "required": ["topic", "has_hook", "core_point", "has_argument", "has_cta", "note"],
      "properties": {
        "topic": { "type": "string" },
        "has_hook": { "type": "boolean" },
        "core_point": { "type": "string" },
        "has_argument": { "type": "boolean" },
        "has_cta": { "type": "boolean" },
        "note": { "type": "string" }
      }
    },
    "data_stats": {
      "type": "object",
      "additionalProperties": false,
      "required": ["duration_sec", "char_count", "word_count", "speech_rate_chars_per_min", "speech_rate_wpm", "filler_count", "repetition_count", "vague_word_count", "expression_density"],
      "properties": {
        "duration_sec": { "type": "number" },
        "char_count": { "type": "integer" },
        "word_count": { "type": "integer" },
        "speech_rate_chars_per_min": { "type": "number" },
        "speech_rate_wpm": { "type": "number" },
        "filler_count": { "type": "integer" },
        "repetition_count": { "type": "integer" },
        "vague_word_count": { "type": "integer" },
        "expression_density": { "type": "number" }
      }
    },
    "emotional_tone": {
      "type": "object",
      "additionalProperties": false,
      "required": ["dominant_categories", "polarity_balance", "evidence"],
      "properties": {
        "dominant_categories": { "type": "array", "maxItems": 3, "items": { "type": "string" } },
        "polarity_balance": { "type": "string" },
        "evidence": { "type": "string" }
      }
    },
    "scoring": {
      "type": "object",
      "additionalProperties": false,
      "required": ["clarity", "precision", "structure", "engagement", "pace"],
      "properties": {
        "clarity": { "type": "number", "description": "0-1" },
        "precision": { "type": "number", "description": "0-1" },
        "structure": { "type": "number", "description": "0-1" },
        "engagement": { "type": "number", "description": "0-1" },
        "pace": { "type": "number", "description": "0-1" }
      }
    },
    "next_practice_focus": {
      "type": "object",
      "additionalProperties": false,
      "required": ["core_direction", "actions"],
      "properties": {
        "core_direction": { "type": "string" },
        "actions": { "type": "array", "minItems": 1, "items": { "type": "string" } }
      }
    }
  }
}"#;

// ─────────────────────────── tests ───────────────────────────

#[cfg(test)]
mod tests {
    use super::*;
    use crate::fillers::FillerHit;
    use crate::fillers::FillerKind;

    fn sample_segment() -> ReportSegment {
        ReportSegment {
            id: "seg-1".to_string(),
            effective_text: "我觉得这个产品真的很好用，值得购买。".to_string(),
            start_ms: 0,
            end_ms: 90_000,
        }
    }

    fn sample_inputs<'a>(
        segments: &'a [ReportSegment],
        replacements: &'a [WordReplacement],
    ) -> ReportInputs<'a> {
        ReportInputs {
            segments,
            filler_hits: &[],
            repetition_count: 0,
            replacements,
            vague_word_count: 0,
            emotion_intensity_mean: 0.0,
        }
    }

    /// Mirror of the offline-report contract: total_score ∈ 0..=100, word_replacements carried
    /// through, and offline=true (LLM-only sections nil where the heuristic can't fill them).
    #[test]
    fn offline_report_total_in_range_and_replacements_populated() {
        let segs = [sample_segment()];
        let replacements = [WordReplacement {
            original: "厉害".to_string(),
            suggestions: vec!["强大".to_string(), "高效".to_string()],
            segment_id: None,
            timestamp_ms: 0,
        }];
        let inputs = sample_inputs(&segs, &replacements);
        let report = make_offline_report(&inputs, 1_700_000_000_000);

        assert!(
            (0..=100).contains(&report.total_score),
            "total_score out of range: {}",
            report.total_score
        );
        assert!(report.offline);
        assert_eq!(report.schema_version, SCHEMA_VERSION);
        assert_eq!(report.generated_at_ms, 1_700_000_000_000);
        // LLM-only sections the offline heuristic CANNOT fill stay None.
        assert!(report.persuasion_structure.is_none());
        assert!(report.emotional_tone.is_none());
        // The two the offline heuristic DOES fill are present.
        assert!(report.behavior_patterns.is_some());
        assert!(report.next_practice_focus.is_some());
        // word_replacements carried through 1:1.
        assert_eq!(report.word_replacements.len(), 1);
        assert_eq!(report.word_replacements[0].original, "厉害");
        assert_eq!(
            report.word_replacements[0].suggestions,
            vec!["强大".to_string(), "高效".to_string()]
        );
    }

    /// MarkdownExporter output contains the title header and the mandated section headers.
    #[test]
    fn markdown_contains_title_and_mandated_headers() {
        let segs = [sample_segment()];
        let inputs = sample_inputs(&segs, &[]);
        let report = make_offline_report(&inputs, 1_700_000_000_000);
        let md = MarkdownExporter::render(&report, Some("这是逐字稿内容"), "测试报告");
        assert!(md.contains("# 测试报告"), "missing title header");
        assert!(md.contains("总评"), "missing 总评");
        assert!(md.contains("数据"), "missing 数据");
        assert!(md.contains("下次练习重点"), "missing 下次练习重点");
        // Transcript section appears when a transcript is supplied.
        assert!(md.contains("逐字稿"));
        assert!(md.contains("这是逐字稿内容"));
    }

    /// recompute_total mirrors the published 5-dim weighted formula (0.25/0.25/0.20/0.15/0.15).
    #[test]
    fn recompute_total_matches_formula() {
        let perfect = ReportScoring {
            clarity: 1.0,
            precision: 1.0,
            structure: 1.0,
            engagement: 1.0,
            pace: 1.0,
        };
        assert_eq!(recompute_total(&perfect), 100);
        let zero = ReportScoring {
            clarity: 0.0,
            precision: 0.0,
            structure: 0.0,
            engagement: 0.0,
            pace: 0.0,
        };
        assert_eq!(recompute_total(&zero), 0);
        // Hand check: 0.5 across all five → 50.
        let half = ReportScoring {
            clarity: 0.5,
            precision: 0.5,
            structure: 0.5,
            engagement: 0.5,
            pace: 0.5,
        };
        assert_eq!(recompute_total(&half), 50);
    }

    /// The LLM `generate()` stub is unavailable until reqwest is wired (offline path is the
    /// substitute).
    #[test]
    fn llm_generate_is_unavailable_stub() {
        let segs = [sample_segment()];
        let inputs = sample_inputs(&segs, &[]);
        let res = generate(&inputs, "test-model", 0);
        assert!(matches!(res, Err(ReportError::LlmUnavailable)));
    }

    /// `make_data_stats` reflects inputs (filler/repetition/vague counts) and computes density.
    #[test]
    fn make_data_stats_reflects_inputs() {
        let segs = [ReportSegment {
            id: "seg-1".to_string(),
            effective_text: "然后然后然后".to_string(), // 6 chars; jieba → 3 word atoms (然后/然后/然后)
            start_ms: 0,
            end_ms: 60_000,
        }];
        let hits = vec![FillerHit {
            session_id: "s".into(),
            segment_id: "seg-1".into(),
            word: "然后".into(),
            kind: FillerKind::Discourse,
            timestamp_ms: 60_000,
        }];
        let inputs = ReportInputs {
            segments: &segs,
            filler_hits: &hits,
            repetition_count: 2,
            replacements: &[],
            vague_word_count: 1,
            emotion_intensity_mean: 0.0,
        };
        let stats = aggregate(&inputs);
        let ds = make_data_stats(&stats, &inputs);
        assert_eq!(ds.filler_count, 1);
        assert_eq!(ds.repetition_count, 2);
        assert_eq!(ds.vague_word_count, 1);
        assert_eq!(ds.char_count, 6);
        // jieba segments 然后然后然后 into 3 word atoms → word_count = 3.
        assert_eq!(ds.word_count, 3);
        // density = (word_count - (filler + vague)) / word_count = (3 - (1+1)) / 3 = 1/3
        assert!((ds.expression_density - (1.0 / 3.0)).abs() < 1e-9);
    }

    /// `peak_filler_phase` returns 全程 when fewer than 3 segments, and a phase label otherwise.
    #[test]
    fn peak_filler_phase_phases() {
        // < 3 segments → 全程
        let segs = [ReportSegment {
            id: "a".into(),
            effective_text: "x".into(),
            start_ms: 0,
            end_ms: 1,
        }];
        let inputs = ReportInputs {
            segments: &segs,
            filler_hits: &[],
            repetition_count: 0,
            replacements: &[],
            vague_word_count: 0,
            emotion_intensity_mean: 0.0,
        };
        assert_eq!(peak_filler_phase(&inputs), "全程");

        // 3 segments, fillers concentrated in the last → 收尾阶段较多
        let segs3 = [
            ReportSegment {
                id: "a".into(),
                effective_text: "x".into(),
                start_ms: 0,
                end_ms: 1,
            },
            ReportSegment {
                id: "b".into(),
                effective_text: "y".into(),
                start_ms: 1,
                end_ms: 2,
            },
            ReportSegment {
                id: "c".into(),
                effective_text: "z".into(),
                start_ms: 2,
                end_ms: 3,
            },
        ];
        let hits = vec![FillerHit {
            session_id: "s".into(),
            segment_id: "c".into(),
            word: "然后".into(),
            kind: FillerKind::Discourse,
            timestamp_ms: 3,
        }];
        let inputs3 = ReportInputs {
            segments: &segs3,
            filler_hits: &hits,
            repetition_count: 0,
            replacements: &[],
            vague_word_count: 0,
            emotion_intensity_mean: 0.0,
        };
        let phase = peak_filler_phase(&inputs3);
        assert!(
            phase.ends_with("阶段较多"),
            "expected a phase label ending in 阶段较多, got {phase}"
        );
    }

    /// `format_timestamp_ms` formats the Unix epoch cleanly (UTC).
    #[test]
    fn timestamp_epoch_formats() {
        assert_eq!(format_timestamp_ms(0), "1970-01-01 00:00");
        // 1_700_000_000_000 ms → 2023-11-14 22:13:20 UTC; the format is HH:MM (Swift parity).
        assert_eq!(format_timestamp_ms(1_700_000_000_000), "2023-11-14 22:13");
    }

    /// SCHEMA is valid JSON and names every required top-level field from the Swift schema.
    #[test]
    fn schema_is_valid_json_with_required_fields() {
        // std-only JSON parse sanity: balanced braces + required keys present.
        for key in [
            "total_score",
            "positioning",
            "highlights",
            "per_sentence_rewrites",
            "word_replacements",
            "behavior_patterns",
            "persuasion_structure",
            "data_stats",
            "emotional_tone",
            "scoring",
            "next_practice_focus",
        ] {
            let needle = format!("\"{key}\"");
            assert!(
                SCHEMA.contains(&needle),
                "SCHEMA missing required key {key}"
            );
        }
        // Brace balance as a cheap well-formedness proxy (serde_json replaces this at the boundary).
        let opens = SCHEMA.chars().filter(|&c| c == '{').count();
        let closes = SCHEMA.chars().filter(|&c| c == '}').count();
        assert_eq!(
            opens, closes,
            "SCHEMA brace balance: {opens} {{ vs {closes} }}"
        );
    }
}
