//! Script discovery, loading, scheduling and containment for `jawn-web` (A4.1).
//!
//! Scripts are collected from the parsed document as explicit specs (inline or
//! `src`, classic or module, defer/async). External scripts travel through the
//! house `Network` under `ScriptPolicy`; load and evaluation failures are
//! captured per script in a `ScriptReport` instead of aborting the page. After
//! all scripts run, guarded `DOMContentLoaded`/`load` events are dispatched
//! when a document shim is installed.

use crate::html::{Document, Element, Node};
use crate::modules;
use crate::net::{resolve_url, Credentials, RequestInit, RequestMode};
use crate::policy::ScriptPolicy;
use crate::runtime::JsRuntime;
use crate::watchdog::{ScriptWatchdog, WatchdogBudget, WatchdogStop};
use crate::Page;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum ScriptKind {
    Classic,
    Module,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct ScriptSpec {
    pub src: Option<String>,
    pub code: String,
    pub kind: ScriptKind,
    pub defer: bool,
    pub async_: bool,
    /// The element's `nonce` attribute for a CSP nonce source, when present.
    pub nonce: Option<String>,
    /// The element's `integrity` attribute for subresource integrity, when present.
    pub integrity: Option<String>,
}

impl ScriptSpec {
    pub fn is_external(&self) -> bool {
        self.src.is_some()
    }

    pub fn is_module(&self) -> bool {
        self.kind == ScriptKind::Module
    }

    pub fn source_label(&self) -> String {
        self.src.clone().unwrap_or_else(|| "<inline>".to_string())
    }
}

/// Classify a `<script>`'s `type` attribute. `None` means a non-executable
/// data block. Empty and classic JavaScript MIME types are classic scripts;
/// `module` is an ES module.
pub fn classify_script_type(element: &Element) -> Option<ScriptKind> {
    let Some(kind) = element.attr("type") else {
        return Some(ScriptKind::Classic);
    };
    let mime = kind
        .split(';')
        .next()
        .unwrap_or("")
        .trim()
        .to_ascii_lowercase();
    match mime.as_str() {
        "" | "text/javascript" | "application/javascript" | "text/ecmascript"
        | "application/ecmascript" => Some(ScriptKind::Classic),
        "module" => Some(ScriptKind::Module),
        _ => None,
    }
}

/// Collect executable script specs in document order.
pub fn collect_script_specs(document: &Document) -> Vec<ScriptSpec> {
    let mut out = Vec::new();
    collect_specs(&document.children, &mut out);
    out
}

fn collect_specs(nodes: &[Node], out: &mut Vec<ScriptSpec>) {
    for node in nodes {
        let Node::Element(element) = node else {
            continue;
        };
        if element.tag == "script" {
            let Some(kind) = classify_script_type(element) else {
                continue;
            };
            let src = element
                .attr("src")
                .map(|value| value.trim().to_string())
                .filter(|value| !value.is_empty());
            let code = if src.is_some() {
                String::new()
            } else {
                element.text_content()
            };
            if src.is_none() && code.trim().is_empty() {
                continue;
            }
            let async_ = element.attr("async").is_some();
            let defer = !async_ && (element.attr("defer").is_some() || kind == ScriptKind::Module);
            let nonce = element
                .attr("nonce")
                .map(|value| value.trim().to_string())
                .filter(|value| !value.is_empty());
            let integrity = element
                .attr("integrity")
                .map(|value| value.trim().to_string())
                .filter(|value| !value.is_empty());
            out.push(ScriptSpec {
                src,
                code,
                kind,
                defer,
                async_,
                nonce,
                integrity,
            });
        } else {
            collect_specs(&element.children, out);
        }
    }
}

/// Classic inline script text in document order (the legacy `Page::scripts`
/// shape).
pub fn collect_inline_scripts(document: &Document) -> Vec<String> {
    collect_script_specs(document)
        .into_iter()
        .filter(|spec| {
            !spec.is_external()
                && spec.kind == ScriptKind::Classic
                && !spec.code.trim().is_empty()
        })
        .map(|spec| spec.code)
        .collect()
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct ScriptFailure {
    pub source: String,
    pub phase: &'static str,
    pub message: String,
    /// 1-based source line parsed from the backend error, when it named one.
    pub line: Option<usize>,
    /// 1-based column parsed from the backend error, when it named one.
    pub column: Option<usize>,
}

impl ScriptFailure {
    /// The source location as `source:line` or `source:line:column`.
    pub fn location(&self) -> String {
        match (self.line, self.column) {
            (Some(line), Some(column)) => format!("{}:{line}:{column}", self.source),
            (Some(line), None) => format!("{}:{line}", self.source),
            _ => self.source.clone(),
        }
    }

    /// Short single-line form for the host diagnostics.
    pub fn summary(&self) -> String {
        format!("{} [{}] {}", self.location(), self.phase, self.message)
    }
}

/// Extract a 1-based line and column from a backend error message. Handles
/// `line 3:`, `line 3, column 5`, `Line 3 Column 5` and `source.js:3:5:`.
pub fn parse_error_location(message: &str) -> (Option<usize>, Option<usize>) {
    let lower = message.to_ascii_lowercase();
    let digits_after = |tail: &str| -> Option<usize> {
        let trimmed = tail.trim_start();
        let end = trimmed
            .chars()
            .take_while(|ch| ch.is_ascii_digit())
            .map(char::len_utf8)
            .sum::<usize>();
        if end == 0 {
            return None;
        }
        trimmed[..end].parse::<usize>().ok()
    };
    let mut line = None;
    let mut column = None;
    if let Some(at) = lower.find("line") {
        let tail = &message[at + 4..];
        if tail.starts_with(' ') || tail.starts_with(':') {
            let trimmed = tail.trim_start_matches(':').trim_start();
            line = digits_after(trimmed);
            if let Some(line_digits) = line {
                let after_line = trimmed[line_digits.to_string().len()..].trim_start();
                if let Some(rest) = after_line.strip_prefix(':') {
                    column = digits_after(rest);
                }
            }
            for marker in ["column", "col"] {
                if column.is_some() {
                    break;
                }
                let rest = tail;
                if let Some(cat) = rest.to_ascii_lowercase().find(marker) {
                    column = digits_after(
                        rest[cat + marker.len()..].trim_start_matches([' ', ':']),
                    );
                    break;
                }
            }
        }
    }
    if line.is_none() {
        // `path:LINE:COL` (from a JS engine's stack-style message): scan for a
        // `:<digits>:<digits>` run; a bare `:port/` is not followed by another
        // number so it stays unmatched.
        let bytes = message.as_bytes();
        let mut index = 0usize;
        while index < bytes.len() {
            if bytes[index] == b':' && index + 1 < bytes.len() && bytes[index + 1].is_ascii_digit()
            {
                let mut end = index + 1;
                while end < bytes.len() && bytes[end].is_ascii_digit() {
                    end += 1;
                }
                if end < bytes.len() && bytes[end] == b':' {
                    let mut col_end = end + 1;
                    while col_end < bytes.len() && bytes[col_end].is_ascii_digit() {
                        col_end += 1;
                    }
                    if col_end > end + 1 {
                        line = message[index + 1..end].parse::<usize>().ok();
                        column = message[end + 1..col_end].parse::<usize>().ok();
                        if line.is_some() {
                            break;
                        }
                    }
                }
            }
            index += 1;
        }
    }
    (line, column)
}

#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct ScriptReport {
    pub executed: usize,
    pub skipped: usize,
    pub failures: Vec<ScriptFailure>,
}

impl ScriptReport {
    pub fn ok(&self) -> bool {
        self.failures.is_empty()
    }

    /// Number of scripts stopped by the watchdog (turn-budget skips are not
    /// counted as killed scripts).
    pub fn killed(&self) -> usize {
        self.failures
            .iter()
            .filter(|failure| {
                failure.phase == WatchdogStop::ScriptTime.phase()
                    && (failure.message.contains("script stopped")
                        || failure.message.contains("interrupted"))
            })
            .count()
    }

    /// Number of scripts stopped by contained panics (A4.5).
    pub fn crashes(&self) -> usize {
        self.failures
            .iter()
            .filter(|failure| failure.phase == "crash")
            .count()
    }

    /// Merge another script run's counts and failures (for example scripts
    /// loaded dynamically during the turn).
    pub fn absorb(&mut self, other: ScriptReport) {
        self.executed += other.executed;
        self.skipped += other.skipped;
        self.failures.extend(other.failures);
    }

    pub(crate) fn fail(&mut self, source: impl Into<String>, phase: &'static str, message: impl Into<String>) {
        self.failures.push(ScriptFailure {
            source: source.into(),
            phase,
            message: message.into(),
            line: None,
            column: None,
        });
    }

    /// Record a failure whose backend error named a source location.
    pub(crate) fn fail_with_location(
        &mut self,
        source: impl Into<String>,
        phase: &'static str,
        message: impl Into<String>,
    ) {
        let message = message.into();
        let (line, column) = parse_error_location(&message);
        self.failures.push(ScriptFailure {
            source: source.into(),
            phase,
            message,
            line,
            column,
        });
    }
}

pub(crate) struct LoadedScript {
    pub(crate) source: String,
    pub(crate) code: String,
    pub(crate) defer: bool,
    pub(crate) async_: bool,
    pub(crate) module: bool,
    pub(crate) base_url: String,
    pub(crate) module_id: String,
}

/// One parsed subresource-integrity digest token.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct IntegrityMetadata {
    pub algorithm: String,
    pub digest: Vec<u8>,
}

