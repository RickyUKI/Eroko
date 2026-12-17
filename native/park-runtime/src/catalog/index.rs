//! Index only verified input. Registry bytes are compared on every lookup even
//! when a replacement has the same path, size and timestamp. No account state,
//! network response, or plugin execution session is shared by this cache.
use super::{Error, Installed, Invocation, Registry};
use serde_json::Value;
use std::{
    collections::HashMap,
    fs,
    path::Path,
    sync::{Arc, Mutex, OnceLock, TryLockError},
    time::Duration,
};

#[derive(Default)]
pub(super) struct Index {
    raw: Vec<u8>,
    pub(super) entries: Vec<Installed>,
    first: HashMap<String, usize>,
    active: HashMap<String, usize>,
}

impl Index {
    fn parse(raw: Vec<u8>) -> Result<Self, Error> {
        let registry: Registry = serde_json::from_slice(&raw).map_err(|_| Error::Storage)?;
        let mut entries = registry.sources;
        entries.sort_by_key(|entry| entry.order);
        let mut index = Self {
            raw,
            entries,
            ..Default::default()
        };
        for (position, entry) in index.entries.iter().enumerate() {
            if !crate::source_key(&entry.key) {
                return Err(Error::Config);
            }
            index.first.entry(entry.key.clone()).or_insert(position);
            if entry.enabled != Some(false) {
                index.active.entry(entry.key.clone()).or_insert(position);
            }
        }
        Ok(index)
    }

    pub(super) fn lookup(&self, key: &str, management: bool) -> Result<&Installed, Error> {
        let index = if management {
            &self.first
        } else {
            &self.active
        };
        index
            .get(key)
            .and_then(|&i| self.entries.get(i))
            .ok_or(Error::Config)
    }

    pub(super) fn enabled(&self) -> impl Iterator<Item = &Installed> {
        self.entries
            .iter()
            .filter(|entry| entry.enabled != Some(false))
    }
}

#[derive(Default)]
pub(super) struct RegistryCache(Mutex<Option<Arc<Index>>>);

impl RegistryCache {
    pub(super) fn read(&self, root: &Path) -> Result<Arc<Index>, Error> {
        let raw = match fs::read(root.join("sources.json")) {
            Ok(bytes) => bytes,
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => return Ok(Arc::default()),
            Err(_) => return Err(Error::Storage),
        };
        let mut slot = self.0.lock().map_err(|_| Error::Storage)?;
        if let Some(hit) = slot.as_ref().filter(|cached| cached.raw == raw) {
            return Ok(hit.clone());
        }
        let index = Arc::new(Index::parse(raw)?);
        // Large user registries still work without increasing resident memory.
        if index.raw.len() <= 4 * 1024 * 1024 {
            *slot = Some(index.clone());
        }
        Ok(index)
    }
}

#[derive(Default)]
struct Entry {
    manifest: OnceLock<Value>,
    inspect: Mutex<()>,
}

type Key = (String, String);

#[derive(Default)]
pub(super) struct ManifestCache(Mutex<HashMap<Key, Arc<Entry>>>);

const MAX_MANIFESTS: usize = 256;

impl ManifestCache {
    fn slot(&self, key: Key) -> Result<Arc<Entry>, Error> {
        let mut entries = self.0.lock().map_err(|_| Error::Storage)?;
        if let Some(hit) = entries.get(&key) {
            return Ok(hit.clone());
        }
        if entries.len() >= MAX_MANIFESTS {
            let candidate = entries
                .iter()
                .find(|(_, entry)| Arc::strong_count(entry) == 1)
                .map(|(key, _)| key.clone());
            if let Some(expired) = candidate {
                entries.remove(&expired);
            } else {
                return Ok(Arc::default());
            }
        }
        let entry = Arc::new(Entry::default());
        entries.insert(key, entry.clone());
        Ok(entry)
    }

