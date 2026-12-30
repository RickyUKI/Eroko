use crate::{ProgressStore, StorageError};
use park_storage::game_downloads::directory as game_directory;
use serde_json::Value;
use std::{collections::HashMap, fs, io, path::Path};

#[derive(uniffi::Record)]
pub struct StorageUsage {
    pub home_cache: u64,
    pub media_cache: u64,
    pub database: u64,
    pub backups: u64,
    pub downloads: HashMap<String, u64>,
    pub unavailable: u32,
}

fn file_bytes(root: &Path) -> Result<u64, StorageError> {
    let mut pending = vec![root.to_path_buf()];
    let mut bytes = 0u64;
    while let Some(path) = pending.pop() {
        let meta = match fs::symlink_metadata(&path) {
            Ok(meta) => meta,
            Err(e) if e.kind() == io::ErrorKind::NotFound => continue,
            Err(_) => return Err(StorageError::IoFailure),
        };
        if meta.is_dir() {
            for entry in fs::read_dir(path).map_err(|_| StorageError::IoFailure)? {
                pending.push(entry.map_err(|_| StorageError::IoFailure)?.path());
            }
        } else if meta.is_file() {
            bytes = bytes.saturating_add(meta.len());
        }
    }
    Ok(bytes)
}

fn records(path: &Path) -> Result<Vec<Value>, StorageError> {
    match fs::symlink_metadata(path) {
        Ok(meta) if meta.is_file() => {
            serde_json::from_reader(fs::File::open(path).map_err(|_| StorageError::IoFailure)?)
                .map_err(|_| StorageError::InvalidDownload)
        }
        Err(e) if e.kind() == io::ErrorKind::NotFound => Ok(vec![]),
        _ => Err(StorageError::IoFailure),
    }
}

#[uniffi::export]
impl ProgressStore {
    /// Settings only needs the selected cache. Do not scan backups, query
    /// the download database or parse unrelated recording manifests here.
    pub fn storage_cache_bytes(
        &self,
        cache_directory: String,
        home: bool,
    ) -> Result<u64, StorageError> {
        park_media::image_disk::cache_bytes(Path::new(&cache_directory), home, false)
            .map_err(|_| StorageError::IoFailure)
    }

    pub fn storage_usage(
        &self,
        cache_directory: String,
        backup_directory: String,
    ) -> Result<StorageUsage, StorageError> {
        let mut result = StorageUsage {
            home_cache: self.storage_cache_bytes(cache_directory.clone(), true)?,
            media_cache: self.storage_cache_bytes(cache_directory, false)?,
            database: 0,
            backups: file_bytes(Path::new(&backup_directory))?,
            downloads: HashMap::new(),
            unavailable: 0,
        };
        for name in ["park.db", "park.db-wal", "park.db-shm"] {
            result.database += file_bytes(&self.root.join(name))?;
        }
        let snapshot = {
            let db = self.lock()?;
            park_storage::downloads::DirectorySnapshot::read(&db)?
        };
        let mut dirs = snapshot.for_usage();
        for row in records(&self.root.join("game_downloads.json"))? {
            dirs.push((
                row["item"]["source"]
                    .as_str()
                    .unwrap_or_default()
                    .to_owned(),
                game_directory(&row),
            ));
        }
        for row in records(&self.root.join("recordings.json"))? {
            let dir = row["id"]
                .as_str()
                .and_then(|id| park_storage::recordings::directory(&self.root, id).ok());
            dirs.push((
                row["item"]["source"]
                    .as_str()
                    .unwrap_or_default()
                    .to_owned(),
                dir,
            ));
        }
        for (source, dir) in dirs {
            if let Some(bytes) = dir.and_then(|dir| file_bytes(&dir).ok()) {
                *result.downloads.entry(source).or_default() += bytes;
            } else {
                result.unavailable += 1;
            }
        }
        Ok(result)
    }

    pub fn clear_storage_cache(
        &self,
        cache_directory: String,
        home: bool,
    ) -> Result<(), StorageError> {
        park_media::image_disk::cache_bytes(Path::new(&cache_directory), home, true)
            .map(|_| ())
            .map_err(|_| StorageError::IoFailure)
    }

    pub fn delete_finished_downloads(
        &self,
        source: String,
        work: String,
        chapters: Vec<String>,
    ) -> Result<u64, StorageError> {
        let mut db = self.lock()?;
        Ok(park_storage::downloads::delete_finished_chapters(
            &mut db, &source, &work, &chapters,
        )?)
    }

    pub fn delete_read_downloads(&self) -> Result<u64, StorageError> {
        let mut db = self.lock()?;
        Ok(park_storage::downloads::delete_read(&mut db)?)
    }
}

#[test]
fn storage_cache_bytes_measures_only_the_selected_clearable_files() {
    park_storage::privacy::install(vec![7; 32]).unwrap();
    let support = tempfile::tempdir().unwrap();
    let store = ProgressStore::open_library(support.path().to_string_lossy().into_owned()).unwrap();
    // Cache settings must work even if unrelated storage records are corrupt.
    fs::write(store.root.join("recordings.json"), b"invalid").unwrap();
    let dir = support.path().join("SiteCache");
    let path = || dir.to_string_lossy().into_owned();
    let usage = |home| store.storage_cache_bytes(path(), home).unwrap();
    let clear = |home| store.clear_storage_cache(path(), home).unwrap();
    assert_eq!(usage(true), 0);
    assert_eq!(usage(false), 0);
    for (name, size) in [
        ("eroko-directory-v1.plist", 11),
        ("park_cache/home_metadata/site/first", 7),
        ("park_cache/img/ab/cover", 23),
        ("park_cache/subscription_media/clip", 5),
        ("park_cache/unknown/file", 31),
        ("downloads/book/page", 19),
    ] {
        let file = dir.join(name);
        fs::create_dir_all(file.parent().unwrap()).unwrap();
        fs::write(file, vec![0; size]).unwrap();
    }
    assert_eq!((usage(true), usage(false)), (18, 28));
    clear(true);
    assert_eq!((usage(true), usage(false)), (0, 28));
    clear(false);
    assert_eq!((usage(true), usage(false)), (0, 0));
    clear(true);
    clear(false);
    assert!(dir.join("park_cache/unknown/file").is_file());
    assert!(dir.join("downloads/book/page").is_file());
    assert!(store.root.join("park.db").is_file());
}