/// Parse an `integrity` attribute into the supported sha256/sha384/sha512
/// digests it names. Malformed and unsupported tokens are skipped; an empty
/// result means the attribute names no digest the engine can check.
pub fn parse_integrity_metadata(value: &str) -> Vec<IntegrityMetadata> {
    let mut out = Vec::new();
    for token in value.split_whitespace() {
        let token = token.split('?').next().unwrap_or(token);
        let Some((algorithm, encoded)) = token.split_once('-') else {
            continue;
        };
        let algorithm = algorithm.to_ascii_lowercase();
        let expected_len = match algorithm.as_str() {
            "sha256" => 32,
            "sha384" => 48,
            "sha512" => 64,
            _ => continue,
        };
        let Some(digest) = crate::pins::decode_base64(encoded) else {
            continue;
        };
        if digest.len() != expected_len {
            continue;
        }
        out.push(IntegrityMetadata { algorithm, digest });
    }
    out
}

/// Verify fetched bytes against a `integrity` attribute (Subresource
/// Integrity). An empty attribute passes; a present attribute must name at
/// least one supported digest and match at least one of them.
pub fn verify_subresource_integrity(value: &str, bytes: &[u8]) -> Result<(), String> {
    if value.trim().is_empty() {
        return Ok(());
    }
    let metadata = parse_integrity_metadata(value);
    if metadata.is_empty() {
        return Err(
            "integrity metadata has no supported sha256/sha384/sha512 digest".to_string(),
        );
    }
    let matched = metadata.iter().any(|entry| {
        let computed: Vec<u8> = match entry.algorithm.as_str() {
            "sha256" => crate::pins::sha256(bytes).to_vec(),
            "sha384" => sha384(bytes),
            "sha512" => sha512(bytes),
            _ => return false,
        };
        computed.len() == entry.digest.len()
            && computed
                .iter()
                .zip(&entry.digest)
                .fold(0u8, |acc, (a, b)| acc | (a ^ b))
                == 0
    });
    if matched {
        Ok(())
    } else {
        Err("script content does not match its integrity attribute".to_string())
    }
}

