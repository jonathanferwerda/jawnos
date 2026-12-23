//! HTTP response cache for `jawn-web` (A5).
//!
//! `HttpCache` is keyed by method + URL with `Vary` request-header variants,
//! honours `Cache-Control` (`no-store`, `no-cache`, `max-age`) and `Expires`,
//! stores validators (`ETag`/`Last-Modified`) for conditional revalidation and
//! evicts the oldest entries past its entry/byte limits. `Network` owns one and
//! consults it for GET requests: fresh entries skip the transport, stale
//! entries with validators add `If-None-Match`/`If-Modified-Since` and merge a
//! `304` response back onto the cached body.

use std::collections::BTreeMap;
use std::sync::{Arc, Mutex, MutexGuard};

use crate::net::{HeaderMap, HttpRequest, HttpResponse};

pub const DEFAULT_CACHE_MAX_ENTRIES: usize = 256;
pub const DEFAULT_CACHE_MAX_BYTES: usize = 16 * 1024 * 1024;

/// The result of looking a GET request up in the cache.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum CacheLookup {
    /// A fresh stored response that can be returned without the transport.
    Fresh(HttpResponse),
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
        let fresh = entries[index]
            .fresh_until
            .map_or(false, |until| now < until);
        if fresh {
            return CacheLookup::Fresh(entries[index].to_response(true));
        }
        let etag = entries[index].etag.clone();
        let last_modified = entries[index].last_modified.clone();
        if etag.is_some() || last_modified.is_some() {
            return CacheLookup::Revalidate {
                etag,
                last_modified,
            };
        }
        entries.remove(index);
        if entries.is_empty() {
            state.entries.remove(&key);
        }
        CacheLookup::Miss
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
        let fresh_until = if directives.no_cache {
            None
        } else if let Some(max_age) = directives.max_age {
            Some(now.saturating_add(max_age))
        } else if let Some(expires) = response
            .headers
            .get("expires")
            .and_then(parse_http_date)
        {
            Some(expires)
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
                } else if let Some(rest) = lower.strip_prefix("max-age=") {
                    let digits = rest.trim().trim_matches('"');
                    if let Ok(seconds) = digits.parse::<u64>() {
                        directives.max_age = Some(seconds);
                    }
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
fn parse_http_date(value: &str) -> Option<u64> {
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
}
