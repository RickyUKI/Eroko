mod resume;
mod segment_journal;
use crate::{
    hls::{self, HlsClient, Kind},
    Error, VideoSource,
};
use http::{header, Method};
use park_net::{Request, Session, Transport};
use serde_json::{json, Value};
use sha2::{Digest, Sha256};
use std::{
    fs,
    io::{Read, Write},
    path::{Path, PathBuf},
    sync::Arc,
    time::Duration,
};
use tokio_util::sync::CancellationToken;
type Result<T> = std::result::Result<T, Error>;
fn hash(value: &str) -> String {
    format!("{:x}", Sha256::digest(value.as_bytes()))
}
pub fn selection(sources: &[VideoSource], index: usize, episode: &str) -> Result<Value> {
    let chosen = sources.get(index).ok_or(Error::Unavailable)?;
    extension(chosen, false)?;
    let matches = sources
        .iter()
        .enumerate()
        .filter(|(_, s)| {
            s.quality == chosen.quality
                && s.selection_format == chosen.selection_format
                && s.label == chosen.label
        })
        .collect::<Vec<_>>();
    let origin = chosen.url.origin();
    let ordinal = matches
        .iter()
        .position(|(i, _)| *i == index)
        .ok_or(Error::Unavailable)?;
    Ok(json!({
        "quality": chosen.quality, "format": chosen.selection_format, "label": chosen.label,
        "address": hash(&format!("{}{}", origin.ascii_serialization(), chosen.url.path())),
        "origin": hash(&origin.ascii_serialization()), "episode": episode,
        "ordinal": ordinal, "count": matches.len(),
        "originCount": matches.iter().filter(|(_, s)| s.url.origin() == origin).count()
    }))
}
pub fn select<'a>(
    sources: &'a [VideoSource],
    selection: &Value,
    quality: u32,
    episode: &str,
) -> Result<&'a VideoSource> {
    if selection.is_null() {
        return sources
            .iter()
            .find(|s| quality != 0 && s.quality == quality)
            .or_else(|| sources.iter().find(|s| s.preferred))
            .or(sources.first())
            .ok_or(Error::Unavailable);
    }
    let matches: Vec<_> = sources
        .iter()
        .filter(|s| {
            selection["quality"] == s.quality
                && selection["format"] == s.selection_format
                && selection["label"] == s.label
        })
        .collect();
    let unique = |v: Vec<&'a VideoSource>| if v.len() == 1 { Some(v[0]) } else { None };
    if let Some(s) = unique(
        matches
            .iter()
            .copied()
            .filter(|s| {
                selection["address"]
                    == hash(&format!(
                        "{}{}",
                        s.url.origin().ascii_serialization(),
                        s.url.path()
                    ))
            })
            .collect(),
    ) {
        return Ok(s);
    }
    if selection["originCount"] == 1 {
        if let Some(s) = unique(
            matches
                .iter()
                .copied()
                .filter(|s| selection["origin"] == hash(&s.url.origin().ascii_serialization()))
                .collect(),
        ) {
            return Ok(s);
        }
    }
    if selection["count"].as_u64() == Some(matches.len() as u64) {
        if matches.len() == 1 {
            return Ok(matches[0]);
        }
        if selection["episode"] != episode {
            return selection["ordinal"]
                .as_u64()
                .and_then(|i| usize::try_from(i).ok())
                .and_then(|i| matches.get(i).copied())
                .ok_or(Error::Unavailable);
        }
    }
    Err(Error::Unavailable)
}
fn io<T>(r: std::io::Result<T>) -> Result<T> {
    r.map_err(|_| Error::Storage)
}
fn net(e: park_net::Error) -> Error {
    if e == park_net::Error::Cancelled {
        Error::Cancelled
    } else {
        Error::Unavailable
    }
}
pub fn extension(s: &VideoSource, playlist: bool) -> Result<&str> {
    if s.hls {
        return Ok(if playlist || s.audio.is_some() {
            "m3u8"
        } else {
            "mp4"
        });
    }
    match s.format.as_str() {
        "mp4" | "webm" | "mkv" | "mov" | "mp3" | "m4a" | "aac" | "wav" | "flac" | "ogg"
        | "opus" => Ok(s.format.as_str()),
        _ => Err(Error::Unavailable),
    }
}
fn file(dir: &Path, name: &str) -> Result<PathBuf> {
    if name.is_empty()
        || !name
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'_' | b'-' | b'.'))
        || name.starts_with('.')
    {
        return Err(Error::Unavailable);
    }
    let p = dir.join(name);
    match fs::symlink_metadata(&p) {
        Ok(m) if m.is_file() => (),
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => (),
        _ => return Err(Error::Storage),
    }
    Ok(p)
}
pub(crate) fn atomic(dir: &Path, name: &str, bytes: &[u8]) -> Result<()> {
    atomic_parts(dir, name, &[bytes])
}