fn sha384(data: &[u8]) -> Vec<u8> {
    sha512_family(
        data,
        [
            0xcbbb9d5dc1059ed8,
            0x629a292a367cd507,
            0x9159015a3070dd17,
            0x152fecd8f70e5939,
            0x67332667ffc00b31,
            0x8eb44a8768581511,
            0xdb0c2e0d64f98fa7,
            0x47b5481dbefa4fa4,
        ],
        48,
    )
}

fn sha512(data: &[u8]) -> Vec<u8> {
    sha512_family(
        data,
        [
            0x6a09e667f3bcc908,
            0xbb67ae8584caa73b,
            0x3c6ef372fe94f82b,
            0xa54ff53a5f1d36f1,
            0x510e527fade682d1,
            0x9b05688c2b3e6c1f,
            0x1f83d9abfb41bd6b,
            0x5be0cd19137e2179,
        ],
        64,
    )
}

fn sha512_family(data: &[u8], iv: [u64; 8], out_len: usize) -> Vec<u8> {
    const K: [u64; 80] = [
        0x428a2f98d728ae22, 0x7137449123ef65cd, 0xb5c0fbcfec4d3b2f,
        0xe9b5dba58189dbbc, 0x3956c25bf348b538, 0x59f111f1b605d019,
        0x923f82a4af194f9b, 0xab1c5ed5da6d8118, 0xd807aa98a3030242,
        0x12835b0145706fbe, 0x243185be4ee4b28c, 0x550c7dc3d5ffb4e2,
        0x72be5d74f27b896f, 0x80deb1fe3b1696b1, 0x9bdc06a725c71235,
        0xc19bf174cf692694, 0xe49b69c19ef14ad2, 0xefbe4786384f25e3,
        0x0fc19dc68b8cd5b5, 0x240ca1cc77ac9c65, 0x2de92c6f592b0275,
        0x4a7484aa6ea6e483, 0x5cb0a9dcbd41fbd4, 0x76f988da831153b5,
        0x983e5152ee66dfab, 0xa831c66d2db43210, 0xb00327c898fb213f,
        0xbf597fc7beef0ee4, 0xc6e00bf33da88fc2, 0xd5a79147930aa725,
        0x06ca6351e003826f, 0x142929670a0e6e70, 0x27b70a8546d22ffc,
        0x2e1b21385c26c926, 0x4d2c6dfc5ac42aed, 0x53380d139d95b3df,
        0x650a73548baf63de, 0x766a0abb3c77b2a8, 0x81c2c92e47edaee6,
        0x92722c851482353b, 0xa2bfe8a14cf10364, 0xa81a664bbc423001,
        0xc24b8b70d0f89791, 0xc76c51a30654be30, 0xd192e819d6ef5218,
        0xd69906245565a910, 0xf40e35855771202a, 0x106aa07032bbd1b8,
        0x19a4c116b8d2d0c8, 0x1e376c085141ab53, 0x2748774cdf8eeb99,
        0x34b0bcb5e19b48a8, 0x391c0cb3c5c95a63, 0x4ed8aa4ae3418acb,
        0x5b9cca4f7763e373, 0x682e6ff3d6b2b8a3, 0x748f82ee5defb2fc,
        0x78a5636f43172f60, 0x84c87814a1f0ab72, 0x8cc702081a6439ec,
        0x90befffa23631e28, 0xa4506cebde82bde9, 0xbef9a3f7b2c67915,
        0xc67178f2e372532b, 0xca273eceea26619c, 0xd186b8c721c0c207,
        0xeada7dd6cde0eb1e, 0xf57d4f7fee6ed178, 0x06f067aa72176fba,
        0x0a637dc5a2c898a6, 0x113f9804bef90dae, 0x1b710b35131c471b,
        0x28db77f523047d84, 0x32caab7b40c72493, 0x3c9ebe0a15c9bebc,
        0x431d67c49c100d4c, 0x4cc5d4becb3e42b6, 0x597f299cfc657e2a,
        0x5fcb6fab3ad6faec, 0x6c44198c4a475817,
    ];
    let mut state = iv;
    let bit_len = (data.len() as u128) * 8;
    let mut message = data.to_vec();
    message.push(0x80);
    while message.len() % 128 != 112 {
        message.push(0);
    }
    message.extend_from_slice(&bit_len.to_be_bytes());
    for chunk in message.chunks_exact(128) {
        let mut w = [0u64; 80];
        for (index, word) in w.iter_mut().take(16).enumerate() {
            let mut bytes = [0u8; 8];
            bytes.copy_from_slice(&chunk[index * 8..index * 8 + 8]);
            *word = u64::from_be_bytes(bytes);
        }
        for i in 16..80 {
            let s0 = w[i - 15].rotate_right(1)
                ^ w[i - 15].rotate_right(8)
                ^ (w[i - 15] >> 7);
            let s1 = w[i - 2].rotate_right(19)
                ^ w[i - 2].rotate_right(61)
                ^ (w[i - 2] >> 6);
            w[i] = w[i - 16]
                .wrapping_add(s0)
                .wrapping_add(w[i - 7])
                .wrapping_add(s1);
        }
        let [mut a, mut b, mut c, mut d, mut e, mut f, mut g, mut h] = state;
        for i in 0..80 {
            let s1 = e.rotate_right(14) ^ e.rotate_right(18) ^ e.rotate_right(41);
            let ch = (e & f) ^ (!e & g);
            let t1 = h
                .wrapping_add(s1)
                .wrapping_add(ch)
                .wrapping_add(K[i])
                .wrapping_add(w[i]);
            let s0 = a.rotate_right(28) ^ a.rotate_right(34) ^ a.rotate_right(39);
            let maj = (a & b) ^ (a & c) ^ (b & c);
            let t2 = s0.wrapping_add(maj);
            h = g;
            g = f;
            f = e;
            e = d.wrapping_add(t1);
            d = c;
            c = b;
            b = a;
            a = t1.wrapping_add(t2);
        }
        state[0] = state[0].wrapping_add(a);
        state[1] = state[1].wrapping_add(b);
        state[2] = state[2].wrapping_add(c);
        state[3] = state[3].wrapping_add(d);
        state[4] = state[4].wrapping_add(e);
        state[5] = state[5].wrapping_add(f);
        state[6] = state[6].wrapping_add(g);
        state[7] = state[7].wrapping_add(h);
    }
    let mut out = Vec::with_capacity(64);
    for word in state {
        out.extend_from_slice(&word.to_be_bytes());
    }
    out.truncate(out_len);
    out
}

