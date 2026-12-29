# tests-for: engine/crates/jawn-web-core/src/runtime.rs engine/crates/jawn-web-host/src/jawnjs_backend.rs engine/crates/jawn-web-net/src/websocket.rs engine/crates/jawn-web-shims/src/timers.rs engine/crates/jawnjs/src/lib.rs engine/crates/jawnjs/src/runtime.rs engine/crates/jawn-web/tests/a4_slices_six.rs docs/compositor-backed-engine.md docs/engine-a-compatibility.md
# covers:    five A4 slices: JsError name/message/stack, automatic unhandled
#            rejection tracking, WebSocket frame/message caps, the timer/clock
#            host boundary and jawnjs Promise constructor/chaining/combinators.
#            The crate tests cover behavior; this pins the modules, entry
#            points, integration tests and docs.

use strict;
use warnings;

use Cwd qw(abs_path);
use FindBin;
use Test::More;
use File::Slurp qw(read_file);

my $root = abs_path("$FindBin::Bin/..");
my $crate = "$root/engine/crates/jawn-web";
my $netdir = "$root/engine/crates/jawn-web-net";
my $core = "$root/engine/crates/jawn-web-core";
my $shims = "$root/engine/crates/jawn-web-shims";
my $host = "$root/engine/crates/jawn-web-host";
my $jawnjs = "$root/engine/crates/jawnjs";
my $design = read_file("$root/docs/compositor-backed-engine.md");
my $acceptance = read_file("$root/docs/engine-a-compatibility.md");
my $integration = read_file("$crate/tests/a4_slices_six.rs");

# Slice 1: A4.0 JsError name/message/stack.
my $runtime = read_file("$core/src/runtime.rs");
my $js_lib = read_file("$jawnjs/src/lib.rs");
my $js_runtime = read_file("$jawnjs/src/runtime.rs");
my $backend = read_file("$host/src/jawnjs_backend.rs");
like($runtime, qr/pub name: String/, 'JsError carries a name');
like($runtime, qr/pub stack: Option<String>/, 'and an optional stack');
like($runtime, qr/pub fn type_error\b/, 'typed constructors exist');
like($runtime, qr/pub fn with_stack\b/, 'and stack attachment');
like($js_lib, qr/pub struct JsError\b/, 'jawnjs mirrors JsError');
like($js_runtime, qr/fn thrown_error\b/, 'jawnjs extracts name/message/stack from thrown objects');
like($js_runtime, qr/thrown_errors_carry_name_message_and_stack/, 'and a unit test proves it');
like($backend, qr/JsError::with_name\(error\.name/, 'the adapter preserves the error name');
like($integration, qr/fn js_error_carries_name_message_and_stack/, 'and the integration test pins it');
like($design, qr/A4\.0 `JsError` name\/stack landed 2026-12-24/,
	'the design note records the error slice');
like($acceptance, qr/A4\.0 `JsError` name\/stack landed 2026-12-24/,
	'and the acceptance plan records it');

# Slice 2: A4.2 automatic unhandled-rejection tracking.
like($js_runtime, qr/pub promise_handled: bool/, 'promises track whether a reaction is attached');
like($js_runtime, qr/pub fn take_unhandled_rejections\b/, 'unhandled rejections are exposed');
like($js_runtime, qr/fn collect_unhandled_rejections\b/, 'and collected after a drain');
like($js_runtime, qr/unhandled_rejections_are_tracked_once_and_handled_ones_are_not/,
	'with a unit test for once-per-rejection reporting');
like($backend, qr/take_unhandled_rejections\(\)/, 'the adapter takes them after draining jobs');
like($backend, qr/__jawn_report_rejection/, 'and reports through the page shim');
like($integration, qr/fn jawnjs_reports_unhandled_rejections_and_maps_errors/,
	'and the feature test pins the RejectionLog path');
like($design, qr/A4\.2 automatic unhandled-rejection tracking landed 2026-12-24/,
	'the design note records rejection tracking');
like($acceptance, qr/A4\.2 automatic unhandled-rejection tracking landed 2026-12-24/,
	'and the acceptance plan records it');

# Slice 3: A4.4 WebSocket frame/message caps.
my $websocket = read_file("$netdir/src/websocket.rs");
like($websocket, qr/pub const MAX_FRAME_PAYLOAD_BYTES\b/, 'frames have a byte cap');
like($websocket, qr/pub const MAX_MESSAGE_BYTES\b/, 'messages have a byte cap');
like($websocket, qr/fn over_limit\b/, 'the assembler enforces its limit');
like($websocket, qr/pub fn with_limit\b/, 'and has a configurable limit');
like($websocket, qr/decode_frame_refuses_payloads_over_the_frame_cap/,
	'with a frame-cap unit test');
like($websocket, qr/message_assembler_refuses_messages_over_its_limit/,
	'and a message-cap unit test');
like($integration, qr/fn websocket_caps_refuse_oversized_frames_and_messages/,
	'and the integration test pins both');
like($design, qr/A4\.4 WebSocket frame and message caps landed 2026-12-24/,
	'the design note records the WebSocket caps');
like($acceptance, qr/A4\.4 WebSocket frame\/message caps landed 2026-12-24/,
	'and the acceptance plan records it');

# Slice 4: A4.5 timer/clock host boundary.
my $timers = read_file("$shims/src/timers.rs");
like($timers, qr/use crate::hardening::with_host_boundary/, 'timers use the shared host boundary');
like($timers, qr/with_host_boundary\(args, 3, 3/, 'timer_set is arity-checked');
like($timers, qr/with_host_boundary\(args, 0, 0/, 'clock/performance functions take no arguments');
like($timers, qr/timer_host_functions_validate_arguments_and_reentrancy_at_the_boundary/,
	'with a unit test for validation and re-entrancy');
like($integration, qr/fn timer_host_functions_enforce_the_boundary/,
	'and the integration test pins the boundary');
like($design, qr/A4\.5 timer and clock host boundary landed 2026-12-24/,
	'the design note records the timer boundary');
like($acceptance, qr/A4\.5 timer\/clock host boundary landed 2026-12-24/,
	'and the acceptance plan records it');

# Slice 5: A4.6 jawnjs Promise constructor/chaining/combinators.
like($js_runtime, qr/fn promise_constructor\b/, 'Promise is a constructor');
like($js_runtime, qr/fn attach_then\b/, 'then/catch/finally chain through derived promises');
like($js_runtime, qr/fn promise_all\b/, 'Promise.all exists');
like($js_runtime, qr/fn promise_race\b/, 'Promise.race exists');
like($js_runtime, qr/fn promise_all_settled\b/, 'Promise.allSettled exists');
like($js_runtime, qr/promise_constructor_chains_and_combinators/,
	'with a unit test for constructor, chaining and combinators');
like($integration, qr/fn jawnjs_promise_constructor_and_combinators_cross_the_seam/,
	'and a feature test through the seam');
like($design, qr/A4\.6 jawnjs Promise constructor, chaining and combinators landed/,
	'the design note records the Promise slice');
like($acceptance, qr/A4\.6 jawnjs Promise constructor\/chaining\/combinators landed 2026-12-24/,
	'and the acceptance plan records it');

done_testing();
