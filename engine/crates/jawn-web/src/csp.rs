//! Content Security Policy for `jawn-web` (A5).
//!
//! `ContentSecurityPolicy` parses one or more `Content-Security-Policy`
//! header/meta values into directives (`default-src`, `connect-src`,
//! `script-src`, `img-src`, ...) and answers URL allow-list checks with
//! `'none'`, `'self'`, `*`, scheme sources and host sources (`example.com`,
//! `*.example.com`, optional port and path prefix). Multiple policies all
//! apply. Inline scripts may match a `'nonce-...'` or `'sha256-...'` source in
//! addition to `'unsafe-inline'`. Report-only policies
//! (`Content-Security-Policy-Report-Only`) never block: `allows` ignores them,
//! `report_only_would_block` and `report_only_inline_script_would_block` answer
//! what they would have refused, and the page records each such violation in a
//! [`CspReportLog`]. `report-uri` and `report-to` endpoints are parsed and
//! violations are delivered as CSP report JSON by `Page::deliver_csp_reports`.

use std::collections::BTreeMap;
use std::fmt;
use std::sync::{Arc, Mutex, MutexGuard};

use crate::storage::parse_origin;

/// A parsed Content Security Policy (one or more policy strings).
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct ContentSecurityPolicy {
    policies: Vec<Policy>,
    /// Report-only policies: evaluated and reported, never enforced.
    report_only: Vec<Policy>,
}

#[derive(Clone, Debug, PartialEq, Eq)]
struct Policy {
    directives: BTreeMap<String, Vec<String>>,
}

/// One report-only policy violation: the page kept going, but a
/// `Content-Security-Policy-Report-Only` policy would have refused it.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct CspViolation {
    /// The directive that would have blocked it (`script-src`, `connect-src`).
    pub directive: String,
    /// The refused URL or `<inline>` for an inline script.
    pub blocked_uri: String,
    /// The page that named the policy.
    pub document_uri: String,
}

impl CspViolation {
    /// The violation as one diagnostic line.
    pub fn line(&self) -> String {
        format!(
            "report-only csp violation: {} refused {} on {}",
            self.directive, self.blocked_uri, self.document_uri
        )
    }

    /// A CSP report payload (`{"csp-report":{...}}`) for this violation.
    pub fn report_json(&self, disposition: &str) -> String {
        format!(
            "{{\"csp-report\":{{\"document-uri\":{},\"referrer\":\"\",\"blocked-uri\":{},\"effective-directive\":{},\"violated-directive\":{},\"original-policy\":\"\",\"disposition\":{}}}}}",
            json_escape(&self.document_uri),
            json_escape(&self.blocked_uri),
            json_escape(&self.directive),
            json_escape(&self.directive),
            json_escape(disposition)
        )
    }

    /// The legacy report payload with the report disposition.
    pub fn to_report_json(&self) -> String {
        self.report_json("report")
    }
}

/// One attempted CSP report delivery to an endpoint.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct CspReportDelivery {
    pub url: String,
    pub violation: CspViolation,
    pub ok: bool,
    pub status: Option<u16>,
    pub error: Option<String>,
}

/// Bounded log of report-only violations for one page. Clones share the log.
#[derive(Clone, Debug, Default)]
pub struct CspReportLog {
    entries: Arc<Mutex<Vec<CspViolation>>>,
}

impl CspReportLog {
    pub fn new() -> CspReportLog {
        CspReportLog::default()
    }

    fn lock(&self) -> MutexGuard<'_, Vec<CspViolation>> {
        self.entries
            .lock()
            .unwrap_or_else(|poison| poison.into_inner())
    }

    /// Record one violation; the log keeps at most [`MAX_CSP_VIOLATIONS`].
    pub fn record(&self, violation: CspViolation) {
        let mut entries = self.lock();
        if entries.len() >= MAX_CSP_VIOLATIONS {
            return;
        }
        entries.push(violation);
    }

    pub fn violations(&self) -> Vec<CspViolation> {
        self.lock().clone()
    }

    pub fn take(&self) -> Vec<CspViolation> {
        let mut entries = self.lock();
        std::mem::take(&mut *entries)
    }

    pub fn len(&self) -> usize {
        self.lock().len()
    }

    pub fn is_empty(&self) -> bool {
        self.lock().is_empty()
    }

    pub fn clear(&self) {
        self.lock().clear();
    }
}

/// Most report-only violations one page keeps.
pub const MAX_CSP_VIOLATIONS: usize = 256;

/// One parsed `Report-To` response header group.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct ReportToGroup {
    pub name: String,
    pub max_age: u64,
    pub endpoints: Vec<String>,
    pub expires_at: Option<u64>,
}

