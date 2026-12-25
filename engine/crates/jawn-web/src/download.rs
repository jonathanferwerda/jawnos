//! Download manager for `jawn-web` (A5): records completed download responses,
//! derives a safe filename from `Content-Disposition` or the URL and writes
//! them into a host-chosen directory.
//!
//! Filenames are sanitized before they are stored or written: directory
//! components are dropped and characters that are illegal or dangerous on the
//! house filesystems (control characters, path separators, `: * ? " < > |`)
//! are replaced, so `../../etc/passwd` cannot escape the download directory.
//! `Content-Disposition: attachment` marks a response for automatic download;
//! `inline` responses can still be recorded explicitly.
//!
//! Resumable downloads: `resume_range` returns the `Range` header for an
//! incomplete download when the origin sent `Accept-Ranges: bytes`, and
//! `append` merges a `206 Partial Content` response whose `Content-Range`
//! starts exactly at the bytes already held (a mismatched range is refused and
//! leaves the download untouched).
//!
//! In-flight downloads can stream chunks to a host directory, pause/resume writes
//! and cancel with partial-file cleanup (`begin_stream`/`append_chunk`/`pause`/
//! `resume`/`cancel`).

use std::fs;
use std::io;
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex, MutexGuard};
use std::time::{SystemTime, UNIX_EPOCH};

use crate::net::{parse_content_range, range_header, HttpResponse};

const DOWNLOAD_MAGIC: &[u8] = b"JWDL2";
const DOWNLOAD_MAGIC_V1: &[u8] = b"JWDL1";
const MAX_DOWNLOAD_FILE_BYTES: usize = 64 * 1024 * 1024;
const MAX_DOWNLOAD_COUNT: usize = 100_000;

/// Identifier of one recorded download.
pub type DownloadId = u64;

/// Errors from merging a partial response into a download.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum DownloadResumeError {
    UnknownDownload(DownloadId),
    NotPartial(u16),
    MissingContentRange,
    RangeMismatch { expected: u64, found: u64 },
    AlreadyComplete,
}

impl std::fmt::Display for DownloadResumeError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            DownloadResumeError::UnknownDownload(id) => write!(f, "no download {id}"),
            DownloadResumeError::NotPartial(status) => {
                write!(f, "resume response was {status}, not 206 Partial Content")
            }
            DownloadResumeError::MissingContentRange => {
                f.write_str("resume response has no Content-Range header")
            }
            DownloadResumeError::RangeMismatch { expected, found } => write!(
                f,
                "Content-Range starts at {found}, but the download holds {expected} bytes"
            ),
            DownloadResumeError::AlreadyComplete => f.write_str("the download is already complete"),
        }
    }
}

impl std::error::Error for DownloadResumeError {}

/// Errors from controlling an in-flight download.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum DownloadControlError {
    UnknownDownload(DownloadId),
    Cancelled(DownloadId),
    Paused(DownloadId),
    AlreadyComplete(DownloadId),
    Io(String),
}

impl std::fmt::Display for DownloadControlError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            DownloadControlError::UnknownDownload(id) => write!(f, "no download {id}"),
            DownloadControlError::Cancelled(id) => write!(f, "download {id} was cancelled"),
            DownloadControlError::Paused(id) => write!(f, "download {id} is paused"),
            DownloadControlError::AlreadyComplete(id) => {
                write!(f, "download {id} is already complete")
            }
            DownloadControlError::Io(message) => write!(f, "download io error: {message}"),
        }
    }
}

impl std::error::Error for DownloadControlError {}

/// One completed download held in memory until the host writes or discards it.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Download {
    pub id: DownloadId,
    pub url: String,
    pub filename: String,
    pub content_type: String,
    pub bytes: Vec<u8>,
    /// True when the response asked for a download (`Content-Disposition:
    /// attachment`).
    pub attachment: bool,
    /// Total size the origin announced (`Content-Length`/`Content-Range`), if any.
    pub total_size: Option<u64>,
    /// True once the whole body has arrived (a 206 leaves this false).
    pub complete: bool,
    /// True when the origin advertised `Accept-Ranges: bytes`.
    pub accepts_ranges: bool,
    /// True while streaming writes are paused.
    pub paused: bool,
    /// True after `cancel`; no further bytes are accepted.
    pub cancelled: bool,
    /// Partial file written by `begin_stream`, removed on cancel.
    pub partial_path: Option<PathBuf>,
}

impl Download {
    pub fn len(&self) -> usize {
        self.bytes.len()
    }

    pub fn is_empty(&self) -> bool {
        self.bytes.is_empty()
    }
}

#[derive(Debug)]
struct DownloadState {
    next_id: DownloadId,
    downloads: Vec<Download>,
}

