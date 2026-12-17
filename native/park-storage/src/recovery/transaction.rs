//! Restore is a cross-resource transaction. The authenticated journal is made
//! durable before any file changes, and the SQLite checkpoint is committed last.
//! After that commit a caller must observe success, even if cleanup is pending.
use super::*;
use crate::backup;
use serde_json::Value;

type Files = BTreeMap<String, Value>;
type Sessions = BTreeMap<String, Partition>;

fn check(cancelled: &impl Fn() -> bool) -> Result<(), Error> {
    if cancelled() {
        Err(backup::Error::Cancelled.into())
    } else {
        Ok(())
    }
}

fn previous(root: &Path, name: &str) -> Result<Option<String>, Error> {
    let path = asset_path(root, name).map_err(|_| Error::InvalidJournal)?;
    match fs::symlink_metadata(&path) {
        Ok(m) if m.is_file() => {
            let bytes = crate::privacy::read(&path).map_err(|_| Error::IoFailure)?;
            Ok(Some(BASE64_STANDARD.encode(bytes)))
        }
        Ok(_) => Err(Error::InvalidJournal),
        Err(error) if error.kind() == ErrorKind::NotFound => Ok(None),
        Err(_) => Err(Error::IoFailure),
    }
}

struct Prepared {
    token: String,
    journal: Vec<u8>,
    files: BTreeMap<String, Vec<u8>>,
    sessions: Sessions,
}

impl Prepared {
    fn prepare(
        root: &Path,
        db: &Connection,
        files: Files,
        sessions: Sessions,
        cancelled: &impl Fn() -> bool,
    ) -> Result<Self, Error> {
        let token = db.query_row("SELECT lower(hex(randomblob(16)))", [], |row| row.get(0))?;
        let mut before = BTreeMap::new();
        let mut after = BTreeMap::new();
        let mut staged = BTreeMap::new();
        for (name, value) in files {
            check(cancelled)?;
            before.insert(name.clone(), previous(root, &name)?);
            let bytes = serde_json::to_vec(&value).map_err(|_| Error::InvalidJournal)?;
            after.insert(name.clone(), Some(BASE64_STANDARD.encode(&bytes)));
            staged.insert(name, bytes);
        }
        for (source, cookie) in &sessions {
            check(cancelled)?;
            if !valid_key(source) {
                return Err(Error::InvalidJournal);
            }
            cookie.validate()?;
        }
        let record = Journal {
            token,
            before,
            after,
            cookies: Some(sessions),
        };
        let journal = serde_json::to_vec(&record).map_err(|_| Error::InvalidJournal)?;
        Ok(Self {
            token: record.token,
            journal,
            files: staged,
            sessions: record.cookies.unwrap_or_default(),
        })
    }