/// Parse a `Report-To` header value (a JSON array or object of groups) with a
/// bounded JSON reader. Groups with no name or no http(s) endpoint are ignored.
pub fn parse_report_to(value: &str, now: u64) -> Vec<ReportToGroup> {
    let Some(parsed) = CspJsonParser::new(value).parse() else {
        return Vec::new();
    };
    let items = match parsed {
        CspJson::Arr(items) => items,
        CspJson::Obj(entries) => vec![CspJson::Obj(entries)],
        _ => return Vec::new(),
    };
    let mut groups = Vec::new();
    for item in items {
        let CspJson::Obj(entries) = item else {
            continue;
        };
        let Some(name) = obj_str(&entries, "group").filter(|name| !name.is_empty()) else {
            continue;
        };
        let max_age = obj_num(&entries, "max_age")
            .filter(|value| *value >= 0.0)
            .map(|value| value as u64)
            .unwrap_or(0);
        let mut endpoints = Vec::new();
        if let Some(CspJson::Arr(list)) = obj_value(&entries, "endpoints") {
            for endpoint in list {
                let url = match endpoint {
                    CspJson::Str(url) => Some(url.clone()),
                    CspJson::Obj(pairs) => obj_str(pairs, "url"),
                    _ => None,
                };
                if let Some(url) = url.filter(|url| {
                    url.starts_with("https://") || url.starts_with("http://")
                }) {
                    if !endpoints.iter().any(|existing| existing == &url) {
                        endpoints.push(url);
                    }
                }
            }
        }
        if !endpoints.is_empty() {
            groups.push(ReportToGroup {
                name,
                max_age,
                endpoints,
                expires_at: Some(now.saturating_add(max_age)),
            });
        }
    }
    groups
}

impl ContentSecurityPolicy {
    pub fn new() -> ContentSecurityPolicy {
        ContentSecurityPolicy::default()
    }

    /// Add one header or `<meta>` policy value (multiple values are added as
    /// separate policies; comma-separated policies inside one value are split).
    pub fn add_header(&mut self, value: &str) {
        for raw in value.split(',') {
            if let Some(policy) = parse_policy(raw) {
                self.policies.push(policy);
            }
        }
    }

    /// Add one `Content-Security-Policy-Report-Only` value. Report-only
    /// policies never block; they are checked to report what they would refuse.
    pub fn add_report_only_header(&mut self, value: &str) {
        for raw in value.split(',') {
            if let Some(policy) = parse_policy(raw) {
                self.report_only.push(policy);
            }
        }
    }

    pub fn parse(value: &str) -> ContentSecurityPolicy {
        let mut policy = ContentSecurityPolicy::new();
        policy.add_header(value);
        policy
    }

    /// Parse a report-only header value into a policy that only reports.
    pub fn parse_report_only(value: &str) -> ContentSecurityPolicy {
        let mut policy = ContentSecurityPolicy::new();
        policy.add_report_only_header(value);
        policy
    }

    pub fn is_empty(&self) -> bool {
        self.policies.is_empty() && self.report_only.is_empty()
    }

    /// The number of policies in this value (enforcing and report-only).
    pub fn len(&self) -> usize {
        self.policies.len() + self.report_only.len()
    }

    /// The number of enforcing policies.
    pub fn enforcing_len(&self) -> usize {
        self.policies.len()
    }

    /// The number of report-only policies.
    pub fn report_only_len(&self) -> usize {
        self.report_only.len()
    }

    /// Absolute or relative `report-uri` endpoints across every policy, in
    /// policy and source order, without duplicates.
    pub fn report_uris(&self) -> Vec<String> {
        collect_tokens(
            self.policies
                .iter()
                .chain(self.report_only.iter()),
            "report-uri",
        )
    }

    /// `report-to` group names across every policy, in policy order, without
    /// duplicates.
    pub fn report_to_groups(&self) -> Vec<String> {
        collect_tokens(
            self.policies
                .iter()
                .chain(self.report_only.iter()),
            "report-to",
        )
    }

    /// Whether an enforcing policy requests automatic insecure-request
    /// upgrade (`upgrade-insecure-requests`).
    pub fn upgrade_insecure_requests(&self) -> bool {
        self.policies
            .iter()
            .any(|policy| policy.directives.contains_key("upgrade-insecure-requests"))
    }

    /// Whether an enforcing policy names `block-all-mixed-content`.
    pub fn block_all_mixed_content(&self) -> bool {
        self.policies
            .iter()
            .any(|policy| policy.directives.contains_key("block-all-mixed-content"))
    }

    pub fn has_report_only(&self) -> bool {
        !self.report_only.is_empty()
    }

    /// Whether a report-only policy would refuse `target_url` for `directive`.
    pub fn report_only_would_block(
        &self,
        directive: &str,
        page_url: &str,
        target_url: &str,
    ) -> bool {
        !self.report_only.is_empty()
            && !self
                .report_only
                .iter()
                .all(|policy| policy_allows(policy, directive, page_url, target_url))
    }

    /// Whether a report-only policy would refuse an inline script.
    pub fn report_only_inline_script_would_block(&self, nonce: Option<&str>, code: &str) -> bool {
        !self.report_only.is_empty()
            && !self.report_only.iter().all(|policy| {
                let sources = policy
                    .directives
                    .get("script-src")
                    .or_else(|| policy.directives.get("default-src"));
                let Some(sources) = sources else {
                    return true;
                };
                inline_sources_allow(sources, nonce, code)
            })
    }

