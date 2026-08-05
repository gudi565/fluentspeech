import XCTest
@testable import FluentSpeechCore

// Track C (Mac history trend): unit-tests the pure `SessionStats` rate formula plus an integration
// test for `AppDatabase.recentSessionStats` (SQL aggregation + total_score light-extraction + the
// "most recent N re-sorted oldest→newest" ordering contract).

final class SessionStatsTests: XCTestCase {

    // MARK: - Pure rate math (SessionStats.fillerRatePerMin)

    func testFillerRateBasicTwoMinutes() {
        // 6 fillers over 2 min → 3/min.
        XCTAssertEqual(SessionStats.fillerRatePerMin(count: 6, durationSec: 120), 3.0, accuracy: 1e-9)
    }

    func testFillerRateExactlyOneMinute() {
        // 10 fillers over exactly 60 s → 10/min.
        XCTAssertEqual(SessionStats.fillerRatePerMin(count: 10, durationSec: 60), 10.0, accuracy: 1e-9)
    }

    func testFillerRateZeroCountIsZero() {
        XCTAssertEqual(SessionStats.fillerRatePerMin(count: 0, durationSec: 120), 0)
    }

    func testFillerRateZeroDurationIsZeroNeverNaN() {
        // No/invalid duration → 0, even when fillers were recorded (mirrors "0 if no duration").
        XCTAssertEqual(SessionStats.fillerRatePerMin(count: 5, durationSec: 0), 0)
        XCTAssertEqual(SessionStats.fillerRatePerMin(count: 5, durationSec: -10), 0)
    }

    func testFillerRateNeverBlowsUpOnTinyPositiveDuration() {
        // A near-zero positive duration stays finite (epsilon floor prevents div-by-tiny blow-up).
        let r = SessionStats.fillerRatePerMin(count: 1, durationSec: 1e-7)
        XCTAssertTrue(r.isFinite)
    }

    func testSessionStatIsSendableAndEquatable() {
        // Sanity: the row type crosses actor→MainActor and is compared in tests.
        let a = SessionStat(startedAt: 1, fillerCount: 2, durationSec: 60,
                            fillerRatePerMin: 2, totalScore: 50, engineId: "whisper", modelId: nil)
        let b = SessionStat(startedAt: 1, fillerCount: 2, durationSec: 60,
                            fillerRatePerMin: 2, totalScore: 50, engineId: "whisper", modelId: nil)
        XCTAssertEqual(a, b)
        func isSendable<T: Sendable>(_ v: T) {}
        isSendable([a, b])   // compiles only if SessionStat is Sendable
    }

    // MARK: - AppDatabase.recentSessionStats integration

    func testRecentSessionStatsAggregatesDurationRateAndScore() async throws {
        let path = (NSTemporaryDirectory() as NSString).appendingPathComponent("stats-\(UUID().uuidString).sqlite")
        defer { try? FileManager.default.removeItem(atPath: path) }
        let db = try AppDatabase(path: path)

        let s0 = UUID()   // older session
        let s1 = UUID()   // newer session

        // s0: 2-minute duration (0..120000 ms), 4 fillers → 2/min, a saved report scoring 70.
        try await db.createSession(SessionSummary(id: s0, title: "old", startedAt: 1_000, engineId: "whisper"))
        try await db.flushSegment(
            TranscriptSegment(id: UUID(), sessionId: s0, text: "a", startMs: 0, endMs: 120_000, index: 0),
            fillerHits: (0..<4).map { _ in FillerHit(sessionId: s0, segmentId: UUID(), word: "然后",
                                                      kind: .discourse, timestampMs: 1_000) },
            triggers: [], replacements: [], claim: nil)
        try await db.saveReport(s0, report: Self.makeReport(score: 70, modelId: "ggml-small"))

        // s1: 1-minute duration, 0 fillers → 0/min, no report → nil score, model recorded on the row.
        try await db.createSession(SessionSummary(id: s1, title: "new", startedAt: 2_000,
                                                  engineId: "whisper", modelId: "ggml-base"))
        try await db.flushSegment(
            TranscriptSegment(id: UUID(), sessionId: s1, text: "b", startMs: 0, endMs: 60_000, index: 0),
            fillerHits: [], triggers: [], replacements: [], claim: nil)

        let stats = try await db.recentSessionStats(limit: 50)

        // Ordered oldest → newest (chart left-to-right).
        XCTAssertEqual(stats.map { $0.startedAt }, [1_000, 2_000])

        let first = stats[0]
        XCTAssertEqual(first.fillerCount, 4)
        XCTAssertEqual(first.durationSec, 120.0, accuracy: 1e-9)
        XCTAssertEqual(first.fillerRatePerMin, 2.0, accuracy: 1e-9)
        XCTAssertEqual(first.totalScore, 70)              // light-extracted from report JSON
        XCTAssertEqual(first.engineId, "whisper")
        XCTAssertNil(first.modelId)                        // session row had no model; report model is separate

        let second = stats[1]
        XCTAssertEqual(second.fillerCount, 0)
        XCTAssertEqual(second.durationSec, 60.0, accuracy: 1e-9)
        XCTAssertEqual(second.fillerRatePerMin, 0)
        XCTAssertNil(second.totalScore)                    // no report saved
        XCTAssertEqual(second.modelId, "ggml-base")

        // limit caps to the most recent N, still re-sorted ASC.
        let one = try await db.recentSessionStats(limit: 1)
        XCTAssertEqual(one.map { $0.startedAt }, [2_000])
    }

    func testRecentSessionStatsNoSegmentsGivesZeroDurationAndRate() async throws {
        let path = (NSTemporaryDirectory() as NSString).appendingPathComponent("stats-empty-\(UUID().uuidString).sqlite")
        defer { try? FileManager.default.removeItem(atPath: path) }
        let db = try AppDatabase(path: path)
        let s = UUID()
        try await db.createSession(SessionSummary(id: s, title: "bare", startedAt: 5_000, engineId: "apple"))

        let stats = try await db.recentSessionStats(limit: 50)
        XCTAssertEqual(stats.count, 1)
        let row = stats[0]
        XCTAssertEqual(row.durationSec, 0)
        XCTAssertEqual(row.fillerCount, 0)
        XCTAssertEqual(row.fillerRatePerMin, 0)            // not NaN/inf despite zero duration
        XCTAssertNil(row.totalScore)
        XCTAssertEqual(row.engineId, "apple")
    }

    // MARK: - Helpers

    /// Minimal Report with a controllable total_score, so the extractor can be exercised against real
    /// JSONEncoder output (key `"total_score":<int>`).
    private static func makeReport(score: Int, modelId: String?) -> Report {
        Report(
            total_score: score, positioning: "p", highlights: [], per_sentence_rewrites: [],
            word_replacements: [], behavior_patterns: nil, persuasion_structure: nil,
            data_stats: ReportDataStats(duration_sec: 60, char_count: 100, word_count: 50,
                                        speech_rate_chars_per_min: 100, speech_rate_wpm: 50,
                                        filler_count: 0, repetition_count: 0, vague_word_count: 0,
                                        expression_density: 0.5),
            emotional_tone: nil,
            scoring: ReportScoring(clarity: 0.5, precision: 0.5, structure: 0.5, engagement: 0.5, pace: 0.5),
            next_practice_focus: nil, model_id: modelId, schema_version: ReportSchemaVersion.current,
            generated_at_ms: 1, offline: true)
    }
}
