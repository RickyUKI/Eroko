use super::*;
use crate::recovery::{Browser, RecoveryBrowser};
use park_runtime::{release, PluginPreview};
#[cfg(test)]
mod removal_tests;
use serde_json::{json, Value};
use std::{
    collections::{HashMap, HashSet},
    sync::LazyLock,
};

#[uniffi::export(callback_interface)]
pub trait BundledScripts: Send + Sync {
    fn asset(&self, name: String) -> Option<Vec<u8>>;
}
pub(super) static CONTRACT: LazyLock<Value> =
    LazyLock::new(|| serde_json::from_str(park_domain::PUBLIC_CONTRACT).expect("public contract"));
fn api() -> u64 {
    CONTRACT["sourceProtocol"]["apiVersion"].as_u64().unwrap()
}
fn sources_base() -> &'static str {
    CONTRACT["officialRepositories"]["sourcesBase"]
        .as_str()
        .unwrap()
}
fn value<'a>(row: &'a Value, field: &str) -> Result<&'a str> {
    row[field].as_str().ok_or(SourceFailure::Unsupported)
}
// Metadata searches can aggregate several full catalogues in one invocation.
pub(super) fn browse_budget(method: &str, request: &Request) -> Invocation {
    if method == "metadataSearch" {
        Invocation::child(Duration::from_secs(75), &request.cancelled)
    } else {
        budget(request)
    }
}

pub(super) fn budget(request: &Request) -> Invocation {
    Invocation::child(Duration::from_secs(45), &request.cancelled)
}

#[derive(Object)]
pub struct PluginChange {
    old: Value,
    entry: Option<Value>,
    // Only direct, digest-bound URL candidates. Never serialized or exposed
    // through description(), and dropped with this update batch.
    checked_script: Option<Vec<u8>>,
}

const PREVIEW_BATCH_BYTES: usize = 8 * 1024 * 1024;

fn keep_script(bytes: Vec<u8>, remaining: &mut usize) -> Option<Vec<u8>> {
    *remaining = remaining.checked_sub(bytes.len())?;
    Some(bytes)
}

impl PluginChange {
    fn preview_bytes(
        &self,
        official: bool,
        fetch: impl FnOnce() -> Result<Vec<u8>>,
    ) -> Result<Vec<u8>> {
        if !official {
            if let (Some(bytes), Some(digest)) = (
                &self.checked_script,
                self.entry
                    .as_ref()
                    .and_then(|entry| entry["sha256"].as_str()),
            ) {
                if digest.len() == 64 && digest.bytes().all(|c| c.is_ascii_hexdigit()) {
                    return Ok(bytes.clone());
                }
            }
        }
        fetch()
    }
}
#[derive(Object)]
pub struct PluginUpdates {
    items: Vec<Arc<PluginChange>>,
    incomplete: bool,
}

impl PluginUpdates {
    // Filter after matching the complete repository. An incompatible release
    // still exists in the catalog and must never be treated as a withdrawal.
    fn compatible_official(&self, app: &str) -> Result<Self> {
        let host = release(app)?;
        let mut items = Vec::new();
        for change in &self.items {
            if let Some(entry) = &change.entry {
                if entry["apiVersion"] != api() || release(value(entry, "minAppVersion")?)? > host {
                    continue;
                }
            }
            items.push(change.clone());
        }
        Ok(Self {
            items,
            incomplete: self.incomplete,
        })
    }
}
#[uniffi::export]
impl PluginUpdates {
    pub fn items(&self) -> Vec<Arc<PluginChange>> {
        self.items.clone()
    }
    pub fn incomplete(&self) -> bool {
        self.incomplete
    }
}
#[uniffi::export]
impl PluginChange {
    pub fn description(&self) -> String {
        json!({"existing":self.old,"entry":self.entry}).to_string()
    }
}
#[derive(Object)]
pub struct PluginOffer {
    preview: Option<PluginPreview>,
    removed: Option<Value>,
    origin: String,
}
#[uniffi::export]
impl PluginOffer {
    pub fn description(&self) -> String {
        match &self.preview {
            Some(p)=>json!({"manifest":p.manifest,"existing":p.existing,"url":p.url,"sha256":p.sha256,"origin":self.origin}).to_string(),
            None=>json!({"existing":self.removed,"withdrawn":true,"personal":self.origin=="url"}).to_string()
        }
    }
}

