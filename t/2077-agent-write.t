#!/usr/bin/perl
# tests-for: scripts/agent_write.pl .agents/skills/agent-write/SKILL.md AGENTS.md
# covers:    scripts/agent_write.pl writes and patches inside a worktree from the
#           path shape agents use (jawnos/.worktrees/<task>/...), refuses a
#           primary-checkout source write, rolls a broken syntax write back, and
#           prints the tests/help/follow-up hints; the agent-write skill exists.

use strict;
use warnings;
use utf8;

use Cwd qw(abs_path getcwd);
use File::Basename qw(dirname);
use File::Copy qw(copy);
use File::Path qw(make_path);
use File::Temp qw(tempdir);
use FindBin;
use IO::Select;
use IPC::Open3 qw(open3);
use Symbol qw(gensym);
use Test::More;

my $root = abs_path("$FindBin::Bin/..");

my $skill = "$root/.agents/skills/agent-write/SKILL.md";
ok(-f $skill, 'the agent-write skill exists');
open(my $sfh, '<:raw', $skill) or die "open $skill: $!";
my $skill_text = do { local $/; <$sfh> };
close $sfh;
like($skill_text, qr/^---\nname: agent-write\n/s, 'skill frontmatter names agent-write');
like($skill_text, qr{scripts/agent_write\.pl}, 'skill names the write tool');

my $git = '';
for my $dir (split /:/, ($ENV{'PATH'} // '')) {
	next unless length $dir;
	if (-x "$dir/git") { $git = "$dir/git"; last; }
}
plan skip_all => 'git is required' unless length $git;

my $tmp = tempdir(CLEANUP => 1);
my $repo = "$tmp/jawnos";
my $wt = "$repo/.worktrees/task";
make_path("$repo/scripts", "$repo/lib", "$repo/t");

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

sub git_in {
	my ($dir, @args) = @_;
	my $old = getcwd();
	chdir($dir) or die "chdir $dir: $!";
	my $rc = system({ $git } $git, @args);
	chdir($old);
	return $rc >> 8;
}

put_file("$repo/.gitignore", "/.worktrees/\n.shots/\n");
put_file("$repo/lib/Thing.pm", "package Thing;\nsub thing {\n\treturn 'thing';\n}\n1;\n");
put_file("$repo/lib/Other.pm", "package Other;\n1;\n");
copy("$root/scripts/agent_write.pl", "$repo/scripts/agent_write.pl")
	or die "copy agent_write.pl: $!";
chmod(0755, "$repo/scripts/agent_write.pl");
put_file("$repo/scripts/tests_for.pl", "#!/usr/bin/perl\nprint \"t/fake-things.t tests for \$ARGV[-1]\\n\";\n");
chmod(0755, "$repo/scripts/tests_for.pl");
put_file("$repo/scripts/where.pl", "#!/usr/bin/perl\nprint \"named by help::things perl/help/topics_things.pl:12\\n\";\n");
chmod(0755, "$repo/scripts/where.pl");

is(git_in($repo, 'init', '-q'), 0, 'temp repo initialised');
git_in($repo, 'config', 'user.email', 'test@example.com');
git_in($repo, 'config', 'user.name', 'Test');
git_in($repo, 'checkout', '-q', '-b', 'working');
git_in($repo, 'add', '.');
is(git_in($repo, 'commit', '-q', '-m', 'seed'), 0, 'seed commit');
is(git_in($repo, 'worktree', 'add', '.worktrees/task', '-b', 'agent/task'), 0, 'task worktree created');

sub run_aw {
	my ($cwd, $stdin, @args) = @_;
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
		for my $fh ($sel->can_read(10)) {
			my $n = sysread($fh, my $chunk, 65536);
			if (!defined $n || $n == 0) { $sel->remove($fh); next; }
			if (fileno($fh) == $out_fd) { $so .= $chunk } else { $se .= $chunk }
		}
	}
	waitpid($pid, 0);
	return ($? >> 8, $so, $se);
}

# --- whole file in a new worktree path, named the way the editor names it ----
my ($code, $out, $err) = run_aw($repo, "package New;\n1;\n", 'jawnos/.worktrees/task/lib/New.pm');
is($code, 0, 'new file in a worktree writes from the primary cwd')
	or diag("stderr: $err");
like($out, qr/wrote \d+ bytes to jawnos\/\.worktrees\/task\/lib\/New\.pm \(new\)/,
	'names the written worktree path');
like($out, qr/tests: t\/fake-things\.t/, 'prints the tests that observe the file');
like($out, qr/help: .*help::things/, 'prints the help topic lead');
like($out, qr/hint: new file: claim it in a test/, 'reminds about the tests-for claim');
ok(-f "$wt/lib/New.pm", 'the file exists in the worktree');
ok(!-e "$repo/lib/New.pm", 'the primary checkout was not touched');

