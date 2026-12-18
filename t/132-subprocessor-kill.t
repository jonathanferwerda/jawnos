# tests-for: lib/JawnOS/Domain/Calendar.pm lib/JawnOS/Domain/Process.pm jawn perl/utility_jobs.pl
# covers:    a run_p child killed before it reports is named as a killed process,
#            not as a JSON error; the reaper starts a deferred job's warranty
#            on the pass that first sees a live pid, not on the pass of the ask;
#            and a resident job that leaves - or that the reaper has to kill -
#            is reported to the master, whose only notice of it is that pass,
#            with a lease that outlasts the slowest job the scheduler runs.
#            The master's own reload stamp also watches the reaper module, so
#            a change there reaches the running master.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
# Before JawnOSTest: the harness makes its own temp dir, and File::Temp's END has
# to be registered first so the harness's cleanup (which uses it) is not.
use File::Temp qw(tempdir);
use IO::Socket::UNIX;
use POSIX ();
use Storable;
use File::Slurp qw(read_file);
use Mojo::IOLoop;
use JawnOSTest;

subs::preload('subprocessor');
subs::preload('subprocessor_failure_message');
subs::preload('subprocessor_warranty_at');
subs::preload('subprocessor_warranty_for');
subs::preload('subprocessor_heartbeat_for');
subs::preload('subprocessor_resident');
subs::preload('subprocessor_lost_resident');
subs::preload('subprocessor_reap');

my $NOW = 1_700_000_000_000;

# The rejection Mojo::IOLoop::Subprocess hands back when the child's pipe closes
# empty. Its wording moves with the Mojo version and the deserializer, so assert
# on the class of error, not on one engine's string.
my $EMPTY_PIPE = 'Missing or empty input at offset 0 at Mojo/IOLoop/Subprocess.pm line 84.';
my $JSON_EMPTY = 'malformed JSON string, neither tag, array, object, number, string or atom, at character offset 0';

# A stand-in for the job object: Mojo keeps the child's pid there and, from
# `waitpid $pid, 0; $? >> 8`, the child's end in exit_code() - a signalled child
# arrives as a shell's 128+N.
sub fake_job {
	my ($pid, $status) = @_;
	my $job = bless({ pid => $pid, exit_code => $status }, 'FakeJob');
	no strict 'refs';
	*{'FakeJob::pid'} = sub { $_[0]->{'pid'} };
	*{'FakeJob::exit_code'} = sub { $_[0]->{'exit_code'} };
	return $job;
}

