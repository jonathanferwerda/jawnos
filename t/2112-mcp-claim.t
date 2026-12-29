#!/usr/bin/perl
# tests-for: scripts/agent_write_mcp.pl scripts/agent_claim.pl docs/agent-write-mcp.md
# covers:    jawnos_claim and jawnos_claims - claiming with a worktree or a
#            worktree-prefixed path, the non-hot refusal, the shared board,
#            check, release, prune and argument errors

use strict;
use warnings;
use utf8;

use Cwd qw(abs_path);
use File::Copy qw(copy);
use File::Path qw(make_path);
use File::Temp qw(tempdir);
use FindBin;
use IO::Select;
use JSON::PP ();
use IPC::Open3 qw(open3);
use Symbol qw(gensym);
use Test::More;

my $root = abs_path("$FindBin::Bin/..");
my $git = '';
for my $dir (split /:/, ($ENV{'PATH'} // '')) {
	next unless length $dir;
	if (-x "$dir/git") { $git = "$dir/git"; last; }
}
plan skip_all => 'git is required' unless length $git;

my $tmp = tempdir(CLEANUP => 1);
my $repo = "$tmp/jawnos";
make_path("$repo/scripts", "$repo/lib/JawnOS/Domain");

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
	my $old = Cwd::getcwd();
	chdir($dir) or die "chdir $dir: $!";
	my $rc = system({ $git } $git, @args);
	chdir($old);
	return $rc >> 8;
}

put_file("$repo/.gitignore", "/.worktrees/\n.shots/\n");
put_file("$repo/README", "fixture\n");
copy("$root/scripts/agent_write_mcp.pl", "$repo/scripts/agent_write_mcp.pl")
	or die "copy agent_write_mcp.pl: $!";
chmod(0755, "$repo/scripts/agent_write_mcp.pl");
copy("$root/scripts/agent_claim.pl", "$repo/scripts/agent_claim.pl")
	or die "copy agent_claim.pl: $!";
chmod(0755, "$repo/scripts/agent_claim.pl");
copy("$root/lib/JawnOS/Domain/PrivacyFilter.pm", "$repo/lib/JawnOS/Domain/PrivacyFilter.pm")
	or die "copy PrivacyFilter.pm: $!";
copy("$root/lib/JawnOS/Domain/ClaimMessages.pm", "$repo/lib/JawnOS/Domain/ClaimMessages.pm")
	or die "copy ClaimMessages.pm: $!";

is(git_in($repo, 'init', '-q'), 0, 'temp repo initialised');
git_in($repo, 'config', 'user.email', 'claim-test@example.test');
git_in($repo, 'config', 'user.name', 'claim test');
git_in($repo, 'checkout', '-q', '-b', 'working');
git_in($repo, 'add', '.');
is(git_in($repo, 'commit', '-q', '-m', 'seed'), 0, 'seed commit');
is(git_in($repo, 'worktree', 'add', '-q', "$repo/.worktrees/task", '-b', 'agent/task'), 0, 'fixture worktree task');
is(git_in($repo, 'worktree', 'add', '-q', "$repo/.worktrees/other", '-b', 'agent/other'), 0, 'fixture worktree other');

my $task  = abs_path("$repo/.worktrees/task");
my $other = abs_path("$repo/.worktrees/other");
my $claims = "$repo/.git/agent-claims";
my $JSON = JSON::PP->new->utf8;

sub mcp_line {
	return JSON::PP->new->utf8->encode($_[0]) . "\n";
}

sub run_mcp_steps {
	my ($cwd, @requests) = @_;
	my $old = Cwd::getcwd();
	chdir($cwd) or die "chdir $cwd: $!";
	my $in;
	my $out = gensym();
	my $err = gensym();
	my $pid = open3($in, $out, $err, $^X, "$repo/scripts/agent_write_mcp.pl");
	chdir($old);
	binmode($in, ':raw');
	binmode($out, ':raw');
	binmode($err, ':raw');
	my $se = '';
	my @msgs;
	for my $req (@requests) {
		my $line = mcp_line($req);
		my $off = 0;
		while ($off < length $line) {
			my $n = syswrite($in, $line, length($line) - $off, $off);
			die "write mcp request: $!" unless defined $n && $n > 0;
			$off += $n;
		}
		my $buf = '';
		my $sel = IO::Select->new($out, $err);
		while ($buf !~ /\n/) {
			my @ready = $sel->can_read(20);
			die 'timed out waiting for MCP response' unless @ready;
			for my $fh (@ready) {
				my $n = sysread($fh, my $chunk, 65536);
				if (!defined $n || $n == 0) { $sel->remove($fh); next; }
				if (fileno($fh) == fileno($out)) { $buf .= $chunk }
				else { $se .= $chunk }
			}
		}
		my $msg = eval { JSON::PP->new->utf8->decode($buf) };
		push @msgs, defined $msg ? $msg : { parse_error => $@ };
	}
	close $in;
	my $sel = IO::Select->new($out, $err);
	while ($sel->count) {
		for my $fh ($sel->can_read(10)) {
			my $n = sysread($fh, my $chunk, 65536);
			if (!defined $n || $n == 0) { $sel->remove($fh); next; }
			$se .= $chunk if fileno($fh) == fileno($err);
		}
	}
	waitpid($pid, 0);
	return ($? >> 8, \@msgs, $se);
}

