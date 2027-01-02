//! The live `Page` host spine of the jawn-web engine.
//!
//! Split out of the host crate root so `lib.rs` is a small module index and
//! export surface; the `Page` struct, its host-loop and run helpers and the
//! crate-root unit tests live here.

use std::sync::{Arc, Mutex};
use std::time::Instant;

use jawn_ui::{FrameBuffer, Paint, Rect, Scene};

use crate::{content_process, dom_bindings, dynamic_assets, ipc, measure, modules, page_timers, process, sandbox, scripts};
use crate::*;
// The dependency-free base lives in `jawn-web-core` (a smaller crate so an
// edit there recompiles only its own codegen); re-export the modules at the
// crate root so every `crate::runtime`, `crate::pins` path is unchanged.
/// How often the host loop polls a live async resource (an open WebSocket or
/// a streaming XHR) when no timer is due sooner.
pub const ASYNC_POLL_MS: u64 = 50;

/// Per-phase timings (microseconds) for one host-loop pump turn. The host
/// logs these under `JAWN_WEB_TRACE` to name the phase that stalls a click
/// (job 00000946). Every field is additive so a `pump_page` can sum its passes.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub struct PumpProfile {
    pub total_us: u64,
    pub animation_us: u64,
    pub xhr_us: u64,
    pub websocket_us: u64,
    pub timers_us: u64,
    pub raf_us: u64,
    pub jobs_us: u64,
    pub gc_us: u64,
    pub dynamic_us: u64,
    pub timers_fired: u32,
    pub raf_fired: u32,
    pub xhr_events: u32,
    pub websocket_events: u32,
    pub dynamic_passes: u32,
    pub slow_timer_id: u32,
    pub slow_timer_us: u64,
    pub slow_timer_interval_ms: u32,
    /// A rAF callback interrupted because input arrived (job 00000968).
    pub preempted_raf: u32,
}

impl PumpProfile {
    pub fn absorb(&mut self, other: PumpProfile) {
        self.total_us += other.total_us;
        self.animation_us += other.animation_us;
        self.xhr_us += other.xhr_us;
        self.websocket_us += other.websocket_us;
        self.timers_us += other.timers_us;
        self.raf_us += other.raf_us;
        self.jobs_us += other.jobs_us;
        self.gc_us += other.gc_us;
        self.dynamic_us += other.dynamic_us;
        self.timers_fired += other.timers_fired;
        self.raf_fired += other.raf_fired;
        self.xhr_events += other.xhr_events;
        self.websocket_events += other.websocket_events;
        self.dynamic_passes += other.dynamic_passes;
        if other.slow_timer_us > self.slow_timer_us {
            self.slow_timer_id = other.slow_timer_id;
            self.slow_timer_us = other.slow_timer_us;
            self.slow_timer_interval_ms = other.slow_timer_interval_ms;
        }
        self.preempted_raf += other.preempted_raf;
    }
}

/// The pump error label: the message plus the JS call frames `jawnjs` recorded
/// on the thrown error, so a contained timer/rAF/XHR failure names its callers.
fn pump_error_text(error: &JsError) -> String {
    let Some(stack) = error.stack.as_deref() else {
        return error.message.clone();
    };
    let frames: Vec<&str> = stack
        .lines()
        .skip(1)
        .map(|line| line.trim())
        .filter(|line| !line.is_empty())
        .take(6)
        .collect();
    if frames.is_empty() {
        error.message.clone()
    } else {
        format!("{} [{}]", error.message, frames.join(" <- "))
    }
}

struct ViewportSheetCache {
    generation: u64,
    width: i32,
    height: i32,
    sheet: Arc<StyleSheet>,
}

/// One cached pointer-input layout snapshot (job 00000968).
struct InputLayoutCache {
    revision: u64,
    style_generation: u64,
    width: i32,
    height: i32,
    document: Arc<Document>,
    boxes: Arc<Vec<crate::layout::ElementBox>>,
}

/// A parsed page: its live DOM and the CSS collected from `<style>` elements.
pub struct Page {
    pub dom: Dom,
    pub stylesheet: StyleSheet,
    pub storage: Storage,
    pub cookies: CookieJar,
    pub network: Network,
    pub xhr: XhrHub,
    pub websockets: WebSocketHub,
    pub downloads: DownloadManager,
    pub indexeddb: IndexedDb,
    pub timers: TimerQueue,
    pub clock: HouseClock,
    house_stylesheet: bool,
    pub cache_storage: CacheStorage,
    pub service_workers: ServiceWorkerGuard,
    pub rejections: RejectionLog,
    pub console: ConsoleLog,
    style_policy: StylePolicy,
    pub(crate) jquery_policy: JQueryPolicy,
    /// True when the DOM binder actually installed the native `$`/`jQuery` core
    /// for this page's last run (job 00001165: a later `/js/jquery.js` script
    /// must not replace it).
    pub(crate) native_jquery: bool,
    style_snapshot: Arc<Mutex<StyleSheet>>,
    /// The CSS source and house-sheet flag the stylesheet was last parsed
    /// from, so an element style/attribute write reuses the parsed sheet.
    style_source: String,
    /// Lowercased attribute names named by attribute selectors in the parsed
    /// stylesheet (house user rules included, CSS escapes decoded), so an
    /// inert attribute write is checked against the parsed selectors instead of
    /// the raw CSS text (job 00001405).
    style_attr_names: std::collections::HashSet<String>,
    style_house: bool,
    /// Bumped whenever `refresh_styles` actually parses the stylesheet.
    style_generation: Arc<std::sync::atomic::AtomicU64>,
    /// Bumped only when base styles change (a stylesheet parse or the
    /// reduced-motion preference), not when animation overrides advance; the
    /// filtered-sheet and computed-style caches key on it.
    base_style_generation: Arc<std::sync::atomic::AtomicU64>,
    /// Stylesheet parses run so far (diagnostics/tests).
    style_parses: usize,
    viewport: Arc<Mutex<(i32, i32)>>,
    /// Viewport-filtered stylesheet cache for the layout/paint paths, keyed by
    /// stylesheet generation and viewport size. A 1 Hz clock DOM change re-lays
    /// out the live Manager page; filtering and re-indexing the whole sheet per
    /// frame was a large CPU cost.
    viewport_sheet: Arc<Mutex<Option<ViewportSheetCache>>>,
    /// Computed-style cache shared by the scene, layout and box-query paths,
    /// keyed by style revision + stylesheet generation + viewport.
    style_cache: Arc<Mutex<crate::layout::StyleCache>>,
    pub crashes: CrashLog,
    pub webauthn: WebAuthn,
    pub media: MediaHub,
    pub audio: AudioContext,
    pub canvases: CanvasHub,
    pub images: ImageHub,
    /// Decoded page images for `<img src>` and CSS `url(...)`, fetched once.
    pub image_cache: ImageCache,
    /// The URL the current document was loaded from, for relative image URLs.
    page_url: Arc<Mutex<Option<String>>>,
    pub webgl: WebGlHub,
    pub(crate) dynamic_assets: dynamic_assets::DynamicAssetState,
    pub(crate) dom_slot: Option<dom_bindings::DomSlot>,
    pub rtc: RtcHub,
    pub csp: ContentSecurityPolicy,
    pub clipboard: Clipboard,
    pub history: History,
    pub permissions: PermissionBroker,
    pub sandbox: SandboxBridge,
    permission_policy: PermissionPolicy,
    /// Report-only CSP violations (never blocking, only reported).
    pub(crate) csp_reports: crate::csp::CspReportLog,
    /// Enforcing CSP violations (blocked scripts/connects, still reported).
    csp_enforce_reports: crate::csp::CspReportLog,
    /// `report-to` group name → endpoint URL configured by the host.
    report_endpoints: std::collections::BTreeMap<String, String>,
    /// Whether the view is visible (mirrors `timers` for the JS visibility API).
    visible: Arc<std::sync::atomic::AtomicBool>,
    /// Running CSS animations (`@keyframes`/`animation`) and their sampled
    /// transform/opacity overrides, keyed by DOM node id.
    css_animations: Arc<Mutex<crate::anim::CssAnimations>>,
    /// Animation events sampled during a frame/scene turn, waiting for the
    /// next `pump_async_at` to dispatch them to DOM and JS listeners.
    pending_animation_events: Arc<Mutex<Vec<(crate::dom::NodeId, &'static str)>>>,
    /// Cached DOM snapshot + hit-test boxes for pointer input (job 00000968).
    input_layout: Option<InputLayoutCache>,
    input_layout_recomputes: u64,
    input_doc_us: u64,
    input_boxes_us: u64,
    /// Shared "a rAF or timer callback is executing" marker; the input thread
    /// sets the runtime interrupt when input arrives during either callback.
    raf_active: Option<Arc<std::sync::atomic::AtomicBool>>,
    /// The last scene build's phase timings (microseconds): image preload, DOM
    /// snapshot and layout+scene, so a click's DOM rebuild names its hot phase
    /// (job 00000981).
    scene_preload_us: std::sync::atomic::AtomicU64,
    scene_doc_us: std::sync::atomic::AtomicU64,
    scene_layout_us: std::sync::atomic::AtomicU64,
}

/// Best-effort local timezone offset in minutes east of UTC (the host's zone).
fn local_offset_minutes(now_ms: u64) -> i32 {
    #[cfg(unix)]
    unsafe {
        let seconds = (now_ms / 1000) as libc::time_t;
        let mut tm: libc::tm = std::mem::zeroed();
        if !libc::localtime_r(&seconds, &mut tm).is_null() {
            return (tm.tm_gmtoff / 60) as i32;
        }
    }
    let _ = now_ms;
    0
}

/// Local-time Date methods and multi-argument `new Date(y, m, d, ...)` for the
/// `jawnjs` runtime, which currently models only UTC epoch milliseconds.
pub const DATE_COMPAT_JS: &str = r##"
(function () {
  var NativeDate = globalThis.Date;
  if (!NativeDate || !NativeDate.prototype) { return; }
  var p = NativeDate.prototype;
  var OFF = (__JAWN_LOCAL_OFFSET_MINUTES__) * 60000;
  var DAY = 86400000;
  function parts(ms) {
    var d = Math.floor(ms / DAY);
    var rem = ms - d * DAY;
    var z = d + 719468;
    var era = Math.floor(z / 146097);
    var doe = z - era * 146097;
    var yoe = Math.floor((doe - Math.floor(doe / 1460) + Math.floor(doe / 36524) - Math.floor(doe / 146096)) / 365);
    var y = yoe + era * 400;
    var doy = doe - (365 * yoe + Math.floor(yoe / 4) - Math.floor(yoe / 100));
    var mp = Math.floor((5 * doy + 2) / 153);
    var day = doy - Math.floor((153 * mp + 2) / 5) + 1;
    var month = mp < 10 ? mp + 3 : mp - 9;
    if (month <= 2) { y += 1; }
    return {
      year: y, month: month - 1, day: day,
      hour: Math.floor(rem / 3600000),
      minute: Math.floor((rem % 3600000) / 60000),
      second: Math.floor((rem % 60000) / 1000),
      ms: rem % 1000, days: d
    };
  }
  function local(t) { var ms = Number(t.getTime()); return isFinite(ms) ? parts(ms + OFF) : null; }
  function utc(t) { var ms = Number(t.getTime()); return isFinite(ms) ? parts(ms) : null; }
  function weekday(x) { return x ? (((x.days % 7) + 7 + 4) % 7) : NaN; }
  if (!p.getFullYear) { p.getFullYear = function () { var x = local(this); return x ? x.year : NaN; }; }
  if (!p.getMonth) { p.getMonth = function () { var x = local(this); return x ? x.month : NaN; }; }
  if (!p.getDate) { p.getDate = function () { var x = local(this); return x ? x.day : NaN; }; }
  if (!p.getDay) { p.getDay = function () { return weekday(local(this)); }; }
  if (!p.getHours) { p.getHours = function () { var x = local(this); return x ? x.hour : NaN; }; }
  if (!p.getMinutes) { p.getMinutes = function () { var x = local(this); return x ? x.minute : NaN; }; }
  if (!p.getSeconds) { p.getSeconds = function () { var x = local(this); return x ? x.second : NaN; }; }
  if (!p.getMilliseconds) { p.getMilliseconds = function () { var x = local(this); return x ? x.ms : NaN; }; }
  if (!p.getTimezoneOffset) { p.getTimezoneOffset = function () { return -OFF / 60000; }; }
  if (!p.getUTCFullYear) { p.getUTCFullYear = function () { var x = utc(this); return x ? x.year : NaN; }; }
  if (!p.getUTCMonth) { p.getUTCMonth = function () { var x = utc(this); return x ? x.month : NaN; }; }
  if (!p.getUTCDate) { p.getUTCDate = function () { var x = utc(this); return x ? x.day : NaN; }; }
  if (!p.getUTCDay) { p.getUTCDay = function () { return weekday(utc(this)); }; }
  if (!p.getUTCHours) { p.getUTCHours = function () { var x = utc(this); return x ? x.hour : NaN; }; }
  if (!p.getUTCMinutes) { p.getUTCMinutes = function () { var x = utc(this); return x ? x.minute : NaN; }; }
  if (!p.getUTCSeconds) { p.getUTCSeconds = function () { var x = utc(this); return x ? x.second : NaN; }; }
  if (!p.getUTCMilliseconds) { p.getUTCMilliseconds = function () { var x = utc(this); return x ? x.ms : NaN; }; }
  function CompatDate(y, m, d, h, mi, s, ms) {
    if (!(this instanceof CompatDate)) { return String(new NativeDate()); }
    if (arguments.length >= 2) {
      var year = Number(arguments[0]) || 0;
      if (year >= 0 && year <= 99) { year += 1900; }
      var month = Number(arguments[1]) || 0;
      var day = arguments.length > 2 ? Number(arguments[2]) : 1;
      var hour = arguments.length > 3 ? Number(arguments[3]) : 0;
      var minute = arguments.length > 4 ? Number(arguments[4]) : 0;
      var second = arguments.length > 5 ? Number(arguments[5]) : 0;
      var milli = arguments.length > 6 ? Number(arguments[6]) : 0;
      return new NativeDate(NativeDate.UTC(year, month, day, hour, minute, second, milli) - OFF);
    }
    if (arguments.length === 1) { return new NativeDate(arguments[0]); }
    return new NativeDate();
  }
  CompatDate.prototype = NativeDate.prototype;
  CompatDate.now = NativeDate.now;
  CompatDate.parse = NativeDate.parse;
  CompatDate.UTC = NativeDate.UTC;
  try { Object.defineProperty(p, 'constructor', { value: CompatDate, writable: true, configurable: true }); } catch (e) { }
  globalThis.Date = CompatDate;
})();
"##;

/// Counts returned by an aggregate profile bundle save/load.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct ProfileBundleCounts {
    pub cookies: usize,
    pub local_origins: usize,
    pub indexeddb: usize,
    pub cache_storage: usize,
    pub downloads: usize,
}

impl Default for Page {
    fn default() -> Page {
        Page {
            dom: Dom::default(),
            stylesheet: StyleSheet::default(),
            storage: Storage::new(),
            cookies: CookieJar::new(),
            network: Network::offline(),
            xhr: XhrHub::new(),
            websockets: WebSocketHub::new(),
            downloads: DownloadManager::new(),
            indexeddb: IndexedDb::new(),
            timers: TimerQueue::new(),
            clock: HouseClock::system(),
            house_stylesheet: false,
            cache_storage: CacheStorage::new(),
            service_workers: ServiceWorkerGuard::new(),
            rejections: RejectionLog::new(),
            console: ConsoleLog::new(),
            style_policy: StylePolicy::unlimited(),
            jquery_policy: JQueryPolicy::house(),
            native_jquery: false,
            style_snapshot: Arc::new(Mutex::new(StyleSheet::default())),
            style_source: String::new(),
            style_attr_names: std::collections::HashSet::new(),
            style_house: false,
            style_generation: Arc::new(std::sync::atomic::AtomicU64::new(0)),
            base_style_generation: Arc::new(std::sync::atomic::AtomicU64::new(0)),
            style_parses: 0,
            viewport: Arc::new(Mutex::new((480, 320))),
            viewport_sheet: Arc::new(Mutex::new(None)),
            style_cache: Arc::new(Mutex::new(crate::layout::StyleCache::default())),
            crashes: CrashLog::new(),
            webauthn: WebAuthn::new(),
            media: MediaHub::new(),
            audio: AudioContext::new(48_000),
            canvases: CanvasHub::new(),
            images: ImageHub::new(),
            image_cache: ImageCache::new(),
            page_url: Arc::new(Mutex::new(None)),
            webgl: WebGlHub::new(),
            dynamic_assets: dynamic_assets::DynamicAssetState::default(),
            dom_slot: None,
            rtc: RtcHub::new(),
            csp: ContentSecurityPolicy::new(),
            clipboard: Clipboard::new(),
            history: History::new(),
            permissions: PermissionBroker::new(),
            sandbox: SandboxBridge::new(SandboxProfile::untrusted()),
            permission_policy: PermissionPolicy::house_untrusted(),
            csp_reports: crate::csp::CspReportLog::new(),
            csp_enforce_reports: crate::csp::CspReportLog::new(),
            report_endpoints: std::collections::BTreeMap::new(),
            visible: Arc::new(std::sync::atomic::AtomicBool::new(true)),
            css_animations: Arc::new(Mutex::new(crate::anim::CssAnimations::new())),
            pending_animation_events: Arc::new(Mutex::new(Vec::new())),
            input_layout: None,
            input_layout_recomputes: 0,
            input_doc_us: 0,
            input_boxes_us: 0,
            raf_active: None,
            scene_preload_us: std::sync::atomic::AtomicU64::new(0),
            scene_doc_us: std::sync::atomic::AtomicU64::new(0),
            scene_layout_us: std::sync::atomic::AtomicU64::new(0),
        }
    }
}

impl Page {
    /// Parse an HTML document into a live DOM and its embedded `<style>` rules.
    pub fn parse(html_text: &str) -> Page {
        let dom = Dom::parse(html_text);
        let css = dom.style_text();
        let stylesheet = StyleSheet::parse(&css);
        let style_snapshot = Arc::new(Mutex::new(stylesheet.clone()));
        let style_attr_names = stylesheet.attribute_selector_names();
        let (csp, _csp_report_only) = csp_from_meta(&dom);
        let network = Network::offline();
        network.set_content_security_policy(csp.clone());
        let csp_reports = crate::csp::CspReportLog::new();
        Page {
            dom,
            stylesheet,
            storage: Storage::new(),
            cookies: CookieJar::new(),
            network,
            xhr: XhrHub::new(),
            websockets: WebSocketHub::new(),
            downloads: DownloadManager::new(),
            indexeddb: IndexedDb::new(),
            timers: TimerQueue::new(),
            clock: HouseClock::system(),
            house_stylesheet: false,
            cache_storage: CacheStorage::new(),
            service_workers: ServiceWorkerGuard::new(),
            rejections: RejectionLog::new(),
            console: ConsoleLog::new(),
            style_policy: StylePolicy::unlimited(),
            jquery_policy: JQueryPolicy::house(),
            native_jquery: false,
            style_snapshot,
            style_attr_names,
            style_source: css,
            style_house: false,
            style_generation: Arc::new(std::sync::atomic::AtomicU64::new(1)),
            base_style_generation: Arc::new(std::sync::atomic::AtomicU64::new(1)),
            style_parses: 1,
            viewport: Arc::new(Mutex::new((480, 320))),
            viewport_sheet: Arc::new(Mutex::new(None)),
            style_cache: Arc::new(Mutex::new(crate::layout::StyleCache::default())),
            crashes: CrashLog::new(),
            webauthn: WebAuthn::new(),
            media: MediaHub::new(),
            audio: AudioContext::new(48_000),
            canvases: CanvasHub::new(),
            images: ImageHub::new(),
            image_cache: ImageCache::new(),
            page_url: Arc::new(Mutex::new(None)),
            webgl: WebGlHub::new(),
            dynamic_assets: dynamic_assets::DynamicAssetState::default(),
            dom_slot: None,
            rtc: RtcHub::new(),
            csp,
            clipboard: Clipboard::new(),
            history: History::new(),
            permissions: PermissionBroker::new(),
            sandbox: SandboxBridge::new(SandboxProfile::untrusted()),
            permission_policy: PermissionPolicy::house_untrusted(),
            csp_reports,
            csp_enforce_reports: crate::csp::CspReportLog::new(),
            report_endpoints: std::collections::BTreeMap::new(),
            visible: Arc::new(std::sync::atomic::AtomicBool::new(true)),
            css_animations: Arc::new(Mutex::new(crate::anim::CssAnimations::new())),
            pending_animation_events: Arc::new(Mutex::new(Vec::new())),
            input_layout: None,
            input_layout_recomputes: 0,
            input_doc_us: 0,
            input_boxes_us: 0,
            raf_active: None,
            scene_preload_us: std::sync::atomic::AtomicU64::new(0),
            scene_doc_us: std::sync::atomic::AtomicU64::new(0),
            scene_layout_us: std::sync::atomic::AtomicU64::new(0),
        }
    }

    /// Add a `Content-Security-Policy-Report-Only` value. Report-only policies
    /// never block; the page records what they would have refused.
    pub fn apply_csp_report_only_header(&mut self, value: &str) {
        self.csp.add_report_only_header(value);
        self.network.set_content_security_policy(self.csp.clone());
    }

    /// Report-only CSP violations recorded so far (bounded log).
    pub fn csp_violations(&self) -> Vec<crate::csp::CspViolation> {
        self.csp_reports.violations()
    }

    /// Drain the report-only CSP violation log.
    pub fn take_csp_violations(&self) -> Vec<crate::csp::CspViolation> {
        self.csp_reports.take()
    }

    /// Record an enforcing CSP violation (a blocked script or connect).
    pub fn record_csp_enforcing_violation(
        &self,
        directive: &str,
        blocked_uri: &str,
        document_uri: &str,
    ) {
        self.csp_enforce_reports.record(crate::csp::CspViolation {
            directive: directive.to_string(),
            blocked_uri: blocked_uri.to_string(),
            document_uri: document_uri.to_string(),
        });
    }

    /// Enforcing CSP violations recorded so far.
    pub fn csp_enforcing_violations(&self) -> Vec<crate::csp::CspViolation> {
        let mut out = self.csp_enforce_reports.violations();
        out.extend(self.network.csp_violations());
        out
    }

    /// Register the endpoint URL for a `report-to` group named by the policy.
    pub fn register_report_endpoint(&mut self, group: &str, url: &str) {
        self.report_endpoints
            .insert(group.trim().to_string(), url.trim().to_string());
    }

    /// Every CSP report endpoint: each `report-uri` plus each `report-to`
    /// group mapped through the host's registered endpoints and observed
    /// `Report-To` response groups.
    pub fn csp_report_endpoints(&self) -> Vec<String> {
        self.csp_report_endpoints_at(current_unix_seconds())
    }

