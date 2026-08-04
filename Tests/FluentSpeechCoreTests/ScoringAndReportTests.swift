import XCTest
@testable import FluentSpeechCore

final class ScoringAndReportTests: XCTestCase {
    func testIsAnalyzableThresholds() {
        let short = LocalStats(durationSec: 30, charCount: 80, wordCount: 40, fillerCount: 1,
                               repetitionCount: 0, vagueWordCount: 1, sentenceLengthStd: 5)
        XCTAssertFalse(Scoring.isAnalyzable(short))
        let ok = LocalStats(durationSec: 90, charCount: 400, wordCount: 200, fillerCount: 5,
                            repetitionCount: 1, vagueWordCount: 10, sentenceLengthStd: 8)
        XCTAssertTrue(Scoring.isAnalyzable(ok))
    }

    func testOfflineScoresDeterministicAndBounded() {
        let stats = LocalStats(durationSec: 120, charCount: 500, wordCount: 250, fillerCount: 30,
                               repetitionCount: 2, vagueWordCount: 20, sentenceLengthStd: 12)
        let a = Scoring.offlineScores(stats)
        let b = Scoring.offlineScores(stats)
        XCTAssertEqual(a, b, "offline scoring must be deterministic")
        XCTAssertTrue((0...100).contains(a.total))
        // 30 fillers over 120s = 15/min → filler penalty 0.5 → precision 0.5.
        XCTAssertEqual(a.precision, 0.5, accuracy: 0.001)
    }

    func testPaceAtIdealIsZeroPenalty() {
        // 250 chars/min for 60s = 250 chars.
        let stats = LocalStats(durationSec: 60, charCount: 250, wordCount: 125, fillerCount: 0,
                               repetitionCount: 0, vagueWordCount: 0, sentenceLengthStd: 0)
        XCTAssertEqual(Scoring.charsPerMin(stats), 250, accuracy: 0.001)
        let scores = Scoring.offlineScores(stats)
        XCTAssertEqual(scores.penalties.pace, 0, accuracy: 0.001)
    }

    func testOfflineReportStructureAndExport() {
        let sessionId = UUID()
        let seg = TranscriptSegment(sessionId: sessionId,
                                    text: "你们看我做了个什么东西，其实它就是一个表达训练系统，可以实时反馈你的口头禅。",
                                    startMs: 0, endMs: 90_000, index: 0)
        let inputs = ReportInputs(
            segments: [seg],
            fillerHits: [FillerHit(sessionId: sessionId, segmentId: seg.id, word: "其实", kind: .discourse, timestampMs: 50_000)],
            repetitionCount: 1,
            replacements: [WordReplacement(original: "很多", suggestions: ["大量", "海量"])],
            vagueWordCount: 2
        )
        let report = ReportGenerator.makeOffline(inputs: inputs, now: 1_000, engineId: "whisper")
        XCTAssertTrue(report.offline)
        XCTAssertTrue((0...100).contains(report.total_score))
        XCTAssertFalse(report.data_stats.speech_rate_chars_per_min.isNaN)
        XCTAssertEqual(report.data_stats.filler_count, 1)
        XCTAssertEqual(report.word_replacements.first?.original, "很多")
        XCTAssertNotNil(report.behavior_patterns)
        XCTAssertNotNil(report.next_practice_focus)

        // data_stats + total recomputation are the source of truth.
        let recomputed = ReportGenerator.recomputeTotal(scoring: report.scoring)
        XCTAssertEqual(recomputed, report.total_score)

        // Markdown export contains the canonical sections + transcript.
        let md = MarkdownExporter.render(report: report, transcript: seg.effectiveText, title: "练习")
        XCTAssertTrue(md.contains("# 练习"))
        XCTAssertTrue(md.contains("总评"))
        XCTAssertTrue(md.contains("数据"))
        XCTAssertTrue(md.contains("下次练习重点"))
        XCTAssertTrue(md.contains("逐字稿"))
    }

    func testExpressionDensityBounded() {
        let stats = LocalStats(durationSec: 60, charCount: 250, wordCount: 125, fillerCount: 10,
                               repetitionCount: 0, vagueWordCount: 5, sentenceLengthStd: 6)
        let inputs = ReportInputs(segments: [], fillerHits: (0..<10).map { _ in FillerHit(sessionId: UUID(), segmentId: UUID(), word: "然后", kind: .discourse, timestampMs: 0) }, repetitionCount: 0, replacements: [], vagueWordCount: 5)
        let ds = ReportGenerator.makeDataStats(stats: stats, inputs: inputs)
        XCTAssertTrue((0.0...1.0).contains(ds.expression_density))
    }
}
