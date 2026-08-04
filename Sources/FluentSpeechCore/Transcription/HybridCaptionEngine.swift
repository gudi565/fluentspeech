import Foundation

// ARCHITECTURE.md §2.4 — hybrid low-latency captions. A "live" partial provider (Apple SFSpeech,
// ~300 ms to first word, lower accuracy) runs IN PARALLEL with the authoritative Whisper engine
// (beam-search finals, ~0.5–0.75 s but accurate). The live engine's `.partial` is forwarded
// instantly for the first-word feel; Whisper's `.final` commits the authoritative text that
// analysis (filler detection, etc.) runs on. Whisper's own `.partial` is dropped while the live
// engine is active so the two don't flicker against each other. If the live engine isn't available,
// the caller just uses the authoritative engine directly (pure Whisper, which has its own partials).

public struct HybridCaptionEngine: TranscriptionEngine {
    public let id = "hybrid"
    public let displayName: String
    public let requiresModelDownload: Bool
    private let live: TranscriptionEngine
    private let authoritative: TranscriptionEngine

    public init(live: TranscriptionEngine, authoritative: TranscriptionEngine) {
        self.live = live
        self.authoritative = authoritative
        self.requiresModelDownload = authoritative.requiresModelDownload
        self.displayName = "\(authoritative.displayName) · \(live.displayName) 首字"
    }

    public func run(input: AsyncStream<AudioChunk>) -> AsyncStream<TranscriptEvent> {
        let (liveInput, authInput) = StreamTee.tee(input)
        return AsyncStream { continuation in
            let task = Task {
                await withTaskGroup(of: Void.self) { group in
                    // Live engine: forward ONLY its `.partial` (instant first word). Its `.final` is not
                    // authoritative — drop it; Whisper commits the real text for analysis + persistence.
                    group.addTask {
                        for await ev in live.run(input: liveInput) {
                            if Task.isCancelled { break }
                            if case .partial(let text, let ms) = ev {
                                continuation.yield(.partial(text: text, startMs: ms))
                            }
                        }
                    }
                    // Authoritative engine: forward `.final` (commit) + `.dropped`; drop its `.partial` so
                    // the live engine is the single source of on-screen fuzzy text (no double-flicker).
                    group.addTask {
                        for await ev in authoritative.run(input: authInput) {
                            if Task.isCancelled { break }
                            switch ev {
                            case .final(let seg):  continuation.yield(.final(seg))
                            case .dropped(let ms): continuation.yield(.dropped(amountMs: ms))
                            case .partial:         break
                            }
                        }
                    }
                }
                continuation.finish()   // both engines done → close the merged stream
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}

/// Fans one AudioChunk source into two independent consumers (so two engines read the same mic).
/// Each sink is `.bufferingNewest(16)` so a slow engine never blocks the other or the producer.
enum StreamTee {
    static func tee(_ source: AsyncStream<AudioChunk>) -> (AsyncStream<AudioChunk>, AsyncStream<AudioChunk>) {
        var a: AsyncStream<AudioChunk>.Continuation!
        var b: AsyncStream<AudioChunk>.Continuation!
        let sa = AsyncStream<AudioChunk>(bufferingPolicy: .bufferingNewest(16)) { a = $0 }
        let sb = AsyncStream<AudioChunk>(bufferingPolicy: .bufferingNewest(16)) { b = $0 }
        Task {
            for await chunk in source {
                a.yield(chunk)
                b.yield(chunk)
            }
            a.finish(); b.finish()
        }
        return (sa, sb)
    }
}