    pub fn csp_report_endpoints_at(&self, now: u64) -> Vec<String> {
        let mut urls = self.csp.report_uris();
        for group in self.csp.report_to_groups() {
            if let Some(url) = self.report_endpoints.get(&group) {
                if !url.is_empty() && !urls.iter().any(|existing| existing == url) {
                    urls.push(url.clone());
                }
            }
            for url in self.network.report_to_endpoints(&group, now) {
                if !url.is_empty() && !urls.iter().any(|existing| existing == &url) {
                    urls.push(url);
                }
            }
        }
        urls
    }

    /// Deliver pending report-only and enforcing CSP violations to every
    /// configured endpoint as `application/csp-report` POSTs, draining both
    /// logs when at least one endpoint is configured.
    pub fn deliver_csp_reports(
        &mut self,
        page_url: &str,
        now: u64,
    ) -> Vec<crate::csp::CspReportDelivery> {
        let endpoints = self.csp_report_endpoints_at(now);
        if endpoints.is_empty() {
            return Vec::new();
        }
        let mut records: Vec<(crate::csp::CspViolation, &str)> = self
            .csp_reports
            .take()
            .into_iter()
            .map(|violation| (violation, "report"))
            .collect();
        records.extend(
            self.csp_enforce_reports
                .take()
                .into_iter()
                .map(|violation| (violation, "enforce")),
        );
        records.extend(
            self.network
                .take_csp_violations()
                .into_iter()
                .map(|violation| (violation, "enforce")),
        );
        let mut deliveries = Vec::new();
        for (violation, disposition) in records {
            let body = violation.report_json(disposition);
            for endpoint in &endpoints {
                let resolved = crate::net::resolve_url(page_url, endpoint)
                    .unwrap_or_else(|| endpoint.clone());
                let mut init = crate::net::RequestInit::default();
                init.method = "POST".to_string();
                init.headers.insert("content-type", "application/csp-report");
                init.body = Some(body.as_bytes().to_vec());
                match self.network.fetch(page_url, &resolved, &init, &self.cookies, now) {
                    Ok(response) => deliveries.push(crate::csp::CspReportDelivery {
                        url: resolved,
                        violation: violation.clone(),
                        ok: (200..300).contains(&response.status),
                        status: Some(response.status),
                        error: None,
                    }),
                    Err(error) => deliveries.push(crate::csp::CspReportDelivery {
                        url: resolved,
                        violation: violation.clone(),
                        ok: false,
                        status: None,
                        error: Some(error.to_string()),
                    }),
                }
            }
        }
        deliveries
    }

    /// Replace the page's Content Security Policy with one header value.
    pub fn apply_csp_header(&mut self, value: &str) {
        self.csp = ContentSecurityPolicy::parse(value);
        self.network.set_content_security_policy(self.csp.clone());
    }

    /// A snapshot of the live DOM in the parser tree shape layout consumes.
    pub fn document(&self) -> Document {
        self.dom.to_document()
    }

    /// Cached DOM snapshot and hit-test boxes for a pointer point at
    /// `width`×`height`, keyed by the live DOM revision, stylesheet generation
    /// and viewport. Hit testing and cursor lookup reach for this instead of
    /// re-laying out the whole page on every input event (job 00000968: ~42 ms
    /// per click on the live Manager page).
    pub fn input_snapshot(
        &mut self,
        width: i32,
        height: i32,
    ) -> (Arc<Document>, Arc<Vec<crate::layout::ElementBox>>) {
        if self.dom.invalidation().style {
            self.refresh_styles();
        }
        let width = width.max(1);
        let height = height.max(1);
        let revision = self.revision();
        let style_generation = self.style_generation();
        let hit = self.input_layout.as_ref().map_or(false, |cache| {
            cache.revision == revision
                && cache.style_generation == style_generation
                && cache.width == width
                && cache.height == height
        });
        if !hit {
            self.prepare_style_cache(width, height);
            let doc_start = Instant::now();
            let document = Arc::new(self.document());
            self.input_doc_us = doc_start.elapsed().as_micros() as u64;
            let sheet = self.filtered_stylesheet(width, height);
            let boxes_start = Instant::now();
            let boxes = Arc::new(
                crate::layout::layout_element_boxes_with_filtered_animations_and_style_cache(
                    &document,
                    sheet.as_ref(),
                    width,
                    height,
                    None,
                    Some(self.style_cache.as_ref()),
                ),
            );
            self.input_boxes_us = boxes_start.elapsed().as_micros() as u64;
            self.input_layout_recomputes += 1;
            self.input_layout = Some(InputLayoutCache {
                revision,
                style_generation,
                width,
                height,
                document,
                boxes,
            });
        }
        let cache = self.input_layout.as_ref().unwrap();
        (Arc::clone(&cache.document), Arc::clone(&cache.boxes))
    }

    /// How many times `input_snapshot` recomputed the DOM snapshot/layout
    /// (tests and diagnostics; job 00000968).
    pub fn input_layout_recomputes(&self) -> u64 {
        self.input_layout_recomputes
    }

    /// The last input snapshot recompute split: `(document_snapshot_us,
    /// hit_test_layout_us)` (job 00000968).
    pub fn input_snapshot_breakdown(&self) -> (u64, u64) {
        (self.input_doc_us, self.input_boxes_us)
    }

    /// Mark a shared flag while a rAF callback is executing so the input
    /// thread can interrupt a long animation frame (job 00000968).
    pub fn set_raf_active_flag(&mut self, flag: Arc<std::sync::atomic::AtomicBool>) {
        self.raf_active = Some(flag);
    }

    /// The CSS `cursor` at viewport point `(x, y)` for the document snapshot
    /// and element boxes the host hit-tests with.
    pub fn cursor_at(
        &self,
        document: &Document,
        boxes: &[crate::layout::ElementBox],
        width: i32,
        height: i32,
        x: i32,
        y: i32,
    ) -> jawn_ui::Cursor {
        let sheet = self.filtered_stylesheet(width, height);
        crate::layout_api::cursor_at_point(document, sheet.as_ref(), boxes, x, y)
            .unwrap_or(jawn_ui::Cursor::Auto)
    }

    /// Lay the page out into a retained scene for the given viewport size.
    pub fn scene(&self, width: i32, height: i32) -> Scene {
        self.set_viewport(width, height);
        self.prepare_style_cache(width, height);
        let document = self.document();
        self.preload_page_images_for(&document);
        let sheet = self.filtered_stylesheet(width, height);
        let overrides = self.sample_css_animations(&document);
        crate::layout::render_scene_with_filtered_stylesheet_and_style_cache(
            &document,
            sheet.as_ref(),
            width,
            height,
            Some(&self.canvases),
            Some(&self.image_cache),
            Some(&overrides),
            Some(self.style_cache.as_ref()),
        )
        .0
    }

    /// Render the page into a CPU frame buffer.
    pub fn frame(&self, width: i32, height: i32) -> FrameBuffer {
        self.set_viewport(width, height);
        self.prepare_style_cache(width, height);
        let document = self.document();
        self.preload_page_images_for(&document);
        let sheet = self.filtered_stylesheet(width, height);
        let overrides = self.sample_css_animations(&document);
        layout::render_frame_with_filtered_stylesheet_and_style_cache(
            &document,
            sheet.as_ref(),
            width,
            height,
            Some(&self.canvases),
            Some(&self.image_cache),
            Some(&overrides),
            Some(self.style_cache.as_ref()),
        )
    }

    /// Lay the page out into a retained scene and report where each live canvas
    /// node landed, so a host can refresh canvas pixels without a full relayout
    /// (A4.7 canvas-only frames).
    pub fn scene_with_canvas_slots(
        &self,
        width: i32,
        height: i32,
    ) -> (Scene, Vec<layout::CanvasPlacement>) {
        self.set_viewport(width, height);
        self.prepare_style_cache(width, height);
        let document = self.document();
        self.preload_page_images_for(&document);
        let sheet = self.filtered_stylesheet(width, height);
        let overrides = self.sample_css_animations(&document);
        layout::render_scene_with_filtered_stylesheet_and_style_cache(
            &document,
            sheet.as_ref(),
            width,
            height,
            Some(&self.canvases),
            Some(&self.image_cache),
            Some(&overrides),
            Some(self.style_cache.as_ref()),
        )
    }

    /// Lay the page out into a retained scene, report each live canvas
    /// placement, and record the input hit-test boxes from the same layout
    /// pass (job 00000968).
    pub fn scene_with_canvas_slots_and_boxes(
        &self,
        width: i32,
        height: i32,
    ) -> (
        Scene,
        Vec<layout::CanvasPlacement>,
        Vec<crate::layout::ElementBox>,
        Document,
    ) {
        use std::sync::atomic::Ordering::Relaxed;
        self.set_viewport(width, height);
        self.prepare_style_cache(width, height);
        let doc_start = Instant::now();
        let document = self.document();
        self.scene_doc_us
            .store(doc_start.elapsed().as_micros() as u64, Relaxed);
        self.preload_page_images_for(&document);
        let sheet = self.filtered_stylesheet(width, height);
        let overrides = self.sample_css_animations(&document);
        let layout_start = Instant::now();
        let (scene, slots, boxes) =
            layout::render_scene_and_boxes_with_filtered_stylesheet_and_style_cache(
                &document,
                sheet.as_ref(),
                width,
                height,
                Some(&self.canvases),
                Some(&self.image_cache),
                Some(&overrides),
                Some(self.style_cache.as_ref()),
            );
        self.scene_layout_us
            .store(layout_start.elapsed().as_micros() as u64, Relaxed);
        (scene, slots, boxes, document)
    }

    /// Like [`Self::scene_with_canvas_slots_and_boxes`], also returning the
    /// scene paints laid out for each out-of-flow positioned element so the
    /// host's SceneCache can drop a hidden layer without relaying out the whole
    /// page (job 00001001).
    pub fn scene_with_positioned_blocks_and_boxes(
        &self,
        width: i32,
        height: i32,
    ) -> (
        Scene,
        Vec<layout::CanvasPlacement>,
        Vec<crate::layout::ElementBox>,
        Document,
        std::collections::HashMap<u64, layout::PositionedRecord>,
    ) {
        use std::sync::atomic::Ordering::Relaxed;
        self.set_viewport(width, height);
        self.prepare_style_cache(width, height);
        let doc_start = Instant::now();
        let document = self.document();
        self.scene_doc_us
            .store(doc_start.elapsed().as_micros() as u64, Relaxed);
        self.preload_page_images_for(&document);
        let sheet = self.filtered_stylesheet(width, height);
        let overrides = self.sample_css_animations(&document);
        let layout_start = Instant::now();
        let (scene, slots, boxes, positioned) =
            layout::render_scene_boxes_and_positioned_blocks_with_filtered_stylesheet_and_style_cache(
                &document,
                sheet.as_ref(),
                width,
                height,
                Some(&self.canvases),
                Some(&self.image_cache),
                Some(&overrides),
                Some(self.style_cache.as_ref()),
            );
        self.scene_layout_us
            .store(layout_start.elapsed().as_micros() as u64, Relaxed);
        (scene, slots, boxes, document, positioned)
    }

    /// Scene build with the per-child layout cache and dirty DOM-node set for
    /// incremental in-flow relayout (job 00001038).
    pub fn scene_with_incremental_cache(
        &self,
        width: i32,
        height: i32,
        child_cache: &mut layout::ChildLayoutCache,
        dirty: Option<&std::collections::HashSet<u64>>,
    ) -> (
        Scene,
        Vec<layout::CanvasPlacement>,
        Vec<crate::layout::ElementBox>,
        Document,
        std::collections::HashMap<u64, layout::PositionedRecord>,
    ) {
        use std::sync::atomic::Ordering::Relaxed;
        self.set_viewport(width, height);
        self.prepare_style_cache(width, height);
        let doc_start = Instant::now();
        let document = self.document();
        self.scene_doc_us
            .store(doc_start.elapsed().as_micros() as u64, Relaxed);
        self.preload_page_images_for(&document);
        let sheet = self.filtered_stylesheet(width, height);
        let overrides = self.sample_css_animations(&document);
        let layout_start = Instant::now();
        let (scene, slots, boxes, positioned) =
            layout::render_scene_boxes_and_positioned_blocks_with_cache(
                &document,
                sheet.as_ref(),
                width,
                height,
                Some(&self.canvases),
                Some(&self.image_cache),
                Some(&overrides),
                Some(self.style_cache.as_ref()),
                Some(child_cache),
                dirty,
            );
        self.scene_layout_us
            .store(layout_start.elapsed().as_micros() as u64, Relaxed);
        (scene, slots, boxes, document, positioned)
    }

    /// The computed `(hidden, out_of_flow)` of the live DOM element `dom_node`
    /// in the current snapshot (job 00001001 incremental scene cache).
    pub(crate) fn element_hidden_and_out_of_flow(
        &self,
        dom_node: u64,
        width: i32,
        height: i32,
    ) -> Option<(bool, bool)> {
        let document = self.document();
        let sheet = self.filtered_stylesheet(width, height);
        layout::element_hidden_and_out_of_flow(&document, sheet.as_ref(), dom_node)
    }

    /// Computed flow facts for live DOM element `dom_node` (job 00001038).
    pub(crate) fn flow_info(
        &self,
        dom_node: u64,
        width: i32,
        height: i32,
    ) -> Option<layout::FlowInfo> {
        let document = self.document();
        let sheet = self.filtered_stylesheet(width, height);
        layout::element_flow_info(&document, sheet.as_ref(), dom_node)
    }

    /// Live DOM node ids from the document root to `dom_node`, inclusive.
    pub(crate) fn dom_node_chain(&self, dom_node: u64) -> Option<Vec<u64>> {
        let document = self.document();
        layout::element_dom_node_chain(&document, dom_node)
    }

    /// Re-lay out only the out-of-flow element `dom_node`'s subtree against
    /// `containing` (job 00001038 incremental scene cache).
    pub(crate) fn relayout_positioned_subtree(
        &self,
        dom_node: u64,
        containing: Option<(i32, i32, i32, Option<i32>)>,
        width: i32,
        height: i32,
    ) -> Option<layout::PositionedSubtree> {
        let document = self.document();
        self.preload_page_images_for(&document);
        let sheet = self.filtered_stylesheet(width, height);
        let overrides = self.sample_css_animations(&document);
        layout::relayout_positioned_subtree(
            &document,
            sheet.as_ref(),
            width,
            height,
            dom_node,
            containing,
            Some(&self.canvases),
            Some(&self.image_cache),
            Some(&overrides),
            Some(self.style_cache.as_ref()),
        )
    }

    /// The containing block `(x, y, width, height)` an absolutely positioned
    /// element `dom_node` uses from its nearest positioned ancestor (job
    /// 00001038 incremental show). `None` falls back to a full rebuild.
    pub(crate) fn absolute_containing_block(
        &self,
        dom_node: u64,
        width: i32,
        height: i32,
    ) -> Option<(i32, i32, i32, Option<i32>)> {
        let document = self.document();
        let sheet = self.filtered_stylesheet(width, height);
        let ancestor = layout::positioned_ancestor_dom_node(&document, sheet.as_ref(), dom_node)?;
        let border_box = self.element_border_box(ancestor, width, height)?;
        layout::positioned_ancestor_containing_block(
            &document,
            sheet.as_ref(),
            ancestor,
            border_box,
        )
    }

    /// The laid-out border box of the live DOM element `dom_node` from the
    /// cached input layout for this viewport (job 00001038 incremental show).
    fn element_border_box(
        &self,
        dom_node: u64,
        width: i32,
        height: i32,
    ) -> Option<(i32, i32, i32, i32)> {
        let cache = self.input_layout.as_ref()?;
        if cache.width != width || cache.height != height {
            return None;
        }
        let path = layout::element_box_path(&cache.document, dom_node)?;
        cache
            .boxes
            .iter()
            .find(|b| b.path == path)
            .map(|b| (b.x, b.y, b.width, b.height))
    }

    /// Adopt the DOM snapshot and hit-test boxes recorded by a scene rebuild
    /// so the next pointer input hits the cache without a second layout pass
    /// (job 00000968).
    pub(crate) fn adopt_input_layout(
        &mut self,
        revision: u64,
        style_generation: u64,
        width: i32,
        height: i32,
        document: Arc<Document>,
        boxes: Arc<Vec<crate::layout::ElementBox>>,
    ) {
        self.input_layout = Some(InputLayoutCache {
            revision,
            style_generation,
            width,
            height,
            document,
            boxes,
        });
    }

    /// Remember which URL this page was loaded from so relative `<img src>`
    /// values fetch against the same origin. `run_page` and
    /// `run_page_scripts` call this; a host or test can set it directly.
    pub fn set_page_url(&self, url: &str) {
        if let Ok(mut slot) = self.page_url.lock() {
            *slot = Some(url.to_string());
        }
    }

    /// The URL the current document was loaded from, if known.
    pub fn loaded_page_url(&self) -> Option<String> {
        self.page_url
            .lock()
            .ok()
            .and_then(|slot| slot.clone())
    }

    /// Fetch and decode this page's `<img src>` images into the shared cache,
    /// advertising the WebP sidecar so icon-set SVGs arrive as decoded rasters.
    pub fn preload_page_images(&self) -> usize {
        if self.loaded_page_url().is_none() {
            return 0;
        }
        let document = self.document();
        self.preload_page_images_for(&document)
    }

    /// Like [`Self::preload_page_images`], reusing a DOM snapshot the caller
    /// already took so a scene rebuild does not snapshot the DOM twice
    /// (job 00000981).
    fn preload_page_images_for(&self, document: &Document) -> usize {
        let Some(url) = self.loaded_page_url() else {
            return 0;
        };
        self.image_cache
            .preload_document(&url, document, &self.network, &self.cookies)
    }

    /// The last scene build's phase timings in microseconds: `(image preload,
    /// document snapshot, layout+scene)` (job 00000981).
    pub fn scene_build_breakdown(&self) -> (u64, u64, u64) {
        use std::sync::atomic::Ordering::Relaxed;
        (
            self.scene_preload_us.load(Relaxed),
            self.scene_doc_us.load(Relaxed),
            self.scene_layout_us.load(Relaxed),
        )
    }

    /// Advance the page's CSS animation timeline to `now_ms` and return the
    /// animation events to dispatch. Bumps the style generation when the
    /// sampled overrides change so the scene cache repaints while an
    /// animation runs.
    fn sync_css_animations_at(
        &self,
        document: &Document,
        now_ms: u64,
    ) -> Vec<(crate::dom::NodeId, &'static str)> {
        let (width, height) = self.viewport();
        let sheet = self.filtered_stylesheet(width, height);
        let key = (
            self.dom.style_revision(),
            self.base_style_generation(),
            width.max(1),
            height.max(1),
        );
        let mut animations = match self.css_animations.lock() {
            Ok(guard) => guard,
            Err(poison) => poison.into_inner(),
        };
        let before = animations.generation();
        let events = animations.sync_at(document, sheet.as_ref(), now_ms, Some(key));
        if animations.generation() != before {
            self.style_generation
                .fetch_add(1, std::sync::atomic::Ordering::Relaxed);
        }
        events
    }

    /// Take animation events sampled during a frame/scene turn so the next
    /// host pump delivers them to DOM and JS listeners in order.
    fn take_pending_animation_events(&self) -> Vec<(crate::dom::NodeId, &'static str)> {
        match self.pending_animation_events.lock() {
            Ok(mut pending) => std::mem::take(&mut *pending),
            Err(poison) => std::mem::take(&mut *poison.into_inner()),
        }
    }

    /// Advance animations to the page clock and snapshot the overrides for a
    /// layout pass.
    fn sample_css_animations(&self, document: &Document) -> crate::anim::AnimationOverrides {
        let events = self.sync_css_animations_at(document, self.clock_now_ms());
        if !events.is_empty() {
            let mut pending = match self.pending_animation_events.lock() {
                Ok(guard) => guard,
                Err(poison) => poison.into_inner(),
            };
            pending.extend(events);
        }
        let animations = match self.css_animations.lock() {
            Ok(guard) => guard,
            Err(poison) => poison.into_inner(),
        };
        animations.overrides().clone()
    }

    /// A scene image node for canvas `canvas_id` scaled into `bounds`, if live.
    pub fn canvas_scene_node(&self, canvas_id: u32, bounds: Rect) -> Option<jawn_ui::Node> {
        self.canvases.scene_node(canvas_id, bounds)
    }

    /// The laid-out document height at a given viewport width.
    pub fn height(&self, width: i32) -> i32 {
        let current = self.viewport();
        self.set_viewport(width, current.1);
        document_height(&self.document(), &self.stylesheet, width)
    }

    /// Set the viewport used by the layout-visible API (A4.3).
    pub fn set_viewport(&self, width: i32, height: i32) {
        if let Ok(mut viewport) = self.viewport.lock() {
            *viewport = (width.max(1), height.max(1));
        }
    }

    pub fn viewport(&self) -> (i32, i32) {
        match self.viewport.lock() {
            Ok(viewport) => *viewport,
            Err(poison) => *poison.into_inner(),
        }
    }

    pub(crate) fn layout_bindings(&self) -> crate::layout_api::LayoutBindings {
        crate::layout_api::LayoutBindings::new(
            self.style_snapshot.clone(),
            self.viewport.clone(),
            self.style_generation.clone(),
        )
        .with_visible(self.visible.clone())
        .with_animations(self.css_animations.clone())
        .with_images(self.image_cache.clone())
        .with_style_cache(self.style_cache.clone())
        .with_base_style_generation(self.base_style_generation.clone())
    }

    /// Set the host's `prefers-reduced-motion` preference. CSS media rules,
    /// CSS animations (manager.css shortens its window effects to 1ms) and
    /// `window.matchMedia` read it; the style generation bumps so cached
    /// layouts and box queries refresh.
    pub fn set_prefers_reduced_motion(&mut self, reduced: bool) {
        if self.stylesheet.reduced_motion == reduced {
            return;
        }
        self.stylesheet.set_reduced_motion(reduced);
        if let Ok(mut snapshot) = self.style_snapshot.lock() {
            snapshot.set_reduced_motion(reduced);
        }
        self.style_generation
            .fetch_add(1, std::sync::atomic::Ordering::Relaxed);
        self.base_style_generation
            .fetch_add(1, std::sync::atomic::Ordering::Relaxed);
    }

    pub fn prefers_reduced_motion(&self) -> bool {
        self.stylesheet.reduced_motion
    }

    /// Re-read `<style>` elements after DOM mutation (drops the old sheet),
    /// reapplying the house user stylesheet when the page policy enabled it.
    pub fn refresh_styles(&mut self) {
        self.refresh_styles_inner(false);
    }

