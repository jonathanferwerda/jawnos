# tests-for: engine/crates/jawn-web-host/src/scripts.rs engine/crates/jawn-web-core/src/pins.rs engine/crates/jawn-web-shims/src/timers.rs engine/crates/jawn-web-dom/src/dom.rs engine/crates/jawn-web-dom/src/events.rs engine/crates/jawn-web-host/src/dom_bindings.rs engine/crates/jawn-web-text/src/html.rs engine/crates/jawn-web-net/src/policy.rs engine/crates/jawn-web-host/src/lib.rs engine/crates/jawn-web-core/src/lib.rs engine/crates/jawn-web/tests/a4_five_slices.rs engine/crates/jawnjs/src/runtime.rs docs/compositor-backed-engine.md docs/engine-a-compatibility.md
# covers:    five A4 slices: script Subresource Integrity, the animation frame
#            pacer, the engine-to-JS focus/keyboard event bridge, the DOM node
#            cap under PagePolicy, and the jawnjs built-ins/house-shim run.
#            The crate tests cover behavior; this pins the modules, exports,
#            docs and runs the integration tests.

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
my $core = "$root/engine/crates/jawn-web-core";
my $shims = "$root/engine/crates/jawn-web-shims";
my $design = read_file("$root/docs/compositor-backed-engine.md");
my $acceptance = read_file("$root/docs/engine-a-compatibility.md");

# Slice 1: A4.1 Subresource Integrity.
my $scripts = read_file("$host/src/scripts.rs");
like($scripts, qr/pub integrity: Option<String>/, 'script specs carry the integrity attribute');
like($scripts, qr/pub struct IntegrityMetadata\b/, 'integrity metadata is parsed');
like($scripts, qr/pub fn verify_subresource_integrity\b/, 'fetched bytes are verified');
like($scripts, qr/fn sha512_family\b/, 'sha256/sha384/sha512 digests are implemented dependency-free');
like($scripts, qr/verify_subresource_integrity\(integrity, &response\.body\)/,
	'external scripts are checked before evaluation');
like($scripts, qr/"integrity", message/, 'a mismatch is contained under the integrity phase');
like(read_file("$core/src/pins.rs"), qr/pub fn decode_base64\b/, 'base64 decoding is shared');
like(join('', map { read_file("$host/src/$_") } qw(lib.rs page.rs exports.rs)), qr/verify_subresource_integrity/,
	'the integrity API is re-exported');

# Slice 2: A4.2 frame pacer.
my $timers = read_file("$shims/src/timers.rs");
like($timers, qr/pub struct FramePacer\b/, 'the frame pacer exists');
like($timers, qr/pub const DEFAULT_FRAME_INTERVAL_MS\b/, 'with a default frame interval');
like($timers, qr/state\.pacer\.request\(now\)/, 'rAF requests are paced');
like($timers, qr/if !state\.pacer\.is_due\(now\)/, 'frames wait for the interval');
like($timers, qr/state\.pacer\.present\(now\)/, 'a presented frame is recorded');
like($timers, qr/let frame_due = if state\.rafs\.is_empty\(\)/,
	'next_deadline includes the paced frame deadline');
like(read_file("$host/src/page_timers.rs"), qr/pub fn next_frame_ms\b/, 'Page exposes the next frame deadline');
like(join('', map { read_file("$host/src/$_") } qw(lib.rs page.rs exports.rs)), qr/FramePacer/, 'the pacer is re-exported');

# Slice 3: A4.3 engine event bridge.
my $dom = read_file("$domdir/src/dom.rs");
like($dom, qr/pub fn begin_event_trace\b/, 'the DOM records dispatched events');
like($dom, qr/pub fn take_event_trace\b/, 'and returns them in dispatch order');
like(read_file("$domdir/src/events.rs"), qr/if let Some\(trace\) = &mut self\.event_trace/,
	'dispatch_event appends to the trace');
my $bindings = read_file("$host/src/dom_bindings.rs");
like($bindings, qr/pub fn forward_event_to_js\b/, 'events forward to the JS shim');
like($bindings, qr/__jawn_dom_dispatch_js/, 'without re-dispatching to Rust listeners');
like($bindings, qr/pub fn focus_node\b/, 'Page::focus_node bridges blur/focus events');
like($bindings, qr/pub fn key_down_to_js\b/, 'Page::key_down_to_js bridges key/input events');
like($bindings, qr/pub fn click_to_js\b/, 'Page::click_to_js bridges click events');
like(join('', map { read_file("$host/src/$_") } qw(lib.rs page.rs exports.rs)), qr/forward_event_to_js/, 'the forwarder is re-exported');

