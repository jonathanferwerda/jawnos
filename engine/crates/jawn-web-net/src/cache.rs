//! HTTP response cache for `jawn-web` (A5).
//!
//! `HttpCache` is keyed by method + URL with `Vary` request-header variants,
//! honours `Cache-Control` (`no-store`, `no-cache`, `max-age`, `immutable`,
//! `must-revalidate`, request `max-stale`/`min-fresh`/`max-age`), `Pragma:
//! no-cache`, `Age` and `Expires`, stores validators (`ETag`/`Last-Modified`)
//! for conditional revalidation and evicts the oldest entries past its
//! entry/byte limits. `Network` owns one and
//! consults it for GET requests: fresh entries skip the transport, stale
//! entries with validators add `If-None-Match`/`If-Modified-Since` and merge a
//! `304` response back onto the cached body.

use std::collections::BTreeMap;
use std::fs;
use std::io;
use std::path::Path;
use std::sync::{Arc, Mutex, MutexGuard};
use std::time::{SystemTime, UNIX_EPOCH};

use crate::net::{HeaderMap, HttpRequest, HttpResponse};

pub const DEFAULT_CACHE_MAX_ENTRIES: usize = 256;
pub const DEFAULT_CACHE_MAX_BYTES: usize = 16 * 1024 * 1024;

const CACHE_MAGIC: &[u8] = b"JWCACHE1";
const MAX_CACHE_FILE_BYTES: usize = 64 * 1024 * 1024;

/// The result of looking a GET request up in the cache.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum CacheLookup {
    /// A fresh stored response that can be returned without the transport.
    Fresh(HttpResponse),
    /// A stale response inside its `stale-while-revalidate` window: serve it now
    /// and revalidate with these validators (falling back to it on failure).
    Stale {
        response: HttpResponse,
        etag: Option<String>,
        last_modified: Option<String>,
    },
    /// A stored response that must be revalidated with these validators.
    Revalidate {
        etag: Option<String>,
        last_modified: Option<String>,
    },
    Miss,
}

#[derive(Clone, Debug)]
struct CacheEntry {
    url: String,
    status: u16,
    status_text: String,
    headers: HeaderMap,
    body: Vec<u8>,
    stored_at: u64,
    fresh_until: Option<u64>,
    etag: Option<String>,
    last_modified: Option<String>,
    /// Request header values captured for the response's `Vary` names.
    vary_values: Vec<(String, Option<String>)>,
}

impl CacheEntry {
    fn to_response(&self, from_cache: bool) -> HttpResponse {
        HttpResponse {
            status: self.status,
            status_text: self.status_text.clone(),
            headers: self.headers.clone(),
            body: self.body.clone(),
            url: self.url.clone(),
            from_cache,
        }
    }

    fn bytes(&self) -> usize {
        self.body.len()
            + self
                .headers
                .iter()
                .map(|(name, value)| name.len() + value.len())
                .sum::<usize>()
    }

    fn vary_matches(&self, request_headers: &HeaderMap) -> bool {
        self.vary_values.iter().all(|(name, expected)| {
            let actual = request_headers.get(name).map(str::to_string);
            &actual == expected
        })
    }
}

#[derive(Debug)]
struct CacheState {
    entries: BTreeMap<String, Vec<CacheEntry>>,
    max_entries: usize,
    max_bytes: usize,
}

impl Default for CacheState {
    fn default() -> CacheState {
        CacheState {
            entries: BTreeMap::new(),
            max_entries: DEFAULT_CACHE_MAX_ENTRIES,
            max_bytes: DEFAULT_CACHE_MAX_BYTES,
        }
    }
}

/// A shareable HTTP cache; clones share the same entries.
#[derive(Clone, Debug, Default)]
pub struct HttpCache {
    inner: Arc<Mutex<CacheState>>,
}

impl HttpCache {
    pub fn new() -> HttpCache {
        HttpCache::default()
    }

    pub fn with_limits(max_entries: usize, max_bytes: usize) -> HttpCache {
        HttpCache {
            inner: Arc::new(Mutex::new(CacheState {
                entries: BTreeMap::new(),
                max_entries,
                max_bytes,
            })),
        }
    }

