# tests-for: scripts/land_lib.pl scripts/land_coordinator.pl scripts/land_enqueue.pl scripts/land_status.pl t/2280-land-triage.t
# covers:    The landing queue remembers suite refusals by fingerprint. The second refusal of one fingerprint escalates a trunk blocker; a queued fix for it (declared or auto-detected) lands alone ahead of FIFO, and dependent tickets park instead of collecting false refusals while provably independent ones (gate suite excludes every failing test) bypass. Landing the fix clears it, and a repeat refusal re-escalates from memory.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Path qw(make_path);
use File::Slurp qw(read_file write_file);
use File::Temp qw(tempdir);

my $real = abs_path("$FindBin::Bin/..");
require "$real/scripts/land_lib.pl";

sub abs_path {
	my ($p) = @_;
	require Cwd;
	return Cwd::abs_path($p);
}

my $EXCERPT = <<'EOF';
--- t/217-cursor-sets.t failed
    not ok 87 - no template or manager script keeps a literal cursor
    #   Failed test 'no template or manager script keeps a literal cursor'
    #   at /qa/train/AAA/tree/t/217-cursor-sets.t line 150.
    #     Structures begin differing at:
    #       templates/apps/reading.html.ep
EOF
my $WHY = 'the suite failed: t/217-cursor-sets.t: not ok 87 - no template or '
	. 'manager script keeps a literal cursor (at t/217-cursor-sets.t line 150)';

# --- fingerprints ------------------------------------------------------------

my ($fp1, $info1) = LandQueue::refusal_fingerprint('suite', $WHY, $EXCERPT);
is_deeply($info1->{'failing_tests'}, ['t/217-cursor-sets.t'], 'the fingerprint names the failing test');
like($fp1, qr{^suite\|t/217-cursor-sets\.t\|no template}, 'and carries its first assertion');

my $other_branch_excerpt = $EXCERPT;
$other_branch_excerpt =~ s{AAA}{ZZZ}g;
my ($fp2) = LandQueue::refusal_fingerprint('suite', $WHY, $other_branch_excerpt);
is($fp2, $fp1, 'the same trunk failure fingerprints the same from any branch or train');

my ($fp3) = LandQueue::refusal_fingerprint('suite', $WHY,
	"--- t/217-cursor-sets.t failed\n    not ok 88 - a different assertion\n    # at t/217-cursor-sets.t line 9\n");
isnt($fp3, $fp1, 'a different assertion is a different fingerprint');

my ($fp_to, $info_to) = LandQueue::refusal_fingerprint('suite',
	'the suite failed: Result: FAIL (suite timeout)', 'Result: FAIL (suite timeout)');
is_deeply($info_to->{'failing_tests'}, [], 'a bare suite timeout names no failing test');
like($fp_to, qr{no-failing-test}, 'and fingerprints as load, not as a trunk bug');

ok((grep { $_ eq 'templates/apps/reading.html.ep' }
	LandQueue::triage_paths_in_text($EXCERPT)), 'paths named in the failure are extracted');

# --- the ledger: escalate at two, remember, clear, re-escalate ---------------

my $qdir = tempdir(CLEANUP => 1);
sub refuse {
	my ($branch, $id, $excerpt, $why) = @_;
	return LandQueue::triage_record_refusal($qdir,
		ticket => { id => $id, branch => $branch }, class => 'suite',
		why => $why // $WHY, excerpt => $excerpt // $EXCERPT,
		paths => ['templates/apps/reading.html.ep'], at => 1000 + $id);
}

my $r1 = refuse('agent/upload', '00000001');
ok(!$r1->{'newly_escalated'}, 'the first refusal only watches');
ok(!$r1->{'seen_before'}, 'and is not a repeat');
is(scalar @{ LandQueue::triage_blockers($qdir) }, 0, 'one refusal is not yet a trunk blocker');

