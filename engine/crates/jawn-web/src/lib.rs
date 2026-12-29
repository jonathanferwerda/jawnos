//! JawnOS's own web engine (A), first slice.
//!
//! `jawn-web` parses HTML and CSS, resolves a small cascade, lays out blocks
//! and inline text, and paints into the `jawn-ui` retained scene so the B
//! hosts (Wayland, Android, CPU/wgpu targets) can present it. The parsed page
//! is a live DOM (`dom.rs`) with mutation records, event dispatch
//! (`events.rs`), focus and forms basics (`forms.rs`), and a revision-keyed
//! `SceneCache`; page `<script>` elements run through the neutral `JsRuntime`
//! seam; the default build compiles in no JavaScript backend yet. A page owns
//! its origin-scoped storage (`storage.rs`: cookies, localStorage and
//! sessionStorage) with a durable profile file (`storage.rs` `Profile`), fetch
//! policy/transport with an HTTP cache (`net.rs`,
//! `cache.rs`), `XMLHttpRequest` with queued async streaming (`xhr.rs`) and the
//! WebSocket client (`websocket.rs`; the optional `native-tls` feature adds
//! HTTPS and `wss://`), an accessibility tree (`accessibility.rs`), a
//! download manager (`download.rs`), an origin-scoped IndexedDB core
//! (`indexeddb.rs`), Cache Storage (`cache_storage.rs`), a Canvas 2D core
//! rasterizer and JS shim (`canvas.rs`), a default-deny service-worker guard
//! (`service_worker.rs`), a WebAuthn credential core (`webauthn.rs`), an HTML
//! media element core (`media.rs`), a WebAudio graph core (`audio.rs`) and a
//! transport trust policy (`trust.rs`). Images,
//! media and full form-control layout are later
//! slices while the legacy engines stay the fallback.

mod content_process;
mod dom_bindings;
mod dynamic_assets;
mod ipc;
mod measure;
mod modules;
mod process;
mod sandbox;
mod scripts;
mod page_timers;
#[cfg(test)]
mod page_wiring_tests;
#[cfg(test)]
mod leaf_page_tests;

use std::sync::{Arc, Mutex};

use jawn_ui::{FrameBuffer, Paint, Rect, Scene};

// The dependency-free base lives in `jawn-web-core` (a smaller crate so an
// edit there recompiles only its own codegen); re-export the modules at the
// crate root so every `crate::runtime`, `crate::pins` path is unchanged.
pub use jawn_web_core::{containment, hardening, pins, rejections, runtime, watchdog};
// The text layer (HTML tree, bidi, fonts, text engine, encoding) lives in
// `jawn-web-text`; re-export it at the crate root so `crate::html`, `crate::text`
// and `pub mod font` paths are unchanged.
pub use jawn_web_text::{bidi, encoding, font, html, text};
// The network, storage and policy layer lives in `jawn-web-net`; re-export it
// at the crate root so `crate::net`, `crate::storage`, ... paths are unchanged.
pub use jawn_web_net::{cache, cache_storage, console, console_log, csp, download, history, http2, net, policy, routes, service_worker, spawn, storage, trust, update, url_api, webauthn, websocket, xhr};
// The browser-feature leaves (WebAudio, media elements, WebRTC, clipboard and
// IndexedDB) live in `jawn-web-leaf`; re-export them at the crate root so
// every `crate::audio` / `crate::media` / `crate::rtc` path is unchanged.
pub use jawn_web_leaf::{audio, clipboard, indexeddb, media, rtc};
// The DOM, style, layout and paint layer lives in `jawn-web-dom`; re-export its
// modules at the crate root so `crate::dom`, `crate::style`, `crate::layout`
// paths are unchanged.
pub use jawn_web_dom::{anim, canvas, css, dom, events, forms, image_decode, layout, layout_api, selection, style};
// The accessibility tree and the live AT-SPI bridge live in `jawn-web-a11y`;
// re-export them at the crate root so every `crate::accessibility` and
// `crate::atspi_bridge` path is unchanged.
pub use jawn_web_a11y::{accessibility, atspi_bridge};
// The timer/animation-frame queue and the WebGL core shim live in
// `jawn-web-shims`; re-export them at the crate root so every `crate::timers`
// and `crate::webgl` path is unchanged.
pub use jawn_web_shims::{timers, webgl};
// The host wiring layer (permissions, route bridge, backend selection and the
// jawnjs adapter) lives in `jawn-web-host`; re-export it at the crate root so
// every `crate::permissions`, `crate::route_bridge` and `crate::backend` path
// is unchanged.
pub use jawn_web_host::{backend, permissions, route_bridge};
#[cfg(feature = "jawnjs")]
pub use jawn_web_host::jawnjs_backend;