    fn commit(
        self,
        root: &Path,
        db: &mut Connection,
        browser: Option<&dyn RecoveryBrowser>,
        cancelled: &impl Fn() -> bool,
        update: impl FnOnce(&Transaction<'_>) -> Result<(), backup::Error>,
    ) -> Result<(), Error> {
        let tx = db.transaction_with_behavior(TransactionBehavior::Immediate)?;
        check(cancelled)?;
        atomic(root, "backup_restore.json", &self.journal)?;
        drop(self.journal);
        sync_directory(root)?;
        check(cancelled)?;
        update(&tx)?;
        for (name, bytes) in self.files {
            check(cancelled)?;
            atomic(root, &name, &bytes)?;
        }
        for (source, partition) in self.sessions {
            check(cancelled)?;
            partition.restore(root, &source, browser, true)?;
        }
        sync_directory(root)?;
        check(cancelled)?;
        tx.execute(
            "INSERT INTO restore_checkpoints(id,token) VALUES(1,?)
            ON CONFLICT(id) DO UPDATE SET token=excluded.token",
            [self.token],
        )?;
        tx.commit()?;
        Ok(())
    }
}

pub fn apply(
    root: &Path,
    db: &mut Connection,
    files: Files,
    partitions: Sessions,
    browser: Option<&dyn RecoveryBrowser>,
    update: impl FnOnce(&Transaction<'_>) -> Result<(), backup::Error>,
) -> Result<(), Error> {
    apply_cancellable(root, db, files, partitions, browser, || false, update)
}

/// The caller owns the exclusive restore lock. Rollback must run to completion
/// even if the caller cancels after the first file or browser update.
pub fn apply_cancellable(
    root: &Path,
    db: &mut Connection,
    files: Files,
    partitions: Sessions,
    browser: Option<&dyn RecoveryBrowser>,
    cancelled: impl Fn() -> bool,
    update: impl FnOnce(&Transaction<'_>) -> Result<(), backup::Error>,
) -> Result<(), Error> {
    recover(root, db, browser)?;
    check(&cancelled)?;
    let prepared = Prepared::prepare(root, db, files, partitions, &cancelled)?;
    if let Err(failure) = prepared.commit(root, db, browser, &cancelled, update) {
        // The transaction has dropped before recovery checks its checkpoint.
        recover(root, db, browser)?;
        return Err(failure);
    }
    if fs::remove_file(root.join("backup_restore.json")).is_ok() {
        let _ = sync_directory(root);
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    fn db() -> Connection {
        crate::privacy::install(vec![7; 32]).unwrap();
        let db = Connection::open_in_memory().unwrap();
        db.execute_batch(crate::SCHEMA).unwrap();
        db
    }

    #[test]
    fn cancellation_during_file_install_restores_disk_and_database() {
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path();
        let mut db = db();
        let path = root.join("settings.json");
        fs::write(&path, br#"{"value":"old"}"#).unwrap();
        let files = [
            ("settings.json".into(), json!({"value":"new"})),
            ("sources.json".into(), json!({"sources":[]})),
        ]
        .into();
        let changed = || fs::read(&path).ok().as_deref() == Some(br#"{"value":"new"}"#);
        let result =
            apply_cancellable(root, &mut db, files, Sessions::new(), None, changed, |tx| {
                tx.execute("INSERT INTO works(source,id) VALUES('demo','first')", [])?;
                Ok(())
            });
        assert!(matches!(
            result,
            Err(Error::Backup(backup::Error::Cancelled))
        ));
        assert_eq!(fs::read(path).unwrap(), br#"{"value":"old"}"#);
        assert!(!root.join("sources.json").exists());
        assert!(!root.join("backup_restore.json").exists());
        for table in ["works", "restore_checkpoints"] {
            assert_eq!(
                db.query_row(&format!("SELECT count(*) FROM {table}"), [], |r| r
                    .get::<_, i64>(0))
                    .unwrap(),
                0
            );
        }
    }

    #[test]
    fn committed_marker_prevents_an_interrupted_cleanup_from_replaying_files() {
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path();
        let mut db = db();
        let files = [("settings.json".into(), json!({"value":1}))].into();
        let prepared = Prepared::prepare(root, &db, files, Sessions::new(), &|| false).unwrap();
        prepared
            .commit(root, &mut db, None, &|| false, |_| Ok(()))
            .unwrap();
        assert!(root.join("backup_restore.json").is_file());
        fs::write(root.join("settings.json"), br#"{"value":2}"#).unwrap();
        recover(root, &db, None).unwrap();
        assert_eq!(
            fs::read(root.join("settings.json")).unwrap(),
            br#"{"value":2}"#
        );
        assert!(!root.join("backup_restore.json").exists());
    }

    #[test]
    fn unsafe_paths_and_failed_sql_cannot_publish_a_partial_restore() {
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path();
        let mut db = db();
        let files = [("../settings.json".into(), json!({}))].into();
        assert!(matches!(
            apply(
                root,
                &mut db,
                files,
                Sessions::new(),
                None,
                |_| unreachable!()
            ),
            Err(Error::InvalidJournal)
        ));
        let files = [("settings.json".into(), json!({}))].into();
        assert!(apply(root, &mut db, files, Sessions::new(), None, |_| Err(
            backup::Error::Invalid
        ))
        .is_err());
        assert!(!root.join("settings.json").exists());
        assert!(!root.join("backup_restore.json").exists());
    }
}
