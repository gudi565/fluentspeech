//! SQLite persistence layer — portable port of `AppDatabase.swift`.
//!
//! `SCHEMA` is a byte-faithful mirror of `AppDatabase.migrationSQL` (every
//! `CREATE TABLE` / `CREATE INDEX` from ARCHITECTURE.md §5). `PRAGMAS` mirrors
//! the four runtime PRAGMAs that `AppDatabase.init` applies to the raw handle
//! *before* migrating (kept distinct so `SCHEMA` stays identical to the Swift
//! `migrationSQL` literal).
//!
//! The record structs (`SessionSummary`, `FillerHitRecord`, `RuleTriggerRecord`,
//! `SessionClaimRow`, …) mirror the Swift domain shapes in `Models.swift`, with
//! `UUID` → `String` and `Int64` → `i64` as the portable lowering.
//!
//! `Database` mirrors `AppDatabase`'s public CRUD surface. Synchronous, returns
//! `Result<_, DbError>` — no `async` runtime needed. The concrete backend is
//! [`RusqliteDatabase`], backed by `rusqlite` (`bundled` SQLite, compiled via
//! `cc`/clang — no system SQLite or cmake required).
//!
//! Portability note: `rusqlite` (bundled SQLite is C) is compiled ONLY off-wasm
//! (`cfg(not(target_arch = "wasm32"))`), so the `SCHEMA` / `PRAGMAS` constants, the
//! record structs, and the [`Database`] trait below are all target-agnostic pure Rust;
//! only the [`RusqliteDatabase`] concrete impl is native-gated. The browser build
//! provides its own backend (IndexedDB / OPFS) against the same trait.

#[cfg(not(target_arch = "wasm32"))]
use rusqlite::{params, Connection};

// ──────────────────────────────────────────────────────────────────────────
// Schema (byte-faithful to AppDatabase.migrationSQL)
// ──────────────────────────────────────────────────────────────────────────

/// The full migration SQL — every `CREATE TABLE` / `CREATE INDEX`, identical to
/// `AppDatabase.migrationSQL` in `Persistence/AppDatabase.swift`. No PRAGMAs
/// (those live in [`PRAGMAS`]); no FTS (none in the Swift source).
// NOTE: keep this literal starting at `CREATE` and ending at `);` (no leading or
// trailing newline) to stay byte-faithful to the Swift multiline literal, whose
// closing `"""` dedents every line by 8 spaces and strips the final newline.
pub const SCHEMA: &str = "CREATE TABLE IF NOT EXISTS session_record (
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
);";

/// Runtime PRAGMAs applied by `AppDatabase.init` *before* [`SCHEMA`]. The
/// concrete impl must run these on every fresh connection (`foreign_keys=ON`
/// is required for the `ON DELETE CASCADE` foreign keys to fire).
pub const PRAGMAS: &[&str] = &[
    "PRAGMA journal_mode=WAL;",
    "PRAGMA synchronous=NORMAL;",
    "PRAGMA busy_timeout=5000;",
    "PRAGMA foreign_keys=ON;",
];

// ──────────────────────────────────────────────────────────────────────────
// Errors
// ──────────────────────────────────────────────────────────────────────────

/// Error surface mirroring `DLError` in `AppDatabase.swift`.
#[derive(Debug, Clone)]
pub enum DbError {
    /// `sqlite3_open` failed (`DLError.openFailure`).
    Open(String),
    /// `sqlite3_prepare_v2` failed (`DLError.prepareFailure`).
    Prepare(String),
    /// `sqlite3_step` / `sqlite3_exec` failed (`DLError.stepFailure`).
    Step(String),
    /// No concrete backend wired yet — `rusqlite` crate unreachable in this
    /// build environment (crates.io blocked). Returned by any default impl.
    NoBackend,
}

impl core::fmt::Display for DbError {
    fn fmt(&self, f: &mut core::fmt::Formatter<'_>) -> core::fmt::Result {
        match self {
            DbError::Open(s) => write!(f, "DB open failed: {s}"),
            DbError::Prepare(s) => write!(f, "DB prepare failed: {s}"),
            DbError::Step(s) => write!(f, "DB step failed: {s}"),
            DbError::NoBackend => write!(
                f,
                "DB backend unavailable (rusqlite not yet wired: crates.io blocked)"
            ),
        }
    }
}

impl std::error::Error for DbError {}

// ──────────────────────────────────────────────────────────────────────────
// Record structs (portable lowering of the Swift domain shapes)
// ──────────────────────────────────────────────────────────────────────────

