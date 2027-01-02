use crate::{BrowserTransport, Error, Invocation, NativeHost, SourceRuntime};
mod index;
mod install;
mod settings;
mod warm;

// Leave room for Rust / native frames around the 2 MiB QuickJS stack limit.
const SOURCE_STACK_BYTES: usize = 4 * 1024 * 1024;
pub use install::{release, PluginPreview};
use park_net::{Sessions, Transport};
use serde::Deserialize;
use serde_json::Value;
use sha2::{Digest, Sha256};
use std::{
    collections::HashMap,
    fs,
    path::{Path, PathBuf},
    rc::Rc,
    sync::{Arc, Mutex, Weak},
    time::Duration,
};

#[derive(Clone, Deserialize)]
pub struct Installed {
    pub key: String,
    #[serde(default)]
    pub order: i64,
    #[serde(default)]
    pub sha256: String,
    #[serde(default, rename = "installGeneration")]
    pub install_generation: Option<String>,
    #[serde(default, rename = "categoryOverride")]
    pub category_override: Option<String>,
    pub enabled: Option<bool>,
}
#[derive(Deserialize)]
struct Registry {
    sources: Vec<Installed>,
}
pub struct SourceCatalog {
    root: PathBuf,
    polyfills: Arc<str>,
    sessions: Arc<Sessions>,
    transport: Arc<Transport>,
    browser: Option<Arc<dyn BrowserTransport>>,
    writers: Mutex<HashMap<String, Weak<Mutex<()>>>>,
    registry: index::RegistryCache,
    manifests: index::ManifestCache,
    warm: warm::WarmPool,
}

struct VerifiedScript {
    text: String,
    digest: String,
}

impl VerifiedScript {
    fn source(&self) -> &str {
        self.text.trim_start_matches('\u{feff}')
    }
}

fn read_script(root: &Path, key: &str, digest: &str) -> Result<VerifiedScript, Error> {
    if !crate::source_key(key) {
        return Err(Error::Config);
    }
    if root
        .join(format!("source_install_{key}.json"))
        .try_exists()
        .map_err(|_| Error::Storage)?
    {
        return Err(Error::Storage);
    }
    let directory = root.join("sources");
    let path = directory.join(format!("{key}.js"));
    if fs::symlink_metadata(&directory)
        .map_err(|_| Error::Storage)?
        .file_type()
        .is_symlink()
        || !fs::symlink_metadata(&path)
            .map_err(|_| Error::Storage)?
            .is_file()
    {
        return Err(Error::Storage);
    }
    let raw = fs::read(&path).map_err(|_| Error::Storage)?;
    let file_hash = format!("{:x}", Sha256::digest(&raw));
    if !digest.is_empty() && !digest.eq_ignore_ascii_case(&file_hash) {
        return Err(Error::Config);
    }
    let text = String::from_utf8(raw).map_err(|_| Error::Script)?;
    // The registry binds the original bytes. Runtime identities historically
    // exclude a UTF-8 BOM, so only that uncommon case needs a second hash.
    let source = text.trim_start_matches('\u{feff}');
    let digest = if source.len() == text.len() {
        file_hash
    } else {
        format!("{:x}", Sha256::digest(source.as_bytes()))
    };
    Ok(VerifiedScript { text, digest })
}

pub fn installed_manifest(
    root: &Path,
    key: &str,
    digest: &str,
    polyfills: &str,
    call: Invocation,
) -> Result<Value, Error> {
    let script = read_script(root, key, digest)?;
    SourceRuntime::inspect(key, script.source(), polyfills, call)
}
impl SourceCatalog {
    pub fn new(
        root: &Path,
        polyfills: String,
        sessions: Arc<Sessions>,
        transport: Arc<Transport>,
    ) -> Self {
        Self {
            root: root.to_owned(),
            polyfills: polyfills.into(),
            sessions,
            transport,
            browser: None,
            writers: Mutex::default(),
            registry: Default::default(),
            manifests: Default::default(),
            warm: warm::WarmPool::default(),
        }
    }
    pub fn new_with_browser(
        root: &Path,
        polyfills: String,
        sessions: Arc<Sessions>,
        transport: Arc<Transport>,
        browser: Arc<dyn BrowserTransport>,
    ) -> Self {
        Self {
            root: root.to_owned(),
            polyfills: polyfills.into(),
            sessions,
            transport,
            browser: Some(browser),
            writers: Mutex::default(),
            registry: Default::default(),
            manifests: Default::default(),
            warm: warm::WarmPool::default(),
        }
    }
    fn inspect_script_cached(
        &self,
        key: &str,
        script: &VerifiedScript,
        call: Invocation,
    ) -> Result<Value, Error> {
        self.manifests.inspect(key, &script.digest, &call, || {
            SourceRuntime::inspect(key, script.source(), &self.polyfills, call.clone())
        })
    }
    pub fn source_user_agent(&self, key: &str) -> Result<Option<String>, Error> {
        if !crate::source_key(key) {
            return Err(Error::Config);
        }
        let state = crate::SourceState::open(&self.root, key)?;
        Ok(state.snapshot()["settings"]["siteUserAgent"]
            .as_str()
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(str::to_owned))
    }
    fn entry(&self, key: &str, management: bool) -> Result<Installed, Error> {
        self.registry
            .read(&self.root)?
            .lookup(key, management)
            .cloned()
    }
    pub fn installed(&self) -> Result<Vec<Installed>, Error> {
        Ok(self.registry.read(&self.root)?.enabled().cloned().collect())
    }
    pub fn management_manifest(&self, key: &str, call: Invocation) -> Result<Value, Error> {
        let _gate = self.lock(false, &call)?;
        let entry = self.entry(key, true)?;
        let script = read_script(&self.root, key, &entry.sha256)?;
        let mut manifest = self.inspect_script_cached(key, &script, call)?;
        if let Some(category) = entry.category_override {
            manifest["category"] = Value::String(category);
        }
        Ok(manifest)
    }
    pub fn library_source_kinds(
        &self,
        keys: &[String],
        call: Invocation,
    ) -> Result<HashMap<String, String>, Error> {
        let _gate = self.lock(false, &call)?;
        let wanted: std::collections::HashSet<_> = keys.iter().collect();
        let mut kinds = HashMap::new();
        let index = self.registry.read(&self.root)?;
        for entry in index
            .entries
            .iter()
            .filter(|entry| wanted.contains(&entry.key))
        {
            let script = read_script(&self.root, &entry.key, &entry.sha256)?;
            let manifest = self.inspect_script_cached(&entry.key, &script, call.clone())?;
            if let Some(kind) = manifest["type"].as_str() {
                kinds.insert(entry.key.clone(), kind.to_owned());
            }
        }
        Ok(kinds)
    }
    /// Read one ordered registry snapshot under the restore/install gate. The
    /// projection runs on workers and must not re-enter the catalog. Each site
    /// gets an independent deadline and shares the host cancellation signal.
    pub fn map_discovery<T: Send + Sync>(
        &self,
        budget: impl Fn() -> Invocation + Sync,
        project: impl Fn(&Installed, Option<&Value>) -> T + Sync,
    ) -> Result<Vec<T>, Error> {
        let gate = match self.lock(false, &budget()) {
            Ok(gate) => gate,
            Err(Error::Cancelled) => return Err(Error::Cancelled),
            Err(_) => {
                // Recovery or a pending install must never execute scripts.
                // Preserve the previous per-site unavailable representation.
                return self
                    .installed()?
                    .iter()
                    .map(|entry| {
                        budget().check()?;
                        Ok(project(entry, None))
                    })
                    .collect();
            }
        };
        let index = self.registry.read(&self.root)?;
        let entries: Vec<_> = index.enabled().collect();
        let rows = ordered_discovery(entries.len(), |position| {
            let entry = entries[position];
            let trusted = index.lookup(&entry.key, false)?;
            let call = budget();
            call.check()?;
            let inspected = read_script(&self.root, &entry.key, &trusted.sha256)
                .and_then(|script| self.inspect_script_cached(&entry.key, &script, call.clone()));
            // A QuickJS interrupt can surface as a generic script error.
            if matches!(call.check(), Err(Error::Cancelled))
                || matches!(inspected, Err(Error::Cancelled))
            {
                return Err(Error::Cancelled);
            }
            Ok(project(entry, inspected.as_ref().ok()))
        })?;
        drop(gate);
        budget().check()?;
        Ok(rows)
    }