/// Per-page download list; clones share the same state.
#[derive(Clone, Debug)]
pub struct DownloadManager {
    inner: Arc<Mutex<DownloadState>>,
}

impl Default for DownloadManager {
    fn default() -> DownloadManager {
        DownloadManager::new()
    }
}

impl DownloadManager {
    pub fn new() -> DownloadManager {
        DownloadManager {
            inner: Arc::new(Mutex::new(DownloadState {
                next_id: 1,
                downloads: Vec::new(),
            })),
        }
    }

    fn lock(&self) -> MutexGuard<'_, DownloadState> {
        self.inner
            .lock()
            .unwrap_or_else(|poison| poison.into_inner())
    }

    pub fn len(&self) -> usize {
        self.lock().downloads.len()
    }

    pub fn is_empty(&self) -> bool {
        self.len() == 0
    }

    pub fn list(&self) -> Vec<Download> {
        self.lock().downloads.clone()
    }

    pub fn get(&self, id: DownloadId) -> Option<Download> {
        self.lock()
            .downloads
            .iter()
            .find(|download| download.id == id)
            .cloned()
    }

    pub fn remove(&self, id: DownloadId) -> Option<Download> {
        let mut state = self.lock();
        let index = state
            .downloads
            .iter()
            .position(|download| download.id == id)?;
        Some(state.downloads.remove(index))
    }

    pub fn clear(&self) {
        self.lock().downloads.clear();
    }

    /// Record a completed response; returns the download's id.
    pub fn record(&self, url: &str, response: &HttpResponse) -> DownloadId {
        let mut state = self.lock();
        let id = state.next_id;
        state.next_id += 1;
        let mut download = download_from_response(id, url, response);
        download.complete = response.status != 206;
        state.downloads.push(download);
        id
    }

    /// Start a streaming download under `dir`: records the response metadata
    /// and creates a partial file, returning the download id.
    pub fn begin_stream(
        &self,
        url: &str,
        response: &HttpResponse,
        dir: impl AsRef<Path>,
    ) -> io::Result<DownloadId> {
        let mut download = download_from_response(0, url, response);
        download.complete = false;
        let dir = dir.as_ref();
        fs::create_dir_all(dir)?;
        let path = dir.join(&download.filename);
        fs::write(&path, &response.body)?;
        download.bytes = response.body.clone();
        download.partial_path = Some(path);
        let mut state = self.lock();
        let id = state.next_id;
        state.next_id += 1;
        download.id = id;
        state.downloads.push(download);
        Ok(id)
    }

    /// Append a streamed chunk to `id`, writing the partial file when one is set.
    pub fn append_chunk(
        &self,
        id: DownloadId,
        chunk: &[u8],
    ) -> Result<(), DownloadControlError> {
        let mut state = self.lock();
        let download = state
            .downloads
            .iter_mut()
            .find(|item| item.id == id)
            .ok_or(DownloadControlError::UnknownDownload(id))?;
        if download.cancelled {
            return Err(DownloadControlError::Cancelled(id));
        }
        if download.paused {
            return Err(DownloadControlError::Paused(id));
        }
        if download.complete {
            return Err(DownloadControlError::AlreadyComplete(id));
        }
        if let Some(path) = &download.partial_path {
            use std::io::Write;
            let mut file = fs::OpenOptions::new()
                .append(true)
                .open(path)
                .map_err(|error| DownloadControlError::Io(error.to_string()))?;
            file.write_all(chunk)
                .map_err(|error| DownloadControlError::Io(error.to_string()))?;
        }
        download.bytes.extend_from_slice(chunk);
        if let Some(total) = download.total_size {
            if download.bytes.len() as u64 >= total {
                download.complete = true;
            }
        }
        Ok(())
    }

    /// Pause writes for an in-flight download.
    pub fn pause(&self, id: DownloadId) -> Result<(), DownloadControlError> {
        let mut state = self.lock();
        let download = state
            .downloads
            .iter_mut()
            .find(|item| item.id == id)
            .ok_or(DownloadControlError::UnknownDownload(id))?;
        if download.cancelled {
            return Err(DownloadControlError::Cancelled(id));
        }
        if download.complete {
            return Err(DownloadControlError::AlreadyComplete(id));
        }
        download.paused = true;
        Ok(())
    }

    /// Resume a paused download; the held bytes still drive `resume_range`.
    pub fn resume(&self, id: DownloadId) -> Result<(), DownloadControlError> {
        let mut state = self.lock();
        let download = state
            .downloads
            .iter_mut()
            .find(|item| item.id == id)
            .ok_or(DownloadControlError::UnknownDownload(id))?;
        if download.cancelled {
            return Err(DownloadControlError::Cancelled(id));
        }
        if download.complete {
            return Err(DownloadControlError::AlreadyComplete(id));
        }
        download.paused = false;
        Ok(())
    }

    /// Finish a streaming download whose total length was not announced.
    pub fn finish_stream(&self, id: DownloadId) -> Result<(), DownloadControlError> {
        let mut state = self.lock();
        let download = state
            .downloads
            .iter_mut()
            .find(|item| item.id == id)
            .ok_or(DownloadControlError::UnknownDownload(id))?;
        if download.cancelled {
            return Err(DownloadControlError::Cancelled(id));
        }
        download.complete = true;
        download.paused = false;
        Ok(())
    }

    /// Cancel a download, removing its partial file and freeing its bytes.
    pub fn cancel(&self, id: DownloadId) -> Result<bool, DownloadControlError> {
        let mut state = self.lock();
        let download = state
            .downloads
            .iter_mut()
            .find(|item| item.id == id)
            .ok_or(DownloadControlError::UnknownDownload(id))?;
        if download.cancelled {
            return Ok(false);
        }
        if let Some(path) = download.partial_path.take() {
            let _ = fs::remove_file(path);
        }
        download.bytes.clear();
        download.complete = false;
        download.paused = false;
        download.cancelled = true;
        Ok(true)
    }

    /// The `Range` header that resumes an incomplete download, or `None` when
    /// the download is complete or the origin did not offer byte ranges.
    pub fn resume_range(&self, id: DownloadId) -> Option<String> {
        let state = self.lock();
        let download = state.downloads.iter().find(|item| item.id == id)?;
        if download.complete || !download.accepts_ranges {
            return None;
        }
        if let Some(total) = download.total_size {
            if download.bytes.len() as u64 >= total {
                return None;
            }
        }
        Some(range_header(download.bytes.len() as u64, None))
    }

    /// Merge a `206 Partial Content` response into an incomplete download.
    /// The `Content-Range` must start exactly at the bytes already held; on
    /// any refusal the download keeps its previous bytes and completeness.
    pub fn append(
        &self,
        id: DownloadId,
        response: &HttpResponse,
    ) -> Result<(), DownloadResumeError> {
        if response.status != 206 {
            return Err(DownloadResumeError::NotPartial(response.status));
        }
        let range = response
            .headers
            .get("content-range")
            .and_then(parse_content_range)
            .ok_or(DownloadResumeError::MissingContentRange)?;
        let mut state = self.lock();
        let download = state
            .downloads
            .iter_mut()
            .find(|item| item.id == id)
            .ok_or(DownloadResumeError::UnknownDownload(id))?;
        if download.complete {
            return Err(DownloadResumeError::AlreadyComplete);
        }
        let held = download.bytes.len() as u64;
        let (start, end, total) = range;
        if start != held {
            return Err(DownloadResumeError::RangeMismatch {
                expected: held,
                found: start,
            });
        }
        download.bytes.extend_from_slice(&response.body);
        if let Some(total) = total {
            download.total_size = Some(total);
            download.complete = end + 1 >= total && download.bytes.len() as u64 >= total;
        } else if !response.body.is_empty() && end + 1 == start + response.body.len() as u64 {
            // A `*` total cannot prove completeness; leave it open.
        }
        Ok(())
    }

    /// Record a response only when it asked to be downloaded as an attachment.
    pub fn record_if_attachment(&self, url: &str, response: &HttpResponse) -> Option<DownloadId> {
        if !is_attachment_response(response) {
            return None;
        }
        Some(self.record(url, response))
    }

    /// Write the download into `dir` under its sanitized filename, creating the
    /// directory if needed. Returns the written path.
    pub fn save_to_dir(&self, id: DownloadId, dir: impl AsRef<Path>) -> io::Result<PathBuf> {
        let download = self.get(id).ok_or_else(|| {
            io::Error::new(io::ErrorKind::NotFound, format!("no download {id}"))
        })?;
        let dir = dir.as_ref();
        fs::create_dir_all(dir)?;
        let path = dir.join(&download.filename);
        fs::write(&path, &download.bytes)?;
        Ok(path)
    }

    /// Persist the download history to `path` atomically (versioned binary
    /// format, temp file + rename); returns the download count.
    pub fn save_to_path(&self, path: impl AsRef<Path>) -> io::Result<usize> {
        let (out, count) = {
            let state = self.lock();
            encode_downloads(&state)
        };
        let path = path.as_ref();
        if let Some(parent) = path.parent() {
            if !parent.as_os_str().is_empty() {
                fs::create_dir_all(parent)?;
            }
        }
        let nanos = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .map(|elapsed| elapsed.as_nanos())
            .unwrap_or(0);
        let file_name = path
            .file_name()
            .map(|name| name.to_string_lossy().into_owned())
            .unwrap_or_else(|| "downloads".to_string());
        let temp = path.with_file_name(format!(
            ".{file_name}.{}.{nanos}.tmp",
            std::process::id()
        ));
        if let Err(error) = fs::write(&temp, &out) {
            let _ = fs::remove_file(&temp);
            return Err(error);
        }
        if let Err(error) = fs::rename(&temp, path) {
            let _ = fs::remove_file(&temp);
            return Err(error);
        }
        Ok(count)
    }

    /// Replace the live download history with the file at `path`; a malformed
    /// or truncated file returns `InvalidData` without touching current entries.
    pub fn load_from_path(&self, path: impl AsRef<Path>) -> io::Result<usize> {
        let bytes = fs::read(path)?;
        if bytes.len() > MAX_DOWNLOAD_FILE_BYTES {
            return Err(invalid_data("download file is too large"));
        }
        let loaded = decode_downloads(&bytes)?;
        let count = loaded.downloads.len();
        *self.lock() = loaded;
        Ok(count)
    }
}