    fn lock(&self) -> MutexGuard<'_, CacheState> {
        self.inner
            .lock()
            .unwrap_or_else(|poison| poison.into_inner())
    }

    pub fn clear(&self) {
        self.lock().entries.clear();
    }

    pub fn len(&self) -> usize {
        self.lock().entries.values().map(Vec::len).sum()
    }

    pub fn is_empty(&self) -> bool {
        self.len() == 0
    }

    pub fn cached_bytes(&self) -> usize {
        self.lock()
            .entries
            .values()
            .flatten()
            .map(CacheEntry::bytes)
            .sum()
    }

    /// Look up a GET request. A fresh entry returns `Fresh`; a stale entry with
    /// a validator returns `Revalidate`; stale entries without validators are
    /// dropped.
    pub fn lookup(
        &self,
        method: &str,
        url: &str,
        request_headers: &HeaderMap,
        now: u64,
    ) -> CacheLookup {
        if !method.eq_ignore_ascii_case("GET") {
            return CacheLookup::Miss;
        }
        let request_directives = CacheDirectives::parse(request_headers);
        if request_directives.no_store {
            return CacheLookup::Miss;
        }
        let key = format!("GET {url}");
        let mut state = self.lock();
        let Some(entries) = state.entries.get_mut(&key) else {
            return CacheLookup::Miss;
        };
        let Some(index) = entries
            .iter()
            .position(|entry| entry.vary_matches(request_headers))
        else {
            return CacheLookup::Miss;
        };
        let age = now.saturating_sub(entries[index].stored_at);
        let response_directives = CacheDirectives::parse(&entries[index].headers);
        let remaining = entries[index]
            .fresh_until
            .map(|until| until.saturating_sub(now))
            .unwrap_or(0);
        let min_fresh = request_directives.min_fresh.unwrap_or(0);
        let base_fresh = remaining > 0 && remaining >= min_fresh;
        let immutable_ok = response_directives.immutable && remaining > 0;
        let request_fresh = if immutable_ok {
            true
        } else {
            request_directives
                .max_age
                .map_or(true, |limit| limit > 0 && age < limit)
                && !request_directives.no_cache
        };
        if base_fresh && request_fresh {
            return CacheLookup::Fresh(entries[index].to_response(true));
        }
        if let Some(max_stale) = request_directives.max_stale {
            let request_allows_stale = !request_directives.no_cache
                && request_directives.max_age != Some(0)
                && request_directives.min_fresh.is_none()
                && !response_directives.must_revalidate
                && !response_directives.no_cache;
            if request_allows_stale {
                let allowed = match max_stale {
                    None => true,
                    Some(limit) => entries[index].fresh_until.map_or(false, |until| {
                        now.saturating_sub(until) <= limit
                    }),
                };
                if allowed {
                    return CacheLookup::Fresh(entries[index].to_response(true));
                }
            }
        }
        let etag = entries[index].etag.clone();
        let last_modified = entries[index].last_modified.clone();
        if let Some(swr) = response_directives.stale_while_revalidate {
            let request_allows_stale = !request_directives.no_cache
                && request_directives.max_age != Some(0)
                && !response_directives.must_revalidate;
            let stale_until = entries[index]
                .fresh_until
                .map(|until| until.saturating_add(swr));
            if request_allows_stale
                && stale_until.map_or(false, |until| now <= until)
                && (etag.is_some() || last_modified.is_some())
            {
                return CacheLookup::Stale {
                    response: entries[index].to_response(true),
                    etag,
                    last_modified,
                };
            }
        }
        if etag.is_some() || last_modified.is_some() {
            return CacheLookup::Revalidate {
                etag,
                last_modified,
            };
        }
        if request_directives.no_cache || request_directives.max_age == Some(0) {
            return CacheLookup::Miss;
        }
        entries.remove(index);
        if entries.is_empty() {
            state.entries.remove(&key);
        }
        CacheLookup::Miss
    }

    /// A stale stored response that may be served when the revalidation fails
    /// (`stale-if-error`), returning the entry inside its rebound window.
    pub fn stale_for_error(
        &self,
        method: &str,
        url: &str,
        request_headers: &HeaderMap,
        now: u64,
    ) -> Option<HttpResponse> {
        if !method.eq_ignore_ascii_case("GET") {
            return None;
        }
        let request_directives = CacheDirectives::parse(request_headers);
        if request_directives.no_store || request_directives.no_cache {
            return None;
        }
        let state = self.lock();
        let entries = state.entries.get(&format!("GET {url}"))?;
        let entry = entries
            .iter()
            .find(|entry| entry.vary_matches(request_headers))?;
        let response_directives = CacheDirectives::parse(&entry.headers);
        let window = response_directives.stale_if_error?;
        let until = entry.fresh_until?.saturating_add(window);
        if now > until {
            return None;
        }
        Some(entry.to_response(true))
    }

    /// Store a final response against a request when it is cacheable.
    pub fn store(&self, request: &HttpRequest, response: &HttpResponse, now: u64) {
        self.store_response(
            &request.method,
            &request.url,
            &request.headers,
            response,
            now,
        );
    }

    /// Store one response for a method/URL/request-header set.
    pub fn store_response(
        &self,
        method: &str,
        url: &str,
        request_headers: &HeaderMap,
        response: &HttpResponse,
        now: u64,
    ) {
        if !method.eq_ignore_ascii_case("GET") {
            return;
        }
        if CacheDirectives::parse(request_headers).no_store {
            return;
        }
        if !matches!(response.status, 200 | 203 | 204) {
            return;
        }
        let directives = CacheDirectives::parse(&response.headers);
        if directives.no_store {
            return;
        }
        let vary_names = vary_names(&response.headers);
        if vary_names.iter().any(|name| name == "*") {
            return;
        }
        let etag = response.headers.get("etag").map(str::to_string);
        let last_modified = response.headers.get("last-modified").map(str::to_string);
        let initial_age = response
            .headers
            .get("age")
            .and_then(|value| value.trim().parse::<u64>().ok())
            .unwrap_or(0);
        let fresh_until = if directives.no_cache {
            None
        } else if let Some(max_age) = directives.max_age {
            Some(
                now.saturating_add(max_age)
                    .saturating_sub(initial_age),
            )
        } else if let Some(expires) = response
            .headers
            .get("expires")
            .and_then(parse_http_date)
        {
            Some(expires)
        } else if let Some(last_modified) = last_modified.as_deref().and_then(parse_http_date) {
            // Heuristic freshness: 10% of the time since Last-Modified,
            // capped at one day.
            if last_modified < now {
                let heuristic = ((now - last_modified) / 10).min(86_400);
                if heuristic > 0 {
                    Some(now.saturating_add(heuristic))
                } else {
                    None
                }
            } else {
                None
            }
        } else {
            None
        };
        if fresh_until.is_none() && etag.is_none() && last_modified.is_none() {
            return;
        }
        let vary_values = vary_names
            .iter()
            .map(|name| (name.clone(), request_headers.get(name).map(str::to_string)))
            .collect();
        let mut headers = response.headers.clone();
        headers.remove("set-cookie");
        let entry = CacheEntry {
            url: url.to_string(),
            status: response.status,
            status_text: response.status_text.clone(),
            headers,
            body: response.body.clone(),
            stored_at: now,
            fresh_until,
            etag,
            last_modified,
            vary_values,
        };
        let key = format!("GET {url}");
        let mut state = self.lock();
        {
            let bucket = state.entries.entry(key).or_default();
            if let Some(existing) = bucket
                .iter_mut()
                .find(|existing| existing.vary_values == entry.vary_values)
            {
                *existing = entry;
            } else {
                bucket.push(entry);
            }
        }
        evict(&mut state);
    }

    /// Apply a `304 Not Modified` response to the matching cached entry: merge
    /// its headers, refresh freshness from `now`, and return the cached body.
    pub fn revalidate(
        &self,
        request: &HttpRequest,
        not_modified: &HttpResponse,
        now: u64,
    ) -> Option<HttpResponse> {
        let (status, status_text, mut headers, body, url) = {
            let state = self.lock();
            let key = format!("GET {}", request.url);
            let entries = state.entries.get(&key)?;
            let entry = entries
                .iter()
                .find(|entry| entry.vary_matches(&request.headers))?;
            (
                entry.status,
                entry.status_text.clone(),
                entry.headers.clone(),
                entry.body.clone(),
                entry.url.clone(),
            )
        };
        for (name, value) in not_modified.headers.iter() {
            if name.eq_ignore_ascii_case("content-length")
                || name.eq_ignore_ascii_case("transfer-encoding")
                || name.eq_ignore_ascii_case("set-cookie")
            {
                continue;
            }
            headers.insert(name, value);
        }
        let merged = HttpResponse {
            status,
            status_text,
            headers,
            body,
            url: url.clone(),
            from_cache: true,
        };
        self.store_response("GET", &url, &request.headers, &merged, now);
        Some(merged)
    }

    /// Drop every cached variant for a URL.
    pub fn invalidate(&self, url: &str) {
        self.lock().entries.remove(&format!("GET {url}"));
    }

    /// Persist every entry to `path` atomically (temp file + rename) in a
    /// compact length-prefixed binary format; returns the entry count.
    pub fn save_to_path(&self, path: impl AsRef<Path>) -> io::Result<usize> {
        let (out, count) = {
            let state = self.lock();
            let entries: Vec<&CacheEntry> = state.entries.values().flatten().collect();
            let mut out = Vec::new();
            out.extend_from_slice(CACHE_MAGIC);
            out.extend_from_slice(&(entries.len() as u32).to_le_bytes());
            for entry in &entries {
                encode_entry(&mut out, entry);
            }
            (out, entries.len())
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
            .unwrap_or_else(|| "cache".to_string());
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

    /// Replace the cache contents with the file at `path`; a malformed file
    /// returns `InvalidData` without changing the current entries.
    pub fn load_from_path(&self, path: impl AsRef<Path>) -> io::Result<usize> {
        let bytes = fs::read(path)?;
        if bytes.len() > MAX_CACHE_FILE_BYTES {
            return Err(invalid_data("cache file is too large"));
        }
        if !bytes.starts_with(CACHE_MAGIC) {
            return Err(invalid_data("cache file has the wrong magic"));
        }
        let mut cursor = CacheCursor {
            bytes: &bytes[CACHE_MAGIC.len()..],
            pos: 0,
        };
        let count = cursor.u32()? as usize;
        if count > DEFAULT_CACHE_MAX_ENTRIES * 64 {
            return Err(invalid_data("cache entry count is implausible"));
        }
        let mut loaded = Vec::with_capacity(count.min(1024));
        for _ in 0..count {
            loaded.push(decode_entry(&mut cursor)?);
        }
        if cursor.pos != cursor.bytes.len() {
            return Err(invalid_data("cache file has trailing bytes"));
        }
        let mut state = self.lock();
        state.entries.clear();
        for entry in loaded {
            state
                .entries
                .entry(format!("GET {}", entry.url))
                .or_default()
                .push(entry);
        }
        evict(&mut state);
        Ok(state.entries.values().map(Vec::len).sum())
    }
}

fn invalid_data(message: &str) -> io::Error {
    io::Error::new(io::ErrorKind::InvalidData, message)
}

fn put_str(out: &mut Vec<u8>, value: &str) {
    out.extend_from_slice(&(value.len() as u32).to_le_bytes());
    out.extend_from_slice(value.as_bytes());
}

fn put_opt_u64(out: &mut Vec<u8>, value: Option<u64>) {
    match value {
        Some(number) => {
            out.push(1);
            out.extend_from_slice(&number.to_le_bytes());
        }
        None => out.push(0),
    }
}

fn put_opt_str(out: &mut Vec<u8>, value: Option<&str>) {
    match value {
        Some(text) => {
            out.push(1);
            put_str(out, text);
        }
        None => out.push(0),
    }
}

fn encode_entry(out: &mut Vec<u8>, entry: &CacheEntry) {
    put_str(out, &entry.url);
    out.extend_from_slice(&entry.status.to_le_bytes());
    put_str(out, &entry.status_text);
    let headers: Vec<(&str, &str)> = entry.headers.iter().collect();
    out.extend_from_slice(&(headers.len() as u32).to_le_bytes());
    for (name, value) in headers {
        put_str(out, name);
        put_str(out, value);
    }
    out.extend_from_slice(&(entry.body.len() as u32).to_le_bytes());
    out.extend_from_slice(&entry.body);
    out.extend_from_slice(&entry.stored_at.to_le_bytes());
    put_opt_u64(out, entry.fresh_until);
    put_opt_str(out, entry.etag.as_deref());
    put_opt_str(out, entry.last_modified.as_deref());
    out.extend_from_slice(&(entry.vary_values.len() as u32).to_le_bytes());
    for (name, value) in &entry.vary_values {
        put_str(out, name);
        put_opt_str(out, value.as_deref());
    }
}

struct CacheCursor<'a> {
    bytes: &'a [u8],
    pos: usize,
}

