import XCTest
@testable import FluentSpeechCore

final class WhisperEngineTests: XCTestCase {
    private let sr: Double = 16000
    private func tone(ms: Int, amp: Double) -> [Float] {
        let n = Int(Double(ms) / 1000 * sr)
        return (0..<n).map { Float(sin(2 * .pi * 440 * Double($0) / sr) * amp) }
    }
    private func silence(ms: Int) -> [Float] { [Float](repeating: 0, count: Int(Double(ms) / 1000 * sr)) }

    private func collect(_ events: AsyncStream<TranscriptEvent>) async -> [TranscriptEvent] {
        var out: [TranscriptEvent] = []
        for await e in events { out.append(e) }
        return out
    }

    // MARK: - SerialExecutor (§4.1/§4.2: compute off the cooperative pool)

    func testComputeRunsOnDedicatedQueue() async throws {
        let exec = WhisperSerialExecutor()
        // The body observes whether it is executing on the dedicated compute queue.
        let onQueue = try await exec.runSync { exec.isOnComputeQueue() }
        XCTAssertTrue(onQueue, "whisper_full must run on the dedicated DispatchQueue, not the cooperative pool")
    }

    func testSerialExecutorReturnsResult() async throws {
        let exec = WhisperSerialExecutor()
        let value = try await exec.runSync { 21 * 2 }
        XCTAssertEqual(value, 42)
    }

    // MARK: - WhisperEngine orchestration

    /// A scripted backend returning a fixed transcript + RTF — stands in for CWhisperBackend so the
    /// VAD→executor→backend→`.final` chain is exercised without the C framework.
    private struct ScriptedWhisperBackend: WhisperBackend {
        let text: String
        let partialText: String?
        let rtf: Double
        init(text: String, partialText: String? = nil, rtf: Double) {
            self.text = text; self.partialText = partialText; self.rtf = rtf
        }
        func transcribe(_ segment: SpeechSegment) throws -> WhisperTranscription {
            WhisperTranscription(text: text, rtf: rtf)
        }
        func transcribePartial(_ segment: SpeechSegment) throws -> WhisperTranscription {
            WhisperTranscription(text: partialText ?? text, rtf: rtf)
        }
    }

    func testWhisperEngineEmitsFinalsFromSpeech() async {
        let backend = ScriptedWhisperBackend(text: "然后我们要更快", rtf: 0.3)
        let engine = WhisperEngine(backend: backend, vadConfig: VADConfig(minSegmentMs: 100))
        // 500 ms speech + 900 ms silence ⇒ VAD finalizes exactly one bounded segment.
        let samples = silence(ms: 300) + tone(ms: 500, amp: 0.3) + silence(ms: 900)
        let chunks = AsyncStream { c in
            c.yield(AudioChunk(samples: samples, sampleRate: sr, startMs: 0)); c.finish()
        }
        let events = await collect(engine.run(input: chunks))
        let finals = events.compactMap { if case .final(let s) = $0 { return s } else { return nil } }
        XCTAssertEqual(finals.count, 1, "one speech burst ⇒ one final; got \(events)")
        XCTAssertEqual(finals.first?.text, "然后我们要更快")
    }

    func testRTFGateDisablesTierWhenTooSlow() async {
        // RTF 1.5 > cutoff 0.8 ⇒ §2.3 disables the Whisper tier after the first call.
        let backend = ScriptedWhisperBackend(text: "x", rtf: 1.5)
        let engine = WhisperEngine(backend: backend, vadConfig: VADConfig(minSegmentMs: 100), rtfCutoff: 0.8)
        let samples = silence(ms: 300) + tone(ms: 500, amp: 0.3) + silence(ms: 900)
        let chunks = AsyncStream { c in
            c.yield(AudioChunk(samples: samples, sampleRate: sr, startMs: 0)); c.finish()
        }
        let events = await collect(engine.run(input: chunks))
        let finals = events.filter { if case .final = $0 { true } else { false } }
        XCTAssertTrue(finals.isEmpty, "an over-cutoff RTF must suppress the final (no silent degradation)")
        XCTAssertTrue(events.contains { if case .dropped = $0 { true } else { false } }, "a drop marker should signal the disable")
    }

    func testWhisperEngineEmitsPartialsWhileSpeaking() async {
        // §2.4 streaming: while speech is ongoing (no VAD silence yet), the engine emits live `.partial`
        // drafts; only at VAD silence does it emit the authoritative beam `.final`.
        let backend = ScriptedWhisperBackend(text: "最终结果", partialText: "部分", rtf: 0.2)
        let engine = WhisperEngine(backend: backend, vadConfig: VADConfig(minSegmentMs: 100))
        // chunk 1: 300 ms warmup silence + 800 ms ongoing speech, NO trailing silence → not finalized → draft fires
        // chunk 2: 900 ms silence → finalizes → .final
        let chunk1 = silence(ms: 300) + tone(ms: 800, amp: 0.3)
        let chunk2 = silence(ms: 900)
        let chunks = AsyncStream { c in
            c.yield(AudioChunk(samples: chunk1, sampleRate: sr, startMs: 0))
            c.yield(AudioChunk(samples: chunk2, sampleRate: sr, startMs: 1100))
            c.finish()
        }
        let events = await collect(engine.run(input: chunks))
        let partials = events.filter { if case .partial = $0 { true } else { false } }
        let finals = events.compactMap { if case .final(let s) = $0 { return s } else { return nil } }
        XCTAssertFalse(partials.isEmpty, "expected at least one live partial while speaking; got \(events)")
        XCTAssertEqual(finals.count, 1, "one utterance ⇒ one final; got \(events)")
        XCTAssertEqual(finals.first?.text, "最终结果")
    }

    func testNullBackendSurfacesHonestStop() async {
        // Default NullWhisperBackend (no XCFramework) must NOT emit fake finals; it stops cleanly.
        let engine = WhisperEngine(vadConfig: VADConfig(minSegmentMs: 100))
        let samples = silence(ms: 300) + tone(ms: 500, amp: 0.3) + silence(ms: 900)
        let chunks = AsyncStream { c in
            c.yield(AudioChunk(samples: samples, sampleRate: sr, startMs: 0)); c.finish()
        }
        let events = await collect(engine.run(input: chunks))
        let finals = events.filter { if case .final = $0 { true } else { false } }
        XCTAssertTrue(finals.isEmpty, "without a loaded model the engine must emit nothing, not silence-as-text")
    }
}
