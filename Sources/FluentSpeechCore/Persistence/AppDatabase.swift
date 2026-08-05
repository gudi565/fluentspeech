import Foundation
import SQLite3

// ARCHITECTURE.md §5 — raw SQLite3 (zero external dependency; FTS5 ships with the system SQLite).
// All access serialized through an actor. A finalized segment is flushed inside a single
// transaction (crash-safe); on launch, sessions with endedAt == nil offer Resume/Save/Discard.

public enum DBValue {
    case int(Int64)
    case text(String)
    case double(Double)
    case null
}

public enum DLError: Error, LocalizedError {
    case openFailure(String)
    case stepFailure(String)
    case prepareFailure(String)
    public var errorDescription: String? {
        switch self {
        case .openFailure(let s): return "DB open failed: \(s)"
        case .stepFailure(let s): return "DB step failed: \(s)"
        case .prepareFailure(let s): return "DB prepare failed: \(s)"
        }
    }
}

public actor AppDatabase {
    private var db: OpaquePointer?
    public let path: String

    public init(path: String) throws {
        self.path = path
        var handle: OpaquePointer?
        if sqlite3_open(path, &handle) != SQLITE_OK {
            let msg = String(cString: sqlite3_errmsg(handle))
            sqlite3_close(handle)
            throw DLError.openFailure(msg)
        }
        guard let db = handle else { throw DLError.openFailure("nil handle") }
        // Configure + migrate on the raw handle BEFORE assigning to isolated storage.
        try Self.execRaw(db, "PRAGMA journal_mode=WAL;")
        try Self.execRaw(db, "PRAGMA synchronous=NORMAL;")
        try Self.execRaw(db, "PRAGMA busy_timeout=5000;")
        try Self.execRaw(db, "PRAGMA foreign_keys=ON;")
        try Self.migrateRaw(db)
        self.db = db
    }

    deinit { if let db { sqlite3_close(db) } }

    // MARK: - Schema migration

    nonisolated private static func migrateRaw(_ db: OpaquePointer) throws {
        try execRaw(db, Self.migrationSQL)
    }

    nonisolated private static let migrationSQL: String = """
        CREATE TABLE IF NOT EXISTS session_record (
            id TEXT PRIMARY KEY,
            title TEXT NOT NULL,
            started_at INTEGER NOT NULL,
            ended_at INTEGER,
            engine_id TEXT NOT NULL,
            model_id TEXT
        );
        CREATE TABLE IF NOT EXISTS transcript_segment_record (
            id TEXT PRIMARY KEY,
            session_id TEXT NOT NULL,
            seq INTEGER NOT NULL,
            text TEXT NOT NULL,
            edited_text TEXT,
            start_ms INTEGER NOT NULL,
            end_ms INTEGER NOT NULL,
            emotion_tags_json TEXT,
            FOREIGN KEY (session_id) REFERENCES session_record(id) ON DELETE CASCADE
        );
        CREATE INDEX IF NOT EXISTS idx_seg_session ON transcript_segment_record(session_id);
        CREATE TABLE IF NOT EXISTS filler_hit_record (
            id TEXT PRIMARY KEY,
            session_id TEXT NOT NULL,
            segment_id TEXT NOT NULL,
            word TEXT NOT NULL,
            kind TEXT NOT NULL,
            ts_ms INTEGER NOT NULL,
            FOREIGN KEY (session_id) REFERENCES session_record(id) ON DELETE CASCADE
        );
        CREATE INDEX IF NOT EXISTS idx_fh_session ON filler_hit_record(session_id);
        CREATE TABLE IF NOT EXISTS rule_trigger_record (
            id TEXT PRIMARY KEY,
            session_id TEXT NOT NULL,
            segment_id TEXT,
            rule TEXT NOT NULL,
            severity INTEGER NOT NULL,
            message TEXT NOT NULL,
            evidence TEXT NOT NULL,
            ts_ms INTEGER NOT NULL,
            FOREIGN KEY (session_id) REFERENCES session_record(id) ON DELETE CASCADE
        );
        CREATE INDEX IF NOT EXISTS idx_rt_session ON rule_trigger_record(session_id);
        CREATE TABLE IF NOT EXISTS word_replacement_record (
            id TEXT PRIMARY KEY,
            session_id TEXT NOT NULL,
            original TEXT NOT NULL,
            suggestions TEXT NOT NULL,
            segment_id TEXT,
            ts_ms INTEGER NOT NULL,
            FOREIGN KEY (session_id) REFERENCES session_record(id) ON DELETE CASCADE
        );
        CREATE TABLE IF NOT EXISTS session_claim (
            id TEXT PRIMARY KEY,
            session_id TEXT NOT NULL,
            segment_id TEXT NOT NULL,
            summary TEXT NOT NULL,
            created_at INTEGER NOT NULL,
            FOREIGN KEY (session_id) REFERENCES session_record(id) ON DELETE CASCADE
        );
        CREATE TABLE IF NOT EXISTS session_note (
            session_id TEXT PRIMARY KEY,
            topic_estimate TEXT,
            overall_assessment TEXT
        );
        CREATE TABLE IF NOT EXISTS lexicon_meta (
            source TEXT PRIMARY KEY,
            version TEXT,
            count INTEGER,
            imported_at INTEGER
        );
        CREATE TABLE IF NOT EXISTS emotion_word (
            word TEXT NOT NULL,
            source TEXT NOT NULL,
            category_code TEXT,
            polarity INTEGER,
            intensity INTEGER,
            PRIMARY KEY (word, source)
        );
        CREATE INDEX IF NOT EXISTS idx_ew_word ON emotion_word(word);
        CREATE TABLE IF NOT EXISTS report_record (
            session_id TEXT PRIMARY KEY,
            json TEXT NOT NULL,
            model_id TEXT,
            schema_version TEXT,
            generated_at INTEGER
        );
        """

    // MARK: - Low-level

    nonisolated private static func execRaw(_ db: OpaquePointer, _ sql: String) throws {
        var errmsg: UnsafeMutablePointer<CChar>?
        let rc = sqlite3_exec(db, sql, nil, nil, &errmsg)
        if rc != SQLITE_OK {
            let msg = errmsg.map { String(cString: $0) } ?? "?"
            sqlite3_free(errmsg)
            throw DLError.stepFailure(msg)
        }
    }

    public func execute(_ sql: String) throws {
        guard let db else { throw DLError.openFailure("db closed") }
        try Self.execRaw(db, sql)
    }

    private func run(_ sql: String, bindings: [DBValue]) throws {
        guard let db else { throw DLError.openFailure("db closed") }
        var stmt: OpaquePointer?
        if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) != SQLITE_OK {
            throw DLError.prepareFailure(String(cString: sqlite3_errmsg(db)))
        }
        defer { sqlite3_finalize(stmt) }
        for (i, value) in bindings.enumerated() {
            let idx = Int32(i + 1)
            switch value {
            case .int(let v): sqlite3_bind_int64(stmt, idx, v)
            case .text(let v): sqlite3_bind_text(stmt, idx, v, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
            case .double(let v): sqlite3_bind_double(stmt, idx, v)
            case .null: sqlite3_bind_null(stmt, idx)
            }
        }
        let step = sqlite3_step(stmt)
        if step != SQLITE_DONE && step != SQLITE_ROW {
            throw DLError.stepFailure(String(cString: sqlite3_errmsg(db)))
        }
    }

    private func transaction<T>(_ body: () throws -> T) throws -> T {
        try execute("BEGIN;")
        do {
            let r = try body()
            try execute("COMMIT;")
            return r
        } catch {
            try? execute("ROLLBACK;")
            throw error
        }
    }

    // MARK: - Session CRUD

    public func createSession(_ s: SessionSummary) throws {
        try run("INSERT INTO session_record(id,title,started_at,ended_at,engine_id,model_id) VALUES(?,?,?,?,?,?);", bindings: [
            .text(s.id.uuidString), .text(s.title), .int(s.startedAt),
            (s.endedAt.map { .int($0) } ?? .null), .text(s.engineId),
            (s.modelId.map { .text($0) } ?? .null),
        ])
    }

    public func endSession(_ id: UUID, endedAt: Int64, modelId: String?) throws {
        try run("UPDATE session_record SET ended_at=?, model_id=COALESCE(?,model_id) WHERE id=?;", bindings: [
            .int(endedAt), (modelId.map { .text($0) } ?? .null), .text(id.uuidString),
        ])
    }

    public func sessionsNeedingResume() throws -> [UUID] {
        guard let db else { return [] }
        var stmt: OpaquePointer?
        var ids: [UUID] = []
        if sqlite3_prepare_v2(db, "SELECT id FROM session_record WHERE ended_at IS NULL ORDER BY started_at DESC;", -1, &stmt, nil) == SQLITE_OK {
            while sqlite3_step(stmt) == SQLITE_ROW {
                if let c = sqlite3_column_text(stmt, 0) { ids.append(UUID(uuidString: String(cString: c)) ?? UUID()) }
            }
        }
        sqlite3_finalize(stmt)
        return ids
    }

    public func recentSessions(limit: Int = 50) throws -> [SessionSummary] {
        guard let db else { return [] }
        var stmt: OpaquePointer?
        var out: [SessionSummary] = []
        let sql = "SELECT id,title,started_at,ended_at,engine_id,model_id FROM session_record ORDER BY started_at DESC LIMIT ?;"
        if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK {
            sqlite3_bind_int64(stmt, 1, Int64(limit))
            while sqlite3_step(stmt) == SQLITE_ROW {
                let id = uuidCol(stmt, 0)
                let title = textCol(stmt, 1) ?? ""
                let started = sqlite3_column_int64(stmt, 2)
                let endedVal: Int64? = sqlite3_column_type(stmt, 3) == SQLITE_NULL ? nil : sqlite3_column_int64(stmt, 3)
                let engine = textCol(stmt, 4) ?? ""
                let model = textCol(stmt, 5)
                out.append(SessionSummary(id: id, title: title, startedAt: started, endedAt: endedVal, engineId: engine, modelId: model))
            }
        }
        sqlite3_finalize(stmt)
        return out
    }

    /// Per-session trend stats for the history "am I improving?" view (HistoryView.TrendView). Returns
    /// the most recent `limit` sessions, re-sorted oldest → newest so a line chart reads left-to-right.
    /// Per session: filler-hit COUNT, duration from min/max transcript-segment timestamps (0 if none),
    /// and total_score light-extracted from the saved report_record JSON (nil if absent). Engine/model
    /// are included so the chart can flag cross-model sessions per the comparability honesty note
    /// (ARCHITECTURE.md §12 risk #9 — 不同模型分数不完全可比). Rate math delegates to the pure
    /// `SessionStats` helper so it has exactly one testable definition.
    public func recentSessionStats(limit: Int = 50) throws -> [SessionStat] {
        guard let db else { return [] }
        var stmt: OpaquePointer?
        var out: [SessionStat] = []
        // Inner query: most recent N (DESC). Outer: re-sort ASC for chronological plotting. Correlated
        // subqueries touch indices idx_fh_session / idx_seg_session so this stays cheap per row.
        let sql = """
            SELECT started_at, engine_id, model_id, filler_count, duration_ms, report_json FROM (
                SELECT s.started_at, s.engine_id, s.model_id,
                       (SELECT COUNT(*) FROM filler_hit_record f WHERE f.session_id = s.id) AS filler_count,
                       COALESCE((SELECT MAX(t.end_ms) - MIN(t.start_ms)
                                   FROM transcript_segment_record t WHERE t.session_id = s.id), 0) AS duration_ms,
                       (SELECT r.json FROM report_record r WHERE r.session_id = s.id) AS report_json
                FROM session_record s
                ORDER BY s.started_at DESC
                LIMIT ?
            ) ORDER BY started_at ASC;
            """
        if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK {
            sqlite3_bind_int64(stmt, 1, Int64(limit))
            while sqlite3_step(stmt) == SQLITE_ROW {
                let startedAt = sqlite3_column_int64(stmt, 0)
                let engine = textCol(stmt, 1) ?? ""
                let model = textCol(stmt, 2)
                let fillerCount = Int(sqlite3_column_int64(stmt, 3))
                let durationMs = sqlite3_column_int64(stmt, 4)
                let reportJSON = textCol(stmt, 5)
                let durationSec = Double(durationMs) / 1000.0
                let rate = SessionStats.fillerRatePerMin(count: fillerCount, durationSec: durationSec)
                out.append(SessionStat(startedAt: startedAt, fillerCount: fillerCount,
                                       durationSec: durationSec, fillerRatePerMin: rate,
                                       totalScore: Self.extractTotalScore(reportJSON),
                                       engineId: engine, modelId: model))
            }
        }
        sqlite3_finalize(stmt)
        return out
    }

    /// Light scan for `"total_score":<int>` in the report JSON — avoids a full Codable decode per row
    /// (the trend line needs only this one number). nil when there is no report, no key, or the value
    /// isn't an integer. Tolerates optional whitespace around the colon.
    nonisolated private static func extractTotalScore(_ json: String?) -> Int? {
        guard let json, !json.isEmpty else { return nil }
        guard let keyRange = json.range(of: "\"total_score\"") else { return nil }
        var rest = json[keyRange.upperBound...]
        guard let colon = rest.firstIndex(of: ":") else { return nil }
        rest = rest[rest.index(after: colon)...]
        while let first = rest.first, first.isWhitespace { rest = rest.dropFirst() }   // skip space
        var digits = ""
        if rest.first == "-" { digits.append("-"); rest = rest.dropFirst() }
        while let first = rest.first, first.isNumber { digits.append(first); rest = rest.dropFirst() }
        guard !digits.isEmpty, digits != "-" else { return nil }
        return Int(digits)
    }

    // MARK: - Segment flush (crash-safe, single transaction)

    public func flushSegment(_ segment: TranscriptSegment, fillerHits: [FillerHit], triggers: [RuleTrigger], replacements: [WordReplacement], claim: SessionClaim?) throws {
        try transaction {
            try run("INSERT INTO transcript_segment_record(id,session_id,seq,text,edited_text,start_ms,end_ms,emotion_tags_json) VALUES(?,?,?,?,?,?,?,?);", bindings: [
                .text(segment.id.uuidString), .text(segment.sessionId.uuidString), .int(Int64(segment.index)),
                .text(segment.text), (segment.editedText.map { .text($0) } ?? .null),
                .int(segment.startMs), .int(segment.endMs),
                (segment.emotionTagsJSON.map { .text($0) } ?? .null),
            ])
            for h in fillerHits {
                try run("INSERT INTO filler_hit_record(id,session_id,segment_id,word,kind,ts_ms) VALUES(?,?,?,?,?,?);", bindings: [
                    .text(h.id.uuidString), .text(h.sessionId.uuidString), .text(h.segmentId.uuidString),
                    .text(h.word), .text(h.kind.rawValue), .int(h.timestampMs),
                ])
            }
            for t in triggers {
                try run("INSERT INTO rule_trigger_record(id,session_id,segment_id,rule,severity,message,evidence,ts_ms) VALUES(?,?,?,?,?,?,?,?);", bindings: [
                    .text(t.id.uuidString), .text(t.sessionId.uuidString),
                    (t.segmentId.map { .text($0.uuidString) } ?? .null),
                    .text(t.ruleKind.rawValue), .int(Int64(t.severity.rawValue)),
                    .text(t.message), .text(t.evidence), .int(t.timestampMs),
                ])
            }
            for r in replacements {
                let sugg = r.suggestions.joined(separator: ",")
                try run("INSERT INTO word_replacement_record(id,session_id,original,suggestions,segment_id,ts_ms) VALUES(?,?,?,?,?,?);", bindings: [
                    .text(r.id.uuidString), .text(segment.sessionId.uuidString), .text(r.original), .text(sugg),
                    (r.segmentId.map { .text($0.uuidString) } ?? .null), .int(r.timestampMs),
                ])
            }
            if let claim {
                try run("INSERT INTO session_claim(id,session_id,segment_id,summary,created_at) VALUES(?,?,?,?,?);", bindings: [
                    .text(claim.id.uuidString), .text(claim.sessionId.uuidString), .text(claim.segmentId.uuidString),
                    .text(claim.summary), .int(claim.createdAt),
                ])
            }
        }
    }

    public func loadSegments(sessionId: UUID) throws -> [TranscriptSegment] {
        guard let db else { return [] }
        var stmt: OpaquePointer?
        var out: [TranscriptSegment] = []
        let sql = "SELECT id,seq,text,edited_text,start_ms,end_ms FROM transcript_segment_record WHERE session_id=? ORDER BY seq ASC;"
        if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK {
            sqlite3_bind_text(stmt, 1, sessionId.uuidString, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
            while sqlite3_step(stmt) == SQLITE_ROW {
                out.append(TranscriptSegment(
                    id: uuidCol(stmt, 0), sessionId: sessionId,
                    text: textCol(stmt, 2) ?? "",
                    startMs: sqlite3_column_int64(stmt, 4),
                    endMs: sqlite3_column_int64(stmt, 5),
                    index: Int(sqlite3_column_int64(stmt, 1)),
                    editedText: textCol(stmt, 3),
                    emotionTagsJSON: nil
                ))
            }
        }
        sqlite3_finalize(stmt)
        return out
    }

    public func loadFillerHits(sessionId: UUID) throws -> [FillerHit] {
        guard let db else { return [] }
        var stmt: OpaquePointer?
        var out: [FillerHit] = []
        let sql = "SELECT id,segment_id,word,kind,ts_ms FROM filler_hit_record WHERE session_id=?;"
        if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK {
            sqlite3_bind_text(stmt, 1, sessionId.uuidString, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
            while sqlite3_step(stmt) == SQLITE_ROW {
                let seg = uuidCol(stmt, 1)
                let word = textCol(stmt, 2) ?? ""
                let kind = FillerKind(rawValue: textCol(stmt, 3) ?? "discourse") ?? .discourse
                out.append(FillerHit(id: uuidCol(stmt, 0), sessionId: sessionId, segmentId: seg, word: word, kind: kind, timestampMs: sqlite3_column_int64(stmt, 4)))
            }
        }
        sqlite3_finalize(stmt)
        return out
    }

    /// Persist a generated Report as JSON in report_record (single source of truth — markdown is
    /// re-derived via MarkdownExporter on reopen, so old reports render with the current exporter).
    public func saveReport(_ sessionId: UUID, report: Report) throws {
        guard let json = (try? JSONEncoder().encode(report)).flatMap({ String(data: $0, encoding: .utf8) }) else { return }
        try run(
            "INSERT OR REPLACE INTO report_record(session_id,json,model_id,schema_version,generated_at) VALUES(?,?,?,?,?);",
            bindings: [
                .text(sessionId.uuidString), .text(json),
                report.model_id.map { DBValue.text($0) } ?? .null,
                .text(report.schema_version), .int(report.generated_at_ms)
            ])
    }

    public func loadReport(_ sessionId: UUID) throws -> Report? {
        guard let db else { return nil }
        var stmt: OpaquePointer?
        var report: Report?
        if sqlite3_prepare_v2(db, "SELECT json FROM report_record WHERE session_id=?;", -1, &stmt, nil) == SQLITE_OK {
            sqlite3_bind_text(stmt, 1, sessionId.uuidString, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
            if sqlite3_step(stmt) == SQLITE_ROW, let json = textCol(stmt, 0), let data = json.data(using: .utf8) {
                report = try? JSONDecoder().decode(Report.self, from: data)
            }
        }
        sqlite3_finalize(stmt)
        return report
    }

    /// Delete a session and ALL its child rows (explicit — safe whether or not PRAGMA foreign_keys is on).
    public func deleteSession(_ id: UUID) throws {
        let sid = id.uuidString
        try transaction {
            for table in ["report_record", "transcript_segment_record", "filler_hit_record",
                          "rule_trigger_record", "word_replacement_record", "session_claim", "session_note"] {
                try run("DELETE FROM \(table) WHERE session_id=?;", bindings: [.text(sid)])
            }
            try run("DELETE FROM session_record WHERE id=?;", bindings: [.text(sid)])
        }
    }

    public func countTriggers(rule: RuleKind, sessionId: UUID) throws -> Int {
        guard let db else { return 0 }
        var stmt: OpaquePointer?
        var n = 0
        let sql = "SELECT COUNT(*) FROM rule_trigger_record WHERE session_id=? AND rule=?;"
        if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK {
            sqlite3_bind_text(stmt, 1, sessionId.uuidString, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
            sqlite3_bind_text(stmt, 2, rule.rawValue, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
            if sqlite3_step(stmt) == SQLITE_ROW { n = Int(sqlite3_column_int64(stmt, 0)) }
        }
        sqlite3_finalize(stmt)
        return n
    }

    // MARK: - Lexicon

    public func upsertEmotionWords(_ rows: [DLUTRow], source: String, version: String?, importedAt: Int64) throws {
        try transaction {
            try run("DELETE FROM emotion_word WHERE source=?;", bindings: [.text(source)])
            for r in rows {
                try run("INSERT OR REPLACE INTO emotion_word(word,source,category_code,polarity,intensity) VALUES(?,?,?,?,?);", bindings: [
                    .text(r.word), .text(source), .text(r.categoryCode), .int(Int64(r.polarity)), .int(Int64(r.intensity)),
                ])
            }
            try run("INSERT OR REPLACE INTO lexicon_meta(source,version,count,imported_at) VALUES(?,?,?,?);", bindings: [
                .text(source), (version.map { .text($0) } ?? .null), .int(Int64(rows.count)), .int(importedAt),
            ])
        }
    }

    // MARK: - column helpers

    private func textCol(_ stmt: OpaquePointer?, _ i: Int32) -> String? {
        guard sqlite3_column_type(stmt, i) != SQLITE_NULL, let c = sqlite3_column_text(stmt, i) else { return nil }
        return String(cString: c)
    }
    private func uuidCol(_ stmt: OpaquePointer?, _ i: Int32) -> UUID {
        textCol(stmt, i).flatMap { UUID(uuidString: $0) } ?? UUID()
    }
}