fn download_from_response(id: DownloadId, url: &str, response: &HttpResponse) -> Download {
    let attachment = is_attachment_response(response);
    let effective_url = if response.url.is_empty() {
        url.to_string()
    } else {
        response.url.clone()
    };
    let filename = suggested_filename(url, response);
    let content_type = response
        .headers
        .get("content-type")
        .unwrap_or("")
        .to_string();
    let accepts_ranges = response
        .headers
        .get("accept-ranges")
        .map_or(false, |value| value.trim().eq_ignore_ascii_case("bytes"));
    let content_range = response
        .headers
        .get("content-range")
        .and_then(parse_content_range);
    let complete = response.status == 200;
    let total_size = match content_range {
        Some((_, end, Some(total))) => Some(total.max(end + 1)),
        Some((_, _, None)) => None,
        None if complete => response
            .headers
            .get("content-length")
            .and_then(|value| value.trim().parse::<u64>().ok()),
        None => None,
    };
    Download {
        id,
        url: effective_url,
        filename,
        content_type,
        bytes: response.body.clone(),
        attachment,
        total_size,
        complete,
        accepts_ranges,
        paused: false,
        cancelled: false,
        partial_path: None,
    }
}

fn invalid_data(message: &str) -> io::Error {
    io::Error::new(io::ErrorKind::InvalidData, message)
}

