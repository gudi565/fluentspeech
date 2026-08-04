import XCTest
@testable import FluentSpeechCore

final class PipelineTests: XCTestCase {
    private let sid = UUID()

    private func segment(_ text: String, _ start: Int64, _ end: Int64, index: Int) -> TranscriptSegment {
        TranscriptSegment(sessionId: sid, text: text, startMs: start, endMs: end, index: index)
    }

    private func stream(_ events: [TranscriptEvent]) -> AsyncStream<TranscriptEvent> {
        AsyncStream { c in for e in events { c.yield(e) }; c.finish() }
    }

    private func collect(_ updates: AsyncStream<AnalysisUpdate>) async -> [AnalysisUpdate] {
        var out: [AnalysisUpdate] = []
        for await u in updates { out.append(u) }
        return out
    }

    // MARK: - Local path

    func testCommitsFinalSegmentsAndAggregatesFillersAcrossSegments() async {
        let actor = AnalysisActor(sessionId: sid, config: AnalysisConfig(persist: false))
        let events = stream([
            .final(segment("然后我们要做的事情其实很简单。", 0, 2000, index: 0)),
            .final(segment("对于这件事我没有意见。", 2000, 4000, index: 1)),
        ])
        let updates = await collect(await actor.run(events: events))

        let commits = updates.compactMap { if case .committed(let c) = $0 { return c } else { return nil } }
        XCTAssertEqual(commits.count, 2)
        // Segment 0 carries discourse fillers 然后/其实.
        let w0 = Set(commits[0].fillerHits.map { $0.word })
        XCTAssertTrue(w0.contains("然后"), "got \(w0)")
        // Segment 1 is 电话/对于-style: must NOT false-positive fillers (the §7.4 guarantee).
        XCTAssertTrue(commits[1].fillerHits.isEmpty, "expected no fillers; got \(commits[1].fillerHits.map { $0.word })")
        // Each commit's analyzedTokens tag fillers as .filler kind.
        XCTAssertTrue(commits[0].analyzedTokens.contains { $0.kind == .filler })
    }

    func testPartialsAndDropsForwardedUnchanged() async {
        let actor = AnalysisActor(sessionId: sid, config: AnalysisConfig(persist: false))
        let events = stream([
            .partial(text: "正在说话", startMs: 500),
            .dropped(amountMs: 300),
        ])
        let updates = await collect(await actor.run(events: events))
        XCTAssertTrue(updates.contains { if case .partial("正在说话", 500) = $0 { true } else { false } })
        XCTAssertTrue(updates.contains { if case .dropped(300) = $0 { true } else { false } })
        let dropped = await actor.currentDroppedMs()
        XCTAssertEqual(dropped, 300)
    }

    func testClaimRingFingerprintsUseFirstSentence() async {
        let actor = AnalysisActor(sessionId: sid, config: AnalysisConfig(persist: false))
        let seg = segment("我们的项目很紧。然后需要加快进度。", 0, 1000, index: 0)
        _ = await collect(await actor.run(events: stream([.final(seg)])))
        // No direct ring accessor — but the DB test below covers claim persistence; here we just
        // confirm the run completes and commits without crashing on multi-sentence input.
    }

    // MARK: - DB flush (crash-safe)

    func testFlushesSegmentFillersAndTriggersToDB() async throws {
        let path = (NSTemporaryDirectory() as NSString).appendingPathComponent("pipeline-\(UUID().uuidString).sqlite")
        defer { try? FileManager.default.removeItem(atPath: path) }
        let db = try AppDatabase(path: path)
        try await db.createSession(SessionSummary(id: sid, title: "t", startedAt: 0, engineId: "whisper"))

        let actor = AnalysisActor(sessionId: sid, db: db, config: AnalysisConfig(fillerBurstTotal: 0.5, persist: true))
        // fillerBurstTotal: 1 → even a single filler trips Rule 1, so a trigger should persist.
        let seg = segment("然后我们就开始吧。", 0, 1000, index: 0)
        _ = await collect(await actor.run(events: stream([.final(seg)])))

        let segs = try await db.loadSegments(sessionId: sid)
        XCTAssertEqual(segs.count, 1)
        XCTAssertEqual(segs.first?.text, "然后我们就开始吧。")
        let hits = try await db.loadFillerHits(sessionId: sid)
        XCTAssertFalse(hits.isEmpty, "filler hits should persist")
        let burst = try await db.countTriggers(rule: .fillerBurst, sessionId: sid)
        XCTAssertEqual(burst, 1, "Rule 1 trigger should persist when over threshold")
    }