sub call {
	my ($id, $name, $args) = @_;
	return {
		jsonrpc => '2.0', id => $id, method => 'tools/call',
		params => { name => $name, arguments => $args },
	};
}

sub claim_file {
	my ($id) = @_;
	my $text = read_raw("$claims/$id.json");
	return undef unless length $text;
	my $j = eval { $JSON->decode($text) };
	return ref $j eq 'HASH' ? $j : undef;
}

my ($code, $msgs, $err) = run_mcp_steps($repo,
	{ jsonrpc => '2.0', id => 1, method => 'tools/list' },
	call(2, 'jawnos_claim', {
		action => 'claim', goal => 'camera shutter',
		paths => [ 'lib/Camera.pm', 'public/js/camera.js' ],
		next => 'wire the route', worktree => 'task', scope => 'claimtestscope01',
	}),
	call(3, 'jawnos_claim', {
		goal => 'other work', paths => [ 'lib/Camera.pm' ],
		worktree => 'other', scope => 'claimtestscope02',
	}),
	call(4, 'jawnos_claim', {
		goal => 'other work', paths => [ '.worktrees/other/lib/Other.pm' ],
		scope => 'claimtestscope02',
	}),
	call(5, 'jawnos_claims', { action => 'list', scope => 'claimtestscope01' }),
	call(6, 'jawnos_claims', {
		action => 'check', paths => [ 'lib/Camera.pm' ], scope => 'claimtestscope02',
	}),
	call(7, 'jawnos_claims', {
		action => 'check', paths => [ 'lib/Nope.pm' ], scope => 'claimtestscope02',
	}),
	call(8, 'jawnos_claim', { action => 'claim', goal => 'x', worktree => 'nope' }),
	call(9, 'jawnos_claim', { action => 'claim', goal => 'x', worktree => 'task', bogus => 1 }),
	call(10, 'jawnos_claims', {
		action => 'check',
		paths => [ '.worktrees/task/lib/Camera.pm', '.worktrees/other/lib/Other.pm' ],
	}),
	call(11, 'jawnos_claims', { action => 'list', verbose => JSON::PP::true, scope => 'claimtestscope01' }),
	call(12, 'jawnos_claims', { action => 'list', topic => 'camera', scope => 'claimtestscope01' }),
	call(13, 'jawnos_claims', { action => 'list', topic => 'camera', within => '12h', scope => 'claimtestscope01' }),
	call(14, 'jawnos_claims', { action => 'list', within => 'soon', scope => 'claimtestscope01' }),
);

is($code, 0, 'claim MCP session exits 0') or diag("stderr: $err");

