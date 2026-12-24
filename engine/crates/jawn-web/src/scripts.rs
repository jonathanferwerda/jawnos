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
            out.push(ScriptSpec {
                src,
                code,
                kind,
                defer,
                async_,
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

    fn fail(&mut self, source: impl Into<String>, phase: &'static str, message: impl Into<String>) {
        self.failures.push(ScriptFailure {
            source: source.into(),
            phase,
            message: message.into(),
        });
    }
}

struct LoadedScript {
    source: String,
    code: String,
    defer: bool,
    async_: bool,
    module: bool,
    base_url: String,
    module_id: String,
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
pub fn run_document_scripts(
    page: &Page,
    url: &str,
    runtime: &mut dyn JsRuntime,
    policy: &ScriptPolicy,
    now: u64,
) -> ScriptReport {
    let specs = collect_script_specs(&page.document());
    let mut report = ScriptReport::default();
    if specs.len() > policy.max_scripts {
        max_scripts_failure(&mut report, policy.max_scripts, specs.len() - policy.max_scripts);
    }
    let mut deferred: Vec<LoadedScript> = Vec::new();
    let mut async_scripts: Vec<LoadedScript> = Vec::new();

    for (index, spec) in specs.into_iter().take(policy.max_scripts).enumerate() {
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
            evaluate_script(page, url, runtime, &loaded, policy, now, &mut report);
        }
    }
    for loaded in deferred.into_iter().chain(async_scripts.into_iter()) {
        evaluate_script(page, url, runtime, &loaded, policy, now, &mut report);
    }
    // Best-effort lifecycle events; a missing document shim is not a failure.
    let _ = runtime.eval(LIFECYCLE_JS);
    let _ = runtime.drain_jobs();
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
        if !policy.allows_origin(url, &resolved) {
            return Err((
                resolved.clone(),
                "policy",
                format!("script origin is not allowed for {url}"),
            ));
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

fn evaluate_script(
    page: &Page,
    page_url: &str,
    runtime: &mut dyn JsRuntime,
    loaded: &LoadedScript,
    policy: &ScriptPolicy,
    now: u64,
    report: &mut ScriptReport,
) {
    if loaded.module {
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
        report.executed += module_report.evaluated;
        for failure in module_report.failures {
            report.fail(failure.source, "module", failure.message);
        }
        return;
    }
    let result = runtime
        .eval(&loaded.code)
        .and_then(|_| runtime.drain_jobs());
    match result {
        Ok(()) => report.executed += 1,
        Err(error) => {
            report.fail(loaded.source.clone(), "eval", error.message);
        }
    }
}

/// Guarded document lifecycle dispatch run after page scripts.
pub const LIFECYCLE_JS: &str = r#"
(function () {
  if (typeof document === 'undefined') return;
  try {
    if (typeof Event === 'function') {
      document.dispatchEvent(new Event('DOMContentLoaded', { bubbles: true }));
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
}