my $r2 = refuse('agent/travel', '00000002');
is($r2->{'fingerprint'}, $fp1, 'the second branch hits the same fingerprint');
ok($r2->{'newly_escalated'}, 'the second refusal escalates the trunk blocker');
is($r2->{'count'}, 2, 'the ledger counts both');
is(scalar @{ LandQueue::triage_blockers($qdir) }, 1, 'one blocked fingerprint now');
ok(-f "$qdir/triage.json", 'the ledger persists beside the tickets');

my $r3 = refuse('agent/upload', '00000003');
ok(!$r3->{'newly_escalated'} && $r3->{'seen_before'},
	'a repeat refusal neither re-escalates nor re-broadcasts (suppressed by the caller)');
is($r3->{'count'}, 3, 'but the count keeps the memory');

LandQueue::triage_record_refusal($qdir,
	ticket => { id => '00000004', branch => 'agent/x' }, class => 'suite',
	why => 'the suite failed: Result: FAIL (suite timeout)',
	excerpt => 'Result: FAIL (suite timeout)', at => 1004);
LandQueue::triage_record_refusal($qdir,
	ticket => { id => '00000005', branch => 'agent/y' }, class => 'suite',
	why => 'the suite failed: Result: FAIL (suite timeout)',
	excerpt => 'Result: FAIL (suite timeout)', at => 1005);
is(scalar @{ LandQueue::triage_blockers($qdir) }, 1,
	'repeated suite timeouts never escalate: load is not a trunk bug');

my @blockers = @{ LandQueue::triage_blockers($qdir) };
my $fixer = { id => '00000010', branch => 'agent/fixer',
	changed_files => ['templates/apps/reading.html.ep', 'public/js/x.js'] };
is(LandQueue::ticket_blocker_fix(undef, $fixer, \@blockers), $fp1,
	'a diff touching the named path is that blocker\'s fix');
my $declared = { id => '00000011', branch => 'agent/declared',
	priority => 'blocker', fixes_tests => ['t/217-cursor-sets.t'],
	changed_files => ['lib/Unrelated.pm'] };
is(LandQueue::ticket_blocker_fix(undef, $declared, \@blockers), $fp1,
	'an explicit --fixes-test match is its fix even without the path');
my $bystander = { id => '00000012', branch => 'agent/other',
	changed_files => ['lib/Other.pm'] };
ok(!LandQueue::ticket_blocker_fix(undef, $bystander, \@blockers),
	'an unrelated diff fixes nothing');
my ($picked, $picked_blk) = LandQueue::triage_fixer_ticket(
	[$bystander, $fixer], \@blockers,
	{ '00000010' => $fp1 });
is($picked->{'id'}, '00000010', 'the fixer ticket is picked ahead of FIFO');
my ($word_only) = { id => '00000013', branch => 'agent/word', priority => 'blocker' };
my ($picked2) = LandQueue::triage_fixer_ticket([$bystander, $word_only], \@blockers, {});
is($picked2->{'id'}, '00000013', 'a bare --priority blocker is taken at its word for the oldest blocker');

my @cleared = LandQueue::triage_clear_for_landed($qdir,
	{ id => '00000010', branch => 'agent/fixer' },
	['templates/apps/reading.html.ep']);
is_deeply(\@cleared, [$fp1], 'landing the fix clears its blocker');
is(scalar @{ LandQueue::triage_blockers($qdir) }, 0, 'and the queue unparks');
my ($resolved) = grep { $_->{'fingerprint'} eq $fp1 } @{ LandQueue::triage_records($qdir) };
is($resolved->{'status'}, 'resolved', 'the record stays as memory, resolved');

my $r4 = refuse('agent/again', '00000020');
ok($r4->{'newly_escalated'}, 'one repeat refusal after the clear re-escalates from memory');
is($r4->{'count'}, 4, 'with the whole refusal history intact');

