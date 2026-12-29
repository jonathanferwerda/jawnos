# tests-for: engine/crates/jawn-web-host/src/modules.rs engine/crates/jawn-web-text/src/html.rs engine/crates/jawn-web-dom/src/events.rs engine/crates/jawn-web-host/src/dom_bindings.rs engine/crates/jawn-web-net/src/storage.rs engine/crates/jawn-web/tests/a4_next_five_slices.rs docs/compositor-backed-engine.md docs/engine-a-compatibility.md engine/crates/jawn-web-text/src/lib.rs
# covers:    five A4 slices: module namespace re-export (`export * as`),
#            `<noscript>` raw text, the engine pointer/touch/wheel/IME event
#            bridge, LRU storage eviction under the house policy and the DOM
#            host re-entrancy guard. The crate tests cover behavior; this pins
#            the modules, entry points, integration tests and docs.

use strict;
use warnings;

use Cwd qw(abs_path);
use FindBin;
use Test::More;
use File::Slurp qw(read_file);

my $root = abs_path("$FindBin::Bin/..");
my $crate = "$root/engine/crates/jawn-web";
my $host = "$root/engine/crates/jawn-web-host";
my $domdir = "$root/engine/crates/jawn-web-dom";
my $netdir = "$root/engine/crates/jawn-web-net";
my $jtext = "$root/engine/crates/jawn-web-text";
my $design = read_file("$root/docs/compositor-backed-engine.md");
my $acceptance = read_file("$root/docs/engine-a-compatibility.md");
my $integration = read_file("$crate/tests/a4_next_five_slices.rs");

# Slice 1: A4.1 module namespace re-export.
my $modules = read_file("$host/src/modules.rs");
like($modules, qr/strip_prefix\("as"\)/, 'export * as ns from is recognized');
like($modules, qr/__jawn_module\(\{\}\)/, 'namespace re-export binds the module namespace');
like($modules, qr/namespace_re_export_keeps_the_namespace_object_live/,
	'and a unit test proves the namespace getter is live');
like($integration, qr/fn namespace_re_export_parses_and_collects_its_dependency/,
	'and the integration test collects the dependency');
like($design, qr/A4\.1 module namespace re-export landed 2026-12-24/,
	'the design note records the namespace re-export');
like($acceptance, qr/A4\.1 module namespace re-export landed 2026-12-24/,
	'and the acceptance plan records it');

# Slice 2: A4.1 <noscript> raw text.
my $html = read_file("$jtext/src/html.rs");
like($html, qr/"noframes" \| "noscript"/, 'noscript is a raw-text element');
like($html, qr/noscript_is_raw_text_when_scripting_is_enabled/,
	'and markup inside noscript stays text');
like($integration, qr/fn noscript_markup_is_inert_raw_text/,
	'and its scripts are not collected');
like($design, qr/A4\.1 `<noscript>` raw text landed 2026-12-24/,
	'the design note records noscript raw text');
like($acceptance, qr/A4\.1 `<noscript>` raw text landed 2026-12-24/,
	'and the acceptance plan records it');

# Slice 3: A4.3 pointer/touch/wheel/IME event bridge.
my $events = read_file("$domdir/src/events.rs");
my $bindings = read_file("$host/src/dom_bindings.rs");
like($events, qr/pub fn pointer_event\b/, 'pointer events are modelled');
like($events, qr/pub fn pointer_down\b/, 'pointer down/move/up/cancel exist');
like($events, qr/pub fn touch_start\b/, 'touch events exist');
like($events, qr/pub fn wheel\b/, 'wheel events exist');
like($bindings, qr/pub fn pointer_down_to_js\b/, 'Page bridges pointer events to JS');
like($bindings, qr/pub fn touch_start_to_js\b/, 'Page bridges touch events to JS');
like($bindings, qr/pub fn wheel_to_js\b/, 'Page bridges wheel events to JS');
like($bindings, qr/pub fn composition_start_to_js\b/, 'Page bridges IME composition to JS');
like($bindings, qr/pub fn insert_text_to_js\b/, 'and input editing to JS');
like($integration, qr/fn engine_pointer_touch_wheel_and_ime_events_reach_js_listeners/,
	'and the integration test checks the forwarded fields');
like($design, qr/A4\.3 pointer, touch, wheel and IME event bridge landed 2026-12-24/,
	'the design note records the event bridge');
like($acceptance, qr/A4\.3 pointer, touch, wheel and IME event bridge landed 2026-12-24/,
	'and the acceptance plan records it');

# Slice 4: A4.4 storage eviction.
my $storage = read_file("$netdir/src/storage.rs");
like($storage, qr/pub evict_on_quota: bool/, 'StoragePolicy carries eviction');
like($storage, qr/pub fn with_eviction\b/, 'and exposes a builder');
like($storage, qr/recency: BTreeMap/, 'last-use recency is tracked');
like($storage, qr/storage_evicts_the_least_recently_used_entry_under_the_house_policy/,
	'and a unit test proves LRU eviction');
like($integration, qr/fn house_storage_evicts_least_recently_used_and_can_refuse/,
	'and the integration test covers eviction and refusal');
like($design, qr/A4\.4 storage eviction landed 2026-12-24/,
	'the design note records storage eviction');
like($acceptance, qr/A4\.4 storage eviction landed 2026-12-24/,
	'and the acceptance plan records it');

# Slice 5: A4.5 DOM host re-entrancy guard.
like($bindings, qr/crate::hardening::with_host_boundary\(args, 0, usize::MAX/,
	'every dom_host! callback enters the shared boundary');
like($bindings, qr/crate::hardening::with_host_boundary\(args, 0, 0/,
	'and direct DOM host functions use it too');
like($bindings, qr/dom_host_functions_refuse_reentrant_calls_past_the_depth_cap/,
	'and a unit test proves the depth cap refuses re-entry');
like($integration, qr/fn host_boundary_refuses_deep_reentrancy_and_recovers/,
	'and the integration test proves recovery after drop');
like($design, qr/A4\.5 DOM host re-entrancy guard landed 2026-12-24/,
	'the design note records the re-entrancy guard');
like($acceptance, qr/A4\.5 DOM host re-entrancy guard landed 2026-12-24/,
	'and the acceptance plan records it');

done_testing();
