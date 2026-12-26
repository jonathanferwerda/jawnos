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

# 4. a slice taken through the Coding job verb counts in its worktree.
$active_repo = $wt2;
my $post = act({ action => 'job', do => 'post', title => 'job take slice',
	paths => ['lib/Two.pm'], task => 'jobtake' });
my $job = eval { decode_json($post) };
ok(ref $job eq 'HASH' && ref $job->{job} eq 'HASH', 'job post returns JSON') or diag($post);
my $jid = $job->{job}{id} // '';
$out = act({ action => 'job', do => 'take', id => $jid });
my $taken = eval { decode_json($out) };
is(ref $taken eq 'HASH' ? $taken->{job}{status} : '', 'claimed', 'the Coding job verb takes the slice');
$out = act({ action => 'write', path => 'lib/Two.pm',
	content => "package Two;\nour \$v = 2;\n1;\n" });
like($out, qr/^wrote /, 'write succeeds with a slice taken by the job verb') or diag($out);
like(read_file("$wt2/lib/Two.pm"), qr/our \$v = 2;/, 'the worktree write landed');

$out = act({ action => 'patch', path => 'lib/Two.pm',
	old => 'our $v = 2;', new => 'our $v = 3;' });
like($out, qr/^patched /, 'patch succeeds after the job verb take');

# 5. exemptions: .shots and gitignored paths need no slice.
$out = act({ action => 'write', path => '.shots/AGENT-CHECKPOINT.md', content => "# checkpoint\n" });
like($out, qr/^wrote /, '.shots write is exempt from the claim guard');
$out = act({ action => 'write', path => 'ignored.txt', content => "scratch\n" });
like($out, qr/^wrote /, 'gitignored write is exempt from the claim guard');

# 6. a done job no longer counts through the job fallback.
$out = act({ action => 'job', do => 'complete', id => $jid });
$done = eval { decode_json($out) };
is(ref $done eq 'HASH' ? $done->{job}{status} : '', 'done', 'the taken slice completes');
$out = act({ action => 'write', path => 'lib/Two.pm',
	content => "package Two;\nour \$v = 9;\n1;\n" });
like($out, qr/^refused: claim guard:/, 'write after the taken slice completes is refused');
is(read_file("$wt2/lib/Two.pm"), "package Two;\nour \$v = 3;\n1;\n", 'the refusal changed nothing');

done_testing;
