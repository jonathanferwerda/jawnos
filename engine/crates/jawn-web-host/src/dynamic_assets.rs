//! Dynamic first-party script and stylesheet loading for `jawn-web`.
//!
//! A house page can add or switch `<script>`, `<link rel="stylesheet">` and
//! `<style>` elements at runtime without reloading the page. The live DOM is
//! scanned during `Page::pump_dynamic_assets` (and after `Page::run_page`), the
//! requested assets are fetched through the page's `Network` under its
//! `ScriptPolicy`, and only the page's own origin or an explicitly allowed
//! origin may load (`ScriptPolicy::allows_dynamic_asset`): outsider websites
//! stay refused. Scripts run through the same watchdog and containment as
//! document scripts; fetched stylesheets join the page's stylesheet on the next
//! `refresh_styles`.

use std::collections::hash_map::DefaultHasher;
use std::collections::{HashMap, HashSet};
use std::hash::{Hash, Hasher};
use std::time::Instant;

use crate::PumpProfile;
use crate::dom::{Dom, NodeId};
use crate::events::Event;
use crate::html::Element;
use crate::net::{resolve_url, Credentials, RequestInit, RequestMode};
use crate::policy::ScriptPolicy;
use crate::runtime::{JsError, JsRuntime};
use crate::scripts::{self, classify_script_type, LoadedScript, ScriptKind, ScriptReport};
use crate::watchdog::ScriptWatchdog;
use crate::Page;

/// Largest stylesheet a dynamic `<link>` may pull.
pub const MAX_DYNAMIC_STYLE_BYTES: usize = 2 * 1024 * 1024;

/// How many scan/evaluate passes one pump may take (a script may append
/// another script or stylesheet; the bound stops a self-feeding page).
pub const MAX_DYNAMIC_PASSES: usize = 8;

/// One refused, failed or contained dynamic asset request.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct AssetFailure {
    pub source: String,
    pub phase: &'static str,
    pub message: String,
}

/// What one dynamic-asset pump did.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct DynamicAssetReport {
    pub scripts: ScriptReport,
    pub styles_loaded: usize,
    pub styles_removed: usize,
    pub failures: Vec<AssetFailure>,
    pub passes: usize,
}

impl DynamicAssetReport {
    pub fn ok(&self) -> bool {
        self.scripts.ok() && self.failures.is_empty()
    }

    pub fn absorb(&mut self, other: DynamicAssetReport) {
        self.scripts.absorb(other.scripts);
        self.styles_loaded += other.styles_loaded;
        self.styles_removed += other.styles_removed;
        self.failures.extend(other.failures);
        self.passes = self.passes.max(other.passes);
    }

    fn fail(&mut self, source: impl Into<String>, phase: &'static str, message: impl Into<String>) {
        self.failures.push(AssetFailure {
            source: source.into(),
            phase,
            message: message.into(),
        });
    }
}

struct LinkedStyle {
    node: NodeId,
    href: String,
    css: String,
}

#[derive(Default)]
pub(crate) struct DynamicAssetState {
    script_signatures: HashMap<NodeId, String>,
    style_signatures: HashMap<NodeId, String>,
    link_attempts: HashMap<NodeId, String>,
    linked_styles: Vec<LinkedStyle>,
}

impl DynamicAssetState {
    /// Record the document's current scripts and styles as already handled, so
    /// a `run_page` pump only runs assets added or changed afterwards.
    pub(crate) fn mark_document_assets(&mut self, dom: &Dom) {
        for node in dom.elements_by_tag_name("script") {
            self.script_signatures
                .insert(node, script_signature(dom, node));
        }
        for node in dom.elements_by_tag_name("style") {
            self.style_signatures
                .insert(node, dom.text_content(node));
        }
    }

    /// The CSS fetched by dynamic stylesheet links, in insertion order.
    pub(crate) fn linked_css(&self) -> Vec<&str> {
        self.linked_styles
            .iter()
            .map(|style| style.css.as_str())
            .collect()
    }
}