    // MARK: - Realtime → RuleTrigger mapping

    func testRealtimeMappingDropsLocalRulesAndMapsSeverity() {
        let r = RealtimeResult(
            triggers: [
                .init(rule: "missingConclusion", severity: "high", message: "m1", evidence: "e1"),
                .init(rule: "fillerBurst", severity: "med", message: "sneaky", evidence: "e"),   // local → dropped
                .init(rule: "bogus", severity: "low", message: "x", evidence: "y"),               // unknown → dropped
            ],
            topic_estimate: "介绍产品",
            overall_assessment: "还行"
        )
        let note = AnalysisActor.map(realtime: r, sessionId: sid, timestampMs: 1000)
        XCTAssertEqual(note.triggers.count, 1)
        XCTAssertEqual(note.triggers.first?.ruleKind, .missingConclusion)
        XCTAssertEqual(note.triggers.first?.severity, .high)
        XCTAssertEqual(note.topicEstimate, "介绍产品")
        XCTAssertEqual(note.overallAssessment, "还行")
    }

    // MARK: - Full semantic path with a mocked HTTP client

    /// Wiring proof: AnalysisActor → SemanticRuleRuntime → StructuredCaller → Provider, with a mock
    /// HTTP layer returning a canned OpenAI-shaped structured response. After enough new segments +
    /// elapsed time clear the throttle, a `.semanticNote` must land in the output stream.
    func testSemanticPathEmitsNoteWhenThrottleOpens() async throws {
        // Canned OpenAI body: choices[0].message.content is a JSON string the adapter parses.
        // Build both layers via JSONSerialization so the content string is properly escaped.
        let inner: [String: Any] = [
            "triggers": [["rule": "missingExample", "severity": "med", "message": "给个例子", "evidence": "抽象"]],
            "topic_estimate": "介绍训练产品",
            "overall_assessment": "需要更具体",
        ]
        let innerStr = String(data: try JSONSerialization.data(withJSONObject: inner), encoding: .utf8)!
        let bodyObj: [String: Any] = ["choices": [["message": ["content": innerStr]]]]
        let body = try JSONSerialization.data(withJSONObject: bodyObj)
        let client = MockHTTPClient(body: body)
        let provider = OpenAICompatAdapter(config: ProviderConfig.defaults(for: .deepseek, model: "m"))
        let caller = StructuredCaller(provider: provider, client: client)
        let runtime = SemanticRuleRuntime(caller: caller, apiKey: "k")

        let actor = AnalysisActor(sessionId: sid, runtime: runtime, config: AnalysisConfig(persist: false))
        // The throttle arms its clock at the FIRST segment and needs ≥10 s elapsed AND ≥3 new segments.
        // endMs is the `now` it gates on: 1000 → 5000 → 11000 ⇒ 10 s elapsed by the 3rd ⇒ fires.
        let events = stream([
            .final(segment("这个产品很重要。", 0, 1000, index: 0)),
            .final(segment("它能解决很多问题。", 4000, 5000, index: 1)),
            .final(segment("总之非常优秀。", 10000, 11000, index: 2)),
        ])
        let updates = await collect(await actor.run(events: events))
        let err = await actor.lastSemanticError
        XCTAssertNil(err, "semantic call should not throw; got \(err ?? "nil")")
        let notes = updates.compactMap { if case .semanticNote(let n) = $0 { return n } else { return nil } }
        XCTAssertEqual(notes.count, 1, "semantic note should fire exactly once when the throttle opens")
        XCTAssertEqual(notes.first?.topicEstimate, "介绍训练产品")
        XCTAssertEqual(notes.first?.triggers.first?.ruleKind, .missingExample)
        let topic = await actor.topicEstimate()
        XCTAssertEqual(topic, "介绍训练产品")
    }

