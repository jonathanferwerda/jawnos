#!/usr/bin/perl
# tests-for: scripts/agent_write_mcp.pl lib/JawnOS/Domain/McpSurvey.pm lib/JawnOS/Domain/Loader.pm docs/agent-write-mcp.md
# covers:    the MCP survey budget - every read/run answer names the turns and
#            minutes left before a write is required, the soft line asks for a
#            write, the hard limit refuses read-side tools until a write, patch
#            or claim resets it, and intent "research" keeps a question-only
#            thread counted but never refused

use strict;
use warnings;
use utf8;

use Cwd qw(abs_path getcwd);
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
require "$root/lib/JawnOS/Domain/McpSurvey.pm";
my $L = subs::mcp_survey_limits({});
is($L->{turns_soft}, 12, 'default soft turn budget is 12');
is($L->{turns_hard}, 30, 'default hard turn budget is 30');
is($L->{minutes_soft}, 10, 'default soft minute budget is 10');
is($L->{minutes_hard}, 25, 'default hard minute budget is 25');

my $C = subs::mcp_survey_limits({ turns_soft => 999, turns_hard => 9999, minutes_soft => 'x', minutes_hard => 0 });
is($C->{turns_soft}, 60, 'a huge soft turn budget is clamped to 60');
is($C->{turns_hard}, 300, 'a huge hard turn budget is clamped to 300');
is($C->{minutes_soft}, 10, 'a bad soft minute value falls back to the default');
is($C->{minutes_hard}, 11, 'a hard minute value below soft is pushed above it');
my $C2 = subs::mcp_survey_limits({ turns_soft => 20, turns_hard => 5 });
is($C2->{turns_hard}, 21, 'a hard turn budget not above soft is pushed above it');

is(subs::mcp_survey_tool_kind('jawnos_write', {}), 'progress', 'a write is progress');
is(subs::mcp_survey_tool_kind('jawnos_patch', {}), 'progress', 'a patch is progress');
is(subs::mcp_survey_tool_kind('jawnos_claim', { action => 'claim' }), 'progress', 'a claim is progress');
is(subs::mcp_survey_tool_kind('jawnos_claim', { action => 'message' }), 'read', 'a claim message is a read, not a reset');
is(subs::mcp_survey_tool_kind('spawn_agent', { scope => 'write' }), 'progress', 'a write-scope subagent is progress');
is(subs::mcp_survey_tool_kind('spawn_agent', {}), 'read', 'a read-scope subagent is a read');
is(subs::mcp_survey_tool_kind('jawnos_read', {}), 'read', 'a read is a read');
is(subs::mcp_survey_tool_kind('jawnos_run', {}), 'read', 'a run is a read');
is(subs::mcp_survey_tool_kind('jawnos_privacy_scope', {}), 'none', 'the scope tool is neutral');
is(subs::mcp_survey_tool_kind('jawnos_time', {}), 'none', 'the clock tool is neutral');

my $st = subs::mcp_survey_step(undef, 'read', 1000, 5);
is($st->{turns}, 1, 'the first read is turn 1');
is($st->{started}, 1000, 'the clock starts at the first read');
$st = subs::mcp_survey_step($st, 'read', 1003, 5);
is($st->{turns}, 1, 'a parallel read within the gap is the same turn');
$st = subs::mcp_survey_step($st, 'read', 1010, 5);
is($st->{turns}, 2, 'a read after the gap is a new turn');
is($st->{started}, 1000, 'the clock does not move on later turns');
my $rst = subs::mcp_survey_step($st, 'progress', 1011, 5);
is($rst->{turns}, 0, 'progress resets the turns');
is($rst->{started}, 0, 'progress resets the clock');
is($rst->{intent}, 'build', 'progress returns the thread to build');

my $lim = { turns_soft => 3, turns_hard => 5, minutes_soft => 10, minutes_hard => 25 };
is(subs::mcp_survey_verdict({ turns => 2, started => 100, last => 100, intent => 'build' }, $lim, 200), 'ok', 'below both limits is ok');
is(subs::mcp_survey_verdict({ turns => 3, started => 100, last => 100, intent => 'build' }, $lim, 200), 'soft', 'at the soft turn limit is soft');
is(subs::mcp_survey_verdict({ turns => 5, started => 100, last => 100, intent => 'build' }, $lim, 200), 'hard', 'at the hard turn limit is hard');
is(subs::mcp_survey_verdict({ turns => 1, started => 100, last => 100, intent => 'build' }, $lim, 100 + 10 * 60), 'soft', 'at the soft minute limit is soft');
is(subs::mcp_survey_verdict({ turns => 1, started => 100, last => 100, intent => 'build' }, $lim, 100 + 25 * 60), 'hard', 'at the hard minute limit is hard');
is(subs::mcp_survey_verdict({ turns => 99, started => 100, last => 100, intent => 'research' }, $lim, 100 + 99 * 60), 'research', 'research never trips a limit');

