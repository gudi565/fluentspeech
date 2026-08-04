import Foundation

// ARCHITECTURE.md §4.1 (topology) — the connective tissue of the M1 chain:
//   AudioCapture.chunks → TranscriptionEngine.run → AnalysisActor.run → AnalysisUpdate stream.
// Engine-agnostic: the same pipeline drives Whisper (Tier 2/3) and Apple SFSpeech (Tier 1). The mic
// tap is swapped for any `AsyncStream<AudioChunk>` source, which is what makes the A/B harness and
// unit tests able to drive the whole chain without hardware.

public struct RecordingPipeline: Sendable {
    public let engine: TranscriptionEngine
    public let analysis: AnalysisActor

    public init(engine: TranscriptionEngine, analysis: AnalysisActor) {
        self.engine = engine; self.analysis = analysis
    }

    /// Wire `chunks` through the engine and into analysis. The returned stream is the single source
    /// of truth the ViewModel renders; it finishes when the engine finishes (e.g., capture stopped).
    public func start(chunks: AsyncStream<AudioChunk>) async -> AsyncStream<AnalysisUpdate> {
        let events = engine.run(input: chunks)
        return await analysis.run(events: events)
    }
}
