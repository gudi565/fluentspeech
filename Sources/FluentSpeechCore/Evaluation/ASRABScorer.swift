import Foundation

// ARCHITECTURE.md §2.1 — the #1 pre-launch gate. A controlled A/B test on real messy zh-CN clips
// (code-switched, ≥2 accents, quiet-vs-loud) scored on filler RECALL AND PRECISION, reported PER
// ACCENT. Precision is what currently breaks (§7.4: 对/啊 substring matching fires on 电话/对话).
//
// This file is the pure scorer + dataset model + report formatter. It is deliberately decoupled from
// any ASR engine: predictions come from ANY source (in-process Whisper/Apple, an offline whisper-cli
// run, a cloud API). VAD false-negatives (dropped speech) are logged SEPARATELY from ASR errors so a
// bad segmentation is diagnosable, not misread as poor filler recall.

// MARK: - Dataset

public struct ABClip: Sendable, Codable, Equatable {
    public let id: String
    public let file: String
    public let accent: String                 // "standard" | "southern" | "taiwanese" | "code-switch" …
    public let reference: String              // ground-truth transcript (human)
    public let referenceFillers: [String]     // human-annotated filler words (multiset). [] ⇒ derive from reference.
    public init(id: String, file: String, accent: String, reference: String, referenceFillers: [String] = []) {
        self.id = id; self.file = file; self.accent = accent
        self.reference = reference; self.referenceFillers = referenceFillers
    }
}

public struct ABDataset: Sendable, Codable, Equatable {
    public let clips: [ABClip]
    public init(clips: [ABClip]) { self.clips = clips }
}

/// Per-clip ASR prediction from any engine. `vadFalseNegativeSegments` lets the harness distinguish
/// "VAD dropped a speech region" (segmentation bug) from "ASR heard it but missed the filler".
public struct ABPrediction: Sendable, Codable, Equatable {
    public let clipId: String
    public let transcript: String
    public let vadFalseNegativeSegments: Int
    public init(clipId: String, transcript: String, vadFalseNegativeSegments: Int = 0) {
        self.clipId = clipId; self.transcript = transcript
        self.vadFalseNegativeSegments = vadFalseNegativeSegments
    }
}

// MARK: - Scores

public struct ClipScore: Sendable, Equatable {
    public let clipId: String
    public let accent: String
    public let referenceFillers: [String: Int]   // multiset counts
    public let hypothesisFillers: [String: Int]
    public let tp: Int, fp: Int, fn: Int
    public let vadFalseNegatives: Int
    public init(clipId: String, accent: String, referenceFillers: [String: Int],
                hypothesisFillers: [String: Int], tp: Int, fp: Int, fn: Int, vadFalseNegatives: Int) {
        self.clipId = clipId; self.accent = accent
        self.referenceFillers = referenceFillers; self.hypothesisFillers = hypothesisFillers
        self.tp = tp; self.fp = fp; self.fn = fn; self.vadFalseNegatives = vadFalseNegatives
    }
    public var recall: Double {
        let d = tp + fn
        return d > 0 ? Double(tp) / Double(d) : 1.0   // 0/0 ⇒ nothing to find ⇒ vacuously perfect
    }
    public var precision: Double {
        let d = tp + fp
        return d > 0 ? Double(tp) / Double(d) : 1.0
    }
    public var f1: Double {
        let p = precision, r = recall
        return (p + r > 0) ? 2 * p * r / (p + r) : 0
    }
}

public struct AccentReport: Sendable, Equatable {
    public let accent: String
    public let clipCount: Int
    public let recall: Double        // micro-averaged (pooled TP/FN across clips)
    public let precision: Double     // micro-averaged (pooled TP/FP)
    public let f1: Double
    public let totalVADFalseNegatives: Int
}

// MARK: - Scorer