# tests-for paths from a test header
my $hdrdir = tempdir(CLEANUP => 1);
make_path("$hdrdir/t");
write_file("$hdrdir/t/217-cursor-sets.t",
	"# tests-for: templates/apps/reading.html.ep lib/Foo.pm\n# covers: x\nuse strict;\n");
is_deeply([LandQueue::tests_for_paths($hdrdir, 't/217-cursor-sets.t')],
	['templates/apps/reading.html.ep', 'lib/Foo.pm'],
	'tests_for_paths reads the failing test\'s claimed paths');

# ordering without a blocker: declared priority jumps FIFO, FIFO within a tier
my $order = LandQueue::triage_order([
	{ id => '00000021', branch => 'a', submitted_at => 10 },
	{ id => '00000022', branch => 'b', submitted_at => 30, priority => 'urgent' },
	{ id => '00000023', branch => 'c', submitted_at => 20 },
], {});
is_deeply([map { $_->{'id'} } @$order], ['00000022', '00000021', '00000023'],
	'urgent jumps the queue, ordinary tickets keep FIFO');

# --- the bypass classifier: independence must be proven -------------------------
# @blockers still holds the re-escalated t/217 record from above.
{
	my ($ok, $why) = LandQueue::triage_bypass_ok(['docs/note.md'], 'none', [], \@blockers, []);
	ok($ok, 'a change no test observes bypasses the park') or diag($why);
	($ok, $why) = LandQueue::triage_bypass_ok(['docs/note.md'], 'paths', ['t/000-other.t'], \@blockers, []);
	ok($ok, 'a gate suite excluding every failing test bypasses') or diag($why);
	($ok) = LandQueue::triage_bypass_ok(['docs/note.md'], 'paths', ['t/217-cursor-sets.t'], \@blockers, []);
	ok(!$ok, 'a gate suite naming the failing test stays parked');
	($ok) = LandQueue::triage_bypass_ok(['docs/note.md'], 'full', undef, \@blockers, []);
	ok(!$ok, 'full scope stays parked: the failing test would run');
	($ok, $why) = LandQueue::triage_bypass_ok(['templates/apps/reading.html.ep'], 'none', [], \@blockers, []);
	ok(!$ok && $why eq 'touches blocker paths',
		'touching a blocker path is dependent even when no suite would run');
	($ok, $why) = LandQueue::triage_bypass_ok(['lib/Foo.pm'], 'paths', ['t/000-other.t'], \@blockers, ['lib/Foo.pm']);
	ok(!$ok && $why eq 'claimed by a failing test on the trunk',
		'a path the failing test claims on the trunk stays parked');
	($ok) = LandQueue::triage_bypass_ok([], 'none', [], \@blockers, []);
	ok(!$ok, 'no changed files proves nothing');
	($ok) = LandQueue::triage_bypass_ok(['docs/note.md'], 'paths', undef, \@blockers, []);
	ok(!$ok, 'a paths scope naming no tests proves nothing');
}

# --- enqueue flag validation ---------------------------------------------------

for my $case (['--priority', 'bogus'], ['--fixes-test', 'not-a-test']) {
	my ($rc, $out) = LandQueue::run_in($hdrdir, $^X, "$real/scripts/land_enqueue.pl", @$case);
	is($rc, 2, "land_enqueue refuses @$case");
	like($out, qr/land_enqueue: refused:/, 'and says why');
}

# --- coordinator selection in a fixture repo -----------------------------------
# A dry-run drain proves select_wave without a train or a suite: the seeded
# blocker makes the fixer the only pick, and removing it parks the queue.

