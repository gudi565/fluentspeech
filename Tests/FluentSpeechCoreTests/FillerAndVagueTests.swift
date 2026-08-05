import XCTest
@testable import FluentSpeechCore

final class FillerAndVagueTests: XCTestCase {
    private let sid = UUID()
    private func segment(_ text: String) -> TranscriptSegment {
        TranscriptSegment(sessionId: sid, text: text, startMs: 0, endMs: 1000, index: 0)
    }

    func testDiscourseFillersMatchedOverTokenStream() {
        let matcher = FillerMatcher()
        let r = matcher.match(segment: segment("然后我就想说，这个东西其实很好用。"))
        let words = Set(r.hits.map { $0.word })
        XCTAssertTrue(words.contains("然后"), "然后 should be detected; got \(words)")
        XCTAssertTrue(words.contains("其实") || words.contains("就是"), "expected a discourse filler; got \(words)")
    }

    func testSingleCharSubstringsDoNotFalsePositive() {
        // The catastrophic case raw-substring would catch: 电话/对话/对于 must NOT be filler.
        let matcher = FillerMatcher()
        let r = matcher.match(segment: segment("打电话的时候对话很多，对于这件事我没有意见。"))
        XCTAssertTrue(r.hits.isEmpty, "no fillers expected from 电话/对话/对于; got \(r.hits.map { $0.word })")
    }

    func testDuiOnlyCountsWhenFollowedBySilence() {
        let matcher = FillerMatcher()
        let seg = segment("对，我同意你的看法。")
        // Without silence data → 对 must NOT count (safer to miss than false-positive).
        XCTAssertEqual(matcher.match(segment: seg).hits.filter { $0.word == "对" }.count, 0)
        // With ≥300ms silence after the 对 token (offset 0) → counts as .dui.
        let withSilence = matcher.match(segment: seg, trailingSilenceMsByOffset: [0: 500])
        XCTAssertTrue(withSilence.hits.contains { $0.word == "对" && $0.kind == .dui })
    }

    func testEnglishFillers() {
        let matcher = FillerMatcher()
        let r = matcher.match(segment: segment("so basically I think this is really good."))
        let words = Set(r.hits.map { $0.word })
        XCTAssertTrue(words.contains("so") || words.contains("basically"), "English fillers; got \(words)")
    }

    func testFillerTrackerRollingWindow() {
        var t = FillerTracker()
        for i in 0..<20 { t.record("然后", at: Int64(i * 1000)) }
        let snap = t.snapshot(now: 19_000)
        XCTAssertEqual(snap.totalPerMin, 20, accuracy: 0.001)
        XCTAssertEqual(snap.perWordPerMin["然后"] ?? 0, 20, accuracy: 0.001)
        // After >60s beyond the last event, all events prune.
        let snap2 = t.snapshot(now: 80_000)
        XCTAssertEqual(snap2.totalPerMin, 0, accuracy: 0.001)
    }

    func testVagueWordSuggestions() {
        let engine = VagueWordEngine(map: ["厉害": ["强大", "高效"], "普通": ["常规", "传统"]])
        let atoms = Tokenizer.atoms(of: "这个产品很厉害，但设计很普通。")
        let matches = engine.find(in: atoms)
        let originals = Set(matches.map { $0.text })
        XCTAssertTrue(originals.contains("厉害"), "got \(originals)")
        XCTAssertTrue(originals.contains("普通"), "got \(originals)")
        XCTAssertTrue(matches.first(where: { $0.text == "普通" })?.suggestions.contains("常规") ?? false)
    }

    func testAdjacencyMergeReassemblesMultiTokenFiller() {
        let set = FillerSet(discourseFillers: ["然后就是"], particles: [])
        let matcher = FillerMatcher(set: set)
        let r = matcher.match(segment: segment("然后就是我们要做的事情。"))
        XCTAssertTrue(r.hits.contains { $0.word == "然后就是" }, "expected adjacency merge; got \(r.hits.map { $0.word })")
    }

    func testExpandedDiscourseFillersDetected() {
        let matcher = FillerMatcher()
        let r = matcher.match(segment: segment("也就是说，等于是那个啥，怎么说呢。"))
        let words = Set(r.hits.map { $0.word })
        XCTAssertTrue(words.contains("也就是说"), "got \(words)")
        XCTAssertTrue(words.contains("等于是") || words.contains("等于说"), "got \(words)")
        XCTAssertTrue(words.contains("那个啥"), "got \(words)")
        XCTAssertTrue(words.contains("怎么说呢"), "got \(words)")
    }
}
