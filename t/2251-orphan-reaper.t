# tests-for: scripts/orphan_reaper.pl scripts/run_tests_fork.pl scripts/process_ledger.pl perl/utility_jobs.pl perl/gb/01_state_and_defaults.pl
# covers:    the orphan reaper - which command lines and cwds are leak
#            shapes, which processes are protected, the age/orphan rules, the
#            /proc scan, the ledger (record, list, remove, and a recorded
#            child whose owner died is reaped), and the hourly utility job and
#            runner ledger wiring.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Path qw(make_path);
use File::Slurp qw(read_file);
use File::Temp qw(tempdir);
use JSON::PP ();
use POSIX ();

my $root = "$FindBin::Bin/..";
my $here = $root;
require "$root/scripts/process_ledger.pl";
require "$root/scripts/orphan_reaper.pl";

my %opt = (
	'min_age'   => 600,
	'max_age'   => 0,
	'proc_root' => '/proc',
);

sub record {
	my (%a) = @_;
	return {
		pid     => $a{'pid'} // 100,
		ppid    => exists $a{'ppid'} ? $a{'ppid'} : 1,
		pgid    => $a{'pid'} // 100,
		age_s   => exists $a{'age_s'} ? $a{'age_s'} : 3600,
		cmdline => $a{'cmdline'} // [ '/bin/sh', '/tmp/abc/fake-cargo', '--version' ],
		cwd     => $a{'cwd'} // '/tmp/abc',
	};
}

# --- leak shapes ------------------------------------------------------------
is(leak_shape([ '/bin/sh', '/tmp/8L4/fake-cargo', '--version' ], '/tmp/8L4'),
	'fake-cargo', 'a fake-cargo shell is a leak shape');
is(leak_shape('/usr/bin/perl /tmp/xyz/fake_model.pl --serve', '/tmp/xyz/jawnos'),
	'fake-model', 'a fake_model server is a leak shape');
is(leak_shape([ '/usr/bin/perl', '/tmp/oDJ/jawnos/scripts/agent_write_mcp.pl' ],
	'/tmp/oDJ/jawnos (deleted)'), 'deleted-checkout',
	'an MCP server standing in a deleted temp checkout is a leak shape');
is(leak_shape([ 'python3', '-m', 'http.server', '18765' ], '/tmp/xhrtest'),
	'temp-http-server', 'an http.server in /tmp is a leak shape');
is(leak_shape([ 'sleep', '5' ], '/home/user/work'), undef,
	'a normal process in a live directory is not a leak shape');
is(leak_shape([ 'perl', 't/332-engine-build.t' ], '/home/user/jawnos/.worktrees/x'), undef,
	'a test runner in a live worktree is not a leak shape');

# --- protected: the house and the machinery that survives a dead parent ------
ok(protected_cmd([ '/usr/bin/perl', './jawn' ]), 'the master ./jawn is protected');
ok(protected_cmd([ '/usr/bin/perl', 'perl/Manager.pl' ]), 'Manager.pl is protected');
ok(protected_cmd([ '/usr/bin/perl', './perl/Coding.pl' ]), 'Coding.pl is protected');
ok(protected_cmd([ 'perl', 'scripts/land_coordinator.pl', '--no-apply' ]),
	'the land coordinator is protected');
ok(protected_cmd([ '/usr/lib/qt6/libexec/QtWebEngineProcess' ]), 'QtWebEngine is protected');
ok(!protected_cmd([ '/bin/sh', '/tmp/8L4/fake-cargo', '--version' ]),
	'a fake-cargo shell is not protected');

# --- reap_reason: orphan + old + leak shape ----------------------------------
my $orphan = record(pid => 100, ppid => 1, age_s => 3600);
is(reap_reason($orphan, \%opt), 'fake-cargo', 'an old orphaned fake-cargo is reaped');
my $young = record(pid => 101, ppid => 1, age_s => 60);
is(reap_reason($young, \%opt), undef, 'a young orphan waits out --min-age');
my $owned = record(pid => 102, ppid => 4242, age_s => 3600);
is(reap_reason($owned, \%opt), undef, 'a process whose launcher is alive is left alone');
my $protected = record(pid => 103, ppid => 1, age_s => 3600, cmdline => [ 'perl', 'perl/Manager.pl' ]);
is(reap_reason($protected, \%opt), undef, 'a protected process is never reaped');
my $clean = record(pid => 104, ppid => 1, age_s => 3600,
	cmdline => [ 'sleep', '5' ], cwd => '/home/user/work');
is(reap_reason($clean, \%opt), undef, 'an orphan with an innocuous command and cwd is left alone');
my $ceiling = record(pid => 105, ppid => 4242, age_s => 3600);
is(reap_reason($ceiling, { %opt, 'max_age' => 1800 }), 'fake-cargo',
	'--max-age reaps a leak whose launcher is still alive');

# --- the /proc scan against a fake proc root ---------------------------------
{
	my $proc = tempdir(CLEANUP => 1);
	open(my $ufh, '>', "$proc/uptime") or die $!;
	print {$ufh} "10000.00 10000.00\n";
	close $ufh;
	my $hz = POSIX::sysconf(POSIX::_SC_CLK_TCK()) || 100;
	my $pid = 4001;
	make_path("$proc/$pid");
	# state S, ppid 1, pgrp = pid, ... 19 fields after comm, starttime last
	my @f = ('S', 1, $pid, $pid, $pid, $pid, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, $hz * 1000);
	open(my $sfh, '>', "$proc/$pid/stat") or die $!;
	print {$sfh} "$pid (fake-cargo) " . join(' ', @f) . "\n";
	close $sfh;
	open(my $cfh, '>', "$proc/$pid/cmdline") or die $!;
	print {$cfh} "/bin/sh\0/tmp/abc/fake-cargo\0--version\0";
	close $cfh;
	symlink('/tmp/abc', "$proc/$pid/cwd") or die "symlink: $!";

	my $records = scan($proc);
	is(scalar(@$records), 1, 'the fake proc root yields one record');
	my ($r) = @$records;
	is($r->{'pid'}, $pid, 'the record keeps the pid');
	is($r->{'ppid'}, 1, 'and the parent');
	is(leak_shape($r->{'cmdline'}, $r->{'cwd'}), 'fake-cargo', 'and is a fake-cargo shape');
	cmp_ok($r->{'age_s'}, '>', 1000, 'the age comes from starttime against uptime');
}

