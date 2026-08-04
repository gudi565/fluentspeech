import Foundation

// ARCHITECTURE.md §6.2 — the two LOCAL rules run on EVERY finalized segment inside AnalysisActor.
// Rule 1 (filler burst): rolling 60s window. Rule 2 (repetition): Simhash recall → Levenshtein
// confirm over linguistic sentences. The 9 LLM rules live in SemanticRuleEngine (LLM module).

public struct LocalRuleEngine {
    public var fillerTracker: FillerTracker
    public var sentenceRing: SentenceRing
    public let repetition: RepetitionDetector
    public let fillerMatcher: FillerMatcher
    public let fillerBurstTotal: Double      // 15/min
    public let fillerBurstPerWord: Double    // 5/min

    public init(
        fillerBurstTotal: Double = 15,
        fillerBurstPerWord: Double = 5,
        repetition: RepetitionDetector = RepetitionDetector(),
        fillerMatcher: FillerMatcher = FillerMatcher(),
        sentenceRingCapacity: Int = 50
    ) {
        self.fillerTracker = FillerTracker()
        self.sentenceRing = SentenceRing(capacity: sentenceRingCapacity)
        self.repetition = repetition
        self.fillerMatcher = fillerMatcher
        self.fillerBurstTotal = fillerBurstTotal
        self.fillerBurstPerWord = fillerBurstPerWord
    }

    /// Run on a finalized segment. Returns filler hits (always), word-replacement suggestions,
    /// and any local rule triggers. Also advances internal rings/tracker state.
    public mutating func evaluate(
        segment: TranscriptSegment,
        vagueEngine: VagueWordEngine,
        trailingSilenceMsByOffset: [Int: Int] = [:]
    ) -> LocalRuleResult {
        let atoms = Tokenizer.atoms(of: segment.effectiveText)
        let fill = fillerMatcher.match(segment: segment, trailingSilenceMsByOffset: trailingSilenceMsByOffset)

        // vague-word suggestions → WordReplacement list
        let vagueMatches = vagueEngine.find(in: atoms)
        let replacements: [WordReplacement] = vagueMatches.map {
            WordReplacement(original: $0.text, suggestions: $0.suggestions, segmentId: segment.id, timestampMs: segment.endMs)
        }

        var triggers: [RuleTrigger] = []

        // Rule 1: filler burst (rolling)
        for h in fill.hits { fillerTracker.record(h.word, at: h.timestampMs) }
        let snap = fillerTracker.snapshot(now: segment.endMs)
        if snap.totalPerMin > fillerBurstTotal
            || snap.perWordPerMin.values.contains(where: { $0 > fillerBurstPerWord }) {
            let worst = snap.perWordPerMin.max(by: { $0.value < $1.value })
            triggers.append(RuleTrigger(
                sessionId: segment.sessionId, segmentId: segment.id,
                ruleKind: .fillerBurst, severity: .high,
                message: "填充词频率偏高（约 \(Int(snap.totalPerMin))/分钟）",
                evidence: worst.map { "\($0.key) 约\(Int($0.value))/分钟" } ?? "",
                timestampMs: segment.endMs
            ))
        }

        // Rule 2: repetition — over linguistic sentences, content-token-gated
        let contentTokSeq = ContentTokens.extract(atoms, fillerSet: fillerMatcher.set)
        for sentence in LinguisticSentences.all(in: segment.effectiveText) {
            let sentAtoms = Tokenizer.atoms(of: sentence)
            let sentContent = ContentTokens.extract(sentAtoms, fillerSet: fillerMatcher.set)
            let hash = Simhash64.hash(tokens: sentContent.isEmpty ? sentAtoms.map { $0.text } : sentContent)
            if let t = repetition.evaluate(
                sentence: sentence, contentTokens: sentContent, hash: hash,
                ring: sentenceRing, sessionId: segment.sessionId, segmentId: segment.id,
                timestampMs: segment.endMs
            ) {
                triggers.append(t)
            }
            sentenceRing.push(hash: hash, segmentId: segment.id, text: sentence)
        }
        _ = contentTokSeq

        return LocalRuleResult(
            analyzedTokens: fill.tokens,
            fillerHits: fill.hits,
            replacements: replacements,
            triggers: triggers,
            vagueMatches: vagueMatches
        )
    }
}

public struct LocalRuleResult: Sendable {
    public let analyzedTokens: [AnalyzedToken]
    public let fillerHits: [FillerHit]
    public let replacements: [WordReplacement]
    public let triggers: [RuleTrigger]
    public let vagueMatches: [VagueMatch]
    public init(analyzedTokens: [AnalyzedToken], fillerHits: [FillerHit], replacements: [WordReplacement], triggers: [RuleTrigger], vagueMatches: [VagueMatch]) {
        self.analyzedTokens = analyzedTokens; self.fillerHits = fillerHits
        self.replacements = replacements; self.triggers = triggers; self.vagueMatches = vagueMatches
    }
}