    /// Re-read `<style>` elements with an optional forced parse. An unchanged
    /// stylesheet (same `<style>` text and house-sheet flag) is reused: an
    /// element attribute or CSS custom-property write marks the dirty style flag
    /// but does not need the whole sheet parsed again (A4.7 live companion).
    fn refresh_styles_inner(&mut self, force: bool) {
        let mut css = self.dom.style_text();
        for fragment in self.dynamic_assets.linked_css() {
            css.push_str(fragment);
            css.push('\n');
        }
        if !force && self.style_house == self.house_stylesheet && css == self.style_source {
            return;
        }
        let reduced_motion = self.stylesheet.reduced_motion;
        let mut sheet = StyleSheet::parse_limited(
            &css,
            self.style_policy.max_stylesheet_bytes,
            self.style_policy.max_rules,
            self.style_policy.max_declarations,
        );
        if self.house_stylesheet {
            sheet.apply_house_sheet();
        }
        sheet.set_reduced_motion(reduced_motion);
        self.style_attr_names = sheet.attribute_selector_names();
        self.stylesheet = sheet.clone();
        if let Ok(mut snapshot) = self.style_snapshot.lock() {
            *snapshot = sheet;
        }
        self.style_source = css;
        self.style_house = self.house_stylesheet;
        self.style_generation.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
        self.base_style_generation
            .fetch_add(1, std::sync::atomic::Ordering::Relaxed);
        self.style_parses += 1;
    }

    /// The stylesheet generation (bumped by every real stylesheet parse).
    pub fn style_generation(&self) -> u64 {
        self.style_generation.load(std::sync::atomic::Ordering::Relaxed)
    }

    /// The base-style generation: bumped by a stylesheet parse or reduced-motion
    /// change, not by animation-override frames.
    pub fn base_style_generation(&self) -> u64 {
        self.base_style_generation
            .load(std::sync::atomic::Ordering::Relaxed)
    }

    /// The stylesheet filtered for `width` x `height`, cached until the
    /// stylesheet generation or the viewport changes.
    fn filtered_stylesheet(&self, width: i32, height: i32) -> Arc<StyleSheet> {
        let width = width.max(1);
        let height = height.max(1);
        let generation = self.base_style_generation();
        if let Ok(guard) = self.viewport_sheet.lock() {
            if let Some(cache) = guard.as_ref() {
                if cache.generation == generation
                    && cache.width == width
                    && cache.height == height
                {
                    return cache.sheet.clone();
                }
            }
        }
        let filtered = Arc::new(self.stylesheet.for_viewport(width, height));
        if let Ok(mut guard) = self.viewport_sheet.lock() {
            *guard = Some(ViewportSheetCache {
                generation,
                width,
                height,
                sheet: filtered.clone(),
            });
        }
        filtered
    }

    /// Reset the computed-style cache when the style revision, stylesheet
    /// generation or viewport changed; text-only DOM updates keep its entries.
    /// A style-revision bump caused only by inert attribute writes (`data-*` /
    /// `aria-*` attributes the author sheet never names and the engine's own
    /// style code never reads) also keeps the entries: no computed style can
    /// have changed (job 00001393). A bump caused only by `class` writes keeps
    /// every entry outside the toggled elements' subtrees and their following
    /// siblings' subtrees — the only elements a class change can restyle
    /// (job 00001410).
    fn prepare_style_cache(&self, width: i32, height: i32) {
        let key = (
            self.dom.style_revision(),
            self.base_style_generation(),
            width.max(1),
            height.max(1),
        );
        let records = self.dom.pending_mutations();
        let revision = self.dom.revision();
        if let Ok(mut cache) = self.style_cache.lock() {
            let same_key = cache.key == Some(key);
            let incremental = match (cache.key, cache.revision) {
                (Some(old), Some(old_revision)) => {
                    let same_base = old.1 == key.1 && old.2 == key.2 && old.3 == key.3;
                    let start = cache.mutation_mark.min(records.len());
                    let new_records = records.len() - start;
                    if same_base
                        && new_records > 0
                        && revision.saturating_sub(old_revision) == new_records as u64
                    {
                        Some(&records[start..])
                    } else {
                        None
                    }
                }
                _ => None,
            };
            let keep = same_key
                || incremental
                    .map(|new| {
                        new.iter().all(|record| self.inert_style_attribute(record))
                            || new.iter().all(|record| self.inert_class_write(record))
                    })
                    .unwrap_or(false);
            if same_key || keep {
                cache.prepare_scoped(key, keep, revision, records.len());
                return;
            }
            // Class-toggle scoping (job 00001410): a class write restyles the
            // toggled element's subtree and its following siblings' subtrees;
            // every other element keeps its computed style. `:has()` (an
            // ancestor can start matching) and CSS counters fall back to the
            // full clear, as does any other mutation shape.
            if let Some(new) = incremental {
                if !self.sheet_contains(":has(")
                    && !self.sheet_contains("counter(")
                    && new.iter().all(|record| self.class_attribute_write(record))
                {
                    let mut dropped = std::collections::HashSet::new();
                    for record in new {
                        self.collect_class_toggle_scope(record.target, &mut dropped);
                    }
                    cache.retain_nodes(|node| !dropped.contains(&node));
                    cache.prepare_scoped(key, true, revision, records.len());
                    return;
                }
            }
            cache.prepare_scoped(key, false, revision, records.len());
        }
    }

    /// True when `record` is a `class` attribute write that cannot change any
    /// computed style: every class token it adds or removes is a class the
    /// author sheet never names as `.token`, no attribute selector names
    /// `class` and the sheet has no `:has()` (job 00001410).
    fn inert_class_write(&self, record: &crate::dom::MutationRecord) -> bool {
        if !self.class_attribute_write(record) {
            return false;
        }
        if self.style_attr_names.contains("class") || self.sheet_contains(":has(") {
            return false;
        }
        let old_value = record.old_value.as_deref().unwrap_or("");
        let new_value = self.dom.attr(record.target, "class").unwrap_or("");
        let old_tokens: Vec<&str> = old_value.split_whitespace().collect();
        let new_tokens: Vec<&str> = new_value.split_whitespace().collect();
        old_tokens
            .iter()
            .filter(|token| !new_tokens.contains(token))
            .chain(new_tokens.iter().filter(|token| !old_tokens.contains(token)))
            .all(|token| !self.style_source.contains(&format!(".{token}")))
    }

    /// ASCII case-insensitive substring test over the author stylesheet text
    /// (pseudo-class names are case-insensitive in CSS; job 00001410).
    fn sheet_contains(&self, needle: &str) -> bool {
        let haystack = self.style_source.as_bytes();
        let needle = needle.as_bytes();
        !needle.is_empty()
            && haystack
                .windows(needle.len())
                .any(|window| window.eq_ignore_ascii_case(needle))
    }

    /// True when `record` is a `class` attribute write on an element node.
    fn class_attribute_write(&self, record: &crate::dom::MutationRecord) -> bool {
        record.kind == crate::dom::MutationKind::Attributes
            && self.dom.is_element(record.target)
            && record
                .attribute_name
                .as_deref()
                .map(|name| name.eq_ignore_ascii_case("class"))
                .unwrap_or(false)
    }

    /// Node ids whose cached computed style a class write on `target` can
    /// change: the element's own subtree and the subtrees of its following
    /// siblings (sibling combinators `.a + .b` / `.a ~ .b`; job 00001410).
    fn collect_class_toggle_scope(
        &self,
        target: crate::dom::NodeId,
        dropped: &mut std::collections::HashSet<u64>,
    ) {
        let mut stack = vec![target];
        let mut sibling = self.dom.next_sibling(target);
        while let Some(node) = sibling {
            stack.push(node);
            sibling = self.dom.next_sibling(node);
        }
        while let Some(node) = stack.pop() {
            dropped.insert(node as u64);
            for child in self.dom.children(node) {
                stack.push(*child);
            }
        }
    }

    /// True when `record` is an attribute write that cannot change any computed
    /// style: a `data-*` / `aria-*` attribute (outside the engine's own
    /// `data-jawn*` hooks) that no attribute selector in the parsed stylesheet
    /// names (CSS escapes decoded, so `[data\-mode]` names `data-mode`; job
    /// 00001405, from 00001393).
    fn inert_style_attribute(&self, record: &crate::dom::MutationRecord) -> bool {
        if record.kind != crate::dom::MutationKind::Attributes {
            return false;
        }
        let Some(name) = record.attribute_name.as_deref() else {
            return false;
        };
        let lower = name.to_ascii_lowercase();
        (lower.starts_with("data-") || lower.starts_with("aria-"))
            && !lower.starts_with("data-jawn")
            && !self.style_attr_names.contains(&lower)
    }

    /// Computed-style cache `(hits, misses)` (diagnostics/tests).
    pub fn style_cache_stats(&self) -> (u64, u64) {
        match self.style_cache.lock() {
            Ok(cache) => (cache.hits, cache.misses),
            Err(poison) => {
                let cache = poison.into_inner();
                (cache.hits, cache.misses)
            }
        }
    }

    /// Microseconds spent in the computed-style cascade so far
    /// (diagnostics/tests; job 00000981).
    pub fn style_cache_miss_us(&self) -> u64 {
        match self.style_cache.lock() {
            Ok(cache) => cache.miss_us,
            Err(poison) => poison.into_inner().miss_us,
        }
    }

    /// Full-document CSS animation discovery passes run (diagnostics/tests).
    pub fn animation_discoveries(&self) -> usize {
        match self.css_animations.lock() {
            Ok(animations) => animations.discovery_count(),
            Err(poison) => poison.into_inner().discovery_count(),
        }
    }

    /// How many stylesheet parses `refresh_styles` has run (diagnostics/tests).
    pub fn style_parse_count(&self) -> usize {
        self.style_parses
    }

    /// Apply the house policy to the page: cookie/storage rules, timer budget
    /// and the house user stylesheet. Install host functions afterwards.
    pub fn apply_policy(&mut self, policy: &PagePolicy) {
        self.cookies.set_policy(policy.cookies.clone());
        self.storage.set_policy(policy.storage.clone());
        // IndexedDB is persistent storage (A4.12): the house storage policy
        // gates it too, so an ephemeral/strict profile or an origin outside
        // the allowlist keeps the policy refusal on both the sync helper and
        // the asynchronous `indexedDB` shim.
        self.indexeddb.set_policy(indexeddb::IndexedDbPolicy {
            allow_persistent: policy.storage.allow_local,
            allowed_origins: policy.storage.allowed_origins.clone(),
        });
        self.timers.set_max_timers(policy.max_timers);
        self.dom.set_max_nodes(policy.max_dom_nodes);
        self.style_policy = policy.styles.clone();
        self.jquery_policy = policy.jquery.clone();
        self.network.set_max_response_bytes(policy.max_response_bytes);
        self.permission_policy = match policy.trust {
            PageTrust::FirstParty => PermissionPolicy::first_party(),
            PageTrust::Untrusted => PermissionPolicy::house_untrusted(),
        };
        self.sandbox.set_profile(match policy.trust {
            PageTrust::FirstParty => SandboxProfile::first_party(),
            PageTrust::Untrusted => SandboxProfile::untrusted(),
        });
        self.console = ConsoleLog::with_limits(
            policy.console_entries,
            policy.console_message_bytes,
            policy.console_messages,
        );
        self.house_stylesheet = policy.house_stylesheet;
        self.refresh_styles_inner(true);
    }

    /// Whether the house user stylesheet is applied to this page.
    pub fn house_stylesheet_enabled(&self) -> bool {
        self.house_stylesheet
    }

    /// Whether `$`/`jQuery` installs for a page at `url` under this page's policy.
    pub fn jquery_enabled(&self, url: &str) -> bool {
        self.jquery_policy.allows_origin(url)
    }

    /// The native jQuery capability report for diagnostics, including whether
    /// the policy enables the surface for `url`.
    pub fn jquery_capability_report(&self, url: &str) -> String {
        dom_bindings::jquery_capability_report(self.jquery_policy.allows_origin(url))
    }

    /// Drain the page console log for the house log.
    pub fn take_console(&self) -> Vec<ConsoleEntry> {
        self.console.take()
    }

    pub fn console_log(&self) -> &ConsoleLog {
        &self.console
    }

    /// Install the host's privacy filter (applied before console lines are stored).
    pub fn set_console_privacy_filter(&self, filter: PrivacyFilter) {
        self.console.set_filter(filter);
    }

    /// Consume the DOM's style/layout invalidation flags.
    pub fn take_invalidation(&mut self) -> Invalidation {
        self.dom.take_invalidation()
    }

    pub fn is_dirty(&self) -> bool {
        self.dom.is_dirty() || self.canvases.take_dirty()
    }

    pub fn revision(&self) -> u64 {
        self.dom.revision()
    }

    /// The contents of executable classic inline `<script>` elements in
    /// document order.
    pub fn scripts(&self) -> Vec<String> {
        crate::scripts::collect_inline_scripts(&self.document())
    }

    /// Evaluate the page's `<script>` elements in document order through the
    /// runtime seam, draining promise jobs after each script.
    pub fn run_scripts(&self, runtime: &mut dyn JsRuntime) -> Result<(), JsError> {
        for script in self.scripts() {
            if !self.csp.allows_inline_script_with(None, &script) {
                continue;
            }
            let outcome = crate::containment::contain_js(&self.crashes, "script", || {
                runtime.eval(&script).and_then(|_| runtime.drain_jobs())
            })?;
            outcome?;
        }
        Ok(())
    }

    /// Register the page's storage and cookie host functions for `url`.
    pub fn install_storage_host_functions(
        &self,
        url: &str,
        runtime: &mut dyn JsRuntime,
    ) -> Result<(), JsError> {
        let origin = origin_of(url)
            .ok_or_else(|| JsError::new(format!("invalid page URL: {url}")))?;
        self.storage.install_host_functions(&origin, runtime)?;
        self.cookies.install_host_functions(url, runtime)
    }

    /// Persist this page's persistent cookies and local storage to a profile
    /// file (session cookies and session storage stay per-session).
    pub fn save_profile(&self, path: impl AsRef<std::path::Path>) -> std::io::Result<()> {
        save_profile(path, &self.cookies, &self.storage, current_unix_seconds())
    }

    /// Load a profile file into this page; a corrupt file leaves the live
    /// cookies and local storage unchanged.
    pub fn load_profile(&self, path: impl AsRef<std::path::Path>) -> std::io::Result<()> {
        load_profile(path, &self.cookies, &self.storage, current_unix_seconds())
    }

    /// Save one aggregate profile bundle directory: cookies/localStorage,
    /// IndexedDB, Cache Storage and download history.
    pub fn save_profile_bundle(
        &self,
        dir: impl AsRef<std::path::Path>,
    ) -> std::io::Result<ProfileBundleCounts> {
        let dir = dir.as_ref();
        std::fs::create_dir_all(dir)?;
        let now = current_unix_seconds();
        let profile = Profile::capture(&self.cookies, &self.storage, now);
        save_profile(dir.join("profile.bin"), &self.cookies, &self.storage, now)?;
        let indexeddb = self.indexeddb.save_to_path(dir.join("indexeddb.bin"))?;
        let cache_storage = self
            .cache_storage
            .save_to_path(dir.join("cache_storage.bin"))?;
        let downloads = self.downloads.save_to_path(dir.join("downloads.bin"))?;
        Ok(ProfileBundleCounts {
            cookies: profile.cookies.len(),
            local_origins: profile.local.len(),
            indexeddb,
            cache_storage,
            downloads,
        })
    }

    /// Load an aggregate profile bundle directory saved by
    /// `save_profile_bundle`; each component validates its own file first.
    pub fn load_profile_bundle(
        &self,
        dir: impl AsRef<std::path::Path>,
    ) -> std::io::Result<ProfileBundleCounts> {
        let dir = dir.as_ref();
        let now = current_unix_seconds();
        let profile = Profile::load_from_path(dir.join("profile.bin"))?;
        let indexeddb = self.indexeddb.load_from_path(dir.join("indexeddb.bin"))?;
        let cache_storage = self
            .cache_storage
            .load_from_path(dir.join("cache_storage.bin"))?;
        let downloads = self.downloads.load_from_path(dir.join("downloads.bin"))?;
        let cookies = profile.cookies.len();
        let local_origins = profile.local.len();
        profile.apply(&self.cookies, &self.storage, now);
        Ok(ProfileBundleCounts {
            cookies,
            local_origins,
            indexeddb,
            cache_storage,
            downloads,
        })
    }

    /// The page's accessibility tree (roles, names, states and children).
    pub fn accessibility_tree(&self) -> AccessibilityNode {
        build_accessibility_tree(&self.dom)
    }

    /// Record a fetched response in the page's download manager.
    pub fn record_download(&self, url: &str, response: &HttpResponse) -> DownloadId {
        self.downloads.record(url, response)
    }

    /// Persist the page's download history to a file atomically.
    pub fn save_downloads(&self, path: impl AsRef<std::path::Path>) -> std::io::Result<usize> {
        self.downloads.save_to_path(path)
    }

    /// Load a download-history file; a corrupt file leaves the history unchanged.
    pub fn load_downloads(&self, path: impl AsRef<std::path::Path>) -> std::io::Result<usize> {
        self.downloads.load_from_path(path)
    }

    /// Fetch `url` and record the response as a download.
    pub fn download_url(&self, url: &str, init: &RequestInit) -> Result<DownloadId, NetError> {
        let now = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .map(|elapsed| elapsed.as_secs())
            .unwrap_or(0);
        let response = self.network.fetch(url, url, init, &self.cookies, now)?;
        Ok(self.downloads.record(url, &response))
    }

    /// Register the page's fetch host functions for `url`.
    pub fn install_network_host_functions(
        &self,
        url: &str,
        runtime: &mut dyn JsRuntime,
    ) -> Result<(), JsError> {
        self.network
            .install_host_functions(url, &self.cookies, runtime)
    }

    /// Register the page's `XMLHttpRequest` host functions for `url`.
    pub fn install_xhr_host_functions(
        &self,
        url: &str,
        runtime: &mut dyn JsRuntime,
    ) -> Result<(), JsError> {
        self.xhr.configure(&self.network, &self.cookies, url);
        self.xhr.install_host_functions(runtime)
    }

    /// Register the page's `WebSocket` host functions for `url`.
    pub fn install_websocket_host_functions(
        &self,
        url: &str,
        runtime: &mut dyn JsRuntime,
    ) -> Result<(), JsError> {
        self.websockets.configure(url);
        self.websockets.set_cookie_jar(&self.cookies);
        self.websockets.install_host_functions(runtime)
    }

    /// Register the page's IndexedDB host functions for `url`'s origin.
    pub fn install_indexeddb_host_functions(
        &self,
        url: &str,
        runtime: &mut dyn JsRuntime,
    ) -> Result<(), JsError> {
        let origin = origin_of(url)
            .ok_or_else(|| JsError::new(format!("invalid page URL: {url}")))?;
        self.indexeddb.install_host_functions(&origin, runtime)
    }

    /// Persist the page's IndexedDB databases to a file atomically.
    pub fn save_indexeddb(&self, path: impl AsRef<std::path::Path>) -> std::io::Result<usize> {
        self.indexeddb.save_to_path(path)
    }

    /// Load an IndexedDB file into the page; a corrupt file leaves it unchanged.
    pub fn load_indexeddb(&self, path: impl AsRef<std::path::Path>) -> std::io::Result<usize> {
        self.indexeddb.load_from_path(path)
    }

    /// Register the page's Cache Storage host functions for `url`'s origin.
    pub fn install_cache_storage_host_functions(
        &self,
        url: &str,
        runtime: &mut dyn JsRuntime,
    ) -> Result<(), JsError> {
        let origin = origin_of(url)
            .ok_or_else(|| JsError::new(format!("invalid page URL: {url}")))?;
        self.cache_storage.install_host_functions(&origin, runtime)
    }

    /// Register the page's `navigator.serviceWorker` guard for `url`.
    pub fn install_service_worker_host_functions(
        &self,
        url: &str,
        runtime: &mut dyn JsRuntime,
    ) -> Result<(), JsError> {
        self.service_workers.install_host_functions(url, runtime)
    }

    /// Register the page's WebAuthn host functions for `url`.
    pub fn install_webauthn_host_functions(
        &self,
        url: &str,
        runtime: &mut dyn JsRuntime,
    ) -> Result<(), JsError> {
        let origin = origin_of(url)
            .ok_or_else(|| JsError::new(format!("invalid page URL: {url}")))?;
        self.webauthn.install_host_functions(&origin, url, runtime)
    }

    /// Register the page's HTML media element host functions.
    pub fn install_media_host_functions(
        &self,
        runtime: &mut dyn JsRuntime,
    ) -> Result<(), JsError> {
        self.media.install_host_functions(runtime)
    }

    /// Register the page's WebAudio graph host functions.
    pub fn install_web_audio_host_functions(
        &self,
        runtime: &mut dyn JsRuntime,
    ) -> Result<(), JsError> {
        self.audio.install_host_functions(runtime)
    }

    /// Register the page's canvas 2D host functions.
    pub fn install_canvas_host_functions(
        &self,
        runtime: &mut dyn JsRuntime,
    ) -> Result<(), JsError> {
        self.canvases.install_host_functions(runtime)
    }

    /// Register the page's `Image` and bitmap `drawImage` host functions and
    /// the small Date local-time compatibility shim pages like the Guide
    /// companion rely on under `jawnjs`.
    pub fn install_image_host_functions(
        &self,
        url: &str,
        runtime: &mut dyn JsRuntime,
    ) -> Result<(), JsError> {
        let offset = local_offset_minutes(self.clock.now_ms());
        runtime.eval(&DATE_COMPAT_JS.replace(
            "__JAWN_LOCAL_OFFSET_MINUTES__",
            &offset.to_string(),
        ))?;
        self.images
            .install_host_functions(runtime, url, &self.network, &self.cookies, Some(&self.canvases))
    }

    /// Register the page's non-DOS WebGL shim host functions.
    pub fn install_webgl_host_functions(
        &self,
        runtime: &mut dyn JsRuntime,
    ) -> Result<(), JsError> {
        self.webgl.install_host_functions(runtime)
    }

    /// Register the page's RTC and capture host functions.
    pub fn install_rtc_host_functions(
        &self,
        runtime: &mut dyn JsRuntime,
    ) -> Result<(), JsError> {
        self.rtc.install_host_functions(runtime)
    }

