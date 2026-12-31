use crate::{Error, Invocation};
use serde_json::{json, Value};
use std::io::{ErrorKind, Write};
use std::path::{Path, PathBuf};

pub struct SourceState {
    file: PathBuf,
    snapshot: Value,
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::time::Duration;

    #[test]
    fn equal_data_skips_disk_without_ignoring_cancellation() {
        let root = tempfile::tempdir().unwrap();
        let mut state = SourceState::open(root.path(), "fixture").unwrap();
        let call = Invocation::new(Duration::from_secs(2));
        state.persist(json!({}), &call).unwrap();
        assert!(!state.file.exists());
        park_storage::privacy::install(vec![7; 32]).unwrap();
        let data = json!({"items": [{"value": 1}]});
        state.persist(data.clone(), &call).unwrap();
        let before = std::fs::read(&state.file).unwrap();
        state.persist(data.clone(), &call).unwrap();
        assert_eq!(std::fs::read(&state.file).unwrap(), before);
        call.cancel();
        assert_eq!(state.persist(data, &call), Err(Error::Cancelled));
    }
}

impl SourceState {
    pub fn open(root: &Path, key: &str) -> Result<Self, Error> {
        if !crate::source_key(key) {
            return Err(Error::Config);
        }
        let file = root.join(format!("source_state_{key}.json"));
        let mut snapshot = match park_storage::privacy::read(&file) {
            Ok(data) => serde_json::from_slice(&data).map_err(|_| Error::Storage)?,
            Err(e) if e.kind() == ErrorKind::NotFound => json!({"data":{},"settings":{}}),
            Err(_) => return Err(Error::Storage),
        };
        if snapshot.is_null() {
            snapshot = json!({"data":{},"settings":{}});
        }
        if !snapshot.is_object() {
            return Err(Error::Storage);
        }
        Ok(Self { file, snapshot })
    }
    pub fn snapshot(&self) -> &Value {
        &self.snapshot
    }
    pub fn persist(&mut self, data: Value, call: &Invocation) -> Result<(), Error> {
        if !data.is_object() {
            return Err(Error::Config);
        }
        call.check()?;
        if self.snapshot["data"] == data {
            return Ok(());
        }
        let mut next = self.snapshot.clone();
        next["data"] = data;
        self.replace(next, call)
    }

    pub(crate) fn set_option(
        &mut self,
        key: &str,
        value: Value,
        call: &Invocation,
    ) -> Result<(), Error> {
        let mut next = self.snapshot.clone();
        if next["settings"].is_null() {
            next["settings"] = json!({});
        }
        next["settings"]
            .as_object_mut()
            .ok_or(Error::Storage)?
            .insert(key.to_owned(), value);
        self.replace(next, call)
    }

    fn replace(&mut self, next: Value, call: &Invocation) -> Result<(), Error> {
        let dir = self.file.parent().ok_or(Error::Storage)?;
        let mut temp = tempfile::NamedTempFile::new_in(dir).map_err(|_| Error::Storage)?;
        let bytes = serde_json::to_vec(&next).map_err(|_| Error::Storage)?;
        let sealed =
            park_storage::privacy::encode(&self.file, &bytes).map_err(|_| Error::Storage)?;
        temp.write_all(&sealed).map_err(|_| Error::Storage)?;
        temp.flush()
            .and_then(|_| temp.as_file().sync_all())
            .map_err(|_| Error::Storage)?;
        call.check()?;
        temp.persist(&self.file).map_err(|_| Error::Storage)?;
        #[cfg(unix)]
        std::fs::File::open(dir)
            .and_then(|f| f.sync_all())
            .map_err(|_| Error::Storage)?;
        self.snapshot = next;
        Ok(())
    }
}
