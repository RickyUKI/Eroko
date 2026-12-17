use super::{Error, Result};
use rusqlite::{params, OptionalExtension, Statement, Transaction};
use serde_json::{json, Value};

pub(super) fn rows<'a>(value: &'a Value, field: &str) -> Result<&'a [Value]> {
    if !value.is_object() {
        return Err(Error::Invalid);
    }
    match value.get(field) {
        None => Ok(&[]),
        Some(Value::Array(a)) => Ok(a),
        _ => Err(Error::Invalid),
    }
}
pub(super) fn required<'a>(row: &'a Value, name: &str) -> Result<&'a str> {
    row[name]
        .as_str()
        .filter(|s| !s.is_empty())
        .ok_or(Error::Invalid)
}
fn text<'a>(row: &'a Value, name: &str) -> Result<Option<&'a str>> {
    match &row[name] {
        Value::Null => Ok(None),
        Value::String(s) => Ok(Some(s)),
        _ => Err(Error::Invalid),
    }
}
fn int(row: &Value, name: &str) -> Result<Option<i64>> {
    let v = &row[name];
    if v.is_null() {
        return Ok(None);
    }
    v.as_i64()
        .filter(|i| (0..=8640000000000000).contains(i))
        .map(Some)
        .ok_or(Error::Invalid)
}
fn flag(row: &Value, name: &str) -> Result<bool> {
    if row[name].is_null() {
        return Ok(false);
    }
    row[name].as_bool().ok_or(Error::Invalid)
}

#[derive(Clone, Copy, Debug)]
struct Clocks {
    page: Option<i64>,
    playback: Option<i64>,
}

#[derive(Debug, PartialEq)]
struct Changes {
    page: bool,
    playback: bool,
    read: bool,
}

impl Clocks {
    fn changes(self, local: Self) -> Changes {
        // A more recent page cannot displace a newer playback completion.
        // Equal timestamps favor the device, including its unread marker.
        Changes {
            page: self.page > local.page,
            playback: self.playback > local.playback,
            read: self.page.max(self.playback) > local.page.max(local.playback),
        }
    }
}

struct Chapter<'a> {
    key: [&'a str; 3],
    title: &'a str,
    sort: i64,
    page: i64,
    count: i64,
    position: i64,
    duration: i64,
    read: bool,
    date: Option<i64>,
    clock: Clocks,
}

impl<'a> Chapter<'a> {
    fn parse(row: &'a Value) -> Result<Self> {
        Ok(Self {
            key: [
                required(row, "source")?,
                required(row, "workId")?,
                required(row, "chapterId")?,
            ],
            title: text(row, "title")?.unwrap_or(""),
            sort: int(row, "sort")?.unwrap_or(0),
            page: int(row, "lastPage")?.unwrap_or(0),
            count: int(row, "pageCount")?.unwrap_or(0),
            position: int(row, "position")?.unwrap_or(0),
            duration: int(row, "duration")?.unwrap_or(0),
            read: flag(row, "read")?,
            date: int(row, "dateRead")?,
            clock: Clocks {
                page: int(row, "progressUpdatedAt")?,
                playback: int(row, "positionUpdatedAt")?,
            },
        })
    }
}

/// Keep prepared statements alive across the entire chapter section. An archive
/// can contain many progress rows for each work.
struct ChapterWriter<'db> {
    clocks: Statement<'db>,
    insert: Statement<'db>,
    update: Statement<'db>,
}