fn max_scripts_failure(report: &mut ScriptReport, limit: usize, skipped: usize) {
    report.skipped += skipped;
    report.fail(
        "<page>",
        "policy",
        format!("script limit reached: at most {limit} scripts; {skipped} skipped"),
    );
}

/// Load and run a page's scripts against the house policy. Every refused,
/// failed-to-load or failing script is recorded in the report; the function
/// always returns control to the host. Lifecycle events are dispatched after
/// the scripts, guarded so a page without the DOM shim is unaffected.
/// The tree's vendored jQuery oracle (`public/js/jquery.js`). A first-party page
/// with the native jQuery core installed keeps the native `$`/`jQuery` instead
/// of letting this script replace it with the interpreted Sizzle event path
/// (job 00001165: the real Manager's ~1893 delegated click handlers took
/// ~1.75 s per click in vendored jQuery under jawnjs; the native batched
/// delegate matcher handles the same handlers in ~100 ms).
pub(crate) fn is_vendored_jquery(url: &str, src: &str) -> bool {
    let Some(resolved) = resolve_url(url, src) else {
        return false;
    };
    let path = resolved.split(['?', '#']).next().unwrap_or(&resolved);
    path.ends_with("/js/jquery.js")
}

pub fn run_document_scripts(
    page: &Page,
    url: &str,
    runtime: &mut dyn JsRuntime,
    policy: &ScriptPolicy,
    now: u64,
) -> ScriptReport {
    let specs = collect_script_specs(&page.document());
    let keep_native_jquery = page.native_jquery && page.jquery_enabled(url);
    let mut report = ScriptReport::default();
    if specs.len() > policy.max_scripts {
        max_scripts_failure(&mut report, policy.max_scripts, specs.len() - policy.max_scripts);
    }
    let active: Vec<ScriptSpec> = specs.into_iter().take(policy.max_scripts).collect();
    let total = active.len();
    let mut watchdog = ScriptWatchdog::with_limits(policy.watchdog_limits());
    if policy.max_heap_objects > 0 && runtime.set_heap_objects(policy.max_heap_objects).is_err() {
        // A backend without a configurable heap keeps its own cap; the
        // policy is a ceiling the host asks for, not a reason to skip the page.
    }
    let mut deferred: Vec<LoadedScript> = Vec::new();
    let mut async_scripts: Vec<LoadedScript> = Vec::new();

    for (index, spec) in active.into_iter().enumerate() {
        if watchdog.turn_exhausted() {
            report.skipped += total - index;
            report.fail(
                "<page>",
                WatchdogStop::TurnBudget.phase(),
                WatchdogStop::TurnBudget.message(),
            );
            break;
        }
        if keep_native_jquery {
            if let Some(src) = spec.src.as_deref() {
                if is_vendored_jquery(url, src) {
                    report.skipped += 1;
                    continue;
                }
            }
        }
        let loaded = match load_script(page, url, &spec, policy, now, index) {
            Ok(Some(loaded)) => loaded,
            Ok(None) => {
                report.skipped += 1;
                continue;
            }
            Err((source, phase, message)) => {
                report.skipped += 1;
                report.fail(source, phase, message);
                continue;
            }
        };
        if loaded.defer {
            deferred.push(loaded);
        } else if loaded.async_ {
            async_scripts.push(loaded);
        } else {
            evaluate_script(
                page,
                url,
                runtime,
                &loaded,
                policy,
                now,
                &mut report,
                &mut watchdog,
            );
        }
    }
    let mut turn_skipped = 0usize;
    for loaded in deferred.into_iter().chain(async_scripts.into_iter()) {
        if watchdog.turn_exhausted() {
            report.skipped += 1;
            turn_skipped += 1;
            continue;
        }
        evaluate_script(
            page,
            url,
            runtime,
            &loaded,
            policy,
            now,
            &mut report,
            &mut watchdog,
        );
    }
    if turn_skipped > 0 {
        report.fail(
            "<page>",
            WatchdogStop::TurnBudget.phase(),
            format!(
                "{} ({} deferred/async script(s) skipped)",
                WatchdogStop::TurnBudget.message(),
                turn_skipped
            ),
        );
    }
    // Best-effort lifecycle events; a missing document shim is not a failure.
    let _ = runtime.eval(LIFECYCLE_JS);
    let _ = runtime.drain_jobs();
    let _ = runtime.collect_garbage();
    report
}

