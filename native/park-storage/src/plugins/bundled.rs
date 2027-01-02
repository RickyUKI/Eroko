//! Packaged upgrades never touch private state. Hosts that do not opt into
//! manifest validation only accept explicitly reviewed byte-pinned transitions.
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
        before: "0.0.4",
        old_hash: "d4bf11d12ad1dc891530e56848fef053533e6d76beb0ca3a32be9e024e4b3178",
        after: "0.0.6",
        new_hash: "c4b61d287578d3ba2910d700b7b27ea4ee16dc18c9ba11e1a5226cd5f57dc2ac",
    },
    Patch {
        key: "gamcore",
        before: "0.0.5",
        old_hash: "45e169e6ecfc320e13a1e748eee70f5ef9664d74f4f03636cad051dc131ddac8",
        after: "0.0.6",
        new_hash: "c4b61d287578d3ba2910d700b7b27ea4ee16dc18c9ba11e1a5226cd5f57dc2ac",
    },
    Patch {
        key: "catalog-fc2",
        before: "0.0.13",
        old_hash: "19d68bf3e5613d6b2d2a0e8396017ecff31f64625ee9ea9fcdfab49848a52bf5",
        after: "0.0.15",
        new_hash: "74de2c1ade427688915318674acd1f42f30edff589c34f39fef04b5a5d13011b",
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
        before: "0.0.15",
        old_hash: "3ffd632707d27e08054099bfb34f1be6553f8d862b884f831b374424b780cc7b",
        after: "0.0.17",
        new_hash: "b42208c22b3dfe7a51ad95f65414b9e079d3887588876e231212fb516c5b7130",
    },
    Patch {
        key: "fansly",
        before: "0.0.16",
        old_hash: "69508e3af5eda9b645c5ff92aab1996c7f0152f5ba1bc3ce5d6df4452d3e4b03",
        after: "0.0.17",
        new_hash: "b42208c22b3dfe7a51ad95f65414b9e079d3887588876e231212fb516c5b7130",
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

pub(super) fn pinned(row: &Value, entry: &Value, bytes: &[u8]) -> bool {
    PATCHES.iter().any(|patch| {
        patch.matches(row) && entry["version"] == patch.after && hash(bytes) == patch.new_hash
    })
}

pub(super) fn upgrade(
    root: &Path,
    dir: &Path,
    index: &Value,
    registry: &mut Value,
    asset: &mut impl FnMut(&str) -> Option<Vec<u8>>,
    mut approve: impl FnMut(&Value, &Value, &[u8]) -> bool,
) -> Result<()> {
    // seed has already checked the unique keys and exact <key>.js paths.
    let entries: std::collections::HashMap<_, _> = index["sources"]
        .as_array()
        .ok_or(Error::InvalidJournal)?
        .iter()
        .filter_map(|entry| Some((entry["key"].as_str()?, entry)))
        .collect();
    let rows = registry["sources"]
        .as_array()
        .ok_or(Error::InvalidJournal)?;
    for i in 0..rows.len() {
        let row = &registry["sources"][i];
        let key = row["key"].as_str().ok_or(Error::InvalidJournal)?;
        let Some(&entry) = entries.get(key) else {
            continue;
        };
        // Only known official installations migrate. A URL install is private
        // even when its key or download address matches an official source.
        let packaged = match row["origin"].as_str() {
            Some("builtin") => row["url"] == "",
            Some("official") => true,
            _ => false,
        };
        if !packaged
            || row["version"] == entry["version"]
            || row.get("repositoryUrl").is_some()
            || registry["removedOfficial"]
                .as_array()
                .ok_or(Error::InvalidJournal)?
                .iter()
                .any(|value| value == key)
        {
            continue;
        }
        let name = format!("{key}.js");
        // Never follow a symlink, restore a missing script, or overwrite a
        // locally modified file just because the registry still has its hash.
        let path = dir.join(&name);
        if !fs::symlink_metadata(&path)
            .is_ok_and(|info| info.is_file() && info.len() <= 4 * 1024 * 1024)
        {
            continue;
        }
        let Ok(local) = fs::read(&path) else { continue };
        if row["sha256"] != hash(&local) {
            continue;
        }
        let Some(bytes) = asset(&name) else {
            continue;
        };
        if bytes.is_empty() || bytes.len() > 4 * 1024 * 1024 || !approve(row, entry, &bytes) {
            continue;
        }
        let mut previous = match InstallJournal::capture(root, key) {
            Ok(snapshot) => snapshot,
            Err(Error::PendingRecovery) => return Err(Error::PendingRecovery),
            // Unreadable private state must not block other sites.
            Err(_) => continue,
        };
        if previous.source.as_ref() != Some(row)
            || previous.was_removed != Some(false)
            || previous
                .code
                .as_ref()
                .is_none_or(|code| code.as_bytes() != local)
        {
            continue;
        }

        let journal = format!("source_install_{key}.json");
        let updated = &mut registry["sources"][i];
        updated["version"] = entry["version"].clone();
        updated["sha256"] = hash(&bytes).into();
        updated["origin"] = "builtin".into();
        updated["url"] = "".into();
        // A previous manual restore has an explicit session generation. Use
        // the new script digest as the generation, just like a fresh seed.
        updated
            .as_object_mut()
            .ok_or(Error::InvalidJournal)?
            .remove("installGeneration");
        // Reuse the encrypted per-source journal. Retain a complete snapshot
        // for older recovery readers. No initialization, state or cookie writes.
        previous.bundled_patch = Some(true);
        previous.next_cookies = Some(previous.cookies.clone());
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
    fn sync_migrates_intact_official_scripts_without_changing_local_choices() {
        crate::privacy::install(vec![7; 32]).unwrap();
        let temp = tempfile::tempdir().unwrap();
        let root = temp.path();
        let dir = directory(root).unwrap();
        let keys = [
            "personal",
            "remote",
            "linked",
            "disabled",
            "removed",
            "edited",
            "missing",
            "malformed",
            "retry",
            "demo",
            "unknown",
            "custom_builtin",
            "linked_official",
            "remote_off",
        ];
        let mut rows = Vec::new();
        let mut entries = Vec::new();
        for key in keys {
            let file = format!("{key}.js");
            let mut row = json!({"key":key, "version":"0.0.1", "sha256":hash(b"old"),
                "url":"", "origin":"builtin", "enabled":true});
            match key {
                "personal" => row["origin"] = "url".into(),
                "remote" | "remote_off" | "linked_official" => {
                    row["origin"] = "official".into();
                    row["url"] = "https://example.org/old.js".into();
                    row["installGeneration"] = "previous".into();
                    row["enabled"] = (key != "remote_off").into();
                    row["order"] = 21.into();
                    row["categoryOverride"] = "demo".into();
                    if key == "linked_official" {
                        row["repositoryUrl"] = "https://example.org/".into();
                    }
                }
                "unknown" => {
                    row.as_object_mut().unwrap().remove("origin");
                }
                "custom_builtin" => row["url"] = "https://example.org/private.js".into(),
                "linked" => row["repositoryUrl"] = "https://example.org/".into(),
                "disabled" => row["enabled"] = false.into(),
                "malformed" => fs::write(root.join("source_state_malformed.json"), b"{").unwrap(),
                _ => (),
            }
            if key != "missing" {
                fs::write(
                    dir.join(&file),
                    if key == "edited" { "user" } else { "old" },
                )
                .unwrap();
            }
            rows.push(row);
            entries.push(json!({"key":key,"version":"0.0.2","file":file}));
        }
        let index = json!({"sources":entries});
        let mut expected = json!({"sources":rows, "removedOfficial":["removed"]});
        put_json(root, "sources.json", &expected).unwrap();
        for retry in [false, true] {
            seed_with_updates(
                root,
                &index,
                |name| {
                    assert!(matches!(
                        name,
                        "malformed.js"
                            | "retry.js"
                            | "demo.js"
                            | "remote.js"
                            | "remote_off.js"
                            | "disabled.js"
                    ));
                    if name == "retry.js" && !retry {
                        None
                    } else {
                        Some(b"new".to_vec())
                    }
                },
                |_, _, _| true,
            )
            .unwrap();
            for row in expected["sources"].as_array_mut().unwrap() {
                let key = row["key"].as_str().unwrap();
                if matches!(key, "remote" | "remote_off" | "disabled" | "demo")
                    || (retry && key == "retry")
                {
                    assert_eq!(fs::read(dir.join(format!("{key}.js"))).unwrap(), b"new");
                    row["version"] = "0.0.2".into();
                    row["sha256"] = hash(b"new").into();
                    row["origin"] = "builtin".into();
                    row["url"] = "".into();
                    row.as_object_mut().unwrap().remove("installGeneration");
                }
            }
            assert_eq!(registry(root).unwrap(), expected);
            assert_eq!(fs::read(dir.join("edited.js")).unwrap(), b"user");
            assert!(!dir.join("missing.js").exists());
            assert!(!pending(root).unwrap());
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
        // One installed file per source, even when multiple versions can upgrade.
        let mut installed = Vec::new();
        for patch in PATCHES {
            let name = format!("{}.js", patch.key);
            if hash(&fs::read(old.join(&name)).unwrap()) != patch.old_hash {
                continue;
            }
            installed.push(patch);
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
        assert_eq!(installed.len(), 5, "expected all five original scripts");
        put_json(root, "sources.json", &list).unwrap();
        // Mismatched packages must not be installed.
        seed(root, &index, |_| Some(b"bad".to_vec())).unwrap();
        assert_eq!(registry(root).unwrap(), list);
        seed(root, &index, |name| fs::read(package().join(name)).ok()).unwrap();
        for (i, patch) in installed.iter().enumerate() {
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