# --- patch from the worktree cwd with a worktree-relative path --------------
put_file("$wt/lib/Patch.pm", "alpha\nbeta\nalpha\n");
($code, $out, $err) = run_aw($wt, '[{"old":"alpha","new":"x"}]', '--patch', 'lib/Patch.pm');
isnt($code, 0, 'an ambiguous hunk is refused');
like($err, qr/matched 2 times/, 'names the ambiguous match count');
is(read_raw("$wt/lib/Patch.pm"), "alpha\nbeta\nalpha\n", 'nothing was written on refusal');
($code, $out, $err) = run_aw($wt, '[{"old":"alpha","new":"x","all":true}]', '--patch', 'lib/Patch.pm');
is($code, 0, 'an all hunk patches every match') or diag("stderr: $err");
is(read_raw("$wt/lib/Patch.pm"), "x\nbeta\nx\n", 'every match was replaced');

# --- a missing old text refuses and leaves the file alone -------------------
my $thing = read_raw("$wt/lib/Thing.pm");
($code, $out, $err) = run_aw($wt, '[{"old":"not in the file","new":"x"}]', '--patch', 'lib/Thing.pm');
isnt($code, 0, 'a missing old text is refused');
like($err, qr/not found/, 'names the missing old text');
is(read_raw("$wt/lib/Thing.pm"), $thing, 'the file is unchanged');

# --- primary checkout source writes are refused; gitignored scratch is fine -
($code, $out, $err) = run_aw($wt, "x\n", 'jawnos/lib/Thing.pm');
isnt($code, 0, 'a primary checkout source write is refused');
like($err, qr/primary checkout.*read-only/s, 'names the primary checkout rule');
is(read_raw("$repo/lib/Thing.pm"), $thing, 'the primary file is unchanged');
($code, $out, $err) = run_aw($repo, "scratch\n", '.shots/scratch.txt');
is($code, 0, 'gitignored scratch in the primary is allowed') or diag("stderr: $err");
is(read_raw("$repo/.shots/scratch.txt"), "scratch\n", 'the scratch file was written');

# --- protected paths are refused --------------------------------------------
for my $bad ('.git/config', '.secrets/x', '.shots/ticket.txt', 'config.json') {
	($code, $out, $err) = run_aw($wt, "x\n", $bad);
	isnt($code, 0, "refuses $bad");
	like($err, qr/not allowed/, "$bad is named as not allowed");
	ok(!-e "$wt/$bad", "$bad was not created");
}

# --- syntax check rolls back a broken write ---------------------------------
($code, $out, $err) = run_aw($wt, "package Broken;\nsub {\n", 'lib/Broken.pm');
isnt($code, 0, 'a broken new Perl file is refused');
like($err, qr/breaks it/, 'say the write breaks the file');
ok(!-e "$wt/lib/Broken.pm", 'the new broken file was removed');
($code, $out, $err) = run_aw($wt, "package Thing;\nsub {\n", 'lib/Thing.pm');
isnt($code, 0, 'a broken update is refused');
like($err, qr/restored to its previous content/, 'say the previous content was restored');
is(read_raw("$wt/lib/Thing.pm"), $thing, 'the previous content is intact');

# --- absolute and .worktrees/ paths resolve to the same worktree ------------
($code, $out, $err) = run_aw($repo, "package Abs;\n1;\n", "$wt/lib/Abs.pm");
is($code, 0, 'an absolute worktree path works') or diag("stderr: $err");
ok(-f "$wt/lib/Abs.pm", 'the absolute path wrote the worktree file');
($code, $out, $err) = run_aw($repo, "package Dot;\n1;\n", '.worktrees/task/lib/Dot.pm');
is($code, 0, 'a .worktrees/ prefix works') or diag("stderr: $err");
ok(-f "$wt/lib/Dot.pm", 'the .worktrees/ path wrote the worktree file');

# --- a new Manager helper gets the name-map reminder ------------------------
($code, $out, $err) = run_aw($repo,
	"package Manager;\nsub new_helper_probe {\n\treturn 1;\n}\n1;\n",
	'jawnos/.worktrees/task/lib/JawnOS/Manager/Part99.pm');
is($code, 0, 'a new Manager part writes') or diag("stderr: $err");
like($out, qr/Index\.pm.*Declarations\.pm/s, 'new Manager helper names the name maps');
like($out, qr/\(t\/54\)/, 'and its pin test');

# --- a symlink destination is refused ---------------------------------------
my $has_symlink = eval { symlink('Thing.pm', "$wt/lib/Link.pm") } ? 1 : 0;
SKIP: {
	skip 'symlink is not available', 2 unless $has_symlink;
	($code, $out, $err) = run_aw($wt, "package Link;\n1;\n", 'lib/Link.pm');
	isnt($code, 0, 'writing through a symlink is refused');
	like($err, qr/symlink/, 'names the symlink rule');
}

# --- file mode is preserved --------------------------------------------------
put_file("$wt/lib/Mode.pl", "1;\n");
chmod(0755, "$wt/lib/Mode.pl");
($code, $out, $err) = run_aw($wt, "1;\n", 'lib/Mode.pl');
is($code, 0, 'an existing script updates') or diag("stderr: $err");
is((stat("$wt/lib/Mode.pl"))[2] & 07777, 0755, 'the executable mode is kept');

done_testing();
