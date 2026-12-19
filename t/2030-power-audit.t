# tests-for: scripts/power_audit.pl
# covers:    power_audit - the tree walk, CPU/memory/wakeup/I/O deltas grouped
#            by job/pool, the utility-cost and resident-restart log summary,
#            cutoff filtering, the tree-root label, the argv[0] fallback name,
#            and the CLI help/unknown-option contract.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Cwd qw(abs_path);
use File::Slurp qw(read_file);
use IPC::Open3 qw(open3);
use Symbol qw(gensym);
use Test::More;

my $root = abs_path("$FindBin::Bin/..");
require "$root/scripts/power_audit.pl";

# --- the tree walk ----------------------------------------------------------
{
	my $desc = main::power_audit_descendants(10, {
		10 => 1, 11 => 10, 12 => 11, 13 => 10, 14 => 1, 15 => 11,
	});
	is_deeply($desc, [ 10, 11, 13, 12, 15 ],
		'the walk is root-first and follows children through the tree');
}

# --- the interval report ----------------------------------------------------
{
	my $before = {
		10 => { pid => 10, ppid => 1, ticks => 1000, voluntary => 100,
			rchar => 10_000, wchar => 1_000, rss_kb => 100 * 1024, pss_kb => 50 * 1024,
			name => 'President master', group => 'President master' },
		11 => { pid => 11, ppid => 10, ticks => 500, voluntary => 50,
			rchar => 5_000, wchar => 500, rss_kb => 200 * 1024, pss_kb => 100 * 1024,
			name => 'Pro Main Server', group => 'Pro Main Server' },
		12 => { pid => 12, ppid => 11, ticks => 200, voluntary => 20,
			rchar => 2_000, wchar => 200, rss_kb => 300 * 1024, pss_kb => 150 * 1024,
			name => 'Pro Main Server worker', group => 'Pro Main Server' },
	};
	my $after = {
		10 => { pid => 10, ppid => 1, ticks => 1100, voluntary => 120,
			rchar => 10_000 + 200 * 1024, wchar => 1_000 + 2 * 1024, rss_kb => 100 * 1024, pss_kb => 50 * 1024,
			name => 'President master', group => 'President master' },
		11 => { pid => 11, ppid => 10, ticks => 550, voluntary => 60,
			rchar => 5_000 + 20 * 1024, wchar => 500 + 8 * 1024, rss_kb => 200 * 1024, pss_kb => 100 * 1024,
			name => 'Pro Main Server', group => 'Pro Main Server' },
		12 => { pid => 12, ppid => 11, ticks => 220, voluntary => 24,
			rchar => 2_000, wchar => 200, rss_kb => 300 * 1024, pss_kb => 150 * 1024,
			name => 'Pro Main Server worker', group => 'Pro Main Server' },
		13 => { pid => 13, ppid => 10, ticks => 300, voluntary => 10,
			rchar => 0, wchar => 0, rss_kb => 80 * 1024,
			name => 'utility functions', group => 'utility functions', new => 1 },
	};
	my $report = main::power_audit_report($before, $after, {
		interval => 2, clk => 100, cores => 4,
	});
	my $tot = $report->{'totals'};
	is($tot->{'processes'}, 4, 'every process alive at the end is counted');
	is($tot->{'cpu_pct'}, 85, 'CPU is the ticks delta over the interval (50 + 25 + 10 + 0)');
	is($tot->{'cpu_pct_of_machine'}, 21.25, 'and is also shown as a share of all cores');
	is($tot->{'pss_mb'}, 300, 'PSS sums the real memory share');
	is($tot->{'rss_mb'}, 680, 'RSS sums each process, shared pages included');
	is($tot->{'wakeups_per_s'}, 17, 'voluntary context switches are wakeups per second');
	is($tot->{'read_kb_per_s'}, 110, 'read bytes are converted from rchar to KB/s');
	is($tot->{'write_kb_per_s'}, 5, 'write bytes are converted from wchar to KB/s');
	is($tot->{'pss_available'}, 1, 'PSS is available when smaps_rollup answered');

	is($report->{'groups'}[0]{'name'}, 'President master', 'the busiest group leads');
	is($report->{'groups'}[0]{'cpu_pct'}, 50, 'with its CPU share');
	is($report->{'groups'}[1]{'name'}, 'Pro Main Server', 'the server pool folds manager and worker together');
	is($report->{'groups'}[1]{'processes'}, 2, 'counting both processes');
	is($report->{'groups'}[1]{'cpu_pct'}, 35, 'and summing their CPU');
	is($report->{'groups'}[1]{'pss_mb'}, 250, 'and their PSS');

	is($report->{'processes'}[0]{'pid'}, 10, 'processes are ordered by CPU');
	is($report->{'processes'}[3]{'new'}, 1, 'a process born during the sample is marked new');

	my $human = main::power_audit_human({ %$report, tree_pid => 10 }, { top => 2 });
	like($human, qr/power audit - tree pid 10, 2\.0 s sample/, 'the header names the tree and window');
	like($human, qr/cpu\s+85\.00% of one core \(21\.25% of 4 cores\)/, 'the CPU line is readable');
	like($human, qr/memory\s+300 MB PSS/, 'the memory line prefers PSS');
	like($human, qr/wakeups\s+17\.0\/s/, 'the wakeup line is shown');
	like($human, qr/by group \(top 2 of 3\)/, 'the group table is capped by --top');
	like($human, qr/Pro Main Server/, 'and names the pool');
}

