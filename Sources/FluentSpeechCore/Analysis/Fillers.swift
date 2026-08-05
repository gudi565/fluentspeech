import Foundation

// MARK: - Filler set
//
// ARCHITECTURE.md §7.4 — the most important correctness fix in the whole design:
// single-char substring matching of 对/啊/嘛/呢/吧 is catastrophic (matches 电话/对话/对于/话题).
// The filler set contains ONLY multi-char discourse fillers, matched over the NLTokenizer token
// stream via the adjacency-merge trie. Single-char particles are tracked separately as
// informational "particle frequency" and never trigger Rule 1.

public struct FillerSet: Sendable {
    public let discourseFillers: Set<String>     // zh multi-char + en, matched via adjacency trie
    public let particles: Set<String>            // 啊/嘛/呢/吧/呃/嗯 — informational only
    public init(discourseFillers: Set<String>, particles: Set<String>) {
        self.discourseFillers = discourseFillers; self.particles = particles
    }
    public static let `default` = FillerSet(
        discourseFillers: [
            // Mandarin discourse fillers
            "然后", "就是", "那个", "这个", "对吧", "其实", "基本上", "反正",
            "就是说", "然后呢", "你怎么说呢", "所以说", "那什么",
            "也就是说", "等于说", "等于是", "那个啥", "怎么说呢", "这么说吧",
            // code-switching English fillers (NLTokenizer splits these as Latin tokens)
            "so", "like", "you know", "okay", "right", "basically", "actually", "i mean",
            "you see", "kind of", "sort of", "or something",
        ],
        particles: ["啊", "嘛", "呢", "吧", "呃", "嗯"]
    )
    /// Opt-in region variants. Cantonese-influenced; none collide with common compounds.
    public static let cantonese: Set<String> = ["啦", "咩", "嘞", "咯"]
}

// MARK: - Matching over a segment's token stream

public struct FillerMatchResult: Sendable {
    public let tokens: [AnalyzedToken]
    public let hits: [FillerHit]
    /// 对: counted ONLY when a standalone token is followed by >=300ms silence (Whisper timestamps).
    public init(tokens: [AnalyzedToken], hits: [FillerHit]) {
        self.tokens = tokens; self.hits = hits
    }
}

public struct FillerMatcher: Sendable {
    public let set: FillerSet
    public let duiSilenceThresholdMs: Int
    private let merger: AdjacencyMerger<String>   // payload = canonical filler word

    public init(set: FillerSet = .default, duiSilenceThresholdMs: Int = 300) {
        self.set = set
        self.duiSilenceThresholdMs = duiSilenceThresholdMs
        let entries = set.discourseFillers.map { (word: $0, payload: $0) }
        self.merger = AdjacencyMerger(entries: entries)
    }

    /// `trailingSilenceMsByOffset` maps a token's start offset → ms of silence after it
    /// (only available from Whisper token timestamps). When absent, the 对 rule never fires —
    /// safer to miss than to false-positive.
    public func match(
        segment: TranscriptSegment,
        trailingSilenceMsByOffset: [Int: Int] = [:]
    ) -> FillerMatchResult {
        let atoms = Tokenizer.atoms(of: segment.effectiveText)
        let merged = merger.merge(atoms)
        var tokens: [AnalyzedToken] = []
        var hits: [FillerHit] = []
        for m in merged {
            var kind: TokenKind = .word
            if m.payload != nil {
                kind = .filler
                let word = m.text
                let fk: FillerKind = isEnglish(word) ? .english : .discourse
                tokens.append(AnalyzedToken(
                    text: word, startOffset: m.startOffset, endOffset: m.endOffset,
                    kind: .filler, fillerWord: word
                ))
                hits.append(FillerHit(
                    sessionId: segment.sessionId, segmentId: segment.id,
                    word: word, kind: fk, timestampMs: segment.endMs
                ))
                continue
            }
            // 对 rule: standalone token + >=300ms trailing silence
            if m.text == "对", m.atomCount == 1,
               let silence = trailingSilenceMsByOffset[m.startOffset],
               silence >= duiSilenceThresholdMs {
                tokens.append(AnalyzedToken(
                    text: m.text, startOffset: m.startOffset, endOffset: m.endOffset,
                    kind: .filler, fillerWord: "对"
                ))
                hits.append(FillerHit(
                    sessionId: segment.sessionId, segmentId: segment.id,
                    word: "对", kind: .dui, timestampMs: segment.endMs
                ))
                continue
            }
            if set.particles.contains(m.text) {
                kind = .particle
            }
            tokens.append(AnalyzedToken(
                text: m.text, startOffset: m.startOffset, endOffset: m.endOffset, kind: kind
            ))
        }
        return FillerMatchResult(tokens: tokens, hits: hits)
    }

    private func isEnglish(_ s: String) -> Bool {
        // CharacterSet.letters includes CJK code points, so it can't tell English from Chinese.
        // Restrict to ASCII Latin letters (+ space for multi-word fillers like "you know").
        s.unicodeScalars.allSatisfy { ($0.isASCII && CharacterSet.letters.contains($0)) || $0 == " " }
    }
}

// MARK: - Rolling 60s filler window (Rule 1 input)

public struct FillerWindowSnapshot: Sendable, Equatable {
    public let totalPerMin: Double     // count over the 60s window == per-minute rate
    public let perWordPerMin: [String: Double]
    public init(totalPerMin: Double, perWordPerMin: [String: Double]) {
        self.totalPerMin = totalPerMin; self.perWordPerMin = perWordPerMin
    }
}

public struct FillerTracker {
    private var events: [(ts: Int64, word: String)] = []
    public init() {}

    public mutating func record(_ word: String, at ms: Int64) {
        events.append((ms, word))
        prune(now: ms)
    }

    public mutating func snapshot(now ms: Int64) -> FillerWindowSnapshot {
        prune(now: ms)
        let perWord = Dictionary(grouping: events, by: { $0.word }).mapValues { Double($0.count) }
        return FillerWindowSnapshot(totalPerMin: Double(events.count), perWordPerMin: perWord)
    }

    public var totalCount: Int { events.count }

    private mutating func prune(now: Int64) {
        let cutoff = now - 60_000
        events.removeAll { $0.ts < cutoff }
    }
}