my $tmp = tempdir(CLEANUP => 1);
sub git {
	my (@args) = @_;
	my ($rc, $out) = LandQueue::run_cmd('git', @args);
	die "git @args failed: $out" if $rc != 0 && $args[0] ne 'cat-file';
	return ($rc, $out);
}
make_path("$tmp/origin.git");
git('init', '--bare', '-b', 'main', "$tmp/origin.git");
git('clone', "$tmp/origin.git", "$tmp/primary");
my $primary = "$tmp/primary";
git('-C', $primary, 'config', 'user.name', 'JawnOS test');
git('-C', $primary, 'config', 'user.email', 'test@example.invalid');
write_file("$primary/trunk.txt", "trunk\n");
git('-C', $primary, 'add', '-A');
git('-C', $primary, 'commit', '-m', 'trunk');
git('-C', $primary, 'push', 'origin', 'HEAD:main');
my (undef, $main_sha) = git('-C', $primary, 'rev-parse', 'HEAD');
$main_sha =~ s/\s+$//;

# A stub gate picker for the bypass partition (the real one maps the real
# tree): docs/note.md scopes to an unrelated test, everything else is full.
make_path("$primary/scripts");
write_file("$primary/scripts/tests_for.pl", <<'PICKER');
#!/usr/bin/perl
# fixture picker (--gate accepted, ignored)
use strict; use warnings;
for my $a (@ARGV) {
	if ($a eq 'docs/note.md') { print "{\"tests\":[\"t/000-other.t\"],\"full\":0}\n"; exit 0; }
}
print "{\"tests\":[],\"full\":1}\n";
PICKER
make_path("$primary/t");
write_file("$primary/t/217-cursor-sets.t",
	"# tests-for: templates/apps/reading.html.ep\nuse strict;\n");
git('-C', $primary, 'add', '-A');
git('-C', $primary, 'commit', '-m', 'fixture picker and t/217 header');
git('-C', $primary, 'push', 'origin', 'HEAD:main');
(undef, $main_sha) = git('-C', $primary, 'rev-parse', 'HEAD');
$main_sha =~ s/\s+$//;

sub branch_with {
	my ($name, $file, $content) = @_;
	git('-C', $primary, 'checkout', '-b', $name, 'main');
	make_path("$primary/" . ($file =~ m{^(.*)/} ? $1 : '.'));
	write_file("$primary/$file", $content);
	git('-C', $primary, 'add', '-A');
	git('-C', $primary, 'commit', '-m', "$name: $file");
	my (undef, $sha) = git('-C', $primary, 'rev-parse', 'HEAD');
	$sha =~ s/\s+$//;
	git('-C', $primary, 'push', 'origin', $name);
	git('-C', $primary, 'checkout', 'main');
	return $sha;
}

my $sha_normal1 = branch_with('agent/normal1', 'normal1.txt', "n1\n");
my $sha_fixer   = branch_with('agent/fixer', 'templates/apps/reading.html.ep', "fixed\n");
my $sha_normal2 = branch_with('agent/normal2', 'normal2.txt', "n2\n");
my $sha_decl    = branch_with('agent/declared', 'declared.txt', "d\n");
my $sha_docs    = branch_with('agent/docs-only', 'docs/note.md', "docs\n");

my $fq = LandQueue::queue_dir("$primary/.git");
for my $n (1, 2) {
	LandQueue::triage_record_refusal($fq,
		ticket => { id => sprintf('0000003%d', $n), branch => "agent/doomed$n" },
		class => 'suite', why => $WHY, excerpt => $EXCERPT,
		trunk_sha => $main_sha,
		paths => ['templates/apps/reading.html.ep'], at => 2000 + $n);
}
is(scalar @{ LandQueue::triage_blockers($fq) }, 1, 'fixture: the trunk blocker is escalated');

sub ticket {
	my (%a) = @_;
	return {
		id => $a{'id'}, branch => $a{'branch'}, sha => $a{'sha'}, base => $main_sha,
		worktree => $primary, remote => 0, jobs => [], submitted_at => $a{'at'},
		state => $a{'state'} // 'queued', attempts => 0, not_before => 0,
		pid => 0, started_at => 0, finished_at => 0, result => {},
		($a{'priority'} ? (priority => $a{'priority'}) : ()),
		($a{'fixes_tests'} ? (fixes_tests => $a{'fixes_tests'}) : ()),
	};
}
LandQueue::write_ticket($fq, ticket(id => '00000041', branch => 'agent/normal1',
	sha => $sha_normal1, at => 3000));