fn valid_entry(row: &Value, channel: &str) -> bool {
    let Some(key) = row["key"]
        .as_str()
        .filter(|s| park_storage::recovery::valid_key(s))
    else {
        return false;
    };
    let Some(raw) = row["url"].as_str() else {
        return false;
    };
    let Some(rest) = raw
        .strip_prefix(sources_base())
        .and_then(|s| s.strip_prefix('/'))
    else {
        return false;
    };
    let Some((commit, path)) = rest.split_once('/') else {
        return false;
    };
    if commit.len() != 40
        || !commit.bytes().all(|b| b.is_ascii_hexdigit())
        || path != format!("assets/sources/{key}.js")
    {
        return false;
    }
    row["name"].as_str().is_some_and(|s| !s.trim().is_empty())
        && ["version", "minAppVersion"]
            .iter()
            .all(|k| row[k].as_str().is_some_and(|s| release(s).is_ok()))
        && row["apiVersion"].as_u64().is_some_and(|v| v > 0)
        && row["sha256"]
            .as_str()
            .is_some_and(|s| s.len() == 64 && s.bytes().all(|b| b.is_ascii_hexdigit()))
        && ["rankingOnly", "reverseSearchOnly", "metadataOnly"]
            .iter()
            .all(|k| row.get(k).is_none_or(Value::is_boolean))
        && row["rankingOnly"] != true
        && (row["reverseSearchOnly"] == true) == (channel == "reverse-search")
        && (row["metadataOnly"] == true) == (channel == "metadata")
}
impl SourceService {
    fn official_entries(&self, channel: &str, request: &Request) -> Result<Vec<Value>> {
        let bytes = self.repository_bytes(
            &format!("{}/{channel}/index.json", sources_base()),
            true,
            request,
        )?;
        let mut index: Value =
            serde_json::from_slice(&bytes).map_err(|_| SourceFailure::Unsupported)?;
        match index.get_mut("sources").map(Value::take) {
            Some(Value::Array(rows)) if index["apiVersion"] == api() => Ok(rows),
            _ => Err(SourceFailure::Unsupported),
        }
    }

    fn repository_bytes(
        &self,
        address: &str,
        official: bool,
        request: &Request,
    ) -> Result<Vec<u8>> {
        self.repository_resource(address, official, request, 4 * 1024 * 1024)
    }

    pub(super) fn repository_resource(
        &self,
        address: &str,
        official: bool,
        request: &Request,
        limit: usize,
    ) -> Result<Vec<u8>> {
        let url = Url::parse(address).map_err(|_| SourceFailure::Unsupported)?;
        if !park_net::public_https(&url) {
            return Err(SourceFailure::Unsupported);
        }
        let domain = url.host_str().unwrap().to_owned();
        let session = self
            .routes
            .sessions
            .partition("_repository", Purpose::Repository)
            .map_err(|_| SourceFailure::Storage)?;
        let response = self
            .routes
            .runtime
            .block_on(self.routes.transport.execute(
                &session,
                &[domain],
                park_net::Request {
                    url: url.clone(),
                    method: "GET".parse().unwrap(),
                    headers: Default::default(),
                    body: None,
                    connect_address: None,
                    follow_redirects: !official,
                },
                limit,
                Duration::from_secs(30),
                &request.cancelled,
            ))
            .map_err(|e| {
                if e == park_net::Error::Cancelled {
                    SourceFailure::Cancelled
                } else {
                    SourceFailure::Unavailable
                }
            })?;
        if !response.status.is_success() || official && response.url != url {
            return Err(SourceFailure::Unavailable);
        }
        Ok(response.body.to_vec())
    }
}
#[uniffi::export]
impl SourceService {
    pub fn plugin_registry(&self, request: Arc<Request>) -> Result<String> {
        Ok(self.catalog.management(&budget(&request))?.to_string())
    }
    pub fn library_source_kinds(
        &self,
        keys: Vec<String>,
        request: Arc<Request>,
    ) -> Result<std::collections::HashMap<String, String>> {
        Ok(self.catalog.library_source_kinds(&keys, budget(&request))?)
    }
    pub fn plugin_manifest(&self, key: String, request: Arc<Request>) -> Result<String> {
        Ok(self
            .catalog
            .management_manifest(&key, budget(&request))?
            .to_string())
    }
    pub fn plugin_description(&self, key: String, request: Arc<Request>) -> Result<String> {
        let manifest = self.catalog.management_manifest(&key, budget(&request))?;
        Ok(
            serde_json::json!({"name":manifest["name"], "category":manifest["category"]})
                .to_string(),
        )
    }
    pub fn clear_site_cookies(
        &self,
        key: String,
        browser: Box<dyn RecoveryBrowser>,
        request: Arc<Request>,
    ) -> Result<()> {
        Ok(self
            .catalog
            .clear_site_cookies(&key, &Browser(browser.as_ref()), budget(&request))?)
    }
    pub fn move_plugin(
        &self,
        key: String,
        anchor: String,
        after: bool,
        request: Arc<Request>,
    ) -> Result<()> {
        Ok(self
            .catalog
            .move_site(&key, &anchor, after, &budget(&request))?)
    }
    pub fn reset_plugin_order(&self, bundled: Vec<String>, request: Arc<Request>) -> Result<()> {
        Ok(self.catalog.reset_order(&bundled, &budget(&request))?)
    }
    pub fn set_plugin_enabled(
        &self,
        key: String,
        enabled: bool,
        request: Arc<Request>,
    ) -> Result<()> {
        Ok(self.catalog.set_enabled(&key, enabled, &budget(&request))?)
    }
    pub fn edit_plugins(
        &self,
        keys: Vec<String>,
        action: String,
        category: Option<String>,
        request: Arc<Request>,
    ) -> Result<()> {
        if category.as_ref().is_some_and(|key| {
            !park_domain::settings::discovery_domains(&[], "all", "all").contains(key)
        }) {
            return Err(SourceFailure::Unsupported);
        }
        Ok(self
            .catalog
            .edit_sites(&keys, &action, category.as_deref(), &budget(&request))?)
    }
    pub fn plugin_repository(&self, address: String, request: Arc<Request>) -> Result<String> {
        let mut entries = self.repository_entries(&address, &request)?;
        let registry = self.catalog.management(&budget(&request))?;
        for entry in &mut entries {
            if let Some(old) = registry["sources"]
                .as_array()
                .unwrap()
                .iter()
                .find(|row| row["key"] == entry["key"] && can_link_repository(row, entry))
            {
                entry["linkVersion"] = old["version"].clone();
            }
        }
        Ok(Value::Array(entries).to_string())
    }

