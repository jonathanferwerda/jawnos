#!/usr/bin/perl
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

# 2. The compact list shows only live claims; verbose adds worktrees and details.
($rc, $out) = claim_cmd($two, 'list');
is($rc, 0, 'list from worktree two');
like($out, qr/active \(1\)/, 'one active claim');
like($out, qr/camera shutter/, 'goal shown on the compact line');
like($out, qr/public\/js\/manager\/camera\.js/, 'paths shown on the compact line');
unlike($out, qr/\(no active claim\)/, 'compact list omits the worktree table');
unlike($out, qr/worktrees \(/, 'compact list omits unclaimed worktrees');
($rc, $out) = claim_cmd($two, 'list', '--verbose');
is($rc, 0, 'list --verbose');
like($out, qr/claim 00000001/, 'verbose worktree row names the claim');
like($out, qr/\(no active claim\)/, 'verbose lists an unclaimed worktree');
($rc, $out) = claim_cmd($two, 'list', '--json');
is($rc, 0, 'list --json');
my $lj = $JSON->decode($out);
is(scalar(@{ $lj->{'claims'} }), 1, 'json claims');
is($lj->{'claims'}[0]{'id'}, '00000001', 'json claim id');
is(scalar(@{ $lj->{'worktrees'} }), 0, 'compact json omits worktrees');
is(scalar(@{ $lj->{'stale'} }), 0, 'compact json omits stale claims');
($rc, $out) = claim_cmd($two, 'list', '--json', '--verbose');
is($rc, 0, 'list --json --verbose');
my $ljv = $JSON->decode($out);
ok(ref $ljv->{'worktrees'} eq 'ARRAY' && @{ $ljv->{'worktrees'} } >= 3, 'verbose json worktrees');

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
($rc, $out) = claim_cmd($two, 'list', '--verbose');
like($out, qr/HARD/, 'verbose list reports the hard overlap');

# 7. Release: own claim only on the worktree; another agent's claim needs --force.
($rc, $out) = claim_cmd($two, 'release');
is($rc, 1, 'release without the owner agent is refused');
like($out, qr/belongs to another agent or worktree/, 'names the reason');
like($out, qr/--agent agent-b/, 'the refusal suggests the owner agent');
ok(-f "$claims/00000002.json", 'the claim is kept');
($rc, $out) = claim_cmd($two, 'release', '--agent', 'agent-b');
is($rc, 0, 'release own claim with its agent');
like($out, qr/released 00000002/, 'release prints the id');
ok(!-f "$claims/00000002.json", 'released claim file removed');
($rc, $out) = claim_cmd($two, 'release', '--id', '1');
is($rc, 1, 'releasing another agent claim by id is refused');
like($out, qr/belongs to another agent or worktree/, 'names the reason');
like($out, qr/--agent agent-a/, 'the cross-worktree refusal suggests the owner agent');
ok(-f "$claims/00000001.json", 'foreign claim kept');
($rc, $out) = claim_cmd($two, 'release', '--id', '1', '--force');
is($rc, 0, 'release with --force removes it');
ok(!-f "$claims/00000001.json", 'forced release removed the file');
($rc, $out) = claim_cmd($two, 'release');
like($out, qr/no claim for/, 'releasing nothing is not an error');

# 7b. A scoped caller owns a bare-label claim of its client; a bare label
# cannot release a scoped claim.
($rc, $out) = claim_cmd($two, 'claim', '--goal', 'scoped owner', '--paths', 'lib/Scoped.pm', '--agent', 'mcp:zed/scopeq');
is($rc, 0, 'scoped claim') or diag($out);
my ($sid) = $out =~ /claimed (\d+)/;
($rc, $out) = claim_cmd($two, 'release', '--agent', 'mcp:zed');
is($rc, 1, 'a bare label cannot release a scoped claim');
like($out, qr/belongs to another agent or worktree/, 'the refusal names the reason');
like($out, qr/--agent mcp:zed\/scopeq/, 'the refusal suggests the scoped owner');
ok(-f "$claims/$sid.json", 'the scoped claim is kept');
($rc, $out) = claim_cmd($two, 'release', '--agent', 'mcp:zed/scopeq');
is($rc, 0, 'the scoped owner releases its claim') or diag($out);
ok(!-f "$claims/$sid.json", 'the scoped claim is removed');
($rc, $out) = claim_cmd($two, 'claim', '--goal', 'bare owner', '--paths', 'lib/BareOwner.pm', '--agent', 'mcp:zed');
is($rc, 0, 'bare-label claim') or diag($out);
my ($bid2) = $out =~ /claimed (\d+)/;
($rc, $out) = claim_cmd($two, 'release', '--agent', 'mcp:zed/scopeq');
is($rc, 0, 'a scoped caller releases a bare-label claim of its client') or diag($out);
ok(!-f "$claims/$bid2.json", 'the bare-label claim is removed');

# 7c. A worktree holding several claims prefers the caller's own claim.
{
	for my $c (
		{ id => '00000077', agent => 'agent-own', task => 'two', goal => 'own claim', paths => [ 'lib/Own.pm' ], worktree => $two, branch => 'agent/two' },
		{ id => '00000078', agent => 'agent-other', task => 'two', goal => 'other claim', paths => [ 'lib/Other2.pm' ], worktree => $two, branch => 'agent/two' },
	) {
		$c->{'shared'} = 0; $c->{'exclusive'} = 0; $c->{'started'} = time; $c->{'updated'} = time;
		$c->{'phase'} = 'working'; $c->{'lease_ttl'} = 1800; $c->{'pulse'} = time; $c->{'pulse_count'} = 1;
		write_file("$claims/$c->{'id'}.json", $JSON->encode($c));
	}
	($rc, $out) = claim_cmd($two, 'release', '--agent', 'agent-own');
	is($rc, 0, 'release prefers the caller own claim on a shared worktree') or diag($out);
	ok(!-f "$claims/00000077.json", 'the caller own claim is removed');
	ok(-f "$claims/00000078.json", 'the other agent claim is kept');
	unlink "$claims/00000078.json";
}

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
my $sd = $JSON->decode($out);
is(scalar(@{ $sd->{'claims'} }), 0, 'gone-worktree claim is not active');
is(scalar(@{ $sd->{'stale'} }), 0, 'compact json hides stale claims');
($rc, $out) = claim_cmd($repo, 'list', '--json', '--verbose');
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
($rc, $out) = claim_cmd($two, 'list', '--ttl', '0', '--json', '--verbose');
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

# 13. --shared co-editing: both claims opt in and the board recognizes it.
($rc, $out) = claim_cmd($two, 'claim', '--goal', 'coop a', '--paths', 'lib/Coop.pm', '--agent', 'agent-a', '--shared');
is($rc, 0, 'shared claim succeeds');
like($out, qr/shared: yes/, 'claim prints shared');
my $coop_a = json_file("$claims/00000001.json");
is($coop_a->{'shared'}, 1, 'shared recorded');
($rc, $out) = claim_cmd($wt_path, 'claim', '--goal', 'coop b', '--paths', 'lib/Coop.pm', '--agent', 'agent-b');
is($rc, 1, 'unshared request refused against shared holder');
like($out, qr/pass --shared to co-edit/, 'refusal suggests --shared');
($rc, $out) = claim_cmd($wt_path, 'claim', '--goal', 'coop b', '--paths', 'lib/Coop.pm', '--agent', 'agent-b', '--shared');
is($rc, 0, 'both shared succeeds');
like($out, qr/shares shared path/, 'shared overlap reported');
like($out, qr/00000001/, 'shared overlap names holder');
my $coop_b = json_file("$claims/00000002.json");
is($coop_b->{'shared'}, 1, 'second shared recorded');
($rc, $out) = claim_cmd($repo, 'list', '--verbose');
like($out, qr/SHARED/, 'verbose list reports the shared overlap');
like($out, qr/shared: yes/, 'verbose list shows the shared flag');
($rc, $out) = claim_cmd($repo, 'check', '--paths', 'lib/Coop.pm', '--agent', 'agent-a');
is($rc, 1, 'check without --shared sees a hard overlap');
($rc, $out) = claim_cmd($repo, 'check', '--paths', 'lib/Coop.pm', '--shared');
is($rc, 0, 'check --shared allows the shared co-edit');
like($out, qr/shares shared path/, 'check --shared reports the shared claim');
like($out, qr/shared:/, 'check --shared prints the summary');
($rc, $out) = claim_cmd($repo, 'check', '--paths', 'lib/Coop.pm', '--shared', '--json');
is($rc, 0, 'check --shared --json exits 0');
my $shared_json = $JSON->decode($out);
is(scalar(@{ $shared_json->{'shared'} }), 2, 'json shared overlaps listed');

# 13b. --exclusive keeps a claim's paths exclusive even where prose/hot would allow.
my $excl_a = "$repo/.worktrees/excl-a";
my $excl_b = "$repo/.worktrees/excl-b";
($rc) = git($repo, 'worktree', 'add', '-q', $excl_a, '-b', 'agent/excl-a');
is($rc, 0, 'fixture worktree excl-a');
($rc) = git($repo, 'worktree', 'add', '-q', $excl_b, '-b', 'agent/excl-b');
is($rc, 0, 'fixture worktree excl-b');
($rc, $out) = claim_cmd($excl_a, 'claim',
	'--goal', 'exclusive doc rewrite', '--paths', 'docs/roadmap.md', '--agent', 'agent-a', '--exclusive');
is($rc, 0, 'exclusive claim succeeds');
like($out, qr/claimed 00000003/, 'exclusive claim id');
like($out, qr/exclusive: yes/, 'claim prints exclusive');
my $excl_json = json_file("$claims/00000003.json");
is($excl_json->{'exclusive'}, 1, 'exclusive recorded on the claim');
($rc, $out) = claim_cmd($excl_b, 'claim',
	'--goal', 'doc rewrite', '--paths', 'docs/roadmap.md', '--agent', 'agent-b');
is($rc, 1, 'overlap with an exclusive doc claim is refused');
like($out, qr/refused:/, 'exclusive refusal is named');
like($out, qr/exclusive: yes/, 'refusal shows the holder is exclusive');
like($out, qr/--exclusive/, 'refusal hint points at --exclusive');
ok(!-f "$claims/00000004.json", 'exclusive refusal writes nothing');
($rc, $out) = claim_cmd($excl_b, 'claim',
	'--goal', 'doc rewrite', '--paths', 'docs/roadmap.md', '--agent', 'agent-b', '--shared');
is($rc, 1, 'shared does not admit an exclusive holder');
($rc, $out) = claim_cmd($repo, 'check', '--paths', 'docs/roadmap.md', '--json');
is($rc, 1, 'check refuses a path held exclusively');
my $excl_chk = $JSON->decode($out);
is($excl_chk->{'conflicts'}[0]{'claim'}{'exclusive'}, 1, 'check json carries the exclusive holder');
($rc, $out) = claim_cmd($repo, 'list', '--verbose');
like($out, qr/exclusive: yes \(no overlap until released\)/, 'verbose list shows the exclusive flag');
($rc, $out) = claim_cmd($excl_a, 'claim', '--goal', 'exclusive doc rewrite', '--agent', 'agent-a', '--no-exclusive');
is($rc, 0, '--no-exclusive turns it off on a refresh');
my $excl_off = json_file("$claims/00000003.json");
is($excl_off->{'exclusive'}, 0, 'exclusive cleared');
($rc, $out) = claim_cmd($excl_b, 'claim',
	'--goal', 'doc rewrite', '--paths', 'docs/roadmap.md', '--agent', 'agent-b');
is($rc, 0, 'doc overlap is allowed again once exclusive is off');
like($out, qr/shares doc path/, 'the overlap returns to a doc share');
($rc, $out) = claim_cmd($excl_b, 'claim',
	'--goal', 'hot exclusive', '--paths', 'lib/JawnOS/Manager/Index.pm', '--agent', 'agent-b', '--exclusive');
is($rc, 0, 'exclusive hot claim succeeds');
($rc, $out) = claim_cmd($excl_a, 'claim',
	'--goal', 'hot edit', '--paths', 'lib/JawnOS/Manager/Index.pm', '--agent', 'agent-a');
is($rc, 1, 'exclusive also refuses a hot-path overlap');
like($out, qr/exclusive: yes/, 'hot refusal names exclusivity');
($rc, $out) = claim_cmd($excl_a, 'warn', '--paths', 'lib/JawnOS/Manager/Index.pm', '--json');
my $excl_warn = $JSON->decode($out);
is($excl_warn->{'warnings'}[0]{'exclusive'}, 1, 'warn carries the exclusive flag');
($rc, $out) = claim_cmd($excl_a, 'release', '--agent', 'agent-a');
($rc, $out) = claim_cmd($excl_b, 'release', '--agent', 'agent-b');
git($repo, 'worktree', 'remove', '--force', $excl_a);
git($repo, 'worktree', 'remove', '--force', $excl_b);

# 14. Messages: a directed note is stored beside claims and read by inbox.
($rc, $out) = claim_cmd($two, 'message', '--to', '00000002', '--text', 'changing lib/Coop.pm next', '--agent', 'agent-a');
is($rc, 0, 'message sends');
like($out, qr/message 00000001/, 'message prints its id');
like($out, qr/agent-a -> 00000002/, 'message names sender and target');
ok(-f "$claims/messages/00000001.json", 'message stored in shared messages dir');
my $m1 = json_file("$claims/messages/00000001.json");
is($m1->{'from'}, 'agent-a', 'message sender');
is($m1->{'text'}, 'changing lib/Coop.pm next', 'message text');
is_deeply($m1->{'to_claims'}, ['00000002'], 'message resolves the target claim');
like($m1->{'warranty'}, qr/^\d+$/, 'message carries a warranty');
cmp_ok($m1->{'warranty'}, '>', $m1->{'time'}, 'the warranty is ahead of the write time');
($rc, $out) = claim_cmd($wt_path, 'inbox', '--agent', 'agent-b');
is($rc, 0, 'inbox runs');
like($out, qr/changing lib\/Coop\.pm next/, 'inbox shows the message by claim id');
($rc, $out) = claim_cmd($two, 'inbox', '--agent', 'agent-z');
like($out, qr/no messages/, 'inbox filters unrelated worktree and agent');
($rc, $out) = claim_cmd($two, 'message', '--to', 'agent-b', '--text', 'agent note', '--agent', 'agent-a');
is($rc, 0, 'message by agent');
($rc, $out) = claim_cmd($repo, 'inbox', '--agent', 'agent-b');
like($out, qr/agent note/, 'inbox matches an agent target');
($rc, $out) = claim_cmd($repo, 'inbox', '--all', '--json');
my $all_json = $JSON->decode($out);
is(scalar(@{ $all_json->{'messages'} }), 2, 'inbox --all shows every message');
($rc, $out) = claim_cmd($repo, 'message', '--text', 'x');
is($rc, 2, 'message needs --to');
($rc, $out) = claim_cmd($repo, 'message', '--to', '00000001');
is($rc, 2, 'message needs --text');

# 15. Priority: high is stored, reported and marked in inbox; other values refused.
($rc, $out) = claim_cmd($two, 'message', '--to', '00000002', '--text', 'stop and coordinate',
	'--agent', 'agent-a', '--priority', 'high');
is($rc, 0, 'high-priority message sends');
like($out, qr/priority: high/, 'message reports high priority');
my $m_hi = json_file("$claims/messages/00000003.json");
is($m_hi->{'priority'}, 'high', 'priority stored in the message file');
is($m1->{'priority'}, 'normal', 'an unprioritised message records normal');
($rc, $out) = claim_cmd($wt_path, 'inbox', '--agent', 'agent-b');
like($out, qr/\[high\][^\n]*agent-a -> 00000002/, 'inbox marks the high-priority message');
like($out, qr/stop and coordinate/, 'inbox shows the high-priority text');
($rc, $out) = claim_cmd($two, 'message', '--to', '00000002', '--text', 'x', '--priority', 'urgent');
is($rc, 2, 'unknown priority is refused');
like($out, qr/priority must be normal, high or emergency/, 'refusal names the choices');

# 16. Emergency broadcasts to every agent; --to is optional.
($rc, $out) = claim_cmd($two, 'message', '--text', 'stop everything', '--agent', 'agent-a', '--priority', 'emergency');
is($rc, 0, 'emergency message sends without --to');
like($out, qr/priority: emergency \(broadcast to all\)/, 'message reports the broadcast');
my $m_em = json_file("$claims/messages/00000004.json");
is($m_em->{'priority'}, 'emergency', 'emergency priority stored');
is($m_em->{'to'}, 'all', 'emergency defaults its to to all');
($rc, $out) = claim_cmd($repo, 'inbox', '--agent', 'agent-z');
like($out, qr/\[emergency\][^\n]*agent-a -> all/, 'inbox shows an emergency to an unrelated agent');
like($out, qr/stop everything/, 'inbox shows the emergency text');
unlike($out, qr/agent note/, 'inbox still hides unrelated normal notes');
($rc, $out) = claim_cmd($repo, 'inbox', '--all', '--json');
my $all_em = $JSON->decode($out);
my ($em_json) = grep { ($_->{'id'} // '') eq '00000004' } @{ $all_em->{'messages'} };
is($em_json->{'priority'}, 'emergency', 'inbox json carries the emergency priority');
($rc, $out) = claim_cmd($two, 'message', '--to', '00000002', '--text', 'no warranty note', '--agent', 'agent-a', '--no-warranty');
is($rc, 0, 'message --no-warranty sends');
my $m_nowarranty = json_file("$claims/messages/00000005.json");
is($m_nowarranty->{'warranty'}, 0, '--no-warranty stores a zero warranty');
($rc, $out) = claim_cmd($two, 'message', '--to', '00000002', '--text', 'short warranty', '--agent', 'agent-a', '--warranty', '60');
is($rc, 0, 'message --warranty SECONDS sends');
my $m_shortwarranty = json_file("$claims/messages/00000006.json");
is($m_shortwarranty->{'warranty'}, $m_shortwarranty->{'time'} + 60, '--warranty sets the expiry from the write time');
($rc, $out) = claim_cmd($repo, 'show', '--id', '00000001', '--json');
is($rc, 0, 'show prints a stored message');
my $shown = $JSON->decode($out);
is($shown->{'message'}{'id'}, '00000001', 'show --json returns the message');
($rc, $out) = claim_cmd($repo, 'show', '--id', '00000001');
like($out, qr/changing lib\/Coop\.pm next/, 'show prints the message text');
like($out, qr/warranty: \d+/, 'show prints the warranty');
($rc, $out) = claim_cmd($repo, 'show', '--id', '00009999');
is($rc, 1, 'show refuses an unknown message id');

# 16. Doc/prose paths are shared like hot files: overlap is reported, never refused.
my $doc_a = "$repo/.worktrees/doc-a";
my $doc_b = "$repo/.worktrees/doc-b";
($rc) = git($repo, 'worktree', 'add', '-q', $doc_a, '-b', 'agent/doc-a');
is($rc, 0, 'fixture worktree doc-a');
($rc) = git($repo, 'worktree', 'add', '-q', $doc_b, '-b', 'agent/doc-b');
is($rc, 0, 'fixture worktree doc-b');
($rc, $out) = claim_cmd($doc_a, 'claim',
	'--goal', 'doc edit a', '--paths', 'docs/AGENTS-concurrency.md,AGENTS.md', '--agent', 'agent-a');
is($rc, 0, 'doc claim succeeds');
like($out, qr/claimed 00000003/, 'doc claim id');
($rc, $out) = claim_cmd($doc_b, 'claim',
	'--goal', 'doc edit b', '--paths', 'docs/*', '--agent', 'agent-b');
is($rc, 0, 'doc overlap is allowed');
like($out, qr/shares doc path/, 'doc overlap is reported');
like($out, qr/AGENTS-concurrency\.md/, 'doc overlap names the shared doc');
like($out, qr/00000003/, 'doc overlap names the holder');
ok(-f "$claims/00000004.json", 'doc overlap claim written');
($rc, $out) = claim_cmd($repo, 'list', '--verbose');
like($out, qr/^  DOC\s+00000003/m, 'verbose list reports the doc overlap as DOC');
unlike($out, qr/^  HARD\s+0000000[34]/m, 'doc overlap is not listed as HARD');
($rc, $out) = claim_cmd($doc_a, 'check', '--paths', 'AGENTS.md');
is($rc, 0, 'check allows a doc-only overlap');
like($out, qr/shares doc path/, 'check reports the doc share');
like($out, qr/doc: prose overlap/, 'check prints the doc summary');
($rc, $out) = claim_cmd($repo, 'check', '--paths', 'AGENTS.md', '--json');
is($rc, 0, 'check --json exits 0 on a doc overlap');
my $doc_json = $JSON->decode($out);
is(scalar(@{ $doc_json->{'conflicts'} }), 0, 'json conflicts empty for a doc overlap');
ok(scalar(@{ $doc_json->{'doc'} }) >= 1, 'json doc overlaps listed');
($rc, $out) = claim_cmd($doc_a, 'warn', '--paths', 'docs/notes.md', '--json');
my $doc_warn = $JSON->decode($out);
is($doc_warn->{'warnings'}[0]{'kind'}, 'doc', 'warn reports the doc kind');
like(join(' ', @{ $doc_warn->{'warnings'}[0]{'paths'} }), qr/docs\/notes\.md/, 'warn still names the doc');
($rc, $out) = claim_cmd($doc_b, 'claim',
	'--goal', 'doc plus code', '--paths', 'docs/notes.md,lib/Foo.pm', '--agent', 'agent-b');
is($rc, 0, 'claim with a doc and a free code path succeeds');
($rc, $out) = claim_cmd($doc_a, 'claim',
	'--goal', 'doc plus code b', '--paths', 'docs/notes.md,lib/Foo.pm', '--agent', 'agent-a');
is($rc, 1, 'a code overlap beside a doc still refuses');
like($out, qr/refused:/, 'mixed refusal is named');
like($out, qr/lib\/Foo\.pm/, 'mixed refusal names the code path');
like($out, qr/shares doc path/, 'mixed refusal still reports the doc share');
($rc, $out) = claim_cmd($repo, 'check', '--paths', 'docs/notes.md,lib/Foo.pm');
is($rc, 1, 'check refuses a mixed doc and code overlap');
like($out, qr/lib\/Foo\.pm/, 'mixed check names the code path');

# 17. Topic, paths, task and limit narrow the compact list.
($rc, $out) = claim_cmd($repo, 'list', '--topic', 'doc edit a');
like($out, qr/00000003/, 'topic matches the goal');
unlike($out, qr/00000004/, 'topic excludes a non-matching claim');
like($out, qr/matching/, 'a filtered list says it is filtered');
($rc, $out) = claim_cmd($repo, 'list', '--topic', 'docs/notes.md');
like($out, qr/00000004/, 'topic matches a path');
($rc, $out) = claim_cmd($repo, 'list', '--paths', 'lib/Foo.pm');
like($out, qr/00000004/, 'paths filter keeps a claim on that path');
unlike($out, qr/00000003/, 'paths filter drops other claims');
($rc, $out) = claim_cmd($repo, 'list', '--task', 'doc-a');
like($out, qr/00000003/, 'task filter matches the task');
unlike($out, qr/00000004/, 'task filter drops another task');
($rc, $out) = claim_cmd($repo, 'list', '--limit', '1');
like($out, qr/0000000[34]/, 'limit shows one claim');
like($out, qr/3 more active/, 'and counts the rest');
($rc, $out) = claim_cmd($repo, 'list', '--json', '--topic', 'doc edit a');
my $filtered = $JSON->decode($out);
is($filtered->{'filtered'}, JSON::PP::true, 'json marks a filtered list');
is(scalar(@{ $filtered->{'claims'} }), 1, 'json topic filter keeps one claim');

# 18. --within keeps claims updated inside a window, stale ones included.
{
	my $now_w = time();
	my @wclaims = (
		{ id => '00000080', agent => 'agent-c', task => 'recent-task', goal => 'jawn-web recent',
		  paths => ['lib/JawnWeb.pm'], worktree => $two, branch => 'agent/two',
		  started => $now_w - 600, updated => $now_w - 600, pulse => $now_w,
		  phase => 'working', lease_ttl => 1800, pulse_count => 1, shared => 0, exclusive => 0 },
		{ id => '00000081', agent => 'agent-c', task => 'stale-task', goal => 'jawn-web stale recent',
		  paths => ['lib/JawnWeb.pm'], worktree => $two, branch => 'agent/two',
		  started => $now_w - 7200, updated => $now_w - 7200, pulse => $now_w - 3600,
		  phase => 'working', lease_ttl => 1800, pulse_count => 1, shared => 0, exclusive => 0 },
		{ id => '00000082', agent => 'agent-c', task => 'old-task', goal => 'jawn-web old',
		  paths => ['lib/JawnOld.pm'], worktree => $two, branch => 'agent/two',
		  started => $now_w - 72000, updated => $now_w - 72000, pulse => $now_w,
		  phase => 'working', lease_ttl => 1800, pulse_count => 1, shared => 0, exclusive => 0 },
	);
	write_file("$claims/$_->{'id'}.json", $JSON->encode($_)) for @wclaims;

	($rc, $out) = claim_cmd($repo, 'list', '--topic', 'jawn-web', '--within', '12h');
	is($rc, 0, 'list --within 12h runs');
	like($out, qr/within 12h/, 'the header names the window');
	like($out, qr/00000080/, 'within keeps a live claim inside the window');
	like($out, qr/stale within 12h \(1\)/, 'within lists the matching stale claim');
	like($out, qr/00000081/, 'the stale claim inside the window is shown');
	like($out, qr/stale: no pulse/, 'the stale row names why it is stale');
	unlike($out, qr/00000082/, 'a claim older than the window is excluded even if stale');

	($rc, $out) = claim_cmd($repo, 'list', '--topic', 'jawn-web', '--within', '30m');
	like($out, qr/00000080/, 'a short window keeps the recent live claim');
	unlike($out, qr/00000081/, 'a short window drops the 2h stale claim');

	($rc, $out) = claim_cmd($repo, 'list', '--topic', 'jawn-web', '--within', '24h');
	like($out, qr/00000082/, 'a longer window finds an older stale claim independent of the TTL');
	like($out, qr/stale within 24h \(2\)/, 'both stale claims match a 24h window');

	($rc, $out) = claim_cmd($repo, 'list', '--topic', 'jawn-web', '--within', '12h', '--json');
	my $wj = $JSON->decode($out);
	is($wj->{'within'}, 43200, 'json carries the parsed window seconds');
	is(scalar(@{ $wj->{'claims'} }), 1, 'json within keeps one live claim');
	is(scalar(@{ $wj->{'stale'} }), 1, 'json within includes the matching stale claim');

	($rc, $out) = claim_cmd($repo, 'list', '--within', 'soon');
	is($rc, 2, 'a bad within duration is a usage error');
	like($out, qr/within must be a duration/, 'the refusal names the duration shape');

	unlink "$claims/$_->{'id'}.json" for @wclaims;
}

# 19. Test-file paths are shared like hot files: overlap reported, never refused.
my $test_a = "$repo/.worktrees/test-a";
my $test_b = "$repo/.worktrees/test-b";
($rc) = git($repo, 'worktree', 'add', '-q', $test_a, '-b', 'agent/test-a');
is($rc, 0, 'fixture worktree test-a');
($rc) = git($repo, 'worktree', 'add', '-q', $test_b, '-b', 'agent/test-b');
is($rc, 0, 'fixture worktree test-b');
($rc, $out) = claim_cmd($test_a, 'claim',
	'--goal', 'test edit a', '--paths', 't/2111-agent-claim.t', '--agent', 'agent-t1');
is($rc, 0, 'test claim succeeds');
like($out, qr/claimed /, 'test claim prints its id');
($rc, $out) = claim_cmd($test_b, 'claim',
	'--goal', 'test edit b', '--paths', 't/*', '--agent', 'agent-t2');
is($rc, 0, 'test overlap is allowed');
like($out, qr/shares hot path/, 'test overlap is reported as shared');
like($out, qr/2111-agent-claim/, 'test overlap names the shared test');
($rc, $out) = claim_cmd($repo, 'check', '--paths', 't/2111-agent-claim.t');
is($rc, 0, 'check allows a test-only overlap');
like($out, qr/shares hot path/, 'check reports the test share');
($rc, $out) = claim_cmd($repo, 'check', '--paths', 't/2111-agent-claim.t', '--json');
is($rc, 0, 'check --json exits 0 on a test overlap');
my $test_json = $JSON->decode($out);
is(scalar(@{ $test_json->{'conflicts'} }), 0, 'json conflicts empty for a test overlap');
ok(scalar(@{ $test_json->{'hot'} }) >= 1, 'json test overlaps listed as hot');
($rc, $out) = claim_cmd($test_a, 'warn', '--paths', 't/fixtures/example.json', '--json');
my $test_warn = $JSON->decode($out);
is($test_warn->{'warnings'}[0]{'kind'}, 'hot', 'warn reports the test kind as hot');
($rc, $out) = claim_cmd($test_a, 'release', '--agent', 'agent-t1');
($rc, $out) = claim_cmd($test_b, 'release', '--agent', 'agent-t2');
($rc, $out) = claim_cmd($test_a, 'claim',
	'--goal', 'exclusive test edit', '--paths', 't/2111-agent-claim.t', '--agent', 'agent-t1', '--exclusive');
is($rc, 0, 'exclusive test claim succeeds');
($rc, $out) = claim_cmd($test_b, 'claim',
	'--goal', 'test edit c', '--paths', 't/2111-agent-claim.t', '--agent', 'agent-t2');
is($rc, 1, 'exclusive test claim still refuses');
like($out, qr/exclusive: yes/, 'test refusal names exclusivity');
($rc, $out) = claim_cmd($test_a, 'release', '--agent', 'agent-t1');
git($repo, 'worktree', 'remove', '--force', $test_a);
git($repo, 'worktree', 'remove', '--force', $test_b);

# 20. Inbox lists messages newest first and caps the list at 10 unless
# --limit or --all says otherwise.
{
	my $now_i = time();
	my $mdir = "$claims/messages";
	my $stash = "$claims/messages.stash";
	rename($mdir, $stash) or die "stash messages: $!";
	make_path($mdir);
	for my $n (1 .. 12) {
		my $id = sprintf('000091%02d', $n);
		write_file("$claims/messages/$id.json", $JSON->encode({
			id => $id, from => 'agent-sender', to => 'agent-inbox',
			text => "inbox note $n", time => $now_i - (13 - $n) * 60,
		}));
	}
	($rc, $out) = claim_cmd($repo, 'inbox', '--agent', 'agent-inbox');
	is($rc, 0, 'inbox runs with many messages');
	my @shown = $out =~ /^(000091\d\d)\s/mg;
	is_deeply(\@shown,
		[ map { sprintf('000091%02d', $_) } (12, 11, 10, 9, 8, 7, 6, 5, 4, 3) ],
		'inbox shows the newest 10 messages, newest first');
	like($out, qr/2 older hidden/, 'inbox counts the hidden older notes');
	($rc, $out) = claim_cmd($repo, 'inbox', '--agent', 'agent-inbox', '--limit', '3');
	my @three = $out =~ /^(000091\d\d)\s/mg;
	is_deeply(\@three, [ '00009112', '00009111', '00009110' ], '--limit 3 shows the three newest');
	like($out, qr/9 older hidden/, 'limit footer counts the rest');
	($rc, $out) = claim_cmd($repo, 'inbox', '--agent', 'agent-inbox', '--limit', '0');
	my @all = $out =~ /^(000091\d\d)\s/mg;
	is(scalar(@all), 12, '--limit 0 shows every message');
	unlike($out, qr/older hidden/, 'no footer when everything is shown');
	($rc, $out) = claim_cmd($repo, 'inbox', '--agent', 'agent-inbox', '--all');
	my @every = $out =~ /^(000091\d\d)\s/mg;
	is(scalar(@every), 12, '--all shows every message');
	is($every[0], '00009112', '--all is still newest first');
	($rc, $out) = claim_cmd($repo, 'inbox', '--agent', 'agent-inbox', '--json');
	my $ij = $JSON->decode($out);
	is($ij->{'total'}, 12, 'inbox json reports the total before the cap');
	is(scalar(@{ $ij->{'messages'} }), 10, 'inbox json carries the default 10');
	is($ij->{'messages'}[0]{'id'}, '00009112', 'inbox json is newest first');
	is($ij->{'messages'}[9]{'id'}, '00009103', 'inbox json ends at the tenth newest');
	($rc, $out) = claim_cmd($repo, 'inbox', '--agent', 'agent-inbox', '--json', '--limit', '2');
	my $ij2 = $JSON->decode($out);
	is(scalar(@{ $ij2->{'messages'} }), 2, 'inbox json respects --limit');
	($rc, $out) = claim_cmd($repo, 'inbox', '--agent', 'agent-inbox', '--limit', 'many');
	is($rc, 2, 'a non-numeric inbox limit is refused');
	like($out, qr/limit must be a number/, 'and names the limit rule');
	unlink "$mdir/$_.json" for map { sprintf('000091%02d', $_) } (1 .. 12);
	rmdir($mdir) or die "rmdir messages: $!";
	rename($stash, $mdir) or die "restore messages: $!";
}

# 21. Per-file claim areas (--areas path#symbol / path#start-end): both sides
# must declare areas for the exact same file and every pair must be provably
# disjoint, else the whole-file rule stands.
{
	my $area_c = "$repo/.worktrees/area-c";
	my $area_d = "$repo/.worktrees/area-d";
	($rc) = git($repo, 'worktree', 'add', '-q', $area_c, '-b', 'agent/area-c');
	is($rc, 0, 'fixture worktree area-c');
	($rc) = git($repo, 'worktree', 'add', '-q', $area_d, '-b', 'agent/area-d');
	is($rc, 0, 'fixture worktree area-d');

	($rc, $out) = claim_cmd($two, 'claim', '--goal', 'area alpha',
		'--paths', 'lib/BigAreas.pm', '--areas', 'lib/BigAreas.pm#alphaSym', '--agent', 'agent-a');
	is($rc, 0, 'area claim succeeds') or diag($out);
	like($out, qr/areas: lib\/BigAreas\.pm#alphaSym/, 'claim prints its areas');
	my $area_a = json_file("$claims/00000001.json");
	is_deeply($area_a->{'areas'}, ['lib/BigAreas.pm#alphaSym'], 'areas stored on the claim');
	($rc, $out) = claim_cmd($area_c, 'claim', '--goal', 'area beta',
		'--paths', 'lib/BigAreas.pm', '--areas', 'lib/BigAreas.pm#betaSym', '--agent', 'agent-b');
	is($rc, 0, 'disjoint symbol area on the same file is allowed') or diag($out);
	like($out, qr/shares disjoint area/, 'disjoint area overlap is reported');
	like($out, qr/betaSym vs alphaSym \(disjoint\)/, 'the report names both areas');
	($rc, $out) = claim_cmd($repo, 'list', '--verbose');
	like($out, qr/^  AREA\s+/m, 'verbose list reports the area overlap as AREA');
	($rc, $out) = claim_cmd($repo, 'list');
	like($out, qr/\[areas: lib\/BigAreas\.pm#alphaSym\]/, 'compact list flags the declared areas');

	($rc, $out) = claim_cmd($area_d, 'claim', '--goal', 'area alpha again',
		'--paths', 'lib/BigAreas.pm', '--areas', 'lib/BigAreas.pm#alphaSym', '--agent', 'agent-c');
	is($rc, 1, 'the same symbol area is refused');
	like($out, qr/refused:/, 'same-area refusal is named');
	($rc, $out) = claim_cmd($area_d, 'claim', '--goal', 'whole file claim',
		'--paths', 'lib/BigAreas.pm', '--agent', 'agent-c');
	is($rc, 1, 'a claim without areas still refuses against an area claim');
	($rc, $out) = claim_cmd($area_d, 'claim', '--goal', 'area gamma',
		'--paths', 'lib/BigAreas.pm', '--areas', 'lib/BigAreas.pm#gammaSym', '--agent', 'agent-c');
	is($rc, 0, 'a third disjoint symbol is allowed') or diag($out);

	($rc, $out) = claim_cmd($repo, 'check', '--paths', 'lib/BigAreas.pm', '--areas', 'lib/BigAreas.pm#deltaSym');
	is($rc, 0, 'check with a disjoint area exits 0');
	like($out, qr/area: same file, disjoint declared areas/, 'check names the area share');
	($rc, $out) = claim_cmd($repo, 'check', '--paths', 'lib/BigAreas.pm', '--areas', 'lib/BigAreas.pm#deltaSym', '--json');
	my $area_chk = $JSON->decode($out);
	is($area_chk->{'ok'}, JSON::PP::true, 'check json ok for disjoint areas');
	is(scalar(@{ $area_chk->{'area'} }), 3, 'check json lists every disjoint area holder');
	($rc, $out) = claim_cmd($repo, 'check', '--paths', 'lib/BigAreas.pm');
	is($rc, 1, 'check without areas sees the whole-file conflict');
	($rc, $out) = claim_cmd($area_d, 'warn', '--paths', 'lib/BigAreas.pm', '--json');
	my $area_warn = $JSON->decode($out);
	is(scalar(@{ $area_warn->{'warnings'} }), 0, 'warn inherits the worktree claim areas and stays quiet');
	($rc, $out) = claim_cmd($repo, 'warn', '--paths', 'lib/BigAreas.pm', '--areas', 'lib/BigAreas.pm#epsilonSym', '--json');
	$area_warn = $JSON->decode($out);
	is(scalar(@{ $area_warn->{'warnings'} }), 0, 'warn with disjoint areas lists no area-only warnings');
	($rc, $out) = claim_cmd($repo, 'warn', '--paths', 'lib/BigAreas.pm', '--json');
	$area_warn = $JSON->decode($out);
	ok(scalar(@{ $area_warn->{'warnings'} }) >= 1, 'warn without areas still names the holders');
	is_deeply($area_warn->{'warnings'}[0]{'areas'}, ['lib/BigAreas.pm#alphaSym'], 'warn carries the holder areas');

	# Ranges: disjoint ranges prove, overlapping ranges and symbol-vs-range do not.
	($rc, $out) = claim_cmd($two, 'claim', '--goal', 'area range low', '--paths', 'lib/BigAreas.pm',
		'--areas', 'lib/BigAreas.pm#100-200', '--agent', 'agent-a', '--force');
	is($rc, 0, 'owner refreshes to a line range with --force past the mixed-form overlap') or diag($out);
	($rc, $out) = claim_cmd($area_c, 'claim', '--goal', 'area range high', '--paths', 'lib/BigAreas.pm',
		'--areas', 'lib/BigAreas.pm#201-300', '--agent', 'agent-b', '--force');
	is($rc, 0, 'second holder refreshes to the disjoint range') or diag($out);
	($rc, $out) = claim_cmd($area_d, 'claim', '--goal', 'area range overlap', '--paths', 'lib/BigAreas.pm',
		'--areas', 'lib/BigAreas.pm#150-250', '--agent', 'agent-c');
	is($rc, 1, 'an overlapping range against range holders is refused');
	($rc, $out) = claim_cmd($area_d, 'claim', '--goal', 'area range clear', '--paths', 'lib/BigAreas.pm',
		'--areas', 'lib/BigAreas.pm#301-400', '--agent', 'agent-c');
	is($rc, 0, 'a disjoint range against range holders is allowed') or diag($out);
	($rc, $out) = claim_cmd($area_d, 'claim', '--goal', 'area symbol clear', '--paths', 'lib/BigAreas.pm',
		'--areas', 'lib/BigAreas.pm#gammaSym', '--agent', 'agent-c');
	is($rc, 1, 'a symbol against range holders is not provable either');

	# Exclusive reads on the declared area: a disjoint area still gets in.
	($rc, $out) = claim_cmd($two, 'claim', '--goal', 'area range low', '--areas', 'lib/BigAreas.pm#100-200',
		'--agent', 'agent-a', '--exclusive', '--force');
	is($rc, 0, 'holder marks its range exclusive') or diag($out);
	($rc, $out) = claim_cmd($area_c, 'claim', '--goal', 'area range high', '--areas', 'lib/BigAreas.pm#201-300',
		'--agent', 'agent-b');
	is($rc, 0, 'a disjoint range is allowed beside an exclusive area') or diag($out);
	like($out, qr/shares disjoint area/, 'the exclusive holder is reported as an area share');

	# Malformed areas are a usage error, and --areas '' clears them.
	($rc, $out) = claim_cmd($area_d, 'claim', '--areas', 'lib/BigAreas.pm#300-100', '--agent', 'agent-c');
	is($rc, 2, 'a backwards range is a usage error');
	like($out, qr/areas must be path#symbol or path#start-end/, 'the usage error names the shape');
	($rc, $out) = claim_cmd($area_d, 'claim', '--areas', 'lib/BigAreas.pm', '--agent', 'agent-c');
	is($rc, 2, 'an area without a #area is a usage error');
	($rc, $out) = claim_cmd($area_d, 'claim', '--goal', 'clear areas fixture', '--paths', 'lib/ClearAreas.pm',
		'--areas', 'lib/ClearAreas.pm#onlySym', '--agent', 'agent-c');
	is($rc, 0, 'a lone area claim on a fresh file succeeds') or diag($out);
	($rc, $out) = claim_cmd($area_d, 'claim', '--goal', 'clear areas fixture', '--areas', '', '--agent', 'agent-c');
	is($rc, 0, 'refresh with --areas empty succeeds') or diag($out);
	my ($d_claim) = grep { ($_->{'worktree'} // '') eq $area_d } map { json_file($_) } glob("$claims/*.json");
	ok($d_claim && !exists $d_claim->{'areas'}, '--areas empty clears the declared areas');

	# A legacy claim with no areas field at all reads as a whole-file claim.
	{
		my $legacy = { id => '00000090', agent => 'agent-legacy', task => 'legacy', goal => 'legacy area claim',
			paths => ['lib/LegacyAreas.pm'], worktree => $two, branch => 'agent/two',
			started => time, updated => time, pulse => time, phase => 'working', lease_ttl => 3600 };
		write_file("$claims/00000090.json", $JSON->encode($legacy));
		($rc, $out) = claim_cmd($area_d, 'claim', '--goal', 'legacy area overlap', '--paths', 'lib/LegacyAreas.pm',
			'--areas', 'lib/LegacyAreas.pm#someSym', '--agent', 'agent-c');
		is($rc, 1, 'an area against a legacy no-areas claim falls back to the whole-file refusal');
		unlink "$claims/00000090.json";
	}
}

# 17. A claim row shows its agent's human-readable name (when the agent has
# taken one) instead of the bare agent id; the id stays on the JSON row.
{
	write_file("$claims/names.json", $JSON->encode({
		'ada test' => { name => 'Ada Test', agent => 'agent-a', updated_at => time },
	}));
	($rc, $out) = claim_cmd($two, 'list');
	is($rc, 0, 'list with a named agent');
	my ($named_line) = grep { /00000001/ } split /\n/, $out;
	like($named_line // '', qr/Ada Test/, 'the compact line shows the human name');
	unlike($named_line // '', qr/agent-a/, 'and not the bare agent id');
	($rc, $out) = claim_cmd($two, 'list', '--json');
	my $nj = $JSON->decode($out);
	my ($named) = grep { ($_->{'id'} // '') eq '00000001' } @{ $nj->{'claims'} };
	is($named->{'name'} // '', 'Ada Test', 'the json row carries the name');
	is($named->{'agent'} // '', 'agent-a', 'the json row still carries the bare agent id');
	($rc, $out) = claim_cmd($two, 'list', '--topic', 'ada');
	like($out, qr/Ada Test/, 'a topic search matches the human name');
	unlink "$claims/names.json";
}

done_testing;
