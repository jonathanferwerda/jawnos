#!/usr/bin/perl
# tests-for: scripts/agent_jobs.pl scripts/agent_claim.pl scripts/agent_write.pl
# covers:    the slice claim guard - claim links or auto-creates a slice job,
#            refuses a slice already claimed or done (unless --force), explicit
#            --job linking, guard action, take refusing another agent's active
#            job, and agent_write refusing a write until the worktree claim
#            carries a live slice.

use strict;
use warnings;
use utf8;

use Cwd qw(abs_path getcwd);
use File::Copy qw(copy);
use File::Path qw(make_path);
use File::Temp qw(tempdir);
use FindBin;
use IPC::Open3 qw(open3);
use IO::Select;
use JSON::PP ();
use Symbol qw(gensym);
use Test::More;

my $root = abs_path("$FindBin::Bin/..");
delete $ENV{'JAWNOS_AGENT'};
delete $ENV{'JAWNOS_CLAIM_TTL'};

my $git = '';
for my $dir (split /:/, ($ENV{'PATH'} // '')) {
	next unless length $dir;
	if (-x "$dir/git") { $git = "$dir/git"; last; }
}
plan skip_all => 'git is required' unless length $git;

my $tmp = tempdir(CLEANUP => 1);
my $repo = "$tmp/jawnos";
make_path("$repo/scripts", "$repo/lib", "$repo/lib/JawnOS/Domain");

sub put_file {
	my ($path, $content) = @_;
	open(my $fh, '>:raw', $path) or die "open $path: $!";
	print $fh $content;
	close $fh;
}

sub read_raw {
	my ($path) = @_;
	open(my $fh, '<:raw', $path) or return '';
	local $/;
	my $d = <$fh>;
	close $fh;
	return defined $d ? $d : '';
}

sub clean_env {
	delete local $ENV{'GIT_DIR'};
	delete local $ENV{'GIT_WORK_TREE'};
	delete local $ENV{'GIT_INDEX_FILE'};
	delete local $ENV{'GIT_OBJECT_DIRECTORY'};
	delete local $ENV{'GIT_COMMON_DIR'};
	delete local $ENV{'JAWNOS_CLAIM_TTL'};
	delete local $ENV{'JAWNOS_AGENT'};
}

sub sh {
	my ($cwd, @cmd) = @_;
	clean_env();
	my $old = getcwd();
	chdir($cwd) or die "chdir $cwd: $!";
	my $err = gensym;
	my ($in, $out);
	my $pid = open3($in, $out, $err, @cmd);
	close $in;
	my $sel = IO::Select->new($out, $err);
	my ($so, $se) = ('', '');
	my $out_fd = fileno($out);
	while ($sel->count) {
		for my $fh ($sel->can_read(20)) {
			my $n = sysread($fh, my $chunk, 65536);
			if (!defined $n || $n == 0) { $sel->remove($fh); next; }
			if (fileno($fh) == $out_fd) { $so .= $chunk } else { $se .= $chunk }
		}
	}
	waitpid($pid, 0);
	chdir($old) or die "chdir $old: $!";
	return ($? >> 8, $so, $se);
}

sub git_in {
	my ($dir, @args) = @_;
	my ($code, $out, $err) = sh($dir, $git, @args);
	$out =~ s/\s+$//;
	return ($code, $out, $err);
}

sub claim_cmd {
	my ($cwd, @args) = @_;
	return sh($cwd, $^X, "$repo/scripts/agent_claim.pl", @args);
}

sub job_cmd {
	my ($cwd, @args) = @_;
	return sh($cwd, $^X, "$repo/scripts/agent_jobs.pl", @args);
}

sub run_aw {
	my ($cwd, $stdin, @args) = @_;
	clean_env();
	my $old = getcwd();
	chdir($cwd) or die "chdir $cwd: $!";
	my $in;
	my $out = gensym();
	my $err = gensym();
	my $pid = open3($in, $out, $err, $^X, "$repo/scripts/agent_write.pl", @args);
	chdir($old);
	print $in $stdin if defined $stdin;
	close $in;
	my $sel = IO::Select->new($out, $err);
	my ($so, $se) = ('', '');
	my $out_fd = fileno($out);
	while ($sel->count) {
		for my $fh ($sel->can_read(20)) {
			my $n = sysread($fh, my $chunk, 65536);
			if (!defined $n || $n == 0) { $sel->remove($fh); next; }
			if (fileno($fh) == $out_fd) { $so .= $chunk } else { $se .= $chunk }
		}
	}
	waitpid($pid, 0);
	return ($? >> 8, $so, $se);
}

sub json_file {
	my ($path) = @_;
	return eval { JSON::PP->new->utf8->decode(read_raw($path)) };
}

put_file("$repo/.gitignore", "/.worktrees/\n.shots/\n");
put_file("$repo/lib/Camera.pm", "package Camera;\nsub shoot { return 1; }\n1;\n");
put_file("$repo/lib/Other.pm", "package Other;\n1;\n");
for my $name (qw(agent_write.pl agent_claim.pl agent_jobs.pl)) {
	copy("$root/scripts/$name", "$repo/scripts/$name") or die "copy $name: $!";
	chmod(0755, "$repo/scripts/$name");
}
copy("$root/lib/JawnOS/Domain/PrivacyFilter.pm", "$repo/lib/JawnOS/Domain/PrivacyFilter.pm")
	or die "copy PrivacyFilter.pm: $!";

my ($rc, $out, $err);
($rc) = git_in($repo, 'init', '-q', '-b', 'working');
is($rc, 0, 'temp repo initialised');
git_in($repo, 'config', 'user.email', 'testing@jawnos.invalid');
git_in($repo, 'config', 'user.name',  'slice guard test');
git_in($repo, 'add', '.');
($rc) = git_in($repo, 'commit', '-q', '-m', 'seed');
is($rc, 0, 'seed commit');
for my $wt (qw(one two three four)) {
	($rc) = git_in($repo, 'worktree', 'add', '-q', "$repo/.worktrees/$wt", '-b', "agent/$wt");
	is($rc, 0, "worktree $wt");
}
my $one   = "$repo/.worktrees/one";
my $two   = "$repo/.worktrees/two";
my $three = "$repo/.worktrees/three";
my $four  = "$repo/.worktrees/four";
my $claims = "$repo/.git/agent-claims";
my $jobs   = "$claims/jobs";

# 1. claim auto-creates and links a slice when none matches.
($rc, $out, $err) = claim_cmd($one, 'claim', '--goal', 'camera shutter',
	'--paths', 'lib/Camera.pm', '--agent', 'agent-a');
is($rc, 0, 'first claim succeeds') or diag("$out$err");
like($out, qr/claimed 00000001/, 'claim id');
like($out, qr/slice: 00000001 \(created\)/, 'claim creates and names its slice');
my $c1 = json_file("$claims/00000001.json");
is($c1->{'job_id'}, '00000001', 'claim records the linked job');
my $j1 = json_file("$jobs/00000001.json");
ok($j1, 'slice job file written');
is($j1->{'status'}, 'claimed', 'slice is claimed');
is($j1->{'claim_id'}, '00000001', 'slice links the claim');
is($j1->{'generated_by'}, 'claim', 'slice records generated_by claim');
is_deeply($j1->{'paths'}, ['lib/Camera.pm'], 'slice carries the claimed paths');

# 2. another worktree cannot claim the same active slice.
($rc, $out, $err) = claim_cmd($three, 'claim', '--goal', 'camera shutter',
	'--paths', 'lib/Camera.pm', '--agent', 'agent-c');
is($rc, 1, 'duplicate active slice claim is refused');
like($out . $err, qr/slice 00000001 is already claimed by agent-a/, 'refusal names the slice and holder');
ok(!-f "$claims/00000002.json", 'refused claim writes nothing');

# 3. unrelated work claims create their own slice.
($rc, $out, $err) = claim_cmd($two, 'claim', '--goal', 'unrelated chore',
	'--paths', 'lib/Other.pm', '--agent', 'agent-b');
is($rc, 0, 'different work claim succeeds') or diag("$out$err");
like($out, qr/slice: 00000002 \(created\)/, 'a different slice job is created');

# 4. a completed slice is refused too.
($rc, $out) = job_cmd($one, 'complete', '--id', '1', '--agent', 'agent-a');
is($rc, 0, 'first slice completes');
($rc, $out, $err) = claim_cmd($three, 'claim', '--goal', 'camera shutter',
	'--paths', 'lib/Camera.pm', '--agent', 'agent-c');
is($rc, 1, 'claim on a completed slice is refused');
like($out . $err, qr/slice 00000001 is already done/, 'refusal names the done slice');

# 4b. a done job sharing a code path does not block differently titled work.
($rc, $out) = job_cmd($one, 'post', '--json', '--title', 'done path history',
	'--paths', 'lib/DonePath.pm', '--agent', 'agent-a');
my $done_path_job = JSON::PP->new->utf8->decode($out)->{job}{id};
($rc, $out) = job_cmd($one, 'take', '--id', $done_path_job, '--agent', 'agent-a');
($rc, $out) = job_cmd($one, 'complete', '--id', $done_path_job, '--agent', 'agent-a');
is($rc, 0, 'history slice completes');
($rc, $out, $err) = claim_cmd($four, 'claim', '--goal', 'camera strap painting',
	'--paths', 'lib/DonePath.pm', '--agent', 'agent-d');
is($rc, 0, 'a done job sharing a path does not block different work') or diag("$out$err");
like($out, qr/slice: \d+ \(created\)/, 'different work creates its own slice');

# 5. the guard action reports claimed and done, and --force overrides.
($rc, $out) = job_cmd($two, 'post', '--json', '--title', 'guard probe slice',
	'--paths', 'lib/Guard.pm', '--agent', 'agent-b');
my $gid = JSON::PP->new->utf8->decode($out)->{job}{id};
($rc, $out) = job_cmd($two, 'take', '--id', $gid, '--agent', 'agent-b');
is($rc, 0, 'guard probe slice taken by agent-b');
($rc, $out) = job_cmd($one, 'guard', '--job', $gid, '--agent', 'agent-a',
	'--worktree', $one, '--json');
is($rc, 1, 'guard refuses a slice claimed by another agent');
my $gd = JSON::PP->new->utf8->decode($out);
is($gd->{action}, 'refuse', 'guard action is refuse');
is($gd->{blockers}[0]{kind}, 'claimed', 'guard blocker kind is claimed');
($rc, $out) = job_cmd($one, 'guard', '--job', $gid, '--agent', 'agent-a',
	'--worktree', $one, '--force', '--json');
is($rc, 0, 'guard --force exits 0');
is(JSON::PP->new->utf8->decode($out)->{action}, 'force', 'guard --force names force');
($rc, $out, $err) = job_cmd($one, 'take', '--id', $gid, '--agent', 'agent-a');
is($rc, 1, 'take refuses another agent active job');
like($out . $err, qr/already claimed by agent-b/, 'take refusal names the holder');
($rc, $out) = job_cmd($one, 'take', '--id', $gid, '--agent', 'agent-a', '--force');
is($rc, 0, 'take --force takes the job over');
($rc, $out) = job_cmd($two, 'complete', '--id', $gid, '--agent', 'agent-b');
is($rc, 0, 'guard probe slice completes');
($rc, $out) = job_cmd($one, 'guard', '--job', $gid, '--agent', 'agent-a',
	'--worktree', $one, '--json');
is($rc, 1, 'guard refuses a done slice');
is(JSON::PP->new->utf8->decode($out)->{blockers}[0]{kind}, 'done', 'guard blocker kind is done');

# 6. explicit --job links an open slice and takes it.
($rc, $out) = job_cmd($two, 'post', '--json', '--title', 'explicit link slice',
	'--paths', 'lib/Explicit.pm', '--agent', 'agent-b');
my $eid = JSON::PP->new->utf8->decode($out)->{job}{id};
($rc, $out, $err) = claim_cmd($two, 'claim', '--goal', 'explicit link work',
	'--paths', 'lib/Explicit.pm', '--job', $eid, '--agent', 'agent-b');
is($rc, 0, 'claim --job links an existing open slice') or diag("$out$err");
like($out, qr/slice: $eid/, 'claim names the linked slice');
my $ej = json_file("$jobs/$eid.json");
is($ej->{'status'}, 'claimed', 'explicit slice is taken');
is($ej->{'claim_id'}, '00000002', 'explicit slice links the claim');

# 6b. re-claiming an auto-posted slice with an explicit --job removes the stray.
($rc) = git_in($repo, 'worktree', 'add', '-q', "$repo/.worktrees/stray", '-b', 'agent/stray');
is($rc, 0, 'worktree stray');
my $stray = "$repo/.worktrees/stray";
($rc, $out, $err) = claim_cmd($stray, 'claim', '--goal', 'stray cleanup work',
	'--paths', 'lib/Stray.pm', '--agent', 'agent-s');
is($rc, 0, 'stray claim auto-posts a slice') or diag("$out$err");
my ($stray_job) = $out =~ /slice: (\d+) \(created\)/;
ok(defined $stray_job && length $stray_job, 'stray slice id named') or diag($out);
ok(-f "$jobs/$stray_job.json", 'stray slice job exists');
($rc, $out) = job_cmd($stray, 'post', '--json', '--title', 'real stray target slice',
	'--paths', 'lib/Stray.pm', '--agent', 'agent-s');
my $target_job = JSON::PP->new->utf8->decode($out)->{job}{id};
($rc, $out, $err) = claim_cmd($stray, 'claim', '--goal', 'stray cleanup work',
	'--paths', 'lib/Stray.pm', '--job', $target_job, '--agent', 'agent-s');
is($rc, 0, 're-claim with an explicit job succeeds') or diag("$out$err");
like($out, qr/removed stray slice \Q$stray_job\E/, 're-claim reports the stray slice removed');
ok(!-f "$jobs/$stray_job.json", 'the auto-posted stray slice is deleted');
my ($stray_claim) = grep { ($_->{'worktree'} // '') eq $stray } map { json_file($_) } glob("$claims/*.json");
is($stray_claim->{'job_id'}, $target_job, 'claim now links the explicit slice');

# 7. agent_write requires a claim linked to a live slice.
($rc, $out, $err) = run_aw($three, "package Other;\nsub x { return 1; }\n1;\n", 'lib/Other.pm');
is($rc, 1, 'write without a claim is refused');
like($out . $err, qr/claim guard: no active claim/, 'write refusal says to claim a slice');
ok(index(read_raw("$three/lib/Other.pm"), 'sub x') < 0, 'refused write changed nothing');

($rc, $out, $err) = claim_cmd($three, 'claim', '--goal', 'legacy no-job work',
	'--paths', 'lib/Other.pm', '--no-job', '--agent', 'agent-c');
is($rc, 0, 'claim --no-job still works for legacy callers') or diag("$out$err");
($rc, $out, $err) = run_aw($three, "package Other;\nsub x { return 2; }\n1;\n", 'lib/Other.pm');
is($rc, 1, 'write with an unlinked claim is refused');
like($out . $err, qr/has no linked slice/, 'refusal names the missing linked slice');

($rc, $out, $err) = run_aw($one, "package Camera;\nsub shoot { return 2; }\n1;\n", 'lib/Camera.pm');
is($rc, 1, 'write after the linked slice was completed is refused');
like($out . $err, qr/slice 00000001 is already done/, 'write refusal names the completed slice');

($rc, $out) = job_cmd($one, 'post', '--json', '--title', 'camera follow-up slice',
	'--paths', 'lib/Camera.pm', '--agent', 'agent-a');
my $fid = JSON::PP->new->utf8->decode($out)->{job}{id};
($rc, $out, $err) = claim_cmd($one, 'claim', '--goal', 'camera follow-up work',
	'--paths', 'lib/Camera.pm', '--job', $fid, '--agent', 'agent-a');
is($rc, 0, 'claim links a new live slice') or diag("$out$err");
($rc, $out, $err) = run_aw($one, "package Camera;\nsub shoot { return 2; }\n1;\n", 'lib/Camera.pm');
is($rc, 0, 'write with a claim linked to a claimed slice succeeds') or diag("stderr: $err");
like(read_raw("$one/lib/Camera.pm"), qr/sub shoot \{ return 2; \}/, 'the write landed');

# 7b. a job linked to a coding thread is owned by that thread's agent.
($rc) = git_in($repo, 'worktree', 'add', '-q', "$repo/.worktrees/five", '-b', 'agent/five');
is($rc, 0, 'worktree five');
my $five = "$repo/.worktrees/five";
($rc, $out) = job_cmd($two, 'post', '--json', '--title', 'prompt thread slice',
	'--paths', 'lib/Prompt.pm', '--agent', 'agent-b');
my $tjid = JSON::PP->new->utf8->decode($out)->{job}{id};
($rc, $out) = job_cmd($two, 'link', '--id', $tjid, '--thread', 'ide_agent_abc', '--host', 'local', '--json');
is($rc, 0, 'slice links to its coding thread') or diag($out);
($rc, $out) = job_cmd($two, 'status', '--id', $tjid, '--status', 'planning', '--agent', 'prompt-to-agent', '--json');
is($rc, 0, 'slice is planning under prompt-to-agent');
($rc, $out) = job_cmd($five, 'guard', '--job', $tjid, '--agent', 'coding-agent/scopeabc', '--worktree', $five, '--json');
is($rc, 1, 'another agent cannot guard the linked slice');
($rc, $out) = job_cmd($five, 'guard', '--job', $tjid, '--agent', 'coding-agent/scopeabc', '--worktree', $five, '--thread', 'ide_agent_abc', '--json');
is($rc, 0, 'the thread own guard accepts its linked slice') or diag($out);
is(JSON::PP->new->utf8->decode($out)->{action}, 'use', 'guard returns use for the thread own slice');
($rc, $out, $err) = job_cmd($five, 'take', '--id', $tjid, '--agent', 'coding-agent/scopeabc', '--json');
is($rc, 1, 'take without the thread is still refused');
($rc, $out, $err) = job_cmd($five, 'take', '--id', $tjid, '--agent', 'coding-agent/scopeabc', '--thread', 'ide_agent_abc', '--json');
is($rc, 0, 'take with the thread takes the linked slice') or diag("$out$err");
is(json_file("$jobs/$tjid.json")->{claimed_by}, 'coding-agent/scopeabc', 'the taken slice records the coding agent');

# 7c. agent_claim --thread links and takes the job linked to that thread.
($rc, $out) = job_cmd($two, 'post', '--json', '--title', 'thread claim work',
	'--paths', 'lib/PromptClaim.pm', '--agent', 'prompt-to-agent');
my $cjid = JSON::PP->new->utf8->decode($out)->{job}{id};
job_cmd($two, 'link', '--id', $cjid, '--thread', 'ide_agent_claim', '--host', 'local', '--json');
job_cmd($two, 'status', '--id', $cjid, '--status', 'planning', '--agent', 'prompt-to-agent', '--json');
($rc, $out, $err) = claim_cmd($five, 'claim', '--goal', 'thread claim work',
	'--paths', 'lib/PromptClaim.pm', '--agent', 'coding-agent/scopeclaim', '--thread', 'ide_agent_claim');
is($rc, 0, 'claim --thread matches the job linked to its thread') or diag("$out$err");
like($out, qr/slice: $cjid/, 'claim names the linked thread slice');
is(json_file("$jobs/$cjid.json")->{claimed_by}, 'coding-agent/scopeclaim', 'the claim take records the coding agent');

# 8. .shots checkpoints do not need a claim.
($rc, $out, $err) = run_aw($three, "# checkpoint\n", '.shots/AGENT-CHECKPOINT.md');
is($rc, 0, 'a .shots checkpoint write is exempt from the claim guard') or diag("stderr: $err");
# 9. take refuses a job whose paths another live claim or another agent's
# in-progress job already covers, before any work starts.
($rc) = git_in($repo, 'worktree', 'add', '-q', "$repo/.worktrees/six", '-b', 'agent/six');
is($rc, 0, 'worktree six');
($rc) = git_in($repo, 'worktree', 'add', '-q', "$repo/.worktrees/seven", '-b', 'agent/seven');
is($rc, 0, 'worktree seven');
my $six   = "$repo/.worktrees/six";
my $seven = "$repo/.worktrees/seven";
put_file("$repo/lib/Covered.pm", "package Covered;\n1;\n");
put_file("$repo/lib/SharedJob.pm", "package SharedJob;\n1;\n");
make_path("$repo/lib/JawnOS/Manager");
put_file("$repo/lib/JawnOS/Manager/Index.pm", "package JawnOS::Manager::Index;\n1;\n");
git_in($repo, 'add', 'lib');
git_in($repo, 'commit', '-q', '-m', 'cover fixtures');
($rc, $out, $err) = claim_cmd($six, 'claim', '--goal', 'cover worker',
	'--paths', 'lib/Covered.pm', '--task', 'cover-worker', '--agent', 'agent-f');
is($rc, 0, 'cover worker claim succeeds') or diag("$out$err");
my ($cov_claim) = grep { ($_->{'worktree'} // '') eq $six } map { json_file($_) } glob("$claims/*.json");
ok($cov_claim && $cov_claim->{'id'}, 'cover claim id found');
my $cov_claim_id = $cov_claim ? $cov_claim->{'id'} : '';
($rc, $out) = job_cmd($one, 'post', '--json', '--title', 'taken elsewhere work',
	'--paths', 'lib/Covered.pm', '--task', 'taken-elsewhere', '--agent', 'agent-g');
is($rc, 0, 'job on the covered path posted') or diag($out);
my $cov_job = JSON::PP->new->utf8->decode($out)->{job}{id};
($rc, $out, $err) = job_cmd($seven, 'take', '--id', $cov_job, '--agent', 'agent-g');
is($rc, 1, 'take refuses a job whose path another live claim covers');
like($out . $err, qr/already covered/, 'take refusal says the job is already covered');
like($out . $err, qr/claim $cov_claim_id .*already working on lib\/Covered\.pm/, 'take refusal names the claim and path');
like($out . $err, qr/agent-f/, 'take refusal names the claim holder');
is(json_file("$jobs/$cov_job.json")->{status}, 'open', 'refused take leaves the job open');
($rc, $out) = job_cmd($seven, 'guard', '--job', $cov_job, '--agent', 'agent-g',
	'--worktree', $seven, '--json');
is($rc, 1, 'guard refuses a covered job too');
my $cov_gd = JSON::PP->new->utf8->decode($out);
is($cov_gd->{action}, 'refuse', 'guard action is refuse for covered');
is($cov_gd->{blockers}[0]{kind}, 'covered', 'guard blocker kind is covered');
is($cov_gd->{blockers}[0]{id}, $cov_claim_id, 'guard covered blocker names the claim');
($rc, $out, $err) = job_cmd($seven, 'take', '--id', $cov_job, '--agent', 'agent-g', '--force');
is($rc, 0, 'take --force takes the covered job') or diag("$out$err");
like($out, qr/forced over 1 existing cover/, 'take --force names the displaced cover');
is(json_file("$jobs/$cov_job.json")->{status}, 'claimed', 'forced take claims the job');
my @notes = map { json_file($_) } glob("$claims/messages/*.json");
my ($displaced_note) = grep { ($_->{'text'} // '') =~ /took job \Q$cov_job\E/ } @notes;
ok($displaced_note, 'take --force leaves a message for the displaced claim holder');
ok(grep { $_ eq $cov_claim_id } @{ $displaced_note->{'to_claims'} || [] },
	'the message targets the displaced claim');
# A hot path is shared by design and does not refuse a take.
($rc) = git_in($repo, 'worktree', 'add', '-q', "$repo/.worktrees/eight", '-b', 'agent/eight');
is($rc, 0, 'worktree eight');
my $eight = "$repo/.worktrees/eight";
($rc, $out, $err) = claim_cmd($eight, 'claim', '--goal', 'hot path worker',
	'--paths', 'lib/JawnOS/Manager/Index.pm', '--task', 'hot-path-worker', '--agent', 'agent-h');
is($rc, 0, 'hot path claim succeeds') or diag("$out$err");
($rc, $out) = job_cmd($one, 'post', '--json', '--title', 'hot path work',
	'--paths', 'lib/JawnOS/Manager/Index.pm', '--task', 'hot-path-work', '--agent', 'agent-g');
my $hot_job = JSON::PP->new->utf8->decode($out)->{job}{id};
($rc, $out, $err) = job_cmd($seven, 'take', '--id', $hot_job, '--agent', 'agent-g');
is($rc, 0, 'take ignores a shared (hot) path claim') or diag("$out$err");
# Test-file paths are shared too: a test claim does not cover a slice.
($rc) = git_in($repo, 'worktree', 'add', '-q', "$repo/.worktrees/twelve", '-b', 'agent/twelve');
is($rc, 0, 'worktree twelve');
my $twelve = "$repo/.worktrees/twelve";
($rc, $out, $err) = claim_cmd($twelve, 'claim', '--goal', 'testfile claim share',
	'--paths', 't/2202-slice-claim-guard.t', '--task', 'testfile-claim-share', '--agent', 'agent-t');
is($rc, 0, 'test path claim succeeds') or diag("$out$err");
($rc, $out) = job_cmd($one, 'post', '--json', '--title', 'testfile claim job',
	'--paths', 't/2202-slice-claim-guard.t', '--task', 'testfile-claim-job', '--agent', 'agent-g');
my $test_job = JSON::PP->new->utf8->decode($out)->{job}{id};
($rc, $out, $err) = job_cmd($seven, 'take', '--id', $test_job, '--agent', 'agent-g');
is($rc, 0, 'take ignores a shared (test) path claim') or diag("$out$err");
# A stale claim (worktree gone, expired pulse) does not cover a job.
my $stale_id = sprintf('%08d', 900);
put_file("$claims/$stale_id.json", JSON::PP->new->utf8->pretty->encode({
	id => $stale_id, agent => 'agent-stale', task => 'stale-work', goal => 'stale work',
	paths => ['lib/Stale.pm'], worktree => "$repo/.worktrees/gone",
	updated => time, started => time - 60, pulse => time, lease_ttl => 1800,
}));
($rc, $out) = job_cmd($one, 'post', '--json', '--title', 'stale path work',
	'--paths', 'lib/Stale.pm', '--task', 'stale-path-work', '--agent', 'agent-g');
my $stale_job = JSON::PP->new->utf8->decode($out)->{job}{id};
($rc, $out, $err) = job_cmd($seven, 'take', '--id', $stale_job, '--agent', 'agent-g');
is($rc, 0, 'a stale claim does not refuse a take') or diag("$out$err");
# Another agent's in-progress job on a shared path refuses a take too.
($rc, $out) = job_cmd($one, 'post', '--json', '--title', 'shared path alpha',
	'--paths', 'lib/SharedJob.pm', '--task', 'shared-alpha', '--agent', 'agent-b');
my $sja = JSON::PP->new->utf8->decode($out)->{job}{id};
($rc, $out, $err) = job_cmd($two, 'take', '--id', $sja, '--agent', 'agent-b', '--status', 'building');
is($rc, 0, 'alpha job taken by agent-b') or diag("$out$err");
($rc, $out) = job_cmd($one, 'post', '--json', '--title', 'shared path beta',
	'--paths', 'lib/SharedJob.pm', '--task', 'shared-beta', '--agent', 'agent-g');
my $sjb = JSON::PP->new->utf8->decode($out)->{job}{id};
($rc, $out, $err) = job_cmd($seven, 'take', '--id', $sjb, '--agent', 'agent-g');
is($rc, 1, 'take refuses a job whose path another agent in-progress job covers');
like($out . $err, qr/job $sja is already building by agent-b/, 'take refusal names the covering job and holder');
# A take refusal whose holder looks stale says so and points at --force.
($rc, $out) = job_cmd($one, 'post', '--json', '--title', 'stale holder work',
	'--paths', 'lib/StaleHolder.pm', '--task', 'stale-holder', '--agent', 'agent-g');
my $sjh = JSON::PP->new->utf8->decode($out)->{job}{id};
my $stale_job_path = "$jobs/$sjh.json";
my $sjh_data = json_file($stale_job_path);
$sjh_data->{'status'} = 'claimed';
$sjh_data->{'claimed_by'} = 'agent-ghost';
$sjh_data->{'claimed_at'} = time - 3 * 86400;
$sjh_data->{'worktree'} = "$repo/.worktrees/ghost";
put_file($stale_job_path, JSON::PP->new->utf8->pretty->encode($sjh_data));
($rc, $out, $err) = job_cmd($seven, 'take', '--id', $sjh, '--agent', 'agent-g');
is($rc, 1, 'take still refuses another holder job');
like($out . $err, qr/holder looks stale/, 'the refusal says the holder looks stale');
like($out . $err, qr/--force/, 'the stale refusal points at --force');
# 10. A shared co-edit claim (both sides --shared) does not cover a path.
# The second claim is honoured by the job-board slice guard without --force
# (agent_claim.pl passes the incoming --shared), and the take/guard cover
# ignores both shared claims.
put_file("$repo/lib/SharedCover.pm", "package SharedCover;\n1;\n");
git_in($repo, 'add', 'lib/SharedCover.pm');
git_in($repo, 'commit', '-q', '-m', 'shared cover fixture');
($rc) = git_in($repo, 'worktree', 'add', '-q', "$repo/.worktrees/nine", '-b', 'agent/nine');
is($rc, 0, 'worktree nine');
my $nine = "$repo/.worktrees/nine";
($rc) = git_in($repo, 'worktree', 'add', '-q', "$repo/.worktrees/ten", '-b', 'agent/ten');
is($rc, 0, 'worktree ten');
my $ten = "$repo/.worktrees/ten";
($rc, $out, $err) = claim_cmd($nine, 'claim', '--goal', 'shared cover first',
	'--paths', 'lib/SharedCover.pm', '--task', 'shared-cover-first', '--agent', 'agent-f', '--shared');
is($rc, 0, 'first shared claim succeeds') or diag("$out$err");
my ($nine_claim) = grep { ($_->{'worktree'} // '') eq $nine } map { json_file($_) } glob("$claims/*.json");
ok($nine_claim && $nine_claim->{'job_id'}, 'first shared claim links a slice');
($rc, $out, $err) = claim_cmd($ten, 'claim', '--goal', 'shared cover second',
	'--paths', 'lib/SharedCover.pm', '--task', 'shared-cover-second', '--agent', 'agent-h', '--shared');
is($rc, 0, 'shared co-edit claim on the same path succeeds without --force') or diag("$out$err");
my ($ten_claim) = grep { ($_->{'worktree'} // '') eq $ten } map { json_file($_) } glob("$claims/*.json");
ok($ten_claim && $ten_claim->{'id'}, 'second shared claim id found');
is($ten_claim->{'job_id'}, $nine_claim->{'job_id'}, 'shared co-edit claim links the shared holder slice instead of posting a second one');
($rc, $out) = job_cmd($one, 'post', '--json', '--title', 'shared cover job',
	'--paths', 'lib/SharedCover.pm', '--task', 'shared-cover-job', '--agent', 'agent-g');
my $scj = JSON::PP->new->utf8->decode($out)->{job}{id};
($rc, $out, $err) = job_cmd($ten, 'take', '--id', $scj, '--agent', 'agent-h',
	'--claim', ($ten_claim ? $ten_claim->{'id'} : ''));
is($rc, 0, 'take ignores a shared co-edit claim when the taker is shared') or diag("$out$err");
# 11. A job whose recorded holder claim is gone no longer covers the path.
($rc, $out) = job_cmd($one, 'post', '--json', '--title', 'orphan holder work',
	'--paths', 'lib/OrphanCover.pm', '--task', 'orphan-holder', '--agent', 'agent-g');
my $ohj = JSON::PP->new->utf8->decode($out)->{job}{id};
my $oh_path = "$jobs/$ohj.json";
my $oh = json_file($oh_path);
$oh->{'status'} = 'claimed';
$oh->{'claimed_by'} = 'agent-ghost';
$oh->{'claimed_at'} = time - 3 * 86400;
$oh->{'worktree'} = "$repo/.worktrees/ghost";
$oh->{'claim_id'} = '00000999';
put_file($oh_path, JSON::PP->new->utf8->pretty->encode($oh));
($rc, $out) = job_cmd($one, 'post', '--json', '--title', 'orphan path work',
	'--paths', 'lib/OrphanCover.pm', '--task', 'orphan-path', '--agent', 'agent-g');
my $opj = JSON::PP->new->utf8->decode($out)->{job}{id};
($rc, $out, $err) = job_cmd($seven, 'take', '--id', $opj, '--agent', 'agent-g');
is($rc, 0, 'a job whose holder claim is gone does not cover a take') or diag("$out$err");
# 12. A stale claim puts its unfinished linked job back to open; a done job stays done.
($rc) = git_in($repo, 'worktree', 'add', '-q', "$repo/.worktrees/eleven", '-b', 'agent/eleven');
is($rc, 0, 'worktree eleven');
my $eleven = "$repo/.worktrees/eleven";
($rc, $out, $err) = claim_cmd($eleven, 'claim', '--goal', 'idle claim reopens slice',
	'--paths', 'lib/IdleReopen.pm', '--task', 'idle-reopens-slice', '--agent', 'agent-s');
is($rc, 0, 'stale reopen claim succeeds') or diag("$out$err");
my ($sr_claim) = grep { ($_->{'worktree'} // '') eq $eleven } map { json_file($_) } glob("$claims/*.json");
ok($sr_claim && $sr_claim->{'id'}, 'stale reopen claim id found');
my $sr_id = $sr_claim->{'id'};
my $sr_job = $sr_claim->{'job_id'};
ok(length $sr_job, 'claim links a slice job');
is(json_file("$jobs/$sr_job.json")->{'status'}, 'claimed', 'linked job starts claimed');
my $sr_path = "$claims/$sr_id.json";
my $sr_data = json_file($sr_path);
$sr_data->{'phase'} = 'working';
$sr_data->{'lease_ttl'} = 3600;
$sr_data->{'pulse'} = time - 3700;
$sr_data->{'updated'} = time - 3700;
put_file($sr_path, JSON::PP->new->utf8->pretty->encode($sr_data));
($rc, $out) = job_cmd($repo, 'list', '--json', '--id', $sr_job);
my $sr_list = JSON::PP->new->utf8->decode($out);
my ($sr_row) = grep { ($_->{'id'} // '') eq $sr_job } @{ $sr_list->{'jobs'} || [] };
is($sr_row->{'status'}, 'open', 'a stale claim returns its unfinished job to open');
is($sr_row->{'claim_id'}, undef, 'the reopened job drops the stale claim link');
ok(-f $sr_path, 'job reconciliation leaves the stale claim file for prune');
# Prune also reopens a claimed unfinished job.
my $sr_job_data = json_file("$jobs/$sr_job.json");
$sr_job_data->{'status'} = 'claimed';
$sr_job_data->{'claim_id'} = $sr_id;
$sr_job_data->{'claimed_by'} = 'agent-s';
put_file("$jobs/$sr_job.json", JSON::PP->new->utf8->pretty->encode($sr_job_data));
($rc, $out, $err) = claim_cmd($repo, 'prune');
is($rc, 0, 'prune runs with a stale linked job') or diag("$out$err");
like($out, qr/pruned \Q$sr_id\E/, 'prune removes the stale claim');
is(json_file("$jobs/$sr_job.json")->{'status'}, 'open', 'prune returns its unfinished job to open');
# A landed (done) job stays done.
my $sr_done = json_file("$jobs/$sr_job.json");
$sr_done->{'status'} = 'done';
$sr_done->{'claim_id'} = $sr_id;
put_file("$jobs/$sr_job.json", JSON::PP->new->utf8->pretty->encode($sr_done));
put_file($sr_path, JSON::PP->new->utf8->pretty->encode($sr_data));
job_cmd($repo, 'list', '--json', '--id', $sr_job);
is(json_file("$jobs/$sr_job.json")->{'status'}, 'done', 'a landed job stays done when the claim is stale');
# A completion-stamped job (finished, status never flipped) is marked done
# by reconciliation, never reopened for a leader to hand out again.
my $sr_comp = json_file("$jobs/$sr_job.json");
$sr_comp->{'status'} = 'building';
$sr_comp->{'claim_id'} = $sr_id;
$sr_comp->{'claimed_by'} = 'agent-s';
$sr_comp->{'completed_by'} = 'agent-s';
$sr_comp->{'completed_at'} = time - 60;
put_file("$jobs/$sr_job.json", JSON::PP->new->utf8->pretty->encode($sr_comp));
job_cmd($repo, 'list', '--json', '--id', $sr_job);
is(json_file("$jobs/$sr_job.json")->{'status'}, 'done', 'reconciliation marks a completion-stamped job done, not open');
is(json_file("$jobs/$sr_job.json")->{'completed_by'}, 'agent-s', 'the completion stamps survive reconciliation');
# Prune agrees: the same job under a fresh stale claim file is done, not reopened.
$sr_comp->{'status'} = 'building';
put_file("$jobs/$sr_job.json", JSON::PP->new->utf8->pretty->encode($sr_comp));
put_file($sr_path, JSON::PP->new->utf8->pretty->encode($sr_data));
($rc, $out, $err) = claim_cmd($repo, 'prune');
is($rc, 0, 'prune runs with a completion-stamped stale job') or diag("$out$err");
is(json_file("$jobs/$sr_job.json")->{'status'}, 'done', 'prune marks a completion-stamped job done, not open');

# 13. Per-file claim areas: a disjoint area on the same file claims and takes
# fine through the whole guard path; an overlapping area still refuses.
($rc) = git_in($repo, 'worktree', 'add', '-q', "$repo/.worktrees/areaone", '-b', 'agent/areaone');
is($rc, 0, 'worktree areaone');
($rc) = git_in($repo, 'worktree', 'add', '-q', "$repo/.worktrees/areatwo", '-b', 'agent/areatwo');
is($rc, 0, 'worktree areatwo');
my $twelve = "$repo/.worktrees/areaone";
my $thirteen = "$repo/.worktrees/areatwo";
($rc, $out, $err) = claim_cmd($twelve, 'claim', '--goal', 'painting alpha symbol',
	'--paths', 'lib/BigFile.pm', '--task', 'bigfile-alpha', '--agent', 'agent-a',
	'--areas', 'lib/BigFile.pm#alphaSym');
is($rc, 0, 'first big-file area claim succeeds') or diag("$out$err");
($rc, $out, $err) = claim_cmd($thirteen, 'claim', '--goal', 'resizing beta widget',
	'--paths', 'lib/BigFile.pm', '--task', 'bigfile-beta', '--agent', 'agent-b',
	'--areas', 'lib/BigFile.pm#betaSym');
is($rc, 0, 'a disjoint area claim on the same file succeeds through the slice guard') or diag("$out$err");
like($out, qr/shares disjoint area/, 'the disjoint area share is reported');
like($out, qr/slice: \d+ \(created\)/, 'the disjoint area gets its own slice');
my ($thirteen_claim) = grep { ($_->{'worktree'} // '') eq $thirteen } map { json_file($_) } glob("$claims/*.json");
ok($thirteen_claim && $thirteen_claim->{'job_id'}, 'disjoint area claim links its slice');
# An overlapping area still refuses at the claim gate.
($rc) = git_in($repo, 'worktree', 'add', '-q', "$repo/.worktrees/areathree", '-b', 'agent/areathree');
is($rc, 0, 'worktree areathree');
my $fourteen = "$repo/.worktrees/areathree";
($rc, $out, $err) = claim_cmd($fourteen, 'claim', '--goal', 'bigfile alpha again',
	'--paths', 'lib/BigFile.pm', '--task', 'bigfile-alpha-again', '--agent', 'agent-c',
	'--areas', 'lib/BigFile.pm#alphaSym');
is($rc, 1, 'an overlapping area claim is refused');
# take_other_cover: a job on the same file takes fine for a disjoint area.
($rc, $out) = job_cmd($one, 'post', '--json', '--title', 'bigfile gamma work',
	'--paths', 'lib/BigFile.pm', '--task', 'bigfile-gamma', '--agent', 'agent-g');
is($rc, 0, 'a same-file job posts') or diag($out);
my $gamma_job = JSON::PP->new->utf8->decode($out)->{job}{id};
($rc, $out, $err) = job_cmd($thirteen, 'take', '--id', $gamma_job, '--agent', 'agent-b',
	'--claim', ($thirteen_claim ? $thirteen_claim->{'id'} : ''));
is($rc, 0, 'take ignores a disjoint-area claim on the same file') or diag("$out$err");
# guard --areas: a probe area disjoint from every holder covers nothing.
($rc, $out) = job_cmd($fourteen, 'post', '--json', '--title', 'bigfile delta work',
	'--paths', 'lib/BigFile.pm', '--task', 'bigfile-delta', '--agent', 'agent-c');
my $delta_job = JSON::PP->new->utf8->decode($out)->{job}{id};
($rc, $out) = job_cmd($fourteen, 'guard', '--job', $delta_job, '--agent', 'agent-c',
	'--worktree', $fourteen, '--areas', 'lib/BigFile.pm#zetaSym', '--json');
is($rc, 0, 'explicit guard with a disjoint probe area passes') or diag($out);
is(JSON::PP->new->utf8->decode($out)->{action}, 'use', 'guard action is use for the disjoint probe');
($rc, $out) = job_cmd($fourteen, 'guard', '--job', $delta_job, '--agent', 'agent-c',
	'--worktree', $fourteen, '--areas', 'lib/BigFile.pm#betaSym', '--json');
is($rc, 1, 'explicit guard with an overlapping probe area refuses');
is(JSON::PP->new->utf8->decode($out)->{action}, 'refuse', 'guard action is refuse for the overlapping probe');

# 13b. A sibling job with a live holder claim covers only the holder claim
# paths the job itself declares, not the board's broader path globs: a
# wholesale job (lib/Whole/) whose holder works one narrow file does not
# block a disjoint sibling write, while an overlapping holder claim still does.
($rc) = git_in($repo, 'worktree', 'add', '-q', "$repo/.worktrees/wideone", '-b', 'agent/wideone');
is($rc, 0, 'worktree wideone');
($rc) = git_in($repo, 'worktree', 'add', '-q', "$repo/.worktrees/widetwo", '-b', 'agent/widetwo');
is($rc, 0, 'worktree widetwo');
my $wideone = "$repo/.worktrees/wideone";
my $widetwo = "$repo/.worktrees/widetwo";
($rc, $out, $err) = claim_cmd($wideone, 'claim', '--goal', 'miner alpha frobnicate',
	'--paths', 'lib/Whole/Mine.pm', '--task', 'whole-dir-mine', '--agent', 'agent-mine');
is($rc, 0, 'miner claim succeeds') or diag("$out$err");
($rc, $out, $err) = claim_cmd($widetwo, 'claim', '--goal', 'holder beta quux',
	'--paths', 'lib/Whole/Narrow.pm', '--task', 'whole-dir-holder', '--agent', 'agent-holder');
is($rc, 0, 'narrow holder claim succeeds') or diag("$out$err");
my ($holder_claim) = grep { ($_->{'worktree'} // '') eq $widetwo } map { json_file($_) } glob("$claims/*.json");
ok($holder_claim && $holder_claim->{'job_id'}, 'holder claim links its slice');
my $holder_job = $holder_claim ? $holder_claim->{'job_id'} : '';
my $holder_job_path = "$jobs/$holder_job.json";
my $holder_job_data = json_file($holder_job_path);
$holder_job_data->{'paths'} = ['lib/Whole/'];
put_file($holder_job_path, JSON::PP->new->utf8->pretty->encode($holder_job_data));
# A claim that collides with the broad holder job gets the narrow-to-claim
# hint while the job's declared paths are broader than its live claim paths.
($rc) = git_in($repo, 'worktree', 'add', '-q', "$repo/.worktrees/widethree", '-b', 'agent/widethree');
is($rc, 0, 'worktree widethree');
my $widethree = "$repo/.worktrees/widethree";
($rc, $out, $err) = claim_cmd($widethree, 'claim', '--goal', 'holder beta quux',
	'--paths', 'lib/Whole/Other.pm', '--task', 'whole-dir-holder-again', '--agent', 'agent-x');
is($rc, 1, 'a title collision with the broad holder job is refused');
like($out . $err, qr/narrow it: perl scripts\/agent_jobs\.pl update --id \Q$holder_job\E --narrow-to-claim/,
	'the refusal suggests narrowing the holder job to its live claim');
# Claim-time path matching is scoped to the holder claim paths too: a new
# claim on another file under the broad job path still succeeds.
($rc, $out, $err) = claim_cmd($widethree, 'claim', '--goal', 'third gamma zeta',
	'--paths', 'lib/Whole/Other.pm', '--task', 'whole-dir-other', '--agent', 'agent-x');
is($rc, 0, 'a new claim under the broad job path succeeds when the holder claim is disjoint') or diag("$out$err");
($rc, $out, $err) = run_aw($wideone, "package Whole::Mine;\n1;\n", 'lib/Whole/Mine.pm');
is($rc, 0, 'a sibling write is not blocked by the holder job broad board path') or diag("stderr: $err");
# update --narrow-to-claim narrows the holder job to its live claim paths.
my ($njrc, $njout) = job_cmd($wideone, 'update', '--id', $holder_job, '--narrow-to-claim', '--json');
is($njrc, 0, 'update --narrow-to-claim succeeds') or diag($njout);
my $njob = eval { JSON::PP->new->utf8->decode($njout) };
is_deeply(ref $njob eq 'HASH' ? $njob->{job}{paths} : undef, ['lib/Whole/Narrow.pm'],
	'holder job paths narrowed to the claim path');
my $nje = '';
($njrc, $njout, $nje) = job_cmd($wideone, 'update', '--id', $holder_job, '--narrow-to-claim', '--json');
is($njrc, 1, 're-narrowing an already narrow job is refused');
like($njout . $nje, qr/already as narrow/, 'the refusal says the job is already narrow');
($rc, $out) = job_cmd($wideone, 'post', '--json', '--title', 'no claim narrow target',
	'--paths', 'lib/Whole/', '--task', 'no-claim-narrow', '--agent', 'agent-mine');
my $ncj = eval { JSON::PP->new->utf8->decode($out) };
my $ncjid = ref $ncj eq 'HASH' && ref $ncj->{job} eq 'HASH' ? ($ncj->{job}{id} // '') : '';
ok(length $ncjid, 'unclaimed narrow target job posted');
($njrc, $njout, $nje) = job_cmd($wideone, 'update', '--id', $ncjid, '--narrow-to-claim', '--json');
is($njrc, 1, 'update --narrow-to-claim refuses a job with no live holder claim');
like($njout . $nje, qr/no live holder claim/, 'the refusal names the missing holder claim');
my ($miner_claim) = grep { ($_->{'worktree'} // '') eq $wideone } map { json_file($_) } glob("$claims/*.json");
my $miner_job = $miner_claim ? ($miner_claim->{'job_id'} // '') : '';
ok(length $miner_job, 'miner claim links its slice');
my $miner_job_data = json_file("$jobs/$miner_job.json");
$miner_job_data->{'paths'} = ['lib/Whole/Mine.pm', 'lib/Whole/Narrow.pm'];
put_file("$jobs/$miner_job.json", JSON::PP->new->utf8->pretty->encode($miner_job_data));
($rc, $out) = job_cmd($wideone, 'guard', '--job', $miner_job, '--agent', 'agent-mine',
	'--worktree', $wideone, '--claim', ($miner_claim ? $miner_claim->{'id'} : ''), '--json');
is($rc, 1, 'a slice that really overlaps the holder claim path is still refused');
my $mgd = eval { JSON::PP->new->utf8->decode($out) };
is(ref $mgd eq 'HASH' ? $mgd->{action} : '', 'refuse', 'guard refusal names refuse');

# 14. Sibling checkouts with no scripts/ of their own (junderground root and
# *-worktrees worktree paths) get slice linking from the house jobs script
# beside agent_claim.pl, on the sibling repo's own board.
{
	my $sib = "$tmp/junderground/repo";
	make_path("$sib/lib/JawnOS/Domain", "$tmp/junderground-worktrees");
	copy("$root/lib/JawnOS/Domain/PrivacyFilter.pm", "$sib/lib/JawnOS/Domain/PrivacyFilter.pm")
		or die "copy sibling PrivacyFilter.pm: $!";
	put_file("$sib/lib/BigFile.ex", "defmodule BigFile do\nend\n");
	git_in($sib, 'init', '-q', '-b', 'working');
	git_in($sib, 'config', 'user.email', '[[EMAIL_A8CE45B5]]');
	git_in($sib, 'config', 'user.name',  'sibling guard test');
	git_in($sib, 'add', '.');
	git_in($sib, 'commit', '-q', '-m', 'sibling seed');
	my $sib_one = "$tmp/junderground-worktrees/one";
	my $sib_two = "$tmp/junderground-worktrees/two";
	my $sib_three = "$tmp/junderground-worktrees/three";
	($rc) = git_in($sib, 'worktree', 'add', '-q', $sib_one, '-b', 'agent/sib-one');
	is($rc, 0, 'sibling worktree one');
	($rc) = git_in($sib, 'worktree', 'add', '-q', $sib_two, '-b', 'agent/sib-two');
	is($rc, 0, 'sibling worktree two');
	($rc) = git_in($sib, 'worktree', 'add', '-q', $sib_three, '-b', 'agent/sib-three');
	is($rc, 0, 'sibling worktree three');
	ok(!-f "$sib/scripts/agent_jobs.pl", 'the sibling checkout has no jobs script of its own');
	($rc, $out, $err) = claim_cmd($sib_one, 'claim', '--goal', 'painting alpha symbol',
		'--paths', 'lib/BigFile.ex', '--task', 'sib-alpha', '--agent', 'agent-a',
		'--areas', 'lib/BigFile.ex#alphaSym');
	is($rc, 0, 'sibling claim succeeds through the house scripts') or diag("$out$err");
	like($out, qr/slice: 00000001 \(created\)/, 'the sibling claim creates and links a slice');
	my $sib_job = json_file("$sib/.git/agent-claims/jobs/00000001.json");
	ok($sib_job, 'the slice lives on the sibling repo board');
	is($sib_job ? $sib_job->{'status'} : '', 'claimed', 'the sibling slice is claimed');
	($rc, $out, $err) = claim_cmd($sib_two, 'claim', '--goal', 'resizing beta widget',
		'--paths', 'lib/BigFile.ex', '--task', 'sib-beta', '--agent', 'agent-b',
		'--areas', 'lib/BigFile.ex#betaSym');
	is($rc, 0, 'a disjoint area claim in the sibling repo succeeds') or diag("$out$err");
	like($out, qr/shares disjoint area/, 'the sibling disjoint area share is reported');
	like($out, qr/slice: 00000002 \(created\)/, 'the disjoint sibling area gets its own slice');
	($rc, $out, $err) = claim_cmd($sib_three, 'claim', '--goal', 'painting alpha again',
		'--paths', 'lib/BigFile.ex', '--task', 'sib-alpha-again', '--agent', 'agent-c',
		'--areas', 'lib/BigFile.ex#alphaSym');
	is($rc, 1, 'an overlapping area in the sibling repo is refused');
}

done_testing;
