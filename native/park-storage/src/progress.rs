//! One transaction per accepted chapter mutation, with separate page and playback
//! clocks for the native and web schemas. Read snapshots and deltas are consistent
//! with the same revision cursor.

mod checkpoint;
#[cfg(test)]
mod tests;

use checkpoint::{Checkpoint, Decision, Lane};
use serde::{Deserialize, Serialize};

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ChapterKey {
    pub source: String,
    pub work_id: String,
    pub chapter_id: String,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ChapterProgress {
    pub key: ChapterKey,
    pub page_index: i64,
    pub page_count: i64,
    pub page_updated_ms: Option<i64>,
    pub position_seconds: i64,
    pub duration_seconds: i64,
    pub position_updated_ms: Option<i64>,
    pub read: bool,
    pub date_read_ms: Option<i64>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct PageTurn {
    pub key: ChapterKey,
    pub history_chapter_id: Option<String>,
    pub chapter_title: Option<String>,
    pub page_index: i64,
    pub page_count: i64,
    pub updated_ms: i64,
}

#[derive(Debug, Clone, Serialize)]
pub struct ProgressSnapshot {
    pub revision: i64,
    pub chapters: Vec<ChapterProgress>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct MediaPosition {
    pub key: ChapterKey,
    pub chapter_title: String,
    pub seconds: i64,
    pub duration_seconds: Option<i64>,
    pub updated_ms: i64,
}

#[derive(Debug, Clone, Serialize)]
pub struct ProgressEvent {
    pub revision: i64,
    pub chapter: ChapterProgress,
}

#[derive(Debug, Clone)]
pub enum Changes {
    Events {
        revision: i64,
        items: Vec<ProgressEvent>,
    },
    SnapshotRequired {
        revision: i64,
    },
}

use rusqlite::{params, Connection, OptionalExtension, Transaction, TransactionBehavior};
use std::sync::{Mutex, MutexGuard};

#[derive(Debug, thiserror::Error)]
pub enum Error {
    #[error("database")]
    Database(#[from] rusqlite::Error),
    #[error("corrupt_database")]
    CorruptDatabase,
    #[error("io_failure")]
    IoFailure,
    #[error("invalid_progress")]
    InvalidProgress,
    #[error("missing_work")]
    MissingWork,
    #[error("conflict")]
    Conflict,
    #[error("cancelled")]
    Cancelled,
}
type Result<T> = std::result::Result<T, Error>;
fn check(cancelled: &impl Fn() -> bool) -> Result<()> {
    if cancelled() {
        Err(Error::Cancelled)
    } else {
        Ok(())
    }
}
/// 两个宿主原有关系模型在 SQL 边界映射到同一套进度冲突及事件规则。
pub(crate) struct Layout {
    pub chapters: &'static str,
    pub work_exists: &'static str,
    pub download_work: bool,
    pub set_page: &'static str,
    pub page_history: &'static str,
    pub set_position: &'static str,
    pub position_history: &'static str,
}
fn row_progress(row: &rusqlite::Row<'_>) -> rusqlite::Result<ChapterProgress> {
    Ok(ChapterProgress {
        key: ChapterKey {
            source: row.get(0)?,
            work_id: row.get(1)?,
            chapter_id: row.get(2)?,
        },
        page_index: row.get(3)?,
        page_count: row.get(4)?,
        page_updated_ms: row.get(5)?,
        position_seconds: row.get(6)?,
        duration_seconds: row.get(7)?,
        position_updated_ms: row.get(8)?,
        read: row.get(9)?,
        date_read_ms: row.get(10)?,
    })
}

pub const CHAPTERS: &str =
    "SELECT source,work_id,chapter_id,last_page,page_count,progress_updated_at,
    position,duration,position_updated_at,read,date_read FROM chapters";

const RETAIN_REVISIONS: i64 = 256;

impl Layout {
    fn lookup_sql(&self) -> String {
        format!(
            "{} WHERE source=?1 AND work_id=?2 AND chapter_id=?3",
            self.chapters
        )
    }
}

pub struct Ledger {
    connection: Mutex<Connection>,
    layout: &'static Layout,
    lookup_sql: String,
    snapshot_sql: String,
}

impl Ledger {
    pub fn new(db: Connection) -> Result<Self> {
        Self::with_layout(db, &LIBRARY)
    }

    pub(crate) fn with_layout(db: Connection, layout: &'static Layout) -> Result<Self> {
        db.execute_batch(
            "CREATE TABLE IF NOT EXISTS park_progress_events(
             revision INTEGER PRIMARY KEY, payload TEXT NOT NULL)",
        )?;
        Ok(Self {
            connection: Mutex::new(db),
            layout,
            lookup_sql: layout.lookup_sql(),
            snapshot_sql: format!("{} ORDER BY source,work_id,chapter_id", layout.chapters),
        })
    }

    pub fn lock(&self) -> Result<MutexGuard<'_, Connection>> {
        self.connection.lock().map_err(|_| Error::IoFailure)
    }

    pub fn set_reader_mode(&self, key: &ChapterKey, mode: Option<i32>) -> Result<()> {
        if !self.layout.download_work || mode.is_some_and(|m| !(0..=2).contains(&m)) {
            return Err(Error::InvalidProgress);
        }
        let mut db = self.lock()?;
        let tx = db.transaction_with_behavior(TransactionBehavior::Immediate)?;
        ensure_work(&tx, self.layout, key)?;
        tx.prepare_cached("UPDATE works SET reader_mode=? WHERE source=? AND id=?")?
            .execute(params![mode, key.source, key.work_id])?;
        Ok(tx.commit()?)
    }

    pub fn read(&self, key: ChapterKey) -> Result<Option<ChapterProgress>> {
        let db = self.lock()?;
        lookup(&db, &self.lookup_sql, &key)
    }

    pub fn snapshot(&self, cancelled: &impl Fn() -> bool) -> Result<ProgressSnapshot> {
        let mut db = self.lock()?;
        check(cancelled)?;
        let tx = db.transaction()?;
        let revision = revision(&tx)?;
        let mut statement = tx.prepare_cached(&self.snapshot_sql)?;
        let mut chapters = Vec::new();
        for chapter in statement.query_map([], row_progress)? {
            check(cancelled)?;
            chapters.push(chapter?);
        }
        check(cancelled)?;
        Ok(ProgressSnapshot { revision, chapters })
    }

    pub fn changes_since(&self, after: i64) -> Result<Changes> {
        let mut db = self.lock()?;
        let tx = db.transaction()?;
        let revision = revision(&tx)?;
        let reset = Changes::SnapshotRequired { revision };
        if after < 0 || after > revision {
            return Ok(reset);
        }

        // A missing prefix, a hole in the event log or a bulk-migration marker
        // cannot be reconstructed from deltas. Return no partial event list.
        let mut statement = tx.prepare_cached(
            "SELECT revision,payload FROM park_progress_events WHERE revision>? ORDER BY revision",
        )?;
        let mut rows = statement.query([after])?;
        let mut items = Vec::new();
        let mut cursor = after;
        while let Some(row) = rows.next()? {
            let next: i64 = row.get(0)?;
            let payload: String = row.get(1)?;
            if cursor.checked_add(1) != Some(next) || payload == "null" {
                return Ok(reset);
            }
            let chapter = serde_json::from_str(&payload).map_err(|_| Error::CorruptDatabase)?;
            items.push(ProgressEvent {
                revision: next,
                chapter,
            });
            cursor = next;
        }
        Ok(Changes::Events { revision, items })
    }

    pub fn turn_page(
        &self,
        turn: PageTurn,
        cancelled: &impl Fn() -> bool,
    ) -> Result<ChapterProgress> {
        self.turn_page_with_read_event(turn, cancelled)
            .map(|(chapter, _)| chapter)
    }

    pub fn turn_page_with_read_event(
        &self,
        turn: PageTurn,
        cancelled: &impl Fn() -> bool,
    ) -> Result<(ChapterProgress, bool)> {
        self.apply(Checkpoint::page(&turn)?, cancelled)
    }

    pub fn save_position(
        &self,
        position: MediaPosition,
        cancelled: &impl Fn() -> bool,
    ) -> Result<ChapterProgress> {
        self.save_position_with_origin(position, None, cancelled)
    }

    pub fn save_position_with_origin(
        &self,
        position: MediaPosition,
        origin: Option<&ChapterKey>,
        cancelled: &impl Fn() -> bool,
    ) -> Result<ChapterProgress> {
        self.apply(Checkpoint::media(&position, origin)?, cancelled)
            .map(|(chapter, _)| chapter)
    }

    fn apply(
        &self,
        write: Checkpoint<'_>,
        cancelled: &impl Fn() -> bool,
    ) -> Result<(ChapterProgress, bool)> {
        let mut db = self.lock()?;
        check(cancelled)?;
        let tx = db.transaction_with_behavior(TransactionBehavior::Immediate)?;
        // Obtaining a write lease can block behind another process.
        check(cancelled)?;
        let previous = lookup(&tx, &self.lookup_sql, write.key)?;
        let already_read = previous.as_ref().is_some_and(|row| row.read);
        if let Some(old) = previous {
            if write.decide(&old)? == Decision::Replay {
                return Ok((old, false));
            }
        }

        ensure_work(&tx, self.layout, write.authorization_key)?;
        store_checkpoint(&tx, self.layout, &write)?;
        let chapter = append_event(&tx, &self.lookup_sql, write.key)?;
        check(cancelled)?;
        tx.commit()?;
        Ok((chapter, write.finished() && !already_read))
    }
}

fn lookup(db: &Connection, sql: &str, key: &ChapterKey) -> Result<Option<ChapterProgress>> {
    Ok(db
        .prepare_cached(sql)?
        .query_row(
            params![key.source, key.work_id, key.chapter_id],
            row_progress,
        )
        .optional()?)
}

/// A completed download may supply metadata when no standalone work exists.
/// Only the matching source, item and completed, non-deleting parent qualify.
fn ensure_work(db: &Connection, layout: &Layout, key: &ChapterKey) -> Result<()> {
    let exists: bool = db
        .prepare_cached(layout.work_exists)?
        .query_row(params![key.source, key.work_id], |row| row.get(0))?;
    if exists {
        return Ok(());
    }
    if !layout.download_work {
        return Err(Error::MissingWork);
    }

    let uid = format!("{}:{}", key.source, key.work_id);
    let raw: Option<String> = db
        .prepare_cached("SELECT json FROM download_tasks WHERE source=? AND uid=?")?
        .query_row(params![key.source, uid], |row| row.get(0))
        .optional()?;
    let task = raw
        .and_then(|json| serde_json::from_str::<serde_json::Value>(&json).ok())
        .ok_or(Error::MissingWork)?;
    let item = &task["item"];
    let completed = task["completed"]
        .as_array()
        .is_some_and(|ids| ids.iter().any(|id| id == &key.chapter_id));
    let deleting = task["deletingChapters"]
        .as_array()
        .is_some_and(|ids| ids.is_empty() || ids.iter().any(|id| id == &key.chapter_id));
    if item["id"] != key.work_id || item["source"] != key.source || !completed || deleting {
        return Err(Error::MissingWork);
    }
    db.prepare_cached("INSERT INTO works(source,id,title,cover,json) VALUES(?,?,?,?,?)")?
        .execute(params![
            key.source,
            key.work_id,
            item["title"].as_str().unwrap_or(&key.work_id),
            item["cover"].as_str().unwrap_or(""),
            item.to_string()
        ])?;
    Ok(())
}

fn store_checkpoint(tx: &Transaction<'_>, layout: &Layout, update: &Checkpoint<'_>) -> Result<()> {
    let key = update.key;
    let statement = match update.lane {
        Lane::Page => layout.set_page,
        Lane::Media => layout.set_position,
    };
    tx.prepare_cached(statement)?.execute(params![
        key.source,
        key.work_id,
        key.chapter_id,
        update.title,
        update.value,
        update.total,
        update.at,
        update.finished()
    ])?;
    match update.lane {
        Lane::Page => tx.prepare_cached(layout.page_history)?.execute(params![
            key.source,
            key.work_id,
            update.at,
            update.history_id,
            update.title,
            update.value,
            update.total
        ])?,
        Lane::Media => tx
            .prepare_cached(layout.position_history)?
            .execute(params![
                key.source,
                key.work_id,
                update.at,
                update.history_id,
                update.title,
                update.value
            ])?,
    };
    Ok(())
}

fn revision(db: &Connection) -> Result<i64> {
    Ok(db
        .prepare_cached("SELECT COALESCE(MAX(revision),0) FROM park_progress_events")?
        .query_row([], |row| row.get(0))?)
}

/// Web history writes participate in an existing transaction.
pub(crate) fn record_chapter(
    tx: &Transaction<'_>,
    layout: &Layout,
    key: &ChapterKey,
) -> Result<ChapterProgress> {
    append_event(tx, &layout.lookup_sql(), key)
}

fn append_event(
    tx: &Transaction<'_>,
    lookup_sql: &str,
    key: &ChapterKey,
) -> Result<ChapterProgress> {
    // Emit the persisted result, including fields preserved by SQL on conflict.
    let chapter = lookup(tx, lookup_sql, key)?.ok_or(Error::CorruptDatabase)?;
    let payload = serde_json::to_string(&chapter).map_err(|_| Error::InvalidProgress)?;
    tx.prepare_cached("INSERT INTO park_progress_events(payload) VALUES(?)")?
        .execute([payload])?;
    let cutoff = tx.last_insert_rowid().saturating_sub(RETAIN_REVISIONS);
    tx.prepare_cached("DELETE FROM park_progress_events WHERE revision<=?")?
        .execute([cutoff])?;
    Ok(chapter)
}

const LIBRARY: Layout = Layout {
    download_work: true,
    chapters: CHAPTERS,
    work_exists: "SELECT EXISTS(SELECT 1 FROM works WHERE source=? AND id=?)",
    set_page: "
        INSERT INTO chapters(source,work_id,chapter_id,title,last_page,page_count,progress_updated_at,read,date_read)
        VALUES(?1,?2,?3,COALESCE(?4,''),?5,?6,?7,?8,CASE WHEN ?8 THEN ?7 END)
        ON CONFLICT(source,work_id,chapter_id) DO UPDATE SET
            last_page=excluded.last_page,
            page_count=excluded.page_count,
            progress_updated_at=excluded.progress_updated_at,
            read=chapters.read OR excluded.read,
            date_read=COALESCE(chapters.date_read,excluded.date_read)",
    page_history: "
        INSERT INTO history(source,work_id,time,chapter_id,chapter_title,page,page_count)
        VALUES(?1,?2,?3,?4,?5,?6,?7)
        ON CONFLICT(source,work_id) DO UPDATE SET
            time=excluded.time,chapter_id=excluded.chapter_id,chapter_title=excluded.chapter_title,
            page=excluded.page,page_count=excluded.page_count
        WHERE excluded.time>=history.time",
    set_position: "
        INSERT INTO chapters(source,work_id,chapter_id,title,position,duration,position_updated_at,read,date_read)
        VALUES(?1,?2,?3,?4,?5,?6,?7,?8,CASE WHEN ?8 THEN ?7 END)
        ON CONFLICT(source,work_id,chapter_id) DO UPDATE SET
            position=excluded.position,
            duration=CASE WHEN excluded.duration>0 THEN excluded.duration ELSE chapters.duration END,
            position_updated_at=excluded.position_updated_at,
            read=chapters.read OR excluded.read,
            date_read=COALESCE(chapters.date_read,excluded.date_read)",
    // A details-only visit reserves its sort time, but has no checkpoint yet.
    position_history: "
        INSERT INTO history(source,work_id,time,chapter_id,chapter_title,position)
        VALUES(?1,?2,?3,?4,?5,?6)
        ON CONFLICT(source,work_id) DO UPDATE SET
            time=MAX(history.time,excluded.time),
            chapter_id=excluded.chapter_id,chapter_title=excluded.chapter_title,
            position=excluded.position,page=0,page_count=0
        WHERE excluded.time>=history.time OR (
            history.chapter_id IS NULL AND history.chapter_title IS NULL AND
            history.page=0 AND history.page_count=0 AND history.position IS NULL
        )",
};