# --- the ledger: record, list, remove ----------------------------------------
{
	delete local $ENV{'JAWNOS_PROCESS_LEDGER_DIR'};
	local $ENV{'JAWNOS_PROCESS_LEDGER_DIR'} = tempdir(CLEANUP => 1);
	local $ENV{'JAWNOS_PROC_ROOT'} = '/proc';

	my $pid = fork();
	die "fork: $!" unless defined $pid;
	if (!$pid) { sleep 60; POSIX::_exit(0) }
	ok(ProcessLedger::record(pid => $pid, kind => 'test', owner => $$),
		'a ledger record is written for a live child');
	my $entries = ProcessLedger::entries();
	my ($ent) = grep { $_->{'pid'} == $pid } @$entries;
	ok($ent, 'and the entry lists it');
	is($ent->{'kind'}, 'test', 'with its kind');
	is($ent->{'owner'}, $$, 'and its owner');
	ok(defined $ent->{'start_ticks'} && $ent->{'start_ticks'} > 0,
		'and the child start time, so a reused pid cannot be signalled');
	ok(ProcessLedger::remove($pid), 'remove deletes the record');
	ok(!grep({ $_->{'pid'} == $pid } @{ ProcessLedger::entries() }),
		'and it is gone from the list');
	kill 'KILL', $pid;
	waitpid($pid, 0);
}

# --- a recorded child whose owner died is reaped end to end ------------------
SKIP: {
	skip 'no /proc on this host', 5 unless -d '/proc' && -r '/proc/self/stat';
	my $ledger = tempdir(CLEANUP => 1);
	local $ENV{'JAWNOS_PROCESS_LEDGER_DIR'} = $ledger;

	# A real child in its own process group; the owner is a pid that has
	# already exited, so the record reads as a leak.
	my $owner = fork();
	die "fork: $!" unless defined $owner;
	if (!$owner) { POSIX::_exit(0) }
	waitpid($owner, 0);
	my $pid = fork();
	die "fork: $!" unless defined $pid;
	if (!$pid) {
		POSIX::setpgid(0, 0);
		exec('/bin/sleep', '120') or POSIX::_exit(127);
	}
	select(undef, undef, undef, 0.2);
	ok(ProcessLedger::record(pid => $pid, kind => 'test', owner => $owner),
		'the child is recorded against its dead owner');

	my $json = qx{$^X "$root/scripts/orphan_reaper.pl" --proc-root /proc --ledger-dir "$ledger" --min-age 0 --grace 1 --json 2>&1};
	my $report = eval { JSON::PP->new->decode($json) };
	check_reaped($json, $pid, $report);
	# The child is our own, so after the signal it stays a zombie (kill(0) still
	# succeeds) until we reap it; waitpid is the honest answer.
	my $gone = 0;
	my $deadline = time + 3;
	while (time < $deadline) {
		my $r = waitpid($pid, POSIX::WNOHANG());
		if ($r == $pid) { $gone = 1; last }
		last if $r == -1;
		select(undef, undef, undef, 0.1);
	}
	ok($gone, 'and the child is dead after the reap');
	kill 'KILL', $pid unless $gone;
	waitpid($pid, 0) unless $gone;
}

sub check_reaped {
	my ($json, $pid, $report) = @_;
	ok(ref $report eq 'HASH' && $report->{'reaped'} >= 1,
		'the reaper reaped the ledger child') or diag($json);
	my ($hit) = grep { $_->{'pid'} == $pid } @{ $report->{'reaps'} || [] };
	ok($hit && $hit->{'reason'} =~ /^ledger:/,
		'and names it as a ledger candidate') or diag($json);
}

# --- the runner and the utility job are wired to the ledger and the reaper ---
{
	my $fork = read_file("$root/scripts/run_tests_fork.pl");
	like($fork, qr/ProcessLedger::record\(pid => \$pid, kind => \$kind/,
		'the fork runner records each test child in the process ledger');
	like($fork, qr/ProcessLedger::remove\(\$pid\)/,
		'and forgets it when the test finishes');
	like($fork, qr/END \{\s*\n\s*if \(\$\$ == \$runner_pid\)/,
		'and forgets its records on exit, but only in the runner itself');

	my $gb = read_file("$root/perl/gb/01_state_and_defaults.pl");
	like($gb, qr/'orphan_reaper' => \{ interval => 60 \* 60, toggle => 'on'/,
		'the orphan reaper is an hourly utility job, on by default');
	my $jobs = read_file("$root/perl/utility_jobs.pl");
	my ($task) = $jobs =~ /(\$gb::timeouts->\{'orphan_reaper'\}->\{'subroutine'\} = sub \{.*?\n\t\t\};)/s;
	ok(defined $task && length $task, 'the reaper task is declared in utility_jobs.pl');
	like($task // '', qr/orphan_reaper\.pl/, 'and it runs the reaper script');
	like($task // '', qr/reaped 0/, 'and stays quiet when nothing was reaped');
}

done_testing();
