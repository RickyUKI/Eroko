use crate::{prepare, Error, ImageAsset, PageFile};
use sha2::{Digest, Sha256};
use std::{
    collections::VecDeque,
    fs,
    io::{Read, Write},
    path::{Path, PathBuf},
    sync::Mutex,
    time::{Duration, Instant, SystemTime},
};
use tokio_util::sync::CancellationToken;

static DISK: Mutex<()> = Mutex::new(());
// Serialize publication and clear, but let cache hits pin an inode while a
// writer scans the tree. Removals only make the estimate conservative.
static WRITER: Mutex<Option<Budget>> = Mutex::new(None);
// Only one tree walk at a time. Concurrent stores can still publish files.
static TRIM: Mutex<()> = Mutex::new(());
struct Budget {
    root: PathBuf,
    bytes: u64,
    measured: Instant,
}
impl Budget {
    fn charge(&mut self, root: &Path, len: u64, limit: u64) -> bool {
        self.bytes = self.bytes.saturating_add(len);
        self.root == root
            && self.bytes <= limit
            && self.measured.elapsed() < Duration::from_secs(60)
    }
}

// Only remember the dimensions of fully validated bytes, never the image
// itself. A corrupted file, replacement or cold start goes through prepare.
struct VerifiedImage {
    digest: Vec<u8>,
    width: u32,
    height: u32,
    format: image::ImageFormat,
}
static VERIFIED: Mutex<VecDeque<VerifiedImage>> = Mutex::new(VecDeque::new());
fn remember(digest: Vec<u8>, asset: &ImageAsset) {
    if let Ok(mut known) = VERIFIED.lock() {
        if known.len() >= 512 {
            known.pop_front();
        }
        known.push_back(VerifiedImage {
            digest,
            width: asset.width,
            height: asset.height,
            format: asset.format,
        });
    }
}
static GENERATION: std::sync::atomic::AtomicU64 = std::sync::atomic::AtomicU64::new(0);
const MAX_IMAGE: u64 = 20 * 1024 * 1024;

/// 只处理应用缓存内归属明确的三个目录和站点目录快照，不跟随链接。
pub fn cache_bytes(cache: &Path, home: bool, clear: bool) -> std::io::Result<u64> {
    use std::io::{Error, ErrorKind};
    use std::sync::atomic::Ordering;
    let mut writer = WRITER.lock().map_err(|_| Error::other("cache_lock"))?;
    let _guard = DISK.lock().map_err(|_| Error::other("cache_lock"))?;
    if clear && !home {
        *writer = None;
        GENERATION.fetch_add(1, Ordering::SeqCst);
        if let Ok(mut known) = VERIFIED.lock() {
            known.clear();
        }
    }
    let root = cache.join("park_cache");
    for parent in [cache, root.as_path()] {
        match fs::symlink_metadata(parent) {
            Ok(meta) if meta.is_dir() => (),
            Err(e) if e.kind() == ErrorKind::NotFound => break,
            Ok(_) => return Err(Error::new(ErrorKind::InvalidData, "cache_root")),
            Err(e) => return Err(e),
        }
    }
    // The Apple catalog can exist before the first cover is cached. Only
    // accept it as a single regular file, never descend into a namesake folder.
    let mut pending = if home {
        vec![
            (root.join("home_metadata"), true),
            (cache.join("eroko-directory-v1.plist"), false),
        ]
    } else {
        vec![
            (root.join("img"), true),
            (root.join("subscription_media"), true),
        ]
    };
    let mut bytes = 0u64;
    while let Some((path, recursive)) = pending.pop() {
        let meta = match fs::symlink_metadata(&path) {
            Ok(meta) => meta,
            Err(e) if e.kind() == ErrorKind::NotFound => continue,
            Err(e) => return Err(e),
        };
        if recursive && meta.is_dir() {
            for entry in fs::read_dir(&path)? {
                pending.push((entry?.path(), true));
            }
        } else if meta.is_file() {
            bytes = bytes.saturating_add(meta.len());
            if clear {
                fs::remove_file(path)?;
            }
        }
    }
    Ok(bytes)
}