    /// Register the page's RTC and capture host functions for `url` with the
    /// host capture grant wired to the permission broker: `getUserMedia` asks
    /// for Camera/Microphone and `getDisplayMedia` for DisplayCapture per
    /// origin, so an untrusted origin rejects with `NotAllowedError` and a
    /// granted origin gets a `MediaStream` backed by the capture seam.
    pub fn install_rtc_host_functions_for(
        &self,
        url: &str,
        runtime: &mut dyn JsRuntime,
    ) -> Result<(), JsError> {
        let origin = origin_of(url)
            .ok_or_else(|| JsError::new(format!("invalid page URL: {url}")))?;
        let grant = crate::permissions::PermissionCaptureGrant::new(
            &origin,
            self.permission_policy.clone(),
            self.permissions.clone(),
            self.clock.clone(),
        );
        self.rtc.install_host_functions_with_grant(
            runtime,
            Some(Arc::new(grant) as Arc<dyn crate::rtc::CaptureGrant>),
        )
    }

    /// Register the page's trust-policy host functions for `url`.
    pub fn install_trust_host_functions(
        &self,
        url: &str,
        runtime: &mut dyn JsRuntime,
    ) -> Result<(), JsError> {
        self.network.trust().install_host_functions(url, runtime)
    }

    /// Register the page's clipboard host functions.
    pub fn install_clipboard_host_functions(
        &self,
        runtime: &mut dyn JsRuntime,
    ) -> Result<(), JsError> {
        self.clipboard.install_host_functions(runtime)
    }

    /// Set the permission policy applied to page permission requests.
    pub fn set_permission_policy(&mut self, policy: PermissionPolicy) {
        self.permission_policy = policy;
    }

    pub fn permission_policy(&self) -> &PermissionPolicy {
        &self.permission_policy
    }

    /// Register the page's permission host functions for `url` and evaluate
    /// `JAWNOS_PERMISSIONS_SHIM_JS`.
    pub fn install_permission_host_functions(
        &self,
        url: &str,
        runtime: &mut dyn JsRuntime,
    ) -> Result<(), JsError> {
        let origin = origin_of(url)
            .ok_or_else(|| JsError::new(format!("invalid page URL: {url}")))?;
        self.permissions
            .install_host_functions(&origin, &self.permission_policy, &self.clock, runtime)
    }

    /// Expire timed-out permission prompts at the house clock; each expired
    /// prompt is recorded as a denied request.
    pub fn expire_permission_prompts(&self) -> Vec<PermissionPrompt> {
        self.permissions.expire_prompts(self.clock.now_ms())
    }

    /// Answer a pending permission prompt on the page's broker at the house
    /// clock.
    pub fn answer_permission_prompt(
        &self,
        id: u64,
        decision: PermissionDecision,
    ) -> Result<(String, Permission), PermissionError> {
        self.permissions.answer_prompt(id, decision, self.clock.now_ms())
    }

    /// Replace the page's sandbox profile and clear pending violations.
    pub fn set_sandbox_profile(&self, profile: SandboxProfile) {
        self.sandbox.set_profile(profile);
    }

    pub fn sandbox_profile(&self) -> SandboxProfile {
        self.sandbox.profile()
    }

    /// Pending sandbox refusals recorded by page host checks.
    pub fn sandbox_violations(&self) -> Vec<SandboxViolation> {
        self.sandbox.violations()
    }

    pub fn take_sandbox_violations(&self) -> Vec<SandboxViolation> {
        self.sandbox.take_violations()
    }

    /// Register the page's sandbox host functions and evaluate
    /// `JAWNOS_SANDBOX_SHIM_JS`.
    pub fn install_sandbox_host_functions(
        &self,
        runtime: &mut dyn JsRuntime,
    ) -> Result<(), JsError> {
        self.sandbox.install_host_functions(runtime)
    }

    /// Register the page's session-history host functions for `url`.
    pub fn install_history_host_functions(
        &self,
        url: &str,
        runtime: &mut dyn JsRuntime,
    ) -> Result<(), JsError> {
        self.history.install_host_functions(url, runtime)
    }

    /// Register the `URL`/`URLSearchParams` host functions and shim.
    pub fn install_url_host_functions(
        &self,
        runtime: &mut dyn JsRuntime,
    ) -> Result<(), JsError> {
        crate::url_api::install_host_functions(runtime)
    }

    /// Register the base64 and `TextEncoder`/`TextDecoder` host functions and shim.
    pub fn install_encoding_host_functions(
        &self,
        runtime: &mut dyn JsRuntime,
    ) -> Result<(), JsError> {
        crate::encoding::install_host_functions(runtime)
    }

    /// Drive the page's async work for one host-loop turn: stream queued XHR
    /// chunks, poll WebSocket events, fire due timers and animation frames,
    /// then drain promise jobs.
    pub fn pump_async(
        &mut self,
        runtime: &mut dyn JsRuntime,
        chunk_bytes: usize,
    ) -> Result<usize, JsError> {
        let now_ms = self.timers.now();
        self.pump_async_at(runtime, chunk_bytes, now_ms)
    }

    /// Drive one host-loop turn at an explicit monotonic time so a test or
    /// host loop can sleep to `next_wakeup_ms()` with zero frames when idle.
    pub fn pump_async_at(
        &mut self,
        runtime: &mut dyn JsRuntime,
        chunk_bytes: usize,
        now_ms: u64,
    ) -> Result<usize, JsError> {
        self.pump_async_at_timed(runtime, chunk_bytes, now_ms)
            .map(|(events, _)| events)
    }

    /// Drive one host-loop turn at an explicit monotonic time and report the
    /// per-phase timings (job 00000946). `pump_async_at` is the untimed
    /// wrapper every existing caller keeps using.
    pub fn pump_async_at_timed(
        &mut self,
        runtime: &mut dyn JsRuntime,
        chunk_bytes: usize,
        now_ms: u64,
    ) -> Result<(usize, PumpProfile), JsError> {
        self.pump_async_at_with_budget(runtime, chunk_bytes, now_ms, usize::MAX)
    }

    /// Cooperatively sliced pump turn (job 00000947): fire at most
    /// `max_callbacks` due timer/rAF callbacks, leaving the rest queued so a
    /// host worker can service input between slices.
    pub fn pump_async_at_sliced(
        &mut self,
        runtime: &mut dyn JsRuntime,
        chunk_bytes: usize,
        now_ms: u64,
        max_callbacks: usize,
    ) -> Result<usize, JsError> {
        self.pump_async_at_with_budget(runtime, chunk_bytes, now_ms, max_callbacks)
            .map(|(events, _)| events)
    }

    pub(crate) fn pump_async_at_with_budget(
        &mut self,
        runtime: &mut dyn JsRuntime,
        chunk_bytes: usize,
        now_ms: u64,
        max_callbacks: usize,
    ) -> Result<(usize, PumpProfile), JsError> {
        let turn_start = Instant::now();
        let mut profile = PumpProfile::default();
        /* Advance the CSS animation timeline first: sampling runs no page
           script, and its events are dispatched below once the DOM host slot
           is linked so JS listeners see the live DOM. */
        let animation_start = Instant::now();
        let animation_events = {
            let mut events = self.take_pending_animation_events();
            let document = self.document();
            events.extend(self.sync_css_animations_at(&document, now_ms));
            events
        };
        /* Timers, animation frames and promise jobs run page script that may
           touch the DOM, so keep the DOM host slot linked for the turn. */
        let slot = self.dom_slot.clone();
        let _link = slot.as_ref().map(|slot| slot.link(&mut self.dom));
        for (target, kind) in animation_events {
            let event = self.dom.dispatch_event(
                target,
                crate::events::Event::new(kind).with_bubbles(true),
            );
            if let Err(message) = crate::dom_bindings::forward_event_to_js(runtime, target, &event)
            {
                self.crashes.record("animation", message);
            }
        }
        profile.animation_us = animation_start.elapsed().as_micros() as u64;
        // Page-callback JS errors (a throwing timer/XHR/raf/job) are collected
        // with their source label and contained per turn instead of propagating
        // through `?` on the first failure, which aborted the turn and dropped
        // sibling due callbacks already dequeued by `take_due` (job 00000294).
        let mut pump_errors: Vec<String> = Vec::new();
        let xhr_start = Instant::now();
        let xhr_events = match crate::containment::contain("xhr", || {
            self.xhr.pump(runtime, chunk_bytes)
        }) {
            Ok(Ok(events)) => events,
            Ok(Err(error)) => {
                pump_errors.push(format!("[xhr] {}", pump_error_text(&error)));
                0
            }
            Err(message) => {
                self.crashes.record("xhr", message);
                0
            }
        };
        profile.xhr_us = xhr_start.elapsed().as_micros() as u64;
        profile.xhr_events = xhr_events as u32;
        let websocket_start = Instant::now();
        let websocket_events = match crate::containment::contain("websocket", || {
            self.websockets.pump(runtime, 64)
        }) {
            Ok(Ok(events)) => events,
            Ok(Err(error)) => {
                pump_errors.push(format!("[websocket] {}", pump_error_text(&error)));
                0
            }
            Err(message) => {
                self.crashes.record("websocket", message);
                0
            }
        };
        profile.websocket_us = websocket_start.elapsed().as_micros() as u64;
        profile.websocket_events = websocket_events as u32;
        self.timers.set_now(now_ms);
        let mut timer_events = 0usize;
        let mut budget = max_callbacks;
        let timers_start = Instant::now();
        for id in self.timers.take_due_limited(now_ms, budget) {
            budget = budget.saturating_sub(1);
            let interval = self.timers.interval_ms(id);
            let interval_ms = interval.unwrap_or(0) as u32;
            let timer_start = Instant::now();
            if let Some(flag) = &self.raf_active {
                flag.store(true, std::sync::atomic::Ordering::SeqCst);
            }
            let outcome = crate::containment::contain("timer", || {
                runtime.call_global("__jawn_timer_due", &[JsValue::Number(id as f64)])
            });
            if let Some(flag) = &self.raf_active {
                flag.store(false, std::sync::atomic::Ordering::SeqCst);
            }
            let took_us = timer_start.elapsed().as_micros() as u64;
            if took_us > profile.slow_timer_us {
                profile.slow_timer_us = took_us;
                profile.slow_timer_id = id as u32;
                profile.slow_timer_interval_ms = interval_ms;
            }
            let interrupted = runtime
                .interrupt_handle()
                .map(|handle| handle.load(std::sync::atomic::Ordering::SeqCst))
                .unwrap_or(false);
            if interrupted && matches!(&outcome, Ok(Err(_)) | Err(_)) {
                if let Some(handle) = runtime.interrupt_handle() {
                    handle.store(false, std::sync::atomic::Ordering::SeqCst);
                }
                if interval.is_none() {
                    let _ = self.timers.set_timer(id, 0, false);
                }
                break;
            }
            if interval.is_none() {
                let _ = runtime.call_global(
                    "__jawn_timer_complete",
                    &[JsValue::Number(id as f64)],
                );
            }
            match outcome {
                Ok(Ok(_)) => {
                    timer_events += 1;
                    profile.timers_fired += 1;
                }
                Ok(Err(error)) => {
                    pump_errors.push(format!("[timer id={:?}] {}", id, pump_error_text(&error)));
                }
                Err(message) => {
                    self.crashes.record("timer", message);
                }
            }
        }
        profile.timers_us = timers_start.elapsed().as_micros() as u64;
        let raf_start = Instant::now();
        for id in self.timers.take_animation_frames_limited(budget) {
            budget = budget.saturating_sub(1);
            let pending_before = self.timers.pending_raf_count();
            if let Some(flag) = &self.raf_active {
                flag.store(true, std::sync::atomic::Ordering::SeqCst);
            }
            let outcome = crate::containment::contain("raf", || {
                runtime.call_global(
                    "__jawn_raf_due",
                    &[JsValue::Number(id as f64), JsValue::Number(now_ms as f64)],
                )
            });
            if let Some(flag) = &self.raf_active {
                flag.store(false, std::sync::atomic::Ordering::SeqCst);
            }
            match outcome {
                Ok(Ok(_)) => {
                    timer_events += 1;
                    profile.raf_fired += 1;
                }
                Ok(Err(error)) => {
                    let interrupted = runtime
                        .interrupt_handle()
                        .map(|handle| handle.load(std::sync::atomic::Ordering::SeqCst))
                        .unwrap_or(false);
                    if interrupted {
                        if let Some(handle) = runtime.interrupt_handle() {
                            handle.store(false, std::sync::atomic::Ordering::SeqCst);
                        }
                        profile.preempted_raf = id as u32;
                        let pending_after = self.timers.pending_raf_count();
                        if pending_after > pending_before {
                            // The callback scheduled its next frame before being
                            // interrupted (screensaver-style): drop the stale entry.
                            let _ = runtime.call_global(
                                "__jawn_raf_forget",
                                &[JsValue::Number(id as f64)],
                            );
                        } else {
                            // It reschedules after painting: re-arm the same
                            // callback so the animation resumes next frame.
                            self.timers.request_animation_frame(id);
                        }
                        break;
                    }
                    let _ = runtime.call_global(
                        "__jawn_raf_forget",
                        &[JsValue::Number(id as f64)],
                    );
                    pump_errors.push(format!("[raf id={:?}] {}", id, pump_error_text(&error)));
                }
                Err(message) => {
                    self.crashes.record("raf", message);
                }
            }
        }
        profile.raf_us = raf_start.elapsed().as_micros() as u64;
        let jobs_start = Instant::now();
        match crate::containment::contain("jobs", || runtime.drain_jobs()) {
            Ok(Ok(_)) => {}
            Ok(Err(error)) => {
                pump_errors.push(format!("[jobs] {}", pump_error_text(&error)));
            }
            Err(message) => {
                self.crashes.record("jobs", message);
            }
        }
        profile.jobs_us = jobs_start.elapsed().as_micros() as u64;
        /* Timers, animation frames and promise jobs leave temporary objects
           behind (a frame's styles, paths and arrays). Give the backend a
           turn-boundary collection point when no turn-local value is live on a
           Rust frame, so a long-lived page (the Guide companion's paint loop)
           does not walk into the runtime heap budget. The jawnjs backend
           throttles the expensive full mark/sweep to heap growth, elapsed time
           and near-cap pressure (job 00000397); explicit teardown and
           worker/safepoint GC stay full. */
        let gc_start = Instant::now();
        let _ = runtime.collect_garbage_turn(now_ms);
        profile.gc_us = gc_start.elapsed().as_micros() as u64;
        profile.total_us = turn_start.elapsed().as_micros() as u64;
        // Return the labelled callback error only after the whole turn ran, so
        // the host bin keeps logging `jawn-web: pump: ...` while sibling timers,
        // later XHR/WS events and turn-end GC were not starved. A caught
        // host-shim panic (Err arm above) is the only thing recorded as a crash
        // that may ask for a view reload; a page script throw is contained.
        if !pump_errors.is_empty() {
            return Err(JsError::new(pump_errors.join("; ")));
        }
        Ok((xhr_events + websocket_events + timer_events, profile))
    }

    /// Install the timer and animation-frame host functions/shim for `now_ms`.
    pub fn install_timer_host_functions(
        &self,
        runtime: &mut dyn JsRuntime,
        now_ms: u64,
    ) -> Result<(), JsError> {
        self.timers.set_now(now_ms);
        crate::timers::install_host_functions(&self.timers, &self.clock, runtime)
    }

    /// Fix the page's `Date` clock at `epoch_ms` for deterministic tests;
    /// `None` restores wall time.
    pub fn set_clock_fixed_ms(&self, epoch_ms: Option<u64>) {
        self.clock.set_fixed_ms(epoch_ms);
    }

    /// Move the page's clock forward/back by `delta_ms` (host control).
    pub fn advance_clock_ms(&self, delta_ms: i64) {
        self.clock.advance_ms(delta_ms);
    }

    pub fn clock_now_ms(&self) -> u64 {
        self.clock.now_ms()
    }

    /// Install the unhandled-rejection host function and microtask shim.
    pub fn install_rejection_host_functions(
        &self,
        runtime: &mut dyn JsRuntime,
    ) -> Result<(), JsError> {
        crate::rejections::install_host_functions(&self.rejections, runtime)
    }

    pub fn take_rejections(&self) -> Vec<Rejection> {
        self.rejections.take()
    }

    /// Drain the contained crash reports for the host log (A4.5).
    pub fn take_crashes(&self) -> Vec<CrashReport> {
        self.crashes.take()
    }

    pub fn crash_count(&self) -> usize {
        self.crashes.len()
    }

    /// Whether a script/event/timer panic was contained since the last clear.
    pub fn needs_reload(&self) -> bool {
        self.crashes.needs_reload()
    }

    pub fn clear_crashes(&self) {
        self.crashes.clear();
    }

    pub fn rejection_count(&self) -> usize {
        self.rejections.pending_count()
    }

    /// The console lines for unhandled rejections not yet drained.
    pub fn rejection_console_lines(&self) -> Vec<String> {
        self.rejections.console_lines()
    }

    /// Suspend/resume timers and animation frames for a hidden or occluded
    /// view (from the compositor's real scene stack).
    pub fn set_visible(&self, visible: bool) {
        self.timers.set_visible(visible);
        self.visible
            .store(visible, std::sync::atomic::Ordering::Relaxed);
    }

    /// Whether the view is visible (for `document.hidden`/`visibilityState`).
    pub fn visible_flag(&self) -> Arc<std::sync::atomic::AtomicBool> {
        self.visible.clone()
    }

    pub fn is_visible(&self) -> bool {
        self.timers.is_visible()
    }

    /// Whether the page has async I/O the host loop must keep draining: queued
    /// or streaming XHR, or a connecting, open or closing WebSocket.
    pub fn has_pending_async(&self) -> bool {
        self.xhr.has_pending()
            || self.websockets.needs_immediate_pump()
            || self.websockets.has_open_socket()
    }

    /// Whether an XMLHttpRequest is queued or still streaming. The render
    /// settle loop drains these replies after its deadline; an open WebSocket
    /// does not keep it waiting (a live page's socket never closes).
    pub fn has_pending_xhr(&self) -> bool {
        self.xhr.has_pending()
    }

    /// The next monotonic deadline the host loop must wake for, or `None` when
    /// the page is idle/hidden and can sleep with zero frames.
    ///
    /// A live socket or an in-flight XHR makes the page active: the loop wakes
    /// immediately for queued/streaming XHR or socket connect/close work, and
    /// polls background fetches and open sockets every `ASYNC_POLL_MS` so
    /// incoming messages reach the page without a timer. A hidden page sleeps
    /// until its next timer so an occluded view costs no wakeups.
    pub fn next_wakeup_ms(&self) -> Option<u64> {
        let timer = self.timers.next_deadline();
        if !self.is_visible() {
            return timer;
        }
        let animation = self
            .css_animations
            .lock()
            .ok()
            .and_then(|animations| animations.next_frame_ms());
        let immediate = self.xhr.needs_immediate_pump()
            || self.websockets.needs_immediate_pump();
        let async_poll = self.xhr.needs_async_poll() || self.websockets.has_open_socket();
        let deadline = if immediate || async_poll {
            let now = self.timers.now();
            let poll = if immediate {
                now
            } else {
                now.saturating_add(ASYNC_POLL_MS)
            };
            Some(timer.map_or(poll, |deadline| deadline.min(poll)))
        } else {
            timer
        };
        match (deadline, animation) {
            (Some(deadline), Some(animation)) => Some(deadline.min(animation)),
            (Some(deadline), None) => Some(deadline),
            (None, Some(animation)) => Some(animation),
            (None, None) => None,
        }
    }

    pub fn has_animation_frames(&self) -> bool {
        self.timers.has_animation_frames()
    }

    /// Install storage/cookie/fetch/XHR/WebSocket host functions for `url`,
    /// then evaluate the page's scripts against them.
    pub fn run_scripts_for_url(
        &self,
        url: &str,
        runtime: &mut dyn JsRuntime,
    ) -> Result<(), JsError> {
        self.install_storage_host_functions(url, runtime)?;
        self.install_network_host_functions(url, runtime)?;
        self.install_xhr_host_functions(url, runtime)?;
        self.install_websocket_host_functions(url, runtime)?;
        self.install_indexeddb_host_functions(url, runtime)?;
        self.install_cache_storage_host_functions(url, runtime)?;
        self.install_service_worker_host_functions(url, runtime)?;
        self.install_webauthn_host_functions(url, runtime)?;
        self.install_media_host_functions(runtime)?;
        self.install_web_audio_host_functions(runtime)?;
        self.install_canvas_host_functions(runtime)?;
        self.install_image_host_functions(url, runtime)?;
        self.install_webgl_host_functions(runtime)?;
        self.install_rtc_host_functions_for(url, runtime)?;
        self.install_trust_host_functions(url, runtime)?;
        self.install_history_host_functions(url, runtime)?;
        self.install_clipboard_host_functions(runtime)?;
        self.install_url_host_functions(runtime)?;
        self.install_encoding_host_functions(runtime)?;
        self.install_permission_host_functions(url, runtime)?;
        self.install_sandbox_host_functions(runtime)?;
        self.run_scripts(runtime)
    }

