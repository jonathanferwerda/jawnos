# tests-for: scripts/worktree_gc.pl
# covers:    the sweep - it removes only a landed, clean, unused worktree, and it
#            never touches the primary, unmerged work, or uncommitted files;
#            the remote sweep also takes landed publish/* refs, locally too

use strict;
use warnings;

use Cwd qw(getcwd);
use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use File::Path qw(make_path);
use File::Slurp qw(write_file);
use File::Temp qw(tempdir);
use IPC::Open3 qw(open3);
use JSON::PP ();
use Symbol qw(gensym);
use Test::More;

my $script = "$FindBin::Bin/../scripts/worktree_gc.pl";

sub sh {
	# Git exports GIT_DIR to the pre-push hook that runs this suite. Without this
	# clear, `git -C <temp>` still acts on the live checkout.
	delete local $ENV{'GIT_DIR'};
	delete local $ENV{'GIT_WORK_TREE'};
	delete local $ENV{'GIT_INDEX_FILE'};
	delete local $ENV{'GIT_OBJECT_DIRECTORY'};
	delete local $ENV{'GIT_COMMON_DIR'};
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

sub gc {
	my ($primary, @args) = @_;
	my $cwd = getcwd();
	chdir $primary or die "chdir: $!";
	my ($code, $out) = sh($^X, $script, '--no-fetch', @args);
	chdir $cwd or die "chdir back: $!";
	return ($code, $out);
}

my $dir     = tempdir(CLEANUP => 1);
my $origin  = "$dir/origin.git";
my $primary = "$dir/primary";
make_path($primary);

my ($ic) = sh('git', 'init', '--bare', '-b', 'main', $origin);
die "bare origin\n" if $ic != 0;
($ic) = sh('git', 'init', '-b', 'main', $primary);
die "primary\n" if $ic != 0;
git($primary, 'config', 'user.email', 'gc@example.test');
git($primary, 'config', 'user.name',  'gc test');
my ($trc, $fixture_top) = git($primary, 'rev-parse', '--show-toplevel');
die "fixture repo is not isolated: $fixture_top\n" unless $trc == 0 && defined $fixture_top && $fixture_top eq $primary;
write_file("$primary/README", "base\n");
write_file("$primary/.gitignore", ".shots/\n");
git($primary, 'add', '.');
git($primary, 'commit', '-q', '-m', 'base');
git($primary, 'remote', 'add', 'origin', $origin);
git($primary, 'push', '-q', '-u', 'origin', 'main');

# A merged branch: commit on it, merge it into main, push both.
git($primary, 'checkout', '-q', '-b', 'agent/merged');
write_file("$primary/merged.txt", "merged\n");
git($primary, 'add', '.');
git($primary, 'commit', '-q', '-m', 'merged work');
git($primary, 'checkout', '-q', 'main');
git($primary, 'merge', '-q', '--ff-only', 'agent/merged');
git($primary, 'push', '-q', 'origin', 'main');

# An unmerged branch with real work on it.
git($primary, 'checkout', '-q', '-b', 'agent/unmerged');
write_file("$primary/unmerged.txt", "unmerged\n");
git($primary, 'add', '.');
git($primary, 'commit', '-q', '-m', 'unmerged work');
git($primary, 'checkout', '-q', 'main');

# A merged branch, but with an uncommitted file in its worktree.
git($primary, 'checkout', '-q', '-b', 'agent/dirty');
write_file("$primary/dirty.txt", "dirty\n");
git($primary, 'add', '.');
git($primary, 'commit', '-q', '-m', 'dirty work');
git($primary, 'checkout', '-q', 'main');
git($primary, 'merge', '-q', '--ff-only', 'agent/dirty');
git($primary, 'push', '-q', 'origin', 'main');

my $wt_merged   = "$dir/wt-merged";
my $wt_unmerged = "$dir/wt-unmerged";
my $wt_dirty    = "$dir/wt-dirty";
git($primary, 'worktree', 'add', '-q', $wt_merged,   'agent/merged');
git($primary, 'worktree', 'add', '-q', $wt_unmerged, 'agent/unmerged');
git($primary, 'worktree', 'add', '-q', $wt_dirty,    'agent/dirty');
write_file("$wt_dirty/loose.txt", "not committed\n");

sub merged_branch {
	my ($name) = @_;
	git($primary, 'checkout', '-q', '-b', "agent/$name");
	write_file("$primary/$name.txt", "$name\n");
	git($primary, 'add', '.');
	git($primary, 'commit', '-q', '-m', "$name work");
	git($primary, 'checkout', '-q', 'main');
	git($primary, 'merge', '-q', '--ff-only', "agent/$name");
	git($primary, 'push', '-q', 'origin', 'main');
}

merged_branch('stash');
merged_branch('check');
# A metadata-only rewrite of the trunk keeps the work but changes every hash.
# The branch is no longer an ancestor, and it is still landed by its patch id.
merged_branch('rewritten');
my $wt_rewritten = "$dir/wt-rewritten";
my ($rwc) = git($primary, 'commit', '--amend', '--no-edit', '--date=2001-01-01T00:00:00+0000');
die "amend failed\n" if $rwc != 0;
my ($rpc) = git($primary, 'push', '-q', '--force', 'origin', 'main');
die "force push failed\n" if $rpc != 0;
git($primary, 'worktree', 'add', '-q', $wt_rewritten, 'agent/rewritten');


# The pre-push hook exports GIT_DIR; the helper must clear it. A decoy bare
# repo proves a leaked GIT_DIR cannot point the sweep at the live checkout.
my $decoy = "$dir/decoy.git";
sh('git', 'init', '--bare', '-q', $decoy);
{
	local $ENV{'GIT_DIR'} = $decoy;
	my ($dc, $do) = gc($primary);
	like($do, qr/keep\s+\Q$primary\E \(the primary checkout\)/,
		'a hook GIT_DIR cannot redirect the fixture');
}

# --- report only changes nothing ------------------------------------------
my ($rc, $out) = gc($primary);
is($rc, 0, 'the report exits cleanly');
like($out, qr/would\s+remove \Q$wt_merged\E/, 'a merged, clean worktree is a candidate');
like($out, qr/would\s+remove \Q$wt_rewritten\E/, 'a rewritten trunk still counts its work as landed');
	like($out, qr/wip\s+\Q$wt_unmerged\E \[agent\/unmerged\] \(not merged/, 'an unmerged branch is WIP');
	like($out, qr/wip\s+\Q$wt_dirty\E \[agent\/dirty\] \(uncommitted/, 'uncommitted work is WIP');
like($out, qr/keep\s+\Q$primary\E \(the primary checkout\)/, 'the primary is never a candidate');
ok(-d $wt_merged, 'report-only removed nothing');

# --- a landed worktree goes at the first sweep ----------------------------
# The default is no age wait: the branch is on the trunk and the tree is clean,
# so the agent that landed is finished with it. A buffer must be asked for.
($rc, $out) = gc($primary, '--apply', '--older-than', '24');
	like($out, qr/idle\s+\Q$wt_merged\E \[agent\/merged\] \(younger than 24 h/,
	'--older-than keeps a fresh worktree, because a buffer was asked for');
ok(-d $wt_merged, 'and it is still there');

# --- apply removes exactly the safe one -----------------------------------
# --- apply removes exactly the safe one -----------------------------------
# A claim on a removed worktree goes with it (the helper sits beside
# worktree_gc.pl).
my $claim_dir = "$primary/.git/agent-claims";
make_path($claim_dir);
write_file("$claim_dir/00000001.json",
	'{"id":"00000001","agent":"qa","goal":"merged work","task":"merged","worktree":"'
	. $wt_merged . '","paths":["merged.txt"],"started":' . time() . ',"updated":' . time() . "}\n");
($rc, $out) = gc($primary, '--apply');
is($rc, 0, 'the sweep exits cleanly') or diag($out);
like($out, qr/removed \Q$wt_merged\E/, 'the default sweep removes the landed worktree at once');
like($out, qr/claim 00000001 released/, 'and reports the released claim');
ok(!-f "$claim_dir/00000001.json", 'the removed worktree claim is gone');
ok(!-d $wt_merged, 'its directory is gone');
ok(!-d $wt_rewritten, 'the rewritten-trunk worktree is removed');
	ok(-d $wt_unmerged, 'the unmerged worktree survives');
	ok(-d $wt_dirty, 'the worktree with uncommitted work survives');
ok(-d $primary, 'the primary checkout survives');

my ($brc) = git($primary, 'rev-parse', '--verify', 'refs/heads/agent/merged');
isnt($brc, 0, 'the landed branch is deleted with it');
my ($rbrc) = git($primary, 'rev-parse', '--verify', 'refs/heads/agent/rewritten');
isnt($rbrc, 0, 'the rewritten-trunk branch is deleted too');
($brc) = git($primary, 'rev-parse', '--verify', 'refs/heads/agent/unmerged');
is($brc, 0, 'the unmerged branch is untouched');

# --- WIP that git status does not see is still WIP ------------------------
# A stash is shared by every worktree (refs/stash is one ref), so it stops the
# sweep only for the branch its reflog subject names; a stash made on another
# branch must not freeze a clean landed worktree.
merged_branch('other');
my $wt_other = "$dir/wt-other";
my $wt_stash = "$dir/wt-stash";
my $wt_check = "$dir/wt-check";
my $wt_det   = "$dir/wt-detached";
git($primary, 'worktree', 'add', '-q', $wt_other, 'agent/other');
git($primary, 'worktree', 'add', '-q', $wt_stash, 'agent/stash');
git($primary, 'worktree', 'add', '-q', $wt_check, 'agent/check');
git($primary, 'worktree', 'add', '-q', '--detach', $wt_det, 'agent/unmerged');

make_path("$wt_check/.shots");
write_file("$wt_check/.shots/AGENT-CHECKPOINT.md", "goal: still open\n");

($rc, $out) = gc($primary);
like($out, qr/wip\s+\Q$wt_check\E \[agent\/check\] \(an agent checkpoint is open\)/,
	'an open agent checkpoint is WIP');
	like($out, qr/wip\s+\Q$wt_det\E \[\(detached\)\] \(detached at a commit not on origin\/main\)/,
	'a detached head with an unmerged commit is WIP');

# and it really is a stash: the clean tree alone would have looked finished
write_file("$wt_stash/stashed.txt", "not committed\n");
git($wt_stash, 'add', '.');
git($wt_stash, 'stash', 'push', '-q', '-m', 'wip');
($rc, $out) = gc($primary, '--apply');
like($out, qr/wip\s+\Q$wt_stash\E .*\(a stash is waiting in this repo\)/,
	'the stash alone stops the sweep for its own branch');
	ok(-d $wt_stash, 'the worktree with a stash survives --apply');
	ok(!-d $wt_other, 'a stash made on another branch does not freeze a landed worktree');
	ok(-d $wt_check, 'the worktree with an open checkpoint survives --apply');
	ok(-d $wt_det, 'the detached worktree with unmerged work survives --apply');

# --- a landed warden conflict worktree is swept, a plain one is not ------
# The land warden leaves a worktree mid-rebase when a rescue conflicts. Once
# its commit is on the trunk the unmerged conflict entries are residue; the
# same state outside the warden root stays WIP.
sub unmerged_index {
	my ($p) = @_;
	my @blobs;
	for my $n (1 .. 3) {
		write_file("$dir/c$n", "conflict $n\n");
		my (undef, $b) = git($primary, 'hash-object', '-w', "$dir/c$n");
		push @blobs, $b;
	}
	write_file("$dir/conf-index",
		join('', map { "100644 $blobs[$_] " . ($_ + 1) . "\tconflict.txt\n" } 0 .. 2));
	sh('sh', '-c', "git -C '$p' update-index --index-info < '$dir/conf-index'");
}
my $qaroot = "$dir/qa";
make_path("$qaroot/warden");
my $wt_warden = "$qaroot/warden/00000123";
my $wt_plain  = "$dir/wt-conflict";
my (undef, $main_sha) = git($primary, 'rev-parse', 'main');
git($primary, 'worktree', 'add', '-q', '--detach', $wt_warden, $main_sha);
git($primary, 'worktree', 'add', '-q', '--detach', $wt_plain,  $main_sha);
unmerged_index($wt_warden);
unmerged_index($wt_plain);
{
	my (undef, $gd) = git($wt_warden, 'rev-parse', '--git-dir');
	$gd = "$wt_warden/$gd" unless $gd =~ m{^/};
	make_path("$gd/rebase-merge");
}
{
	local $ENV{'JAWNOS_QA_ROOT'} = $qaroot;
	($rc, $out) = gc($primary, '--apply');
}
like($out, qr/removed \Q$wt_warden\E/, 'a landed warden conflict leftover is swept');
ok(!-d $wt_warden, 'the warden conflict worktree is gone');
like($out, qr/wip\s+\Q$wt_plain\E \[\(detached\)\] \(uncommitted work\)/,
	'the same conflict outside the warden root stays WIP');
ok(-d $wt_plain, 'the plain conflict worktree survives');

# --- a recent commit keeps a worktree although the directory looks old ---
# -M returns days and the commit age is hours; the idle buffer must compare
# hours, not multiply the commit age by 24.
my $wt_recent = "$dir/wt-recent";
git($primary, 'checkout', '-q', '-b', 'agent/recent');
write_file("$primary/recent.txt", "recent\n");
git($primary, 'add', '.');
{
	local $ENV{'GIT_AUTHOR_DATE'}    = (time - 600) . ' +0000';
	local $ENV{'GIT_COMMITTER_DATE'} = (time - 600) . ' +0000';
	git($primary, 'commit', '-q', '-m', 'recent work');
}
git($primary, 'checkout', '-q', 'main');
git($primary, 'merge', '-q', '--ff-only', 'agent/recent');
git($primary, 'push', '-q', 'origin', 'main');
git($primary, 'worktree', 'add', '-q', $wt_recent, 'agent/recent');
utime(time - 3 * 86400, time - 3 * 86400, $wt_recent);
($rc, $out) = gc($primary, '--apply', '--older-than', '1');
like($out, qr/idle\s+\Q$wt_recent\E \[agent\/recent\] \(younger than 1 h/,
	'a commit ten minutes old is kept although the directory is three days old');
ok(-d $wt_recent, 'the recently committed worktree survives --apply');

# --- the land coordinator's landed stamp -------------------------------
# A worktree whose ticket landed carries .shots/LANDED.json naming the version,
# the branch head it landed and the landed tip on the trunk. The sweep trusts
# it as proof the task is finished even when the rebased commit's subject no
# longer matches, and it is the newest fact about age.
my $wt_marked = "$dir/wt-marked";
my $stale_head;
git($primary, 'checkout', '-q', '-b', 'agent/marked');
write_file("$primary/marked.txt", "marked work\n");
git($primary, 'add', '.');
git($primary, 'commit', '-q', '-m', 'marked: work renamed on the trunk');
my (undef, $marked_head) = git($primary, 'rev-parse', 'HEAD');
git($primary, 'checkout', '-q', 'main');
git($primary, 'worktree', 'add', '-q', $wt_marked, 'agent/marked');
# The trunk copy of that ticket committed under a different subject, so only
# the stamp can say the work is on the trunk.
write_file("$primary/marked.txt", "marked work\n");
git($primary, 'add', '.');
git($primary, 'commit', '-q', '-m', 'v0.1.9 - something else entirely');
git($primary, 'push', '-q', 'origin', 'main');
my (undef, $landed_sha) = git($primary, 'rev-parse', 'HEAD');
make_path("$wt_marked/.shots");
write_file("$wt_marked/.shots/LANDED.json", JSON::PP->new->encode({
	version => '0.1.9', subject => 'marked: work renamed on the trunk',
	sha => $marked_head, landed_sha => $landed_sha,
	trunk => 'main', landed_at => time(),
}) . "\n");
($rc, $out) = gc($primary);
like($out, qr/would\s+remove \Q$wt_marked\E \[agent\/marked\]/, 'a landed stamp is proof the worktree is finished');
ok(-d $wt_marked, 'the stamp alone removes nothing in report mode');
# A stamp for an older head is stale: the agent committed more since, so the
# worktree's branch is ahead of what landed and must stay WIP.
my $wt_stale = "$dir/wt-stale";
git($primary, 'checkout', '-q', '-b', 'agent/stale');
write_file("$primary/stale.txt", "stale work\n");
git($primary, 'add', '.');
git($primary, 'commit', '-q', '-m', 'stale: one');
(undef, $stale_head) = git($primary, 'rev-parse', 'HEAD');
git($primary, 'checkout', '-q', 'main');
git($primary, 'worktree', 'add', '-q', $wt_stale, 'agent/stale');
write_file("$wt_stale/stale.txt", "stale work more\n");
git($wt_stale, 'add', '.');
git($wt_stale, 'commit', '-q', '-m', 'stale: two');
make_path("$wt_stale/.shots");
write_file("$wt_stale/.shots/LANDED.json", JSON::PP->new->encode({
	version => '0.1.9', sha => $stale_head, landed_sha => $landed_sha,
	trunk => 'main', landed_at => time(),
}) . "\n");
($rc, $out) = gc($primary);
like($out, qr/wip\s+\Q$wt_stale\E \[agent\/stale\] \(not merged/, 'a stamp for an older head does not hide a newer commit');
ok(-d $wt_stale, 'the worktree with a stale stamp survives');
# A freshly stamped landing is younger than the idle buffer even when the
# directory and its commit look old.
utime(time - 3 * 86400, time - 3 * 86400, $wt_marked);
($rc, $out) = gc($primary, '--older-than', '1');
like($out, qr/idle\s+\Q$wt_marked\E \[agent\/marked\] \(younger than 1 h/, 'the landed stamp is the newest fact about age');
ok(-d $wt_marked, 'a just-landed worktree survives an idle buffer');
# Drop it before the remote sweep so it cannot be confused for a warden tree.
unlink "$wt_marked/.shots/LANDED.json";

# --- backup branches on origin -------------------------------------------
# The lander pushes a branch to origin before it waits for the gate. After the
# landing that branch is redundant, and every one left behind is a "Compare &
# pull request" banner. Only agent/* is touched, and only when the work is on
# the trunk.
subtest 'the remote sweep deletes landed backup branches only' => sub {
	git($primary, 'push', '-q', 'origin', 'agent/stash');
	git($primary, 'push', '-q', 'origin', 'agent/unmerged');

	my ($rc, $out) = gc($primary, '--remote-only', '--apply');
	is($rc, 0, 'the remote sweep exits cleanly') or diag($out);
	like($out, qr/removed origin\/agent\/stash/, 'a landed backup branch is deleted');
	like($out, qr/wip\s+origin\/agent\/unmerged/, 'an unlanded one is kept');

	my ($gc1) = git($origin, 'rev-parse', '--verify', 'refs/heads/agent/stash');
	isnt($gc1, 0, 'the landed one is gone from origin');
	my ($gc2) = git($origin, 'rev-parse', '--verify', 'refs/heads/agent/unmerged');
	is($gc2, 0, 'the unlanded one is still on origin');
};

# --- publish branches: remote and local sweep ------------------------------
# A publish/downloads-* branch is a one-commit downloads.json bump with no
# worktree. Landed (here by fast-forward merge) it is swept on origin and
# locally; unlanded it stays on both.
git($primary, 'checkout', '-q', '-b', 'publish/downloads-landed');
write_file("$primary/downloads.json", "{\"app\":\"fixture-1\"}\n");
git($primary, 'add', '.');
git($primary, 'commit', '-q', '-m', 'downloads: the app release names fixture-1 (fixture.apk)');
git($primary, 'checkout', '-q', 'main');
git($primary, 'merge', '-q', '--ff-only', 'publish/downloads-landed');
git($primary, 'push', '-q', 'origin', 'main');
git($primary, 'push', '-q', 'origin', 'publish/downloads-landed');
git($primary, 'checkout', '-q', '-b', 'publish/downloads-unlanded');
write_file("$primary/downloads2.json", "{}\n");
git($primary, 'add', '.');
git($primary, 'commit', '-q', '-m', 'downloads: the app release names fixture-2 (fixture.apk)');
git($primary, 'checkout', '-q', 'main');
git($primary, 'push', '-q', 'origin', 'publish/downloads-unlanded');

subtest 'the sweep deletes landed publish branches locally and on origin' => sub {
	my ($rc, $out) = gc($primary, '--remote-only', '--apply');
	is($rc, 0, 'remote-only sweep exits cleanly') or diag($out);
	like($out, qr/removed origin\/publish\/downloads-landed/, 'a landed publish branch is deleted on origin');
	like($out, qr/wip\s+origin\/publish\/downloads-unlanded/, 'an unlanded publish branch is kept on origin');

	my ($pc1) = git($origin, 'rev-parse', '--verify', 'refs/heads/publish/downloads-landed');
	isnt($pc1, 0, 'the landed publish ref is gone from origin');
	my ($pc2) = git($origin, 'rev-parse', '--verify', 'refs/heads/publish/downloads-unlanded');
	is($pc2, 0, 'the unlanded publish ref is still on origin');
	my ($plc) = git($primary, 'rev-parse', '--verify', 'refs/heads/publish/downloads-landed');
	is($plc, 0, 'remote-only leaves the local publish ref alone');

	($rc, $out) = gc($primary);
	like($out, qr/would\s+remove publish\/downloads-landed/, 'report mode names the landed local publish ref');
	like($out, qr/wip\s+publish\/downloads-unlanded \(its work is not on/, 'and keeps the unlanded local one');
	($rc, $out) = gc($primary, '--apply');
	like($out, qr/removed publish\/downloads-landed/, 'apply deletes the landed local publish ref');
	my ($pld) = git($primary, 'rev-parse', '--verify', 'refs/heads/publish/downloads-landed');
	isnt($pld, 0, 'the local publish ref is gone');
	my ($plu) = git($primary, 'rev-parse', '--verify', 'refs/heads/publish/downloads-unlanded');
	is($plu, 0, 'the unlanded local publish ref survives');
};

# --- a landed worktree branch is deleted on origin too ---------------------
subtest 'removing a landed worktree deletes its origin backup branch' => sub {
	my $name = 'agent/remote-wt';
	git($primary, 'branch', $name, 'main');
	my $wt = "$dir/wt-remote";
	git($primary, 'worktree', 'add', '-q', $wt, $name);
	my ($prc) = git($primary, 'push', '-q', 'origin', $name);
	is($prc, 0, 'the backup branch is on origin') or diag('push failed');
	my ($code, $out) = gc($primary, '--apply');
	is($code, 0, 'the sweep exits cleanly') or diag($out);
	like($out, qr/removed \Q$wt\E \[agent\/remote-wt\]/, 'the landed worktree is removed');
	my ($orc) = git($origin, 'rev-parse', '--verify', "refs/heads/$name");
	isnt($orc, 0, 'the origin backup branch is deleted');
};

done_testing();
