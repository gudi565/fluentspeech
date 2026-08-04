import XCTest
@testable import FluentSpeechCore

final class VADSegmenterTests: XCTestCase {
    private let sr: Double = 16000

    private func tone(ms: Int, amp: Double, freq: Double = 440) -> [Float] {
        let n = Int(Double(ms) / 1000 * sr)
        return (0..<n).map { Float(sin(2 * .pi * freq * Double($0) / sr) * amp) }
    }
    private func silence(ms: Int) -> [Float] {
        [Float](repeating: 0, count: Int(Double(ms) / 1000 * sr))
    }
    private func chunk(_ samples: [Float], startMs: Int64 = 0) -> AudioChunk {
        AudioChunk(samples: samples, sampleRate: sr, startMs: startMs)
    }

    func testTwoBurstsSeparatedBySilenceYieldTwoSegments() {
        // Explicit config (decoupled from production defaults, which are tuned for real speech): two
        // 500 ms bursts split by 900 ms silence → 2 segments. minSegmentMs 300 < 500 so bursts survive.
        var core = VADSegmenterCore(config: VADConfig(silenceMs: 700, minSegmentMs: 300), sampleRate: sr)
        // lead-in silence calibrates the noise floor low, then two voice bursts split by 900 ms quiet.
        let samples = silence(ms: 300) + tone(ms: 500, amp: 0.3) + silence(ms: 900) + tone(ms: 500, amp: 0.3)
        var segs = core.ingest(chunk(samples))
        segs.append(contentsOf: core.flush().map { [$0] } ?? [])
        XCTAssertEqual(segs.count, 2, "two bursts split by ≥700ms silence → two segments; got \(segs.count)")
        XCTAssertTrue(segs.allSatisfy { $0.durationMs >= 300 }, "segments must meet minSegmentMs")
    }

    func testShortBurstBelowMinSegmentIsDiscarded() {
        let cfg = VADConfig(silenceMs: 700, minSegmentMs: 300)
        var core = VADSegmenterCore(config: cfg, sampleRate: sr)
        let samples = silence(ms: 300) + tone(ms: 150, amp: 0.3) + silence(ms: 900)
        var segs = core.ingest(chunk(samples))
        segs.append(contentsOf: core.flush().map { [$0] } ?? [])
        XCTAssertTrue(segs.isEmpty, "a 150 ms splat (< minSegmentMs 300) must be discarded; got \(segs)")
    }

    func testMidUtterancePauseDoesNotSplit() {
        let cfg = VADConfig(silenceMs: 700, minSegmentMs: 300)
        var core = VADSegmenterCore(config: cfg, sampleRate: sr)
        // 400 ms voice + 300 ms pause (< threshold) + 400 ms voice → ONE segment.
        let samples = silence(ms: 300) + tone(ms: 400, amp: 0.3) + silence(ms: 300) + tone(ms: 400, amp: 0.3) + silence(ms: 900)
        var segs = core.ingest(chunk(samples))
        segs.append(contentsOf: core.flush().map { [$0] } ?? [])
        XCTAssertEqual(segs.count, 1, "a sub-threshold pause must not split the utterance; got \(segs.count)")
    }

    func testSegmentAcrossChunkBoundary() {
        let cfg = VADConfig(silenceMs: 700, minSegmentMs: 300)
        var core = VADSegmenterCore(config: cfg, sampleRate: sr)
        var segs: [SpeechSegment] = []
        // Feed the same long burst in 100 ms chunks; frames carry over correctly.
        let total = silence(ms: 300) + tone(ms: 600, amp: 0.3) + silence(ms: 900)
        let per = Int(Double(100) / 1000 * sr)
        var startMs: Int64 = 0
        var idx = 0
        while idx < total.count {
            let end = min(idx + per, total.count)
            let piece = Array(total[idx..<end])
            segs.append(contentsOf: core.ingest(chunk(piece, startMs: startMs)))
            startMs += Int64(Double(piece.count) / sr * 1000)
            idx = end
        }
        segs.append(contentsOf: core.flush().map { [$0] } ?? [])
        XCTAssertEqual(segs.count, 1, "chunked feed must still produce one segment; got \(segs.count)")
    }
}