pub use bidi::{paragraph_direction, visual_runs, Direction, VisualRun};
pub use cache::{CacheLookup, HttpCache};
pub use cache_storage::{Cache, CacheQueryOptions, CacheStorage, CacheStorageError, JAWNOS_CACHES_SHIM_JS};
pub use canvas::{Canvas, Canvas2D, CanvasHub, JAWNOS_CANVAS_SHIM_JS};
pub use csp::{
    parse_report_to, ContentSecurityPolicy, CspReportDelivery, CspReportLog, CspViolation,
    ReportToGroup, MAX_CSP_VIOLATIONS,
};
pub use clipboard::{Clipboard, ClipboardError, JAWNOS_CLIPBOARD_SHIM_JS};
pub use accessibility::{
    activate_accessibility_node, build_accessibility_tree, focus_accessibility_node,
    AccessibilityNode, AtspiEntry, AtspiWalker, Role,
};
pub use atspi_bridge::{
    parse_unix_path, AtspiBridge, AtspiReply, DbusMessage, DbusValue, ATSPI_PREFIX,
    MESSAGE_ERROR, MESSAGE_METHOD_CALL, MESSAGE_METHOD_RETURN, MESSAGE_SIGNAL,
};
#[cfg(unix)]
pub use atspi_bridge::{connect_atspi_bus, serve, serve_with_actions, BusConnection};
pub use audio::{
    device_sink_command, pcm_f32le_bytes, AudioBuffer, AudioContext, AudioError, AudioSink,
    CommandAudioSink, FilterKind, RecordingAudioSink, RenderedAudio, Waveform,
    JAWNOS_WEB_AUDIO_SHIM_JS, MAX_AUDIO_BUFFER_FRAMES,
};
pub use dom_bindings::{
    forward_event_to_js, jquery_capability_report, DOM_SHIM_JS, JQUERY_VERSION,
};
pub use console_log::{
    privacy_filter_text, ConsoleEntry, ConsoleLevel, ConsoleLog, PrivacyFilter,
    DEFAULT_CONSOLE_ENTRIES, DEFAULT_CONSOLE_MESSAGE_BYTES, DEFAULT_CONSOLE_MESSAGES,
};
pub use history::{History, HistoryEntry, HistoryError, JAWNOS_HISTORY_SHIM_JS};
pub use css::{
    AnPlusB, AttributeOperator, AttributeSelector, Combinator, Declaration, Keyframe, Keyframes,
    MediaQuery, PseudoClass, Rule, Selector, SelectorTarget, StyleSheet, HOUSE_STYLESHEET,
};
pub use dom::{
    Dom, DomElement, DomError, Invalidation, MutationKind, MutationObserverId, MutationObserverInit,
    MutationRecord, NodeKind, NodeId, ObserverCallback, DOCUMENT,
};
pub use download::{
    content_disposition_filename, is_attachment_response, sanitize_filename, suggested_filename,
    Download, DownloadControlError, DownloadId, DownloadManager, DownloadResumeError,
};
pub use dynamic_assets::{
    AssetFailure, DynamicAssetReport, MAX_DYNAMIC_PASSES, MAX_DYNAMIC_STYLE_BYTES,
};
pub use events::{Event, EventPhase, Listener, ListenerCallback, ListenerId, Modifiers, PointerCapture};
pub use forms::{ElementState, FormSubmission};
pub use font::{Font, FontError, FontStack, RasterGlyph};
pub use text::{font_stack, set_font_stack, text_node, FontTextEngine, TextEngine};
pub use selection::{DocumentSelection, SelectionPoint};
pub use spawn::{spawn_contained_worker, HostThreadPolicy, PostedHostCall, ThreadBoundary};
pub use hardening::{
    guard_host, host_call_depth, install_integrity, validate_host_name, validate_host_string,
    with_host_boundary, BoundaryError, HostArguments, ReentrancyGuard, MAX_HOST_ARGS,
    INTEGRITY_JS, MAX_HOST_NAME_BYTES, MAX_HOST_REENTRANCY_DEPTH, MAX_HOST_STRING_BYTES,
};
pub use html::{
    count_nodes, parse_with_limit, truncate_document, Document, Element, Node, DEFAULT_MAX_NODES,
};
pub use image_decode::{
    decode_data_url, decode_image, load_image_source, ImageCache, ImageFormat, ImageHub,
    IMAGE_ACCEPT, IMAGE_SHIM_JS, MAX_PAGE_IMAGES,
};
pub use indexeddb::{IndexedDb, IndexedDbError, StoreOptions, INDEXEDDB_SHIM_JS};
pub use content_process::{
    decode_input_event, encode_input_event, parse_content_process_args,
    run_content_process_stdio, ChildStdio, ContentHostStep, ContentProcessConfig,
    ContentProcessOutcome, ContentProcessSession, PumpStatus, SpawnedContentProcess, StdioStream,
    SurfaceInfo, WindowContentHost, WindowNavigation,
};
pub use ipc::{IpcChannel, IpcError, IpcMessage, IPC_PROTOCOL_VERSION, MAX_IPC_LINE_BYTES};
pub use anim::{
    AnimationOverride, AnimationOverrides, AnimationStop, CssAnimations, ANIMATION_FRAME_MS,
};
pub use layout::{
    document_height, layout_element_boxes, layout_element_boxes_with_animations, render_frame,
    render_frame_with_canvases,
    render_frame_with_images, render_frame_with_images_and_animations, render_scene,
    render_scene_with_canvas_slots, render_scene_with_canvas_slots_and_images,
    render_scene_with_canvas_slots_and_images_and_animations, render_scene_with_canvases,
    render_scene_with_images, render_scene_with_images_and_animations, CanvasPlacement, ElementBox,
};
pub use media::{
    DecodedTrackKind, MediaDecoder, MediaElement, MediaError, MediaEvent, MediaFrame, MediaHub,
    MediaKind, MediaProbe, MediaSource, MediaSourceHub, MediaState, MediaTrackInfo,
    SeamMediaDecoder, SourceBuffer, TextTrack, TextTrackCue, TextTrackKind, TextTrackMode,
    JAWNOS_MEDIA_SHIM_JS, MAX_MEDIA_FRAME_PIXELS, MAX_SOURCE_BUFFERS, MAX_SOURCE_BUFFER_BYTES,
    MAX_SOURCE_BUFFER_RANGES, SOURCE_BUFFER_BYTES_PER_SECOND,
};
pub use modules::{
    run_entry_module, static_imports, transform_module, ModuleFailure, ModuleReport,
    TransformedModule, MODULE_REGISTRY_GLOBAL,
};
pub use http2::{
    client_preface, next_stream_id, parse_settings, settings_frame, Http2Connection, Http2Error,
    Http2Frame, DEFAULT_MAX_FRAME_SIZE, FLAG_ACK, FLAG_END_HEADERS, FLAG_END_STREAM, FRAME_DATA,
    FRAME_HEADERS, FRAME_PING, FRAME_SETTINGS, FRAME_WINDOW_UPDATE, HTTP2_PREFACE,
};
pub use net::{
    parse_content_range, parse_retry_after, range_header, resolve_url, Credentials, HeaderMap,
    HttpRequest, HttpResponse, NetError, Network, OfflineTransport, ProxyTransport, RedirectMode,
    ReferrerPolicy, RequestCache, RequestInit, RequestMode, ScriptedTransport, TcpTransport,
    Transport, ACCEPT_ENCODING, FETCH_SHIM_JS, MAX_REDIRECTS, MAX_RETRY_AFTER_SECONDS,
};
pub use pins::{sha256, CertificatePin, CertificatePins, PinError, PinKind};
#[cfg(feature = "native-tls")]
pub use net::NativeTlsTransport;
pub use route_bridge::{
    build_call, LineRouteTransport, RouteBridge, RouteCall, RouteTransport,
    ROUTE_HOST_FUNCTION, ROUTE_SHIM_JS,
};
pub use routes::{
    find as find_route, find_by_path as find_route_by_path, len as route_count, RouteKind,
    RouteSpec, ROUTES,
};
pub use policy::{JQueryPolicy, PagePolicy, PageTrust, ScriptPolicy, StylePolicy};
pub use permissions::{
    Permission, PermissionBroker, PermissionDecision, PermissionError, PermissionPolicy,
    PermissionPrompt, PermissionRequest, DEFAULT_PROMPT_TIMEOUT_MS, JAWNOS_PERMISSIONS_SHIM_JS,
};
pub use process::{
    enforce_sandbox_in_process, ChildHealth, ProcessError, ProcessHost, ProcessId, ProcessLaunch, ProcessPolicy,
    ProcessSpec, ProcessState, ProcessSupervisor, SandboxIsolation, SandboxLimits,
    ViewNavigation,
    DEFAULT_SANDBOX_CPU_MS, DEFAULT_SANDBOX_FILE_SIZE_BYTES, DEFAULT_SANDBOX_MEMORY_BYTES,
    DEFAULT_SANDBOX_OPEN_FILES, MAX_SANDBOX_DEVICES, MAX_SANDBOX_ROOTS,
    CONTENT_PROCESS_FLAG, ProcessTable, SandboxProfile, SiteKey,
};
pub use sandbox::{
    SandboxAction, SandboxAudit, SandboxViolation, SandboxBridge, JAWNOS_SANDBOX_SHIM_JS,
    MAX_SANDBOX_VIOLATIONS,
};
pub use rejections::{
    install_host_functions as install_rejection_host_functions, Rejection, RejectionLog,
    MAX_REJECTION_ENTRIES, MAX_REJECTION_REASON_BYTES, MICROTASK_SHIM_JS,
};
pub use rtc::{
    CaptureConstraints, CaptureFrame, CaptureKind, CaptureTrack, ConnectionState, DataChannelState,
    DescriptionKind, IceCandidate, IceCandidatePair, IceState, RtcConnection, RtcDataChannel,
    RtcError, RtcHub, RtcStats, SessionDescription, SignalingState, TrackKind,
    JAWNOS_RTC_SHIM_JS, MAX_CAPTURE_FRAME_PIXELS, MAX_DATA_CHANNEL_MESSAGE_BYTES,
};
pub use encoding::{
    atob, base64_decode, base64_encode, btoa, text_decode, text_encode, EncodingError,
    ENCODING_SHIM_JS,
};
pub use webgl::{
    WebGlContext, WebGlError, WebGlHub, JAWNOS_WEBGL_SHIM_JS, GL_ALWAYS, GL_BACK, GL_BLEND,
    GL_CLAMP_TO_EDGE, GL_CCW, GL_CULL_FACE, GL_CW, GL_DEPTH_BUFFER_BIT, GL_DEPTH_TEST,
    GL_DST_ALPHA, GL_EQUAL, GL_FRONT, GL_FRONT_AND_BACK, GL_GEQUAL, GL_GREATER, GL_LEQUAL,
    GL_LESS, GL_LINEAR, GL_NEAREST, GL_NEVER, GL_NOTEQUAL, GL_ONE, GL_ONE_MINUS_DST_ALPHA,
    GL_ONE_MINUS_SRC_ALPHA, GL_REPEAT, GL_SRC_ALPHA, GL_TEXTURE_2D, GL_ZERO,
};
pub use url_api::{
    percent_decode_component, percent_encode_component, Url, UrlError, UrlSearchParams,
    JAWNOS_URL_SHIM_JS,
};
pub use console::{Console, ConsoleError, ConsoleTurn};
pub use runtime::{
    run_conformance_scripts, HostFunction, JsConsoleLevel, JsConsoleLine, JsError, JsObject,
    JsRuntime, JsValue, NullRuntime, RuntimeCapabilities, CONFORMANCE_SCRIPTS,
};
pub use scripts::{
    classify_script_type, collect_inline_scripts, collect_script_specs,
    parse_error_location, parse_integrity_metadata, run_document_scripts,
    verify_subresource_integrity, IntegrityMetadata, ScriptFailure, ScriptKind, ScriptReport,
    ScriptSpec, LIFECYCLE_JS,
};
pub use service_worker::{
    ServiceWorkerAttempt, ServiceWorkerError, ServiceWorkerGuard, ServiceWorkerRegistration,
    ServiceWorkerRun, SERVICE_WORKER_SHIM_JS, SERVICE_WORKER_WORKER_SHIM_JS,
};
pub use backend::{
    auto_runtime_name, available_runtime_names, console_capable, host_page_policy,
    normalize_runtime_name, runtime_capabilities_json, select_runtime, RUNTIME_BACKENDS,
};
#[cfg(feature = "jawnjs")]
pub use jawnjs_backend::JawnJsRuntime;
pub use storage::{
    is_public_suffix, load_profile, origin_of, parse_origin, save_profile, url_path, Cookie,
    CookieError, CookieJar, CookiePolicy, Origin, Profile, SameSite, Storage, StorageArea,
    StorageError, StoragePolicy, DEFAULT_STORAGE_QUOTA_BYTES, STORAGE_SHIM_JS,
};
pub use style::{
    compute_style, parse_transform_list, parse_transform_origin, AlignItems, AnimationDirection,
    AnimationFill, AnimationName, AnimationPlayState, AnimationSpec, ComputedStyle, Display,
    Edges, FlexDirection, JustifyContent, TimingFunction, TransformList, TransformOp,
    TransitionProperty, TransitionSpec, MAX_CSS_TRANSITIONS,
};
pub use timers::{
    clamp_delay_ms, install_host_functions as install_timer_host_functions, FramePacer,
    HouseClock, TimerError, TimerId, TimerQueue, DEFAULT_FRAME_INTERVAL_MS, DEFAULT_MAX_TIMERS,
    MAX_FRAME_INTERVAL_MS, MAX_TIMER_DELAY_MS, MIN_FRAME_INTERVAL_MS, MIN_TIMER_DELAY_MS,
    TIMER_SHIM_JS,
};
pub use containment::{contain, CrashLog, CrashReport, MAX_CRASH_REPORTS};
pub use measure::{measure_page, sample_process, Measurement, ProcessSample};
pub use webauthn::{
    Assertion, Credential, WebAuthn, WebAuthnError, JAWNOS_WEBAUTHN_SHIM_JS,
    NAVIGATOR_CREDENTIALS_SHIM_JS,
};
pub use watchdog::{ScriptWatchdog, WatchdogBudget, WatchdogLimits, WatchdogStop};
pub use trust::{
    is_secure_context, parse_hsts_header, HstsEntry, TrustPolicy, MAX_HSTS_AGE_SECONDS,
    TRUST_SHIM_JS,
};
pub use update::{
    apply_staged_host_update, check_staged_host, host_previous_path, read_manifest_sidecar,
    rollback_staged_host, staged_host_manifest, update_manifest_path, update_state_path,
    write_manifest_sidecar, EngineVersion, UpdateCadence, UpdateChannel, UpdateError, UpdatePolicy,
    UpdateStatus, UpdateManifest, HOST_PREVIOUS_SUFFIX, HOUR_MS, UPDATE_MANIFEST_SUFFIX,
    UPDATE_STATE_SUFFIX,
};
pub use websocket::{
    accept_key, close_payload, compress_permessage_deflate, connect_tcp, decode_frame,
    decompress_permessage_deflate, generate_client_key, handshake_request,
    handshake_request_with_headers, parse_close_code, parse_permessage_deflate, validate_handshake, Frame, MemoryStream,
    MessageAssembler, OpCode, PerMessageDeflate, WebSocket, WebSocketError, WebSocketHub,
    WebSocketMessage, WebSocketPoll, WebSocketState, WebSocketStream, MAX_PERMESSAGE_DEFLATE_BYTES,
    WEBSOCKET_GUID, WEBSOCKET_SHIM_JS, MAX_QUEUED_SEND_BYTES,
};
#[cfg(feature = "native-tls")]
pub use websocket::connect_tls;
pub use xhr::{XhrHub, XhrReadyState, XmlHttpRequest, XHR_SHIM_JS};

