//! Reviewed upgrades for the original built-in sources. Keys, both versions
//! and both byte hashes are pinned. A version comparison alone cannot tell an
//! untouched installation from a script edited or installed by the user.
use super::*;
use sha2::{Digest, Sha256};

struct Patch {
    key: &'static str,
    before: &'static str,
    old_hash: &'static str,
    after: &'static str,
    new_hash: &'static str,
}

const PATCHES: &[Patch] = &[
    Patch {
        key: "gamcore",
        before: "0.0.3",
        old_hash: "afdc0ba6afc5b73eee78ee60cc66225b7408b12e5bcdfcb9218e7e213728c108",
        after: "0.0.4",
        new_hash: "d4bf11d12ad1dc891530e56848fef053533e6d76beb0ca3a32be9e024e4b3178",
    },
    Patch {
        key: "catalog-fc2",
        before: "0.0.12",
        old_hash: "7e1e3981ea9a413d7f4ef0bf0fdaf94b27195f12afe581b349c9d55954ccedf1",
        after: "0.0.13",
        new_hash: "19d68bf3e5613d6b2d2a0e8396017ecff31f64625ee9ea9fcdfab49848a52bf5",
    },
    Patch {
        key: "yandex",
        before: "0.0.3",
        old_hash: "e53388e6a35cbcfc2c45cc75e27a11de998ed65c50acdc57ffa7c43698244c76",
        after: "0.0.4",
        new_hash: "d884aac984a87d821055464394c500956fbbf94b204c52c06995472c6ca003fb",
    },
    Patch {
        key: "fanbox",
        before: "0.0.8",
        old_hash: "d95e98b9760e132016c37fc356c0bb7c70387fdf25a22894b57b23f0e75826d3",
        after: "0.0.9",
        new_hash: "8be77ce872582085e1fe97139ae2bd16dd59475554936ec3f539d8b9b279b1df",
    },
    Patch {
        key: "fansly",
        before: "0.0.14",
        old_hash: "ebd0a0f0b0f958ab89f8f9c49039650f157c37b896d439ec671f93e35ecb1b2f",
        after: "0.0.15",
        new_hash: "3ffd632707d27e08054099bfb34f1be6553f8d862b884f831b374424b780cc7b",
    },
];

fn hash(bytes: &[u8]) -> String {
    format!("{:x}", Sha256::digest(bytes))
}

impl Patch {
    fn matches(&self, row: &Value) -> bool {
        row["key"] == self.key
            && row["origin"] == "builtin"
            && row["url"] == ""
            && row["enabled"] == true
            && row.get("repositoryUrl").is_none()
            && row.get("installGeneration").is_none()
            && row["version"] == self.before
            && row["sha256"] == self.old_hash
    }
}

