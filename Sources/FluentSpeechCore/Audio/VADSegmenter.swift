import Foundation

// ARCHITECTURE.md §2.3 — VAD-segmented one-shot segmentation. The consumer side of the audio ring
// (NOT the RT tap) walks 16 kHz mono Float32 in small frames, estimates the noise floor from the
// first ~2 s, and finalizes a bounded speech segment after ≥`silenceMs` of continuous quiet. Only
// finalized segments are transcribed (no overlapping windows, no in-flight partials). This is pure
// Swift and unit-testable; the Whisper engine and the A/B harness both use it so segmentation is
// identical in production and evaluation.

public struct SpeechSegment: Sendable, Equatable {
    public let samples: [Float]
    public let sampleRate: Double
    public let startMs: Int64
    public let endMs: Int64
    public init(samples: [Float], sampleRate: Double, startMs: Int64, endMs: Int64) {
        self.samples = samples; self.sampleRate = sampleRate
        self.startMs = startMs; self.endMs = endMs
    }
    public var durationMs: Int64 { endMs - startMs }
}

/// Mutable segmenter core. Feed `AudioChunk`s via `ingest`; finalize trailing speech with `flush`.
/// Voice frames are accumulated; silence is tracked separately and NOT appended (the ≥`silenceMs`
/// gap sits BETWEEN segments). Mid-utterance pauses shorter than the threshold keep accumulating.
public struct VADSegmenterCore {
    public let config: VADConfig
    public let frameMs: Int                 // analysis hop (default 20 ms)
    private let sampleRate: Double
    private var vad: AdaptiveVAD
    private var carryover: [Float] = []     // partial frame spanning chunk boundaries
    private var speech: [Float] = []
    private var segmentStartMs: Int64 = 0
    private var inSpeech = false
    private var silenceMsAccum: Int = 0
    private var cursorMs: Int64 = 0         // running position within the stream

    public init(config: VADConfig = VADConfig(), sampleRate: Double = 16000, frameMs: Int = 20) {
        self.config = config
        self.sampleRate = sampleRate
        self.frameMs = frameMs
        self.vad = AdaptiveVAD(config: config, sampleRate: sampleRate)
    }

    private var frameLen: Int { Int(Double(frameMs) / 1000.0 * sampleRate) }

    /// Process one chunk; returns any segments finalized during this chunk.
    public mutating func ingest(_ chunk: AudioChunk) -> [SpeechSegment] {
        var finalized: [SpeechSegment] = []
        var buf = carryover
        buf.append(contentsOf: chunk.samples)
        let frameSize = frameLen
        var consumed = 0
        while buf.count - consumed >= frameSize {
            let frame = Array(buf[consumed..<(consumed + frameSize)])
            let startMs = chunk.startMs + Int64(Double(consumed) / sampleRate * 1000)
            if let seg = processFrame(frame, frameStartMs: startMs) { finalized.append(seg) }
            consumed += frameSize
        }
        carryover = Array(buf[consumed...])
        cursorMs = chunk.startMs + Int64(Double(chunk.samples.count) / sampleRate * 1000)
        return finalized
    }

    /// Finalize any trailing speech (call at stream end).
    public mutating func flush() -> SpeechSegment? {
        inSpeech = false
        silenceMsAccum = 0
        return finalize()
    }

    public var hasPending: Bool { !speech.isEmpty }

    /// Windowed view of the in-progress speech buffer for STREAMING PARTIALS (§2.4). Returns nil when
    /// not speaking or when less than `minMs` of speech has accumulated (avoids noisy empty-context
    /// drafts). Capped to the last `windowMs` so per-draft decode cost is bounded regardless of utterance
    /// length — the partial shows recent speech evolving; the `.final` carries the whole utterance.
    public func currentDraft(windowMs: Int, minMs: Int) -> SpeechSegment? {
        guard inSpeech, !speech.isEmpty else { return nil }
        let minSamples = Int(Double(minMs) / 1000.0 * sampleRate)
        guard speech.count >= minSamples else { return nil }
        let windowSamples = Int(Double(windowMs) / 1000.0 * sampleRate)
        let take = Swift.min(speech.count, windowSamples)
        let from = speech.count - take
        let draft = Array(speech[from..<speech.count])
        let endMs = segmentStartMs + Int64(Double(speech.count) / sampleRate * 1000)
        let startMs = Swift.max(segmentStartMs, endMs - Int64(windowMs))
        return SpeechSegment(samples: draft, sampleRate: sampleRate, startMs: startMs, endMs: endMs)
    }

