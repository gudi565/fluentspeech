import XCTest
@testable import FluentSpeechCore

final class HybridEngineTests: XCTestCase {
    private let sr: Double = 16000

    /// Canned engine: emits a fixed event list, then drains its (teed) input and finishes.
    private struct ScriptedEngine: TranscriptionEngine {
        let id: String = "scripted"
        let displayName: String = "scripted"
        let requiresModelDownload: Bool = false
        let events: [TranscriptEvent]
        func run(input: AsyncStream<AudioChunk>) -> AsyncStream<TranscriptEvent> {
            AsyncStream { continuation in
                let task = Task {
                    for ev in events { continuation.yield(ev) }
                    for await _ in input {}   // drain so the tee producer isn't blocked
                    continuation.finish()
                }
                continuation.onTermination = { _ in task.cancel() }
            }
        }
    }

    private func chunkStream() -> AsyncStream<AudioChunk> {
        AsyncStream { c in
            c.yield(AudioChunk(samples: [Float](repeating: 0, count: 1600), sampleRate: sr, startMs: 0))
            c.finish()
        }
    }

    func testHybridForwardsLivePartialsAndAuthoritativeFinals() async {
        let live = ScriptedEngine(events: [
            .partial(text: "你", startMs: 0),
            .partial(text: "你好", startMs: 0),
            .final(TranscriptSegment(sessionId: UUID(), text: "你好世界(live)", startMs: 0, endMs: 1, index: 0))
        ])
        let auth = ScriptedEngine(events: [
            .partial(text: "应被丢弃", startMs: 0),
            .final(TranscriptSegment(sessionId: UUID(), text: "你好世界", startMs: 0, endMs: 1, index: 0))
        ])
        let hybrid = HybridCaptionEngine(live: live, authoritative: auth)

        var collected: [TranscriptEvent] = []
        for await ev in hybrid.run(input: chunkStream()) { collected.append(ev) }

        let partials = collected.compactMap { ev -> String? in if case .partial(let t, _) = ev { return t } else { return nil } }
        let finals = collected.compactMap { ev -> TranscriptSegment? in if case .final(let s) = ev { return s } else { return nil } }

        XCTAssertEqual(partials, ["你", "你好"], "live partials forwarded in order; got \(partials)")
        XCTAssertEqual(finals.count, 1, "only the authoritative final is committed; got \(collected)")
        XCTAssertEqual(finals.first?.text, "你好世界")
        XCTAssertFalse(partials.contains("应被丢弃"), "authoritative partials must be dropped (no flicker)")
        XCTAssertFalse(finals.contains { $0.text == "你好世界(live)" }, "live finals must be dropped — Whisper is authoritative")
    }
}