/// `session_record` row — mirrors `SessionSummary` (`Models.swift`).
/// Swift `UUID` → `String`; Swift `Int64` → `i64`.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct SessionSummary {
    pub id: String,
    pub title: String,
    pub started_at: i64,
    pub ended_at: Option<i64>,
    pub engine_id: String,
    pub model_id: Option<String>,
}

/// `transcript_segment_record` row — mirrors `TranscriptSegment`.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct TranscriptSegmentRecord {
    pub id: String,
    pub session_id: String,
    /// Swift `TranscriptSegment.index` → column `seq`.
    pub seq: i64,
    pub text: String,
    pub edited_text: Option<String>,
    pub start_ms: i64,
    pub end_ms: i64,
    pub emotion_tags_json: Option<String>,
}

/// `filler_hit_record` row — mirrors `FillerHit`.
/// `kind` is the raw string code (`FillerKind.rawValue`: discourse|dui|english).
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct FillerHitRecord {
    pub id: String,
    pub session_id: String,
    pub segment_id: String,
    pub word: String,
    pub kind: String,
    pub ts_ms: i64,
}

/// `rule_trigger_record` row — mirrors `RuleTrigger`.
/// `rule` is `RuleKind.rawValue`; `severity` is `Severity.rawValue` (0..=2).
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct RuleTriggerRecord {
    pub id: String,
    pub session_id: String,
    pub segment_id: Option<String>,
    pub rule: String,
    pub severity: i64,
    pub message: String,
    pub evidence: String,
    pub ts_ms: i64,
}

/// `word_replacement_record` row — mirrors `WordReplacement`.
/// Stored column `suggestions` is comma-joined in SQLite (see Swift
/// `r.suggestions.joined(separator: ",")`); the rusqlite impl must join/split
/// on `,` at the boundary.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct WordReplacementRecord {
    pub id: String,
    pub session_id: String,
    pub original: String,
    pub suggestions: Vec<String>,
    pub segment_id: Option<String>,
    pub ts_ms: i64,
}

/// `session_claim` row — mirrors `SessionClaim`.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct SessionClaimRow {
    pub id: String,
    pub session_id: String,
    pub segment_id: String,
    pub summary: String,
    pub created_at: i64,
}

/// `emotion_word` row (without `source`, which `upsert_emotion_words` passes
/// separately) — mirrors the `DLUTRow` shape persisted by `AppDatabase`.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct EmotionWordRow {
    pub word: String,
    pub category_code: Option<String>,
    pub polarity: i64,
    pub intensity: i64,
}

// ──────────────────────────────────────────────────────────────────────────
// Database trait — mirrors AppDatabase's public API
// ──────────────────────────────────────────────────────────────────────────

/// Portable persistence contract — the method set of `AppDatabase` (`createSession`,
/// `endSession`, `flushSegment`, `loadSegments`, `loadFillerHits`, `countTriggers`,
/// `upsertEmotionWords`, `sessionsNeedingResume`, `recentSessions`).
///
/// Synchronous and `&mut self` (the Swift original is a serialized `actor`; a
/// single `&mut` borrow is the Rust equivalent of one serialized access).
pub trait Database {
    /// INSERT a new `session_record` (Swift `createSession`).
    fn create_session(&mut self, s: &SessionSummary) -> Result<(), DbError>;

    /// UPDATE `session_record` with `ended_at` and (if given) `model_id`
    /// (Swift `endSession`; uses `COALESCE(?,model_id)` to preserve old model).
    fn end_session(
        &mut self,
        id: &str,
        ended_at: i64,
        model_id: Option<&str>,
    ) -> Result<(), DbError>;

    /// Persist a finalized segment plus its children — filler hits, rule
    /// triggers, word replacements, and an optional claim — inside a single
    /// transaction (crash-safe; Swift `flushSegment`). Mirrors the exact insert
    /// order of `AppDatabase.flushSegment`.
    fn flush_segment(
        &mut self,
        segment: &TranscriptSegmentRecord,
        filler_hits: &[FillerHitRecord],
        triggers: &[RuleTriggerRecord],
        replacements: &[WordReplacementRecord],
        claim: Option<&SessionClaimRow>,
    ) -> Result<(), DbError>;

    /// SELECT segments for a session, ordered by `seq ASC` (Swift `loadSegments`).
    /// `emotion_tags_json` is not loaded by the Swift original (returns `nil`).
    fn load_segments(&mut self, session_id: &str) -> Result<Vec<TranscriptSegmentRecord>, DbError>;

