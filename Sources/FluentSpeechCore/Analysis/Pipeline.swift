import Foundation

// ARCHITECTURE.md §4.1 / §4.2 — AnalysisActor is the brain. It consumes finalized transcript events
// from a TranscriptionEngine, runs the two LOCAL rules on every final segment, advances the
// FillerTracker / SentenceRing / SessionClaimRing, flushes each segment in a single crash-safe DB
// transaction, and signals the throttled SemanticRuleRuntime. Output is an AsyncStream<AnalysisUpdate>
// the ViewModel renders. Whisper emits ONLY `.final`; the Apple bridge may also emit `.partial`
// (forwarded, never analyzed). This file is pure Swift and fully unit-testable with stub engines —
// the mic tap and whisper_full wiring live in Audio/ and Transcription/.

// MARK: - Pipeline output types

public enum AnalysisUpdate: Sendable {
    /// Apple engine only; muted gray italic in the UI, never analyzed.
    case partial(text: String, startMs: Int64)
    /// A finalized, locally-analyzed segment (fillers tagged, vague suggestions, local triggers).
    case committed(Commit)
    /// Observable backpressure signal — surfaced as "录音过载，丢失 N 秒" + a [gap] marker.
    case dropped(amountMs: Int)
    /// A throttled LLM semantic-check result (severity-gated before live surfacing by the UI).
    case semanticNote(SemanticNote)
}

public struct Commit: Sendable {
    public let segment: TranscriptSegment
    public let analyzedTokens: [AnalyzedToken]
    public let fillerHits: [FillerHit]
    public let replacements: [WordReplacement]
    public let localTriggers: [RuleTrigger]
    public init(
        segment: TranscriptSegment, analyzedTokens: [AnalyzedToken],
        fillerHits: [FillerHit], replacements: [WordReplacement], localTriggers: [RuleTrigger]
    ) {
        self.segment = segment; self.analyzedTokens = analyzedTokens
        self.fillerHits = fillerHits; self.replacements = replacements
        self.localTriggers = localTriggers
    }
}

public struct SemanticNote: Sendable {
    public let triggers: [RuleTrigger]
    public let topicEstimate: String?
    public let overallAssessment: String?
    public init(triggers: [RuleTrigger], topicEstimate: String?, overallAssessment: String?) {
        self.triggers = triggers; self.topicEstimate = topicEstimate
        self.overallAssessment = overallAssessment
    }
}

// MARK: - Config

public struct AnalysisConfig: Sendable {
    public var vagueEngine: VagueWordEngine
    public var fillerBurstTotal: Double        // Rule 1 rolling threshold (default 15/min)
    public var fillerBurstPerWord: Double      // Rule 1 per-word threshold (default 5/min)
    public var claimRingCapacity: Int          // §6.2 Rule 6 — last 30 claims
    public var sentenceRingCapacity: Int       // repetition lookup window
    public var windowCharBudget: Int           // recent-transcript window fed to the LLM (~800 tok)
    public var persist: Bool                   // flush each segment to the DB (crash-safe)
    public init(
        vagueEngine: VagueWordEngine = VagueWordEngine(),
        fillerBurstTotal: Double = 15, fillerBurstPerWord: Double = 5,
        claimRingCapacity: Int = 30, sentenceRingCapacity: Int = 50,
        windowCharBudget: Int = 1200, persist: Bool = true
    ) {
        self.vagueEngine = vagueEngine
        self.fillerBurstTotal = fillerBurstTotal; self.fillerBurstPerWord = fillerBurstPerWord
        self.claimRingCapacity = claimRingCapacity; self.sentenceRingCapacity = sentenceRingCapacity
        self.windowCharBudget = windowCharBudget; self.persist = persist
    }
}

// MARK: - AnalysisActor

