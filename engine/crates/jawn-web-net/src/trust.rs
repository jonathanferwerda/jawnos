//! Transport trust policy for `jawn-web` (A5).
//!
//! `TrustPolicy` records `Strict-Transport-Security` responses per host
//! (`max-age`, `includeSubDomains`, expiry), upgrades plain-HTTP requests for
//! those hosts, blocks mixed content (an insecure subresource on a secure
//! context) and exposes the secure-context check service workers and other
//! powerful APIs share. `TRUST_SHIM_JS` installs `isSecureContext` and a small
//! `jawnTrust` helper over the `__jawn_trust_*` host functions. Certificate
//! pin sets live here too (`CertificatePins`): hosts and TLS transports can
//! require a pinned SHA-256 peer digest. `RootStore` carries a host-supplied
//! PEM/DER trust root set (additive to or replacing the system roots), which
//! the native-tls transport installs into its connector.

use std::collections::BTreeMap;
use std::fmt;
use std::sync::{Arc, Mutex, MutexGuard};
use std::time::{SystemTime, UNIX_EPOCH};

use crate::net::HeaderMap;
use jawn_web_core::pins::{CertificatePin, CertificatePins, PinError};
use jawn_web_core::runtime::{JsError, JsRuntime, JsValue};
use crate::storage::{parse_origin, Origin};

/// Longest HSTS lifetime accepted, in seconds (two years).
pub const MAX_HSTS_AGE_SECONDS: u64 = 63_072_000;

/// JavaScript that installs `isSecureContext` and `globalThis.jawnTrust` over
/// the `__jawn_trust_*` host functions.
pub const TRUST_SHIM_JS: &str = r#"
(function () {
  try {
    Object.defineProperty(globalThis, "isSecureContext", {
      get: function () { return __jawn_trust_is_secure_context(""); },
      configurable: true
    });
  } catch (error) {
    globalThis.isSecureContext = __jawn_trust_is_secure_context("");
  }
  globalThis.jawnTrust = {
    isSecureContext: function (url) {
      return __jawn_trust_is_secure_context(url === undefined ? "" : String(url));
    },
    upgradeURL: function (url) {
      return String(__jawn_trust_hsts_upgrade(String(url)));
    }
  };
})();
"#;

/// A recorded `Strict-Transport-Security` policy for one host.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct HstsEntry {
    pub host: String,
    pub expires_at: u64,
    pub include_subdomains: bool,
}

/// Failure parsing or accepting a trust root.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum RootError {
    InvalidPem(String),
    EmptyCertificate,
}

impl fmt::Display for RootError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            RootError::InvalidPem(message) => write!(f, "invalid root certificate PEM: {message}"),
            RootError::EmptyCertificate => write!(f, "root certificate is empty"),
        }
    }
}

impl std::error::Error for RootError {}

/// A host-supplied set of trusted root certificates (DER bytes).
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct RootStore {
    certificates: Vec<Vec<u8>>,
    replace_system_roots: bool,
}

impl RootStore {
    pub fn new() -> RootStore {
        RootStore::default()
    }

    /// Replace the platform roots instead of adding to them.
    pub fn replace_system_roots(mut self, replace: bool) -> RootStore {
        self.replace_system_roots = replace;
        self
    }

    pub fn replaces_system_roots(&self) -> bool {
        self.replace_system_roots
    }

    pub fn is_empty(&self) -> bool {
        self.certificates.is_empty()
    }

    pub fn len(&self) -> usize {
        self.certificates.len()
    }

    /// The stored roots as DER-encoded certificate bytes.
    pub fn certificates(&self) -> &[Vec<u8>] {
        &self.certificates
    }

    /// Add one DER-encoded certificate.
    pub fn add_der(&mut self, der: &[u8]) -> Result<(), RootError> {
        if der.is_empty() {
            return Err(RootError::EmptyCertificate);
        }
        self.certificates.push(der.to_vec());
        Ok(())
    }