    /// SELECT filler hits for a session (Swift `loadFillerHits`).
    fn load_filler_hits(&mut self, session_id: &str) -> Result<Vec<FillerHitRecord>, DbError>;

    /// SELECT COUNT(*) of triggers for `(session_id, rule)` (Swift `countTriggers`).
    fn count_triggers(&mut self, rule: &str, session_id: &str) -> Result<i64, DbError>;

    /// Replace all `emotion_word` rows for `source` and refresh `lexicon_meta`
    /// (Swift `upsertEmotionWords`, runs in a transaction).
    fn upsert_emotion_words(
        &mut self,
        rows: &[EmotionWordRow],
        source: &str,
        version: Option<&str>,
        imported_at: i64,
    ) -> Result<(), DbError>;

    /// SELECT ids of sessions with `ended_at IS NULL`, newest first
    /// (Swift `sessionsNeedingResume` — drives Resume/Save/Discard on launch).
    fn sessions_needing_resume(&mut self) -> Result<Vec<String>, DbError>;

    /// SELECT recent sessions, `started_at DESC`, `LIMIT ?` (Swift `recentSessions`).
    fn recent_sessions(&mut self, limit: i64) -> Result<Vec<SessionSummary>, DbError>;
}

// ──────────────────────────────────────────────────────────────────────────
// Concrete rusqlite impl — mirrors AppDatabase's SQLite calls. Native-only:
// `rusqlite` is absent on wasm32, so this whole section is cfg-gated; the
// `Database` trait above is the portable contract the browser backend implements.
// ──────────────────────────────────────────────────────────────────────────

/// `rusqlite`-backed [`Database`]. Owns one [`Connection`]; every public method mutates it through
/// `&mut self` (the Rust analogue of AppDatabase's serialized `actor`).
///
/// Construct via [`RusqliteDatabase::open_in_memory`] (tests / ephemeral) or
/// [`RusqliteDatabase::open`] (a file path). Both apply [`PRAGMAS`] then run [`SCHEMA`] on the raw
/// handle, exactly as `AppDatabase.init` does on iOS/macOS.
#[cfg(not(target_arch = "wasm32"))]
pub struct RusqliteDatabase {
    conn: Connection,
}

#[cfg(not(target_arch = "wasm32"))]
impl RusqliteDatabase {
    /// Open an in-memory database (SQLite `:memory:`), apply PRAGMAs + schema. Used in tests and
    /// for ephemeral/throwaway sessions.
    pub fn open_in_memory() -> Result<Self, DbError> {
        let conn = Connection::open_in_memory().map_err(|e| DbError::Open(e.to_string()))?;
        Self::init(&conn)?;
        Ok(Self { conn })
    }

    /// Open (or create) a file-backed database at `path`, apply PRAGMAs + schema.
    pub fn open(path: &str) -> Result<Self, DbError> {
        let conn = Connection::open(path).map_err(|e| DbError::Open(e.to_string()))?;
        Self::init(&conn)?;
        Ok(Self { conn })
    }

    fn init(conn: &Connection) -> Result<(), DbError> {
        for pragma in PRAGMAS {
            conn.execute_batch(pragma)
                .map_err(|e| DbError::Step(e.to_string()))?;
        }
        conn.execute_batch(SCHEMA)
            .map_err(|e| DbError::Step(e.to_string()))?;
        Ok(())
    }
}

#[cfg(not(target_arch = "wasm32"))]
impl Database for RusqliteDatabase {
    fn create_session(&mut self, s: &SessionSummary) -> Result<(), DbError> {
        self.conn
            .execute(
                "INSERT INTO session_record(id,title,started_at,ended_at,engine_id,model_id) \
                 VALUES(?,?,?,?,?,?);",
                params![
                    s.id,
                    s.title,
                    s.started_at,
                    s.ended_at,
                    s.engine_id,
                    s.model_id
                ],
            )
            .map_err(|e| DbError::Step(e.to_string()))?;
        Ok(())
    }

    fn end_session(
        &mut self,
        id: &str,
        ended_at: i64,
        model_id: Option<&str>,
    ) -> Result<(), DbError> {
        self.conn
            .execute(
                "UPDATE session_record SET ended_at=?, model_id=COALESCE(?,model_id) WHERE id=?;",
                params![ended_at, model_id, id],
            )
            .map_err(|e| DbError::Step(e.to_string()))?;
        Ok(())
    }

