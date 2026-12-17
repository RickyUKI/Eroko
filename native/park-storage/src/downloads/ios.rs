// iOS may replace the data container UUID during an update. Preserve the per-work
// ownership checks and never read or move files from a previous container.
use super::hash;
use rusqlite::{params, Connection};
use std::path::{Path, PathBuf};

fn containers(root: &Path) -> Option<&Path> {
    let container = root.ancestors().nth(3)?;
    let parent = container.parent()?;
    let id = container.file_name()?.to_str()?;
    (parent.ends_with("Data/Application")
        && container.join("Library/Application Support/downloads") == root
        && id.len() == 36
        && id.bytes().enumerate().all(|(i, byte)| match i {
            8 | 13 | 18 | 23 => byte == b'-',
            _ => byte.is_ascii_hexdigit(),
        }))
    .then_some(parent)
}

pub fn restore_ios_directories(db: &Connection, support: &Path) -> rusqlite::Result<()> {
    let Ok(support) = support.canonicalize() else { return Ok(()) };
    let root = support.join("downloads");
    let Some(parent) = containers(&root) else { return Ok(()) };
    if root.canonicalize().ok().as_ref() != Some(&root) || !root.is_dir() {
        return Ok(());
    }
    let tx = db.unchecked_transaction()?;
    // Skip normal launches without parsing any task JSON.
    let mut changes = Vec::new();
    {
        let mut query = tx.prepare(
            "SELECT uid,source,dir,json FROM download_tasks WHERE instr(dir,?1) != 1"
        )?;
        let mut rows = query.query([format!("{}/", root.display())])?;
        while let Some(row) = rows.next()? {
            let uid: String = row.get(0)?;
            let source: String = row.get(1)?;
            let old = PathBuf::from(row.get::<_, String>(2)?);
            let Some(base) = old.ancestors().nth(2) else { continue };
            if containers(base) != Some(parent) { continue; }
            let raw: String = row.get(3)?;
            let Ok(data) = serde_json::from_str::<serde_json::Value>(&raw) else { continue };
            let Some(work) = data["item"]["id"].as_str() else { continue };
            let relative = PathBuf::from(hash(&source)).join(hash(work));
            if data["item"]["source"] != source || uid != format!("{source}:{work}")
                || old != base.join(&relative) { continue; }
            let target = root.join(relative);
            // Only repair an existing, real directory. The usual owned_directory
            // validation still runs for each subsequent read, write or deletion.
            if target.is_dir() && target.canonicalize().ok().as_ref() == Some(&target) {
                if let Some(path) = target.to_str() { changes.push((uid, path.to_owned())); }
            }
        }
    }
    for (uid, path) in changes {
        tx.execute("UPDATE download_tasks SET dir=?1 WHERE uid=?2", params![path, uid])?;
    }
    tx.commit()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn container_update_preserves_tasks_and_ignores_unowned_paths() {
        let tmp = tempfile::tempdir().unwrap();
        let apps = tmp.path().canonicalize().unwrap().join("Data/Application");
        let old = apps.join("01234567-1234-1234-abcd-123456789abc/Library/Application Support/downloads");
        let support = apps.join("87654321-1234-1234-abcd-123456789abc/Library/Application Support");
        let db = Connection::open_in_memory().unwrap();
        db.execute_batch(crate::SCHEMA).unwrap();
        for work in ["existing","other","missing","mismatch","alias"] {
            let relative = PathBuf::from(hash("local")).join(hash(work));
            let dir = support.join("downloads").join(&relative);
            let saved = match work {
                "other" => apps.join("outside").join(&relative),
                "mismatch" => old.join("wrong/work"),
                _ => old.join(&relative),
            };
            if work != "missing" {
                #[cfg(unix)]
                if work == "alias" {
                    std::os::unix::fs::symlink(tmp.path(), &dir).unwrap();
                } else { std::fs::create_dir_all(&dir).unwrap(); }
                #[cfg(not(unix))]
                if work != "alias" { std::fs::create_dir_all(&dir).unwrap(); }
            }
            let json = serde_json::json!({"item":{"source":"local","id":work},"completed":["one"]});
            db.execute("INSERT INTO download_tasks VALUES(?1,'local',?2,?3,123)",
                params![format!("local:{work}"),json.to_string(),saved.to_str().unwrap()]).unwrap();
            for _ in 0..2 {
                restore_ios_directories(&db, &support).unwrap();
                let path: String = db.query_row("SELECT dir FROM download_tasks WHERE uid=?1 AND json=?2 AND created_at=123",
                    params![format!("local:{work}"),json.to_string()],|r|r.get(0)).unwrap();
                assert_eq!(Path::new(&path), if work=="existing" {&dir} else {&saved});
            }
        }
    }
}