    pub(super) fn inspect(
        &self,
        key: &str,
        digest: &str,
        call: &Invocation,
        load: impl FnOnce() -> Result<Value, Error>,
    ) -> Result<Value, Error> {
        call.check()?;
        let entry = self.slot((key.to_owned(), digest.to_owned()))?;
        // One cold inspection per key and hash. Neither the global map nor
        // another site's JS runtime is held while waiting for this result.
        let _guard = loop {
            call.check()?;
            if let Some(value) = entry.manifest.get() {
                return Ok(value.clone());
            }
            match entry.inspect.try_lock() {
                Ok(guard) => break guard,
                Err(TryLockError::WouldBlock) => {
                    std::thread::sleep(call.remaining().min(Duration::from_millis(4)))
                }
                Err(TryLockError::Poisoned(_)) => return Err(Error::Storage),
            }
        };
        if let Some(value) = entry.manifest.get() {
            return Ok(value.clone());
        }
        let loaded = load();
        call.check()?;
        let manifest = loaded?;
        let _ = entry.manifest.set(manifest.clone());
        Ok(manifest)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;
    use std::sync::atomic::{AtomicUsize, Ordering};

    fn call() -> Invocation {
        Invocation::new(Duration::from_secs(5))
    }

    #[test]
    fn reuses_identical_bytes_and_never_serves_stale_registry_entries() {
        let dir = tempfile::tempdir().unwrap();
        let cache = RegistryCache::default();
        let path = dir.path().join("sources.json");
        let read = || cache.read(dir.path());
        fs::write(
            &path,
            br#"{"sources":[{"key":"a","enabled":false},{"key":"a","order":2}]}"#,
        )
        .unwrap();
        let first = read().unwrap();
        assert_eq!(first.lookup("a", true).unwrap().order, 0);
        assert_eq!(first.lookup("a", false).unwrap().order, 2);
        assert!(Arc::ptr_eq(&first, &read().unwrap()));
        fs::write(
            &path,
            br#"{"sources":[{"key":"b","enabled":false},{"key":"b","order":2}]}"#,
        )
        .unwrap();
        let next = read().unwrap();
        assert!(!Arc::ptr_eq(&first, &next));
        assert!(next.lookup("a", false).is_err());
        assert_eq!(next.lookup("b", false).unwrap().order, 2);
        fs::write(&path, b"bad").unwrap();
        assert!(matches!(read(), Err(Error::Storage)));
        fs::remove_file(&path).unwrap();
        assert!(read().unwrap().entries.is_empty());
    }

    #[test]
    fn simultaneous_inspections_share_success_and_retry_failures() {
        let cache = ManifestCache::default();
        let calls = AtomicUsize::new(0);
        let start = std::sync::Barrier::new(8);
        std::thread::scope(|scope| {
            for _ in 0..8 {
                scope.spawn(|| {
                    start.wait();
                    let result = cache
                        .inspect("site", "digest", &call(), || {
                            calls.fetch_add(1, Ordering::SeqCst);
                            std::thread::sleep(Duration::from_millis(8));
                            Ok(json!({"demo":1}))
                        })
                        .unwrap();
                    assert_eq!(result["demo"], 1);
                });
            }
        });
        assert_eq!(calls.load(Ordering::SeqCst), 1);
        assert!(cache
            .inspect("site", "changed", &call(), || Err(Error::Script))
            .is_err());
        assert_eq!(
            cache
                .inspect("site", "changed", &call(), || Ok(json!(2)))
                .unwrap(),
            2
        );
        assert_eq!(
            cache
                .inspect("other", "digest", &call(), || Ok(json!(3)))
                .unwrap(),
            3
        );
    }

    #[test]
    fn waiters_keep_their_own_deadline_and_cancellation() {
        let cache = ManifestCache::default();
        let slot = cache.slot(("site".into(), "v1".into())).unwrap();
        let _busy = slot.inspect.lock().unwrap();
        let waiting = Invocation::new(Duration::from_millis(15));
        assert!(matches!(
            cache.inspect("site", "v1", &waiting, || unreachable!()),
            Err(Error::Timeout)
        ));
        let cancelled = call();
        cancelled.cancel();
        assert!(matches!(
            cache.inspect("site", "v1", &cancelled, || unreachable!()),
            Err(Error::Cancelled)
        ));
        assert_eq!(
            cache
                .inspect("site", "v2", &call(), || Ok(json!(7)))
                .unwrap(),
            7
        );
    }
}