fn hash_text(text: &str) -> u64 {
    let mut hasher = DefaultHasher::new();
    text.hash(&mut hasher);
    hasher.finish()
}

fn script_signature(dom: &Dom, node: NodeId) -> String {
    let mut attrs = String::new();
    for (key, value) in dom.attrs(node) {
        attrs.push_str(key);
        attrs.push('=');
        attrs.push_str(value);
        attrs.push(';');
    }
    format!(
        "{}|{:016x}",
        attrs,
        hash_text(&dom.text_content(node))
    )
}

fn node_element(dom: &Dom, node: NodeId) -> Element {
    Element {
        tag: dom.tag(node).unwrap_or("").to_string(),
        attrs: dom.attrs(node).to_vec(),
        children: Vec::new(),
        scroll_left: 0,
        scroll_top: 0,
        dom_node: node as u64,
    }
}

fn is_stylesheet_link(element: &Element) -> bool {
    let Some(rel) = element.attr("rel") else {
        return false;
    };
    rel.split_whitespace()
        .any(|token| token.eq_ignore_ascii_case("stylesheet"))
}

fn stylesheet_link_href(dom: &Dom, node: NodeId) -> Option<String> {
    let element = node_element(dom, node);
    if !is_stylesheet_link(&element) {
        return None;
    }
    element
        .attr("href")
        .map(str::trim)
        .filter(|href| !href.is_empty())
        .map(str::to_string)
}

fn fetch_text(
    page: &Page,
    page_url: &str,
    resolved: &str,
    policy: &ScriptPolicy,
    now: u64,
    max_bytes: usize,
    what: &'static str,
) -> Result<String, (&'static str, String)> {
    if !policy.allows_dynamic_asset(page_url, resolved) {
        return Err((
            "policy",
            format!("{what} origin is not allowed for {page_url}"),
        ));
    }
    let mut init = RequestInit::default();
    init.credentials = Credentials::SameOrigin;
    init.mode = RequestMode::NoCors;
    let response = page
        .network
        .fetch(page_url, resolved, &init, &page.cookies, now)
        .map_err(|error| ("fetch", error.to_string()))?;
    if !(200..300).contains(&response.status) {
        return Err((
            "fetch",
            format!("request failed with HTTP {}", response.status),
        ));
    }
    if response.body.len() > max_bytes {
        return Err((
            "policy",
            format!(
                "{what} is {} bytes, over the {max_bytes} byte limit",
                response.body.len()
            ),
        ));
    }
    Ok(String::from_utf8_lossy(&response.body).into_owned())
}

impl Page {
    /// Record the document's initial scripts and styles so the first
    /// `pump_dynamic_assets` only handles assets added or changed later.
    pub fn mark_initial_dynamic_assets(&mut self) {
        self.dynamic_assets.mark_document_assets(&self.dom);
    }

    /// Fetch `<link rel="stylesheet">` assets from the page's own/allowed
    /// origins and merge them into the stylesheet. Used by `run_page` before
    /// page scripts and by the dynamic pump.
    pub(crate) fn load_dynamic_styles(
        &mut self,
        url: &str,
        policy: &ScriptPolicy,
        now: u64,
    ) -> DynamicAssetReport {
        let mut report = DynamicAssetReport::default();
        let _ = self.pump_dynamic_styles(None, url, policy, now, &mut report);
        report
    }

