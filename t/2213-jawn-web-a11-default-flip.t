# tests-for: desktop/jawnos_desktop/engine.py desktop/jawnos-desktop desktop/tests/test_jawn_web_runtime.py docs/compositor-backed-engine.md docs/engine-a-compatibility.md
# covers:    A11.3 default flip and rollback: the jawn-web-ready NOT_READY
#            gate, the flip_default/rollback_default/engine_for_launch helpers
#            and the launcher's legacy fallback when the flipped host is
#            unavailable.

use strict;
use warnings;

use Cwd qw(abs_path);
use FindBin;
use Test::More;
use File::Slurp qw(read_file);

my $root = abs_path("$FindBin::Bin/..");
my $engine_py = read_file("$root/desktop/jawnos_desktop/engine.py");
my $launcher = read_file("$root/desktop/jawnos-desktop");
my $test = read_file("$root/desktop/tests/test_jawn_web_runtime.py");
my $engine_doc = read_file("$root/docs/compositor-backed-engine.md");
my $compat_doc = read_file("$root/docs/engine-a-compatibility.md");

for my $needle (
    'NOT_READY = ()', 'LEGACY_DEFAULT_CHAIN', 'FLIPPED_DEFAULT',
    'def default_engine', 'def flip_default', 'def rollback_default',
    'def engine_for_launch', 'def legacy_fallback_order',
    'def degradation_report', 'refuse_calls_and_screening',
    'hide_screen_source', 'browser_mode'
) {
    like($engine_py, qr/\Q$needle\E/, "engine.py has $needle");
}
my $shell = read_file("$root/desktop/jawnos_desktop/jawn_web_shell.py");
like($shell, qr/"degradation": engine\.degradation_report\(caps\)/,
    'probe_facts reports the degradation rows from the real host record');
for my $case (
    'def test_degradation_report_follows_section4_rules',
    'def test_probe_facts_reports_capabilities_and_degradation_from_the_host',
    'def test_rollback_path_not_ready_gate_and_legacy_fallback'
) {
    like($test, qr/\Q$case\E/, "the runtime test covers $case");
}
like($launcher, qr/_engines\.default_engine\(\)/,
    'the launcher resolves the legacy default through engine.py');
like($launcher, qr/_engines\.FLIPPED_DEFAULT/,
    'the launcher rolls a saved flipped engine back when its host is unavailable');
like($test, qr/def test_default_flip_to_jawn_web_and_rollback/,
    'the runtime test covers the flip and rollback');
like($engine_doc, qr/A11\.3 default flip/, 'the engine design doc records the flip');
like($compat_doc, qr/A11\.3 default flip/, 'the compatibility doc records the flip');
like($engine_doc, qr/A11 seam capability\/degradation report and rollback verification/,
    'the engine design doc records the degradation report and rollback checks');

my $python = (-x '/usr/bin/python3') ? '/usr/bin/python3' : 'python3';
SKIP: {
    my $probe = `'$python' --version 2>&1`;
    skip 'no python3 on this machine', 2 unless $? == 0 && $probe =~ /Python 3/;
    my $out = `cd '$root' && '$python' -m unittest desktop.tests.test_jawn_web_runtime 2>&1`;
    is($? >> 8, 0, 'the runtime unittest suite passes') or diag($out);
    like($out, qr/OK/, 'and reports OK');
}

done_testing();