    /// Install the typed route bridge (host function + `jawnos.route` shim)
    /// on the runtime.
    pub fn install_route_bridge<T: RouteTransport + Send + 'static>(
        &self,
        runtime: &mut dyn JsRuntime,
        transport: T,
    ) -> Result<(), JsError> {
        RouteBridge::new(transport).install(runtime)
    }

    /// Install the route bridge only when the policy allows the house
    /// capability; untrusted page script gets a refusal at the host boundary.
    pub fn install_route_bridge_with_policy<T: RouteTransport + Send + 'static>(
        &self,
        runtime: &mut dyn JsRuntime,
        policy: &PagePolicy,
        transport: T,
    ) -> Result<(), JsError> {
        if !policy.allows_route_bridge() {
            return Err(JsError::new(
                "route bridge is refused for untrusted page content",
            ));
        }
        RouteBridge::new(transport).install(runtime)
    }

    /// Load and run the page's scripts under the house script policy and
    /// return a per-script report. Failures are contained, never fatal.
    pub fn run_page_scripts(
        &self,
        url: &str,
        runtime: &mut dyn JsRuntime,
        policy: &ScriptPolicy,
        now: u64,
    ) -> ScriptReport {
        self.set_page_url(url);
        crate::scripts::run_document_scripts(self, url, runtime, policy, now)
    }

    /// The full house page run: apply `PagePolicy`, install storage/cookies,
    /// fetch/XHR/WebSocket, timers and DOM bindings, load and run scripts
    /// under policy, and return the script report. The route bridge is not
    /// installed here; call `install_route_bridge_with_policy` for first-party
    /// pages that need it.
    pub fn run_page(
        &mut self,
        url: &str,
        runtime: &mut dyn JsRuntime,
        policy: &PagePolicy,
        now: u64,
    ) -> Result<ScriptReport, JsError> {
        self.apply_policy(policy);
        self.set_page_url(url);
        runtime.set_thread_admission(policy.allows_threads_for(url))?;
        runtime.set_console_admission(policy.allows_console_for(url))?;
        self.mark_initial_dynamic_assets();
        let style_report = self.load_dynamic_styles(url, &policy.scripts, now);
        self.install_storage_host_functions(url, runtime)?;
        self.install_encoding_host_functions(runtime)?;
        self.install_network_host_functions(url, runtime)?;
        self.install_xhr_host_functions(url, runtime)?;
        self.install_websocket_host_functions(url, runtime)?;
        // The remaining browser host functions the other run paths install
        // (`run_scripts_for_url`): media elements and WebAudio (so a page's
        // `new AudioContext()` and `<video>`/`<audio>` shims exist on the host
        // path), plus IndexedDB, Cache Storage, service worker, WebAuthn,
        // WebGL, RTC, trust, history, clipboard and URL. Without them a page
        // on the jawn-web host saw `typeof AudioContext === "undefined"`
        // (job 00000529).
        self.install_indexeddb_host_functions(url, runtime)?;
        self.install_cache_storage_host_functions(url, runtime)?;
        self.install_service_worker_host_functions(url, runtime)?;
        self.install_webauthn_host_functions(url, runtime)?;
        self.install_media_host_functions(runtime)?;
        self.install_web_audio_host_functions(runtime)?;
        self.install_webgl_host_functions(runtime)?;
        self.install_rtc_host_functions_for(url, runtime)?;
        self.install_trust_host_functions(url, runtime)?;
        self.install_history_host_functions(url, runtime)?;
        self.install_clipboard_host_functions(runtime)?;
        self.install_url_host_functions(runtime)?;
        self.install_timer_host_functions(runtime, now)?;
        self.install_rejection_host_functions(runtime)?;
        self.install_permission_host_functions(url, runtime)?;
        self.install_sandbox_host_functions(runtime)?;
        self.install_canvas_host_functions(runtime)?;
        self.install_image_host_functions(url, runtime)?;
        self.native_jquery = policy.jquery.allows_origin(url);
        let (mut report, slot) = {
            let console = self.console.clone();
            let layout_bindings = self.layout_bindings();
            let dom_guard = dom_bindings::install_dom_host_functions_with_policy_and_console(
                &mut self.dom,
                url,
                runtime,
                policy.scripts.allow_inline_handlers,
                Some(console),
                Some(layout_bindings),
                Some(&policy.jquery),
            )?;
            let report =
                crate::scripts::run_document_scripts(self, url, runtime, &policy.scripts, now);
            (report, dom_guard.slot())
        };
        self.dom_slot = Some(slot);
        for failure in style_report.failures {
            report.fail(failure.source, failure.phase, failure.message);
        }
        let dynamic = self.pump_dynamic_assets(runtime, url, &policy.scripts, now)?;
        for failure in dynamic.failures {
            report.fail(failure.source, failure.phase, failure.message);
        }
        report.absorb(dynamic.scripts);
        for failure in &report.failures {
            self.console.record(
                ConsoleLevel::Error,
                &format!("{}: {}", failure.location(), failure.message),
            );
        }
        Ok(report)
    }

    /// Evaluate one JS console line against a runtime under the console policy:
    /// only a first-party page on its http(s) origin is admitted (A4.10).
    /// Untrusted and off-origin pages refuse with a `SecurityError`.
    pub fn console_eval(
        &self,
        page_url: &str,
        runtime: &mut dyn JsRuntime,
        console: &mut Console,
        policy: &PagePolicy,
        line: &str,
    ) -> Result<ConsoleTurn, JsError> {
        if !policy.allows_console_for(page_url) {
            return Err(JsError::with_name(
                "SecurityError",
                "the JS console is refused for this page",
            ));
        }
        Ok(console.evaluate(runtime, line))
    }

    /// Evaluate a page expression with the live DOM binding linked (the same
    /// slot `pump_async_at` links), for host diagnostics such as the
    /// click-rect probe (job 00000946).
    pub fn eval_with_dom(
        &mut self,
        runtime: &mut dyn JsRuntime,
        expr: &str,
    ) -> Result<JsValue, JsError> {
        let slot = self.dom_slot.clone();
        let _link = slot.as_ref().map(|slot| slot.link(&mut self.dom));
        runtime.eval(expr)
    }

    /// Route one host input event through the DOM default actions AND the JS
    /// event listeners: pointer events plus the click, focus and key events the
    /// DOM dispatches. The jawn-web host calls this so a page's jQuery and
    /// pointer listeners (the Guide companion's drag, gaze and click handlers)
    /// see the same input the DOM default actions do.
    pub fn handle_input_to_js(
        &mut self,
        runtime: &mut dyn JsRuntime,
        boxes: &[crate::layout::ElementBox],
        event: &jawn_ui::InputEvent,
    ) -> bool {
        use jawn_ui::{InputEvent, PointerButton, TouchPhase};
        let button_code = |button: &PointerButton| -> i16 {
            match button {
                PointerButton::Left => 0,
                PointerButton::Middle => 1,
                PointerButton::Right => 2,
                PointerButton::Other(n) => (*n).min(i16::MAX as u32) as i16,
            }
        };
        match event {
            InputEvent::PointerButton {
                x,
                y,
                button,
                pressed,
            } => {
                let code = button_code(button);
                let target = self
                    .dom
                    .element_at_point(boxes, *x, *y)
                    .unwrap_or(crate::dom::DOCUMENT);
                self.forward_dom_events_to_js(runtime, |dom| {
                    if *pressed {
                        dom.pointer_down(target, 1, "mouse", true, *x, *y, code);
                    } else {
                        dom.pointer_up(target, 1, "mouse", true, *x, *y, code);
                    }
                });
                let _ = self.forward_dom_events_to_js(runtime, |dom| dom.handle_input(boxes, event));
                true
            }
            InputEvent::PointerMove { x, y } => {
                let target = self
                    .dom
                    .element_at_point(boxes, *x, *y)
                    .unwrap_or(crate::dom::DOCUMENT);
                self.forward_dom_events_to_js(runtime, |dom| {
                    dom.pointer_move(target, 1, "mouse", true, *x, *y, 0);
                });
                let _ = self.forward_dom_events_to_js(runtime, |dom| dom.handle_input(boxes, event));
                true
            }
            InputEvent::Touch { id, x, y, phase } => {
                let target = self
                    .dom
                    .element_at_point(boxes, *x, *y)
                    .unwrap_or(crate::dom::DOCUMENT);
                let pointer_id = (*id).max(0) as u32;
                self.forward_dom_events_to_js(runtime, |dom| match phase {
                    TouchPhase::Down => {
                        dom.pointer_down(target, pointer_id, "touch", true, *x, *y, 0);
                    }
                    TouchPhase::Move => {
                        dom.pointer_move(target, pointer_id, "touch", true, *x, *y, 1);
                    }
                    TouchPhase::Up => {
                        dom.pointer_up(target, pointer_id, "touch", true, *x, *y, 0);
                    }
                    TouchPhase::Cancel => {
                        dom.pointer_cancel(target, pointer_id, "touch", true, *x, *y);
                    }
                });
                let _ = self.forward_dom_events_to_js(runtime, |dom| dom.handle_input(boxes, event));
                true
            }
            InputEvent::Key {
                key,
                pressed: false,
                modifiers,
            } => {
                let node = self.dom.active_element().unwrap_or(crate::dom::DOCUMENT);
                let name = match key {
                    jawn_ui::Key::Space => " ".to_string(),
                    jawn_ui::Key::Left => "ArrowLeft".to_string(),
                    jawn_ui::Key::Right => "ArrowRight".to_string(),
                    jawn_ui::Key::Up => "ArrowUp".to_string(),
                    jawn_ui::Key::Down => "ArrowDown".to_string(),
                    other => other.name(),
                };
                let events_modifiers = crate::events::Modifiers {
                    shift: modifiers.shift,
                    ctrl: modifiers.ctrl,
                    alt: modifiers.alt,
                    meta: modifiers.logo,
                };
                self.forward_dom_events_to_js(runtime, |dom| {
                    dom.key_up(node, &name, events_modifiers);
                    false
                })
            }
            _ => self.forward_dom_events_to_js(runtime, |dom| dom.handle_input(boxes, event)),
        }
    }

    /// Dispatch an engine/host-originated event through the DOM's Rust
    /// listeners and then the JS shim listeners when the bindings are
    /// installed. The JS side runs via `__jawn_dom_dispatch_js`.
    pub fn dispatch_event_to_js(
        &mut self,
        runtime: &mut dyn JsRuntime,
        target: crate::dom::NodeId,
        event: crate::events::Event,
    ) -> crate::events::Event {
        let slot = self.dom_slot.clone();
        let _link = slot.as_ref().map(|slot| slot.link(&mut self.dom));
        let event = self.dom.dispatch_event(target, event.clone());
        let modifiers = (event.modifiers.shift as u8)
            | ((event.modifiers.ctrl as u8) << 1)
            | ((event.modifiers.alt as u8) << 2)
            | ((event.modifiers.meta as u8) << 3);
        let optional_string = |value: &Option<String>| {
            value
                .clone()
                .map(JsValue::String)
                .unwrap_or(JsValue::Undefined)
        };
        let optional_number = |value: Option<u32>| {
            value
                .map(|number| JsValue::Number(number as f64))
                .unwrap_or(JsValue::Undefined)
        };
        let args = [
            JsValue::Number(target as f64),
            JsValue::String(event.kind.clone()),
            JsValue::Bool(event.bubbles),
            JsValue::Bool(event.cancelable),
            optional_string(&event.detail),
            optional_string(&event.key),
            JsValue::Number(modifiers as f64),
            optional_string(&event.input_type),
            optional_string(&event.data),
            JsValue::Number(event.button as f64),
            JsValue::Number(event.buttons as f64),
            JsValue::Number(event.client_x as f64),
            JsValue::Number(event.client_y as f64),
            JsValue::Number(event.screen_x as f64),
            JsValue::Number(event.screen_y as f64),
            JsValue::Number(event.delta_x as f64),
            JsValue::Number(event.delta_y as f64),
            optional_number(event.pointer_id),
            optional_string(&event.pointer_type),
            event
                .is_primary
                .map(JsValue::Bool)
                .unwrap_or(JsValue::Undefined),
            event
                .related_target
                .map(|node| JsValue::Number(node as f64))
                .unwrap_or(JsValue::Undefined),
            event
                .submitter
                .map(|node| JsValue::Number(node as f64))
                .unwrap_or(JsValue::Undefined),
            JsValue::Number(event.time_stamp),
            JsValue::Bool(event.is_trusted),
        ];
        let outcome = crate::containment::contain("dispatch", || {
            let _ = runtime.call_global("__jawn_dom_dispatch_js", &args);
            let _ = runtime.drain_jobs();
        });
        if let Err(message) = outcome {
            self.crashes.record("dispatch", message);
        }
        event
    }

    /// Install storage/cookies/fetch/XHR/WebSocket host functions for `url`
    /// and the route bridge, then evaluate the page's scripts.
    pub fn run_scripts_with_routes<T: RouteTransport + Send + 'static>(
        &self,
        url: &str,
        runtime: &mut dyn JsRuntime,
        transport: T,
    ) -> Result<(), JsError> {
        self.install_storage_host_functions(url, runtime)?;
        self.install_network_host_functions(url, runtime)?;
        self.install_xhr_host_functions(url, runtime)?;
        self.install_websocket_host_functions(url, runtime)?;
        self.install_indexeddb_host_functions(url, runtime)?;
        self.install_cache_storage_host_functions(url, runtime)?;
        self.install_service_worker_host_functions(url, runtime)?;
        self.install_webauthn_host_functions(url, runtime)?;
        self.install_media_host_functions(runtime)?;
        self.install_web_audio_host_functions(runtime)?;
        self.install_canvas_host_functions(runtime)?;
        self.install_image_host_functions(url, runtime)?;
        self.install_webgl_host_functions(runtime)?;
        self.install_rtc_host_functions_for(url, runtime)?;
        self.install_trust_host_functions(url, runtime)?;
        self.install_history_host_functions(url, runtime)?;
        self.install_clipboard_host_functions(runtime)?;
        self.install_url_host_functions(runtime)?;
        self.install_encoding_host_functions(runtime)?;
        self.install_permission_host_functions(url, runtime)?;
        self.install_sandbox_host_functions(runtime)?;
        self.install_route_bridge(runtime, transport)?;
        self.run_scripts(runtime)
    }

    /// Install storage/cookies/fetch/XHR/WebSocket for `url` and the DOM/window
    /// bindings, then evaluate the page's scripts against a route bridge already
    /// installed on `runtime`.
    pub fn run_scripts_for_url_with_dom(
        &mut self,
        url: &str,
        runtime: &mut dyn JsRuntime,
    ) -> Result<(), JsError> {
        self.install_storage_host_functions(url, runtime)?;
        self.install_network_host_functions(url, runtime)?;
        self.install_xhr_host_functions(url, runtime)?;
        self.install_websocket_host_functions(url, runtime)?;
        self.install_indexeddb_host_functions(url, runtime)?;
        self.install_cache_storage_host_functions(url, runtime)?;
        self.install_service_worker_host_functions(url, runtime)?;
        self.install_webauthn_host_functions(url, runtime)?;
        self.install_media_host_functions(runtime)?;
        self.install_web_audio_host_functions(runtime)?;
        self.install_canvas_host_functions(runtime)?;
        self.install_image_host_functions(url, runtime)?;
        self.install_webgl_host_functions(runtime)?;
        self.install_rtc_host_functions_for(url, runtime)?;
        self.install_trust_host_functions(url, runtime)?;
        self.install_history_host_functions(url, runtime)?;
        self.install_clipboard_host_functions(runtime)?;
        self.install_url_host_functions(runtime)?;
        self.install_encoding_host_functions(runtime)?;
        self.install_permission_host_functions(url, runtime)?;
        self.install_sandbox_host_functions(runtime)?;
        self.run_scripts_in_dom(url, runtime)
    }

    /// Install storage/cookies/fetch/XHR/WebSocket, the route bridge and the
    /// DOM/window bindings, then evaluate the page's scripts.
    pub fn run_scripts_with_dom<T: RouteTransport + Send + 'static>(
        &mut self,
        url: &str,
        runtime: &mut dyn JsRuntime,
        transport: T,
    ) -> Result<(), JsError> {
        self.install_storage_host_functions(url, runtime)?;
        self.install_network_host_functions(url, runtime)?;
        self.install_xhr_host_functions(url, runtime)?;
        self.install_websocket_host_functions(url, runtime)?;
        self.install_indexeddb_host_functions(url, runtime)?;
        self.install_cache_storage_host_functions(url, runtime)?;
        self.install_service_worker_host_functions(url, runtime)?;
        self.install_webauthn_host_functions(url, runtime)?;
        self.install_media_host_functions(runtime)?;
        self.install_web_audio_host_functions(runtime)?;
        self.install_canvas_host_functions(runtime)?;
        self.install_image_host_functions(url, runtime)?;
        self.install_webgl_host_functions(runtime)?;
        self.install_rtc_host_functions_for(url, runtime)?;
        self.install_trust_host_functions(url, runtime)?;
        self.install_history_host_functions(url, runtime)?;
        self.install_clipboard_host_functions(runtime)?;
        self.install_url_host_functions(runtime)?;
        self.install_encoding_host_functions(runtime)?;
        self.install_permission_host_functions(url, runtime)?;
        self.install_sandbox_host_functions(runtime)?;
        self.install_route_bridge(runtime, transport)?;
        self.run_scripts_in_dom(url, runtime)
    }

    fn run_scripts_in_dom(
        &mut self,
        url: &str,
        runtime: &mut dyn JsRuntime,
    ) -> Result<(), JsError> {
        let scripts = self.scripts();
        let console = self.console.clone();
        let layout_bindings = self.layout_bindings();
        let jquery_policy = self.jquery_policy.clone();
        let _dom = dom_bindings::install_dom_host_functions_with_policy_and_console(
            &mut self.dom,
            url,
            runtime,
            false,
            Some(console),
            Some(layout_bindings),
            Some(&jquery_policy),
        )?;
        self.native_jquery = jquery_policy.allows_origin(url);
        for script in scripts {
            let outcome = crate::containment::contain_js(&self.crashes, "script", || {
                runtime.eval(&script).and_then(|_| runtime.drain_jobs())
            })?;
            outcome?;
        }
        Ok(())
    }
}

/// Caches the laid-out scene for one viewport size and a retained frame.
///
/// A clean page at the same size reuses the cached scene; a DOM mutation
/// advances the revision and rebuilds it. The cache consumes the DOM's
/// invalidation flags and refreshes the stylesheet when style work is queued.
/// A canvas-only change (the Guide companion's paint loop) replaces the cached
/// canvas nodes' images in place and repaints only their damage rectangles, so
/// a live host does not re-snapshot, re-style, re-lay out and repaint the whole
/// page for a 72×86 canvas frame (A4.7, job 00000411).
#[derive(Default)]
pub struct SceneCache {
    cached: Option<(i32, i32, u64, u64, Scene)>,
    canvas_slots: Vec<(u32, jawn_ui::NodeId, Rect)>,
    canvas_generation: u64,
    rebuilds: usize,
    /// Scene node ids belonging to each out-of-flow positioned element of the
    /// cached scene, so a hidden layer can be dropped without a full relayout
    /// (job 00001001).
    owned_nodes: std::collections::HashMap<u64, Vec<jawn_ui::NodeId>>,
    /// z-index of each owned out-of-flow element (job 00001038 append-order guard).
    owned_z: std::collections::HashMap<u64, i32>,
    /// Containing block each owned out-of-flow element was laid out against.
    owned_containing: std::collections::HashMap<u64, (i32, i32, i32, Option<i32>)>,
    /// Per-child block layout cache for incremental in-flow relayout (job 00001038).
    child_cache: layout::ChildLayoutCache,
    /// Length of `dom.pending_mutations()` at the last scene rebuild, so the
    /// incremental path only inspects mutations since then.
    mutation_mark: usize,
}

/// One prepared paint job from `SceneCache::prepare_frame`: a snapshot of the
/// retained scene for an off-thread raster worker (job 00000948).
pub enum PreparedFrame {
    /// Repaint the whole frame from this scene.
    Full(Scene),
    /// Repaint only `damage`; the target keeps pixels outside it.
    Damage { scene: Scene, damage: Rect },
}

impl SceneCache {
    pub fn new() -> SceneCache {
        SceneCache::default()
    }

    pub fn invalidate(&mut self) {
        self.cached = None;
        self.canvas_slots.clear();
        self.owned_nodes.clear();
        self.owned_z.clear();
        self.owned_containing.clear();
        self.child_cache.clear();
        self.mutation_mark = 0;
    }

    pub fn is_cached(&self) -> bool {
        self.cached.is_some()
    }

    pub fn cached_revision(&self) -> Option<u64> {
        self.cached.as_ref().map(|(_, _, revision, _, _)| *revision)
    }

    /// How many times the scene has been laid out since construction.
    pub fn rebuild_count(&self) -> usize {
        self.rebuilds
    }

    /// How many canvas nodes the cached scene tracks for in-place refresh.
    pub fn canvas_slot_count(&self) -> usize {
        self.canvas_slots.len()
    }

    fn needs_rebuild(&self, page: &Page, width: i32, height: i32) -> bool {
        match self.cached.as_ref() {
            None => true,
            Some((cached_width, cached_height, cached_revision, cached_style, _)) => {
                *cached_width != width
                    || *cached_height != height
                    || *cached_revision != page.dom.revision()
                    || *cached_style != page.style_generation()
            }
        }
    }

    /// Fast path for a DOM change confined to hidden out-of-flow (`position:
    /// absolute|fixed`) layers: those layers contribute no paints, so drop
    /// their cached nodes and keep the rest of the retained scene instead of
    /// relaying out the whole page (job 00001001). Returns `None` (fall back to
    /// a full rebuild) for any other change, or when the layer's paints cannot
    /// be identified unambiguously.
    fn try_patch_hidden_layer(
        &mut self,
        page: &mut Page,
        width: i32,
        height: i32,
    ) -> Option<PreparedFrame> {
        let (cached_width, cached_height, _, cached_style, _) = match self.cached.as_ref() {
            Some(cached) => cached,
            None => return None,
        };
        if *cached_width != width || *cached_height != height {
            return None;
        }
        if *cached_style != page.style_generation() {
            return None;
        }
        let targets: std::collections::BTreeSet<u64> = {
            let records = page.dom.pending_mutations();
            let start = if records.len() < self.mutation_mark {
                0
            } else {
                self.mutation_mark
            };
            if start >= records.len() {
                return None;
            }
            records[start..].iter().map(|r| r.target as u64).collect()
        };
        for target in &targets {
            let (hidden, out_of_flow) =
                page.element_hidden_and_out_of_flow(*target, width, height)?;
            if !hidden || !out_of_flow {
                return None;
            }
            if !self.owned_nodes.contains_key(target) {
                return None;
            }
        }
        let mut remove: Vec<jawn_ui::NodeId> = Vec::new();
        for target in targets {
            self.owned_z.remove(&target);
            self.owned_containing.remove(&target);
            if let Some(ids) = self.owned_nodes.remove(&target) {
                remove.extend(ids);
            }
        }
        let revision = page.dom.revision();
        let style_generation = page.style_generation();
        page.take_invalidation();
        self.cached.as_mut().unwrap().2 = revision;
        self.cached.as_mut().unwrap().3 = style_generation;
        let snapshot = {
            let scene = &mut self.cached.as_mut().unwrap().4;
            for id in remove {
                scene.remove(id);
            }
            let snapshot = scene.clone();
            let _ = scene.take_damage();
            snapshot
        };
        self.mutation_mark = page.dom.pending_mutations().len();
        Some(PreparedFrame::Full(snapshot))
    }

    /// Fast path for mutations that show or change a `position: fixed` layer
    /// (job 00001038): relayout only that layer's subtree and splice its paints
    /// into the retained scene instead of relaying out the whole page. Returns
    /// `None` (full rebuild) for anything else or when paint order cannot be
    /// preserved.
    fn try_patch_layer_change(
        &mut self,
        page: &mut Page,
        width: i32,
        height: i32,
    ) -> Option<PreparedFrame> {
        if !self.can_patch(page, width, height) {
            return None;
        }
        let targets = self.mutation_targets(page)?;
        let chains: Vec<Vec<u64>> = targets
            .iter()
            .map(|target| page.dom_node_chain(*target))
            .collect::<Option<Vec<_>>>()?;
        // (b) A change inside an owned visible fixed layer (e.g. a row added
        // or moved inside an open menu): relayout only that layer.
        let mut layer: Option<u64> = None;
        let mut all_in_layer = true;
        for chain in &chains {
            match chain
                .iter()
                .rev()
                .find(|id| self.owned_nodes.contains_key(id))
                .copied()
            {
                Some(id) => {
                    if let Some(existing) = layer {
                        if existing != id {
                            all_in_layer = false;
                            break;
                        }
                    } else {
                        layer = Some(id);
                    }
                }
                None => {
                    all_in_layer = false;
                    break;
                }
            }
        }
        if all_in_layer {
            let layer = layer?;
            let info = page.flow_info(layer, width, height)?;
            if info.in_hidden_subtree || !info.out_of_flow {
                return None;
            }
            return self.relayout_owned_layer(page, layer, width, height);
        }
        // (a) Every target is a visible out-of-flow element not yet in the
        // scene: show it by laying out just its subtree and appending its
        // paints. Its containing block is the viewport (fixed, or absolute
        // with no positioned ancestor) or the nearest positioned ancestor's
        // content box from the cached layout.
        for target in &targets {
            let info = page.flow_info(*target, width, height)?;
            if info.in_hidden_subtree
                || !info.out_of_flow
                || self.owned_nodes.contains_key(target)
            {
                return None;
            }
        }
        self.show_positioned_layers(page, &targets, width, height)
    }

