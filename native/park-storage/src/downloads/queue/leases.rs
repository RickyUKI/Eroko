//! Cross-process download quotas. The queue lock protects the snapshot and
//! publication of a lease. Each worker holds only its own file during transfer.
use super::*;
use fs2::FileExt;
use std::fs::{File, OpenOptions};
use tempfile::NamedTempFile;

pub struct DownloadSlot {
    _lease: NamedTempFile,
}

#[derive(Default)]
pub struct ActiveDownloads(BTreeSet<String>);

fn owner(source: &str, work: &str) -> String {
    format!("{}-{}", hash(source), hash(work))
}

struct Queue {
    dir: PathBuf,
    _gate: File,
    workers: ActiveDownloads,
}

impl Queue {
    fn open(root: &Path, exclusive: bool) -> Result<Option<Self>> {
        let dir = root.join("download_workers");
        if exclusive {
            fs::create_dir_all(&dir).map_err(|_| Error::Unavailable)?;
        }
        match fs::symlink_metadata(&dir) {
            Ok(meta) if meta.is_dir() => (),
            Ok(_) => return Err(Error::Invalid),
            Err(e) if !exclusive && e.kind() == std::io::ErrorKind::NotFound => return Ok(None),
            Err(_) => return Err(Error::Unavailable),
        }
        let path = dir.join("queue.lock");
        match fs::symlink_metadata(&path) {
            Ok(meta) if meta.is_file() => (),
            Ok(_) => return Err(Error::Invalid),
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => {
                if !exclusive {
                    return Ok(None);
                }
            }
            Err(_) => return Err(Error::Unavailable),
        }
        let gate = OpenOptions::new()
            .read(true)
            .write(exclusive)
            .create(exclusive)
            .truncate(false)
            .open(path)
            .map_err(|_| Error::Unavailable)?;
        if exclusive {
            FileExt::lock_exclusive(&gate)
        } else {
            FileExt::lock_shared(&gate)
        }
        .map_err(|_| Error::Unavailable)?;
        let mut workers = ActiveDownloads::default();
        for entry in fs::read_dir(&dir).map_err(|_| Error::Unavailable)? {
            let entry = entry.map_err(|_| Error::Unavailable)?;
            let file_name = entry.file_name();
            let Some(name) = file_name.to_str().and_then(|s| s.strip_prefix("active-")) else {
                continue;
            };
            if !entry.file_type().map_err(|_| Error::Unavailable)?.is_file() {
                return Err(Error::Invalid);
            }
            let path = entry.path();
            let file = match OpenOptions::new().read(true).write(exclusive).open(&path) {
                Ok(file) => file,
                Err(e) if e.kind() == std::io::ErrorKind::NotFound => continue,
                Err(_) => return Err(Error::Unavailable),
            };
            if crate::recovery::try_lock_file(&file, exclusive).map_err(|_| Error::Unavailable)? {
                drop(file);
                if exclusive {
                    let _ = fs::remove_file(path);
                }
                continue;
            }
            let (identity, _) = name.rsplit_once('-').ok_or(Error::Invalid)?;
            if !identity.contains('-') {
                return Err(Error::Invalid);
            }
            workers.0.insert(identity.to_owned());
        }
        Ok(Some(Self {
            dir,
            _gate: gate,
            workers,
        }))
    }
}

impl ActiveDownloads {
    pub fn read(root: &Path) -> Result<Self> {
        Ok(Queue::open(root, false)?
            .map(|queue| queue.workers)
            .unwrap_or_default())
    }
    pub fn contains(&self, source: &str, work: &str) -> bool {
        !self.0.is_empty() && self.0.contains(&owner(source, work))
    }
    fn permits(&self, identity: &str, site_limit: usize, work_limit: usize) -> bool {
        if self.0.contains(identity) {
            return false;
        }
        let Some((site, _)) = identity.split_once('-') else {
            return false;
        };
        let mut sites = BTreeSet::new();
        let mut tasks = 0;
        for worker in &self.0 {
            if let Some((source, _)) = worker.split_once('-') {
                sites.insert(source);
                tasks += usize::from(site == source);
            }
        }
        tasks < work_limit.clamp(1, 8) && (tasks > 0 || sites.len() < site_limit.clamp(1, 8))
    }
}

impl DownloadSlot {
    pub fn acquire(
        root: &Path,
        source: &str,
        work: &str,
        site_limit: usize,
        work_limit: usize,
    ) -> Result<Option<Self>> {
        let queue = Queue::open(root, true)?.ok_or(Error::Unavailable)?;
        let identity = owner(source, work);
        if !queue.workers.permits(&identity, site_limit, work_limit) {
            return Ok(None);
        }
        let lease = tempfile::Builder::new()
            .prefix(&format!("active-{identity}-"))
            .tempfile_in(&queue.dir)
            .map_err(|_| Error::Unavailable)?;
        FileExt::lock_exclusive(lease.as_file()).map_err(|_| Error::Unavailable)?;
        Ok(Some(Self { _lease: lease }))
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn shared_quotas_and_stale_leases() -> Result<()> {
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path();
        let acquire = |site, work| DownloadSlot::acquire(root, site, work, 1, 2);
        assert!(!ActiveDownloads::read(root)?.contains("demo", "one"));
        let first = acquire("demo", "one")?.unwrap();
        assert!(acquire("demo", "one")?.is_none());
        let second = acquire("demo", "two")?.unwrap();
        assert!(acquire("demo", "three")?.is_none());
        assert!(acquire("other", "one")?.is_none());
        assert!(ActiveDownloads::read(root)?.contains("demo", "two"));
        drop(first);
        assert!(acquire("other", "one")?.is_none());
        drop(second);
        let stale = root.join("download_workers/active-old-worker-file");
        fs::write(&stale, b"").unwrap();
        assert!(ActiveDownloads::read(root)?.0.is_empty());
        assert!(stale.exists());
        assert!(acquire("other", "one")?.is_some());
        assert!(!stale.exists());
        Ok(())
    }
}