    pub fn manifest(&self, key: &str, call: Invocation) -> Result<Value, Error> {
        self.manifest_with_digest(key, call).map(|pair| pair.0)
    }
    pub fn manifest_with_digest(
        &self,
        key: &str,
        call: Invocation,
    ) -> Result<(Value, String), Error> {
        self.manifest_entry(key, call)
            .map(|(manifest, digest, _)| (manifest, digest))
    }
    /// The feed cache identity and manifest must use the same registration.
    pub fn manifest_entry(
        &self,
        key: &str,
        call: Invocation,
    ) -> Result<(Value, String, Installed), Error> {
        let _gate = self.lock(false, &call)?;
        let entry = self.entry(key, false)?;
        let bytes = read_script(&self.root, key, &entry.sha256)?;
        let manifest = self.inspect_script_cached(key, &bytes, call)?;
        Ok((manifest, bytes.digest, entry))
    }
    pub fn invoke(
        &self,
        key: &str,
        method: &str,
        args: &[Value],
        call: Invocation,
    ) -> Result<(Value, Value), Error> {
        self.invoke_installed(key, method, args, call, None)
    }

    /// 显式操作可以绑定到用户预览时的脚本，更新后的脚本需要重新展示操作。
    pub fn invoke_installed(
        &self,
        key: &str,
        method: &str,
        args: &[Value],
        call: Invocation,
        expected_digest: Option<&str>,
    ) -> Result<(Value, Value), Error> {
        let (manifest, response, _) =
            self.invoke_identified(key, method, args, call, expected_digest)?;
        Ok((manifest, response))
    }

    pub fn invoke_identified(
        &self,
        key: &str,
        method: &str,
        args: &[Value],
        call: Invocation,
        expected_digest: Option<&str>,
    ) -> Result<(Value, Value, String), Error> {
        self.run_method(key, method, args, call, expected_digest, None)
    }

    pub fn set_managed_account(
        &self,
        key: &str,
        enabled: bool,
        call: Invocation,
    ) -> Result<Value, Error> {
        let (_, result, _) =
            self.run_method(key, "account.enableManaged", &[], call, None, Some(enabled))?;
        Ok(result)
    }