    /// The cached scene matches this viewport and stylesheet generation.
    fn can_patch(&self, page: &Page, width: i32, height: i32) -> bool {
        match self.cached.as_ref() {
            Some((cached_width, cached_height, _, cached_style, _)) => {
                *cached_width == width
                    && *cached_height == height
                    && *cached_style == page.style_generation()
            }
            None => false,
        }
    }

    /// The distinct DOM nodes mutated since the last scene rebuild.
    fn mutation_targets(&self, page: &Page) -> Option<std::collections::BTreeSet<u64>> {
        let records = page.dom.pending_mutations();
        let start = if records.len() < self.mutation_mark {
            0
        } else {
            self.mutation_mark
        };
        if start >= records.len() {
            return None;
        }
        Some(records[start..].iter().map(|r| r.target as u64).collect())
    }

    /// Lay out each newly shown fixed layer and append its paints (job
    /// 00001038). Only used when its z-index exceeds every owned layer so
    /// appending keeps paint order.
    fn show_positioned_layers(
        &mut self,
        page: &mut Page,
        targets: &std::collections::BTreeSet<u64>,
        width: i32,
        height: i32,
    ) -> Option<PreparedFrame> {
        let mut prev_z = self.owned_z.values().copied().max().unwrap_or(i32::MIN);
        let mut results = Vec::new();
        for target in targets {
            let info = page.flow_info(*target, width, height)?;
            if info.z_index <= prev_z {
                return None;
            }
            prev_z = info.z_index;
            let containing = if info.fixed || !info.positioned_ancestor {
                (0, 0, width, Some(height))
            } else {
                page.absolute_containing_block(*target, width, height)?
            };
            let subtree =
                page.relayout_positioned_subtree(*target, Some(containing), width, height)?;
            results.push((*target, info.z_index, containing, subtree));
        }
        let revision = page.dom.revision();
        let style_generation = page.style_generation();
        page.take_invalidation();
        let mut inserted: Vec<(
            u64,
            i32,
            (i32, i32, i32, Option<i32>),
            Vec<jawn_ui::NodeId>,
        )> = Vec::new();
        let mut all_slots: Vec<layout::CanvasPlacement> = Vec::new();
        let snapshot = {
            let scene = &mut self.cached.as_mut().unwrap().4;
            for (target, z, containing, subtree) in results {
                let mut ids = Vec::new();
                for node in subtree.nodes {
                    ids.push(scene.insert(node));
                }
                inserted.push((target, z, containing, ids));
                all_slots.extend(subtree.slots);
            }
            let _ = scene.take_damage();
            scene.clone()
        };
        for (target, z, containing, ids) in inserted {
            self.owned_nodes.insert(target, ids);
            self.owned_z.insert(target, z);
            self.owned_containing.insert(target, containing);
        }
        if !all_slots.is_empty() {
            let mapped = Self::map_canvas_slots(&self.cached.as_ref().unwrap().4, all_slots);
            let canvas_ids: std::collections::HashSet<u32> =
                mapped.iter().map(|(cid, _, _)| *cid).collect();
            self.canvas_slots.retain(|(cid, _, _)| !canvas_ids.contains(cid));
            self.canvas_slots.extend(mapped);
            self.canvas_generation = page.canvases.generation();
        }
        self.cached.as_mut().unwrap().2 = revision;
        self.cached.as_mut().unwrap().3 = style_generation;
        self.mutation_mark = page.dom.pending_mutations().len();
        Some(PreparedFrame::Full(snapshot))
    }

    /// Re-lay out one owned fixed layer and replace (or splice) its paints in
    /// the retained scene (job 00001038).
    fn relayout_owned_layer(
        &mut self,
        page: &mut Page,
        layer: u64,
        width: i32,
        height: i32,
    ) -> Option<PreparedFrame> {
        let old_ids = self.owned_nodes.get(&layer)?.clone();
        let containing = self.owned_containing.get(&layer).copied()?;
        let subtree = page.relayout_positioned_subtree(layer, Some(containing), width, height)?;
        let revision = page.dom.revision();
        let style_generation = page.style_generation();
        page.take_invalidation();
        if subtree.nodes.len() == old_ids.len() {
            let snapshot;
            let mapped_slots;
            {
                let scene = &mut self.cached.as_mut().unwrap().4;
                for (id, node) in old_ids.iter().zip(subtree.nodes.into_iter()) {
                    scene.replace(*id, node);
                }
                let _ = scene.take_damage();
                snapshot = scene.clone();
                mapped_slots = Self::map_canvas_slots(scene, subtree.slots);
            }
            if !mapped_slots.is_empty() {
                let canvas_ids: std::collections::HashSet<u32> =
                    mapped_slots.iter().map(|(cid, _, _)| *cid).collect();
                self.canvas_slots.retain(|(cid, _, _)| !canvas_ids.contains(cid));
                self.canvas_slots.extend(mapped_slots);
                self.canvas_generation = page.canvases.generation();
            }
            self.cached.as_mut().unwrap().2 = revision;
            self.cached.as_mut().unwrap().3 = style_generation;
            self.mutation_mark = page.dom.pending_mutations().len();
            return Some(PreparedFrame::Full(snapshot));
        }
        // The node count changed (e.g. a row was added inside an open menu):
        // rebuild the scene in paint order, splicing the new block where the
        // old one sat, then remap the retained ids.
        let old_set: std::collections::HashSet<jawn_ui::NodeId> =
            old_ids.iter().copied().collect();
        let first = old_ids.first().copied();
        let old_scene_nodes: Vec<(jawn_ui::NodeId, jawn_ui::Node)> = self
            .cached
            .as_ref()
            .unwrap()
            .4
            .nodes()
            .map(|(id, node)| (id, node.clone()))
            .collect();
        let mut new_scene = Scene::new();
        let mut id_map: std::collections::HashMap<jawn_ui::NodeId, jawn_ui::NodeId> =
            std::collections::HashMap::new();
        let mut new_layer_ids: Vec<jawn_ui::NodeId> = Vec::new();
        let mut new_nodes_slot = Some(subtree.nodes);
        let mut placed = false;
        for (id, node) in old_scene_nodes {
            if !placed && Some(id) == first {
                if let Some(nodes) = new_nodes_slot.take() {
                    for n in nodes {
                        new_layer_ids.push(new_scene.insert(n));
                    }
                }
                placed = true;
            }
            if old_set.contains(&id) {
                continue;
            }
            let nid = new_scene.insert(node);
            id_map.insert(id, nid);
        }
        if !placed {
            if let Some(nodes) = new_nodes_slot.take() {
                for n in nodes {
                    new_layer_ids.push(new_scene.insert(n));
                }
            }
        }
        let _ = new_scene.take_damage();
        let snapshot = new_scene.clone();
        let mut remapped_owned: std::collections::HashMap<u64, Vec<jawn_ui::NodeId>> = self
            .owned_nodes
            .iter()
            .filter(|(k, _)| **k != layer)
            .map(|(k, ids)| {
                (
                    *k,
                    ids.iter()
                        .filter_map(|id| id_map.get(id).copied())
                        .collect::<Vec<_>>(),
                )
            })
            .collect();
        remapped_owned.insert(layer, new_layer_ids);
        self.owned_nodes = remapped_owned;
        let mut remapped_slots: Vec<(u32, jawn_ui::NodeId, Rect)> = self
            .canvas_slots
            .iter()
            .filter_map(|(cid, id, rect)| id_map.get(id).map(|nid| (*cid, *nid, *rect)))
            .collect();
        let mapped_slots = Self::map_canvas_slots(&new_scene, subtree.slots);
        if !mapped_slots.is_empty() {
            let canvas_ids: std::collections::HashSet<u32> =
                mapped_slots.iter().map(|(cid, _, _)| *cid).collect();
            remapped_slots.retain(|(cid, _, _)| !canvas_ids.contains(cid));
            remapped_slots.extend(mapped_slots);
            self.canvas_generation = page.canvases.generation();
        }
        self.canvas_slots = remapped_slots;
        self.cached = Some((width, height, revision, style_generation, new_scene));
        self.mutation_mark = page.dom.pending_mutations().len();
        Some(PreparedFrame::Full(snapshot))
    }

    fn map_canvas_slots(
        scene: &Scene,
        slots: Vec<layout::CanvasPlacement>,
    ) -> Vec<(u32, jawn_ui::NodeId, Rect)> {
        let mut mapped = Vec::new();
        for slot in slots {
            let found = scene.nodes().find_map(|(id, node)| match &node.paint {
                Paint::Image { data } if Arc::ptr_eq(data, &slot.image) => Some(id),
                _ => None,
            });
            if let Some(id) = found {
                mapped.push((slot.canvas_id, id, slot.bounds));
            }
        }
        mapped
    }

    /// Mutations confined to already-hidden (`display: none`) subtrees that
    /// cannot reveal them (child-list / character-data edits) leave the painted
    /// scene unchanged, so skip the rebuild entirely (job 00001038). Attribute
    /// edits could change `display`, so they fall back to the full rebuild.
    fn try_skip_inert_mutations(&mut self, page: &Page, width: i32, height: i32) -> bool {
        if !self.can_patch(page, width, height) {
            return false;
        }
        let records = page.dom.pending_mutations();
        let start = if records.len() < self.mutation_mark {
            0
        } else {
            self.mutation_mark
        };
        if start >= records.len() {
            return false;
        }
        for record in &records[start..] {
            if record.kind == crate::dom::MutationKind::Attributes {
                return false;
            }
            let target_hidden = page
                .flow_info(record.target as u64, width, height)
                .is_some_and(|info| info.in_hidden_subtree);
            if target_hidden {
                continue;
            }
            // Adding only already-hidden nodes to a visible flow is inert too.
            if record.kind == crate::dom::MutationKind::ChildList
                && record.removed.is_empty()
                && !record.added.is_empty()
            {
                let all_hidden = record.added.iter().all(|node| {
                    page.flow_info(*node as u64, width, height)
                        .is_some_and(|info| info.in_hidden_subtree)
                });
                if all_hidden {
                    continue;
                }
            }
            return false;
        }
        let revision = page.dom.revision();
        let style_generation = page.style_generation();
        self.cached.as_mut().unwrap().2 = revision;
        self.cached.as_mut().unwrap().3 = style_generation;
        self.mutation_mark = page.dom.pending_mutations().len();
        true
    }

    /// Dirty DOM node ids from the mutations since the last scene build, or
    /// `None` when there are none (job 00001038). A dirty node's ancestors are
    /// included (their block flow may change). Attribute mutations no longer
    /// dirty the target's descendants: the layout's incremental reuse guard
    /// compares every descendant's computed style against the cached one, so a
    /// small visible in-flow change behind a class toggle on an ancestor stays
    /// a cheap prepaint while any style that actually changed is laid out again
    /// (job 00001357).
    fn in_flow_dirty_nodes(&self, page: &Page) -> Option<std::collections::HashSet<u64>> {
        let records = page.dom.pending_mutations();
        let start = if records.len() < self.mutation_mark {
            0
        } else {
            self.mutation_mark
        };
        if start >= records.len() {
            return None;
        }
        let mut dirty: std::collections::HashSet<u64> = std::collections::HashSet::new();
        for record in &records[start..] {
            let mut node = Some(record.target);
            while let Some(id) = node {
                dirty.insert(id as u64);
                node = page.dom.parent(id);
            }
            for added in &record.added {
                dirty.insert(*added as u64);
            }
        }
        Some(dirty)
    }

    /// Incremental in-flow relayout: reuse the cached layout of clean block
    /// children and only lay out the dirty subtree(s) (job 00001038).
    fn try_incremental_inflow(
        &mut self,
        page: &mut Page,
        width: i32,
        height: i32,
    ) -> Option<PreparedFrame> {
        if !self.can_patch(page, width, height) {
            return None;
        }
        let dirty = self.in_flow_dirty_nodes(page)?;
        let revision = page.dom.revision();
        let style_generation = page.style_generation();
        self.child_cache.prepare((style_generation, width, height));
        let (scene, placements, boxes, document, positioned_blocks) =
            page.scene_with_incremental_cache(width, height, &mut self.child_cache, Some(&dirty));
        if self.child_cache.reused == 0 {
            // Nothing was reusable (e.g. the dirty change covered the whole
            // document): count it as a full rebuild for diagnostics/tests.
            self.rebuilds += 1;
        }
        page.take_invalidation();
        self.canvas_slots = Self::map_canvas_slots(&scene, placements);
        self.canvas_generation = page.canvases.generation();
        let (owned_nodes, owned_z, owned_containing) =
            Self::map_positioned_blocks(&scene, positioned_blocks);
        self.owned_nodes = owned_nodes;
        self.owned_z = owned_z;
        self.owned_containing = owned_containing;
        self.cached = Some((width, height, revision, style_generation, scene));
        page.adopt_input_layout(
            revision,
            style_generation,
            width,
            height,
            Arc::new(document),
            Arc::new(boxes),
        );
        self.mutation_mark = page.dom.pending_mutations().len();
        let snapshot = {
            let scene = &mut self.cached.as_mut().unwrap().4;
            let snapshot = scene.clone();
            let _ = scene.take_damage();
            snapshot
        };
        Some(PreparedFrame::Full(snapshot))
    }

    fn rebuild(&mut self, page: &mut Page, width: i32, height: i32) {
        let revision = page.dom.revision();
        let style_generation = page.style_generation();
        self.child_cache.prepare((style_generation, width, height));
        let (scene, placements, boxes, document, positioned_blocks) =
            page.scene_with_incremental_cache(width, height, &mut self.child_cache, None);
        page.take_invalidation();
        self.canvas_slots = Self::map_canvas_slots(&scene, placements);
        self.canvas_generation = page.canvases.generation();
        let (owned_nodes, owned_z, owned_containing) =
            Self::map_positioned_blocks(&scene, positioned_blocks);
        self.owned_nodes = owned_nodes;
        self.owned_z = owned_z;
        self.owned_containing = owned_containing;
        self.cached = Some((width, height, revision, style_generation, scene));
        page.adopt_input_layout(
            revision,
            style_generation,
            width,
            height,
            Arc::new(document),
            Arc::new(boxes),
        );
        self.mutation_mark = page.dom.pending_mutations().len();
        self.rebuilds += 1;
    }

    /// Resolve each out-of-flow element's laid-out paint block to the scene
    /// node ids it produced, so a later hide can drop them without a full
    /// relayout (job 00001001). A block changed by a later layout pass is
    /// skipped, which falls back to a full rebuild.
    fn map_positioned_blocks(
        scene: &Scene,
        blocks: std::collections::HashMap<u64, layout::PositionedRecord>,
    ) -> (
        std::collections::HashMap<u64, Vec<jawn_ui::NodeId>>,
        std::collections::HashMap<u64, i32>,
        std::collections::HashMap<u64, (i32, i32, i32, Option<i32>)>,
    ) {
        let mut mapped: std::collections::HashMap<u64, Vec<jawn_ui::NodeId>> =
            std::collections::HashMap::new();
        let mut mapped_z: std::collections::HashMap<u64, i32> = std::collections::HashMap::new();
        let mut mapped_containing: std::collections::HashMap<u64, (i32, i32, i32, Option<i32>)> =
            std::collections::HashMap::new();
        if blocks.is_empty() {
            return (mapped, mapped_z, mapped_containing);
        }
        let scene_nodes: Vec<(jawn_ui::NodeId, &jawn_ui::Node)> = scene.nodes().collect();
        for (dom_node, record) in blocks {
            let block = &record.nodes;
            if block.is_empty() || block.len() > scene_nodes.len() {
                continue;
            }
            for start in 0..=scene_nodes.len() - block.len() {
                let matches = scene_nodes[start..start + block.len()]
                    .iter()
                    .zip(block.iter())
                    .all(|((_, node), expected)| *node == expected);
                if matches {
                    mapped.insert(
                        dom_node,
                        scene_nodes[start..start + block.len()]
                            .iter()
                            .map(|(id, _)| *id)
                            .collect(),
                    );
                    mapped_z.insert(dom_node, record.z_index);
                    mapped_containing.insert(dom_node, record.containing);
                    break;
                }
            }
        }
        (mapped, mapped_z, mapped_containing)
    }

    fn sync_style(page: &mut Page) {
        if page.dom.invalidation().style {
            page.refresh_styles();
        }
    }

    /// The scene for `page` at this size, rebuilt only when the revision,
    /// stylesheet generation or viewport changed.
    pub fn scene(&mut self, page: &mut Page, width: i32, height: i32) -> &Scene {
        Self::sync_style(page);
        if self.needs_rebuild(page, width, height) {
            self.rebuild(page, width, height);
        } else {
            page.take_invalidation();
        }
        &self.cached.as_ref().unwrap().4
    }

    /// Prepare the next frame's scene without touching a `FrameBuffer`: `None`
    /// when nothing changed. The caller owns the snapshot and may rasterize it
    /// on another thread, keeping DOM/JS/style/layout on the owning thread.
    pub fn prepare_frame(
        &mut self,
        page: &mut Page,
        width: i32,
        height: i32,
    ) -> Option<PreparedFrame> {
        let width = width.max(1);
        let height = height.max(1);
        Self::sync_style(page);
        if self.needs_rebuild(page, width, height) {
            if let Some(prepared) = self.try_patch_hidden_layer(page, width, height) {
                return Some(prepared);
            }
            if let Some(prepared) = self.try_patch_layer_change(page, width, height) {
                return Some(prepared);
            }
            if !self.try_skip_inert_mutations(page, width, height) {
                if let Some(prepared) = self.try_incremental_inflow(page, width, height) {
                    return Some(prepared);
                }
                self.rebuild(page, width, height);
                let scene = &mut self.cached.as_mut().unwrap().4;
                let snapshot = scene.clone();
                let _ = scene.take_damage();
                return Some(PreparedFrame::Full(snapshot));
            }
        }
        page.take_invalidation();
        let generation = page.canvases.generation();
        if generation != self.canvas_generation {
            self.canvas_generation = generation;
            let slots = self.canvas_slots.clone();
            if let Some((_, _, _, _, scene)) = self.cached.as_mut() {
                for (canvas_id, node_id, bounds) in slots {
                    if let Some(node) = page.canvas_scene_node(canvas_id, bounds) {
                        if scene.node(node_id) != Some(&node) {
                            scene.replace(node_id, node);
                        }
                    }
                }
            }
        }
        let damage = match self.cached.as_mut() {
            Some((_, _, _, _, scene)) => scene.take_damage(),
            None => None,
        };
        damage.and_then(|damage| {
            self.cached
                .as_ref()
                .map(|(_, _, _, _, scene)| PreparedFrame::Damage {
                    scene: scene.clone(),
                    damage,
                })
        })
    }

    /// Paint `page` into `frame`, reusing the cached scene and repainting only
    /// damaged regions when only canvases changed since the last paint. A DOM
    /// mutation, stylesheet change or resize lays the page out again and paints
    /// the whole frame. Returns true when `frame` changed.
    pub fn paint_frame(
        &mut self,
        page: &mut Page,
        width: i32,
        height: i32,
        frame: &mut FrameBuffer,
    ) -> bool {
        let width = width.max(1);
        let height = height.max(1);
        match self.prepare_frame(page, width, height) {
            Some(PreparedFrame::Full(scene)) => {
                if frame.width() != width as u32 || frame.height() != height as u32 {
                    *frame = FrameBuffer::new(width as u32, height as u32);
                }
                scene.paint(frame);
                true
            }
            Some(PreparedFrame::Damage { scene, damage }) => {
                scene.paint_damage(frame, damage);
                true
            }
            None => false,
        }
    }
}

fn csp_from_meta(dom: &Dom) -> (ContentSecurityPolicy, bool) {
    let mut csp = ContentSecurityPolicy::new();
    let mut report_only = false;
    for id in dom.elements_by_tag_name("meta") {
        let http_equiv = dom
            .attr(id, "http-equiv")
            .map(|value| value.to_ascii_lowercase());
        match http_equiv.as_deref() {
            Some("content-security-policy") => {
                if let Some(content) = dom.attr(id, "content") {
                    csp.add_header(content);
                }
            }
            Some("content-security-policy-report-only") => {
                if let Some(content) = dom.attr(id, "content") {
                    csp.add_report_only_header(content);
                    report_only = true;
                }
            }
            _ => {}
        }
    }
    (csp, report_only)
}

/// Parse and render one HTML string into a CPU frame.
pub fn render_html(html_text: &str, width: i32, height: i32) -> FrameBuffer {
    Page::parse(html_text).frame(width, height)
}