my @tools = map { $_->{name} } @{ $msgs->[0]{result}{tools} // [] };
ok(scalar(grep { $_ eq 'jawnos_claim' } @tools), 'tools/list offers jawnos_claim');
ok(scalar(grep { $_ eq 'jawnos_claims' } @tools), 'tools/list offers jawnos_claims');

my $claim1 = $msgs->[1]{result}{content}[0]{text} // '';
is($msgs->[1]{result}{isError}, 0, 'claim succeeds through the tool');
like($claim1, qr/claimed 00000001/, 'claim prints its id');
my $c1 = claim_file('00000001');
ok(defined $c1, 'claim file written in the shared common dir');
is($c1->{'goal'}, 'camera shutter', 'goal recorded');
is($c1->{'worktree'}, $task, 'worktree pinpoints the named worktree');
is($c1->{'task'}, 'task', 'task from the worktree branch');
is_deeply($c1->{'paths'}, [ 'lib/Camera.pm', 'public/js/camera.js' ], 'paths are repo-relative');
like($c1->{'agent'}, qr{/claimtestscope01$}, 'agent carries the thread scope');

my $refused = $msgs->[2]{result}{content}[0]{text} // '';
is($msgs->[2]{result}{isError}, 1, 'overlap on a non-hot path is an error result');
like($refused, qr/refused:/, 'refusal is named');
like($refused, qr/00000001/, 'refusal names the holder');
unlike($refused, qr/claimed/, 'a refused claim prints no claim line');

my $claim2 = $msgs->[3]{result}{content}[0]{text} // '';
is($msgs->[3]{result}{isError}, 0, 'claim with worktree-prefixed paths succeeds');
like($claim2, qr/claimed 00000002/, 'second claim id');
my $c2 = claim_file('00000002');
ok(defined $c2, 'second claim file');
is($c2->{'worktree'}, $other, 'worktree inferred from the .worktrees/ path');
is_deeply($c2->{'paths'}, [ 'lib/Other.pm' ], 'the worktree prefix is stripped from paths');

my $board = $msgs->[4]{result}{content}[0]{text} // '';
is($msgs->[4]{result}{isError}, 0, 'list succeeds');
like($board, qr/camera shutter/, 'compact board shows the first goal');
like($board, qr/other work/, 'compact board shows the second goal');
like($board, qr/lib\/Camera\.pm/, 'compact board shows a path');
unlike($board, qr/claim 00000001/, 'compact board omits the worktree table');
unlike($board, qr/\(no active claim\)/, 'compact board lists no unclaimed worktrees');
my $board_full = $msgs->[10]{result}{content}[0]{text} // '';
is($msgs->[10]{result}{isError}, 0, 'verbose list succeeds');
like($board_full, qr/claim 00000001/, 'verbose board lists the claiming worktree');
like($board_full, qr/\(no active claim\)/, 'verbose board lists unclaimed worktrees');
my $board_topic = $msgs->[11]{result}{content}[0]{text} // '';
is($msgs->[11]{result}{isError}, 0, 'topic list succeeds');
like($board_topic, qr/camera shutter/, 'topic filter keeps the matching claim');
unlike($board_topic, qr/other work/, 'topic filter drops another claim');
my $board_window = $msgs->[12]{result}{content}[0]{text} // '';
is($msgs->[12]{result}{isError}, 0, 'within list succeeds');
like($board_window, qr/camera shutter/, 'within filter keeps the recent claim');
like($board_window, qr/within 12h/, 'within header names the window');
ok($msgs->[13]{error}, 'a bad within duration is a JSON-RPC error');
like($msgs->[13]{error}{message} // '', qr/within must be a duration/, 'and names the duration shape');

my $check_hit = $msgs->[5]{result}{content}[0]{text} // '';
is($msgs->[5]{result}{isError}, 1, 'check on a held path is an error result');
like($check_hit, qr/00000001/, 'check names the holder');
my $check_clear = $msgs->[6]{result}{content}[0]{text} // '';
is($msgs->[6]{result}{isError}, 0, 'check on a free path is clear');
like($check_clear, qr/clear:/, 'clear is named');

ok($msgs->[7]{error}, 'a missing worktree is a JSON-RPC error');
like($msgs->[7]{error}{message} // '', qr/no such worktree/, 'and names the worktree');
ok($msgs->[8]{error}, 'an unknown argument is a JSON-RPC error');
like($msgs->[8]{error}{message} // '', qr/unknown argument/, 'and names the argument');
ok($msgs->[9]{error}, 'paths in two checkouts are refused');
like($msgs->[9]{error}{message} // '', qr/different checkout/, 'and name the mismatch');

# Shared co-editing, messages and inbox through the MCP tools.
my ($rc4, $m4, $e4) = run_mcp_steps($repo,
	call(1, 'jawnos_claim', { action => 'claim', id => '1', shared => JSON::PP::true, scope => 'claimtestscope01' }),
	call(2, 'jawnos_claims', { action => 'check', paths => [ 'lib/Camera.pm' ], shared => JSON::PP::true, scope => 'claimtestscope02' }),
	call(3, 'jawnos_claim', { action => 'message', to => '00000001', text => 'touching Camera.pm', scope => 'claimtestscope02' }),
	call(4, 'jawnos_claims', { action => 'inbox', scope => 'claimtestscope01' }),
	call(5, 'jawnos_claims', { action => 'inbox', all => JSON::PP::true, scope => 'claimtestscope01' }),
	call(6, 'jawnos_claims', { action => 'inbox', scope => 'claimtestscope03' }),
);
is($rc4, 0, 'shared/message MCP session exits 0') or diag("stderr: $e4");
is($m4->[0]{result}{isError}, 0, 'shared refresh succeeds');
like($m4->[0]{result}{content}[0]{text} // '', qr/shared: yes/, 'shared claim records opt-in');
is($m4->[1]{result}{isError}, 0, 'check --shared allows the shared co-edit');
like($m4->[1]{result}{content}[0]{text} // '', qr/shares shared path/, 'shared check reports the co-edit');
is($m4->[2]{result}{isError}, 0, 'message action succeeds');
like($m4->[2]{result}{content}[0]{text} // '', qr/message 00000001/, 'message prints its id');
is($m4->[3]{result}{isError}, 0, 'inbox action succeeds');
like($m4->[3]{result}{content}[0]{text} // '', qr/touching Camera\.pm/, 'inbox shows the message');
is($m4->[4]{result}{isError}, 0, 'inbox --all succeeds');
like($m4->[4]{result}{content}[0]{text} // '', qr/touching Camera\.pm/, 'inbox --all shows every message');
is($m4->[5]{result}{isError}, 0, 'unrelated inbox succeeds');
like($m4->[5]{result}{content}[0]{text} // '', qr/no messages/, 'unrelated inbox is empty');

# Release and prune run in their own sessions after the file assertions, so
# the claim files are still there when they are read above.
my ($rc2a, $m2a, $e2a) = run_mcp_steps($repo,
	call(1, 'jawnos_claim', { action => 'release', worktree => 'other', scope => 'claimtestscope01' }),
);
is($rc2a, 0, 'foreign release MCP session exits 0') or diag("stderr: $e2a");
is($m2a->[0]{result}{isError}, 1, 'release of another scope claim is an error result');
like($m2a->[0]{result}{content}[0]{text} // '', qr/belongs to another agent or worktree/, 'the refusal names the owner rule');
ok(-f "$claims/00000002.json", 'the foreign claim is kept');
my ($rc2, $m2, $e2) = run_mcp_steps($repo,
	call(1, 'jawnos_claim', { action => 'release', worktree => 'other', scope => 'claimtestscope02' }),
);
is($rc2, 0, 'release MCP session exits 0') or diag("stderr: $e2");
my $released = $m2->[0]{result}{content}[0]{text} // '';
is($m2->[0]{result}{isError}, 0, 'release succeeds');
like($released, qr/released 00000002/, 'release names the claim');
ok(!-f "$claims/00000002.json", 'the released claim file is gone');
ok(-f "$claims/00000001.json", 'the other claim is untouched');

my ($rc3, $m3, $e3) = run_mcp_steps($repo,
	call(1, 'jawnos_claims', { action => 'prune', ttl => 0 }),
);
is($rc3, 0, 'prune MCP session exits 0') or diag("stderr: $e3");
my $pruned = $m3->[0]{result}{content}[0]{text} // '';
is($m3->[0]{result}{isError}, 0, 'prune succeeds');
like($pruned, qr/pruned 00000001/, 'prune removes the stale claim');
ok(!-f "$claims/00000001.json", 'the stale claim file is gone');

# Exclusive claims refuse even a doc/prose overlap; --no-exclusive lifts it.
my ($rc9, $m9, $e9) = run_mcp_steps($repo,
	call(1, 'jawnos_claim', {
		action => 'claim', goal => 'exclusive doc', paths => [ 'docs/plan.md' ],
		worktree => 'task', exclusive => JSON::PP::true, scope => 'exclscopeA',
	}),
	call(2, 'jawnos_claim', {
		action => 'claim', goal => 'other doc', paths => [ 'docs/plan.md' ],
		worktree => 'other', scope => 'exclscopeB',
	}),
	call(3, 'jawnos_claims', { action => 'check', paths => [ 'docs/plan.md' ], scope => 'exclscopeB' }),
);
is($rc9, 0, 'exclusive MCP session exits 0') or diag("stderr: $e9");
my $excl_claim = $m9->[0]{result}{content}[0]{text} // '';
is($m9->[0]{result}{isError}, 0, 'exclusive claim succeeds');
like($excl_claim, qr/exclusive: yes/, 'claim reports exclusive');
my ($excl_id) = $excl_claim =~ /claimed (\d+)/;
my $excl_file = defined $excl_id ? claim_file($excl_id) : undef;
ok($excl_file && $excl_file->{'exclusive'}, 'exclusive flag written');
my $excl_refused = $m9->[1]{result}{content}[0]{text} // '';
is($m9->[1]{result}{isError}, 1, 'overlap with an exclusive doc claim is an error result');
like($excl_refused, qr/exclusive/, 'refusal reports exclusivity');
my $excl_check = $m9->[2]{result}{content}[0]{text} // '';
is($m9->[2]{result}{isError}, 1, 'check sees the exclusive holder');
like($excl_check, qr/exclusive/, 'check names exclusivity');

# A separate session for the refresh, so the file assertions above see the claim.
my ($rc10, $m10, $e10) = run_mcp_steps($repo,
	call(1, 'jawnos_claim', {
		action => 'claim', goal => 'exclusive doc', worktree => 'task',
		exclusive => JSON::PP::false, scope => 'exclscopeA',
	}),
);
is($rc10, 0, 'no-exclusive MCP session exits 0') or diag("stderr: $e10");
is($m10->[0]{result}{isError}, 0, '--no-exclusive refresh succeeds');
my $off_file = defined $excl_id ? claim_file($excl_id) : undef;
ok($off_file && !$off_file->{'exclusive'}, 'exclusive cleared through the tool');

my ($rc11, $m11, $e11) = run_mcp_steps($repo,
	call(1, 'jawnos_claim', {
		action => 'release', worktree => 'task', scope => 'exclscopeA',
	}),
);
is($rc11, 0, 'release after the exclusive check exits 0') or diag("stderr: $e11");
is($m11->[0]{result}{isError}, 0, 'release after the exclusive check succeeds');

# High-priority messages ride along on a tool result once; normal messages wait
# for inbox, and reading the inbox marks a high one delivered without echoing it.
my ($rc5, $m5, $e5) = run_mcp_steps($repo,
	call(1, 'jawnos_claim', {
		action => 'claim', goal => 'piggy task', task => 'piggy', paths => [ 'lib/Piggy.pm' ],
		worktree => 'task', scope => 'piggyscopeA',
	}),
	call(2, 'jawnos_claim', {
		action => 'message', to => 'piggy', priority => 'high',
		text => 'heads up: Piggy.pm is being rewritten', scope => 'piggyscopeB',
	}),
	call(3, 'jawnos_read', { path => 'README', scope => 'piggyscopeA' }),
	call(4, 'jawnos_read', { path => 'README', scope => 'piggyscopeA' }),
	call(5, 'jawnos_claim', {
		action => 'message', to => 'piggy',
		text => 'normal note for later', scope => 'piggyscopeB',
	}),
	call(6, 'jawnos_read', { path => 'README', scope => 'piggyscopeA' }),
	call(7, 'jawnos_claims', { action => 'inbox', scope => 'piggyscopeA' }),
	call(8, 'jawnos_claim', {
		action => 'message', to => 'piggy', priority => 'high',
		text => 'urgent: stop before landing', scope => 'piggyscopeB',
	}),
	call(9, 'jawnos_claims', { action => 'inbox', scope => 'piggyscopeA' }),
	call(10, 'jawnos_read', { path => 'README', scope => 'piggyscopeA' }),
	call(11, 'jawnos_claim', {
		action => 'message', to => 'piggy', priority => 'urgent',
		text => 'x', scope => 'piggyscopeB',
	}),
);
is($rc5, 0, 'priority MCP session exits 0') or diag("stderr: $e5");
my $claim5 = $m5->[0]{result}{content}[0]{text} // '';
is($m5->[0]{result}{isError}, 0, 'piggyback claim succeeds');
like($claim5, qr/claimed \d+/, 'piggyback claim gets an id');
my $msg5 = $m5->[1]{result}{content}[0]{text} // '';
is($m5->[1]{result}{isError}, 0, 'high-priority message action succeeds');
like($msg5, qr/priority: high/, 'message reports high priority');
my $read1 = $m5->[2]{result}{content}[0]{text} // '';
like($read1, qr/fixture/, 'read still returns the file');
like($read1, qr/\[claim board\] unread high-priority message/, 'high message is appended to a tool result');
like($read1, qr/heads up: Piggy\.pm is being rewritten/, 'appended message carries its text');
my $read2 = $m5->[3]{result}{content}[0]{text} // '';
unlike($read2, qr/\[claim board\]/, 'a delivered high message is not repeated');
my $read3 = $m5->[5]{result}{content}[0]{text} // '';
unlike($read3, qr/normal note for later/, 'a normal message is never piggybacked');
my $inbox1 = $m5->[6]{result}{content}[0]{text} // '';
like($inbox1, qr/normal note for later/, 'inbox shows the normal message');
unlike($inbox1, qr/\[claim board\]/, 'inbox output gets no piggyback suffix');
my $inbox2 = $m5->[8]{result}{content}[0]{text} // '';
like($inbox2, qr/urgent: stop before landing/, 'inbox shows the next high message');
like($inbox2, qr/\[high\][^\n]*piggyscopeB/, 'inbox marks the high message');
unlike($inbox2, qr/\[claim board\]/, 'inbox that read a high message gets no suffix');
my $read4 = $m5->[9]{result}{content}[0]{text} // '';
unlike($read4, qr/urgent: stop before landing/, 'a high message read in inbox is not delivered again');
ok($m5->[10]{error}, 'unknown priority is a JSON-RPC error');
like($m5->[10]{error}{message} // '', qr/priority must be normal, high or emergency/, 'and names the choices');

# A fresh server process does not redeliver a message already marked delivered.
my ($rc6, $m6, $e6) = run_mcp_steps($repo,
	call(1, 'jawnos_claim', {
		action => 'message', to => 'piggy', priority => 'high',
		text => 'second high note', scope => 'piggyscopeB',
	}),
	call(2, 'jawnos_read', { path => 'README', scope => 'piggyscopeA' }),
	call(3, 'jawnos_read', { path => 'README', scope => 'piggyscopeA' }),
);
is($rc6, 0, 'second priority session exits 0') or diag("stderr: $e6");
my $read5 = $m6->[1]{result}{content}[0]{text} // '';
like($read5, qr/second high note/, 'a new process delivers a new high message');
my $read6 = $m6->[2]{result}{content}[0]{text} // '';
unlike($read6, qr/\[claim board\]/, 'and only once in that process');

# Delivered state persisted: a third process does not repeat the same message.
my ($rc7, $m7, $e7) = run_mcp_steps($repo,
	call(1, 'jawnos_read', { path => 'README', scope => 'piggyscopeA' }),
);
is($rc7, 0, 'delivered-state session exits 0') or diag("stderr: $e7");
my $read7 = $m7->[0]{result}{content}[0]{text} // '';
unlike($read7, qr/\[claim board\]/, 'a later process does not redeliver a marked message');

# Emergency broadcasts to every agent, even one with no claim, and is not
# echoed back to the sender; --to is optional.
my ($rc8, $m8, $e8) = run_mcp_steps($repo,
	call(1, 'jawnos_claim', {
		action => 'message', priority => 'emergency',
		text => 'all hands: stop landing', scope => 'piggyscopeB',
	}),
	call(2, 'jawnos_read', { path => 'README', scope => 'piggyscopeA' }),
	call(3, 'jawnos_read', { path => 'README', scope => 'piggyscopeA' }),
	call(4, 'jawnos_read', { path => 'README', scope => 'piggyscopeB' }),
	call(5, 'jawnos_read', { path => 'README', scope => 'piggyscopeC' }),
	call(6, 'jawnos_claims', { action => 'inbox', scope => 'piggyscopeC' }),
);
is($rc8, 0, 'emergency MCP session exits 0') or diag("stderr: $e8");
my $em_msg = $m8->[0]{result}{content}[0]{text} // '';
is($m8->[0]{result}{isError}, 0, 'emergency message action succeeds');
like($em_msg, qr/priority: emergency \(broadcast to all\)/, 'message reports the broadcast');
my $em_a = $m8->[1]{result}{content}[0]{text} // '';
like($em_a, qr/\[claim board\] EMERGENCY broadcast:/, 'an emergency rides on another agent\'s tool result');
like($em_a, qr/\[emergency\].*all hands: stop landing/, 'with its text and marker');
my $em_a2 = $m8->[2]{result}{content}[0]{text} // '';
unlike($em_a2, qr/\[claim board\]/, 'delivered once to that agent');
my $em_b = $m8->[3]{result}{content}[0]{text} // '';
unlike($em_b, qr/all hands: stop landing/, 'the sender is not echoed its own broadcast');
my $em_c = $m8->[4]{result}{content}[0]{text} // '';
like($em_c, qr/all hands: stop landing/, 'an agent with no claim also receives it');
my $em_inbox = $m8->[5]{result}{content}[0]{text} // '';
like($em_inbox, qr/\[emergency\][^\n]*piggyscopeB -> all/, 'inbox shows the emergency to an unaddressed agent');
unlike($em_inbox, qr/\[claim board\]/, 'inbox that read the emergency gets no suffix');

# An old high note is not piggybacked on a tool result, but inbox still shows it.
put_file("$claims/messages/00009001.json", $JSON->encode({
	id => '00009001', priority => 'high', to => 'mcp/oldscopeA', from => 'mcp/sender',
	text => 'stale high note', time => time() - 2 * 86400,
}));
my ($rc12, $m12, $e12) = run_mcp_steps($repo,
	call(1, 'jawnos_read', { path => 'README', scope => 'oldscopeA' }),
	call(2, 'jawnos_claims', { action => 'inbox', scope => 'oldscopeA' }),
);
is($rc12, 0, 'stale note session exits 0') or diag("stderr: $e12");
my $old_read = $m12->[0]{result}{content}[0]{text} // '';
unlike($old_read, qr/stale high note/, 'an old high note is not piggybacked on a tool result');
my $old_inbox = $m12->[1]{result}{content}[0]{text} // '';
like($old_inbox, qr/stale high note/, 'inbox still shows the old note');

# Inbox lists newest first and caps at 10 unless limit says otherwise.
my $mdir = "$claims/messages";
my $stash = "$claims/messages.stash";
rename($mdir, $stash) or die "stash messages: $!";
make_path($mdir);
for my $n (1 .. 12) {
	my $id = sprintf('000093%02d', $n);
	put_file("$mdir/$id.json", $JSON->encode({
		id => $id, priority => 'normal', to => 'mcp/limitscopeA', from => 'mcp/sender',
		text => "limit note $n", time => time() - (13 - $n) * 60,
	}));
}
my ($rc14, $m14, $e14) = run_mcp_steps($repo,
	call(1, 'jawnos_claims', { action => 'inbox', scope => 'limitscopeA' }),
	call(2, 'jawnos_claims', { action => 'inbox', limit => 3, scope => 'limitscopeA' }),
	call(3, 'jawnos_claims', { action => 'inbox', limit => 0, scope => 'limitscopeA' }),
);
is($rc14, 0, 'inbox limit session exits 0') or diag("stderr: $e14");
my $lim1 = $m14->[0]{result}{content}[0]{text} // '';
my @lim1_ids = $lim1 =~ /^(000093\d\d)\s/mg;
is(scalar(@lim1_ids), 10, 'MCP inbox defaults to 10 messages');
is($lim1_ids[0], '00009312', 'MCP inbox lists newest first');
is($lim1_ids[9], '00009303', 'and stops at the tenth newest');
like($lim1, qr/2 older hidden/, 'MCP inbox counts the hidden older notes');
my $lim2 = $m14->[1]{result}{content}[0]{text} // '';
my @lim2_ids = $lim2 =~ /^(000093\d\d)\s/mg;
is_deeply(\@lim2_ids, [ '00009312', '00009311', '00009310' ], 'MCP inbox limit caps the messages');
my $lim3 = $m14->[2]{result}{content}[0]{text} // '';
my @lim3_ids = $lim3 =~ /^(000093\d\d)\s/mg;
is(scalar(@lim3_ids), 12, 'MCP inbox limit 0 shows every message');
unlink "$mdir/$_.json" for map { sprintf('000093%02d', $_) } (1 .. 12);
rmdir($mdir) or die "rmdir messages: $!";
rename($stash, $mdir) or die "restore messages: $!";

# A high note addressed to a claim id resolves its owner on every tool result
# (metadata-cached, not JSON-decoded), so the owner's thread gets it once and a
# note for another agent's claim is left alone.
is(git_in($repo, 'worktree', 'add', '-q', "$repo/.worktrees/ctask", '-b', 'agent/ctask'), 0, 'fixture worktree ctask');
is(git_in($repo, 'worktree', 'add', '-q', "$repo/.worktrees/cother", '-b', 'agent/cother'), 0, 'fixture worktree cother');
my ($rc13, $m13, $e13) = run_mcp_steps($repo,
	call(1, 'jawnos_claim', {
		action => 'claim', goal => 'claim target', task => 'ctarget', paths => [ 'lib/Ct.pm' ],
		worktree => 'ctask', scope => 'pscopeD',
	}),
	call(2, 'jawnos_claim', {
		action => 'claim', goal => 'other target', task => 'cother', paths => [ 'lib/Co.pm' ],
		worktree => 'cother', scope => 'pscopeE',
	}),
);
is($rc13, 0, 'claim-id session exits 0') or diag("stderr: $e13");
my ($claim_d) = ($m13->[0]{result}{content}[0]{text} // '') =~ /claimed (\d+)/;
my ($claim_e) = ($m13->[1]{result}{content}[0]{text} // '') =~ /claimed (\d+)/;
ok($claim_d && $claim_e, 'two claims got ids') or diag(($m13->[0]{result}{content}[0]{text} // '(none)') . ' || ' . ($m13->[1]{result}{content}[0]{text} // '(none)'));
my ($rc14, $m14, $e14) = run_mcp_steps($repo,
	call(1, 'jawnos_claim', {
		action => 'message', to => $claim_d, priority => 'high',
		text => 'alpha-claim-note-only', scope => 'pscopeE',
	}),
	call(2, 'jawnos_claim', {
		action => 'message', to => $claim_e, priority => 'high',
		text => 'beta-claim-note-only', scope => 'pscopeD',
	}),
	call(3, 'jawnos_read', { path => 'README', scope => 'pscopeD' }),
	call(4, 'jawnos_read', { path => 'README', scope => 'pscopeE' }),
);
is($rc14, 0, 'claim-id addressing exits 0') or diag("stderr: $e14");
# The first tool result after the note arrives delivers it (here ping's own
# scoped message call); the next one does not repeat it. The sent message's own
# text is echoed by the message action, so only the [claim board] suffix is read.
my $cid_d = $m14->[1]{result}{content}[0]{text} // '';
$cid_d =~ s/\A.*\[claim board\]/[claim board]/s;
like($cid_d, qr/alpha-claim-note-only/, 'a high note addressed to the claim id reaches its owner');
unlike($cid_d, qr/beta-claim-note-only/, 'another claim owner\'s high note is not delivered here');
my $cid_d2 = $m14->[2]{result}{content}[0]{text} // '';
unlike($cid_d2, qr/alpha-claim-note-only/, 'the claim-addressed note is delivered once');
my $cid_e = $m14->[3]{result}{content}[0]{text} // '';
like($cid_e, qr/beta-claim-note-only/, 'the other claim owner receives its own note');
unlike($cid_e, qr/alpha-claim-note-only/, 'and not the first owner\'s');

# Per-file claim areas through the MCP tools: disjoint declared areas on one
# big file claim and check fine; a missing area keeps the refusal.
is(git_in($repo, 'worktree', 'add', '-q', "$repo/.worktrees/atask", '-b', 'agent/atask'), 0, 'fixture worktree atask');
is(git_in($repo, 'worktree', 'add', '-q', "$repo/.worktrees/aother", '-b', 'agent/aother'), 0, 'fixture worktree aother');
my ($rcA, $mA, $eA) = run_mcp_steps($repo,
	call(1, 'jawnos_claim', {
		action => 'claim', goal => 'mcp area alpha', paths => [ 'lib/BigMcp.pm' ],
		areas => [ 'lib/BigMcp.pm#alphaSym' ], worktree => 'atask', scope => 'areascopeA',
	}),
	call(2, 'jawnos_claim', {
		action => 'claim', goal => 'mcp area beta', paths => [ 'lib/BigMcp.pm' ],
		areas => [ 'lib/BigMcp.pm#betaSym' ], worktree => 'aother', scope => 'areascopeB',
	}),
	call(3, 'jawnos_claims', {
		action => 'check', paths => [ 'lib/BigMcp.pm' ],
		areas => [ 'lib/BigMcp.pm#gammaSym' ], scope => 'areascopeC',
	}),
	call(4, 'jawnos_claims', {
		action => 'check', paths => [ 'lib/BigMcp.pm' ], scope => 'areascopeC',
	}),
	call(5, 'jawnos_claim', {
		action => 'claim', goal => 'bad area', paths => [ 'lib/BigMcp.pm' ],
		areas => [ 'lib/BigMcp.pm' ], worktree => 'atask', scope => 'areascopeA',
	}),
);
is($rcA, 0, 'areas MCP session exits 0') or diag("stderr: $eA");
is($mA->[0]{result}{isError}, 0, 'area claim succeeds through the tool') or diag($mA->[0]{result}{content}[0]{text} // '');
my ($area_claim_id) = ($mA->[0]{result}{content}[0]{text} // '') =~ /claimed (\d+)/;
my $area_file = defined $area_claim_id ? claim_file($area_claim_id) : undef;
is_deeply($area_file ? $area_file->{'areas'} : undef, [ 'lib/BigMcp.pm#alphaSym' ], 'areas are stored on the claim');
is($mA->[1]{result}{isError}, 0, 'a disjoint area claim on the same file succeeds');
like($mA->[1]{result}{content}[0]{text} // '', qr/shares disjoint area/, 'the disjoint area share is reported');
is($mA->[2]{result}{isError}, 0, 'check with a disjoint area passes');
like($mA->[2]{result}{content}[0]{text} // '', qr/area: same file, disjoint declared areas/, 'check names the area share');
is($mA->[3]{result}{isError}, 1, 'check without areas still refuses the held file');
ok($mA->[4]{error}, 'a malformed area is a JSON-RPC error');
like($mA->[4]{error}{message} // '', qr/areas\[\d+\] must be path#symbol or path#start-end/, 'and names the area shape');

done_testing;