#[derive(Clone)]
pub struct ImageCacheEntry {
    root: PathBuf,
    key: String,
    limit: u64,
    generation: u64,
}
impl ImageCacheEntry {
    pub fn new(
        cache: &Path,
        source: &str,
        address: &str,
        cipher: &serde_json::Value,
        limit: u64,
    ) -> Self {
        let identity = if cipher["type"] == "aes-cbc" {
            let key = serde_json::json!(["aes-cbc", cipher["key"], cipher["iv"]]);
            format!("{address}:decrypt:{:x}", Sha256::digest(key.to_string()))
        } else {
            address.to_owned()
        };
        let key = format!(
            "{:x}",
            Sha256::digest(serde_json::json!([source, identity]).to_string())
        );
        Self {
            root: cache.join("park_cache"),
            generation: GENERATION.load(std::sync::atomic::Ordering::SeqCst),
            key,
            limit,
        }
    }
    fn path(&self, create: bool) -> Option<PathBuf> {
        let image = self.root.join("img");
        let bucket = image.join(&self.key[..2]);
        for dir in [&self.root, &image, &bucket] {
            if create && !dir.exists() {
                match fs::create_dir(dir) {
                    Ok(()) => (),
                    Err(e) if e.kind() == std::io::ErrorKind::AlreadyExists => (),
                    Err(_) => return None,
                }
            }
            if !fs::symlink_metadata(dir).ok()?.is_dir() {
                return None;
            }
        }
        let path = bucket.join(&self.key);
        match fs::symlink_metadata(&path) {
            Ok(m) if !m.is_file() => None,
            Ok(_) => Some(path),
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => Some(path),
            _ => None,
        }
    }
    pub fn read(
        &self,
        cache: &Path,
        token: &CancellationToken,
    ) -> Result<Option<ImageAsset>, Error> {
        if token.is_cancelled() {
            return Err(Error::Cancelled);
        }
        if self.limit == 0 {
            return Ok(None);
        }
        // Pin the file under the lock. Copy and decode outside it so other covers can read.
        let f = {
            let _guard = DISK.lock().map_err(|_| Error::Storage)?;
            let Some(path) = self.path(false) else {
                return Ok(None);
            };
            let Ok(f) = fs::File::open(&path) else {
                return Ok(None);
            };
            if !f
                .metadata()
                .is_ok_and(|m| (1..=MAX_IMAGE).contains(&m.len()))
            {
                let _ = fs::remove_file(path);
                return Ok(None);
            }
            f
        };
        let mut snapshot = tempfile::NamedTempFile::new_in(cache).map_err(|_| Error::Storage)?;
        let len = std::io::copy(&mut (&f).take(MAX_IMAGE + 1), &mut snapshot)
            .map_err(|_| Error::Storage)?;
        if !(1..=MAX_IMAGE).contains(&len) {
            return Ok(None);
        }
        if token.is_cancelled() {
            return Err(Error::Cancelled);
        }
        let fingerprint = checksum(snapshot.path())?;
        let known = VERIFIED.lock().ok().and_then(|items| {
            items
                .iter()
                .rev()
                .find(|img| img.digest == fingerprint)
                .map(|img| (img.width, img.height, img.format))
        });
        let file = PageFile::Temporary(snapshot);
        let result = if let Some((width, height, format)) = known {
            Ok(ImageAsset {
                file,
                width,
                height,
                format,
                temporary_bytes: len,
            })
        } else {
            prepare(file, 0, false, cache, token)
        };
        match result {
            Ok(_) if token.is_cancelled() => Err(Error::Cancelled),
            Ok(asset) => {
                if known.is_none() {
                    remember(fingerprint, &asset);
                }
                // Refresh recently viewed covers at most once an hour, only on this inode.
                if f.metadata().and_then(|m| m.modified()).is_ok_and(|stamp| {
                    stamp
                        .elapsed()
                        .is_ok_and(|age| age >= Duration::from_secs(3600))
                }) {
                    let _ = f.set_modified(SystemTime::now());
                }
                Ok(Some(asset))
            }
            Err(Error::Cancelled) => Err(Error::Cancelled),
            Err(_) => {
                self.remove_if(&fingerprint);
                Ok(None)
            }
        }
    }
    pub fn remove_if(&self, digest: &[u8]) {
        let Ok(_guard) = DISK.lock() else { return };
        if let Some(path) = self
            .path(false)
            .filter(|p| checksum(p).is_ok_and(|d| d == digest))
        {
            let _ = fs::remove_file(path);
        }
    }
    pub fn store(&self, bytes: &[u8], token: &CancellationToken) {
        self.store_image(bytes, token, None);
    }