    /// Scan the live DOM for new/changed scripts, stylesheet links and style
    /// elements, and apply them. Runs `run_page`'s dynamic pass and a host
    /// loop's live pass; returns the report. Never panics or aborts the page.
    pub fn pump_dynamic_assets(
        &mut self,
        runtime: &mut dyn JsRuntime,
        url: &str,
        policy: &ScriptPolicy,
        now: u64,
    ) -> Result<DynamicAssetReport, JsError> {
        self.set_page_url(url);
        if self.dom_slot.is_none() {
            let console = self.console.clone();
            let layout_bindings = self.layout_bindings();
            let jquery_policy = self.jquery_policy.clone();
            let guard = crate::dom_bindings::install_dom_host_functions_with_policy_and_console(
                &mut self.dom,
                url,
                runtime,
                policy.allow_inline_handlers,
                Some(console),
                Some(layout_bindings),
                Some(&jquery_policy),
            )?;
            self.dom_slot = Some(guard.slot());
        }
        let slot = self.dom_slot.clone();
        let _link = slot.as_ref().map(|slot| slot.link(&mut self.dom));

        let mut report = DynamicAssetReport::default();
        let mut watchdog = ScriptWatchdog::with_limits(policy.watchdog_limits());
        for pass in 0..MAX_DYNAMIC_PASSES {
            report.passes = pass + 1;
            let styles_changed =
                self.pump_dynamic_styles(Some(runtime), url, policy, now, &mut report);
            let scripts_changed = self.pump_dynamic_scripts(
                runtime,
                url,
                policy,
                now,
                &mut watchdog,
                &mut report,
            );
            if !styles_changed && !scripts_changed {
                break;
            }
        }
        Ok(report)
    }

    /// Drive one host-loop turn: async XHR/WebSocket/timers/jobs, the
    /// dynamic script and stylesheet pass, and any async turn that pass
    /// started. This is the loop a live host calls; a page whose script appends
    /// another `<script>` picks it up here, and a dynamic script that resolves
    /// a promise (the lazy chunk mount's `onload`) or queues a timer has that
    /// work drained before the host can go idle again.
    pub fn pump_page(
        &mut self,
        runtime: &mut dyn JsRuntime,
        url: &str,
        policy: &ScriptPolicy,
        chunk_bytes: usize,
        now: u64,
    ) -> Result<(usize, DynamicAssetReport), JsError> {
        self.pump_page_timed(runtime, url, policy, chunk_bytes, now)
            .map(|(events, assets, _)| (events, assets))
    }

    /// `pump_page` plus per-phase timings (job 00000946). The host logs the
    /// profile under `JAWN_WEB_TRACE` to name the phase that stalls a click.
    pub fn pump_page_timed(
        &mut self,
        runtime: &mut dyn JsRuntime,
        url: &str,
        policy: &ScriptPolicy,
        chunk_bytes: usize,
        now: u64,
    ) -> Result<(usize, DynamicAssetReport, PumpProfile), JsError> {
        let start = Instant::now();
        let mut profile = PumpProfile::default();
        let mut async_events = 0usize;
        let mut assets = DynamicAssetReport::default();
        for _ in 0..MAX_DYNAMIC_PASSES {
            let (events, turn) = self.pump_async_at_timed(runtime, chunk_bytes, now)?;
            async_events += events;
            profile.absorb(turn);
            let pass_start = Instant::now();
            let pass = self.pump_dynamic_assets(runtime, url, policy, now)?;
            profile.dynamic_us += pass_start.elapsed().as_micros() as u64;
            profile.dynamic_passes += 1;
            let touched = pass.scripts.executed > 0
                || pass.styles_loaded > 0
                || pass.styles_removed > 0
                || !pass.failures.is_empty();
            assets.absorb(pass);
            if !touched {
                break;
            }
        }
        profile.total_us = start.elapsed().as_micros() as u64;
        Ok((async_events, assets, profile))
    }