fn write_u32(out: &mut Vec<u8>, value: u32) {
    out.extend_from_slice(&value.to_le_bytes());
}

fn write_u64(out: &mut Vec<u8>, value: u64) {
    out.extend_from_slice(&value.to_le_bytes());
}

fn write_str(out: &mut Vec<u8>, value: &str) {
    write_u32(out, value.len() as u32);
    out.extend_from_slice(value.as_bytes());
}

fn encode_downloads(state: &DownloadState) -> (Vec<u8>, usize) {
    let mut out = Vec::new();
    out.extend_from_slice(DOWNLOAD_MAGIC);
    write_u64(&mut out, state.next_id);
    write_u32(&mut out, state.downloads.len() as u32);
    for download in &state.downloads {
        write_u64(&mut out, download.id);
        write_str(&mut out, &download.url);
        write_str(&mut out, &download.filename);
        write_str(&mut out, &download.content_type);
        out.push(if download.attachment { 1 } else { 0 });
        write_u32(&mut out, download.bytes.len() as u32);
        out.extend_from_slice(&download.bytes);
        out.push(if download.complete { 1 } else { 0 });
        out.push(if download.accepts_ranges { 1 } else { 0 });
        match download.total_size {
            Some(total) => {
                out.push(1);
                write_u64(&mut out, total);
            }
            None => out.push(0),
        }
    }
    (out, state.downloads.len())
}

struct DownloadReader<'a> {
    bytes: &'a [u8],
    pos: usize,
}

impl<'a> DownloadReader<'a> {
    fn take(&mut self, length: usize) -> io::Result<&'a [u8]> {
        if self
            .pos
            .checked_add(length)
            .map_or(true, |end| end > self.bytes.len())
        {
            return Err(invalid_data("download file is truncated"));
        }
        let slice = &self.bytes[self.pos..self.pos + length];
        self.pos += length;
        Ok(slice)
    }

    fn u8(&mut self) -> io::Result<u8> {
        Ok(self.take(1)?[0])
    }

    fn u32(&mut self) -> io::Result<u32> {
        let bytes = self.take(4)?;
        Ok(u32::from_le_bytes([bytes[0], bytes[1], bytes[2], bytes[3]]))
    }

    fn u64(&mut self) -> io::Result<u64> {
        let bytes = self.take(8)?;
        Ok(u64::from_le_bytes([
            bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7],
        ]))
    }

    fn string(&mut self) -> io::Result<String> {
        let length = self.u32()? as usize;
        let bytes = self.take(length)?;
        String::from_utf8(bytes.to_vec()).map_err(|_| invalid_data("download string is not UTF-8"))
    }
}