impl<'a> CacheCursor<'a> {
    fn take(&mut self, length: usize) -> io::Result<&'a [u8]> {
        let remaining = self.bytes.len().saturating_sub(self.pos);
        if length > remaining {
            return Err(invalid_data("cache file is truncated"));
        }
        let slice = &self.bytes[self.pos..self.pos + length];
        self.pos += length;
        Ok(slice)
    }

    fn u8(&mut self) -> io::Result<u8> {
        Ok(self.take(1)?[0])
    }

    fn u16(&mut self) -> io::Result<u16> {
        let bytes = self.take(2)?;
        Ok(u16::from_le_bytes([bytes[0], bytes[1]]))
    }

    fn u32(&mut self) -> io::Result<u32> {
        let bytes = self.take(4)?;
        Ok(u32::from_le_bytes([
            bytes[0], bytes[1], bytes[2], bytes[3],
        ]))
    }

    fn u64(&mut self) -> io::Result<u64> {
        let bytes = self.take(8)?;
        Ok(u64::from_le_bytes([
            bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7],
        ]))
    }

    fn string(&mut self) -> io::Result<String> {
        let length = self.u32()? as usize;
        if length > 16 * 1024 * 1024 {
            return Err(invalid_data("cache string is too large"));
        }
        let bytes = self.take(length)?;
        String::from_utf8(bytes.to_vec()).map_err(|_| invalid_data("cache string is not UTF-8"))
    }

    fn bytes(&mut self) -> io::Result<Vec<u8>> {
        let length = self.u32()? as usize;
        Ok(self.take(length)?.to_vec())
    }

    fn opt_u64(&mut self) -> io::Result<Option<u64>> {
        match self.u8()? {
            0 => Ok(None),
            1 => Ok(Some(self.u64()?)),
            _ => Err(invalid_data("invalid cache option tag")),
        }
    }

    fn opt_str(&mut self) -> io::Result<Option<String>> {
        match self.u8()? {
            0 => Ok(None),
            1 => Ok(Some(self.string()?)),
            _ => Err(invalid_data("invalid cache option tag")),
        }
    }
}

