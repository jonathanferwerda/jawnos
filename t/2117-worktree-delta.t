#!/usr/bin/perl
# tests-for: scripts/worktree_delta.pl scripts/agent_write.pl scripts/agent_write_mcp.pl scripts/agent_claim.pl docs/agent-write-mcp.md docs/AGENTS-concurrency.md .agents/skills/agent-write/SKILL.md
# covers:    scripts/worktree_delta.pl reports the trunk delta and landed state
#            for a worktree/file without editing, and --no-warn / no_warn skips
#            the claim-board and trunk-delta warnings on agent_write and MCP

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

my $git = '';
for my $dir (split /:/, ($ENV{'PATH'} // '')) {
	next unless length $dir;
	if (-x "$dir/git") { $git = "$dir/git"; last; }
}
plan skip_all => 'git is required' unless length $git;

my $tmp = tempdir(CLEANUP => 1);
my $repo = "$tmp/jawnos";
my $task = "$repo/.worktrees/task";
my $other = "$repo/.worktrees/other";
my $ship = "$repo/.worktrees/ship";
make_path("$repo/scripts", "$repo/lib", "$repo/lib/JawnOS/Domain", "$repo/t");

sub put_file {
	my ($path, $content) = @_;
	open(my $fh, '>:raw', $path) or die "open $path: $!";
	print $fh $content;
	close $fh;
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

sub git_ok {
	my ($dir, @args) = @_;
	my ($code) = git_in($dir, @args);
	return $code == 0 ? 1 : 0;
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

sub run_delta {
	my ($cwd, @args) = @_;
	clean_env();
	my ($code, $out, $err) = sh($cwd, $^X, "$repo/scripts/worktree_delta.pl", @args);
	return ($code, $out, $err);
}

sub run_mcp_call {
	my ($cwd, $id, $name, $arguments) = @_;
	clean_env();
	my $old = getcwd();
	chdir($cwd) or die "chdir $cwd: $!";
	my $req = JSON::PP->new->utf8->encode({
		jsonrpc => '2.0', id => $id, method => 'tools/call',
		params => { name => $name, arguments => $arguments },
	}) . "\n";
	my $in;
	my $out = gensym();
	my $err = gensym();
	my $pid = open3($in, $out, $err, $^X, "$repo/scripts/agent_write_mcp.pl");
	chdir($old);
	binmode($in, ':raw');
	binmode($out, ':raw');
	binmode($err, ':raw');
	syswrite($in, $req);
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
	my $msg = eval { JSON::PP->new->utf8->decode($so) };
	return ($? >> 8, $msg, $se);
}

sub run_mcp_list {
	my ($cwd) = @_;
	clean_env();
	my $old = getcwd();
	chdir($cwd) or die "chdir $cwd: $!";
	my $req = JSON::PP->new->utf8->encode({ jsonrpc => '2.0', id => 99, method => 'tools/list' }) . "\n";
	my $in;
	my $out = gensym();
	my $err = gensym();
	my $pid = open3($in, $out, $err, $^X, "$repo/scripts/agent_write_mcp.pl");
	chdir($old);
	binmode($in, ':raw');
	binmode($out, ':raw');
	syswrite($in, $req);
	close $in;
	local $/;
	my $so = <$out> // '';
	waitpid($pid, 0);
	return eval { JSON::PP->new->utf8->decode($so) };
}

put_file("$repo/.gitignore", "/.worktrees/\n.shots/\n");
put_file("$repo/lib/Shared.pm", "package Shared;\nsub value { return 1; }\n1;\n");
put_file("$repo/lib/Feature.pm", "package Feature;\nsub one { return 1; }\n1;\n");
put_file("$repo/lib/Own.pm", "package Own;\n1;\n");
for my $name (qw(agent_write.pl agent_write_mcp.pl agent_claim.pl agent_jobs.pl worktree_delta.pl)) {
	copy("$root/scripts/$name", "$repo/scripts/$name") or die "copy $name: $!";
	chmod(0755, "$repo/scripts/$name");
}
copy("$root/lib/JawnOS/Domain/PrivacyFilter.pm", "$repo/lib/JawnOS/Domain/PrivacyFilter.pm")
	or die "copy PrivacyFilter.pm: $!";

is(git_ok($repo, 'init', '-q'), 1, 'temp repo initialised');
git_in($repo, 'config', 'user.email', 'testing@jawnos.invalid');
git_in($repo, 'config', 'user.name', 'delta test');
git_in($repo, 'checkout', '-q', '-b', 'working');
git_in($repo, 'add', '.');
is(git_ok($repo, 'commit', '-q', '-m', 'seed'), 1, 'seed commit');
my ($seed) = (git_in($repo, 'rev-parse', 'working'))[1];
is(git_ok($repo, 'update-ref', 'refs/remotes/origin/working', $seed), 1, 'origin/working set');
is(git_ok($repo, 'worktree', 'add', '-q', $task, '-b', 'agent/task', 'origin/working'), 1, 'task worktree');
is(git_ok($repo, 'worktree', 'add', '-q', $other, '-b', 'agent/other', 'origin/working'), 1, 'other worktree');
is(git_ok($repo, 'worktree', 'add', '-q', $ship, '-b', 'agent/ship', 'origin/working'), 1, 'ship worktree');

# Another worktree claims lib/Shared.pm; ship commits an unlanded feature.
my ($rc, $out, $err) = sh($other, $^X, "$repo/scripts/agent_claim.pl", 'claim',
	'--goal', 'camera shutter', '--paths', 'lib/Shared.pm', '--agent', 'agent-b');
is($rc, 0, 'other worktree claims lib/Shared.pm') or diag("$out$err");
($rc, $out, $err) = sh($task, $^X, "$repo/scripts/agent_claim.pl", 'claim',
	'--goal', 'task write guard', '--agent', 'agent-a');
is($rc, 0, 'task worktree claims its slice') or diag("$out$err");
($rc, $out, $err) = sh($ship, $^X, "$repo/scripts/agent_claim.pl", 'claim',
	'--goal', 'ship write guard', '--agent', 'agent-a');
is($rc, 0, 'ship worktree claims its slice') or diag("$out$err");
put_file("$ship/lib/Feature.pm", "package Feature;\nsub one { return 2; }\n1;\n");
is(git_ok($ship, 'commit', '-q', '-am', 'add feature thing'), 1, 'ship commit');

# The trunk moves on, changing lib/Shared.pm and landing the ship subject.
put_file("$repo/lib/Shared.pm", "package Shared;\nsub value { return 8; }\n1;\n");
is(git_ok($repo, 'commit', '-q', '-am', 'touch shared from trunk'), 1, 'trunk commit on Shared');
put_file("$repo/lib/Feature.pm", "package Feature;\nsub one { return 2; }\n1;\n");
is(git_ok($repo, 'commit', '-q', '-am', 'v0.1.2 - add feature thing'), 1, 'landed trunk commit');
my ($trunk_sha) = (git_in($repo, 'rev-parse', 'working'))[1];
git_in($repo, 'update-ref', 'refs/remotes/origin/working', $trunk_sha);

# worktree_delta reports the file delta and landed state for the task worktree.
($rc, $out, $err) = run_delta($task, 'lib/Shared.pm', '--json');
is($rc, 0, 'worktree_delta --json exits 0') or diag("stderr: $err");
my $dj = eval { JSON::PP->new->utf8->decode($out) };
ok($dj && $dj->{ok}, 'worktree_delta returns ok JSON');
is($dj->{worktree}, $task, 'names the worktree');
is($dj->{trunk}, 'origin/working', 'resolves origin/working as trunk');
is($dj->{landed}, JSON::PP::false, 'task worktree is not landed');
is($dj->{files}[0]{path}, 'lib/Shared.pm', 'names the file');
is($dj->{files}[0]{changed}, JSON::PP::true, 'reports the file changed');
is($dj->{files}[0]{commits}[0]{subject}, 'touch shared from trunk', 'lists the landed commit subject');
like(join("\n", @{ $dj->{warnings} // [] }), qr/lib\/Shared\.pm changed on origin\/working in 1 commit/,
	'JSON warnings carry the delta warning');

# Human output and --diff.
($rc, $out, $err) = run_delta($task, '--diff', 'lib/Shared.pm');
is($rc, 0, 'worktree_delta --diff exits 0') or diag("stderr: $err");
like($out, qr/lib\/Shared\.pm: 1 commit on origin\/working/, 'human output names the file commit count');
like($out, qr/touch shared from trunk/, 'human output lists the commit');
like($out, qr/^\+sub value \{ return 8; \}$/m, '--diff prints the trunk change');

# No path lists every changed file and trunk commit.
($rc, $out, $err) = run_delta($task, '--json');
$dj = eval { JSON::PP->new->utf8->decode($out) };
ok(scalar(grep { $_ eq 'lib/Shared.pm' } @{ $dj->{changed_files} // [] }), 'no path lists lib/Shared.pm');
ok(scalar(grep { $_->{subject} eq 'touch shared from trunk' } @{ $dj->{commits} // [] }), 'no path lists trunk commits');

# A landed worktree is reported landed, and --worktree resolves from the primary checkout.
($rc, $out, $err) = run_delta($repo, '--worktree', '.worktrees/ship', '--file', 'lib/Feature.pm', '--json');
is($rc, 0, 'worktree_delta from the primary with --worktree exits 0') or diag("stderr: $err");
$dj = eval { JSON::PP->new->utf8->decode($out) };
is($dj->{worktree}, $ship, '--worktree resolves .worktrees/ship');
is($dj->{landed}, JSON::PP::true, 'landed worktree is reported landed');
like(join("\n", @{ $dj->{warnings} // [] }), qr/worktree \[agent\/ship\] is already landed on origin\/working/,
	'landed warning names the branch');

# --no-warn skips both the claim warning and the trunk-delta warning on the CLI.
($rc, $out, $err) = run_aw($task, '[{"old":"return 1","new":"return 2"}]', '--patch', '--json', '--no-warn', 'lib/Shared.pm');
is($rc, 0, 'agent_write --no-warn --json exits 0') or diag("stderr: $err");
my $pjson = eval { JSON::PP->new->utf8->decode($out) };
ok($pjson && $pjson->{ok}, 'agent_write --no-warn returns ok JSON');
is(scalar(@{ $pjson->{warnings} // [] }), 0, '--no-warn produces no warnings in JSON');
($rc, $out, $err) = run_aw($task, '[{"old":"return 2","new":"return 3"}]', '--patch', 'lib/Shared.pm');
is($rc, 0, 'agent_write without --no-warn exits 0') or diag("stderr: $err");
like($out, qr/^warning: claim board: lib\/Shared\.pm.*00000001/m, 'without --no-warn the claim warning appears');
like($out, qr/^warning: lib\/Shared\.pm changed on origin\/working/m, 'without --no-warn the delta warning appears');

# MCP jawnos_write/jawnos_patch accept no_warn, and the schema advertises it.
my $tools = run_mcp_list($repo);
my %by_name = map { $_->{name} => $_ } @{ $tools->{result}{tools} // [] };
ok($by_name{jawnos_write}{inputSchema}{properties}{no_warn}, 'jawnos_write schema has no_warn');
ok($by_name{jawnos_patch}{inputSchema}{properties}{no_warn}, 'jawnos_patch schema has no_warn');

my ($mrc, $msg, $merr) = run_mcp_call($repo, 1, 'jawnos_write', {
	path => 'jawnos/.worktrees/task/lib/Shared.pm',
	content => "package Shared;\nsub value { return 11; }\n1;\n",
	no_warn => JSON::PP::true,
});
is($mrc, 0, 'MCP jawnos_write no_warn exits 0') or diag("stderr: $merr");
my $mw = eval { JSON::PP->new->utf8->decode($msg->{result}{content}[0]{text} // '') };
ok($mw && $mw->{ok}, 'MCP jawnos_write no_warn returns ok JSON');
is(scalar(@{ $mw->{warnings} // [] }), 0, 'MCP jawnos_write no_warn returns no warnings');

($mrc, $msg, $merr) = run_mcp_call($repo, 2, 'jawnos_patch', {
	path => 'jawnos/.worktrees/task/lib/Shared.pm',
	edits => [{ old => 'return 11', new => 'return 12' }],
	no_warn => JSON::PP::true,
});
is($mrc, 0, 'MCP jawnos_patch no_warn exits 0') or diag("stderr: $merr");
my $mp = eval { JSON::PP->new->utf8->decode($msg->{result}{content}[0]{text} // '') };
ok($mp && $mp->{ok}, 'MCP jawnos_patch no_warn returns ok JSON');
is(scalar(@{ $mp->{warnings} // [] }), 0, 'MCP jawnos_patch no_warn returns no warnings');

($mrc, $msg, $merr) = run_mcp_call($repo, 3, 'jawnos_patch', {
	path => 'jawnos/.worktrees/task/lib/Shared.pm',
	edits => [{ old => 'return 12', new => 'return 13' }],
});
is($mrc, 0, 'MCP jawnos_patch without no_warn exits 0') or diag("stderr: $merr");
$mp = eval { JSON::PP->new->utf8->decode($msg->{result}{content}[0]{text} // '') };
like(join("\n", @{ $mp->{warnings} // [] }), qr/claim board: lib\/Shared\.pm.*00000001/,
	'MCP jawnos_patch without no_warn still warns');

($mrc, $msg, $merr) = run_mcp_call($repo, 4, 'jawnos_write', {
	path => 'jawnos/.worktrees/task/lib/Own.pm',
	content => "package Own;\n1;\n",
	no_warn => 'yes',
});
ok($msg->{error} && ($msg->{error}{code} // 0) == -32602, 'no_warn must be a boolean');

done_testing;