    fn run_method(
        &self,
        key: &str,
        method: &str,
        args: &[Value],
        call: Invocation,
        expected_digest: Option<&str>,
        managed: Option<bool>,
    ) -> Result<(Value, Value, String), Error> {
        call.check()?;
        let _restore = self.lock(managed.is_some() || method == "account.logout", &call)?;
        if !crate::source_key(key) {
            return Err(Error::Config);
        }
        let gate = {
            let mut writers = self.writers.lock().map_err(|_| Error::Storage)?;
            writers.retain(|_, gate| gate.strong_count() > 0);
            if let Some(g) = writers.get(key).and_then(Weak::upgrade) {
                g
            } else {
                let g = Arc::new(Mutex::new(()));
                writers.insert(key.into(), Arc::downgrade(&g));
                g
            }
        };
        let _exclusive = loop {
            call.check()?;
            match gate.try_lock() {
                Ok(g) => break g,
                Err(std::sync::TryLockError::WouldBlock) => {
                    std::thread::sleep(Duration::from_millis(8))
                }
                Err(_) => return Err(Error::Storage),
            }
        };
        let source = self.entry(key, false)?;
        let bytes = read_script(&self.root, key, &source.sha256)?;
        let manifest = self.inspect_script_cached(key, &bytes, call.clone())?;
        let digest = if source.sha256.is_empty() {
            bytes.digest.clone()
        } else {
            source.sha256.clone()
        };
        if expected_digest.is_some_and(|expected| !expected.eq_ignore_ascii_case(&digest)) {
            return Err(Error::Config);
        }
        let script = bytes.source();
        if method == "account.enableManaged" {
            let enabled = managed.ok_or(Error::Unsupported)?;
            if manifest["account"]["managedAccount"] != true {
                return Err(Error::Unsupported);
            }
            let mut state = crate::SourceState::open(&self.root, key)?;
            if enabled && !state.snapshot()["data"]["credentials"].is_null() {
                return Err(Error::Config);
            }
            state.set_option("managedAccount", enabled.into(), &call)?;
            self.warm.invalidate(key);
            if !enabled {
                return Ok((
                    manifest,
                    serde_json::json!({"ok":true,"value":null}),
                    digest,
                ));
            }
        }
        let generation = source
            .install_generation
            .clone()
            .or_else(|| Some(source.sha256.clone()));
        let spec = warm::WarmSpec {
            digest: digest.clone(),
            generation: generation.clone(),
            has_browser: self.browser.is_some(),
        };
        let open = || warm::OpenSpec {
            root: self.root.clone(),
            key: key.to_owned(),
            domains: park_storage::cookies::declared_domains(&manifest),
            chat_domains: manifest["chat"]["domains"].clone(),
            confirmation: manifest["network"]["confirmation"].clone(),
            sessions: self.sessions.clone(),
            transport: self.transport.clone(),
            generation,
            browser: self.browser.clone(),
            polyfills: self.polyfills.clone(),
            script: script.to_owned(),
        };
        let require_account =
            manifest["account"]["required"] == true && !method.starts_with("account.");
        let mut call = call;
        if !source.sha256.is_empty() && call.read_scope.is_some() {
            call.installed_digest = Some(Arc::from(digest.as_str()));
        }
        let result = self
            .warm
            .invoke(key, spec, open, method, args, require_account, &call)?;
        if result["ok"] == true {
            let partition = || self.sessions.partition(key, park_net::Purpose::Source);
            match method {
                "account.logout" => {
                    partition()?.clear()?;
                    if manifest["account"]["managedAccount"] == true {
                        let mut state = crate::SourceState::open(&self.root, key)?;
                        if state.snapshot()["settings"]["managedAccount"] == true {
                            state.set_option("managedAccount", false.into(), &call)?;
                        }
                    }
                    self.warm.invalidate(key);
                }
                "account.login" => {
                    partition()?.login_completed()?;
                    self.warm.invalidate(key);
                }
                "account.enableManaged" => {
                    partition()?.invalidate()?;
                    self.warm.invalidate(key);
                }
                _ => {}
            }
        }
        Ok((manifest, result, digest))
    }
}

// Each inspection still acquires a global EngineLease and uses an isolated
// NoCapabilities runtime. Bound this pass to half the global lease capacity.
const DISCOVERY_WORKERS: usize = 3;

fn ordered_discovery<T: Send + Sync>(
    count: usize,
    inspect: impl Fn(usize) -> Result<T, Error> + Sync,
) -> Result<Vec<T>, Error> {
    use std::sync::{
        atomic::{AtomicUsize, Ordering},
        OnceLock,
    };
    use std::thread;

    let workers = thread::available_parallelism()
        .map_or(1, usize::from)
        .min(DISCOVERY_WORKERS)
        .min(count);
    if workers <= 1 {
        return (0..count).map(inspect).collect();
    }

    let output: Vec<_> = (0..count).map(|_| OnceLock::new()).collect();
    let next = AtomicUsize::new(0);
    let drain = || loop {
        let index = next.fetch_add(1, Ordering::Relaxed);
        let Some(slot) = output.get(index) else {
            return Ok(());
        };
        slot.set(inspect(index)?).map_err(|_| Error::Storage)?;
    };
    thread::scope(|scope| {
        // The calling thread also drains the queue. If the OS refuses a new
        // thread, the remaining workers can still complete all entries.
        let workers: Vec<_> = (1..workers)
            .filter_map(|_| {
                thread::Builder::new()
                    .name("park-discovery".into())
                    .stack_size(SOURCE_STACK_BYTES)
                    .spawn_scoped(scope, &drain)
                    .ok()
            })
            .collect();
        let mut result = drain();
        for worker in workers {
            result = result.and(worker.join().unwrap_or(Err(Error::Storage)));
        }
        result
    })?;
    output
        .into_iter()
        .map(|slot| slot.into_inner().ok_or(Error::Storage))
        .collect()
}

#[cfg(test)]
mod tests {
    use super::*;

    fn test_catalog(root: &Path) -> SourceCatalog {
        let sessions = Arc::new(Sessions::new(root));
        let transport = Arc::new(Transport::new(None, Transport::public_roots()).unwrap());
        SourceCatalog::new(root, crate::test_polyfills(), sessions, transport)
    }

    fn call() -> Invocation {
        Invocation::new(Duration::from_secs(10))
    }

    fn site_name(entry: &Installed, manifest: Option<&Value>) -> (String, Option<String>) {
        (
            entry.key.clone(),
            manifest.and_then(|m| m["name"].as_str().map(str::to_owned)),
        )
    }

