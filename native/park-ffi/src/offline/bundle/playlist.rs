//! Parse each playlist exactly once. Playback, export and statistics consume
//! the same local resource allowlist and the same validated segment timeline.
use super::{asset, limited, string, StorageError};
use park_media::hls::{self, MediaList, Playlist, Segment};
use std::{collections::BTreeSet, path::Path};
use url::Url;

type Result<T> = std::result::Result<T, StorageError>;

pub(crate) struct RecordingPlaylist {
    pub resources: Vec<String>,
    pub bytes: u64,
    pub media: MediaList,
}

impl RecordingPlaylist {
    pub(crate) fn read(&self, dir: &Path, seg: &Segment) -> Result<Vec<u8>> {
        let relative = seg
            .url
            .path()
            .strip_prefix('/')
            .ok_or(StorageError::InvalidDownload)?;
        let path = asset(dir, relative)?;
        let key = path.to_str().ok_or(StorageError::InvalidDownload)?;
        if path != dir.join(relative)
            || self
                .resources
                .binary_search_by(|s| s.as_str().cmp(key))
                .is_err()
        {
            return Err(StorageError::InvalidDownload);
        }
        let bytes = limited(&path, hls::SEGMENT_LIMIT)?;
        if bytes.is_empty() {
            return Err(StorageError::UnavailableDownload);
        }
        Ok(bytes)
    }
}

#[derive(Default)]
struct Resources {
    paths: BTreeSet<String>,
    bytes: u64,
}

impl Resources {
    fn register(&mut self, dir: &Path, base: &Url, url: &Url) -> Result<()> {
        if url.origin() != base.origin() || url.query().is_some() || url.fragment().is_some() {
            return Err(StorageError::InvalidDownload);
        }
        let relative = url
            .path()
            .strip_prefix('/')
            .ok_or(StorageError::InvalidDownload)?;
        let file = asset(dir, relative)?;
        if file != dir.join(relative) {
            return Err(StorageError::InvalidDownload);
        }
        let bytes = file
            .metadata()
            .map_err(|_| StorageError::UnavailableDownload)?
            .len();
        if bytes == 0 {
            return Err(StorageError::UnavailableDownload);
        }
        if self.paths.insert(string(file)?) {
            self.bytes = self
                .bytes
                .checked_add(bytes)
                .ok_or(StorageError::InvalidDownload)?;
        }
        if self.paths.len() > 100_000 {
            return Err(StorageError::InvalidDownload);
        }
        Ok(())
    }

    fn validate_media(
        &mut self,
        dir: &Path,
        name: &str,
        base: &Url,
        list: &MediaList,
        recording: bool,
    ) -> Result<()> {
        if !list.ended || list.segments.is_empty() {
            return Err(StorageError::InvalidDownload);
        }
        let prefix = format!("/{name}.part.hls/");
        let recorded_fragments = recording
            && list
                .initialization
                .as_ref()
                .is_some_and(|init| init.url.path() == format!("{prefix}init.mp4"));
        for seg in list.initialization.iter().chain(&list.segments) {
            let file = seg
                .url
                .path()
                .strip_prefix(&prefix)
                .ok_or(StorageError::InvalidDownload)?;
            let valid = file == "init.mp4"
                || file.split_once('.').is_some_and(|(number, ext)| {
                    !number.is_empty()
                        && number.bytes().all(|b| b.is_ascii_digit())
                        && (matches!(ext, "ts" | "mp4")
                            || (recorded_fragments
                                && seg.kind == hls::Kind::Fragment
                                && ext == "m4s"))
                });
            if !valid || seg.encryption.is_some() {
                return Err(StorageError::InvalidDownload);
            }
            self.register(dir, base, &seg.url)?;
        }
        Ok(())
    }
}

fn parse_local(dir: &Path, name: &str) -> Result<(Url, Playlist)> {
    let base = Url::parse(&format!("https://offline.park.invalid/{name}"))
        .map_err(|_| StorageError::InvalidDownload)?;
    let file = asset(dir, name)?;
    if file != dir.join(name) {
        return Err(StorageError::InvalidDownload);
    }
    let bytes = limited(&file, hls::MANIFEST_LIMIT)?;
    let parsed = hls::parse(&bytes, &base, false).map_err(|_| StorageError::InvalidDownload)?;
    Ok((base, parsed))
}