    fn flush_segment(
        &mut self,
        segment: &TranscriptSegmentRecord,
        filler_hits: &[FillerHitRecord],
        triggers: &[RuleTriggerRecord],
        replacements: &[WordReplacementRecord],
        claim: Option<&SessionClaimRow>,
    ) -> Result<(), DbError> {
        // Crash-safe: every insert inside one transaction (Swift parity).
        let tx = self
            .conn
            .transaction()
            .map_err(|e| DbError::Step(e.to_string()))?;
        tx.execute(
            "INSERT INTO transcript_segment_record \
             (id,session_id,seq,text,edited_text,start_ms,end_ms,emotion_tags_json) \
             VALUES(?,?,?,?,?,?,?,?);",
            params![
                segment.id,
                segment.session_id,
                segment.seq,
                segment.text,
                segment.edited_text,
                segment.start_ms,
                segment.end_ms,
                segment.emotion_tags_json,
            ],
        )
        .map_err(|e| DbError::Step(e.to_string()))?;
        for h in filler_hits {
            tx.execute(
                "INSERT INTO filler_hit_record(id,session_id,segment_id,word,kind,ts_ms) \
                 VALUES(?,?,?,?,?,?);",
                params![h.id, h.session_id, h.segment_id, h.word, h.kind, h.ts_ms],
            )
            .map_err(|e| DbError::Step(e.to_string()))?;
        }
        for t in triggers {
            tx.execute(
                "INSERT INTO rule_trigger_record \
                 (id,session_id,segment_id,rule,severity,message,evidence,ts_ms) \
                 VALUES(?,?,?,?,?,?,?,?);",
                params![
                    t.id,
                    t.session_id,
                    t.segment_id,
                    t.rule,
                    t.severity,
                    t.message,
                    t.evidence,
                    t.ts_ms,
                ],
            )
            .map_err(|e| DbError::Step(e.to_string()))?;
        }
        for r in replacements {
            // Swift stores suggestions comma-joined; mirror that here.
            let sugg = r.suggestions.join(",");
            tx.execute(
                "INSERT INTO word_replacement_record \
                 (id,session_id,original,suggestions,segment_id,ts_ms) VALUES(?,?,?,?,?,?);",
                params![r.id, r.session_id, r.original, sugg, r.segment_id, r.ts_ms],
            )
            .map_err(|e| DbError::Step(e.to_string()))?;
        }
        if let Some(c) = claim {
            tx.execute(
                "INSERT INTO session_claim(id,session_id,segment_id,summary,created_at) \
                 VALUES(?,?,?,?,?);",
                params![c.id, c.session_id, c.segment_id, c.summary, c.created_at],
            )
            .map_err(|e| DbError::Step(e.to_string()))?;
        }
        tx.commit().map_err(|e| DbError::Step(e.to_string()))?;
        Ok(())
    }

    fn load_segments(&mut self, session_id: &str) -> Result<Vec<TranscriptSegmentRecord>, DbError> {
        let mut stmt = self
            .conn
            .prepare(
                "SELECT id,seq,text,edited_text,start_ms,end_ms FROM transcript_segment_record \
                 WHERE session_id=? ORDER BY seq ASC;",
            )
            .map_err(|e| DbError::Prepare(e.to_string()))?;
        let rows = stmt
            .query_map(params![session_id], |row| {
                Ok(TranscriptSegmentRecord {
                    id: row.get::<_, Option<String>>(0)?.unwrap_or_default(),
                    session_id: session_id.to_string(),
                    seq: row.get::<_, i64>(1)?,
                    text: row.get::<_, Option<String>>(2)?.unwrap_or_default(),
                    edited_text: row.get(3)?,
                    start_ms: row.get(4)?,
                    end_ms: row.get(5)?,
                    emotion_tags_json: None, // Swift parity: load does not surface this column.
                })
            })
            .map_err(|e| DbError::Prepare(e.to_string()))?;
        rows.collect::<Result<Vec<_>, _>>()
            .map_err(|e| DbError::Step(e.to_string()))
    }

    fn load_filler_hits(&mut self, session_id: &str) -> Result<Vec<FillerHitRecord>, DbError> {
        let mut stmt = self
            .conn
            .prepare(
                "SELECT id,segment_id,word,kind,ts_ms FROM filler_hit_record WHERE session_id=?;",
            )
            .map_err(|e| DbError::Prepare(e.to_string()))?;
        let rows = stmt
            .query_map(params![session_id], |row| {
                Ok(FillerHitRecord {
                    id: row.get::<_, Option<String>>(0)?.unwrap_or_default(),
                    session_id: session_id.to_string(),
                    segment_id: row.get::<_, Option<String>>(1)?.unwrap_or_default(),
                    word: row.get::<_, Option<String>>(2)?.unwrap_or_default(),
                    kind: row
                        .get::<_, Option<String>>(3)?
                        .unwrap_or_else(|| "discourse".into()),
                    ts_ms: row.get(4)?,
                })
            })
            .map_err(|e| DbError::Prepare(e.to_string()))?;
        rows.collect::<Result<Vec<_>, _>>()
            .map_err(|e| DbError::Step(e.to_string()))
    }

