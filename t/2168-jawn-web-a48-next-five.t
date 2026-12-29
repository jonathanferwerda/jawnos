# tests-for: engine/crates/jawn-web-host/src/jquery.rs engine/crates/jawn-web/tests/a48_native_jquery.rs docs/compositor-backed-engine.md docs/engine-a-compatibility.md t/2168-jawn-web-a48-next-five.t
# covers:    A4.8 follow-up five slices: native jQuery plugin hooks/support,
#            pushStack/prevObject/collection promise, holdReady/readyException,
#            the A4.8 exit checks (idle timers, route bridge, offline network)
#            and the per-machine external jQuery measurements.

use strict;
use warnings;

use Cwd qw(abs_path);
use FindBin;
use Test::More;
use File::Slurp qw(read_file);

my $root = abs_path("$FindBin::Bin/..");
my $host = "$root/engine/crates/jawn-web-host";
my $jquery = "$root/engine/crates/jawn-web-host/src/jquery.rs";
my $rust_test = "$root/engine/crates/jawn-web/tests/a48_native_jquery.rs";
my $roadmap = "$root/docs/compositor-backed-engine.md";
my $compat = "$root/docs/engine-a-compatibility.md";

for my $path ($jquery, $rust_test, $roadmap, $compat) {
    ok(-f $path, "exists: " . ($path =~ s/^\Q$root\E\///r));
}

my $source = read_file($jquery);
for my $needle (
    'jQuery.support = {', 'jQuery.cssHooks = {}', 'jQuery.cssNumber = {',
    'jQuery.propHooks = {}', 'jQuery.fx = {', 'jQuery.expr = {',
    'JQ.prototype.pushStack = function', 'this.prevObject = this._prev',
    'JQ.prototype.promise = function', 'notifyFxIdle',
    'jQuery.holdReady = function', 'jQuery.readyException = readyException'
) {
    like($source, qr/\Q$needle\E/, "native core provides $needle");
}
like($source, qr/jQuery\.cssHooks\[/, '.css() consults cssHooks');
like($source, qr/jQuery\.propHooks\[/, '.prop() consults propHooks');
like($source, qr/jQuery\.fx && jQuery\.fx\.off/, 'fx.off drives animation timing');

my $test_src = read_file($rust_test);
for my $name (
    'jawnjs_runs_native_jquery_plugin_hooks_and_support',
    'jawnjs_runs_native_jquery_push_stack_and_promise',
    'jawnjs_runs_native_jquery_hold_ready_and_ready_exception',
    'jquery_pages_have_no_idle_timers_or_frames',
    'jquery_keeps_the_route_bridge_and_leaves_the_network_offline'
) {
    like($test_src, qr/\Q$name\E/, "the $name test is present");
}
like($test_src, qr/ScriptedTransport::new/, 'the offline-network exit check uses a scripted transport');

my $roadmap_src = read_file($roadmap);
like($roadmap_src, qr/A4\.8 follow-up slices landed 2026-12-25/, 'the roadmap records the follow-up landing');
like($roadmap_src, qr/Per-machine external jQuery 3\.6\.1 \(2026-12-25/, 'the roadmap records the per-machine external rows');
like($roadmap_src, qr/\| Laptop \| external \|/, 'the measurements carry the laptop external row');
like($roadmap_src, qr/\| phone \| external \|/, 'the measurements carry the phone external row');
my $compat_src = read_file($compat);
like($compat_src, qr/A4\.8 follow-up slices landed 2026-12-25/, 'the compatibility doc records the follow-up landing');

done_testing();
