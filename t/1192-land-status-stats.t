# tests-for: scripts/land_status.pl
# covers:    land_status --stats - the red rate, the failing test files counted
#           from a wave's excerpt/push_message, the push classes, the same
#           numbers as JSON, and the refusal excerpt on a ticket

use strict;
use warnings;

use Cwd qw(abs_path getcwd);
use FindBin;
use File::Path qw(make_path);
use File::Slurp qw(write_file);
use File::Temp qw(tempdir);
use IPC::Open3 qw(open3);
use JSON::PP ();
use Symbol qw(gensym);
use Test::More;

my $real = abs_path("$FindBin::Bin/..");

# Git exports GIT_DIR and friends into hooks; a child must not act on the live
# checkout instead of the temp repo it is pointed at.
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

sub run_status {
	my ($dir, @args) = @_;
	my $cwd = getcwd();
	chdir $dir or die "chdir $dir: $!";
	my ($rc, $out) = sh($^X, "$real/scripts/land_status.pl", @args);
	chdir $cwd or die "chdir back: $!";
	return ($rc, $out);
}

sub event_line {
	my (%e) = @_;
	return JSON::PP->new->canonical->encode(\%e) . "\n";
}

my $dir = tempdir(CLEANUP => 1);
my ($ic, $iout) = sh('git', 'init', '-b', 'main', $dir);
is($ic, 0, 'a temp repo is initialised') or diag($iout);

my $qdir = "$dir/.git/land-queue";
make_path($qdir);

# Two landed, one reused, two red, two push_rejected: the red rate is 2/7. The
# red excerpts name t/01-a.t three times and t/02-b.t twice, so the first is the
# top test.
my @events = (
	{ event => 'wave', result => 'landed', size => 2, suite_ms => 1000, suite_class => 'pass' },
	{ event => 'wave', result => 'landed', size => 1, suite_ms => 1200, suite_class => 'pass' },
	{ event => 'wave', result => 'landed', size => 1, suite_ms => 1300, suite_class => 'reused' },
	{ event => 'wave', result => 'red', size => 2, suite_ms => 900, suite_class => 'deterministic',
		excerpt => "t/01-a.t FAIL 10 ms\n--- t/01-a.t failed\n  # at t/01-a.t line 3" },
	{ event => 'wave', result => 'red', size => 1, suite_ms => 1100, suite_class => 'unknown',
		excerpt => "--- t/02-b.t failed\n  # at t/02-b.t line 9" },
	{ event => 'wave', result => 'push_rejected', size => 1, suite_class => 'pass',
		push_class => 'guard', push_message => 'the guard refused the push' },
	{ event => 'wave', result => 'push_rejected', size => 1, suite_class => 'pass',
		push_class => 'trunk', push_message => 'the trunk moved under us' },
	{ event => 'landed', id => '00000001', wait_s => 12 },
);
write_file("$qdir/land.jsonl", join('', map { event_line(%$_) } @events));

my ($rc, $out) = run_status($dir, '--stats');
is($rc, 0, '--stats succeeds') or diag($out);
like($out, qr/^waves: 7$/m, 'the wave count is kept');
like($out, qr/^red rate: 28\.6% \(2\/7 waves\)$/m, 'the red rate is red waves over all waves');
like($out, qr/^top failing tests:$/m, 'the top failing tests section is shown');
like($out, qr/^\s+3\s+t\/01-a\.t$/m, 'the most-named test leads with its count');
like($out, qr/^\s+2\s+t\/02-b\.t$/m, 'the next test follows');
like($out, qr/^push classes: trunk 1, guard 1, network 0, other 0$/m,
	'the push classes count each class, including the empty ones');
like($out, qr/^wait \(s\): p50 12\.0/m, 'the wait line is kept');
like($out, qr/^suite \(s\): p50 /m, 'the suite line is kept');
like($out, qr/^suite classes: pass 4, load 0, deterministic 1, timeout 0, unknown 1, reused 1$/m,
	'the suite classes count the reused wave and the timeout class');
like($out, qr/^wave size: /m, 'the wave size line is kept');