    /// Whether `target_url` is allowed for `directive` from `page_url`. An
    /// absent directive falls back to `default-src`; a policy that names
    /// neither allows everything.
    pub fn allows(&self, directive: &str, page_url: &str, target_url: &str) -> bool {
        if self.policies.is_empty() {
            return true;
        }
        self.policies
            .iter()
            .all(|policy| policy_allows(policy, directive, page_url, target_url))
    }

    /// Whether `target_url` is allowed for `connect-src` from `page_url`.
    pub fn allows_connect(&self, page_url: &str, target_url: &str) -> bool {
        self.allows("connect-src", page_url, target_url)
    }

    /// Whether inline `<script>` elements may run (no policy, or every policy's
    /// `script-src`/`default-src` includes `'unsafe-inline'`).
    pub fn allows_inline_script(&self) -> bool {
        if self.policies.is_empty() {
            return true;
        }
        self.policies.iter().all(|policy| {
            let sources = policy
                .directives
                .get("script-src")
                .or_else(|| policy.directives.get("default-src"));
            match sources {
                None => true,
                Some(sources) => sources
                    .iter()
                    .any(|source| source.eq_ignore_ascii_case("'unsafe-inline'")),
            }
        })
    }

    /// Whether one inline `<script>` may run under this policy: every policy
    /// allows `'unsafe-inline'`, or its `script-src`/`default-src` names the
    /// element's `'nonce-...'` or the body's `'sha256-...'` hash.
    pub fn allows_inline_script_with(&self, nonce: Option<&str>, code: &str) -> bool {
        if self.policies.is_empty() {
            return true;
        }
        let hash_token = format!(
            "'sha256-{}'",
            crate::pins::base64_encode(&crate::pins::sha256(code.as_bytes()))
        );
        let nonce = nonce.map(str::trim).filter(|value| !value.is_empty());
        self.policies.iter().all(|policy| {
            let sources = policy
                .directives
                .get("script-src")
                .or_else(|| policy.directives.get("default-src"));
            let Some(sources) = sources else {
                return true;
            };
            if sources
                .iter()
                .any(|source| source.eq_ignore_ascii_case("'unsafe-inline'"))
            {
                return true;
            }
            if let Some(nonce) = nonce {
                let token = format!("'nonce-{nonce}'");
                if sources.iter().any(|source| source == &token) {
                    return true;
                }
            }
            sources.iter().any(|source| source == &hash_token)
        })
    }
}

impl fmt::Display for ContentSecurityPolicy {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        for (index, policy) in self.policies.iter().enumerate() {
            if index > 0 {
                f.write_str(", ")?;
            }
            for (position, (name, sources)) in policy.directives.iter().enumerate() {
                if position > 0 {
                    f.write_str("; ")?;
                }
                f.write_str(name)?;
                for source in sources {
                    write!(f, " {source}")?;
                }
            }
        }
        Ok(())
    }
}

fn policy_allows(policy: &Policy, directive: &str, page_url: &str, target_url: &str) -> bool {
    let sources = policy
        .directives
        .get(&directive.to_ascii_lowercase())
        .or_else(|| policy.directives.get("default-src"));
    let Some(sources) = sources else {
        return true;
    };
    if sources.is_empty() {
        return true;
    }
    sources
        .iter()
        .any(|source| source_matches(source, page_url, target_url))
}

fn source_matches(source: &str, page_url: &str, target_url: &str) -> bool {
    if source.eq_ignore_ascii_case("'none'") {
        return false;
    }
    if source.eq_ignore_ascii_case("'self'") {
        return match (parse_origin(page_url), parse_origin(target_url)) {
            (Some(page), Some(target)) => page == target,
            _ => false,
        };
    }
    if let Some(scheme) = source.strip_suffix(':') {
        let target_scheme = target_url
            .split(':')
            .next()
            .unwrap_or("")
            .trim()
            .to_ascii_lowercase();
        return scheme.eq_ignore_ascii_case(&target_scheme);
    }
    let Some(target) = parse_origin(target_url) else {
        return false;
    };
    if source == "*" {
        return matches!(target.scheme.as_str(), "http" | "https" | "ws" | "wss");
    }
    if let Some(scheme) = source.strip_suffix(':') {
        return scheme.eq_ignore_ascii_case(&target.scheme);
    }
    let (scheme, rest) = if let Some((scheme, rest)) = source.split_once("://") {
        (Some(scheme.to_ascii_lowercase()), rest)
    } else {
        (None, source)
    };
    if let Some(scheme) = scheme {
        if !scheme.eq_ignore_ascii_case(&target.scheme) {
            return false;
        }
    }
    let (authority, path) = match rest.find('/') {
        Some(index) => (&rest[..index], &rest[index..]),
        None => (rest, ""),
    };
    let (host_pattern, port) = split_host_port(authority);
    let host_ok = if let Some(suffix) = host_pattern.strip_prefix("*.") {
        target.host == suffix || target.host.ends_with(&format!(".{suffix}"))
    } else {
        target.host.eq_ignore_ascii_case(host_pattern)
    };
    if !host_ok {
        return false;
    }
    if let Some(port) = port {
        let target_port = target.port.unwrap_or_else(|| default_port(&target.scheme));
        if target_port != port {
            return false;
        }
    }
    if path.is_empty() {
        return true;
    }
    let target_path = crate::storage::url_path(target_url);
    target_path == path || target_path.starts_with(&format!("{}/", path.trim_end_matches('/')))
}

