import XCTest
@testable import FluentSpeechCore

final class CaptionColoringTests: XCTestCase {

    // MARK: - The headline case from the spec: 'a然后b' with a filler token at the 然后 span.

    func testFillerRangeMappedExactly() {
        // 'a然后b' — grapheme offsets: a=0, 然=1, 后=2, b=3 → 然后 occupies 1..<3.
        let text = "a然后b"
        let tokens = [
            AnalyzedToken(text: "然后", startOffset: 1, endOffset: 3, kind: .filler, fillerWord: "然后")
        ]
        let ranges = CaptionColoring.coloredRanges(for: text, tokens: tokens)
        XCTAssertEqual(ranges.count, 1)
        XCTAssertEqual(ranges.first?.kind, .filler)
        XCTAssertEqual(String(text[ranges.first!.range]), "然后")
    }

    // MARK: - Drift / out-of-range offsets are skipped (never clamped).

    func testOffsetsOutOfRangeAreSkipped() {
        let text = "ab"   // count == 2; valid span is 0..<1 or 0..<2 or 1..<2
        let tokens = [
            AnalyzedToken(text: "x", startOffset: 0, endOffset: 5, kind: .filler),   // end > count
            AnalyzedToken(text: "y", startOffset: -1, endOffset: 1, kind: .filler),  // start < 0
            AnalyzedToken(text: "z", startOffset: 5, endOffset: 6, kind: .filler),   // start > count
            AnalyzedToken(text: "p", startOffset: 0, endOffset: 0, kind: .filler),   // empty span
            AnalyzedToken(text: "q", startOffset: 2, endOffset: 1, kind: .filler),   // inverted span
        ]
        XCTAssertTrue(CaptionColoring.coloredRanges(for: text, tokens: tokens).isEmpty,
                      "every drift case must be skipped, not clamped")
    }

    // MARK: - Mixed kinds preserve order and slice the right substrings.

    func testMultipleKindsMapToCorrectSubstringsInOrder() {
        // '嗯然后好啦c' — graphemes: 嗯=0, 然=1, 后=2, 好=3, 啦=4, c=5 (count == 6).
        let text = "嗯然后好啦c"
        let tokens = [
            AnalyzedToken(text: "嗯",   startOffset: 0, endOffset: 1, kind: .particle),
            AnalyzedToken(text: "然后", startOffset: 1, endOffset: 3, kind: .filler, fillerWord: "然后"),
            AnalyzedToken(text: "好",   startOffset: 3, endOffset: 4, kind: .vague, vagueSuggestions: ["出色"]),
            AnalyzedToken(text: "c",    startOffset: 5, endOffset: 6, kind: .word),
        ]
        let ranges = CaptionColoring.coloredRanges(for: text, tokens: tokens)
        XCTAssertEqual(ranges.count, 4)
        XCTAssertEqual(ranges.map { String(text[$0.range]) }, ["嗯", "然后", "好", "c"])
        XCTAssertEqual(ranges.map { $0.kind }, [.particle, .filler, .vague, .word])
    }

    // MARK: - Boundary: a token flush against the end of the text is valid (endOffset == count).

    func testTrailingRangeAtEndOffsetIsValid() {
        let text = "abc"   // count == 3
        let tokens = [AnalyzedToken(text: "c", startOffset: 2, endOffset: 3, kind: .filler)]
        let ranges = CaptionColoring.coloredRanges(for: text, tokens: tokens)
        XCTAssertEqual(ranges.count, 1)
        XCTAssertEqual(String(text[ranges.first!.range]), "c")
    }

    // MARK: - Empty input is empty output (no crash).

    func testEmptyTextAndEmptyTokensProduceNoRanges() {
        XCTAssertTrue(CaptionColoring.coloredRanges(for: "", tokens: []).isEmpty)
        XCTAssertTrue(CaptionColoring.coloredRanges(for: "abc", tokens: []).isEmpty)
    }
}