# The monitor reads the same numbers as one object.
my ($jrc, $jout) = run_status($dir, '--stats', '--json');
is($jrc, 0, '--stats --json succeeds') or diag($jout);
my $j = eval { JSON::PP->new->decode($jout) } || {};
is($j->{'waves'}, 7, 'the JSON wave count matches');
is($j->{'red'}, 2, 'the JSON red count matches');
is(sprintf('%.1f', $j->{'red_rate'} // 0), '28.6', 'the JSON red rate matches');
is($j->{'top_failing'}[0]{'test'}, 't/01-a.t', 'the JSON names the top test');
is($j->{'top_failing'}[0]{'count'}, 3, 'with its count');
is($j->{'push_classes'}{'trunk'}, 1, 'the JSON counts the trunk rejection');
is($j->{'push_classes'}{'guard'}, 1, 'and the guard rejection');
is($j->{'results'}{'red'}, 2, 'the JSON keeps the result counts');
is_deeply($j->{'suite_classes'},
	{ pass => 4, load => 0, deterministic => 1, timeout => 0, unknown => 1, reused => 1 },
	'the JSON aggregates suite_class into six fixed keys');

# An old ledger with none of the new text fields must not error or print an
# empty section: only the lines it can fill.
my $old = tempdir(CLEANUP => 1);
my ($oic, $oiout) = sh('git', 'init', '-b', 'main', $old);
is($oic, 0, 'a second temp repo is initialised') or diag($oiout);
make_path("$old/.git/land-queue");
write_file("$old/.git/land-queue/land.jsonl",
	event_line(event => 'wave', result => 'landed', size => 1, suite_ms => 500));
my ($orc, $oout) = run_status($old, '--stats');
is($orc, 0, 'an old ledger still gives stats') or diag($oout);
like($oout, qr/^waves: 1$/m, 'the wave is counted');
unlike($oout, qr/^top failing tests:/m, 'with no text the section is omitted');
unlike($oout, qr/^push classes:/m, 'and so is the push classes line');
unlike($oout, qr/^suite classes:/m, 'and the suite classes line');
my ($ojrc, $ojout) = run_status($old, '--stats', '--json');
is($ojrc, 0, 'the old ledger gives JSON too') or diag($ojout);
my $oj = eval { JSON::PP->new->decode($ojout) } || {};
ok(!exists $oj->{'suite_classes'}, 'an old ledger omits suite_classes from the JSON');

# A refused ticket carries the suite excerpt, and --id prints it under result.
my $id = '00000001';
write_file("$qdir/$id.json", JSON::PP->new->canonical->encode({
	id           => $id,
	state        => 'refused',
	branch       => 'agent/one',
	box          => 'box',
	agent        => 'agent',
	submitted_at => time,
	reason       => 'the suite failed',
	result       => {
		code         => 1,
		reason_class => 'suite',
		message      => 'the suite failed: t/01-a.t: not ok 1',
		excerpt      => "TIMEOUT: boot never reached the login\nassertion boot failed at t/01-a.t line 3",
	},
}));
my ($trc, $tout) = run_status($dir, '--id', $id);
is($trc, 1, 'a refused ticket exits 1') or diag($tout);
like($tout, qr/result: the suite failed/, 'the existing result line is kept');
like($tout, qr/^\s+excerpt:$/m, 'the excerpt is labelled');
like($tout, qr/TIMEOUT: boot never reached the login/, 'its first line is printed');
like($tout, qr/assertion boot failed at t\/01-a\.t line 3/, 'and its second line');

# The queue index: a branch poll and the refused list answer from the summary
# index beside the queue directory instead of decoding every ticket, and the
# index follows a ticket written through LandQueue::write_ticket and an
# in-place edit.
{
	my $q2 = tempdir(CLEANUP => 1);
	my ($grc, $gout) = sh('git', 'init', '-b', 'main', $q2);
	is($grc, 0, 'a third temp repo is initialised') or diag($gout);
	my $qdir2 = "$q2/.git/land-queue";
	make_path($qdir2);
	my $canon = JSON::PP->new->canonical;
	for my $n (1 .. 40) {
		my $tid = sprintf('%08d', $n);
		my $state = $n == 40 ? 'refused' : $n == 39 ? 'queued' : 'landed';
		write_file("$qdir2/$tid.json", $canon->encode({
			id => $tid, branch => "agent/b$n", state => $state,
			submitted_at => 1000 + $n, box => 'box', agent => 'agent',
			reason => 'r', result => { excerpt => 'x' x 1000, state => 'nested' },
		}));
	}
	my ($brc, $bout) = run_status($q2, '--branch', 'agent/b40');
	is($brc, 1, 'a refused branch poll exits 1') or diag($bout);
	like($bout, qr/ticket 00000040: refused/, 'and reports the refused ticket');
	ok(-f "$qdir2.index", 'the queue index is written beside the queue directory');
	my ($jrc2, $jout2) = run_status($q2, '--branch', 'agent/b39', '--json');
	my $jj = eval { JSON::PP->new->decode($jout2) } || {};
	is($jrc2, 0, 'a queued branch JSON poll succeeds') or diag($jout2);
	is($jj->{'ticket'}{'state'}, 'queued', 'with the queued ticket');
	is($jj->{'position'}, 1, 'and its queue position');
	is($jj->{'counts'}{'queued'}, 1, 'and live counts from the index');
	is($jj->{'counts'}{'running'}, 0, 'with no running ticket');
	my ($rrc, $rout) = run_status($q2, '--refused', '--json');
	my $rj = eval { JSON::PP->new->decode($rout) } || {};
	is(scalar @{ $rj->{'tickets'} || [] }, 1, 'the refused list finds the one refusal');
	is($rj->{'counts'}{'landed'}, 38, 'with the landed count');
	is($rj->{'counts'}{'refused'}, 1, 'and the refused count');
	# A ticket written through LandQueue::write_ticket keeps the index current.
	require "$real/scripts/land_lib.pl";
	LandQueue::write_ticket($qdir2, {
		id => '00000039', branch => 'agent/b39', state => 'landed',
		submitted_at => 1039, box => 'box', agent => 'agent',
		reason => 'r', result => { version => '0.1.2' },
	});
	my ($lrc2, $lout2) = run_status($q2, '--branch', 'agent/b39', '--json');
	my $lj = eval { JSON::PP->new->decode($lout2) } || {};
	is($lj->{'ticket'}{'state'}, 'landed', 'a ticket written through write_ticket is seen landed');
	is($lj->{'counts'}{'queued'}, 0, 'and the index counts moved with it');
	# An in-place cut from live to refused is seen by the refused list.
	LandQueue::write_ticket($qdir2, {
		id => '00000039', branch => 'agent/b39', state => 'queued',
		submitted_at => 1039, box => 'box', agent => 'agent', reason => 'r',
	});
	my $path = "$qdir2/00000039.json";
	open(my $in, '<:raw', $path) or die "read $path: $!";
	my $raw = do { local $/; <$in> };
	close $in;
	my $rec = JSON::PP->new->decode($raw);
	$rec->{'state'} = 'refused';
	$rec->{'finished_at'} = 2000;
	write_file($path, $canon->encode($rec));
	my ($rrc2, $rout2) = run_status($q2, '--refused', '--check', '--json');
	my $rj2 = eval { JSON::PP->new->decode($rout2) } || {};
	is($rrc2, 1, 'the in-place refusal is found by --refused --check');
	ok(scalar(grep { ($_->{'branch'} // '') eq 'agent/b39' } @{ $rj2->{'tickets'} || [] }),
		'and listed by branch');
	# --branch narrows --all to that branch's tickets only, through the index.
	my ($arc2, $aout2) = run_status($q2, '--branch', 'agent/b39', '--all', '--json');
	my $aj = eval { JSON::PP->new->decode($aout2) } || {};
	is($arc2, 0, 'a branch --all listing succeeds') or diag($aout2);
	is(scalar @{ $aj->{'tickets'} || [] }, 1, 'the branch --all lists only that branch');
	is($aj->{'tickets'}[0]{'branch'}, 'agent/b39', 'and its ticket is the named branch');
	is($aj->{'counts'}{'landed'}, 38, 'with the whole queue in counts');
	is($aj->{'counts'}{'refused'}, 2, 'and both refusals counted');
	my ($a2rc, $a2out) = run_status($q2, '--branch', 'agent/nope', '--all', '--json');
	my $a2j = eval { JSON::PP->new->decode($a2out) } || {};
	is($a2rc, 0, 'an unknown branch --all listing succeeds') or diag($a2out);
	is(scalar @{ $a2j->{'tickets'} || [] }, 0, 'with no tickets for that branch');
}

done_testing();