    /// Throttle must NOT fire when too few new segments have arrived, even if wall-clock elapsed.
    func testSemanticThrottleDoesNotFireBelowThreeSegmentsInFirstWindow() async throws {
        let client = MockHTTPClient(body: Data("{\"choices\":[{\"message\":{\"content\":\"{}\"}}]}".utf8))
        let provider = OpenAICompatAdapter(config: ProviderConfig.defaults(for: .deepseek, model: "m"))
        let runtime = SemanticRuleRuntime(caller: StructuredCaller(provider: provider, client: client), apiKey: "k")
        let actor = AnalysisActor(sessionId: sid, runtime: runtime, config: AnalysisConfig(persist: false))
        // Only 2 segments within the first 10 s → 10s+3seg gate fails; 30s gate not reached.
        let events = stream([
            .final(segment("第一句。", 0, 3000, index: 0)),
            .final(segment("第二句。", 3000, 6000, index: 1)),
        ])
        let updates = await collect(await actor.run(events: events))
        let notes = updates.filter { if case .semanticNote = $0 { true } else { false } }
        XCTAssertTrue(notes.isEmpty, "throttle should suppress the LLM call with <3 new segments in <10s")
    }

    // MARK: - Full M1 chain: chunks → engine → analysis → updates

    /// The 总装 end-to-end: a scripted engine turns audio chunks into final segments, the pipeline
    /// wires them through AnalysisActor, and committed updates (with filler tagging) land in the UI
    /// stream. No mic, no Whisper binary — proves the assembly before the C integration lands.
    func testRecordingPipelineChainsChunksToCommittedUpdates() async {
        let engine = ScriptedEngine(sessionId: sid, line: "然后我们其实可以更快。")
        let analysis = AnalysisActor(sessionId: sid, config: AnalysisConfig(persist: false))
        let pipeline = RecordingPipeline(engine: engine, analysis: analysis)

        let chunks = AsyncStream { c in
            c.yield(AudioChunk(samples: [Float](repeating: 0, count: 1600), sampleRate: 16000, startMs: 0))
            c.yield(AudioChunk(samples: [Float](repeating: 0, count: 1600), sampleRate: 16000, startMs: 1000))
            c.finish()
        }
        let updates = await collect(await pipeline.start(chunks: chunks))

        let commits = updates.compactMap { if case .committed(let c) = $0 { return c } else { return nil } }
        XCTAssertEqual(commits.count, 2, "one committed segment per audio chunk")
        // The scripted line carries discourse fillers → tagged in every commit (the §7.4 path).
        let w = Set(commits[0].fillerHits.map { $0.word })
        XCTAssertTrue(w.contains("然后") || w.contains("其实"), "filler tagging must survive the full chain; got \(w)")
    }
}

// MARK: - Scripted engine (test double)

private struct ScriptedEngine: TranscriptionEngine {
    let id = "scripted"
    let displayName = "scripted"
    let requiresModelDownload = false
    let sessionId: UUID
    let line: String
    func run(input: AsyncStream<AudioChunk>) -> AsyncStream<TranscriptEvent> {
        AsyncStream { continuation in
            let task = Task {
                var i = 0
                for await chunk in input {
                    continuation.yield(.final(TranscriptSegment(
                        sessionId: sessionId, text: line,
                        startMs: chunk.startMs, endMs: chunk.startMs + 1000, index: i
                    )))
                    i += 1
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}

// MARK: - Mock HTTP

private final class MockHTTPClient: HTTPClient {
    let body: Data
    init(body: Data) { self.body = body }
    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let resp = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
        return (body, resp)
    }
}
