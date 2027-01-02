#!/usr/bin/perl
# tests-for: desktop/jawnos_desktop/engine.py docs/engine-a-compatibility.md docs/compositor-backed-engine.md
# covers:    A11.5 seam capability/degradation report from the real staged
#            jawn-web host record: jawn_web_capabilities -> jawn_web_feature_report
#            -> declared_capabilities('jawn-web', record) -> degradation_report,
#            plus the verified rollback path (flip_default/rollback_default/
#            legacy_default_engine/legacy_fallback_order) and the docs rows.

use strict;
use warnings;

use Cwd qw(abs_path);
use FindBin;
use Test::More;
use File::Slurp qw(read_file);

my $root = abs_path("$FindBin::Bin/..");
my $engine_py = read_file("$root/desktop/jawnos_desktop/engine.py");
my $compat_doc = read_file("$root/docs/engine-a-compatibility.md");
my $engine_doc = read_file("$root/docs/compositor-backed-engine.md");

# The seam helpers the report is built from.
for my $needle (
    'def jawn_web_capabilities', 'def jawn_web_feature_report',
    'def declared_capabilities', 'def degradation_report',
    'def js_runtime_status', 'def flip_default', 'def rollback_default',
    'def legacy_default_engine', 'def legacy_fallback_order'
) {
    like($engine_py, qr/\Q$needle\E/, "engine.py has $needle");
}

# The docs record the A11.5 report from the real staged host and the rollback.
like($compat_doc,
    qr/A11\.5 seam capability\/degradation report from the real staged host/,
    'the compatibility doc records the A11.5 real-host report');
like($engine_doc,
    qr/A11\.5 seam capability\/degradation report from the real staged host/,
    'the engine design doc records the A11.5 real-host report');
like($compat_doc, qr/hide_screen_source/,
    'the compatibility doc names the display_capture degradation action');
like($compat_doc, qr/refuse_calls_and_screening/,
    'the compatibility doc names the rtc degradation action');
like($compat_doc, qr/rollback_default/,
    'the compatibility doc records the verified rollback helper');