fn decode_downloads(bytes: &[u8]) -> io::Result<DownloadState> {
    let v2 = bytes.starts_with(DOWNLOAD_MAGIC);
    let magic = if v2 {
        DOWNLOAD_MAGIC
    } else if bytes.starts_with(DOWNLOAD_MAGIC_V1) {
        DOWNLOAD_MAGIC_V1
    } else {
        return Err(invalid_data("download file has the wrong magic"));
    };
    let mut reader = DownloadReader {
        bytes: &bytes[magic.len()..],
        pos: 0,
    };
    let next_id = reader.u64()?;
    let count = reader.u32()? as usize;
    if count > MAX_DOWNLOAD_COUNT {
        return Err(invalid_data("download file count is too large"));
    }
    let mut downloads = Vec::with_capacity(count.min(1024));
    let mut max_id: DownloadId = 0;
    for _ in 0..count {
        let id = reader.u64()?;
        let url = reader.string()?;
        let filename = reader.string()?;
        let content_type = reader.string()?;
        let attachment = match reader.u8()? {
            0 => false,
            1 => true,
            _ => return Err(invalid_data("download attachment flag is invalid")),
        };
        let length = reader.u32()? as usize;
        let body = reader.take(length)?.to_vec();
        let mut complete = true;
        let mut accepts_ranges = false;
        let mut total_size = None;
        if v2 {
            complete = match reader.u8()? {
                0 => false,
                1 => true,
                _ => return Err(invalid_data("download complete flag is invalid")),
            };
            accepts_ranges = match reader.u8()? {
                0 => false,
                1 => true,
                _ => return Err(invalid_data("download ranges flag is invalid")),
            };
            total_size = match reader.u8()? {
                0 => None,
                1 => Some(reader.u64()?),
                _ => return Err(invalid_data("download total-size tag is invalid")),
            };
        }
        max_id = max_id.max(id);
        downloads.push(Download {
            id,
            url,
            filename,
            content_type,
            bytes: body,
            attachment,
            total_size,
            complete,
            accepts_ranges,
            paused: false,
            cancelled: false,
            partial_path: None,
        });
    }
    if reader.pos != reader.bytes.len() {
        return Err(invalid_data("download file has trailing bytes"));
    }
    Ok(DownloadState {
        next_id: next_id.max(max_id.saturating_add(1)).max(1),
        downloads,
    })
}

/// True when the response carries `Content-Disposition: attachment`.
pub fn is_attachment_response(response: &HttpResponse) -> bool {
    response
        .headers
        .get("content-disposition")
        .map_or(false, |value| {
            value
                .trim_start()
                .split(';')
                .next()
                .unwrap_or("")
                .trim()
                .eq_ignore_ascii_case("attachment")
        })
}

/// The `filename` or `filename*` parameter of a `Content-Disposition` value
/// (the extended form wins when both are present).
pub fn content_disposition_filename(header: &str) -> Option<String> {
    if let Some(extended) = disposition_param(header, "filename*") {
        let decoded = decode_percent(&decode_extended_value(&extended));
        if !decoded.trim().is_empty() {
            return Some(decoded);
        }
    }
    disposition_param(header, "filename").filter(|name| !name.trim().is_empty())
}

/// The filename to offer for `url`/`response`: `Content-Disposition` first,
/// then the URL's last path segment, then `download` plus a content-type
/// extension. The result is always sanitized.
pub fn suggested_filename(url: &str, response: &HttpResponse) -> String {
    if let Some(disposition) = response.headers.get("content-disposition") {
        if let Some(name) = content_disposition_filename(disposition) {
            return sanitize_filename(&name);
        }
    }
    let decoded = decode_percent(url_last_segment(url));
    if decoded.trim().is_empty() || decoded.trim().chars().all(|ch| ch == '.') {
        return format!(
            "download{}",
            extension_for_content_type(response.headers.get("content-type").unwrap_or(""))
        );
    }
    sanitize_filename(&decoded)
}

