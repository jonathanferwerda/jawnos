#!/usr/bin/perl
# tests-for: lib/JawnOS/Manager/Part29.pm
# covers:    the Coding agent write/patch claim guard - writes and patches are
#            refused without a claim linked to a live slice, succeed after the
#            Coding agent claims one (auto slice) or takes a slice with the job
#            verb, refuse again once the slice is done, and exempt .shots and
#            gitignored files.

use strict;
use warnings;
no warnings 'once';
use utf8;

use FindBin;
use lib "$FindBin::Bin/../lib";
use Cwd qw(abs_path getcwd);
use File::Copy qw(copy);
use File::Path qw(make_path);
use File::Slurp qw(read_file write_file);
use File::Temp qw(tempdir);
use IPC::Open3 qw(open3);
use Mojo::JSON qw(decode_json);
use Symbol qw(gensym);
use Test::More;

my $root = abs_path("$FindBin::Bin/..");
delete $ENV{'JAWNOS_AGENT'};

require JawnOS::Domain::Loader;
require JawnOS::Domain::Coding;
require JawnOS::Domain::Misc;
require "$root/perl/gb/03_engines_and_tools.pl";
require "$root/lib/JawnOS/Manager/Part29.pm";

{
	no warnings 'redefine';
	*Manager::coding_path = sub { &subs::coding_path(@_) };
}

sub sh {
	my ($cwd, @cmd) = @_;
	delete local $ENV{'GIT_DIR'};
	delete local $ENV{'GIT_WORK_TREE'};
	delete local $ENV{'GIT_INDEX_FILE'};
	delete local $ENV{'GIT_OBJECT_DIRECTORY'};
	delete local $ENV{'GIT_COMMON_DIR'};
	delete local $ENV{'JAWNOS_CLAIM_TTL'};
	delete local $ENV{'JAWNOS_AGENT'};
	my $old = getcwd();
	chdir($cwd) or die "chdir $cwd: $!";
	my $err = gensym;
	my ($in, $out);
	my $pid = open3($in, $out, $err, @cmd);
	close $in;
	local $/;
	my $o = <$out> // '';
	my $e = <$err> // '';
	waitpid($pid, 0);
	chdir($old) or die "chdir back: $!";
	return ($? >> 8, $o . $e);
}

sub git_in {
	my ($dir, @args) = @_;
	my ($code, $out) = sh($dir, 'git', @args);
	$out =~ s/\s+$//;
	return ($code, $out);
}

my $tmp = tempdir(CLEANUP => 1);
my $repo = "$tmp/repo";
make_path("$repo/scripts", "$repo/lib");
write_file("$repo/.gitignore", "/.worktrees/\n/.shots/\nignored.txt\n");
write_file("$repo/lib/Thing.pm", "package Thing;\nour \$v = 1;\n1;\n");
for my $name (qw(agent_claim.pl agent_jobs.pl)) {
	copy("$root/scripts/$name", "$repo/scripts/$name") or die "copy $name: $!";
	chmod(0755, "$repo/scripts/$name");
}
my $rc;
($rc) = git_in($repo, 'init', '-q', '-b', 'working');
is($rc, 0, 'temp repo initialised');
git_in($repo, 'config', 'user.email', 'coding-guard@example.test');
git_in($repo, 'config', 'user.name', 'coding guard test');
git_in($repo, 'add', '.');
($rc) = git_in($repo, 'commit', '-q', '-m', 'seed');
is($rc, 0, 'seed commit');
my $wt2 = "$repo/.worktrees/two";
($rc) = git_in($repo, 'worktree', 'add', '-q', $wt2, '-b', 'agent/two');
is($rc, 0, 'second worktree');
write_file("$wt2/lib/Two.pm", "package Two;\nour \$v = 1;\n1;\n");
my $wt3 = "$repo/.worktrees/three";
($rc) = git_in($repo, 'worktree', 'add', '-q', $wt3, '-b', 'agent/three');
is($rc, 0, 'third worktree');
write_file("$wt3/lib/Three.pm", "package Three;\nour \$v = 1;\n1;\n");

my $active_repo = $repo;
no warnings 'redefine';
local *subs::coding_repo = sub { $active_repo };
local *Manager::coding_repo = sub { $active_repo };
local *subs::coding_verify_text = sub { '' };