fn decode_entry(cursor: &mut CacheCursor<'_>) -> io::Result<CacheEntry> {
    let url = cursor.string()?;
    let status = cursor.u16()?;
    let status_text = cursor.string()?;
    let header_count = cursor.u32()? as usize;
    if header_count > 1024 {
        return Err(invalid_data("too many cache headers"));
    }
    let mut headers = HeaderMap::new();
    for _ in 0..header_count {
        let name = cursor.string()?;
        let value = cursor.string()?;
        headers.append(&name, &value);
    }
    let body = cursor.bytes()?;
    let stored_at = cursor.u64()?;
    let fresh_until = cursor.opt_u64()?;
    let etag = cursor.opt_str()?;
    let last_modified = cursor.opt_str()?;
    let vary_count = cursor.u32()? as usize;
    if vary_count > 1024 {
        return Err(invalid_data("too many cache vary names"));
    }
    let mut vary_values = Vec::with_capacity(vary_count);
    for _ in 0..vary_count {
        let name = cursor.string()?;
        let value = cursor.opt_str()?;
        vary_values.push((name, value));
    }
    Ok(CacheEntry {
        url,
        status,
        status_text,
        headers,
        body,
        stored_at,
        fresh_until,
        etag,
        last_modified,
        vary_values,
    })
}

fn vary_names(headers: &HeaderMap) -> Vec<String> {
    let mut names = Vec::new();
    for value in headers.get_all("vary") {
        for part in value.split(',') {
            let name = part.trim().to_ascii_lowercase();
            if !name.is_empty() && !names.contains(&name) {
                names.push(name);
            }
        }
    }
    names
}

#[derive(Clone, Copy, Debug, Default)]
struct CacheDirectives {
    max_age: Option<u64>,
    no_store: bool,
    no_cache: bool,
    must_revalidate: bool,
    immutable: bool,
    /// `max-stale` with no value allows any staleness; with a value bounds it.
    max_stale: Option<Option<u64>>,
    min_fresh: Option<u64>,
    /// `stale-while-revalidate` and `stale-if-error` rebound windows.
    stale_while_revalidate: Option<u64>,
    stale_if_error: Option<u64>,
}

impl CacheDirectives {
    fn parse(headers: &HeaderMap) -> CacheDirectives {
        let mut directives = CacheDirectives::default();
        for value in headers.get_all("cache-control") {
            for part in value.split(',') {
                let part = part.trim();
                let lower = part.to_ascii_lowercase();
                if lower == "no-store" {
                    directives.no_store = true;
                } else if lower == "no-cache" {
                    directives.no_cache = true;
                } else if lower == "must-revalidate" {
                    directives.must_revalidate = true;
                } else if lower == "immutable" {
                    directives.immutable = true;
                } else if lower == "max-stale" {
                    directives.max_stale = Some(None);
                } else if let Some(rest) = lower.strip_prefix("max-stale=") {
                    if let Ok(seconds) = rest.trim().trim_matches('"').parse::<u64>() {
                        directives.max_stale = Some(Some(seconds));
                    }
                } else if let Some(rest) = lower.strip_prefix("min-fresh=") {
                    if let Ok(seconds) = rest.trim().trim_matches('"').parse::<u64>() {
                        directives.min_fresh = Some(seconds);
                    }
                } else if let Some(rest) = lower.strip_prefix("stale-while-revalidate=") {
                    if let Ok(seconds) = rest.trim().trim_matches('"').parse::<u64>() {
                        directives.stale_while_revalidate = Some(seconds);
                    }
                } else if let Some(rest) = lower.strip_prefix("stale-if-error=") {
                    if let Ok(seconds) = rest.trim().trim_matches('"').parse::<u64>() {
                        directives.stale_if_error = Some(seconds);
                    }
                } else if let Some(rest) = lower.strip_prefix("max-age=") {
                    let digits = rest.trim().trim_matches('"');
                    if let Ok(seconds) = digits.parse::<u64>() {
                        directives.max_age = Some(seconds);
                    }
                }
            }
        }
        if !headers.contains("cache-control") {
            for value in headers.get_all("pragma") {
                if value
                    .split(',')
                    .any(|part| part.trim().eq_ignore_ascii_case("no-cache"))
                {
                    directives.no_cache = true;
                }
            }
        }
        directives
    }
}

