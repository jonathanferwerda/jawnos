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

use std::fs;
use std::io;
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex, MutexGuard};

use crate::net::HttpResponse;

/// Identifier of one recorded download.
pub type DownloadId = u64;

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
        let mut state = self.lock();
        let id = state.next_id;
        state.next_id += 1;
        state.downloads.push(Download {
            id,
            url: effective_url,
            filename,
            content_type,
            bytes: response.body.clone(),
            attachment,
        });
        id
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
}