sub act {
	my ($action, $opt) = @_;
	return Manager::coding_execute(undef, $action, {},
		$opt // { privacy_scope => 'codingguard01' });
}

sub norm_wt {
	my ($p) = @_;
	$p = defined $p ? "$p" : '';
	$p =~ s{/+$}{};
	my $r = eval { abs_path($p) };
	return defined $r && length $r ? $r : $p;
}

sub claim_for {
	my ($wt, $common) = @_;
	$common = "$repo/.git" unless defined $common && length $common;
	for my $cf (sort glob("$common/agent-claims/*.json")) {
		my $raw = read_file($cf);
		my $c = eval { decode_json($raw) };
		next unless ref $c eq 'HASH';
		return $c if norm_wt($c->{'worktree'}) eq norm_wt($wt);
	}
	return undef;
}

my $opt2 = { privacy_scope => 'codingguard02' };

# 1. write and patch are refused before a slice is claimed.
my $out = act({ action => 'write', path => 'lib/Thing.pm',
	content => "package Thing;\nour \$v = 2;\n1;\n" });
like($out, qr/^refused: claim guard: no active claim/, 'write without a claim is refused');
like($out, qr/perl scripts\/agent_claim\.pl claim --goal/, 'refusal says how to claim a slice');
is(read_file("$repo/lib/Thing.pm"), "package Thing;\nour \$v = 1;\n1;\n", 'refused write changed nothing');

$out = act({ action => 'patch', path => 'lib/Thing.pm',
	old => 'our $v = 1;', new => 'our $v = 3;' });
like($out, qr/^refused: claim guard: no active claim/, 'patch without a claim is refused');
is(read_file("$repo/lib/Thing.pm"), "package Thing;\nour \$v = 1;\n1;\n", 'refused patch changed nothing');

# 2. the Coding run verb can claim a slice (agent_claim auto-creates it).
my $run = act({ action => 'run',
	command => 'perl scripts/agent_claim.pl claim --goal coding_write_guard --paths lib/Thing.pm' });
like($run, qr/claimed \d+/, 'the Coding run verb claims a slice');
like($run, qr/slice: \d+/, 'the claim links or creates a slice job');

$out = act({ action => 'write', path => 'lib/Thing.pm',
	content => "package Thing;\nour \$v = 2;\n1;\n" });
like($out, qr/^wrote /, 'write succeeds after claiming a slice');
like(read_file("$repo/lib/Thing.pm"), qr/our \$v = 2;/, 'the write landed');

$out = act({ action => 'patch', path => 'lib/Thing.pm',
	old => 'our $v = 2;', new => 'our $v = 3;' });
like($out, qr/^patched /, 'patch succeeds after claiming a slice');
like(read_file("$repo/lib/Thing.pm"), qr/our \$v = 3;/, 'the patch landed');

# 3. once the linked slice is done the guard refuses again.
$out = act({ action => 'job', do => 'complete', id => '1' });
my $done = eval { decode_json($out) };
is(ref $done eq 'HASH' ? $done->{job}{status} : '', 'done', 'the linked slice completes');
$out = act({ action => 'write', path => 'lib/Thing.pm',
	content => "package Thing;\nour \$v = 4;\n1;\n" });
like($out, qr/^refused: claim guard: .*already done/, 'write after the slice is done is refused');
is(read_file("$repo/lib/Thing.pm"), "package Thing;\nour \$v = 3;\n1;\n", 'the done-slice refusal changed nothing');

# 4. job verb take creates/refreshes the worktree's claim with the job linked.
$active_repo = $wt2;
my $post = act({ action => 'job', do => 'post', title => 'job take slice',
	paths => ['lib/Two.pm'], task => 'jobtake' });
my $job = eval { decode_json($post) };
ok(ref $job eq 'HASH' && ref $job->{job} eq 'HASH', 'job post returns JSON') or diag($post);
my $jid = $job->{job}{id} // '';
$out = act({ action => 'job', do => 'take', id => $jid });
my $taken = eval { decode_json($out) };
is(ref $taken eq 'HASH' ? $taken->{job}{status} : '', 'claimed', 'the Coding job verb takes the slice');
my $c2 = claim_for($wt2);
ok($c2, 'job take creates a claim for its worktree');
is($c2->{'job_id'} // '', $jid, 'the claim links the taken job');
is_deeply($c2->{'paths'} // [], ['lib/Two.pm'], 'the claim carries the job paths');

# 4b. a job already being worked on is refused before any claim or take.
$active_repo = $wt3;
$out = act({ action => 'job', do => 'take', id => $jid }, $opt2);
like($out, qr/^refused: job take could not claim slice/, 'taking another agent active job is refused');
like($out, qr/slice \Q$jid\E is already claimed by/, 'the refusal names the active holder');
ok(!claim_for($wt3), 'a refused job take creates no claim');
$out = act({ action => 'write', path => 'lib/Three.pm',
	content => "package Three;\nour \$v = 2;\n1;\n" }, $opt2);
like($out, qr/^refused: claim guard: no active claim/, 'write after a refused take is refused');
is(read_file("$wt3/lib/Three.pm"), "package Three;\nour \$v = 1;\n1;\n", 'the refused write changed nothing');

# 4c. a claim without a job is stopped and told to create a job and claim it.
my $run3 = act({ action => 'run',
	command => 'perl scripts/agent_claim.pl claim --goal no_job_work --paths lib/Three.pm --no-job' }, $opt2);
like($run3, qr/claimed \d+/, 'a --no-job claim can still be created for legacy callers');
$out = act({ action => 'write', path => 'lib/Three.pm',
	content => "package Three;\nour \$v = 2;\n1;\n" }, $opt2);
like($out, qr/^refused: claim guard: claim \d+ has no linked slice/, 'write with a claim but no job is refused');
like($out, qr/create a job and claim it/, 'the refusal tells the agent to create a job and claim it');
is(read_file("$wt3/lib/Three.pm"), "package Three;\nour \$v = 1;\n1;\n", 'the no-job refusal changed nothing');

# 4d. the Coding claim verb claims the paths and links or creates a slice.
my $wt4 = "$repo/.worktrees/four";
($rc) = git_in($repo, 'worktree', 'add', '-q', $wt4, '-b', 'agent/four');
is($rc, 0, 'fourth worktree');
write_file("$wt4/lib/Four.pm", "package Four;\nour \$v = 1;\n1;\n");
$active_repo = $wt4;
$out = act({ action => 'claim', do => 'claim', goal => 'coding claim verb work',
	paths => ['lib/Four.pm'] }, $opt2);
my $cv = eval { decode_json($out) };
ok(ref $cv eq 'HASH' && $cv->{ok}, 'the claim verb claims the paths') or diag($out);
like($out, qr/"job_id"/, 'and links or creates a slice job');
$out = act({ action => 'write', path => 'lib/Four.pm',
	content => "package Four;\nour \$v = 2;\n1;\n" }, $opt2);
like($out, qr/^wrote /, 'write succeeds after the claim verb created the claim') or diag($out);
$out = act({ action => 'claim', do => 'release' }, $opt2);
like($out, qr/"released"/, 'the claim verb releases the worktree claim') or diag($out);

# 4e. a job linked to this coding thread is the thread own job.
$active_repo = $wt4;
$out = act({ action => 'job', do => 'post', title => 'prompt planned slice',
	paths => ['lib/Prompt4.pm'], task => 'prompt-planned' }, $opt2);
my $pjob = eval { decode_json($out) };
my $pjid = ref $pjob eq 'HASH' && ref $pjob->{job} eq 'HASH' ? ($pjob->{job}{id} // '') : '';
ok(length $pjid, 'the prompt planned slice posts');
($rc, my $jout) = sh($wt4, $^X, "$repo/scripts/agent_jobs.pl", 'link', '--id', $pjid,
	'--thread', 'ide_agent_prompt4', '--host', 'local', '--json');
is($rc, 0, 'the slice links to its coding thread');
($rc, $jout) = sh($wt4, $^X, "$repo/scripts/agent_jobs.pl", 'status', '--id', $pjid,
	'--status', 'planning', '--agent', 'prompt-to-agent', '--json');
is($rc, 0, 'the slice is planning under prompt-to-agent');
$out = act({ action => 'job', do => 'take', id => $pjid },
	{ privacy_scope => 'codingguard04', conversation => 'ide_agent_prompt4' });
my $ptake = eval { decode_json($out) };
is(ref $ptake eq 'HASH' ? $ptake->{job}{status} : '', 'claimed', 'the coding thread takes its linked slice');
my $pc = claim_for($wt4);
is(ref $pc eq 'HASH' ? ($pc->{'job_id'} // '') : 'missing', $pjid, 'the claim links the thread slice');

$active_repo = $wt2;
$out = act({ action => 'write', path => 'lib/Two.pm',
	content => "package Two;\nour \$v = 2;\n1;\n" });
like($out, qr/^wrote /, 'write succeeds after job take created the claim') or diag($out);
like(read_file("$wt2/lib/Two.pm"), qr/our \$v = 2;/, 'the worktree write landed');

$out = act({ action => 'patch', path => 'lib/Two.pm',
	old => 'our $v = 2;', new => 'our $v = 3;' });
like($out, qr/^patched /, 'patch succeeds after the job verb take');

# 5. exemptions: .shots and gitignored paths need no slice.
$out = act({ action => 'write', path => '.shots/AGENT-CHECKPOINT.md', content => "# checkpoint\n" });
like($out, qr/^wrote /, '.shots write is exempt from the claim guard');
$out = act({ action => 'write', path => 'ignored.txt', content => "scratch\n" });
like($out, qr/^wrote /, 'gitignored write is exempt from the claim guard');

# 6. once the taken slice completes, the claim no longer lets the worktree write.
$out = act({ action => 'job', do => 'complete', id => $jid });
$done = eval { decode_json($out) };
is(ref $done eq 'HASH' ? $done->{job}{status} : '', 'done', 'the taken slice completes');
$out = act({ action => 'write', path => 'lib/Two.pm',
	content => "package Two;\nour \$v = 9;\n1;\n" });
like($out, qr/^refused: claim guard:.*already done/, 'write after the taken slice completes is refused');
is(read_file("$wt2/lib/Two.pm"), "package Two;\nour \$v = 3;\n1;\n", 'the refusal changed nothing');

# 6b. taking a completed job is refused before any claim or take.
$active_repo = $wt3;
$out = act({ action => 'job', do => 'take', id => $jid }, $opt2);
like($out, qr/^refused: job take could not claim slice/, 'taking a completed job is refused');
like($out, qr/already done/, 'the refusal names the completed slice');
my $c3 = claim_for($wt3);
is(ref $c3 eq 'HASH' ? ($c3->{'job_id'} // '') : 'missing', '', 'the completed job was not linked to the worktree claim');

# 8. a sibling checkout (jawnos-app) is reachable: its crafted worktree takes a
# claim and a write, its primary checkout stays read-only, and the house
# claim script links the slice for a checkout with no scripts/ of its own.
{
	my $home = "$tmp/sibhome";
	my $app = "$home/jawnos-app/termux-app";
	make_path($app, "$home/jawnos-app/worktrees", "$home/jawnos-website");
	write_file("$app/.gitignore", "ignored.txt\n");
	write_file("$app/app.txt", "one\n");
	($rc) = git_in($app, 'init', '-q', '-b', 'jawnos');
	git_in($app, 'config', 'user.email', 'sibling@test');
	git_in($app, 'config', 'user.name', 'sibling test');
	git_in($app, 'add', '.');
	git_in($app, 'commit', '-q', '-m', 'seed');
	my $swt = "$home/jawnos-app/worktrees/t1";
	($rc) = git_in($app, 'worktree', 'add', '-q', $swt, '-b', 'agent/t1');
	is($rc, 0, 'sibling worktree created');
	local *subs::home = sub {
		my ($p) = @_;
		$p = '' unless defined $p;
		$p =~ s{^~}{$home};
		return $p;
	};
	$active_repo = $repo;
	my $out = act({ action => 'write', path => "$app/app.txt",
		content => "two\n" });
	like($out, qr/^refused: .*app\.txt is in the primary checkout/s,
		'the sibling primary checkout is read-only');
	is(read_file("$app/app.txt"), "one\n", 'the sibling primary stayed unchanged');
	$out = act({ action => 'write', path => "$swt/app.txt",
		content => "two\n" });
	like($out, qr/^refused: claim guard: no active claim/, 'a sibling worktree write needs a claim');
	my ($crc) = sh($swt, $^X, "$repo/scripts/agent_claim.pl", 'claim',
		'--goal', 'sibling work', '--paths', 'app.txt', '--agent', 'codingguard05');
	is($crc, 0, 'claim in a sibling worktree links a slice through the house job board');
	my $sc = claim_for($swt, "$app/.git");
	ok(ref $sc eq 'HASH' && length($sc->{'job_id'} // ''), 'the sibling claim carries a job_id');
	$out = act({ action => 'write', path => "$swt/app.txt",
		content => "two\n" });
	like($out, qr/^wrote /, 'a sibling worktree write succeeds after the claim') or diag($out);
	is(read_file("$swt/app.txt"), "two\n", 'the sibling worktree file changed');
	$out = act({ action => 'patch', path => "$swt/app.txt",
		old => 'two', new => 'three' });
	like($out, qr/^patched /, 'and a patch in the sibling worktree succeeds') or diag($out);
}

# 7. a completed job alone no longer allows a write in its old worktree.
$active_repo = $wt2;
$out = act({ action => 'write', path => 'lib/Two.pm',
	content => "package Two;\nour \$v = 7;\n1;\n" });
like($out, qr/^refused: claim guard:/, 'a done job does not satisfy the write guard');

done_testing;