like(subs::mcp_survey_note({ turns => 2, started => 100, last => 100, intent => 'build' }, $lim, 160),
	qr/^Survey: 3 turns and 24 min left before a write is required/,
	'a read answer names the turns and minutes left');
like(subs::mcp_survey_note({ turns => 3, started => 100, last => 100, intent => 'build' }, $lim, 160),
	qr/^Survey low: 2 turns and 24 min left before a write is required/,
	'the soft line names what is left and asks for a write');
like(subs::mcp_survey_note({ turns => 4, started => 100, last => 100, intent => 'build' }, $lim, 160),
	qr/a write, patch or claim resets it/, 'the note says what resets the budget');
like(subs::mcp_survey_note({ turns => 1, started => 100, last => 100, intent => 'research' }, $lim, 160),
	qr/^Survey \(research\): 1 turns and 1 min surveyed; no write is required/,
	'a research thread is told its totals and that no write is required');
is(subs::mcp_survey_refusal({ turns => 4, started => 100, last => 100, intent => 'build' }, $lim, 160), '',
	'no refusal below the hard limit');
like(subs::mcp_survey_refusal({ turns => 5, started => 100, last => 100, intent => 'build' }, $lim, 160),
	qr/^refused: survey budget spent \(5 turns and 1 min without a write\)/,
	'the hard refusal names the numbers');
like(subs::mcp_survey_refusal({ turns => 5, started => 100, last => 100, intent => 'build' }, $lim, 160),
	qr/intent "research"/, 'the refusal names the research declaration');

# --- the server end to end ---------------------------------------------------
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

sub git_in {
	my ($dir, @args) = @_;
	my $old = getcwd();
	chdir($dir) or die "chdir $dir: $!";
	my $rc = system({ $git } $git, @args);
	chdir($old);
	return $rc >> 8;
}

put_file("$repo/.gitignore", "/.worktrees/\n.shots/\n");
put_file("$repo/lib/Thing.txt", "line one\nline two\nline three\n");
for my $name (qw(agent_write_mcp.pl agent_claim.pl)) {
	copy("$root/scripts/$name", "$repo/scripts/$name") or die "copy $name: $!";
	chmod(0755, "$repo/scripts/$name");
}
for my $mod (qw(PrivacyFilter.pm ClaimMessages.pm McpSurvey.pm)) {
	copy("$root/lib/JawnOS/Domain/$mod", "$repo/lib/JawnOS/Domain/$mod") or die "copy $mod: $!";
}

is(git_in($repo, 'init', '-q'), 0, 'temp repo initialised');
git_in($repo, 'config', 'user.email', 'claim-test@example.test');
git_in($repo, 'config', 'user.name', 'survey test');
git_in($repo, 'checkout', '-q', '-b', 'working');
git_in($repo, 'add', '.');
is(git_in($repo, 'commit', '-q', '-m', 'seed'), 0, 'seed commit');
is(git_in($repo, 'worktree', 'add', '-q', "$repo/.worktrees/task", '-b', 'agent/task'), 0, 'fixture worktree task');

sub mcp_line {
	return JSON::PP->new->utf8->encode($_[0]) . "\n";
}

