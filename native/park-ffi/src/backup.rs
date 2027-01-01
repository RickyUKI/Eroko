use crate::{ProgressStore, Request, StorageError};
use park_storage::{
    backup::{self, Scope},
    recovery,
};
use std::{path::Path, sync::Arc};

#[derive(uniffi::Enum)]
pub enum KeywordHistoryEdit {
    Read,
    Remember { term: String },
    Remove { term: String },
    Clear,
}

#[derive(uniffi::Enum)]
pub enum BackupScope {
    Manual,
    WithCredentials,
    Automatic,
}

#[derive(uniffi::Record)]
pub struct RestoredSource {
    pub key: String,
    pub url: String,
}
impl From<backup::Error> for StorageError {
    fn from(value: backup::Error) -> Self {
        match value {
            backup::Error::Cancelled => Self::Cancelled,
            backup::Error::Database(err) => err.into(),
            backup::Error::Io(_) => Self::IoFailure,
            backup::Error::Json(err)
                if err.io_error_kind().is_some_and(|kind| {
                    !matches!(
                        kind,
                        std::io::ErrorKind::InvalidData | std::io::ErrorKind::UnexpectedEof
                    )
                }) =>
            {
                Self::IoFailure
            }
            _ => Self::InvalidBackup,
        }
    }
}
#[uniffi::export]
impl ProgressStore {
    pub fn restore_backup(
        &self,
        file: String,
        polyfills: String,
        browser: Box<dyn crate::RecoveryBrowser>,
        password: Option<String>,
        request: Arc<Request>,
    ) -> Result<Vec<RestoredSource>, StorageError> {
        let bridge = crate::recovery::Browser(browser.as_ref());
        self.restore_archive(
            Path::new(&file),
            password.as_deref(),
            Some(&bridge),
            &request,
            |decoded| {
                Ok(decoded.portable(&self.root, |source, digest| {
                    let call = park_runtime::Invocation::child(
                        std::time::Duration::from_secs(10),
                        &request.cancelled,
                    );
                    let manifest = park_runtime::installed_manifest(
                        &self.root, source, digest, &polyfills, call,
                    )
                    .map_err(|error| {
                        if request.cancelled.is_cancelled()
                            || matches!(error, park_runtime::Error::Cancelled)
                        {
                            backup::Error::Cancelled
                        } else {
                            backup::Error::Invalid
                        }
                    })?;
                    Ok(park_storage::cookies::declared_domains(&manifest))
                })?)
            },
        )
    }
    pub fn restore_desktop_backup(
        &self,
        file: String,
        registry: String,
        password: Option<String>,
        request: Arc<Request>,
    ) -> Result<(), StorageError> {
        self.restore_archive(
            Path::new(&file),
            password.as_deref(),
            None,
            &request,
            |decoded| {
                let installed =
                    serde_json::from_str(&registry).map_err(|_| StorageError::InvalidBackup)?;
                Ok(decoded.desktop(&self.root, &installed)?)
            },
        )
        .map(|_| ())
    }
    pub fn create_desktop_backup(
        &self,
        directory: String,
        timestamp: String,
        scope: BackupScope,
        library: bool,
        settings: bool,
        sources: bool,
        registry: String,
        password: Option<String>,
        request: Arc<Request>,
    ) -> Result<String, StorageError> {
        let _gate = self.backup_gate(&request)?;
        let db = self.reader()?;
        let installed = serde_json::from_str(&registry).map_err(|_| StorageError::InvalidBackup)?;
        Ok(backup::save_desktop(
            &db,
            &self.root,
            Path::new(&directory),
            &timestamp,
            scope.into(),
            library,
            settings,
            sources,
            &installed,
            password.as_deref(),
            || request.cancelled.is_cancelled(),
        )?)
    }
    pub fn create_backup(
        &self,
        directory: String,
        timestamp: String,
        scope: BackupScope,
        library: bool,
        settings: bool,
        sources: bool,
        password: Option<String>,
        request: Arc<Request>,
    ) -> Result<String, StorageError> {
        let scope = scope.into();
        let _gate = self.backup_gate(&request)?;
        let db = self.reader()?;
        Ok(backup::save(
            &db,
            &self.root,
            Path::new(&directory),
            &timestamp,
            scope,
            library,
            settings,
            sources,
            password.as_deref(),
            || request.cancelled.is_cancelled(),
        )?)
    }