// A playlist is committed as one document even when its preformatted body
// and the newly added record are stored in separate buffers.
pub(crate) fn atomic_parts(dir: &Path, name: &str, parts: &[&[u8]]) -> Result<()> {
    let mut t = io(tempfile::NamedTempFile::new_in(dir))?;
    for bytes in parts {
        io(t.write_all(bytes))?;
    }
    io(t.as_file().sync_all())?;
    t.persist(file(dir, name)?).map_err(|_| Error::Storage)?;
    Ok(())
}
pub async fn attachment(
    transport: &Transport,
    session: &Session,
    line: &VideoSource,
    limit: usize,
    cancel: &CancellationToken,
) -> Result<Vec<u8>> {
    let req = Request {
        url: line.url.clone(),
        method: Method::GET,
        headers: line.headers.clone(),
        body: None,
        connect_address: None,
        follow_redirects: true,
    };
    let mut response = transport
        .open_media(
            session,
            &line.domains,
            req,
            Duration::from_secs(60),
            cancel,
            line.session_scope,
        )
        .await
        .map_err(net)?;
    if !response.status.is_success()
        || response
            .headers
            .get(header::CONTENT_ENCODING)
            .is_some_and(|v| v != "identity")
    {
        return Err(Error::Unavailable);
    }
    let mut bytes = Vec::new();
    while let Some(chunk) = response.next_chunk().await.map_err(net)? {
        if chunk.len() > limit - bytes.len() {
            return Err(Error::Limit);
        }
        bytes.extend_from_slice(&chunk);
    }
    Ok(bytes)
}
/// 游戏渠道下载是全新的独立文件，只接受文件响应，不把错误页面作为成品交付。
pub type GameProgress<'a> = &'a (dyn Fn(u64, Option<u64>) -> Result<()> + Sync);

pub async fn game_file(
    transport: &Transport,
    session: &Session,
    line: &VideoSource,
    dir: &Path,
    cancel: &CancellationToken,
    progress: Option<GameProgress<'_>>,
) -> Result<PathBuf> {
    direct_file(
        transport, session, line, dir, "file", cancel, true, None, progress,
    )
    .await
}

enum DirectFailure {
    RangeExpired,
    Transfer(park_net::Error),
    Permanent(Error),
}

impl From<Error> for DirectFailure {
    fn from(error: Error) -> Self {
        Self::Permanent(error)
    }
}

async fn direct_file(
    transport: &Transport,
    session: &Session,
    line: &VideoSource,
    dir: &Path,
    name: &str,
    cancel: &CancellationToken,
    game: bool,
    selection: Option<&Value>,
    progress: Option<GameProgress<'_>>,
) -> Result<PathBuf> {
    let mut retries = crate::read_retry::MediaReadRetries::default();
    let mut allow_resume = !game;
    loop {
        // 每次先关闭上次的文件和响应，再用当前文件长度及校验标记决定是否续传。
        match direct_attempt(
            transport,
            session,
            line,
            dir,
            name,
            cancel,
            game,
            selection,
            progress,
            allow_resume,
        )
        .await
        {
            Ok(path) => return Ok(path),
            Err(DirectFailure::RangeExpired) if allow_resume => {
                // A stale range allows one full GET within the shared retry
                // budget. Keep the original partial file until a valid reply.
                retries
                    .wait(park_net::Error::Network, cancel)
                    .await
                    .map_err(net)?;
                allow_resume = false;
            }
            Err(DirectFailure::RangeExpired) => return Err(Error::Unavailable),
            Err(DirectFailure::Permanent(error)) => return Err(error),
            Err(DirectFailure::Transfer(error)) if game => return Err(net(error)),
            Err(DirectFailure::Transfer(error)) => {
                retries.wait(error, cancel).await.map_err(net)?
            }
        }
    }
}

