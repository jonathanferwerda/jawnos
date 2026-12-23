# tests-for: scripts/agent_claim.pl
# covers:    the shared claim board - claim/list/check/release/prune across two
#            worktrees in one repo, the hard-vs-hot conflict rule, ownership of
#            a claim, and stale claims when a worktree is gone or the TTL passes

use strict;
use warnings;

use Cwd qw(abs_path getcwd);
use File::Path qw(make_path);
use File::Slurp qw(write_file read_file);
use File::Temp qw(tempdir);
use FindBin;
use IPC::Open3 qw(open3);
use JSON::PP ();
use Symbol qw(gensym);
use Test::More;

my $script = abs_path("$FindBin::Bin/../scripts/agent_claim.pl");
my $JSON   = JSON::PP->new->utf8;

sub sh {
	# Git exports GIT_DIR to the pre-push hook that runs this suite. Without this
	# clear, `git -C <temp>` still acts on the live checkout.
	delete local $ENV{'GIT_DIR'};
	delete local $ENV{'GIT_WORK_TREE'};
	delete local $ENV{'GIT_INDEX_FILE'};
	delete local $ENV{'GIT_OBJECT_DIRECTORY'};
	delete local $ENV{'GIT_COMMON_DIR'};
	delete local $ENV{'JAWNOS_CLAIM_TTL'};
	delete local $ENV{'JAWNOS_AGENT'};
	my @cmd = @_;
	my $err = gensym;
	my ($in, $out);
	my $pid = open3($in, $out, $err, @cmd);
	close $in;
	local $/;
	my $o = <$out> // '';
	my $e = <$err> // '';
	waitpid($pid, 0);
	my $code = $? >> 8;
	return ($code, $o . $e);
}

sub git {
	my ($dir, @args) = @_;
	my ($code, $out) = sh('git', '-C', $dir, @args);
	$out =~ s/\s+$//;
	return ($code, $out);
}

sub claim_cmd {
	my ($dir, @args) = @_;
	my $cwd = getcwd();
	chdir $dir or die "chdir $dir: $!";
	my ($code, $out) = sh($^X, $script, @args);
	chdir $cwd or die "chdir $cwd: $!";
	return ($code, $out);
}

sub json_file {
	my ($path) = @_;
	my $text = read_file($path);
	return $JSON->decode($text);
}

my $dir  = tempdir(CLEANUP => 1);
my $repo = "$dir/repo";
make_path($repo);

my ($rc) = sh('git', 'init', '-q', '-b', 'working', $repo);
is($rc, 0, 'fixture repo initialised');
git($repo, 'config', 'user.email', 'claim-test@example.test');
git($repo, 'config', 'user.name',  'claim test');
write_file("$repo/README", "base\n");
git($repo, 'add', '.');
git($repo, 'commit', '-q', '-m', 'base');
($rc) = git($repo, 'worktree', 'add', '-q', "$repo/.worktrees/one", '-b', 'agent/one');
is($rc, 0, 'fixture worktree one');
($rc) = git($repo, 'worktree', 'add', '-q', "$repo/.worktrees/two", '-b', 'agent/two');
is($rc, 0, 'fixture worktree two');

my $one    = "$repo/.worktrees/one";
my $two    = "$repo/.worktrees/two";
my $claims = "$repo/.git/agent-claims";
my $out;

# 1. A claim lands in the shared common dir and records the goal and paths.
($rc, $out) = claim_cmd($one, 'claim',
	'--goal', 'camera shutter',
	'--paths', 'public/js/manager/camera.js,lib/Foo.pm,lib/JawnOS/Manager/Index.pm',
	'--next', 'wire the route', '--agent', 'agent-a');
is($rc, 0, 'claim succeeds in worktree one');
like($out, qr/claimed 00000001/, 'claim prints its id');
ok(-f "$claims/00000001.json", 'claim stored in the shared git common dir');
my $c1 = json_file("$claims/00000001.json");
is($c1->{'id'}, '00000001', 'id');
is($c1->{'goal'}, 'camera shutter', 'goal');
is($c1->{'task'}, 'one', 'task defaults to the worktree branch');
is($c1->{'agent'}, 'agent-a', 'agent');
is($c1->{'worktree'}, $one, 'worktree');
is($c1->{'next'}, 'wire the route', 'next step');
is(scalar(@{ $c1->{'paths'} }), 3, 'three paths recorded');

