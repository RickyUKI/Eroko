use rusqlite::{params, Connection, OptionalExtension, TransactionBehavior};
use serde_json::Value;
use sha2::{Digest, Sha256};
use std::collections::{BTreeMap, BTreeSet};
use std::fs;
use std::path::{Component, Path, PathBuf};
#[cfg(any(target_os = "ios", test))]
mod ios;
#[cfg(target_os = "ios")]
pub use ios::restore_ios_directories;
mod queue;
pub use queue::{
    change_queue_batch, change_status, finish_chapter, plan, record_failure, video_pending,
    with_chapter, ActiveDownloads, DownloadPlan, DownloadSlot,
};

#[derive(Debug, thiserror::Error)]
pub enum Error {
    #[error("invalid_download")]
    Invalid,
    #[error("unavailable_download")]
    Unavailable,
    #[error("database")]
    Database(#[from] rusqlite::Error),
}
type Result<T> = std::result::Result<T, Error>;

fn hash(id: &str) -> String {
    format!("{:x}", Sha256::digest(id.as_bytes()))
}

/// 调用方持有写事务。重复添加同一章不会清除完成记录或移动原文件。
pub fn enqueue_chapters(
    db: &rusqlite::Transaction<'_>,
    source: &str,
    item: &Value,
    chapters: &[Value],
    default_root: &Path,
    media: &str,
    selection: Option<&Value>,
    now: i64,
) -> Result<()> {
    if chapters.is_empty()
        || !matches!(media, "comic" | "video" | "novel" | "bundle")
        || (media == "bundle" && (chapters.len() != 1 || selection.is_none()))
    {
        return Err(Error::Invalid);
    }
    let work = item["id"].as_str().ok_or(Error::Invalid)?;
    let uid = format!("{source}:{work}");
    let existing: Option<(String, String)> = db
        .query_row(
            "SELECT dir,json FROM download_tasks WHERE uid=?",
            [&uid],
            |r| Ok((r.get(0)?, r.get(1)?)),
        )
        .optional()?;
    let (dir, mut data) = match existing {
        Some((dir, raw)) => {
            let data: Value = serde_json::from_str(&raw).map_err(|_| Error::Invalid)?;
            if data["item"]["source"] != source
                || data["item"]["id"] != work
                || data["media"] != media
                || !data["deletingChapters"].is_null()
            {
                return Err(Error::Invalid);
            }
            (PathBuf::from(dir), data)
        }
        None => {
            if !default_root.is_absolute()
                || default_root.components().any(|c| c == Component::ParentDir)
            {
                return Err(Error::Invalid);
            }
            fs::create_dir_all(default_root).map_err(|_| Error::Unavailable)?;
            let mut record = item.clone();
            record["source"] = source.into();
            (
                default_root.join(hash(source)).join(hash(work)),
                serde_json::json!({
                    "item": record, "media": media, "chapters": [], "completed": [], "status": 0,
                    "done": 0, "total": 0, "bytes": 0
                }),
            )
        }
    };
    let list = data["chapters"].as_array_mut().ok_or(Error::Invalid)?;
    let previous = list.len();
    let mut ids = list
        .iter()
        .map(|v| v["id"].as_str().map(str::to_owned).ok_or(Error::Invalid))
        .collect::<Result<BTreeSet<_>>>()?;
    for chapter in chapters {
        let key = chapter["id"].as_str().ok_or(Error::Invalid)?;
        if ids.insert(key.into()) {
            list.push(chapter.clone());
        }
    }
    let total = list.len();
    if total == previous && data["status"] == 3 {
        return Ok(());
    }
    if media == "bundle" {
        let id = chapters[0]["id"].as_str().ok_or(Error::Invalid)?;
        if data["bundleNodes"].is_null() {
            data["bundleNodes"] = serde_json::json!({});
        }
        let nodes = data["bundleNodes"].as_object_mut().ok_or(Error::Invalid)?;
        nodes.insert(id.to_owned(), selection.cloned().ok_or(Error::Invalid)?);
    } else if let Some(choice) = selection {
        data["videoQuality"] = choice["quality"].clone();
        data["videoSelection"] = choice.clone();
    }
    let owned = owned_directory(db, source, work, &dir)?;
    if data["status"] != 1 {
        data["status"] = 0.into();
    }
    data["total"] = total.into();
    data["error"] = Value::Null;
    db.execute(
        "INSERT INTO download_tasks(uid,source,json,dir,created_at) VALUES(?,?,?,?,?)
         ON CONFLICT(uid) DO UPDATE SET json=excluded.json",
        params![
            uid,
            source,
            data.to_string(),
            owned.to_str().ok_or(Error::Invalid)?,
            now
        ],
    )?;
    Ok(())
}

/// 基线在每条任务记录内保存所选卷。只在能够确认卷、站点和作品归属后操作文件。
pub fn owned_directory(db: &Connection, source: &str, work: &str, dir: &Path) -> Result<PathBuf> {
    let real = resolve_directory(source, work, dir)?;
    let mut other = db.prepare_cached("SELECT dir FROM download_tasks WHERE uid != ?1")?;
    for path in other.query_map([format!("{source}:{work}")], |r| r.get::<_, String>(0))? {
        let path = PathBuf::from(path?);
        if dir.starts_with(&path) || path.starts_with(dir) {
            return Err(Error::Invalid);
        }
        if let Ok(path) = path.canonicalize() {
            if real.starts_with(&path) || path.starts_with(&real) {
                return Err(Error::Invalid);
            }
        }
    }
    Ok(real)
}

fn resolve_directory(source: &str, work: &str, dir: &Path) -> Result<PathBuf> {
    let base = dir.parent().and_then(Path::parent).ok_or(Error::Invalid)?;
    let source_dir = hash(source);
    let work_dir = hash(work);
    if !dir.is_absolute()
        || dir.components().any(|c| c == Component::ParentDir)
        || base.join(&source_dir).join(&work_dir) != dir
    {
        return Err(Error::Invalid);
    }
    let base = base.canonicalize().map_err(|_| Error::Unavailable)?;
    if !base.is_dir() {
        return Err(Error::Unavailable);
    }
    let real = base.join(source_dir).join(work_dir);
    for path in [real.parent().ok_or(Error::Invalid)?, &real] {
        match fs::symlink_metadata(path) {
            Ok(meta) if meta.is_dir() && path.canonicalize().ok().as_deref() == Some(path) => (),
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => (),
            Ok(_) => return Err(Error::Invalid),
            Err(_) => return Err(Error::Unavailable),
        }
    }
    Ok(real)
}

/// Read-only usage snapshot. Keep even malformed rows in the conflict index.
/// Writes and deletions always use a fresh ownership check in their transaction.
pub struct DirectorySnapshot(Vec<(String, String, PathBuf)>);

impl DirectorySnapshot {
    pub fn read(db: &Connection) -> rusqlite::Result<Self> {
        let mut query = db.prepare("SELECT uid,source,dir FROM download_tasks")?;
        let rows = query.query_map([], |row| {
            Ok((
                row.get(0)?,
                row.get(1)?,
                PathBuf::from(row.get::<_, String>(2)?),
            ))
        })?;
        Ok(Self(rows.collect::<rusqlite::Result<_>>()?))
    }