async fn direct_attempt(
    transport: &Transport,
    session: &Session,
    line: &VideoSource,
    dir: &Path,
    name: &str,
    cancel: &CancellationToken,
    game: bool,
    selection: Option<&Value>,
    progress: Option<GameProgress<'_>>,
    allow_resume: bool,
) -> std::result::Result<PathBuf, DirectFailure> {
    let path = file(dir, &format!("{name}.part"))?;
    let journal = format!("{name}.part.json");
    let info = file(dir, &journal)?;
    // 同一路径的不同线路也可能共用 ETag 或 Last-Modified。只在同一逻辑选择内续传。
    let address = hash(
        &json!([
            line.url.origin().ascii_serialization(),
            line.url.path(),
            selection
        ])
        .to_string(),
    );
    if cancel.is_cancelled() {
        return Err(Error::Cancelled.into());
    }
    let prior = if allow_resume {
        resume::load(&info, &path, &address)
    } else {
        None
    };
    let mut headers = line.headers.clone();
    headers.remove(header::RANGE);
    headers.remove(header::IF_RANGE);
    if let Some(previous) = &prior {
        previous.request(&mut headers)?;
    }
    let request = Request {
        url: line.url.clone(),
        method: Method::GET,
        headers,
        body: None,
        connect_address: None,
        follow_redirects: true,
    };
    let timeout = Duration::from_secs(if game { 3600 } else { 15 });
    let mut response = transport
        .open_media(
            session,
            &line.domains,
            request,
            timeout,
            cancel,
            line.session_scope,
        )
        .await
        .map_err(DirectFailure::Transfer)?;
    if crate::read_retry::transient_status(response.status) {
        return Err(DirectFailure::Transfer(park_net::Error::Network));
    }
    if response.status.as_u16() == 416 && prior.is_some() {
        return Err(DirectFailure::RangeExpired);
    }
    let transfer = resume::validate(
        prior.as_ref(),
        response.status.as_u16(),
        &response.headers,
        game,
    )?;
    let (mut offset, length) = (transfer.offset, transfer.total);
    if cancel.is_cancelled() {
        return Err(Error::Cancelled.into());
    }
    let mut output = io(fs::OpenOptions::new()
        .create(true)
        .write(true)
        .truncate(offset == 0)
        .append(offset != 0)
        .open(&path))?;
    if io(output.metadata())?.len() != offset {
        return Err(Error::Storage.into());
    }
    atomic(
        dir,
        &journal,
        json!({"validator":transfer.validator,"address":address,"length":length})
            .to_string()
            .as_bytes(),
    )?;
    let mut last_report = None;
    if !game {
        response.idle_timeout(timeout);
    }
    while let Some(data) = response
        .next_chunk()
        .await
        .map_err(DirectFailure::Transfer)?
    {
        if data.is_empty() {
            continue;
        }
        if !game {
            response.idle_timeout(timeout);
        }
        offset = offset.checked_add(data.len() as u64).ok_or(Error::Limit)?;
        if length.is_some_and(|n| offset > n) {
            return Err(Error::Unavailable.into());
        }
        io(output.write_all(&data))?;
        if let Some(report) = progress {
            if last_report
                .is_none_or(|at: std::time::Instant| at.elapsed() >= Duration::from_millis(500))
            {
                report(offset, length)?;
                last_report = Some(std::time::Instant::now());
            }
        }
    }
    if offset == 0 || length.is_some_and(|n| offset != n) {
        return Err(DirectFailure::Transfer(park_net::Error::Network));
    }
    if cancel.is_cancelled() {
        return Err(Error::Cancelled.into());
    }
    io(output.sync_all())?;
    if io(output.metadata())?.len() != offset {
        return Err(Error::Storage.into());
    }
    drop(output);
    let mut prefix = Vec::new();
    io(io(fs::File::open(&path))?.take(64).read_to_end(&mut prefix))?;
    let text = String::from_utf8_lossy(&prefix);
    let text = text.trim_start_matches('\u{feff}').trim_start();
    if text.starts_with('<') || text.starts_with('{') || text.starts_with("#EXTM3U") {
        return Err(Error::Unavailable.into());
    }
    Ok(path)
}

