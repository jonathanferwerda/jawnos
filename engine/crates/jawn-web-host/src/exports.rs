//! Crate-root re-exports of the `jawn-web-host` engine layers.
//!
//! Every sibling layer module and the host modules are re-exported here so
//! `jawn-web` keeps its established `crate::...` and public paths unchanged.

use crate::{backend, content_process, dom_bindings, dynamic_assets, ipc, measure, modules, page_timers, permissions, process, route_bridge, sandbox, scripts};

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
pub use jawn_web_a11y::{accessibility, atspi_bridge, atspi_host};
// The timer/animation-frame queue and the WebGL core shim live in
// `jawn-web-shims`; re-export them at the crate root so every `crate::timers`
// and `crate::webgl` path is unchanged.
pub use jawn_web_shims::{timers, webgl};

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
// The host-side AT-SPI service (job 00000313): shared state between a host
// loop and its session accessibility bus thread.
pub use atspi_host::{AtspiHost, HostA11yRequest};
#[cfg(unix)]
pub use atspi_host::serve_host;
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
pub use indexeddb::{IndexedDb, IndexedDbError, IndexedDbPolicy, StoreOptions, INDEXEDDB_SHIM_JS};
pub use content_process::{
    decode_input_event, encode_input_event, parse_content_process_args,
    run_content_process_stdio, AccessibilityAction, ChildStdio, ContentHostStep,
    ContentProcessConfig, ContentProcessOutcome, ContentProcessSession, PumpStatus,
    SpawnedContentProcess, StdioStream, SurfaceInfo, WindowContentHost, WindowNavigation,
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
    Permission, PermissionBroker, PermissionCaptureGrant, PermissionDecision, PermissionError,
    PermissionPolicy, PermissionPrompt, PermissionRequest, DEFAULT_PROMPT_TIMEOUT_MS,
    JAWNOS_PERMISSIONS_SHIM_JS,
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
    CaptureConstraints, CaptureFrame, CaptureGrant, CaptureKind, CaptureTrack, ConnectionState,
    DataChannelState, DescriptionKind, IceCandidate, IceCandidatePair, IceState, RtcConnection,
    RtcDataChannel, RtcError, RtcHub, RtcStats, SessionDescription, SignalingState, TrackKind,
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
pub use crate::jawnjs_backend::JawnJsRuntime;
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