fn load_script(
    page: &Page,
    url: &str,
    spec: &ScriptSpec,
    policy: &ScriptPolicy,
    now: u64,
    index: usize,
) -> Result<Option<LoadedScript>, (String, &'static str, String)> {
    if spec.is_module() && !policy.allow_modules {
        return Err((
            spec.src.clone().unwrap_or_else(|| "<inline>".to_string()),
            "policy",
            "module scripts are refused".to_string(),
        ));
    }
    if let Some(src) = &spec.src {
        if !policy.allow_external {
            return Err((src.clone(), "policy", "external scripts are refused".to_string()));
        }
        let resolved = resolve_url(url, src)
            .ok_or_else(|| (src.clone(), "policy", "invalid script URL".to_string()))?;
        if spec.is_module() {
            if !policy.allows_module(url, &resolved) {
                return Err((
                    resolved.clone(),
                    "policy",
                    format!("module origin is not allowed for {url}"),
                ));
            }
        } else if !policy.allows_origin(url, &resolved) {
            return Err((
                resolved.clone(),
                "policy",
                format!("script origin is not allowed for {url}"),
            ));
        }
        if !page.csp.allows("script-src", url, &resolved) {
            page.record_csp_enforcing_violation("script-src", &resolved, url);
            return Err((
                resolved,
                "policy",
                "script source is refused by Content Security Policy".to_string(),
            ));
        }
        if page
            .csp
            .report_only_would_block("script-src", url, &resolved)
        {
            page.csp_reports.record(crate::csp::CspViolation {
                directive: "script-src".to_string(),
                blocked_uri: resolved.clone(),
                document_uri: url.to_string(),
            });
        }
        let mut init = RequestInit::default();
        init.credentials = Credentials::SameOrigin;
        init.mode = RequestMode::NoCors;
        let response = page
            .network
            .fetch(url, &resolved, &init, &page.cookies, now)
            .map_err(|error| (resolved.clone(), "fetch", error.to_string()))?;
        if !(200..300).contains(&response.status) {
            return Err((
                resolved,
                "fetch",
                format!("script request failed with HTTP {}", response.status),
            ));
        }
        if response.body.len() > policy.max_script_bytes {
            return Err((
                resolved,
                "policy",
                format!(
                    "script is {} bytes, over the {} byte limit",
                    response.body.len(),
                    policy.max_script_bytes
                ),
            ));
        }
        if let Some(integrity) = &spec.integrity {
            if let Err(message) = verify_subresource_integrity(integrity, &response.body) {
                return Err((resolved, "integrity", message));
            }
        }
        let code = String::from_utf8_lossy(&response.body).into_owned();
        let module_id = resolved.clone();
        Ok(Some(LoadedScript {
            source: resolved.clone(),
            code,
            defer: spec.defer,
            async_: spec.async_,
            module: spec.is_module(),
            base_url: resolved,
            module_id,
        }))
    } else {
        if !policy.allow_inline {
            return Ok(None);
        }
        if !page
            .csp
            .allows_inline_script_with(spec.nonce.as_deref(), &spec.code)
        {
            page.record_csp_enforcing_violation("script-src", "<inline>", url);
            return Err((
                "<inline>".to_string(),
                "policy",
                "inline script is refused by Content Security Policy".to_string(),
            ));
        }
        if page
            .csp
            .report_only_inline_script_would_block(spec.nonce.as_deref(), &spec.code)
        {
            page.csp_reports.record(crate::csp::CspViolation {
                directive: "script-src".to_string(),
                blocked_uri: "<inline>".to_string(),
                document_uri: url.to_string(),
            });
        }
        if spec.code.len() > policy.max_script_bytes {
            return Err((
                "<inline>".to_string(),
                "policy",
                format!(
                    "inline script is {} bytes, over the {} byte limit",
                    spec.code.len(),
                    policy.max_script_bytes
                ),
            ));
        }
        Ok(Some(LoadedScript {
            source: "<inline>".to_string(),
            code: spec.code.clone(),
            defer: false,
            async_: false,
            module: spec.is_module(),
            base_url: url.to_string(),
            module_id: format!("{url}#inline-module-{index}"),
        }))
    }
}

pub(crate) fn evaluate_script(
    page: &Page,
    page_url: &str,
    runtime: &mut dyn JsRuntime,
    loaded: &LoadedScript,
    policy: &ScriptPolicy,
    now: u64,
    report: &mut ScriptReport,
    watchdog: &mut ScriptWatchdog,
) {
    let budget = watchdog.budget_for_script();
    if let Err(error) = runtime.set_watchdog(budget) {
        report.fail(loaded.source.clone(), WatchdogStop::ScriptTime.phase(), error.message);
        return;
    }
    watchdog.begin_script();
    if loaded.module {
        let outcome = crate::containment::contain("script", || {
            let module_report = modules::run_entry_module(
                page,
                page_url,
                &loaded.module_id,
                &loaded.base_url,
                &loaded.code,
                policy,
                now,
                runtime,
            );
            let _ = runtime.drain_jobs();
            module_report
        });
        watchdog.end_script();
        let _ = runtime.set_watchdog(WatchdogBudget::UNLIMITED);
        let module_report = match outcome {
            Ok(report) => report,
            Err(message) => {
                page.crashes.record("script", message.clone());
                report.fail(
                    loaded.source.clone(),
                    "crash",
                    format!("module script crashed: {message}"),
                );
                return;
            }
        };
        let mut killed = false;
        for failure in module_report.failures {
            if let Some(stop) = watchdog.classify_message(&failure.message) {
                killed = true;
                report.fail(
                    failure.source,
                    stop.phase(),
                    format!("{}: {}", stop.message(), failure.message),
                );
            } else {
                report.fail_with_location(failure.source, "module", failure.message);
            }
        }
        let exceeded = watchdog.script_exceeded();
        if killed || exceeded {
            if !killed {
                report.fail(
                    loaded.source.clone(),
                    WatchdogStop::ScriptTime.phase(),
                    WatchdogStop::ScriptTime.message(),
                );
            }
        } else {
            report.executed += module_report.evaluated;
        }
        return;
    }
    let result = crate::containment::contain("script", || {
        runtime
            .eval(&loaded.code)
            .and_then(|_| runtime.drain_jobs())
    });
    watchdog.end_script();
    let _ = runtime.set_watchdog(WatchdogBudget::UNLIMITED);
    match result {
        Err(panic_message) => {
            page.crashes.record("script", panic_message.clone());
            report.fail(
                loaded.source.clone(),
                "crash",
                format!("script crashed: {panic_message}"),
            );
        }
        Ok(Ok(())) => {
            if watchdog.script_exceeded() {
                report.fail(
                    loaded.source.clone(),
                    WatchdogStop::ScriptTime.phase(),
                    WatchdogStop::ScriptTime.message(),
                );
            } else {
                report.executed += 1;
            }
        }
        Ok(Err(error)) => match watchdog.classify_error(&error) {
            Some(stop) => report.fail(
                loaded.source.clone(),
                stop.phase(),
                format!("{}: {}", stop.message(), error.message),
            ),
            None => report.fail_with_location(loaded.source.clone(), "eval", error.message),
        },
    }
}