impl<'db> ChapterWriter<'db> {
    fn new(tx: &'db Transaction<'_>) -> Result<Self> {
        Ok(Self {
            clocks: tx.prepare(
                "SELECT progress_updated_at,position_updated_at FROM chapters
                WHERE source=? AND work_id=? AND chapter_id=?",
            )?,
            insert: tx.prepare(
                "INSERT INTO chapters(source,work_id,chapter_id,title,sort,read,last_page,
                page_count,progress_updated_at,date_read,position,duration,position_updated_at)
                VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?)",
            )?,
            update: tx.prepare(
                "UPDATE chapters SET
                last_page=iif(?4,?5,last_page),page_count=iif(?4,?6,page_count),
                progress_updated_at=iif(?4,?7,progress_updated_at),
                position=iif(?8,?9,position),duration=iif(?8 AND ?10>0,?10,duration),
                position_updated_at=iif(?8,?11,position_updated_at),
                read=iif(?12,?13,read),date_read=iif(?12,?14,date_read)
                WHERE source=?1 AND work_id=?2 AND chapter_id=?3",
            )?,
        })
    }

    fn merge(&mut self, chapter: Chapter<'_>) -> Result<bool> {
        let [source, work, id] = chapter.key;
        let local = self
            .clocks
            .query_row(chapter.key, |r| {
                Ok(Clocks {
                    page: r.get(0)?,
                    playback: r.get(1)?,
                })
            })
            .optional()?;
        if let Some(local) = local {
            let take = chapter.clock.changes(local);
            if !take.page && !take.playback {
                return Ok(false);
            }
            let date = if chapter.read { chapter.date } else { None };
            self.update.execute(params![
                source,
                work,
                id,
                take.page,
                chapter.page,
                chapter.count,
                chapter.clock.page,
                take.playback,
                chapter.position,
                chapter.duration,
                chapter.clock.playback,
                take.read,
                chapter.read,
                date
            ])?;
        } else {
            // Legacy page-only rows can carry a visit date without completion.
            let date = if chapter.clock.playback.is_some() && !chapter.read {
                None
            } else {
                chapter.date
            };
            self.insert.execute(params![
                source,
                work,
                id,
                chapter.title,
                chapter.sort,
                chapter.read,
                chapter.page,
                chapter.count,
                chapter.clock.page,
                date,
                chapter.position,
                chapter.duration,
                chapter.clock.playback
            ])?;
        }
        Ok(true)
    }
}

fn ensure_work(insert: &mut Statement<'_>, row: &Value, source: &str, id: &str) -> Result<()> {
    let mut item = match &row["item"] {
        Value::Null => json!({}),
        Value::Object(_) => row["item"].clone(),
        _ => return Err(Error::Invalid),
    };
    item["source"] = source.into();
    item["id"] = id.into();
    insert.execute(params![
        source,
        id,
        item["title"].as_str().unwrap_or(""),
        item["cover"].as_str().unwrap_or(""),
        item.to_string()
    ])?;
    Ok(())
}

fn check(cancelled: &impl Fn() -> bool) -> Result<()> {
    if cancelled() {
        Err(Error::Cancelled)
    } else {
        Ok(())
    }
}

fn categories(tx: &Transaction<'_>, library: &Value, cancelled: &impl Fn() -> bool) -> Result<()> {
    let mut ordered = Vec::new();
    for row in rows(library, "categories")? {
        check(cancelled)?;
        ordered.push((
            int(row, "sort")?.unwrap_or(i64::MAX),
            required(row, "name")?,
        ));
    }
    ordered.sort_by_key(|&(sort, _)| sort);
    let mut next: i64 =
        tx.query_row("SELECT COALESCE(MAX(sort)+1,0) FROM categories", [], |r| {
            r.get(0)
        })?;
    let mut insert =
        tx.prepare("INSERT INTO categories(name,sort) VALUES(?,?) ON CONFLICT(name) DO NOTHING")?;
    for (_, name) in ordered {
        check(cancelled)?;
        let added = insert.execute(params![name, next])?;
        next = next.checked_add(added as i64).ok_or(Error::Invalid)?;
    }
    Ok(())
}