# 2. The board is visible from another worktree, with the worktree list.
($rc, $out) = claim_cmd($two, 'list');
is($rc, 0, 'list from worktree two');
like($out, qr/active \(1\)/, 'one active claim');
like($out, qr/camera shutter/, 'goal shown');
like($out, qr/claim 00000001/, 'worktree row names the claim');
like($out, qr/\(no active claim\)/, 'an unclaimed worktree is listed');
($rc, $out) = claim_cmd($two, 'list', '--json');
is($rc, 0, 'list --json');
my $lj = $JSON->decode($out);
is(scalar(@{ $lj->{'claims'} }), 1, 'json claims');
is($lj->{'claims'}[0]{'id'}, '00000001', 'json claim id');
ok(ref $lj->{'worktrees'} eq 'ARRAY' && @{ $lj->{'worktrees'} } >= 3, 'json worktrees');

# 3. A non-hot path overlap is refused and writes nothing.
($rc, $out) = claim_cmd($two, 'claim',
	'--goal', 'other task', '--paths', 'lib/Foo.pm', '--agent', 'agent-b');
is($rc, 1, 'hard overlap refused');
like($out, qr/refused:/, 'refusal is named');
like($out, qr/00000001/, 'refusal names the other claim');
like($out, qr/lib\/Foo\.pm/, 'refusal names the shared path');
ok(!-f "$claims/00000002.json", 'a refused claim writes no file');

# 4. A hot path overlap is shared, not refused; check reports both kinds.
($rc, $out) = claim_cmd($two, 'claim',
	'--goal', 'hot edit', '--paths', 'lib/JawnOS/Manager/Index.pm', '--agent', 'agent-b');
is($rc, 0, 'hot overlap allowed');
like($out, qr/shares hot path/, 'hot overlap is reported');
ok(-f "$claims/00000002.json", 'hot overlap claim written');
($rc, $out) = claim_cmd($one, 'check', '--paths', 'lib/JawnOS/Manager/Index.pm');
is($rc, 0, 'check allows a hot-only overlap');
like($out, qr/shares hot path/, 'check reports the hot share');
($rc, $out) = claim_cmd($two, 'check', '--paths', 'public/js/manager/camera.js');
is($rc, 1, 'check refuses a hard overlap');
like($out, qr/00000001/, 'check names the holder');
($rc, $out) = claim_cmd($two, 'check', '--paths', 'lib/nothing-here.pm');
is($rc, 0, 'check clear');
like($out, qr/clear:/, 'clear message');
($rc, $out) = claim_cmd($two, 'check', '--task', 'one');
is($rc, 1, 'check sees the same task in another worktree');
($rc, $out) = claim_cmd($two, 'check', '--paths', 'lib/Foo.pm', '--json');
is($rc, 1, 'check --json exits 1 on conflict');
my $cj = $JSON->decode($out);
is($cj->{'ok'}, JSON::PP::false, 'json ok false');
is($cj->{'conflicts'}[0]{'claim'}{'id'}, '00000001', 'json conflict claim');

# 5. One claim per worktree: a second agent is refused, the owner refreshes.
($rc, $out) = claim_cmd($one, 'claim', '--goal', 'sneak in', '--agent', 'agent-x');
is($rc, 1, 'another agent on the same worktree is refused');
like($out, qr/already claimed by agent-a/, 'names the holder');
($rc, $out) = claim_cmd($one, 'claim', '--goal', 'camera shutter v2', '--next', 'render', '--agent', 'agent-a');
is($rc, 0, 'owner refreshes its claim');
like($out, qr/claimed 00000001/, 'refresh keeps the id');
my @claim_files = glob("$claims/*.json");
is(scalar(@claim_files), 2, 'refresh did not add a claim');
my $c1b = json_file("$claims/00000001.json");
is($c1b->{'goal'}, 'camera shutter v2', 'goal updated');
is($c1b->{'next'}, 'render', 'next updated');
is($c1b->{'paths'}[0], 'public/js/manager/camera.js', 'paths kept when not passed');
is($c1b->{'started'}, $c1->{'started'}, 'started kept on refresh');
# Updating by --id from the primary checkout keeps the claim's worktree.
($rc, $out) = claim_cmd($repo, 'claim', '--id', '1', '--goal', 'camera shutter v3', '--agent', 'agent-a');
is($rc, 0, 'claim --id updates');
my $c1c = json_file("$claims/00000001.json");
is($c1c->{'worktree'}, $one, '--id keeps the recorded worktree');
is($c1c->{'task'}, 'one', '--id keeps the recorded task');
is($c1c->{'branch'}, 'agent/one', '--id keeps the recorded branch');

# 6. --force overrides a hard conflict and records who it overrode.
($rc, $out) = claim_cmd($two, 'claim',
	'--goal', 'share it', '--paths', 'lib/Foo.pm', '--agent', 'agent-b', '--force');
is($rc, 0, '--force claims over a hard conflict');
like($out, qr/override: claimed over 00000001/, 'override is printed');
my $c2 = json_file("$claims/00000002.json");
is_deeply($c2->{'override'}, ['00000001'], 'override recorded');
($rc, $out) = claim_cmd($two, 'list');
like($out, qr/HARD/, 'list reports the hard overlap');