    pub fn link_plugin_repository(
        &self,
        address: String,
        keys: Vec<String>,
        request: Arc<Request>,
    ) -> Result<()> {
        let rows = self.repository_entries(&address, &request)?;
        let registry = self.catalog.management(&budget(&request))?;
        let mut expected = Vec::new();
        for key in keys {
            let old = registry["sources"]
                .as_array()
                .unwrap()
                .iter()
                .find(|row| row["key"] == key)
                .ok_or(SourceFailure::Unsupported)?;
            let mut candidates = rows.iter().filter(|row| row["key"] == key);
            let entry = candidates.next().ok_or(SourceFailure::Unsupported)?;
            if candidates.next().is_some() || !can_link_repository(old, entry) {
                return Err(SourceFailure::Unsupported);
            }
            expected.push(old.clone());
        }
        Ok(self
            .catalog
            .link_repository(&expected, &address, &budget(&request))?)
    }
}
impl SourceService {
    fn repository_entries(&self, address: &str, request: &Request) -> Result<Vec<Value>> {
        let base = Url::parse(address).map_err(|_| SourceFailure::Unsupported)?;
        let doc: Value = serde_json::from_slice(&self.repository_bytes(address, false, request)?)
            .map_err(|_| SourceFailure::Unsupported)?;
        let rows = doc
            .get("sources")
            .unwrap_or(&doc)
            .as_array()
            .filter(|rows| rows.len() <= 4096)
            .ok_or(SourceFailure::Unsupported)?;
        let mut result = Vec::with_capacity(rows.len());
        for row in rows {
            let path = row["url"]
                .as_str()
                .or_else(|| row["file"].as_str())
                .ok_or(SourceFailure::Unsupported)?;
            let url = base.join(path).map_err(|_| SourceFailure::Unsupported)?;
            if !park_net::public_https(&url) {
                return Err(SourceFailure::Unsupported);
            }
            if row.get("sha256").is_some()
                && !row["sha256"]
                    .as_str()
                    .is_some_and(|s| s.len() == 64 && s.bytes().all(|b| b.is_ascii_hexdigit()))
            {
                return Err(SourceFailure::Unsupported);
            }
            result.push(json!({
                "name":row["name"].as_str().or(row["key"].as_str()).unwrap_or(path),
                "repositoryUrl":address, "url":url.as_str(), "sha256":row["sha256"],
                "key":row["key"], "version":row["version"], "apiVersion":row["apiVersion"],
                "minAppVersion":row["minAppVersion"]
            }));
        }
        Ok(result)
    }
}
#[uniffi::export]
impl SourceService {
    /// Apple opts into local bundle updates. Other hosts retain their existing policy.
    pub fn sync_bundled_plugins(
        &self,
        index: String,
        assets: Box<dyn BundledScripts>,
        app: String,
        request: Arc<Request>,
    ) -> Result<()> {
        let list: Value = serde_json::from_str(&index).map_err(|_| SourceFailure::Unsupported)?;
        if list["apiVersion"] != api() {
            return Err(SourceFailure::Unsupported);
        }
        self.catalog.sync_bundled(
            &list,
            |name| assets.asset(name.into()),
            api(),
            &app,
            &budget(&request),
        )?;
        Ok(())
    }
    pub fn load_bundled_plugins(
        &self,
        index: String,
        assets: Box<dyn BundledScripts>,
        request: Arc<Request>,
    ) -> Result<()> {
        let list: Value = serde_json::from_str(&index).map_err(|_| SourceFailure::Unsupported)?;
        if list["apiVersion"] != api() {
            return Err(SourceFailure::Unsupported);
        }
        self.catalog
            .seed(&list, |name| assets.asset(name.into()), &budget(&request))?;
        Ok(())
    }
    pub fn preview_plugin_file(
        &self,
        bytes: Vec<u8>,
        app: String,
        request: Arc<Request>,
    ) -> Result<Arc<PluginOffer>> {
        let p = self
            .catalog
            .preview(bytes, String::new(), None, api(), &app, budget(&request))?;
        Ok(Arc::new(PluginOffer {
            preview: Some(p),
            removed: None,
            origin: "url".into(),
        }))
    }
    pub fn preview_plugin_url(
        &self,
        url: String,
        expected_sha256: Option<String>,
        app: String,
        request: Arc<Request>,
    ) -> Result<Arc<PluginOffer>> {
        self.preview_repository_plugin(url, expected_sha256, None, None, app, request)
    }
    pub fn preview_repository_plugin(
        &self,
        url: String,
        expected_sha256: Option<String>,
        repository_url: Option<String>,
        expected_key: Option<String>,
        app: String,
        request: Arc<Request>,
    ) -> Result<Arc<PluginOffer>> {
        if let Some(address) = &repository_url {
            let base = Url::parse(address).map_err(|_| SourceFailure::Unsupported)?;
            if !park_net::public_https(&base) {
                return Err(SourceFailure::Unsupported);
            }
        }
        let bytes = self.repository_bytes(&url, false, &request)?;
        let mut p = self.catalog.preview(
            bytes,
            url,
            expected_sha256.as_deref(),
            api(),
            &app,
            budget(&request),
        )?;
        if expected_key.is_some_and(|key| p.manifest["key"] != key) {
            return Err(SourceFailure::Unsupported);
        }
        if let Some(old) = p.existing.as_ref().filter(|_| repository_url.is_some()) {
            if park_storage::plugins::is_official(old)
                || release(value(old, "version")?)? > release(value(&p.manifest, "version")?)?
            {
                return Err(SourceFailure::Unsupported);
            }
        }
        p.repository_url = repository_url;
        Ok(Arc::new(PluginOffer {
            preview: Some(p),
            removed: None,
            origin: "url".into(),
        }))
    }
    pub fn check_plugin_updates(&self, request: Arc<Request>) -> Result<Arc<PluginUpdates>> {
        let mut entries = HashMap::new();
        let mut seen = HashSet::new();
        let mut incomplete = false;
        for channel in CONTRACT["officialRepositories"]["channels"]
            .as_array()
            .unwrap()
            .iter()
            .filter_map(Value::as_str)
        {
            let rows = match self.official_entries(channel, &request) {
                Ok(v) => v,
                Err(SourceFailure::Cancelled) => return Err(SourceFailure::Cancelled),
                Err(_) => {
                    incomplete = true;
                    continue;
                }
            };
            for row in rows {
                let key = row["key"].as_str().unwrap_or("");
                if !seen.insert(key.to_owned()) {
                    entries.remove(key);
                    incomplete = true;
                    continue;
                }
                if !valid_entry(&row, channel) {
                    incomplete = true;
                    continue;
                }
                entries.insert(key.to_owned(), row);
            }
        }
        let list = self.catalog.management(&budget(&request))?;
        let mut items = Vec::new();
        for old in list["sources"].as_array().unwrap() {
            if !park_storage::plugins::is_official(old) {
                continue;
            }
            let entry = entries.get(value(old, "key")?);
            match entry {
                Some(e)
                    if release(value(e, "version")?)?
                        > release(old["version"].as_str().unwrap_or("0.0.0"))? =>
                {
                    ()
                }
                None if !incomplete => (),
                _ => continue,
            }
            items.push(Arc::new(PluginChange {
                old: old.clone(),
                entry: entry.cloned(),
                checked_script: None,
            }));
        }
        Ok(Arc::new(PluginUpdates { items, incomplete }))
    }
    pub fn check_all_plugin_updates(
        &self,
        app: String,
        request: Arc<Request>,
    ) -> Result<Arc<PluginUpdates>> {
        self.check_updates(None, app, request)
    }
    pub fn check_site_plugin_updates(
        &self,
        key: String,
        app: String,
        request: Arc<Request>,
    ) -> Result<Arc<PluginUpdates>> {
        self.check_updates(Some(&key), app, request)
    }
}
impl SourceService {
    fn check_updates(
        &self,
        key: Option<&str>,
        app: String,
        request: Arc<Request>,
    ) -> Result<Arc<PluginUpdates>> {
        let mut items = Vec::new();
        let mut incomplete = false;
        if key.is_none() {
            let official = self
                .check_plugin_updates(request.clone())?
                .compatible_official(&app)?;
            items = official.items;
            incomplete = official.incomplete;
        }
        let registry = self.catalog.management(&budget(&request))?;
        let mut sources = registry["sources"].as_array().unwrap().as_slice();
        if let Some(key) = key {
            // Restrict the registry before consulting any third-party URL or repository.
            let old = sources
                .iter()
                .find(|row| row["key"] == key)
                .ok_or(SourceFailure::Unavailable)?;
            if park_storage::plugins::is_official(old) {
                let manifest = self.catalog.management_manifest(key, budget(&request))?;
                let channel = official_channel(&manifest);
                let rows = self.official_entries(channel, &request)?;
                if request.cancelled.is_cancelled() {
                    return Err(SourceFailure::Cancelled);
                }
                let updates = single_official_updates(old, channel, &rows)?;
                return Ok(Arc::new(updates.compatible_official(&app)?));
            }
            if old["url"].as_str().is_none_or(str::is_empty) {
                return Err(SourceFailure::Unavailable);
            }
            sources = std::slice::from_ref(old);
        }
        let mut repositories = HashMap::new();
        let mut remaining = PREVIEW_BATCH_BYTES;
        for old in sources {
            if park_storage::plugins::is_official(old)
                || old["url"].as_str().is_none_or(str::is_empty)
            {
                continue;
            }
            if request.cancelled.is_cancelled() {
                return Err(SourceFailure::Cancelled);
            }
            let result = if let Some(address) = old["repositoryUrl"].as_str() {
                let entries = repositories
                    .entry(address)
                    .or_insert_with(|| self.repository_entries(address, &request).ok());
                entries
                    .as_ref()
                    .ok_or(SourceFailure::Unavailable)
                    .and_then(|rows| repository_update(old, rows))
                    .map(|candidate| candidate.map(|entry| (entry, None)))
            } else {
                self.direct_update(old, &app, &request, &mut remaining)
            };
            match result {
                Ok(Some((entry, checked_script))) => items.push(Arc::new(PluginChange {
                    old: old.clone(),
                    entry: Some(entry),
                    checked_script,
                })),
                Ok(None) => (),
                Err(SourceFailure::Cancelled) => return Err(SourceFailure::Cancelled),
                Err(_) => incomplete = true,
            }
        }
        if request.cancelled.is_cancelled() {
            return Err(SourceFailure::Cancelled);
        }
        Ok(Arc::new(PluginUpdates { items, incomplete }))
    }
}
#[uniffi::export]
impl SourceService {
    pub fn preview_plugin_change(
        &self,
        change: Arc<PluginChange>,
        app: String,
        request: Arc<Request>,
    ) -> Result<Arc<PluginOffer>> {
        let registry = self.catalog.management(&budget(&request))?;
        if !registry["sources"]
            .as_array()
            .unwrap()
            .contains(&change.old)
        {
            return Err(SourceFailure::Unavailable);
        }
        let Some(entry) = &change.entry else {
            return Ok(Arc::new(PluginOffer {
                preview: None,
                removed: Some(change.old.clone()),
                origin: "official".into(),
            }));
        };
        let url = value(entry, "url")?;
        let official = park_storage::plugins::is_official(&change.old);
        // Keep the full second validation, including current installation,
        // expected key, version, app compatibility and SHA-256 pin.
        let bytes =
            change.preview_bytes(official, || self.repository_bytes(url, official, &request))?;
        let mut p = self.catalog.preview(
            bytes,
            url.into(),
            entry["sha256"].as_str(),
            api(),
            &app,
            budget(&request),
        )?;
        if p.existing.as_ref() != Some(&change.old)
            || ["key", "version", "apiVersion", "minAppVersion"]
                .iter()
                .any(|k| !entry[k].is_null() && p.manifest[k] != entry[k])
        {
            return Err(SourceFailure::Unsupported);
        }
        p.repository_url = change.old["repositoryUrl"].as_str().map(str::to_owned);
        Ok(Arc::new(PluginOffer {
            preview: Some(p),
            removed: None,
            origin: if official { "official" } else { "url" }.into(),
        }))
    }
    /// Only a previously removed key may be reinstalled from the host's bundle.
    /// A remote or personal installation with the same key must never be replaced.
    pub fn preview_removed_builtin(
        &self,
        key: String,
        assets: Box<dyn BundledScripts>,
        app: String,
        request: Arc<Request>,
    ) -> Result<Arc<PluginOffer>> {
        let registry = self.catalog.management(&budget(&request))?;
        if !registry["removedOfficial"]
            .as_array()
            .is_some_and(|keys| keys.iter().any(|k| k == &key))
        {
            return Err(SourceFailure::Unsupported);
        }
        let bytes = assets
            .asset(format!("{key}.js"))
            .ok_or(SourceFailure::Unavailable)?;
        let preview =
            self.catalog
                .preview(bytes, String::new(), None, api(), &app, budget(&request))?;
        if preview.manifest["key"] != key || preview.existing.is_some() {
            return Err(SourceFailure::Unsupported);
        }
        Ok(Arc::new(PluginOffer {
            preview: Some(preview),
            removed: None,
            origin: "builtin".into(),
        }))
    }
    pub fn preview_installed_plugin(
        &self,
        expected: String,
        action: String,
        bundled: Option<Vec<u8>>,
        app: String,
        request: Arc<Request>,
    ) -> Result<Arc<PluginOffer>> {
        let old: Value = serde_json::from_str(&expected).map_err(|_| SourceFailure::Unsupported)?;
        let key = value(&old, "key")?;
        let registry = self.catalog.management(&budget(&request))?;
        if !registry["sources"]
            .as_array()
            .is_some_and(|rows| rows.contains(&old))
        {
            return Err(SourceFailure::Unsupported);
        }
        let official = park_storage::plugins::is_official(&old);
        let (bytes, url, origin) = match action.as_str() {
            "uninstall" => {
                return Ok(Arc::new(PluginOffer {
                    preview: None,
                    removed: Some(old),
                    origin: if official { "official" } else { "url" }.into(),
                }))
            }
            "update" if !official => {
                let address = value(&old, "url")?;
                (
                    self.repository_bytes(address, false, &request)?,
                    address.to_owned(),
                    "url",
                )
            }
            "restore" if official => (
                bundled.ok_or(SourceFailure::Unsupported)?,
                String::new(),
                "builtin",
            ),
            // A user may have installed a personal Konachan script before
            // this key shipped in the app. Only an explicit review can switch it.
            "replaceWithBuiltin" if key == "konachan" && old["origin"] == "url" => (
                bundled.ok_or(SourceFailure::Unsupported)?,
                String::new(),
                "builtin",
            ),
            _ => return Err(SourceFailure::Unsupported),
        };
        let mut preview = self
            .catalog
            .preview(bytes, url, None, api(), &app, budget(&request))?;
        if preview.manifest["key"] != key || preview.existing.as_ref() != Some(&old) {
            return Err(SourceFailure::Unsupported);
        }
        if action == "replaceWithBuiltin"
            && release(value(&old, "version")?)? >= release(value(&preview.manifest, "version")?)?
        {
            return Err(SourceFailure::Unsupported);
        }
        if origin == "url" {
            preview.repository_url = old["repositoryUrl"].as_str().map(str::to_owned);
        }
        Ok(Arc::new(PluginOffer {
            preview: Some(preview),
            removed: None,
            origin: origin.into(),
        }))
    }
    pub fn confirm_plugin(
        &self,
        offer: Arc<PluginOffer>,
        browser: Box<dyn RecoveryBrowser>,
        request: Arc<Request>,
    ) -> Result<()> {
        let bridge = Browser(browser.as_ref());
        if let Some(p) = &offer.preview {
            self.catalog
                .install(p, &offer.origin, Some(&bridge), budget(&request))?;
        } else if offer.origin == "url" {
            self.catalog.uninstall_personal(
                offer.removed.as_ref().ok_or(SourceFailure::Unsupported)?,
                Some(&bridge),
                budget(&request),
            )?;
        } else {
            self.catalog.withdraw(
                offer.removed.as_ref().ok_or(SourceFailure::Unsupported)?,
                Some(&bridge),
                budget(&request),
            )?;
        }
        Ok(())
    }
}