    fn count_triggers(&mut self, rule: &str, session_id: &str) -> Result<i64, DbError> {
        self.conn
            .query_row(
                "SELECT COUNT(*) FROM rule_trigger_record WHERE session_id=? AND rule=?;",
                params![session_id, rule],
                |row| row.get::<_, i64>(0),
            )
            .map_err(|e| DbError::Step(e.to_string()))
    }

    fn upsert_emotion_words(
        &mut self,
        rows: &[EmotionWordRow],
        source: &str,
        version: Option<&str>,
        imported_at: i64,
    ) -> Result<(), DbError> {
        let tx = self
            .conn
            .transaction()
            .map_err(|e| DbError::Step(e.to_string()))?;
        tx.execute("DELETE FROM emotion_word WHERE source=?;", params![source])
            .map_err(|e| DbError::Step(e.to_string()))?;
        for r in rows {
            tx.execute(
                "INSERT OR REPLACE INTO emotion_word(word,source,category_code,polarity,intensity) \
                 VALUES(?,?,?,?,?);",
                params![r.word, source, r.category_code, r.polarity, r.intensity],
            )
            .map_err(|e| DbError::Step(e.to_string()))?;
        }
        tx.execute(
            "INSERT OR REPLACE INTO lexicon_meta(source,version,count,imported_at) VALUES(?,?,?,?);",
            params![source, version, rows.len() as i64, imported_at],
        )
        .map_err(|e| DbError::Step(e.to_string()))?;
        tx.commit().map_err(|e| DbError::Step(e.to_string()))?;
        Ok(())
    }

    fn sessions_needing_resume(&mut self) -> Result<Vec<String>, DbError> {
        let mut stmt = self
            .conn
            .prepare(
                "SELECT id FROM session_record WHERE ended_at IS NULL ORDER BY started_at DESC;",
            )
            .map_err(|e| DbError::Prepare(e.to_string()))?;
        let ids = stmt
            .query_map([], |row| row.get::<_, String>(0))
            .map_err(|e| DbError::Prepare(e.to_string()))?;
        ids.collect::<Result<Vec<_>, _>>()
            .map_err(|e| DbError::Step(e.to_string()))
    }

    fn recent_sessions(&mut self, limit: i64) -> Result<Vec<SessionSummary>, DbError> {
        let mut stmt = self
            .conn
            .prepare(
                "SELECT id,title,started_at,ended_at,engine_id,model_id \
                 FROM session_record ORDER BY started_at DESC LIMIT ?;",
            )
            .map_err(|e| DbError::Prepare(e.to_string()))?;
        let rows = stmt
            .query_map(params![limit], |row| {
                Ok(SessionSummary {
                    id: row.get::<_, Option<String>>(0)?.unwrap_or_default(),
                    title: row.get::<_, Option<String>>(1)?.unwrap_or_default(),
                    started_at: row.get(2)?,
                    ended_at: row.get(3)?,
                    engine_id: row.get::<_, Option<String>>(4)?.unwrap_or_default(),
                    model_id: row.get(5)?,
                })
            })
            .map_err(|e| DbError::Prepare(e.to_string()))?;
        rows.collect::<Result<Vec<_>, _>>()
            .map_err(|e| DbError::Step(e.to_string()))
    }
}

// ──────────────────────────────────────────────────────────────────────────
// Tests
// ──────────────────────────────────────────────────────────────────────────

// The suite drives the concrete `RusqliteDatabase`, so it is native-only like that impl.
#[cfg(all(test, not(target_arch = "wasm32")))]
mod tests {
    use super::*;

    /// Every table name from `AppDatabase.migrationSQL` must appear verbatim in
    /// `SCHEMA`. This is the surface-level parity check against the Swift source.
    #[test]
    fn schema_contains_every_table() {
        for table in [
            "session_record",
            "transcript_segment_record",
            "filler_hit_record",
            "rule_trigger_record",
            "word_replacement_record",
            "session_claim",
            "session_note",
            "lexicon_meta",
            "emotion_word",
            "report_record",
        ] {
            assert!(
                SCHEMA.contains(&format!("CREATE TABLE IF NOT EXISTS {table} (")),
                "SCHEMA missing CREATE TABLE for `{table}`"
            );
        }
    }