sub run_mcp_steps {
	my ($cwd, @requests) = @_;
	local $ENV{'JAWNOS_MCP_SURVEY_TURNS_SOFT'} = '3';
	local $ENV{'JAWNOS_MCP_SURVEY_TURNS_HARD'} = '5';
	local $ENV{'JAWNOS_MCP_SURVEY_MINUTES_SOFT'} = '10';
	local $ENV{'JAWNOS_MCP_SURVEY_MINUTES_HARD'} = '25';
	local $ENV{'JAWNOS_MCP_SURVEY_TURN_GAP'} = '0';
	local $ENV{'JAWNOS_MCP_LOG_OFF'} = '1';
	my $old = getcwd();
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

my $S = 'surveyscope0001';
my $R = 'researchscope001';
my $read = sub {
	my ($id, $scope) = @_;
	return call($id, 'jawnos_read', { path => 'lib/Thing.txt', offset => 1, limit => 1, scope => $scope });
};

my ($code, $msgs, $err) = run_mcp_steps($repo,
	{ jsonrpc => '2.0', id => 1, method => 'initialize',
	  params => { protocolVersion => '2024-11-05', clientInfo => { name => 'zed-test' } } },
	call(2, 'jawnos_privacy_scope', { id => $S }),
	$read->(3, $S),
	$read->(4, $S),
	$read->(5, $S),
	$read->(6, $S),
	$read->(7, $S),
	$read->(8, $S),
	call(9, 'jawnos_run', { command => 'printf hi', scope => $S }),
	call(10, 'jawnos_claim', { action => 'claim', goal => 'x', paths => [ 'lib/Camera.pm' ], worktree => 'task', scope => $S }),
	$read->(11, $S),
	call(12, 'jawnos_privacy_scope', { id => $R, intent => 'research' }),
	$read->(13, $R),
	$read->(14, $R),
	$read->(15, $R),
	$read->(16, $R),
	$read->(17, $R),
	$read->(18, $R),
	$read->(19, $R),
	call(20, 'jawnos_privacy_scope', { id => $R, intent => 'bogus' }),
);

is($code, 0, 'survey MCP session exits 0') or diag("stderr: $err");

sub text { my ($m) = @_; return $m && $m->{result}{content}[0]{text} // '' }

my $scope_text = text($msgs->[1]);
like($scope_text, qr/survey: 5 turns and 25 min of read\/run time before a write is required/,
	'the scope answer names the survey budget');
like($scope_text, qr/intent: build/, 'and the default build intent');

like(text($msgs->[2]), qr/Survey: 4 turns and \d+ min left before a write is required/,
	'the first read names the turns and minutes left');
like(text($msgs->[3]), qr/Survey: 3 turns and \d+ min left before a write is required/,
	'the second read counts the next turn');
like(text($msgs->[4]), qr/Survey low: 2 turns and \d+ min left before a write is required - write with what you have now/,
	'the soft limit asks for a write on the read answer');
like(text($msgs->[5]), qr/Survey low: 1 turns and \d+ min left/, 'the last turn before the hard limit is still low');
like(text($msgs->[6]), qr/Survey budget spent: 5 turns and 0 min without a write; read-only and run tools are closed until you write, patch or claim/,
	'the read that spends the hard limit names it');
is($msgs->[7]{result}{isError}, 0, 'the refusal is a plain result, not a protocol error');
like(text($msgs->[7]), qr/^refused: survey budget spent \(5 turns and 0 min without a write\)/,
	'the next read is refused with the numbers');
like(text($msgs->[7]), qr/intent "research"/, 'the refusal names the research declaration');
like(text($msgs->[8]), qr/^refused: survey budget spent/, 'a run is refused too');
like(text($msgs->[9]), qr/claimed 00000001/, 'a claim is allowed and succeeds');
like(text($msgs->[10]), qr/Survey: 4 turns and \d+ min left before a write is required/,
	'a claim resets the survey for the next read');

like(text($msgs->[11]), qr/intent: research/, 'a research thread declares its intent');
like(text($msgs->[12]), qr/\nSurvey \(research\): 1 turns and \d+ min surveyed; no write is required/,
	'a research read answer says no write is required');
my $research_refused = 0;
for my $i (12 .. 18) {
	$research_refused++ if text($msgs->[$i]) =~ /^refused:/;
}
is($research_refused, 0, 'a research thread is never refused a read');
like(text($msgs->[18]), qr/Survey \(research\): 7 turns/, 'the research thread keeps counting its turns');

ok($msgs->[19]{error}, 'an unknown intent is a protocol error');
like($msgs->[19]{error}{message} // '', qr/intent must be "build" or "research"/, 'and names the two intents');

# The claim board is a read: its answer carries the survey line and it does not
# reset the budget.
my ($c2, $m2, $e2) = run_mcp_steps($repo,
	call(1, 'jawnos_claims', { action => 'list', scope => $S }),
);
is($c2, 0, 'claims session exits 0') or diag("stderr: $e2");
like(text($m2->[0]), qr/Survey: 4 turns and \d+ min left before a write is required/,
	'the claim board answer carries the survey line');

done_testing();