/// Make a filename safe to join onto a directory: drop directory components,
/// replace illegal characters and refuse empty/`.`/`..`.
pub fn sanitize_filename(name: &str) -> String {
    let last = name.rsplit(|ch| ch == '/' || ch == '\\').next().unwrap_or("");
    let mut cleaned = String::with_capacity(last.len());
    for ch in last.chars() {
        if ch.is_control() || matches!(ch, '"' | ':' | '*' | '?' | '<' | '>' | '|') {
            cleaned.push('_');
        } else {
            cleaned.push(ch);
        }
    }
    let trimmed = cleaned
        .trim()
        .trim_end_matches(|ch: char| ch == '.' || ch == ' ');
    if trimmed.is_empty() || trimmed == "." || trimmed == ".." {
        "download".to_string()
    } else {
        trimmed.to_string()
    }
}

fn disposition_param(header: &str, param: &str) -> Option<String> {
    let lower = header.to_ascii_lowercase();
    let needle = format!("{param}=");
    let mut search = 0usize;
    while let Some(relative) = lower[search..].find(&needle) {
        let index = search + relative;
        let before = header[..index].trim_end();
        if before.is_empty() || before.ends_with(';') {
            let rest = header[index + needle.len()..].trim_start();
            if let Some(quoted) = rest.strip_prefix('"') {
                let mut out = String::new();
                let mut chars = quoted.chars();
                while let Some(ch) = chars.next() {
                    if ch == '\\' {
                        if let Some(next) = chars.next() {
                            out.push(next);
                        }
                    } else if ch == '"' {
                        break;
                    } else {
                        out.push(ch);
                    }
                }
                return Some(out);
            }
            let end = rest.find(';').unwrap_or(rest.len());
            return Some(rest[..end].trim().to_string());
        }
        search = index + needle.len();
    }
    None
}

fn decode_extended_value(value: &str) -> String {
    let mut parts = value.splitn(3, '\'');
    match (parts.next(), parts.next(), parts.next()) {
        (Some(_charset), Some(_language), Some(encoded)) => encoded.to_string(),
        _ => value.to_string(),
    }
}

fn decode_percent(text: &str) -> String {
    let bytes = text.as_bytes();
    let mut out = Vec::with_capacity(bytes.len());
    let mut index = 0usize;
    while index < bytes.len() {
        if bytes[index] == b'%' && index + 2 < bytes.len() {
            if let (Some(high), Some(low)) = (hex_value(bytes[index + 1]), hex_value(bytes[index + 2]))
            {
                out.push((high << 4) | low);
                index += 3;
                continue;
            }
        }
        out.push(bytes[index]);
        index += 1;
    }
    String::from_utf8_lossy(&out).into_owned()
}

fn hex_value(byte: u8) -> Option<u8> {
    match byte {
        b'0'..=b'9' => Some(byte - b'0'),
        b'a'..=b'f' => Some(byte - b'a' + 10),
        b'A'..=b'F' => Some(byte - b'A' + 10),
        _ => None,
    }
}

fn url_last_segment(url: &str) -> &str {
    let no_fragment = url.split('#').next().unwrap_or(url);
    let no_query = no_fragment.split('?').next().unwrap_or(no_fragment);
    let path = if let Some(position) = no_query.find("://") {
        let rest = &no_query[position + 3..];
        match rest.find('/') {
            Some(slash) => &rest[slash..],
            None => "",
        }
    } else {
        no_query
    };
    path.rsplit('/').next().unwrap_or("")
}