fn can_link_repository(old: &Value, entry: &Value) -> bool {
    fn github_repository(raw: &Value) -> Option<(String, String)> {
        let url = Url::parse(raw.as_str()?).ok()?;
        if !park_net::public_https(&url) || url.host_str()? != "raw.githubusercontent.com" {
            return None;
        }
        let mut segments = url.path_segments()?;
        let owner = segments.next()?.to_ascii_lowercase();
        let repo = segments.next()?.to_ascii_lowercase();
        if owner.is_empty() || repo.is_empty() || segments.count() < 2 {
            return None;
        }
        Some((owner, repo))
    }
    if park_storage::plugins::is_official(old)
        || !old["repositoryUrl"].is_null()
        || old["key"] != entry["key"]
    {
        return false;
    }
    let Some(repo) = github_repository(&old["url"]) else {
        return false;
    };
    let version = |row: &Value| row["version"].as_str().and_then(|s| release(s).ok());
    github_repository(&entry["repositoryUrl"]).as_ref() == Some(&repo)
        && github_repository(&entry["url"]).as_ref() == Some(&repo)
        && version(old)
            .zip(version(entry))
            .is_some_and(|(from, to)| to >= from)
}

fn official_channel(manifest: &Value) -> &'static str {
    if manifest["metadataOnly"] == true {
        "metadata"
    } else if manifest["reverseSearchOnly"] == true {
        "reverse-search"
    } else {
        "sources"
    }
}