    private mutating func processFrame(_ frame: [Float], frameStartMs: Int64) -> SpeechSegment? {
        let rms = AudioMath.rms(frame)
        let db = AudioMath.toDb(rms)
        vad.ingest(frameRmsDb: db, frameSamples: frame.count)
        let isVoice = vad.isVoice(rmsDb: db)

        if isVoice {
            if !inSpeech { inSpeech = true; segmentStartMs = frameStartMs; silenceMsAccum = 0 }
            speech.append(contentsOf: frame)
            silenceMsAccum = 0
            return nil
        }
        // silence
        guard inSpeech else { return nil }
        silenceMsAccum += frameMs
        if silenceMsAccum >= config.silenceMs {
            inSpeech = false
            silenceMsAccum = 0
            return finalize()
        }
        return nil
    }

    private mutating func finalize() -> SpeechSegment? {
        guard speech.count > 0 else { speech.removeAll(); return nil }
        let durationMs = Int64(Double(speech.count) / sampleRate * 1000)
        let seg: SpeechSegment?
        if durationMs >= Int64(config.minSegmentMs) {
            seg = SpeechSegment(samples: speech, sampleRate: sampleRate,
                                startMs: segmentStartMs, endMs: segmentStartMs + durationMs)
        } else {
            seg = nil   // discard sub-minSegmentMs splats
        }
        speech.removeAll(keepingCapacity: true)
        return seg
    }
}

/// Async wrapper: stream of 16 kHz mono chunks → stream of bounded speech segments.
public enum VADSegmenter {
    public static func segment(
        _ chunks: AsyncStream<AudioChunk>,
        config: VADConfig = VADConfig(),
        sampleRate: Double = 16000
    ) -> AsyncStream<SpeechSegment> {
        AsyncStream { continuation in
            let task = Task {
                var core = VADSegmenterCore(config: config, sampleRate: sampleRate)
                for await chunk in chunks {
                    for seg in core.ingest(chunk) { continuation.yield(seg) }
                }
                if let last = core.flush() { continuation.yield(last) }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}

// MARK: - Streaming partial segmentation (§2.4 — near-zero-latency live captions)
//
// Emits `.draft` (in-progress speech window) every `draftEveryMs` of audio while speaking, plus
// `.final` at VAD silence (authoritative, full utterance). The consumer decodes drafts greedily and
// yields `.partial`; finals decode with beam search and yield `.final`. The stream is
// `.bufferingNewest(2)` so only the freshest draft queues behind an in-flight decode — drafts coalesce
// and never backlog. This is what makes captions appear within ~1 s of speaking instead of waiting for
// the speaker to pause.

public enum VADPartialEvent: Sendable {
    case draft(SpeechSegment)   // windowed in-progress speech → live partial
    case final(SpeechSegment)   // VAD-silence-bounded authoritative segment
}

public enum VADPartialSegmenter {
    public static func stream(
        _ chunks: AsyncStream<AudioChunk>,
        config: VADConfig = VADConfig(),
        sampleRate: Double = 16000,
        draftEveryMs: Int = 700,
        draftWindowMs: Int = 4000,
        minDraftMs: Int = 700
    ) -> AsyncStream<VADPartialEvent> {
        AsyncStream(bufferingPolicy: .bufferingNewest(2)) { continuation in
            let task = Task {
                var core = VADSegmenterCore(config: config, sampleRate: sampleRate)
                var msSinceLastDraft: Int64 = 0
                for await chunk in chunks {
                    if Task.isCancelled { break }
                    // Finals from the VAD core take priority — flush them first.
                    for seg in core.ingest(chunk) { continuation.yield(.final(seg)) }
                    // Advance the draft clock by real audio time (robust to non-zero/contiguous startMs).
                    msSinceLastDraft += Int64(Double(chunk.samples.count) / sampleRate * 1000)
                    if msSinceLastDraft >= Int64(draftEveryMs) {
                        msSinceLastDraft = 0
                        if let draft = core.currentDraft(windowMs: draftWindowMs, minMs: minDraftMs) {
                            continuation.yield(.draft(draft))
                        }
                    }
                }
                if let last = core.flush() { continuation.yield(.final(last)) }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}