    pub fn for_usage(self) -> Vec<(String, Option<PathBuf>)> {
        let mut paths = BTreeMap::new();
        let mut canonical = BTreeMap::new();
        let mut resolved = Vec::with_capacity(self.0.len());
        for (_, _, dir) in &self.0 {
            *paths.entry(dir.clone()).or_default() += 1;
            let real = dir.canonicalize().ok();
            if let Some(path) = &real {
                *canonical.entry(path.clone()).or_default() += 1;
            }
            resolved.push(real);
        }
        self.0
            .into_iter()
            .zip(resolved)
            .filter_map(|((uid, source, dir), own)| {
                let id = uid.strip_prefix(&source)?.strip_prefix(':')?;
                let real = resolve_directory(&source, id, &dir).ok().filter(|real| {
                    !overlaps(&paths, &dir, true)
                        && !overlaps(&canonical, real, own.as_ref() == Some(real))
                });
                Some((source, real))
            })
            .collect()
    }
}

// Paths sort by components. Any descendant must occur immediately after
// the prefix before an unrelated path can appear.
fn overlaps(index: &BTreeMap<PathBuf, usize>, path: &Path, included: bool) -> bool {
    use std::ops::Bound::{Excluded, Unbounded};
    index.get(path).copied().unwrap_or(0) > usize::from(included)
        || path.ancestors().skip(1).any(|a| index.contains_key(a))
        || index
            .range::<Path, _>((Excluded(path), Unbounded))
            .next()
            .is_some_and(|(next, _)| next.starts_with(path))
}

fn task(db: &Connection, uid: &str, source: &str, work: &str) -> Result<(PathBuf, Value)> {
    let (dir, raw) = db
        .prepare_cached("SELECT dir,json FROM download_tasks WHERE uid=? AND source=?")?
        .query_row(params![uid, source], |r| {
            Ok((r.get::<_, String>(0)?, r.get::<_, String>(1)?))
        })
        .optional()?
        .ok_or(Error::Unavailable)?;
    let value: Value = serde_json::from_str(&raw).map_err(|_| Error::Invalid)?;
    if value["item"]["source"].as_str() != Some(source)
        || value["item"]["id"].as_str() != Some(work)
    {
        return Err(Error::Invalid);
    }
    Ok((dir.into(), value))
}

/// 只替换仍有该未完分集的现有任务。确认期间删除、完成或进入删除流程时保留原状。
pub fn choose_video_line(
    db: &mut Connection,
    source: &str,
    work: &str,
    episode: &str,
    choice: Value,
) -> Result<()> {
    let tx = db.transaction_with_behavior(TransactionBehavior::Immediate)?;
    let uid = format!("{source}:{work}");
    let (_, mut data) = task(&tx, &uid, source, work)?;
    let chapters = data["chapters"].as_array().ok_or(Error::Invalid)?;
    let completed = data["completed"].as_array().ok_or(Error::Invalid)?;
    if data["media"] != "video"
        || !data["deletingChapters"].is_null()
        || !matches!(data["status"].as_i64(), Some(0 | 1 | 2 | 4))
        || !chapters.iter().any(|c| c["id"] == episode)
        || completed.iter().any(|c| c == episode)
        || choice["episode"] != episode
    {
        return Err(Error::Invalid);
    }
    data["videoQuality"] = choice["quality"].clone();
    data["videoSelection"] = choice;
    data["error"] = Value::Null;
    if data["status"] != 1 {
        data["status"] = 0.into();
    }
    tx.execute(
        "UPDATE download_tasks SET json=? WHERE uid=? AND source=?",
        params![data.to_string(), uid, source],
    )?;
    tx.commit()?;
    Ok(())
}

fn remove_owned(path: &Path, directory: bool) -> Result<()> {
    let meta = match fs::symlink_metadata(path) {
        Ok(meta) => meta,
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => return Ok(()),
        Err(_) => return Err(Error::Unavailable),
    };
    if path.canonicalize().ok().as_deref() != Some(path) {
        return Err(Error::Invalid);
    }
    match (directory, meta.is_dir(), meta.is_file()) {
        (true, true, _) => fs::remove_dir_all(path),
        (false, _, true) => fs::remove_file(path),
        _ => return Err(Error::Invalid),
    }
    .map_err(|_| Error::Unavailable)
}

/// 分两次提交。首次提交后即使进程终止，仍可用同一任务重试原范围。
pub fn delete(db: &mut Connection, source: &str, work: &str, requested: &[String]) -> Result<bool> {
    delete_selected(db, source, work, Some(requested), None, None).map(|(whole, _)| whole)
}

/// 详情页确认只对当时显示的任务有效。
pub fn delete_confirmed(
    db: &mut Connection,
    source: &str,
    work: &str,
    created_at: i64,
) -> Result<bool> {
    delete_selected(db, source, work, Some(&[]), Some(created_at), None).map(|(whole, _)| whole)
}

pub fn delete_read(db: &mut Connection) -> Result<u64> {
    let mut query = db.prepare(
        "SELECT DISTINCT c.source,c.work_id FROM chapters c
        JOIN download_tasks d ON d.source=c.source AND d.uid=c.source||':'||c.work_id
        WHERE c.read AND c.source!='local' ORDER BY c.source,c.work_id",
    )?;
    let works = query
        .query_map([], |r| Ok((r.get::<_, String>(0)?, r.get::<_, String>(1)?)))?
        .collect::<std::result::Result<Vec<_>, _>>()?;
    drop(query);
    let mut count = 0;
    for (source, work) in works {
        count += delete_selected(db, &source, &work, None, None, None)?.1;
    }
    Ok(count)
}

/// 读完后仅清理本次通知的、已下载完成且当前仍已读的章节。
pub fn delete_finished_chapters(
    db: &mut Connection,
    source: &str,
    work: &str,
    chapters: &[String],
) -> Result<u64> {
    if chapters.is_empty() || source == "local" {
        return Ok(0);
    }
    delete_selected(db, source, work, None, None, Some(chapters)).map(|(_, count)| count)
}

fn delete_selected(
    db: &mut Connection,
    source: &str,
    work: &str,
    requested: Option<&[String]>,
    created_at: Option<i64>,
    just_read: Option<&[String]>,
) -> Result<(bool, u64)> {
    let uid = format!("{source}:{work}");
    let tx = db.transaction_with_behavior(TransactionBehavior::Immediate)?;
    if let Some(expected) = created_at {
        let current: Option<i64> = tx
            .query_row(
                "SELECT created_at FROM download_tasks WHERE uid=? AND source=?",
                params![uid, source],
                |row| row.get(0),
            )
            .optional()?;
        if current != Some(expected) {
            return Err(Error::Unavailable);
        }
    }
    let (_, mut data) = match task(&tx, &uid, source, work) {
        Err(Error::Unavailable) if requested.is_none() => return Ok((false, 0)),
        result => result?,
    };
    let ids: BTreeSet<&str> = data["chapters"]
        .as_array()
        .ok_or(Error::Invalid)?
        .iter()
        .map(|c| c["id"].as_str().ok_or(Error::Invalid))
        .collect::<Result<_>>()?;
    let mut scope: BTreeSet<String> = if let Some(ids) = requested {
        ids.iter().cloned().collect()
    } else {
        if source == "local" || (just_read.is_none() && data["media"] != "comic") {
            return Ok((false, 0));
        }
        let completed: BTreeSet<&str> = data["completed"]
            .as_array()
            .into_iter()
            .flatten()
            .filter_map(Value::as_str)
            .collect();
        let mut query =
            tx.prepare("SELECT chapter_id FROM chapters WHERE source=? AND work_id=? AND read")?;
        let read = query
            .query_map(params![source, work], |row| row.get::<_, String>(0))?
            .collect::<std::result::Result<Vec<_>, _>>()?;
        read.into_iter()
            .filter(|id| {
                completed.contains(id.as_str())
                    && ids.contains(id.as_str())
                    && just_read.is_none_or(|allowed| allowed.contains(id))
            })
            .collect()
    };
    if requested.is_none() && scope.is_empty() {
        return Ok((false, 0));
    }
    let count = scope.len() as u64;
    let mut whole = scope.is_empty();
    if let Some(pending) = data.get("deletingChapters").filter(|v| !v.is_null()) {
        let pending = pending.as_array().ok_or(Error::Invalid)?;
        if requested.is_none()
            && ((pending.is_empty() && scope.len() != ids.len())
                || pending
                    .iter()
                    .any(|id| !id.as_str().is_some_and(|s| scope.contains(s))))
        {
            return Err(Error::Unavailable);
        }
        whole |= pending.is_empty();
        for id in pending {
            scope.insert(id.as_str().ok_or(Error::Invalid)?.to_owned());
        }
    }
    if scope.iter().any(|id| !ids.contains(id.as_str())) {
        return Err(Error::Invalid);
    }
    if whole || scope.len() == ids.len() {
        scope.clear();
    }
    data["deletingChapters"] = serde_json::json!(scope);
    tx.execute(
        "UPDATE download_tasks SET json=? WHERE uid=?",
        params![data.to_string(), uid],
    )?;
    tx.commit()?;

    let tx = db.transaction_with_behavior(TransactionBehavior::Immediate)?;
    // 重新读取最新待删集合，避免并发请求或另一个进程覆盖后来的章节。
    let (dir, mut data) = match task(&tx, &uid, source, work) {
        Ok(row) => row,
        Err(Error::Unavailable) => return Ok((true, count)),
        Err(e) => return Err(e),
    };
    let Some(pending) = data.get("deletingChapters") else {
        return Ok((false, count));
    };
    let scope: BTreeSet<String> =
        serde_json::from_value(pending.clone()).map_err(|_| Error::Invalid)?;
    let root = owned_directory(&tx, source, work, &dir)?;
    if scope.is_empty() {
        remove_owned(&root, true)?;
        tx.execute("DELETE FROM download_tasks WHERE uid=?", [&uid])?;
    } else {
        let video = data["media"] == "video";
        for id in &scope {
            let folder = if video {
                format!("episode_{}", hash(id))
            } else {
                hash(id)
            };
            if video {
                if let Some(name) = data["videoFiles"].get(id).and_then(Value::as_str) {
                    let file = Path::new(name);
                    if !file.components().all(|c| matches!(c, Component::Normal(_))) {
                        return Err(Error::Invalid);
                    }
                    let other_uses = data["videoFiles"].as_object().is_some_and(|files| {
                        files
                            .iter()
                            .any(|(key, v)| !scope.contains(key) && v == name)
                    });
                    if !other_uses && file.parent() == Some(Path::new("")) {
                        remove_owned(&root.join(file), false)?;
                    } else if !other_uses && file.parent() != Some(Path::new(&folder)) {
                        return Err(Error::Invalid);
                    }
                }
            }
            remove_owned(&root.join(folder), true)?;
        }
        data["chapters"]
            .as_array_mut()
            .ok_or(Error::Invalid)?
            .retain(|c| !c["id"].as_str().is_some_and(|id| scope.contains(id)));
        if let Some(completed) = data["completed"].as_array_mut() {
            completed.retain(|c| !c.as_str().is_some_and(|id| scope.contains(id)));
        }
        for name in ["videoFiles", "bundleNodes"] {
            if let Some(map) = data[name].as_object_mut() {
                map.retain(|id, _| !scope.contains(id));
            }
        }
        data.as_object_mut()
            .ok_or(Error::Invalid)?
            .remove("deletingChapters");
        queue::refresh_counts(&mut data)?;
        tx.execute(
            "UPDATE download_tasks SET json=? WHERE uid=?",
            params![data.to_string(), uid],
        )?;
    }
    tx.commit()?;
    Ok((scope.is_empty(), count))
}

#[cfg(test)]
mod usage_tests {
    use super::*;

