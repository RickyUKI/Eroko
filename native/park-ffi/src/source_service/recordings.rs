use super::*;
use crate::{BundleFile, ProgressStore};
use park_media::hls::{self, HlsClient};
use park_storage::recordings as storage;
use std::path::Path;
use std::sync::atomic::{AtomicBool, Ordering};

#[derive(uniffi::Object)]
pub struct LiveRecording {
    recording: storage::Recording,
    source: String,
    work: String,
    used: AtomicBool,
}
pub(super) fn allocate(
    store: &ProgressStore,
    source: &str,
    work: &str,
    title: &str,
    default_directory: &str,
    request: &Request,
) -> Result<storage::Recording> {
    let cfg = library_updates::settings(store)?;
    let dir = cfg["downloadDirectory"]
        .as_str()
        .filter(|s| !s.is_empty())
        .unwrap_or(default_directory);
    let (id, started) = {
        let db = store.lock().map_err(|_| SourceFailure::Storage)?;
        db.query_row("SELECT lower(hex(randomblob(4))||'-'||hex(randomblob(2))||'-4'||substr(hex(randomblob(2)),2)||'-8'||substr(hex(randomblob(2)),2)||'-'||hex(randomblob(6))),strftime('%Y-%m-%dT%H:%M:%fZ','now')",[],|r|Ok((r.get::<_,String>(0)?,r.get::<_,String>(1)?))).map_err(|_|SourceFailure::Storage)?
    };
    if request.cancelled.is_cancelled() {
        return Err(SourceFailure::Cancelled);
    }
    storage::Recording::create(
        &store.root,
        Path::new(dir),
        &id,
        source,
        work,
        title,
        &started,
    )
    .map_err(|_| SourceFailure::Storage)
}

#[uniffi::export]
impl SourceService {
    pub fn create_recording(
        &self,
        store: Arc<ProgressStore>,
        source: String,
        work: String,
        title: String,
        default_directory: String,
        request: Arc<Request>,
    ) -> Result<Arc<LiveRecording>> {
        let manifest = self.catalog.manifest(&source, plugins::budget(&request))?;
        if manifest["category"] != "live"
            || manifest["type"] != "video"
            || manifest["capabilities"]["videos"] != true
        {
            return Err(SourceFailure::Unsupported);
        }
        let recording = allocate(&store, &source, &work, &title, &default_directory, &request)?;
        Ok(Arc::new(LiveRecording {
            recording,
            source,
            work,
            used: AtomicBool::new(false),
        }))
    }
}
#[uniffi::export]
impl LiveRecording {
    pub fn id(&self) -> String {
        self.recording.id.clone()
    }
    pub fn capture(&self, service: Arc<SourceService>, request: Arc<Request>) -> Result<()> {
        if self.used.swap(true, Ordering::SeqCst) {
            return Err(SourceFailure::Unsupported);
        }
        let mut capture = hls::recording::Capture::default();
        let (mut seconds, mut bytes, mut failures) = (0., 0, 0);
        let result = loop {
            if request.cancelled.is_cancelled() {
                break Ok(());
            }
            let previous = bytes;
            let run = (|| -> Result<()> {
                let lines = service.video_lines(
                    self.source.clone(),
                    self.work.clone(),
                    "_".into(),
                    request.clone(),
                )?;
                let Some(line) = lines
                    .grant
                    .iter()
                    .find(|s| s.hls && s.preferred)
                    .or_else(|| lines.grant.iter().find(|s| s.hls))
                else {
                    return Err(SourceFailure::Unsupported);
                };
                if !lines.live {
                    return Err(SourceFailure::Unsupported);
                }
                let session = service
                    .routes
                    .sessions
                    .partition(&self.source, Purpose::Media)
                    .map_err(|_| SourceFailure::Storage)?;
                let client = HlsClient::new_with_browser(
                    service.routes.transport.clone(),
                    session,
                    line.clone(),
                    self.source.clone(),
                    service.routes.browser.clone(),
                )?;
                if client.audio_url().is_some() {
                    return Err(SourceFailure::Unsupported);
                }
                service.routes.runtime.block_on(capture.follow(
                    &client,
                    &self.recording.directory,
                    &request.cancelled,
                    |s, b| {
                        seconds = s;
                        bytes = b;
                        self.recording
                            .update(s, b, "recording")
                            .map_err(|_| park_media::Error::Storage)
                    },
                ))?;
                Ok(())
            })();
            if request.cancelled.is_cancelled() {
                break Ok(());
            }
            if run.is_ok() || !matches!(run, Err(SourceFailure::Unavailable)) {
                break run;
            }
            if bytes > previous {
                failures = 0
            }
            failures += 1;
            if failures > 5 {
                break run;
            }
            service.routes.runtime.block_on(async{tokio::select!{_=request.cancelled.cancelled()=>(),_=tokio::time::sleep(Duration::from_secs(failures*2))=>()}});
        };
        self.recording
            .update(
                seconds,
                bytes,
                if result.is_ok() { "finished" } else { "failed" },
            )
            .map_err(|_| SourceFailure::Storage)?;
        result
    }
}
#[uniffi::export]
impl ProgressStore {
    pub fn delete_recording(&self, id: String) -> Result<()> {
        storage::delete(&self.root, &id).map_err(|_| SourceFailure::Storage)
    }
    pub fn live_recordings(&self) -> Result<String> {
        let rows =
            storage::view(&self.root, recording_stats).map_err(|_| SourceFailure::Storage)?;
        serde_json::to_string(&rows).map_err(|_| SourceFailure::Storage)
    }
    pub fn recording_volume(&self, id: String, volume: u32) -> Result<BundleFile> {
        let dir = storage::directory(&self.root, &id).map_err(|_| SourceFailure::Storage)?;
        let name = format!("{volume}.m3u8");
        let resources = crate::offline::recording_playlist(&dir, volume)
            .map_err(|_| SourceFailure::Storage)?
            .resources;
        let path = crate::offline::asset(&dir, &name)
            .map_err(|_| SourceFailure::Storage)?
            .into_os_string()
            .into_string()
            .map_err(|_| SourceFailure::Storage)?;
        Ok(BundleFile { path, resources })
    }