    pub(crate) fn store_image(
        &self,
        bytes: &[u8],
        token: &CancellationToken,
        original: Option<&ImageAsset>,
    ) {
        if bytes.len() as u64 > self.limit || token.is_cancelled() {
            return;
        }
        let Ok(mut writer) = WRITER.lock() else {
            return;
        };
        if self.generation != GENERATION.load(std::sync::atomic::Ordering::SeqCst) {
            return;
        }
        let Some(path) = self.path(true) else { return };
        let Some(parent) = path.parent() else { return };
        let Ok(mut temp) = tempfile::NamedTempFile::new_in(parent) else {
            return;
        };
        if temp.write_all(bytes).is_err() || token.is_cancelled() {
            return;
        }
        {
            let Ok(_guard) = DISK.lock() else { return };
            if temp.persist(path).is_err() {
                return;
            }
        }
        if let Some(asset) = original {
            remember(Sha256::digest(bytes).to_vec(), asset);
        }
        if !writer
            .as_mut()
            .is_some_and(|b| b.charge(&self.root, bytes.len() as u64, self.limit))
        {
            let Ok(_trimming) = TRIM.try_lock() else {
                // A different root or an overflow during a scan needs a fresh estimate.
                *writer = None;
                return;
            };
            *writer = Some(Budget {
                root: self.root.clone(),
                bytes: 0,
                measured: Instant::now(),
            });
            drop(writer);
            let observed = self.trim();
            // Conservatively include stores made during the walk. A concurrent
            // cache clear or root change invalidates the in-flight measurement.
            if let Ok(mut state) = WRITER.lock() {
                if let Some(b) = state.as_mut().filter(|b| b.root == self.root) {
                    b.bytes = b.bytes.saturating_add(observed);
                }
            }
        }
    }
    fn trim(&self) -> u64 {
        let mut images = Vec::new();
        let mut bytes = 0u64;
        let mut media = 0u64;
        for (root, is_image) in [
            (self.root.join("img"), true),
            (self.root.join("subscription_media"), false),
        ] {
            let mut pending = vec![root];
            while let Some(dir) = pending.pop() {
                if !fs::symlink_metadata(&dir).is_ok_and(|m| m.is_dir()) {
                    continue;
                }
                let Ok(entries) = fs::read_dir(dir) else {
                    continue;
                };
                for entry in entries.flatten() {
                    let Ok(kind) = entry.file_type() else {
                        continue;
                    };
                    if kind.is_dir() {
                        pending.push(entry.path());
                        continue;
                    }
                    if !kind.is_file() {
                        continue;
                    }
                    let Ok(m) = entry.metadata() else { continue };
                    if !is_image {
                        media = media.saturating_add(m.len());
                        continue;
                    }
                    let name = entry.file_name();
                    if !name
                        .to_str()
                        .is_some_and(|s| s.len() == 64 && s.bytes().all(|b| b.is_ascii_hexdigit()))
                    {
                        continue;
                    }
                    bytes = bytes.saturating_add(m.len());
                    images.push((
                        m.modified().unwrap_or(SystemTime::UNIX_EPOCH),
                        entry.path(),
                        m.len(),
                    ));
                }
            }
        }
        let budget = self.limit.saturating_sub(media);
        if bytes <= budget {
            return bytes.saturating_add(media);
        }
        images.sort_unstable();
        for (modified, file, len) in images {
            if bytes <= budget / 5 * 4 {
                break;
            }
            let Ok(_guard) = DISK.lock() else { break };
            if self.generation != GENERATION.load(std::sync::atomic::Ordering::SeqCst) {
                break;
            }
            // Don't evict a file refreshed or replaced since the scan.
            if fs::symlink_metadata(&file)
                .is_ok_and(|m| m.is_file() && m.len() == len && m.modified().ok() == Some(modified))
                && fs::remove_file(file).is_ok()
            {
                bytes = bytes.saturating_sub(len)
            }
        }
        bytes.saturating_add(media)
    }
}
pub fn checksum(path: &Path) -> Result<Vec<u8>, Error> {
    let mut f = fs::File::open(path)
        .map_err(|_| Error::Storage)?
        .take(MAX_IMAGE + 1);
    let mut digest = Sha256::new();
    std::io::copy(&mut f, &mut digest).map_err(|_| Error::Storage)?;
    Ok(digest.finalize().to_vec())
}