    #[test]
    fn usage_snapshot_matches_live_ownership_even_for_invalid_rows_and_aliases() {
        let tmp = tempfile::tempdir().unwrap();
        let base = tmp.path().canonicalize().unwrap();
        let db = Connection::open_in_memory().unwrap();
        db.execute_batch(crate::SCHEMA).unwrap();
        let item = |work: &str| base.join(hash("site")).join(hash(work));
        let insert = |uid: &str, dir: &Path| {
            db.execute(
                "INSERT INTO download_tasks VALUES(?1,'site','{}',?2,1)",
                params![uid, dir.to_str().unwrap()],
            )
            .unwrap();
        };
        for work in ["book", "duplicate", "nested", "missing", "alias", "good"] {
            let dir = item(work);
            if work != "missing" {
                fs::create_dir_all(&dir).unwrap();
            }
            insert(&format!("site:{work}"), &dir);
        }
        insert("malformed", &item("duplicate"));
        insert("also-malformed", &item("nested").join("inside"));
        #[cfg(unix)]
        {
            let link = base.join("alias");
            std::os::unix::fs::symlink(item("alias"), &link).unwrap();
            insert("alias-row", &link);
        }
        let mut actual = DirectorySnapshot::read(&db).unwrap().for_usage();
        let mut expected =
            ["book", "duplicate", "nested", "missing", "alias", "good"].map(|work| {
                (
                    "site".to_owned(),
                    owned_directory(&db, "site", work, &item(work)).ok(),
                )
            });
        actual.sort();
        expected.sort();
        assert_eq!(actual, expected);
        assert!(actual.contains(&("site".into(), Some(item("good")))));
        assert!(actual.contains(&("site".into(), Some(item("missing")))));
        insert("parent", &base.join(hash("site")));
        assert!(DirectorySnapshot::read(&db)
            .unwrap()
            .for_usage()
            .iter()
            .all(|(_, path)| path.is_none()));
    }
}