    /// One cooperatively sliced host turn (job 00000947): at most
    /// `max_callbacks` due timer/rAF callbacks plus one dynamic asset pass, so
    /// the caller can service input between slices.
    pub fn pump_page_sliced(
        &mut self,
        runtime: &mut dyn JsRuntime,
        url: &str,
        policy: &ScriptPolicy,
        chunk_bytes: usize,
        now: u64,
        max_callbacks: usize,
    ) -> Result<(usize, DynamicAssetReport, PumpProfile), JsError> {
        let start = Instant::now();
        let mut profile = PumpProfile::default();
        let (async_events, turn) =
            self.pump_async_at_with_budget(runtime, chunk_bytes, now, max_callbacks)?;
        profile.absorb(turn);
        let pass_start = Instant::now();
        let pass = self.pump_dynamic_assets(runtime, url, policy, now)?;
        profile.dynamic_us += pass_start.elapsed().as_micros() as u64;
        profile.dynamic_passes += 1;
        profile.total_us = start.elapsed().as_micros() as u64;
        Ok((async_events, pass, profile))
    }

    fn pump_dynamic_styles(
        &mut self,
        runtime: Option<&mut dyn JsRuntime>,
        url: &str,
        policy: &ScriptPolicy,
        now: u64,
        report: &mut DynamicAssetReport,
    ) -> bool {
        let mut changed = false;
        let mut events: Vec<(NodeId, bool)> = Vec::new();

        // Style elements: any added/changed/removed text refreshes the sheet.
        let style_nodes: Vec<NodeId> = self.dom.elements_by_tag_name("style");
        let mut seen_styles = HashSet::new();
        for node in style_nodes {
            let text = self.dom.text_content(node);
            seen_styles.insert(node);
            match self.dynamic_assets.style_signatures.get(&node) {
                Some(existing) if existing == &text => {}
                _ => {
                    self.dynamic_assets.style_signatures.insert(node, text);
                    changed = true;
                }
            }
        }
        let removed_style_nodes: Vec<NodeId> = self
            .dynamic_assets
            .style_signatures
            .keys()
            .copied()
            .filter(|node| !seen_styles.contains(node))
            .collect();
        for node in removed_style_nodes {
            self.dynamic_assets.style_signatures.remove(&node);
            changed = true;
        }

        // Stylesheet links: fetch new/changed same-origin/allowed hrefs, drop
        // removed or changed ones.
        let link_nodes: Vec<NodeId> = self.dom.elements_by_tag_name("link");
        let mut active: HashSet<NodeId> = HashSet::new();
        for node in link_nodes {
            let Some(href) = stylesheet_link_href(&self.dom, node) else {
                continue;
            };
            active.insert(node);
            if self
                .dynamic_assets
                .link_attempts
                .get(&node)
                .map_or(false, |tried| tried == &href)
            {
                continue;
            }
            let Some(resolved) = resolve_url(url, &href) else {
                report.fail(href.clone(), "policy", "invalid stylesheet URL");
                self.dynamic_assets.link_attempts.insert(node, href);
                events.push((node, false));
                continue;
            };
            self.dynamic_assets.link_attempts.insert(node, href);
            match fetch_text(
                self,
                url,
                &resolved,
                policy,
                now,
                MAX_DYNAMIC_STYLE_BYTES,
                "stylesheet",
            ) {
                Ok(css) => {
                    self.dynamic_assets
                        .linked_styles
                        .retain(|style| style.node != node);
                    self.dynamic_assets.linked_styles.push(LinkedStyle {
                        node,
                        href: resolved,
                        css,
                    });
                    report.styles_loaded += 1;
                    events.push((node, true));
                    changed = true;
                }
                Err((phase, message)) => {
                    report.fail(resolved, phase, message);
                    events.push((node, false));
                }
            }
        }
        let before = self.dynamic_assets.linked_styles.len();
        self.dynamic_assets
            .linked_styles
            .retain(|style| active.contains(&style.node));
        if self.dynamic_assets.linked_styles.len() < before {
            report.styles_removed += before - self.dynamic_assets.linked_styles.len();
            changed = true;
        }
        self.dynamic_assets
            .link_attempts
            .retain(|node, _| active.contains(node));

        if changed {
            self.refresh_styles();
        }
        if let Some(runtime) = runtime {
            for (node, ok) in events {
                let kind = if ok { "load" } else { "error" };
                self.dispatch_event_to_js(runtime, node, Event::new(kind));
            }
        }
        changed
    }