    /// Parse one or more `-----BEGIN CERTIFICATE-----` PEM blocks.
    pub fn add_pem(&mut self, pem: &str) -> Result<usize, RootError> {
        let mut added = 0usize;
        let mut body: Option<String> = None;
        for line in pem.lines() {
            let trimmed = line.trim();
            if trimmed == "-----BEGIN CERTIFICATE-----" {
                if body.is_some() {
                    return Err(RootError::InvalidPem("nested BEGIN CERTIFICATE".to_string()));
                }
                body = Some(String::new());
            } else if trimmed == "-----END CERTIFICATE-----" {
                let Some(text) = body.take() else {
                    return Err(RootError::InvalidPem("END CERTIFICATE without BEGIN".to_string()));
                };
                let der = decode_pem_base64(&text)?;
                self.add_der(&der)?;
                added += 1;
            } else if let Some(text) = body.as_mut() {
                text.push_str(trimmed);
            }
        }
        if body.is_some() {
            return Err(RootError::InvalidPem("unterminated CERTIFICATE block".to_string()));
        }
        if added == 0 {
            return Err(RootError::InvalidPem("no CERTIFICATE block".to_string()));
        }
        Ok(added)
    }

    /// Merge another store's roots into this one.
    pub fn merge(&mut self, other: &RootStore) {
        for certificate in &other.certificates {
            if !self.certificates.contains(certificate) {
                self.certificates.push(certificate.clone());
            }
        }
        self.replace_system_roots |= other.replace_system_roots;
    }
}

fn decode_pem_base64(text: &str) -> Result<Vec<u8>, RootError> {
    let mut out = Vec::new();
    let mut buffer = 0u32;
    let mut bits = 0u32;
    for byte in text.bytes() {
        if byte.is_ascii_whitespace() {
            continue;
        }
        let value = match byte {
            b'A'..=b'Z' => byte - b'A',
            b'a'..=b'z' => byte - b'a' + 26,
            b'0'..=b'9' => byte - b'0' + 52,
            b'+' => 62,
            b'/' => 63,
            b'=' => break,
            _ => {
                return Err(RootError::InvalidPem(format!(
                    "invalid base64 byte {:?}",
                    byte as char
                )))
            }
        };
        buffer = ((buffer << 6) | value as u32) & 0x00ff_ffff;
        bits += 6;
        if bits >= 8 {
            bits -= 8;
            out.push(((buffer >> bits) & 0xff) as u8);
        }
    }
    if out.is_empty() {
        return Err(RootError::EmptyCertificate);
    }
    Ok(out)
}

struct TrustState {
    hsts: BTreeMap<String, HstsEntry>,
    block_mixed_content: bool,
    certificate_pins: CertificatePins,
    root_store: RootStore,
}

/// Shareable trust policy for one page's network.
#[derive(Clone)]
pub struct TrustPolicy {
    inner: Arc<Mutex<TrustState>>,
}

impl Default for TrustPolicy {
    fn default() -> TrustPolicy {
        TrustPolicy::new()
    }
}

impl fmt::Debug for TrustPolicy {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        let state = self.lock();
        f.debug_struct("TrustPolicy")
            .field("hsts", &state.hsts)
            .field("block_mixed_content", &state.block_mixed_content)
            .field("certificate_pins", &state.certificate_pins)
            .field("root_store_count", &state.root_store.len())
            .finish()
    }
}

impl TrustPolicy {
    pub fn new() -> TrustPolicy {
        TrustPolicy {
            inner: Arc::new(Mutex::new(TrustState {
                hsts: BTreeMap::new(),
                block_mixed_content: true,
                certificate_pins: CertificatePins::new(),
                root_store: RootStore::new(),
            })),
        }
    }

    /// A policy that lets mixed content through untouched (tests, diagnostics).
    pub fn with_mixed_content_blocking(block: bool) -> TrustPolicy {
        let policy = TrustPolicy::new();
        policy.set_mixed_content_blocking(block);
        policy
    }

