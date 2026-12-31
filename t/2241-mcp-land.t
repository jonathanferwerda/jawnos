#!/usr/bin/perl
# tests-for: scripts/agent_write_mcp.pl lib/JawnOS/Domain/McpSurvey.pm
# covers:    jawnos_land commits uncommitted work in the named worktree, queues
#            the branch on working (scripts/land_enqueue.pl --trunk working
#            --wait), rebases with scripts/coding_rebase.pl when the preflight
#            says the branch needs it, leaves a conflicted rebase in place
#            naming the files, continues a paused rebase, refuses the primary
#            checkout and is exempt from the survey budget.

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

sub git_in {
	my ($dir, @args) = @_;
	my $old = getcwd();
	chdir($dir) or die "chdir $dir: $!";
	my $rc = system({ $git } $git, @args);
	chdir($old);
	return $rc >> 8;
}

sub git_out {
	my ($dir, @args) = @_;
	my $old = getcwd();
	chdir($dir) or die "chdir $dir: $!";
	open(my $fh, '-|', $git, @args) or die "git @args: $!";
	local $/;
	my $out = <$fh>;
	close $fh;
	chdir($old);
	$out = '' unless defined $out;
	$out =~ s/^\s+|\s+$//g;
	return $out;
}

put_file("$repo/.gitignore", "/.worktrees/\n.shots/\n");
put_file("$repo/VERSION", "1.2.3\n");
put_file("$repo/lib/Thing.txt", "line one\n");
for my $name (qw(agent_write_mcp.pl agent_claim.pl)) {
	copy("$root/scripts/$name", "$repo/scripts/$name") or die "copy $name: $!";
	chmod(0755, "$repo/scripts/$name");
}
for my $mod (qw(PrivacyFilter.pm ClaimMessages.pm McpSurvey.pm)) {
	copy("$root/lib/JawnOS/Domain/$mod", "$repo/lib/JawnOS/Domain/$mod") or die "copy $mod: $!";
}