fn subdirectory(dir: &Path, name: &str) -> Result<PathBuf> {
    let path = dir.join(name);
    if !io(path.try_exists())? {
        io(fs::create_dir(&path))?;
    }
    if !io(fs::symlink_metadata(&path))?.is_dir() || io(path.canonicalize())? != path {
        return Err(Error::Storage);
    }
    Ok(path)
}
// A VOD playlist can be re-issued with a new expiry or token. Only ignore
// these fields for a saved line selection. All segment and key URLs, including
// their queries, remain part of the identity; requests always use the full URL.
fn playlist_identity(url: &url::Url, selection: Option<&Value>) -> url::Url {
    let mut identity = url.clone();
    if selection.is_some_and(|line| line["address"].is_string()) && url.query().is_some() {
        let fields: Vec<_> = url
            .query()
            .unwrap_or_default()
            .split('&')
            .filter(|field| {
                !matches!(
                    field.split_once('=').map(|(key, _)| key),
                    Some("expires" | "exp" | "token" | "signature" | "sig")
                )
            })
            .collect();
        identity.set_query((!fields.is_empty()).then(|| fields.join("&")).as_deref());
    }
    identity
}

/// Preserve the v1 journal identity byte-for-byte without retaining a second
/// JSON copy of the whole playlist (including every key URI and IV).
fn signature(
    url: &url::Url,
    segments: &[&hls::Segment],
    selection: Option<&Value>,
) -> Result<String> {
    let mut digest = Sha256::new();
    digest.update(b"[");
    digest.update(json!(url.as_str()).to_string());
    digest.update(b",");
    digest.update(json!(selection).to_string());
    let mut buffer = Vec::new();
    for segment in segments {
        let mut item = vec![json!(segment.url.as_str()), json!(segment.seconds)];
        match segment.kind {
            Kind::Init => item.push(json!("initialization")),
            Kind::Fragment => item.push(json!("fragment")),
            _ => (),
        }
        if let Some(key) = &segment.encryption {
            item.extend([
                json!(key.url.as_str()),
                json!(key.iv),
                json!(segment.sequence.to_string()),
            ]);
        }
        digest.update(b",");
        buffer.clear();
        serde_json::to_writer(&mut buffer, &item).map_err(|_| Error::Unavailable)?;
        digest.update(&buffer);
    }
    digest.update(b"]");
    Ok(format!("{:x}", digest.finalize()))
}
async fn track(
    client: &HlsClient,
    url: &url::Url,
    dir: &Path,
    name: &str,
    keep: bool,
    selection: Option<&Value>,
    cancel: &CancellationToken,
) -> Result<PathBuf> {
    let list = client.media(url, false, cancel).await?;
    if !list.ended || list.segments.is_empty() {
        return Err(Error::Unavailable);
    }
    let base = format!("{name}.part.hls");
    let pieces = subdirectory(dir, &base)?;
    let segments: Vec<_> = list.initialization.iter().chain(&list.segments).collect();
    let identity = playlist_identity(url, selection);
    let digest = signature(&identity, &segments, selection)?;
    let receipt = file(&pieces, "state.json")?;
    let previous: Value = fs::File::open(&receipt)
        .ok()
        .and_then(|f| {
            serde_json::from_reader(std::io::BufReader::new(f.take(16 * 1024 * 1024))).ok()
        })
        .unwrap_or(Value::Null);
    let records = file(&pieces, "segment-digests")?;
    let current = io(segment_journal::matches(&records, &digest))?;
    let legacy = (&identity != url && (!current && records.exists() || previous.is_object()))
        .then(|| signature(url, &segments, selection))
        .transpose()?;
    let old_hashes = (previous["signature"] == digest
        || legacy
            .as_ref()
            .is_some_and(|old| previous["signature"] == *old))
    .then(|| previous["segments"].as_object())
    .flatten();
    // 每个定长槽位只属于当前播放列表签名，恢复时仍校验分片文件的 SHA-256。
    if !current {
        let prior = legacy
            .as_ref()
            .map(|old| segment_journal::matches(&records, old))
            .transpose();
        if io(prior)? == Some(true) {
            // Upgrade only the validated header. Each segment is verified again below.
            let mut file = io(fs::OpenOptions::new().write(true).open(&records))?;
            io(file.write_all(digest.as_bytes()))?;
            io(file.sync_data())?;
        } else {
            atomic(&pieces, "segment-digests", digest.as_bytes())?;
        }
    }
    let mut journal = io(segment_journal::Journal::open(&records))?;
    let mut local = format!(
        "#EXTM3U\n#EXT-X-VERSION:7\n#EXT-X-TARGETDURATION:{}\n#EXT-X-MEDIA-SEQUENCE:0\n",
        list.segments
            .iter()
            .map(|s| s.seconds.ceil() as u64)
            .max()
            .unwrap_or(1)
            .max(1)
    );
    let mut movie = if keep {
        None
    } else {
        Some(io(tempfile::NamedTempFile::new_in(dir))?)
    };
    let mut bootstrap = None;
    let mut elapsed = 0.;
    let mut epoch = 0.;
    let mut initialization = None;
    for (i, seg) in segments.iter().enumerate() {
        if cancel.is_cancelled() {
            return Err(Error::Cancelled);
        }
        let ext = if seg.kind == Kind::TransportStream {
            "ts"
        } else {
            "mp4"
        };
        let name = format!("{i}.{ext}");
        let path = file(&pieces, &name)?;
        let receipt = io(journal.get(i))?;
        let expected = receipt.as_deref().or_else(|| {
            old_hashes
                .and_then(|map| map.get(&i.to_string()))
                .and_then(Value::as_str)
        });
        let existing = if let Some(expected) = expected {
            fs::metadata(&path)
                .ok()
                .filter(|m| m.len() > 0 && m.len() <= hls::SEGMENT_LIMIT as u64)
                .and_then(|_| fs::read(&path).ok())
                .filter(|b| format!("{:x}", Sha256::digest(b)) == expected)
        } else {
            None
        };
        let bytes = match existing {
            Some(bytes) => bytes,
            None => {
                let bytes = client.segment(url, seg, false, cancel).await?;
                if cancel.is_cancelled() {
                    return Err(Error::Cancelled);
                }
                atomic(&pieces, &name, &bytes)?;
                io(journal.record(i, &format!("{:x}", Sha256::digest(&bytes))))?;
                bytes
            }
        };
        if seg.discontinuity {
            local.push_str("#EXT-X-DISCONTINUITY\n");
        }
        if seg.kind == Kind::Init {
            local.push_str(&format!("#EXT-X-MAP:URI=\"{base}/{name}\"\n"));
        } else {
            local.push_str(&format!("#EXTINF:{},\n{base}/{name}\n", seg.seconds));
        }
        if let Some(out) = movie.as_mut() {
            if seg.kind == Kind::TransportStream {
                let restart = bootstrap.is_none() || seg.discontinuity;
                if restart {
                    epoch = elapsed;
                }
                let token = cancel.clone();
                let (state, window) = tokio::task::spawn_blocking(move || {
                    if token.is_cancelled() {
                        return Err(Error::Cancelled);
                    }
                    let state = if restart {
                        hls::remux::Bootstrap::new(bytes.clone())?
                    } else {
                        bootstrap.ok_or(Error::Unavailable)?
                    };
                    let window = state.window(i, &bytes, elapsed, epoch, &token)?;
                    Ok((state, window))
                })
                .await
                .map_err(|_| Error::Unavailable)??;
                bootstrap = Some(state);
                if initialization
                    .as_ref()
                    .is_some_and(|init| init != &window.initialization)
                {
                    return Err(Error::Unavailable);
                }
                if initialization.is_none() {
                    io(out.write_all(&window.initialization))?;
                    initialization = Some(window.initialization);
                }
                io(out.write_all(&window.media))?;
            } else {
                io(out.write_all(&bytes))?;
            }
        }
        if seg.kind != Kind::Init {
            elapsed += seg.seconds;
        }
    }
    if cancel.is_cancelled() {
        return Err(Error::Cancelled);
    }
    io(journal.flush())?;
    let partial = format!("{name}.part");
    if let Some(out) = movie {
        io(out.as_file().sync_all())?;
        out.persist(file(dir, &partial)?)
            .map_err(|_| Error::Storage)?;
    } else {
        local.push_str("#EXT-X-ENDLIST\n");
        atomic(dir, &partial, local.as_bytes())?;
    }
    file(dir, &partial)
}
pub async fn save(
    transport: Arc<Transport>,
    session: Session,
    line: VideoSource,
    dir: &Path,
    name: &str,
    playlist: bool,
    selection: Option<&Value>,
    cancel: &CancellationToken,
) -> Result<PathBuf> {
    save_with_browser(
        transport, session, line, dir, name, playlist, selection, "", None, cancel,
    )
    .await
}