    fn lock(&self) -> MutexGuard<'_, TrustState> {
        self.inner
            .lock()
            .unwrap_or_else(|poison| poison.into_inner())
    }

    pub fn block_mixed_content(&self) -> bool {
        self.lock().block_mixed_content
    }

    pub fn set_mixed_content_blocking(&self, block: bool) {
        self.lock().block_mixed_content = block;
    }

    /// Add a certificate pin for `host` (`*.example.com` wildcards allowed).
    pub fn add_certificate_pin(&self, host: &str, pin: CertificatePin) -> Result<(), PinError> {
        self.lock().certificate_pins.add_pin(host, pin)
    }

    /// Replace the whole pin set.
    pub fn set_certificate_pins(&self, pins: CertificatePins) {
        self.lock().certificate_pins = pins;
    }

    /// Load pins from a `host pin` text file into this policy.
    pub fn load_certificate_pins(&self, text: &str) -> Result<usize, PinError> {
        self.lock().certificate_pins.load_from_text(text)
    }

    /// A copy of the current pin set.
    pub fn certificate_pins(&self) -> CertificatePins {
        self.lock().certificate_pins.clone()
    }

    pub fn has_certificate_pins(&self, host: &str) -> bool {
        self.lock().certificate_pins.has_pins(host)
    }

    /// Verify a peer certificate against the configured pins for `host`.
    pub fn verify_certificate(
        &self,
        host: &str,
        der_certificate: &[u8],
        der_spki: Option<&[u8]>,
    ) -> Result<(), PinError> {
        self.lock()
            .certificate_pins
            .verify(host, der_certificate, der_spki)
    }

    /// Replace this policy's custom root store.
    pub fn set_root_store(&self, store: RootStore) {
        self.lock().root_store = store;
    }

    /// A copy of the current custom root store.
    pub fn root_store(&self) -> RootStore {
        self.lock().root_store.clone()
    }

    /// Add one DER root certificate to the store.
    pub fn add_root_der(&self, der: &[u8]) -> Result<(), RootError> {
        self.lock().root_store.add_der(der)
    }

    /// Add every `CERTIFICATE` PEM block in `pem` to the store.
    pub fn add_root_pem(&self, pem: &str) -> Result<usize, RootError> {
        self.lock().root_store.add_pem(pem)
    }

    pub fn has_root_store(&self) -> bool {
        !self.lock().root_store.is_empty()
    }

    /// Record any `Strict-Transport-Security` headers on a response served over
    /// HTTPS. A `max-age=0` header drops the host's entry. Returns whether a
    /// header was accepted.
    pub fn observe_response(&self, url: &str, headers: &HeaderMap, now: u64) -> bool {
        let Some(origin) = parse_origin(url) else {
            return false;
        };
        if origin.scheme != "https" {
            return false;
        }
        let mut changed = false;
        for value in headers.get_all("strict-transport-security") {
            let Some((max_age, include_subdomains)) = parse_hsts_header(value) else {
                continue;
            };
            let mut state = self.lock();
            if max_age == 0 {
                state.hsts.remove(&origin.host);
            } else {
                state.hsts.insert(
                    origin.host.clone(),
                    HstsEntry {
                        host: origin.host.clone(),
                        expires_at: now.saturating_add(max_age),
                        include_subdomains,
                    },
                );
            }
            changed = true;
        }
        changed
    }

    /// Upgrade an `http://` URL to `https://` when an unexpired HSTS entry
    /// covers its host (directly or with `includeSubDomains`).
    pub fn upgrade_url(&self, url: &str, now: u64) -> String {
        let Some(origin) = parse_origin(url) else {
            return url.to_string();
        };
        if origin.scheme != "http" {
            return url.to_string();
        }
        if !self.hsts_covers(&origin.host, now) {
            return url.to_string();
        }
        match url.split_once("://") {
            Some((_, rest)) => format!("https://{rest}"),
            None => url.to_string(),
        }
    }

    /// Whether an HSTS entry covers `host` at `now`.
    pub fn hsts_covers(&self, host: &str, now: u64) -> bool {
        let host = host.to_ascii_lowercase();
        let mut state = self.lock();
        let expired: Vec<String> = state
            .hsts
            .iter()
            .filter(|(_, entry)| entry.expires_at <= now)
            .map(|(key, _)| key.clone())
            .collect();
        for key in expired {
            state.hsts.remove(&key);
        }
        if state.hsts.contains_key(&host) {
            return true;
        }
        let mut current = host.as_str();
        while let Some(index) = current.find('.') {
            current = &current[index + 1..];
            if let Some(entry) = state.hsts.get(current) {
                if entry.include_subdomains {
                    return true;
                }
            }
        }
        false
    }

    /// Whether requesting `target_url` from `page_url` is mixed content: a
    /// secure context loading an insecure subresource. `ws://`/`wss://` are
    /// treated like `http://`/`https://`.
    pub fn is_mixed_content(&self, page_url: &str, target_url: &str) -> bool {
        if !self.lock().block_mixed_content {
            return false;
        }
        let (Some(page), Some(target)) = (parse_origin(page_url), parse_origin(target_url)) else {
            return false;
        };
        let page = canonical_origin(&page);
        let target = canonical_origin(&target);
        if !is_secure_origin(&page) {
            return false;
        }
        !is_secure_origin(&target)
    }

    pub fn entries(&self) -> Vec<HstsEntry> {
        self.lock().hsts.values().cloned().collect()
    }

    pub fn len(&self) -> usize {
        self.lock().hsts.len()
    }

    pub fn is_empty(&self) -> bool {
        self.len() == 0
    }

    pub fn clear(&self) -> usize {
        let mut state = self.lock();
        let removed = state.hsts.len();
        state.hsts.clear();
        removed
    }

    pub fn prune_expired(&self, now: u64) -> usize {
        let mut state = self.lock();
        let before = state.hsts.len();
        state.hsts.retain(|_, entry| entry.expires_at > now);
        before - state.hsts.len()
    }

    /// Register the `__jawn_trust_*` host functions for `page_url` and
    /// evaluate `TRUST_SHIM_JS`.
    pub fn install_host_functions(
        &self,
        page_url: &str,
        runtime: &mut dyn JsRuntime,
    ) -> Result<(), JsError> {
        let page = page_url.to_string();
        runtime.define_host_function(
            "__jawn_trust_is_secure_context",
            jawn_web_core::hardening::guard_host(Box::new(move |args| {
                let target = args
                    .first()
                    .and_then(JsValue::as_str)
                    .filter(|value| !value.is_empty())
                    .map(str::to_string)
                    .unwrap_or_else(|| page.clone());
                Ok(JsValue::Bool(is_secure_context(&target)))
            })),
        )?;
        let policy = self.clone();
        let page = page_url.to_string();
        runtime.define_host_function(
            "__jawn_trust_hsts_upgrade",
            jawn_web_core::hardening::guard_host(Box::new(move |args| {
                let target = args
                    .first()
                    .and_then(JsValue::as_str)
                    .ok_or_else(|| JsError::new("trust URL must be a string"))?;
                let resolved = crate::net::resolve_url(&page, target)
                    .ok_or_else(|| JsError::new(format!("invalid URL: {target}")))?;
                Ok(JsValue::String(
                    policy.upgrade_url(&resolved, now_seconds()),
                ))
            })),
        )?;
        runtime.eval(TRUST_SHIM_JS)?;
        Ok(())
    }
}