pub fn merge_library(
    tx: &Transaction<'_>,
    library: &Value,
    cancelled: &impl Fn() -> bool,
) -> Result<bool> {
    check(cancelled)?;
    categories(tx, library, cancelled)?;
    let mut insert = tx.prepare(
        "INSERT INTO works(source,id,title,cover,json) VALUES(?,?,?,?,?)
        ON CONFLICT(source,id) DO NOTHING",
    )?;
    let mut preferences=tx.prepare("UPDATE works SET favorite=(favorite OR ?3),
        favorited_at=iif(favorite,favorited_at,coalesce(?4,favorited_at)),reader_mode=coalesce(reader_mode,?5)
        WHERE source=?1 AND id=?2")?;
    let mut link = tx.prepare(
        "INSERT OR IGNORE INTO work_categories(source,work_id,category_id)
        SELECT ?,?,id FROM categories WHERE name=?",
    )?;
    for row in rows(library, "works")? {
        check(cancelled)?;
        let source = required(row, "source")?;
        let id = required(row, "id")?;
        let mode = int(row, "readerMode")?;
        if mode.is_some_and(|v| v > 2) {
            return Err(Error::Invalid);
        }
        ensure_work(&mut insert, row, source, id)?;
        preferences.execute(params![
            source,
            id,
            flag(row, "favorite")?,
            int(row, "favoritedAt")?,
            mode
        ])?;
        for category in rows(row, "categories")? {
            check(cancelled)?;
            link.execute(params![
                source,
                id,
                category.as_str().ok_or(Error::Invalid)?
            ])?;
        }
    }
    let mut changed = false;
    let mut chapters = ChapterWriter::new(tx)?;
    for row in rows(library, "chapters")? {
        check(cancelled)?;
        changed |= chapters.merge(Chapter::parse(row)?)?;
    }
    let mut history=tx.prepare("INSERT INTO history(source,work_id,time,chapter_id,chapter_title,page,page_count,position)
        VALUES(?,?,?,?,?,?,?,?) ON CONFLICT(source,work_id) DO UPDATE SET
        time=excluded.time,chapter_id=excluded.chapter_id,chapter_title=excluded.chapter_title,
        page=excluded.page,page_count=excluded.page_count,position=excluded.position WHERE excluded.time>history.time")?;
    for row in rows(library, "history")? {
        check(cancelled)?;
        let source = required(row, "source")?;
        let id = required(row, "workId")?;
        ensure_work(&mut insert, row, source, id)?;
        history.execute(params![
            source,
            id,
            int(row, "time")?.unwrap_or(0),
            text(row, "chapterId")?,
            text(row, "chapterTitle")?,
            int(row, "page")?.unwrap_or(0),
            int(row, "pageCount")?.unwrap_or(0),
            int(row, "position")?
        ])?;
    }
    check(cancelled)?;
    Ok(changed)
}

#[cfg(test)]
mod tests {
    use super::*;
    use rusqlite::Connection;

    #[test]
    fn merges_independent_progress_clocks_and_preserves_local_metadata() -> Result<()> {
        let mut db = Connection::open_in_memory()?;
        db.execute_batch(crate::SCHEMA)?;
        let tx = db.transaction()?;
        let original = json!({"chapters":[{"source":"demo","workId":"one","chapterId":"a","title":"local","read":true,
            "dateRead":60,"progressUpdatedAt":10,"positionUpdatedAt":60,"position":80,"duration":80,"lastPage":2}]});
        let newer_page = json!({"chapters":[{"source":"demo","workId":"one","chapterId":"a","title":"other","read":false,
            "progressUpdatedAt":45,"positionUpdatedAt":35,"position":2,"lastPage":5}]});
        assert!(merge_library(&tx, &original, &|| false)?);
        assert!(merge_library(&tx, &newer_page, &|| false)?);
        assert!(!merge_library(&tx, &newer_page, &|| false)?);
        let current: (String, bool, i64, i64, i64) = tx.query_row(
            "SELECT title,read,date_read,last_page,position FROM chapters",
            [],
            |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?, r.get(4)?)),
        )?;
        assert_eq!(current, ("local".into(), true, 60, 5, 80));
        let new_media = json!({"chapters":[{"source":"demo","workId":"one","chapterId":"a","read":false,
            "positionUpdatedAt":61,"position":1,"duration":0}]});
        assert!(merge_library(&tx, &new_media, &|| false)?);
        let state: (i64, i64, Option<i64>, bool) = tx.query_row(
            "SELECT last_page,duration,date_read,read FROM chapters",
            [],
            |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?)),
        )?;
        assert_eq!(state, (5, 80, None, false));
        Ok(())
    }

    #[test]
    fn categories_and_history_are_idempotent_and_failure_rolls_back() -> Result<()> {
        let mut db = Connection::open_in_memory()?;
        db.execute_batch(crate::SCHEMA)?;
        let library = json!({"categories":[{"name":"z"},{"name":"b","sort":3},{"name":"a","sort":3}],
            "works":[{"source":"demo","id":"one","categories":["a","a","b"],"favorite":true,"readerMode":1}],
            "history":[{"source":"demo","workId":"one","time":5},{"source":"demo","workId":"one","time":4}]});
        let tx = db.transaction()?;
        for _ in 0..2 {
            assert!(!merge_library(&tx, &library, &|| false)?);
        }
        let result:(String,i64,i64)=tx.query_row("SELECT (SELECT group_concat(name, ',') FROM (SELECT name FROM categories ORDER BY sort)),(SELECT count(*) FROM work_categories),(SELECT time FROM history)",[],|r|Ok((r.get(0)?,r.get(1)?,r.get(2)?)))?;
        assert_eq!(result, ("b,a,z".into(), 2, 5));
        tx.commit()?;
        {
            let tx = db.transaction()?;
            let invalid = json!({"categories":[{"name":"must roll back"}],"works":[{"source":"demo","id":"bad","readerMode":3}]});
            assert!(matches!(
                merge_library(&tx, &invalid, &|| false),
                Err(Error::Invalid)
            ));
        }
        assert_eq!(
            db.query_row("SELECT COUNT(*) FROM categories", [], |r| r
                .get::<_, i64>(0))?,
            3
        );
        Ok(())
    }
}