fn evict(state: &mut CacheState) {
    loop {
        let count: usize = state.entries.values().map(Vec::len).sum();
        let bytes: usize = state
            .entries
            .values()
            .flatten()
            .map(CacheEntry::bytes)
            .sum();
        if count <= state.max_entries && bytes <= state.max_bytes {
            break;
        }
        let mut oldest: Option<(String, usize, u64)> = None;
        for (key, entries) in state.entries.iter() {
            for (index, entry) in entries.iter().enumerate() {
                if oldest
                    .as_ref()
                    .map_or(true, |(_, _, stored)| entry.stored_at < *stored)
                {
                    oldest = Some((key.clone(), index, entry.stored_at));
                }
            }
        }
        let Some((key, index, _)) = oldest else {
            break;
        };
        let mut remove_key = false;
        if let Some(entries) = state.entries.get_mut(&key) {
            entries.remove(index);
            remove_key = entries.is_empty();
        }
        if remove_key {
            state.entries.remove(&key);
        }
    }
}

/// Parse an HTTP date (`Sun, 06 Nov 1994 08:49:37 GMT` or the asctime form)
/// into Unix seconds.
pub(crate) fn parse_http_date(value: &str) -> Option<u64> {
    let parts: Vec<&str> = value.split_whitespace().collect();
    if parts.len() == 6 && parts[0].ends_with(',') && parts[5].eq_ignore_ascii_case("GMT") {
        let day: u32 = parts[1].parse().ok()?;
        let month = month_number(parts[2])?;
        let year: i64 = parts[3].parse().ok()?;
        let (hour, minute, second) = parse_clock(parts[4])?;
        return civil_to_unix(year, month, day, hour, minute, second);
    }
    if parts.len() == 5 {
        let month = month_number(parts[1])?;
        let day: u32 = parts[2].parse().ok()?;
        let (hour, minute, second) = parse_clock(parts[3])?;
        let year: i64 = parts[4].parse().ok()?;
        return civil_to_unix(year, month, day, hour, minute, second);
    }
    None
}

fn month_number(name: &str) -> Option<u32> {
    let key = name.get(..3)?.to_ascii_lowercase();
    match key.as_str() {
        "jan" => Some(1),
        "feb" => Some(2),
        "mar" => Some(3),
        "apr" => Some(4),
        "may" => Some(5),
        "jun" => Some(6),
        "jul" => Some(7),
        "aug" => Some(8),
        "sep" => Some(9),
        "oct" => Some(10),
        "nov" => Some(11),
        "dec" => Some(12),
        _ => None,
    }
}

fn parse_clock(value: &str) -> Option<(u32, u32, u32)> {
    let mut parts = value.split(':');
    let hour = parts.next()?.parse().ok()?;
    let minute = parts.next()?.parse().ok()?;
    let second = parts.next()?.parse().ok()?;
    if parts.next().is_some() {
        return None;
    }
    Some((hour, minute, second))
}