public actor AnalysisActor {
    public let sessionId: UUID
    private let db: AppDatabase?
    private let runtime: SemanticRuleRuntime?
    private weak var capabilities: AppCapabilities?
    private let config: AnalysisConfig

    private var localRules: LocalRuleEngine
    private var claimRing: SessionClaimRing
    private var recentTexts: [String] = []
    private var currentTopic: String?
    private var droppedMs: Int64 = 0

    private var output: AsyncStream<AnalysisUpdate>.Continuation?
    private var loopTask: Task<Void, Never>?

    public init(
        sessionId: UUID,
        db: AppDatabase? = nil,
        runtime: SemanticRuleRuntime? = nil,
        capabilities: AppCapabilities? = nil,
        config: AnalysisConfig = AnalysisConfig()
    ) {
        self.sessionId = sessionId
        self.db = db; self.runtime = runtime; self.capabilities = capabilities
        self.config = config
        self.localRules = LocalRuleEngine(
            fillerBurstTotal: config.fillerBurstTotal, fillerBurstPerWord: config.fillerBurstPerWord,
            sentenceRingCapacity: config.sentenceRingCapacity
        )
        self.claimRing = SessionClaimRing(capacity: config.claimRingCapacity)
    }

    /// Drive the analysis loop. The returned stream finishes when `events` finishes or the consumer
    /// deinitializes the stream. Idempotent: re-calling replaces the active loop.
    public func run(events: AsyncStream<TranscriptEvent>) -> AsyncStream<AnalysisUpdate> {
        loopTask?.cancel()
        return AsyncStream { continuation in
            self.output = continuation
            let task = Task { [weak self] in
                for await event in events {
                    guard let self else { break }
                    await self.handle(event)
                }
                await self?.finish()
            }
            self.loopTask = task
            continuation.onTermination = { @Sendable [weak self] _ in
                task.cancel()
                Task { await self?.finish() }
            }
        }
    }

    /// Tear down: finish the output stream and stop iterating input.
    public func finish() {
        loopTask?.cancel()
        loopTask = nil
        output?.finish()
        output = nil
    }

    public func currentDroppedMs() -> Int64 { droppedMs }
    public func topicEstimate() -> String? { currentTopic }
    /// Last swallowed semantic-call error (diagnostic; nil if the last check succeeded or wasn't due).
    public private(set) var lastSemanticError: String?

    // MARK: - Per-event handling

    private func handle(_ event: TranscriptEvent) async {
        switch event {
        case .partial(let text, let startMs):
            output?.yield(.partial(text: text, startMs: startMs))
        case .final(let segment):
            let commit = await processFinal(segment)
            output?.yield(.committed(commit))
        case .dropped(let amountMs):
            droppedMs += Int64(amountMs)
            output?.yield(.dropped(amountMs: amountMs))
        }
    }

    /// Run LOCAL rules, advance rings, flush DB (crash-safe), maybe fire the throttled LLM check.
    private func processFinal(_ segment: TranscriptSegment) async -> Commit {
        // The engine is session-agnostic (emits a placeholder id); stamp the real session here.
        var seg = segment
        seg.sessionId = sessionId
        let result = localRules.evaluate(segment: seg, vagueEngine: config.vagueEngine)

        // Rule 6 claim fingerprint — the contradiction prompt sees ALL claims in the ring.
        let claim = SessionClaim(
            sessionId: sessionId, segmentId: seg.id,
            summary: SessionClaimRing.fingerprint(for: seg), createdAt: seg.endMs
        )
        claimRing.push(claim)

        // Crash-safe flush: every finalized segment lands inside one transaction (§5).
        if config.persist, let db {
            try? await db.flushSegment(
                seg, fillerHits: result.fillerHits, triggers: result.triggers,
                replacements: result.replacements, claim: claim
            )
        }

        // Throttled semantic check (§6.3). In-flight blocks new fires; not due → nil.
        if let runtime {
            await runtime.registerFinalSegment()
            recentTexts.append(seg.effectiveText)
            pruneWindow()
            let window = recentTexts.joined(separator: "\n")
            do {
                if let r = try await runtime.evaluateIfDue(
                    now: seg.endMs, window: window, claims: claimRing.all, topic: currentTopic
                ) {
                    let note = Self.map(realtime: r, sessionId: sessionId, timestampMs: seg.endMs)
                    if let t = note.topicEstimate, !t.isEmpty { currentTopic = t }
                    await capabilities?.markSuccess()
                    output?.yield(.semanticNote(note))
                } else {
                    await capabilities?.markSuccess()
                }
            } catch {
                // Live-health is AppCapabilities' job (§6.1 / §9.4): 3 consecutive failures → offline.
                lastSemanticError = "\(error)"
                await capabilities?.markFailure()
            }
        }

        // Fold vague-word matches into the analyzed-token stream so the caption renderer can underline
        // them (§10). The filler and vague mergers both run over the SAME atomized text, so a vague
        // match's startOffset lines up with a token's startOffset exactly. We upgrade any `.word`
        // token at a vague offset to `.vague` (carrying suggestions). The `.word` guard means a
        // filler/particle token wins if offsets ever collide — filler is the more actionable signal.
        var analyzedTokens = result.analyzedTokens
        if !result.vagueMatches.isEmpty {
            let vagueByStart = Dictionary(uniqueKeysWithValues: result.vagueMatches.map { ($0.startOffset, $0) })
            for i in analyzedTokens.indices {
                if analyzedTokens[i].kind == .word, let vm = vagueByStart[analyzedTokens[i].startOffset] {
                    analyzedTokens[i].kind = .vague
                    analyzedTokens[i].vagueSuggestions = vm.suggestions
                }
            }
        }

        return Commit(
            segment: seg, analyzedTokens: analyzedTokens,
            fillerHits: result.fillerHits, replacements: result.replacements,
            localTriggers: result.triggers
        )
    }

    private func pruneWindow() {
        var total = recentTexts.reduce(0) { $0 + $1.count }
        while total > config.windowCharBudget, recentTexts.count > 1 {
            total -= recentTexts.removeFirst().count
        }
    }

    // MARK: - Realtime result → RuleTrigger mapping

    /// Map the LLM's structured result into domain RuleTriggers. Local rules are dropped here (the
    /// LLM is told not to emit them; if it does, we ignore — local rules are authoritative).
    static func map(
        realtime r: RealtimeResult, sessionId: UUID, timestampMs: Int64
    ) -> SemanticNote {
        let triggers: [RuleTrigger] = r.triggers.compactMap { t in
            guard let kind = RuleKind(rawValue: t.rule), !kind.isLocal else { return nil }
            let sevInt = ["low": 0, "med": 1, "high": 2][t.severity] ?? 1
            let severity = Severity(rawValue: sevInt) ?? .med
            return RuleTrigger(
                sessionId: sessionId, ruleKind: kind, severity: severity,
                message: t.message, evidence: t.evidence, timestampMs: timestampMs
            )
        }
        let topic = r.topic_estimate.isEmpty ? nil : r.topic_estimate
        let assessment = r.overall_assessment.isEmpty ? nil : r.overall_assessment
        return SemanticNote(triggers: triggers, topicEstimate: topic, overallAssessment: assessment)
    }
}
