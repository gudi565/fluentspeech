import Foundation

// ARCHITECTURE.md §8.4 — published scoring weights; the SAME formula is used online (LLM subscores
// when available) and offline (local proxies). `data_stats` is always locally overwritten; LLM
// numbers are advisory. Ideal Mandarin pace band: 200–300 chars/min.

public struct LocalStats: Sendable, Equatable {
    public let durationSec: Double
    public let charCount: Int
    public let wordCount: Int            // NLTokenizer atom count
    public let fillerCount: Int
    public let repetitionCount: Int
    public let vagueWordCount: Int
    public let sentenceLengthStd: Double
    public let emotionIntensityMean: Double  // 0 if no lexicon; scale 0–9

    public init(durationSec: Double, charCount: Int, wordCount: Int, fillerCount: Int,
                repetitionCount: Int, vagueWordCount: Int, sentenceLengthStd: Double,
                emotionIntensityMean: Double = 0) {
        self.durationSec = durationSec; self.charCount = charCount; self.wordCount = wordCount
        self.fillerCount = fillerCount; self.repetitionCount = repetitionCount
        self.vagueWordCount = vagueWordCount; self.sentenceLengthStd = sentenceLengthStd
        self.emotionIntensityMean = emotionIntensityMean
    }
}

public struct PenaltyCurves: Sendable, Equatable {
    public let filler: Double
    public let repetition: Double
    public let vague: Double
    public let pace: Double
    public let variance: Double
}

public struct OfflineScores: Sendable, Equatable {
    public let clarity: Double       // 1 - vaguePenalty
    public let precision: Double     // 1 - fillerPenalty
    public let structure: Double     // 1 - variancePenalty
    public let engagement: Double    // emotionIntensityMean / 9
    public let pace: Double          // 1 - pacePenalty
    public let total: Double         // 0–100
    public let penalties: PenaltyCurves
}

public enum Scoring {
    public static let weights = (clarity: 0.25, precision: 0.25, structure: 0.20, engagement: 0.15, pace: 0.15)
    public static let idealCharsPerMin: Double = 250
    public static let minSessionSec: Double = 60
    public static let minSessionChars: Int = 150

    public static func clamp(_ x: Double, _ lo: Double = 0, _ hi: Double = 1) -> Double {
        Swift.min(Swift.max(x, lo), hi)
    }

    public static func charsPerMin(_ s: LocalStats) -> Double {
        s.durationSec > 0 ? Double(s.charCount) / s.durationSec * 60 : 0
    }
    public static func wpm(_ s: LocalStats) -> Double {
        s.durationSec > 0 ? Double(s.wordCount) / s.durationSec * 60 : 0
    }
    public static func fillerRatePerMin(_ s: LocalStats) -> Double {
        s.durationSec > 0 ? Double(s.fillerCount) / s.durationSec * 60 : 0
    }

    /// True if the session is long enough to analyze (< 60s OR < 150 chars → refuse).
    public static func isAnalyzable(_ s: LocalStats) -> Bool {
        s.durationSec >= minSessionSec && s.charCount >= minSessionChars
    }

    public static func offlineScores(_ s: LocalStats) -> OfflineScores {
        let fillerPenalty = clamp(fillerRatePerMin(s) / 30)            // 30/min → full penalty
        let repetitionPenalty = clamp(Double(s.repetitionCount) / 10)
        let vagueDenom = max(1.0, Double(s.wordCount))
        let vaguePenalty = clamp(Double(s.vagueWordCount) / vagueDenom / 0.15)
        let pacePenalty = clamp(abs(charsPerMin(s) - idealCharsPerMin) / idealCharsPerMin)
        let variancePenalty = clamp(s.sentenceLengthStd / 20)

        let clarity = 1 - vaguePenalty
        let precision = 1 - fillerPenalty
        let structure = 1 - variancePenalty
        let engagement = clamp(s.emotionIntensityMean / 9)
        let pace = 1 - pacePenalty

        let total = 100 * (
            weights.clarity * clarity +
            weights.precision * precision +
            weights.structure * structure +
            weights.engagement * engagement +
            weights.pace * pace
        )
        return OfflineScores(
            clarity: clarity, precision: precision, structure: structure,
            engagement: engagement, pace: pace, total: total,
            penalties: PenaltyCurves(
                filler: fillerPenalty, repetition: repetitionPenalty, vague: vaguePenalty,
                pace: pacePenalty, variance: variancePenalty
            )
        )
    }
}

// MARK: - Aggregating LocalStats from a finished session

public enum StatsAggregator {
    public static func sentenceLengthStddev(_ segments: [TranscriptSegment]) -> Double {
        let lens = segments.flatMap { LinguisticSentences.all(in: $0.effectiveText) }
            .map { $0.count }
        guard lens.count > 1 else { return 0 }
        let mean = Double(lens.reduce(0, +)) / Double(lens.count)
        let variance = lens.reduce(0.0) { $0 + pow(Double($1) - mean, 2) } / Double(lens.count)
        return variance.squareRoot()
    }

    public static func aggregate(
        segments: [TranscriptSegment],
        fillerCount: Int,
        repetitionCount: Int,
        vagueWordCount: Int,
        emotionIntensityMean: Double = 0
    ) -> LocalStats {
        let text = segments.map { $0.effectiveText }.joined()
        let durationSec: Double = {
            guard let start = segments.first?.startMs, let end = segments.last?.endMs, end > start else { return 0 }
            return Double(end - start) / 1000.0
        }()
        return LocalStats(
            durationSec: durationSec,
            charCount: text.count,
            wordCount: Tokenizer.atoms(of: text).count,
            fillerCount: fillerCount,
            repetitionCount: repetitionCount,
            vagueWordCount: vagueWordCount,
            sentenceLengthStd: sentenceLengthStddev(segments),
            emotionIntensityMean: emotionIntensityMean
        )
    }
}