pub(super) fn upgrade(
    root: &Path,
    dir: &Path,
    index: &Value,
    registry: &mut Value,
    asset: &mut impl FnMut(&str) -> Option<Vec<u8>>,
) -> Result<()> {
    for patch in PATCHES {
        let key = patch.key;
        if registry["removedOfficial"]
            .as_array()
            .ok_or(Error::InvalidJournal)?
            .iter()
            .any(|value| value == key)
        {
            continue;
        }
        let Some(row) = registry["sources"]
            .as_array()
            .ok_or(Error::InvalidJournal)?
            .iter()
            .find(|row| patch.matches(row))
        else {
            continue;
        };
        let name = format!("{key}.js");
        if !index["sources"]
            .as_array()
            .ok_or(Error::InvalidJournal)?
            .iter()
            .any(|entry| {
                entry["key"] == key && entry["version"] == patch.after && entry["file"] == name
            })
        {
            continue;
        }
        // Never follow a symlink, restore a missing script, or overwrite a
        // locally modified file just because the registry still has its hash.
        let path = dir.join(&name);
        if !fs::symlink_metadata(&path)
            .is_ok_and(|info| info.is_file() && info.len() <= 4 * 1024 * 1024)
        {
            continue;
        }
        if hash(&fs::read(&path).map_err(|_| Error::IoFailure)?) != patch.old_hash {
            continue;
        }
        let Some(bytes) = asset(&name) else {
            continue;
        };
        if bytes.len() > 4 * 1024 * 1024 || hash(&bytes) != patch.new_hash {
            continue;
        }
        let mut previous = InstallJournal::capture(root, key)?;
        if previous.source.as_ref() != Some(row)
            || previous.was_removed != Some(false)
            || previous
                .code
                .as_ref()
                .is_none_or(|code| hash(code.as_bytes()) != patch.old_hash)
        {
            continue;
        }

        let mut updated = row.clone();
        updated["version"] = patch.after.into();
        updated["sha256"] = patch.new_hash.into();
        replace_record(registry, key, Some(&updated), None)?;
        // Reuse the encrypted per-source journal. Retain a complete snapshot
        // for older recovery readers. No initialization, state or cookie writes.
        previous.bundled_patch = Some(true);
        previous.next_cookies = Some(previous.cookies.clone());
        let journal = format!("source_install_{key}.json");
        let encoded = serde_json::to_vec(&previous).map_err(|_| Error::InvalidJournal)?;
        put(root, &journal, Some(&encoded))?;
        if let Err(failure) =
            put(dir, &name, Some(&bytes)).and_then(|_| put_json(root, "sources.json", registry))
        {
            previous.restore(root, None)?;
            put(root, &journal, None)?;
            return Err(failure);
        }
        put(root, &journal, None)?;
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    fn original(p: &Patch) -> Value {
        json!({"key":p.key,"version":p.before,"origin":"builtin","sha256":p.old_hash,"url":"",
            "enabled":true,"order":19,"categoryOverride":"demo","other":{"demo":true}})
    }
    fn index(p: &Patch) -> Value {
        json!({"sources":[{"key":p.key,"version":p.after,"file":format!("{}.js",p.key)}]})
    }
    fn package() -> PathBuf {
        Path::new(env!("CARGO_MANIFEST_DIR")).join("../../assets/sources")
    }

    #[test]
    fn all_reviewed_assets_are_newer_and_match_their_pins() {
        let bundled = package();
        let info: Value =
            serde_json::from_slice(&fs::read(bundled.join("index.json")).unwrap()).unwrap();
        let version = |s: &str| {
            s.split('.')
                .map(|v| v.parse::<u32>().unwrap())
                .collect::<Vec<_>>()
        };
        for patch in PATCHES {
            let name = format!("{}.js", patch.key);
            assert!(version(patch.before) < version(patch.after));
            assert_ne!(patch.old_hash, patch.new_hash);
            assert!(info["sources"]
                .as_array()
                .unwrap()
                .iter()
                .any(|row| row["key"] == patch.key
                    && row["version"] == patch.after
                    && row["file"] == name));
            assert_eq!(hash(&fs::read(bundled.join(name)).unwrap()), patch.new_hash);
            assert!(patch.matches(&original(patch)));
        }
    }

    #[test]
    fn user_owned_disabled_and_replaced_sources_are_out_of_scope() {
        let patch = &PATCHES[0];
        for (field, v) in [
            ("origin", json!("url")),
            ("origin", json!("official")),
            ("enabled", json!(false)),
            ("url", json!("https://example.com/a.js")),
            ("repositoryUrl", json!("demo")),
            ("installGeneration", json!("1")),
            ("sha256", json!("custom")),
            ("version", json!("9.0.0")),
        ] {
            let mut row = original(patch);
            row[field] = v;
            assert!(!patch.matches(&row), "{field}");
        }
    }

    #[test]
    fn deleted_locally_modified_or_missing_scripts_are_never_replaced() {
        let root = tempfile::tempdir().unwrap();
        let dir = directory(root.path()).unwrap();
        let patch = &PATCHES[0];
        let script = dir.join(format!("{}.js", patch.key));
        let list = json!({"sources":[original(patch)],"removedOfficial":[]});
        put_json(root.path(), "sources.json", &list).unwrap();
        seed(root.path(), &index(patch), |_| unreachable!()).unwrap();
        assert!(!script.exists());
        fs::write(&script, b"user edit").unwrap();
        seed(root.path(), &index(patch), |_| unreachable!()).unwrap();
        assert_eq!(fs::read(&script).unwrap(), b"user edit");
        assert_eq!(registry(root.path()).unwrap(), list);
        let removed = json!({"sources":[],"removedOfficial":[patch.key]});
        put_json(root.path(), "sources.json", &removed).unwrap();
        seed(root.path(), &index(patch), |_| unreachable!()).unwrap();
        assert_eq!(registry(root.path()).unwrap(), removed);
    }

    #[test]
    #[ignore = "requires previous packaged sources via PARK_PREVIOUS_BUNDLE"]
    fn upgrade_original_five_and_preserve_all_local_fields() {
        crate::privacy::install(vec![7; 32]).unwrap();
        let old = PathBuf::from(std::env::var_os("PARK_PREVIOUS_BUNDLE").unwrap());
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path();
        let scripts = directory(root).unwrap();
        let mut index = json!({"sources":[]});
        let mut list = json!({"sources":[],"removedOfficial":["removed"]});
        let mut states = Vec::new();
        for patch in PATCHES {
            let name = format!("{}.js", patch.key);
            fs::copy(old.join(&name), scripts.join(&name)).unwrap();
            index["sources"]
                .as_array_mut()
                .unwrap()
                .push(json!({"key":patch.key,"version":patch.after,"file":name}));
            list["sources"]
                .as_array_mut()
                .unwrap()
                .push(original(patch));
            let state = format!("source_state_{}.json", patch.key);
            put_json(
                root,
                &state,
                &json!({"settings":{"demo":true},"data":{"session":"demo"}}),
            )
            .unwrap();
            states.push((state.clone(), fs::read(root.join(state)).unwrap()));
        }
        put_json(root, "sources.json", &list).unwrap();
        // Mismatched packages must not be installed.
        seed(root, &index, |_| Some(b"bad".to_vec())).unwrap();
        assert_eq!(registry(root).unwrap(), list);
        seed(root, &index, |name| fs::read(package().join(name)).ok()).unwrap();
        for (i, patch) in PATCHES.iter().enumerate() {
            list["sources"][i]["version"] = patch.after.into();
            list["sources"][i]["sha256"] = patch.new_hash.into();
            assert_eq!(
                hash(&fs::read(scripts.join(format!("{}.js", patch.key))).unwrap()),
                patch.new_hash
            );
        }
        assert_eq!(registry(root).unwrap(), list);
        for (name, bytes) in states {
            assert_eq!(fs::read(root.join(name)).unwrap(), bytes);
        }
        assert!(!pending(root).unwrap());
        seed(root, &index, |_| unreachable!()).unwrap();
    }
}