    pub fn automatic_desktop_backup_if_due(
        &self,
        directory: String,
        timestamp: String,
        registry: String,
        request: Arc<Request>,
    ) -> Result<Option<String>, StorageError> {
        let _gate = self.backup_gate(&request)?;
        let db = self.reader()?;
        let installed = serde_json::from_str(&registry).map_err(|_| StorageError::InvalidBackup)?;
        Ok(backup::automatic_desktop_if_due(
            &db,
            &self.root,
            Path::new(&directory),
            &timestamp,
            &installed,
            || request.cancelled.is_cancelled(),
        )?)
    }

    pub fn automatic_backup_if_due(
        &self,
        directory: String,
        timestamp: String,
        request: Arc<Request>,
    ) -> Result<Option<String>, StorageError> {
        let _gate = self.backup_gate(&request)?;
        let db = self.reader()?;
        Ok(backup::automatic_if_due(
            &db,
            &self.root,
            Path::new(&directory),
            &timestamp,
            || request.cancelled.is_cancelled(),
        )?)
    }

    pub fn save_preference(&self, name: String, json: String) -> Result<(), StorageError> {
        let value: serde_json::Value =
            serde_json::from_str(&json).map_err(|_| StorageError::InvalidBackup)?;
        // Null is a reset request only for the optional accent, never a stored value.
        if name == "seedColor" && value.is_null() {
            let _gate = recovery::gate(&self.root, true)?;
            return Ok(backup::reset_seed_color(&self.root)?);
        }
        if !park_domain::settings::valid(&name, &value) {
            return Err(StorageError::InvalidBackup);
        }
        let _gate = park_storage::recovery::gate(&self.root, true)?;
        let image_limit = (name == "imageConcurrency")
            .then(|| value.as_u64())
            .flatten();
        if name == "tagDownloadReminders" && value == true {
            backup::set_preferences(
                &self.root,
                [
                    (name, value),
                    ("tagDownloadIgnoredSources".into(), serde_json::json!([])),
                ],
            )?;
        } else {
            backup::set_preferences(&self.root, [(name, value)])?;
        }
        if let Some(limit) = image_limit {
            self.images.set_per_host(limit as usize);
        }
        Ok(())
    }

    pub fn complete_onboarding(
        &self,
        categories: Vec<String>,
        secure_screen: bool,
        blur_covers: bool,
    ) -> Result<(), StorageError> {
        let interests = serde_json::json!(categories);
        if !park_domain::settings::valid("homeCategories", &interests) {
            return Err(StorageError::InvalidBackup);
        }
        let _gate = park_storage::recovery::gate(&self.root, true)?;
        backup::set_preferences(
            &self.root,
            [
                ("homeCategories".into(), interests),
                ("secureScreen".into(), secure_screen.into()),
                ("blurCovers".into(), blur_covers.into()),
                ("onboarded".into(), true.into()),
            ],
        )?;
        Ok(())
    }

    pub fn save_reader_preferences(&self, json: String) -> Result<(), StorageError> {
        let values: serde_json::Map<String, serde_json::Value> =
            serde_json::from_str(&json).map_err(|_| StorageError::InvalidBackup)?;
        if !values.iter().all(|(name, value)| {
            matches!(
                name.as_str(),
                "readerDim"
                    | "readerWarm"
                    | "readerGrayscale"
                    | "readerInvert"
                    | "readerBackground"
                    | "readerShowPageNumber"
                    | "keepScreenOn"
                    | "readerGap"
                    | "readerAnimate"
                    | "readerDual"
                    | "readerCoverSingle"
                    | "readerSplitWide"
                    | "readerCrop"
                    | "tapToPage"
                    | "readerTapLayout"
                    | "readerTapInvertH"
                    | "readerTapInvertV"
                    | "readerOrientation"
            ) && park_domain::settings::valid(name, value)
        }) {
            return Err(StorageError::InvalidBackup);
        }
        let _gate = park_storage::recovery::gate(&self.root, true)?;
        backup::set_preferences(&self.root, values)?;
        Ok(())
    }

