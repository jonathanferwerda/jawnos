# tests-for: engine/crates/jawn-web/src/bin/jawn_web.rs docs/engine-a-compatibility.md docs/compositor-backed-engine.md
# covers:    job 00000921 — the long-lived jawn-web desktop view idle re-measure:
#            the worker host waits on the wake pipe (no 1 ms UI poll spin) and
#            the dated live-vs-fresh numbers and screensaver rAF cost are recorded.

use strict;
use warnings;

use Cwd qw(abs_path);
use FindBin;
use Test::More;
use File::Slurp qw(read_file);

my $root = abs_path("$FindBin::Bin/..");
my $bin = read_file("$root/engine/crates/jawn-web/src/bin/jawn_web.rs");
my $compat = read_file("$root/docs/engine-a-compatibility.md");
my $engine = read_file("$root/docs/compositor-backed-engine.md");

like($bin, qr/On Wayland the worker wakes the host through the wake pipe/,
    'the worker host waits on the wake pipe instead of the rAF deadline');
like($bin, qr/if !window\.supports_child_exit_fd\(\)\s*\n\s*&& \(worker\.next_wakeup_ms\(\)\.is_some\(\) \|\| worker\.audio_running\(\)\)/s,
    'only backends without an extra-fd wait poll while the worker is active');
like($bin, qr/window\.poll_host\(timeout, worker\.wake_fd\(\)\)\?;/,
    'the host passes the worker wake fd to the window poll');

like($compat, qr/long-lived desktop view idle cost re-measured/,
    'the compatibility doc records the 921 re-measure');
like($compat, qr/99\.56 % of one core, PSS 1006\.1 MB/,
    'with the live 27 h host numbers');
like($compat, qr/111\.84 % CPU, PSS 208\.3 MB, 37\.1 wakeups\/s/,
    'and the fresh numbers after the wake fix');
like($compat, qr/129–181 ms per frame/,
    'and the screensaver rAF per-frame cost');
like($engine, qr/long-lived desktop view idle re-measure landed/,
    'the engine design doc records the 921 re-measure');
like($engine, qr/918\.4 before the UI wake-pipe fix/,
    'including the wakeup-spin before/after');

done_testing();
