use super::*;
use park_net::Purpose;
use park_storage::{
    plugins::{registry, InstallJournal},
    recovery::RecoveryBrowser,
};
use serde_json::json;

pub fn release(input: &str) -> Result<[u64; 3], Error> {
    let mut parts = input.split('.');
    let mut numbers = [0; 3];
    for n in &mut numbers {
        let text = parts.next().ok_or(Error::Config)?;
        if text.is_empty()
            || !text.bytes().all(|b| b.is_ascii_digit())
            || text.len() > 1 && text.starts_with('0')
        {
            return Err(Error::Config);
        }
        *n = text.parse().map_err(|_| Error::Config)?;
    }
    if parts.next().is_some() {
        return Err(Error::Config);
    }
    Ok(numbers)
}
pub struct PluginPreview {
    pub manifest: Value,
    pub sha256: String,
    pub url: String,
    pub repository_url: Option<String>,
    pub existing: Option<Value>,
    code: String,
}
impl PluginPreview {
    /// A direct update has already downloaded this exact script to read its
    /// manifest. Transfer its storage to the pending offer without copying.
    pub fn into_script(self) -> Vec<u8> {
        self.code.into_bytes()
    }
}

fn domains(manifest: &Value) -> Vec<String> {
    park_storage::cookies::declared_domains(manifest)
}
impl SourceCatalog {
    fn document_session(&self, entry: &Installed) -> Result<park_net::Session, Error> {
        let state = crate::SourceState::open(&self.root, &entry.key)?;
        crate::native_host::source_session(
            &self.root,
            &entry.key,
            &self.sessions,
            &state,
            Some(entry.install_generation.as_deref().unwrap_or(&entry.sha256)),
        )
    }

    pub fn site_window(
        &self,
        key: &str,
        address: &url::Url,
        login: bool,
        call: Invocation,
    ) -> Result<park_net::SiteWindow, Error> {
        let _lock = self.lock(false, &call)?;
        let entry = self.entry(key, false)?;
        if entry.sha256.is_empty() {
            return Err(Error::Config);
        }
        let bytes = read_script(&self.root, key, &entry.sha256)?;
        let manifest = self.inspect_script_cached(key, &bytes, call)?;
        if login
            && manifest["account"]["loginUrl"]
                .as_str()
                .and_then(|raw| url::Url::parse(raw).ok())
                .as_ref()
                != Some(address)
        {
            return Err(Error::Config);
        }
        let window = self
            .document_session(&entry)?
            .site_window(domains(&manifest), login)?;
        if !window.allowed(address) {
            return Err(Error::Config);
        }
        let window = if key == "porn91" && !login {
            window.with_original_91_partition(address, &entry.sha256)
        } else {
            window
        };
        Ok(window.with_transport(&self.transport))
    }

    pub fn manual_read_window(
        &self,
        key: &str,
        digest: &str,
        address: &url::Url,
        call: &Invocation,
    ) -> Result<park_net::SiteWindow, Error> {
        let _lock = self.lock(false, call)?;
        let entry = self.entry(key, false)?;
        if digest.is_empty() || entry.sha256 != digest || !park_net::public_https(address) {
            return Err(Error::Config);
        }
        let bytes = read_script(&self.root, key, digest)?;
        let manifest = self.inspect_script_cached(key, &bytes, call.clone())?;
        self.warm.invalidate(key);
        Ok(self
            .document_session(&entry)?
            .verification_window(address, domains(&manifest))?
            .with_transport(&self.transport))
    }

    pub fn clear_site_cookies(
        &self,
        key: &str,
        browser: &dyn RecoveryBrowser,
        call: Invocation,
    ) -> Result<(), Error> {
        let _lock = self.lock(true, &call)?;
        let list = registry(&self.root).map_err(|_| Error::Storage)?;
        let row = list["sources"]
            .as_array()
            .and_then(|rows| rows.iter().find(|row| row["key"] == key))
            .ok_or(Error::Config)?;
        let manifest = installed_manifest(
            &self.root,
            key,
            row["sha256"].as_str().unwrap_or(""),
            &self.polyfills,
            call.clone(),
        )?;
        call.check()?;
        self.sessions
            .partition(key, Purpose::Source)?
            .invalidate()?;
        self.warm.invalidate(key);
        park_storage::backup::clear_site_cookies(&self.root, key, domains(&manifest), browser)
            .map_err(|_| Error::Storage)
    }
    pub fn move_site(
        &self,
        key: &str,
        anchor: &str,
        after: bool,
        call: &Invocation,
    ) -> Result<(), Error> {
        let _lock = self.lock(true, call)?;
        park_storage::plugins::order_sources(&self.root, |rows| {
            let locate = |key: &str| {
                rows.iter()
                    .position(|r| r["key"] == key)
                    .ok_or(park_storage::recovery::Error::InvalidJournal)
            };
            let from = locate(key)?;
            let to = locate(anchor)?;
            if from == to {
                return Ok(());
            }
            let row = rows.remove(from);
            rows.insert(to - usize::from(from < to) + usize::from(after), row);
            Ok(())
        })
        .map_err(|_| Error::Storage)
    }