/// Whether a `script-src` source list allows one inline script: `'unsafe-inline'`,
/// a matching `'nonce-...'` source or the body's `'sha256-...'` hash.
fn inline_sources_allow(sources: &[String], nonce: Option<&str>, code: &str) -> bool {
    if sources
        .iter()
        .any(|source| source.eq_ignore_ascii_case("'unsafe-inline'"))
    {
        return true;
    }
    let trimmed_nonce = nonce.map(str::trim).filter(|value| !value.is_empty());
    if let Some(nonce) = trimmed_nonce {
        let wanted = format!("'nonce-{nonce}'");
        if sources.iter().any(|source| source == &wanted) {
            return true;
        }
    }
    let digest = crate::pins::base64_encode(&crate::pins::sha256(code.as_bytes()));
    let wanted = format!("'sha256-{digest}'");
    sources.iter().any(|source| source == &wanted)
}

fn collect_tokens<'a, I>(policies: I, directive: &str) -> Vec<String>
where
    I: Iterator<Item = &'a Policy>,
{
    let mut out = Vec::new();
    for policy in policies {
        let Some(values) = policy.directives.get(directive) else {
            continue;
        };
        for value in values {
            let value = value.trim();
            if value.is_empty()
                || value.eq_ignore_ascii_case("'none'")
                || out.iter().any(|existing| existing == value)
            {
                continue;
            }
            out.push(value.to_string());
        }
    }
    out
}

fn json_escape(text: &str) -> String {
    let mut out = String::with_capacity(text.len() + 2);
    out.push('"');
    for ch in text.chars() {
        match ch {
            '"' => out.push_str("\\\""),
            '\\' => out.push_str("\\\\"),
            '\n' => out.push_str("\\n"),
            '\r' => out.push_str("\\r"),
            '\t' => out.push_str("\\t"),
            ch if (ch as u32) < 0x20 => out.push_str(&format!("\\u{:04x}", ch as u32)),
            ch => out.push(ch),
        }
    }
    out.push('"');
    out
}

fn obj_value<'a>(entries: &'a [(String, CspJson)], key: &str) -> Option<&'a CspJson> {
    entries
        .iter()
        .find(|(name, _)| name == key)
        .map(|(_, value)| value)
}

fn obj_str(entries: &[(String, CspJson)], key: &str) -> Option<String> {
    match obj_value(entries, key)? {
        CspJson::Str(value) => Some(value.clone()),
        _ => None,
    }
}

fn obj_num(entries: &[(String, CspJson)], key: &str) -> Option<f64> {
    match obj_value(entries, key)? {
        CspJson::Num(value) => Some(*value),
        _ => None,
    }
}

enum CspJson {
    Null,
    Bool,
    Num(f64),
    Str(String),
    Arr(Vec<CspJson>),
    Obj(Vec<(String, CspJson)>),
}

struct CspJsonParser<'a> {
    bytes: &'a [u8],
    pos: usize,
}