/// Parse a `Strict-Transport-Security` value into `(max_age, include_subdomains)`.
pub fn parse_hsts_header(value: &str) -> Option<(u64, bool)> {
    let mut max_age: Option<u64> = None;
    let mut include_subdomains = false;
    for part in value.split(';') {
        let part = part.trim();
        if part.is_empty() {
            continue;
        }
        if part.eq_ignore_ascii_case("includeSubDomains") {
            include_subdomains = true;
            continue;
        }
        if let Some((name, raw)) = part.split_once('=') {
            if name.trim().eq_ignore_ascii_case("max-age") {
                let digits = raw.trim().trim_matches('"');
                if let Ok(age) = digits.parse::<u64>() {
                    max_age = Some(age.min(MAX_HSTS_AGE_SECONDS));
                }
            }
        }
    }
    max_age.map(|age| (age, include_subdomains))
}

/// Whether a URL is a secure context (HTTPS, loopback HTTP, `file:` or a
/// secure WebSocket scheme).
pub fn is_secure_context(url: &str) -> bool {
    if url
        .trim_start()
        .to_ascii_lowercase()
        .starts_with("file://")
    {
        return true;
    }
    let Some(origin) = parse_origin(url) else {
        return false;
    };
    is_secure_origin(&canonical_origin(&origin))
}