/// How often the host loop polls a live async resource (an open WebSocket or
/// a streaming XHR) when no timer is due sooner.
pub const ASYNC_POLL_MS: u64 = 50;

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
    jquery_policy: JQueryPolicy,
    style_snapshot: Arc<Mutex<StyleSheet>>,
    /// The CSS source and house-sheet flag the stylesheet was last parsed
    /// from, so an element style/attribute write reuses the parsed sheet.
    style_source: String,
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
    dynamic_assets: dynamic_assets::DynamicAssetState,
    dom_slot: Option<dom_bindings::DomSlot>,
    pub rtc: RtcHub,
    pub csp: ContentSecurityPolicy,
    pub clipboard: Clipboard,
    pub history: History,
    pub permissions: PermissionBroker,
    pub sandbox: SandboxBridge,
    permission_policy: PermissionPolicy,
    /// Report-only CSP violations (never blocking, only reported).
    csp_reports: crate::csp::CspReportLog,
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
            style_snapshot: Arc::new(Mutex::new(StyleSheet::default())),
            style_source: String::new(),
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
            style_snapshot,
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

    /// Lay the page out into a retained scene for the given viewport size.
    pub fn scene(&self, width: i32, height: i32) -> Scene {
        self.set_viewport(width, height);
        self.prepare_style_cache(width, height);
        self.preload_page_images();
        let document = self.document();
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
        self.preload_page_images();
        let document = self.document();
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
        self.preload_page_images();
        let document = self.document();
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
        let Some(url) = self.loaded_page_url() else {
            return 0;
        };
        let document = self.document();
        self.image_cache
            .preload_document(&url, &document, &self.network, &self.cookies)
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
    fn prepare_style_cache(&self, width: i32, height: i32) {
        let key = (
            self.dom.style_revision(),
            self.base_style_generation(),
            width.max(1),
            height.max(1),
        );
        if let Ok(mut cache) = self.style_cache.lock() {
            cache.prepare(key);
        }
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
        /* Advance the CSS animation timeline first: sampling runs no page
           script, and its events are dispatched below once the DOM host slot
           is linked so JS listeners see the live DOM. */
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
        // Page-callback JS errors (a throwing timer/XHR/raf/job) are collected
        // with their source label and contained per turn instead of propagating
        // through `?` on the first failure, which aborted the turn and dropped
        // sibling due callbacks already dequeued by `take_due` (job 00000294).
        let mut pump_errors: Vec<String> = Vec::new();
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
        self.timers.set_now(now_ms);
        let mut timer_events = 0usize;
        for id in self.timers.take_due(now_ms) {
            match crate::containment::contain("timer", || {
                runtime.call_global("__jawn_timer_due", &[JsValue::Number(id as f64)])
            }) {
                Ok(Ok(_)) => {
                    timer_events += 1;
                }
                Ok(Err(error)) => {
                    pump_errors.push(format!("[timer id={:?}] {}", id, pump_error_text(&error)));
                }
                Err(message) => {
                    self.crashes.record("timer", message);
                }
            }
        }
        for id in self.timers.take_animation_frames() {
            match crate::containment::contain("raf", || {
                runtime.call_global(
                    "__jawn_raf_due",
                    &[JsValue::Number(id as f64), JsValue::Number(now_ms as f64)],
                )
            }) {
                Ok(Ok(_)) => {
                    timer_events += 1;
                }
                Ok(Err(error)) => {
                    pump_errors.push(format!("[raf id={:?}] {}", id, pump_error_text(&error)));
                }
                Err(message) => {
                    self.crashes.record("raf", message);
                }
            }
        }
        match crate::containment::contain("jobs", || runtime.drain_jobs()) {
            Ok(Ok(_)) => {}
            Ok(Err(error)) => {
                pump_errors.push(format!("[jobs] {}", pump_error_text(&error)));
            }
            Err(message) => {
                self.crashes.record("jobs", message);
            }
        }
        /* Timers, animation frames and promise jobs leave temporary objects
           behind (a frame's styles, paths and arrays). Give the backend a
           turn-boundary collection point when no turn-local value is live on a
           Rust frame, so a long-lived page (the Guide companion's paint loop)
           does not walk into the runtime heap budget. The jawnjs backend
           throttles the expensive full mark/sweep to heap growth, elapsed time
           and near-cap pressure (job 00000397); explicit teardown and
           worker/safepoint GC stay full. */
        let _ = runtime.collect_garbage_turn(now_ms);
        // Return the labelled callback error only after the whole turn ran, so
        // the host bin keeps logging `jawn-web: pump: ...` while sibling timers,
        // later XHR/WS events and turn-end GC were not starved. A caught
        // host-shim panic (Err arm above) is the only thing recorded as a crash
        // that may ask for a view reload; a page script throw is contained.
        if !pump_errors.is_empty() {
            return Err(JsError::new(pump_errors.join("; ")));
        }
        Ok(xhr_events + websocket_events + timer_events)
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
    /// immediately while an XHR fetches/streams or a socket connects/closes, and
    /// polls an open socket every `ASYNC_POLL_MS` so incoming messages reach the
    /// page without a timer. A hidden page sleeps until its next timer so an
    /// occluded view costs no wakeups.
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
        let immediate = self.xhr.has_pending() || self.websockets.needs_immediate_pump();
        let open_socket = self.websockets.has_open_socket();
        let deadline = if immediate || open_socket {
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
        self.install_rtc_host_functions(runtime)?;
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
        self.install_rtc_host_functions(runtime)?;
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
        self.install_rtc_host_functions(runtime)?;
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
        self.install_rtc_host_functions(runtime)?;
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
        self.install_rtc_host_functions(runtime)?;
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
}

impl SceneCache {
    pub fn new() -> SceneCache {
        SceneCache::default()
    }

    pub fn invalidate(&mut self) {
        self.cached = None;
        self.canvas_slots.clear();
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

    fn rebuild(&mut self, page: &mut Page, width: i32, height: i32) {
        let (scene, placements) = page.scene_with_canvas_slots(width, height);
        page.take_invalidation();
        self.canvas_slots = Self::map_canvas_slots(&scene, placements);
        self.canvas_generation = page.canvases.generation();
        self.cached = Some((
            width,
            height,
            page.dom.revision(),
            page.style_generation(),
            scene,
        ));
        self.rebuilds += 1;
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
        Self::sync_style(page);
        if self.needs_rebuild(page, width, height) {
            self.rebuild(page, width, height);
            if frame.width() != width as u32 || frame.height() != height as u32 {
                *frame = FrameBuffer::new(width as u32, height as u32);
            }
            let scene = &mut self.cached.as_mut().unwrap().4;
            scene.paint(frame);
            let _ = scene.take_damage();
            return true;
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
        if let Some(damage) = damage {
            if let Some((_, _, _, _, scene)) = self.cached.as_ref() {
                scene.paint_damage(frame, damage);
            }
            return true;
        }
        false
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
        page.dom.set_attribute(a, "class", "other").unwrap();
        let misses_before = page.style_cache_stats().1;
        let _ = page.frame(80, 40);
        assert!(
            page.style_cache_stats().1 > misses_before,
            "a class change re-resolves styles"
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
}