# Slice 4: A4.4 DOM node cap.
my $html = read_file("$jtext/src/html.rs");
like($html, qr/pub const DEFAULT_MAX_NODES\b/, 'the parser has a default node cap');
like($html, qr/pub fn parse_with_limit\b/, 'and a limited parser');
like($html, qr/pub fn count_nodes\b/, 'node counting is shared');
like($html, qr/pub fn truncate_document\b/, 'and truncation is shared');
like($dom, qr/pub fn set_max_nodes\b/, 'Dom can lower/trim its node cap');
like($dom, qr/pub fn try_create_element\b/, 'creation is fallible under the cap');
like($dom, qr/DOM node limit reached/, 'insertion and cloning refuse over-cap growth');
like(read_file("$netdir/src/policy.rs"), qr/pub max_dom_nodes: usize/,
	'PagePolicy carries the DOM node cap');
like(read_file("$netdir/src/policy.rs"), qr/max_dom_nodes: 20_000/,
	'with a tighter untrusted cap');
like(join('', map { read_file("$host/src/$_") } qw(lib.rs page.rs exports.rs)), qr/self\.dom\.set_max_nodes\(policy\.max_dom_nodes\)/,
	'apply_policy applies the cap');
like($bindings, qr/dom\.try_create_element\(&tag\)/, 'host createElement respects the cap');
like(join('', map { read_file("$host/src/$_") } qw(lib.rs page.rs exports.rs)), qr/parse_with_limit/, 'the limited parser is re-exported');

# Slice 5: A4.6 jawnjs shim built-ins and the all-shim run.
my $jawnjs = read_file("$root/engine/crates/jawnjs/src/runtime.rs");
like($jawnjs, qr/fn object_assign\b/, 'jawnjs implements Object.assign');
like($jawnjs, qr/set_prop\(object_ctor, "assign"/, 'and installs it on Object');
like($jawnjs, qr/fn string_from_char_code\b/, 'jawnjs implements String.fromCharCode');
like($jawnjs, qr/"substring" =>/, 'and String.prototype.substring');
like($jawnjs, qr/"charCodeAt" =>/, 'charCodeAt');
like($jawnjs, qr/"lastIndexOf" =>/, 'lastIndexOf');
like($jawnjs, qr/"sort" =>/, 'and Array.prototype.sort');
my $integration = read_file("$crate/tests/a4_five_slices.rs");
like($integration, qr/fn every_house_shim_executes_on_jawnjs/,
	'all house shims execute on jawnjs');
like($integration, qr/fn engine_focus_and_key_events_reach_js_listeners_once/,
	'the event bridge reaches JS listeners once');
like($integration, qr/fn dom_node_cap_parses_trims_and_follows_page_policy/,
	'the node cap is pinned end to end');

# Docs.
for my $needle (
	'A4.1 Subresource Integrity landed 2026-12-24',
	'A4.2 frame pacer landed 2026-12-24',
	'A4.3 engine event bridge landed 2026-12-24',
	'A4.4 DOM node cap landed 2026-12-24',
	'A4.6 jawnjs shim built-ins landed 2026-12-24',
) {
	like($design, qr/\Q$needle\E/, "the design note records: $needle");
	like($acceptance, qr/\Q$needle\E/, "the acceptance plan records: $needle");
}

# Cargo: the integration tests, with and without the jawnjs feature, and jawnjs.
my $cargo = $ENV{CARGO} || '';
if (!length $cargo) {
	my $on_path = grep { -x "$_/cargo" } split /:/, ($ENV{PATH} || '');
	$cargo = $on_path ? 'cargo'
		: (-x "$ENV{HOME}/.cargo/bin/cargo" ? "$ENV{HOME}/.cargo/bin/cargo" : '');
}

SKIP: {
	skip 'no cargo toolchain on this machine', 6 unless length $cargo;
	local $ENV{PATH} = "$ENV{HOME}/.cargo/bin:$ENV{PATH}";
	my $manifest = "$root/engine/Cargo.toml";
	my $out = `'$cargo' test --offline --manifest-path '$manifest' -p jawn-web --test a4_five_slices 2>&1`;
	is($? >> 8, 0, 'cargo test -p jawn-web a4_five_slices passes') or diag($out);
	like($out, qr/engine_focus_and_key_events_reach_js_listeners_once/,
		'the event bridge integration test ran');
	my $feature_out = `'$cargo' test --offline --manifest-path '$manifest' --features jawnjs -p jawn-web --test a4_five_slices 2>&1`;
	is($? >> 8, 0, 'cargo test --features jawnjs a4_five_slices passes') or diag($feature_out);
	like($feature_out, qr/every_house_shim_executes_on_jawnjs/,
		'the all-shim jawnjs test ran');
	my $jawnjs_out = `'$cargo' test --offline --manifest-path '$manifest' -p jawnjs 2>&1`;
	is($? >> 8, 0, 'cargo test -p jawnjs passes') or diag($jawnjs_out);
	like($jawnjs_out, qr/object_assign_string_and_array_builtins_for_shims/,
		'the jawnjs built-ins test ran');
}

done_testing();