/// Guarded document lifecycle dispatch run after page scripts.
pub const LIFECYCLE_JS: &str = r#"
(function () {
  if (typeof document === 'undefined') return;
  try {
    if (typeof __jawn_set_ready_state === 'function') { __jawn_set_ready_state('interactive'); }
    if (typeof Event === 'function') {
      document.dispatchEvent(new Event('DOMContentLoaded', { bubbles: true }));
      if (typeof __jawn_set_ready_state === 'function') { __jawn_set_ready_state('complete'); }
      document.dispatchEvent(new Event('load', { bubbles: false }));
    }
  } catch (error) {}
})();
"#;

#[cfg(test)]
mod tests {
    use super::*;
    use crate::net::{HeaderMap, HttpResponse, Network, ScriptedTransport};
    use crate::runtime::test_support::RecordingRuntime;

    fn response(status: u16, body: &[u8]) -> HttpResponse {
        HttpResponse {
            status,
            status_text: String::new(),
            headers: HeaderMap::new(),
            body: body.to_vec(),
            url: String::new(),
            from_cache: false,
        }
    }

    fn page_with_network(html_text: &str, transport: ScriptedTransport) -> Page {
        let mut page = Page::parse(html_text);
        page.network = Network::with_transport(transport);
        page
    }

    #[test]
    fn classifies_script_types_and_collects_specs_in_order() {
        let page = Page::parse(
            "<script>first()</script>\
             <script type=\"module\" src=\"/app.js\"></script>\
             <script type=\"application/json\">{}</script>\
             <script defer src=\"https://cdn.example.test/lib.js\"></script>\
             <script async src=\"/later.js\"></script>",
        );
        let specs = collect_script_specs(&page.document());
        assert_eq!(specs.len(), 4);
        assert_eq!(specs[0].source_label(), "<inline>");
        assert_eq!(specs[0].kind, ScriptKind::Classic);
        assert_eq!(specs[1].kind, ScriptKind::Module);
        assert!(specs[1].defer);
        assert_eq!(specs[2].src.as_deref(), Some("https://cdn.example.test/lib.js"));
        assert!(specs[2].defer);
        assert!(specs[3].async_);
        assert!(!specs[3].defer);
        assert_eq!(
            collect_inline_scripts(&page.document()),
            vec!["first()".to_string()]
        );
    }

    #[test]
    fn external_scripts_fetch_under_policy_and_run_before_deferred_scripts() {
        let transport = ScriptedTransport::new(vec![
            Ok(response(200, b"external()")),
            Ok(response(200, b"deferred()")),
        ]);
        let page = page_with_network(
            "<script src=\"/one.js\"></script>\
             <script defer src=\"/two.js\"></script>\
             <script>inline()</script>",
            transport,
        );
        let mut runtime = RecordingRuntime::new();
        let policy = ScriptPolicy::house().allow_origin("https://example.test");
        // Use a real origin page URL the scripted transport accepts.
        let report = run_document_scripts(
            &page,
            "https://example.test/index.html",
            &mut runtime,
            &policy,
            0,
        );
        assert_eq!(report.executed, 3, "{report:?}");
        assert!(report.failures.is_empty(), "{report:?}");
        assert_eq!(runtime.evals[0], "external()");
        assert_eq!(runtime.evals[1], "inline()");
        assert_eq!(runtime.evals[2], "deferred()");
    }

    #[test]
    fn script_failures_are_contained_and_reported_per_script() {
        let page = Page::parse(
            "<script>a()</script><script>b()</script>",
        );
        let mut runtime = RecordingRuntime::new();
        runtime
            .define_host_function("a", Box::new(|_| Err(crate::JsError::new("boom"))))
            .unwrap();
        let report = run_document_scripts(
            &page,
            "https://example.test/",
            &mut runtime,
            &ScriptPolicy::house(),
            0,
        );
        assert_eq!(report.executed, 1);
        assert!(report.failures.iter().any(|failure| failure.message.contains("boom")));
        assert_eq!(
            runtime.evals.iter().filter(|script| script.as_str() == "b()").count(),
            1,
            "the second inline script still ran"
        );
    }

    #[test]
    fn policy_refuses_origin_size_count_and_inline_scripts() {
        let page = Page::parse(
            "<script src=\"https://evil.example/a.js\"></script>\
             <script src=\"https://cdn.example.test/big.js\"></script>\
             <script>first()</script><script>second()</script>",
        );
        let big = vec![b'x'; 64];
        let transport = ScriptedTransport::new(vec![Ok(response(200, &big))]);
        let page = {
            let mut page = page;
            page.network = Network::with_transport(transport);
            page
        };
        let policy = ScriptPolicy::house()
            .allow_origin("https://cdn.example.test");
        let mut small = policy.clone();
        small.max_script_bytes = 16;
        small.max_scripts = 3;
        let mut runtime = RecordingRuntime::new();
        let report = run_document_scripts(
            &page,
            "https://example.test/",
            &mut runtime,
            &small,
            0,
        );
        assert!(report
            .failures
            .iter()
            .any(|failure| failure.message.contains("not allowed")));
        assert!(report
            .failures
            .iter()
            .any(|failure| failure.message.contains("byte limit")));
        assert!(report.failures.iter().any(|failure| failure.message.contains("script limit")));
        assert_eq!(report.skipped, 3);

        let mut blocked = ScriptPolicy::house();
        blocked.allow_inline = false;
        let mut runtime = RecordingRuntime::new();
        let page = Page::parse("<script>only()</script>");
        let report = run_document_scripts(&page, "https://example.test/", &mut runtime, &blocked, 0);
        assert_eq!(report.executed, 0);
        assert_eq!(report.skipped, 1);
    }