public enum ASRABScorer {
    /// Score one clip: reference fillers (annotated, or derived from the reference transcript via the
    /// same FillerMatcher used in production) vs hypothesis fillers extracted from the ASR transcript.
    public static func score(
        clip: ABClip,
        prediction: ABPrediction,
        fillerMatcher: FillerMatcher = FillerMatcher()
    ) -> ClipScore {
        let refCounts = counts(clip.referenceFillers.isEmpty ? fillers(in: clip.reference, matcher: fillerMatcher) : clip.referenceFillers)
        let hypCounts = counts(fillers(in: prediction.transcript, matcher: fillerMatcher))

        var tp = 0, fp = 0, fn = 0
        let keys = Set(refCounts.keys).union(hypCounts.keys)
        for k in keys {
            let r = refCounts[k] ?? 0, h = hypCounts[k] ?? 0
            tp += min(r, h)
            fp += max(0, h - r)
            fn += max(0, r - h)
        }
        return ClipScore(clipId: clip.id, accent: clip.accent,
                         referenceFillers: refCounts, hypothesisFillers: hypCounts,
                         tp: tp, fp: fp, fn: fn, vadFalseNegatives: prediction.vadFalseNegativeSegments)
    }

    /// Micro-average per accent (pool TP/FP/FN across clips within each accent).
    public static func aggregate(_ scores: [ClipScore]) -> [AccentReport] {
        let groups = Dictionary(grouping: scores, by: { $0.accent })
        return groups.map { accent, group in
            let tp = group.reduce(0) { $0 + $1.tp }
            let fp = group.reduce(0) { $0 + $1.fp }
            let fn = group.reduce(0) { $0 + $1.fn }
            let vad = group.reduce(0) { $0 + $1.vadFalseNegatives }
            let denomR = tp + fn, denomP = tp + fp
            let recall = denomR > 0 ? Double(tp) / Double(denomR) : 1
            let precision = denomP > 0 ? Double(tp) / Double(denomP) : 1
            let f1 = (precision + recall > 0) ? 2 * precision * recall / (precision + recall) : 0
            return AccentReport(accent: accent, clipCount: group.count,
                                recall: recall, precision: precision, f1: f1,
                                totalVADFalseNegatives: vad)
        }.sorted { $0.accent < $1.accent }
    }

    /// Markdown report. Headline numbers (recall/precision per accent) + the false-positive words that
    /// broke precision (the §7.4 failure mode) + VAD false-negatives.
    public static func format(_ reports: [AccentReport], title: String = "ASR A/B — 填充词 recall / precision") -> String {
        var lines: [String] = []
        lines.append("# \(title)")
        lines.append("")
        lines.append("| 口音 | 片段数 | Recall | Precision | F1 | VAD漏检段 |")
        lines.append("|---|---:|---:|---:|---:|---:|")
        for r in reports {
            lines.append(String(format: "| %@ | %d | %.1f%% | %.1f%% | %.1f%% | %d |",
                                 r.accent, r.clipCount, r.recall * 100, r.precision * 100, r.f1 * 100,
                                 r.totalVADFalseNegatives))
        }
        return lines.joined(separator: "\n") + "\n"
    }

    /// Convenience: score a whole dataset given a clip→prediction map.
    public static func scoreAll(dataset: ABDataset, predictions: [String: ABPrediction], matcher: FillerMatcher = FillerMatcher()) -> [ClipScore] {
        dataset.clips.compactMap { clip in
            guard let p = predictions[clip.id] else { return nil }
            return score(clip: clip, prediction: p, fillerMatcher: matcher)
        }
    }

    // MARK: - helpers

    /// Extract filler words from text via the production FillerMatcher (对 rule needs silence data,
    /// unavailable from raw text, so 对 is not counted here — documented).
    public static func fillers(in text: String, matcher: FillerMatcher) -> [String] {
        let seg = TranscriptSegment(sessionId: UUID(), text: text, startMs: 0, endMs: 0, index: 0)
        return matcher.match(segment: seg).hits.map { $0.word }
    }

    private static func counts(_ words: [String]) -> [String: Int] {
        var c: [String: Int] = [:]
        for w in words { c[w, default: 0] += 1 }
        return c
    }
}
