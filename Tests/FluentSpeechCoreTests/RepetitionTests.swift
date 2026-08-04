import XCTest
@testable import FluentSpeechCore

final class RepetitionTests: XCTestCase {
    func testSimhashIdenticalHashesHaveZeroHamming() {
        let tokens = ["我", "觉得", "这个", "产品", "真的", "很好用"]
        let a = Simhash64.hash(tokens: tokens)
        let b = Simhash64.hash(tokens: tokens)
        XCTAssertEqual(Simhash64.hamming(a, b), 0)
    }

    func testLevenshteinSimilarity() {
        XCTAssertEqual(TextDistance.similarity("我觉得这个产品很好用", "我觉得这个产品很好用"), 1.0, accuracy: 0.001)
        XCTAssertGreaterThan(TextDistance.similarity("我觉得这个产品很好用", "我觉得这个产品很好吃"), 0.85)
        // Punctuation should not affect similarity.
        XCTAssertEqual(TextDistance.similarity("很好，很好。", "很好很好"), 1.0, accuracy: 0.001)
    }

    func testRepetitionFiresOnIdenticalSentence() {
        let sessionId = UUID(), segmentId = UUID()
        let detector = RepetitionDetector()
        var ring = SentenceRing()
        let content = ["我", "觉得", "这个", "产品", "真的", "很好用", "值得", "购买"]
        let hash = Simhash64.hash(tokens: content)
        let sentence = "我觉得这个产品真的很好用，值得购买。"
        ring.push(hash: hash, segmentId: segmentId, text: sentence)
        // Re-evaluating the same sentence → trigger.
        let trigger = detector.evaluate(
            sentence: sentence, contentTokens: content, hash: hash, ring: ring,
            sessionId: sessionId, segmentId: UUID(), timestampMs: 2000
        )
        XCTAssertNotNil(trigger)
        XCTAssertEqual(trigger?.ruleKind, .repetition)
    }

    func testRepetitionDoesNotFireOnDistinctSentences() {
        let detector = RepetitionDetector()
        var ring = SentenceRing()
        let c1 = ["今天", "天气", "非常", "不错", "适合", "出门", "散步", "放松"]
        ring.push(hash: Simhash64.hash(tokens: c1), segmentId: UUID(), text: "今天天气非常不错，适合出门散步放松。")
        let c2 = ["表达", "训练", "系统", "可以", "实时", "反馈", "口头禅", "问题"]
        let trigger = detector.evaluate(
            sentence: "表达训练系统可以实时反馈口头禅问题。",
            contentTokens: c2, hash: Simhash64.hash(tokens: c2), ring: ring,
            sessionId: UUID(), segmentId: UUID(), timestampMs: 2000
        )
        XCTAssertNil(trigger)
    }

    func testRepetitionGateOnShortContent() {
        let detector = RepetitionDetector(minContentTokens: 4)
        var ring = SentenceRing()
        let short = ["好", "的"]   // below the 4-token gate
        ring.push(hash: Simhash64.hash(tokens: short), segmentId: UUID(), text: "好的")
        let trigger = detector.evaluate(
            sentence: "好的", contentTokens: short, hash: Simhash64.hash(tokens: short), ring: ring,
            sessionId: UUID(), segmentId: UUID(), timestampMs: 0
        )
        XCTAssertNil(trigger)
    }
}