# ------------------------------------------------------------- the sentence
{
	my $msg = &subs::subprocessor_failure_message('budget runner',
		$JSON_EMPTY, fake_job(8974, 137));
	is($msg, 'subprocessor budget runner pid 8974 died without reporting (signal 9)',
		'a JSON error with a killed child is named as the kill it was');
	unlike($msg, qr/malformed JSON|JSON\.pm/i, 'and never mentions JSON');

	$msg = &subs::subprocessor_failure_message('appointment models', $EMPTY_PIPE, fake_job(4100, 143));
	is($msg, 'subprocessor appointment models pid 4100 died without reporting (signal 15)',
		'a TERM from the reaper reads as a TERM');

	$msg = &subs::subprocessor_failure_message('appointment models', $EMPTY_PIPE, fake_job(4100, 0));
	is($msg, 'subprocessor appointment models pid 4100 died without reporting (exit 0)',
		'a child that exits without a result is still named');

	$msg = &subs::subprocessor_failure_message('centre view', $EMPTY_PIPE, fake_job(77, 2));
	is($msg, 'subprocessor centre view pid 77 died without reporting (exit 2)',
		'a plain exit below 126 is named as an exit, never as signal 2');

	# A real job's own die goes down the pipe as a result, so a rejection with no
	# wait status is a failure to start (no fork, no pipe), not a death.
	$msg = &subs::subprocessor_failure_message('appt_header_printer',
		'Could not fork: Resource temporarily unavailable', fake_job(undef, undef));
	is($msg, 'subprocessor appt_header_printer could not start: Could not fork: Resource temporarily unavailable',
		'a rejection with no child keeps the honest start wording');

	$msg = &subs::subprocessor_failure_message('budget runner', $EMPTY_PIPE, undef);
	is($msg, 'subprocessor budget runner died without reporting (exit unknown)',
		'an unreachable job object loses the numbers, not the sentence');

	$msg = &subs::subprocessor_failure_message(undef, '', undef);
	is($msg, 'subprocessor ? could not start: no reason reported',
		'a rejection with no reason and no child is still honest about it');

	my $calendar = read_file(root() . '/lib/JawnOS/Domain/Calendar.pm');
	like($calendar, qr/my \$job = Mojo::IOLoop->subprocess;/, 'the wrapper keeps the job object');
	like($calendar, qr/subprocessor_failure_message\(\$name, \$why, \$job\)/,
		'and the catch reports through the honest message');
	unlike($calendar, qr/could not start: ' \. \$why/, 'the bare "could not start" is gone');
	}

# ------------------------------------------------------- a killed child
# This interpreter cannot let the forked child die of its own SIGKILL (the
# wrapper's work never begins), so the kill is asserted on the object the catch
# is handed: Mojo's pid(), and the wait status a SIGKILL leaves (128+9).
{
	# The wrapper still keeps the job object, which is what lets the catch name a pid.
	my $line = &subs::subprocessor_failure_message('t 132 doomed job',
		$EMPTY_PIPE, fake_job(4242, 137)) . "\n";
	like($line, qr/^subprocessor t 132 doomed job pid \d+ died without reporting \(signal 9\)$/,
		'a job whose child was SIGKILLed is named as a process that died without reporting');
	unlike($line, qr/malformed JSON|JSON\.pm|Missing or empty input/i, 'not as a JSON or deserializer fault');
}

# ------------------------------------------------------------ the reaper fix
sub tracked_record {
	my (%record) = @_;
	my $pid = $record{'pid'} || 200;
	my $record = {
		parent => 100, pid => $pid, name => 't 132 job', status => 'start',
		warranty => &subs::forever_warranty(), pgid => 0, %record,
	};
	return { 100 => { subprocesses => { $pid => $record } } };
}

# The bug: the master's pass after the ask saw the queued child, and - because
# /proc/<pid>/stat has no start time for a pid that has not been forked - stamped
# the deferred warranty there. The 60s ran out on the ask-to-fork wait, the term
# of its first check TERM'd the child 60s into its work, and the spec that was
# never cleared restamped on every later pass, moving the deadline for good.
{
	my $tracked = tracked_record(
		name => 'appointment models', pid => 90001,
		warranty => $NOW + 60_000, deferred_warranty_spec => '60s', pgid => 0);
	my $record = $tracked->{100}{subprocesses}{90001};
	my @kills;
	my $queued = &subs::subprocessor_reap($tracked,
		now => $NOW, alive => sub { 1 }, kill => sub { push @kills, [@_] },
		starttime => sub { '0' }, descendants => sub { [] });
	is($record->{'warranty'}, $NOW + 60_000, 'a child still queued behind the request keeps the ask as a backstop');
	ok(!defined $record->{'warranty_started_at'}, 'and its warranty is not started yet');
	is($queued->{'expired'}, 0, 'a queued child is not expired');

	# The fork lands 40s later: this pass is the start.
	&subs::subprocessor_reap($tracked,
		now => $NOW + 40_000, alive => sub { 1 }, kill => sub { push @kills, [@_] },
		starttime => sub { '555' }, descendants => sub { [] });
	is($record->{'warranty'}, $NOW + 100_000, 'the warranty starts when the process appears');
	is($record->{'warranty_started_at'}, $NOW + 40_000, 'and the pass that saw it is named');

	# Its own minute is $NOW + 40_000 + 60_000 = $NOW + 100_000; nothing expires
	# before it, whatever the ask cost.
	my $early = &subs::subprocessor_reap($tracked,
		now => $NOW + 100_000, alive => sub { 1 }, kill => sub { push @kills, [@_] },
		starttime => sub { '555' }, descendants => sub { [] });
	is($early->{'expired'}, 0, 'a pass at exactly its deadline is not yet an expiry');
	my $late = &subs::subprocessor_reap($tracked,
		now => $NOW + 105_000, alive => sub { 1 }, kill => sub { push @kills, [@_] },
		starttime => sub { '555' }, descendants => sub { [] });
	is($late->{'expired'}, 1, 'past a minute of its own run it is expired');
	is(scalar @kills, 1, 'with one TERM, not a chain of them');

	my $moved = $record->{'warranty'};
	&subs::subprocessor_reap($tracked,
		now => $NOW + 200_000, alive => sub { 1 }, kill => sub { push @kills, [@_] },
		starttime => sub { '555' }, descendants => sub { [] });
	is($record->{'warranty'}, $moved, 'and a later pass does not restamp it');
}

# A queued job is not judged by its warranty until its process appears (that is
# the test above). A fork that never lands is not a licence to wait forever: the
# pass that first sees the pid can read /proc and finds no start time for a
# number the OS never gave, so a child that is really gone is still forgotten.
{
	my $tracked = tracked_record(
		name => 'budget runner', pid => 90002,
		warranty => $NOW + 60_000, deferred_warranty_spec => '60s', pgid => 0);
	my $record = $tracked->{100}{subprocesses}{90002};
	my @kills;
	my $report = &subs::subprocessor_reap($tracked,
		now => $NOW + 61_000, alive => sub { 0 }, kill => sub { push @kills, [@_] },
		starttime => sub { '0' }, descendants => sub { [] });
	is($report->{'reaped'}, 1, 'a pid that never existed is forgotten');
	is_deeply(\@kills, [], 'and never signalled');
	is($record->{'warranty'}, $NOW + 60_000, 'its ask deadline was never moved');
	is($report->{'expired'}, 0, 'and it was never counted as an expiry');
}

# The contract t/120 pins: both shapes of options, and a start time nobody
# reports (the /proc read failed) must not hold the stamp back for a whole run.
{
	for my $shape (qw(hashref list)) {
		my $tracked = tracked_record(
			name => 'centre view', pid => 90003,
			warranty => $NOW + 60_000, deferred_warranty_spec => '60s', pgid => 0);
		my $record = $tracked->{100}{subprocesses}{90003};
		my %opt = (now => $NOW + 2000, alive => sub { 1 }, kill => sub { 0 },
			starttime => sub { '' }, descendants => sub { [] });
		my $report = ($shape eq 'hashref')
			? &subs::subprocessor_reap($tracked, \%opt)
			: &subs::subprocessor_reap($tracked, %opt);
		is($record->{'warranty'}, $NOW + 2000 + 60_000, "an unreadable start time still starts the warranty ($shape)");
		is($report->{'reaped'}, 0, "and the live record is not forgotten ($shape)");
	}
}

# A job started from inside another job must fork. Inline it would report with
# the outer process's pid, and the master keys its records by pid: the inner
# name and warranty replace the outer ones, so the reaper kills the whole group
# at the inner deadline. Measured on the phone: `appointment models` (60s) was
# TERMed at 35s under the record name `embedded toggle push` (30s).
{
	my $calendar = read_file(root() . "/lib/JawnOS/Domain/Calendar.pm");
	like($calendar, qr/my \$nested = \(defined \$gb::subprocessor_uuid && length \$gb::subprocessor_uuid\) \? 1 : 0;/,
		'a nested call knows it is already inside a subprocessor');
	like($calendar, qr/\$params->\{'fork'\} = 1 if \$nested;/,
		'and it is forced into its own process, so it cannot rename or shorten the outer record');
	my $nested_at = index($calendar, "\$params->{'fork'} = 1 if \$nested;");
	my $forked_at = index($calendar, 'my $forked = $gb::subprocessed > 1');
	ok($nested_at >= 0 && $forked_at > $nested_at,
		'the forced fork is decided before the inline/fork test, so nested work always forks');
}

# ---------------------------------- a resident that left is reported lost
# The tree's scheduler, servers and supervisors are pinned 'forever': nothing
# in the tree ends them, so one gone is a tree that has quietly lost a part of
# itself. The pass that forgets a dead record is the only notice the master
# ever gets, so it has to say so. manager.log's "utility functions pid ... died
# without reporting (exit 0)" was followed by an hour of no sync, no relay and
# no alarms because nothing listened.
{
	ok(&subs::subprocessor_resident('utility functions'), 'the scheduler is a resident');
	ok(&subs::subprocessor_resident('Pro Main Server'), 'so is a server');
	ok(&subs::subprocessor_resident('tunnel holder wss 4 ports'),
		'a name with a dynamic suffix follows its prefix');
	ok(!&subs::subprocessor_resident('task remote relay'), 'a one-shot relay is not');
	ok(!&subs::subprocessor_resident('voice sync'),
		'nor an unlisted one-shot, whose default warranty is also forever');
	ok(!&subs::subprocessor_resident('ollama serve'),
		'nor a resident the house can live without, which fails benignly');
	ok(!&subs::subprocessor_resident(undef), 'and no name names no resident');

	my @lost;
	my $dead = tracked_record(name => 'utility functions', pid => 90010,
		warranty => &subs::forever_warranty());
	my $report = &subs::subprocessor_reap($dead,
		now => $NOW, alive => sub { 0 }, kill => sub { 0 },
		starttime => sub { '777' }, descendants => sub { [] },
		on_lost => sub { push @lost, $_[0] });
	is($report->{'reaped'}, 1, 'a dead child is reaped');
	is(scalar @lost, 1, 'and handed to the master once as lost');
	is($lost[0]->{'name'}, 'utility functions', 'by the name the tree knows it by');

	# It is a report about a death, not a heartbeat: a live one says nothing.
	@lost = ();
	my $live = tracked_record(name => 'utility functions', pid => 90011,
		warranty => &subs::forever_warranty());
	&subs::subprocessor_reap($live,
		now => $NOW, alive => sub { 1 }, kill => sub { 0 },
		starttime => sub { '777' }, descendants => sub { [] },
		on_lost => sub { push @lost, $_[0] });
	is(scalar @lost, 0, 'a resident that is still running is not reported');

	# A one-shot dying is ordinary: the callback fires, the master decides.
	@lost = ();
	my $once = tracked_record(name => 'task remote relay', pid => 90012,
		warranty => $NOW + 30_000);
	&subs::subprocessor_reap($once,
		now => $NOW + 31_000, alive => sub { 0 }, kill => sub { 0 },
		starttime => sub { '777' }, descendants => sub { [] },
		on_lost => sub { push @lost, $_[0] });
	is(scalar @lost, 1, 'a lost one-shot is reported too, for the master to judge');
	is(&subs::subprocessor_resident($lost[0]->{'name'}), 0, 'and it is not a resident');
}

# The reaper can also be the one that ends a resident: a lease that ran out
# mid-job is TERMed, then KILLed. That pass forgets the record, so it has to
# be the same lost-resident report as a crash; otherwise the scheduler's death
# is silent and the tree never recovers.
{
	my @lost;
	my @kills;
	my $tracked = tracked_record(
		name => 'utility functions', pid => 90030,
		heartbeat_at => $NOW - 25 * 60 * 1000,
		heartbeat_lease => 20 * 60 * 1000,
		heartbeat_spec => '20m');
	my $expire = &subs::subprocessor_reap($tracked,
		now => $NOW, alive => sub { 1 }, kill => sub { push @kills, [@_] },
		starttime => sub { '777' }, descendants => sub { [] },
		on_lost => sub { push @lost, $_[0] });
	is($expire->{'expired'}, 1, 'a resident whose lease ran out is expired');
	is(scalar @lost, 0, 'and not yet forgotten');
	is_deeply([ map { $_->[0] } @kills ], [ 'TERM' ], 'with one TERM');

	my $forget = &subs::subprocessor_reap($tracked,
		now => $NOW + 10_000, alive => sub { 1 }, kill => sub { push @kills, [@_] },
		starttime => sub { '777' }, descendants => sub { [] },
		on_lost => sub { push @lost, $_[0] });
	is($forget->{'killed'}, 1, 'the grace passes and it is KILLed');
	is_deeply([ map { $_->[0] } @kills ], [ 'TERM', 'KILL' ], 'TERM, then KILL');
	is(scalar @lost, 1, 'and the master is told the resident is gone');
	ok(&subs::subprocessor_resident($lost[0]->{'name'}), 'so it can recover the tree');
	ok(&subs::subprocessor_lost_resident($lost[0], 100), 'the parent is this tree');
}

# The scheduler runs each job to completion on its own loop, so its lease has to
# outlast the slowest job's own timeout - remote_machine_sync's 1000s. The old
# 5m lease TERMed a scheduler that was merely mid-sync, and the house was left
# with no scheduler until a person restarted the tree.
{
	my $lease = &subs::subprocessor_warranty_at(
		&subs::subprocessor_heartbeat_for('utility functions'), 0);
	ok($lease > 1000_000, 'the scheduler lease is longer than its slowest job (1000s)');
	ok($lease <= 3600_000, 'but still inside an hour, so a wedge is noticed');
}

# The wiring that makes it work: the runner proves it is alive between jobs, and
# the master hands the reaper the lost-resident callback on both paths.
{
	my $runner = read_file(root() . '/perl/utility_jobs.pl');
	like($runner, qr/eval \{ &subs::subprocessor_heartbeat\(\); \};/,
		'the runner heartbeats after a job, before the next');
	my $master = read_file(root() . '/jawn');
	like($master, qr/on_lost => sub \{ &resident_lost\(\$_\[0\]\) \}/,
		'the reaper is given the lost-resident callback');
	like($master, qr/&resident_lost\(\$process\);/, 'a resident that reports its own stop is recovered too');
	like($master, qr/return unless &subs::subprocessor_lost_resident\(\$record, \$tree_pid\);/,
		'the decision is the tested domain sub, handed this tree\'s pid');
	like($master, qr/a restart cannot cure a repeat within five minutes/,
		'a resident that keeps dying cannot turn the house into a restart loop');
}

# ...and the decision itself: only the tree's own resident, not a one-shot, not
# a worker's holder and not the optional model server.
{
	my $tree = 4000;
	my $record = sub { my (%r) = @_; return { name => 'utility functions', parent => $tree, pid => 90020, %r } };
	ok(&subs::subprocessor_lost_resident($record->(), $tree),
		'a resident whose parent is this tree is recovered');
	ok(!&subs::subprocessor_lost_resident($record->(parent => 1234), $tree),
		'a resident whose parent is a worker is not (a holder ends when stopped)');
	ok(!&subs::subprocessor_lost_resident($record->(name => 'task remote relay'), $tree),
		'a one-shot is not a lost resident');
	ok(!&subs::subprocessor_lost_resident($record->(name => 'ollama serve'), $tree),
		'nor is the optional model server');
	ok(!&subs::subprocessor_lost_resident(undef, $tree), 'and no record is no resident');
	ok(!&subs::subprocessor_lost_resident($record->(), 0), 'with no tree pid nothing is recovered');
}

# The reaper runs in the master, not the tree, and the master reloads only when
# its own stamp changes. The stamp used to name ./jawn alone, so a change to
# the module that kills and reports residents never reached the running master.
{
	my $master = read_file(root() . '/jawn');
	like($master, qr/my \$master_reaper_path = .*?Domain\/Process\.pm/s,
		'the master names the reaper module it loads');
	like($master, qr/sub master_stamp \{.*?stat\(\$master_reaper_path\).*?\n\}/s,
		'and its reload stamp watches that module');
}

done_testing();