pub async fn save_with_browser(
    transport: Arc<Transport>,
    session: Session,
    line: VideoSource,
    dir: &Path,
    name: &str,
    playlist: bool,
    selection: Option<&Value>,
    source: &str,
    browser: Option<Arc<dyn crate::BrowserFetcher>>,
    cancel: &CancellationToken,
) -> Result<PathBuf> {
    if !line.hls {
        return direct_file(
            &transport, &session, &line, dir, name, cancel, false, selection, None,
        )
        .await;
    }
    file(dir, name)?;
    let client = HlsClient::new_with_browser(transport, session, line, source.to_owned(), browser)?;
    if let Some(audio) = client.audio_url() {
        let folder = format!("{name}.part.tracks");
        let tracks = subdirectory(dir, &folder)?;
        for (name, url) in [("video.m3u8", client.video_url()), ("audio.m3u8", audio)] {
            let part = track(&client, url, &tracks, name, true, selection, cancel).await?;
            io(fs::rename(part, file(&tracks, name)?))?;
        }
        let master=format!("#EXTM3U\n#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID=\"audio\",NAME=\"audio\",DEFAULT=YES,AUTOSELECT=YES,URI=\"{folder}/audio.m3u8\"\n#EXT-X-STREAM-INF:BANDWIDTH=1000000,AUDIO=\"audio\"\n{folder}/video.m3u8\n");
        let output = format!("{name}.part");
        atomic(dir, &output, master.as_bytes())?;
        return file(dir, &output);
    }
    track(
        &client,
        client.video_url(),
        dir,
        name,
        playlist,
        selection,
        cancel,
    )
    .await
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn signed_playlists_only_resume_the_same_selected_stream() {
        let line = json!({"address":"a"});
        let original =
            url::Url::parse("https://example.com/v.m3u8?sig=a&quality=720&exp=1").unwrap();
        let refreshed =
            url::Url::parse("https://example.com/v.m3u8?quality=720&signature=b&expires=2")
                .unwrap();
        let other = url::Url::parse("https://example.com/v.m3u8?quality=1080&signature=b").unwrap();
        let id = |url| playlist_identity(url, Some(&line));
        assert_eq!(id(&original), id(&refreshed));
        assert_ne!(id(&original), id(&other));
        assert_eq!(playlist_identity(&original, None), original);
        assert_eq!(
            playlist_identity(&original, Some(&json!({"label":"x"}))),
            original
        );
    }

    #[test]
    fn streamed_signature_matches_existing_download_journals() {
        let base: url::Url = "https://example.com/master.m3u8?demo".parse().unwrap();
        let choice = json!({"label":"媒体","ordinal":0});
        let mut segment = hls::Segment {
            url: base.join("part.mp4").unwrap(),
            kind: Kind::Init,
            seconds: 0.0,
            sequence: 0,
            discontinuity: false,
            encryption: None,
        };
        let init = segment.clone();
        segment.sequence = 42;
        segment.seconds = 2.75;
        segment.kind = Kind::Fragment;
        let key = base.join("demo.key").unwrap();
        segment.encryption = Some(hls::Encryption {
            url: key.clone(),
            iv: [9; 16],
        });
        let expected = json!([
            base.as_str(),
            choice,
            [init.url.as_str(), 0.0, "initialization"],
            [
                segment.url.as_str(),
                2.75,
                "fragment",
                key.as_str(),
                vec![9u8; 16],
                "42"
            ]
        ]);
        assert_eq!(
            signature(&base, &[&init, &segment], Some(&choice)).unwrap(),
            hash(&expected.to_string())
        );
    }
}