    /// `transcript_segment_record` / `filler_hit_record` / `rule_trigger_record` /
    /// `word_replacement_record` / `session_claim` all declare a cascade FK on
    /// `session_id`. The rusqlite impl relies on `PRAGMA foreign_keys=ON` firing
    /// these.
    #[test]
    fn schema_declares_foreign_keys() {
        assert!(
            SCHEMA.contains("FOREIGN KEY"),
            "SCHEMA must declare FOREIGN KEY clauses (Swift parity)"
        );
        // Five child tables each carry the cascade FK.
        let fk_count = SCHEMA.matches("FOREIGN KEY").count();
        assert_eq!(
            fk_count, 5,
            "expected 5 FOREIGN KEY clauses (seg, filler, trigger, replacement, claim), got {fk_count}"
        );
        assert!(
            SCHEMA.contains("REFERENCES session_record(id) ON DELETE CASCADE"),
            "cascade FK on session_record(id) must be present"
        );
    }

    /// The four `CREATE INDEX` statements present in the Swift source — these
    /// back the per-session child-table lookups and the emotion-word join.
    #[test]
    fn schema_creates_key_indexes() {
        for idx in [
            "idx_seg_session",
            "idx_fh_session",
            "idx_rt_session",
            "idx_ew_word",
        ] {
            assert!(
                SCHEMA.contains(&format!("CREATE INDEX IF NOT EXISTS {idx}")),
                "SCHEMA missing CREATE INDEX for `{idx}`"
            );
        }
        let index_count = SCHEMA.matches("CREATE INDEX").count();
        assert_eq!(index_count, 4, "expected 4 indexes, got {index_count}");
    }

    /// `SCHEMA` stays byte-faithful: starts with `CREATE`, ends at the final
    /// `);` of `report_record`, no leading/trailing newline (matches the Swift
    /// multiline literal whose closing `"""` dedents and strips the last `\n`).
    #[test]
    fn schema_has_no_superfluous_padding() {
        assert!(SCHEMA.starts_with("CREATE TABLE IF NOT EXISTS session_record"));
        assert!(
            SCHEMA.ends_with("    generated_at INTEGER\n);"),
            "SCHEMA tail = {:#?}",
            &SCHEMA[SCHEMA.len().saturating_sub(40)..]
        );
        assert!(!SCHEMA.starts_with('\n'));
        assert!(!SCHEMA.ends_with('\n'));
    }

    /// `emotion_word` carries the only composite primary key in the schema —
    /// guards against accidental simplification.
    #[test]
    fn schema_uses_composite_pk_for_emotion_word() {
        assert!(SCHEMA.contains("PRIMARY KEY (word, source)"));
    }

    /// Smoke: build the two record structs the task names explicitly and read
    /// every field back. Verifies field names/types compile and are accessible.
    #[test]
    fn session_summary_construct_and_read() {
        let s = SessionSummary {
            id: "11111111-1111-1111-1111-111111111111".into(),
            title: "晨会演练".into(),
            started_at: 1_700_000_000_000,
            ended_at: None,
            engine_id: "whisper-cpp".into(),
            model_id: Some("large-v3".into()),
        };
        assert_eq!(s.id, "11111111-1111-1111-1111-111111111111");
        assert_eq!(s.title, "晨会演练");
        assert_eq!(s.started_at, 1_700_000_000_000);
        assert!(s.ended_at.is_none());
        assert_eq!(s.engine_id, "whisper-cpp");
        assert_eq!(s.model_id.as_deref(), Some("large-v3"));
    }

    /// Smoke: the remaining required record structs (`FillerHitRecord`,
    /// `RuleTriggerRecord`, `SessionClaimRow`) construct cleanly and round-trip
    /// their fields.
    #[test]
    fn child_records_construct_and_read() {
        let fh = FillerHitRecord {
            id: "f".into(),
            session_id: "s".into(),
            segment_id: "seg".into(),
            word: "那个".into(),
            kind: "discourse".into(),
            ts_ms: 1234,
        };
        assert_eq!(fh.word, "那个");
        assert_eq!(fh.kind, "discourse");
        assert_eq!(fh.ts_ms, 1234);

        let rt = RuleTriggerRecord {
            id: "t".into(),
            session_id: "s".into(),
            segment_id: None,
            rule: "fillerBurst".into(),
            severity: 1,
            message: "填充词爆发".into(),
            evidence: "连续 5 个填充词".into(),
            ts_ms: 5678,
        };
        assert_eq!(rt.rule, "fillerBurst");
        assert_eq!(rt.severity, 1);
        assert!(rt.segment_id.is_none());

        let claim = SessionClaimRow {
            id: "c".into(),
            session_id: "s".into(),
            segment_id: "seg".into(),
            summary: "我认为方案 A 更优".into(),
            created_at: 9_999,
        };
        assert_eq!(claim.summary, "我认为方案 A 更优");
        assert_eq!(claim.created_at, 9_999);
    }