fn current_unix_seconds() -> u64 {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|elapsed| elapsed.as_secs())
        .unwrap_or(0)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn page_parses_style_and_renders_a_frame() {
        let page = Page::parse(
            "<style>body { background: #102030; color: #ffffff; } .title { font-size: 14px; }</style>\
             <body><div class=\"title\">Hello</div></body>",
        );
        assert_eq!(page.stylesheet.rules.len(), 2);
        let frame = page.frame(120, 40);
        assert_eq!(frame.pixel(100, 0), jawn_ui::Color::rgba(0x10, 0x20, 0x30, 255));
        assert!(page.height(120) > 0);
    }

    #[test]
    fn render_html_handles_an_empty_document() {
        let frame = render_html("", 10, 10);
        assert_eq!(frame.pixel(5, 5), jawn_ui::Color::WHITE);
    }

    #[test]
    fn page_scripts_keep_document_order_and_skip_non_js() {
        let page = Page::parse(
            "<script>first()</script><div><script>second()</script></div>\
             <script type=\"application/json\">{}</script>\
             <script type=\"text/javascript; charset=utf-8\">third()</script>",
        );
        assert_eq!(page.scripts(), vec!["first()", "second()", "third()"]);
    }

    #[test]
    fn run_scripts_evaluates_in_order_and_drains_jobs() {
        use crate::runtime::test_support::RecordingRuntime;
        let page = Page::parse("<script>first()</script><script>second()</script>");
        let mut runtime = RecordingRuntime::new();
        page.run_scripts(&mut runtime).unwrap();
        assert_eq!(runtime.evals, vec!["first()", "second()"]);
        assert_eq!(runtime.drains, 2);
    }

    #[test]
    fn run_scripts_reports_a_missing_backend() {
        let page = Page::parse("<script>1 + 1</script>");
        let mut runtime = NullRuntime;
        let error = page.run_scripts(&mut runtime).unwrap_err();
        assert!(error.message.contains("unavailable"));
    }

    #[test]
    fn run_scripts_for_url_installs_storage_and_cookies() {
        use crate::runtime::test_support::RecordingRuntime;
        let mut page = Page::parse("<script>first()</script>");
        let mut runtime = RecordingRuntime::new();
        page.run_scripts_for_url("https://example.com/app", &mut runtime)
            .unwrap();
        assert!(runtime.evals[0].contains("globalThis.localStorage"));
        assert!(runtime.evals[1].contains("globalThis.fetch"));
        assert!(runtime.evals[2].contains("globalThis.XMLHttpRequest"));
        assert!(runtime.evals[3].contains("globalThis.WebSocket"));
        assert!(runtime.evals[4].contains("globalThis.jawnosIDB"));
        assert!(runtime.evals[5].contains("globalThis.jawnosCaches"));
        assert!(runtime.evals[6].contains("navigator"));
        assert!(runtime.evals[6].contains("serviceWorker"));
        assert!(runtime.evals[7].contains("globalThis.jawnosWebAuthn"));
        assert!(runtime.evals[8].contains("globalThis.jawnosMedia"));
        assert!(runtime.evals[9].contains("globalThis.jawnosWebAudio"));
        assert!(runtime.evals[10].contains("globalThis.jawnosCanvas"));
        assert!(runtime.evals[11].contains("__JAWN_LOCAL_OFFSET_MINUTES__") || runtime.evals[11].contains("CompatDate"));
        assert!(runtime.evals[12].contains("globalThis.Image"));
        assert!(runtime.evals[13].contains("globalThis.jawnosWebGL"));
        assert!(runtime.evals[14].contains("globalThis.RTCPeerConnection"));
        assert!(runtime.evals[15].contains("globalThis.jawnTrust"));
        assert!(runtime.evals[16].contains("globalThis.history"));
        assert!(runtime.evals[17].contains("navigator.clipboard"));
        assert!(runtime.evals[18].contains("globalThis.URL"));
        assert!(runtime.evals[19].contains("globalThis.TextEncoder"));
        assert!(runtime.evals[20].contains("navigator.permissions"));
        assert!(runtime.evals[21].contains("jawnosSandbox"));
        assert_eq!(runtime.evals[22], "first()");
        runtime
            .call_global("__jawn_cookie_set", &["sid=7; Path=/".into()])
            .unwrap();
        assert_eq!(
            page.cookies.header_for("https://example.com/x", 0),
            "sid=7"
        );
        runtime
            .call_global(
                "__jawn_storage_set",
                &["local".into(), "theme".into(), "dark".into()],
            )
            .unwrap();
        assert_eq!(
            page.storage.get_item(
                "https://example.com",
                StorageArea::Local,
                "theme"
            ),
            Some("dark".to_string())
        );
        assert!(runtime
            .call_global("__jawn_fetch", &["GET".into(), "/x".into(), "".into()])
            .is_err(), "the default network is offline");
        let xhr_id = runtime.call_global("__jawn_xhr_create", &[]).unwrap();
        assert!(xhr_id.as_f64().unwrap() >= 1.0, "XHR ids start at 1");
        assert_eq!(page.pump_async(&mut runtime, 1024).unwrap(), 0);
        assert!(runtime.drains > 0, "pump_async drains promise jobs");
        assert_eq!(
            runtime
                .call_global("__jawn_trust_is_secure_context", &["".into()])
                .unwrap(),
            JsValue::Bool(true)
        );
    }

    #[test]
    fn page_sandbox_bridge_applies_policy_and_records_violations() {
        use crate::runtime::test_support::RecordingRuntime;

        let mut page = Page::parse("");
        assert_eq!(page.sandbox_profile(), SandboxProfile::untrusted());
        let mut runtime = RecordingRuntime::new();
        page.install_sandbox_host_functions(&mut runtime).unwrap();
        assert!(runtime
            .evals
            .iter()
            .any(|script| script.contains("jawnosSandbox")));
        assert_eq!(
            runtime
                .call_global("__jawn_sandbox_read", &["/assets/app.css".into()])
                .unwrap(),
            JsValue::Bool(false)
        );
        assert_eq!(page.sandbox_violations().len(), 1);
        page.set_sandbox_profile(SandboxProfile::first_party());
        assert!(page.sandbox_violations().is_empty());
        assert_eq!(
            runtime.call_global("__jawn_sandbox_network", &[]).unwrap(),
            JsValue::Bool(true)
        );
        assert_eq!(
            runtime
                .call_global("__jawn_sandbox_device", &["camera".into()])
                .unwrap(),
            JsValue::Bool(false)
        );
        assert_eq!(page.take_sandbox_violations().len(), 1);
        assert!(page.sandbox_violations().is_empty());
        page.apply_policy(&PagePolicy::untrusted());
        assert_eq!(page.sandbox_profile(), SandboxProfile::untrusted());
    }

    #[test]
    fn page_permission_wiring_uses_the_page_url_and_policy() {
        use crate::runtime::test_support::RecordingRuntime;

        let mut page = Page::parse("");
        page.set_permission_policy(PermissionPolicy::first_party());
        let mut runtime = RecordingRuntime::new();
        page.install_permission_host_functions("https://house.test/app", &mut runtime)
            .unwrap();
        assert!(runtime
            .evals
            .iter()
            .any(|script| script.contains("navigator.permissions")));
        let decision = runtime
            .call_global(
                "__jawn_permission_request",
                &["camera".into(), JsValue::Bool(false)],
            )
            .unwrap();
        assert_eq!(decision, JsValue::String("prompt".into()));
        assert_eq!(page.permissions.prompts().len(), 1);
        assert_eq!(
            page.permissions.prompts()[0].origin,
            "https://house.test"
        );
        page.apply_policy(&PagePolicy::untrusted());
        assert_eq!(page.permission_policy(), &PermissionPolicy::house_untrusted());
    }

    #[test]
    fn page_expires_and_answers_permission_prompts_on_the_house_clock() {
        use crate::runtime::test_support::RecordingRuntime;

        let mut page = Page::parse("");
        page.clock.set_fixed_ms(Some(10_000));
        page.set_permission_policy(PermissionPolicy::first_party());
        let mut runtime = RecordingRuntime::new();
        page.install_permission_host_functions("https://house.test/app", &mut runtime)
            .unwrap();
        assert_eq!(
            runtime
                .call_global(
                    "__jawn_permission_request",
                    &["camera".into(), JsValue::Bool(false)],
                )
                .unwrap(),
            JsValue::String("prompt".into())
        );
        let prompt = page.permissions.prompts()[0].clone();
        assert_eq!(prompt.expires_at_ms, 10_000 + DEFAULT_PROMPT_TIMEOUT_MS);
        assert!(page.expire_permission_prompts().is_empty());

        page.clock.advance_ms(DEFAULT_PROMPT_TIMEOUT_MS as i64 + 1);
        let expired = page.expire_permission_prompts();
        assert_eq!(expired.len(), 1);
        assert_eq!(expired[0].id, prompt.id);
        assert!(page.permissions.requests().iter().any(|request| {
            request.permission == Permission::Camera
                && request.decision == PermissionDecision::Deny
                && !request.stored
        }));
        assert_eq!(page.permissions.prompts().len(), 0);

        assert_eq!(
            runtime
                .call_global(
                    "__jawn_permission_request",
                    &["camera".into(), JsValue::Bool(false)],
                )
                .unwrap(),
            JsValue::String("prompt".into())
        );
        let fresh = page.permissions.prompts()[0].clone();
        assert_eq!(
            page.answer_permission_prompt(fresh.id, PermissionDecision::Allow)
                .unwrap(),
            ("https://house.test".to_string(), Permission::Camera)
        );
        assert_eq!(
            page.permissions.decision("https://house.test", Permission::Camera),
            Some(PermissionDecision::Allow)
        );
        assert_eq!(page.permissions.prompts().len(), 0);
    }

    #[test]
    fn run_scripts_with_routes_installs_the_route_bridge() {
        use crate::runtime::test_support::RecordingRuntime;

        struct Echo;
        impl RouteTransport for Echo {
            fn call(&mut self, call: &RouteCall) -> Result<String, JsError> {
                Ok(format!(
                    "{{\"route\":\"{}\",\"folder\":\"{}\"}}",
                    call.name(),
                    call.param("folder").unwrap_or("")
                ))
            }
        }

        let page = Page::parse("<script>first()</script>");
        let mut runtime = RecordingRuntime::new();
        page.run_scripts_with_routes("https://example.com/app", &mut runtime, Echo)
            .unwrap();
        assert!(runtime.evals[0].contains("globalThis.localStorage"));
        assert!(runtime.evals[1].contains("globalThis.fetch"));
        assert!(runtime.evals[2].contains("globalThis.XMLHttpRequest"));
        assert!(runtime.evals[3].contains("globalThis.WebSocket"));
        assert!(runtime.evals[4].contains("globalThis.jawnosIDB"));
        assert!(runtime.evals[5].contains("globalThis.jawnosCaches"));
        assert!(runtime.evals[6].contains("navigator"));
        assert!(runtime.evals[6].contains("serviceWorker"));
        assert!(runtime.evals[7].contains("globalThis.jawnosWebAuthn"));
        assert!(runtime.evals[8].contains("globalThis.jawnosMedia"));
        assert!(runtime.evals[9].contains("globalThis.jawnosWebAudio"));
        assert!(runtime.evals[10].contains("globalThis.jawnosCanvas"));
        assert!(runtime.evals[11].contains("CompatDate"));
        assert!(runtime.evals[12].contains("globalThis.Image"));
        assert!(runtime.evals[13].contains("globalThis.jawnosWebGL"));
        assert!(runtime.evals[14].contains("globalThis.RTCPeerConnection"));
        assert!(runtime.evals[15].contains("globalThis.jawnTrust"));
        assert!(runtime.evals[16].contains("globalThis.history"));
        assert!(runtime.evals[17].contains("navigator.clipboard"));
        assert!(runtime.evals[18].contains("globalThis.URL"));
        assert!(runtime.evals[19].contains("globalThis.TextEncoder"));
        assert!(runtime.evals[20].contains("navigator.permissions"));
        assert_eq!(runtime.evals[21], JAWNOS_SANDBOX_SHIM_JS.trim());
        assert_eq!(runtime.evals[22], ROUTE_SHIM_JS.trim());
        assert_eq!(runtime.evals[23], "first()");
        let result = runtime
            .call_global(
                "jawnos_route",
                &[
                    "email.count".into(),
                    "folder".into(),
                    "inbox".into(),
                ],
            )
            .unwrap();
        assert_eq!(
            result,
            JsValue::String("{\"route\":\"email.count\",\"folder\":\"inbox\"}".into())
        );
    }

    #[test]
    fn mutating_the_dom_rejects_the_page_and_marks_it_dirty() {
        let mut page = Page::parse(
            "<style>#box { background: #ff0000; height: 10px; }</style>\
             <div id=\"box\"></div>",
        );
        assert!(!page.is_dirty());
        let before = page.frame(20, 20);
        assert_eq!(before.pixel(2, 2), jawn_ui::Color::rgba(255, 0, 0, 255));
        let box_id = page.dom.get_element_by_id("box").unwrap();
        page.dom
            .set_attribute(box_id, "style", "background: #00ff00; height: 10px")
            .unwrap();
        let invalidation = page.take_invalidation();
        assert!(invalidation.style && invalidation.layout);
        assert!(!page.is_dirty(), "flags were consumed");
        assert_eq!(page.revision(), 1);

        page.refresh_styles();
        let after = page.frame(20, 20);
        assert_eq!(after.pixel(2, 2), jawn_ui::Color::rgba(0, 255, 0, 255));
    }

    #[test]
    fn dom_appends_a_node_and_the_next_frame_shows_it() {
        let mut page = Page::parse("<div id=\"host\"></div>");
        let host = page.dom.get_element_by_id("host").unwrap();
        let span = page.dom.create_element("span");
        page.dom.set_text_content(span, "Hi").unwrap();
        page.dom.append_child(host, span).unwrap();
        let frame = page.frame(40, 20);
        let has_ink = (0..40).any(|x| {
            (0..20).any(|y| frame.pixel(x, y) != jawn_ui::Color::WHITE)
        });
        assert!(has_ink, "the appended text painted");
    }

    #[test]
    fn host_frame_and_take_invalidation_clears_the_dirty_flag() {
        let mut page = Page::parse(
            "<style>body { background: #ff0000; }</style><body><div id=\"a\"></div></body>",
        );
        assert!(!page.is_dirty(), "a parsed page starts clean");
        let a = page.dom.get_element_by_id("a").unwrap();
        page.dom
            .set_attribute(a, "style", "background: #00ff00")
            .unwrap();
        assert!(page.is_dirty(), "a DOM write dirties the page");
        // The host renders at the window size and consumes the flags after the
        // frame; without that consume the loop re-rendered on every iteration.
        let _ = page.frame(640, 480);
        let invalidation = page.take_invalidation();
        assert!(
            invalidation.style || invalidation.layout,
            "the frame's style/layout pass queued work"
        );
        assert!(
            !page.is_dirty(),
            "take_invalidation clears the host's dirty check"
        );
        let _ = page.frame(640, 480);
        assert!(!page.is_dirty(), "a same-size frame stays clean");
    }

    #[test]
    fn scene_cache_rebuilds_only_on_a_mutation() {
        let mut page = Page::parse(
            "<style>#box { background: #ff0000; height: 10px; }</style><div id=\"box\"></div>",
        );
        let mut cache = SceneCache::new();
        assert!(!cache.is_cached());
        cache.scene(&mut page, 20, 20);
        assert!(cache.is_cached());
        assert_eq!(cache.rebuild_count(), 1);
        assert_eq!(cache.cached_revision(), Some(0));
        let mut frame = jawn_ui::FrameBuffer::new(20, 20);
        cache.scene(&mut page, 20, 20).paint(&mut frame);
        assert_eq!(frame.pixel(2, 2), jawn_ui::Color::rgba(255, 0, 0, 255));
        cache.scene(&mut page, 20, 20);
        assert_eq!(cache.rebuild_count(), 1, "a clean page reuses the cached scene");

        let box_id = page.dom.get_element_by_id("box").unwrap();
        page.dom
            .set_attribute(box_id, "style", "background: #00ff00; height: 10px")
            .unwrap();
        cache.scene(&mut page, 20, 20);
        assert_eq!(cache.rebuild_count(), 2);
        assert_eq!(cache.cached_revision(), Some(1));
        let mut after = jawn_ui::FrameBuffer::new(20, 20);
        cache.scene(&mut page, 20, 20).paint(&mut after);
        assert_eq!(after.pixel(2, 2), jawn_ui::Color::rgba(0, 255, 0, 255));
        assert!(!page.is_dirty(), "the cache consumed the invalidation flags");

        let style = page.dom.elements_by_tag_name("style")[0];
        page.dom.remove_attribute(box_id, "style").unwrap();
        page.dom
            .set_text_content(style, "#box { background: #0000ff; height: 10px; }")
            .unwrap();
        let mut styled = jawn_ui::FrameBuffer::new(20, 20);
        cache.scene(&mut page, 20, 20).paint(&mut styled);
        assert_eq!(styled.pixel(2, 2), jawn_ui::Color::rgba(0, 0, 255, 255));
        assert_eq!(cache.rebuild_count(), 3);

        let mut narrow = jawn_ui::FrameBuffer::new(40, 20);
        cache.scene(&mut page, 20, 20).paint(&mut narrow);
        assert_eq!(narrow.pixel(19, 5), jawn_ui::Color::rgba(0, 0, 255, 255));
        assert_ne!(
            narrow.pixel(30, 5),
            jawn_ui::Color::rgba(0, 0, 255, 255),
            "the narrow scene does not cover the extra width"
        );
        let mut wide = jawn_ui::FrameBuffer::new(40, 20);
        cache.scene(&mut page, 40, 20).paint(&mut wide);
        assert_eq!(wide.pixel(30, 5), jawn_ui::Color::rgba(0, 0, 255, 255));
        assert_eq!(cache.rebuild_count(), 4);
    }

    #[test]
    fn filtered_stylesheet_cache_reuses_and_follows_generation_and_viewport() {
        let mut page = Page::parse(
            "<style>@media (min-width: 200px) { p { color: #ff0000; } }</style><p>x</p>",
        );
        let a = page.filtered_stylesheet(300, 100);
        let b = page.filtered_stylesheet(300, 100);
        assert!(Arc::ptr_eq(&a, &b), "the same viewport reuses the filtered sheet");
        assert_eq!(a.rules.len(), 1);
        let narrow = page.filtered_stylesheet(100, 100);
        assert_eq!(narrow.rules.len(), 0, "a different viewport filters again");
        let before = page.filtered_stylesheet(300, 100);
        page.set_prefers_reduced_motion(true);
        let after = page.filtered_stylesheet(300, 100);
        assert!(
            !Arc::ptr_eq(&before, &after),
            "a generation bump invalidates the cache"
        );
        let style = page.dom.elements_by_tag_name("style")[0];
        page.dom
            .set_text_content(style, "@media (min-width: 200px) { p { color: #00ff00; } }")
            .unwrap();
        page.refresh_styles();
        let newer = page.filtered_stylesheet(300, 100);
        assert!(
            !Arc::ptr_eq(&after, &newer),
            "a stylesheet parse invalidates the cache"
        );
    }

    #[test]
    fn text_only_dom_change_reuses_computed_styles_and_animation_discovery() {
        let mut page = Page::parse(
            "<style>#a { color: #ff0000; } .spin { animation: s 1s linear infinite; } \
             @keyframes s { from { opacity: 0; } to { opacity: 1; } }</style>\
             <div id=\"a\">one</div><div class=\"spin\">x</div>",
        );
        let _ = page.frame(80, 40);
        let (_, misses) = page.style_cache_stats();
        assert!(misses > 0, "the first frame resolves styles");
        let discoveries = page.animation_discoveries();
        assert!(discoveries >= 1, "the first frame discovers animations");
        let a = page.dom.get_element_by_id("a").unwrap();
        let text = page.dom.children(a)[0];
        page.dom.set_text_content(text, "two").unwrap();
        assert!(
            !page.dom.invalidation().style,
            "a non-empty text update is layout-only"
        );
        let _ = page.frame(80, 40);
        assert_eq!(
            page.style_cache_stats().1,
            misses,
            "the style cache served the text update"
        );
        assert_eq!(
            page.animation_discoveries(),
            discoveries,
            "no animation rediscovery on a text update"
        );
        let a = page.dom.get_element_by_id("a").unwrap();
        page.dom.set_attribute(a, "class", "spin").unwrap();
        let misses_before = page.style_cache_stats().1;
        let _ = page.frame(80, 40);
        assert!(
            page.style_cache_stats().1 > misses_before,
            "a class change to a sheet-named class re-resolves styles (job 00001410)"
        );
        assert!(
            page.animation_discoveries() > discoveries,
            "and rediscovers animations"
        );
    }

    #[test]
    fn refresh_styles_reuses_an_unchanged_sheet_and_parses_a_changed_one() {
        let mut page = Page::parse(
            "<style id=\"s\">#x { color: #ff0000; }</style><div id=\"x\"></div>",
        );
        assert_eq!(page.style_parse_count(), 1, "the initial sheet is parsed once");
        let generation = page.style_generation();
        let x = page.dom.get_element_by_id("x").unwrap();
        page.dom
            .set_attribute(x, "style", "position: relative")
            .unwrap();
        assert!(page.take_invalidation().style, "an attribute dirties style");
        page.refresh_styles();
        assert_eq!(
            page.style_parse_count(),
            1,
            "unchanged <style> text is not re-parsed"
        );
        assert_eq!(page.style_generation(), generation);

        let style = page.dom.get_element_by_id("s").unwrap();
        page.dom
            .set_text_content(style, "#x { color: #0000ff; }")
            .unwrap();
        page.refresh_styles();
        assert_eq!(
            page.style_parse_count(),
            2,
            "changed <style> text re-parses the sheet"
        );
        assert_ne!(page.style_generation(), generation);
    }

    #[test]
    fn scene_cache_paints_canvas_only_frames_without_relayout() {
        let mut page = Page::parse(
            "<style>html, body { margin: 0; padding: 0; } \
             canvas { display: block; width: 10px; height: 10px; }</style>\
             <canvas id=\"c\" data-jawn-canvas=\"1\"></canvas>",
        );
        let canvas_id = page.canvases.create(10, 10);
        assert_eq!(canvas_id, 1);
        let mut cache = SceneCache::new();
        let mut frame = jawn_ui::FrameBuffer::new(20, 20);
        assert!(cache.paint_frame(&mut page, 20, 20, &mut frame));
        assert_eq!(cache.rebuild_count(), 1);
        assert_eq!(cache.canvas_slot_count(), 1, "the canvas node is tracked");
        let before = frame.pixel(5, 5);
        assert_ne!(before, jawn_ui::Color::rgba(255, 0, 0, 255));

        let red = jawn_ui::ImageData {
            width: 10,
            height: 10,
            pixels: vec![jawn_ui::Color::rgba(255, 0, 0, 255); 100],
        };
        page.canvases
            .draw_image_data(canvas_id, &red, 0, 0, 10, 10, 0, 0, 10, 10)
            .unwrap();
        assert!(cache.paint_frame(&mut page, 20, 20, &mut frame));
        assert_eq!(
            cache.rebuild_count(),
            1,
            "a canvas-only frame is not a relayout"
        );
        assert_eq!(frame.pixel(5, 5), jawn_ui::Color::rgba(255, 0, 0, 255));
        assert!(
            !cache.paint_frame(&mut page, 20, 20, &mut frame),
            "an unchanged canvas is a no-op"
        );

        let c = page.dom.get_element_by_id("c").unwrap();
        page.dom
            .set_attribute(c, "style", "width: 10px; height: 10px")
            .unwrap();
        assert!(cache.paint_frame(&mut page, 20, 20, &mut frame));
        assert_eq!(cache.rebuild_count(), 2, "a DOM change still relayouts");
    }

    fn scene_text_contains(scene: &Scene, needle: &str) -> bool {
        scene.nodes().any(|(_, node)| match &node.paint {
            jawn_ui::Paint::Text { text, .. } => text == needle,
            _ => false,
        })
    }

    #[test]
    fn live_form_state_reaches_the_painted_frame() {
        let mut page = Page::parse("<input id=\"c\" type=\"checkbox\">");
        let checkbox = page.dom.get_element_by_id("c").unwrap();
        assert_eq!(page.frame(20, 20).pixel(4, 4), jawn_ui::Color::WHITE);
        page.dom.click(checkbox);
        assert_eq!(page.frame(20, 20).pixel(4, 4), jawn_ui::Color::BLACK);

        let mut page = Page::parse(
            "<form><input id=\"n\" name=\"n\" value=\"Old\"><select id=\"s\" name=\"s\"><option value=\"a\">Alpha</option><option value=\"b\">Beta</option></select></form>",
        );
        let name = page.dom.get_element_by_id("n").unwrap();
        let select = page.dom.get_element_by_id("s").unwrap();
        let scene = page.scene(200, 30);
        assert!(scene_text_contains(&scene, "Old"));
        assert!(scene_text_contains(&scene, "Alpha"));
        page.dom.set_value(name, "New");
        page.dom.set_value(select, "b");
        let scene = page.scene(200, 30);
        assert!(scene_text_contains(&scene, "New"));
        assert!(scene_text_contains(&scene, "Beta"));
        assert!(!scene_text_contains(&scene, "Old"));

        let mut page = Page::parse(
            "<select id=\"m\" multiple><option value=\"a\">Alpha</option><option value=\"b\" selected>Beta</option><option value=\"c\">Gamma</option></select>",
        );
        let multiple = page.dom.get_element_by_id("m").unwrap();
        let scene = page.scene(200, 30);
        assert!(scene_text_contains(&scene, "Beta"));
        page.dom.set_selected_values(multiple, &["a", "c"]);
        let scene = page.scene(200, 30);
        assert!(scene_text_contains(&scene, "Alpha, Gamma"));
        assert!(!scene_text_contains(&scene, "Beta"));

        let mut page = Page::parse("<input id=\"f\" type=\"file\">");
        let file = page.dom.get_element_by_id("f").unwrap();
        let scene = page.scene(240, 30);
        assert!(scene_text_contains(&scene, "Choose File"));
        page.dom.set_files(file, &["a.txt"]);
        let scene = page.scene(240, 30);
        assert!(scene_text_contains(&scene, "a.txt"));
        assert!(!scene_text_contains(&scene, "Choose File"));
    }

    #[test]
    fn page_profile_helpers_persist_and_restore_state() {
        let page = Page::parse("<p>hi</p>");
        let now = current_unix_seconds();
        page.storage
            .set_item("https://example.com", StorageArea::Local, "k", "v")
            .unwrap();
        page.storage
            .set_item("https://example.com", StorageArea::Session, "s", "x")
            .unwrap();
        page.cookies
            .store_set_cookie("https://example.com/", "a=1; Path=/; Max-Age=3600", now)
            .unwrap();
        let path = std::env::temp_dir().join(format!(
            "jawn-web-page-profile-{}-{}.bin",
            std::process::id(),
            now
        ));
        page.save_profile(&path).unwrap();

        let loaded = Page::parse("<p>hi</p>");
        loaded.load_profile(&path).unwrap();
        assert_eq!(
            loaded
                .storage
                .get_item("https://example.com", StorageArea::Local, "k")
                .as_deref(),
            Some("v")
        );
        assert_eq!(
            loaded
                .storage
                .length("https://example.com", StorageArea::Session),
            0
        );
        assert_eq!(loaded.cookies.len(), 1);
        let wire = loaded.cookies.header_for("https://example.com/x", now + 1);
        assert!(wire.contains("a=1"), "{wire}");
        let _ = std::fs::remove_file(&path);
    }

    #[test]
    fn page_profile_load_rejects_corrupt_files_without_changing_state() {
        let page = Page::parse("<p>hi</p>");
        page.storage
            .set_item("https://example.com", StorageArea::Local, "k", "v")
            .unwrap();
        let path = std::env::temp_dir().join(format!(
            "jawn-web-page-profile-bad-{}-{}.bin",
            std::process::id(),
            current_unix_seconds()
        ));
        std::fs::write(&path, b"not a profile").unwrap();
        let error = page.load_profile(&path).unwrap_err();
        assert_eq!(error.kind(), std::io::ErrorKind::InvalidData);
        assert_eq!(
            page.storage
                .get_item("https://example.com", StorageArea::Local, "k")
                .as_deref(),
            Some("v")
        );
        let _ = std::fs::remove_file(&path);
    }

    #[test]
    fn pump_async_fires_due_timers_and_animation_frames_when_visible() {
        use crate::runtime::test_support::RecordingRuntime;
        use std::sync::{Arc, Mutex};

        let mut page = Page::parse("<div></div>");
        let fired = Arc::new(Mutex::new(Vec::new()));
        let rafs = Arc::new(Mutex::new(Vec::new()));
        let mut runtime = RecordingRuntime::new();
        let timers = Arc::clone(&fired);
        runtime
            .define_host_function(
                "__jawn_timer_due",
                Box::new(move |args| {
                    timers
                        .lock()
                        .unwrap()
                        .push(args[0].as_f64().unwrap() as u64);
                    Ok(JsValue::Undefined)
                }),
            )
            .unwrap();
        let frames = Arc::clone(&rafs);
        runtime
            .define_host_function(
                "__jawn_raf_due",
                Box::new(move |args| {
                    frames
                        .lock()
                        .unwrap()
                        .push(args[0].as_f64().unwrap() as u64);
                    Ok(JsValue::Undefined)
                }),
            )
            .unwrap();

        page.timers.set_now(0);
        page.timers.set_timer(1, 10, false).unwrap();
        page.timers.set_timer(2, 20, true).unwrap();
        assert!(page.timers.request_animation_frame(7));
        assert_eq!(page.next_wakeup_ms(), Some(10));
        assert_eq!(
            page.pump_async_at(&mut runtime, 1024, 9).unwrap(),
            1,
            "a presented frame drains the animation frame, not the timer"
        );
        assert!(fired.lock().unwrap().is_empty());
        assert_eq!(*rafs.lock().unwrap(), vec![7]);
        assert_eq!(page.pump_async_at(&mut runtime, 1024, 10).unwrap(), 1);
        assert_eq!(*fired.lock().unwrap(), vec![1]);
        assert_eq!(page.next_wakeup_ms(), Some(20));

        page.set_visible(false);
        assert_eq!(page.next_wakeup_ms(), None);
        assert_eq!(page.pump_async_at(&mut runtime, 1024, 50).unwrap(), 0);
        page.set_visible(true);
        assert_eq!(page.pump_async_at(&mut runtime, 1024, 50).unwrap(), 1);
        assert_eq!(*fired.lock().unwrap(), vec![1, 2]);
        assert!(page.timers.has_timer(2), "the interval stays queued");
    }

    #[test]
    fn policy_bounds_route_bridge_cookies_storage_and_house_stylesheet() {
        use crate::runtime::test_support::RecordingRuntime;

        struct Echo;
        impl RouteTransport for Echo {
            fn call(&mut self, _call: &RouteCall) -> Result<String, JsError> {
                Ok("{}".to_string())
            }
        }

        let mut page = Page::parse(
            "<style>body { color: #ff0000; }</style><body><p>Hello</p></body>",
        );
        let mut policy = PagePolicy::untrusted();
        policy.storage = StoragePolicy::house().allow_origin("https://allowed.test");
        page.apply_policy(&policy);
        assert!(page.house_stylesheet_enabled());
        assert!(!page.stylesheet.user_rules.is_empty());
        assert!(page
            .storage
            .set_item("https://allowed.test", StorageArea::Local, "k", "v")
            .is_ok());
        assert!(page
            .storage
            .set_item("https://other.test", StorageArea::Local, "k", "v")
            .is_err());
        assert!(page
            .cookies
            .store_cookie_from_script("https://allowed.test/", "a=1", 0)
            .is_err());
        assert!(page
            .cookies
            .store_set_cookie("https://allowed.test/", "a=1", 0)
            .is_ok());

        let mut runtime = RecordingRuntime::new();
        let error = page
            .install_route_bridge_with_policy(&mut runtime, &policy, Echo)
            .unwrap_err();
        assert!(error.message.contains("refused"), "{}", error.message);
        assert!(runtime.evals.is_empty());
        let first_party = PagePolicy::first_party();
        page.install_route_bridge_with_policy(&mut runtime, &first_party, Echo)
            .unwrap();
        assert_eq!(runtime.evals.last().unwrap().trim(), ROUTE_SHIM_JS.trim());
        page.apply_policy(&first_party);
        assert!(!page.house_stylesheet_enabled());
        assert!(page.stylesheet.user_rules.is_empty());
    }

    #[test]
    fn run_page_applies_policy_and_contains_script_failures() {
        use crate::runtime::test_support::RecordingRuntime;

        let mut page = Page::parse("<script>ok()</script><script>bad()</script>");
        let mut runtime = RecordingRuntime::new();
        runtime
            .define_host_function(
                "bad",
                Box::new(|_| Err(JsError::new("boom"))),
            )
            .unwrap();
        let policy = PagePolicy::untrusted();
        let report = page
            .run_page("https://example.test/page", &mut runtime, &policy, 100)
            .unwrap();
        assert_eq!(report.executed, 1, "{report:?}");
        assert_eq!(report.failures.len(), 1, "{report:?}");
        assert!(report.failures[0].message.contains("boom"));
        assert!(!page.cookies.policy().accept_script_cookies);
        assert_eq!(page.timers.max_timers(), policy.max_timers);
        assert!(page.house_stylesheet_enabled());
        assert!(runtime.evals.iter().any(|script| script.contains("globalThis.setTimeout")));
        assert!(runtime.evals.iter().any(|script| script.contains("globalThis.document")));
        assert!(runtime.evals.iter().any(|script| script.contains("queueMicrotask")));
        assert_eq!(
            runtime
                .call_global("__jawn_promise_reject", &["late failure".into()])
                .unwrap(),
            JsValue::Bool(true)
        );
        assert_eq!(page.rejection_count(), 1);
        let rejections = page.take_rejections();
        assert_eq!(rejections[0].reason, "late failure");
        assert_eq!(page.rejection_count(), 0);
    }

    #[test]
    fn run_page_installs_media_web_audio_and_the_rest_of_the_browser_host_functions() {
        use crate::runtime::test_support::RecordingRuntime;

        let mut page = Page::parse("<script>first()</script>");
        let mut runtime = RecordingRuntime::new();
        let policy = PagePolicy::untrusted();
        page.run_page("https://example.test/page", &mut runtime, &policy, 100)
            .unwrap();
        let evals = runtime.evals.join("\n");
        for needle in [
            "globalThis.jawnosIDB",
            "globalThis.jawnosCaches",
            "serviceWorker",
            "globalThis.jawnosWebAuthn",
            "globalThis.jawnosMedia",
            "globalThis.jawnosWebAudio",
            "JawnAudioContext",
            "globalThis.jawnosWebGL",
            "globalThis.RTCPeerConnection",
            "globalThis.jawnTrust",
            "globalThis.history",
            "navigator.clipboard",
            "globalThis.URL",
        ] {
            assert!(
                evals.contains(needle),
                "run_page did not install {needle}"
            );
        }
    }

    #[test]
    fn dispatch_event_to_js_reaches_rust_and_shim_listeners() {
        use crate::events::Event;
        use crate::runtime::test_support::RecordingRuntime;
        use std::cell::RefCell;
        use std::rc::Rc;
        use std::sync::{Arc, Mutex};

        let mut page = Page::parse("<button id=\"b\">Go</button>");
        let b = page.dom.get_element_by_id("b").unwrap();
        let seen = Rc::new(RefCell::new(Vec::new()));
        let listener_seen = Rc::clone(&seen);
        page.dom.add_event_listener(b, "ping", false, move |event, _dom| {
            listener_seen
                .borrow_mut()
                .push(event.detail.clone().unwrap_or_default());
        });
        let js_seen = Arc::new(Mutex::new(Vec::new()));
        let mut runtime = RecordingRuntime::new();
        let captured = Arc::clone(&js_seen);
        runtime
            .define_host_function(
                "__jawn_dom_dispatch_js",
                Box::new(move |args| {
                    let kind = args[1].as_str().unwrap_or("").to_string();
                    let detail = args[4].as_str().unwrap_or("").to_string();
                    captured.lock().unwrap().push((kind, detail));
                    Ok(JsValue::Undefined)
                }),
            )
            .unwrap();
        let event = page.dispatch_event_to_js(
            &mut runtime,
            b,
            Event::new("ping").with_detail("hey"),
        );
        assert_eq!(event.kind, "ping");
        assert_eq!(seen.borrow().as_slice(), ["hey"]);
        assert_eq!(
            js_seen.lock().unwrap().as_slice(),
            [("ping".to_string(), "hey".to_string())]
        );
    }

    #[test]
    fn dispatch_event_to_js_forwards_pointer_keyboard_and_focus_fields() {
        use crate::events::{Event, Modifiers};
        use crate::runtime::test_support::RecordingRuntime;
        use std::sync::{Arc, Mutex};

        let mut page = Page::parse("<input id=\"i\"><button id=\"b\">Go</button>");
        let input = page.dom.get_element_by_id("i").unwrap();
        let button = page.dom.get_element_by_id("b").unwrap();
        let mut runtime = RecordingRuntime::new();
        let captured: Arc<Mutex<Vec<Vec<JsValue>>>> = Arc::new(Mutex::new(Vec::new()));
        let seen = Arc::clone(&captured);
        runtime
            .define_host_function(
                "__jawn_dom_dispatch_js",
                Box::new(move |args| {
                    seen.lock().unwrap().push(args.to_vec());
                    Ok(JsValue::Undefined)
                }),
            )
            .unwrap();
        let event = Event::new("keydown")
            .with_key("Enter")
            .with_modifiers(Modifiers::new().shift().ctrl())
            .with_input_type("insertText")
            .with_data("x")
            .with_button(1)
            .with_buttons(3)
            .with_client(12, 34)
            .with_screen(120, 340)
            .with_delta(-2, 5)
            .with_pointer(9, "touch", true)
            .with_related_target(input)
            .with_submitter(button);
        page.dispatch_event_to_js(&mut runtime, button, event);
        let args = captured.lock().unwrap().clone();
        assert_eq!(args.len(), 1);
        let args = &args[0];
        assert_eq!(args[4], JsValue::Undefined, "no detail on this event");
        assert_eq!(args[5], JsValue::String("Enter".into()));
        assert_eq!(args[6], JsValue::Number(3.0), "shift + ctrl bits");
        assert_eq!(args[7], JsValue::String("insertText".into()));
        assert_eq!(args[8], JsValue::String("x".into()));
        assert_eq!(args[9], JsValue::Number(1.0));
        assert_eq!(args[10], JsValue::Number(3.0));
        assert_eq!(args[11], JsValue::Number(12.0));
        assert_eq!(args[12], JsValue::Number(34.0));
        assert_eq!(args[13], JsValue::Number(120.0));
        assert_eq!(args[14], JsValue::Number(340.0));
        assert_eq!(args[15], JsValue::Number(-2.0));
        assert_eq!(args[16], JsValue::Number(5.0));
        assert_eq!(args[17], JsValue::Number(9.0));
        assert_eq!(args[18], JsValue::String("touch".into()));
        assert_eq!(args[19], JsValue::Bool(true));
        assert_eq!(args[20], JsValue::Number(input as f64));
        assert_eq!(args[21], JsValue::Number(button as f64));
    }

    #[test]
    fn page_house_clock_is_host_controlled_and_installed() {
        use crate::runtime::test_support::RecordingRuntime;

        let page = Page::parse("<div></div>");
        let mut runtime = RecordingRuntime::new();
        page.set_clock_fixed_ms(Some(1_234_567));
        page.install_timer_host_functions(&mut runtime, 0).unwrap();
        assert!(runtime.evals[0].contains("globalThis.Date = HouseDate"));
        assert_eq!(
            runtime.call_global("__jawn_clock_now", &[]).unwrap(),
            JsValue::Number(1_234_567.0)
        );
        page.advance_clock_ms(500);
        assert_eq!(page.clock_now_ms(), 1_235_067);
        assert_eq!(
            runtime.call_global("__jawn_clock_now", &[]).unwrap(),
            JsValue::Number(1_235_067.0)
        );
        page.set_clock_fixed_ms(None);
        assert!(page.clock_now_ms() > 1_600_000_000_000);
    }

    #[test]
    fn dom_shim_event_exposes_pointer_keyboard_and_focus_fields() {
        let shim = crate::dom_bindings::DOM_SHIM_JS;
        for needle in [
            "this.key",
            "this.shiftKey",
            "this.clientX",
            "this.deltaY",
            "this.pointerId",
            "this.relatedTarget",
            "this.submitter",
            "__jawn_dom_dispatch_native(\n",
        ] {
            assert!(shim.contains(needle), "{needle} missing from DOM shim");
        }
    }

    #[test]
    fn css_animation_runs_transform_pixels_and_fires_animationend() {
        use crate::runtime::test_support::RecordingRuntime;
        use std::sync::{Arc, Mutex};

        let mut page = Page::parse(
            "<style>\
             @keyframes shrink { from { transform: scale(1); } to { transform: scale(0.5); } }\
             #w { width: 20px; height: 20px; background: #ff0000; }\
             #w.go { animation: shrink 100ms linear forwards; }\
             </style><div id=\"w\"></div>",
        );
        page.set_clock_fixed_ms(Some(1000));
        let w = page.dom.get_element_by_id("w").unwrap();
        let hits = Arc::new(Mutex::new(0usize));
        let hits_clone = Arc::clone(&hits);
        page.dom.add_event_listener(w, "animationend", false, move |_, _| {
            *hits_clone.lock().unwrap() += 1;
        });
        let starts = Arc::new(Mutex::new(0usize));
        let starts_clone = Arc::clone(&starts);
        page.dom.add_event_listener(w, "animationstart", false, move |_, _| {
            *starts_clone.lock().unwrap() += 1;
        });
        page.dom.set_attribute(w, "class", "go").unwrap();
        let frame = page.frame(30, 30);
        assert_eq!(frame.pixel(1, 1), jawn_ui::Color::rgba(255, 0, 0, 255));
        page.advance_clock_ms(50);
        let frame = page.frame(30, 30);
        assert_eq!(
            frame.pixel(1, 1),
            jawn_ui::Color::WHITE,
            "halfway through the scale the old corner is empty"
        );
        assert_eq!(
            frame.pixel(10, 10),
            jawn_ui::Color::rgba(255, 0, 0, 255),
            "the centre stays painted"
        );
        page.advance_clock_ms(60);
        // A frame turn samples the animation end; the event waits for the
        // next pump so DOM and JS listeners receive it in order.
        let _ = page.frame(30, 30);
        assert_eq!(*hits.lock().unwrap(), 0, "events wait for the pump");
        let mut runtime = RecordingRuntime::new();
        page.pump_async_at(&mut runtime, 4096, 1110).unwrap();
        assert_eq!(*starts.lock().unwrap(), 1, "animationstart dispatches once");
        assert_eq!(*hits.lock().unwrap(), 1, "animationend dispatches once");
        page.pump_async_at(&mut runtime, 4096, 1120).unwrap();
        assert_eq!(*hits.lock().unwrap(), 1, "animationend is not repeated");
        assert_eq!(*starts.lock().unwrap(), 1, "animationstart is not repeated");
        let frame = page.frame(30, 30);
        assert_eq!(frame.pixel(1, 1), jawn_ui::Color::WHITE);
        assert_eq!(
            frame.pixel(10, 10),
            jawn_ui::Color::rgba(255, 0, 0, 255),
            "forwards fill keeps the end scale"
        );
        assert_eq!(
            page.next_wakeup_ms(),
            None,
            "a finished animation leaves the page idle"
        );
    }

    #[test]
    fn bounding_rect_and_hit_boxes_follow_a_transform_animation() {
        let mut page = Page::parse(
            "<style>\
             @keyframes shrink { from { transform: scale(1); } to { transform: scale(0.5); } }\
             #w { width: 20px; height: 20px; background: #ff0000; }\
             #w.go { animation: shrink 100ms linear forwards; }\
             </style><div id=\"w\"></div>",
        );
        page.set_clock_fixed_ms(Some(1000));
        let w = page.dom.get_element_by_id("w").unwrap();
        page.dom.set_attribute(w, "class", "go").unwrap();
        let _ = page.frame(40, 40);
        page.advance_clock_ms(50);
        let frame = page.frame(40, 40);
        assert_eq!(
            frame.pixel(1, 1),
            jawn_ui::Color::WHITE,
            "the scaled box no longer covers its old corner"
        );
        let layout = page.layout_bindings();
        let rect = crate::layout_api::bounding_rect_json(&page.dom, &layout, w);
        // 20x20 scaled to .75 around its centre: 2.5..17.5 -> floor/ceil bbox 2..18.
        assert!(rect.contains("\"x\":2"), "{rect}");
        assert!(rect.contains("\"width\":16"), "{rect}");
        let stack = crate::layout_api::elements_from_point_json(&page.dom, &layout, 1, 1);
        assert_eq!(stack, "[]", "the old corner no longer hit-tests the window");
        let centre = crate::layout_api::elements_from_point_json(&page.dom, &layout, 10, 10);
        assert!(centre.contains(&w.to_string()), "{centre}");
        page.advance_clock_ms(60);
        let _ = page.frame(40, 40);
        let layout = page.layout_bindings();
        let rect = crate::layout_api::bounding_rect_json(&page.dom, &layout, w);
        // Forwards fill at scale .5 around the centre: 5..15.
        assert!(rect.contains("\"x\":5"), "{rect}");
        assert!(rect.contains("\"width\":10"), "{rect}");
    }

    #[test]
    fn cursor_at_picks_the_css_cursor_of_the_box_under_the_point() {
        let page = Page::parse(
            "<style>#p { position: fixed; left: 0; top: 0; width: 100px; height: 100px; cursor: default; } #go { cursor: pointer; }</style>\
             <div id=\"p\"><button id=\"go\">Go</button></div>",
        );
        let go = page.dom.get_element_by_id("go").unwrap();
        let document = page.document();
        let boxes = crate::layout::layout_element_boxes(&document, &page.stylesheet, 100, 100);
        let row = boxes
            .iter()
            .find(|row| page.dom.element_at_path(&row.path) == Some(go))
            .expect("button box");
        let (x, y) = (row.x + row.width / 2, row.y + row.height / 2);
        assert_eq!(page.cursor_at(&document, &boxes, 100, 100, x, y), jawn_ui::Cursor::Pointer);
        assert_eq!(page.cursor_at(&document, &boxes, 100, 100, 50, 50), jawn_ui::Cursor::Default);
        assert_eq!(page.cursor_at(&document, &boxes, 100, 100, 150, 150), jawn_ui::Cursor::Auto);
    }
}