my $python = (-x '/usr/bin/python3') ? '/usr/bin/python3' : 'python3';
SKIP: {
    my $pyver = `'$python' --version 2>&1`;
    skip 'no python3 on this machine', 18 unless
        $? == 0 && $pyver =~ /Python 3/;

    # Feed the recorded staged host record through the same chain the seam
    # uses: parse -> feature rows -> capability floor -> degradation report,
    # then the flip/rollback helpers. No subprocess: this pins the seam rules,
    # the live host itself is probed by the second block below.
    my $script = <<'PY';
import json, os, sys
sys.path.insert(0, os.path.join(sys.argv[1], "desktop"))
import jawnos_desktop.engine as E
raw = {"jsBackends": ["none", "jawnjs"], "auto": "jawnjs",
       "reserved": ["v8"], "capabilities": ["threads"], "console": True}
rec = E.jawn_web_capabilities(json.dumps(raw))
rec["available"] = bool(rec.get("host"))
rec["features"] = E.jawn_web_feature_report(rec)
caps = E.declared_capabilities("jawn-web", rec)
degr = E.degradation_report(caps)
flip = E.flip_default({"engine": "auto"})
roll = E.rollback_default(flip)
none = E.jawn_web_capabilities("")
none["features"] = E.jawn_web_feature_report(none)
none_caps = E.declared_capabilities("jawn-web", none)
print(json.dumps({
    "record": rec,
    "caps": caps,
    "degradation": degr,
    "js": E.js_runtime_status(rec["jsBackends"], "auto"),
    "flip": flip,
    "rollback": roll,
    "legacy_default": E.legacy_default_engine(),
    "fallback_order": E.legacy_fallback_order(),
    "no_host_caps": none_caps,
    "no_host_degraded": sorted(
        row["feature"] for row in E.degradation_report(none_caps)
        if row.get("degraded")),
}))
PY
    my $out = `cd '$root' && '$python' - $root <<'PY' 2>&1
$script
PY`;
    is($? >> 8, 0, 'the seam chain runs against the recorded host record')
        or diag($out);
    my $r = eval { require JSON::PP; JSON::PP->new->decode($out) };
    if (!$r) {
        fail('the seam chain printed JSON') or diag($out);
        done_testing();
        exit 0;
    }
    my %feature = map { $_->{feature} => $_ } @{ $r->{record}{features} || [] };
    ok($r->{record}{host}, 'the record marks the host present');
    ok($feature{host}{available} && $feature{js_runtime}{available}
        && $feature{console}{available} && $feature{threads}{available},
        'host, js_runtime, console and threads report available');
    is($feature{js_runtime}{selected}, 'jawnjs',
        'js_runtime selects the jawnjs backend from auto');
    is($r->{js}{selected}, 'jawnjs',
        'js_runtime_status selects jawnjs for auto');
    ok(!$r->{js}{degraded}, 'auto does not degrade when jawnjs is compiled');
    ok($r->{caps}{bridge} && $r->{caps}{console} && $r->{caps}{downloads}
        && $r->{caps}{profiles} && $r->{caps}{threads} && $r->{caps}{webauthn},
        'the jawn-web floor promises bridge, console, downloads, profiles, threads, webauthn');
    ok(!$r->{caps}{rtc} && !$r->{caps}{getUserMedia}
        && !$r->{caps}{displayCapture} && !$r->{caps}{serviceWorkers}
        && !$r->{caps}{virtualScreen},
        'the jawn-web floor refuses rtc, getUserMedia, displayCapture, serviceWorkers, virtualScreen');
    my %deg = map { $_->{feature} => $_ } @{ $r->{degradation} || [] };
    ok($deg{display_capture}{degraded}
        && $deg{display_capture}{action} eq 'hide_screen_source',
        'display_capture degrades with hide_screen_source');
    ok($deg{rtc}{degraded}
        && $deg{rtc}{action} eq 'refuse_calls_and_screening',
        'rtc degrades with refuse_calls_and_screening');
    ok(!$deg{bridge}{degraded} && !$deg{downloads}{degraded}
        && !$deg{webauthn}{degraded} && !$deg{profiles}{degraded},
        'bridge, downloads, webauthn and profiles are not degraded');
    ok(!$deg{service_workers}{degraded} && !$deg{service_workers}{available},
        'service_workers is available false but not degraded (guarded registration)');
    is($r->{flip}{engine}, 'jawn-web', 'flip_default resolves auto to jawn-web');
    is($r->{rollback}{engine}, 'qt', 'rollback_default returns to qt');
    is($r->{legacy_default}, 'qt', 'the legacy default stays qt');
    is_deeply($r->{fallback_order}, ['qt', 'webkit'],
        'the legacy fallback order is qt then webkit');
    ok(!$r->{no_host_caps}{bridge} && !$r->{no_host_caps}{downloads},
        'a missing host drops the host-affordance floor to browser mode');
    is_deeply($r->{no_host_degraded},
        [qw(bridge display_capture downloads profiles rtc webauthn)],
        'a missing host degrades every host capability honestly');
}

# The live staged host, when this machine has one: the report is driven by the
# real binary's own --capabilities answer.
SKIP: {
    my $host = "$root/perl/web/jawn-web";
    skip 'no staged jawn-web host on this machine', 3
        unless -f $host && -x $host;
    my $caps_out = `'$host' --capabilities 2>&1`;
    is($? >> 8, 0, 'the staged host answers --capabilities') or diag($caps_out);
    like($caps_out, qr/"jawnjs"/, 'the real host compiles the jawnjs backend');
    like($caps_out, qr/"v8"/, 'v8 is reserved in the real host record');
}

done_testing();