    #[test]
    fn watchdog_reports_a_budget_error_and_continues_with_the_next_script() {
        let page = Page::parse("<script>stuck()</script><script>after()</script>");
        let mut runtime = RecordingRuntime::new();
        runtime
            .define_host_function(
                "stuck",
                Box::new(|_| Err(crate::JsError::new("script time budget exceeded; script stopped"))),
            )
            .unwrap();
        let mut policy = ScriptPolicy::house();
        policy.max_script_time_ms = 50;
        policy.max_script_steps = 1_000;
        let report = run_document_scripts(
            &page,
            "https://example.test/",
            &mut runtime,
            &policy,
            0,
        );
        assert_eq!(report.executed, 1, "{report:?}");
        assert_eq!(report.killed(), 1, "{report:?}");
        assert!(report
            .failures
            .iter()
            .any(|failure| failure.phase == "watchdog"
                && failure.message.contains("time budget")));
        assert!(runtime.evals.iter().any(|script| script == "after()"));
        assert!(
            runtime
                .watchdogs
                .iter()
                .any(|budget| budget.max_time_ms == Some(50)
                    && budget.max_steps == Some(1_000)),
            "the per-script budget reached the runtime: {:?}",
            runtime.watchdogs
        );
        assert!(
            runtime
                .watchdogs
                .iter()
                .any(WatchdogBudget::is_unlimited),
            "the budget was cleared after the script: {:?}",
            runtime.watchdogs
        );
    }

    #[test]
    fn turn_budget_skips_remaining_scripts_after_a_slow_script() {
        use std::time::Duration;
        let page = Page::parse("<script>slow()</script><script>later()</script>");
        let mut runtime = RecordingRuntime::new();
        runtime
            .define_host_function(
                "slow",
                Box::new(|_| {
                    std::thread::sleep(Duration::from_millis(10));
                    Ok(crate::JsValue::Undefined)
                }),
            )
            .unwrap();
        let mut policy = ScriptPolicy::house();
        policy.max_script_time_ms = 5_000;
        policy.max_turn_time_ms = 2;
        let report = run_document_scripts(
            &page,
            "https://example.test/",
            &mut runtime,
            &policy,
            0,
        );
        assert_eq!(report.executed, 1, "{report:?}");
        assert_eq!(report.skipped, 1, "{report:?}");
        assert!(report
            .failures
            .iter()
            .any(|failure| failure.phase == "watchdog"
                && failure.message.contains("turn time budget")));
        assert!(!runtime.evals.iter().any(|script| script == "later()"));
        assert_eq!(report.killed(), 0);
    }

    #[test]
    fn csp_nonce_and_sha256_hash_allow_their_inline_scripts_only() {
        let hash_code = "allowed_hash()";
        let digest = crate::pins::base64_encode(&crate::pins::sha256(hash_code.as_bytes()));
        let html_text = format!(
            "<meta http-equiv=\"Content-Security-Policy\" content=\"script-src 'nonce-good' 'sha256-{digest}'\">\
             <script nonce=\"good\">allowed_nonce()</script>\
             <script>{hash_code}</script>\
             <script>blocked()</script>"
        );
        let page = Page::parse(&html_text);
        let specs = collect_script_specs(&page.document());
        assert_eq!(specs.len(), 3);
        assert_eq!(specs[0].nonce.as_deref(), Some("good"));
        let mut runtime = RecordingRuntime::new();
        let report = run_document_scripts(
            &page,
            "https://example.test/",
            &mut runtime,
            &ScriptPolicy::house(),
            0,
        );
        assert_eq!(report.executed, 2, "{report:?}");
        assert_eq!(report.skipped, 1, "{report:?}");
        assert!(runtime.evals.iter().any(|script| script == "allowed_nonce()"));
        assert!(runtime.evals.iter().any(|script| script == hash_code));
        assert!(!runtime.evals.iter().any(|script| script.contains("blocked")));
        assert!(report
            .failures
            .iter()
            .any(|failure| failure.message.contains("Content Security Policy")));
    }

    #[test]
    fn csp_script_src_blocks_external_scripts_before_fetch() {
        let transport = ScriptedTransport::new(vec![Ok(response(200, b"remote()"))]);
        let page = page_with_network(
            "<meta http-equiv=\"Content-Security-Policy\" content=\"script-src 'self'\">\
             <script src=\"https://cdn.test/x.js\"></script>",
            transport,
        );
        let mut runtime = RecordingRuntime::new();
        let policy = ScriptPolicy::house().allow_origin("https://cdn.test");
        let report = run_document_scripts(
            &page,
            "https://example.test/",
            &mut runtime,
            &policy,
            0,
        );
        assert_eq!(report.executed, 0);
        assert!(report
            .failures
            .iter()
            .any(|failure| failure.message.contains("Content Security Policy")));
    }

    #[test]
    fn module_scripts_defer_until_policy_allows_them() {
        let page = Page::parse("<script type=\"module\">export const x = 1;</script>");
        let mut runtime = RecordingRuntime::new();
        let report = run_document_scripts(
            &page,
            "https://example.test/",
            &mut runtime,
            &ScriptPolicy::house(),
            0,
        );
        assert_eq!(report.executed, 1);
        assert!(runtime.evals[0].contains("globalThis.__jawn_modules"));
        assert!(runtime.evals[0].contains("const x = 1;"));
        let mut strict = ScriptPolicy::house();
        strict.allow_modules = false;
        let mut runtime = RecordingRuntime::new();
        let report = run_document_scripts(&page, "https://example.test/", &mut runtime, &strict, 0);
        assert_eq!(report.executed, 0);
        assert!(report
            .failures
            .iter()
            .any(|failure| failure.message.contains("module scripts are refused")));
    }