    pub fn reset_order(&self, bundled: &[String], call: &Invocation) -> Result<(), Error> {
        let _lock = self.lock(true, call)?;
        let positions: HashMap<_, _> = bundled
            .iter()
            .enumerate()
            .map(|(i, k)| (k.as_str(), i))
            .collect();
        park_storage::plugins::order_sources(&self.root, |rows| {
            rows.sort_by_key(|r| {
                positions
                    .get(r["key"].as_str().unwrap_or(""))
                    .copied()
                    .unwrap_or(usize::MAX)
            });
            Ok(())
        })
        .map_err(|_| Error::Storage)
    }

    pub fn set_enabled(&self, key: &str, enabled: bool, call: &Invocation) -> Result<(), Error> {
        let _lock = self.lock(true, call)?;
        self.warm.invalidate(key);
        park_storage::plugins::set_enabled(&self.root, key, enabled).map_err(|_| Error::Storage)
    }
    pub fn edit_sites(
        &self,
        keys: &[String],
        action: &str,
        category: Option<&str>,
        call: &Invocation,
    ) -> Result<(), Error> {
        let selected: std::collections::HashSet<_> = keys.iter().map(String::as_str).collect();
        if selected.is_empty()
            || !matches!(action, "enable" | "disable" | "first" | "last" | "category")
        {
            return Err(Error::Config);
        }
        let _lock = self.lock(true, call)?;
        park_storage::plugins::order_sources(&self.root, |rows| {
            let chosen = |row: &Value| selected.contains(row["key"].as_str().unwrap_or_default());
            if rows.iter().filter(|row| chosen(row)).count() != selected.len() {
                return Err(park_storage::recovery::Error::InvalidJournal);
            }
            match action {
                "first" | "last" => rows.sort_by_key(|row| chosen(row) == (action == "last")),
                "category" => {
                    for row in rows.iter_mut().filter(|row| chosen(row)) {
                        if let Some(category) = category {
                            row["categoryOverride"] = json!(category);
                        } else if let Some(object) = row.as_object_mut() {
                            object.remove("categoryOverride");
                        }
                    }
                }
                _ => {
                    for row in rows.iter_mut().filter(|row| chosen(row)) {
                        row["enabled"] = json!(action == "enable");
                    }
                }
            }
            Ok(())
        })
        .map_err(|_| Error::Storage)?;
        for key in keys {
            self.warm.invalidate(key);
        }
        Ok(())
    }
    pub fn link_repository(
        &self,
        expected: &[Value],
        address: &str,
        call: &Invocation,
    ) -> Result<(), Error> {
        let _lock = self.lock(true, call)?;
        park_storage::plugins::order_sources(&self.root, |rows| {
            for old in expected {
                let row = rows
                    .iter_mut()
                    .find(|row| **row == *old)
                    .ok_or(park_storage::recovery::Error::InvalidJournal)?;
                row["repositoryUrl"] = json!(address);
            }
            Ok(())
        })
        .map_err(|_| Error::Storage)
    }
    pub fn seed(
        &self,
        index: &Value,
        asset: impl FnMut(&str) -> Option<Vec<u8>>,
        call: &Invocation,
    ) -> Result<(), Error> {
        let _lock = self.lock(true, call)?;
        self.warm.invalidate_all();
        park_storage::plugins::seed(&self.root, index, asset).map_err(|_| Error::Storage)
    }
    /// Inspect changed scripts without granting network, storage or account capabilities.
    pub fn sync_bundled(
        &self,
        index: &Value,
        asset: impl FnMut(&str) -> Option<Vec<u8>>,
        api: u64,
        app: &str,
        call: &Invocation,
    ) -> Result<(), Error> {
        let host = release(app)?;
        let _lock = self.lock(true, call)?;
        self.warm.invalidate_all();
        let validate = |old: &Value, entry: &Value, bytes: &[u8]| -> Result<bool, Error> {
            call.check()?;
            let version = |v: &Value| release(v.as_str().ok_or(Error::Config)?);
            if version(&old["version"])? >= version(&entry["version"])?
                || version(&entry["minAppVersion"])? > host
            {
                return Ok(false);
            }
            let key = entry["key"].as_str().ok_or(Error::Config)?;
            let script = std::str::from_utf8(bytes).map_err(|_| Error::Script)?;
            let manifest = SourceRuntime::inspect(
                key,
                script.trim_start_matches('\u{feff}'),
                &self.polyfills,
                call.clone(),
            )?;
            Ok(manifest["key"] == key
                && manifest["version"] == entry["version"]
                && manifest["apiVersion"] == api
                && manifest["minAppVersion"] == entry["minAppVersion"])
        };
        park_storage::plugins::seed_with_updates(&self.root, index, asset, |old, entry, bytes| {
            validate(old, entry, bytes).unwrap_or(false)
        })
        .map_err(|_| Error::Storage)?;
        call.check()
    }
    pub(super) fn lock(&self, exclusive: bool, call: &Invocation) -> Result<fs::File, Error> {
        let file = park_storage::recovery::gate_file(&self.root).map_err(|_| Error::Storage)?;
        loop {
            call.check()?;
            match park_storage::recovery::try_lock_file(&file, exclusive) {
                Ok(true) => {
                    if self
                        .root
                        .join("backup_restore.json")
                        .try_exists()
                        .map_err(|_| Error::Storage)?
                        || park_storage::plugins::pending(&self.root).map_err(|_| Error::Storage)?
                    {
                        return Err(Error::Storage);
                    }
                    return Ok(file);
                }
                Ok(false) => std::thread::sleep(Duration::from_millis(8)),
                Err(_) => return Err(Error::Storage),
            }
        }
    }
    pub fn management(&self, call: &Invocation) -> Result<Value, Error> {
        let _lock = self.lock(false, call)?;
        registry(&self.root).map_err(|_| Error::Storage)
    }
    pub fn preview(
        &self,
        bytes: Vec<u8>,
        url: String,
        expected: Option<&str>,
        api: u64,
        app: &str,
        call: Invocation,
    ) -> Result<PluginPreview, Error> {
        if bytes.is_empty() || bytes.len() > 4 * 1024 * 1024 {
            return Err(Error::Config);
        }
        let sha256 = format!("{:x}", Sha256::digest(&bytes));
        if expected.is_some_and(|v| !sha256.eq_ignore_ascii_case(v)) {
            return Err(Error::Config);
        }
        let code = String::from_utf8(bytes).map_err(|_| Error::Script)?;
        let manifest = SourceRuntime::inspect_script(
            None,
            code.trim_start_matches('\u{feff}'),
            &self.polyfills,
            call.clone(),
        )?;
        if manifest["apiVersion"].as_u64() != Some(api)
            || release(manifest["minAppVersion"].as_str().ok_or(Error::Config)?)? > release(app)?
        {
            return Err(Error::Unsupported);
        }
        release(manifest["version"].as_str().ok_or(Error::Config)?)?;
        let list = self.management(&call)?;
        let existing = list["sources"]
            .as_array()
            .unwrap()
            .iter()
            .find(|s| s["key"] == manifest["key"])
            .cloned();
        Ok(PluginPreview {
            manifest,
            sha256,
            url,
            repository_url: None,
            existing,
            code,
        })
    }
    pub fn install(
        &self,
        preview: &PluginPreview,
        origin: &str,
        browser: Option<&dyn RecoveryBrowser>,
        call: Invocation,
    ) -> Result<(), Error> {
        let key = preview.manifest["key"].as_str().ok_or(Error::Config)?;
        let snapshot = {
            let _lock = self.lock(false, &call)?;
            InstallJournal::capture(&self.root, key).map_err(|_| Error::Storage)?
        };
        if snapshot.source != preview.existing {
            return Err(Error::Config);
        }
        if origin == "official" {
            let old = snapshot.source.as_ref().ok_or(Error::Config)?;
            if !park_storage::plugins::is_official(old)
                || release(old["version"].as_str().ok_or(Error::Config)?)?
                    >= release(preview.manifest["version"].as_str().ok_or(Error::Config)?)?
            {
                return Err(Error::Config);
            }
        } else if !matches!(origin, "url" | "builtin") {
            return Err(Error::Config);
        }
        let tmp = loop {
            call.check()?;
            if let Some(stage) =
                park_storage::plugins::Stage::try_create(&self.root).map_err(|_| Error::Storage)?
            {
                break stage;
            }
            std::thread::sleep(Duration::from_millis(8));
        };
        snapshot.stage(tmp.path()).map_err(|_| Error::Storage)?;
        let mut state = snapshot.state.clone();
        let restored = state
            .as_object_mut()
            .ok_or(Error::Storage)?
            .remove("restoreMetadata");
        if let Some(meta) = &restored {
            if meta["key"] != key {
                return Err(Error::Config);
            }
            let path = tmp.path().join(format!("source_state_{key}.json"));
            let bytes = serde_json::to_vec(&state).map_err(|_| Error::Storage)?;
            fs::write(
                &path,
                park_storage::privacy::encode(&path, &bytes).map_err(|_| Error::Storage)?,
            )
            .map_err(|_| Error::Storage)?;
        }
        let scope = domains(&preview.manifest);
        // Preview already inspected the script and checked host compatibility.
        // Installing an inactive site must not start its setup or modify a session.
        let enabled = snapshot
            .source
            .as_ref()
            .or(restored.as_ref())
            .is_none_or(|row| row["enabled"] != false);
        if enabled {
            let host = Rc::new(NativeHost::open(
                tmp.path(),
                key,
                scope.clone(),
                &Sessions::new(tmp.path()),
                self.transport.clone(),
            )?);
            let engine = SourceRuntime::open(
                key,
                preview.code.trim_start_matches('\u{feff}'),
                &self.polyfills,
                &state,
                host,
                call.clone(),
                true,
            )?;
            if engine.manifest() != &preview.manifest {
                return Err(Error::Config);
            }
            engine.close(call.clone())?;
        }
        let _lock = self.lock(true, &call)?;
        let list = registry(&self.root).map_err(|_| Error::Storage)?;
        let mut row = snapshot.source.clone().unwrap_or_else(|| {
            // Removing a site leaves gaps. Append without reordering the other installations.
            let order = list["sources"]
                .as_array()
                .unwrap()
                .iter()
                .filter_map(|row| row["order"].as_i64())
                .max()
                .map_or(0, |last| last.saturating_add(1));
            json!({"key":key,"order":order,"enabled":true})
        });
        if let Some(meta) = restored.filter(|_| snapshot.source.is_none()) {
            row["enabled"] = json!(meta["enabled"] != false);
            if meta["order"].is_i64() {
                row["order"] = meta["order"].clone();
            }
        }
        row["version"] = preview.manifest["version"].clone();
        row["origin"] = json!(origin);
        row["url"] = json!(preview.url);
        if let Some(repository) = &preview.repository_url {
            row["repositoryUrl"] = json!(repository);
        } else if let Some(object) = row.as_object_mut() {
            object.remove("repositoryUrl");
        }
        row["sha256"] = json!(preview.sha256);
        let mut generation = [0u8; 16];
        getrandom::fill(&mut generation).map_err(|_| Error::Storage)?;
        row["installGeneration"] = json!(u128::from_be_bytes(generation).to_string());
        call.check()?;
        self.sessions
            .partition(key, Purpose::Source)?
            .invalidate()?;
        self.warm.invalidate(key);
        snapshot
            .commit(
                &self.root,
                Some(tmp.path()),
                Some(&row),
                Some(preview.code.as_bytes()),
                scope,
                browser,
            )
            .map_err(|_| Error::Storage)
    }
    pub fn withdraw(
        &self,
        expected: &Value,
        browser: Option<&dyn RecoveryBrowser>,
        call: Invocation,
    ) -> Result<(), Error> {
        self.remove_installed(expected, true, browser, call)
    }

    pub fn uninstall_personal(
        &self,
        expected: &Value,
        browser: Option<&dyn RecoveryBrowser>,
        call: Invocation,
    ) -> Result<(), Error> {
        self.remove_installed(expected, false, browser, call)
    }

    fn remove_installed(
        &self,
        expected: &Value,
        official: bool,
        browser: Option<&dyn RecoveryBrowser>,
        call: Invocation,
    ) -> Result<(), Error> {
        let key = expected["key"].as_str().ok_or(Error::Config)?;
        let _lock = self.lock(true, &call)?;
        let snapshot = InstallJournal::capture(&self.root, key).map_err(|_| Error::Storage)?;
        if snapshot.source.as_ref() != Some(expected)
            || park_storage::plugins::is_official(expected) != official
        {
            return Err(Error::Config);
        }
        let manifest = installed_manifest(
            &self.root,
            key,
            expected["sha256"].as_str().unwrap_or(""),
            &self.polyfills,
            call.clone(),
        )?;
        call.check()?;
        self.sessions
            .partition(key, Purpose::Source)?
            .invalidate()?;
        self.warm.invalidate(key);
        snapshot
            .commit(&self.root, None, None, None, domains(&manifest), browser)
            .map_err(|_| Error::Storage)
    }
}