fn civil_to_unix(year: i64, month: u32, day: u32, hour: u32, minute: u32, second: u32) -> Option<u64> {
    if !(1..=12).contains(&month) || day == 0 || day > 31 || hour > 23 || minute > 59 || second > 60 {
        return None;
    }
    let adjusted_year = if month <= 2 { year - 1 } else { year };
    let era = if adjusted_year >= 0 {
        adjusted_year
    } else {
        adjusted_year - 399
    } / 400;
    let year_of_era = adjusted_year - era * 400;
    let month_prime = (month as i64 + 9) % 12;
    let day_of_year = (153 * month_prime + 2) / 5 + day as i64 - 1;
    let day_of_era =
        year_of_era * 365 + year_of_era / 4 - year_of_era / 100 + day_of_year;
    let days = era * 146097 + day_of_era - 719468;
    if days < 0 {
        return None;
    }
    Some(days as u64 * 86400 + hour as u64 * 3600 + minute as u64 * 60 + second as u64)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::net::{Network, RequestInit, ScriptedTransport};

    fn response(status: u16, headers: &[(&str, &str)], body: &str) -> HttpResponse {
        let mut map = HeaderMap::new();
        for (name, value) in headers {
            map.append(name, value);
        }
        HttpResponse {
            status,
            status_text: "OK".to_string(),
            headers: map,
            body: body.as_bytes().to_vec(),
            url: String::new(),
            from_cache: false,
        }
    }

    fn request(url: &str, headers: &[(&str, &str)]) -> HttpRequest {
        let mut map = HeaderMap::new();
        for (name, value) in headers {
            map.append(name, value);
        }
        HttpRequest {
            method: "GET".to_string(),
            url: url.to_string(),
            headers: map,
            body: Vec::new(),
        }
    }

    fn network_with(responses: Vec<HttpResponse>) -> (Network, std::sync::Arc<std::sync::Mutex<Vec<HttpRequest>>>) {
        let transport = ScriptedTransport::new(responses.into_iter().map(Ok).collect());
        let requests = transport.requests();
        (Network::with_transport(transport), requests)
    }

    #[test]
    fn parses_http_dates_for_expires() {
        assert_eq!(
            parse_http_date("Sun, 06 Nov 1994 08:49:37 GMT"),
            Some(784_111_777)
        );
        assert_eq!(parse_http_date("nonsense"), None);
    }

    #[test]
    fn fresh_cache_entries_skip_the_transport() {
        let (network, requests) = network_with(vec![
            response(200, &[("cache-control", "max-age=60")], "cached"),
            response(200, &[], "later"),
        ]);
        let cookies = crate::storage::CookieJar::new();
        let first = network
            .fetch("https://example.com/", "/a", &RequestInit::default(), &cookies, 100)
            .unwrap();
        assert_eq!(first.text(), "cached");
        assert!(!first.from_cache);
        let second = network
            .fetch("https://example.com/", "/a", &RequestInit::default(), &cookies, 130)
            .unwrap();
        assert_eq!(second.text(), "cached");
        assert!(second.from_cache);
        assert_eq!(requests.lock().unwrap().len(), 1);
        let third = network
            .fetch("https://example.com/", "/a", &RequestInit::default(), &cookies, 161)
            .unwrap();
        assert_eq!(third.text(), "later");
        assert!(!third.from_cache);
        assert_eq!(requests.lock().unwrap().len(), 2);
    }

    #[test]
    fn validators_revalidate_with_304_and_refresh_freshness() {
        let (network, requests) = network_with(vec![
            response(
                200,
                &[("cache-control", "max-age=1"), ("etag", "\"v1\"")],
                "body v1",
            ),
            response(
                304,
                &[("cache-control", "max-age=60"), ("etag", "\"v1\"")],
                "",
            ),
        ]);
        let cookies = crate::storage::CookieJar::new();
        network
            .fetch("https://example.com/", "/doc", &RequestInit::default(), &cookies, 100)
            .unwrap();
        let revalidated = network
            .fetch("https://example.com/", "/doc", &RequestInit::default(), &cookies, 200)
            .unwrap();
        assert_eq!(revalidated.status, 200);
        assert_eq!(revalidated.text(), "body v1");
        assert!(revalidated.from_cache);
        let sent = requests.lock().unwrap()[1].clone();
        assert_eq!(sent.headers.get("if-none-match"), Some("\"v1\""));
        let cached = network
            .fetch("https://example.com/", "/doc", &RequestInit::default(), &cookies, 230)
            .unwrap();
        assert_eq!(cached.text(), "body v1");
        assert!(cached.from_cache);
        assert_eq!(requests.lock().unwrap().len(), 2);
    }

    #[test]
    fn heuristic_freshness_uses_ten_percent_of_last_modified_age() {
        let lm_text = "Sun, 06 Nov 1994 08:49:37 GMT";
        let lm = parse_http_date(lm_text).unwrap();
        let now = lm + 1000;
        let url = "https://example.com/heuristic";
        let cache = HttpCache::new();
        let resp = response(200, &[("last-modified", lm_text)], "heuristic body");
        cache.store(&request(url, &[]), &resp, now);
        match cache.lookup("GET", url, &HeaderMap::new(), now + 50) {
            CacheLookup::Fresh(response) => assert_eq!(response.text(), "heuristic body"),
            other => panic!("expected heuristic fresh hit, got {other:?}"),
        }
        match cache.lookup("GET", url, &HeaderMap::new(), now + 101) {
            CacheLookup::Revalidate { last_modified, .. } => {
                assert_eq!(last_modified.as_deref(), Some(lm_text))
            }
            other => panic!("expected revalidate after heuristic, got {other:?}"),
        }
    }

    #[test]
    fn explicit_freshness_overrides_heuristic_and_future_last_modified_is_not_fresh() {
        let lm_text = "Sun, 06 Nov 1994 08:49:37 GMT";
        let lm = parse_http_date(lm_text).unwrap();
        let now = lm + 1000;
        let url = "https://example.com/explicit";
        let cache = HttpCache::new();
        let resp = response(
            200,
            &[
                ("last-modified", lm_text),
                ("cache-control", "max-age=5"),
            ],
            "body",
        );
        cache.store(&request(url, &[]), &resp, now);
        match cache.lookup("GET", url, &HeaderMap::new(), now + 4) {
            CacheLookup::Fresh(_) => {}
            other => panic!("expected fresh within max-age, got {other:?}"),
        }
        match cache.lookup("GET", url, &HeaderMap::new(), now + 6) {
            CacheLookup::Revalidate { .. } => {}
            other => panic!("expected revalidate after max-age, got {other:?}"),
        }

        let future = "Sun, 06 Nov 1994 09:20:37 GMT";
        let cache = HttpCache::new();
        let url = "https://example.com/future";
        let resp = response(200, &[("last-modified", future)], "body");
        cache.store(&request(url, &[]), &resp, now);
        match cache.lookup("GET", url, &HeaderMap::new(), now + 1) {
            CacheLookup::Revalidate { .. } => {}
            other => panic!("expected revalidate for future Last-Modified, got {other:?}"),
        }
    }

    #[test]
    fn no_store_is_never_cached_and_vary_separates_variants() {
        let (network, requests) = network_with(vec![
            response(200, &[("cache-control", "no-store")], "one"),
            response(200, &[("cache-control", "no-store")], "two"),
        ]);
        let cookies = crate::storage::CookieJar::new();
        assert_eq!(
            network
                .fetch("https://example.com/", "/n", &RequestInit::default(), &cookies, 100)
                .unwrap()
                .text(),
            "one"
        );
        assert_eq!(
            network
                .fetch("https://example.com/", "/n", &RequestInit::default(), &cookies, 100)
                .unwrap()
                .text(),
            "two"
        );
        assert_eq!(requests.lock().unwrap().len(), 2);

        let (network, requests) = network_with(vec![
            response(
                200,
                &[("cache-control", "max-age=60"), ("vary", "accept-language")],
                "english",
            ),
            response(
                200,
                &[("cache-control", "max-age=60"), ("vary", "accept-language")],
                "french",
            ),
        ]);
        let mut init = RequestInit::default();
        init.headers.insert("accept-language", "en");
        assert_eq!(
            network
                .fetch("https://example.com/", "/v", &init, &cookies, 100)
                .unwrap()
                .text(),
            "english"
        );
        init.headers.insert("accept-language", "fr");
        assert_eq!(
            network
                .fetch("https://example.com/", "/v", &init, &cookies, 100)
                .unwrap()
                .text(),
            "french"
        );
        init.headers.insert("accept-language", "en");
        let again = network
            .fetch("https://example.com/", "/v", &init, &cookies, 110)
            .unwrap();
        assert_eq!(again.text(), "english");
        assert!(again.from_cache);
        assert_eq!(requests.lock().unwrap().len(), 2);
    }

    #[test]
    fn cache_persists_to_disk_and_loads_back() {
        let path = std::env::temp_dir().join(format!(
            "jawn-web-cache-{}-{}.bin",
            std::process::id(),
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .map(|elapsed| elapsed.as_nanos())
                .unwrap_or(0)
        ));
        let cache = HttpCache::new();
        let fresh = response(
            200,
            &[
                ("cache-control", "max-age=60"),
                ("vary", "accept-language"),
            ],
            "fresh body",
        );
        let fresh_req = request("https://example.com/fresh", &[("accept-language", "en")]);
        cache.store(&fresh_req, &fresh, 100);
        let stale = response(
            200,
            &[("cache-control", "max-age=1"), ("etag", "\"v9\"")],
            "stale body",
        );
        cache.store(&request("https://example.com/stale", &[]), &stale, 100);
        assert_eq!(cache.save_to_path(&path).unwrap(), 2);

        let loaded = HttpCache::new();
        assert_eq!(loaded.load_from_path(&path).unwrap(), 2);
        let hit = loaded.lookup(
            "GET",
            "https://example.com/fresh",
            &fresh_req.headers,
            110,
        );
        match hit {
            CacheLookup::Fresh(response) => assert_eq!(response.text(), "fresh body"),
            other => panic!("expected fresh cache hit, got {other:?}"),
        }
        let stale_hit = loaded.lookup(
            "GET",
            "https://example.com/stale",
            &HeaderMap::new(),
            200,
        );
        assert_eq!(
            stale_hit,
            CacheLookup::Revalidate {
                etag: Some("\"v9\"".to_string()),
                last_modified: None,
            }
        );
        let _ = std::fs::remove_file(&path);
    }

    #[test]
    fn corrupt_cache_files_are_rejected_without_touching_entries() {
        let cache = HttpCache::new();
        cache.store(
            &request("https://example.com/a", &[]),
            &response(200, &[("cache-control", "max-age=60")], "body"),
            100,
        );
        let path = std::env::temp_dir().join(format!(
            "jawn-web-cache-bad-{}-{}.bin",
            std::process::id(),
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .map(|elapsed| elapsed.as_nanos())
                .unwrap_or(0)
        ));
        std::fs::write(&path, b"not a cache file").unwrap();
        let error = cache.load_from_path(&path).unwrap_err();
        assert_eq!(error.kind(), std::io::ErrorKind::InvalidData);
        assert_eq!(cache.len(), 1, "a failed load keeps existing entries");
        let _ = std::fs::remove_file(&path);
    }

    #[test]
    fn request_cache_control_directives_bypass_or_revalidate() {
        let cache = HttpCache::new();
        let url = "https://example.com/data";
        cache.store(
            &request(url, &[]),
            &response(
                200,
                &[("cache-control", "max-age=60"), ("etag", "\"v1\"")],
                "body",
            ),
            100,
        );
        assert!(matches!(
            cache.lookup("GET", url, &HeaderMap::new(), 110),
            CacheLookup::Fresh(_)
        ));

        let no_cache = request(url, &[("cache-control", "no-cache")]);
        assert_eq!(
            cache.lookup("GET", url, &no_cache.headers, 110),
            CacheLookup::Revalidate {
                etag: Some("\"v1\"".to_string()),
                last_modified: None,
            }
        );
        let max_age_zero = request(url, &[("cache-control", "max-age=0")]);
        assert!(matches!(
            cache.lookup("GET", url, &max_age_zero.headers, 110),
            CacheLookup::Revalidate { .. }
        ));
        let short = request(url, &[("cache-control", "max-age=5")]);
        assert!(matches!(
            cache.lookup("GET", url, &short.headers, 110),
            CacheLookup::Revalidate { .. }
        ));
        let long = request(url, &[("cache-control", "max-age=30")]);
        assert!(matches!(
            cache.lookup("GET", url, &long.headers, 110),
            CacheLookup::Fresh(_)
        ));
        let no_store = request(url, &[("cache-control", "no-store")]);
        assert!(matches!(
            cache.lookup("GET", url, &no_store.headers, 110),
            CacheLookup::Miss
        ));

        let other = "https://example.com/other";
        let no_store_request = request(other, &[("cache-control", "no-store")]);
        cache.store(
            &no_store_request,
            &response(200, &[("cache-control", "max-age=60")], "body"),
            100,
        );
        assert!(matches!(
            cache.lookup("GET", other, &HeaderMap::new(), 101),
            CacheLookup::Miss
        ));
    }

    #[test]
    fn cache_api_handles_invalidate_and_limits() {
        let cache = HttpCache::with_limits(1, 1024);
        let resp = response(200, &[("cache-control", "max-age=60")], "body");
        let req = request("https://example.com/a", &[]);
        cache.store(&req, &resp, 100);
        assert_eq!(cache.len(), 1);
        assert!(matches!(
            cache.lookup("GET", "https://example.com/a", &HeaderMap::new(), 101),
            CacheLookup::Fresh(_)
        ));
        let mut other = resp.clone();
        other.url = "https://example.com/b".to_string();
        let req_b = request("https://example.com/b", &[]);
        cache.store(&req_b, &other, 102);
        assert_eq!(cache.len(), 1, "entry limit evicts the oldest");
        assert!(matches!(
            cache.lookup("GET", "https://example.com/a", &HeaderMap::new(), 101),
            CacheLookup::Miss
        ));
        cache.invalidate("https://example.com/b");
        assert!(cache.is_empty());
    }

    #[test]
    fn age_header_reduces_freshness_and_immutable_skips_reload_revalidation() {
        let cache = HttpCache::new();
        let aged = response(
            200,
            &[("cache-control", "max-age=60"), ("age", "55")],
            "aged",
        );
        cache.store(
            &request("https://example.com/aged", &[]),
            &aged,
            100,
        );
        assert!(matches!(
            cache.lookup("GET", "https://example.com/aged", &HeaderMap::new(), 104),
            CacheLookup::Fresh(_)
        ));
        assert!(matches!(
            cache.lookup("GET", "https://example.com/aged", &HeaderMap::new(), 106),
            CacheLookup::Miss
        ));

        let immutable = response(
            200,
            &[("cache-control", "max-age=60, immutable")],
            "fixed",
        );
        cache.store_response(
            "GET",
            "https://example.com/immutable",
            &HeaderMap::new(),
            &immutable,
            100,
        );
        let reload = request("https://example.com/immutable", &[("cache-control", "no-cache")]);
        assert!(matches!(
            cache.lookup("GET", "https://example.com/immutable", &reload.headers, 150),
            CacheLookup::Fresh(_)
        ));
        let zero = request("https://example.com/immutable", &[("cache-control", "max-age=0")]);
        assert!(matches!(
            cache.lookup("GET", "https://example.com/immutable", &zero.headers, 150),
            CacheLookup::Fresh(_)
        ));
        assert!(matches!(
            cache.lookup("GET", "https://example.com/immutable", &HeaderMap::new(), 200),
            CacheLookup::Miss
        ));
    }

    #[test]
    fn request_max_stale_and_min_fresh_gate_stale_responses() {
        let cache = HttpCache::new();
        let stale = response(200, &[("cache-control", "max-age=10")], "stale");
        cache.store(&request("https://example.com/s1", &[]), &stale, 100);
        let generous = request("https://example.com/s1", &[("cache-control", "max-stale=15")]);
        assert!(matches!(
            cache.lookup("GET", "https://example.com/s1", &generous.headers, 120),
            CacheLookup::Fresh(_)
        ));
        cache.store(&request("https://example.com/s2", &[]), &stale, 100);
        let tight = request("https://example.com/s2", &[("cache-control", "max-stale=5")]);
        assert!(matches!(
            cache.lookup("GET", "https://example.com/s2", &tight.headers, 120),
            CacheLookup::Miss
        ));
        cache.store(&request("https://example.com/s3", &[]), &stale, 100);
        let any = request("https://example.com/s3", &[("cache-control", "max-stale")]);
        assert!(matches!(
            cache.lookup("GET", "https://example.com/s3", &any.headers, 500),
            CacheLookup::Fresh(_)
        ));

        let strict = response(
            200,
            &[("cache-control", "max-age=10, must-revalidate")],
            "strict",
        );
        cache.store(&request("https://example.com/m", &[]), &strict, 100);
        assert!(
            matches!(
                cache.lookup("GET", "https://example.com/m", &generous.headers, 120),
                CacheLookup::Miss
            ),
            "must-revalidate refuses max-stale"
        );

        let fresh = response(200, &[("cache-control", "max-age=30")], "fresh");
        cache.store(&request("https://example.com/f", &[]), &fresh, 100);
        let need = request("https://example.com/f", &[("cache-control", "min-fresh=20")]);
        assert!(matches!(
            cache.lookup("GET", "https://example.com/f", &need.headers, 105),
            CacheLookup::Fresh(_)
        ));
        assert!(
            matches!(
                cache.lookup("GET", "https://example.com/f", &need.headers, 115),
                CacheLookup::Miss
            ),
            "min-fresh rejects a response with too little freshness left"
        );
    }

    #[test]
    fn pragma_no_cache_revalidates_when_no_cache_control_is_sent() {
        let cache = HttpCache::new();
        let with_validator = response(
            200,
            &[("cache-control", "max-age=60"), ("etag", "\"v1\"")],
            "body",
        );
        cache.store(
            &request("https://example.com/p", &[]),
            &with_validator,
            100,
        );
        let pragma = request("https://example.com/p", &[("pragma", "no-cache")]);
        assert!(matches!(
            cache.lookup("GET", "https://example.com/p", &pragma.headers, 110),
            CacheLookup::Revalidate { .. }
        ));
        let explicit = request(
            "https://example.com/p",
            &[("cache-control", "max-age=60"), ("pragma", "no-cache")],
        );
        assert!(
            matches!(
                cache.lookup("GET", "https://example.com/p", &explicit.headers, 110),
                CacheLookup::Fresh(_)
            ),
            "Cache-Control wins over Pragma"
        );
    }

    #[test]
    fn stale_while_revalidate_serves_stale_then_revalidates() {
        let cache = HttpCache::new();
        let url = "https://example.com/swr";
        let resp = response(
            200,
            &[
                (
                    "cache-control",
                    "max-age=10, stale-while-revalidate=30",
                ),
                ("etag", "\"swr\""),
            ],
            "swr body",
        );
        cache.store(&request(url, &[]), &resp, 100);
        assert!(matches!(
            cache.lookup("GET", url, &HeaderMap::new(), 105),
            CacheLookup::Fresh(_)
        ));
        match cache.lookup("GET", url, &HeaderMap::new(), 130) {
            CacheLookup::Stale {
                response,
                etag,
                last_modified,
            } => {
                assert_eq!(response.text(), "swr body");
                assert_eq!(etag.as_deref(), Some("\"swr\""));
                assert_eq!(last_modified, None);
            }
            other => panic!("expected a stale-while-revalidate hit, got {other:?}"),
        }
        assert!(matches!(
            cache.lookup("GET", url, &HeaderMap::new(), 141),
            CacheLookup::Revalidate { .. }
        ));
        // A request that forbids stale answers still revalidates.
        let reload = request(url, &[("cache-control", "no-cache")]);
        assert!(matches!(
            cache.lookup("GET", url, &reload.headers, 130),
            CacheLookup::Revalidate { .. }
        ));
    }

    #[test]
    fn stale_if_error_returns_a_rebound_entry_inside_its_window() {
        let cache = HttpCache::new();
        let url = "https://example.com/sie";
        let resp = response(
            200,
            &[
                ("cache-control", "max-age=10, stale-if-error=60"),
                ("etag", "\"sie\""),
            ],
            "sie body",
        );
        cache.store(&request(url, &[]), &resp, 100);
        assert!(cache.stale_for_error("GET", url, &HeaderMap::new(), 160).is_some());
        assert!(cache.stale_for_error("GET", url, &HeaderMap::new(), 171).is_none());
        assert!(
            cache.stale_for_error("POST", url, &HeaderMap::new(), 160).is_none(),
            "only GET is served stale"
        );
        let no_cache = request(url, &[("cache-control", "no-cache")]);
        assert!(cache.stale_for_error("GET", url, &no_cache.headers, 160).is_none());
    }
}
