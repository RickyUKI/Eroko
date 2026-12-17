use super::*;
use std::collections::HashSet;
mod leases;
pub use leases::{ActiveDownloads, DownloadSlot};
#[cfg(test)]
mod tests;

pub struct DownloadPlan {
    pub directory: PathBuf,
    pub media: String,
    pub chapters: Vec<(String, String)>,
    pub item: Value,
    pub selection: Value,
    pub quality: u32,
    pub bundle_nodes: Value,
}
#[derive(Clone, Copy, PartialEq, Eq)]
enum State {
    Pending,
    Running,
    Paused,
    Finished,
    Failed,
}

impl State {
    fn from_task(task: &Value) -> Result<Self> {
        match task["status"].as_i64() {
            Some(0) => Ok(Self::Pending),
            Some(1) => Ok(Self::Running),
            Some(2) => Ok(Self::Paused),
            Some(3) => Ok(Self::Finished),
            Some(4) => Ok(Self::Failed),
            _ => Err(Error::Invalid),
        }
    }
    fn active(self) -> bool {
        matches!(self, Self::Pending | Self::Running)
    }
    fn write(self, task: &mut Value) {
        task["status"] = match self {
            Self::Pending => 0,
            Self::Running => 1,
            Self::Paused => 2,
            Self::Finished => 3,
            Self::Failed => 4,
        }
        .into();
        task["error"] = Value::Null;
    }
}

fn current(row: &Value, selection: Option<&Value>) -> bool {
    State::from_task(row).is_ok_and(State::active)
        && row["deletingChapters"].is_null()
        && selection.is_none_or(|choice| row["videoSelection"] == *choice)
}

fn completed(task: &Value) -> Result<HashSet<&str>> {
    match &task["completed"] {
        Value::Null => Ok(HashSet::new()),
        Value::Array(ids) => ids
            .iter()
            .map(|id| id.as_str().ok_or(Error::Invalid))
            .collect(),
        _ => Err(Error::Invalid),
    }
}

fn pending<'a>(
    row: &'a Value,
    done: &'a HashSet<&str>,
) -> Result<impl Iterator<Item = Result<(&'a str, &'a str)>> + 'a> {
    let chapters = row["chapters"].as_array().ok_or(Error::Invalid)?;
    Ok(chapters.iter().filter_map(move |chapter| {
        let Some(id) = chapter["id"].as_str() else {
            return Some(Err(Error::Invalid));
        };
        if done.contains(id) {
            return None;
        }
        Some(
            chapter["title"]
                .as_str()
                .map(|title| (id, title))
                .ok_or(Error::Invalid),
        )
    }))
}

pub fn video_pending(db: &Connection, source: &str, work: &str, selection: &Value) -> Result<bool> {
    let (_, row) = task(db, &format!("{source}:{work}"), source, work)?;
    Ok(row["media"] == "video" && current(&row, Some(selection)))
}

pub fn plan(db: &Connection, source: &str, work: &str) -> Result<DownloadPlan> {
    let (dir, mut row) = task(db, &format!("{source}:{work}"), source, work)?;
    if !current(&row, None) {
        return Err(Error::Unavailable);
    }
    let directory = owned_directory(db, source, work, &dir)?;
    let done = completed(&row)?;
    let chapters = pending(&row, &done)?
        .map(|entry| entry.map(|(id, title)| (id.to_owned(), title.to_owned())))
        .collect::<Result<_>>()?;
    Ok(DownloadPlan {
        directory,
        chapters,
        media: row["media"].as_str().ok_or(Error::Invalid)?.to_owned(),
        quality: row["videoQuality"]
            .as_u64()
            .and_then(|v| v.try_into().ok())
            .unwrap_or(0),
        item: row["item"].take(),
        selection: row["videoSelection"].take(),
        bundle_nodes: row["bundleNodes"].take(),
    })
}

pub fn with_chapter<T>(
    db: &mut Connection,
    source: &str,
    work: &str,
    chapter: &str,
    expected: &Path,
    selection: Option<&Value>,
    operation: impl FnOnce(&Path) -> Result<T>,
) -> Result<T> {
    let tx = db.transaction_with_behavior(TransactionBehavior::Immediate)?;
    // Per-page writes must recheck the durable task, but need no owned copy of
    // every pending chapter, bundle node, and media selection.
    let (dir, row) = task(&tx, &format!("{source}:{work}"), source, work)?;
    if !current(&row, selection) {
        return Err(Error::Unavailable);
    }
    let directory = owned_directory(&tx, source, work, &dir)?;
    if directory != expected {
        return Err(Error::Unavailable);
    }
    let done = completed(&row)?;
    let mut found = false;
    for entry in pending(&row, &done)? {
        found |= entry?.0 == chapter;
    }
    if !found {
        return Err(Error::Unavailable);
    }
    let item = &row["item"];
    let dir = if row["media"].as_str().ok_or(Error::Invalid)? == "video" {
        let single = item["singleChapterId"]
            .as_str()
            .filter(|v| !v.is_empty())
            .unwrap_or("_");
        if !item["chapters"].as_array().is_some_and(|v| !v.is_empty()) && chapter == single {
            directory
        } else {
            directory.join(format!("episode_{}", hash(chapter)))
        }
    } else {
        directory.join(hash(chapter))
    };
    if !dir.try_exists().map_err(|_| Error::Unavailable)? {
        fs::create_dir_all(&dir).map_err(|_| Error::Unavailable)?;
    }
    if !dir.is_dir() || dir.canonicalize().map_err(|_| Error::Unavailable)? != dir {
        return Err(Error::Invalid);
    }
    let result = operation(&dir)?;
    tx.commit()?;
    Ok(result)
}