    pub fn play_recording_volume(
        &self,
        id: String,
        volume: u32,
        request: Arc<Request>,
    ) -> Result<Arc<PlaybackSession>> {
        request.check().map_err(|_| SourceFailure::Cancelled)?;
        offline_route(self.recording_volume(id, volume)?, &request)
    }
}

fn recording_stats(
    dir: &Path,
    volumes: &[u32],
) -> std::result::Result<(f64, u64), park_storage::backup::Error> {
    use park_storage::backup::Error;
    let mut seconds = 0.0;
    let mut bytes: u64 = 0;
    for &volume in volumes {
        let checked =
            crate::offline::recording_playlist(dir, volume).map_err(|_| Error::Invalid)?;
        bytes = bytes.checked_add(checked.bytes).ok_or(Error::Invalid)?;
        seconds += checked
            .media
            .segments
            .iter()
            .map(|seg| seg.seconds)
            .sum::<f64>();
        if !seconds.is_finite() {
            return Err(Error::Invalid);
        }
    }
    Ok((seconds, bytes))
}

#[uniffi::export]
impl ProgressStore {
    pub fn delete_recording_volume(&self, id: String, volume: u32) -> Result<()> {
        storage::delete_volume(&self.root, &id, volume, recording_stats)
            .map_err(|_| SourceFailure::Storage)
    }

    /// Only read verified local HLS fragments. Keep memory bounded by a few segments.
    pub fn export_recording_mp4(
        &self,
        id: String,
        volume: u32,
        destination: String,
        request: Arc<Request>,
    ) -> Result<()> {
        use std::io::Write;
        let io = |_| SourceFailure::Storage;
        let (dir, _lock) =
            storage::read_finished(&self.root, &id, volume).map_err(|_| SourceFailure::Storage)?;
        request.check().map_err(|_| SourceFailure::Cancelled)?;
        let checked =
            crate::offline::recording_playlist(&dir, volume).map_err(|_| SourceFailure::Storage)?;
        let list = &checked.media;
        let destination = Path::new(&destination);
        let mut out =
            tempfile::NamedTempFile::new_in(destination.parent().ok_or(SourceFailure::Storage)?)
                .map_err(io)?;
        let load = |segment: &hls::Segment| -> Result<Vec<u8>> {
            request.check().map_err(|_| SourceFailure::Cancelled)?;
            checked
                .read(&dir, segment)
                .map_err(|_| SourceFailure::Storage)
        };
        if let Some(init) = &list.initialization {
            out.write_all(&load(init)?).map_err(io)?;
            for seg in &list.segments {
                out.write_all(&load(seg)?).map_err(io)?;
            }
        } else {
            let first = list.segments.first().ok_or(SourceFailure::Unavailable)?;
            let boot = hls::remux::Bootstrap::new(load(first)?)?;
            let mut offset = 0.;
            for (index, seg) in list.segments.iter().enumerate() {
                let data;
                let bytes = if index == 0 {
                    boot.first()
                } else {
                    data = load(seg)?;
                    &data
                };
                let window = boot.window(index, bytes, offset, 0., &request.cancelled)?;
                if index == 0 {
                    out.write_all(&window.initialization).map_err(io)?;
                }
                out.write_all(&window.media).map_err(io)?;
                offset += seg.seconds;
            }
        }
        request.check().map_err(|_| SourceFailure::Cancelled)?;
        out.as_file().sync_all().map_err(io)?;
        request.check().map_err(|_| SourceFailure::Cancelled)?;
        out.persist_noclobber(destination)
            .map_err(|_| SourceFailure::Storage)?;
        Ok(())
    }
}
