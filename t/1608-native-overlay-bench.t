# tests-for: scripts/native_overlay_bench.py
# covers:    The native-overlay A/B bench is read-only and has a pure parsing
#            contract: /proc stat/statm fixtures, the CPU/RSS arithmetic, the
#            stable table header, and the same data in --json. The live /proc
#            sample is exercised with an impossible pattern so the test is
#            fast and does not depend on what is running on the box.

use strict;
use warnings;
use utf8;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use File::Path qw(make_path);
use File::Temp qw(tempdir);
use IPC::Open3 qw(open3);
use JSON::PP qw(decode_json);
use Symbol qw(gensym);
use Test::More;
use File::Slurp qw(read_file write_file);

my $root = "$FindBin::Bin/..";
my $script = "$root/scripts/native_overlay_bench.py";
my $py = read_file($script);

# --------------------------------------------------------------------------
# The source contract: parsers exist and nothing controls a process.
# --------------------------------------------------------------------------

like($py, qr/def parse_stat\(/, 'the /proc stat parser is pure');
like($py, qr/def parse_statm\(/, 'the /proc statm parser is pure');
like($py, qr/def cpu_percent\(/, 'CPU percentage has a pure calculation');
like($py, qr/def rss_mb\(/, 'RSS has a pure MiB calculation');
like($py, qr/def format_table\(/, 'the table is rendered from the payload');
like($py, qr/def run_benchmark\(/, 'the live sample returns one payload');
like($py, qr/def read_exe\(/, 'the executable symlink has a reader');
like($py, qr/DEFAULT_PATTERNS = \[/, 'the default process set is explicit');
for my $name (qw(jawnos-desktop QtWebEngineProcess jawn-video jawn-audio ffmpeg video_overlay_spike Xorg)) {
	like($py, qr/"\Q$name\E"/, "the default set names $name");
}
unlike($py, qr/^\s*(?:import|from)\s+subprocess\b/m, 'it does not spawn a process');
unlike($py, qr/os\.(?:kill|system|spawn)|Popen|signal\.kill/, 'it does not signal or control a process');

# --------------------------------------------------------------------------
# Pure parsers, exercised by importing the script in Python.
# --------------------------------------------------------------------------

sub py_json {
	my ($code) = @_;
	my $err = gensym;
	my $pid = open3(my $in, my $out, $err, 'python3', '-c', $code);
	close $in;
	local $/;
	my $stdout = <$out> // '';
	my $stderr = <$err> // '';
	close $out;
	close $err;
	waitpid($pid, 0);
	my $status = $? >> 8;
	return ($status, $stdout, $stderr);
}

my $code = <<"PY";
import json, sys
sys.path.insert(0, r"$root/scripts")
import native_overlay_bench as bench

# comm deliberately contains spaces and parentheses; utime/stime are fields
# 14 and 15, starttime is field 22.
stat_text = (
    "4321 (jawn video (hd)) S 1 4321 4321 0 -1 4194560 0 0 0 0 "
    "250 125 0 0 20 0 1 0 98765 123456 128 18446744073709551615"
)
parsed = bench.parse_stat(stat_text)
statm = bench.parse_statm("1000 250 100 20 0 80 0\\n")
bad = False
try:
    bench.parse_stat("not a stat line")
except ValueError:
    bad = True
missing = bench.run_benchmark(["Xorg"], 0.01, 0.01, "gone", proc_root="/__no_proc_1608__")
print(json.dumps({
    "stat": parsed,
    "statm": statm,
    "cpu_1s": bench.cpu_percent(375, 1.0, 100),
    "cpu_1_5s": bench.cpu_percent(375, 1.5, 100),
    "rss": bench.rss_mb(250, 4096),
    "short": bench.short_command("a" * 90),
    "bad": bad,
    "missing": {"rows": missing["rows"], "errors": missing["errors"]},
    "matches": {
        "comm": bench.process_matches(["jawn-video"], "jawn-video", []),
        "basename": bench.process_matches(
            ["QtWebEngineProcess"], "QtWebEngineProc",
            ["/usr/lib/qt6/libexec/QtWebEngineProcess", "--type=renderer"],
        ),
        "prefix": bench.process_matches(
            ["QtWebEngineProcess"], "QtWebEngineProc", [], "",
        ),
        "exe": bench.process_matches(
            ["QtWebEngineProcess"], "something-else", [],
            "/usr/lib/qt6/libexec/QtWebEngineProcess",
        ),
        "crashpad": bench.process_matches(
            ["chrome_crashpad_handler"], "chrome_crashpad", [], "",
        ),
        "earlyoom": bench.process_matches(
            ["QtWebEngineProcess"], "earlyoom", ["earlyoom"],
            "/usr/bin/earlyoom",
        ),
        "short": bench.process_matches(
            ["chrome_crashpad_handler"], "chrome", ["chrome"], "",
        ),
        "script": bench.process_matches(
            ["video_overlay_spike"], "python3",
            ["python3", "scripts/video_overlay_spike.py"],
        ),
        "noise": bench.process_matches(
            ["jawn-video"], "ssh", ["ssh", "table", "export X=jawn-video"],
        ),
    },
}))
PY

my ($status, $out, $err) = py_json($code);
is($status, 0, 'the pure helpers import and run') or diag($err);
my $fixture = eval { decode_json($out) };
ok($fixture, 'the fixture output is JSON') or diag($out);

if ($fixture) {
	is($fixture->{stat}{pid}, 4321, 'stat pid is read before the command name');
	is($fixture->{stat}{comm}, 'jawn video (hd)', 'parentheses in comm are preserved');
	is($fixture->{stat}{state}, 'S', 'the state field is read');
	is($fixture->{stat}{utime}, 250, 'utime is field 14');
	is($fixture->{stat}{stime}, 125, 'stime is field 15');
	is($fixture->{stat}{starttime}, 98765, 'starttime is field 22');
	is($fixture->{statm}{resident_pages}, 250, 'statm resident pages are field 2');
	cmp_ok(abs($fixture->{cpu_1s} - 375.0), '<', 0.001, '375 ticks over 1s is 375% of a core');
	cmp_ok(abs($fixture->{cpu_1_5s} - 250.0), '<', 0.001, 'the same ticks over 1.5s is 250%');
	cmp_ok(abs($fixture->{rss} - 0.9765625), '<', 0.000001, '250 pages of 4 KiB is 0.9765625 MiB');
	is(length($fixture->{short}), 80, 'a long command is shortened to the table width');
	ok($fixture->{bad}, 'a malformed stat line is a ValueError');
	is(scalar @{$fixture->{missing}{rows}}, 0, 'a missing /proc yields no rows');
	is(scalar @{$fixture->{missing}{errors}}, 1, 'a missing /proc is reported as one error');
	like($fixture->{missing}{errors}[0]{reason}, qr/not readable/,
		'the missing-/proc error explains itself without a traceback');
	ok($fixture->{matches}{comm}, 'a comm match is accepted');
	ok($fixture->{matches}{basename}, 'a truncated comm still matches the executable basename');
	ok($fixture->{matches}{prefix}, 'a 15-character comm matches its full pattern prefix');
	ok($fixture->{matches}{exe}, 'the /proc/<pid>/exe basename matches the full name');
	ok($fixture->{matches}{crashpad}, 'another 15-character truncation (chrome_crashpad) matches');
	ok(!$fixture->{matches}{earlyoom}, 'an unrelated short comm (earlyoom) is not overmatched');
	ok(!$fixture->{matches}{short}, 'a short comm is not treated as a truncation prefix');
	ok($fixture->{matches}{script}, 'a script basename matches without its .py suffix');
	ok(!$fixture->{matches}{noise}, 'a name merely mentioned in arguments does not match');
}

# --------------------------------------------------------------------------
# A fake /proc: the kernel's 15-character comm must not hide the renderer.
# --------------------------------------------------------------------------

sub write_bytes {
	my ($path, $bytes) = @_;
	open my $handle, '>:raw', $path or die "write $path: $!";
	print {$handle} $bytes;
	close $handle or die "close $path: $!";
}

sub fake_stat_line {
	my ($pid, $comm) = @_;
	return "$pid ($comm) S 1 $pid $pid 0 -1 4194560 0 0 0 0 "
		. "10 20 0 0 20 0 1 0 98765 123456 128 18446744073709551615";
}

my $fake_proc = tempdir(CLEANUP => 1);
my @fake_specs = (
	# The real renderer: /proc/<pid>/exe has the full name.
	[424242, 'QtWebEngineProc', '/usr/lib/qt6/libexec/QtWebEngineProcess',
		"QtWebEngineProcess\0--type=renderer\0"],
	# Unrelated, short name: must not be swept in.
	[424243, 'earlyoom', '/usr/bin/earlyoom', "earlyoom\0"],
	# No exe or cmdline: only the truncated comm proves the prefix rule.
	[424244, 'QtWebEngineProc', undef, undef],
);
for my $spec (@fake_specs) {
	my ($pid, $comm, $exe, $cmdline) = @{$spec};
	my $dir = "$fake_proc/$pid";
	make_path($dir);
	write_bytes("$dir/stat", fake_stat_line($pid, $comm));
	write_bytes("$dir/statm", "1000 250 100 20 0 80 0\n");
	write_bytes("$dir/cmdline", $cmdline) if defined $cmdline;
	symlink($exe, "$dir/exe") if defined $exe;
}

my $fake_code = <<"PY";
import json, sys
sys.path.insert(0, r"$root/scripts")
import native_overlay_bench as bench

snapshot, errors = bench.scan_processes(r"$fake_proc", bench.DEFAULT_PATTERNS)
print(json.dumps({
    "pids": sorted(snapshot),
    "names": {str(pid): info["comm"] for pid, info in snapshot.items()},
    "errors": errors,
}))
PY

my ($fake_status, $fake_out, $fake_err) = py_json($fake_code);
is($fake_status, 0, 'the fake /proc scan runs') or diag($fake_err);
my $fake = eval { decode_json($fake_out) };
ok($fake, 'the fake /proc scan is JSON') or diag($fake_out);
if ($fake) {
	is(join(',', @{$fake->{pids}}), '424242,424244',
		'the default set catches the renderer by exe and by truncated comm');
	is($fake->{names}{424242}, 'QtWebEngineProc',
		'the exe-matched renderer keeps the kernel-truncated comm');
	ok(!exists $fake->{names}{424243}, 'earlyoom is not swept into the sample');
	is(scalar @{$fake->{errors}}, 0, 'the fake scan reports no errors');
}

# --------------------------------------------------------------------------
# CLI: --help is available without touching /proc semantics.
# --------------------------------------------------------------------------

my $help = `cd "$root" && python3 scripts/native_overlay_bench.py --help 2>&1`;
is($? >> 8, 0, 'the bench answers --help');
like($help, qr/--label/, 'help names --label');
like($help, qr/--seconds/, 'help names --seconds');
like($help, qr/--interval/, 'help names --interval');
like($help, qr/--pattern/, 'help names --pattern');
like($help, qr/--json/, 'help names --json');

# --------------------------------------------------------------------------
# JSON and table shape, using a pattern no process can match.
# --------------------------------------------------------------------------

my $impossible = '__native_overlay_bench_no_such_process_1608__';
my $json_out = `cd "$root" && python3 scripts/native_overlay_bench.py --json --label mse --seconds 0.1 --interval 0.05 --pattern $impossible 2>&1`;
is($? >> 8, 0, 'the JSON sample exits zero') or diag($json_out);
my $payload = eval { decode_json($json_out) };
ok($payload, 'the sample prints valid JSON') or diag($json_out);

if ($payload) {
	is($payload->{tool}, 'native_overlay_bench', 'the JSON names the tool');
	is($payload->{label}, 'mse', 'the label is carried into the JSON');
	is(ref $payload->{rows}, 'ARRAY', 'rows is an array');
	is(ref $payload->{skipped}, 'ARRAY', 'skipped is an array');
	is(ref $payload->{errors}, 'ARRAY', 'errors is an array');
	is(ref $payload->{loadavg}, 'ARRAY', 'loadavg is an array');
	ok(defined $payload->{nproc}, 'nproc is stated');
	ok(defined $payload->{seconds}, 'seconds is stated');
	ok(defined $payload->{interval}, 'interval is stated');
	cmp_ok($payload->{samples}, '>=', 1, 'at least one interval was sampled');
	is(scalar @{$payload->{rows}}, 0, 'an impossible pattern matches no rows');
	is($payload->{total}{processes}, 0, 'the total counts no processes');
	cmp_ok($payload->{total}{cpu_percent}, '==', 0, 'the total CPU is zero');
	cmp_ok($payload->{total}{rss_mb}, '==', 0, 'the total RSS is zero');
}

my $table = `cd "$root" && python3 scripts/native_overlay_bench.py --label native --seconds 0.1 --interval 0.05 --pattern $impossible 2>&1`;
is($? >> 8, 0, 'the table sample exits zero') or diag($table);
like($table, qr/^# native_overlay_bench label=native seconds=0\.1 interval=0\.05 samples=\d+/m,
	'the header carries the label and timing');
like($table, qr/^# nproc=\d+ loadavg=/m, 'the header states nproc and load average');
like($table, qr/^\s*PID\s+PROCESS\s+CPU%\s+RSS_MB\s+COMMAND/m,
	'the column header is stable');
like($table, qr/^\s*TOTAL\s+.*0\.0\s+0\.0\s+0 processes/m,
	'the total line is present and zero');

done_testing();
