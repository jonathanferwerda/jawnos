# tests-for: engine/crates/jawn-web/src/bin/jawn_web.rs engine/crates/jawn-web-host/src/backend.rs engine/crates/jawn-web-host/src/lib.rs docs/compositor-backed-engine.md docs/engine-a-compatibility.md
# covers:    the A4.7 host script pump: the jawn-web Wayland/PPM host bin runs
#            page scripts through the selected JsRuntime under the house
#            PagePolicy (untrusted default, explicit first-party opt-in),
#            optionally installs the typed route bridge only for first-party,
#            and pumps timers/XHR/jobs with an idle sleep in the host loop.
#            The live Wayland real-page login and CPU/PSS measurement remain a
#            manual box step; this pins the flags, the policy mapping and the
#            library entry points the bin calls.

use strict;
use warnings;

use Cwd qw(abs_path);
use FindBin;
use Test::More;
use File::Slurp qw(read_file);

my $root = abs_path("$FindBin::Bin/..");
my $host = "$root/engine/crates/jawn-web-host";
my $manifest = "$root/engine/Cargo.toml";
my $bin_rs = "$root/engine/crates/jawn-web/src/bin/jawn_web.rs";
my $backend_rs = "$root/engine/crates/jawn-web-host/src/backend.rs";
my $lib_rs = "$root/engine/crates/jawn-web-host/src/lib.rs";
my $engine_doc = "$root/docs/compositor-backed-engine.md";
my $compat_doc = "$root/docs/engine-a-compatibility.md";

ok(-f $bin_rs, 'the host binary exists');
my $bin = read_file($bin_rs);
for my $needle (
    '--runtime',
    '--url',
    '--first-party',
    '--route-bridge',
    'host_page_policy',
    '.run_page(',
    'pump_async_at',
    'next_wakeup_ms',
    'install_route_bridge_with_policy',
    'LineRouteTransport',
    'page.is_dirty()',
) {
    like($bin, qr/\Q$needle\E/, "the host bin wires $needle");
}
like($bin, qr/let mut first_party = false;/, 'the host defaults to untrusted content');
like($bin, qr/--route-bridge is refused for untrusted/,
    'the route bridge is refused without first-party trust');
like($bin, qr/page scripts: .* executed, .* skipped, .* failures/,
    'the host reports the contained per-script run report');

ok(-f $backend_rs, 'the backend selection module exists');
my $backend = read_file($backend_rs);
like($backend, qr/pub fn host_page_policy/, 'host_page_policy maps the bin trust flag');
like($backend, qr/PagePolicy::first_party/, 'first-party selects the trusted policy');
like($backend, qr/PagePolicy::untrusted/, 'the default selects the untrusted house policy');
like($backend, qr/host_policy_defaults_to_untrusted_and_opts_into_first_party/,
    'the trust mapping is unit tested');

my $lib = join('', map { read_file("$root/engine/crates/jawn-web-host/src/$_") } qw(lib.rs page.rs exports.rs));
like($lib, qr/host_page_policy/, 'lib.rs re-exports host_page_policy');

my $audio_at = index($bin, "jawn-web: audio output:");
my $run_page_at = index($bin, "page.run_page(");
ok($audio_at >= 0, 'the host attaches the audio device sink');
ok($run_page_at >= 0 && $audio_at < $run_page_at,
    'the audio sink is attached before page scripts run (job 00000530)');
like($bin, qr/pump_output\(frames\)/, 'the host loop pumps rendered audio blocks to the sink');

like(read_file($engine_doc), qr/A4\.7 host script pump landed 2026-12-24/,
    'the engine design doc records the host pump slice');
like(read_file($compat_doc), qr/A4\.7 host pump landed 2026-12-24/,
    'the compatibility doc records the host pump slice');

my $cargo = $ENV{CARGO} || '';
if (!length $cargo) {
    my $on_path = grep { -x "$_/cargo" } split /:/, ($ENV{PATH} || '');
    $cargo = $on_path ? 'cargo'
        : (-x "$ENV{HOME}/.cargo/bin/cargo" ? "$ENV{HOME}/.cargo/bin/cargo" : '');
}

SKIP: {
    skip 'no cargo toolchain on this machine', 2 unless length $cargo;
    local $ENV{PATH} = "$ENV{HOME}/.cargo/bin:$ENV{PATH}";
    my $out = `'$cargo' test --offline --manifest-path '$manifest' --features jawnjs -p jawn-web-host --lib backend 2>&1`;
    is($? >> 8, 0, 'cargo test backend (host policy) passes') or diag($out);
    like($out, qr/host_policy_defaults_to_untrusted/, 'the host policy test ran');
}

done_testing();
