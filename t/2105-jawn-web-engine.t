# tests-for: engine/Cargo.toml engine/Cargo.lock engine/crates/jawn-web/ engine/crates/jawn-web-a11y/ engine/crates/jawn-web-shims/ engine/crates/jawn-web-host/ engine/crates/jawn-web-leaf/ engine/crates/jawn-web-text/src/font.rs engine/crates/jawn-web/tests/a3_font_stack.rs engine/crates/jawn-web-core/src/runtime.rs engine/crates/jawn-web-net/src/policy.rs engine/crates/jawn-web-core/src/rejections.rs engine/crates/jawn-web-host/src/scripts.rs engine/crates/jawn-web-host/src/modules.rs engine/crates/jawn-web-shims/src/timers.rs engine/crates/jawn-web-host/src/process.rs engine/crates/jawn-web-host/src/permissions.rs engine/crates/jawn-web-net/src/storage.rs engine/crates/jawn-web-net/src/net.rs engine/crates/jawn-web-net/src/websocket.rs engine/crates/jawn-web-net/src/xhr.rs engine/crates/jawn-web-net/src/cache.rs docs/compositor-backed-engine.md docs/webengine-interface.md docs/engine-a-compatibility.md engine/crates/jawn-web-text/src/lib.rs engine/crates/jawn-web-text/src/html.rs engine/crates/jawn-web-text/src/bidi.rs engine/crates/jawn-web-text/src/text.rs engine/crates/jawn-web-text/src/encoding.rs engine/crates/jawn-web-text/
# covers:    A is JawnOS's own jawn-web engine: the first slice parses HTML and
#            CSS, resolves a small cascade, lays out blocks and inline text and
#            paints through the jawn-ui scene; the docs no longer reject building
#            our own browser engine.

use strict;
use warnings;

use Cwd qw(abs_path);
use File::Temp qw(tempdir);
use FindBin;
use Test::More;
use File::Slurp qw(read_file);

my $root = abs_path("$FindBin::Bin/..");
my $manifest = "$root/engine/Cargo.toml";
my $crate = "$root/engine/crates/jawn-web";
my $domdir = "$root/engine/crates/jawn-web-dom";
my $a11ydir = "$root/engine/crates/jawn-web-a11y";
my $shims = "$root/engine/crates/jawn-web-shims";
my $host = "$root/engine/crates/jawn-web-host";
my $netdir = "$root/engine/crates/jawn-web-net";
my $jtext = "$root/engine/crates/jawn-web-text";
my $core = "$root/engine/crates/jawn-web-core";
my $leaf = "$root/engine/crates/jawn-web-leaf";

like(read_file($manifest), qr/"crates\/jawn-web"/,
	'jawn-web is a Cargo workspace member');
like(read_file("$crate/Cargo.toml"), qr/^name = "jawn-web"$/m,
	'the crate manifest names jawn-web');
like(join('', map { read_file("$host/src/$_") } qw(lib.rs page.rs exports.rs)), qr/pub struct Page/,
	'the public API exposes a parsed page');
like(join('', map { read_file("$host/src/$_") } qw(lib.rs page.rs exports.rs)), qr/pub fn render_html/,
	'and a parse-render convenience');
like(read_file("$jtext/src/html.rs"), qr/pub fn parse/,
	'the HTML tokenizer/tree builder is present');
like(read_file("$domdir/src/css.rs"), qr/pub struct StyleSheet/,
	'the CSS parser and stylesheet are present');
like(read_file("$domdir/src/style.rs"), qr/pub struct ComputedStyle/,
	'style computation is present');
like(read_file("$domdir/src/layout.rs"), qr/pub fn render_scene/,
	'layout paints into the retained scene');
like(read_file("$domdir/src/layout.rs"),
	qr/fn inline_text_wraps_within_the_block_width/,
	'and carries a wrapping test');
like(read_file("$crate/examples/render.rs"), qr/render_html/,
	'a render example writes a frame');
like(read_file("$crate/src/bin/jawn_web.rs"), qr/Page::parse/,
	'a staged host binary parses a page');
like(read_file("$crate/src/bin/jawn_web.rs"), qr/WaylandWindow::open/,
	'and can present it in a Wayland toplevel');
like(read_file("$crate/Cargo.toml"), qr/^wayland = \["jawn-ui\/wayland", "jawn-web-host\/wayland"\]$/m,
	'the wayland feature opts into the jawn-ui adapter');
like(read_file("$crate/Cargo.toml"), qr/name = "jawn-web"[\s\S]*required-features = \["wayland"\]/,
	'the host bin is gated on wayland');
like(read_file("$root/scripts/build_web.pl"), qr/jawn-web/,
	'and scripts/build_web.pl stages it');
like(read_file("$core/src/runtime.rs"), qr/pub trait JsRuntime/,
	'the neutral JavaScript runtime seam is present');
like(read_file("$core/src/runtime.rs"), qr/pub struct NullRuntime/,
	'and a dependency-free default backend');
like(join('', map { read_file("$host/src/$_") } qw(lib.rs page.rs exports.rs)), qr/pub fn run_scripts/,
	'pages evaluate scripts through the seam');
like(read_file("$crate/Cargo.toml"), qr/^jawnjs = \["dep:jawnjs", "jawn-web-host\/jawnjs"\]$/m,
	'the jawnjs backend is an opt-in feature');
