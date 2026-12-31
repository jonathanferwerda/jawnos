#!/usr/bin/perl
# tests-for: scripts/land_lib.pl scripts/land_enqueue.pl scripts/land_status.pl scripts/land_coordinator.pl scripts/land_warden.pl scripts/land_promote.pl scripts/agent_jobs.pl scripts/systemd/jawnos-land-coordinator.service scripts/systemd/jawnos-land-coordinator.timer scripts/systemd/jawnos-land-warden.service scripts/systemd/jawnos-land-warden.timer scripts/systemd/jawnos-land-promote.service scripts/systemd/jawnos-land-promote.timer scripts/systemd/jawnos-land-testing.service scripts/systemd/jawnos-land-testing.timer
# suite: slots 4
# covers:    the landing queue - enqueue validation and the backup push, the
#           coordinator's waves, one suite and one restart per wave, the hot-file
#           cap, the red-wave split into single tickets, landed-ticket records,
#           skipping a commit already on the trunk, the bounded enqueue wait,
#           the refused-ticket board, dead-running reaping, the status/stats
#           reader, push-failure classification, generated-file conflicts, the
#           per-wave settle pause, and the drain exiting when the lander
#           changes on disk under it

use strict;
use warnings;

use Cwd qw(abs_path getcwd);
use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use File::Path qw(make_path);
use File::Slurp qw(read_file write_file);
use File::Temp qw(tempdir);
use Fcntl qw(:flock);
use IPC::Open3 qw(open3);
use JSON::PP ();
use Symbol qw(gensym);
use Sys::Hostname qw(hostname);
use Test::More;
use Time::HiRes ();

my $real = abs_path("$FindBin::Bin/..");

