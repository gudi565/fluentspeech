import Foundation

// ARCHITECTURE.md §8.4 / §12 — per-session aggregated stats for the history "am I improving?" trend
// view (HistoryView.TrendView). One row per past session: enough to plot filler-rate and total-score
// over time, plus engine/model so the chart can flag cross-model sessions (不同模型 → 分数不完全可比).

/// One past session's trend-relevant aggregates, produced by `AppDatabase.recentSessionStats`.
/// Sendable so it can cross the AppDatabase actor → MainActor UI boundary; Equatable for tests.
public struct SessionStat: Sendable, Equatable {
    public let startedAt: Int64           // ms epoch (session_record.started_at)
    public let fillerCount: Int           // COUNT(*) of filler_hit_record for the session
    public let durationSec: Double        // max(end_ms) - min(start_ms) over segments; 0 if none
    public let fillerRatePerMin: Double   // fillerCount / duration in min; 0 when durationSec == 0
    public let totalScore: Int?           // parsed from the session's saved report_record JSON; nil if none
    public let engineId: String           // session_record.engine_id ("apple" / "whisper")
    public let modelId: String?           // session_record.model_id (LLM/whisper model, may be nil)

    public init(startedAt: Int64, fillerCount: Int, durationSec: Double,
                fillerRatePerMin: Double, totalScore: Int?, engineId: String, modelId: String?) {
        self.startedAt = startedAt; self.fillerCount = fillerCount; self.durationSec = durationSec
        self.fillerRatePerMin = fillerRatePerMin; self.totalScore = totalScore
        self.engineId = engineId; self.modelId = modelId
    }
}

/// Pure per-session stat math. Kept separate from `AppDatabase` so the rate formula is unit-testable
/// without a SQLite fixture. `AppDatabase.recentSessionStats` delegates rate computation here so the DB
/// layer stays a thin loader and the math has exactly one definition.
public enum SessionStats {
    /// Sub-minute floor so a near-zero positive duration can't blow the rate up toward infinity.
    /// Strictly-positive durations flow through unchanged; exactly-zero / negative durations
    /// short-circuit to 0 (mirrors the "0 if no duration" contract of recentSessionStats).
    public static let epsilonMin: Double = 1e-9

    /// Fillers per minute: `count` filler hits over `durationSec` of transcribed speech.
    /// Returns 0 when the duration is not positive — a session with no transcript must read as 0,
    /// never NaN/inf, so the trend line stays well-behaved at the left edge.
    public static func fillerRatePerMin(count: Int, durationSec: Double) -> Double {
        let durationMin = durationSec / 60.0
        guard durationMin > 0 else { return 0 }
        return Double(count) / Swift.max(durationMin, epsilonMin)
    }
}