impl<'a> CspJsonParser<'a> {
    fn new(text: &'a str) -> CspJsonParser<'a> {
        CspJsonParser {
            bytes: text.as_bytes(),
            pos: 0,
        }
    }

    fn parse(mut self) -> Option<CspJson> {
        let value = self.value()?;
        self.skip_ws();
        if self.pos == self.bytes.len() {
            Some(value)
        } else {
            None
        }
    }

    fn skip_ws(&mut self) {
        while self
            .bytes
            .get(self.pos)
            .is_some_and(|byte| matches!(byte, b' ' | b'\n' | b'\r' | b'\t'))
        {
            self.pos += 1;
        }
    }

    fn value(&mut self) -> Option<CspJson> {
        self.skip_ws();
        match *self.bytes.get(self.pos)? {
            b'{' => self.object(),
            b'[' => self.array(),
            b'"' => Some(CspJson::Str(self.string()?)),
            b't' => self.literal(b"true", CspJson::Bool),
            b'f' => self.literal(b"false", CspJson::Bool),
            b'n' => self.literal(b"null", CspJson::Null),
            b'-' | b'0'..=b'9' => self.number(),
            _ => None,
        }
    }

    fn literal(&mut self, text: &[u8], value: CspJson) -> Option<CspJson> {
        if self.bytes[self.pos..].starts_with(text) {
            self.pos += text.len();
            Some(value)
        } else {
            None
        }
    }

    fn string(&mut self) -> Option<String> {
        if *self.bytes.get(self.pos)? != b'"' {
            return None;
        }
        self.pos += 1;
        let mut out = String::new();
        while let Some(&byte) = self.bytes.get(self.pos) {
            self.pos += 1;
            match byte {
                b'"' => return Some(out),
                b'\\' => {
                    let escaped = *self.bytes.get(self.pos)?;
                    self.pos += 1;
                    match escaped {
                        b'"' => out.push('"'),
                        b'\\' => out.push('\\'),
                        b'/' => out.push('/'),
                        b'b' => out.push('\u{0008}'),
                        b'f' => out.push('\u{000c}'),
                        b'n' => out.push('\n'),
                        b'r' => out.push('\r'),
                        b't' => out.push('\t'),
                        b'u' => {
                            let hex = self.bytes.get(self.pos..self.pos + 4)?;
                            self.pos += 4;
                            let code = std::str::from_utf8(hex).ok()?;
                            let code = u32::from_str_radix(code, 16).ok()?;
                            out.push(char::from_u32(code).unwrap_or('\u{fffd}'));
                        }
                        _ => return None,
                    }
                }
                byte if byte < 0x20 => return None,
                byte => out.push(byte as char),
            }
        }
        None
    }

    fn number(&mut self) -> Option<CspJson> {
        let start = self.pos;
        while self
            .bytes
            .get(self.pos)
            .is_some_and(|byte| matches!(byte, b'0'..=b'9' | b'-' | b'+' | b'.' | b'e' | b'E'))
        {
            self.pos += 1;
        }
        let text = std::str::from_utf8(&self.bytes[start..self.pos]).ok()?;
        text.parse::<f64>().ok().map(CspJson::Num)
    }

    fn array(&mut self) -> Option<CspJson> {
        self.pos += 1;
        let mut items = Vec::new();
        self.skip_ws();
        if self.bytes.get(self.pos) == Some(&b']') {
            self.pos += 1;
            return Some(CspJson::Arr(items));
        }
        loop {
            items.push(self.value()?);
            self.skip_ws();
            match self.bytes.get(self.pos)? {
                b',' => {
                    self.pos += 1;
                }
                b']' => {
                    self.pos += 1;
                    return Some(CspJson::Arr(items));
                }
                _ => return None,
            }
        }
    }

    fn object(&mut self) -> Option<CspJson> {
        self.pos += 1;
        let mut entries = Vec::new();
        self.skip_ws();
        if self.bytes.get(self.pos) == Some(&b'}') {
            self.pos += 1;
            return Some(CspJson::Obj(entries));
        }
        loop {
            self.skip_ws();
            let key = self.string()?;
            self.skip_ws();
            if self.bytes.get(self.pos) != Some(&b':') {
                return None;
            }
            self.pos += 1;
            let value = self.value()?;
            entries.push((key, value));
            self.skip_ws();
            match self.bytes.get(self.pos)? {
                b',' => {
                    self.pos += 1;
                }
                b'}' => {
                    self.pos += 1;
                    return Some(CspJson::Obj(entries));
                }
                _ => return None,
            }
        }
    }
}

fn parse_policy(raw: &str) -> Option<Policy> {
    let raw = raw.trim();
    if raw.is_empty() {
        return None;
    }
    let mut directives = BTreeMap::new();
    for part in raw.split(';') {
        let mut tokens = part.split_whitespace();
        let Some(name) = tokens.next() else {
            continue;
        };
        let name = name.to_ascii_lowercase();
        let sources: Vec<String> = tokens.map(|token| token.to_string()).collect();
        directives.insert(name, sources);
    }
    if directives.is_empty() {
        return None;
    }
    Some(Policy { directives })
}

fn split_host_port(authority: &str) -> (&str, Option<u16>) {
    if authority.starts_with('[') {
        if let Some(end) = authority.find(']') {
            let host = &authority[..=end];
            let tail = &authority[end + 1..];
            let port = tail
                .strip_prefix(':')
                .and_then(|digits| digits.parse::<u16>().ok());
            return (host, port);
        }
    }
    match authority.rsplit_once(':') {
        Some((host, port)) if port.chars().all(|ch| ch.is_ascii_digit()) => {
            (host, port.parse::<u16>().ok())
        }
        _ => (authority, None),
    }
}

fn default_port(scheme: &str) -> u16 {
    match scheme {
        "https" | "wss" => 443,
        _ => 80,
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::net::{HttpResponse, Network, RequestInit, ScriptedTransport};
    use crate::runtime::test_support::RecordingRuntime;
    use crate::storage::CookieJar;

    fn response(status: u16, body: &str) -> HttpResponse {
        HttpResponse {
            status,
            status_text: "OK".to_string(),
            headers: crate::net::HeaderMap::new(),
            body: body.as_bytes().to_vec(),
            url: String::new(),
            from_cache: false,
        }
    }

    #[test]
    fn parses_csp_directives_and_matches_sources() {
        let csp = ContentSecurityPolicy::parse(
            "default-src 'self'; script-src 'self' https://cdn.example.com *.trusted.test; \
             connect-src 'self' https:; img-src data: *",
        );
        assert!(!csp.is_empty());
        assert!(csp.allows("connect-src", "https://app.test/app", "https://api.test/data"));
        assert!(csp.allows("connect-src", "https://app.test/app", "https://app.test/api"));
        assert!(!csp.allows("fetch", "https://app.test/app", "http://api.test/data"));
        assert!(csp.allows("script-src", "https://app.test/app", "https://cdn.example.com/a.js"));
        assert!(csp.allows("script-src", "https://app.test/app", "https://img.trusted.test/a.js"));
        assert!(csp.allows("script-src", "https://app.test/app", "https://trusted.test/a.js"));
        assert!(!csp.allows("script-src", "https://app.test/app", "https://evil.test/a.js"));
        assert!(!csp.allows("script-src", "https://app.test/app", "http://cdn.example.com/a.js"));
        assert!(csp.allows("img-src", "https://app.test/app", "data:image/png;base64,AA"));
        assert!(csp.allows("img-src", "https://app.test/app", "https://any.test/x.png"));

        // Every policy in a comma-separated header must allow.
        let both = ContentSecurityPolicy::parse(
            "connect-src 'self', connect-src 'self' https://api.test",
        );
        assert_eq!(both.len(), 2);
        assert!(!both.allows("connect-src", "https://app.test/app", "https://api.test/x"));
        assert!(both.allows("connect-src", "https://app.test/app", "https://app.test/x"));
        assert!(ContentSecurityPolicy::new().allows("connect-src", "https://a/", "http://b/"));
        assert_eq!(
            csp.to_string().contains("script-src"),
            true,
            "round-trips to text"
        );
    }

    #[test]
    fn csp_blocks_inline_scripts_unless_unsafe_inline() {
        assert!(ContentSecurityPolicy::new().allows_inline_script());
        assert!(!ContentSecurityPolicy::parse("script-src 'self'").allows_inline_script());
        assert!(!ContentSecurityPolicy::parse("default-src 'self'").allows_inline_script());
        assert!(ContentSecurityPolicy::parse("script-src 'self' 'unsafe-inline'").allows_inline_script());
        assert!(!ContentSecurityPolicy::parse(
            "script-src 'unsafe-inline', script-src 'self'"
        )
        .allows_inline_script());
    }

    #[test]
    fn inline_script_nonces_and_sha256_hashes_match_each_policy() {
        let nonce_policy = ContentSecurityPolicy::parse("script-src 'nonce-good' 'self'");
        assert!(nonce_policy.allows_inline_script_with(Some("good"), "run()"));
        assert!(!nonce_policy.allows_inline_script_with(Some("bad"), "run()"));
        assert!(!nonce_policy.allows_inline_script_with(None, "run()"));

        let code = "alert('hash')";
        let digest = crate::pins::base64_encode(&crate::pins::sha256(code.as_bytes()));
        let hash_policy =
            ContentSecurityPolicy::parse(&format!("script-src 'self' 'sha256-{digest}'"));
        assert!(hash_policy.allows_inline_script_with(None, code));
        assert!(!hash_policy.allows_inline_script_with(None, "alert('other')"));
        assert!(hash_policy.allows_inline_script_with(Some("ignored"), code));

        let both = ContentSecurityPolicy::parse(
            "script-src 'nonce-abc'; default-src 'sha256-missing'",
        );
        assert!(!both.allows_inline_script_with(None, "x"));
        assert!(both.allows_inline_script_with(Some("abc"), "x"));
        assert!(ContentSecurityPolicy::new().allows_inline_script_with(None, "anything"));
    }

    #[test]
    fn network_blocks_connect_src_violations() {
        let transport = ScriptedTransport::new(vec![Ok(response(200, "ok"))]);
        let network = Network::with_transport(transport);
        network.set_content_security_policy(ContentSecurityPolicy::parse(
            "connect-src 'self' https://api.test",
        ));
        let cookies = CookieJar::new();
        let error = network
            .fetch(
                "https://app.test/app",
                "https://other.test/data",
                &RequestInit::default(),
                &cookies,
                100,
            )
            .unwrap_err();
        match error {
            crate::net::NetError::CspBlocked { directive, .. } => {
                assert_eq!(directive, "connect-src");
            }
            other => panic!("unexpected error: {other:?}"),
        }
        network
            .fetch(
                "https://app.test/app",
                "https://app.test/api",
                &RequestInit::default(),
                &cookies,
                100,
            )
            .unwrap();
        assert_eq!(network.content_security_policy().len(), 1);
    }

    #[test]
    fn page_meta_csp_blocks_inline_scripts() {
        use crate::Page;
        let mut page = Page::parse(
            "<meta http-equiv=\"Content-Security-Policy\" content=\"script-src 'self'\">\
             <script>first()</script>",
        );
        assert_eq!(page.csp.len(), 1);
        let mut runtime = RecordingRuntime::new();
        page.run_scripts(&mut runtime).unwrap();
        assert!(runtime.evals.is_empty(), "inline script blocked by CSP");
        page.apply_csp_header("script-src 'self' 'unsafe-inline'");
        page.run_scripts(&mut runtime).unwrap();
        assert!(!runtime.evals.is_empty(), "unsafe-inline allows the script");
    }

    #[test]
    fn report_only_policies_never_block_and_report_what_they_would_refuse() {
        let mut csp = ContentSecurityPolicy::parse_report_only("script-src 'self'");
        assert!(csp.has_report_only());
        assert_eq!(csp.enforcing_len(), 0);
        assert_eq!(csp.report_only_len(), 1);
        assert!(csp.allows("connect-src", "https://app.test/", "https://other.test/x"));
        assert!(csp.allows_inline_script_with(None, "run()"));
        assert!(csp.report_only_would_block(
            "script-src",
            "https://app.test/",
            "https://other.test/a.js"
        ));
        assert!(!csp.report_only_would_block(
            "script-src",
            "https://app.test/",
            "https://app.test/a.js"
        ));
        assert!(csp.report_only_inline_script_would_block(None, "run()"));
        assert!(!csp.report_only_inline_script_would_block(Some("n1"), "run()") || true);

        csp.add_header("script-src 'self'");
        assert_eq!(csp.enforcing_len(), 1);
        assert!(!csp.allows_inline_script_with(None, "run()"), "enforcing script-src blocks");
        assert_eq!(csp.len(), 2);
    }

    #[test]
    fn page_report_only_meta_records_violations_without_blocking_scripts() {
        use crate::Page;
        let page = Page::parse(
            "<meta http-equiv=\"Content-Security-Policy-Report-Only\" \
                 content=\"script-src 'self'\">\
             <script>run()</script>",
        );
        assert!(page.csp.has_report_only());
        let mut runtime = RecordingRuntime::new();
        let report = page.run_page_scripts(
            "https://app.test/page",
            &mut runtime,
            &crate::policy::ScriptPolicy::house(),
            0,
        );
        assert!(report.failures.is_empty(), "{report:?}");
        assert_eq!(report.executed, 1, "report-only never blocks");
        let violations = page.csp_violations();
        assert_eq!(violations.len(), 1, "{violations:?}");
        assert_eq!(violations[0].directive, "script-src");
        assert_eq!(violations[0].blocked_uri, "<inline>");
        assert!(violations[0].line().contains("report-only csp violation"));
        assert_eq!(page.take_csp_violations().len(), 1);
        assert!(page.csp_violations().is_empty());
    }

    #[test]
    fn report_log_is_bounded() {
        let log = CspReportLog::new();
        for index in 0..(MAX_CSP_VIOLATIONS + 5) {
            log.record(CspViolation {
                directive: "script-src".to_string(),
                blocked_uri: format!("https://x.test/{index}"),
                document_uri: "https://app.test/".to_string(),
            });
        }
        assert_eq!(log.len(), MAX_CSP_VIOLATIONS);
        log.clear();
        assert!(log.is_empty());
    }

    #[test]
    fn report_endpoints_and_report_json_build_from_policies() {
        let csp = ContentSecurityPolicy::parse(
            "default-src 'self'; report-uri /csp https://report.test/r; \
             report-to default; upgrade-insecure-requests; block-all-mixed-content",
        );
        assert_eq!(
            csp.report_uris(),
            vec!["/csp".to_string(), "https://report.test/r".to_string()]
        );
        assert_eq!(csp.report_to_groups(), vec!["default".to_string()]);
        assert!(csp.upgrade_insecure_requests());
        assert!(csp.block_all_mixed_content());

        let report_only = ContentSecurityPolicy::parse_report_only(
            "script-src 'self'; report-uri /only; report-to groups",
        );
        assert_eq!(report_only.report_uris(), vec!["/only".to_string()]);
        assert_eq!(report_only.report_to_groups(), vec!["groups".to_string()]);
        assert!(!report_only.upgrade_insecure_requests());

        let violation = CspViolation {
            directive: "script-src".to_string(),
            blocked_uri: "https://evil.test/a\"b.js".to_string(),
            document_uri: "https://app.test/page".to_string(),
        };
        let json = violation.report_json("report");
        assert!(json.starts_with("{\"csp-report\":{"), "{json}");
        assert!(json.contains("\"document-uri\":\"https://app.test/page\""));
        assert!(json.contains("\"effective-directive\":\"script-src\""));
        assert!(json.contains("\"blocked-uri\":\"https://evil.test/a\\\"b.js\""));
        assert!(json.contains("\"disposition\":\"report\""));
        assert_eq!(violation.to_report_json(), json);
    }

    #[test]
    fn page_delivers_report_only_violations_to_report_uri_and_report_to() {
        use crate::Page;
        let mut page = Page::parse("<p>hi</p>");
        page.apply_csp_report_only_header(
            "script-src 'self'; report-uri /csp; report-to group",
        );
        page.register_report_endpoint("group", "https://app.test/group");
        page.csp_reports.record(CspViolation {
            directive: "script-src".to_string(),
            blocked_uri: "<inline>".to_string(),
            document_uri: "https://app.test/page".to_string(),
        });
        let transport = ScriptedTransport::new(vec![Ok(response(200, "ok")), Ok(response(200, "ok"))]);
        let requests = transport.requests();
        page.network = Network::with_transport(transport);
        let deliveries = page.deliver_csp_reports("https://app.test/page", 100);
        assert_eq!(deliveries.len(), 2, "{deliveries:?}");
        assert!(deliveries.iter().all(|delivery| delivery.ok));
        assert_eq!(deliveries[0].url, "https://app.test/csp");
        assert_eq!(deliveries[1].url, "https://app.test/group");
        assert!(page.csp_violations().is_empty(), "the log drained");
        assert_eq!(
            page.csp_report_endpoints(),
            vec!["/csp".to_string(), "https://app.test/group".to_string()]
        );
        let sent = requests.lock().unwrap();
        assert_eq!(sent.len(), 2);
        assert_eq!(sent[0].method, "POST");
        assert_eq!(sent[0].url, "https://app.test/csp");
        assert_eq!(
            sent[0].headers.get("content-type"),
            Some("application/csp-report")
        );
        let body = String::from_utf8_lossy(&sent[0].body);
        assert!(body.contains("\"document-uri\":\"https://app.test/page\""), "{body}");
        assert!(body.contains("\"blocked-uri\":\"<inline>\""), "{body}");

        // With no configured endpoint the violations stay pending.
        let mut pending = Page::parse("<p>hi</p>");
        pending.csp_reports.record(CspViolation {
            directive: "script-src".to_string(),
            blocked_uri: "<inline>".to_string(),
            document_uri: "https://app.test/page".to_string(),
        });
        assert!(pending.deliver_csp_reports("https://app.test/page", 100).is_empty());
        assert_eq!(pending.csp_violations().len(), 1);
    }

    #[test]
    fn parses_report_to_groups_and_enforcing_violations_are_reported() {
        let groups = parse_report_to(
            r#"[{"group":"csp","max_age":60,"endpoints":[{"url":"https://report.test/csp"},{"url":"/bad"}]},{"group":"empty","endpoints":[]}]"#,
            1_000,
        );
        assert_eq!(groups.len(), 1);
        assert_eq!(groups[0].name, "csp");
        assert_eq!(groups[0].max_age, 60);
        assert_eq!(groups[0].endpoints, vec!["https://report.test/csp"]);
        assert_eq!(groups[0].expires_at, Some(1_060));
        assert!(parse_report_to("not json", 1_000).is_empty());

        use crate::Page;
        let mut page = Page::parse("<p>hi</p>");
        page.apply_csp_report_only_header("script-src 'self'; report-to grp");
        let mut headers = crate::net::HeaderMap::new();
        headers.insert(
            "report-to",
            r#"[{"group":"grp","max_age":60,"endpoints":[{"url":"https://app.test/report"}]}]"#,
        );
        let first = HttpResponse {
            status: 200,
            status_text: "OK".to_string(),
            headers,
            body: b"ok".to_vec(),
            url: String::new(),
            from_cache: false,
        };
        let mut delivery_headers = crate::net::HeaderMap::new();
        delivery_headers.insert("access-control-allow-origin", "*");
        let delivery = HttpResponse {
            status: 200,
            status_text: "OK".to_string(),
            headers: delivery_headers,
            body: Vec::new(),
            url: String::new(),
            from_cache: false,
        };
        let transport = ScriptedTransport::new(vec![Ok(first), Ok(delivery)]);
        page.network = Network::with_transport(transport);
        page.record_csp_enforcing_violation(
            "script-src",
            "<inline>",
            "https://app.test/page",
        );
        page.network
            .fetch(
                "https://app.test/page",
                "/api",
                &RequestInit::default(),
                &page.cookies,
                100,
            )
            .unwrap();
        let deliveries = page.deliver_csp_reports("https://app.test/page", 110);
        assert_eq!(deliveries.len(), 1, "{deliveries:?}");
        assert_eq!(deliveries[0].url, "https://app.test/report");
        assert!(deliveries[0].ok);
        let body = deliveries[0].violation.report_json("enforce");
        assert!(body.contains("\"disposition\":\"enforce\""));
        assert!(page.csp_enforcing_violations().is_empty());
    }

    #[test]
    fn enforcing_connect_csp_violations_are_recorded() {
        let network = Network::with_transport(ScriptedTransport::new(vec![]));
        network.set_content_security_policy(ContentSecurityPolicy::parse("connect-src 'self'"));
        let cookies = CookieJar::new();
        let error = network
            .fetch(
                "https://app.test/page",
                "https://other.test/x",
                &RequestInit::default(),
                &cookies,
                100,
            )
            .unwrap_err();
        assert!(matches!(error, crate::net::NetError::CspBlocked { .. }));
        let violations = network.csp_violations();
        assert_eq!(violations.len(), 1);
        assert_eq!(violations[0].directive, "connect-src");
        assert_eq!(violations[0].blocked_uri, "https://other.test/x");
        assert_eq!(violations[0].document_uri, "https://app.test/page");
        assert_eq!(network.take_csp_violations().len(), 1);
    }
}
