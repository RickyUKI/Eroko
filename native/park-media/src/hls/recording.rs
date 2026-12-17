//! A volume becomes visible by publishing its complete playlist last. Only
//! then may the capture cursor, total bytes and elapsed time move forward.
use super::{Error, HlsClient, Kind, Result, Segment, MANIFEST_LIMIT};
use crate::download::{atomic, atomic_parts};
use std::{
    fmt::Write,
    fs,
    path::Path,
    time::{Duration, Instant},
};
use tokio_util::sync::CancellationToken;

const MAX_ENTRIES: usize = 20_000;
const END: &[u8] = b"#EXT-X-ENDLIST\n";

struct Volume {
    number: u32,
    initialization: Option<Segment>,
    target: u64,
    count: usize,
    // Keep the serialized body, without header or ENDLIST. Appending never
    // rescans the duration list or reformats older segment paths.
    body: String,
}

impl Volume {
    fn new(number: u32, init: Option<&Segment>) -> Self {
        Self {
            number,
            initialization: init.cloned(),
            target: 1,
            count: 0,
            body: String::new(),
        }
    }

    fn accepts(&self, init: Option<&Segment>) -> bool {
        self.count < MAX_ENTRIES
            && self.body.len() < MANIFEST_LIMIT - 512
            && self
                .initialization
                .as_ref()
                .map(|s| (&s.url, &s.encryption))
                == init.map(|s| (&s.url, &s.encryption))
    }

    fn append(
        &mut self,
        dir: &Path,
        seg: &Segment,
        header: Option<&[u8]>,
        bytes: &[u8],
        token: &CancellationToken,
    ) -> Result<()> {
        check(token)?;
        let name = format!("{}.m3u8", self.number);
        let relative = format!("{name}.part.hls");
        let folder = dir.join(&relative);
        if self.count == 0 {
            match fs::create_dir(&folder) {
                Ok(()) => {}
                Err(e) if e.kind() == std::io::ErrorKind::AlreadyExists => {}
                Err(_) => return Err(Error::Storage),
            }
        }
        if !fs::symlink_metadata(&folder).is_ok_and(|m| m.is_dir()) {
            return Err(Error::Storage);
        }
        if self.count == 0 && self.initialization.is_some() {
            atomic(&folder, "init.mp4", header.ok_or(Error::Unavailable)?)?;
        }
        let ext = match seg.kind {
            Kind::TransportStream => "ts",
            Kind::Fragment => "m4s",
            Kind::Init => return Err(Error::Unavailable),
        };
        let file = format!("{}.{ext}", self.count);
        let target = self.target.max(seg.seconds.ceil() as u64);
        let version = if self.initialization.is_some() { 6 } else { 3 };
        let mut preamble = format!("#EXTM3U\n#EXT-X-VERSION:{version}\n#EXT-X-TARGETDURATION:{target}\n#EXT-X-MEDIA-SEQUENCE:0\n#EXT-X-PLAYLIST-TYPE:VOD\n");
        if self.initialization.is_some() {
            writeln!(preamble, "#EXT-X-MAP:URI=\"{relative}/init.mp4\"").unwrap();
        }
        let entry = format!("#EXTINF:{},\n{relative}/{file}\n", seg.seconds);
        let parts = [
            preamble.as_bytes(),
            self.body.as_bytes(),
            entry.as_bytes(),
            END,
        ];
        if parts.iter().map(|p| p.len()).sum::<usize>() > MANIFEST_LIMIT {
            return Err(Error::Limit);
        }
        atomic(&folder, &file, bytes)?;
        check(token)?;
        atomic_parts(dir, &name, &parts)?;
        self.body.push_str(&entry);
        self.count += 1;
        self.target = target;
        Ok(())
    }
}

fn check(token: &CancellationToken) -> Result<()> {
    if token.is_cancelled() {
        Err(Error::Cancelled)
    } else {
        Ok(())
    }
}

#[derive(Default)]
pub struct Capture {
    last: Option<u64>,
    current: Option<Volume>,
    seconds: f64,
    bytes: u64,
}

impl Capture {
    fn continue_volume(&self, seg: &Segment, init: Option<&Segment>, resumed: bool) -> bool {
        !resumed
            && !seg.discontinuity
            && self.last.and_then(|n| n.checked_add(1)) == Some(seg.sequence)
            && self.current.as_ref().is_some_and(|v| v.accepts(init))
    }

    fn next_number(&self) -> Result<u32> {
        self.current
            .as_ref()
            .map_or(Ok(0), |v| v.number.checked_add(1).ok_or(Error::Limit))
    }