    /// `DbError` implements the standard error traits so callers can `?`-propagate
    /// it from any `Box<dyn std::error::Error>` boundary.
    #[test]
    fn db_error_is_std_error() {
        let e = DbError::NoBackend;
        fn takes_err(e: &dyn std::error::Error) -> String {
            e.to_string()
        }
        let msg = takes_err(&e);
        assert!(msg.contains("rusqlite"), "got: {msg}");
        assert!(msg.contains("crates.io"), "got: {msg}");

        let open = DbError::Open("disk full".into());
        assert!(open.to_string().contains("DB open failed"));
    }

    /// `PRAGMAS` must include `foreign_keys=ON` (required for the cascade FKs to
    /// fire) and the WAL/normal/busy_timeout trio from `AppDatabase.init`.
    #[test]
    fn pragmas_match_appdatabase_init() {
        assert_eq!(PRAGMAS.len(), 4);
        assert!(PRAGMAS.contains(&"PRAGMA journal_mode=WAL;"));
        assert!(PRAGMAS.contains(&"PRAGMA synchronous=NORMAL;"));
        assert!(PRAGMAS.contains(&"PRAGMA busy_timeout=5000;"));
        assert!(PRAGMAS.contains(&"PRAGMA foreign_keys=ON;"));
    }

    // ───────────────────────────── integration (real SQLite) ─────────────────────────────

    /// `RusqliteDatabase::open_in_memory` applies PRAGMAs + `SCHEMA` on the raw handle (this is the
    /// byte-faithful migration-SQL test — running `execute_batch(SCHEMA)` on a live in-memory DB
    /// proves every `CREATE TABLE`/`CREATE INDEX` is valid SQLite that matches the Swift source).
    #[test]
    fn open_in_memory_applies_schema_and_pragmas() {
        // If SCHEMA or any PRAGMA were invalid SQLite, init would return an Err here.
        let db = RusqliteDatabase::open_in_memory().expect("in-memory DB + SCHEMA must init");
        // `foreign_keys=ON` took effect (cascade FKs fire — verified by the round-trip test below).
        let fk: i64 = db
            .conn
            .query_row("PRAGMA foreign_keys;", [], |r| r.get(0))
            .unwrap();
        assert_eq!(fk, 1, "PRAGMA foreign_keys must be ON after init");
    }