    pub fn save_shelf_preferences(&self, json: String) -> Result<(), StorageError> {
        let values: serde_json::Map<String, serde_json::Value> =
            serde_json::from_str(&json).map_err(|_| StorageError::InvalidBackup)?;
        if !values.iter().all(|(name, value)| {
            matches!(
                name.as_str(),
                "librarySort"
                    | "librarySortAsc"
                    | "libraryFilterUnread"
                    | "libraryFilterDownloaded"
                    | "libraryFilterKind"
                    | "libraryFilterSources"
                    | "gridColumns"
                    | "badgeSource"
                    | "badgeUnread"
                    | "badgeDownloaded"
                    | "badgeFavorite"
            ) && park_domain::settings::valid(name, value)
        }) {
            return Err(StorageError::InvalidBackup);
        }
        let _gate = park_storage::recovery::gate(&self.root, true)?;
        backup::set_preferences(&self.root, values)?;
        Ok(())
    }

    pub fn save_library_sort(&self, sort: String, ascending: bool) -> Result<(), StorageError> {
        let value = serde_json::Value::String(sort);
        if !park_domain::settings::valid("librarySort", &value) {
            return Err(StorageError::InvalidBackup);
        }
        let _gate = park_storage::recovery::gate(&self.root, true)?;
        backup::set_preferences(
            &self.root,
            [
                ("librarySort".into(), value),
                ("librarySortAsc".into(), ascending.into()),
            ],
        )?;
        Ok(())
    }

    pub fn save_discovery_scope(
        &self,
        dimension: String,
        media: String,
    ) -> Result<(), StorageError> {
        let values = [
            ("homeDimension".to_owned(), dimension.into()),
            ("homeMedia".to_owned(), media.into()),
        ];
        if !values
            .iter()
            .all(|(name, value)| park_domain::settings::valid(name, value))
        {
            return Err(StorageError::InvalidBackup);
        }
        let _gate = park_storage::recovery::gate(&self.root, true)?;
        backup::set_preferences(&self.root, values)?;
        Ok(())
    }

    pub fn save_block_rules(&self, patch: String) -> Result<(), StorageError> {
        let values: serde_json::Map<String, serde_json::Value> =
            serde_json::from_str(&patch).map_err(|_| StorageError::InvalidBackup)?;
        if !values.iter().all(|(k, v)| {
            matches!(
                k.as_str(),
                "blockedTags"
                    | "blockedTagAliases"
                    | "blockPresets"
                    | "blockedWorks"
                    | "blockedAuthors"
            ) && park_domain::settings::valid(k, v)
        }) {
            return Err(StorageError::InvalidBackup);
        }
        let _gate = park_storage::recovery::gate(&self.root, true)?;
        backup::set_preferences(&self.root, values)?;
        Ok(())
    }

    pub fn keyword_history(
        &self,
        scope: Vec<String>,
        edit: KeywordHistoryEdit,
    ) -> Result<Vec<String>, StorageError> {
        let _gate =
            park_storage::recovery::gate(&self.root, !matches!(edit, KeywordHistoryEdit::Read))?;
        let change = match &edit {
            KeywordHistoryEdit::Read => backup::HistoryEdit::Read,
            KeywordHistoryEdit::Remember { term } => backup::HistoryEdit::Remember(term),
            KeywordHistoryEdit::Remove { term } => backup::HistoryEdit::Remove(term),
            KeywordHistoryEdit::Clear => backup::HistoryEdit::Clear,
        };
        Ok(backup::search_history(&self.root, &scope, change)?)
    }

    pub fn remember_game_reply(&self, source: String) -> Result<(), StorageError> {
        let _gate = park_storage::recovery::gate(&self.root, true)?;
        Ok(backup::remember_game_reply(&self.root, source)?)
    }

    pub fn set_home_membership(
        &self,
        name: String,
        entry: String,
        enabled: bool,
    ) -> Result<Vec<String>, StorageError> {
        let _gate = park_storage::recovery::gate(&self.root, true)?;
        Ok(backup::set_home_membership(
            &self.root, &name, entry, enabled,
        )?)
    }

    pub fn ignore_dictionary_reminder(&self, source: String) -> Result<(), StorageError> {
        let _gate = park_storage::recovery::gate(&self.root, true)?;
        Ok(backup::ignore_dictionary_reminder(&self.root, source)?)
    }

    pub fn block_library_item(
        &self,
        source: String,
        work: String,
        title: String,
        author: Option<String>,
    ) -> Result<(), StorageError> {
        let _gate = park_storage::recovery::gate(&self.root, true)?;
        Ok(backup::block_library_item(
            &self.root,
            &source,
            &work,
            &title,
            author.as_deref(),
        )?)
    }