    /// Follow only the live edge. On a reconnect discard an obsolete sequence
    /// cursor, and put the next received media in a fresh local volume.
    pub async fn follow(
        &mut self,
        client: &HlsClient,
        dir: &Path,
        token: &CancellationToken,
        mut committed: impl FnMut(f64, u64) -> Result<()>,
    ) -> Result<()> {
        if client.audio_url().is_some() {
            return Err(Error::Unavailable);
        }
        let url = client.video_url();
        let mut first_poll = true;
        let mut resumed = self.last.is_some();
        let mut last_advance = Instant::now();
        loop {
            check(token)?;
            let list = client.media(url, true, token).await?;
            let tail = list.segments.last().ok_or(Error::Unavailable)?.sequence;
            if first_poll && self.last.is_none_or(|last| tail < last) {
                self.last = Some(tail);
            }
            first_poll = false;
            let init = list.initialization.as_ref();
            for seg in list.segments {
                if self.last.is_some_and(|n| seg.sequence <= n) {
                    continue;
                }
                let data = client.segment(url, &seg, true, token).await?;
                let mut next = if self.continue_volume(&seg, init, resumed) {
                    None
                } else {
                    Some(Volume::new(self.next_number()?, init))
                };
                let header = match init {
                    Some(init) if next.is_some() => {
                        Some(client.segment(url, init, true, token).await?)
                    }
                    _ => None,
                };
                let bytes = self
                    .bytes
                    .checked_add(data.len() as u64)
                    .and_then(|n| n.checked_add(header.as_ref().map_or(0, |v| v.len() as u64)))
                    .ok_or(Error::Limit)?;
                let seconds = self.seconds + seg.seconds;
                if !seconds.is_finite() {
                    return Err(Error::Limit);
                }
                let volume = next
                    .as_mut()
                    .or(self.current.as_mut())
                    .ok_or(Error::Storage)?;
                volume.append(dir, &seg, header.as_deref(), &data, token)?;
                if let Some(next) = next {
                    self.current = Some(next);
                }
                self.last = Some(seg.sequence);
                self.bytes = bytes;
                self.seconds = seconds;
                resumed = false;
                last_advance = Instant::now();
                committed(seconds, bytes)?;
            }
            if list.ended {
                return Ok(());
            }
            if last_advance.elapsed() > Duration::from_secs(60) {
                return Err(Error::Unavailable);
            }
            let ms = (u64::from(list.target_seconds.unwrap_or(1)) * 500).clamp(500, 10000);
            tokio::select! {
                biased;
                _ = token.cancelled() => return Err(Error::Cancelled),
                _ = tokio::time::sleep(Duration::from_millis(ms)) => {}
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::hls::{parse, Playlist};

    fn segment(seq: u64, seconds: f64) -> Segment {
        Segment {
            url: "https://example.com/stream.ts?private=1".parse().unwrap(),
            kind: Kind::TransportStream,
            sequence: seq,
            seconds,
            discontinuity: false,
            encryption: None,
        }
    }

    #[test]
    fn volume_commit_is_atomic_and_retries_do_not_duplicate_entries() {
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path();
        let token = CancellationToken::new();
        let mut v = Volume::new(0, None);
        let path = root.join("0.m3u8");
        fs::create_dir(&path).unwrap();
        let first = segment(10, 3.25);
        assert!(v.append(root, &first, None, b"a", &token).is_err());
        assert_eq!(v.count, 0);
        assert!(v.body.is_empty());
        fs::remove_dir(&path).unwrap();
        v.append(root, &first, None, b"a", &token).unwrap();
        let before = fs::read(&path).unwrap();
        assert!(before.ends_with(END));
        let cancelled = CancellationToken::new();
        cancelled.cancel();
        assert!(matches!(
            v.append(root, &segment(11, 9.), None, b"b", &cancelled),
            Err(Error::Cancelled)
        ));
        assert_eq!(before, fs::read(&path).unwrap());
        v.append(root, &segment(11, 5.25), None, b"b", &token)
            .unwrap();
        let body = fs::read_to_string(path).unwrap();
        assert!(!body.contains("private"));
        let Playlist::Media(media) = parse(body.as_bytes(), &first.url, false).unwrap() else {
            panic!()
        };
        assert_eq!(media.target_seconds, Some(6));
        assert_eq!(media.segments.len(), 2);
        assert!(media.ended);
        assert!(media.segments[1].url.path().ends_with("/1.ts"));
    }

    #[test]
    fn rollover_on_gap_reconnect_discontinuity_header_or_limit() {
        let mut capture = Capture {
            last: Some(8),
            current: Some(Volume::new(7, None)),
            ..Default::default()
        };
        let mut seg = segment(9, 2.);
        assert!(capture.continue_volume(&seg, None, false));
        assert!(!capture.continue_volume(&seg, None, true));
        assert!(!capture.continue_volume(&segment(10, 2.), None, false));
        assert!(!capture.continue_volume(&seg, Some(&seg), false));
        seg.discontinuity = true;
        assert!(!capture.continue_volume(&seg, None, false));
        capture.current.as_mut().unwrap().count = MAX_ENTRIES;
        assert!(!capture.continue_volume(&segment(9, 2.), None, false));
        assert_eq!(capture.next_number().unwrap(), 8);
    }
}