# 7. Release: own worktree by default; another agent's claim needs --force.
($rc, $out) = claim_cmd($two, 'release');
is($rc, 0, 'release own claim');
like($out, qr/released 00000002/, 'release prints the id');
ok(!-f "$claims/00000002.json", 'released claim file removed');
($rc, $out) = claim_cmd($two, 'release', '--id', '1');
is($rc, 1, 'releasing another agent claim by id is refused');
like($out, qr/belongs to another agent or worktree/, 'names the reason');
ok(-f "$claims/00000001.json", 'foreign claim kept');
($rc, $out) = claim_cmd($two, 'release', '--id', '1', '--force');
is($rc, 0, 'release with --force removes it');
ok(!-f "$claims/00000001.json", 'forced release removed the file');
($rc, $out) = claim_cmd($two, 'release');
like($out, qr/no claim for/, 'releasing nothing is not an error');

# 8. Usage: a new claim needs a goal.
($rc, $out) = claim_cmd($one, 'claim', '--agent', 'agent-a');
is($rc, 2, 'claim without a goal is a usage error');
like($out, qr/claim wants --goal/, 'usage error names the missing goal');

# 9. A claim whose worktree was removed reads stale and prune removes it.
($rc, $out) = claim_cmd($one, 'claim', '--goal', 'one last', '--paths', 'lib/Last.pm', '--agent', 'agent-a');
is($rc, 0, 'claim in worktree one');
ok(-f "$claims/00000001.json", 'claim file present');
($rc) = git($repo, 'worktree', 'remove', '--force', $one);
is($rc, 0, 'worktree one removed');
($rc, $out) = claim_cmd($repo, 'list', '--json');
my $sj = $JSON->decode($out);
is(scalar(@{ $sj->{'claims'} }), 0, 'gone-worktree claim is not active');
is(scalar(@{ $sj->{'stale'} }), 1, 'gone-worktree claim is stale');
like($sj->{'stale'}[0]{'stale_reason'}, qr/worktree gone/, 'stale reason');
($rc, $out) = claim_cmd($repo, 'prune');
is($rc, 0, 'prune runs');
like($out, qr/pruned 00000001/, 'prune removes the stale claim');
ok(!-f "$claims/00000001.json", 'stale claim file removed');
($rc, $out) = claim_cmd($repo, 'prune');
like($out, qr/nothing stale/, 'second prune finds nothing');

# 10. The TTL marks a fresh claim stale when asked.
($rc, $out) = claim_cmd($two, 'claim', '--goal', 'ttl task', '--paths', 'lib/Ttl.pm', '--agent', 'agent-b');
is($rc, 0, 'fresh claim');
($rc, $out) = claim_cmd($two, 'list', '--ttl', '0', '--json');
my $tj = $JSON->decode($out);
is(scalar(@{ $tj->{'claims'} }), 0, 'ttl 0 hides the claim as active');
is(scalar(@{ $tj->{'stale'} }), 1, 'ttl 0 shows it stale');
($rc, $out) = claim_cmd($two, 'prune', '--ttl', '0');
like($out, qr/pruned 00000001/, 'prune --ttl 0 removes it');
ok(!-f "$claims/00000001.json", 'ttl-stale claim file removed');

# 11. release --worktree removes the claim of a worktree path (the lander's
# and worktree_gc's path), without an ownership check.
my $wt_path = "$repo/.worktrees/path";
($rc) = git($repo, 'worktree', 'add', '-q', $wt_path, '-b', 'agent/path');
is($rc, 0, 'fixture worktree path');
($rc, $out) = claim_cmd($wt_path, 'claim', '--goal', 'by path', '--paths', 'lib/Path.pm', '--agent', 'agent-a');
is($rc, 0, 'claim for worktree release');
($rc, $out) = claim_cmd($repo, 'release', '--worktree', $wt_path, '--json');
is($rc, 0, 'release --worktree exits 0');
my $rw = $JSON->decode($out);
is_deeply($rw->{'released'}, ['00000001'], 'release --worktree names the claim');
ok(!-f "$claims/00000001.json", 'the worktree claim file is removed');
($rc, $out) = claim_cmd($repo, 'release', '--worktree', $wt_path);
is($rc, 0, 'worktree release with no claim is not an error');
like($out, qr/no claim for/, 'and says there was none');

# 12. Help and unknown command.
($rc, $out) = claim_cmd($repo, '--help');
is($rc, 0, '--help exits 0');
like($out, qr/agent_claim\.pl/, 'help names the script');
($rc, $out) = claim_cmd($repo, 'wat');
is($rc, 2, 'unknown command is a usage error');
like($out, qr/unknown command/, 'unknown command is named');

done_testing;