#[test]
fn catalog_is_a_single_file_even_without_park_cache() {
    let temp = tempfile::tempdir().unwrap();
    let root = temp.path();
    let catalog = root.join("eroko-directory-v1.plist");
    fs::write(&catalog, b"catalog").unwrap();
    assert_eq!(cache_bytes(root, true, false).unwrap(), 7);
    assert_eq!(cache_bytes(root, true, true).unwrap(), 7);
    assert!(!catalog.exists());
    fs::create_dir(&catalog).unwrap();
    let other = catalog.join("not-a-cache");
    fs::write(&other, b"keep").unwrap();
    assert_eq!(cache_bytes(root, true, true).unwrap(), 0);
    assert!(other.is_file());
}

#[cfg(unix)]
#[test]
fn cache_usage_and_clear_never_follow_links() {
    use std::os::unix::fs::symlink;
    let temp = tempfile::tempdir().unwrap();
    let root = temp.path();
    let media = root.join("park_cache/home_metadata");
    fs::create_dir_all(&media).unwrap();
    let outside = tempfile::tempdir().unwrap();
    let keep = outside.path().join("keep");
    fs::write(&keep, b"keep").unwrap();
    let catalog = root.join("eroko-directory-v1.plist");
    symlink(&keep, &catalog).unwrap();
    symlink(outside.path(), media.join("other")).unwrap();
    assert_eq!(cache_bytes(root, true, false).unwrap(), 0);
    assert_eq!(cache_bytes(root, true, true).unwrap(), 0);
    assert!(catalog.is_symlink());
    assert!(media.join("other").is_symlink());
    assert!(keep.is_file());
}

#[test]
fn disk_estimate_rechecks_limits_and_distinguishes_roots() {
    let root = Path::new("a");
    let mut budget = Budget {
        root: root.to_owned(),
        bytes: 4,
        measured: Instant::now(),
    };
    assert!(budget.charge(root, 5, 10));
    assert!(!budget.charge(root, 2, 10));
    assert!(!budget.charge(Path::new("b"), 1, 50));
}

#[test]
fn cache_hit_revalidates_replaced_bytes_and_invalidates_after_clear() {
    let temp = tempfile::tempdir().unwrap();
    let dir = temp.path();
    let token = CancellationToken::new();
    let entry = ImageCacheEntry::new(dir, "test", "image", &serde_json::Value::Null, 4096);
    let mut bytes = std::io::Cursor::new(Vec::new());
    image::DynamicImage::new_rgb8(2, 3)
        .write_to(&mut bytes, image::ImageFormat::Png)
        .unwrap();
    entry.store(bytes.get_ref(), &token);
    for _ in 0..2 {
        let image = entry.read(dir, &token).unwrap().unwrap();
        assert_eq!((image.width, image.height), (2, 3));
    }
    let path = entry.path(false).unwrap();
    fs::write(&path, &bytes.get_ref()[..35]).unwrap();
    assert!(entry.read(dir, &token).unwrap().is_none());
    assert!(!path.exists());
    cache_bytes(dir, false, true).unwrap();
    entry.store(bytes.get_ref(), &token);
    assert!(!path.exists());
}