like(read_file($manifest), qr/\[profile\.release\][^\[]*incremental = true/s,
	'the release profile is incremental so a jawn-web edit recompiles only its own codegen');
ok(!-e "$crate/build.rs", 'there is no embedded-VM build script any more');
ok(!-e "$crate/src/spidermonkey.rs", 'no SpiderMonkey runtime module remains');
ok(!-e "$crate/c/spidermonkey_shim.cpp", 'no SpiderMonkey C shim remains');
like(read_file("$domdir/src/dom.rs"), qr/pub struct Dom/,
	'the live DOM module is present');
like(read_file("$domdir/src/dom.rs"), qr/pub fn query_selector/,
	'with selector queries');
like(read_file("$domdir/src/dom.rs"), qr/pub fn append_child/,
	'and tree mutation');
like(read_file("$domdir/src/dom.rs"), qr/pub struct Invalidation/,
	'and style/layout invalidation flags');
like(read_file("$domdir/src/events.rs"), qr/pub fn dispatch_event/,
	'event dispatch walks the DOM');
like(read_file("$domdir/src/events.rs"), qr/pub fn add_event_listener/,
	'with capture and bubble listeners');
like(read_file("$domdir/src/events.rs"), qr/pub fn with_pointer/,
	'events carry mouse, wheel and pointer fields');
like(read_file("$domdir/src/forms.rs"), qr/pub fn form_data/,
	'forms collect successful control data');
like(read_file("$domdir/src/forms.rs"), qr/pub fn submit_form/,
	'and validate, dispatch and submit');
like(join('', map { read_file("$host/src/$_") } qw(lib.rs page.rs exports.rs)), qr/pub dom: Dom/,
	'the page owns the live DOM');
like(read_file("$domdir/src/style.rs"), qr/pub enum FlexDirection/,
	'flexbox style properties are modelled');
like(read_file("$domdir/src/layout.rs"), qr/fn layout_flex_row/,
	'and row/column flex containers lay out');
like(read_file("$jtext/src/bidi.rs"), qr/pub fn visual_runs/,
	'the bidi seam resolves visual runs');
like(read_file("$domdir/src/style.rs"), qr/pub enum FloatSide/,
	'float and clear properties are modelled');
like(read_file("$domdir/src/layout.rs"),
	qr/fn float_left_pushes_following_text_to_the_right/,
	'and floats wrap inline content and clear blocks');
like(read_file("$domdir/src/dom.rs"), qr/pub fn inner_html/,
	'the DOM serializes inner HTML');
like(read_file("$domdir/src/dom.rs"), qr/pub fn take_mutations/,
	'and records mutations');
like(read_file("$domdir/src/events.rs"), qr/pub fn stop_immediate_propagation/,
	'event dispatch supports immediate stop');
like(read_file("$domdir/src/forms.rs"), qr/pub fn focus/,
	'focus dispatches focus and blur');
like(read_file("$domdir/src/forms.rs"), qr/pub fn is_disabled/,
	'forms handle disabled fieldsets');
like(join('', map { read_file("$host/src/$_") } qw(lib.rs page.rs exports.rs)), qr/pub struct SceneCache/,
	'the page scene cache consumes invalidation');
like(read_file("$netdir/src/storage.rs"), qr/pub struct CookieJar/,
	'the cookie jar is present');
like(read_file("$netdir/src/storage.rs"), qr/pub struct Storage/,
	'and origin-scoped Web Storage');
like(join('', map { read_file("$host/src/$_") } qw(lib.rs page.rs exports.rs)), qr/pub fn run_scripts_for_url/,
	'pages install storage host functions before scripts');
like(read_file("$netdir/src/storage.rs"), qr/pub struct Profile/,
	'a durable profile persists cookies and local storage');
like(read_file("$netdir/src/storage.rs"), qr/fn save_profile\b/,
	'and saves/loads it to disk');
like(read_file("$netdir/src/net.rs"), qr/pub struct HttpResponse/,
	'HTTP responses are modelled');
like(read_file("$netdir/src/net.rs"), qr/pub trait Transport/,
	'the transport seam is present');
like(read_file("$netdir/src/net.rs"), qr/pub fn resolve_url/,
	'and URLs resolve against a page');
like(join('', map { read_file("$host/src/$_") } qw(lib.rs page.rs exports.rs)), qr/pub network: Network/,
	'the page owns a network');
like(read_file("$domdir/src/css.rs"), qr/pub enum Combinator/,
	'selector combinators are modelled');
like(read_file("$domdir/src/css.rs"), qr/pub struct AttributeSelector/,
	'and attribute selectors');
like(read_file("$domdir/src/dom.rs"), qr/pub fn add_mutation_observer/,
	'the DOM has a mutation observer registry');
like(read_file("$domdir/src/dom.rs"), qr/pub fn flush_mutation_observers/,
	'with batched delivery');
like(read_file("$netdir/src/websocket.rs"), qr/pub struct WebSocket\b/,
	'the WebSocket client is present');
like(read_file("$netdir/src/websocket.rs"), qr/pub fn accept_key/,
	'with RFC 6455 handshake support');
like(read_file("$netdir/src/xhr.rs"), qr/pub struct XhrHub/,
	'XHR instances are managed per page');
like(join('', map { read_file("$host/src/$_") } qw(lib.rs page.rs exports.rs)), qr/pub xhr: XhrHub/,
	'and the page owns the XHR hub');
like(read_file("$domdir/src/css.rs"), qr/pub enum PseudoClass/,
	'pseudo-class selectors are modelled');
like(read_file("$domdir/src/dom.rs"), qr/fn bake_control_state/,
	'live form state bakes into the layout snapshot');
like(read_file("$domdir/src/style.rs"), qr/fn apply_form_control_ua/,
	'form controls get UA box defaults');
like(read_file("$domdir/src/layout.rs"), qr/fn control_label/,
	'and paint their labels and boxes');
like(read_file("$netdir/src/cache.rs"), qr/pub struct HttpCache/,
	'the HTTP cache is present');
like(read_file("$netdir/src/cache.rs"), qr/pub enum CacheLookup/,
	'with fresh and revalidate lookups');
like(read_file("$netdir/src/xhr.rs"), qr/pub fn send_async/,
	'XHR queues async requests');
like(read_file("$netdir/src/xhr.rs"), qr/pub fn pump\b/,
	'and streams them through the hub pump');
like(read_file("$netdir/src/xhr.rs"), qr/pub fn pump_at\b/,
	'XHR has an explicit-clock timeout pump');
like(read_file("$netdir/src/xhr.rs"), qr/pub fn send_async_at\b/,
	'and a timed async send');
like(read_file("$netdir/Cargo.toml"), qr/native-tls = \["dep:native-tls"\]/,
	'native-tls is an opt-in feature');
like(read_file("$netdir/src/net.rs"), qr/pub struct NativeTlsTransport/,
	'the HTTPS transport is present');
like(read_file("$netdir/src/websocket.rs"), qr/pub fn connect_tls/,
	'and WebSocket has a wss connection');
like(read_file("$domdir/src/css.rs"), qr/pub fn matches_tree/,
	'selector matching resolves siblings in the parsed tree');
like(read_file("$domdir/src/forms.rs"), qr/pub fn selected_values/,
	'multiple selects expose all selected values');
like(read_file("$domdir/src/forms.rs"), qr/fn matches_pattern/,
	'pattern constraints validate text inputs');
like(read_file("$domdir/src/layout.rs"), qr/fn select_label/,
	'and multiple select labels join');
like(read_file("$domdir/src/forms.rs"), qr/pub fn control_validity/,
	'controls expose constraint validity');
like(read_file("$domdir/src/forms.rs"), qr/pub fn tab_order/,
	'focus order follows tabindex');
like(read_file("$domdir/src/forms.rs"), qr/pub fn focus_next/,
	'and tab navigation moves focus');
like(read_file("$domdir/src/css.rs"), qr/fn tree_control_validity/,
	'parsed-tree selectors check validity');
like(read_file("$netdir/src/websocket.rs"), qr/pub struct WebSocketHub/,
	'the WebSocket event-loop hub is present');
like(read_file("$netdir/src/websocket.rs"), qr/pub fn poll_message/,
	'with non-blocking message polling');
like(read_file("$netdir/src/websocket.rs"), qr/pub fn handshake_request_with_headers/,
	'handshakes carry page Origin and Cookie headers');
like(read_file("$netdir/src/websocket.rs"), qr/fn handshake_headers_carry_page_origin_and_cookies/,
	'and a test covers them');
like(read_file("$host/src/dom_bindings.rs"), qr/__jawn_dom_set_value/,
	'DOM bindings expose form state values');
like(read_file("$host/src/dom_bindings.rs"), qr/fn form_state_and_focus_host_functions_update_the_dom/,
	'and focus is bound with a test');
like(read_file("$jtext/src/html.rs"), qr/fn textarea_and_title_are_rcdata_and_decode_entities/,
	'textarea and title parse as RCDATA with a test');
like(read_file("$netdir/src/xhr.rs"), qr/fn set_response_type/,
	'XHR supports responseType');
like(read_file("$netdir/src/xhr.rs"), qr/pub fn set_override_mime_type/,
	'XHR supports overrideMimeType');
like(read_file("$netdir/src/xhr.rs"), qr/XMLHttpRequestUpload/,
	'and an upload event object');
like(read_file("$netdir/src/cache.rs"), qr/fn request_cache_control_directives_bypass_or_revalidate/,
	'the cache honours request Cache-Control with a test');
like(read_file("$netdir/src/cache.rs"), qr/fn age_header_reduces_freshness/,
	'the cache honours Age and immutable directives');
like(read_file("$netdir/src/cache_storage.rs"), qr/pub struct CacheStorage/,
	'the Cache Storage core store is present');
like(read_file("$netdir/src/cache_storage.rs"), qr/pub const JAWNOS_CACHES_SHIM_JS/,
	'with host functions and a JS shim');
like(join('', map { read_file("$host/src/$_") } qw(lib.rs page.rs exports.rs)), qr/pub fn install_cache_storage_host_functions/,
	'and page Cache Storage wiring');
like(read_file("$domdir/src/canvas.rs"), qr/pub struct Canvas2D/,
	'the Canvas 2D core rasterizer is present');
like(read_file("$domdir/src/canvas.rs"), qr/pub fn fill_polygon/,
	'with rectangle, line and polygon painting');
like(read_file("$domdir/src/css.rs"), qr/pub struct MediaQuery/,
	'CSS media queries are modelled');
like(read_file("$domdir/src/css.rs"), qr/pub fn for_viewport/,
	'and the stylesheet filters rules for a viewport');
like(read_file("$netdir/src/webauthn.rs"), qr/pub struct WebAuthn/,
	'the WebAuthn credential core is present');
like(read_file("$netdir/src/webauthn.rs"), qr/pub fn authenticate/,
	'with assertions and a signature counter');
like(join('', map { read_file("$host/src/$_") } qw(lib.rs page.rs exports.rs)), qr/pub fn install_webauthn_host_functions/,
	'and page WebAuthn wiring');
like(read_file("$leaf/src/media.rs"), qr/pub struct MediaElement/,
	'the media element core is present');
like(read_file("$leaf/src/media.rs"), qr/pub struct MediaHub/,
	'with a media hub and host functions');
like(join('', map { read_file("$host/src/$_") } qw(lib.rs page.rs exports.rs)), qr/pub fn install_media_host_functions/,
	'and page media wiring');
like(read_file("$leaf/src/audio.rs"), qr/pub struct AudioContext/,
	'the WebAudio graph core is present');
like(read_file("$leaf/src/audio.rs"), qr/pub enum Waveform/,
	'with oscillator waveforms and gain');
like(join('', map { read_file("$host/src/$_") } qw(lib.rs page.rs exports.rs)), qr/pub fn install_web_audio_host_functions/,
	'and page WebAudio wiring');
like(read_file("$domdir/src/canvas.rs"), qr/pub struct CanvasHub/,
	'the JS canvas hub is present');
like(read_file("$domdir/src/canvas.rs"), qr/pub const JAWNOS_CANVAS_SHIM_JS/,
	'with host functions and a JS shim');
like(join('', map { read_file("$host/src/$_") } qw(lib.rs page.rs exports.rs)), qr/pub fn install_canvas_host_functions/,
	'and page canvas wiring');
like(join('', map { read_file("$host/src/$_") } qw(lib.rs page.rs exports.rs)), qr/pub fn pump_async/,
	'the page has an async host-loop pump');
like(read_file("$netdir/src/trust.rs"), qr/pub struct TrustPolicy/,
	'the transport trust policy is present');
like(read_file("$netdir/src/trust.rs"), qr/pub const TRUST_SHIM_JS/,
	'with an isSecureContext shim');
like(read_file("$netdir/src/net.rs"), qr/fn preflight\(/,
	'the CORS preflight is present');
like(read_file("$netdir/src/csp.rs"), qr/pub struct ContentSecurityPolicy/,
	'the Content Security Policy is present');
like(read_file("$netdir/src/cache.rs"), qr/pub fn save_to_path/,
	'the cache persists to disk');
like(read_file("$netdir/src/cache.rs"), qr/pub fn load_from_path/,
	'and loads back');
like(read_file("$domdir/src/forms.rs"), qr/pub fn edit_value/,
	'user edits dispatch input events');
like(read_file("$domdir/src/forms.rs"), qr/pub fn commit_value/,
	'and commit change events');
like(read_file("$domdir/src/forms.rs"), qr/pub fn set_files/,
	'file inputs store host-chosen names');
like(read_file("$domdir/src/layout.rs"), qr/Choose File/,
	'and paint a file placeholder');
like(read_file("$domdir/src/forms.rs"), qr/pub fn insert_text/,
	'editable controls insert text at the selection');
like(read_file("$domdir/src/forms.rs"), qr/pub fn composition_start/,
	'and keep an IME composition preedit buffer');
like(join('', map { read_file("$host/src/$_") } qw(lib.rs page.rs exports.rs)), qr/pub fn save_profile/,
	'pages expose profile save and load helpers');
like(read_file("$domdir/src/css.rs"), qr/pub struct AnPlusB/,
	'the an+b selector microsyntax is present');
like(read_file("$domdir/src/css.rs"), qr/Is\(Vec<CompoundSelector>\)/,
	'and :is()/:where() selector lists');
like(read_file("$domdir/src/dom.rs"), qr/fn type_position/,
	'live DOM targets resolve of-type positions');
like(read_file("$a11ydir/src/accessibility.rs"), qr/pub fn build_accessibility_tree/,
	'the accessibility tree is built from the live DOM');
like(read_file("$a11ydir/src/accessibility.rs"), qr/pub enum Role/,
	'with roles and accessible names');
like(join('', map { read_file("$host/src/$_") } qw(lib.rs page.rs exports.rs)), qr/pub fn accessibility_tree/,
	'and a page accessibility helper');
like(read_file("$netdir/src/download.rs"), qr/pub struct DownloadManager/,
	'the download manager is present');
like(read_file("$netdir/src/download.rs"), qr/pub fn sanitize_filename/,
	'with safe filename handling');
like(join('', map { read_file("$host/src/$_") } qw(lib.rs page.rs exports.rs)), qr/pub fn download_url/,
	'and a page download helper');
like(read_file("$leaf/src/indexeddb.rs"), qr/pub struct IndexedDb/,
	'the IndexedDB core store is present');
like(read_file("$leaf/src/indexeddb.rs"), qr/pub const INDEXEDDB_SHIM_JS/,
	'with host functions and a JS shim');
like(join('', map { read_file("$host/src/$_") } qw(lib.rs page.rs exports.rs)), qr/pub fn install_indexeddb_host_functions/,
	'and page IndexedDB wiring');
like(read_file("$netdir/src/policy.rs"), qr/pub struct PagePolicy/,
	'the house page policy is present');
like(read_file("$netdir/src/policy.rs"), qr/pub struct ScriptPolicy/,
	'with a script policy');
like(read_file("$host/src/scripts.rs"), qr/pub fn collect_script_specs/,
	'the script lifecycle module collects specs');
like(read_file("$host/src/scripts.rs"), qr/pub struct ScriptReport/,
	'and returns a per-script report');
like(read_file("$shims/src/timers.rs"), qr/pub struct TimerQueue/,
	'the timer and idle queue is present');
like(read_file("$host/src/dom_bindings.rs"), qr/__jawn_dom_dispatch_native/,
	'DOM bindings expose the event bridge');
like(read_file("$netdir/src/storage.rs"), qr/pub struct CookiePolicy/,
	'cookie policy is present');
like(read_file("$netdir/src/storage.rs"), qr/pub struct StoragePolicy/,
	'and storage policy');
like(read_file("$domdir/src/css.rs"), qr/HOUSE_STYLESHEET/,
	'the house user stylesheet is present');
like(read_file("$host/src/process.rs"), qr/pub struct ProcessTable/,
	'the content-process isolation model is present');
like(read_file("$host/src/process.rs"), qr/pub struct ProcessSupervisor/,
	'with crash restart supervision');
like(read_file("$host/src/permissions.rs"), qr/pub struct PermissionBroker/,
	'the permission broker is present');
like(read_file("$core/src/rejections.rs"), qr/pub struct RejectionLog/,
	'the unhandled-rejection log is present');
like(read_file("$host/src/modules.rs"), qr/pub fn transform_module/,
	'the ES module loader lowers static imports and exports');
like(read_file("$host/src/modules.rs"), qr/pub fn run_entry_module/,
	'and evaluates a module graph');
like(read_file("$host/src/dom_bindings.rs"), qr/install_dom_host_functions_with_policy/,
	'DOM bindings gate inline handlers by the script policy');
like(read_file("$netdir/src/service_worker.rs"), qr/pub struct ServiceWorkerGuard/,
	'the service-worker guard is present');
like(read_file("$netdir/src/service_worker.rs"), qr/pub const SERVICE_WORKER_SHIM_JS/,
	'with a navigator.serviceWorker shim');
like(join('', map { read_file("$host/src/$_") } qw(lib.rs page.rs exports.rs)), qr/pub fn install_service_worker_host_functions/,
	'and page service-worker wiring');
like(read_file("$leaf/src/indexeddb.rs"), qr/pub fn save_to_path/,
	'IndexedDB persists to disk');
like(read_file("$leaf/src/indexeddb.rs"), qr/pub fn load_from_path/,
	'and loads back');
like(join('', map { read_file("$host/src/$_") } qw(lib.rs page.rs exports.rs)), qr/pub fn save_indexeddb/,
	'with page IndexedDB persistence helpers');
like(read_file("$netdir/src/storage.rs"), qr/pub fn is_public_suffix/,
	'public suffixes are refused as cookie domains');
like(join('', map { read_file("$host/src/$_") } qw(lib.rs page.rs exports.rs)), qr/is_public_suffix,/,
	'and exported');
like(read_file("$netdir/src/download.rs"), qr/pub fn save_to_path/,
	'download history persists to disk');
like(join('', map { read_file("$host/src/$_") } qw(lib.rs page.rs exports.rs)), qr/pub fn save_downloads/,
	'with page download persistence helpers');

my $doc = read_file("$root/docs/compositor-backed-engine.md");
unlike($doc, qr/Write a full browser engine from scratch/,
	'the design note no longer rejects our own engine');
unlike($doc, qr/Reject for v1/, 'no reject verdict remains');
like($doc, qr/JawnOS is building its own `jawn-web` engine/,
	'and names jawn-web as the A engine');
like($doc, qr/A2 DOM \+ events started 2026-12-23/,
	'the design note records the A2 DOM/events slice');
like($doc, qr/A3 flexbox landed 2026-12-23/,
	'and records the single-line flexbox slice');
like($doc, qr/A3 floats and clear landed 2026-12-23/,
	'and records the float/clear slice');
like($doc, qr/A3 text line-break and whitespace classes landed 2026-12-23/,
	'and records the text line-break slice');
like($doc, qr/A3 text Latin-1 glyph coverage landed 2026-12-23/,
	'and records the Latin-1 glyph slice');
like($doc, qr/A3 text punctuation and currency glyphs landed 2026-12-23/,
	'and records the punctuation glyph slice');
like($doc, qr/A3 text Latin Extended-A glyph coverage landed 2026-12-23/,
	'and records the Latin Extended-A glyph slice');
like($doc, qr/A3 text Greek glyph coverage landed 2026-12-23/,
	'and records the Greek glyph slice');
like($doc, qr/A3 text Cyrillic glyph coverage landed 2026-12-23/,
	'and records the Cyrillic glyph slice');
like($doc, qr/A3 text wrapping helper landed 2026-12-23/,
	'and records the text wrapping helper');
like($doc, qr/A3 text ellipsize helper landed 2026-12-23/,
	'and records the ellipsize helper');
like($doc, qr/A3 text line-height support landed 2026-12-23/,
	'and records line-height support');
like($doc, qr/A3 text arrows and math glyphs landed 2026-12-23/,
	'and records arrow/math glyphs');
like($doc, qr/A3 text accented Greek glyphs landed 2026-12-23/,
	'and records accented Greek glyphs');
like($doc, qr/A3 text underline styling landed 2026-12-23/,
	'and records underline styling');
like($doc, qr/A3 text wrapped block measurement landed 2026-12-23/,
	'and records wrapped block measurement');
like($doc, qr/A3 text wrapped drawing helper landed 2026-12-23/,
	'and records the wrapped drawing helper');
like($doc, qr/A3 text strikethrough and overline styling landed 2026-12-23/,
	'and records strikethrough and overline styling');
like($doc, qr/A3 text bidi seam started 2026-12-23/,
	'and records the bidi seam');
like($doc, qr/A5 durable profile store landed 2026-12-23/,
	'and records the durable profile slice');
like($doc, qr/A5 XHR timeout and withCredentials landed 2026-12-23/,
	'and records the XHR timeout slice');
like($doc, qr/A5 XHR upload and MIME override landed 2026-12-23/,
	'and records the XHR upload/MIME slice');
like($doc, qr/A2 mouse and pointer event fields landed 2026-12-23/,
	'and records the mouse/pointer event slice');
like($doc, qr/A5 cache directives breadth landed 2026-12-23/,
	'and records the cache directives slice');
like($doc, qr/A5 Cache Storage core landed 2026-12-23/,
	'and records the Cache Storage slice');
like($doc, qr/A7 canvas 2D core landed 2026-12-23/,
	'and records the canvas 2D core slice');
like($doc, qr/A3 CSS media queries landed 2026-12-23/,
	'and records the CSS media query slice');
like($doc, qr/A5 WebAuthn core landed 2026-12-23/,
	'and records the WebAuthn core slice');
like($doc, qr/A5 WebAuthn navigator.credentials shim landed 2026-12-23/,
	'and records the navigator.credentials shim');
like($doc, qr/A6 site isolation and permission broker landed 2026-12-23/,
	'and records the process isolation and permission broker');
like(read_file("$root/docs/engine-a-compatibility.md"),
	qr/A6 site isolation and permission broker landed 2026-12-23/,
	'and the acceptance plan records process isolation and permissions');
like($doc, qr/A7 media element core landed 2026-12-23/,
	'and records the media element core slice');
like($doc, qr/A7 WebAudio graph core landed 2026-12-23/,
	'and records the WebAudio graph core slice');
like($doc, qr/A7 JS canvas shim landed 2026-12-23/,
	'and records the JS canvas shim slice');
like($doc, qr/A5 profile page wiring landed 2026-12-23/,
	'and records the profile page wiring');
like($doc, qr/A2 selector breadth landed 2026-12-23/,
	'and records the selector breadth slice');
like($doc, qr/A9 accessibility tree landed 2026-12-23/,
	'and records the accessibility tree slice');
like($doc, qr/A5 downloads landed 2026-12-23/,
	'and records the download manager slice');
like($doc, qr/A5 IndexedDB core landed 2026-12-23/,
	'and records the IndexedDB core slice');
like($doc, qr/A5 service-worker guard landed 2026-12-23/,
	'and records the service-worker guard');
like($doc, qr/A5 IndexedDB persistence landed 2026-12-23/,
	'and records IndexedDB persistence');
like($doc, qr/A5 public-suffix cookie protection landed 2026-12-23/,
	'and records public-suffix cookie protection');
like($doc, qr/A5 download history persistence landed 2026-12-23/,
	'and records download history persistence');
like($doc, qr/A2 DOM follow-up started 2026-12-23/,
	'and its follow-up slice');
like($doc, qr/A2 selectors and observers started 2026-12-23/,
	'and the selector/observer slice');
like($doc, qr/A2 pseudo-classes and form-control painting started 2026-12-23/,
	'and the pseudo-class/control painting slice');
like($doc, qr/A2 cascade and form extras started 2026-12-23/,
	'and the cascade/form extras slice');
like($doc, qr/A2 validity and focus navigation started 2026-12-23/,
	'and the validity/focus navigation slice');
like($doc, qr/A2 input events and file inputs started 2026-12-23/,
	'and the input-events/file-input slice');
like($doc, qr/A2 IME composition and text editing started 2026-12-23/,
	'and the IME composition/text editing slice');
like($doc, qr/A2 focus events and relatedTarget started 2026-12-23/,
	'and the focus events/relatedTarget slice');
like($doc, qr/A2 keyboard events and editing defaults started 2026-12-23/,
	'and the keyboard events/editing defaults slice');
like($doc, qr/A2 validity state and invalid events started 2026-12-23/,
	'and the validity state/invalid events slice');
like($doc, qr/A2 submission encoding and submitter data started 2026-12-23/,
	'and the submission encoding/submitter slice');
like($doc, qr/A2 input event payloads started 2026-12-23/,
	'and the input event payload slice');
like($doc, qr/A2 FormData object started 2026-12-23/,
	'and the FormData object slice');
like($doc, qr/A2 disabled legend, optgroup and select index started 2026-12-23/,
	'and the disabled legend/optgroup/select index slice');
like($doc, qr/A2 form reset breadth started 2026-12-23/,
	'and the form reset breadth slice');
like($doc, qr/A2 submission request builder started 2026-12-23/,
	'and the submission request builder slice');
like($doc, qr/A2 form state pseudo-classes started 2026-12-23/,
	'and the form state pseudo-classes slice');
like($doc, qr/A2 click_at mouse dispatch started 2026-12-23/,
	'and the click_at mouse dispatch slice');
like($doc, qr/A2 SubmitEvent submitter and image coordinates started 2026-12-23/,
	'and the SubmitEvent submitter/image coordinates slice');
like($doc, qr/A2 mouse move and dblclick dispatch started 2026-12-23/,
	'and the mouse move/dblclick dispatch slice');
like($doc, qr/A2 implicit form submission on Enter started 2026-12-23/,
	'and the implicit Enter submission slice');
like($doc, qr/A2 keyboard activation started 2026-12-23/,
	'and the keyboard activation slice');
like($doc, qr/A2 radio group required validation started 2026-12-23/,
	'and the radio group required validation slice');
like($doc, qr/A2 maxlength enforcement started 2026-12-23/,
	'and the maxlength enforcement slice');
like($doc, qr/A2 select event and set_range_text started 2026-12-23/,
	'and the select event/set_range_text slice');
like($doc, qr/A5 origin storage landed 2026-12-23/,
	'and records the origin storage slice');
like($doc, qr/A5 fetch core landed 2026-12-23/,
	'and records the fetch core slice');
like($doc, qr/A5 WebSocket and XHR landed 2026-12-23/,
	'and records the WebSocket/XHR slice');
like($doc, qr/A5 cache, async XHR streaming and TLS landed 2026-12-23/,
	'and records the cache/async XHR/TLS slice');
like($doc, qr/A5 WebSocket event loop, async XHR host loop and persistent cache landed/,
	'and records the event-loop/persistence slice');
like($doc, qr/A5 XHR responseType landed 2026-12-23/,
	'and records the XHR responseType slice');
like($doc, qr/A5 request Cache-Control landed 2026-12-23/,
	'and records request Cache-Control');
like($doc, qr/A5 WebSocket Origin and cookies landed 2026-12-23/,
	'and records the WebSocket Origin/cookie slice');
like($doc, qr/A2 JS form state and focus bindings landed 2026-12-23/,
	'and records the JS form state/focus bindings');
like($doc, qr/HTML RCDATA parsing landed 2026-12-23/,
	'and records the HTML RCDATA slice');
like($doc, qr/A5 trust policy landed 2026-12-23/,
	'and records the trust policy slice');
like($doc, qr/A5 CORS preflight landed 2026-12-23/,
	'and records the CORS preflight slice');
like($doc, qr/A5 Content Security Policy landed 2026-12-23/,
	'and records the CSP slice');
like(read_file("$root/docs/webengine-interface.md"), qr/JawnOS's own `jawn-web`/,
	'the capability record names the own engine');
unlike(read_file("$root/docs/webengine-interface.md"),
	qr/Not writing a browser engine from scratch/,
	'and drops the from-scratch non-goal');
like(read_file("$root/docs/engine-a-compatibility.md"),
	qr/## 3\. A engine build and acceptance plan/,
	'the acceptance plan is the own-engine build plan');
unlike(read_file("$root/docs/engine-a-compatibility.md"), qr/Servo spike plan/,
	'and no longer calls it a Servo spike');
like(read_file("$root/docs/engine-a-compatibility.md"),
	qr/DOM\/events\/forms basics started 2026-12-23/,
	'and the acceptance plan records the A2 slice');
like(read_file("$root/docs/engine-a-compatibility.md"),
	qr/A3 floats and clear landed 2026-12-23/,
	'and records the float/clear slice');
like(read_file("$root/docs/engine-a-compatibility.md"),
	qr/A5 durable profile store landed 2026-12-23/,
	'and records the durable profile slice');
like(read_file("$root/docs/engine-a-compatibility.md"),
	qr/A5 XHR timeout and withCredentials landed 2026-12-23/,
	'and records the XHR timeout slice');
like(read_file("$root/docs/engine-a-compatibility.md"),
	qr/A5 XHR upload and MIME override landed 2026-12-23/,
	'and its XHR upload/MIME slice');
like(read_file("$root/docs/engine-a-compatibility.md"),
	qr/A2 mouse and pointer event fields landed 2026-12-23/,
	'and its mouse/pointer event slice');
like(read_file("$root/docs/engine-a-compatibility.md"),
	qr/A5 cache directives breadth landed 2026-12-23/,
	'and its cache directives slice');
like(read_file("$root/docs/engine-a-compatibility.md"),
	qr/A5 Cache Storage core landed 2026-12-23/,
	'and its Cache Storage slice');
like(read_file("$root/docs/engine-a-compatibility.md"),
	qr/A7 canvas 2D core landed 2026-12-23/,
	'and its canvas 2D core slice');
like(read_file("$root/docs/engine-a-compatibility.md"),
	qr/A3 CSS media queries landed 2026-12-23/,
	'and its CSS media query slice');
like(read_file("$root/docs/engine-a-compatibility.md"),
	qr/A5 WebAuthn core landed 2026-12-23/,
	'and its WebAuthn core slice');
like(read_file("$root/docs/engine-a-compatibility.md"),
	qr/A5 WebAuthn navigator.credentials shim landed 2026-12-23/,
	'and the acceptance plan records the navigator.credentials shim');
like(read_file("$root/docs/engine-a-compatibility.md"),
	qr/A7 media element core landed 2026-12-23/,
	'and its media element core slice');
like(read_file("$root/docs/engine-a-compatibility.md"),
	qr/A7 WebAudio graph core landed 2026-12-23/,
	'and its WebAudio graph core slice');
like(read_file("$root/docs/engine-a-compatibility.md"),
	qr/A7 JS canvas shim landed 2026-12-23/,
	'and its JS canvas shim slice');
like(read_file("$root/docs/engine-a-compatibility.md"),
	qr/A5 profile page wiring landed 2026-12-23/,
	'and records the profile page wiring');
like(read_file("$root/docs/engine-a-compatibility.md"),
	qr/A2 selector breadth landed 2026-12-23/,
	'and its selector breadth slice');
like(read_file("$root/docs/engine-a-compatibility.md"),
	qr/A9 accessibility tree landed 2026-12-23/,
	'and its accessibility tree slice');
like(read_file("$root/docs/engine-a-compatibility.md"),
	qr/A5 downloads landed 2026-12-23/,
	'and its downloads slice');
like(read_file("$root/docs/engine-a-compatibility.md"),
	qr/A5 IndexedDB core landed 2026-12-23/,
	'and its IndexedDB core slice');
like(read_file("$root/docs/engine-a-compatibility.md"),
	qr/A5 service-worker guard landed 2026-12-23/,
	'and records the service-worker guard');
like(read_file("$root/docs/engine-a-compatibility.md"),
	qr/A5 IndexedDB persistence landed 2026-12-23/,
	'and records IndexedDB persistence');
like(read_file("$root/docs/engine-a-compatibility.md"),
	qr/A5 public-suffix cookie protection landed 2026-12-23/,
	'and records public-suffix cookie protection');
like(read_file("$root/docs/engine-a-compatibility.md"),
	qr/A5 download history persistence landed 2026-12-23/,
	'and records download history persistence');
like(read_file("$root/docs/engine-a-compatibility.md"),
	qr/Single-line flexbox landed 2026-12-23/,
	'and records the flexbox slice');
like(read_file("$root/docs/engine-a-compatibility.md"),
	qr/A3 text line-break and whitespace classes landed 2026-12-23/,
	'and records the text line-break slice');
like(read_file("$root/docs/engine-a-compatibility.md"),
	qr/A3 text Latin-1 glyph coverage landed 2026-12-23/,
	'and records the Latin-1 glyph slice');
like(read_file("$root/docs/engine-a-compatibility.md"),
	qr/A3 text punctuation and currency glyphs landed 2026-12-23/,
	'and records the punctuation glyph slice');
like(read_file("$root/docs/engine-a-compatibility.md"),
	qr/A3 text Latin Extended-A glyph coverage landed 2026-12-23/,
	'and records the Latin Extended-A glyph slice');
like(read_file("$root/docs/engine-a-compatibility.md"),
	qr/A3 text Greek glyph coverage landed 2026-12-23/,
	'and records the Greek glyph slice');
like(read_file("$root/docs/engine-a-compatibility.md"),
	qr/A3 text Cyrillic glyph coverage landed 2026-12-23/,
	'and records the Cyrillic glyph slice');
like(read_file("$root/docs/engine-a-compatibility.md"),
	qr/A3 text wrapping helper landed 2026-12-23/,
	'and records the text wrapping helper');
like(read_file("$root/docs/engine-a-compatibility.md"),
	qr/A3 text ellipsize helper landed 2026-12-23/,
	'and records the ellipsize helper');
like(read_file("$root/docs/engine-a-compatibility.md"),
	qr/A3 text line-height support landed 2026-12-23/,
	'and records line-height support');
like(read_file("$root/docs/engine-a-compatibility.md"),
	qr/A3 text arrows and math glyphs landed 2026-12-23/,
	'and records arrow/math glyphs');
like(read_file("$root/docs/engine-a-compatibility.md"),
	qr/A3 text accented Greek glyphs landed 2026-12-23/,
	'and records accented Greek glyphs');
like(read_file("$root/docs/engine-a-compatibility.md"),
	qr/A3 text underline styling landed 2026-12-23/,
	'and records underline styling');
like(read_file("$root/docs/engine-a-compatibility.md"),
	qr/A3 text wrapped block measurement landed 2026-12-23/,
	'and records wrapped block measurement');
like(read_file("$root/docs/engine-a-compatibility.md"),
	qr/A3 text wrapped drawing helper landed 2026-12-23/,
	'and records the wrapped drawing helper');
like(read_file("$root/docs/engine-a-compatibility.md"),
	qr/A3 text strikethrough and overline styling landed 2026-12-23/,
	'and records strikethrough and overline styling');
like(read_file("$root/docs/engine-a-compatibility.md"),
	qr/A3 text bidi seam started 2026-12-23/,
	'and records the bidi seam');
like(read_file("$root/docs/engine-a-compatibility.md"),
	qr/A2 DOM follow-up started 2026-12-23/,
	'and its follow-up');
like(read_file("$root/docs/engine-a-compatibility.md"),
	qr/A2 selectors and observers started 2026-12-23/,
	'and its selector/observer slice');
like(read_file("$root/docs/engine-a-compatibility.md"),
	qr/A2 pseudo-classes and form-control painting started 2026-12-23/,
	'and its pseudo-class/control painting slice');
like(read_file("$root/docs/engine-a-compatibility.md"),
	qr/A2 cascade and form extras started 2026-12-23/,
	'and its cascade/form extras slice');
like(read_file("$root/docs/engine-a-compatibility.md"),
	qr/A2 validity and focus navigation started 2026-12-23/,
	'and its validity/focus navigation slice');
like(read_file("$root/docs/engine-a-compatibility.md"),
	qr/A2 input events and file inputs started 2026-12-23/,
	'and its input-events/file-input slice');
like(read_file("$root/docs/engine-a-compatibility.md"),
	qr/A2 IME composition and text editing started 2026-12-23/,
	'and its IME composition/text editing slice');
like(read_file("$root/docs/engine-a-compatibility.md"),
	qr/A2 focus events and relatedTarget started 2026-12-23/,
	'and its focus events/relatedTarget slice');
like(read_file("$root/docs/engine-a-compatibility.md"),
	qr/A2 keyboard events and editing defaults started 2026-12-23/,
	'and its keyboard events/editing defaults slice');
like(read_file("$root/docs/engine-a-compatibility.md"),
	qr/A2 validity state and invalid events started 2026-12-23/,
	'and its validity state/invalid events slice');
like(read_file("$root/docs/engine-a-compatibility.md"),
	qr/A2 submission encoding and submitter data started 2026-12-23/,
	'and its submission encoding/submitter slice');
like(read_file("$root/docs/engine-a-compatibility.md"),
	qr/A2 input event payloads started 2026-12-23/,
	'and its input event payload slice');
like(read_file("$root/docs/engine-a-compatibility.md"),
	qr/A2 FormData object started 2026-12-23/,
	'and its FormData object slice');
like(read_file("$root/docs/engine-a-compatibility.md"),
	qr/A2 disabled legend, optgroup and select index started 2026-12-23/,
	'and its disabled legend/optgroup/select index slice');
like(read_file("$root/docs/engine-a-compatibility.md"),
	qr/A2 form reset breadth started 2026-12-23/,
	'and its form reset breadth slice');
like(read_file("$root/docs/engine-a-compatibility.md"),
	qr/A2 submission request builder started 2026-12-23/,
	'and its submission request builder slice');
like(read_file("$root/docs/engine-a-compatibility.md"),
	qr/A2 form state pseudo-classes started 2026-12-23/,
	'and its form state pseudo-classes slice');
like(read_file("$root/docs/engine-a-compatibility.md"),
	qr/A2 click_at mouse dispatch started 2026-12-23/,
	'and its click_at mouse dispatch slice');
like(read_file("$root/docs/engine-a-compatibility.md"),
	qr/A2 SubmitEvent submitter and image coordinates started 2026-12-23/,
	'and its SubmitEvent submitter/image coordinates slice');
like(read_file("$root/docs/engine-a-compatibility.md"),
	qr/A2 mouse move and dblclick dispatch started 2026-12-23/,
	'and its mouse move/dblclick dispatch slice');
like(read_file("$root/docs/engine-a-compatibility.md"),
	qr/A2 implicit form submission on Enter started 2026-12-23/,
	'and its implicit Enter submission slice');
like(read_file("$root/docs/engine-a-compatibility.md"),
	qr/A2 keyboard activation started 2026-12-23/,
	'and its keyboard activation slice');
like(read_file("$root/docs/engine-a-compatibility.md"),
	qr/A2 radio group required validation started 2026-12-23/,
	'and its radio group required validation slice');
like(read_file("$root/docs/engine-a-compatibility.md"),
	qr/A2 maxlength enforcement started 2026-12-23/,
	'and its maxlength enforcement slice');
like(read_file("$root/docs/engine-a-compatibility.md"),
	qr/A2 select event and set_range_text started 2026-12-23/,
	'and its select event/set_range_text slice');
like(read_file("$root/docs/engine-a-compatibility.md"),
	qr/A5 origin storage landed 2026-12-23/,
	'and records the origin storage slice');
like(read_file("$root/docs/engine-a-compatibility.md"),
	qr/A5 fetch core landed 2026-12-23/,
	'and records the fetch core slice');
like(read_file("$root/docs/engine-a-compatibility.md"),
	qr/A5 WebSocket and XHR landed 2026-12-23/,
	'and records the WebSocket/XHR slice');
like(read_file("$root/docs/engine-a-compatibility.md"),
	qr/A5 cache, async XHR and TLS landed 2026-12-23/,
	'and records the cache/async XHR/TLS slice');
like(read_file("$root/docs/engine-a-compatibility.md"),
	qr/A5 WebSocket event loop, host loop and persistent cache landed/,
	'and records the event-loop/persistence slice');
like(read_file("$root/docs/engine-a-compatibility.md"),
	qr/A5 XHR responseType landed 2026-12-23/,
	'and records the XHR responseType slice');
like(read_file("$root/docs/engine-a-compatibility.md"),
	qr/A5 request Cache-Control landed 2026-12-23/,
	'and records request Cache-Control');
like(read_file("$root/docs/engine-a-compatibility.md"),
	qr/A5 WebSocket Origin and cookies landed 2026-12-23/,
	'and records the WebSocket Origin/cookie slice');
like(read_file("$root/docs/engine-a-compatibility.md"),
	qr/A2 JS form state and focus bindings landed 2026-12-23/,
	'and records the JS form state/focus bindings');
like(read_file("$root/docs/engine-a-compatibility.md"),
	qr/HTML RCDATA parsing landed 2026-12-23/,
	'and records the HTML RCDATA slice');
like(read_file("$root/docs/engine-a-compatibility.md"),
	qr/A5 trust policy landed 2026-12-23/,
	'and records the trust policy slice');
like(read_file("$root/docs/engine-a-compatibility.md"),
	qr/A5 CORS preflight landed 2026-12-23/,
	'and records the CORS preflight slice');
like(read_file("$root/docs/engine-a-compatibility.md"),
	qr/A5 Content Security Policy landed 2026-12-23/,
	'and records the CSP slice');

my $cargo = $ENV{'CARGO'} || '';
if (!length $cargo) {
	my $on_path = grep { -x "$_/cargo" } split /:/, ($ENV{'PATH'} || '');
	$cargo = $on_path ? 'cargo'
		: (-x "$ENV{'HOME'}/.cargo/bin/cargo" ? "$ENV{'HOME'}/.cargo/bin/cargo" : '');
}

SKIP: {
	skip 'no cargo toolchain on this machine', 199 unless length $cargo;

	my $target = tempdir(CLEANUP => 1);
	local $ENV{'CARGO_TARGET_DIR'} = $target;
	my $out = `'$cargo' test --offline --manifest-path '$manifest' -p jawn-web -p jawn-web-core -p jawn-web-text -p jawn-web-net -p jawn-web-leaf -p jawn-web-dom -p jawn-web-a11y -p jawn-web-shims -p jawn-web-host 2>&1`;
	is($? >> 8, 0, 'cargo test -p jawn-web -p jawn-web-core -p jawn-web-text -p jawn-web-net -p jawn-web-leaf -p jawn-web-dom -p jawn-web-a11y -p jawn-web-shims -p jawn-web-host passes') or diag($out);
	like($out, qr/test result: ok\./, 'the jawn-web, jawn-web-core, jawn-web-text, jawn-web-net and jawn-web-leaf unit tests ran');
	like($out, qr/inline_text_wraps_within_the_block_width/,
		'the layout wrapping test ran');
	like($out, qr/run_scripts_evaluates_in_order_and_drains_jobs/,
		'the script seam test ran');
	like($out, qr/dispatch_runs_capture_target_and_bubble_in_order/,
		'the event dispatch test ran');
	like($out, qr/form_data_collects_named_successful_controls/,
		'the form data test ran');
	like($out, qr/mutating_the_dom_rejects_the_page_and_marks_it_dirty/,
		'the DOM mutation/invalidation test ran');
	like($out, qr/flex_row_places_items_with_gap/,
		'the flex layout tests ran');
	like($out, qr/float_left_pushes_following_text_to_the_right/,
		'the float layout tests ran');
	like($out, qr/relative_position_offsets_a_block_without_moving_following_content/,
		'the positioning layout tests ran');
	like($out, qr/line_break_respects_punctuation_nbsp_and_zero_width_controls/,
		'the text line-break tests ran');
	like($out, qr/soft_hyphen_breaks_with_a_visible_hyphen/,
		'the soft-hyphen test ran');
	like($out, qr/bidi_detects_paragraph_direction_and_strong_runs/,
		'the bidi seam tests ran');
	like($out, qr/mutation_records_cover_child_attributes_and_character_data/,
		'the mutation record test ran');
	like($out, qr/focus_and_blur_track_the_active_element/,
		'the focus test ran');
	like($out, qr/removing_a_listener_during_dispatch_skips_it/,
		'the listener removal test ran');
	like($out, qr/scene_cache_rebuilds_only_on_a_mutation/,
		'the scene cache test ran');
	like($out, qr/parses_and_matches_pseudo_classes/,
		'the pseudo-class parser test ran');
	like($out, qr/selector_pseudo_classes_follow_live_dom_state/,
		'the DOM pseudo-class test ran');
	like($out, qr/form_controls_paint_boxes_labels_and_check_marks/,
		'the form control painting test ran');
	like($out, qr/live_form_state_reaches_the_painted_frame/,
		'the live form painting test ran');
	like($out, qr/matches_tree_resolves_sibling_combinators_and_pseudo_classes/,
		'the tree selector matching test ran');
	like($out, qr/multiple_select_and_pattern_validate_and_collect_values/,
		'the multiple-select/pattern test ran');
	like($out, qr/cascade_matches_sibling_combinators_and_pseudo_classes/,
		'the cascade sibling test ran');
	like($out, qr/radio_check_marks_and_multiple_select_paint/,
		'the radio/multiple-select painting test ran');
	like($out, qr/control_and_form_validity_state/,
		'the control/form validity test ran');
	like($out, qr/overflow_hidden_clips_children_to_the_box/,
		'the overflow clipping test ran');
	like($out, qr/border_radius_rounds_background_and_border/,
		'the border-radius test ran');
	like($out, qr/background_image_repeat_position_and_size_paint/,
		'the background repeat/position/size test ran');
	like($out, qr/border_style_draws_dashed_and_dotted_borders/,
		'the border-style test ran');
	like($out, qr/text_decoration_paints_underline_line_through_and_overline/,
		'the text-decoration test ran');
	like($out, qr/text_decoration_color_and_styles_paint/,
		'the text-decoration styles test ran');
	like($out, qr/white_space_nowrap_keeps_text_on_one_line/,
		'the white-space nowrap test ran');
	like($out, qr/text_indent_shifts_the_first_line_only/,
		'the text-indent test ran');
	like($out, qr/vertical_align_positions_inline_blocks_on_the_line/,
		'the vertical-align test ran');
	like($out, qr/vertical_align_offsets_inline_blocks_by_length_and_percentage/,
		'the vertical-align length/percent test ran');
	like($out, qr/ua_typography_renders_heading_hr_and_list_indent/,
		'the UA typography layout test ran');
	like($out, qr/adjacent_block_margins_collapse_to_the_larger/,
		'the margin collapsing test ran');
	like($out, qr/white_space_pre_preserves_spaces_and_newlines/,
		'the pre whitespace test ran');
	like($out, qr/white_space_pre_wrap_wraps_while_preserving_spaces/,
		'the pre-wrap whitespace test ran');
	like($out, qr/white_space_pre_line_keeps_newlines_but_collapses_spaces/,
		'the pre-line whitespace test ran');
	like($out, qr/line_height_advances_wrapped_lines/,
		'the line-height test ran');
	like($out, qr/list_items_paint_bullet_and_decimal_markers/,
		'the list markers test ran');
	like($out, qr/overflow_auto_paints_a_vertical_scrollbar_when_content_overflows/,
		'the overflow scrollbar test ran');
	like($out, qr/opacity_blends_the_block_and_its_children/,
		'the opacity test ran');
	like($out, qr/tab_order_follows_tabindex_and_moves_focus/,
		'the tab-order focus test ran');
	like($out, qr/selector_validity_pseudo_classes_follow_constraints/,
		'the DOM validity pseudo-class test ran');
	like($out, qr/matches_tree_checks_validity_pseudo_classes/,
		'the tree validity pseudo-class test ran');
	like($out, qr/cascade_matches_validity_pseudo_classes/,
		'the cascade validity test ran');
	like($out, qr/user_edits_dispatch_input_commit_and_blur_change/,
		'the input/change event test ran');
	like($out, qr/checkbox_click_and_file_inputs_dispatch_and_validate/,
		'the checkbox/file-input event test ran');
	like($out, qr/file_input_paints_names_or_choose_file/,
		'the file-input painting test ran');
	like($out, qr/selection_caret_insert_and_delete_edit_the_value/,
		'the selection/edit test ran');
	like($out, qr/ime_composition_events_and_commit_insert_text/,
		'the IME composition test ran');
	like($out, qr/cancel_bubble_stops_propagation_and_related_target_is_kept/,
		'the cancelBubble/relatedTarget test ran');
	like($out, qr/focusin_and_focusout_bubble_with_related_target/,
		'the focusin/focusout test ran');
	like($out, qr/key_and_modifiers_ride_the_event/,
		'the keyboard event fields test ran');
	like($out, qr/key_down_edits_caret_commits_and_moves_focus/,
		'the keyboard editing/default-action test ran');
	like($out, qr/validity_state_flags_cover_email_url_pattern_range_step_and_custom/,
		'the validity-state flags test ran');
	like($out, qr/check_and_report_validity_dispatch_invalid_events/,
		'the invalid event dispatch test ran');
	like($out, qr/submitter_name_value_enctype_target_choose_the_submission/,
		'the submitter/enctype/target test ran');
	like($out, qr/submission_encodes_urlencoded_multipart_and_text_plain_bodies/,
		'the submission body encoding test ran');
	like($out, qr/input_event_fields_ride_the_event/,
		'the input event field test ran');
	like($out, qr/beforeinput_and_input_carry_input_type_and_data/,
		'the inputType/data payload test ran');
	like($out, qr/form_data_object_supports_listed_mutations_and_encoding/,
		'the FormData object test ran');
	like($out, qr/fieldset_legend_stays_enabled_and_optgroups_disable_options/,
		'the legend/optgroup/select index test ran');
	like($out, qr/reset_form_clears_associated_outside_controls_and_all_state/,
		'the form reset breadth test ran');
	like($out, qr/submission_request_appends_get_queries_and_post_bodies/,
		'the submission request builder test ran');
	like($out, qr/parses_and_matches_form_state_pseudo_classes/,
		'the form state pseudo-class parser test ran');
	like($out, qr/form_state_pseudo_classes_follow_live_dom/,
		'the live form state pseudo-class test ran');
	like($out, qr/click_at_carries_coordinates_and_applies_defaults/,
		'the click_at test ran');
	like($out, qr/submitter_rides_the_submit_event/,
		'the SubmitEvent submitter test ran');
	like($out, qr/submit_event_carries_submitter_and_image_coordinates/,
		'the image submit coordinates test ran');
	like($out, qr/mouse_over_out_enter_leave_and_dblclick_dispatch/,
		'the mouse move/dblclick dispatch test ran');
	like($out, qr/enter_implicitly_submits_a_form_via_its_default_button/,
		'the implicit Enter submission test ran');
	like($out, qr/key_down_activates_buttons_with_enter_and_space/,
		'the keyboard activation test ran');
	like($out, qr/required_radio_group_needs_one_checked_radio/,
		'the radio group required validation test ran');
	like($out, qr/insert_text_respects_maxlength/,
		'the maxlength enforcement test ran');
	like($out, qr/select_event_and_set_range_text_edit_without_input_events/,
		'the select event/set_range_text test ran');
	like($out, qr/storage_and_cookie_host_functions_cross_the_runtime_seam/,
		'the origin storage tests ran');
	like($out, qr/profile_persists_cookies_and_local_storage_and_drops_session_state/,
		'the durable profile tests ran');
	like($out, qr/tcp_transport_fetches_a_plain_http_response/,
		'the fetch transport tests ran');
	like($out, qr/mutation_observers_filter_batch_and_flush_records/,
		'the mutation observer test ran');
	like($out, qr/selector_combinators_and_attributes_match_the_dom/,
		'the DOM selector combinator test ran');
	like($out, qr/parses_and_matches_combinators_and_attribute_selectors/,
		'the CSS selector parser test ran');
	like($out, qr/computes_the_rfc6455_accept_key/,
		'the WebSocket codec tests ran');
	like($out, qr/xhr_sends_request_and_exposes_response_state/,
		'the XHR tests ran');
	like($out, qr/fresh_cache_entries_skip_the_transport/,
		'the HTTP cache tests ran');
	like($out, qr/xhr_async_streaming_pumps_chunks_and_events/,
		'the async XHR streaming test ran');
	like($out, qr/xhr_async_timeout_fires_timeout_and_loadend_before_connect/,
		'the XHR timeout tests ran');
	like($out, qr/override_mime_type_validates_state_and_reports_response_type/,
		'the XHR MIME override test ran');
	like($out, qr/xhr_upload_and_override_mime_host_functions_cross_the_seam/,
		'the XHR upload host test ran');
	like($out, qr/mouse_pointer_and_wheel_fields_ride_the_event/,
		'the mouse/pointer event test ran');
	like($out, qr/age_header_reduces_freshness_and_immutable_skips_reload_revalidation/,
		'the cache Age/immutable test ran');
	like($out, qr/request_max_stale_and_min_fresh_gate_stale_responses/,
		'the cache max-stale/min-fresh test ran');
	like($out, qr/pragma_no_cache_revalidates_when_no_cache_control_is_sent/,
		'the Pragma no-cache test ran');
	like($out, qr/cache_storage_is_origin_scoped_and_stores_responses/,
		'the Cache Storage test ran');
	like($out, qr/cache_storage_validates_urls_status_and_vary_star/,
		'the Cache Storage validation test ran');
	like($out, qr/cache_storage_host_functions_cross_the_runtime_seam/,
		'the Cache Storage host test ran');
	like($out, qr/page_cache_storage_round_trips_through_the_page_api/,
		'the page Cache Storage test ran');
	like($out, qr/fill_rect_blends_clips_and_clears/,
		'the canvas fill/blend test ran');
	like($out, qr/stroke_rect_and_line_paint_once/,
		'the canvas stroke test ran');
	like($out, qr/fill_polygon_scanline_fills_interior/,
		'the canvas polygon test ran');
	like($out, qr/canvas2d_state_styles_paths_and_global_alpha/,
		'the canvas state test ran');
	like($out, qr/parses_media_queries_and_filters_by_viewport/,
		'the CSS media query parse test ran');
	like($out, qr/media_rules_apply_only_in_their_viewport/,
		'the CSS media cascade test ran');
	like($out, qr/media_queries_change_painted_text_with_viewport/,
		'the layout media query test ran');
	like($out, qr/webauthn_registers_credentials_under_the_effective_domain/,
		'the WebAuthn registration test ran');
	like($out, qr/webauthn_authenticate_increments_the_signature_counter/,
		'the WebAuthn assertion test ran');
	like($out, qr/webauthn_host_functions_cross_the_runtime_seam/,
		'the WebAuthn host test ran');
	like($out, qr/navigator_credentials_shim_maps_create_get_and_platform_availability/,
		'the navigator.credentials shim test ran');
	like($out, qr/page_webauthn_wiring_uses_the_page_url/,
		'the page WebAuthn test ran');
	like($out, qr/media_element_load_play_advance_and_end/,
		'the media element playback test ran');
	like($out, qr/media_element_pause_seek_volume_and_errors/,
		'the media element state test ran');
	like($out, qr/media_host_functions_cross_the_runtime_seam/,
		'the media host test ran');
	like($out, qr/page_media_wiring_exposes_the_hub/,
		'the page media test ran');
	like($out, qr/audio_context_renders_oscillator_sine_and_gain/,
		'the audio oscillator/gain test ran');
	like($out, qr/audio_context_waveforms_stop_and_restart/,
		'the audio waveform/stop test ran');
	like($out, qr/audio_context_rejects_cycles_self_and_invalid_nodes/,
		'the audio graph validation test ran');
	like($out, qr/web_audio_host_functions_cross_the_runtime_seam/,
		'the WebAudio host test ran');
	like($out, qr/page_web_audio_wiring_exposes_the_context/,
		'the page WebAudio test ran');
	like($out, qr/canvas_hub_host_functions_cross_the_runtime_seam/,
		'the canvas shim host test ran');
	like($out, qr/page_canvas_wiring_exposes_the_hub/,
		'the page canvas shim test ran');
	like($out, qr/web_socket_hub_pumps_open_message_and_close_events/,
		'the WebSocket event-loop tests ran');
	like($out, qr/cache_persists_to_disk_and_loads_back/,
		'the persistent cache test ran');
	like($out, qr/grid_columns_place_items_and_fr_tracks_split_space/,
		'the grid layout tests ran');
	like($out, qr/class_list_attr_names_and_closest_host_functions_drive_the_dom/,
		'the DOM classList/dataset/closest tests ran');
	like($out, qr/page_profile_helpers_persist_and_restore_state/,
		'the page profile test ran');
	like($out, qr/page_profile_load_rejects_corrupt_files_without_changing_state/,
		'the corrupt page profile test ran');
	like($out, qr/parses_an_plus_b_formulas/,
		'the an+b selector test ran');
	like($out, qr/parses_selector_lists_and_nth_pseudo_classes/,
		'the selector list test ran');
	like($out, qr/matches_tree_resolves_nth_child_and_of_type/,
		'the tree nth-child test ran');
	like($out, qr/selector_nth_and_type_pseudo_classes_follow_live_dom/,
		'the live nth-child selector test ran');
	like($out, qr/builds_roles_names_and_states_from_a_form/,
		'the accessibility tree test ran');
	like($out, qr/hides_hidden_subtrees_and_unwraps_presentation_roles/,
		'the hidden subtree test ran');
	like($out, qr/focus_disabled_and_aria_states_follow_the_dom/,
		'the accessibility state test ran');
	like($out, qr/names_use_labelledby_aria_label_placeholder_and_roles/,
		'the accessible name test ran');
	like($out, qr/parses_content_disposition_filenames/,
		'the content-disposition test ran');
	like($out, qr/suggested_filenames_sanitize_and_fall_back/,
		'the safe filename test ran');
	like($out, qr/download_manager_records_attachments_and_saves_files/,
		'the download manager test ran');
	like($out, qr/page_downloads_through_the_page_api/,
		'the page download test ran');
	like($out, qr/indexeddb_stores_records_per_origin_and_database/,
		'the IndexedDB store test ran');
	like($out, qr/indexeddb_host_functions_cross_the_runtime_seam/,
		'the IndexedDB host function test ran');
	like($out, qr/page_indexeddb_round_trips_through_the_page_api/,
		'the page IndexedDB test ran');
	like($out, qr/handshake_negotiates_a_requested_subprotocol/,
		'the WebSocket subprotocol tests ran');
	like($out, qr/runtime_capabilities_report_the_backend_and_features/,
		'the runtime capability test ran');
	like($out, qr/conformance_corpus_runs_every_script_through_the_seam/,
		'the conformance corpus test ran');
	like($out, qr/external_scripts_fetch_under_policy_and_run_before_deferred_scripts/,
		'the script lifecycle test ran');
	like($out, qr/script_failures_are_contained_and_reported_per_script/,
		'the script containment test ran');
	like($out, qr/clamps_short_and_long_delays_order_and_reschedule_intervals/,
		'the timer clamp/order test ran');
	like($out, qr/hidden_pages_suspend_timers_and_animation_frames/,
		'the hidden-view timer suspension test ran');
	like($out, qr/pump_async_fires_due_timers_and_animation_frames_when_visible/,
		'the host-loop timer/idle test ran');
	like($out, qr/form_selection_ime_files_and_validity_host_functions_roundtrip/,
		'the form/IME/selection binding test ran');
	like($out, qr/native_event_dispatch_reaches_rust_listeners_and_js_bridge_is_installed/,
		'the event-bridge test ran');
	like($out, qr/host_boundary_rejects_oversized_and_nul_strings_and_logs_console/,
		'the host-boundary validation test ran');
	like($out, qr/cookie_policy_refuses_script_cookies_blocked_hosts_and_large_jars/,
		'the cookie policy test ran');
	like($out, qr/storage_policy_enforces_origins_ephemeral_profiles_and_quota/,
		'the storage policy test ran');
	like($out, qr/house_user_stylesheet_overrides_site_and_inline_css/,
		'the house stylesheet test ran');
	like($out, qr/run_page_applies_policy_and_contains_script_failures/,
		'the policy page-run test ran');
	like($out, qr/insert_adjacent_html_places_fragments/,
		'the DOM insertion test ran');
	like($out, qr/base64_decodes_and_rejects_invalid_input/,
		'the WebSocket binary tests ran');
	like($out, qr/rejection_log_dedupes_counts_caps_and_drains/,
		'the rejection log test ran');
	like($out, qr/rejection_host_function_and_microtask_shim_cross_the_seam/,
		'the rejection host-function test ran');
	like($out, qr/cookie_name_prefixes_require_secure_host_and_root_path/,
		'the cookie prefix test ran');
	like($out, qr/rawtext_elements_keep_markup_as_text/,
		'the HTML rawtext test ran');
	like($out, qr/aria_states_and_roles_follow_the_dom/,
		'the accessibility ARIA breadth test ran');
	like($out, qr/aria_describedby_landmark_roles_and_live_defaults/,
		'the accessibility describedby/landmark test ran');
	like($out, qr/media_device_sink_records_presented_frames/,
		'the media device sink test ran');
	like($out, qr/media_video_and_audio_shims_expose_the_sink_host/,
		'the media video/audio shim test ran');
	like($out, qr/canvas_scene_node_presents_rgba_pixels_into_the_scene/,
		'the canvas scene presentation test ran');
	like($out, qr/canvas_hub_presents_a_canvas_into_a_scene/,
		'the canvas hub presentation test ran');
	like($out, qr/rejection_console_lines_report_pending_entries/,
		'the rejection console test ran');
	like($out, qr/rtc_connection_offer_answer_and_data_channel_flow/,
		'the RTC connection test ran');
	like($out, qr/rtc_capture_requires_host_grant_and_produces_tracks/,
		'the RTC capture test ran');
	like($out, qr/rtc_host_functions_cross_the_runtime_seam/,
		'the RTC host-function test ran');
	like($out, qr/isolation_reuses_same_site_and_separates_origins_and_profiles/,
		'the site isolation test ran');
	like($out, qr/isolation_can_share_processes_and_enforces_the_process_limit/,
		'the shared-process/limit test ran');
	like($out, qr/sandbox_profiles_encode_the_house_floor/,
		'the sandbox profile test ran');
	like($out, qr/supervisor_restarts_a_crashed_process_a_bounded_number_of_times/,
		'the crash restart supervision test ran');
	like($out, qr/untrusted_policy_denies_by_default_and_prompts_need_a_gesture/,
		'the untrusted permission policy test ran');
	like($out, qr/first_party_policy_allows_house_actions_and_gates_stored_decisions/,
		'the first-party permission broker test ran');
	like($out, qr/permission_names_parse_for_host_and_ui_records/,
		'the permission name parsing test ran');
	like($out, qr/trust_policy_upgrades_hsts_and_blocks_mixed_content/,
		'the trust policy tests ran');
	like($out, qr/preflight_runs_for_non_simple_cross_origin_requests/,
		'the CORS preflight tests ran');
	like($out, qr/parses_csp_directives_and_matches_sources/,
		'the CSP tests ran');
	like($out, qr/cookie_expires_attribute_parses_and_samesite_none_requires_secure/,
		'the cookie Expires/SameSite test ran');
	like($out, qr/parses_and_matches_attribute_flags_and_lang/,
		'the selector :lang/attribute-flag test ran');
	like($out, qr/performance_now_and_time_origin_cross_the_timer_shim/,
		'the performance.now/timeOrigin test ran');
	like($out, qr/xhr_binary_response_types_expose_base64_bytes/,
		'the XHR binary response test ran');
	like($out, qr/history_push_replace_back_forward_and_bounds/,
		'the history API test ran');
	like($out, qr/history_host_functions_cross_the_runtime_seam/,
		'the history host-function test ran');
	like($out, qr/clipboard_requires_host_permission_and_round_trips_text/,
		'the clipboard permission test ran');
	like($out, qr/clipboard_host_functions_cross_the_runtime_seam/,
		'the clipboard host-function test ran');
	like($out, qr/url_parses_resolves_and_serializes_parts/,
		'the URL parsing test ran');
	like($out, qr/url_search_params_mutate_and_round_trip/,
		'the URLSearchParams test ran');
	like($out, qr/audio_context_renders_stereo_and_device_sink/,
		'the WebAudio stereo/device-sink test ran');
	like($out, qr/web_audio_stereo_and_sink_host_functions_cross_the_seam/,
		'the WebAudio stereo host-function test ran');
	like($out, qr/canvas2d_curves_arc_rect_and_save_restore/,
		'the Canvas 2D curves/state test ran');
	like($out, qr/canvas_curves_arc_and_state_host_functions_cross_the_seam/,
		'the Canvas 2D curves/state host-function test ran');
}

SKIP: {
	skip 'JAWN_WEB_NATIVE_TLS not set', 2 unless length $cargo && $ENV{'JAWN_WEB_NATIVE_TLS'};

	my $target = tempdir(CLEANUP => 1);
	local $ENV{'CARGO_TARGET_DIR'} = $target;
	my $out = `'$cargo' test --offline --manifest-path '$manifest' -p jawn-web -p jawn-web-host --features native-tls 2>&1`;
	is($? >> 8, 0, 'cargo test -p jawn-web -p jawn-web-host --features native-tls passes')
		or diag($out);
	like($out, qr/native_tls_transport_builds_and_reports_unreachable_https/,
		'the TLS transport test ran');
}

like(read_file("$crate/src/bin/jawn_web.rs"), qr/--capabilities/,
	'the host binary reports the compiled backends');

# Grid layout slice: style tracks and the grid layout path.
like($doc, qr/A3 grid layout landed 2026-12-23/,
	'and records the grid layout slice');
like($doc, qr/A4 slices 0–4 landed 2026-12-23/,
	'and records the A4 slices landed');
like($doc, qr/A4\.1 ES module loader and inline handlers landed 2026-12-23/,
	'and records the ES module loader and inline handlers');
like($doc, qr/A4\.2 microtasks and rejection reporting landed 2026-12-23/,
	'and records the microtasks and rejection reporting');
like($doc, qr/A5 asynchronous IndexedDB API landed 2026-12-23/,
	'and records the asynchronous IndexedDB API');
like(read_file("$root/docs/engine-a-compatibility.md"),
	qr/A5 asynchronous IndexedDB API landed 2026-12-23/,
	'and the acceptance plan records the asynchronous IndexedDB API');
like(read_file("$root/docs/engine-a-compatibility.md"),
	qr/A4\.2 microtasks and rejection reporting landed 2026-12-23/,
	'and the acceptance plan records microtasks and rejection reporting');
like(read_file("$root/docs/engine-a-compatibility.md"),
	qr/A4\.1 ES module loader and inline handlers landed 2026-12-23/,
	'and the acceptance plan records the module loader and inline handlers');
like(read_file("$root/docs/engine-a-compatibility.md"),
	qr/A4 slices 0–4 landed 2026-12-23/,
	'and records the A4 slices in the acceptance plan');
like(read_file("$root/docs/engine-a-compatibility.md"),
	qr/Grid layout landed 2026-12-23/,
	'and records the grid slice');
like(read_file("$domdir/src/style.rs"), qr/fn apply_replaced_ua/,
	'replaced elements get UA boxes from their attributes');
like(read_file("$domdir/src/layout.rs"),
	qr/fn replaced_elements_paint_boxes_from_attributes_and_alt_text/,
	'and paint their boxes and alt text');
like(read_file("$domdir/src/style.rs"), qr/replaced_intrinsic_size/,
	'replaced elements keep their attribute aspect ratio');
like(read_file("$domdir/src/layout.rs"), qr/fn fit_alt_text/,
	'and fit img alt text to the content box');
like(read_file("$root/docs/compositor-backed-engine.md"),
	qr/A3 replaced-element attribute ratio and alt-text fitting landed 2026-12-25/,
	'and records the replaced-element ratio slice');
like(read_file("$root/docs/compositor-backed-engine.md"),
	qr/A3 replaced elements landed 2026-12-23/,
	'and records the replaced-elements slice');
like(read_file("$root/docs/engine-a-compatibility.md"),
	qr/A3 replaced elements landed 2026-12-23/,
	'and the acceptance plan records it');
like(read_file("$domdir/src/style.rs"), qr/pub enum Position/,
	'positioning and insets are modelled');
like(read_file("$domdir/src/layout.rs"),
	qr/fn absolute_position_places_boxes_out_of_flow/,
	'and relative/absolute positioning lays out');
like(read_file("$root/docs/compositor-backed-engine.md"),
	qr/A3 positioning landed 2026-12-23/,
	'and records the positioning slice');
like(read_file("$root/docs/engine-a-compatibility.md"),
	qr/A3 positioning landed 2026-12-23/,
	'and the acceptance plan records positioning');

# DOM classList/dataset/style/closest slice.
like($doc, qr/DOM classList, dataset, style and closest landed 2026-12-23/,
	'and records the DOM classList/dataset/closest slice');
like(read_file("$root/docs/engine-a-compatibility.md"),
	qr/DOM classList, dataset, style and closest landed 2026-12-23/,
	'and records the DOM classList/dataset/closest slice');
like(read_file("$jtext/src/html.rs"), qr/fn optional_end_tags_close_automatically/,
	'HTML optional end tags auto-close');
like($doc, qr/HTML optional end tags landed 2026-12-23/,
	'and the design note records the optional-end-tag slice');
like(read_file("$root/docs/engine-a-compatibility.md"),
	qr/HTML optional end tags landed 2026-12-23/,
	'and the acceptance plan records it');
like(read_file("$jtext/src/html.rs"), qr/fn decodes_named_entities_breadth/,
	'HTML decodes common named entities');
like($doc, qr/HTML named entity breadth landed 2026-12-23/,
	'and the design note records the entity slice');
like(read_file("$root/docs/engine-a-compatibility.md"),
	qr/HTML named entity breadth landed 2026-12-23/,
	'and the acceptance plan records entity breadth');
# WebSocket subprotocol and close reason slice.
like($doc, qr/WebSocket subprotocols and close reason landed 2026-12-23/,
	'and records the WebSocket subprotocol slice');
like(read_file("$root/docs/engine-a-compatibility.md"),
	qr/WebSocket subprotocols and close reason landed 2026-12-23/,
	'and records the WebSocket subprotocol slice');

 like(read_file("$domdir/src/style.rs"), qr/pub enum BoxSizing/,
	'box-sizing and min/max-height are modelled');
like(read_file("$domdir/src/layout.rs"),
	qr/fn border_box_width_includes_padding_and_border/,
	'border-box widths and height limits lay out');
like($doc, qr/A3 box-sizing and height limits landed 2026-12-23/,
	'and the design note records the sizing slice');
like(read_file("$root/docs/engine-a-compatibility.md"),
	qr/A3 box-sizing and height limits landed 2026-12-23/,
	'and the acceptance plan records sizing');

like(read_file("$domdir/src/style.rs"), qr/pub enum TextTransform/,
	'text-transform is modelled');
like(read_file("$domdir/src/layout.rs"), qr/fn apply_text_transform/,
	'and applied to collected text');
like($doc, qr/A3 text-transform landed 2026-12-23/,
	'and the design note records text-transform');
like(read_file("$root/docs/engine-a-compatibility.md"),
	qr/A3 text-transform landed 2026-12-23/,
	'and the acceptance plan records text-transform');

like(read_file("$domdir/src/style.rs"), qr/pub enum Overflow/,
	'overflow is modelled');
like(read_file("$domdir/src/layout.rs"),
	qr/fn overflow_hidden_clips_children_to_the_box/,
	'and overflow hidden clips children');
like($doc, qr/A3 overflow hidden clipping landed 2026-12-23/,
	'and the design note records overflow clipping');
like(read_file("$root/docs/engine-a-compatibility.md"),
	qr/A3 overflow hidden clipping landed 2026-12-23/,
	'and the acceptance plan records overflow clipping');

like(read_file("$domdir/src/layout.rs"),
	qr/fn border_radius_rounds_background_and_border/,
	'and border-radius rounds the box');
like($doc, qr/A3 border-radius landed 2026-12-23/,
	'and the design note records border-radius');
like(read_file("$root/docs/engine-a-compatibility.md"),
	qr/A3 border-radius landed 2026-12-23/,
	'and the acceptance plan records border-radius');
like(read_file("$domdir/src/style.rs"), qr/pub enum BackgroundSize/,
	'background repeat, position and size are modelled');
like(read_file("$domdir/src/layout.rs"), qr/fn paint_background_image/,
	'and background images tile at the declared size and position');
like($doc, qr/A3 background repeat, position and size landed 2026-12-25/,
	'and the design note records background repeat/position/size');
like(read_file("$root/docs/engine-a-compatibility.md"),
	qr/A3 background repeat, position and size landed 2026-12-25/,
	'and the acceptance plan records background repeat/position/size');

like(read_file("$domdir/src/style.rs"), qr/pub enum BorderStyle/,
	'border-style is modelled');
like(read_file("$domdir/src/layout.rs"),
	qr/fn border_style_draws_dashed_and_dotted_borders/,
	'and dashed/dotted borders paint');
like($doc, qr/A3 border-style landed 2026-12-23/,
	'and the design note records border-style');
like(read_file("$root/docs/engine-a-compatibility.md"),
	qr/A3 border-style landed 2026-12-23/,
	'and the acceptance plan records border-style');

like(read_file("$domdir/src/style.rs"), qr/pub struct TextDecoration/,
	'text-decoration is modelled');
like(read_file("$domdir/src/layout.rs"),
	qr/fn text_decoration_paints_underline_line_through_and_overline/,
	'and decoration rules paint with text');
like($doc, qr/A3 text-decoration landed 2026-12-23/,
	'and the design note records text-decoration');
like(read_file("$root/docs/engine-a-compatibility.md"),
	qr/A3 text-decoration landed 2026-12-23/,
	'and the acceptance plan records text-decoration');
like(read_file("$domdir/src/style.rs"), qr/pub enum TextDecorationStyle/,
	'text-decoration style and colour are modelled');
like(read_file("$domdir/src/layout.rs"), qr/fn paint_decoration_line/,
	'and decoration lines paint the chosen style');
like($doc, qr/A3 text-decoration styles landed 2026-12-25/,
	'and the design note records decoration styles');
like(read_file("$root/docs/engine-a-compatibility.md"),
	qr/A3 text-decoration styles landed 2026-12-25/,
	'and the acceptance plan records decoration styles');

like(read_file("$domdir/src/style.rs"), qr/pub enum WhiteSpace/,
	'white-space is modelled');
like(read_file("$domdir/src/layout.rs"),
	qr/fn white_space_nowrap_keeps_text_on_one_line/,
	'and nowrap keeps text on one line');
like($doc, qr/A3 white-space nowrap landed 2026-12-23/,
	'and the design note records white-space nowrap');
like(read_file("$root/docs/engine-a-compatibility.md"),
	qr/A3 white-space nowrap landed 2026-12-23/,
	'and the acceptance plan records white-space nowrap');

like(read_file("$domdir/src/layout.rs"),
	qr/fn text_indent_shifts_the_first_line_only/,
	'and text-indent shifts the first line');
like($doc, qr/A3 text-indent landed 2026-12-23/,
	'and the design note records text-indent');
like(read_file("$root/docs/engine-a-compatibility.md"),
	qr/A3 text-indent landed 2026-12-23/,
	'and the acceptance plan records text-indent');

like(read_file("$domdir/src/style.rs"), qr/pub enum VerticalAlign/,
	'vertical-align is modelled');
like(read_file("$domdir/src/layout.rs"),
	qr/fn vertical_align_positions_inline_blocks_on_the_line/,
	'and inline blocks align vertically');
like($doc, qr/A3 vertical-align landed 2026-12-23/,
	'and the design note records vertical-align');
like(read_file("$root/docs/engine-a-compatibility.md"),
	qr/A3 vertical-align landed 2026-12-23/,
	'and the acceptance plan records vertical-align');
like(read_file("$domdir/src/style.rs"), qr/Percent\(i32\)/,
	'vertical-align accepts length and percentage offsets');
like($doc, qr/A3 vertical-align length and percentage offsets landed 2026-12-25/,
	'and the design note records vertical-align offsets');
like(read_file("$root/docs/engine-a-compatibility.md"),
	qr/A3 vertical-align length and percentage offsets landed 2026-12-25/,
	'and the acceptance plan records vertical-align offsets');

like(read_file("$domdir/src/style.rs"), qr/fn apply_ua_typography/,
	'UA typography defaults are applied');
like(read_file("$domdir/src/layout.rs"),
	qr/fn ua_typography_renders_heading_hr_and_list_indent/,
	'and render with sizes, rules and indentation');
like($doc, qr/A3 UA typography defaults landed 2026-12-23/,
	'and the design note records UA typography');
like(read_file("$root/docs/engine-a-compatibility.md"),
	qr/A3 UA typography defaults landed 2026-12-23/,
	'and the acceptance plan records UA typography');

like(read_file("$domdir/src/layout.rs"),
	qr/fn adjacent_block_margins_collapse_to_the_larger/,
	'and adjacent block margins collapse');
like($doc, qr/A3 vertical margin collapsing landed 2026-12-23/,
	'and the design note records margin collapsing');
like(read_file("$root/docs/engine-a-compatibility.md"),
	qr/A3 vertical margin collapsing landed 2026-12-23/,
	'and the acceptance plan records margin collapsing');

like(read_file("$domdir/src/layout.rs"),
	qr/fn white_space_pre_preserves_spaces_and_newlines/,
	'and pre whitespace keeps spaces and line feeds');
like($doc, qr/A3 white-space pre modes landed 2026-12-23/,
	'and the design note records pre whitespace modes');
like(read_file("$root/docs/engine-a-compatibility.md"),
	qr/A3 white-space pre modes landed 2026-12-23/,
	'and the acceptance plan records pre whitespace modes');

like(read_file("$domdir/src/layout.rs"),
	qr/fn line_height_advances_wrapped_lines/,
	'and line-height advances wrapped lines');
like($doc, qr/A3 line-height landed 2026-12-23/,
	'and the design note records line-height');
like(read_file("$root/docs/engine-a-compatibility.md"),
	qr/A3 line-height landed 2026-12-23/,
	'and the acceptance plan records line-height');

like(read_file("$domdir/src/layout.rs"),
	qr/fn list_items_paint_bullet_and_decimal_markers/,
	'and list items paint their markers');
like($doc, qr/A3 list markers landed 2026-12-23/,
	'and the design note records list markers');
like(read_file("$root/docs/engine-a-compatibility.md"),
	qr/A3 list markers landed 2026-12-23/,
	'and the acceptance plan records list markers');

like(read_file("$domdir/src/layout.rs"),
	qr/fn overflow_auto_paints_a_vertical_scrollbar_when_content_overflows/,
	'and overflow auto paints a scrollbar');
like($doc, qr/A3 overflow scrollbars landed 2026-12-23/,
	'and the design note records overflow scrollbars');
like(read_file("$root/docs/engine-a-compatibility.md"),
	qr/A3 overflow scrollbars landed 2026-12-23/,
	'and the acceptance plan records overflow scrollbars');

like(read_file("$domdir/src/layout.rs"),
	qr/fn opacity_blends_the_block_and_its_children/,
	'and opacity blends a block and its children');
like($doc, qr/A3 opacity landed 2026-12-23/,
	'and the design note records opacity');
like(read_file("$root/docs/engine-a-compatibility.md"),
	qr/A3 opacity landed 2026-12-23/,
	'and the acceptance plan records opacity');

like(read_file("$netdir/src/cache.rs"),
	qr/fn heuristic_freshness_uses_ten_percent_of_last_modified_age/,
	'the cache derives heuristic freshness from Last-Modified');
like($doc, qr/A5 cache heuristic freshness landed 2026-12-23/,
	'and the design note records cache heuristic freshness');
like(read_file("$root/docs/engine-a-compatibility.md"),
	qr/A5 cache heuristic freshness landed 2026-12-23/,
	'and the acceptance plan records cache heuristic freshness');
# DOM insertion and fragment slice.
like($doc, qr/DOM insertion APIs and fragments landed 2026-12-23/,
	'and records the DOM insertion slice');
like(read_file("$root/docs/engine-a-compatibility.md"),
	qr/DOM insertion APIs and fragments landed 2026-12-23/,
	'and records the DOM insertion slice');
# WebSocket binary messages slice.
like($doc, qr/WebSocket binary messages and binaryType landed 2026-12-23/,
	'and records the WebSocket binary slice');
like(read_file("$root/docs/engine-a-compatibility.md"),
	qr/WebSocket binary messages landed 2026-12-23/,
	'and records the WebSocket binary slice');
# A4.1 script watchdog slice.
like(read_file("$core/src/watchdog.rs"), qr/pub struct ScriptWatchdog/,
	'the script watchdog tracks per-script and per-turn budgets');
like(read_file("$core/src/watchdog.rs"), qr/pub struct WatchdogBudget/,
	'and exposes the backend-facing budget');
like(read_file("$core/src/watchdog.rs"), qr/pub enum WatchdogStop/,
	'and classifies watchdog stops');
like(read_file("$netdir/src/policy.rs"), qr/max_script_time_ms/,
	'the script policy carries watchdog time budgets');
like(read_file("$host/src/scripts.rs"), qr/WatchdogStop::TurnBudget/,
	'and the script runner reports watchdog stops and turn skips');
like(read_file("$core/src/runtime.rs"), qr/fn set_watchdog/,
	'the runtime seam carries the watchdog budget hook');
like(read_file("$host/src/jawnjs_backend.rs"), qr/fn set_watchdog/,
	'and the jawnjs adapter forwards the step budget');
like(read_file("$host/src/jawnjs_backend.rs"), qr/set_max_time_ms/,
	'and the wall-clock budget');
ok(-f "$crate/tests/a4_watchdog.rs", 'the watchdog integration test exists');
like($doc, qr/A4\.1 script watchdog landed 2026-12-24/,
	'and the design note records the watchdog slice');
like(read_file("$root/docs/engine-a-compatibility.md"),
	qr/A4\.1 script watchdog landed 2026-12-24/,
	'and the acceptance plan records the watchdog slice');
# Cookie name prefix slice.
like($doc, qr/A5 cookie name prefixes landed 2026-12-23/,
	'and records the cookie prefix slice');
like(read_file("$root/docs/engine-a-compatibility.md"),
	qr/A5 cookie name prefixes landed 2026-12-23/,
	'and records the cookie prefix slice');
# HTML rawtext slice.
like($doc, qr/HTML rawtext elements landed 2026-12-23/,
	'and records the HTML rawtext slice');
like(read_file("$root/docs/engine-a-compatibility.md"),
	qr/HTML rawtext elements landed 2026-12-23/,
	'and records the HTML rawtext slice');
# Accessibility ARIA breadth slice.
like($doc, qr/A9 accessibility ARIA breadth landed 2026-12-23/,
	'and records the accessibility ARIA breadth slice');
like(read_file("$root/docs/engine-a-compatibility.md"),
	qr/A9 accessibility ARIA breadth landed 2026-12-23/,
	'and records the accessibility ARIA breadth slice');
# Dynamic first-party scripts and stylesheets slice.
like(read_file("$host/src/dynamic_assets.rs"), qr/pub struct DynamicAssetReport/,
	'the dynamic asset pump reports scripts and styles');
like(read_file("$host/src/dynamic_assets.rs"), qr/pub fn pump_dynamic_assets/,
	'and Page can pump dynamic assets');
like(read_file("$netdir/src/policy.rs"), qr/fn allows_dynamic_asset/,
	'policy limits dynamic assets to the house origin');
like(read_file("$host/src/dom_bindings.rs"), qr/pub\(crate\) struct DomSlot/,
	'and the DOM slot can be relinked for later turns');
ok(-f "$crate/tests/a4_dynamic_assets.rs", 'the dynamic assets integration test exists');
like($doc, qr/A4\.1\/A4\.3 dynamic first-party scripts and stylesheets landed 2026-12-24/,
	'and the design note records dynamic first-party assets');
like(read_file("$root/docs/engine-a-compatibility.md"),
	qr/A4\.1\/A4\.3 dynamic first-party scripts and stylesheets landed 2026-12-24/,
	'and the acceptance plan records dynamic first-party assets');
# Accessibility describedby and landmark roles slice.
like($doc, qr/accessibility descriptions and landmark roles landed 2026-12-23/,
	'and records the accessibility descriptions/landmark slice');
like(read_file("$root/docs/engine-a-compatibility.md"),
	qr/accessibility descriptions and landmark roles landed 2026-12-23/,
	'and records the accessibility descriptions/landmark slice');
# Async Cache Storage API shim slice.
like(read_file("$netdir/src/cache_storage.rs"), qr/globalThis\.caches/,
	'the async caches API shim is installed');
like($doc, qr/A5 async Cache Storage API shim landed 2026-12-24/,
	'and the design note records the async Cache Storage shim');
like(read_file("$root/docs/engine-a-compatibility.md"),
	qr/A5 async Cache Storage API shim landed 2026-12-24/,
	'and the acceptance plan records the async Cache Storage shim');
# Media video/audio shims and device sink slice.
like(read_file("$leaf/src/media.rs"), qr/pub struct RecordingSink/,
	'the media device sink fake is present');
like(read_file("$leaf/src/media.rs"), qr/globalThis\.jawnosVideo/,
	'and the video/audio JS shims are installed');
like($doc, qr/A7 jawn-video\/jawn-audio JS shims and device sink landed 2026-12-24/,
	'and the design note records the media shims and sink');
like(read_file("$root/docs/engine-a-compatibility.md"),
	qr/A7 jawn-video\/jawn-audio JS shims and device sink landed 2026-12-24/,
	'and the acceptance plan records the media shims and sink');
# Canvas scene presentation slice.
like(read_file("$domdir/src/canvas.rs"), qr/pub fn image_data/,
	'canvas pixels convert to a scene image');
like(read_file("$domdir/src/canvas.rs"), qr/pub fn present\b/,
	'and the hub presents a canvas into a scene');
like($doc, qr/A7 canvas scene presentation landed 2026-12-24/,
	'and the design note records canvas scene presentation');
like(read_file("$root/docs/engine-a-compatibility.md"),
	qr/A7 canvas scene presentation landed 2026-12-24/,
	'and the acceptance plan records canvas scene presentation');
# Unhandled-rejection console slice.
like(read_file("$core/src/rejections.rs"), qr/pub fn console_lines/,
	'pending rejections produce console lines');
like(read_file("$core/src/rejections.rs"), qr/unhandledrejection/,
	'and the shim dispatches the unhandledrejection event');
like($doc, qr/A4\.2 unhandled-rejection console landed 2026-12-24/,
	'and the design note records the rejection console');
like(read_file("$root/docs/engine-a-compatibility.md"),
	qr/A4\.2 unhandled-rejection console landed 2026-12-24/,
	'and the acceptance plan records the rejection console');
# RTC and capture core slice.
like(read_file("$leaf/src/rtc.rs"), qr/pub struct RtcHub/,
	'the RTC hub is present');
like(read_file("$leaf/src/rtc.rs"), qr/pub const JAWNOS_RTC_SHIM_JS/,
	'with RTCPeerConnection and capture shims');
like(join('', map { read_file("$host/src/$_") } qw(lib.rs page.rs exports.rs)), qr/pub fn install_rtc_host_functions/,
	'and page RTC wiring');
like($doc, qr/A7 RTC and capture core landed 2026-12-24/,
	'and the design note records the RTC/capture slice');
like(read_file("$root/docs/engine-a-compatibility.md"),
	qr/A7 RTC and capture core landed 2026-12-24/,
	'and the acceptance plan records the RTC/capture slice');
# Cookie Expires and SameSite=None slice.
like($doc, qr/cookie Expires and SameSite=None landed 2026-12-23/,
	'and records the cookie Expires/SameSite slice');
like(read_file("$root/docs/engine-a-compatibility.md"),
	qr/cookie Expires and SameSite=None landed 2026-12-23/,
	'and records the cookie Expires/SameSite slice');
# A4.4 policy caps slice.
like(read_file("$netdir/src/console_log.rs"), qr/pub struct ConsoleLog/,
	'the console log module with privacy filtering exists');
like(read_file("$netdir/src/console_log.rs"), qr/pub fn privacy_filter_text/,
	'and ships a built-in privacy filter');
like(read_file("$netdir/src/policy.rs"), qr/pub struct StylePolicy/,
	'style caps are part of the page policy');
like(read_file("$domdir/src/css.rs"), qr/pub fn parse_limited/,
	'and the stylesheet parser honours byte/rule/declaration caps');
like(read_file("$netdir/src/net.rs"), qr/fn set_max_response_bytes/,
	'the network enforces the per-policy response body cap');
ok(-f "$crate/tests/a4_policy_caps.rs", 'the policy caps integration test exists');
like($doc, qr/A4\.4 policy caps landed 2026-12-24/,
	'and the design note records the policy caps slice');
like(read_file("$root/docs/engine-a-compatibility.md"),
	qr/A4\.4 policy caps landed 2026-12-24/,
	'and the acceptance plan records the policy caps slice');
# Selector :lang and attribute flags slice.
like($doc, qr/selector :lang and attribute flags landed 2026-12-23/,
	'and records the selector :lang/flags slice');
like(read_file("$root/docs/engine-a-compatibility.md"),
	qr/selector :lang and attribute flags landed 2026-12-23/,
	'and records the selector :lang/flags slice');
# A4.5 crash containment and measurement slice.
like(read_file("$core/src/containment.rs"), qr/pub struct CrashLog/,
	'the crash containment log exists');
like(read_file("$core/src/containment.rs"), qr/pub fn contain\b/,
	'and contains panics at the host boundary');
like(read_file("$host/src/measure.rs"), qr/pub fn measure_page/,
	'the per-machine measurement helper exists');
like(read_file("$host/src/measure.rs"), qr/pub struct Measurement/,
	'with the shared measurement shape');
ok(-f "$crate/tests/a4_containment.rs", 'the containment integration test exists');
like($doc, qr/A4\.5 crash containment and measurement helpers landed 2026-12-24/,
	'and the design note records crash containment');
like(read_file("$root/docs/engine-a-compatibility.md"),
	qr/A4\.5 crash containment and measurement helpers landed 2026-12-24/,
	'and the acceptance plan records crash containment');
# performance.now and timeOrigin slice.
like($doc, qr/performance\.now and timeOrigin landed 2026-12-23/,
	'and records the performance.now slice');
like(read_file("$root/docs/engine-a-compatibility.md"),
	qr/performance\.now and timeOrigin landed 2026-12-23/,
	'and records the performance.now slice');
# XHR binary response types slice.
like($doc, qr/XHR binary response types landed 2026-12-23/,
	'and records the XHR binary response slice');
like(read_file("$root/docs/engine-a-compatibility.md"),
	qr/XHR binary response types landed 2026-12-23/,
	'and records the XHR binary response slice');
# History API slice.
like(read_file("$netdir/src/history.rs"), qr/pub struct History\b/,
	'the session history core is present');
like(read_file("$netdir/src/history.rs"), qr/JAWNOS_HISTORY_SHIM_JS/,
	'with a history/popstate JS shim');
like(join('', map { read_file("$host/src/$_") } qw(lib.rs page.rs exports.rs)), qr/pub fn install_history_host_functions/,
	'and page history wiring');
like($doc, qr/A4\.2 History API landed 2026-12-24/,
	'and the design note records the history API');
like(read_file("$root/docs/engine-a-compatibility.md"),
	qr/A4\.2 History API landed 2026-12-24/,
	'and the acceptance plan records the history API');
# Clipboard API slice.
like(read_file("$leaf/src/clipboard.rs"), qr/pub struct Clipboard/,
	'the clipboard core is present');
like(read_file("$leaf/src/clipboard.rs"), qr/JAWNOS_CLIPBOARD_SHIM_JS/,
	'with a navigator.clipboard shim');
like(join('', map { read_file("$host/src/$_") } qw(lib.rs page.rs exports.rs)), qr/pub fn install_clipboard_host_functions/,
	'and page clipboard wiring');
like($doc, qr/A5 Clipboard API landed 2026-12-24/,
	'and the design note records the clipboard API');
like(read_file("$root/docs/engine-a-compatibility.md"),
	qr/A5 Clipboard API landed 2026-12-24/,
	'and the acceptance plan records the clipboard API');
# URL and URLSearchParams slice.
like(read_file("$netdir/src/url_api.rs"), qr/pub struct Url\b/,
	'the URL parser is present');
like(read_file("$netdir/src/url_api.rs"), qr/pub struct UrlSearchParams/,
	'with URLSearchParams');
like(read_file("$netdir/src/url_api.rs"), qr/JAWNOS_URL_SHIM_JS/,
	'and URL/URLSearchParams globals');
like($doc, qr/A4\.1 URL and URLSearchParams landed 2026-12-24/,
	'and the design note records the URL API');
like(read_file("$root/docs/engine-a-compatibility.md"),
	qr/A4\.1 URL and URLSearchParams landed 2026-12-24/,
	'and the acceptance plan records the URL API');
# WebAudio stereo and device sink slice.
like(read_file("$leaf/src/audio.rs"), qr/pub struct RenderedAudio/,
	'the rendered audio block is present');
like(read_file("$leaf/src/audio.rs"), qr/pub trait AudioSink/,
	'with a device sink seam');
like(read_file("$leaf/src/audio.rs"), qr/pub fn render_stereo/,
	'and stereo rendering');
like($doc, qr/A7 WebAudio stereo and device sink landed 2026-12-24/,
	'and the design note records WebAudio stereo/sink');
like(read_file("$root/docs/engine-a-compatibility.md"),
	qr/A7 WebAudio stereo and device sink landed 2026-12-24/,
	'and the acceptance plan records WebAudio stereo/sink');
# Canvas 2D curves and state stack slice.
like(read_file("$domdir/src/canvas.rs"), qr/pub fn quadratic_curve_to/,
	'Canvas 2D quadratic curves are present');
like(read_file("$domdir/src/canvas.rs"), qr/pub fn arc\b/,
	'with arc support');
like(read_file("$domdir/src/canvas.rs"), qr/pub fn save\b/,
	'and a save/restore state stack');
like($doc, qr/A7 Canvas 2D curves, arc and state stack landed 2026-12-24/,
	'and the design note records Canvas 2D path/state breadth');
like(read_file("$root/docs/engine-a-compatibility.md"),
	qr/A7 Canvas 2D curves, arc and state stack landed 2026-12-24/,
	'and the acceptance plan records Canvas 2D path/state breadth');
# A4.3 layout-visible API slice.
like(read_file("$domdir/src/layout.rs"), qr/pub fn layout_element_boxes/,
	'layout records element border boxes');
like(read_file("$domdir/src/layout_api.rs"), qr/pub fn bounding_rect_json/,
	'and the layout API answers bounding rects');
like(read_file("$domdir/src/layout_api.rs"), qr/pub fn computed_style_json/,
	'and computed styles');
like(read_file("$host/src/dom_bindings.rs"), qr/__jawn_dom_bounding_rect/,
	'the DOM shim exposes getBoundingClientRect');
like(read_file("$host/src/dom_bindings.rs"), qr/globalThis\.getComputedStyle/,
	'and getComputedStyle');
like(join('', map { read_file("$host/src/$_") } qw(lib.rs page.rs exports.rs)), qr/pub fn set_viewport/,
	'and Page tracks the viewport');
ok(-f "$crate/tests/a4_layout_api.rs", 'the layout API integration test exists');
like($doc, qr/A4\.3 layout-visible API landed 2026-12-24/,
	'and the design note records the layout-visible API');
like(read_file("$root/docs/engine-a-compatibility.md"),
	qr/A4\.3 layout-visible API landed 2026-12-24/,
	'and the acceptance plan records the layout-visible API');
# HTMLImageElement size properties and computed visibility/opacity (job 00000519).
like(read_file("$host/src/dom_bindings.rs"), qr/__jawn_dom_image_info/,
	'the DOM shim reports image natural size and complete');
like(read_file("$host/src/dom_bindings.rs"), qr/get naturalWidth\(\)/,
	'and exposes HTMLImageElement naturalWidth');
like(read_file("$domdir/src/layout_api.rs"), qr/\\"visibility\\":/,
	'computed style reports visibility');
like(read_file("$domdir/src/layout_api.rs"), qr/\\"opacity\\":/,
	'and opacity');
# A3 grid track spans and explicit placement slice.
like(read_file("$domdir/src/style.rs"), qr/pub enum GridLine/,
	'grid item placement lines and spans are modelled');
like(read_file("$domdir/src/layout.rs"), qr/fn place_grid_items/,
	'and grid layout honours spans and explicit placement');
like($doc, qr/A3 grid track spans and explicit placement landed 2026-12-24/,
	'and the design note records the grid span slice');
like(read_file("$root/docs/engine-a-compatibility.md"),
	qr/A3 grid track spans and explicit placement landed 2026-12-24/,
	'and the acceptance plan records the grid span slice');
# A3 flex and grid align-self and order slice.
like(read_file("$domdir/src/style.rs"), qr/pub align_self: Option<AlignItems>/,
	'align-self and order are modelled in computed style');
like(read_file("$domdir/src/layout.rs"), qr/sort_by_key\(\|item\| item\.style\.order\)/,
	'and flex/grid layout sort items by order');
like($doc, qr/A3 flex and grid align-self and order landed 2026-12-24/,
	'and the design note records the align-self/order slice');
like(read_file("$root/docs/engine-a-compatibility.md"),
	qr/A3 flex and grid align-self and order landed 2026-12-24/,
	'and the acceptance plan records the align-self/order slice');
# A3 text-align justify slice.
like(read_file("$root/engine/crates/jawn-ui/src/text.rs"), qr/Justify,/,
	'TextAlign models justify');
like(read_file("$domdir/src/style.rs"), qr/TextAlign::Justify/,
	'and the stylesheet parses text-align: justify');
like(read_file("$domdir/src/layout.rs"), qr/extra_per_space/,
	'and layout distributes free space across justified spaces');
like($doc, qr/A3 text-align justify landed 2026-12-24/,
	'and the design note records text-align justify');
like(read_file("$root/docs/engine-a-compatibility.md"),
	qr/A3 text-align justify landed 2026-12-24/,
	'and the acceptance plan records text-align justify');
# A3 word-break and overflow-wrap slice.
like(read_file("$domdir/src/style.rs"), qr/pub enum WordBreak/,
	'word-break and overflow-wrap are modelled');
like(read_file("$domdir/src/layout.rs"), qr/fn emit_broken_word/,
	'and layout hard-breaks overlong words');
like($doc, qr/A3 word-break and overflow-wrap landed 2026-12-24/,
	'and the design note records word breaking');
like(read_file("$root/docs/engine-a-compatibility.md"),
	qr/A3 word-break and overflow-wrap landed 2026-12-24/,
	'and the acceptance plan records word breaking');
# A3 visibility hidden slice.
like(read_file("$domdir/src/style.rs"), qr/pub enum Visibility/,
	'visibility is modelled in computed style');
like(read_file("$domdir/src/layout.rs"),
	qr/visibility_hidden_keeps_layout_space_but_paints_nothing/,
	'and hidden boxes keep layout space without painting');
like($doc, qr/A3 visibility hidden landed 2026-12-24/,
	'and the design note records visibility hidden');
like(read_file("$root/docs/engine-a-compatibility.md"),
	qr/A3 visibility hidden landed 2026-12-24/,
	'and the acceptance plan records visibility hidden');

# Guide companion on jawn-web: canvas element, Path2D and host pointer events.
like(read_file("$domdir/src/canvas.rs"), qr/globalThis\.Path2D = Path2D/,
	'jawn-web exposes Path2D for canvas rigs');
like(read_file("$domdir/src/canvas.rs"), qr/__jawn_canvas_resize/,
	'and resizes a DOM canvas backing in place');
like(read_file("$host/src/dom_bindings.rs"), qr/data-jawn-canvas/,
	'document.createElement(canvas) wires getContext to the canvas hub');
like(read_file("$domdir/src/layout.rs"), qr/render_scene_with_canvases/,
	'layout paints canvas elements into the page scene');
like(read_file("$domdir/src/layout.rs"), qr/render_scene_with_canvas_slots/,
	'layout reports canvas placements for retained canvas-only frames');
like(join('', map { read_file("$host/src/$_") } qw(lib.rs page.rs exports.rs)), qr/pub fn paint_frame/,
	'the scene cache repaints canvas-only frames by damage without relayout');
like(join('', map { read_file("$host/src/$_") } qw(lib.rs page.rs exports.rs)), qr/fn refresh_styles_inner/,
	'the stylesheet parse is reused when its source did not change');
like(join('', map { read_file("$host/src/$_") } qw(lib.rs page.rs exports.rs)), qr/fn pump_error_text/,
	'pump errors carry the JS call frames of the failed callback');
like(read_file("$root/engine/crates/jawnjs/src/runtime.rs"), qr/fn error_stack/,
	'jawnjs writes the calling function names into an error stack');
like(join('', map { read_file("$host/src/$_") } qw(lib.rs page.rs exports.rs)), qr/fn handle_input_to_js/,
	'the host forwards pointer input to JS page listeners');
like(join('', map { read_file("$host/src/$_") } qw(lib.rs page.rs exports.rs)), qr/install_canvas_host_functions\(runtime\)/,
	'the full page run installs the canvas host functions');
like(read_file("$root/docs/guide-characters.md"), qr/Jawn-web and the compositor/,
	'and the guide doc records the jawn-web and compositor companion path');
# Raster Guide companion Image/decode (job 00000262).
like(read_file("$domdir/src/image_decode.rs"), qr/pub struct ImageHub/,
	'jawn-web stores decoded image bitmaps behind Image');
like(read_file("$domdir/src/image_decode.rs"), qr/pub const IMAGE_SHIM_JS/,
	'and installs an Image constructor shim');
like(read_file("$domdir/src/canvas.rs"), qr/__jawn_canvas_draw_image/,
	'ctx.drawImage(Image) reaches the canvas hub');
like(read_file("$domdir/src/canvas.rs"), qr/pub fn draw_image_data/,
	'and Canvas2D blits decoded image data');
like(join('', map { read_file("$host/src/$_") } qw(lib.rs page.rs exports.rs)), qr/pub const DATE_COMPAT_JS/,
	'jawn-web shims local-time Date methods for jawnjs');
like(join('', map { read_file("$host/src/$_") } qw(lib.rs page.rs exports.rs)), qr/pub fn pump_async_at\(\s*&mut self/,
	'and the host pump keeps the DOM binding linked while timers run');
like(read_file("$crate/tests/raster_image.rs"), qr/persona_canvas_paints_a_raster_rig_in_jawn_web/,
	'a raster rig paints through persona_canvas under jawn-web');
like(read_file("$host/src/dom_bindings.rs"), qr/get ownerDocument\(\)/,
	'jawn-web nodes expose ownerDocument for the persona canvas attach');
like(read_file("$host/src/dom_bindings.rs"), qr/getAttributeNS: function/,
	'and getAttributeNS for SVG image/use hrefs');
like(read_file("$domdir/src/image_decode.rs"), qr/13, 13,/,
	'deflate distance codes 28 and 29 carry 13 extra bits');
like(read_file("$crate/tests/guide_assets_png.rs"), qr/painted_guide_assets_decode/,
	'the real painted Guide PNG assets decode in CI');

like(read_file("$jtext/src/font.rs"), qr/pub struct FontStack/,
	'the real font stack is an ordered fallback chain');
like(read_file("$jtext/src/font.rs"), qr/pub fn rasterize_glyph/,
	'glyf outlines rasterize with antialiasing');
like(read_file("$jtext/src/font.rs"), qr/fn format4_lookup/,
	'cmap format 4 lookups are parsed');
like(read_file("$jtext/src/font.rs"), qr/fn parse_kern/,
	'the kern format-0 table shapes pair kerning');
like(read_file("$jtext/src/text.rs"), qr/pub struct FontTextEngine/,
	'the text seam has a real font engine');
like(read_file("$jtext/src/text.rs"), qr/pub fn text_node/,
	'layout paints real font images');
like(read_file("$crate/tests/a3_font_stack.rs"),
	qr/fn layout_page_widths_match_the_qt_reference/,
	'the integration test compares layout widths against the Qt reference');
like(read_file("$crate/tests/a3_font_stack.rs"),
	qr/fn layout_paints_antialiased_glyphs_from_the_font_file/,
	'and checks antialiased painting');
like($doc, qr/A3 real font stack landed 2026-12-25 \(job 00000334\)/,
	'the design note records the real font stack');
like(read_file("$root/docs/engine-a-compatibility.md"),
	qr/A3 real font stack landed 2026-12-25 \(job 00000334\)/,
	'the compatibility matrix records the real font stack');

# Real Manager page load: CSS recovery, viewport, canvas background and fixed
# stretch (job 00000447).
like(read_file("$domdir/src/css.rs"), qr/bad-string token/,
	'CSS string scanning recovers at a newline like a browser bad-string');
like(read_file("$domdir/src/css.rs"),
	qr/fn unterminated_string_recovers_at_newline_and_keeps_later_rules/,
	'with a regression test for an unterminated quote');
like(read_file("$root/public/css/universal.css"), qr/pointer-events: none;/,
	'the .disabled rule has valid values, not stray quotes');
like(read_file("$crate/src/bin/jawn_web.rs"),
	qr/page\.set_viewport\(width as i32, height as i32\)/,
	'the host sets the viewport before page scripts run');
like(read_file("$host/src/content_process.rs"),
	qr/page\.set_viewport\(width as i32, height as i32\)/,
	'and the content process does too');
like(read_file("$domdir/src/layout.rs"),
	qr/fn canvas_background\(document: &Document, sheet: &StyleSheet\)/,
	'the canvas background propagates from html/body');
like(read_file("$domdir/src/layout.rs"),
	qr/positioned_style\.width = Some\(Length::Px\(stretched\)\)/,
	'fixed/absolute left+right stretches the box');
like(read_file("$crate/src/bin/jawn_web.rs"), qr/--settle-ms/,
	'render can settle timers and async work before the snapshot');
like(read_file("$root/engine/crates/jawnjs/src/runtime.rs"),
	qr/fn object_constructor_passes_objects_through/,
	'jawnjs Object(x) is identity for objects so jQuery $(collection) works');

# Manager desk canvas and xhr pump error (job 00000458).
like(read_file("$domdir/src/layout_api.rs"),
	qr/dom\.parent\(node\) == Some\(DOCUMENT\)/,
	'documentElement.clientHeight is the viewport like a browser');
like(read_file("$root/engine/crates/jawnjs/src/runtime.rs"),
	qr/self-binding/,
	'named function expressions bind their own name in the IIFE path');
like(read_file("$root/engine/crates/jawnjs/src/runtime.rs"),
	qr/\{name\} is not a function/,
	'a bare identifier call names the callee when it is not a function');
like(read_file("$crate/tests/a49_real_manager_js.rs"),
	qr/fn jquery_callbacks_named_recursive_helper_works/,
	'jQuery Callbacks.add recursion is covered under jawnjs');
like(read_file("$crate/tests/a4_layout_api.rs"),
	qr/fn document_element_client_height_is_the_viewport/,
	'and documentElement.clientHeight is pinned');
like(read_file("$domdir/src/layout.rs"),
	qr/fn a_canvas_without_a_picture_shows_what_is_behind_it/,
	'a canvas with no picture is transparent');

# Full-bleed desk and printer canvases (job 00000468).
like(read_file("$domdir/src/layout.rs"), qr/fn inline_run_has_content/,
	'whitespace-only inline runs make no line box between blocks');
like(read_file("$domdir/src/layout.rs"),
	qr/fn whitespace_between_blocks_makes_no_line_box/,
	'with a regression test for the Manager template newlines');
like(read_file("$domdir/src/layout.rs"),
	qr/fn absolute_without_positioned_ancestor_uses_the_viewport/,
	'an absolute box with no positioned ancestor anchors at the viewport');
like(read_file("$host/src/dom_bindings.rs"), qr/get offsetWidth\(\)/,
	'the DOM shim exposes offsetWidth/offsetHeight for jQuery dimension helpers');

# jawnjs shares function ASTs and reports heap stats (job 00000473).
like(read_file("$root/engine/crates/jawnjs/src/ast.rs"), qr/params: Arc<Vec<Param>>/,
	'function AST nodes share their params and body behind Arc');
like(read_file("$root/engine/crates/jawnjs/src/runtime.rs"),
	qr/fn function_instances_share_the_ast_body/,
	'with a regression test that two instances share the AST body');
like(read_file("$core/src/runtime.rs"), qr/fn heap_stats\(&self\)/,
	'the runtime seam reports heap stats');
like(read_file("$crate/src/bin/jawn_web.rs"), qr/JAWN_WEB_STATS/,
	'the host prints heap stats when JAWN_WEB_STATS is set');

# CSS transitions, signed insets and DOM siblings for the Manager dock (web1-dock).
like(read_file("$domdir/src/style.rs"), qr/pub enum TransitionProperty/,
	'style.rs parses transition properties into TransitionProperty');
like(read_file("$domdir/src/style.rs"), qr/pub fn parse_offset_length/,
	'a negative inset offset is kept instead of clamped to zero');
like(read_file("$domdir/src/layout.rs"), qr/fn resolve_offset_length/,
	'layout resolves a negative inset offset for the dock tuck');
like(read_file("$domdir/src/anim.rs"), qr/struct ActiveTransition/,
	'anim.rs samples running CSS transitions');
like(read_file("$domdir/src/anim.rs"),
	qr/fn css_transition_animates_changed_bottom_transform_and_opacity/,
	'with a unit test for bottom/transform/opacity transitions');
like(read_file("$host/src/dom_bindings.rs"), qr/get nextSibling\(\)/,
	'the DOM shim exposes nextSibling/previousSibling for real jQuery .children()');
like(read_file("$host/src/dom_bindings.rs"),
	qr/fn jawnjs_sibling_getters_follow_the_dom/,
	'with a regression test for the sibling getters');
like(read_file("$host/src/scripts.rs"), qr/__jawn_set_ready_state\('interactive'\)/,
	'document.readyState advances to interactive then complete');
like(read_file("$crate/tests/window_animations.rs"),
	qr/fn real_dock_bottom_transition_renders_midway/,
	'the real Manager dock renders halfway through its bottom transition');

 done_testing();