pub(crate) fn recording_playlist(dir: &Path, volume: u32) -> Result<RecordingPlaylist> {
    let name = format!("{volume}.m3u8");
    let (base, Playlist::Media(media)) = parse_local(dir, &name)? else {
        return Err(StorageError::InvalidDownload);
    };
    let mut files = Resources::default();
    files.validate_media(dir, &name, &base, &media, true)?;
    Ok(RecordingPlaylist {
        bytes: files.bytes,
        resources: files.paths.into_iter().collect(),
        media,
    })
}

pub(crate) fn local_playlist(dir: &Path, name: &str) -> Result<Vec<String>> {
    let (base, playlist) = parse_local(dir, name)?;
    let mut files = Resources::default();
    match playlist {
        Playlist::Media(list) => files.validate_media(dir, name, &base, &list, false)?,
        Playlist::Master(items) if items.len() == 1 => {
            let item = &items[0];
            let audio = item.audio.as_ref().ok_or(StorageError::InvalidDownload)?;
            for (url, track) in [(&item.url, "video"), (audio, "audio")] {
                let expected = format!("{name}.part.tracks/{track}.m3u8");
                if url.path().strip_prefix('/') != Some(expected.as_str()) {
                    return Err(StorageError::InvalidDownload);
                }
                files.register(dir, &base, url)?;
                let (track_base, Playlist::Media(list)) = parse_local(dir, &expected)? else {
                    return Err(StorageError::InvalidDownload);
                };
                files.validate_media(dir, &expected, &track_base, &list, false)?;
            }
        }
        _ => return Err(StorageError::InvalidDownload),
    }
    Ok(files.paths.into_iter().collect())
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::fs;
    fn fixture() -> (tempfile::TempDir, std::path::PathBuf) {
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path().canonicalize().unwrap();
        let folder = root.join("0.m3u8.part.hls");
        fs::create_dir(&folder).unwrap();
        fs::write(folder.join("init.mp4"), b"init").unwrap();
        fs::write(folder.join("0.m4s"), b"fragment").unwrap();
        (dir, root)
    }
    fn write(dir: &Path, resource: &str) {
        fs::write(dir.join("0.m3u8"),format!("#EXTM3U\n#EXT-X-MAP:URI=\"0.m3u8.part.hls/init.mp4\"\n#EXTINF:2.5,\n{resource}\n#EXT-X-ENDLIST\n")).unwrap();
    }
    #[test]
    fn recorded_fragments_have_a_distinct_validated_layout() {
        let (_dir, path) = fixture();
        write(&path, "0.m3u8.part.hls/0.m4s");
        assert!(local_playlist(&path, "0.m3u8").is_err());
        let volume = recording_playlist(&path, 0).unwrap();
        assert_eq!(volume.bytes, 12);
        assert_eq!(volume.resources.len(), 2);
        assert_eq!(volume.media.segments[0].seconds, 2.5);
        assert_eq!(
            volume.read(&path, &volume.media.segments[0]).unwrap(),
            b"fragment"
        );
        fs::write(path.join("0.m3u8.part.hls/0.m4s"), b"").unwrap();
        assert!(volume.read(&path, &volume.media.segments[0]).is_err());
        assert!(recording_playlist(&path, 0).is_err());
    }

    #[test]
    fn rejects_cross_volume_paths_and_remote_or_credentialed_urls() {
        let (_dir, path) = fixture();
        for locator in [
            "1.m3u8.part.hls/0.m4s",
            "https://example.com/0.m3u8.part.hls/0.m4s",
            "0.m3u8.part.hls/0.m4s?token=demo",
            "0.m3u8.part.hls/0.m4s#demo",
            "../escape.ts",
        ] {
            write(&path, locator);
            assert!(recording_playlist(&path, 0).is_err());
        }
    }
}