    fn script(key: &str, name: &str) -> String {
        format!(
            r#"Park.register({{
            key:'{key}', name:'{name}', version:'0.0.1', homepage:'https://example.com/',
            domains:['example.com'], feeds:[{{key:'f',label:'Feed'}}], async feed(){{}}
        }});"#
        )
    }

    #[test]
    fn bundled_sync_checks_manifest_and_keeps_existing_user_data() {
        park_storage::privacy::install(vec![7; 32]).unwrap();
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path();
        let catalog = test_catalog(root);
        let index = |version: &str| {
            serde_json::json!({"sources":[{
                "key":"demo","version":version,"file":"demo.js","minAppVersion":"0.9.0"
            }]})
        };
        let demo = |version: &str| {
            script("demo", "Demo").replace(
                "version:'0.0.1'",
                &format!("version:'{version}',minAppVersion:'0.9.0'"),
            )
        };
        let sync = |version: &str, source: &str, api, host| {
            catalog
                .sync_bundled(
                    &index(version),
                    |_| Some(source.as_bytes().to_vec()),
                    api,
                    host,
                    &call(),
                )
                .unwrap();
        };
        sync("0.0.9", &demo("0.0.9"), 2, "0.9.0");
        let registry = root.join("sources.json");
        let file = root.join("sources/demo.js");
        let mut expected = catalog.management(&call()).unwrap();
        let row = &mut expected["sources"][0];
        row["installGeneration"] = "1234".into(); // restored via Update All
        row["categoryOverride"] = "custom".into();
        row["order"] = 42.into();
        fs::write(&registry, expected.to_string()).unwrap();
        let state = root.join("source_state_demo.json");
        let data = park_storage::privacy::encode(
            &state,
            br#"{"settings":{"demo":true},"data":{"session":"demo"}}"#,
        )
        .unwrap();
        fs::write(&state, &data).unwrap();
        let next = demo("0.0.10");
        for (v, js, api, host) in [
            ("0.0.8", demo("0.0.8"), 2, "0.9.0"),
            (
                "0.0.10",
                next.replace("key:'demo'", "key:'other'"),
                2,
                "0.9.0",
            ),
            ("0.0.10", "invalid javascript".to_owned(), 2, "0.9.0"),
            ("0.0.10", demo("0.0.11"), 2, "0.9.0"),
            ("0.0.10", next.clone(), 1, "0.9.0"),
            ("0.0.10", next.clone(), 2, "0.8.9"),
            ("0.0.10", next.replace("0.9.0", "1.0.0"), 2, "0.9.0"),
        ] {
            sync(v, &js, api, host);
            assert_eq!(catalog.management(&call()).unwrap(), expected);
            assert_eq!(fs::read_to_string(&file).unwrap(), demo("0.0.9"));
        }
        sync("0.0.10", &next, 2, "0.9.0");
        let row = &mut expected["sources"][0];
        row["version"] = "0.0.10".into();
        row["sha256"] = format!("{:x}", Sha256::digest(&next)).into();
        row.as_object_mut().unwrap().remove("installGeneration");
        assert_eq!(catalog.management(&call()).unwrap(), expected);
        assert_eq!(fs::read_to_string(&file).unwrap(), next);
        assert_eq!(fs::read(&state).unwrap(), data);
        assert!(!park_storage::plugins::pending(root).unwrap());
        catalog
            .sync_bundled(&index("0.0.10"), |_| unreachable!(), 2, "0.9.0", &call())
            .unwrap();
    }

    #[test]
    fn online_install_obeys_activation_and_only_newer_compatible_bundles_replace_it() {
        park_storage::privacy::install(vec![7; 32]).unwrap();
        let temp = tempfile::tempdir().unwrap();
        let root = temp.path();
        let catalog = test_catalog(root);
        let source = |version: &str| {
            script("demo", "Demo").replace("version:'0.0.1'", &format!(
                "version:'{version}',minAppVersion:'0.9.0',async init(){{throw Error('unexpected setup')}}"
            )).into_bytes()
        };
        let sync = |version: &str, host: &str| {
            let index = serde_json::json!({"sources":[{
                "key":"demo","version":version,"file":"demo.js","minAppVersion":"0.9.0"
            }]});
            catalog
                .sync_bundled(&index, |_| Some(source(version)), 2, host, &call())
                .unwrap();
        };
        sync("0.0.8", "0.9.0");
        let install = || {
            let preview = catalog
                .preview(
                    source("0.0.9"),
                    "https://example.org/demo.js".into(),
                    None,
                    2,
                    "0.9.0",
                    call(),
                )
                .unwrap();
            catalog.install(&preview, "official", None, call())
        };
        // This fixture throws in init. It must fail when active and pass when disabled.
        assert!(install().is_err());
        park_storage::plugins::set_enabled(root, "demo", false).unwrap();
        install().unwrap();
        let installed = catalog.management(&call()).unwrap();
        assert_eq!(installed["sources"][0]["origin"], "official");
        for (version, host) in [("0.0.8", "0.9.0"), ("0.0.9", "0.9.0"), ("0.0.10", "0.8.0")] {
            sync(version, host);
            assert_eq!(catalog.management(&call()).unwrap(), installed);
        }
        sync("0.0.10", "0.9.0");
        let after = catalog.management(&call()).unwrap();
        let row = &after["sources"][0];
        assert_eq!(row["version"], "0.0.10");
        assert_eq!(row["origin"], "builtin");
        assert_eq!(row["url"], "");
        assert_eq!(row["enabled"], false);
        assert_eq!(
            fs::read(root.join("sources/demo.js")).unwrap(),
            source("0.0.10")
        );
        assert!(install().is_err());
    }

    #[test]
    fn discovery_enforces_registry_order_enabled_flags_and_file_identity() {
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path();
        fs::create_dir(root.join("sources")).unwrap();
        let catalog = test_catalog(root);
        let beta = script("beta", "Beta");
        let path = root.join("sources/beta.js");
        let register = |expected: &str| {
            let digest = format!("{:X}", Sha256::digest(expected));
            let registry = serde_json::json!({"sources":[
                {"key":"beta","order":3,"sha256":digest},
                {"key":"disabled","enabled":false,"order":0},
                {"key":"missing","order":1},
                {"key":"alpha","order":1}
            ]});
            fs::write(root.join("sources.json"), registry.to_string()).unwrap();
        };
        fs::write(&path, &beta).unwrap();
        fs::write(root.join("sources/alpha.js"), script("alpha", "Alpha")).unwrap();
        register(&beta);
        let scan = || catalog.map_discovery(call, site_name).unwrap();
        assert_eq!(
            scan(),
            vec![
                ("missing".into(), None),
                ("alpha".into(), Some("Alpha".into())),
                ("beta".into(), Some("Beta".into()))
            ]
        );
        let updated = script("beta", "Next");
        let bom = format!("\u{feff}{updated}");
        fs::write(&path, &bom).unwrap();
        assert_eq!(
            scan()[2].1,
            None,
            "old cache cannot authorize a changed script"
        );
        register(&bom);
        assert_eq!(scan()[2].1.as_deref(), Some("Next"));
        let (_, digest) = catalog.manifest_with_digest("beta", call()).unwrap();
        assert_eq!(digest, format!("{:x}", Sha256::digest(&updated)));
        fs::write(root.join("source_install_beta.json"), "{}").unwrap();
        assert!(scan().iter().all(|(_, name)| name.is_none()));
    }

    #[test]
    fn discovery_cancelled_mid_pass_never_returns_partial_rows() {
        let dir = tempfile::tempdir().unwrap();
        let catalog = test_catalog(dir.path());
        let entries: Vec<_> = (0..102)
            .map(|n| serde_json::json!({"key":format!("demo{n}")}))
            .collect();
        fs::write(
            dir.path().join("sources.json"),
            serde_json::json!({"sources":entries}).to_string(),
        )
        .unwrap();
        let request = call();
        let result = catalog.map_discovery(|| request.clone(), |_, _| request.cancel());
        assert!(matches!(result, Err(Error::Cancelled)));
        assert!(matches!(
            catalog.map_discovery(|| request.clone(), site_name),
            Err(Error::Cancelled)
        ));
    }

    #[test]
    fn scheduler_is_bounded_and_output_order_is_stable() {
        use std::sync::atomic::{AtomicUsize, Ordering::SeqCst};
        let active = AtomicUsize::new(0);
        let peak = AtomicUsize::new(0);
        let rows = ordered_discovery(102, |index| {
            peak.fetch_max(1 + active.fetch_add(1, SeqCst), SeqCst);
            if index % 5 == 0 {
                std::thread::sleep(Duration::from_millis(1));
            }
            active.fetch_sub(1, SeqCst);
            Ok(index)
        })
        .unwrap();
        assert!((1..=DISCOVERY_WORKERS).contains(&peak.load(SeqCst)));
        assert_eq!(active.load(SeqCst), 0);
        assert_eq!(rows, (0..102).collect::<Vec<_>>());
    }

    #[test]
    #[ignore = "requires generated Apple source assets; compares two cold catalogs"]
    fn discovery_bundled_parity() {
        use std::time::Instant;
        let assets =
            Path::new(env!("CARGO_MANIFEST_DIR")).join("../../clients/apple/Generated/ParkSources");
        let mut registry: Value =
            serde_json::from_slice(&fs::read(assets.join("index.json")).unwrap()).unwrap();
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path();
        fs::create_dir(root.join("sources")).unwrap();
        for entry in registry["sources"].as_array_mut().unwrap() {
            let key = entry["key"].as_str().unwrap();
            assert!(crate::source_key(key));
            let file = format!("{key}.js");
            let bytes = fs::read(assets.join(&file)).unwrap();
            entry["sha256"] = format!("{:x}", Sha256::digest(&bytes)).into();
            fs::write(root.join("sources").join(file), bytes).unwrap();
        }
        fs::write(root.join("sources.json"), registry.to_string()).unwrap();
        let baseline = test_catalog(root);
        let optimized = test_catalog(root);
        let start = Instant::now();
        let expected: Vec<_> = baseline
            .installed()
            .unwrap()
            .into_iter()
            .map(|entry| {
                let manifest = baseline.manifest(&entry.key, call()).unwrap();
                (entry.key, manifest)
            })
            .collect();
        let serial = start.elapsed();
        let scan = || {
            optimized
                .map_discovery(call, |entry, manifest| {
                    (entry.key.clone(), manifest.unwrap().clone())
                })
                .unwrap()
        };
        let start = Instant::now();
        let actual = scan();
        let cold = start.elapsed();
        assert_eq!(actual, expected);
        let start = Instant::now();
        let cached = scan();
        let warm = start.elapsed();
        assert_eq!(cached, expected);
        eprintln!(
            "{} sites: serial {serial:?}, batch {cold:?}, cached {warm:?}",
            actual.len()
        );
    }

    #[derive(Default)]
    struct Gate(Mutex<Vec<Value>>, std::sync::atomic::AtomicBool);
    impl BrowserTransport for Gate {
        fn request(&self, _: &str, input: Value, _: &Invocation) -> Result<Value, Error> {
            let result = match input["playbackWork"].as_str() {
                Some(work @ ("ordinary" | "handoff")) => serde_json::json!({
                    "status":200, "url":input["url"], "bodyBase64":"T0s=",
                    "verifiedPlayback":work == "handoff"
                }),
                _ => {
                    serde_json::json!({"status":403, "url":input["url"], "confirmationRequired":true, "bodyBase64":""})
                }
            };
            self.0.lock().unwrap().push(input);
            if self.1.swap(false, std::sync::atomic::Ordering::Relaxed) {
                return Err(Error::Connection);
            }
            Ok(result)
        }
    }
    fn challenge_catalog(
        root: &Path,
        key: &str,
        script: &str,
    ) -> (SourceCatalog, String, Arc<Gate>) {
        park_storage::privacy::install(vec![7; 32]).unwrap();
        let digest = format!("{:x}", Sha256::digest(script.as_bytes()));
        fs::create_dir_all(root.join("sources")).unwrap();
        fs::write(root.join(format!("sources/{key}.js")), script).unwrap();
        fs::write(
            root.join("sources.json"),
            serde_json::json!({"sources":[{"key":key,"enabled":true,"sha256":digest}]}).to_string(),
        )
        .unwrap();
        let gate = Arc::new(Gate::default());
        let mut catalog = test_catalog(root);
        catalog.browser = Some(gate.clone());
        (catalog, digest, gate)
    }

    #[test]
    fn browser_callback_identity_comes_from_the_original_invocation() {
        let directory = tempfile::tempdir().unwrap();
        let script = r#"Park.register({
            key:'demo', name:'Demo', version:'0.0.1', homepage:'https://example.com/',
            domains:['example.com', 'example.org'], network:{mode:'auto'},
            feeds:[{key:'browser',label:'Browser'},{key:'auto',label:'Auto'}],
            async feed(mode) {return this.http.get('https://example.com/42', {mode})},
            async detail(id) {return this.http.get(
                id==='api' ? 'https://api.example.com/42' : id==='external' ? 'https://example.org/42' : 'https://example.com/42', {
                mode:'browser',
                detailWork:'forged', playbackWork:'forged', browserPartition:'forged', verifiedPartition:'forged',
                headers:id==='custom' ? {'X-Demo':'demo'} :
                    id==='legacy' ? {'User-Agent':'Mozilla/5.0', Referer:'https://example.com/'} : {}
            })},
            async videos() {return this.http.get('https://example.com/42', {mode:'browser',playbackWork:'forged'})}
        });"#;
        let (catalog, digest, gate) = challenge_catalog(directory.path(), "demo", script);
        let page = url::Url::parse("https://example.com/42").unwrap();
        let window = catalog
            .manual_read_window("demo", &digest, &page, &call())
            .unwrap();
        assert!(window.browser_partition().is_none());
        let read = |method, work: &str, scope: Arc<park_net::ReadScope>| {
            catalog
                .invoke(
                    "demo",
                    method,
                    &[work.into()],
                    call().with_read_scope(scope),
                )
                .unwrap();
            let mut calls = gate.0.lock().unwrap();
            assert_eq!(calls.len(), 1, "{method} {work}");
            calls.pop().unwrap()
        };
        let detail = Arc::new(park_net::ReadScope::observe());
        let payload = read("detail", "42", detail.clone());
        let ticket = Arc::new(detail.replay(&page).unwrap());
        let grant = window.with_browser_partition(&digest, &ticket);
        let key = grant.browser_partition().unwrap();
        assert_eq!(payload["browserPartition"], key);
        assert!(payload["verifiedPartition"].is_null());
        assert_eq!(payload["detailWork"], "42");
        assert!(payload["playbackWork"].is_null());
        let api = read("detail", "api", Arc::new(park_net::ReadScope::observe()));
        assert_ne!(api["browserPartition"].as_str().unwrap(), key);
        grant.finish_verification(&page, &[], "Demo-UA").unwrap();
        let retry = read("detail", "42", ticket.clone());
        assert_eq!(retry["verifiedPartition"], key);
        assert_eq!(retry["syncVerifiedSession"], true);
        assert_eq!(retry["redirect"], "error");
        for flag in [
            "allowChallenge",
            "allowConfirmation",
            "allowDocument",
            "foregroundRecovery",
        ] {
            assert_eq!(retry[flag], false);
        }
        for field in ["browserPartition", "detailWork", "playbackWork"] {
            assert!(retry[field].is_null());
        }
        // Simulate the browser leg of a failed auto request. The next auto
        // invocation must use just one verified GET, even on 403 or disconnect.
        for offline in [false, true] {
            let trace = Arc::new(park_net::ReadScope::observe());
            read("feed", "browser", trace.clone());
            let resume = Arc::new(trace.replay(&page).unwrap());
            catalog
                .manual_read_window("demo", &digest, &page, &call())
                .unwrap()
                .with_browser_partition(&digest, &resume)
                .finish_verification(&page, &[], "Demo-UA")
                .unwrap();
            assert!(resume.has_verified_read(&page, key));
            gate.1.store(offline, std::sync::atomic::Ordering::Relaxed);
            let auto = read("feed", "auto", resume);
            assert_eq!(auto["verifiedPartition"], key);
            assert!(auto["browserPartition"].is_null());
        }
        let playback = Arc::new(park_net::ReadScope::observe_single_get());
        let payload = read("videos", "42", playback.clone());
        assert_eq!(payload["browserPartition"], key);
        assert_eq!(payload["playbackWork"], "42");
        assert!(payload["detailWork"].is_null());
        assert!(playback.playback_challenge(&page));
        assert!(!playback.playback_challenge(&page.join("/43").unwrap()));
        // A missing first HLS playlist may refresh an ordinary URL. It must
        // not reopen a consumed player selection, or disable a later retry.
        for (work, refresh) in [("ordinary", true), ("handoff", false), ("ordinary", true)] {
            let trace = Arc::new(park_net::ReadScope::observe_single_get());
            read("videos", work, trace.clone());
            assert_eq!(trace.replay(&page).is_some(), refresh);
        }
        for payload in [
            read("detail", "42", ticket),
            read("videos", "42", Arc::new(playback.replay(&page).unwrap())),
            read("detail", "custom", Arc::new(park_net::ReadScope::observe())),
            read("detail", "legacy", Arc::new(park_net::ReadScope::observe())),
            read(
                "detail",
                "external",
                Arc::new(park_net::ReadScope::observe()),
            ),
        ] {
            assert!(payload["browserPartition"].is_null());
            assert!(payload["verifiedPartition"].is_null());
            assert!(payload["detailWork"].is_null());
            assert!(payload["playbackWork"].is_null());
        }
    }

    #[test]
    fn manual_listing_refresh_revalidates_only_the_requested_first_page() {
        let directory = tempfile::tempdir().unwrap();
        let (catalog, _, gate) = challenge_catalog(
            directory.path(),
            "konachan",
            include_str!("../../../assets/sources/konachan.js"),
        );
        for (method, request, expected) in [
            ("feed", serde_json::json!({"page":1,"refresh":true}), true),
            ("feed", serde_json::json!({"page":1}), false),
            (
                "search",
                serde_json::json!({"page":1,"keyword":"sky","refresh":true}),
                true,
            ),
            ("feed", serde_json::json!({"page":2,"refresh":true}), false),
        ] {
            let mut args = vec![request];
            if method == "feed" {
                args.insert(0, "latest".into());
            }
            catalog.invoke("konachan", method, &args, call()).unwrap();
            let mut calls = gate.0.lock().unwrap();
            assert_eq!(calls.len(), 1);
            let payload = calls.pop().unwrap();
            assert_eq!(payload["refreshListing"] == true, expected);
            assert!(!payload["url"].as_str().unwrap().contains("refresh"));
        }
    }

    #[test]
    fn konachan_consumes_the_visible_post_list_without_another_request() {
        let directory = tempfile::tempdir().unwrap();
        let (mut catalog, digest, gate) = challenge_catalog(
            directory.path(),
            "konachan",
            include_str!("../../../assets/sources/konachan.js"),
        );
        // The live plugin uses auto mode. Neither a native trip nor a
        // second browser request can produce the result in this test.
        let offline = url::Url::parse("http://127.0.0.1:1").unwrap();
        catalog.transport =
            Arc::new(Transport::new(Some(offline), Transport::public_roots()).unwrap());
        let page =
            url::Url::parse("https://konachan.com/post.json?tags=order%3Aid_desc&limit=20&page=1")
                .unwrap();
        let window = catalog
            .manual_read_window("konachan", &digest, &page, &call())
            .unwrap();
        let session = catalog
            .sessions
            .partition("konachan", park_net::Purpose::Source)
            .unwrap();
        let trace = park_net::ReadScope::observe();
        trace
            .browser_read(&page, &http::Method::GET, false, &session)
            .unwrap();
        let key = session.browser_partition(&digest, &page).unwrap();
        trace.note_listing_challenge(&page, Some(&key));
        let ticket = Arc::new(trace.replay(&page).unwrap());
        let grant = window.with_browser_partition(&digest, &ticket);
        assert_eq!(grant.browser_partition(), Some(key.as_str()));
        let posts = serde_json::json!([{
            "id": 42, "tags": "sky scenic", "rating": "s", "width": 600, "height": 300,
            "preview_url": "https://konachan.com/data/preview/demo.jpg",
            "file_url": "https://konachan.com/image/42/demo.png"
        }]);
        assert!(ticket.stage_verified_listing(&page, posts.to_string()));
        let (_, response) = catalog
            .invoke(
                "konachan",
                "feed",
                &["latest".into(), serde_json::json!({"page": 1})],
                call().with_read_scope(ticket.clone()),
            )
            .unwrap();
        assert_eq!(response["value"]["items"][0]["id"], "42", "{response}");
        assert!(ticket.take_verified_listing(&page).is_none());
        let (_, detail) = catalog
            .invoke("konachan", "detail", &["42".into()], call())
            .unwrap();
        assert_eq!(detail["value"]["id"], "42", "{detail}");
        let (_, chapter) = catalog
            .invoke("konachan", "chapter", &["42".into(), "_".into()], call())
            .unwrap();
        assert_eq!(chapter["value"]["pages"][0]["url"], posts[0]["file_url"]);
        assert!(gate.0.lock().unwrap().is_empty());
    }

    #[test]
    fn iwara_uses_the_api_origin_for_detail_and_playback() {
        let directory = tempfile::tempdir().unwrap();
        let (catalog, digest, gate) = challenge_catalog(
            directory.path(),
            "iwara",
            include_str!("../../../assets/sources/iwara.js"),
        );
        let page = url::Url::parse("https://api.iwara.tv/video/12345678").unwrap();
        let web = url::Url::parse("https://www.iwara.tv/video/12345678").unwrap();
        let window = |target| {
            catalog
                .manual_read_window("iwara", &digest, target, &call())
                .unwrap()
        };
        let read = |method, scope| {
            catalog
                .invoke(
                    "iwara",
                    method,
                    &["12345678".into()],
                    call().with_read_scope(scope),
                )
                .unwrap();
            gate.0.lock().unwrap().pop().unwrap()
        };
        let trace = Arc::new(park_net::ReadScope::observe());
        let detail = read("detail", trace.clone());
        assert_eq!(detail["url"], page.as_str());
        assert_eq!(detail["origin"], "https://api.iwara.tv/");
        assert_eq!(detail["detailWork"], "12345678");
        assert!(trace.replay(&web).is_none());
        let ticket = Arc::new(trace.replay(&page).unwrap());
        assert!(ticket.can_stage_verified_listing(&page));
        assert!(!ticket.can_stage_verified_listing(&web));
        assert!(window(&web)
            .with_browser_partition(&digest, &ticket)
            .browser_partition()
            .is_none());
        let grant = window(&page).with_browser_partition(&digest, &ticket);
        let key = grant.browser_partition().unwrap();
        assert_eq!(detail["browserPartition"], key);
        grant.finish_verification(&page, &[], "Demo-UA").unwrap();
        let retry = read("detail", ticket);
        assert_eq!(retry["verifiedPartition"], key);
        assert!(retry["browserPartition"].is_null() && retry["detailWork"].is_null());
        let trace = Arc::new(park_net::ReadScope::observe_single_get());
        let video = read("videos", trace.clone());
        assert_eq!(video["url"], page.as_str());
        assert_eq!(video["playbackWork"], "12345678");
        assert_eq!(video["browserPartition"], key);
        assert!(trace.playback_challenge(&page));
        assert!(!trace.playback_challenge(&web));
    }

    #[test]
    fn login_before_first_call_preserves_window_session_until_logout() {
        park_storage::privacy::install(vec![7; 32]).unwrap();
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path().join("park");
        fs::create_dir_all(root.join("sources")).unwrap();
        let script = r#"Park.register({
            key:'demo', name:'Demo', version:'0.0.1', homepage:'https://example.com/',
            domains:['example.com'], feeds:[{key:'f',label:'Feed'}], async feed(){},
            account:{ type:'cookies', loginUrl:'https://www.example.com/login',
                cookieUrl:'https://www.example.com/', fields:[],
                async login(){return {name:'Demo'}}, async logout(){return true} }
        });"#;
        let digest = format!("{:x}", Sha256::digest(script.as_bytes()));
        fs::write(root.join("sources/demo.js"), script).unwrap();
        fs::write(
            root.join("sources.json"),
            serde_json::json!({"sources":[{
                "key":"demo","enabled":true,"sha256":digest,"installGeneration":"one"
            }]})
            .to_string(),
        )
        .unwrap();
        let catalog = test_catalog(&root);
        let address = url::Url::parse("https://www.example.com/login").unwrap();
        let grant = catalog.site_window("demo", &address, true, call()).unwrap();
        grant
            .finish_verification(
                &address,
                &["demo=sample; Domain=.example.com; Path=/; Secure".into()],
                "Demo-UA",
            )
            .unwrap();
        let (_, login) = catalog
            .invoke("demo", "account.login", &[], call())
            .unwrap();
        assert_eq!(login["ok"], true);
        assert!(!grant.active());
        let session = catalog
            .sessions
            .partition("demo", park_net::Purpose::Source)
            .unwrap();
        assert_eq!(
            session.browser_user_agent(&address).unwrap().as_deref(),
            Some("Demo-UA")
        );
        let verification = catalog
            .manual_read_window("demo", &digest, &address, &call())
            .unwrap();
        assert_eq!(verification.seed().unwrap().len(), 1);
        assert!(!verification.allowed(&url::Url::parse("https://example.com/").unwrap()));
        let (_, logout) = catalog
            .invoke("demo", "account.logout", &[], call())
            .unwrap();
        assert_eq!(logout["ok"], true);
        assert!(!verification.active());
        assert!(session.browser_user_agent(&address).unwrap().is_none());
        assert!(session
            .browser_seed(&["example.com".into()])
            .unwrap()
            .is_empty());
    }

    #[test]
    fn reuses_warm_runtime_for_in_memory_session_and_invalidates_on_option_change() {
        // 切换选项会持久化站点状态，演示目录也需要配置设备密钥。
        park_storage::privacy::install(vec![7; 32]).unwrap();
        let dir = tempfile::tempdir().unwrap();
        let park_root = dir.path().join("park");
        fs::create_dir_all(park_root.join("sources")).unwrap();
        let script = r#"Park.register({
            key: 'warmtest', name: 'Warm Test', version: '0.0.1',
            homepage: 'https://example.com/', domains: ['example.com'],
            settings: [{ key: 'mode', label: 'Mode', type: 'text', default: 'a' }],
            feeds: [{ key: 'f', label: 'F' }],
            sessions: new Map(),
            async feed(_, req) {
                if (req && req.token) {
                    const hit = this.sessions.get(req.token);
                    if (!hit) throw Park.error('CONFIG', 'session lost');
                    return { items: [{ id: hit, title: hit }], page: 2, hasNext: false };
                }
                this.sessions.set('tok1', 'kept:' + (this.config.mode || 'none'));
                return { items: [{ id: '1', title: 'first' }], page: 1, hasNext: true, next: { token: 'tok1' } };
            }
        });"#;
        let digest = format!("{:x}", Sha256::digest(script.as_bytes()));
        fs::write(park_root.join("sources/warmtest.js"), script).unwrap();
        fs::write(
            park_root.join("sources.json"),
            serde_json::json!({"sources":[{"key":"warmtest","order":0,"enabled":true,"sha256":digest}]}).to_string(),
        )
        .unwrap();

        let polyfills = crate::test_polyfills();
        let sessions = Arc::new(Sessions::new(&park_root));
        let transport = Arc::new(Transport::new(None, Transport::public_roots()).unwrap());
        let catalog = SourceCatalog::new(&park_root, polyfills, sessions, transport);
        let call = || Invocation::new(Duration::from_secs(10));

        let (_, r1) = catalog
            .invoke(
                "warmtest",
                "feed",
                &[serde_json::json!("f"), serde_json::json!({})],
                call(),
            )
            .unwrap();
        assert_eq!(r1["ok"], true, "feed1 failed: {r1}");

        let (_, r2) = catalog
            .invoke(
                "warmtest",
                "feed",
                &[serde_json::json!("f"), serde_json::json!({"token":"tok1"})],
                call(),
            )
            .unwrap();
        assert_eq!(r2["ok"], true, "warm feed2 failed: {r2}");
        assert_eq!(r2["value"]["items"][0]["id"], "kept:a");

        catalog
            .source_options(
                "warmtest",
                Some(("mode", Value::String("b".into()))),
                false,
                call(),
            )
            .unwrap();
        let (_, r3) = catalog
            .invoke(
                "warmtest",
                "feed",
                &[serde_json::json!("f"), serde_json::json!({"token":"tok1"})],
                call(),
            )
            .unwrap();
        assert_eq!(r3["ok"], false);
        assert_eq!(r3["error"]["code"], "CONFIG");

        let (_, r4) = catalog
            .invoke(
                "warmtest",
                "feed",
                &[serde_json::json!("f"), serde_json::json!({})],
                call(),
            )
            .unwrap();
        assert_eq!(r4["ok"], true);
        let (_, r5) = catalog
            .invoke(
                "warmtest",
                "feed",
                &[serde_json::json!("f"), serde_json::json!({"token":"tok1"})],
                call(),
            )
            .unwrap();
        assert_eq!(r5["value"]["items"][0]["id"], "kept:b");
    }
}
