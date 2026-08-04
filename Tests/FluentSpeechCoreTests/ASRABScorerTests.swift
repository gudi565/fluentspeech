import XCTest
@testable import FluentSpeechCore

final class ASRABScorerTests: XCTestCase {
    private let matcher = FillerMatcher()

    private func clip(_ id: String, _ accent: String, _ ref: String, _ fillers: [String]) -> ABClip {
        ABClip(id: id, file: "\(id).wav", accent: accent, reference: ref, referenceFillers: fillers)
    }
    private func pred(_ id: String, _ text: String, vad: Int = 0) -> ABPrediction {
        ABPrediction(clipId: id, transcript: text, vadFalseNegativeSegments: vad)
    }

    // MARK: - Per-clip recall / precision

    func testPerfectMatchIsOneOne() {
        let c = clip("a", "standard", "然后我们其实需要更快", ["然后", "其实"])
        let s = ASRABScorer.score(clip: c, prediction: pred("a", "然后我们其实需要更快"))
        XCTAssertEqual(s.tp, 2); XCTAssertEqual(s.fp, 0); XCTAssertEqual(s.fn, 0)
        XCTAssertEqual(s.recall, 1.0, accuracy: 1e-9)
        XCTAssertEqual(s.precision, 1.0, accuracy: 1e-9)
    }

    func testMissedFillerLowersRecallNotPrecision() {
        // ASR dropped "其实" → recall 0.5, precision stays 1.0
        let c = clip("a", "standard", "然后我们其实需要更快", ["然后", "其实"])
        let s = ASRABScorer.score(clip: c, prediction: pred("a", "然后我们需要更快"))
        XCTAssertEqual(s.tp, 1); XCTAssertEqual(s.fn, 1); XCTAssertEqual(s.fp, 0)
        XCTAssertEqual(s.recall, 0.5, accuracy: 1e-9)
        XCTAssertEqual(s.precision, 1.0, accuracy: 1e-9)
    }

    /// The §7.4 catastrophic case: ASR heard the filler correctly BUT the matcher also fires on
    /// 电话/对话 if it were broken. Our token-stream matcher does NOT — so a clean transcript of
    /// "打电话对话" yields zero hypothesis fillers and 1.0 precision when none are annotated.
    func testNoFalsePositiveOnDianhuaDuihua() {
        let c = clip("a", "standard", "打电话的时候对话很多", [])   // no fillers annotated
        let s = ASRABScorer.score(clip: c, prediction: pred("a", "打电话的时候对话很多"))
        XCTAssertEqual(s.tp, 0); XCTAssertEqual(s.fp, 0); XCTAssertEqual(s.fn, 0)
        XCTAssertEqual(s.precision, 1.0, accuracy: 1e-9)
    }

    /// Conversely: if a BROKEN matcher (or ASR) emits a spurious filler, precision must drop. We
    /// simulate by feeding a hypothesis that contains an extra detected filler.
    func testSpuriousFillerLowersPrecision() {
        let c = clip("a", "standard", "我们要更快", [])             // none annotated
        let s = ASRABScorer.score(clip: c, prediction: pred("a", "然后我们要更快"))  // spurious 然后
        XCTAssertEqual(s.fp, 1)
        XCTAssertLessThan(s.precision, 0.01)   // 0 TP / (0+1) → 0
    }

    // MARK: - Multiset matching

    func testRepeatedFillerMatchedByMultiplicity() {
        let c = clip("a", "code-switch", "然后然后然后", ["然后", "然后", "然后"])
        let s = ASRABScorer.score(clip: c, prediction: pred("a", "然后然后"))   // caught 2 of 3
        XCTAssertEqual(s.tp, 2); XCTAssertEqual(s.fn, 1)
        XCTAssertEqual(s.recall, 2.0 / 3.0, accuracy: 1e-9)
    }

    // MARK: - Per-accent aggregation + report

    func testAggregatePerAccentMicroAverages() {
        let scores = [
            // southern: 1 clip, 1 missed of 2
            ASRABScorer.score(clip: clip("s1", "southern", "", ["然后", "其实"]), prediction: pred("s1", "然后")),
            // southern: 1 clip, perfect 2/2
            ASRABScorer.score(clip: clip("s2", "southern", "", ["然后", "其实"]), prediction: pred("s2", "然后其实")),
            // taiwanese: 1 clip, 1 spurious
            ASRABScorer.score(clip: clip("t1", "taiwanese", "", []), prediction: pred("t1", "然后")),
        ]
        let reports = ASRABScorer.aggregate(scores)
        XCTAssertEqual(reports.count, 2)
        let south = reports.first { $0.accent == "southern" }!
        // pooled: tp=3, fn=1 → recall 0.75; fp=0 → precision 1.0
        XCTAssertEqual(south.recall, 0.75, accuracy: 1e-9)
        XCTAssertEqual(south.precision, 1.0, accuracy: 1e-9)
        XCTAssertEqual(south.clipCount, 2)
        let tw = reports.first { $0.accent == "taiwanese" }!
        XCTAssertEqual(tw.precision, 0.0, accuracy: 1e-9)   // 0 TP / (0+1)
    }

    func testReportContainsHeadlineAndVADColumn() {
        let scores = [ASRABScorer.score(clip: clip("a", "standard", "", ["然后"]), prediction: pred("a", "然后", vad: 2))]
        let md = ASRABScorer.format(ASRABScorer.aggregate(scores))
        XCTAssertTrue(md.contains("Recall"))
        XCTAssertTrue(md.contains("Precision"))
        XCTAssertTrue(md.contains("VAD漏检段"))
        XCTAssertTrue(md.contains("standard"))
    }
}