# Stub land_enqueue.pl: reads the mode file outside the repo, logs its argv and
# refuses with the preflight `rebase` message when the mode says the branch
# needs a rebase.
put_file("$repo/scripts/land_enqueue.pl", <<'FAKE');
#!/usr/bin/perl
use strict;
use warnings;
use Cwd qw(abs_path);
use FindBin;
my $base = $ENV{LAND_TEST_BASE} || abs_path("$FindBin::Bin/../..") || '.';
open(my $lg, '>>', "$base/land-enqueue.log") or die $!;
print $lg join(' ', @ARGV), "\n";
close $lg;
my $mode = '';
if (open(my $mf, '<', "$base/.land-mode")) { local $/; $mode = <$mf> // ''; close $mf; }
$mode =~ s/\s+//g;
if ($mode eq 'rebase') {
	print STDERR "land_enqueue: refused: the branch conflicts with the train (lib/Thing.txt); rebase it onto the new trunk and enqueue again (perl scripts/coding_rebase.pl fetches and rebases the worktree; resolve its named files, then run it with --continue)\n";
	exit 1;
}
print "land_enqueue: queued agent/task at abc123\n";
print "land_enqueue: landed at v1.2.3\n";
exit 0;
FAKE
chmod(0755, "$repo/scripts/land_enqueue.pl");

# Stub coding_rebase.pl: logs its argv, clears the rebase mode, and either
# reports a clean rebase or a conflict on lib/Thing.txt.
put_file("$repo/scripts/coding_rebase.pl", <<'FAKE');
#!/usr/bin/perl
use strict;
use warnings;
use Cwd qw(abs_path);
use FindBin;
use JSON::PP ();
my $base = $ENV{LAND_TEST_BASE} || abs_path("$FindBin::Bin/../..") || '.';
open(my $lg, '>>', "$base/coding-rebase.log") or die $!;
print $lg join(' ', @ARGV), "\n";
close $lg;
open(my $mf, '>', "$base/.land-mode") or die $!;
print $mf "landed\n";
close $mf;
if (-e "$base/.rebase-conflict") {
	print JSON::PP->new->canonical->encode({
		ok => 0, conflict => 1, files => ['lib/Thing.txt'], error => 'conflict at: lib/Thing.txt',
	}), "\n";
	exit 1;
}
if (grep { $_ eq '--continue' } @ARGV) {
	print JSON::PP->new->canonical->encode({ ok => 1, message => 'rebase continued' }), "\n";
	exit 0;
}
print JSON::PP->new->canonical->encode({
	ok => 1, message => 'rebased onto origin/working (abc -> def)',
}), "\n";
exit 0;
FAKE
chmod(0755, "$repo/scripts/coding_rebase.pl");

is(git_in($repo, 'init', '-q'), 0, 'temp repo initialised');
git_in($repo, 'config', 'user.email', 'claim-test@example.test');
git_in($repo, 'config', 'user.name', 'land test');
git_in($repo, 'checkout', '-q', '-b', 'working');
git_in($repo, 'add', '.');
is(git_in($repo, 'commit', '-q', '-m', 'seed'), 0, 'seed commit');
is(git_in($repo, 'worktree', 'add', '-q', '-b', 'agent/task', "$repo/.worktrees/task", 'working'), 0,
	'fixture worktree task');

sub mcp_line {
	return JSON::PP->new->utf8->encode($_[0]) . "\n";
}

sub call {
	my ($id, $name, $args) = @_;
	return {
		jsonrpc => '2.0', id => $id, method => 'tools/call',
		params => { name => $name, arguments => $args },
	};
}

sub text { my ($m) = @_; return $m && $m->{result}{content}[0]{text} // '' }

sub run_mcp_steps {
	my ($cwd, @requests) = @_;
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

local $ENV{LAND_TEST_BASE} = $tmp;
my $S = 'landscope0001';
my $WT = "$repo/.worktrees/task";

# --- commits uncommitted work and queues it on working -----------------------
put_file("$WT/lib/New.txt", "new work\n");
put_file("$tmp/.land-mode", "landed\n");
unlink "$tmp/land-enqueue.log", "$tmp/coding-rebase.log";
{
	my ($code, $msgs, $err) = run_mcp_steps($repo,
		call(1, 'jawnos_land', { worktree => 'task', message => 'fixture change', scope => $S }),
	);
	is($code, 0, 'land session exits 0') or diag("stderr: $err");
	my $t = text($msgs->[0]);
	like($t, qr/committed [0-9a-f]{4,}/, 'it commits the uncommitted work first');
	like($t, qr/landed at v1\.2\.3/, 'and reports the landing verdict');
	is($msgs->[0]{result}{isError}, 0, 'a landed branch is not an error result');
	is(git_out($WT, 'log', '-1', '--format=%s'), 'fixture change', 'the commit subject is the given message');
	is(git_out($WT, 'status', '--porcelain'), '', 'the worktree is clean after the commit');
	like(read_raw("$tmp/land-enqueue.log"), qr/--trunk working --wait --timeout \d+/,
		'land_enqueue is asked for working with --wait and a timeout');
}

# --- long commit messages are not cut off -----------------------------------
my $long_message = 'long commit message ' . ('x' x 700);
put_file("$WT/lib/Long.txt", "long message\n");
put_file("$tmp/.land-mode", "landed\n");
{
	my ($code, $msgs, $err) = run_mcp_steps($repo,
		call(1, 'jawnos_land', { worktree => 'task', message => $long_message, scope => $S }),
	);
	is($code, 0, 'a long-message land session exits 0') or diag("stderr: $err");
	is(git_out($WT, 'log', '-1', '--format=%s'), $long_message, 'the complete long commit message is stored');
}

# --- no message commits as v<version> - agent change -------------------------
put_file("$WT/lib/Second.txt", "more\n");
put_file("$tmp/.land-mode", "landed\n");
{
	my ($code, $msgs, $err) = run_mcp_steps($repo,
		call(1, 'jawnos_land', { worktree => 'task', scope => $S }),
	);
	is($code, 0, 'default-message land session exits 0') or diag("stderr: $err");
	is(git_out($WT, 'log', '-1', '--format=%s'), 'v1.2.3 - agent change',
		'no message commits as v<version> - agent change');
}

# --- a needed rebase runs coding_rebase.pl and enqueues again ----------------
put_file("$WT/lib/Third.txt", "three\n");
put_file("$tmp/.land-mode", "rebase\n");
unlink "$tmp/.rebase-conflict";
{
	my ($code, $msgs, $err) = run_mcp_steps($repo,
		call(1, 'jawnos_land', { worktree => 'task', message => 'needs rebase', scope => $S }),
	);
	is($code, 0, 'rebase session exits 0') or diag("stderr: $err");
	my $t = text($msgs->[0]);
	like($t, qr/rebased: rebased onto origin\/working/, 'it rebases when the preflight says the branch needs it');
	like($t, qr/landed at v1\.2\.3/, 'and enqueues again after the rebase');
	is($msgs->[0]{result}{isError}, 0, 'a clean rebase lands');
	like(read_raw("$tmp/coding-rebase.log"), qr/^--json$/m, 'coding_rebase.pl ran with --json');
}

# --- a conflicted rebase names the files and offers to continue --------------
put_file("$WT/lib/Fourth.txt", "four\n");
put_file("$tmp/.land-mode", "rebase\n");
put_file("$tmp/.rebase-conflict", "1\n");
{
	my ($code, $msgs, $err) = run_mcp_steps($repo,
		call(1, 'jawnos_land', { worktree => 'task', message => 'conflict', scope => $S }),
	);
	is($code, 0, 'conflict session exits 0') or diag("stderr: $err");
	my $t = text($msgs->[0]);
	like($t, qr/conflict at: lib\/Thing\.txt/, 'a conflict names the conflicted file');
	like($t, qr/call jawnos_land again to continue/, 'and asks the agent to resolve and call jawnos_land again');
	is($msgs->[0]{result}{isError}, 1, 'a conflicted rebase is an error result');
}

# --- rebase: false reports the needed rebase without running it --------------
put_file("$WT/lib/Fifth.txt", "five\n");
put_file("$tmp/.land-mode", "rebase\n");
unlink "$tmp/.rebase-conflict";
{
	my $before = read_raw("$tmp/coding-rebase.log");
	my ($code, $msgs, $err) = run_mcp_steps($repo,
		call(1, 'jawnos_land', { worktree => 'task', message => 'no rebase', rebase => JSON::PP::false(), scope => $S }),
	);
	is($code, 0, 'no-rebase session exits 0') or diag("stderr: $err");
	my $t = text($msgs->[0]);
	like($t, qr/needs a rebase onto origin\/working/, 'rebase false reports the needed rebase');
	is($msgs->[0]{result}{isError}, 1, 'and is an error result');
	is(read_raw("$tmp/coding-rebase.log"), $before, 'and coding_rebase.pl was not run');
}

# --- a paused rebase is continued before queueing ----------------------------
put_file("$WT/lib/Sixth.txt", "six\n");
put_file("$tmp/.land-mode", "landed\n");
unlink "$tmp/.rebase-conflict";
{
	my $gitdir = "$repo/.git/worktrees/task";
	mkdir "$gitdir/rebase-merge";
	my ($code, $msgs, $err) = run_mcp_steps($repo,
		call(1, 'jawnos_land', { worktree => 'task', message => 'continue', scope => $S }),
	);
	rmdir "$gitdir/rebase-merge";
	is($code, 0, 'continue session exits 0') or diag("stderr: $err");
	my $t = text($msgs->[0]);
	like($t, qr/rebase continued/, 'a paused rebase is continued first');
	like($t, qr/landed at v1\.2\.3/, 'then the branch lands');
	like(read_raw("$tmp/coding-rebase.log"), qr/^--continue --json$/m, 'coding_rebase.pl --continue ran');
	is($msgs->[0]{result}{isError}, 0, 'the continued landing is not an error result');
}

# --- refuses the primary checkout --------------------------------------------
{
	my ($code, $msgs, $err) = run_mcp_steps($repo,
		call(1, 'jawnos_land', { scope => $S }),
	);
	is($code, 0, 'primary session exits 0') or diag("stderr: $err");
	like(text($msgs->[0]), qr/not the primary checkout/, 'the primary checkout is refused');
	is($msgs->[0]{result}{isError}, 1, 'as an error result');
}

# --- argument validation -----------------------------------------------------
{
	my ($code, $msgs, $err) = run_mcp_steps($repo,
		call(1, 'jawnos_land', { cwd => $WT, worktree => 'task', scope => $S }),
		call(2, 'jawnos_land', { worktree => 'ghost', scope => $S }),
		call(3, 'jawnos_land', { worktree => 'task', rebase => 'maybe', scope => $S }),
		call(4, 'jawnos_land', { worktree => 'task', timeout => 'soon', scope => $S }),
		call(5, 'jawnos_land', { worktree => 'task', message => '', scope => $S }),
	);
	is($code, 0, 'validation session exits 0') or diag("stderr: $err");
	like($msgs->[0]{error}{message} // '', qr/give only one of cwd or worktree/, 'cwd and worktree together are refused');
	like($msgs->[1]{error}{message} // '', qr/no such worktree: \.worktrees\/ghost/, 'an unknown worktree is refused');
	like($msgs->[2]{error}{message} // '', qr/rebase must be a boolean/, 'a non-boolean rebase is refused');
	like($msgs->[3]{error}{message} // '', qr/timeout must be an integer/, 'a non-integer timeout is refused');
	like($msgs->[4]{error}{message} // '', qr/message must be a non-empty string/, 'an empty message is refused');
}

# --- land passes the thread's original scope time and survey totals ----------
put_file("$WT/lib/Timed.txt", "timed\n");
put_file("$tmp/.land-mode", "landed\n");
unlink "$tmp/land-enqueue.log";
{
	my $before = time();
	my ($code, $msgs, $err) = run_mcp_steps($repo,
		call(1, 'jawnos_privacy_scope', { id => $S, intent => 'build' }),
		call(2, 'jawnos_privacy_scope', { id => $S, owner_continue => JSON::PP::true }),
		call(3, 'jawnos_read', { path => 'lib/Thing.txt', scope => $S }),
		call(4, 'jawnos_land', { worktree => 'task', message => 'timed landing', scope => $S }),
	);
	my $after = time();
	is($code, 0, 'timed land session exits 0') or diag("stderr: $err");
	is($msgs->[3]{result}{isError}, 0, 'the timed branch lands') or diag(text($msgs->[3]));
	my $log = read_raw("$tmp/land-enqueue.log");
	like($log, qr/--task-scope \Q$S\E/, 'land_enqueue receives the thread scope');
	like($log, qr/--task-original (\d+)/, 'and the original privacy_scope call time');
	my ($orig) = $log =~ /--task-original (\d+)/;
	cmp_ok($orig // 0, '>=', $before - 1, 'the original time is the first scope call, not a later one');
	cmp_ok($orig // 9e9, '<=', $after, 'and is on the house clock');
	like($log, qr/--task-survey-turns [1-9]\d*/, 'the read turn is counted in the survey totals');
	like($log, qr/--task-survey-topups \d+/, 'and the top-ups ride too');
	like($log, qr/--task-intent build/, 'with the declared intent');
}

# --- a team leader scope lands as build (survey intent leader) --------------
put_file("$WT/lib/Leader.txt", "leader\n");
put_file("$tmp/.land-mode", "landed\n");
unlink "$tmp/land-enqueue.log";
{
	make_path("$repo/.git/agent-claims/teams");
	put_file("$repo/.git/agent-claims/teams/leadland.json", JSON::PP->new->utf8->encode({
		id => 'leadland', leader => "mcp:zed/$S",
		members => { "mcp:zed/$S" => { agent => "mcp:zed/$S", role => 'leader', status => 'joined' } },
	}));
	local $ENV{'JAWNOS_AGENT'} = 'zed';
	my ($code, $msgs, $err) = run_mcp_steps($repo,
		call(1, 'jawnos_privacy_scope', { id => $S }),
		call(2, 'jawnos_land', { worktree => 'task', message => 'leader landing', scope => $S }),
	);
	unlink "$repo/.git/agent-claims/teams/leadland.json";
	is($code, 0, 'leader land session exits 0') or diag("stderr: $err");
	like(text($msgs->[0]), qr/status: leader/, 'the scope starts as a team leader') or diag(text($msgs->[0]));
	is($msgs->[1]{result}{isError}, 0, 'the leader branch lands') or diag(text($msgs->[1]));
	my $log = read_raw("$tmp/land-enqueue.log");
	like($log, qr/--task-intent build\b/, 'a leader passes --task-intent build to land_enqueue');
	unlike($log, qr/--task-intent leader\b/, 'land_enqueue never receives the leader intent');
}

done_testing();
