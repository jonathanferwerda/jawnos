# tests-for: desktop/jawnos_desktop/jawn_web_shell.py scripts/webui_audit.pl desktop/tests/test_jawn_web_shell.py docs/compositor-backed-engine.md docs/engine-a-compatibility.md
# covers:    A11.2 live-host measurement: the /proc sampler, the roadmap
#            targets, the --measure-pid CLI and the webui_audit
#            --jawn-web-pid integration.

use strict;
use warnings;

use Cwd qw(abs_path);
use FindBin;
use Test::More;
use File::Slurp qw(read_file);

my $root = abs_path("$FindBin::Bin/..");
my $shell = read_file("$root/desktop/jawnos_desktop/jawn_web_shell.py");
my $audit = read_file("$root/scripts/webui_audit.pl");
my $test = read_file("$root/desktop/tests/test_jawn_web_shell.py");
my $engine_doc = read_file("$root/docs/compositor-backed-engine.md");
my $compat_doc = read_file("$root/docs/engine-a-compatibility.md");

for my $needle (
    'ROADMAP_TARGETS', 'def sample_host', '--measure-pid', 'meets_targets',
    'wakeups_per_s', 'idle_cpu_pct'
) {
    like($shell, qr/\Q$needle\E/, "the shell adapter has $needle");
}
for my $needle (
    '--jawn-web-pid', 'sub webui_audit_jawn_web_live', 'jawn_web_live',
    'live jawn-web host pid'
) {
    like($audit, qr/\Q$needle\E/, "webui_audit.pl has $needle");
}
for my $case (qw(
    test_sample_host_reads_cpu_pss_rss_and_wakeups
    test_sample_host_reports_a_missing_process
    test_cli_measure_pid_prints_json
)) {
    like($test, qr/def \Q$case\E/, "the shell test covers $case");
}
like($engine_doc, qr/A11\.2 live-host measurement/, 'the engine design doc records the measurement');
like($compat_doc, qr/A11\.2 live-host measurement/, 'the compatibility doc records the measurement');
is(system($^X, '-Ilib', '-c', "$root/scripts/webui_audit.pl") >> 8, 0,
    'webui_audit.pl compiles');

my $python = (-x '/usr/bin/python3') ? '/usr/bin/python3' : 'python3';
SKIP: {
    my $probe = `'$python' --version 2>&1`;
    skip 'no python3 on this machine', 2 unless $? == 0 && $probe =~ /Python 3/;
    my $out = `cd '$root' && '$python' -m unittest desktop.tests.test_jawn_web_shell 2>&1`;
    is($? >> 8, 0, 'the desktop shell unittest suite passes') or diag($out);
    like($out, qr/OK/, 'and reports OK');
}

done_testing();