fn extension_for_content_type(content_type: &str) -> &'static str {
    let kind = content_type
        .split(';')
        .next()
        .unwrap_or("")
        .trim()
        .to_ascii_lowercase();
    match kind.as_str() {
        "text/html" => ".html",
        "text/plain" => ".txt",
        "application/json" => ".json",
        "application/pdf" => ".pdf",
        "image/png" => ".png",
        "image/jpeg" => ".jpg",
        "image/gif" => ".gif",
        "application/zip" => ".zip",
        _ => "",
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::net::{HeaderMap, Network, RequestInit, ScriptedTransport};
    use crate::Page;

    fn response(url: &str, headers: &[(&str, &str)], body: &[u8]) -> HttpResponse {
        let mut map = HeaderMap::new();
        for (name, value) in headers {
            map.append(name, value);
        }
        HttpResponse {
            status: 200,
            status_text: "OK".to_string(),
            headers: map,
            body: body.to_vec(),
            url: url.to_string(),
            from_cache: false,
        }
    }

    fn temp_dir(tag: &str) -> PathBuf {
        std::env::temp_dir().join(format!(
            "jawn-web-download-{tag}-{}-{}",
            std::process::id(),
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .map(|elapsed| elapsed.as_nanos())
                .unwrap_or(0)
        ))
    }

    #[test]
    fn parses_content_disposition_filenames() {
        assert_eq!(
            content_disposition_filename("attachment; filename=\"report.pdf\""),
            Some("report.pdf".to_string())
        );
        assert_eq!(
            content_disposition_filename("attachment; filename=report.pdf; size=10"),
            Some("report.pdf".to_string())
        );
        assert_eq!(
            content_disposition_filename("attachment; filename=\"a;b.txt\""),
            Some("a;b.txt".to_string())
        );
        assert_eq!(
            content_disposition_filename("attachment; filename=\"a \\\"b\\\".txt\""),
            Some("a \"b\".txt".to_string())
        );
        assert_eq!(
            content_disposition_filename(
                "attachment; filename=\"fallback.txt\"; filename*=UTF-8''%E2%82%AC%20rates.txt"
            ),
            Some("€ rates.txt".to_string())
        );
        assert_eq!(content_disposition_filename("attachment"), None);
    }

    #[test]
    fn suggested_filenames_sanitize_and_fall_back() {
        let attachment = response(
            "https://example.com/download",
            &[("content-disposition", "attachment; filename=\"../../etc/passwd\"")],
            b"x",
        );
        assert_eq!(suggested_filename("https://example.com/download", &attachment), "passwd");

        let windows = response(
            "https://example.com/x",
            &[("content-disposition", "attachment; filename=\"..\\\\..\\\\evil.txt\"")],
            b"x",
        );
        assert_eq!(suggested_filename("https://example.com/x", &windows), "evil.txt");

        let plain = response("https://example.com/files/my%20file.txt?x=1", &[], b"x");
        assert_eq!(
            suggested_filename("https://example.com/files/my%20file.txt?x=1", &plain),
            "my file.txt"
        );

        let directory = response("https://example.com/files/", &[("content-type", "application/pdf")], b"x");
        assert_eq!(
            suggested_filename("https://example.com/files/", &directory),
            "download.pdf"
        );

        assert_eq!(sanitize_filename(".."), "download");
        assert_eq!(sanitize_filename("bad:name?.txt"), "bad_name_.txt");
        assert_eq!(sanitize_filename("trailing. "), "trailing");
    }

    #[test]
    fn download_manager_records_attachments_and_saves_files() {
        let manager = DownloadManager::new();
        let attachment = response(
            "https://example.com/report.pdf",
            &[
                ("content-disposition", "ATTACHMENT; filename=\"report.pdf\""),
                ("content-type", "application/pdf"),
            ],
            b"PDF-BYTES",
        );
        let inline = response(
            "https://example.com/page.html",
            &[("content-type", "text/html")],
            b"<p>hi</p>",
        );
        assert!(manager.record_if_attachment("https://example.com/page.html", &inline).is_none());
        assert!(manager.is_empty());
        let id = manager
            .record_if_attachment("https://example.com/report.pdf", &attachment)
            .unwrap();
        assert_eq!(manager.len(), 1);
        let download = manager.get(id).unwrap();
        assert_eq!(download.filename, "report.pdf");
        assert_eq!(download.content_type, "application/pdf");
        assert_eq!(download.bytes, b"PDF-BYTES");
        assert_eq!(download.len(), 9);
        assert!(download.attachment);

        let dir = temp_dir("save");
        let path = manager.save_to_dir(id, &dir).unwrap();
        assert_eq!(path, dir.join("report.pdf"));
        assert_eq!(std::fs::read(&path).unwrap(), b"PDF-BYTES");
        let _ = std::fs::remove_dir_all(&dir);

        assert!(manager.remove(id).is_some());
        assert!(manager.remove(id).is_none());
        let error = manager.save_to_dir(id, &dir).unwrap_err();
        assert_eq!(error.kind(), io::ErrorKind::NotFound);
    }

    #[test]
    fn page_downloads_through_the_page_api() {
        let mut page = Page::parse("<p>hi</p>");
        let attachment = response(
            "https://example.com/report.pdf",
            &[("content-disposition", "attachment; filename=\"report.pdf\"")],
            b"PDF",
        );
        page.network = Network::with_transport(ScriptedTransport::new(vec![Ok(attachment)]));
        let id = page
            .download_url("https://example.com/report.pdf", &RequestInit::default())
            .unwrap();
        let download = page.downloads.get(id).unwrap();
        assert_eq!(download.filename, "report.pdf");
        assert_eq!(download.bytes, b"PDF");
        assert!(download.attachment);
        assert_eq!(page.record_download(
            "https://example.com/other.txt",
            &response("https://example.com/other.txt", &[], b"x"),
        ), id + 1);
    }

    #[test]
    fn downloads_persist_to_disk_and_load_back() {
        let manager = DownloadManager::new();
        let attachment = response(
            "https://example.com/report.pdf",
            &[
                ("content-disposition", "attachment; filename=\"report.pdf\""),
                ("content-type", "application/pdf"),
            ],
            b"PDF-BYTES",
        );
        let inline = response(
            "https://example.com/page.html",
            &[("content-type", "text/html")],
            b"<p>hi</p>",
        );
        let first = manager.record("https://example.com/report.pdf", &attachment);
        let second = manager.record("https://example.com/page.html", &inline);
        let path = temp_dir("history").join("downloads.bin");
        assert_eq!(manager.save_to_path(&path).unwrap(), 2);
        let loaded = DownloadManager::new();
        assert_eq!(loaded.load_from_path(&path).unwrap(), 2);
        assert_eq!(loaded.list(), manager.list());
        assert_eq!(loaded.get(first).unwrap().bytes, b"PDF-BYTES");
        assert!(loaded.get(first).unwrap().attachment);
        assert!(!loaded.get(second).unwrap().attachment);
        assert_eq!(
            loaded.record("https://example.com/next.txt", &inline),
            second + 1,
            "ids continue after the loaded history"
        );
        let page = Page::parse("<p>hi</p>");
        page.load_downloads(&path).unwrap();
        assert_eq!(page.save_downloads(&path).unwrap(), 2);
        let _ = std::fs::remove_file(&path);
        if let Some(parent) = path.parent() {
            let _ = std::fs::remove_dir_all(parent);
        }
    }

    #[test]
    fn corrupt_download_files_are_rejected_without_touching_state() {
        let manager = DownloadManager::new();
        let download = response("https://example.com/a.txt", &[], b"keep");
        manager.record("https://example.com/a.txt", &download);
        let path = temp_dir("bad-history").join("downloads.bin");
        std::fs::create_dir_all(path.parent().unwrap()).unwrap();
        std::fs::write(&path, b"not a download file").unwrap();
        let error = manager.load_from_path(&path).unwrap_err();
        assert_eq!(error.kind(), io::ErrorKind::InvalidData);
        assert_eq!(manager.len(), 1, "a failed load keeps existing downloads");
        assert_eq!(manager.get(1).unwrap().bytes, b"keep");
        let valid = temp_dir("truncated-history").join("downloads.bin");
        manager.save_to_path(&valid).unwrap();
        let mut bytes = std::fs::read(&valid).unwrap();
        bytes.truncate(bytes.len() - 1);
        std::fs::write(&valid, bytes).unwrap();
        let error = manager.load_from_path(&valid).unwrap_err();
        assert_eq!(error.kind(), io::ErrorKind::InvalidData);
        assert_eq!(manager.get(1).unwrap().bytes, b"keep");
        let _ = std::fs::remove_file(&path);
        let _ = std::fs::remove_file(&valid);
        let _ = std::fs::remove_dir_all(path.parent().unwrap());
        let _ = std::fs::remove_dir_all(valid.parent().unwrap());
    }

    #[test]
    fn download_streaming_pause_resume_and_cancel_control_the_partial_file() {
        let manager = DownloadManager::new();
        let dir = temp_dir("stream");
        let meta = response(
            "https://example.com/big.bin",
            &[("content-length", "6")],
            b"",
        );
        let id = manager
            .begin_stream("https://example.com/big.bin", &meta, &dir)
            .unwrap();
        let path = manager.get(id).unwrap().partial_path.unwrap();
        assert_eq!(std::fs::read(&path).unwrap(), b"");
        manager.append_chunk(id, b"abc").unwrap();
        assert_eq!(std::fs::read(&path).unwrap(), b"abc");
        manager.pause(id).unwrap();
        assert_eq!(
            manager.append_chunk(id, b"x"),
            Err(DownloadControlError::Paused(id))
        );
        manager.resume(id).unwrap();
        manager.append_chunk(id, b"def").unwrap();
        let download = manager.get(id).unwrap();
        assert_eq!(download.bytes, b"abcdef");
        assert!(download.complete);
        assert!(matches!(
            manager.append_chunk(id, b"x"),
            Err(DownloadControlError::AlreadyComplete(_))
        ));

        let unfinished = response("https://example.com/part.bin", &[], b"");
        let cancel_id = manager
            .begin_stream("https://example.com/part.bin", &unfinished, &dir)
            .unwrap();
        let cancel_path = manager.get(cancel_id).unwrap().partial_path.unwrap();
        manager.append_chunk(cancel_id, b"zz").unwrap();
        assert!(manager.cancel(cancel_id).unwrap());
        assert!(!cancel_path.exists(), "cancel removes the partial file");
        assert!(manager.get(cancel_id).unwrap().cancelled);
        assert_eq!(manager.cancel(cancel_id), Ok(false));
        assert!(matches!(
            manager.cancel(999),
            Err(DownloadControlError::UnknownDownload(999))
        ));
        let _ = std::fs::remove_dir_all(&dir);
    }
}
