# tests-for: engine/crates/jawn-web/tests/a4_policy_refusals.rs docs/compositor-backed-engine.md docs/engine-a-compatibility.md
# covers:    A4.4 policy refusal matrix: third-party and script cookies,
#            over-quota and disallowed storage, the untrusted route bridge,
#            the timer cap and delay clamp, the DOM node cap, the network body
#            cap, the privacy-filtered console and the stylesheet caps.

use strict;
use warnings;

use Cwd qw(abs_path);
use FindBin;
use Test::More;
use File::Slurp qw(read_file);

my $root = abs_path("$FindBin::Bin/..");
my $test = read_file("$root/engine/crates/jawn-web/tests/a4_policy_refusals.rs");
my $manifest = "$root/engine/Cargo.toml";
my $engine_doc = read_file("$root/docs/compositor-backed-engine.md");
my $compat_doc = read_file("$root/docs/engine-a-compatibility.md");

for my $case (
    'third_party_and_script_cookies_are_refused_under_house_policy',
    'over_quota_and_disallowed_storage_are_refused',
    'untrusted_route_bridge_is_refused',
    'timer_cap_refuses_and_delay_is_clamped',
    'dom_node_cap_truncates_and_refuses_growth',
    'network_console_and_stylesheet_caps_refuse',
) {
    like($test, qr/fn \Q$case\E/, "the refusal matrix covers $case");
}
like($engine_doc, qr/A4\.4 policy refusal matrix/,
    'the engine design doc records the refusal matrix');
like($compat_doc, qr/A4\.4 policy refusal matrix/,
    'the compatibility doc records the refusal matrix');

my $cargo = $ENV{CARGO} || '';
if (!length $cargo) {
    my $on_path = grep { -x "$_/cargo" } split /:/, ($ENV{PATH} || '');
    $cargo = $on_path ? 'cargo'
        : (-x "$ENV{HOME}/.cargo/bin/cargo" ? "$ENV{HOME}/.cargo/bin/cargo" : '');
}

SKIP: {
    skip 'no cargo toolchain on this machine', 2 unless length $cargo;
    local $ENV{PATH} = "$ENV{HOME}/.cargo/bin:$ENV{PATH}";
    my $out = `'$cargo' test --offline --manifest-path '$manifest' -p jawn-web --test a4_policy_refusals 2>&1`;
    is($? >> 8, 0, 'cargo test a4_policy_refusals passes') or diag($out);
    like($out, qr/timer_cap_refuses_and_delay_is_clamped \.\.\. ok/,
        'the refusal matrix ran');
}

done_testing();
