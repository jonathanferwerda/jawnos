# tests-for: engine/crates/jawn-web-core/src/runtime.rs engine/crates/jawn-web-host/src/jawnjs_backend.rs engine/crates/jawn-web-net/src/console_log.rs engine/crates/jawn-web-net/src/storage.rs engine/crates/jawn-web-net/src/websocket.rs engine/crates/jawnjs/src/runtime.rs engine/crates/jawn-web/tests/a4_slices_seven.rs docs/compositor-backed-engine.md docs/engine-a-compatibility.md
# covers:    five A4 slices: seam global/property/receiver access, jawnjs heap
#            and wall-clock budgets, jawnjs Array/String/Number/Math built-ins,
#            the storage/cookie/WebSocket host boundary, and console privacy
#            filtering of URL and query-string credentials. The crate tests
#            cover behavior; this pins the modules, entry points and docs.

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
my $host = "$root/engine/crates/jawn-web-host";
my $jawnjs = "$root/engine/crates/jawnjs";
my $design = read_file("$root/docs/compositor-backed-engine.md");
my $acceptance = read_file("$root/docs/engine-a-compatibility.md");
my $integration = read_file("$crate/tests/a4_slices_seven.rs");

# Slice 1: A4.0 seam global/property/receiver access.
my $runtime = read_file("$core/src/runtime.rs");
my $js_runtime = read_file("$jawnjs/src/runtime.rs");
my $backend = read_file("$host/src/jawnjs_backend.rs");
like($runtime, qr/fn define_global\b/, 'the seam can define a global');
like($runtime, qr/fn get_property\b/, 'read a property');
like($runtime, qr/fn set_property\b/, 'set a property');
like($runtime, qr/fn call_method\b/, 'and call a method with its receiver');
like($runtime, qr/seam_extension_defaults_degrade_cleanly/, 'defaults degrade cleanly');
like($js_runtime, qr/pub fn define_global\b/, 'jawnjs implements define_global');
like($js_runtime, qr/pub fn call_method\b/, 'and call_method');
like($js_runtime, qr/seam_global_property_and_receiver_calls_work/, 'with a unit test');
like($backend, qr/fn call_method\b/, 'the adapter forwards call_method');
like($integration, qr/fn jawnjs_seam_global_property_and_receiver_calls/,
	'and the feature test crosses the seam');
like($design, qr/A4\.0 seam global, property and receiver calls landed 2026-12-24/,
	'the design note records the seam extension');
like($acceptance, qr/A4\.0 seam global\/property\/receiver calls landed 2026-12-24/,
	'and the acceptance plan records it');

# Slice 2: A4.6 jawnjs heap and wall-clock budgets.
like($js_runtime, qr/pub fn set_max_heap_objects\b/, 'jawnjs has a heap budget');
like($js_runtime, qr/pub fn heap_objects\b/, 'and reports live heap objects');
like($js_runtime, qr/pub fn set_max_time_ms\b/, 'and a wall-clock budget');
like($js_runtime, qr/heap budget exceeded/, 'heap overrun stops the script');
like($js_runtime, qr/time budget exceeded/, 'time overrun stops the script');
like($js_runtime, qr/heap_and_time_budgets_stop_runaway_scripts/, 'with a unit test');
like($backend, qr/set_max_time_ms\(budget\.max_time_ms/, 'the watchdog forwards the time budget');
like($integration, qr/fn jawnjs_builtins_and_budgets_through_the_seam/,
	'and the feature test pins the time budget');
like($design, qr/A4\.6 jawnjs heap and wall-clock budgets landed 2026-12-24/,
	'the design note records the budgets');
like($acceptance, qr/A4\.6 jawnjs heap\/time budgets landed 2026-12-24/,
	'and the acceptance plan records it');

# Slice 3: A4.6 jawnjs built-in breadth.
like($js_runtime, qr/"reduce" =>/, 'Array.prototype.reduce exists');
like($js_runtime, qr/"concat" =>/, 'concat exists');
like($js_runtime, qr/"every" \| "some" \| "find" \| "findIndex"/, 'search methods exist');
like($js_runtime, qr/"includes" =>/, 'Array/String includes exists');
like($js_runtime, qr/"startsWith" =>/, 'String startsWith exists');
like($js_runtime, qr/"trimStart" =>/, 'trimStart exists');
like($js_runtime, qr/"padStart" \| "padEnd" =>/, 'padding exists');
like($js_runtime, qr/fn math_sqrt\b/, 'Math.sqrt exists');
like($js_runtime, qr/fn parse_int\b/, 'parseInt exists');
like($js_runtime, qr/array_string_number_and_math_builtins_breadth/, 'with a unit test');
like($design, qr/A4\.6 jawnjs built-in breadth landed 2026-12-24/,
	'the design note records built-in breadth');
like($acceptance, qr/A4\.6 jawnjs built-in breadth landed 2026-12-24/,
	'and the acceptance plan records it');

# Slice 4: A4.5 storage/cookie/WebSocket host boundary.
my $storage = read_file("$netdir/src/storage.rs");
my $websocket = read_file("$netdir/src/websocket.rs");
like($storage, qr/use (?:jawn_web_core|crate)::hardening::\{with_host_boundary, BoundaryError\}/,
	'storage uses the shared host boundary');
like($storage, qr/with_host_boundary\(args, 1, 1,/, 'storage host calls are arity-checked');
like($storage, qr/storage_and_cookie_host_functions_validate_boundary_arguments/,
	'with a unit test');
like($websocket, qr/use (?:jawn_web_core|crate)::hardening::\{with_host_boundary, BoundaryError\}/,
	'websocket uses the shared host boundary');
like($websocket, qr/with_host_boundary\(args, 1, 1,/, 'websocket host calls are arity-checked');
like($websocket, qr/websocket_host_functions_validate_boundary_arguments/, 'with a unit test');
like($integration, qr/fn storage_cookie_and_websocket_host_functions_enforce_the_boundary/,
	'and the integration test pins the boundary');
like($design, qr/A4\.5 storage, cookie and WebSocket host boundary landed 2026-12-24/,
	'the design note records the host boundary');
like($acceptance, qr/A4\.5 storage\/cookie\/WebSocket host boundary landed 2026-12-24/,
	'and the acceptance plan records it');

# Slice 5: A4.4 console privacy filter URL/query breadth.
my $console = read_file("$netdir/src/console_log.rs");
like($console, qr/fn redact_url_credentials\b/, 'URL userinfo is redacted');
like($console, qr/fn redact_query_secrets\b/, 'query secrets are redacted');
like($console, qr/privacy_filter_redacts_url_credentials_and_query_secret_tokens/,
	'with a unit test');
like($integration, qr/fn console_privacy_filter_redacts_url_and_query_credentials/,
	'and the integration test pins it');
like($design, qr/A4\.4 console privacy filter URL\/query breadth landed 2026-12-24/,
	'the design note records the privacy filter breadth');
like($acceptance, qr/A4\.4 console privacy URL\/query breadth landed 2026-12-24/,
	'and the acceptance plan records it');

done_testing();