my $SUITE = <<'PL';
#!/usr/bin/perl
use strict; use warnings;
use Cwd qw(getcwd);
my $dir = $ENV{'LAND_TEST_DIR'} || die "no LAND_TEST_DIR\n";
open(my $fh, '>>', "$dir/suite") or die $!;
print $fh "@ARGV\n";
close $fh;
# The test arguments this invocation was handed, so a test can prove the retry
# ran only the failed files rather than the whole selection.
open(my $tests_fh, '>>', "$dir/tests") or die $!;
my $targs = join(' ', grep { m{^t/} } @ARGV);
print $tests_fh (length $targs ? $targs : '<none>'), "\n";
close $tests_fh;
open(my $cwd_fh, '>>', "$dir/cwd") or die $!;
print $cwd_fh getcwd(), "\n";
close $cwd_fh;
# The suite timeout the coordinator handed this run, so a test can prove the
# option reached the suite environment.
open(my $to_fh, '>>', "$dir/suite-timeout") or die $!;
print $to_fh (defined $ENV{'JAWNOS_SUITE_TIMEOUT'} ? $ENV{'JAWNOS_SUITE_TIMEOUT'} : ''), "\n";
close $to_fh;
# Count invocations so a load fixture can fail once and pass on the retry.
my $n = 0;
if (open(my $cf, '<', "$dir/suite-count")) { $n = <$cf> // 0; close $cf; $n =~ s/\D+//g; $n = 0 unless length $n }
$n++;
if (open(my $cfw, '>', "$dir/suite-count")) { print $cfw $n; close $cfw }
# The coordinator leases the box before its suite; record whether this run saw
# the lease live, so a test can prove the lease spans the run.
if (defined $ENV{'JAWNOS_TEST_SLOTS_DIR'} && length $ENV{'JAWNOS_TEST_SLOTS_DIR'}) {
	my $live = 0;
	$live = 1 if eval { require './scripts/test_budget.pl'; TestBudget::gate_active() };
	$live = 1 if !$live && -e "$ENV{'JAWNOS_TEST_SLOTS_DIR'}/gate.lease";
	open(my $lfh, '>>', "$dir/lease") or die $!;
	print $lfh "$live\n";
	close $lfh;
}
# The train worktree is the cwd, so a branch that adds BREAK makes this red.
if (-e 'BREAK') {
	my $mode = $ENV{'LAND_SUITE_MODE'} || 'always';
	if ($mode eq 'timeout') {
		print "t/999-fixture.t                 TIMEOUT  60000 ms\n";
		print "--- t/999-fixture.t failed\n";
		print "  (killed by the suite timeout at 77 s)\n";
		print "Result: FAIL (suite timeout)\n";
		exit 1;
	}
	if ($mode ne 'first' || $n == 1) {
		# run_tests_fork's shape: the failing file, the assertion, and its line.
		print "t/999-fixture.t                  FAIL     10 ms\n";
		print "--- t/999-fixture.t failed\n";
		print "  not ok 1 - the fixture breaks\n";
		print "  #   Failed test 'the fixture breaks'\n";
		print "  #   at t/999-fixture.t line 7.\n";
		print "Result: FAIL (1 test file(s))\n";
		exit 1;
	}
}
if (defined $ENV{'LAND_SUITE_PROGRESS'} && length $ENV{'LAND_SUITE_PROGRESS'}) {
	my $pf = $ENV{'JAWNOS_TEST_PROGRESS_FILE'};
	if (defined $pf && length $pf) {
		open(my $prog, '>', $pf) or die $!;
		print $prog '{"done":1,"total":2}';
		close $prog;
		select(undef, undef, undef, 1.0);
		my $common = `git rev-parse --path-format=absolute --git-common-dir 2>/dev/null`;
		$common =~ s/\s+$//;
		if (length $common && open(my $pin, '<', "$common/land-queue.progress")) {
			local $/;
			my $raw = <$pin>;
			close $pin;
			open(my $pout, '>', $ENV{'LAND_SUITE_PROGRESS'}) or die $!;
			print $pout $raw;
			close $pout;
		}
	}
}
exit 0;
PL

my $RESTART = <<'PL';
#!/usr/bin/perl
use strict; use warnings;
my $dir = $ENV{'LAND_TEST_DIR'} || die "no LAND_TEST_DIR\n";
open(my $fh, '>>', "$dir/restart") or die $!;
print $fh "@ARGV\n";
close $fh;
if (grep { $_ eq '--status' } @ARGV) {
	my $v = '0.0.0';
	if (open(my $in, '<', 'VERSION')) { $v = <$in>; close $in; $v =~ s/\s+$// }
	print '{"ok":1,"pending":0,"version":"' . $v . '"}', "\n";
	exit 0;
}
print "restarted\n";
exit 0;
PL

my $CODE_INDEX_STUB = <<'PL';
#!/usr/bin/perl
use strict; use warnings;
my $dir = $ENV{'LAND_TEST_DIR'} || die "no LAND_TEST_DIR\n";
my $repo = '';
for my $i (0 .. $#ARGV) {
	$repo = $ARGV[$i + 1] if $ARGV[$i] eq '--repo' && $i < $#ARGV;
}
open(my $fh, '>>', "$dir/code_index") or die $!;
print $fh join(' ', @ARGV), ' repo_exists=', (($repo && -d $repo) ? 1 : 0), "\n";
close $fh;
exit 0;
PL

sub sh {
	delete local @ENV{qw(GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_OBJECT_DIRECTORY GIT_COMMON_DIR)};
	my @cmd = @_;
	my $err = gensym;
	my $pid = open3(my $in, my $out, $err, @cmd);
	close $in;
	local $/;
	my $o = <$out> // '';
	my $e = <$err> // '';
	waitpid($pid, 0);
	return ($? >> 8, $o . $e);
}

sub git {
	my $dir = shift;
	my ($code, $out) = sh('git', '-C', $dir, @_);
	$out =~ s/\s+$//;
	return ($code, $out);
}

sub fixture {
	my $dir     = tempdir(CLEANUP => 1);
	# The train must not be under /tmp (t/71 exercises the relay's /tmp refusal), so
	# the fixture's QA root is where the nightly unit writes: JAWNOS_QA_ROOT when it
	# names one (the 05:00 unit mounts ProtectHome read-only and leaves only that
	# directory writable), otherwise HOME.
	my $qa      = tempdir('land-qa-XXXXXX',
		DIR => ($ENV{'JAWNOS_QA_ROOT'} || $ENV{'HOME'} || '.'), CLEANUP => 1);
	my $origin  = "$dir/origin.git";
	my $primary = "$dir/primary";
	my $wt1     = "$dir/work-one";
	my $wt2     = "$dir/work-two";
	my $marker  = "$dir/marker";

	my ($ic, $iout) = sh('git', 'init', '--bare', '-b', 'main', $origin);
	die "bare origin: $iout" if $ic != 0;
	my ($pc, $pout) = sh('git', 'init', '-b', 'main', $primary);
	die "primary: $pout" if $pc != 0;
	make_path("$primary/scripts", "$primary/.git-hooks", "$primary/perl",
		"$primary/lib/JawnOS/Manager", "$primary/docs", $marker);

	git($primary, 'config', 'user.email', 'land_queue@example.test');
	git($primary, 'config', 'user.name',  'land queue test');

	write_file("$primary/VERSION", "0.1.1\n");
	write_file("$primary/README", "base\n");
	write_file("$primary/docs/CHANGELOG.md",
		"# Changelog\n\n## 2026-01-01\n\n- v0.1.1 - base\n");
	write_file("$primary/docs/engine.md", "Feature code lives in lib/feature.rs.\n");
	write_file("$primary/.gitignore", ".shots/\nconfig.json\ndatabase/\nrun/\n");
	write_file("$primary/perl/language.pl", "# language\n");
	write_file("$primary/lib/JawnOS/Manager/Index.pm", "# index\n");
	write_file("$primary/scripts/run_tests.pl", $SUITE);
	write_file("$primary/scripts/restart.pl", $RESTART);
	write_file("$primary/scripts/version_bump.pl", read_file("$real/scripts/version_bump.pl"));
	for my $name (qw(test_budget.pl land_lib.pl land_enqueue.pl land_status.pl land_coordinator.pl land_warden.pl land_promote.pl docs_gate.pl docs_gate_accepted.json agent_claim.pl agent_jobs.pl)) {
		write_file("$primary/scripts/$name", read_file("$real/scripts/$name"));
	}
	# The wave gate picks its tests through the real picker, so the fixture
	# exercises the same fail-safe the live tree does.
	write_file("$primary/scripts/tests_for.pl", read_file("$real/scripts/tests_for.pl"));
	for my $hook (qw(pre-commit pre-push)) {
		write_file("$primary/.git-hooks/$hook", "#!/bin/sh\nexit 0\n");
		chmod 0755, "$primary/.git-hooks/$hook" or die "chmod $hook: $!";
	}

	git($primary, 'add', '.');
	git($primary, 'commit', '-m', 'v0.1.1 - base');
	git($primary, 'remote', 'add', 'origin', $origin);
	git($primary, 'push', '-u', 'origin', 'main');
	git($primary, 'config', 'core.hooksPath', '.git-hooks');
	git($primary, 'worktree', 'add', $wt1, '-b', 'agent/one');
	git($primary, 'worktree', 'add', $wt2, '-b', 'agent/two');

	return {
		dir => $dir, origin => $origin, primary => $primary,
		wt1 => $wt1, wt2 => $wt2, marker => $marker, qa => $qa,
	};
}

sub commit_file {
	my ($wt, $file, $text, $subject) = @_;
	my $path = "$wt/$file";
	if ($path =~ m{^(.*)/[^/]+$}) { make_path($1) unless -d $1 }
	write_file($path, $text);
	git($wt, 'add', '--', $file);
	my ($rc, $out) = git($wt, 'commit', '-m', $subject);
	die "commit: $out" if $rc != 0;
}

sub enqueue {
	my ($f, $wt, @args) = @_;
	local $ENV{'LAND_TEST_DIR'} = $f->{'marker'};
	my $cwd = getcwd();
	chdir $wt or die "chdir $wt: $!";
	my ($rc, $out) = sh($^X, 'scripts/land_enqueue.pl', '--json', '--no-kick', @args);
	chdir $cwd or die "chdir back: $!";
	return ($rc, $out);
}

sub enqueue_wait {
	my ($f, $wt, @args) = @_;
	local $ENV{'LAND_TEST_DIR'} = $f->{'marker'};
	my $cwd = getcwd();
	chdir $wt or die "chdir $wt: $!";
	my ($rc, $out) = sh($^X, 'scripts/land_enqueue.pl', '--wait', '--no-kick', @args);
	chdir $cwd or die "chdir back: $!";
	return ($rc, $out);
}

sub warden {
	my ($f, @args) = @_;
	# These subtests mean "rescue now"; the grace rule has its own subtest.
	unshift @args, '--grace', '0'
		unless grep { $_ eq '--grace' || $_ =~ /^--grace=/ } @args;
	local $ENV{'LAND_TEST_DIR'} = $f->{'marker'};
	local $ENV{'JAWNOS_QA_ROOT'} = $f->{'qa'};
	# The warden defers while a gate lease is live; isolate the slots dir so
	# a real landing gate on this box cannot defer a fixture rescue.
	local $ENV{'JAWNOS_TEST_SLOTS_DIR'} = "$f->{'marker'}/slots";
	my $cwd = getcwd();
	chdir $f->{'primary'} or die "chdir primary: $!";
	my ($rc, $out) = sh($^X, 'scripts/land_warden.pl', '--once', @args);
	chdir $cwd or die "chdir back: $!";
	return ($rc, $out);
}

sub promoter {
	my ($f, @args) = @_;
	local $ENV{'LAND_TEST_DIR'} = $f->{'marker'};
	local $ENV{'JAWNOS_QA_ROOT'} = $f->{'qa'};
	local $ENV{'JAWNOS_TEST_SLOTS_DIR'} =
		defined $ENV{'JAWNOS_TEST_SLOTS_DIR'} && length $ENV{'JAWNOS_TEST_SLOTS_DIR'}
			? $ENV{'JAWNOS_TEST_SLOTS_DIR'} : "$f->{'marker'}/slots";
	my $cwd = getcwd();
	chdir $f->{'primary'} or die "chdir primary: $!";
	my ($rc, $out) = sh($^X, 'scripts/land_promote.pl', '--once', @args);
	chdir $cwd or die "chdir back: $!";
	return ($rc, $out);
}

sub make_working {
	my ($f) = @_;
	git($f->{'primary'}, 'branch', 'working', 'main');
	git($f->{'primary'}, 'push', 'origin', 'working');
	git($f->{'wt1'}, 'fetch', 'origin');
	git($f->{'wt1'}, 'checkout', '-B', 'working', 'origin/working');
}

sub coordinator {
	my ($f, @args) = @_;
	# Most tests are about the wave, not the coalesce pause; the one test that
	# wants the wait passes its own --coalesce.
	unshift @args, '--coalesce', '0'
		unless grep { $_ eq '--coalesce' || $_ =~ /^--coalesce=/ } @args;
	local $ENV{'LAND_TEST_DIR'} = $f->{'marker'};
	local $ENV{'JAWNOS_QA_ROOT'} = $f->{'qa'};
	local $ENV{'JAWNOS_ASSET_REVISION_FILE'} = "$f->{'marker'}/asset-revision";
	# Isolate the gate lease pool so a fixture drain beside a live landing wave
	# cannot overwrite or clear that wave's lease. A test that wants its own
	# slot directory has already set one and keeps it.
	local $ENV{'JAWNOS_TEST_SLOTS_DIR'} =
		defined $ENV{'JAWNOS_TEST_SLOTS_DIR'} && length $ENV{'JAWNOS_TEST_SLOTS_DIR'}
			? $ENV{'JAWNOS_TEST_SLOTS_DIR'} : "$f->{'marker'}/slots";
	my $cwd = getcwd();
	chdir $f->{'primary'} or die "chdir primary: $!";
	my ($rc, $out) = sh($^X, 'scripts/land_coordinator.pl', @args);
	chdir $cwd or die "chdir back: $!";
	return ($rc, $out);
}

sub status {
	my ($f, @args) = @_;
	my $cwd = getcwd();
	chdir $f->{'primary'} or die "chdir primary: $!";
	my ($rc, $out) = sh($^X, 'scripts/land_status.pl', '--json', @args);
	chdir $cwd or die "chdir back: $!";
	my $j = eval { JSON::PP->new->decode($out) } || {};
	return ($rc, $j, $out);
}

sub status_stats {
	my ($f) = @_;
	my $cwd = getcwd();
	chdir $f->{'primary'} or die "chdir primary: $!";
	my ($rc, $out) = sh($^X, 'scripts/land_status.pl', '--stats');
	chdir $cwd or die "chdir back: $!";
	return ($rc, $out);
}

sub ticket_json {
	my ($json) = @_;
	my ($obj) = $json =~ /(\{.*\})/s;
	return eval { JSON::PP->new->decode($obj // '') } || {};
}

sub refuse_ticket {
	my ($f, $t) = @_;
	my $path = "$f->{'primary'}/.git/land-queue/$t->{'id'}.json";
	my $rec = JSON::PP->new->decode(read_file($path));
	$rec->{'state'} = 'refused';
	$rec->{'result'} = { code => 1, reason_class => 'suite', message => 'fixture: refused for the warden' };
	write_file($path, JSON::PP->new->canonical->encode($rec));
}

sub lines {
	my ($path) = @_;
	return () unless -f $path;
	return grep { length } split /\n/, read_file($path);
}

# Rewrite a queued ticket's submitted_at. The settle clock is that field, so a
# test can make a ticket old or exactly fresh without racing the second tick.
sub set_submitted {
	my ($f, $id, $at) = @_;
	my $path = "$f->{'primary'}/.git/land-queue/$id.json";
	my $t = JSON::PP->new->decode(read_file($path));
	$t->{'submitted_at'} = $at;
	write_file($path, JSON::PP->new->canonical->encode($t));
}

# Install a pre-push hook on the trunk. The train worktree checks out the trunk,
# so a hook committed and pushed here is the one its push runs.
sub install_hook {
	my ($f, $hook, $subject) = @_;
	# Only a trunk push concerns these fixtures; the coordinator also pushes to
	# delete a landed branch, and that must not trip the fail-once counters.
	$hook =~ s{\A(\#![^\n]*\n)}{${1}if ! grep 'refs/heads/main' >/dev/null; then exit 0; fi\n};
	write_file("$f->{'primary'}/.git-hooks/pre-push", $hook);
	chmod 0755, "$f->{'primary'}/.git-hooks/pre-push" or die "chmod pre-push: $!";
	git($f->{'primary'}, 'add', '.git-hooks/pre-push');
	my ($rc, $out) = git($f->{'primary'}, 'commit', '-m', $subject);
	die "hook commit: $out" if $rc != 0;
	git($f->{'primary'}, 'push', '--no-verify', 'origin', 'main');
}

sub wave_event {
	my ($f, $result) = @_;
	$result = 'landed' unless defined $result;
	my $ledger = "$f->{'primary'}/.git/land-queue/land.jsonl";
	my ($line) = grep {
		my $e = eval { JSON::PP->new->decode($_) } || {};
		($e->{'event'} // '') eq 'wave' && ($e->{'result'} // '') eq $result;
	} lines($ledger);
	return eval { JSON::PP->new->decode($line // '') } || {};
}

# --- one wave, one suite, one restart --------------------------------------

# --- the tools name the trunk they move ----------------------------------------
# The warden used to rely on land_enqueue's default (main), so a rescued green
# ticket could be enqueued onto the stable branch; and main moved by hand is
# how v0.1.3290 diverged. The hook refuses an unmarked main push, so these are
# the markers it accepts.
my $warden_src = read_file("$real/scripts/land_warden.pl");
my $promote_src = read_file("$real/scripts/land_promote.pl");
like($warden_src, qr/'--trunk',\s*\$opt\{'trunk'\}/,
	'the warden hands its own trunk to the enqueue, not the default');
like($warden_src, qr/suite_scope_for/,
	'the warden runs the gate-scoped selection, not the full suite');
like($warden_src, qr/gate_active/,
	'and the warden defers while a landing gate holds the lease');
like($promote_src, qr/JAWNOS_LAND_PROMOTE/,
	'the promoter marks its main push for the hook');
my $status_src = read_file("$real/scripts/land_status.pl");
like($status_src, qr/ticket_by_id/,
	'the status wait loop reads one ticket file, not the whole queue');
my $coord_src = read_file("$real/scripts/land_coordinator.pl");
like($coord_src, qr/JAWNOS_TEST_PROGRESS_FILE/,
	'the coordinator hands the runner a progress file');
like($coord_src, qr/LandQueue::progress_write/,
	'and mirrors its test progress into the queue progress sidecar');

subtest 'two branches land in one wave, with one suite and one restart' => sub {
	my $f = fixture();
	commit_file($f->{'wt1'}, 'one.txt', "one\n", 'one: add a branch');
	commit_file($f->{'wt2'}, 'two.txt', "two\n", 'two: add another');

	my ($c1, $o1) = enqueue($f, $f->{'wt1'});
	is($c1, 0, 'the first branch enqueues') or diag($o1);
	my ($c2, $o2) = enqueue($f, $f->{'wt2'});
	is($c2, 0, 'the second branch enqueues') or diag($o2);
	my $t1 = ticket_json($o1);
	my $t2 = ticket_json($o2);
	isnt($t1->{'id'}, $t2->{'id'}, 'the two branches get two tickets');

	my $claims = "$f->{'primary'}/.git/agent-claims";
	make_path($claims);
	for my $row ([ '00000001', $f->{'wt1'} ], [ '00000002', $f->{'wt2'} ]) {
		write_file("$claims/$row->[0].json",
			'{"id":"' . $row->[0] . '","agent":"qa","goal":"land me","task":"t","worktree":"'
			. $row->[1] . '","paths":[],"started":' . time() . ',"updated":' . time() . "}\n");
	}

	my ($rc, $out) = coordinator($f, '--train-size', '2', '--jobs', '1');
	is($rc, 0, 'the coordinator drains') or diag($out);
	ok(!-f "$claims/00000001.json" && !-f "$claims/00000002.json",
		'a landed wave releases the claims of its worktrees');
	like($out, qr/released claim 0000000[12]/, 'and says it released them');

	# Each landed ticket stamps its worktree under .shots/ so worktree_gc can
	# collect it without guessing from a rebased commit's subject.
	for my $row ([ $f->{'wt1'}, $t1, '0.1.2' ], [ $f->{'wt2'}, $t2, '0.1.3' ]) {
		my ($wt, $ticket, $ver) = @$row;
		my $file = "$wt/.shots/LANDED.json";
		ok(-f $file, "a landed ticket stamps its worktree ($ver)");
		my $stamp = eval { JSON::PP->new->decode(read_file($file)) } || {};
		is($stamp->{'version'}, $ver, "the stamp carries the landed version ($ver)");
		is($stamp->{'sha'}, $ticket->{'sha'}, "and the branch head it landed ($ver)");
		like($stamp->{'landed_sha'} // '', qr/^[0-9a-f]{7,}$/, "and the landed tip on the trunk ($ver)");
		is($stamp->{'trunk'}, 'main', "and the trunk it went to ($ver)");
		like($stamp->{'landed_at'} // '', qr/^\d+$/, "and when it landed ($ver)");
	}

	my (undef, $one) = git($f->{'primary'}, 'show', 'origin/main:one.txt');
	my (undef, $two) = git($f->{'primary'}, 'show', 'origin/main:two.txt');
	is($one, 'one', 'the first branch is on the trunk');
	is($two, 'two', 'and so is the second');
	my (undef, $version) = git($f->{'primary'}, 'show', 'origin/main:VERSION');
	is($version, '0.1.3', 'each branch took its own patch bump');
	my (undef, $count) = git($f->{'primary'}, 'rev-list', '--count', 'origin/main');
	is($count, 3, 'the wave added two commits to the base');

	my (undef, $changelog) = git($f->{'primary'}, 'show', 'origin/main:docs/CHANGELOG.md');
	like($changelog, qr/^- v\d+\.\d+\.\d+ - two: add another$/m,
		'the landed tip is recorded with its version');
	like($changelog, qr/^- v\d+\.\d+\.\d+ - one: add a branch$/m,
		'and the other ticket is recorded too');
	like($changelog, qr/- two: add another\n- v[\d.]+ - one: add a branch/,
		'newest first under the day');

	my @suite = lines("$f->{'marker'}/suite");
	is(scalar @suite, 1, 'the wave ran the suite exactly once');
	like($suite[0], qr/--jobs 1/, 'with the coordinator job cap');

	my @cwd = grep { length } split /\n/, read_file("$f->{'marker'}/cwd");
	ok(@cwd && index($cwd[0], "$f->{'qa'}/train") == 0,
		'the train runs under the QA root');
	unlike($cwd[0] // '', qr{^/tmp/}, 'not under /tmp, where the relay refuses sockets');

	my @restart = lines("$f->{'marker'}/restart");
	is(scalar @restart, 1, 'the wave restarted once');
	like($restart[0], qr/v0\.1\.3 - two: add another/, 'for the last version it landed');

	my (undef, $head)   = git($f->{'primary'}, 'rev-parse', 'HEAD');
	my (undef, $origin) = git($f->{'primary'}, 'rev-parse', 'origin/main');
	is($head, $origin, 'the primary checkout fast-forwarded onto the wave');

	my (undef, $s1) = status($f, '--id', $t1->{'id'});
	is($s1->{'ticket'}{'state'}, 'landed', 'the first ticket is landed');
	is($s1->{'ticket'}{'result'}{'version'}, '0.1.2', 'with its own version');
	my (undef, $s2) = status($f, '--id', $t2->{'id'});
	is($s2->{'ticket'}{'result'}{'version'}, '0.1.3', 'the second carries the next one');
	my @cleanup = @{ $s2->{'cleanup'} || [] };
	like(join(' ', @cleanup), qr/git branch -D agent\/two/,
		'a landed ticket names the branch cleanup, since -d declines a rebased branch');
	ok(grep({ m{^git worktree remove } } @cleanup),
		'and the worktree removal, while the directory is still there');

	my (undef, $stats) = status_stats($f);
	like($stats, qr/waves: 1/, 'the stats count the one wave');

	my $ledger = "$f->{'primary'}/.git/land-queue/land.jsonl";
	my ($wave_line) = grep {
		my $e = eval { JSON::PP->new->decode($_) } || {};
		($e->{'event'} // '') eq 'wave' && ($e->{'result'} // '') eq 'landed';
	} lines($ledger);
	my $wave = eval { JSON::PP->new->decode($wave_line // '') } || {};
	is_deeply($wave->{'tickets'}, [$t1->{'id'}, $t2->{'id'}],
		'the landed wave names the tickets it landed, not null');
};

subtest 'the coordinator refuses a branch that skipped the docs gate' => sub {
	my $f = fixture();
	commit_file($f->{'wt1'}, 'lib/feature.rs', "pub fn feature() {}\n", 'feature: add code');
	my ($c, $o) = enqueue($f, $f->{'wt1'}, '--no-preflight');
	is($c, 0, 'the branch is queued with the preflight skipped') or diag($o);
	my $t = ticket_json($o);

	my ($rc, $out) = coordinator($f, '--train-size', '1', '--jobs', '1');
	is($rc, 0, 'the coordinator drains') or diag($out);
	my (undef, $st) = status($f, '--id', $t->{'id'});
	is($st->{'ticket'}{'state'}, 'refused', 'the ticket is refused');
	is($st->{'ticket'}{'result'}{'reason_class'}, 'docs', 'with the docs class');
	like($st->{'ticket'}{'result'}{'message'}, qr{lib/feature\.rs}, 'naming the changed path');
	like($st->{'ticket'}{'result'}{'message'}, qr{docs/engine\.md}, 'and the doc that names it');
	my (undef, $origin) = git($f->{'primary'}, 'rev-parse', 'origin/main');
	my (undef, $base)   = git($f->{'primary'}, 'rev-parse', 'main');
	is($origin, $base, 'the trunk did not move');

	commit_file($f->{'wt1'}, 'docs/engine.md',
		"Feature code lives in lib/feature.rs (updated).\n", 'engine: note the feature code');
	my ($c2, $o2) = enqueue($f, $f->{'wt1'});
	is($c2, 0, 'after the doc update the branch enqueues') or diag($o2);
	my $t2 = ticket_json($o2);
	my ($rc2, $out2) = coordinator($f, '--train-size', '1', '--jobs', '1');
	is($rc2, 0, 'the second drain runs') or diag($out2);
	my (undef, $st2) = status($f, '--id', $t2->{'id'});
	is($st2->{'ticket'}{'state'}, 'landed', 'and the ticket lands');
};

subtest 'a landing refreshes the coding index from the landed tip' => sub {
	my $f = fixture();
	make_working($f);
	git($f->{'wt1'}, 'checkout', '-B', 'agent/one', 'origin/working');
	# The index is machine-local and this box has one; the stub stands in for the
	# real build so the test can see what the coordinator handed it.
	write_file("$f->{'primary'}/scripts/code_index.pl", $CODE_INDEX_STUB);
	make_path("$f->{'primary'}/run");
	write_file("$f->{'primary'}/run/code_index.db", "index\n");

	commit_file($f->{'wt1'}, 'one.txt', "one\n", 'one: add a branch');
	my ($c, $o) = enqueue($f, $f->{'wt1'}, '--trunk', 'working');
	is($c, 0, 'the branch enqueues against working') or diag($o);

	my ($rc, $out) = coordinator($f, '--trunk', 'working', '--no-apply',
		'--train-size', '1', '--jobs', '1');
	is($rc, 0, 'the working coordinator drains') or diag($out);

	my @calls = lines("$f->{'marker'}/code_index");
	is(scalar @calls, 1, 'the wave refreshed the index once');
	like($calls[0] // '', qr/--build/, 'it built the index');
	like($calls[0] // '', qr/--if-due/, 'asking for the delta only');
	like($calls[0] // '', qr/--repo \S+/, 'against the train worktree');
	like($calls[0] // '', qr/repo_exists=1/,
		'while it still holds the landed tip');
};

subtest 'an assets-only wave skips the restart and marks the move' => sub {
	my $f = fixture();
	commit_file($f->{'wt1'}, 'public/js/app.js', "var app = 2;\n", 'js: restyle the app');
	my ($c, $o) = enqueue($f, $f->{'wt1'});
	is($c, 0, 'the branch enqueues') or diag($o);

	my ($rc, $out) = coordinator($f, '--train-size', '1', '--jobs', '1');
	is($rc, 0, 'the coordinator drains') or diag($out);
	ok(!-e "$f->{'marker'}/restart", 'an assets-only wave did not restart');
	ok(-e "$f->{'marker'}/asset-revision", 'the running workers were marked');
	my (undef, $version) = git($f->{'primary'}, 'show', 'origin/main:VERSION');
	is($version, '0.1.2', 'the version still moved');
};

# --- a red wave splits, and the good branch still lands --------------------

subtest 'a red wave splits and lands the branches that pass' => sub {
	my $f = fixture();
	commit_file($f->{'wt1'}, 'BREAK', "1\n", 'one: break the suite');
	commit_file($f->{'wt2'}, 'two.txt', "two\n", 'two: add another');
	enqueue($f, $f->{'wt1'});
	enqueue($f, $f->{'wt2'});

	my $claims = "$f->{'primary'}/.git/agent-claims";
	make_path($claims);
	for my $row ([ '00000001', $f->{'wt1'} ], [ '00000002', $f->{'wt2'} ]) {
		write_file("$claims/$row->[0].json",
			'{"id":"' . $row->[0] . '","agent":"qa","goal":"red wave","task":"t","worktree":"'
			. $row->[1] . '","paths":[],"started":' . time() . ',"updated":' . time() . "}\n");
	}

	my ($rc, $out) = coordinator($f, '--train-size', '2', '--jobs', '1', '--suite-retries', '0');
	is($rc, 0, 'the coordinator drains') or diag($out);

	my (undef, $two) = git($f->{'primary'}, 'show', 'origin/main:two.txt');
	is($two, 'two', 'the good branch landed');
	my ($bad) = git($f->{'primary'}, 'cat-file', '-e', 'origin/main:BREAK');
	isnt($bad, 0, 'the breaking branch did not');

	my @suite = lines("$f->{'marker'}/suite");
	is(scalar @suite, 3, 'the red wave, then each branch on its own');

	my (undef, $s1) = status($f, '--branch', 'agent/one');
	is($s1->{'ticket'}{'state'}, 'refused', 'the breaking ticket is refused');
	is($s1->{'ticket'}{'result'}{'reason_class'}, 'suite', 'and names the suite');
	like($s1->{'ticket'}{'result'}{'message'}, qr/t\/999-fixture\.t/,
		'the ticket names the test file that failed');
	like($s1->{'ticket'}{'result'}{'message'}, qr/line 7/,
		'and the line inside it');
	my (undef, $s2) = status($f, '--branch', 'agent/two');
	is($s2->{'ticket'}{'state'}, 'landed', 'the good ticket is landed');
	ok(!-f "$claims/00000002.json", 'the landed branch claim is released');
	ok(-f "$claims/00000001.json", 'the refused branch keeps its claim for the fix');
};

subtest 'a refused landing broadcasts an emergency note to running agents' => sub {
	my $f = fixture();
	commit_file($f->{'wt1'}, 'BREAK', "1\n", 'one: break the suite');
	enqueue($f, $f->{'wt1'});

	my ($rc, $out) = coordinator($f, '--train-size', '1', '--jobs', '1',
		'--suite-retries', '0', '--no-restart');
	is($rc, 0, 'the coordinator drains') or diag($out);

	my $mdir = "$f->{'primary'}/.git/agent-claims/messages";
	my @files = -d $mdir ? sort glob("$mdir/*.json") : ();
	is(scalar @files, 1, 'one emergency message was written') or diag($out);
	my $raw = @files ? read_file($files[0]) : '';
	my $m = eval { JSON::PP->new->decode($raw // '') } || {};
	is($m->{'priority'}, 'emergency', 'with emergency priority');
	is($m->{'from'}, 'land_coordinator', 'from the land coordinator');
	is($m->{'to'}, 'all', 'addressed to all agents');
	like($m->{'text'}, qr/agent\/one/, 'it names the refused branch');
	like($m->{'text'}, qr/\(suite\)/, 'and the refusal class');
	like($m->{'text'}, qr/t\/999-fixture\.t/, 'and the reason the suite gave');
};

# --- the retry is targeted at the files that failed ------------------------

subtest 'a first-run failure retries only the failed file and lands' => sub {
	my $f = fixture();
	commit_file($f->{'wt1'}, 'BREAK', "1\n", 'one: break once under load');
	enqueue($f, $f->{'wt1'});

	# The first invocation fails, the targeted retry passes: the tree is fine
	# and the first run lost to load.
	local $ENV{'LAND_SUITE_MODE'} = 'first';
	my ($rc, $out) = coordinator($f, '--train-size', '1', '--jobs', '1', '--no-restart');
	is($rc, 0, 'the coordinator drains') or diag($out);

	my @suite = lines("$f->{'marker'}/suite");
	is(scalar @suite, 2, 'the suite ran twice: the full selection, then the retry');
	my @tests = lines("$f->{'marker'}/tests");
	is(scalar @tests, 2, 'both invocations recorded their test arguments');
	is($tests[0], '<none>', 'the first run was handed no test arguments (the full selection)');
	is($tests[1], 't/999-fixture.t', 'the retry ran only the file that failed');

	my (undef, $one) = git($f->{'primary'}, 'show', 'origin/main:BREAK');
	is($one, '1', 'the ticket lands once the retry passes');
	my (undef, $st) = status($f, '--branch', 'agent/one');
	is($st->{'ticket'}{'state'}, 'landed', 'and the ticket records it');

	my $wave = wave_event($f, 'landed');
	is($wave->{'suite_class'}, 'load', 'the wave classifies the retry as load');
	is_deeply($wave->{'failed_tests'}, ['t/999-fixture.t'],
		'and the event names the file that first failed');
};

subtest 'a repeat failure retries only the named file and refuses' => sub {
	my $f = fixture();
	commit_file($f->{'wt1'}, 'BREAK', "1\n", 'one: break the suite');
	enqueue($f, $f->{'wt1'});

	# The retry fails too: the tree is broken, not the box.
	local $ENV{'LAND_SUITE_MODE'} = 'always';
	my ($rc, $out) = coordinator($f, '--train-size', '1', '--jobs', '1', '--no-restart');
	is($rc, 0, 'the coordinator drains') or diag($out);

	my @suite = lines("$f->{'marker'}/suite");
	is(scalar @suite, 2, 'the initial run and the retry');
	my @tests = lines("$f->{'marker'}/tests");
	is(scalar @tests, 2, 'both invocations recorded their test arguments');
	is($tests[1], 't/999-fixture.t', 'the retry ran only the named file');

	my (undef, $st) = status($f, '--branch', 'agent/one');
	is($st->{'ticket'}{'state'}, 'refused', 'the ticket is refused');
	is($st->{'ticket'}{'result'}{'reason_class'}, 'suite', 'with the suite class');
	like($st->{'ticket'}{'result'}{'message'}, qr/t\/999-fixture\.t/,
		'and names the failed file');

	my $wave = wave_event($f, 'red');
	is($wave->{'suite_class'}, 'deterministic', 'the wave classifies the repeat as deterministic');
	is_deeply($wave->{'failed_tests'}, ['t/999-fixture.t'], 'and keeps the failed file');
};

subtest 'a suite timeout refuses the ticket without a retry' => sub {
	my $f = fixture();
	commit_file($f->{'wt1'}, 'BREAK', "1\n", 'one: break the suite');
	enqueue($f, $f->{'wt1'});

	local $ENV{'LAND_SUITE_MODE'} = 'timeout';
	my ($rc, $out) = coordinator($f, '--train-size', '1', '--jobs', '1',
		'--suite-timeout', '77', '--no-restart');
	is($rc, 0, 'the coordinator drains') or diag($out);

	my @suite = lines("$f->{'marker'}/suite");
	is(scalar @suite, 1, 'the suite ran once; a timeout is not retried');
	my @timeouts = lines("$f->{'marker'}/suite-timeout");
	is($timeouts[0], '77', 'the coordinator forwarded its suite timeout');

	my (undef, $st) = status($f, '--branch', 'agent/one');
	is($st->{'ticket'}{'state'}, 'refused', 'the ticket is refused');
	is($st->{'ticket'}{'result'}{'reason_class'}, 'suite', 'with the suite class');
	like($st->{'ticket'}{'result'}{'message'}, qr/timeout/i, 'and names the timeout');

	my $wave = wave_event($f, 'red');
	is($wave->{'suite_class'}, 'timeout', 'the wave classifies the timeout');
};

subtest 'the wave leases the box while its suite runs' => sub {
	my $f = fixture();
	my $slots = tempdir(CLEANUP => 1);
	commit_file($f->{'wt1'}, 'one.txt', "one\n", 'one: a green branch');
	enqueue($f, $f->{'wt1'});

	local $ENV{'JAWNOS_TEST_SLOTS_DIR'} = $slots;
	my ($rc, $out) = coordinator($f, '--train-size', '1', '--jobs', '1', '--no-restart');
	is($rc, 0, 'the coordinator drains') or diag($out);

	my @lease = lines("$f->{'marker'}/lease");
	ok(@lease, 'the suite recorded its lease view');
	is_deeply([ grep { $_ ne '1' } @lease ], [],
		'the gate lease was live for every suite invocation') or diag(join(',', @lease));
	ok(!-e "$slots/gate.lease", 'the lease is cleared after the drain');
};

# --- one hot-file branch per wave -----------------------------------------

subtest 'two hot-file branches land one wave at a time' => sub {
	my $f = fixture();
	commit_file($f->{'wt1'}, 'perl/language.pl', "# one\n", 'one: hot file');
	commit_file($f->{'wt2'}, 'lib/JawnOS/Manager/Index.pm', "# two\n", 'two: hot file');
	enqueue($f, $f->{'wt1'});
	enqueue($f, $f->{'wt2'});

	my ($rc, $out) = coordinator($f, '--train-size', '2', '--jobs', '1', '--no-restart');
	is($rc, 0, 'the coordinator drains') or diag($out);

	my @suite = lines("$f->{'marker'}/suite");
	is(scalar @suite, 2, 'the hot-file cap made two waves');
	my (undef, $v) = git($f->{'primary'}, 'show', 'origin/main:VERSION');
	is($v, '0.1.3', 'both branches are on the trunk');
};

# --- a re-enqueued branch carries its already-landed commit ----------------

subtest 'a commit already on the trunk does not refuse the rest of the branch' => sub {
	my $f = fixture();
	commit_file($f->{'wt1'}, 'one.txt', "one\n", 'one: first landing');
	my ($e1, $eo1) = enqueue($f, $f->{'wt1'});
	is($e1, 0, 'the first branch enqueues') or diag($eo1);
	my ($c1, $co1) = coordinator($f, '--train-size', '1', '--jobs', '1', '--no-restart');
	is($c1, 0, 'the first ticket drains') or diag($co1);
	my (undef, $first) = git($f->{'primary'}, 'show', 'origin/main:one.txt');
	is($first, 'one', 'the first commit is on the trunk');

	# The branch still holds its original commit (the trunk has the rebased
	# copy), which is what a second commit and re-enqueue looks like.
	commit_file($f->{'wt1'}, 'two.txt', "two\n", 'one: second landing');
	my ($e2, $eo2) = enqueue($f, $f->{'wt1'});
	is($e2, 0, 'the branch re-enqueues with its old commit still in it') or diag($eo2);
	my ($c2, $co2) = coordinator($f, '--train-size', '1', '--jobs', '1', '--no-restart');
	is($c2, 0, 'the coordinator drains rather than refusing an empty patch') or diag($co2);
	my (undef, $second) = git($f->{'primary'}, 'show', 'origin/main:two.txt');
	is($second, 'two', 'the new work landed');
	my (undef, $st) = status($f, '--branch', 'agent/one');
	is($st->{'ticket'}{'state'}, 'landed', 'and the ticket is landed');
	my (undef, $version) = git($f->{'primary'}, 'show', 'origin/main:VERSION');
	is($version, '0.1.3', 'only the second ticket bumped the version');

	# A branch with nothing new at all is not a version-only landing.
	my ($e3, $eo3) = enqueue($f, $f->{'wt1'});
	is($e3, 0, 'the unchanged branch re-enqueues') or diag($eo3);
	my ($c3, $co3) = coordinator($f, '--train-size', '1', '--jobs', '1', '--no-restart');
	is($c3, 0, 'the coordinator drains') or diag($co3);
	my (undef, $st3) = status($f, '--branch', 'agent/one');
	is($st3->{'ticket'}{'result'}{'reason_class'}, 'nothing', 'and says there was nothing left to land');
	my (undef, $version3) = git($f->{'primary'}, 'show', 'origin/main:VERSION');
	is($version3, '0.1.3', 'no version-only commit was pushed');
};

# --- the bounded wait -------------------------------------------------------

subtest 'enqueue can wait for the verdict, bounded' => sub {
	my $f = fixture();
	commit_file($f->{'wt1'}, 'one.txt', "one\n", 'one: add a branch');

	# No coordinator is running, so the ticket cannot reach a verdict. The wait
	# returns 2 and leaves the ticket queued: a timeout is a pause, not a loss.
	my ($rc, $out) = enqueue_wait($f, $f->{'wt1'}, '--timeout', '1');
	is($rc, 2, 'a queued ticket with no coordinator gives no verdict');
	like($out, qr/is still queued after 1 s|waiting up to 1s for the verdict/,
		'the wait is bounded and says so');
	unlike($out, qr/settling the queue/,
		'enqueue does not wait on the coordinator settle; it has no coordinator');
	my (undef, $st) = status($f, '--branch', 'agent/one');
	is($st->{'ticket'}{'state'}, 'queued', 'the ticket is still queued, not lost');

	my ($jrc, $jout) = enqueue_wait($f, $f->{'wt1'}, '--json');
	is($jrc, 2, '--wait and --json are refused');
	like($jout, qr/cannot be combined/i, 'and the reason names the pair');
};

subtest 'enqueue --wait returns the landed verdict' => sub {
	my $f = fixture();
	commit_file($f->{'wt1'}, 'one.txt', "one\n", 'one: add a branch');

	# The coordinator drains in another process while the enqueue waits.
	my $pid = fork();
	die "fork: $!" unless defined $pid;
	if (!$pid) {
		sleep 1;
		coordinator($f, '--train-size', '1', '--jobs', '1', '--no-restart');
		require POSIX;
		POSIX::_exit(0);
	}

	my ($rc, $out) = enqueue_wait($f, $f->{'wt1'}, '--timeout', '60');
	waitpid($pid, 0);
	is($rc, 0, 'the wait returns 0 when the ticket lands') or diag($out);
	like($out, qr/landed/, 'and prints the landed verdict');
	my (undef, $st) = status($f, '--branch', 'agent/one');
	is($st->{'ticket'}{'state'}, 'landed', 'the ticket is landed');
};

# --- the refused board answers without a ticket id -------------------------

subtest 'the refused list answers without a branch id' => sub {
	my $f = fixture();
	commit_file($f->{'wt1'}, 'BREAK', "1\n", 'one: break the suite');
	enqueue($f, $f->{'wt1'});
	my ($rc, $out) = coordinator($f, '--train-size', '1', '--jobs', '1', '--suite-retries', '0', '--no-restart');
	is($rc, 0, 'the coordinator drains') or diag($out);

	my ($lrc, $lj, $lout) = status($f, '--refused', '--check');
	is($lrc, 1, '--check exits 1 when a refusal is waiting') or diag($lout);
	my ($t) = grep { ($_->{'branch'} // '') eq 'agent/one' } @{ $lj->{'tickets'} || [] };
	ok($t, 'the refused ticket is listed without a branch id') or diag($lout);
	is($t->{'state'}, 'refused', 'with its state');
	is($t->{'result'}{'reason_class'}, 'suite', 'and the class a fixer needs');
	is($lj->{'counts'}{'refused'}, 1, 'the summary counts it');

	my ($arc, $aj) = status($f, '--all');
	is($arc, 0, '--all reads the whole queue');
	ok(scalar(grep { ($_->{'state'} // '') eq 'refused' } @{ $aj->{'tickets'} || [] }),
		'and includes the refusal');

	my ($crc, $cj) = status($f, '--refused');
	is($crc, 0, 'the report without --check succeeds');
	ok(ref $cj->{'tickets'} eq 'ARRAY', 'and still carries the list');
};

# --- the warden rescues what the coordinator refused -----------------------

subtest 'the warden rescues a green refused ticket' => sub {
	my $f = fixture();
	commit_file($f->{'wt1'}, 'one.txt', "one\n", 'one: a green branch');
	my ($erc, $eout) = enqueue($f, $f->{'wt1'});
	is($erc, 0, 'the branch enqueues') or diag($eout);
	my $t = ticket_json($eout);

	# Stand in for the coordinator refusing a green branch: the ticket is the
	# warden's input, and this keeps the rescue deterministic.
	my $path = "$f->{'primary'}/.git/land-queue/$t->{'id'}.json";
	my $rec = JSON::PP->new->decode(read_file($path));
	$rec->{'state'} = 'refused';
	$rec->{'result'} = { code => 1, reason_class => 'suite', message => 'fixture: refused for the warden' };
	write_file($path, JSON::PP->new->canonical->encode($rec));

	my ($wrc, $wout) = warden($f);
	is($wrc, 0, 'the warden runs') or diag($wout);
	like($wout, qr/enqueued/, 'it enqueues the rescued branch');
	my (undef, $s1) = status($f, '--branch', 'agent/one');
	is($s1->{'ticket'}{'warden'}{'state'}, 'enqueued', 'the refused ticket records the rescue');
	ok($s1->{'ticket'}{'warden'}{'report'} && -f $s1->{'ticket'}{'warden'}{'report'},
		'the report is written');

	my ($crc, $cout) = coordinator($f, '--train-size', '1', '--jobs', '1', '--no-restart');
	is($crc, 0, 'the rescued ticket drains') or diag($cout);
	my (undef, $one) = git($f->{'primary'}, 'show', 'origin/main:one.txt');
	is($one, 'one', 'the rescued work is on the trunk');
};

subtest 'the warden resumes a resolved conflict' => sub {
	my $f = fixture();
	commit_file($f->{'wt1'}, 'README', "branch\n", 'one: change the readme');
	my ($erc, $eout) = enqueue($f, $f->{'wt1'});
	is($erc, 0, 'the branch enqueues') or diag($eout);
	my $t = ticket_json($eout);

	# Move the trunk under the branch, so the warden's rebase conflicts.
	commit_file($f->{'primary'}, 'README', "trunk\n", 'trunk: change the readme too');
	my ($prc) = git($f->{'primary'}, 'push', 'origin', 'main');
	is($prc, 0, 'the trunk moves');
	refuse_ticket($f, $t);

	my ($wrc, $wout) = warden($f);
	is($wrc, 0, 'the warden runs') or diag($wout);
	like($wout, qr/conflict/, 'it reports the conflict');
	my (undef, $s1) = status($f, '--branch', 'agent/one');
	my $wt = $s1->{'ticket'}{'warden'}{'worktree'};
	ok($wt && -d $wt, 'the conflict worktree is left');

	# The person resolves the marker: keep the branch's text and finish the rebase.
	my ($crc) = git($wt, 'checkout', '--theirs', 'README');
	is($crc, 0, 'the branch side is kept');
	git($wt, 'add', 'README');
	local $ENV{'GIT_EDITOR'} = 'true';
	my ($rrc, $rout) = git($wt, 'rebase', '--continue');
	is($rrc, 0, 'the rebase finishes') or diag($rout);

	my ($wrc2, $wout2) = warden($f);
	is($wrc2, 0, 'the warden resumes') or diag($wout2);
	like($wout2, qr/enqueued/, 'it enqueues the resolved branch');
	my ($crc2, $cout2) = coordinator($f, '--train-size', '1', '--jobs', '1', '--no-restart');
	is($crc2, 0, 'the rescued ticket drains') or diag($cout2);
	my (undef, $readme) = git($f->{'primary'}, 'show', 'origin/main:README');
	is($readme, 'branch', 'the resolved work is on the trunk');
};

subtest 'the warden reports a red ticket and tries it once' => sub {
	my $f = fixture();
	commit_file($f->{'wt1'}, 'BREAK', "1\n", 'one: break the suite');
	enqueue($f, $f->{'wt1'});
	my ($crc, $cout) = coordinator($f, '--train-size', '1', '--jobs', '1', '--suite-retries', '0', '--no-restart');
	is($crc, 0, 'the coordinator drains') or diag($cout);
	my (undef, $s1) = status($f, '--branch', 'agent/one');
	is($s1->{'ticket'}{'state'}, 'refused', 'the red branch is refused');

	my ($wrc, $wout) = warden($f);
	is($wrc, 0, 'the warden runs') or diag($wout);
	like($wout, qr/red/, 'it reports the red suite');
	my (undef, $s1b) = status($f, '--branch', 'agent/one');
	is($s1b->{'ticket'}{'warden'}{'state'}, 'red', 'the ticket records the red attempt');
	ok($s1b->{'ticket'}{'warden'}{'worktree'} && -d $s1b->{'ticket'}{'warden'}{'worktree'},
		'the worktree is left for the fix');
	ok($s1b->{'ticket'}{'warden'}{'report'} && -f $s1b->{'ticket'}{'warden'}{'report'},
		'the report is written');

	my ($wrc2, $wout2) = warden($f);
	is($wrc2, 0, 'the second run is quiet');
	like($wout2, qr/no stranded ticket/, 'it does not retry the same ticket');
};

subtest 'the warden waits for the grace period before rescuing' => sub {
	my $f = fixture();
	commit_file($f->{'wt1'}, 'one.txt', "one\n", 'one: a fresh refusal');
	my ($erc, $eout) = enqueue($f, $f->{'wt1'});
	is($erc, 0, 'the branch enqueues') or diag($eout);
	my $t = ticket_json($eout);
	# refuse_ticket leaves finished_at at 0, so the grace clock reads submitted_at
	# (just now): this is a fresh refusal, not an orphan.
	refuse_ticket($f, $t);

	my ($wrc, $wout) = warden($f, '--grace', '3600');
	is($wrc, 0, 'the warden exits cleanly') or diag($wout);
	like($wout, qr/no stranded ticket/, 'a fresh refusal is left to the agent');
	my (undef, $s0) = status($f, '--branch', 'agent/one');
	ok(!$s0->{'ticket'}{'warden'}, 'no rescue was recorded for the fresh refusal');

	# An hour later the same ticket is an orphan nobody is watching.
	my $path = "$f->{'primary'}/.git/land-queue/$t->{'id'}.json";
	my $rec = JSON::PP->new->decode(read_file($path));
	$rec->{'finished_at'} = time - 7200;
	write_file($path, JSON::PP->new->canonical->encode($rec));

	my ($wrc2, $wout2) = warden($f, '--grace', '3600');
	is($wrc2, 0, 'the warden runs the second time') or diag($wout2);
	like($wout2, qr/enqueued/, 'an orphan past the grace period is rescued');
};

subtest 'the warden stands down while the coordinator drains' => sub {
	my $f = fixture();
	commit_file($f->{'wt1'}, 'one.txt', "one\n", 'one: an old refusal');
	my ($erc, $eout) = enqueue($f, $f->{'wt1'});
	is($erc, 0, 'the branch enqueues') or diag($eout);
	my $t = ticket_json($eout);
	my $path = "$f->{'primary'}/.git/land-queue/$t->{'id'}.json";
	my $rec = JSON::PP->new->decode(read_file($path));
	$rec->{'state'} = 'refused';
	$rec->{'finished_at'} = time - 7200;
	$rec->{'result'} = { code => 1, reason_class => 'suite', message => 'fixture: refused for the warden' };
	write_file($path, JSON::PP->new->canonical->encode($rec));

	# Hold the lock the way a draining coordinator does, then run the warden.
	my $lockpath = "$f->{'primary'}/.git/land-coordinator.lock";
	open(my $held, '>>', $lockpath) or die "open $lockpath: $!";
	flock($held, LOCK_EX | LOCK_NB) or die 'cannot hold the coordinator lock';

	my ($wrc, $wout) = warden($f, '--grace', '3600');

	flock($held, LOCK_UN);
	close $held;

	is($wrc, 0, 'the warden exits cleanly while the coordinator runs') or diag($wout);
	like($wout, qr/standing down/, 'it stands down instead of running a suite');
	my (undef, $s0) = status($f, '--branch', 'agent/one');
	ok(!$s0->{'ticket'}{'warden'}, 'it did not rescue during the drain');
};

# --- working and the promotion to main -------------------------------------

subtest 'the promoter tests working and fast-forwards main' => sub {
	my $f = fixture();
	make_working($f);
	commit_file($f->{'wt1'}, 'working.txt', "working\n", 'working: add a file');
	git($f->{'wt1'}, 'push', 'origin', 'working');

	my ($rc, $out) = promoter($f);
	is($rc, 0, 'the promoter runs') or diag($out);
	like($out, qr/promoted main/, 'it promotes main');
	my (undef, $main) = git($f->{'primary'}, 'rev-parse', 'origin/main');
	my (undef, $work) = git($f->{'primary'}, 'rev-parse', 'origin/working');
	is($main, $work, 'main is the working tip');
	my (undef, $file) = git($f->{'primary'}, 'show', 'origin/main:working.txt');
	is($file, 'working', 'the working work is on main');
	my @restart = lines("$f->{'marker'}/restart");
	ok(@restart && $restart[-1] =~ /promotion/, 'the promotion restarted the app');
};

subtest 'the promoter marks its pushes as already tested' => sub {
	my $f = fixture();
	my $marker = "$f->{'marker'}/push";
	my $hook = "#!/bin/sh\n"
		. '[ "${JAWNOS_SUITE_ALREADY_RUN:-0}" = 1 ] || { echo "not marked as run" >&2; exit 1; }' . "\n"
		. "echo push >> '$marker'\n";
	write_file("$f->{'primary'}/.git-hooks/pre-push", $hook);
	chmod 0755, "$f->{'primary'}/.git-hooks/pre-push" or die "chmod pre-push: $!";
	git($f->{'primary'}, 'add', '.git-hooks/pre-push');
	my ($hcommit) = git($f->{'primary'}, 'commit', '-m', 'test: the hook requires a tested push');
	is($hcommit, 0, 'the strict hook is committed, so the primary stays clean');
	git($f->{'primary'}, 'push', '--no-verify', 'origin', 'main');

	my ($crc, $cout) = promoter($f);
	is($crc, 0, 'the bootstrap push is accepted') or diag($cout);
	my (undef, $created) = git($f->{'primary'}, 'rev-parse', 'origin/working');
	ok(length $created, 'the promoter created working');
	is(scalar(lines($marker)), 1, 'the bootstrap push reached the hook with the suite marked');

	git($f->{'wt1'}, 'fetch', 'origin');
	git($f->{'wt1'}, 'checkout', '-B', 'working', 'origin/working');
	commit_file($f->{'wt1'}, 'working.txt', "working\n", 'working: add a file');
	git($f->{'wt1'}, 'push', '--no-verify', 'origin', 'working');

	my ($prc, $pout) = promoter($f);
	is($prc, 0, 'the promotion push is accepted') or diag($pout);
	like($pout, qr/promoted main/, 'it promotes') or diag($pout);
	is(scalar(lines($marker)), 2, 'the promotion push reached the hook with the suite marked');
};

subtest 'a red working branch does not move main' => sub {
	my $f = fixture();
	make_working($f);
	commit_file($f->{'wt1'}, 'BREAK', "1\n", 'working: break the suite');
	git($f->{'wt1'}, 'push', 'origin', 'working');
	my (undef, $before) = git($f->{'primary'}, 'rev-parse', 'origin/main');

	my ($rc, $out) = promoter($f);
	is($rc, 0, 'the promoter runs') or diag($out);
	like($out, qr/red/, 'it reports the red suite');
	my (undef, $after) = git($f->{'primary'}, 'rev-parse', 'origin/main');
	is($after, $before, 'main did not move');
	my @suite = lines("$f->{'marker'}/suite");
	is(scalar @suite, 2, 'the named failure was retried once, targeted, before refusing');
};

subtest 'a diverged main is refused' => sub {
	my $f = fixture();
	make_working($f);
	commit_file($f->{'wt1'}, 'working.txt', "working\n", 'working: add a file');
	git($f->{'wt1'}, 'push', 'origin', 'working');
	commit_file($f->{'primary'}, 'hotfix.txt', "hotfix\n", 'main: a direct commit');
	git($f->{'primary'}, 'push', 'origin', 'main');

	my ($rc, $out) = promoter($f);
	is($rc, 0, 'the promoter runs') or diag($out);
	like($out, qr/not an ancestor/, 'it names the divergence');
};

subtest 'an untracked file in the primary blocks the apply, never the trunk' => sub {
	my $f = fixture();
	make_working($f);
	commit_file($f->{'wt1'}, 'working.txt', "working\n", 'working: add a file');
	git($f->{'wt1'}, 'push', 'origin', 'working');
	my (undef, $before) = git($f->{'primary'}, 'rev-parse', 'HEAD');
	write_file("$f->{'primary'}/stray,fragment", "");

	my ($rc, $out) = promoter($f);
	is($rc, 0, 'the promoter runs') or diag($out);
	like($out, qr/but the primary checkout did not take it/, 'it reports the apply it refused') or diag($out);
	like($out, qr/stray,fragment/, 'it names the untracked file') or diag($out);
	my (undef, $main) = git($f->{'primary'}, 'rev-parse', 'origin/main');
	my (undef, $work) = git($f->{'primary'}, 'rev-parse', 'origin/working');
	is($main, $work, 'the release branch still moved');
	my (undef, $after) = git($f->{'primary'}, 'rev-parse', 'HEAD');
	is($after, $before, 'the primary checkout stayed where it was');
};

subtest 'an ignored file in the primary does not block the apply' => sub {
	my $f = fixture();
	make_working($f);
	commit_file($f->{'wt1'}, 'working.txt', "working\n", 'working: add a file');
	git($f->{'wt1'}, 'push', 'origin', 'working');
	make_path("$f->{'primary'}/.shots");
	write_file("$f->{'primary'}/.shots/notes.txt", "notes\n");

	my ($rc, $out) = promoter($f);
	is($rc, 0, 'the promoter runs') or diag($out);
	like($out, qr/promoted main/, 'it promotes') or diag($out);
	my (undef, $head) = git($f->{'primary'}, 'rev-parse', 'HEAD');
	my (undef, $work) = git($f->{'primary'}, 'rev-parse', 'origin/working');
	is($head, $work, 'the primary took the fast-forward beside an ignored file');
};

subtest 'the working coordinator moves the tip to testing; the release gate adds the nightly tests' => sub {
	my $f = fixture();
	make_working($f);
	git($f->{'wt1'}, 'checkout', '-B', 'agent/one', 'origin/working');
	commit_file($f->{'wt1'}, 'one.txt', "one\n", 'one: add a branch');
	my ($erc, $eout) = enqueue($f, $f->{'wt1'}, '--trunk', 'working');
	is($erc, 0, 'the branch enqueues against working') or diag($eout);

	my ($crc, $cout) = coordinator($f, '--trunk', 'working', '--no-apply', '--promote-now',
		'--train-size', '1', '--jobs', '1');
	is($crc, 0, 'the working coordinator drains') or diag($cout);
	my (undef, $work) = git($f->{'primary'}, 'show', 'origin/working:one.txt');
	is($work, 'one', 'the work is on working');
	my (undef, $promoted) = git($f->{'primary'}, 'show', 'origin/testing:one.txt');
	is($promoted, 'one', 'the end of the drain moved the candidate to testing');
	my (undef, $head) = git($f->{'primary'}, 'rev-parse', 'HEAD');
	my (undef, $main) = git($f->{'primary'}, 'rev-parse', 'main');
	is($head, $main, 'the primary stays on main, not the candidate');

	my @suite = lines("$f->{'marker'}/suite");
	is(scalar @suite, 2, 'the candidate gate repeats the suite with the nightly tests');
	like($suite[-1], qr/--nightly/, 'the promoter asks for the nightly gates the wave skipped');

	# The release is the second step: it reads the candidate's record and is a
	# fast-forward, so the suite is not repeated.
	my ($prc, $pout) = promoter($f);
	is($prc, 0, 'the release promotes the candidate') or diag($pout);
	like($pout, qr/promoted main/, 'and moves main') or diag($pout);
	my (undef, $released) = git($f->{'primary'}, 'show', 'origin/main:one.txt');
	is($released, 'one', 'main now has the candidate work');
	is(scalar(lines("$f->{'marker'}/suite")), 2, 'the release did not repeat the suite');

	my ($prc2, $pout2) = promoter($f);
	is($prc2, 0, 'a second release run is quiet') or diag($pout2);
	like($pout2, qr/nothing new/, 'main already has the tip');
};

subtest 'a full nightly record is trusted, so the suite is not repeated' => sub {
	my $f = fixture();
	make_working($f);
	git($f->{'wt1'}, 'checkout', '-B', 'agent/one', 'origin/working');
	commit_file($f->{'wt1'}, 'one.txt', "one\n", 'one: add a branch');
	my ($erc, $eout) = enqueue($f, $f->{'wt1'}, '--trunk', 'working');
	is($erc, 0, 'the branch enqueues against working') or diag($eout);

	my ($crc, $cout) = coordinator($f, '--trunk', 'working', '--no-apply', '--train-size', '1', '--jobs', '1');
	is($crc, 0, 'the working coordinator drains') or diag($cout);

	# The shape a nightly full drain would write: the wave's record says the tip
	# passed the nightly gates too, so the promoter may skip the release suite.
	my $path = "$f->{'primary'}/.git/land-queue/tested.json";
	my $rec = JSON::PP->new->decode(read_file($path));
	$rec->{'nightly'} = 1;
	write_file($path, JSON::PP->new->canonical->encode($rec));

	my ($prc, $pout) = promoter($f);
	is($prc, 0, 'the promoter runs') or diag($pout);
	like($pout, qr/full nightly suite; the suite is not repeated/, 'it trusts the nightly-tested tip');
	my @suite = lines("$f->{'marker'}/suite");
	is(scalar @suite, 1, 'the nightly-tested tip is not run twice');
};

subtest 'a hand push to working still gets the full suite' => sub {
	my $f = fixture();
	make_working($f);
	commit_file($f->{'wt1'}, 'hand.txt', "hand\n", 'working: a direct push');
	git($f->{'wt1'}, 'push', 'origin', 'working');

	my ($rc, $out) = promoter($f);
	is($rc, 0, 'the promoter runs') or diag($out);
	like($out, qr/promoted main/, 'it promotes') or diag($out);
	my @suite = lines("$f->{'marker'}/suite");
	is(scalar @suite, 1, 'the tip the queue did not test is gated here');
	like($suite[-1], qr/--nightly/, 'the hand-pushed tip is gated with the nightly tests');
};

subtest 'a scoped working gate is not trusted for the release' => sub {
	my $f = fixture();
	make_path("$f->{'primary'}/t");
	write_file("$f->{'primary'}/t/01-one.t", "# tests-for: one.txt\nuse Test::More;\nok(1);\ndone_testing();\n");
	git($f->{'primary'}, 'add', 't');
	git($f->{'primary'}, 'commit', '-m', 'test: one.txt is claimed');
	git($f->{'primary'}, 'push', 'origin', 'main');
	make_working($f);
	git($f->{'wt1'}, 'checkout', '-B', 'agent/one', 'origin/working');
	commit_file($f->{'wt1'}, 'one.txt', "one\n", 'one: add a branch');
	my ($erc, $eout) = enqueue($f, $f->{'wt1'}, '--trunk', 'working');
	is($erc, 0, 'the branch enqueues') or diag($eout);

	my ($crc, $cout) = coordinator($f, '--trunk', 'working', '--no-apply', '--train-size', '1', '--jobs', '1');
	is($crc, 0, 'the wave lands') or diag($cout);
	my $record = read_file("$f->{'primary'}/.git/land-queue/tested.json");
	like($record, qr/"scope":"paths"/, 'the wave recorded a scoped suite');

	my ($prc, $pout) = promoter($f);
	is($prc, 0, 'the promoter runs') or diag($pout);
	like($pout, qr/release gate runs the scoped suite for 1 test\(s\)/,
		'it names the release gate it runs for a scoped tip') or diag($pout);
	my @suite = lines("$f->{'marker'}/suite");
	is(scalar @suite, 2, 'the release gate ran the suite again, scoped to the delta');
	like($suite[-1], qr/t\/01-one\.t/, 'and it named the test claiming the delta');
	unlike($suite[-1], qr/--nightly/, 'with no nightly gates the delta does not claim');
};

subtest 'a wave runs the tests that claim its files' => sub {
	my $f = fixture();
	make_path("$f->{'primary'}/t");
	write_file("$f->{'primary'}/t/01-one.t", "# tests-for: one.txt\nuse Test::More;\nok(1);\ndone_testing();\n");
	write_file("$f->{'primary'}/t/02-two.t", "# tests-for: two.txt\nuse Test::More;\nok(1);\ndone_testing();\n");
	git($f->{'primary'}, 'add', 't');
	git($f->{'primary'}, 'commit', '-m', 'test: two fixture claims');
	git($f->{'primary'}, 'push', 'origin', 'main');
	make_working($f);
	git($f->{'wt1'}, 'checkout', '-B', 'agent/one', 'origin/working');
	commit_file($f->{'wt1'}, 'one.txt', "one\n", 'one: add a branch');
	my ($erc, $eout) = enqueue($f, $f->{'wt1'}, '--trunk', 'working');
	is($erc, 0, 'the branch enqueues') or diag($eout);

	my ($crc, $cout) = coordinator($f, '--trunk', 'working', '--no-apply', '--train-size', '1', '--jobs', '1');
	is($crc, 0, 'the wave lands') or diag($cout);
	my @suite = lines("$f->{'marker'}/suite");
	is(scalar @suite, 1, 'the suite ran once');
	like($suite[0], qr/t\/01-one\.t/, 'it ran the test that claims the changed file');
	unlike($suite[0], qr/t\/02-two\.t/, 'and not the one that does not');
};

subtest 'a wave no test observes skips the suite' => sub {
	my $f = fixture();
	make_working($f);
	git($f->{'wt1'}, 'checkout', '-B', 'agent/one', 'origin/working');
	commit_file($f->{'wt1'}, 'docs/note.md', "a note\n", 'docs: a note');
	my ($erc, $eout) = enqueue($f, $f->{'wt1'}, '--trunk', 'working');
	is($erc, 0, 'the branch enqueues') or diag($eout);

	my ($crc, $cout) = coordinator($f, '--trunk', 'working', '--no-apply', '--train-size', '1', '--jobs', '1');
	is($crc, 0, 'the wave lands') or diag($cout);
	ok(!-f "$f->{'marker'}/suite", 'the suite did not run');
	my (undef, $note) = git($f->{'primary'}, 'show', 'origin/working:docs/note.md');
	is($note, 'a note', 'the change is on working');
};

# --- enqueue refuses what it cannot land ----------------------------------

subtest 'enqueue refuses dirty, primary, already-merged and full queues' => sub {
	my $f = fixture();

	write_file("$f->{'wt1'}/loose.txt", "uncommitted\n");
	my ($dirty, $dout) = enqueue($f, $f->{'wt1'});
	is($dirty, 1, 'a dirty worktree is refused');
	is(ticket_json($dout)->{'reason_class'}, 'dirty', 'and names the dirt');
	unlink "$f->{'wt1'}/loose.txt";

	my ($primary, $pout) = enqueue($f, $f->{'primary'});
	is($primary, 1, 'the primary checkout cannot enqueue');
	is(ticket_json($pout)->{'reason_class'}, 'primary', 'and says why');

	commit_file($f->{'wt2'}, 'two.txt', "two\n", 'two: add another');
	my ($ok, $oout) = enqueue($f, $f->{'wt2'});
	like($oout, qr/land_status\.pl --branch agent\/two.*keep the worktree/s,
		'a ticket names the verdict and says to keep the worktree');
	is($ok, 0, 'a clean branch enqueues') or diag($oout);
	my $first = ticket_json($oout);

	my ($again, $aout) = enqueue($f, $f->{'wt2'});
	is($again, 0, 're-enqueueing refreshes the snapshot');
	is(ticket_json($aout)->{'id'}, $first->{'id'}, 'and keeps the same ticket');
	is(ticket_json($aout)->{'position'}, 1, 'in the same place');

	commit_file($f->{'wt1'}, 'one.txt', "one\n", 'one: add a branch');
	my ($full, $fout) = enqueue($f, $f->{'wt1'}, '--max-queue', '1');
	is($full, 1, 'a full queue refuses another ticket');
	is(ticket_json($fout)->{'reason_class'}, 'queue_full', 'and says the queue is full');
};

subtest 'enqueue nudges the coordinator so the first wave starts now' => sub {
	my $f = fixture();
	commit_file($f->{'wt1'}, 'one.txt', "one\n", 'one: add a branch');

	# The real unit must never start from a test: a fake sudo on PATH records
	# the nudge without reaching systemctl.
	my $bin = "$f->{'dir'}/bin";
	make_path($bin);
	my $log = "$f->{'dir'}/sudo.log";
	write_file("$bin/sudo", "#!/bin/sh\nprintf '%s\\n' \"\$*\" >> '$log'\nexit 0\n");
	chmod 0755, "$bin/sudo" or die "chmod sudo: $!";

	my $cwd = getcwd();
	# enqueue itself does not read LAND_TEST_DIR; clearing it lets this one test
	# exercise the nudge while every other helper keeps the real unit untouched.
	delete local $ENV{'LAND_TEST_DIR'};
	local $ENV{'PATH'} = "$bin:$ENV{'PATH'}";
	delete local $ENV{'JAWNOS_LAND_NO_KICK'};
	chdir $f->{'wt1'} or die "chdir worktree: $!";
	my ($rc, $out) = sh($^X, 'scripts/land_enqueue.pl', '--json');
	is($rc, 0, 'the branch enqueues') or diag($out);
	is_deeply([ lines($log) ], ['-n systemctl --no-block start jawnos-land-coordinator.service'],
		'and nudges the coordinator without blocking');
	like($out, qr/drains it now/, 'the ticket says the wave starts now');

	unlink $log;
	my ($nrc, $nout) = sh($^X, 'scripts/land_enqueue.pl', '--json', '--no-kick');
	chdir $cwd or die "chdir back: $!";
	is($nrc, 0, 're-enqueueing with --no-kick is fine') or diag($nout);
	ok(!-e $log, '--no-kick leaves the timer as the trigger');
	like($nout, qr/drains it within a minute/, 'and the ticket names the timer');
};

# --- a dead coordinator's running ticket is requeued ----------------------

subtest 'a ticket left running by a dead coordinator is reaped and landed' => sub {
	my $f = fixture();
	commit_file($f->{'wt1'}, 'one.txt', "one\n", 'one: add a branch');
	enqueue($f, $f->{'wt1'});

	my $path = "$f->{'primary'}/.git/land-queue/00000001.json";
	my $t = JSON::PP->new->decode(read_file($path));
	$t->{'state'} = 'running';
	$t->{'pid'} = 0;
	$t->{'started_at'} = time;
	write_file($path, JSON::PP->new->canonical->encode($t));

	my ($rc, $out) = coordinator($f, '--train-size', '1', '--jobs', '1', '--no-restart');
	is($rc, 0, 'the coordinator drains') or diag($out);
	like($out, qr/requeued dead running ticket/, 'it says the dead ticket was reaped');

	my (undef, $s) = status($f, '--branch', 'agent/one');
	is($s->{'ticket'}{'state'}, 'landed', 'the reaped ticket landed');
};

subtest 'a worker enqueues on the authority and the train lands it' => sub {
	my $f = fixture();
	commit_file($f->{'wt1'}, 'one.txt', "one\n", 'one: add a branch');

	my $host = hostname();
	my ($rc, $out) = enqueue($f, $f->{'wt1'}, '--authority', $host);
	is($rc, 0, 'the worker enqueues through the authority') or diag($out);
	my $j = ticket_json($out);
	ok($j->{'id'}, 'the authority returned a ticket');

	my (undef, $st) = status($f, '--id', $j->{'id'});
	is($st->{'ticket'}{'remote'}, 1, 'the ticket is marked remote');
	ok(!length($st->{'ticket'}{'worktree'} // ''), 'and carries no worktree path');

	my $cwd = getcwd();
	chdir $f->{'wt1'} or die "chdir worktree: $!";
	my ($src, $sout) = sh($^X, 'scripts/land_status.pl',
		'--authority', $host, '--id', $j->{'id'}, '--json');
	chdir $cwd or die "chdir back: $!";
	is($src, 0, 'the worker reads the authority queue') or diag($sout);
	my $sj = eval { JSON::PP->new->decode($sout) } || {};
	is($sj->{'ticket'}{'state'}, 'queued', 'and sees the queued ticket');

	my ($crc, $cout) = coordinator($f, '--train-size', '1', '--jobs', '1', '--no-restart');
	is($crc, 0, 'the coordinator drains') or diag($cout);
	my (undef, $done) = status($f, '--id', $j->{'id'});
	is($done->{'ticket'}{'state'}, 'landed', 'the remote ticket landed');
	my (undef, $one) = git($f->{'primary'}, 'show', 'origin/main:one.txt');
	is($one, 'one', 'and its work is on the trunk');
};

subtest 'the authority refuses a foreign commit identity' => sub {
	my $f = fixture();
	write_file("$f->{'wt1'}/one.txt", "one\n");
	git($f->{'wt1'}, 'add', '--', 'one.txt');
	my ($cc, $co) = git($f->{'wt1'}, '-c', 'user.name=Zed', '-c', 'user.email=zed@jawnos.local',
		'commit', '-m', 'one: foreign commit');
	die "foreign commit: $co" if $cc != 0;

	my ($rc, $out) = enqueue($f, $f->{'wt1'}, '--authority', hostname());
	is($rc, 1, 'the authority refuses it');
	is(ticket_json($out)->{'reason_class'}, 'identity', 'and names the identity');
};

subtest 'the warden reads the QA panel switch' => sub {
	my $src = read_file("$real/scripts/land_warden.pl");
	like($src, qr/qa_warden_report/, 'it reads the setting the QA panel saves');
	like($src, qr{/manager/note_save}, 'and files the report through the app note route');
	like($src, qr{X-Requested-With.*XMLHttpRequest}, 'with the house XHR proof the CSRF gate requires');
	like($src, qr{Origin.*=>.*\$live}, 'and the same-origin Origin');
	like($src, qr{Referer.*\$live/manager}, 'and the Referer of the Manager page');
};

subtest 'the systemd units run the coordinator and point the timer at it' => sub {
	my $service = read_file("$real/scripts/systemd/jawnos-land-coordinator.service");
	my $timer   = read_file("$real/scripts/systemd/jawnos-land-coordinator.timer");
	my $wservice = read_file("$real/scripts/systemd/jawnos-land-warden.service");
	my $wtimer   = read_file("$real/scripts/systemd/jawnos-land-warden.timer");
	like($service, qr{^Type=oneshot}m, 'the drain is a oneshot');
	like($service, qr{ExecStart=.*land_coordinator\.pl --train-size 6 --trunk working --no-apply},
		'it runs the coordinator with the wave cap and no fixed job count');
	unlike($service, qr/^ExecStart=.*--jobs/m, 'and leaves the job count to the box budget');
	like($service, qr{^TimeoutStartSec=4h}m, 'a wave may serve several branches');
	like($service, qr{^Environment=JAWNOS_QA_ROOT=}m, 'the unit pins the QA root for the train');
	like($timer, qr{^Unit=jawnos-land-coordinator\.service}m, 'the timer fires the service');
	like($timer, qr{OnUnitInactiveSec=10s}, 'and re-arms ten seconds after the drain ends');
	like($wservice, qr/ExecStart=.*land_warden\.pl --once --max 1 --trunk working/,
		'the warden runs one ticket, sized by the box budget');
	unlike($wservice, qr/^CPUQuota=/m, 'and the unit does not pin a CPU quota');
	unlike($wservice, qr/--jobs/, 'nor a job count');
	like($wtimer, qr/OnUnitActiveSec=15min/, 'the warden timer ticks every fifteen minutes');
	my $pservice = read_file("$real/scripts/systemd/jawnos-land-promote.service");
	my $ptimer   = read_file("$real/scripts/systemd/jawnos-land-promote.timer");
	like($pservice, qr/^ExecStart=.*land_promote\.pl --once --trunk testing --main main --jobs 2 --nice 10$/m,
		'the promoter releases testing');
	like($pservice, qr/--jobs 2 --nice 10/, 'and yields two jobs at lower priority to the landing wave');
	like($ptimer, qr/OnCalendar=Mon 04:00:00/, 'the promotion is the weekly release by default');
	my $tservice = read_file("$real/scripts/systemd/jawnos-land-testing.service");
	my $ttimer   = read_file("$real/scripts/systemd/jawnos-land-testing.timer");
	like($tservice, qr/--trunk working --main testing --no-apply --no-restart/,
		'the testing job gates working and leaves the primary');
	like($tservice, qr/--jobs 2 --nice 10/, 'and yields to the landing wave as well');
	like($ttimer, qr/OnCalendar=\*-\*-\* 05:00:00/, 'the candidate is daily by default, after the weekly release');
	my ($ptime) = $ptimer =~ /OnCalendar=.*?(\d\d:\d\d:\d\d)/;
	my ($ttime) = $ttimer =~ /OnCalendar=.*?(\d\d:\d\d:\d\d)/;
	ok($ptime && $ttime && $ptime lt $ttime,
		'the weekly release runs before the candidate on its day, so main gets yesterday\'s candidate');
	like($service, qr{--trunk working --no-apply}, 'the coordinator lands to working without touching main');
	unlike($service, qr/^ExecStart=.*--promote-now/m, 'a drain does not release by itself');
	unlike($service, qr/^Nice=/m, 'the drain is not nicened below the agents');
	unlike($pservice, qr/^Nice=/m, 'nor is the promoter');
	unlike($wservice, qr/^Nice=/m, 'nor is the warden');
};

subtest 'the suite job count follows the box budget' => sub {
	require "$real/scripts/test_budget.pl";
	require "$real/scripts/land_lib.pl";
	my $jobs = LandQueue::suite_jobs();
	my $capacity = TestBudget::capacity();
	cmp_ok($jobs, '>=', 1, 'never fewer than one job');
	cmp_ok($jobs, '<=', $capacity, 'never more than the test capacity');
	is($jobs, TestBudget::lander_jobs($capacity),
		"it is two thirds of the capacity (capacity=$capacity)");
};

subtest 'the suite failure summary names the test file and line' => sub {
	require "$real/scripts/land_lib.pl";

	my $fork = join("\n",
		't/01-one.t                       FAIL    10 ms',
		'--- t/01-one.t failed',
		'  not ok 3 - the first thing',
		'  #   at t/01-one.t line 42.',
		'  not ok 4 - the second thing',
		'  #   at t/01-one.t line 51.',
		'',
		'--- t/02-two.t failed',
		'  (no output; the child exited 3 before printing TAP)',
		'Result: FAIL (2 test file(s))',
	);
	my $summary = LandQueue::suite_failure_summary($fork);
	like($summary, qr/^the suite failed: /, 'it says the suite failed');
	like($summary, qr{t/01-one\.t: not ok 3 - the first thing \(at t/01-one\.t line 42\) \(\+1 more\)},
		'it names the first assertion and its line, with the count');
	like($summary, qr{t/02-two\.t: .*exited 3 before printing TAP},
		'and a file that died before printing TAP names why');

	# A test killed on the wall clock has a TIMEOUT row and a note, but no `not
	# ok`; the refusal must say it timed out rather than "no assertions".
	my $timeout = join("\n",
		't/04-four.t                    TIMEOUT    600 ms',
		'--- t/04-four.t failed',
		'  (timed out after 600 s; the child was killed)',
		'Result: FAIL (1 test file(s))',
	);
	$summary = LandQueue::suite_failure_summary($timeout);
	like($summary, qr{t/04-four\.t: .*timed out after 600 s},
		'a timeout is reported as the reason');

	# prove has no `--- failed` block; the test's own start line is what keeps
	# a helper's `at` line attributed to the test that called it.
	my $prove = join("\n",
		't/03-three.t .. ',
		'not ok 1 - boom',
		'#   at t/lib/helper.pm line 9.',
		'Result: FAIL',
	);
	$summary = LandQueue::suite_failure_summary($prove);
	like($summary, qr{t/03-three\.t: not ok 1 - boom \(at t/lib/helper\.pm line 9\)},
		'prove attributes a helper line to the test that called it');

	is(LandQueue::suite_failure_summary(''),
		'the suite failed (no output)', 'empty output says so');
};

subtest 'the changelog records landed commits, newest first and without duplicates' => sub {
	require "$real/scripts/land_lib.pl";
	my $d = tempdir(CLEANUP => 1);
	make_path("$d/docs");
	write_file("$d/docs/CHANGELOG.md",
		"# Changelog\n\n## 2026-12-07\n\n- v0.1.1 - base\n");

	my $n = LandQueue::append_changelog($d, [
		{ date => '2026-12-08', subject => 'v0.1.3 - third' },
		{ date => '2026-12-08', subject => 'second' },
		{ date => '2026-12-07', subject => 'older' },
	]);
	is($n, 3, 'three new lines are added');
	my $cl = read_file("$d/docs/CHANGELOG.md");
	like($cl, qr/## 2026-12-08\n\n- v0\.1\.3 - third\n- second\n/,
		'a new day is created above the older one, newest first');
	like($cl, qr/## 2026-12-07\n\n- older\n- v0\.1\.1 - base\n/,
		'an existing day takes the new line above its old one');

	my $again = LandQueue::append_changelog($d, [
		{ date => '2026-12-08', subject => 'v0.1.3 - third' },
		{ date => '2026-12-08', subject => 'second' },
	]);
	is($again, 0, 'a re-land of the same subjects adds nothing');
};

subtest 'every lander asks the runner for the reserved land role' => sub {
	my $lib = read_file("$real/scripts/land_lib.pl");
	like($lib, qr/JAWNOS_TEST_ROLE/, 'the shared helper names the land role');
	like($lib, qr/'--role', 'land'/, 'and the runner flag it hands over when supported');
	for my $name (qw(land_coordinator.pl agent_land.pl land_promote.pl land_warden.pl)) {
		my $src = read_file("$real/scripts/$name");
		like($src, qr/JAWNOS_TEST_ROLE/, "$name sets the land role");
		# The promotion runner takes its priority from --nice (default 0), so the
		# shipped units can yield to the coordinator's wave; the others stay 0.
		my $priority = $name eq 'land_promote.pl'
			? qr/'--nice', \$opt\{'nice'\}/
			: qr/'--nice', '0'/;
		like($src, $priority, "$name leaves its children at the caller's priority");
	}
};

subtest 'a push failure is classified, so a guard is never requeued' => sub {
	require "$real/scripts/land_lib.pl";
	is(LandQueue::push_failure_class(
		" ! [rejected]        main -> main (non-fast-forward)\nerror: failed to push some refs"),
		'trunk', 'a moved trunk is a trunk failure');
	is(LandQueue::push_failure_class(' ! [rejected] main -> main (fetch first)'),
		'trunk', 'fetch first is a trunk failure');
	is(LandQueue::push_failure_class('verify_change: t/587 needs use Probe'),
		'guard', 'verify_change is a guard failure');
	is(LandQueue::push_failure_class('help_audit: a help topic is missing'),
		'guard', 'the help audit is a guard failure');
	is(LandQueue::push_failure_class('remote: pre-push: refused by the hook'),
		'guard', 'a pre-push refusal is a guard failure');
	is(LandQueue::push_failure_class("fatal: unable to access 'https://x': Connection timed out"),
		'network', 'a network failure is not a guard');
	is(LandQueue::push_failure_class('fatal: could not read from remote repository'),
		'network', 'an unreadable remote is a network failure');
	is(LandQueue::push_failure_class('error: something nobody has seen before'),
		'other', 'an unknown failure is other');
};

subtest 'a ticket can be read by id without scanning the queue' => sub {
	require "$real/scripts/land_lib.pl";
	my $d = tempdir(CLEANUP => 1);
	LandQueue::write_ticket($d, {
		id => '00001234', branch => 'agent/x', state => 'queued',
		submitted_at => 1000,
	});
	is(LandQueue::ticket_by_id($d, '00001234')->{'branch'}, 'agent/x',
		'reads the one ticket file');
	ok(!LandQueue::ticket_by_id($d, '00009999'), 'a missing id reads as undef');
	ok(!LandQueue::ticket_by_id($d, '../etc'), 'a non-id reads as undef, never a path');
};

subtest 'state selection reads only the indexed tickets' => sub {
	require "$real/scripts/land_lib.pl";
	my $d = tempdir(CLEANUP => 1);
	LandQueue::write_ticket($d, {
		id => '00002001', branch => 'agent/landed', state => 'landed', submitted_at => 100,
	});
	LandQueue::write_ticket($d, {
		id => '00002002', branch => 'agent/queued-b', state => 'queued', submitted_at => 300,
	});
	LandQueue::write_ticket($d, {
		id => '00002003', branch => 'agent/refused', state => 'refused', submitted_at => 200,
	});
	LandQueue::write_ticket($d, {
		id => '00002004', branch => 'agent/queued-a', state => 'queued', submitted_at => 100,
	});
	my $q = LandQueue::tickets_in_states($d, 'queued');
	is_deeply([ map { $_->{'id'} } @$q ], ['00002004', '00002002'],
		'queued tickets come back in queue order');
	is($q->[0]{'branch'}, 'agent/queued-a', 'with their full ticket fields');
	my $r = LandQueue::tickets_in_states($d, 'refused', 'blocked');
	is_deeply([ map { $_->{'id'} } @$r ], ['00002003'],
		'a terminal state selection reads only its rows');
	is_deeply([ map { $_->{'id'} } @{ LandQueue::tickets_in_states($d, 'queued') } ],
		['00002004', '00002002'], 'the index keeps the selection exact');
	write_file("$d/00002005.json", '{not json');
	is_deeply([ map { $_->{'id'} } @{ LandQueue::tickets_in_states($d, 'queued') } ],
		['00002004', '00002002'], 'an unreadable ticket file is skipped, not fatal');
};

subtest 'a guard refusal is refused once and the drain moves on' => sub {
	my $f = fixture();

	# The hook refuses only a tree carrying GUARD_FAIL, so the second ticket can
	# still land and prove the drain continued instead of requeueing the guard.
	my $hook = "#!/bin/sh\n"
		. "if [ -e GUARD_FAIL ]; then\n"
		. "  echo 'verify_change: fixture guard failure' >&2\n"
		. "  exit 1\n"
		. "fi\n"
		. "exit 0\n";
	write_file("$f->{'primary'}/.git-hooks/pre-push", $hook);
	chmod 0755, "$f->{'primary'}/.git-hooks/pre-push" or die "chmod pre-push: $!";
	git($f->{'primary'}, 'add', '.git-hooks/pre-push');
	my ($hcommit) = git($f->{'primary'}, 'commit', '-m', 'test: the guard fails on GUARD_FAIL');
	is($hcommit, 0, 'the strict hook is committed to the trunk');
	git($f->{'primary'}, 'push', '--no-verify', 'origin', 'main');

	commit_file($f->{'wt1'}, 'GUARD_FAIL', "1\n", 'one: trip the guard');
	commit_file($f->{'wt2'}, 'two.txt', "two\n", 'two: a clean branch');
	enqueue($f, $f->{'wt1'});
	enqueue($f, $f->{'wt2'});

	my ($rc, $out) = coordinator($f, '--train-size', '1', '--jobs', '1',
		'--suite-retries', '0', '--no-restart');
	is($rc, 0, 'the coordinator drains rather than looping on the guard') or diag($out);

	my (undef, $s1) = status($f, '--branch', 'agent/one');
	is($s1->{'ticket'}{'state'}, 'refused', 'the guard ticket is refused, not requeued');
	is($s1->{'ticket'}{'result'}{'reason_class'}, 'guard', 'with the guard class');
	like($s1->{'ticket'}{'result'}{'excerpt'}, qr/verify_change/,
		'and the refusal carries the guard output');
	my (undef, $s2) = status($f, '--branch', 'agent/two');
	is($s2->{'ticket'}{'state'}, 'landed', 'the drain continued to the second ticket');
	my (undef, $two) = git($f->{'primary'}, 'show', 'origin/main:two.txt');
	is($two, 'two', 'and the clean work is on the trunk');
	my @suite = lines("$f->{'marker'}/suite");
	is(scalar @suite, 2, 'the guard was not requeued: one suite per ticket');

	my $ledger = "$f->{'primary'}/.git/land-queue/land.jsonl";
	my ($event) = grep {
		my $e = eval { JSON::PP->new->decode($_) } || {};
		($e->{'event'} // '') eq 'wave' && ($e->{'push_class'} // '') eq 'guard';
	} lines($ledger);
	ok($event, 'the wave event records the guard class');
};

subtest 'a generated index conflict is resolved in the trunk and the source lands' => sub {
	my $f = fixture();

	# The trunk changes the generated index while the branch works.
	make_path("$f->{'primary'}/qa/coding_night");
	write_file("$f->{'primary'}/qa/coding_night/agent-index.md", "trunk index\n");
	git($f->{'primary'}, 'add', '--', 'qa/coding_night/agent-index.md');
	git($f->{'primary'}, 'commit', '-m', 'trunk: generate the agent index');
	git($f->{'primary'}, 'push', 'origin', 'main');

	# The branch edits the same generated file and adds a source file.
	make_path("$f->{'wt1'}/qa/coding_night");
	write_file("$f->{'wt1'}/qa/coding_night/agent-index.md", "branch index\n");
	write_file("$f->{'wt1'}/one.txt", "one\n");
	git($f->{'wt1'}, 'add', '--', 'qa/coding_night/agent-index.md', 'one.txt');
	my ($cc, $co) = git($f->{'wt1'}, 'commit', '-m', 'one: add a source file and the index');
	die "commit: $co" if $cc != 0;

	my ($erc, $eout) = enqueue($f, $f->{'wt1'});
	is($erc, 0, 'the branch enqueues') or diag($eout);
	my ($rc, $out) = coordinator($f, '--train-size', '1', '--jobs', '1', '--no-restart');
	is($rc, 0, 'the coordinator drains') or diag($out);

	my (undef, $one) = git($f->{'primary'}, 'show', 'origin/main:one.txt');
	is($one, 'one', 'the source change landed through the generated conflict');
	my (undef, $index) = git($f->{'primary'}, 'show', 'origin/main:qa/coding_night/agent-index.md');
	is($index, 'trunk index', 'the trunk kept its generated index copy');
	my (undef, $st) = status($f, '--branch', 'agent/one');
	is($st->{'ticket'}{'state'}, 'landed', 'and the ticket is landed');
};

subtest 'a doc conflict keeps both sides and the source lands' => sub {
	my $f = fixture();
	my $base = read_file("$f->{'primary'}/docs/engine.md");

	# The trunk appends to the shared doc while the branch works.
	write_file("$f->{'primary'}/docs/engine.md", $base . "Trunk note.\n");
	git($f->{'primary'}, 'add', '--', 'docs/engine.md');
	git($f->{'primary'}, 'commit', '-m', 'trunk: add a doc note');
	git($f->{'primary'}, 'push', 'origin', 'main');

	# The branch appends to the same doc and adds a source file.
	write_file("$f->{'wt1'}/docs/engine.md", $base . "Branch note.\n");
	write_file("$f->{'wt1'}/one.txt", "one\n");
	git($f->{'wt1'}, 'add', '--', 'docs/engine.md', 'one.txt');
	my ($cc, $co) = git($f->{'wt1'}, 'commit', '-m', 'one: add a doc note and a source file');
	die "commit: $co" if $cc != 0;

	my ($erc, $eout) = enqueue($f, $f->{'wt1'});
	is($erc, 0, 'the branch enqueues through a doc conflict') or diag($eout);
	my ($rc, $out) = coordinator($f, '--train-size', '1', '--jobs', '1', '--no-restart');
	is($rc, 0, 'the coordinator drains') or diag($out);

	my (undef, $one) = git($f->{'primary'}, 'show', 'origin/main:one.txt');
	is($one, 'one', 'the source change landed');
	my (undef, $doc) = git($f->{'primary'}, 'show', 'origin/main:docs/engine.md');
	like($doc, qr/Trunk note\./, 'the trunk doc note is kept');
	like($doc, qr/Branch note\./, 'and the branch doc note is kept');
	unlike($out, qr/DOC-UNION-OVERLAP/, 'append-only doc notes union without an overlap warning');
	unlike($doc, qr/^<<<<<<< /m, 'no conflict markers remain');
	my (undef, $st) = status($f, '--branch', 'agent/one');
	is($st->{'ticket'}{'state'}, 'landed', 'and the ticket is landed');
};

subtest 'overlapping doc rewrites union-merge and are reported for review' => sub {
	my $f = fixture();

	# Trunk rewrites the single shared paragraph in place while the branch works.
	my $trunk_doc = "TRUNK EDIT: the engine feature code lives in lib/feature.rs and the train owns this shared paragraph alpha.\n";
	write_file("$f->{'primary'}/docs/engine.md", $trunk_doc);
	git($f->{'primary'}, 'add', '--', 'docs/engine.md');
	git($f->{'primary'}, 'commit', '-m', 'trunk: rewrite the engine doc paragraph');
	git($f->{'primary'}, 'push', 'origin', 'main');

	# The branch rewrites the SAME paragraph differently and adds a source file.
	my $branch_doc = "BRANCH EDIT: the engine feature code lives in lib/feature.rs and the worktree owns this shared paragraph beta.\n";
	write_file("$f->{'wt1'}/docs/engine.md", $branch_doc);
	write_file("$f->{'wt1'}/one.txt", "one\n");
	git($f->{'wt1'}, 'add', '--', 'docs/engine.md', 'one.txt');
	my ($cc, $co) = git($f->{'wt1'}, 'commit', '-m', 'one: rewrite the same doc paragraph and add a source file');
	die "commit: $co" if $cc != 0;

	my ($erc, $eout) = enqueue($f, $f->{'wt1'});
	is($erc, 0, 'the branch enqueues through an overlapping doc conflict') or diag($eout);
	my ($rc, $out) = coordinator($f, '--train-size', '1', '--jobs', '1', '--no-restart');
	is($rc, 0, 'the coordinator drains') or diag($out);

	my (undef, $one) = git($f->{'primary'}, 'show', 'origin/main:one.txt');
	is($one, 'one', 'the source change landed');
	my (undef, $doc) = git($f->{'primary'}, 'show', 'origin/main:docs/engine.md');
	like($doc, qr/TRUNK EDIT/, 'the trunk paragraph is kept by the union');
	like($doc, qr/BRANCH EDIT/, 'the branch paragraph is kept by the union');
	unlike($doc, qr/^<<<<<<< /m, 'no conflict markers remain');
	like($out, qr/DOC-UNION-OVERLAP/, 'overlapping doc edits are reported to the console/event, not landed silently');
	my (undef, $st) = status($f, '--branch', 'agent/one');
	is($st->{'ticket'}{'state'}, 'landed', 'and the union-merged ticket still lands');
};

subtest 'a conflicting ticket is refused before the train or the suite runs' => sub {
	my $f = fixture();

	# The trunk changes real.txt while the branch changes the same line.
	write_file("$f->{'primary'}/real.txt", "trunk\n");
	git($f->{'primary'}, 'add', '--', 'real.txt');
	git($f->{'primary'}, 'commit', '-m', 'trunk: change real.txt');
	git($f->{'primary'}, 'push', 'origin', 'main');

	commit_file($f->{'wt1'}, 'real.txt', "branch\n", 'one: change real.txt');
	my ($erc, $eout) = enqueue($f, $f->{'wt1'}, '--no-preflight');
	is($erc, 0, 'the branch enqueues (preflight bypassed)') or diag($eout);

	my ($rc, $out) = coordinator($f, '--train-size', '1', '--jobs', '1', '--no-restart');
	is($rc, 0, 'the coordinator drains') or diag($out);
	my @suite = lines("$f->{'marker'}/suite");
	is(scalar @suite, 0, 'the suite never ran for a branch that needs a rebase');
	my (undef, $st) = status($f, '--branch', 'agent/one');
	is($st->{'ticket'}{'state'}, 'refused', 'the ticket is refused');
	is($st->{'ticket'}{'result'}{'reason_class'}, 'rebase', 'with the rebase class');
	like($st->{'ticket'}{'result'}{'message'}, qr/conflicts with the train \(real\.txt\)/,
		'and names the conflicting file');
};

subtest '--coalesce 0 parses and leaves the drain immediate' => sub {
	my $f = fixture();
	commit_file($f->{'wt1'}, 'one.txt', "one\n", 'one: add a branch');
	enqueue($f, $f->{'wt1'});

	my ($rc, $out) = coordinator($f, '--coalesce', '0', '--train-size', '1', '--jobs', '1',
		'--no-restart');
	is($rc, 0, 'the coordinator accepts --coalesce 0') or diag($out);
	unlike($out, qr/settling the queue/, 'it did not pause for more tickets');
	my (undef, $st) = status($f, '--branch', 'agent/one');
	is($st->{'ticket'}{'state'}, 'landed', 'and the ticket still lands');
};

# --- the settle is adaptive, not a fixed pause ------------------------------

subtest 'a lone ticket with a fresh timestamp waits about the quiet window' => sub {
	my $f = fixture();
	commit_file($f->{'wt1'}, 'one.txt', "one\n", 'one: add a branch');
	my ($erc, $eout) = enqueue($f, $f->{'wt1'});
	is($erc, 0, 'the branch enqueues') or diag($eout);

	# Stamp it fresh as a float so the wait does not race the integer second.
	set_submitted($f, ticket_json($eout)->{'id'}, Time::HiRes::time());

	my $start = Time::HiRes::time();
	my ($rc, $out) = coordinator($f, '--coalesce', '5', '--coalesce-quiet', '1',
		'--train-size', '1', '--jobs', '1', '--no-restart');
	my $elapsed = Time::HiRes::time() - $start;
	is($rc, 0, 'the coordinator drains') or diag($out);
	like($out, qr/settling the queue for up to 5 s \(quiet 1 s\)/,
		'it logs the settle window');
	is(scalar(() = $out =~ /settling the queue/g), 1, 'exactly once per drain');
	cmp_ok($elapsed, '>=', 0.8, 'a fresh lone ticket waits about the quiet window');
	cmp_ok($elapsed, '<', 3, 'and the wait is bounded');
	my (undef, $st) = status($f, '--branch', 'agent/one');
	is($st->{'ticket'}{'state'}, 'landed', 'the ticket still lands');
};

subtest 'an old queued ticket starts immediately despite the coalesce cap' => sub {
	my $f = fixture();
	commit_file($f->{'wt1'}, 'one.txt', "one\n", 'one: add a branch');
	my ($erc, $eout) = enqueue($f, $f->{'wt1'});
	is($erc, 0, 'the branch enqueues') or diag($eout);

	# A ticket that has waited 100 s is already settled: no quiet window to add.
	set_submitted($f, ticket_json($eout)->{'id'}, time - 100);

	my $start = Time::HiRes::time();
	my ($rc, $out) = coordinator($f, '--coalesce', '5', '--coalesce-quiet', '2',
		'--train-size', '1', '--jobs', '1', '--no-restart');
	my $elapsed = Time::HiRes::time() - $start;
	is($rc, 0, 'the coordinator drains') or diag($out);
	cmp_ok($elapsed, '<', 1.5, 'an old ticket does not wait the two-second quiet window');
	my (undef, $st) = status($f, '--branch', 'agent/one');
	is($st->{'ticket'}{'state'}, 'landed', 'and it lands');
};

subtest 'two tickets settle on the later arrival and share one wave' => sub {
	my $f = fixture();
	commit_file($f->{'wt1'}, 'one.txt', "one\n", 'one: add a branch');
	commit_file($f->{'wt2'}, 'two.txt', "two\n", 'two: add another');
	my (undef, $o1) = enqueue($f, $f->{'wt1'});
	Time::HiRes::sleep(0.5);
	my (undef, $o2) = enqueue($f, $f->{'wt2'});

	# The older ticket is five seconds old; only the later arrival should hold
	# the wave open. Waiting on the older one is the failure this catches.
	my $now = Time::HiRes::time();
	set_submitted($f, ticket_json($o1)->{'id'}, $now - 5);
	set_submitted($f, ticket_json($o2)->{'id'}, $now);

	my $start = Time::HiRes::time();
	my ($rc, $out) = coordinator($f, '--coalesce', '5', '--coalesce-quiet', '1',
		'--train-size', '2', '--jobs', '1', '--no-restart');
	my $elapsed = Time::HiRes::time() - $start;
	is($rc, 0, 'the coordinator drains') or diag($out);
	cmp_ok($elapsed, '>=', 0.7, 'the settle waited on the later arrival');
	cmp_ok($elapsed, '<', 3, 'and the wait is bounded');
	my $wave = wave_event($f, 'landed');
	is($wave->{'size'}, 2, 'both tickets land in one wave');
	my @suite = lines("$f->{'marker'}/suite");
	is(scalar @suite, 1, 'the shared wave ran the suite once');
};

subtest 'the settle runs before every wave, not once per drain' => sub {
	my $f = fixture();
	commit_file($f->{'wt1'}, 'one.txt', "one\n", 'one: add a branch');
	commit_file($f->{'wt2'}, 'two.txt', "two\n", 'two: add another');
	my (undef, $o1) = enqueue($f, $f->{'wt1'});
	my (undef, $o2) = enqueue($f, $f->{'wt2'});

	# Ticket one is fresh; ticket two's clock is a few seconds ahead, so the
	# second wave's settle has something to wait on even after wave one ran.
	my $now = Time::HiRes::time();
	set_submitted($f, ticket_json($o1)->{'id'}, $now);
	set_submitted($f, ticket_json($o2)->{'id'}, $now + 2.5);

	my ($rc, $out) = coordinator($f, '--coalesce', '6', '--coalesce-quiet', '1',
		'--train-size', '1', '--jobs', '1', '--no-restart');
	is($rc, 0, 'the coordinator drains') or diag($out);
	is(scalar(() = $out =~ /settling the queue/g), 2,
		'one settle per wave in a single drain');
	my (undef, $s1) = status($f, '--branch', 'agent/one');
	my (undef, $s2) = status($f, '--branch', 'agent/two');
	is($s1->{'ticket'}{'state'}, 'landed', 'the first ticket lands');
	is($s2->{'ticket'}{'state'}, 'landed', 'and so does the second');
};

subtest 'the lander stamp notices a lander file changing under a drain' => sub {
	require "$real/scripts/land_lib.pl";
	my $dir = tempdir(CLEANUP => 1);
	my $lander = "$dir/land_coordinator.pl";
	write_file($lander, "# v1\n");
	my $stamp = LandQueue::lander_stamp($lander);
	ok(!LandQueue::lander_changed($stamp, $lander), 'unchanged at stamp time');
	write_file($lander, "# v2, a longer lander\n");
	utime(time + 5, time + 5, $lander);
	ok(LandQueue::lander_changed($stamp, $lander),
		'a rewritten lander file reads as changed, so the drain exits');
	ok(LandQueue::lander_changed($stamp, "$dir/no-such.pl"),
		'and a vanished lander file reads as changed too');
};

# --- a failed push is retried without paying for the suite again -----------

subtest 'a network blip re-pushes the same HEAD without a second suite' => sub {
	my $f = fixture();
	my $count = "$f->{'marker'}/push-count";
	commit_file($f->{'wt1'}, 'one.txt', "one\n", 'one: add a branch');

	my $hook = "#!/bin/sh\n"
		. "echo x >> $count\n"
		. "if [ ! -e $count.once ]; then\n"
		. "  : > $count.once\n"
		. "  echo 'fatal: could not read from remote repository' >&2\n"
		. "  exit 1\n"
		. "fi\n"
		. "exit 0\n";
	install_hook($f, $hook, 'test: the network fails once');

	my ($erc, $eout) = enqueue($f, $f->{'wt1'});
	is($erc, 0, 'the branch enqueues') or diag($eout);

	local $ENV{'JAWNOS_LAND_RETRY_SCALE'} = 0;
	my ($rc, $out) = coordinator($f, '--train-size', '1', '--jobs', '1', '--no-restart');
	is($rc, 0, 'the coordinator drains') or diag($out);

	my @suite = lines("$f->{'marker'}/suite");
	is(scalar @suite, 1, 'the suite ran once: the retry reused the tested tree');
	is(scalar(lines($count)), 2, 'the push ran twice: the failure and the retry');
	my (undef, $st) = status($f, '--branch', 'agent/one');
	is($st->{'ticket'}{'state'}, 'landed', 'the ticket landed on the retry');
	my $rec = JSON::PP->new->decode(read_file("$f->{'primary'}/.git/land-queue/tested.json"));
	ok(!$rec->{'reused'}, 'a network retry did not mark the suite reused');
};

subtest 'a disjoint trunk move reuses the tested tree and records reused' => sub {
	my $f = fixture();
	my $count = "$f->{'marker'}/push-count";
	my $moved = "$f->{'marker'}/trunk-moved";
	commit_file($f->{'wt1'}, 'one.txt', "one\n", 'one: add a branch');

	# The first push moves the trunk with an unrelated file and loses the race;
	# the second push is the coordinator's, against the moved trunk.
	my $hook = "#!/bin/sh\n"
		. "echo x >> $count\n"
		. "if [ ! -e $moved ]; then\n"
		. "  : > $moved\n"
		. "  git push --no-verify origin refs/heads/main:refs/heads/main >/dev/null 2>&1\n"
		. "  echo ' ! [rejected]        main -> main (non-fast-forward)' >&2\n"
		. "  exit 1\n"
		. "fi\n"
		. "exit 0\n";
	install_hook($f, $hook, 'test: the trunk moves on the first push');
	commit_file($f->{'primary'}, 'docs/note.md', "note\n", 'trunk: an unrelated move');

	my ($erc, $eout) = enqueue($f, $f->{'wt1'});
	is($erc, 0, 'the branch enqueues') or diag($eout);

	local $ENV{'JAWNOS_LAND_RETRY_SCALE'} = 0;
	my ($rc, $out) = coordinator($f, '--train-size', '1', '--jobs', '1', '--no-restart');
	is($rc, 0, 'the coordinator drains') or diag($out);

	my @suite = lines("$f->{'marker'}/suite");
	is(scalar @suite, 1, 'the disjoint move kept the tested tree: the suite ran once');
	is(scalar(lines($count)), 2, 'the push failed once and then succeeded');
	my $wave = wave_event($f, 'landed');
	is($wave->{'suite_class'}, 'reused', 'the landed wave records the reused suite');
	is($wave->{'suite_reused'}, 1, 'and its reuse flag');
	my $rec = JSON::PP->new->decode(read_file("$f->{'primary'}/.git/land-queue/tested.json"));
	is($rec->{'reused'}, 1, 'tested.json records the reuse');
	my (undef, $st) = status($f, '--branch', 'agent/one');
	is($st->{'ticket'}{'state'}, 'landed', 'the ticket landed');
	my (undef, $one) = git($f->{'primary'}, 'show', 'origin/main:one.txt');
	is($one, 'one', 'its work is on the trunk');
};

subtest 'a trunk move touching a tested path requeues and re-runs the suite' => sub {
	my $f = fixture();
	my $count = "$f->{'marker'}/push-count";
	my $moved = "$f->{'marker'}/trunk-moved";

	# A base file with two regions, so each side can change the same path cleanly.
	write_file("$f->{'primary'}/one.txt", "a\nb\nc\n");
	git($f->{'primary'}, 'add', '--', 'one.txt');
	git($f->{'primary'}, 'commit', '-m', 'base: add a file');
	git($f->{'primary'}, 'push', 'origin', 'main');
	git($f->{'wt1'}, 'fetch', 'origin');
	git($f->{'wt1'}, 'checkout', '-B', 'agent/one', 'origin/main');
	commit_file($f->{'wt1'}, 'one.txt', "A\nb\nc\n", 'one: change the first line');

	my $hook = "#!/bin/sh\n"
		. "echo x >> $count\n"
		. "if [ ! -e $moved ]; then\n"
		. "  : > $moved\n"
		. "  git push --no-verify origin refs/heads/main:refs/heads/main >/dev/null 2>&1\n"
		. "  echo ' ! [rejected]        main -> main (non-fast-forward)' >&2\n"
		. "  exit 1\n"
		. "fi\n"
		. "exit 0\n";
	install_hook($f, $hook, 'test: the trunk moves on the first push');
	# The trunk changes the other region of the file the wave touched.
	commit_file($f->{'primary'}, 'one.txt', "a\nb\nC\n", 'trunk: change the third line');

	my ($erc, $eout) = enqueue($f, $f->{'wt1'});
	is($erc, 0, 'the branch enqueues') or diag($eout);

	local $ENV{'JAWNOS_LAND_RETRY_SCALE'} = 0;
	my ($rc, $out) = coordinator($f, '--train-size', '1', '--jobs', '1', '--no-restart');
	is($rc, 0, 'the coordinator drains') or diag($out);

	like($out, qr/requeued to re-run the suite/, 'the overlap requeued instead of reusing');
	my @suite = lines("$f->{'marker'}/suite");
	is(scalar @suite, 2, 'the retry ran the suite again');

	# The requeue shows as a trunk push_rejected wave; the coordinator's own
	# result for that wave is the retry it runs next.
	my $ledger = "$f->{'primary'}/.git/land-queue/land.jsonl";
	my ($retry) = grep {
		my $e = eval { JSON::PP->new->decode($_) } || {};
		($e->{'event'} // '') eq 'wave' && ($e->{'push_class'} // '') eq 'trunk';
	} lines($ledger);
	ok($retry, 'the wave event records the trunk retry');
	my $wave = wave_event($f, 'landed');
	isnt($wave->{'suite_class'}, 'reused', 'the landed wave did not reuse the stale suite');
	my (undef, $st) = status($f, '--branch', 'agent/one');
	is($st->{'ticket'}{'state'}, 'landed', 'the ticket landed after the retry');
	is($st->{'ticket'}{'push_retries'}, 1, 'the ticket recorded its trunk retry');
};

subtest '--no-reuse-tested-tree requeues even a disjoint trunk move' => sub {
	my $f = fixture();
	my $count = "$f->{'marker'}/push-count";
	my $moved = "$f->{'marker'}/trunk-moved";
	commit_file($f->{'wt1'}, 'one.txt', "one\n", 'one: add a branch');

	my $hook = "#!/bin/sh\n"
		. "echo x >> $count\n"
		. "if [ ! -e $moved ]; then\n"
		. "  : > $moved\n"
		. "  git push --no-verify origin refs/heads/main:refs/heads/main >/dev/null 2>&1\n"
		. "  echo ' ! [rejected]        main -> main (non-fast-forward)' >&2\n"
		. "  exit 1\n"
		. "fi\n"
		. "exit 0\n";
	install_hook($f, $hook, 'test: the trunk moves on the first push');
	commit_file($f->{'primary'}, 'docs/note.md', "note\n", 'trunk: an unrelated move');

	my ($erc, $eout) = enqueue($f, $f->{'wt1'});
	is($erc, 0, 'the branch enqueues') or diag($eout);

	local $ENV{'JAWNOS_LAND_RETRY_SCALE'} = 0;
	my ($rc, $out) = coordinator($f, '--no-reuse-tested-tree', '--train-size', '1',
		'--jobs', '1', '--no-restart');
	is($rc, 0, 'the coordinator drains') or diag($out);

	like($out, qr/--no-reuse-tested-tree is set/, 'the opt-out names itself');
	like($out, qr/requeued to re-run the suite/, 'and requeues');
	my @suite = lines("$f->{'marker'}/suite");
	is(scalar @suite, 2, 'the suite ran again rather than reusing');
	my $rec = JSON::PP->new->decode(read_file("$f->{'primary'}/.git/land-queue/tested.json"));
	ok(!$rec->{'reused'}, 'the final landing did not record a reuse');
	my $wave = wave_event($f, 'landed');
	isnt($wave->{'suite_class'}, 'reused', 'the landed wave did not reuse the suite');
	my (undef, $st) = status($f, '--branch', 'agent/one');
	is($st->{'ticket'}{'state'}, 'landed', 'the ticket landed after the requeue');
};

subtest 'a network that never recovers refuses the ticket as blocked after three attempts' => sub {
	my $f = fixture();
	my $count = "$f->{'marker'}/push-count";
	commit_file($f->{'wt1'}, 'one.txt', "one\n", 'one: add a branch');

	my $hook = "#!/bin/sh\n"
		. "echo x >> $count\n"
		. "echo 'fatal: could not read from remote repository' >&2\n"
		. "exit 1\n";
	install_hook($f, $hook, 'test: the network never recovers');

	my ($erc, $eout) = enqueue($f, $f->{'wt1'});
	is($erc, 0, 'the branch enqueues') or diag($eout);

	local $ENV{'JAWNOS_LAND_RETRY_SCALE'} = 0;
	my ($rc, $out) = coordinator($f, '--train-size', '1', '--jobs', '1', '--no-restart');
	is($rc, 0, 'the coordinator drains') or diag($out);

	is(scalar(lines($count)), 3, 'the push was attempted three times');
	my @suite = lines("$f->{'marker'}/suite");
	is(scalar @suite, 1, 'the suite ran once across the retries');
	my (undef, $st) = status($f, '--branch', 'agent/one');
	is($st->{'ticket'}{'state'}, 'refused', 'the ticket is refused');
	is($st->{'ticket'}{'result'}{'reason_class'}, 'blocked', 'as blocked, not a transient failure');
	like($st->{'ticket'}{'result'}{'message'}, qr/after 3 attempts/,
		'and names the attempt count');
};

subtest 'a trunk that never fast-forwards refuses the ticket as blocked after two retries' => sub {
	my $f = fixture();
	my $count = "$f->{'marker'}/push-count";
	commit_file($f->{'wt1'}, 'one.txt', "one\n", 'one: add a branch');

	my $hook = "#!/bin/sh\n"
		. "echo x >> $count\n"
		. "echo ' ! [rejected]        main -> main (non-fast-forward)' >&2\n"
		. "exit 1\n";
	install_hook($f, $hook, 'test: the trunk never fast-forwards');

	my ($erc, $eout) = enqueue($f, $f->{'wt1'});
	is($erc, 0, 'the branch enqueues') or diag($eout);

	local $ENV{'JAWNOS_LAND_RETRY_SCALE'} = 0;
	my ($rc, $out) = coordinator($f, '--train-size', '1', '--jobs', '1', '--no-restart');
	is($rc, 0, 'the coordinator drains') or diag($out);

	is(scalar(lines($count)), 3, 'the initial push and its two retries');
	my @suite = lines("$f->{'marker'}/suite");
	is(scalar @suite, 1, 'the suite ran once across the retries');
	my (undef, $st) = status($f, '--branch', 'agent/one');
	is($st->{'ticket'}{'state'}, 'refused', 'the ticket is refused');
	is($st->{'ticket'}{'result'}{'reason_class'}, 'blocked', 'as blocked');
	is($st->{'ticket'}{'push_retries'}, 2, 'the ticket spent its two trunk retries');
	like($st->{'ticket'}{'result'}{'message'}, qr/kept moving/,
		'and the message names the moving trunk');
};

# --- live progress stamps --------------------------------------------------
# The coordinator stamps each wave stage onto its running tickets so the
# Plat -> QA panel shows real progress; a reaped ticket's stale phase is
# cleared with the rest of its dead attempt.
subtest 'stamp_phase writes progress to running tickets only, and reap clears it' => sub {
	require "$real/scripts/land_lib.pl";
	my $dir = tempdir(CLEANUP => 1);
	my %base = (branch => 'agent/x', sha => 'abc', base => 'def', submitted_at => 1000);
	my $run = { %base, id => '00000001', state => 'running', pid => $$,
		attempts => 2, started_at => 1100, result => { phase => 'integrating' } };
	my $queued = { %base, id => '00000002', state => 'queued', pid => 0,
		attempts => 0, result => {} };
	LandQueue::write_ticket($dir, $run);
	LandQueue::write_ticket($dir, $queued);

	LandQueue::stamp_phase($dir, [$run, $queued], 'suite', scope => 'full', tests => 42);
	my $after = LandQueue::read_ticket("$dir/00000001.json");
	is($after->{'result'}{'phase'}, 'suite', 'the running ticket carries the suite phase');
	is($after->{'result'}{'scope'}, 'full', 'and the scope');
	is($after->{'result'}{'tests'}, 42, 'and the test count');
	my $after_q = LandQueue::read_ticket("$dir/00000002.json");
	is_deeply($after_q->{'result'}, {}, 'a queued ticket is not stamped');

	my $kid = fork();
	die "fork: $!" unless defined $kid;
	if (!$kid) { exit 0; }
	waitpid($kid, 0);
	my $dead = { %base, id => '00000003', state => 'running', pid => $kid,
		attempts => 1, started_at => 1100, result => { phase => 'suite', scope => 'full' } };
	LandQueue::write_ticket($dir, $dead);
	my @reaped = LandQueue::reap($dir);
	ok((grep { $_ eq '00000003' } @reaped), 'the dead running ticket is reaped');
	ok(!(grep { $_ eq '00000001' } @reaped), 'the live running ticket is left alone');
	my $reaped = LandQueue::read_ticket("$dir/00000003.json");
	is($reaped->{'state'}, 'queued', 'the reaped ticket is queued again');
	is_deeply($reaped->{'result'}, {}, 'and its stale phase is cleared');
};

# --- claim-board jobs named by a commit trailer ----------------------------
subtest 'the trailer block and a trailing inline Jawn-Job marker name a job' => sub {
	require "$real/scripts/land_lib.pl";
	my $d = tempdir(CLEANUP => 1);
	sh('git', 'init', '-q', '-b', 'main', $d);
	git($d, 'config', 'user.email', '[[EMAIL_779ABC7E]]');
	git($d, 'config', 'user.name',  'job trailer test');
	write_file("$d/a.txt", "a\n");
	git($d, 'add', '.');
	git($d, 'commit', '-q', '-m', 'base');
	my (undef, $base) = git($d, 'rev-parse', 'HEAD');
	write_file("$d/b.txt", "b\n");
	git($d, 'add', '.');
	git($d, 'commit', '-q', '-m', "first\n\nWe mention Jawn-Job: 00000009 in prose.\n\nMore prose here.");
	write_file("$d/c.txt", "c\n");
	git($d, 'add', '.');
	git($d, 'commit', '-q', '-m', "second\n\nJawn-Job: 42");
	my (undef, $tip) = git($d, 'rev-parse', 'HEAD');
	is_deeply([ LandQueue::commit_jobs($d, $base, $tip) ], ['00000042'],
		'only the trailer block names a job, padded to the board id');
	is_deeply([ LandQueue::parse_job_ids('00000042', '42, 7', '7') ], ['00000042', '00000007'],
		'parse_job_ids pads and dedupes');

	write_file("$d/d.txt", "d\n");
	git($d, 'add', '.');
	git($d, 'commit', '-q', '-m', 'third: a collapsed one-line message Jawn-Job: 43');
	write_file("$d/e.txt", "e\n");
	git($d, 'add', '.');
	git($d, 'commit', '-q', '-m', 'fourth (Jawn-Job: 44)');
	write_file("$d/f.txt", "f\n");
	git($d, 'add', '.');
	git($d, 'commit', '-q', '-m', "fifth\n\nProse mentioning Jawn-Job: 45 mid-line is not a mark.");
	my (undef, $tip2) = git($d, 'rev-parse', 'HEAD');
	is_deeply([ LandQueue::commit_jobs($d, $base, $tip2) ],
		['00000044', '00000043', '00000042'],
		'an inline trailing marker and a parenthesised subject marker name their jobs; prose does not');
};

subtest 'a landed branch completes the job its commit marked' => sub {
	my $f = fixture();
	my $jdir = "$f->{'primary'}/.git/agent-claims/jobs";
	my $cwd = getcwd();
	chdir $f->{'primary'} or die "chdir primary: $!";
	my ($prc, $pout) = sh($^X, 'scripts/agent_jobs.pl', 'post', '--json',
		'--title', 'marked job', '--agent', 'agent-a');
	chdir $cwd or die "chdir back: $!";
	is($prc, 0, 'the fixture posts a job') or diag($pout);
	my ($jr) = $pout =~ /(\{.*\})/s;
	my $jid = (eval { JSON::PP->new->decode($jr // '') } || {})->{'job'}{'id'};
	is($jid, '00000001', 'the job id is the board id');

	write_file("$f->{'wt1'}/one.txt", "one\n");
	git($f->{'wt1'}, 'add', '--', 'one.txt');
	my ($mrc, $mout) = git($f->{'wt1'}, 'commit', '-m',
		"one: finish the job\n\nJawn-Job: $jid");
	is($mrc, 0, 'the marking commit is made') or diag($mout);
	commit_file($f->{'wt2'}, 'two.txt', "two\n", 'two: a partial branch');

	my ($c1, $o1) = enqueue($f, $f->{'wt1'});
	is($c1, 0, 'the marking branch enqueues') or diag($o1);
	my $t1 = ticket_json($o1);
	is_deeply($t1->{'jobs'}, [$jid], 'the ticket records the job the trailer named');
	my ($c2, $o2) = enqueue($f, $f->{'wt2'});
	is($c2, 0, 'the partial branch enqueues') or diag($o2);
	is_deeply(ticket_json($o2)->{'jobs'}, [], 'a partial branch records no job');

	my ($drc, $dout) = coordinator($f, '--train-size', '1', '--jobs', '1', '--no-restart');
	is($drc, 0, 'the coordinator drains') or diag($dout);
	my (undef, $st1) = status($f, '--id', $t1->{'id'});
	is($st1->{'ticket'}{'state'}, 'landed', 'the marking ticket landed');
	my @jres = @{ $st1->{'ticket'}{'result'}{'jobs'} || [] };
	is($jres[0]{'id'}, $jid, 'the landed ticket records the job result');
	ok($jres[0]{'ok'}, 'and the job completed');
	my $job_file = "$jdir/$jid.json";
	ok(-f $job_file, 'the job file is on the board');
	my $job = eval { JSON::PP->new->decode(scalar read_file($job_file)) } || {};
	is($job->{'status'}, 'done', 'the landed job is done');
	is($job->{'completed_by'}, 'land', 'completed by the lander');
};

subtest 'a job named only on the ticket still lands when the board lacks it' => sub {
	my $f = fixture();
	commit_file($f->{'wt1'}, 'one.txt', "one\n", 'one: a branch');
	my ($c1, $o1) = enqueue($f, $f->{'wt1'}, '--job', '99999999');
	is($c1, 0, 'the branch enqueues with an explicit job') or diag($o1);
	my $t = ticket_json($o1);
	is_deeply($t->{'jobs'}, ['99999999'], 'the ticket carries the --job id');
	my ($drc, $dout) = coordinator($f, '--train-size', '1', '--jobs', '1', '--no-restart');
	is($drc, 0, 'the coordinator drains') or diag($dout);
	my (undef, $st) = status($f, '--id', $t->{'id'});
	is($st->{'ticket'}{'state'}, 'landed', 'the branch still lands');
	my @jres = @{ $st->{'ticket'}{'result'}{'jobs'} || [] };
	ok(!$jres[0]{'ok'}, 'the missing job is reported, not fatal');
	like($jres[0]{'message'} // '', qr/no job 99999999/, 'and the reason names the job');
};

subtest 'a running suite reports its test progress' => sub {
	my $f = fixture();
	commit_file($f->{'wt1'}, 'one.txt', "one\n", 'one: add a branch');
	enqueue($f, $f->{'wt1'});
	my $seen = "$f->{'marker'}/progress-seen.json";
	local $ENV{'LAND_SUITE_PROGRESS'} = $seen;
	my ($rc, $out) = coordinator($f, '--train-size', '1', '--jobs', '1', '--no-restart');
	is($rc, 0, 'the coordinator drains') or diag($out);
	ok(-f $seen, 'the coordinator mirrored the runner progress to the queue sidecar');
	my $rec = eval { JSON::PP->new->decode(read_file($seen)) } || {};
	is($rec->{'done'}, 1, 'with the finished test count');
	is($rec->{'total'}, 2, 'and the wave\'s test total');
	ok(ref $rec->{'tickets'} eq 'ARRAY' && @{ $rec->{'tickets'} }, 'naming the running ticket');
};

subtest 'a landed ticket records the task timing and model speed' => sub {
	my $f = fixture();
	commit_file($f->{'wt1'}, 'timed.txt', "timed\n", 'timed: add a file');
	my $claims = "$f->{'primary'}/.git/agent-claims";
	make_path($claims);
	my $now = int(time());
	my $claim_started = $now - 120;
	write_file("$claims/00000009.json", JSON::PP->new->encode({
		id => '00000009', agent => 'qa', goal => 'land me', task => 'timed-task',
		worktree => $f->{'wt1'}, paths => ['timed.txt'], started => $claim_started,
		updated => $now, pulse => $now, pulse_count => 7, phase => 'landing',
	}));
	my ($badc, $bado) = enqueue($f, $f->{'wt1'}, '--task-original', 'soon');
	is($badc, 2, 'a non-numeric task-original is refused before a ticket');
	like($bado, qr/--task-original must be a non-negative integer/, 'naming the bad option');
	my $original = $now - 300;
	my ($c, $o) = enqueue($f, $f->{'wt1'},
		'--task-scope', 'timedscope01', '--task-original', $original,
		'--task-survey-turns', 12, '--task-survey-minutes', 8.5, '--task-survey-topups', 1,
		'--task-intent', 'build',
		'--task-model', 'provider:fast-model', '--task-provider', 'provider',
		'--task-tokens-in', 4000, '--task-tokens-out', 800, '--task-tokens-cached', 100,
		'--task-model-ms', 2000,
	);
	is($c, 0, 'the timed branch enqueues') or diag($o);
	my $t = ticket_json($o);
	my $task = $t->{'task'} || {};
	is($task->{'scope'}, 'timedscope01', 'the ticket records the thread scope');
	is($task->{'original_at'}, $original, 'and the original privacy_scope call time');
	is($task->{'claim_id'}, '00000009', 'with the worktree claim id');
	is($task->{'claim_started'}, $claim_started, 'and when it was claimed');
	is($task->{'claim_pulse_count'}, 7, 'and the claim pulse count');
	is($task->{'survey_turns'}, 12, 'and the survey turn total');
	is($task->{'survey_minutes'}, 8.5, 'and the survey minutes');
	is($task->{'survey_topups'}, 1, 'and the owner top-ups');
	is($task->{'survey_intent'}, 'build', 'and the intent');
	is($task->{'speed'}{'model'}, 'provider:fast-model', 'the model speed names the model');
	is($task->{'speed'}{'provider'}, 'provider', 'and its provider');
	is($task->{'speed'}{'tokens_out'}, 800, 'with the output tokens');
	is($task->{'speed'}{'model_ms'}, 2000, 'and the model time');
	is($task->{'speed'}{'tokens_per_second'}, 400, '800 tokens over 2 s is 400 tok/s');
	my ($rc, $out) = coordinator($f, '--train-size', '1', '--jobs', '1', '--no-restart');
	is($rc, 0, 'the coordinator lands the timed ticket') or diag($out);
	my (undef, $st) = status($f, '--id', $t->{'id'});
	my $lt = $st->{'ticket'}{'task'} || {};
	is($lt->{'original_at'}, $original, 'the landed ticket keeps the original time');
	is($lt->{'claim_id'}, '00000009', 'and the claim id');
	is($lt->{'survey_turns'}, 12, 'and the survey turns');
	is($lt->{'landed_at'}, int($st->{'ticket'}{'finished_at'}), 'the landed record names when it landed');
	like($lt->{'land_s'}, qr/^\d+$/, 'and how long the landing itself took');
	ok(($lt->{'wall_s'} // 0) >= 300, 'wall time runs from the original scope call');
	ok(($lt->{'claim_wall_s'} // 0) >= 120, 'claim wall time runs from the claim start');
	my $stamp = eval { JSON::PP->new->decode(read_file("$f->{'wt1'}/.shots/LANDED.json")) } || {};
	is($stamp->{'task'}{'survey_turns'}, 12, 'the worktree stamp carries the task timing');
	ok(!-f "$claims/00000009.json", 'the claim is released after its timing is snapshotted');
	my $ledger = "$f->{'primary'}/.git/land-queue/land.jsonl";
	my ($landed_line) = grep {
		my $e = eval { JSON::PP->new->decode($_) } || {};
		($e->{'event'} // '') eq 'landed' && ($e->{'id'} // '') eq ($t->{'id'} // '');
	} lines($ledger);
	my $landed = eval { JSON::PP->new->decode($landed_line // '') } || {};
	is($landed->{'task'}{'survey_turns'}, 12, 'the landed event carries the task timing');
	is($landed->{'task'}{'speed'}{'tokens_per_second'}, 400, 'and the model speed');
};

done_testing();