// Only a complete, cross-channel check may offer withdrawals. An absent or
// ambiguous key in one channel is neither a verified update nor "up to date".
fn single_official_updates(old: &Value, channel: &str, rows: &[Value]) -> Result<PluginUpdates> {
    let row = repository_entry(old, rows)?;
    if !valid_entry(row, channel) {
        return Err(SourceFailure::Unsupported);
    }
    let mut items = Vec::new();
    if release(value(row, "version")?)? > release(old["version"].as_str().unwrap_or("0.0.0"))? {
        items.push(Arc::new(PluginChange {
            old: old.clone(),
            entry: Some(row.clone()),
            checked_script: None,
        }));
    }
    Ok(PluginUpdates {
        items,
        incomplete: false,
    })
}

fn repository_entry<'a>(old: &Value, rows: &'a [Value]) -> Result<&'a Value> {
    let mut candidates = rows.iter().filter(|row| row["key"] == old["key"]);
    let row = candidates.next().ok_or(SourceFailure::Unavailable)?;
    if candidates.next().is_some() {
        return Err(SourceFailure::Unsupported);
    }
    Ok(row)
}

fn repository_update(old: &Value, rows: &[Value]) -> Result<Option<Value>> {
    let row = repository_entry(old, rows)?;
    let newer = release(value(row, "version")?)? > release(value(old, "version")?)?;
    Ok(newer.then(|| row.clone()))
}