    /// Round-trip: create a session, flush one segment (with filler hits, triggers, replacements,
    /// and a claim, all in one transaction), then read it back via `load_segments`,
    /// `load_filler_hits`, and `count_triggers`. Mirrors the AppDatabase `flushSegment` and
    /// `loadSegments` round-trip in the Swift tests.
    #[test]
    fn create_flush_and_load_round_trip() {
        let mut db = RusqliteDatabase::open_in_memory().unwrap();

        let session = SessionSummary {
            id: "sess-1".into(),
            title: "演练".into(),
            started_at: 1_000,
            ended_at: None,
            engine_id: "whisper".into(),
            model_id: None,
        };
        db.create_session(&session).unwrap();

        let segment = TranscriptSegmentRecord {
            id: "seg-1".into(),
            session_id: "sess-1".into(),
            seq: 0,
            text: "然后这个".into(),
            edited_text: None,
            start_ms: 0,
            end_ms: 1500,
            emotion_tags_json: None,
        };
        let filler = FillerHitRecord {
            id: "fh-1".into(),
            session_id: "sess-1".into(),
            segment_id: "seg-1".into(),
            word: "然后".into(),
            kind: "discourse".into(),
            ts_ms: 1500,
        };
        let trigger = RuleTriggerRecord {
            id: "rt-1".into(),
            session_id: "sess-1".into(),
            segment_id: Some("seg-1".into()),
            rule: "fillerBurst".into(),
            severity: 2,
            message: "偏高".into(),
            evidence: "然后 约16/分钟".into(),
            ts_ms: 1500,
        };
        let replacement = WordReplacementRecord {
            id: "wr-1".into(),
            session_id: "sess-1".into(),
            original: "厉害".into(),
            suggestions: vec!["强大".into(), "高效".into()],
            segment_id: Some("seg-1".into()),
            ts_ms: 1500,
        };
        let claim = SessionClaimRow {
            id: "claim-1".into(),
            session_id: "sess-1".into(),
            segment_id: "seg-1".into(),
            summary: "方案 A".into(),
            created_at: 1500,
        };

        db.flush_segment(
            &segment,
            &[filler],
            &[trigger],
            &[replacement],
            Some(&claim),
        )
        .unwrap();

        // load_segments: one segment, ordered by seq, emotion_tags_json nil (Swift parity).
        let segs = db.load_segments("sess-1").unwrap();
        assert_eq!(segs.len(), 1);
        assert_eq!(segs[0].id, "seg-1");
        assert_eq!(segs[0].seq, 0);
        assert_eq!(segs[0].text, "然后这个");
        assert_eq!(segs[0].start_ms, 0);
        assert_eq!(segs[0].end_ms, 1500);
        assert!(segs[0].emotion_tags_json.is_none());

        // load_filler_hits: the one filler hit round-trips with its kind.
        let fhs = db.load_filler_hits("sess-1").unwrap();
        assert_eq!(fhs.len(), 1);
        assert_eq!(fhs[0].word, "然后");
        assert_eq!(fhs[0].kind, "discourse");

        // count_triggers: one fillerBurst trigger for this session.
        assert_eq!(db.count_triggers("fillerBurst", "sess-1").unwrap(), 1);
        assert_eq!(db.count_triggers("repetition", "sess-1").unwrap(), 0);

        // end_session sets ended_at (and the open session shows in sessions_needing_resume BEFORE
        // ending, not after).
        let open_before = db.sessions_needing_resume().unwrap();
        assert!(open_before.contains(&"sess-1".to_string()));
        db.end_session("sess-1", 9_000, Some("large-v3")).unwrap();
        let open_after = db.sessions_needing_resume().unwrap();
        assert!(!open_after.contains(&"sess-1".to_string()));

        // recent_sessions returns the ended session.
        let recent = db.recent_sessions(10).unwrap();
        assert_eq!(recent.len(), 1);
        assert_eq!(recent[0].id, "sess-1");
        assert_eq!(recent[0].ended_at, Some(9_000));
        assert_eq!(recent[0].model_id.as_deref(), Some("large-v3"));
    }

    /// `upsert_emotion_words` replaces all rows for `source` and refreshes `lexicon_meta`, inside
    /// one transaction. A second upsert on the same source replaces (not appends).
    #[test]
    fn upsert_emotion_words_replaces_per_source() {
        let mut db = RusqliteDatabase::open_in_memory().unwrap();

        let rows1 = [
            EmotionWordRow {
                word: "开心".into(),
                category_code: Some("joy".into()),
                polarity: 1,
                intensity: 3,
            },
            EmotionWordRow {
                word: "生气".into(),
                category_code: Some("anger".into()),
                polarity: -1,
                intensity: 4,
            },
        ];
        db.upsert_emotion_words(&rows1, "dlut", Some("v1"), 1_000)
            .unwrap();

        let count: i64 = db
            .conn
            .query_row(
                "SELECT COUNT(*) FROM emotion_word WHERE source=?;",
                params!["dlut"],
                |r| r.get(0),
            )
            .unwrap();
        assert_eq!(count, 2);

        // lexicon_meta refreshed with version/count/imported_at.
        let (ver, cnt, imp): (Option<String>, i64, i64) = db
            .conn
            .query_row(
                "SELECT version,count,imported_at FROM lexicon_meta WHERE source=?;",
                params!["dlut"],
                |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)),
            )
            .unwrap();
        assert_eq!(ver.as_deref(), Some("v1"));
        assert_eq!(cnt, 2);
        assert_eq!(imp, 1_000);

        // Re-upsert with a single row → the two old rows for "dlut" are replaced (count drops to 1).
        let rows2 = [EmotionWordRow {
            word: "平静".into(),
            category_code: None,
            polarity: 0,
            intensity: 1,
        }];
        db.upsert_emotion_words(&rows2, "dlut", None, 2_000)
            .unwrap();
        let count2: i64 = db
            .conn
            .query_row(
                "SELECT COUNT(*) FROM emotion_word WHERE source=?;",
                params!["dlut"],
                |r| r.get(0),
            )
            .unwrap();
        assert_eq!(count2, 1, "second upsert must replace, not append");
        let still: i64 = db
            .conn
            .query_row(
                "SELECT COUNT(*) FROM emotion_word WHERE word=?;",
                params!["开心"],
                |r| r.get(0),
            )
            .unwrap();
        assert_eq!(still, 0, "old row 开心 must be gone after replace");
    }
}
