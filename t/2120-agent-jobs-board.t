#!/usr/bin/perl
# tests-for: scripts/agent_jobs.pl
# covers:    persistent agent job board - post/list/jobs, labels and filters,
#            take linking to an active claim, complete/idempotency, and usage errors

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

done_testing;
