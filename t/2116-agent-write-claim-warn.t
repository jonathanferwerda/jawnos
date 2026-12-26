#!/usr/bin/perl
# tests-for: scripts/agent_write.pl scripts/agent_claim.pl scripts/worktree_delta.pl docs/agent-write-mcp.md docs/AGENTS-concurrency.md .agents/skills/agent-write/SKILL.md
# covers:    jawnos_write/jawnos_patch and agent_write.pl warn with the claim
#            board id when another worktree holds the file, ignore the writing
#            worktree's own claim, and warn when the worktree is already landed
#            or the file changed on the trunk since the worktree base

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

sub run_mcp_call {
	my ($cwd, $name, $arguments) = @_;
	clean_env();
	my $old = getcwd();
	chdir($cwd) or die "chdir $cwd: $!";
	my $req = JSON::PP->new->utf8->encode({
		jsonrpc => '2.0', id => 1, method => 'tools/call',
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
git_in($repo, 'config', 'user.name', 'claim warn test');
git_in($repo, 'checkout', '-q', '-b', 'working');
git_in($repo, 'add', '.');
is(git_ok($repo, 'commit', '-q', '-m', 'seed'), 1, 'seed commit');
my ($seed) = (git_in($repo, 'rev-parse', 'working'))[1];
is(git_ok($repo, 'update-ref', 'refs/remotes/origin/working', $seed), 1, 'origin/working set');
is(git_ok($repo, 'worktree', 'add', '-q', $task, '-b', 'agent/task', 'origin/working'), 1, 'task worktree');
is(git_ok($repo, 'worktree', 'add', '-q', $other, '-b', 'agent/other', 'origin/working'), 1, 'other worktree');
is(git_ok($repo, 'worktree', 'add', '-q', $ship, '-b', 'agent/ship', 'origin/working'), 1, 'ship worktree');

# Another worktree claims lib/Shared.pm.
my ($rc, $out, $err) = sh($other, $^X, "$repo/scripts/agent_claim.pl", 'claim',
	'--goal', 'camera shutter', '--paths', 'lib/Shared.pm', '--agent', 'agent-b');
is($rc, 0, 'other worktree claims lib/Shared.pm') or diag("$out$err");
like($out, qr/claimed 00000001/, 'claim id 00000001');

# The board's warn command reports the holder and skips the writing worktree's own claim.
($rc, $out, $err) = sh($task, $^X, "$repo/scripts/agent_claim.pl", 'warn', '--paths', 'lib/Shared.pm', '--json');
is($rc, 0, 'warn exits 0');
my $wj = eval { JSON::PP->new->utf8->decode($out) };
is(scalar(@{ $wj->{warnings} // [] }), 1, 'warn lists one claim');
is($wj->{warnings}[0]{id}, '00000001', 'warn names the claim id');
is($wj->{warnings}[0]{agent}, 'agent-b', 'warn names the holder');
($rc, $out, $err) = sh($other, $^X, "$repo/scripts/agent_claim.pl", 'warn', '--paths', 'lib/Shared.pm', '--json');
$wj = eval { JSON::PP->new->utf8->decode($out) };
is(scalar(@{ $wj->{warnings} // [] }), 0, 'warn ignores the writing worktree own claim');
($rc, $out, $err) = sh($other, $^X, "$repo/scripts/agent_claim.pl", 'warn', '--paths', 'lib/NoOne.pm');
like($out, qr/^clear: no other active claim/m, 'warn says clear when no one else holds the path');

# The writing worktree claims its slice so the write guard allows the edit.
($rc, $out, $err) = sh($task, $^X, "$repo/scripts/agent_claim.pl", 'claim',
	'--goal', 'task write guard', '--agent', 'agent-a');
is($rc, 0, 'task worktree claims its slice') or diag("$out$err");
like($out, qr/claimed 00000002/, 'task claim id 00000002');
like($out, qr/slice: 0000000\d/, 'claim links a slice job');
($rc, $out, $err) = sh($ship, $^X, "$repo/scripts/agent_claim.pl", 'claim',
	'--goal', 'ship write guard', '--agent', 'agent-a');
is($rc, 0, 'ship worktree claims its slice') or diag("$out$err");
like($out, qr/claimed 00000003/, 'ship claim id 00000003');

# A CLI write in the task worktree warns with the claim board id.
($rc, $out, $err) = run_aw($task, "package Shared;\nsub value { return 2; }\n1;\n", 'lib/Shared.pm');
is($rc, 0, 'write succeeds despite the other claim') or diag("stderr: $err");
like($out, qr/^warning: claim board: lib\/Shared\.pm is being worked on by agent-b in claim 00000001/m,
	'write prints a claim-board warning with the holder id');
like($out, qr/jawnos_claim message --to 00000001/, 'warning says how to message the holder');
is(read_raw("$task/lib/Shared.pm"), "package Shared;\nsub value { return 2; }\n1;\n",
	'the write still completed');

# A patch in the task worktree carries the same warning.
($rc, $out, $err) = run_aw($task, '[{"old":"return 2","new":"return 3"}]', '--patch', 'lib/Shared.pm');
is($rc, 0, 'patch succeeds') or diag("stderr: $err");
like($out, qr/^warning: claim board: lib\/Shared\.pm is being worked on by agent-b in claim 00000001/m,
	'patch prints the claim-board warning');

# The writing worktree's own claim is not warned about.
($rc, $out, $err) = sh($task, $^X, "$repo/scripts/agent_claim.pl", 'claim',
	'--goal', 'own work', '--paths', 'lib/Own.pm', '--agent', 'agent-a');
is($rc, 0, 'task worktree claims lib/Own.pm') or diag("$out$err");
($rc, $out, $err) = run_aw($task, "package Own;\nsub x { return 1; }\n1;\n", 'lib/Own.pm');
is($rc, 0, 'own file write succeeds') or diag("stderr: $err");
unlike($out, qr/^warning: claim board:/m, 'own claim is not warned about');

# --json carries the warning list.
($rc, $out, $err) = run_aw($task, '[{"old":"return 3","new":"return 4"}]', '--patch', '--json', 'lib/Shared.pm');
is($rc, 0, 'json patch succeeds') or diag("stderr: $err");
my $pj = eval { JSON::PP->new->utf8->decode($out) };
ok($pj && $pj->{ok}, 'json patch returns ok');
is(scalar(grep { /claim board: lib\/Shared\.pm.*00000001/ } @{ $pj->{warnings} // [] }), 1,
	'json warnings include the claim-board warning');

# jawnos_write and jawnos_patch (MCP) surface the same warning from the worktree.
my ($mrc, $msg, $merr) = run_mcp_call($repo, 'jawnos_write', {
	path => 'jawnos/.worktrees/task/lib/Shared.pm',
	content => "package Shared;\nsub value { return 5; }\n1;\n",
});
is($mrc, 0, 'MCP jawnos_write exits 0') or diag("stderr: $merr");
my $wtxt = $msg->{result}{content}[0]{text} // '';
my $mw = eval { JSON::PP->new->utf8->decode($wtxt) };
ok($mw && $mw->{ok}, 'MCP jawnos_write returns ok JSON');
like(join("\n", @{ $mw->{warnings} // [] }), qr/claim board: lib\/Shared\.pm.*claim 00000001/,
	'MCP jawnos_write warns with the claim id');

($mrc, $msg, $merr) = run_mcp_call($repo, 'jawnos_patch', {
	path => 'jawnos/.worktrees/task/lib/Shared.pm',
	edits => [{ old => 'return 5', new => 'return 6' }],
});
is($mrc, 0, 'MCP jawnos_patch exits 0') or diag("stderr: $merr");
my $ptxt = $msg->{result}{content}[0]{text} // '';
my $mp = eval { JSON::PP->new->utf8->decode($ptxt) };
ok($mp && $mp->{ok}, 'MCP jawnos_patch returns ok JSON');
like(join("\n", @{ $mp->{warnings} // [] }), qr/claim board: lib\/Shared\.pm.*claim 00000001/,
	'MCP jawnos_patch warns with the claim id');

# A stale claim does not warn.
{
	my $oc = eval { JSON::PP->new->utf8->decode(read_raw("$repo/.git/agent-claims/00000001.json")) };
	my $old = time - 13 * 3600;
	$oc->{'updated'} = $old;
	$oc->{'pulse'} = $old;
	put_file("$repo/.git/agent-claims/00000001.json", JSON::PP->new->utf8->canonical->pretty->encode($oc));
	($rc, $out, $err) = run_aw($task, '[{"old":"return 6","new":"return 7"}]', '--patch', '--json', 'lib/Shared.pm');
	$pj = eval { JSON::PP->new->utf8->decode($out) };
	ok($pj && $pj->{ok}, 'write with a stale other claim succeeds') or diag("stderr: $err");
	is(scalar(@{ $pj->{warnings} // [] }), 0, 'a claim past its ttl is not warned about');
}

# Trunk moves on and changes lib/Shared.pm: the old worktree is told what landed.
put_file("$repo/lib/Shared.pm", "package Shared;\nsub value { return 8; }\n1;\n");
is(git_ok($repo, 'commit', '-q', '-am', 'touch shared from trunk'), 1, 'trunk commit on Shared');
my ($trunk_sha) = (git_in($repo, 'rev-parse', 'working'))[1];
git_in($repo, 'update-ref', 'refs/remotes/origin/working', $trunk_sha);
($rc, $out, $err) = run_aw($task, '[{"old":"return 7","new":"return 9"}]', '--patch', 'lib/Shared.pm');
is($rc, 0, 'write on the old worktree succeeds') or diag("stderr: $err");
like($out, qr/^warning: lib\/Shared\.pm changed on origin\/working in 1 commit/m,
	'write warns the file changed on the trunk since the worktree base');
like($out, qr/touch shared from trunk/, 'the warning names the landed commit');
like($out, qr/git diff HEAD\.\.origin\/working -- lib\/Shared\.pm/, 'the warning gives the diff command');

# A worktree whose commit already landed (rebase preserves the subject) warns too.
put_file("$ship/lib/Feature.pm", "package Feature;\nsub one { return 2; }\n1;\n");
is(git_ok($ship, 'commit', '-q', '-am', 'add feature thing'), 1, 'ship commit');
put_file("$repo/lib/Feature.pm", "package Feature;\nsub one { return 2; }\n1;\n");
is(git_ok($repo, 'commit', '-q', '-am', 'v0.1.1 - add feature thing'), 1, 'landed trunk commit');
my ($land_sha) = (git_in($repo, 'rev-parse', 'working'))[1];
git_in($repo, 'update-ref', 'refs/remotes/origin/working', $land_sha);
($rc, $out, $err) = run_aw($ship, "package Feature;\nsub one { return 3; }\n1;\n", 'lib/Feature.pm');
is($rc, 0, 'write in the landed worktree succeeds') or diag("stderr: $err");
like($out, qr/^warning: worktree \[agent\/ship\] is already landed on origin\/working/m,
	'landed worktree warning names the branch and trunk');
like($out, qr/^warning: lib\/Feature\.pm changed on origin\/working/m,
	'landed worktree warning names the file delta');

done_testing;