LandQueue::write_ticket($fq, ticket(id => '00000042', branch => 'agent/fixer',
	sha => $sha_fixer, at => 3010));
LandQueue::write_ticket($fq, ticket(id => '00000043', branch => 'agent/normal2',
	sha => $sha_normal2, at => 3020));

sub dry_run {
	my ($rc, $out) = LandQueue::run_in($primary, $^X,
		"$real/scripts/land_coordinator.pl", '--dry-run', '--trunk', 'main');
	return ($rc, $out);
}

{
	my ($rc, $out) = dry_run();
	is($rc, 0, 'fixture drain (dry-run) exits clean') or diag($out);
	like($out, qr/would land: 00000042 agent\/fixer/,
		'the auto-detected fix is the only pick, ahead of older FIFO tickets');
	unlike($out, qr/would land:.*normal/, 'neither normal ticket is in the wave');
	my $stamped = LandQueue::ticket_by_id($fq, '00000042');
	is($stamped->{'priority'}, 'blocker', 'the detection is stamped on the fixer ticket');
	is($stamped->{'blocker_fingerprint'}, $fp1, 'with the fingerprint it fixes');
}

# No queued fix: the wave is empty and the queue parks (tickets stay queued).
{
	my $fix = LandQueue::ticket_by_id($fq, '00000042');
	$fix->{'state'} = 'refused';
	LandQueue::write_ticket($fq, $fix);
	my ($rc, $out) = dry_run();
	is($rc, 0, 'parked dry-run exits clean') or diag($out);
	unlike($out, qr/would land:/, 'with no queued fix nothing is picked: the queue parks');
	is(LandQueue::ticket_by_id($fq, '00000041')->{'state'}, 'queued',
		'parked tickets stay queued, not refused');
}

# No queued fix, one independent ticket: the docs ticket bypasses the park
# (its gate suite cannot run the failing test) while dependents stay parked.
LandQueue::write_ticket($fq, ticket(id => '00000045', branch => 'agent/docs-only',
	sha => $sha_docs, at => 3040));
{
	is_deeply([LandQueue::tests_for_paths_at($primary, 'origin/main', 't/217-cursor-sets.t')],
		['templates/apps/reading.html.ep'],
		'the failing test\'s trunk header is readable for the bypass guard');
	my ($rc, $out) = dry_run();
	is($rc, 0, 'bypass dry-run exits clean') or diag($out);
	like($out, qr/would land: 00000045 agent\/docs-only/,
		'the independent docs ticket lands while the blocker parks the rest');
	unlike($out, qr/would land:.*normal/, 'dependent tickets are not in the bypass wave');
	like($out, qr/bypassing the park/, 'and the drain logs the bypass');
}

# A declared fix (the explicit flags) jumps the same way, ahead of bypasses.
LandQueue::write_ticket($fq, ticket(id => '00000044', branch => 'agent/declared',
	sha => $sha_decl, at => 3030, priority => 'blocker',
	fixes_tests => ['t/217-cursor-sets.t']));
{
	my ($rc, $out) = dry_run();
	is($rc, 0, 'declared-fix dry-run exits clean') or diag($out);
	like($out, qr/would land: 00000044 agent\/declared/,
		'a --priority blocker --fixes-test ticket lands alone');
}

# land_status --triage names the blocker and its queued fix.
{
	my ($rc, $out) = LandQueue::run_in($primary, $^X,
		"$real/scripts/land_status.pl", '--triage');
	is($rc, 0, 'land_status --triage exits clean') or diag($out);
	like($out, qr/blocked\s+suite\|t\/217-cursor-sets\.t/, 'it lists the escalated blocker');
	like($out, qr/queued fix: agent\/declared/, 'and the queued ticket that fixes it');
}

done_testing();