impl SourceService {
    // Existing direct URL installations have no index. Inspect the script before offering an update.
    fn direct_update(
        &self,
        old: &Value,
        app: &str,
        request: &Request,
        remaining: &mut usize,
    ) -> Result<Option<(Value, Option<Vec<u8>>)>> {
        let url = value(old, "url")?;
        let bytes = self.repository_bytes(url, false, request)?;
        let mut script =
            self.catalog
                .preview(bytes, url.into(), None, api(), app, budget(request))?;
        if script.existing.as_ref() != Some(old) {
            return Err(SourceFailure::Unsupported);
        }
        let mut entry = std::mem::take(&mut script.manifest);
        entry["url"] = json!(url);
        entry["sha256"] = json!(script.sha256);
        let Some(update) = repository_update(old, &[entry])? else {
            return Ok(None);
        };
        Ok(Some((update, keep_script(script.into_script(), remaining))))
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn personal_konachan_requires_explicit_review_of_a_newer_bundled_script() {
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path().join("park");
        std::fs::create_dir(&root).unwrap();
        let row = json!({
            "key":"konachan", "version":"0.0.3", "origin":"url",
            "url":"https://example.org/site.js", "repositoryUrl":"https://example.org/index.json"
        });
        let registry = json!({"sources":[row], "removedOfficial":[]});
        std::fs::write(root.join("sources.json"), registry.to_string()).unwrap();
        let service = SourceService::new(
            dir.path().display().to_string(),
            dir.path().display().to_string(),
            String::new(),
            String::new(),
            vec![],
        )
        .unwrap();
        let review = |action: &str, key: &str, version: &str| {
            let manifest = json!({
                "key":key, "name":"Demo", "version":version, "minAppVersion":"0.1.0",
                "homepage":"https://example.org/", "domains":["example.org"]
            });
            service.preview_installed_plugin(
                row.to_string(),
                action.into(),
                Some(format!("Park.register({manifest});").into_bytes()),
                "1.0.0".into(),
                Request::new(),
            )
        };
        assert!(review("restore", "konachan", "0.0.4").is_err());
        assert!(review("replaceWithBuiltin", "other", "0.0.4").is_err());
        assert!(review("replaceWithBuiltin", "konachan", "0.0.3").is_err());
        assert!(review("replaceWithBuiltin", "konachan", "0.0.2").is_err());
        let offer = review("replaceWithBuiltin", "konachan", "0.0.4").unwrap();
        assert_eq!(offer.origin, "builtin");
        let preview = offer.preview.as_ref().unwrap();
        assert!(preview.url.is_empty());
        assert!(preview.repository_url.is_none());
        let unchanged = service
            .catalog
            .management(&budget(&Request::new()))
            .unwrap();
        assert_eq!(unchanged, registry);
    }

    #[test]
    fn single_official_check_is_scoped_and_never_offers_removal() {
        let old = json!({"key":"demo","origin":"builtin","version":"1.0.0"});
        let mut row = json!({
            "key":"demo", "name":"Demo", "version":"1.0.1", "minAppVersion":"0.10.5",
            "apiVersion":api(), "sha256":"a".repeat(64),
            "url":format!("{}/{}/assets/sources/demo.js", sources_base(), "b".repeat(40))
        });
        let check = |rows: &[Value]| single_official_updates(&old, "sources", rows);
        assert_eq!(official_channel(&row), "sources");
        let update = check(&[json!({"key":"other"}), row.clone()]).unwrap();
        assert!(!update.incomplete());
        assert_eq!(update.items.len(), 1);
        assert_eq!(update.items[0].entry.as_ref(), Some(&row));
        assert_eq!(update.items[0].old, old);
        assert!(update
            .compatible_official("0.9.9")
            .unwrap()
            .items
            .is_empty());
        assert_eq!(update.compatible_official("0.10.5").unwrap().items.len(), 1);
        let mut incompatible = row.clone();
        incompatible["apiVersion"] = json!(api() + 1);
        let rejected = check(&[incompatible])
            .unwrap()
            .compatible_official("0.17.3")
            .unwrap();
        assert!(rejected.items.is_empty());
        assert!(!rejected.incomplete);
        assert!(check(&[]).is_err());
        assert!(check(&[row.clone(), row.clone()]).is_err());
        row["version"] = json!("1.0.0");
        assert!(check(&[row.clone()]).unwrap().items.is_empty());
        row["version"] = json!("0.9.0");
        assert!(check(&[row.clone()]).unwrap().items.is_empty());
        row["version"] = json!("1.0.1");
        for (flag, channel) in [
            ("metadataOnly", "metadata"),
            ("reverseSearchOnly", "reverse-search"),
        ] {
            let mut special = row.clone();
            special[flag] = json!(true);
            assert_eq!(official_channel(&special), channel);
            assert!(check(&[special.clone()]).is_err());
            assert_eq!(
                single_official_updates(&old, channel, &[special])
                    .unwrap()
                    .items
                    .len(),
                1
            );
        }
        row["sha256"] = json!("invalid");
        assert!(check(&[row]).is_err());
    }

    #[test]
    fn single_custom_check_never_treats_an_invalid_source_as_current() {
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path().join("park");
        std::fs::create_dir(&root).unwrap();
        let registry = json!({"sources":[
            {"key":"direct","origin":"url","url":"bad-url","version":"1.0.0"},
            {"key":"linked","origin":"url","url":"https://example.org/site.js",
             "repositoryUrl":"bad-url","version":"1.0.0"},
            {"key":"empty","origin":"url","url":"","version":"1.0.0"}
        ],"removedOfficial":[]});
        std::fs::write(root.join("sources.json"), registry.to_string()).unwrap();
        let service = SourceService::new(
            dir.path().display().to_string(),
            dir.path().display().to_string(),
            String::new(),
            String::new(),
            vec![],
        )
        .unwrap();
        let check = |key: &str| {
            service.check_site_plugin_updates(key.into(), "1.0.0".into(), Request::new())
        };
        for key in ["direct", "linked"] {
            let updates = check(key).unwrap();
            assert!(updates.items.is_empty());
            assert!(updates.incomplete());
        }
        for key in ["empty", "missing"] {
            assert!(matches!(check(key), Err(SourceFailure::Unavailable)));
        }
    }

    #[test]
    fn official_plugins_only_accept_pinned_eroko_source_urls() {
        let base = "https://raw.githubusercontent.com/RickyUKI/Eroko";
        let commit = "a".repeat(40);
        let mut row = json!({
            "key": "demo", "name": "Demo", "version": "1.0.0", "minAppVersion": "0.10.5",
            "apiVersion": api(), "sha256": "b".repeat(64),
            "url": format!("{base}/{commit}/assets/sources/demo.js")
        });
        assert!(valid_entry(&row, "sources"));
        for invalid in [
            format!("{base}-Sources/{commit}/assets/sources/demo.js"),
            format!("https://raw.githubusercontent.com/twobirdsfly/Hentai-Park/{commit}/assets/sources/demo.js"),
            format!("https://raw.githubusercontent.com/drdon1234/Hentai-Park/{commit}/assets/sources/demo.js"),
            format!("{base}-other/{commit}/assets/sources/demo.js"),
            format!("{base}/main/assets/sources/demo.js"),
            format!("{base}/{commit}/assets/sources/other.js"),
        ] {
            row["url"] = json!(invalid);
            assert!(!valid_entry(&row, "sources"));
        }
    }

    #[test]
    fn preview_reuses_only_the_direct_candidate_and_respects_the_batch_limit() {
        let mut budget = 4;
        assert!(keep_script(vec![0; 5], &mut budget).is_none());
        let mut change = PluginChange {
            old: json!({"key":"demo"}),
            entry: Some(json!({"sha256":"a".repeat(64)})),
            checked_script: keep_script(b"demo".to_vec(), &mut budget),
        };
        assert_eq!(budget, 0);
        assert!(keep_script(vec![0], &mut budget).is_none());
        assert_eq!(
            change.preview_bytes(false, || unreachable!()).unwrap(),
            b"demo"
        );
        assert_eq!(change.preview_bytes(true, || Ok(vec![7])).unwrap(), vec![7]);
        change.entry = Some(json!({}));
        assert_eq!(
            change.preview_bytes(false, || Ok(vec![8])).unwrap(),
            vec![8]
        );
    }
}