fn canonical_origin(origin: &Origin) -> Origin {
    let scheme = match origin.scheme.as_str() {
        "ws" => "http",
        "wss" => "https",
        other => other,
    };
    Origin {
        scheme: scheme.to_string(),
        host: origin.host.clone(),
        port: origin.port,
    }
}

fn is_secure_origin(origin: &Origin) -> bool {
    if origin.scheme == "https" || origin.scheme == "file" {
        return true;
    }
    if origin.scheme != "http" {
        return false;
    }
    let host = origin.host.trim_matches(|ch| ch == '[' || ch == ']');
    host == "localhost"
        || host == "127.0.0.1"
        || host == "::1"
        || host.ends_with(".localhost")
}

fn now_seconds() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|elapsed| elapsed.as_secs())
        .unwrap_or(0)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::net::{HttpResponse, ScriptedTransport};
    use jawn_web_core::runtime::test_support::RecordingRuntime;
    use crate::storage::CookieJar;

    fn hsts_headers(value: &str) -> HeaderMap {
        let mut headers = HeaderMap::new();
        headers.append("strict-transport-security", value);
        headers
    }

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

    #[test]
    fn root_store_parses_pem_blocks_and_reports_errors() {
        let mut store = RootStore::new();
        assert!(store.is_empty());
        let pem = "comment\n-----BEGIN CERTIFICATE-----\nAQID\nBAU=\n-----END CERTIFICATE-----\n-----BEGIN CERTIFICATE-----\n\nRw==\n-----END CERTIFICATE-----\n";
        assert_eq!(store.add_pem(pem).unwrap(), 2);
        assert_eq!(store.len(), 2);
        assert_eq!(store.certificates()[0], vec![1, 2, 3, 4, 5]);
        assert_eq!(store.certificates()[1], vec![71]);
        assert!(store.add_pem("no blocks here").is_err());
        assert!(store
            .add_pem("-----BEGIN CERTIFICATE-----\n!!!\n-----END CERTIFICATE-----")
            .is_err());
        assert!(store
            .add_pem("-----BEGIN CERTIFICATE-----\nAQID")
            .is_err());
        assert_eq!(store.add_der(&[]), Err(RootError::EmptyCertificate));
        let mut other = RootStore::new().replace_system_roots(true);
        other.add_der(&[1, 2, 3, 4, 5]).unwrap();
        other.add_der(&[9]).unwrap();
        store.merge(&other);
        assert_eq!(store.len(), 3, "duplicate DER is merged once");
        assert!(store.replaces_system_roots());
    }

    #[test]
    fn trust_policy_carries_root_store_entries() {
        let policy = TrustPolicy::new();
        assert!(!policy.has_root_store());
        assert!(policy.add_root_der(&[1, 2, 3]).is_ok());
        let pem = "-----BEGIN CERTIFICATE-----\nAQID\n-----END CERTIFICATE-----\n";
        assert_eq!(policy.add_root_pem(pem).unwrap(), 1);
        assert!(policy.has_root_store());
        assert_eq!(policy.root_store().len(), 2);
        let replacement = RootStore::new().replace_system_roots(true);
        policy.set_root_store(replacement);
        assert!(!policy.has_root_store());
        assert!(policy.root_store().replaces_system_roots());
    }

    #[test]
    fn parses_hsts_max_age_and_include_subdomains() {
        assert_eq!(
            parse_hsts_header("max-age=31536000; includeSubDomains"),
            Some((31_536_000, true))
        );
        assert_eq!(parse_hsts_header("MAX-AGE=60; preload"), Some((60, false)));
        assert_eq!(parse_hsts_header("max-age=\"0\""), Some((0, false)));
        assert_eq!(
            parse_hsts_header("max-age=999999999999"),
            Some((MAX_HSTS_AGE_SECONDS, false))
        );
        assert_eq!(parse_hsts_header("includeSubDomains"), None);
        assert_eq!(parse_hsts_header("preload"), None);
    }

    #[test]
    fn trust_policy_upgrades_hsts_and_blocks_mixed_content() {
        let policy = TrustPolicy::new();
        assert!(!policy.observe_response(
            "http://example.com/",
            &hsts_headers("max-age=600"),
            100
        ));
        assert!(policy.observe_response(
            "https://example.com/",
            &hsts_headers("max-age=600; includeSubDomains"),
            1_000
        ));
        assert_eq!(policy.len(), 1);
        assert_eq!(policy.entries()[0].expires_at, 1_600);
        assert_eq!(
            policy.upgrade_url("http://example.com/a?b=1", 1_000),
            "https://example.com/a?b=1"
        );
        assert_eq!(
            policy.upgrade_url("http://img.example.com/x.js", 1_000),
            "https://img.example.com/x.js"
        );
        assert_eq!(
            policy.upgrade_url("http://other.example/x", 1_000),
            "http://other.example/x"
        );
        assert_eq!(
            policy.upgrade_url("http://example.com/x", 1_601),
            "http://example.com/x",
            "an expired HSTS entry no longer upgrades"
        );
        assert_eq!(policy.prune_expired(1_601), 0, "the entry was already pruned");
        assert!(policy.is_empty());

        assert!(policy.observe_response(
            "https://example.com/",
            &hsts_headers("max-age=60"),
            2_000
        ));
        assert!(policy.observe_response(
            "https://example.com/",
            &hsts_headers("max-age=0"),
            2_001
        ));
        assert_eq!(
            policy.upgrade_url("http://example.com/x", 2_001),
            "http://example.com/x"
        );

        assert!(policy.is_mixed_content(
            "https://example.com/app",
            "http://cdn.example/script.js"
        ));
        assert!(policy.is_mixed_content(
            "https://example.com/app",
            "ws://example.com/socket"
        ));
        assert!(!policy.is_mixed_content(
            "https://example.com/app",
            "https://cdn.example/script.js"
        ));
        assert!(!policy.is_mixed_content(
            "https://example.com/app",
            "wss://example.com/socket"
        ));
        assert!(!policy.is_mixed_content(
            "http://example.com/app",
            "http://cdn.example/script.js"
        ));
        assert!(policy.is_mixed_content(
            "http://localhost:3000/app",
            "http://example.com/x"
        ));
        assert!(!policy.is_mixed_content(
            "https://example.com/app",
            "http://localhost:3000/x"
        ));
        policy.set_mixed_content_blocking(false);
        assert!(!policy.is_mixed_content(
            "https://example.com/app",
            "http://cdn.example/script.js"
        ));

        assert!(is_secure_context("https://example.com/app"));
        assert!(is_secure_context("wss://example.com/socket"));
        assert!(is_secure_context("http://localhost:3000/app"));
        assert!(is_secure_context("file:///tmp/page.html"));
        assert!(!is_secure_context("http://example.com/app"));
    }

    #[test]
    fn network_upgrades_hsts_targets_and_blocks_mixed_content() {
        let transport = ScriptedTransport::new(vec![
            Ok(response(
                200,
                &[("strict-transport-security", "max-age=600; includeSubDomains")],
                "ok",
            )),
            Ok(response(200, &[], "next")),
        ]);
        let requests = transport.requests();
        let network = NetworkHelpers::with_transport(transport);
        let cookies = CookieJar::new();
        network
            .fetch(
                "https://example.com/",
                "/",
                &crate::net::RequestInit::default(),
                &cookies,
                100,
            )
            .unwrap();
        assert_eq!(network.trust().len(), 1);
        let next = network
            .fetch(
                "https://example.com/",
                "http://example.com/next",
                &crate::net::RequestInit::default(),
                &cookies,
                200,
            )
            .unwrap();
        assert_eq!(next.status, 200);
        assert_eq!(requests.lock().unwrap()[1].url, "https://example.com/next");

        let refused = network.fetch(
            "https://example.com/",
            "http://other.example/x",
            &crate::net::RequestInit::default(),
            &cookies,
            200,
        );
        assert!(matches!(
            refused,
            Err(crate::net::NetError::MixedContent { .. })
        ));
        assert_eq!(requests.lock().unwrap().len(), 2);
    }

    #[test]
    fn trust_host_functions_cross_the_runtime_seam() {
        let policy = TrustPolicy::new();
        let mut runtime = RecordingRuntime::new();
        policy
            .install_host_functions("https://example.com/app", &mut runtime)
            .unwrap();
        assert!(runtime
            .evals
            .iter()
            .any(|script| script.contains("isSecureContext")));

        assert_eq!(
            runtime
                .call_global("__jawn_trust_is_secure_context", &["".into()])
                .unwrap(),
            JsValue::Bool(true)
        );
        assert_eq!(
            runtime
                .call_global(
                    "__jawn_trust_is_secure_context",
                    &["http://other.example/".into()]
                )
                .unwrap(),
            JsValue::Bool(false)
        );
        assert!(policy.observe_response(
            "https://example.com/",
            &hsts_headers("max-age=600"),
            now_seconds()
        ));
        assert_eq!(
            runtime
                .call_global(
                    "__jawn_trust_hsts_upgrade",
                    &["http://example.com/x".into()]
                )
                .unwrap(),
            JsValue::String("https://example.com/x".into())
        );
        assert_eq!(
            runtime
                .call_global("__jawn_trust_hsts_upgrade", &["/next".into()])
                .unwrap(),
            JsValue::String("https://example.com/next".into())
        );
        assert!(runtime
            .call_global("__jawn_trust_hsts_upgrade", &[7.into()])
            .is_err());
    }

    #[test]
    fn trust_policy_holds_and_checks_certificate_pins() {
        let policy = TrustPolicy::new();
        let cert = b"server-cert-der";
        let pin = CertificatePin::certificate(cert);
        assert!(!policy.has_certificate_pins("example.com"));
        assert!(policy.verify_certificate("example.com", b"anything", None).is_ok());
        policy.add_certificate_pin("example.com", pin).unwrap();
        assert!(policy.has_certificate_pins("example.com"));
        assert!(policy.verify_certificate("example.com", cert, None).is_ok());
        assert!(matches!(
            policy.verify_certificate("example.com", b"different", None),
            Err(PinError::Mismatch { .. })
        ));
        let loaded = policy
            .load_certificate_pins(&format!("*.example.com {}\n", pin.to_text()))
            .unwrap();
        assert_eq!(loaded, 1);
        assert!(policy.has_certificate_pins("api.example.com"));
        assert_eq!(policy.certificate_pins().pin_count(), 2);
        policy.set_certificate_pins(CertificatePins::new());
        assert_eq!(policy.certificate_pins().pin_count(), 0);
    }

    // The trust policy lives on `Network`; keep the test's fetch calls terse.
    struct NetworkHelpers;
    impl NetworkHelpers {
        fn with_transport(transport: ScriptedTransport) -> crate::net::Network {
            crate::net::Network::with_transport(transport)
        }
    }
}
