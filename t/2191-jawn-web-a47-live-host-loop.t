# tests-for: engine/crates/jawn-web-host/src/lib.rs engine/crates/jawn-web-net/src/xhr.rs engine/crates/jawn-web-net/src/websocket.rs engine/crates/jawn-web/tests/a47_real_page.rs desktop/jawnos_desktop/jawn_web_shell.py desktop/jawnos_desktop/content_views.py desktop/tests/test_jawn_web_shell.py desktop/tests/test_content_views.py scripts/jawn_web_harness.pl docs/compositor-backed-engine.md docs/engine-a-compatibility.md
# covers:    job 00000335 — the A4.7 real Manager page exit's live host loop:
#            pending XHR/WebSocket wakeups in next_wakeup_ms, the typed route
#            bridge on both desktop launch paths, the live-loop real-page
#            integration tests, the real_page_check harness row and the
#            recorded dev-box measurement.

use strict;
use warnings;

use Cwd qw(abs_path);
use FindBin;
use Test::More;
use File::Slurp qw(read_file);

my $root = abs_path("$FindBin::Bin/..");
my $host = "$root/engine/crates/jawn-web-host";
my $lib = join('', map { read_file("$root/engine/crates/jawn-web-host/src/$_") } qw(lib.rs page.rs exports.rs));
my $xhr = read_file("$root/engine/crates/jawn-web-net/src/xhr.rs");
my $ws = read_file("$root/engine/crates/jawn-web-net/src/websocket.rs");
my $real_page = read_file("$root/engine/crates/jawn-web/tests/a47_real_page.rs");
my $shell = read_file("$root/desktop/jawnos_desktop/jawn_web_shell.py");
my $views = read_file("$root/desktop/jawnos_desktop/content_views.py");
my $harness = read_file("$root/scripts/jawn_web_harness.pl");
my $engine_doc = read_file("$root/docs/compositor-backed-engine.md");
my $compat_doc = read_file("$root/docs/engine-a-compatibility.md");

# --- host-loop async wakeups -------------------------------------------
like($lib, qr/pub const ASYNC_POLL_MS: u64 = 50;/, 'a live async poll interval is defined');
like($lib, qr/pub fn has_pending_async\(&self\) -> bool/, 'Page reports pending async work');
like($lib, qr/self\.xhr\.has_pending\(\)/, 'the wakeup consults the XHR hub');
like($lib, qr/self\.websockets\.needs_immediate_pump\(\)/, 'and a socket needing an immediate turn');
like($lib, qr/self\.websockets\.has_open_socket\(\)/, 'and an open socket poll');
like($lib, qr/timer\.map_or\(poll/, 'the timer deadline and async poll are combined');
like($xhr, qr/pub fn has_pending\(&self\) -> bool/, 'the XHR hub exposes pending work');
like($xhr, qr/!state\.queued\.is_empty\(\) \|\| !state\.pending\.is_empty\(\)/,
    'queued and streaming requests count as pending');
like($ws, qr/pub fn needs_immediate_pump\(&self\) -> bool/, 'the WebSocket hub reports immediate work');
like($ws, qr/pub fn has_open_socket\(&self\) -> bool/, 'and open sockets');

# --- desktop launch paths carry the typed route bridge ------------------
like($shell, qr/"--first-party",\n\s*"--route-bridge",/, 'the shell host argv passes --route-bridge');
like($views, qr/"--first-party",\n\s*"--route-bridge",/, 'content views pass --route-bridge');

# --- live-loop real-page integration tests ------------------------------
for my $needle (
    'pending_xhr_and_websocket_wake_the_live_host_loop',
    'real_manager_live_host_loop_boots_with_route_bridge_socket_and_timer',
    'start_async_server',
    'drive_live_loop',
    'TcpTransport',
    'accept_key',
    'has_pending_async',
) {
    like($real_page, qr/\Q$needle\E/, "the real-page test covers $needle");
}

# --- harness row, docs and measurement ----------------------------------
like($harness, qr/real_page_check.*live host loop/s, 'the real_page_check row names the live host loop');
like($harness, qr/real_page_check.*a47_real_page/s, 'and still runs the real-page test');
like($engine_doc, qr/A4\.7 real Manager page exit.*live host loop landed 2026-12-26/s,
    'the engine doc records the five slices');
like($engine_doc, qr/"rss_kb":63204/, 'with the dev-box measurement');
like($compat_doc, qr/A4\.7 real Manager page exit.*live host loop landed 2026-12-26/s,
    'the compatibility doc records the live host loop');

# --- the desktop adapters' own unittests ---------------------------------
is(system('perl', '-c', "$root/scripts/jawn_web_harness.pl") >> 8, 0,
    'the compatibility harness compiles');
for my $pattern ('test_jawn_web_shell.py', 'test_content_views.py') {
    my $out = `cd "$root" && python3 -m unittest discover -s desktop/tests -p '$pattern' 2>&1`;
    is($? >> 8, 0, "the $pattern unittest passes") or diag($out);
    like($out, qr/OK/, "and ran to OK");
}

done_testing();
