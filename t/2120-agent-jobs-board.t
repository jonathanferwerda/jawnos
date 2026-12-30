#!/usr/bin/perl
# tests-for: scripts/agent_jobs.pl
# covers:    persistent agent job board - post/list/jobs, labels and filters,
#            take linking to an active claim, complete/idempotency, similar
#            search and the post near-duplicate warning, the overlaps report,
#            and usage errors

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

my $jobs_script  = abs_path("$FindBin::Bin/../scripts/agent_jobs.pl");
my $claim_script = abs_path("$FindBin::Bin/../scripts/agent_claim.pl");
my $JSON         = JSON::PP->new->utf8;

sub sh {
	# Git exports GIT_DIR to hooks/tests. Clear it so `git -C <temp>` acts on
	# the fixture repository, not the live checkout.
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

sub perl_cmd {
	my ($dir, $script, @args) = @_;
	my $cwd = getcwd();
	chdir $dir or die "chdir $dir: $!";
	my ($code, $out) = sh($^X, $script, @args);
	chdir $cwd or die "chdir back to $cwd: $!";
	return ($code, $out);
}

sub job_cmd   { my ($dir, @args) = @_; perl_cmd($dir, $jobs_script, @args); }
sub claim_cmd { my ($dir, @args) = @_; perl_cmd($dir, $claim_script, @args); }

sub json_file {
	my ($path) = @_;
	my $text = read_file($path);
	return $JSON->decode($text);
}

my $dir  = tempdir(CLEANUP => 1);
my $repo = "$dir/repo";
make_path($repo);
$repo = abs_path($repo);

my ($rc) = sh('git', 'init', '-q', '-b', 'working', $repo);
is($rc, 0, 'fixture repo initialised');
git($repo, 'config', 'user.email', 'claim-test@example.test');
git($repo, 'config', 'user.name',  'jobs test');
write_file("$repo/README", "base\n");
git($repo, 'add', '.');
git($repo, 'commit', '-q', '-m', 'base');

my $claims_dir = "$repo/.git/agent-claims";
my $jobs_dir   = "$claims_dir/jobs";
my $out;

# 1. Help and unknown commands.
($rc, $out) = job_cmd($repo, '--help');
is($rc, 0, 'help exits 0');
like($out, qr/agent_jobs\.pl/, 'help names the script');
($rc, $out) = job_cmd($repo, 'wat');
is($rc, 2, 'unknown command is a usage error');
like($out, qr/unknown command/, 'unknown command is named');

# 2. Post validation writes nothing.
($rc, $out) = job_cmd($repo, 'post', '--agent', 'agent-a');
is($rc, 2, 'post without a title is a usage error');
like($out, qr/post wants --title/, 'usage names the missing title');
ok(!-f "$jobs_dir/00000001.json", 'no job file written for invalid post');

# 3. A bug/risk/gap job is stored in the shared common dir.
($rc, $out) = job_cmd($repo, 'post',
	'--title', 'camera caveat',
	'--body', 'preview stays open on timeout',
	'--label', 'bug,critical',
	'--label', 'gap',
	'--paths', 'public/js/camera.js,lib/Foo.pm',
	'--agent', 'agent-a');
is($rc, 0, 'post bug job succeeds');
like($out, qr/posted job 00000001/, 'post prints its id');
like($out, qr/\[bug, critical, gap\]/, 'post prints labels');
ok(-f "$jobs_dir/00000001.json", 'job stored in the shared git common dir');
my $j1 = json_file("$jobs_dir/00000001.json");
is($j1->{'id'}, '00000001', 'job id');
is($j1->{'title'}, 'camera caveat', 'title');
is($j1->{'body'}, 'preview stays open on timeout', 'body');
is_deeply($j1->{'labels'}, [qw(bug critical gap)], 'comma and repeated labels parsed');
is_deeply($j1->{'paths'}, [qw(public/js/camera.js lib/Foo.pm)], 'paths parsed');
is($j1->{'status'}, 'open', 'new job is open');
is($j1->{'created_by'}, 'agent-a', 'creator recorded');
is($j1->{'worktree'}, $repo, 'worktree recorded');

# 4. A second job gets the next id.
($rc, $out) = job_cmd($repo, 'post',
	'--title', 'roadmap risk', '--label', 'risk', '--agent', 'agent-b');
is($rc, 0, 'second post succeeds');
like($out, qr/posted job 00000002/, 'second job id');
ok(-f "$jobs_dir/00000002.json", 'second job file');

# 5. List, alias, JSON and filters.
($rc, $out) = job_cmd($repo, 'list');
is($rc, 0, 'list succeeds');
like($out, qr/camera caveat/, 'list shows first title');
like($out, qr/roadmap risk/, 'list shows second title');
like($out, qr/\[bug, critical, gap\]/, 'list shows labels');
($rc, $out) = job_cmd($repo, 'jobs', '--json');
is($rc, 0, 'jobs alias list --json succeeds');
my $lj = $JSON->decode($out);
is($lj->{'count'}, 2, 'two active jobs');
is($lj->{'jobs'}[0]{'id'}, '00000001', 'jobs sorted by id within open status');

($rc, $out) = job_cmd($repo, 'list', '--label', 'bug', '--json');
my $fb = $JSON->decode($out);
is($fb->{'count'}, 1, 'one bug job');
is($fb->{'jobs'}[0]{'id'}, '00000001', 'bug filter returns the bug job');

($rc, $out) = job_cmd($repo, 'list', '--label', 'bug', '--label', 'gap', '--json');
is($JSON->decode($out)->{'count'}, 1, 'AND labels match both');
($rc, $out) = job_cmd($repo, 'list', '--label', 'bug', '--label', 'risk', '--json');
is($JSON->decode($out)->{'count'}, 0, 'AND labels mismatch returns none');
($rc, $out) = job_cmd($repo, 'list', '--status', 'done', '--json');
is($JSON->decode($out)->{'count'}, 0, 'no completed jobs yet');

# 6. take marks the job claimed even before a file claim exists, and reminds.
($rc, $out) = job_cmd($repo, 'take', '--id', '1', '--agent', 'agent-a');
is($rc, 0, 'take without an active claim is not an error');
like($out, qr/took job 00000001/, 'take prints the job');
like($out, qr/no active claim linked/, 'take reminds the agent to claim paths');
my $j1t = json_file("$jobs_dir/00000001.json");
is($j1t->{'status'}, 'claimed', 'job status claimed');
is($j1t->{'claimed_by'}, 'agent-a', 'claimed by agent');
ok(!defined $j1t->{'claim_id'}, 'no claim id before an active claim exists');

# 7. Once the normal claim exists, take links the job to it.
($rc, $out) = claim_cmd($repo, 'claim',
	'--goal', 'camera caveat',
	'--paths', 'public/js/camera.js,lib/Foo.pm',
	'--agent', 'agent-a');
is($rc, 0, 'normal claim succeeds');
like($out, qr/claimed 00000001/, 'claim prints its id');
($rc, $out) = job_cmd($repo, 'take', '--id', '1', '--agent', 'agent-a');
is($rc, 0, 'take links to the active claim');
like($out, qr/linked claim 00000001/, 'linked claim printed');
my $j1l = json_file("$jobs_dir/00000001.json");
is($j1l->{'claim_id'}, '00000001', 'job linked to claim id');

# 8. complete persists completion and the originating claim.
($rc, $out) = job_cmd($repo, 'complete', '--id', '1', '--agent', 'agent-a');
is($rc, 0, 'complete succeeds');
like($out, qr/completed job 00000001/, 'complete prints the job');
my $j1d = json_file("$jobs_dir/00000001.json");
is($j1d->{'status'}, 'done', 'job status done');
is($j1d->{'completed_by'}, 'agent-a', 'completed by agent');
is($j1d->{'completed_claim_id'}, '00000001', 'completed job remembers its claim');
ok($j1d->{'completed_at'}, 'completion time recorded');

# 9. Default list is the active whiteboard; completed jobs need --all/status.
($rc, $out) = job_cmd($repo, 'list', '--json');
my $active = $JSON->decode($out);
is($active->{'count'}, 1, 'one active job remains');
is($active->{'jobs'}[0]{'id'}, '00000002', 'remaining active job is the risk');
($rc, $out) = job_cmd($repo, 'list', '--all', '--json');
is($JSON->decode($out)->{'count'}, 2, '--all includes completed jobs');
($rc, $out) = job_cmd($repo, 'list', '--status', 'done', '--json');
my $done = $JSON->decode($out);
is($done->{'count'}, 1, 'done filter returns one job');
is($done->{'jobs'}[0]{'id'}, '00000001', 'done filter returns completed job');

# 10. Completion is idempotent, and a done job is not silently re-taken.
my $completed_at = $j1d->{'completed_at'};
($rc, $out) = job_cmd($repo, 'complete', '--id', '1', '--agent', 'agent-a');
is($rc, 0, 'repeat complete is not an error');
like($out, qr/already completed job/, 'repeat complete says already done');
my $j1d2 = json_file("$jobs_dir/00000001.json");
is($j1d2->{'completed_at'}, $completed_at, 'original completion time preserved');
($rc, $out) = job_cmd($repo, 'take', '--id', '1', '--agent', 'agent-b');
is($rc, 1, 'taking a completed job is refused');
like($out, qr/already completed/, 'refusal names the completed status');

# 11. Missing selectors are usage errors.
($rc, $out) = job_cmd($repo, 'take');
is($rc, 2, 'take without id is usage error');
like($out, qr/take wants --id/, 'take usage names --id');
($rc, $out) = job_cmd($repo, 'complete');
is($rc, 2, 'complete without id is usage error');
like($out, qr/complete wants --id/, 'complete usage names --id');

# 12. Entanglement: linked caveats, explicit auto-close, and path overlap.
($rc, $out) = job_cmd($repo, 'post', '--json',
	'--title', 'entangled feature', '--paths', 'lib/Entangle.pm', '--agent', 'agent-a');
is($rc, 0, 'entanglement parent posted');
my $parent_job = $JSON->decode($out)->{job};
my $pid = $parent_job->{id};

($rc, $out) = job_cmd($repo, 'post', '--json',
	'--title', 'linked caveat stays open', '--label', 'caveat',
	'--parent', $pid, '--body', 'timeout path still needs a decision', '--agent', 'agent-a');
is($rc, 0, 'caveat child posted');
my $caveat_job = $JSON->decode($out)->{job};
my $cid = $caveat_job->{id};
is($caveat_job->{parent_id}, $pid, 'caveat linked to parent');
is($caveat_job->{auto_close_with_parent}, 0, 'caveat does not auto-close by default');

($rc, $out) = job_cmd($repo, 'post', '--json',
	'--title', 'clear timer on success', '--label', 'follow-up',
	'--parent', $pid, '--auto-close', '--agent', 'agent-a');
is($rc, 0, 'auto-close child posted');
my $auto_job = $JSON->decode($out)->{job};
my $aid = $auto_job->{id};
is($auto_job->{parent_id}, $pid, 'auto child linked');
is($auto_job->{auto_close_with_parent}, 1, 'auto child marked');

($rc, $out) = job_cmd($repo, 'post', '--json',
	'--title', 'same-file risk', '--label', 'risk',
	'--paths', 'lib/Entangle.pm', '--agent', 'agent-b');
is($rc, 0, 'path risk posted');
my $risk_job = $JSON->decode($out)->{job};
my $rid = $risk_job->{id};

($rc, $out) = job_cmd($repo, 'post', '--json',
	'--title', 'unrelated risk', '--label', 'risk',
	'--paths', 'lib/Other.pm', '--agent', 'agent-b');
is($rc, 0, 'unrelated risk posted');
my $other_job = $JSON->decode($out)->{job};
my $oid = $other_job->{id};

($rc, $out) = job_cmd($repo, 'complete', '--id', $pid, '--agent', 'agent-a', '--json');
is($rc, 0, 'complete entangled parent');
my $done = $JSON->decode($out);
is($done->{job}{status}, 'done', 'parent done');
is_deeply([map { $_->{id} } @{ $done->{auto_closed} }], [$aid], 'only auto-close child closed');
is_deeply([map { $_->{id} } @{ $done->{open_children} }], [$cid], 'caveat child reported open');
is_deeply([map { $_->{id} } @{ $done->{related_open} }], [$rid], 'path risk reported, unrelated omitted');

my $auto_done = json_file("$jobs_dir/$aid.json");
is($auto_done->{status}, 'done', 'auto child completed');
is($auto_done->{auto_closed_by_job}, $pid, 'auto child records parent');
my $caveat_open = json_file("$jobs_dir/$cid.json");
is($caveat_open->{status}, 'open', 'non-auto caveat remains open');
my $risk_open = json_file("$jobs_dir/$rid.json");
is($risk_open->{status}, 'open', 'path risk is not auto-closed');
my $other_open = json_file("$jobs_dir/$oid.json");
is($other_open->{status}, 'open', 'unrelated job untouched');

($rc, $out) = job_cmd($repo, 'post', '--title', 'bad auto close', '--auto-close', '--agent', 'agent-a');
is($rc, 2, 'auto-close without parent usage error');
like($out, qr/--auto-close requires --parent/, 'usage names parent requirement');

($rc, $out) = job_cmd($repo, 'post', '--title', 'missing parent', '--parent', '999999', '--agent', 'agent-a');
is($rc, 1, 'missing parent refused');
like($out, qr/no parent job/, 'missing parent named');

# 13. In-progress phases: take --status, status moves, filters, reopen.
($rc, $out) = job_cmd($repo, 'post', '--json', '--title', 'phase walk', '--label', 'job', '--agent', 'agent-a');
is($rc, 0, 'phase job posted');
my $phase_job = $JSON->decode($out)->{job};
my $phid = $phase_job->{id};

($rc, $out) = job_cmd($repo, 'take', '--id', $phid, '--status', 'planning', '--agent', 'agent-a', '--json');
is($rc, 0, 'take --status planning succeeds');
is($JSON->decode($out)->{job}{status}, 'planning', 'take sets the planning phase');

($rc, $out) = job_cmd($repo, 'status', '--id', $phid, '--status', 'building', '--agent', 'agent-a', '--json');
is($rc, 0, 'status moves to building');
is($JSON->decode($out)->{job}{status}, 'building', 'the building phase is returned');
is(json_file("$jobs_dir/$phid.json")->{status}, 'building', 'the job file carries the building phase');

($rc, $out) = job_cmd($repo, 'list', '--status', 'building', '--json');
is($JSON->decode($out)->{count}, 1, 'list --status building finds the job');
($rc, $out) = job_cmd($repo, 'list', '--status', 'planning', '--json');
is($JSON->decode($out)->{count}, 0, 'no job is planning now');

($rc, $out) = job_cmd($repo, 'status', '--id', $phid, '--status', 'testing', '--agent', 'agent-a');
is($rc, 0, 'status moves to testing');
like($out, qr/status -> testing/, 'status prints the new phase');

($rc, $out) = job_cmd($repo, 'status', '--id', $phid, '--status', 'done', '--agent', 'agent-a');
is($rc, 2, 'status cannot finish a job');
like($out, qr/use complete/, 'the refusal points at complete');

($rc, $out) = job_cmd($repo, 'take', '--id', $phid, '--status', 'done', '--agent', 'agent-a');
is($rc, 2, 'take --status done is refused');
like($out, qr/take --status must be/, 'take names the in-progress phases');

($rc, $out) = job_cmd($repo, 'status', '--id', $phid, '--status', 'open', '--agent', 'agent-a');
is($rc, 0, 'status moves a job back to open');
my $reopened_open = json_file("$jobs_dir/$phid.json");
is($reopened_open->{status}, 'open', 'the job is back in the backlog');
ok(!defined $reopened_open->{claimed_by}, 'leaving in-progress clears the claimant');

($rc, $out) = job_cmd($repo, 'complete', '--id', $phid, '--agent', 'agent-a');
is($rc, 0, 'the phase job completes');
($rc, $out) = job_cmd($repo, 'status', '--id', $phid, '--status', 'building', '--agent', 'agent-a');
is($rc, 1, 'a done job cannot move to an in-progress phase');
like($out, qr/done; reopen it with --status open first/, 'the refusal explains how to reopen');
($rc, $out) = job_cmd($repo, 'status', '--id', $phid, '--status', 'open', '--agent', 'agent-a');
is($rc, 0, 'a done job can be reopened to open');
my $reopened = json_file("$jobs_dir/$phid.json");
is($reopened->{status}, 'open', 'reopened job is open');
ok(!defined $reopened->{completed_by}, 'reopening clears the completed fields');

# 14. Thumbs up/down votes and delete (the audit panel's controls).
($rc, $out) = job_cmd($repo, 'post', '--json', '--title', 'veto candidate', '--label', 'job', '--agent', 'agent-a');
is($rc, 0, 'vote job posted');
my $vid = $JSON->decode($out)->{job}{id};

($rc, $out) = job_cmd($repo, 'vote', '--id', $vid, '--vote', 'up', '--agent', 'agent-a', '--json');
is($rc, 0, 'vote up succeeds');
is($JSON->decode($out)->{vote}, 'up', 'the JSON answer names the vote');
my $voted = json_file("$jobs_dir/$vid.json");
is($voted->{vote}, 'up', 'the job file carries the up vote');
is($voted->{voted_by}, 'agent-a', 'the voter is recorded');

($rc, $out) = job_cmd($repo, 'vote', '--id', $vid, '--vote', 'down', '--agent', 'agent-b');
is($rc, 0, 'vote down succeeds');
like($out, qr/vote -> down/, 'vote prints the new vote');
is(json_file("$jobs_dir/$vid.json")->{vote}, 'down', 'the job file carries the down vote');

($rc, $out) = job_cmd($repo, 'vote', '--id', $vid, '--vote', 'none', '--agent', 'agent-b', '--json');
is($rc, 0, 'vote none clears the vote');
is($JSON->decode($out)->{vote}, 'none', 'the answer says none');
ok(!defined json_file("$jobs_dir/$vid.json")->{vote}, 'the cleared vote is gone from the job file');

($rc, $out) = job_cmd($repo, 'vote', '--id', $vid, '--vote', 'sideways', '--agent', 'agent-a');
is($rc, 2, 'an unknown vote is a usage error');
($rc, $out) = job_cmd($repo, 'vote', '--id', $vid);
is($rc, 2, 'vote without a value is a usage error');
($rc, $out) = job_cmd($repo, 'vote', '--agent', 'agent-a', '--vote', 'up');
is($rc, 2, 'vote without an id is a usage error');

# 15. delete removes the job and does not hand its id to the next post.
($rc, $out) = job_cmd($repo, 'list', '--all', '--json');
my $before_delete = $JSON->decode($out)->{count};
($rc, $out) = job_cmd($repo, 'delete', '--id', $vid, '--json');
is($rc, 0, 'delete succeeds');
is($JSON->decode($out)->{deleted}, $vid, 'delete names the removed id');
ok(!-f "$jobs_dir/$vid.json", 'the job file is gone');
($rc, $out) = job_cmd($repo, 'list', '--all', '--json');
is($JSON->decode($out)->{count}, $before_delete - 1, 'the list loses the deleted job');
($rc, $out) = job_cmd($repo, 'delete', '--id', $vid);
is($rc, 1, 'deleting a missing job is refused');
($rc, $out) = job_cmd($repo, 'delete');
is($rc, 2, 'delete without an id is a usage error');
($rc, $out) = job_cmd($repo, 'post', '--json', '--title', 'after delete', '--agent', 'agent-a');
is($rc, 0, 'a post after a delete succeeds');
my $after_id = $JSON->decode($out)->{job}{id};
isnt($after_id, $vid, 'the deleted id is not reused');

# 16. Roadmap slice fields, children/tree, update, link and recursive auto-close.
($rc, $out) = job_cmd($repo, 'post', '--json',
	'--title', 'root roadmap', '--body', 'roadmap body',
	'--label', 'roadmap', '--paths', 'docs/roadmap.md',
	'--acceptance', 'done when the tree reads',
	'--verify', 'cargo test -p jawn-web',
	'--verify', 'perl scripts/tests_for.pl --staged --run',
	'--source-ref', 'docs/roadmap.md#slices', '--order', '2',
	'--generated-by', 'doc-import', '--source-hash', 'abc123',
	'--prompt', 'do the slice', '--agent', 'agent-a');
is($rc, 0, 'root roadmap posted with slice fields');
my $root_job = $JSON->decode($out)->{job};
my $root_id = $root_job->{id};
is($root_job->{acceptance}, 'done when the tree reads', 'acceptance stored');
is_deeply($root_job->{verify}, [ 'cargo test -p jawn-web', 'perl scripts/tests_for.pl --staged --run' ],
	'verify commands stored');
is($root_job->{source_ref}, 'docs/roadmap.md#slices', 'source ref stored');
is($root_job->{order}, 2, 'order stored');
is($root_job->{generated_by}, 'doc-import', 'generated_by stored');
is($root_job->{source_hash}, 'abc123', 'source_hash stored');
is($root_job->{prompt}, 'do the slice', 'prompt stored');

($rc, $out) = job_cmd($repo, 'post', '--json', '--title', 'slice B', '--parent', $root_id,
	'--order', '2', '--acceptance', 'b done', '--agent', 'agent-a');
is($rc, 0, 'slice B posted');
my $slice_b = $JSON->decode($out)->{job};
($rc, $out) = job_cmd($repo, 'post', '--json', '--title', 'slice A', '--parent', $root_id,
	'--order', '1', '--acceptance', 'a done', '--agent', 'agent-a');
is($rc, 0, 'slice A posted');
my $slice_a = $JSON->decode($out)->{job};
($rc, $out) = job_cmd($repo, 'post', '--json', '--title', 'grandchild slice', '--parent', $slice_a->{id},
	'--order', '0', '--auto-close', '--acceptance', 'grand done', '--agent', 'agent-a');
is($rc, 0, 'grandchild slice posted');
my $grand = $JSON->decode($out)->{job};

($rc, $out) = job_cmd($repo, 'children', '--id', $root_id, '--json');
is($rc, 0, 'children succeeds');
my $kids = $JSON->decode($out);
is($kids->{count}, 2, 'root has two child slices');
is($kids->{jobs}[0]{id}, $slice_a->{id}, 'children sort by order, not id');
is($kids->{jobs}[1]{id}, $slice_b->{id}, 'second child is slice B');

($rc, $out) = job_cmd($repo, 'tree', '--id', $root_id, '--depth', '2', '--json');
is($rc, 0, 'tree succeeds');
my $tree = $JSON->decode($out);
is($tree->{job}{id}, $root_id, 'tree carries the root job');
is_deeply($tree->{ancestors}, [], 'tree of a root has no ancestors');
is(scalar(@{ $tree->{job}{children} }), 2, 'tree carries the root children');
is($tree->{job}{children}[0]{id}, $slice_a->{id}, 'tree keeps child order');
is($tree->{job}{children}[0]{children}[0]{id}, $grand->{id}, 'tree carries a grandchild');
($rc, $out) = job_cmd($repo, 'tree', '--id', $grand->{id}, '--json');
my $grand_tree = $JSON->decode($out);
is_deeply([ map { $_->{id} } @{ $grand_tree->{ancestors} } ], [ $root_id, $slice_a->{id} ],
	'a nested tree names its ancestors from root to parent');
($rc, $out) = job_cmd($repo, 'tree', '--id', $root_id, '--depth', '1', '--json');
my $shallow = $JSON->decode($out);
is(scalar(@{ $shallow->{job}{children}[0]{children} }), 0, 'depth 1 stops at the children');
($rc, $out) = job_cmd($repo, 'tree', '--id', '999999', '--json');
is($rc, 1, 'tree of a missing job is refused');

($rc, $out) = job_cmd($repo, 'list', '--roots', '--json');
my $roots = $JSON->decode($out);
ok(!grep({ length($_->{parent_id} // '') } @{ $roots->{jobs} }), '--roots only lists root jobs');
ok(grep({ $_->{id} eq $root_id } @{ $roots->{jobs} }), 'the root roadmap is in --roots');
($rc, $out) = job_cmd($repo, 'list', '--parent', $root_id, '--json');
my $only_kids = $JSON->decode($out);
is($only_kids->{count}, 2, '--parent filters to the direct children');

($rc, $out) = job_cmd($repo, 'update', '--id', $slice_b->{id}, '--json',
	'--acceptance', 'b done better', '--verify', '', '--order', '3', '--paths', 'lib/A.pm,lib/B.pm',
	'--depends-on', $slice_a->{id}, '--source-ref', 'docs/roadmap.md#slice-b');
is($rc, 0, 'update succeeds');
my $updated_b = $JSON->decode($out)->{job};
is($updated_b->{acceptance}, 'b done better', 'update changes acceptance');
ok(!exists $updated_b->{verify}, 'update with an empty --verify clears verify');
is_deeply($updated_b->{paths}, [qw(lib/A.pm lib/B.pm)], 'update changes paths');
is($updated_b->{order}, 3, 'update changes order');
is_deeply($updated_b->{depends_on}, [ $slice_a->{id} ], 'update stores depends-on');
is($updated_b->{source_ref}, 'docs/roadmap.md#slice-b', 'update stores source ref');
($rc, $out) = job_cmd($repo, 'update', '--id', $slice_b->{id}, '--json', '--task', 'slice-b-renamed');
is($rc, 0, 'update --task renames the slug');
my $renamed_b = $JSON->decode($out)->{job};
is($renamed_b->{task}, 'slice-b-renamed', 'update changes the task slug');
($rc, $out) = job_cmd($repo, 'update', '--id', $slice_b->{id}, '--task', '');
is($rc, 2, 'update refuses to clear --task');
($rc, $out) = job_cmd($repo, 'update', '--id', $slice_a->{id}, '--task', 'slice-a-dup', '--json');
is($rc, 0, 'another job takes the slug');
($rc, $out) = job_cmd($repo, 'update', '--id', $slice_b->{id}, '--task', 'slice-a-dup');
is($rc, 1, 'update refuses a duplicate task slug');
($rc, $out) = job_cmd($repo, 'update', '--id', $slice_b->{id}, '--depends-on', '999999');
is($rc, 1, 'update refuses a missing dependency');
($rc, $out) = job_cmd($repo, 'update', '--id', $slice_b->{id}, '--depends-on', $slice_b->{id});
is($rc, 2, 'update refuses a self dependency');
($rc, $out) = job_cmd($repo, 'post', '--title', 'bad order', '--order', '-1', '--agent', 'agent-a');
is($rc, 2, 'negative order is a usage error');
($rc, $out) = job_cmd($repo, 'post', '--title', 'bad depends', '--depends-on', '999999', '--agent', 'agent-a');
is($rc, 1, 'post refuses a missing dependency');

($rc, $out) = job_cmd($repo, 'link', '--id', $slice_a->{id}, '--thread', 'slice-root-a', '--host', 'local', '--json');
is($rc, 0, 'link succeeds');
my $linked = $JSON->decode($out)->{job};
is($linked->{thread}, 'slice-root-a', 'link stores the thread');
is($linked->{host}, 'local', 'link stores the host');
ok($linked->{thread_started_at}, 'link stamps the thread start');
($rc, $out) = job_cmd($repo, 'link', '--id', $slice_a->{id}, '--thread', 'bad name!');
is($rc, 2, 'link refuses an unsafe thread name');
($rc, $out) = job_cmd($repo, 'post', '--title', 'bad thread', '--thread', 'bad name!', '--agent', 'agent-a');
is($rc, 2, 'post refuses an unsafe thread name');

# Nested auto-close: completing the root closes the auto child and its auto child.
($rc, $out) = job_cmd($repo, 'post', '--json', '--title', 'auto root', '--agent', 'agent-a');
my $auto_root = $JSON->decode($out)->{job};
($rc, $out) = job_cmd($repo, 'post', '--json', '--title', 'auto child', '--parent', $auto_root->{id},
	'--auto-close', '--agent', 'agent-a');
my $auto_child = $JSON->decode($out)->{job};
($rc, $out) = job_cmd($repo, 'post', '--json', '--title', 'auto grandchild', '--parent', $auto_child->{id},
	'--auto-close', '--agent', 'agent-a');
my $auto_grand = $JSON->decode($out)->{job};
($rc, $out) = job_cmd($repo, 'complete', '--id', $auto_root->{id}, '--agent', 'agent-a', '--json');
is($rc, 0, 'complete auto root succeeds');
my $auto_done = $JSON->decode($out);
is_deeply([ map { $_->{id} } @{ $auto_done->{auto_closed} } ],
	[ $auto_child->{id}, $auto_grand->{id} ], 'nested auto-close reaches the grandchild');
is(json_file("$jobs_dir/$auto_child->{id}.json")->{status}, 'done', 'auto child is done');
my $grand_done = json_file("$jobs_dir/$auto_grand->{id}.json");
is($grand_done->{status}, 'done', 'auto grandchild is done');
is($grand_done->{auto_closed_by_job}, $auto_child->{id}, 'grandchild records its closing parent');

($rc, $out) = job_cmd($repo, 'children');
is($rc, 2, 'children without an id is a usage error');
($rc, $out) = job_cmd($repo, 'tree');
is($rc, 2, 'tree without an id is a usage error');
($rc, $out) = job_cmd($repo, 'update');
is($rc, 2, 'update without an id is a usage error');
($rc, $out) = job_cmd($repo, 'link', '--id', $slice_a->{id});
is($rc, 2, 'link without a thread is a usage error');

# 17. Scheduling gate and ready slices.
($rc, $out) = job_cmd($repo, 'post', '--json', '--agent', 'sched-test',
	'--title', 'sched root', '--task', 'roadmap-sched');
my $sroot = $JSON->decode($out)->{job};
my $srid = $sroot->{id};
($rc, $out) = job_cmd($repo, 'post', '--json', '--agent', 'sched-test',
	'--title', 'sched A', '--parent', $srid, '--paths', 'lib/A.pm', '--order', '0');
my $sa = $JSON->decode($out)->{job};
($rc, $out) = job_cmd($repo, 'post', '--json', '--agent', 'sched-test',
	'--title', 'sched B', '--parent', $srid, '--depends-on', $sa->{id}, '--paths', 'lib/B.pm', '--order', '1');
my $sb = $JSON->decode($out)->{job};
($rc, $out) = job_cmd($repo, 'post', '--json', '--agent', 'sched-test',
	'--title', 'sched C', '--parent', $srid, '--paths', 'lib/A.pm', '--order', '2');
my $sc = $JSON->decode($out)->{job};

($rc, $out) = job_cmd($repo, 'gate', '--id', $sa->{id}, '--json');
is($rc, 0, 'gate succeeds');
is($JSON->decode($out)->{ready}, 1, 'a slice with no dependencies or overlap is ready');
($rc, $out) = job_cmd($repo, 'gate', '--id', $sb->{id}, '--json');
my $gate_b = $JSON->decode($out);
is($gate_b->{ready}, 0, 'a dependent slice is blocked');
is($gate_b->{blockers}[0]{kind}, 'dependency', 'the blocker names the dependency');
is($gate_b->{blockers}[0]{id}, $sa->{id}, 'the dependency id is named');

($rc, $out) = job_cmd($repo, 'ready', '--parent', $srid, '--json');
is($rc, 0, 'ready succeeds');
my $rdy = $JSON->decode($out);
is(scalar(@{ $rdy->{jobs} }), 3, 'ready lists every direct child');
my ($r_a) = grep { $_->{id} eq $sa->{id} } @{ $rdy->{jobs} };
my ($r_b) = grep { $_->{id} eq $sb->{id} } @{ $rdy->{jobs} };
my ($r_c) = grep { $_->{id} eq $sc->{id} } @{ $rdy->{jobs} };
is($r_a->{ready}, 1, 'A is ready before it starts');
is($r_b->{ready}, 0, 'B is blocked by its dependency');
is($r_c->{ready}, 1, 'C is ready while A is still open');

($rc, $out) = job_cmd($repo, 'take', '--id', $sa->{id}, '--status', 'planning', '--agent', 'sched-test', '--json');
is($rc, 0, 'A starts planning');
($rc, $out) = job_cmd($repo, 'gate', '--id', $sc->{id}, '--json');
my $gate_c = $JSON->decode($out);
is($gate_c->{ready}, 0, 'C is blocked by an active path overlap');
is($gate_c->{blockers}[0]{kind}, 'path', 'the blocker names the path kind');
is($gate_c->{blockers}[0]{id}, $sa->{id}, 'the overlapping job is named');
is_deeply($gate_c->{blockers}[0]{paths}, [ 'lib/A.pm' ], 'the overlapping path is named');
($rc, $out) = job_cmd($repo, 'gate', '--id', $sb->{id}, '--json');
$gate_b = $JSON->decode($out);
is($gate_b->{ready}, 0, 'B stays blocked while A is planning');
is($gate_b->{blockers}[0]{status}, 'planning', 'the dependency blocker carries A status');
($rc, $out) = job_cmd($repo, 'ready', '--parent', $srid, '--json');
$rdy = $JSON->decode($out);
($r_a) = grep { $_->{id} eq $sa->{id} } @{ $rdy->{jobs} };
($r_b) = grep { $_->{id} eq $sb->{id} } @{ $rdy->{jobs} };
($r_c) = grep { $_->{id} eq $sc->{id} } @{ $rdy->{jobs} };
is($r_a->{ready}, 0, 'an already planning slice is not ready to start again');
is($r_b->{ready}, 0, 'B is still blocked');
is($r_c->{ready}, 0, 'C is blocked by A paths');

# Shared bookkeeping paths (roadmap docs, tests) do not reserve a slice window.
($rc, $out) = job_cmd($repo, 'post', '--json', '--agent', 'sched-test',
	'--title', 'sched D', '--parent', $srid, '--paths', 'docs/roadmap-sched.md,t/roadmap-sched.t', '--order', '3');
my $sd = $JSON->decode($out)->{job};
($rc, $out) = job_cmd($repo, 'post', '--json', '--agent', 'sched-test',
	'--title', 'sched E', '--parent', $srid, '--paths', 'docs/roadmap-sched.md,t/roadmap-sched.t,lib/E.pm', '--order', '4');
my $se = $JSON->decode($out)->{job};
($rc, $out) = job_cmd($repo, 'take', '--id', $sd->{id}, '--status', 'planning', '--agent', 'sched-test', '--json');
is($rc, 0, 'D starts planning');
($rc, $out) = job_cmd($repo, 'gate', '--id', $se->{id}, '--json');
my $gate_e = $JSON->decode($out);
is($gate_e->{ready}, 1, 'a shared roadmap doc and test path does not block a sibling slice');
is(scalar(@{ $gate_e->{blockers} }), 0, 'no blocker is reported for the shared doc/test paths');
# A genuinely shared code path still blocks, and only the code path is named.
($rc, $out) = job_cmd($repo, 'post', '--json', '--agent', 'sched-test',
	'--title', 'sched F', '--parent', $srid, '--paths', 'docs/roadmap-sched.md,lib/SchedCode.pm', '--order', '5');
my $sf = $JSON->decode($out)->{job};
($rc, $out) = job_cmd($repo, 'post', '--json', '--agent', 'sched-test',
	'--title', 'sched G', '--parent', $srid, '--paths', 'docs/roadmap-sched.md,lib/SchedCode.pm', '--order', '6');
my $sg = $JSON->decode($out)->{job};
($rc, $out) = job_cmd($repo, 'take', '--id', $sf->{id}, '--status', 'planning', '--agent', 'sched-test', '--json');
($rc, $out) = job_cmd($repo, 'gate', '--id', $sg->{id}, '--json');
my $gate_g = $JSON->decode($out);
is($gate_g->{ready}, 0, 'a shared code path still blocks a sibling slice');
is($gate_g->{blockers}[0]{kind}, 'path', 'the blocker is a path blocker');
is_deeply($gate_g->{blockers}[0]{paths}, [ 'lib/SchedCode.pm' ], 'the blocker names only the shared code path');

($rc, $out) = job_cmd($repo, 'complete', '--id', $sa->{id}, '--agent', 'sched-test', '--json');
is($rc, 0, 'A completes');
($rc, $out) = job_cmd($repo, 'gate', '--id', $sb->{id}, '--json');
is($JSON->decode($out)->{ready}, 1, 'B is ready once its dependency is done');
($rc, $out) = job_cmd($repo, 'gate', '--id', $sc->{id}, '--json');
is($JSON->decode($out)->{ready}, 1, 'C is ready once A is done');
($rc, $out) = job_cmd($repo, 'ready', '--parent', $srid, '--json');
$rdy = $JSON->decode($out);
($r_a) = grep { $_->{id} eq $sa->{id} } @{ $rdy->{jobs} };
($r_b) = grep { $_->{id} eq $sb->{id} } @{ $rdy->{jobs} };
($r_c) = grep { $_->{id} eq $sc->{id} } @{ $rdy->{jobs} };
is($r_a->{ready}, 0, 'a done slice is not ready');
is($r_b->{ready}, 1, 'B is ready after A is done');
is($r_c->{ready}, 1, 'C is ready after A is done');
($rc, $out) = job_cmd($repo, 'gate', '--id', $sa->{id}, '--json');
is($rc, 0, 'gate on a done slice still answers');
($rc, $out) = job_cmd($repo, 'gate');
is($rc, 2, 'gate without an id is a usage error');
($rc, $out) = job_cmd($repo, 'ready');
is($rc, 2, 'ready without a parent is a usage error');
($rc, $out) = job_cmd($repo, 'gate', '--id', '999999');
is($rc, 1, 'gate of a missing job is refused');

# 25. Similar-job search and the post warning.
($rc, $out) = job_cmd($repo, 'post', '--json', '--agent', 'sim-a',
	'--title', 'camera shutter timeout fix', '--body', 'preview stays open on timeout',
	'--paths', 'public/js/camera.js', '--label', 'bug', '--task', 'camera-shutter');
is($rc, 0, 'similar fixture job posted');
my $sim_id = $JSON->decode($out)->{job}{id};
($rc, $out) = job_cmd($repo, 'similar', '--title', 'fix the camera shutter timeout', '--paths', 'public/js/camera.js', '--json');
is($rc, 0, 'similar succeeds');
my $sim = $JSON->decode($out);
is($sim->{count}, 1, 'similar finds the one matching job');
is($sim->{similar}[0]{id}, $sim_id, 'similar ranks the same-path job first');
like(join(' ', @{ $sim->{similar}[0]{why} }), qr/paths/, 'similar explains the path match');
($rc, $out) = job_cmd($repo, 'similar', '--title', 'completely unrelated zebra tuning', '--json');
is($JSON->decode($out)->{count}, 0, 'an unrelated probe finds nothing');
($rc, $out) = job_cmd($repo, 'similar', '--paths', 'public/js/camera.js', '--limit', '1', '--json');
my $sim_lim = $JSON->decode($out);
is($sim_lim->{count}, 1, 'limit caps the answer');
is($sim_lim->{similar}[0]{id}, $sim_id, 'the path probe hits the camera job');
($rc, $out) = job_cmd($repo, 'similar', '--title', 'fix the camera shutter timeout', '--exclude', $sim_id, '--json');
my $sim_ex = $JSON->decode($out);
ok(!grep({ $_->{id} eq $sim_id } @{ $sim_ex->{similar} }), 'exclude drops the named job');
($rc, $out) = job_cmd($repo, 'similar');
is($rc, 2, 'similar without a probe is a usage error');
($rc, $out) = job_cmd($repo, 'post', '--title', 'camera shutter timeout fix again',
	'--paths', 'public/js/camera.js', '--agent', 'sim-b');
is($rc, 1, 'a strong near-duplicate posted top-level is refused');
like($out, qr/job $sim_id/, 'the refusal names the covering job');
like($out, qr/--parent $sim_id/, 'and says to nest under it (or --allow-duplicate)');
($rc, $out) = job_cmd($repo, 'post', '--json', '--title', 'camera shutter timeout fix again',
	'--paths', 'public/js/camera.js', '--agent', 'sim-b', '--parent', $sim_id);
is($rc, 0, 'the same post nested under the covering job succeeds');
is($JSON->decode($out)->{job}{parent_id}, $sim_id, 'with the parent recorded');
($rc, $out) = job_cmd($repo, 'post', '--title', 'camera shutter timeout fix it again',
	'--paths', 'public/js/camera.js', '--agent', 'sim-b', '--no-similar');
is($rc, 0, '--no-similar skips the warning');
unlike($out, qr/similar jobs already on the board/, 'the warning is skipped with --no-similar');

# 25b. A title naming its owning job sets the parent; update --parent reparents.
($rc, $out) = job_cmd($repo, 'post', '--json', '--agent', 'sim-c',
	'--title', "shutter child slice (parent job $sim_id)");
is($rc, 0, 'a post naming its parent job in the title succeeds');
my $child = $JSON->decode($out)->{job};
is($child->{parent_id}, $sim_id, 'the named parent is recorded without --parent');
($rc, $out) = job_cmd($repo, 'post', '--json', '--agent', 'sim-c',
	'--title', 'orphan slice job for reparenting', '--task', 'orphan-reparent');
is($rc, 0, 'an unrelated top-level post still succeeds');
my $orphan_id = $JSON->decode($out)->{job}{id};
($rc, $out) = job_cmd($repo, 'update', '--id', $orphan_id, '--parent', $sim_id);
is($rc, 0, 'update --parent reparents the orphan');
($rc, $out) = job_cmd($repo, 'list', '--id', $orphan_id, '--json');
is($JSON->decode($out)->{jobs}[0]{parent_id}, $sim_id, 'the new parent is on the board');
($rc, $out) = job_cmd($repo, 'update', '--id', $sim_id, '--parent', $orphan_id);
is($rc, 1, 'update --parent refuses a cycle');
($rc, $out) = job_cmd($repo, 'update', '--id', $orphan_id, '--parent', 'none');
is($rc, 0, 'update --parent none clears the parent');
($rc, $out) = job_cmd($repo, 'list', '--id', $orphan_id, '--json');
ok(!length($JSON->decode($out)->{jobs}[0]{parent_id} // ''), 'the parent is cleared');

# 26. Overlaps report: shared code paths, dependencies and task slugs.
($rc, $out) = job_cmd($repo, 'post', '--json', '--agent', 'ov-a',
	'--title', 'overlap alpha', '--paths', 'lib/Alpha.pm,lib/Shared.pm', '--task', 'ov-task');
my $o1 = $JSON->decode($out)->{job};
($rc, $out) = job_cmd($repo, 'post', '--json', '--agent', 'ov-b',
	'--title', 'overlap beta', '--paths', 'lib/Shared.pm');
my $o2 = $JSON->decode($out)->{job};
($rc, $out) = job_cmd($repo, 'post', '--json', '--agent', 'ov-c',
	'--title', 'overlap gamma', '--paths', 'lib/Other.pm');
my $o3 = $JSON->decode($out)->{job};
($rc, $out) = job_cmd($repo, 'overlaps', '--file', 'lib/Shared.pm', '--json');
is($rc, 0, 'overlaps succeeds');
my $ov = $JSON->decode($out);
is($ov->{count}, 1, 'one overlapping pair for the shared path');
is($ov->{overlaps}[0]{a}, $o1->{id}, 'the pair names the first job');
is($ov->{overlaps}[0]{b}, $o2->{id}, 'the pair names the second job');
is_deeply($ov->{overlaps}[0]{kinds}, ['path'], 'the pair is a path overlap');
is_deeply($ov->{overlaps}[0]{paths}, ['lib/Shared.pm'], 'the shared path is named');
($rc, $out) = job_cmd($repo, 'overlaps', '--file', 'lib/OnlyOne.pm', '--json');
is($JSON->decode($out)->{count}, 0, 'a path nothing shares reports no pair');
($rc, $out) = job_cmd($repo, 'post', '--json', '--agent', 'ov-d',
	'--title', 'overlap delta', '--paths', 'lib/Delta.pm', '--parent', $o3->{id}, '--task', 'ov-task');
my $o4 = $JSON->decode($out)->{job};
($rc, $out) = job_cmd($repo, 'overlaps', '--all', '--json');
my $ov_all = $JSON->decode($out);
my ($task_pair) = grep { $_->{a} eq $o1->{id} && $_->{b} eq $o4->{id} } @{ $ov_all->{overlaps} };
ok($task_pair, 'the same task slug is reported as an overlap');
is_deeply($task_pair->{kinds}, ['task'], 'the pair names the task kind');
($rc, $out) = job_cmd($repo, 'post', '--json', '--agent', 'ov-e',
	'--title', 'overlap epsilon', '--paths', 'lib/Parent.pm', '--task', 'ov-eps');
my $o5 = $JSON->decode($out)->{job};
($rc, $out) = job_cmd($repo, 'post', '--json', '--agent', 'ov-f',
	'--title', 'overlap zeta', '--paths', 'lib/Parent.pm', '--parent', $o5->{id}, '--task', 'ov-zeta');
my $o6 = $JSON->decode($out)->{job};
($rc, $out) = job_cmd($repo, 'overlaps', '--json');
is($rc, 0, 'overlaps defaults to the active pool');
ok(!grep({ $_->{a} eq $o5->{id} && $_->{b} eq $o6->{id} } @{ $JSON->decode($out)->{overlaps} }), 'an ancestor-descendant pair is skipped');
ok(grep({ $_->{a} eq $o1->{id} && $_->{b} eq $o4->{id} } @{ $JSON->decode($out)->{overlaps} }), 'unrelated jobs sharing a task are reported');

# 24. Duplicate post guard (same parent and title/task).
($rc, $out) = job_cmd($repo, 'post', '--json', '--title', 'dup guard job', '--task', 'dup-guard', '--parent', $root_id, '--agent', 'dup-a');
is($rc, 0, 'first dup guard post succeeds');
my $dup_id = $JSON->decode($out)->{job}{id};
($rc, $out) = job_cmd($repo, 'post', '--title', 'Dup  Guard Job', '--task', 'dup-guard-2', '--parent', $root_id, '--agent', 'dup-b');
is($rc, 1, 'duplicate title under the same parent is refused');
like($out, qr/duplicate job/, 'duplicate refusal names the job');
($rc, $out) = job_cmd($repo, 'post', '--title', 'other title', '--task', 'dup-guard', '--parent', $root_id, '--agent', 'dup-b');
is($rc, 1, 'duplicate task under the same parent is refused');
($rc, $out) = job_cmd($repo, 'post', '--title', 'Dup Guard Job', '--task', 'dup-guard-3', '--parent', $root_id, '--agent', 'dup-b', '--allow-duplicate');
is($rc, 0, '--allow-duplicate posts the duplicate');
($rc, $out) = job_cmd($repo, 'post', '--title', 'dup guard job', '--task', 'dup-guard-other', '--agent', 'dup-b');
is($rc, 0, 'the same title at another parent is allowed');

# 25. Deleting a roadmap removes its slices and leaves tombstones.
($rc, $out) = job_cmd($repo, 'post', '--json', '--title', 'cascade root', '--label', 'roadmap', '--agent', 'cascade-a');
is($rc, 0, 'cascade root posted');
my $croot = $JSON->decode($out)->{job}{id};
($rc, $out) = job_cmd($repo, 'post', '--json', '--title', 'cascade slice', '--parent', $croot, '--agent', 'cascade-a');
my $cslice = $JSON->decode($out)->{job}{id};
($rc, $out) = job_cmd($repo, 'post', '--json', '--title', 'cascade grandchild', '--parent', $cslice, '--agent', 'cascade-a');
my $cgrand = $JSON->decode($out)->{job}{id};
($rc, $out) = job_cmd($repo, 'delete', '--id', $croot, '--json', '--agent', 'cascade-a');
is($rc, 0, 'deleting a roadmap succeeds');
my $cdel = $JSON->decode($out);
is($cdel->{deleted}, $croot, 'delete names the root');
is($cdel->{count}, 3, 'delete removes the root, slice and grandchild');
is_deeply([ sort @{ $cdel->{deleted_ids} || [] } ], [ sort ($croot, $cslice, $cgrand) ], 'deleted_ids names every removed job');
for my $cid ($croot, $cslice, $cgrand) {
	ok(!-f "$jobs_dir/$cid.json", "$cid file is gone");
	my $tomb = json_file("$jobs_dir/.tombstones/$cid.json");
	ok(ref $tomb eq 'HASH', "$cid has a tombstone");
	is($tomb->{id} // '', $cid, 'the tombstone names its job');
	is($tomb->{deleted_root} // '', $croot, 'the tombstone names the deleted root');
	is($tomb->{deleted_by} // '', 'cascade-a', 'the tombstone names who deleted it');
}
($rc, $out) = job_cmd($repo, 'list', '--all', '--json');
my $cafter = $JSON->decode($out);
ok(!grep({ $_->{id} eq $croot || $_->{id} eq $cslice || $_->{id} eq $cgrand } @{ $cafter->{jobs} || [] }), 'the list has no cascade jobs');

# 26. A stale Coding thread link on an open job is cleared on reconcile, so the
# dead thread stops blocking sibling slices in the gate.
($rc, $out) = job_cmd($repo, 'post', '--json', '--agent', 'stale-a',
	'--title', 'stale thread open', '--paths', 'lib/StaleThread.pm');
my $st_g = $JSON->decode($out)->{job};
($rc, $out) = job_cmd($repo, 'post', '--json', '--agent', 'stale-a',
	'--title', 'stale thread sibling', '--paths', 'lib/StaleThread.pm');
my $st_h = $JSON->decode($out)->{job};
($rc, $out) = job_cmd($repo, 'link', '--id', $st_g->{id},
	'--thread', 'slice-00000900', '--host', 'dev', '--json');
is($rc, 0, 'the open job is linked to a thread');
($rc, $out) = job_cmd($repo, 'gate', '--id', $st_h->{id}, '--json');
is($rc, 0, 'gate succeeds while a sibling carries a stale thread');
is($JSON->decode($out)->{ready}, 1, 'a stale open thread no longer blocks a sibling slice');
my $st_g_after = json_file("$jobs_dir/$st_g->{id}.json");
ok(!defined $st_g_after->{thread}, 'the stale thread link is cleared');
ok(!defined $st_g_after->{host}, 'the stale thread host is cleared');
ok(!defined $st_g_after->{thread_started_at}, 'the stale thread start is cleared');
is($st_g_after->{status}, 'open', 'the job stays open');
ok($st_g_after->{thread_unlinked_at}, 'the reconcile stamps when the thread was unlinked');

# 27. Reopening an in-progress job whose claim is gone clears its thread too.
($rc, $out) = job_cmd($repo, 'post', '--json', '--agent', 'stale-b',
	'--title', 'stale thread reopened', '--paths', 'lib/StaleReopen.pm');
my $st_k = $JSON->decode($out)->{job};
($rc, $out) = job_cmd($repo, 'link', '--id', $st_k->{id},
	'--thread', 'slice-00000901', '--host', 'dev', '--json');
is($rc, 0, 'the reopen job is linked to a thread');
($rc, $out) = job_cmd($repo, 'status', '--id', $st_k->{id},
	'--status', 'planning', '--agent', 'stale-b', '--json');
is($rc, 0, 'the linked job starts planning');
($rc, $out) = claim_cmd($repo, 'claim', '--goal', 'stale reopen claim',
	'--paths', 'lib/StaleReopen.pm', '--task', 'stale-reopen', '--agent', 'stale-b', '--force', '--no-job');
is($rc, 0, 'the reopen claim succeeds');
my ($st_claim) = $out =~ /claimed (\d+)/;
ok($st_claim, 'the reopen claim id is printed');
($rc, $out) = job_cmd($repo, 'take', '--id', $st_k->{id}, '--claim', $st_claim,
	'--status', 'building', '--agent', 'stale-b', '--json');
is($rc, 0, 'the job is taken with a linked claim');
my $st_k_taken = json_file("$jobs_dir/$st_k->{id}.json");
is($st_k_taken->{thread}, 'slice-00000901', 'the job carries the thread while in progress');
unlink "$claims_dir/$st_claim.json" or die "unlink claim $st_claim: $!";
($rc, $out) = job_cmd($repo, 'gate', '--id', $st_k->{id}, '--json');
is($rc, 0, 'gate succeeds after the claim vanished');
my $st_k_after = json_file("$jobs_dir/$st_k->{id}.json");
is($st_k_after->{status}, 'open', 'the stale in-progress job is reopened');
ok(!defined $st_k_after->{thread}, 'reopening clears the linked thread');
ok(!defined $st_k_after->{host}, 'reopening clears the linked host');
ok(!defined $st_k_after->{claimed_by}, 'reopening clears the claimant');
is($st_k_after->{reopened_from_claim}, $st_claim, 'reopening names the gone claim');

done_testing;