    pub fn add_blocked_tag(&self, tag: String) -> Result<Vec<String>, StorageError> {
        let _gate = park_storage::recovery::gate(&self.root, true)?;
        Ok(backup::add_blocked_tag(&self.root, tag)?)
    }
}

impl ProgressStore {
    fn backup_gate(&self, request: &Request) -> Result<std::fs::File, StorageError> {
        request.check()?;
        let gate = recovery::gate_file(&self.root)?;
        loop {
            request.check()?;
            if recovery::try_lock_file(&gate, true)? {
                return Ok(gate);
            }
            std::thread::sleep(std::time::Duration::from_millis(8));
        }
    }

    fn restore_archive(
        &self,
        path: &Path,
        password: Option<&str>,
        browser: Option<&dyn recovery::RecoveryBrowser>,
        request: &Request,
        plan: impl FnOnce(backup::DecodedBackup) -> Result<backup::Import, StorageError>,
    ) -> Result<Vec<RestoredSource>, StorageError> {
        let cancelled = || request.cancelled.is_cancelled();
        // Authenticate and decompress before locking the user's library.
        let decoded = backup::DecodedBackup::open(path, password, cancelled)?;
        let _gate = self.backup_gate(request)?;
        let mut db = self.lock()?;
        recovery::recover(&self.root, &db, browser)?;
        if browser.is_some() {
            park_storage::plugins::recover(&self.root, browser)?;
        }
        request.check()?;
        let mut plan = plan(decoded)?;
        let files = std::mem::take(&mut plan.files);
        let cookies = std::mem::take(&mut plan.cookies);
        recovery::apply_cancellable(
            &self.root,
            &mut db,
            files,
            cookies,
            browser,
            cancelled,
            |tx| {
                if plan.merge(tx, cancelled)? {
                    // A bulk merge invalidates the previous page/position deltas.
                    tx.execute(
                        "INSERT INTO park_progress_events(payload) VALUES('null')",
                        [],
                    )?;
                    tx.execute(
                        "DELETE FROM park_progress_events WHERE revision<?",
                        [tx.last_insert_rowid()],
                    )?;
                }
                Ok(())
            },
        )?;
        Ok(plan
            .missing_urls
            .into_iter()
            .map(|(key, url)| RestoredSource { key, url })
            .collect())
    }
}
impl From<BackupScope> for Scope {
    fn from(value: BackupScope) -> Self {
        match value {
            BackupScope::Manual => Self::Manual,
            BackupScope::WithCredentials => Self::WithCredentials,
            BackupScope::Automatic => Self::Automatic,
        }
    }
}

#[cfg(target_os = "linux")]
impl ProgressStore {
    pub fn update_work_block(
        &self,
        uid: &str,
        expected: Option<&str>,
        value: Option<&str>,
    ) -> Result<(), StorageError> {
        let _gate = park_storage::recovery::gate(&self.root, true)?;
        Ok(backup::update_work_block(&self.root, uid, expected, value)?)
    }
}

#[test]
fn accent_reset_removes_only_seed_color() {
    park_storage::privacy::install(vec![7; 32]).unwrap();
    let support = tempfile::tempdir().unwrap();
    let store = ProgressStore::open_library(support.path().to_string_lossy().into_owned()).unwrap();
    let save = |key: &str, json: &str| store.save_preference(key.into(), json.into());
    let settings = || {
        let bytes = park_storage::privacy::read(&store.root.join("settings.json")).unwrap();
        serde_json::from_slice::<serde_json::Value>(&bytes).unwrap()
    };
    save("themeMode", "2").unwrap();
    let original = settings();
    for seed in [0, u32::MAX, 0xFF8A5C9E] {
        save("seedColor", &seed.to_string()).unwrap();
        assert_eq!(settings()["seedColor"], seed);
    }
    let custom = settings();
    for (key, json) in [
        ("themeMode", "null"),
        ("seedColor", "-1"),
        ("seedColor", "4294967296"),
        ("seedColor", "\"null\""),
    ] {
        assert!(matches!(save(key, json), Err(StorageError::InvalidBackup)));
        assert_eq!(settings(), custom);
    }
    for _ in 0..2 {
        save("seedColor", "null").unwrap();
        assert_eq!(settings(), original);
    }
}