# --- the manager log summary ------------------------------------------------
{
	my @lines = (
		'[2026-12-18 20:00:00] [1] [info] utility tick 1: 32 slot(s), started 2, ran 1 (git_sync 300/29ms; land_queue_watch 2/1ms)',
		'[2026-12-18 20:01:00] [1] [info] utility tick 2: 32 slot(s), started 1, ran 1 (remote_machine_sync 20000/1500ms)',
		'[2026-12-18 20:02:00] [1] [info] utility tick 3: 32 slot(s), started 2, ran 1 (git_sync 400/31ms; land_queue_watch 1/2ms)',
		'[2026-12-18 20:03:00] [1] [info] subprocess evaluation dispatch pid 123 heartbeat expired; sent TERM',
		'[2026-12-18 20:03:01] [1] [info] resident evaluation dispatch pid 123 left without reporting; recovering the tree',
		'[2026-12-18 20:04:00] [1] [info] resident evaluation dispatch pid 124 left a fourth time this hour; a restart is not the cure - waiting for a person',
	);
	my $log = main::power_audit_log_summary(\@lines, { hours => 24 });
	is($log->{'jobs'}[0]{'name'}, 'remote_machine_sync', 'the job with the most CPU leads');
	is($log->{'jobs'}[0]{'runs'}, 1, 'with its run count');
	is($log->{'jobs'}[0]{'total_cpu_s'}, 1.5, 'and its total CPU seconds');
	is($log->{'jobs'}[0]{'avg_cpu_ms'}, 1500, 'and the average run CPU');
	is($log->{'jobs'}[0]{'avg_wall_ms'}, 20000, 'and the average wait');
	my ($git) = grep { $_->{'name'} eq 'git_sync' } @{ $log->{'jobs'} };
	is($git->{'runs'}, 2, 'repeated runs accumulate');
	is($git->{'total_cpu_ms'}, 60, 'on the CPU milliseconds');
	is($git->{'avg_cpu_ms'}, 30, 'and the per-run average');
	is($log->{'tree_recoveries'}, 1, 'a tree recovery is counted');
	is($log->{'fourth_time_restarts'}, 1, 'and the fourth-time wait is separated');
	is_deeply($log->{'resident_deaths'},
		[ { name => 'evaluation dispatch', count => 2 } ],
		'resident deaths are grouped by name');
	is_deeply($log->{'heartbeat_expiries'},
		[ { name => 'evaluation dispatch', count => 1 } ],
		'heartbeat expiries are grouped by name');

	my $cut = main::power_audit_log_summary(\@lines, { cutoff => '2026-12-18 20:02:00' });
	my ($git_cut) = grep { $_->{'name'} eq 'git_sync' } @{ $cut->{'jobs'} };
	is($git_cut->{'runs'}, 1, 'the cutoff drops earlier ticks');
	is($git_cut->{'total_cpu_ms'}, 31, 'keeping only the in-window cost');
	is(scalar @{ $cut->{'jobs'} }, 2, 'the old remote sync line is outside the window');
	is($cut->{'tree_recoveries'}, 1, 'the recovery line inside the window is kept');
}

# --- the CLI contract -------------------------------------------------------
sub run_audit {
	my (@args) = @_;
	my $err = gensym;
	my $pid = open3(my $in, my $out, $err, $^X, "$root/scripts/power_audit.pl", @args);
	close $in;
	local $/;
	my $stdout = <$out> // '';
	my $stderr = <$err> // '';
	waitpid($pid, 0);
	return ($? >> 8, $stdout . $stderr);
}

my ($hrc, $hout) = run_audit('--help');
is($hrc, 0, '--help exits 0');
like($hout, qr/power_audit\.pl - sample the JawnOS tree/, 'and prints the usage');
like($hout, qr/--root-name NAME/, 'and names the tree-root label option');

# The fallback name for a process without a job file is its argv[0] basename,
# not the last argument (a Chromium process named after its final flag).
my $self_name = main::power_audit_read_name($$);
ok(length $self_name, 'a process gets a fallback name');
unlike($self_name, qr/^-/, 'and it is not a flag');
is(main::power_audit_name_from_cmdline("/usr/bin/python3\0/home/x/app.py\0"), 'python3', 'a NUL-separated cmdline names the executable');
is(main::power_audit_name_from_cmdline('/usr/lib/qt6/QtWebEngineProcess --type=renderer --variations-seed-version'), 'QtWebEngineProcess', 'a Chromium space-flattened cmdline names the executable, not a flag');
is(main::power_audit_name_from_cmdline(''), '', 'an empty cmdline has no name');

my ($brc, $bout) = run_audit('--bogus');
is($brc, 2, 'an unknown option exits 2');
like($bout, qr/unknown option --bogus/, 'and names the option');

done_testing();