    #[test]
    fn integrity_verifies_sha256_sha384_and_sha512() {
        let cases = [
            ("sha256", "ungWv48Bz+pBQUDeXa4iI7ADYaOWF3qctBD/YfIAFa0="),
            ("sha384", "ywB1P0WjXou1oD1pmsZQBycsMqsO3tFjGotgWkP/W+2AhgcroefMI1i67KE0yCWn"),
            ("sha512", "3a81oZNherrMQXNJriBBMRLm+k6JqX6iCp7u5ktV05ohkpkqJ0/BqDa6PCOj/uu9RU1EI2Q86A4qmslPpUyknw=="),
        ];
        for (algorithm, digest) in cases {
            let value = format!("{algorithm}-{digest}");
            assert!(verify_subresource_integrity(&value, b"abc").is_ok(), "{value}");
            assert!(verify_subresource_integrity(&value, b"abd").is_err(), "{value}");
            let metadata = parse_integrity_metadata(&value);
            assert_eq!(metadata.len(), 1);
            assert_eq!(metadata[0].algorithm, algorithm);
        }
        // Any matching digest among several is enough, and options are ignored.
        let combined = "md5-ignored sha256-ungWv48Bz+pBQUDeXa4iI7ADYaOWF3qctBD/YfIAFa0=?foo sha384-ywB1P0WjXou1oD1pmsZQBycsMqsO3tFjGotgWkP/W+2AhgcroefMI1i67KE0yCWn";
        assert!(verify_subresource_integrity(combined, b"abc").is_ok());
        // A present attribute with no supported digest is refused, not ignored.
        assert!(verify_subresource_integrity("md5-AAAA", b"abc").is_err());
        assert!(verify_subresource_integrity("", b"abc").is_ok());
    }

    #[test]
    fn external_script_integrity_matches_and_refuses_on_mismatch() {
        let good = crate::pins::base64_encode(&crate::pins::sha256(b"external()"));
        let transport = ScriptedTransport::new(vec![Ok(response(200, b"external()"))]);
        let page = page_with_network(
            &format!(
                "<script src=\"/one.js\" integrity=\"sha256-{good}\"></script>"
            ),
            transport,
        );
        let mut runtime = RecordingRuntime::new();
        let report = run_document_scripts(
            &page,
            "https://example.test/index.html",
            &mut runtime,
            &ScriptPolicy::house(),
            0,
        );
        assert_eq!(report.executed, 1, "{report:?}");
        assert!(report.failures.is_empty(), "{report:?}");

        let transport = ScriptedTransport::new(vec![Ok(response(200, b"tampered()"))]);
        let page = page_with_network(
            &format!(
                "<script src=\"/one.js\" integrity=\"sha256-{good}\"></script>"
            ),
            transport,
        );
        let mut runtime = RecordingRuntime::new();
        let report = run_document_scripts(
            &page,
            "https://example.test/index.html",
            &mut runtime,
            &ScriptPolicy::house(),
            0,
        );
        assert_eq!(report.executed, 0, "{report:?}");
        assert_eq!(report.skipped, 1, "{report:?}");
        assert!(report
            .failures
            .iter()
            .any(|failure| failure.phase == "integrity" && failure.message.contains("integrity")));
    }

    #[test]
    fn error_locations_parse_from_backend_messages() {
        assert_eq!(parse_error_location("lex error on line 3: bad token"), (Some(3), None));
        assert_eq!(
            parse_error_location("SyntaxError: bad on line 7, column 12"),
            (Some(7), Some(12))
        );
        assert_eq!(
            parse_error_location("Line 2 Column 9: unexpected token"),
            (Some(2), Some(9))
        );
        assert_eq!(
            parse_error_location("/app/main.js:4:6: cannot parse"),
            (Some(4), Some(6))
        );
        assert_eq!(parse_error_location("script stopped"), (None, None));
        // A port in a URL must not be mistaken for a line number.
        assert_eq!(
            parse_error_location("fetch https://example.test:8443/a.js failed"),
            (None, None)
        );
    }

    #[test]
    fn script_failures_carry_parsed_line_and_column() {
        let mut report = ScriptReport::default();
        report.fail_with_location("<inline>", "eval", "boom on line 2, column 5");
        let failure = &report.failures[0];
        assert_eq!(failure.line, Some(2));
        assert_eq!(failure.column, Some(5));
        assert_eq!(failure.location(), "<inline>:2:5");
        assert!(failure.summary().contains("<inline>:2:5 [eval] boom"));

        report.fail("/a.js", "fetch", "HTTP 500");
        assert_eq!(report.failures[1].location(), "/a.js");
        assert_eq!(report.failures[1].line, None);

        let page = Page::parse("<script>bad()</script>");
        let mut runtime = RecordingRuntime::new();
        runtime
            .define_host_function(
                "bad",
                Box::new(|_| Err(crate::runtime::JsError::new("reference is not defined (line 4:9)"))),
            )
            .unwrap();
        let report = run_document_scripts(
            &page,
            "https://example.test/index.html",
            &mut runtime,
            &ScriptPolicy::house(),
            0,
        );
        assert_eq!(report.executed, 0, "{report:?}");
        let failure = report
            .failures
            .iter()
            .find(|failure| failure.phase == "eval")
            .expect("an eval failure");
        assert_eq!(failure.line, Some(4));
        assert_eq!(failure.column, Some(9));
        assert_eq!(failure.location(), "<inline>:4:9");
    }
}