    fn pump_dynamic_scripts(
        &mut self,
        runtime: &mut dyn JsRuntime,
        url: &str,
        policy: &ScriptPolicy,
        now: u64,
        watchdog: &mut ScriptWatchdog,
        report: &mut DynamicAssetReport,
    ) -> bool {
        let mut changed = false;
        let nodes: Vec<NodeId> = self.dom.elements_by_tag_name("script");
        let mut executed_this_pass = 0usize;
        for node in nodes {
            let signature = script_signature(&self.dom, node);
            if self
                .dynamic_assets
                .script_signatures
                .get(&node)
                .map_or(false, |seen| seen == &signature)
            {
                continue;
            }
            changed = true;
            self.dynamic_assets
                .script_signatures
                .insert(node, signature);
            let element = node_element(&self.dom, node);
            let Some(kind) = classify_script_type(&element) else {
                continue;
            };
            if executed_this_pass >= policy.max_scripts {
                report.scripts.fail(
                    format!("script@{}", node),
                    "policy",
                    format!(
                        "dynamic script limit reached: at most {} scripts per turn",
                        policy.max_scripts
                    ),
                );
                continue;
            }
            let source = element
                .attr("src")
                .map(str::trim)
                .filter(|src| !src.is_empty())
                .map(str::to_string);
            if let Some(src) = source.as_deref() {
                if self.native_jquery
                    && self.jquery_enabled(url)
                    && scripts::is_vendored_jquery(url, src)
                {
                    continue;
                }
            }
            let inline_code = if source.is_none() {
                self.dom.text_content(node)
            } else {
                String::new()
            };
            let module = kind == ScriptKind::Module;
            if module && !policy.allow_modules {
                report.scripts.fail(
                    source.clone().unwrap_or_else(|| "<dynamic>".to_string()),
                    "policy",
                    "module scripts are refused",
                );
                continue;
            }
            let (label, code, base_url, module_id) = if let Some(src) = source {
                if !policy.allow_external {
                    report.scripts.fail(src, "policy", "external scripts are refused");
                    continue;
                }
                let Some(resolved) = resolve_url(url, &src) else {
                    report.scripts.fail(src, "policy", "invalid script URL");
                    continue;
                };
                match fetch_text(
                    self,
                    url,
                    &resolved,
                    policy,
                    now,
                    policy.max_script_bytes,
                    "script",
                ) {
                    Ok(code) => (
                        resolved.clone(),
                        code,
                        resolved.clone(),
                        resolved,
                    ),
                    Err((phase, message)) => {
                        report.scripts.fail(resolved, phase, message);
                        continue;
                    }
                }
            } else {
                if !policy.allow_inline {
                    continue;
                }
                if inline_code.len() > policy.max_script_bytes {
                    report.scripts.fail(
                        "<dynamic>",
                        "policy",
                        format!(
                            "inline script is {} bytes, over the {} byte limit",
                            inline_code.len(),
                            policy.max_script_bytes
                        ),
                    );
                    continue;
                }
                let id = format!("{url}#dynamic-inline-{node}");
                ("<dynamic>".to_string(), inline_code, url.to_string(), id)
            };
            let loaded = LoadedScript {
                source: label.clone(),
                code,
                defer: false,
                async_: false,
                module,
                base_url,
                module_id,
            };
            let mut script_report = ScriptReport::default();
            scripts::evaluate_script(
                self,
                url,
                runtime,
                &loaded,
                policy,
                now,
                &mut script_report,
                watchdog,
            );
            let ok = script_report.ok();
            executed_this_pass += 1;
            report.scripts.absorb(script_report);
            let kind = if ok { "load" } else { "error" };
            self.dispatch_event_to_js(runtime, node, Event::new(kind));
        }
        changed
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::css::StyleSheet;
    use crate::net::{HeaderMap, HttpResponse, Network, ScriptedTransport};
    use crate::policy::PagePolicy;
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

    fn has_declaration(sheet: &StyleSheet, property: &str, value: &str) -> bool {
        sheet.rules.iter().any(|rule| {
            rule.declarations
                .iter()
                .any(|declaration| declaration.property == property && declaration.value == value)
        })
    }

    fn append_script(page: &mut Page, attrs: &[(&str, &str)], code: &str) -> NodeId {
        let node = page.dom.create_element("script");
        for (name, value) in attrs {
            page.dom.set_attribute(node, name, value).unwrap();
        }
        if !code.is_empty() {
            page.dom.set_text_content(node, code).unwrap();
        }
        let body = page.dom.body().unwrap();
        page.dom.append_child(body, node).unwrap();
        node
    }

    #[cfg(feature = "jawnjs")]
    #[test]
    fn pump_page_drains_async_work_started_by_a_dynamic_script() {
        let mut page = Page::parse("<body></body>");
        append_script(
            &mut page,
            &[],
            "Promise.resolve().then(function () { window.pump_followed = 1; });",
        );
        let mut runtime = crate::select_runtime(Some("jawnjs")).unwrap();
        let policy = ScriptPolicy::first_party();
        let (_, report) = page
            .pump_page(&mut *runtime, "https://jawnos.test/manager", &policy, 4096, 0)
            .unwrap();
        assert_eq!(report.scripts.executed, 1, "{report:?}");
        assert_eq!(
            runtime.eval("window.pump_followed").unwrap(),
            crate::runtime::JsValue::Number(1.0),
            "the promise queued by the dynamic script runs in the same host turn"
        );
    }

    fn append_stylesheet(page: &mut Page, href: &str) -> NodeId {
        let node = page.dom.create_element("link");
        page.dom.set_attribute(node, "rel", "stylesheet").unwrap();
        page.dom.set_attribute(node, "href", href).unwrap();
        let head = page.dom.head().unwrap();
        page.dom.append_child(head, node).unwrap();
        node
    }

    #[test]
    fn dynamic_inline_script_runs_once_per_change() {
        let mut page = Page::parse("<body></body>");
        let node = append_script(&mut page, &[], "dyn()");
        let mut runtime = RecordingRuntime::new();
        let policy = ScriptPolicy::first_party();
        let report = page
            .pump_dynamic_assets(&mut runtime, "https://jawnos.test/manager", &policy, 0)
            .unwrap();
        assert_eq!(report.scripts.executed, 1, "{report:?}");
        assert!(runtime.evals.iter().any(|script| script == "dyn()"));
        // A second pump with the same DOM does not run it again.
        let again = page
            .pump_dynamic_assets(&mut runtime, "https://jawnos.test/manager", &policy, 0)
            .unwrap();
        assert_eq!(again.scripts.executed, 0, "{again:?}");
        // Switching the code runs the new version.
        page.dom.set_text_content(node, "swapped()").unwrap();
        let swapped = page
            .pump_dynamic_assets(&mut runtime, "https://jawnos.test/manager", &policy, 0)
            .unwrap();
        assert_eq!(swapped.scripts.executed, 1, "{swapped:?}");
        assert!(runtime.evals.iter().any(|script| script == "swapped()"));
    }

    #[test]
    fn dynamic_script_fetches_same_origin_and_refuses_outsiders() {
        let mut page = Page::parse("<body></body>");
        page.network = Network::with_transport(ScriptedTransport::new(vec![Ok(response(
            200,
            b"external()",
        ))]));
        append_script(&mut page, &[("src", "/js/app.js")], "");
        let mut runtime = RecordingRuntime::new();
        let policy = ScriptPolicy::house();
        let report = page
            .pump_dynamic_assets(&mut runtime, "https://jawnos.test/manager", &policy, 0)
            .unwrap();
        assert_eq!(report.scripts.executed, 1, "{report:?}");
        assert!(runtime.evals.iter().any(|script| script == "external()"));

        let mut outsider = Page::parse("<body></body>");
        append_script(
            &mut outsider,
            &[("src", "https://outsider.test/app.js")],
            "",
        );
        let mut runtime = RecordingRuntime::new();
        let denied = outsider
            .pump_dynamic_assets(&mut runtime, "https://jawnos.test/manager", &policy, 0)
            .unwrap();
        assert_eq!(denied.scripts.executed, 0, "{denied:?}");
        assert!(denied
            .scripts
            .failures
            .iter()
            .any(|failure| failure.phase == "policy"
                && failure.message.contains("not allowed")));
        assert!(!runtime
            .evals
            .iter()
            .any(|script| script.contains("external")));
    }

    #[test]
    fn dynamic_stylesheet_links_load_switch_and_remove() {
        let mut page = Page::parse("<head></head><body><p>x</p></body>");
        page.network = Network::with_transport(ScriptedTransport::new(vec![
            Ok(response(200, b"p { color: red; }")),
            Ok(response(200, b"p { color: blue; }")),
        ]));
        let node = append_stylesheet(&mut page, "/css/one.css");
        let mut runtime = RecordingRuntime::new();
        let policy = ScriptPolicy::first_party();
        let report = page
            .pump_dynamic_assets(&mut runtime, "https://jawnos.test/manager", &policy, 0)
            .unwrap();
        assert_eq!(report.styles_loaded, 1, "{report:?}");
        assert!(has_declaration(&page.stylesheet, "color", "red"));

        // Switch the href: the new sheet replaces the old one.
        page.dom.set_attribute(node, "href", "/css/two.css").unwrap();
        let swapped = page
            .pump_dynamic_assets(&mut runtime, "https://jawnos.test/manager", &policy, 0)
            .unwrap();
        assert_eq!(swapped.styles_loaded, 1, "{swapped:?}");
        assert!(has_declaration(&page.stylesheet, "color", "blue"));
        assert!(!has_declaration(&page.stylesheet, "color", "red"));

        // Removing the link removes its rules.
        page.dom.remove_node(node).unwrap();
        let removed = page
            .pump_dynamic_assets(&mut runtime, "https://jawnos.test/manager", &policy, 0)
            .unwrap();
        assert_eq!(removed.styles_removed, 1, "{removed:?}");
        assert!(!has_declaration(&page.stylesheet, "color", "blue"));
    }

    #[test]
    fn outsider_stylesheet_is_refused() {
        let mut page = Page::parse("<head></head><body></body>");
        append_stylesheet(&mut page, "https://outsider.test/theme.css");
        let mut runtime = RecordingRuntime::new();
        let policy = ScriptPolicy::house();
        let report = page
            .pump_dynamic_assets(&mut runtime, "https://jawnos.test/manager", &policy, 0)
            .unwrap();
        assert_eq!(report.styles_loaded, 0, "{report:?}");
        assert!(report
            .failures
            .iter()
            .any(|failure| failure.phase == "policy"
                && failure.message.contains("not allowed")));
        assert!(page.stylesheet.rules.is_empty());
    }

    #[test]
    fn run_page_loads_initial_stylesheet_links_under_policy() {
        let mut page =
            Page::parse("<head><link rel=\"stylesheet\" href=\"/css/app.css\"></head><body><p>x</p></body>");
        page.network = Network::with_transport(ScriptedTransport::new(vec![Ok(response(
            200,
            b"p { color: green; }",
        ))]));
        let policy = PagePolicy::first_party();
        let mut runtime = RecordingRuntime::new();
        page.run_page("https://jawnos.test/manager", &mut runtime, &policy, 5)
            .unwrap();
        assert!(has_declaration(&page.stylesheet, "color", "green"));
    }
}