fn store(tx: &rusqlite::Transaction<'_>, uid: &str, item: &Value) -> Result<()> {
    tx.prepare_cached("UPDATE download_tasks SET json=? WHERE uid=?")?
        .execute(params![item.to_string(), uid])?;
    Ok(())
}

fn transition(
    tx: &rusqlite::Transaction<'_>,
    source: &str,
    work: &str,
    resume: bool,
    batch: bool,
) -> Result<bool> {
    let uid = format!("{source}:{work}");
    let (_, mut row) = match task(tx, &uid, source, work) {
        Err(Error::Unavailable) if batch => return Ok(false),
        other => other?,
    };
    let state = State::from_task(&row);
    if !row["deletingChapters"].is_null() || matches!(state, Err(_) | Ok(State::Finished)) {
        return if batch {
            Ok(false)
        } else {
            Err(Error::Invalid)
        };
    }
    if batch && state?.active() == resume {
        return Ok(false);
    }
    let target = if resume {
        State::Pending
    } else {
        State::Paused
    };
    target.write(&mut row);
    store(tx, &uid, &row)?;
    Ok(true)
}

pub fn change_status(db: &mut Connection, source: &str, work: &str, resume: bool) -> Result<()> {
    let tx = db.transaction_with_behavior(TransactionBehavior::Immediate)?;
    transition(&tx, source, work, resume, false)?;
    Ok(tx.commit()?)
}

pub fn change_queue_batch(
    db: &mut Connection,
    targets: &[(String, String)],
    resume: bool,
) -> Result<Vec<(String, String)>> {
    let tx = db.transaction_with_behavior(TransactionBehavior::Immediate)?;
    let mut changed = Vec::new();
    for (source, work) in targets {
        if transition(&tx, source, work, resume, true)? {
            changed.push((source.clone(), work.clone()));
        }
    }
    tx.commit()?;
    Ok(changed)
}

pub fn record_failure(
    db: &mut Connection,
    source: &str,
    work: &str,
    selection: Option<&Value>,
) -> Result<bool> {
    let tx = db.transaction_with_behavior(TransactionBehavior::Immediate)?;
    let uid = format!("{source}:{work}");
    let (_, mut row) = task(&tx, &uid, source, work)?;
    if !current(&row, selection) {
        return Ok(false);
    }
    State::Failed.write(&mut row);
    store(&tx, &uid, &row)?;
    tx.commit()?;
    Ok(true)
}

/// Recalculate progress from the retained task chapters. Old installations
/// may contain duplicate or already-removed IDs in the completed array.
pub(super) fn refresh_counts(row: &mut Value) -> Result<bool> {
    let chapters = row["chapters"].as_array().ok_or(Error::Invalid)?;
    let total = chapters.len();
    let done = completed(row)?;
    let mut count = 0usize;
    for c in chapters {
        count += usize::from(done.contains(c["id"].as_str().ok_or(Error::Invalid)?));
    }
    let finished = count == total && total != 0;
    if finished {
        State::Finished.write(row);
    }
    row["total"] = total.into();
    row["done"] = count.into();
    Ok(finished)
}

pub fn finish_chapter(
    db: &mut Connection,
    source: &str,
    work: &str,
    chapter: &str,
    bytes: u64,
    video_file: Option<&str>,
    selection: Option<&Value>,
) -> Result<bool> {
    let tx = db.transaction_with_behavior(TransactionBehavior::Immediate)?;
    let uid = format!("{source}:{work}");
    let (_, mut row) = task(&tx, &uid, source, work)?;
    if !current(&row, selection) {
        return Err(Error::Unavailable);
    }
    if !row["chapters"]
        .as_array()
        .ok_or(Error::Invalid)?
        .iter()
        .any(|c| c["id"] == chapter)
    {
        return Err(Error::Unavailable);
    }
    let fresh = !row["completed"]
        .as_array()
        .is_some_and(|items| items.iter().any(|id| id == chapter));
    if let Some(path) = video_file {
        if row["media"] != "video"
            || path.is_empty()
            || !Path::new(path)
                .components()
                .all(|c| matches!(c, Component::Normal(_)))
        {
            return Err(Error::Invalid);
        }
        if row["videoFiles"].is_null() {
            row["videoFiles"] = serde_json::json!({});
        }
        row["videoFiles"]
            .as_object_mut()
            .ok_or(Error::Invalid)?
            .insert(chapter.into(), path.into());
    }
    if fresh {
        if row["completed"].is_null() {
            row["completed"] = serde_json::json!([]);
        }
        row["completed"]
            .as_array_mut()
            .ok_or(Error::Invalid)?
            .push(chapter.into());
        row["bytes"] = row["bytes"]
            .as_u64()
            .unwrap_or(0)
            .saturating_add(bytes)
            .into();
    }
    let finished = refresh_counts(&mut row)?;
    row["error"] = Value::Null;
    store(&tx, &uid, &row)?;
    tx.commit()?;
    Ok(finished)
}
