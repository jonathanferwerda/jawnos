#!/usr/bin/perl
# suite: fresh-perl
# tests-for: scripts/agent_write_mcp.pl scripts/agent_teams.pl scripts/agent_claim.pl lib/JawnOS/Domain/AgentTeams.pm lib/JawnOS/Domain/ClaimMessages.pm lib/JawnOS/Manager/Part29.pm docs/agent-teams.md
# covers:    Mixed-runtime agent teams (job 00000258, epic 00000031): a Zed MCP
#            member (the jawnos_team tool over JSON-RPC) and a house Coding
#            thread member (the team verb through Manager::coding_execute) on
#            ONE durable team. The MCP member creates the team (leader=itself),
#            adds the Coding worker with the high-priority join note that
#            piggybacks on its next MCP tool result, assigns a correlated
#            slice, the Coding runtime receives, acks and results it, the MCP
#            leader collects ack+result, a second Coding worker is reaped after
#            lease expiry and the leader sees the lost-worker note, and the
#            finished Coding worker closes gracefully. Marked fresh-perl: it
#            spawns clean perl subprocesses (MCP server and team CLI) and loads
#            the Coding tools.

use strict;
use warnings;

use Cwd qw(abs_path);
use Digest::SHA qw(sha1_hex);
use File::Copy qw(copy);
use File::Path qw(make_path);
use File::Temp qw(tempdir);
use FindBin;
use lib "$FindBin::Bin/../lib";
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

# A test run inside an agent must not inherit the outer shell's label: the MCP
# client name and the Coding privacy scope name the two runtimes here.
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
require "$root/lib/JawnOS/Domain/AgentTeams.pm";
require "$root/lib/JawnOS/Domain/ClaimMessages.pm";

my $tmp = tempdir(CLEANUP => 1);
my $repo = "$tmp/jawnos";
make_path("$repo/scripts", "$repo/lib/JawnOS/Domain");

sub put_file {
	my ($path, $content) = @_;
	open(my $fh, '>:raw', $path) or die "open $path: $!";
	print $fh $content;
	close $fh;
}

sub copy_exe {
	my ($src, $dst) = @_;
	copy($src, $dst) or die "copy $src -> $dst: $!";
	chmod(0755, $dst);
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
copy_exe("$root/scripts/agent_write_mcp.pl", "$repo/scripts/agent_write_mcp.pl");
copy_exe("$root/scripts/agent_claim.pl", "$repo/scripts/agent_claim.pl");
copy_exe("$root/scripts/agent_teams.pl", "$repo/scripts/agent_teams.pl");
for my $mod (qw(PrivacyFilter ClaimMessages AgentTeams)) {
	copy("$root/lib/JawnOS/Domain/$mod.pm", "$repo/lib/JawnOS/Domain/$mod.pm")
		or die "copy $mod: $!";
}
is(git_in($repo, 'init', '-q'), 0, 'temp repo initialised');
git_in($repo, 'config', 'user.email', 'email_test');
git_in($repo, 'config', 'user.name',  'team mixed test');
git_in($repo, 'checkout', '-q', '-b', 'working');
git_in($repo, 'add', '.');
is(git_in($repo, 'commit', '-q', '-m', 'seed'), 0, 'seed commit');
is(git_in($repo, 'worktree', 'add', '-q', "$repo/.worktrees/task", '-b', 'agent/task'), 0,
	'fixture worktree');
my $work = "$repo/.worktrees/task";
my $common = "$repo/.git";
my $JSON = JSON::PP->new->utf8;

# --- MCP session -------------------------------------------------------------
sub mcp_open {
	my ($cwd) = @_;
	my $old = Cwd::getcwd();
	chdir($cwd) or die "chdir $cwd: $!";
	my $in;
	my ($out, $err) = (gensym(), gensym());
	my $pid = open3($in, $out, $err, $^X, "$repo/scripts/agent_write_mcp.pl");
	chdir($old);
	binmode($in, ':raw');
	binmode($out, ':raw');
	binmode($err, ':raw');
	return { pid => $pid, in => $in, out => $out, err => $err, se => '', next_id => 1 };
}

sub mcp_send {
	my ($s, $req) = @_;
	my $line = $JSON->encode($req) . "\n";
	my $off = 0;
	while ($off < length $line) {
		my $n = syswrite($s->{in}, $line, length($line) - $off, $off);
		die "write mcp request: $!" unless defined $n && $n > 0;
		$off += $n;
	}
	my $buf = '';
	my $sel = IO::Select->new($s->{out}, $s->{err});
	while ($buf !~ /\n/) {
		my @ready = $sel->can_read(25);
		die 'timed out waiting for MCP response' unless @ready;
		for my $fh (@ready) {
			my $n = sysread($fh, my $chunk, 65536);
			if (!defined $n || $n == 0) { $sel->remove($fh); next; }
			if (fileno($fh) == fileno($s->{out})) { $buf .= $chunk; }
			else { $s->{se} .= $chunk; }
		}
	}
	return JSON::PP->new->utf8->decode($buf);
}

sub mcp_call {
	my ($s, $tool, $args) = @_;
	return mcp_send($s, {
		jsonrpc => '2.0', id => $s->{next_id}++, method => 'tools/call',
		params => { name => $tool, arguments => $args },
	});
}

sub mcp_text {
	my ($r) = @_;
	return (ref $r eq 'HASH' && ref $r->{result} eq 'HASH' && ref $r->{result}{content} eq 'ARRAY')
		? ($r->{result}{content}[0]{text} // '') : '';
}

# --- board helpers (the team CLI's own store, read in-process) ---------------
sub tload {
	my ($id) = @_;
	my ($r, $e) = subs::agent_team_load($common, $id);
	die 'team load ' . $id . ' failed: ' . ($e // '') if $e || !$r;
	return $r;
}

sub team_messages {
	my ($id) = @_;
	my @out;
	opendir(my $dh, "$common/agent-claims/messages") or return \@out;
	my @names = sort grep { /^\d+\.json$/ } readdir($dh);
	closedir $dh;
	for my $name (@names) {
		open(my $fh, '<:raw', "$common/agent-claims/messages/$name") or next;
		local $/;
		my $raw = <$fh> // '';
		close $fh;
		my $m = eval { JSON::PP->new->utf8->decode($raw) };
		next unless ref $m eq 'HASH';
		next unless ($m->{team_id} // '') eq $id;
		push @out, $m;
	}
	return \@out;
}

# --- the Coding runtime: its team verb through Manager::coding_execute -------
sub coding_act {
	my ($scope, $action) = @_;
	no warnings 'redefine';
	local *subs::coding_repo = sub { $work };
	local *Manager::coding_repo = sub { $work };
	return Manager::coding_execute(undef, { action => 'team', %$action }, {}, { privacy_scope => $scope });
}

my $mcp_scope     = 'mixed-mcp-1';
my $coding_scope  = 'mixed-coding-1';
my $coding_scope2 = 'mixed-coding-2';
my $reaper_scope  = 'mixed-reaper-1';
my $coding_agent  = "coding-agent/$coding_scope";
my $coding_agent2 = "coding-agent/$coding_scope2";

my $s = mcp_open($repo);
my $init = mcp_send($s, {
	jsonrpc => '2.0', id => $s->{next_id}++, method => 'initialize',
	params => {
		protocolVersion => '2024-11-05',
		clientInfo => { name => 'zed' },
		capabilities => {},
	},
});
is($init->{result}{serverInfo}{name} // '', 'jawnos-write', 'MCP session initialised as zed');

# --- 1. the Zed MCP member creates the team and leads it ---------------------
my $r = mcp_call($s, 'jawnos_team', {
	action => 'create', root_job => '00000258', task => 'agent-teams-mixed',
	worktree => 'task', scope => $mcp_scope,
});
my $t = mcp_text($r);
is($r->{result}{isError}, 0, 'MCP create succeeds') or diag($t);
like($t, qr/"ok":true/, 'MCP create returns an ok payload');
my ($tid) = ($t =~ /"id":"([^"]+)"/);
ok(defined $tid && length $tid, 'MCP create returns a team id') or diag($t);
my ($mcp_self) = ($t =~ /"leader":"([^"]+)"/);
is($mcp_self, "mcp:zed/$mcp_scope", 'the MCP thread is the leader identity');
is(tload($tid)->{leader}, $mcp_self, 'roster names the MCP leader');
ok(tload($tid)->{members}{$mcp_self}, 'the MCP member is rostered');

# --- 2. the MCP leader adds a Coding worker with the join piggyback ----------
$r = mcp_call($s, 'jawnos_team', {
	action => 'add', id => $tid, member => $coding_agent, role => 'worker',
	leader => $mcp_self, notify => 1, worktree => 'task', scope => $mcp_scope,
});
$t = mcp_text($r);
my $add_text = $t;
is($r->{result}{isError}, 0, 'MCP add of the Coding worker succeeds') or diag($t);
like($t, qr/\Q$coding_agent\E/, 'the add result names the Coding worker');
is(tload($tid)->{leader}, $mcp_self, 'the MCP member stays leader');
is(tload($tid)->{members}{$coding_agent}{role}, 'worker', 'the Coding worker is rostered as worker');
is(tload($tid)->{members}{$coding_agent}{status}, 'joined', 'the new Coding worker is rostered joined');

my $msgs = team_messages($tid);
my ($join) = grep { ($_->{type} // '') eq 'join' && ($_->{from} // '') eq $mcp_self } @$msgs;
ok($join, 'dynamic join posted a join note to the leader') or diag(join("\n", map { JSON::PP->new->canonical->encode($_) } @$msgs));
is($join->{priority}, 'high', 'join note is high priority');
is($join->{to}, 'leader', 'join note is addressed to the leader');
is_deeply($join->{to_agents}, [$mcp_self], 'the leader-address join note reaches the MCP leader itself');
like($join->{text}, qr/worker \Q$coding_agent\E joined/, 'join note names the Coding worker');
ok(subs::claim_message_is_piggyback($join), 'join note is a ClaimMessages piggyback');
ok(subs::claim_message_matches_agent($join, $mcp_self), 'piggyback matches the MCP leader');
ok(!subs::claim_message_matches_agent($join, $coding_agent), 'piggyback does not match the Coding worker');

# The join note created inside the add call piggybacks on that add result, once.
like($add_text, qr/\[claim board\] unread high-priority message:/, 'the join note piggybacks on the MCP add tool result');
like($add_text, qr/#\Q$join->{id}\E from \Q$mcp_self\E .*worker \Q$coding_agent\E joined/,
	'the piggyback names the join note');
my $dpath = "$common/agent-claims/delivered/" . sha1_hex($mcp_self) . '.json';
ok(-f $dpath, 'the delivered set records the piggybacked join note');

# The next MCP tool result does not repeat a delivered note.
$r = mcp_call($s, 'jawnos_team', { action => 'roster', id => $tid, worktree => 'task', scope => $mcp_scope });
$t = mcp_text($r);
is($r->{result}{isError}, 0, 'MCP roster succeeds after the join') or diag($t);
unlike($t, qr/worker \Q$coding_agent\E joined/, 'the join piggyback is delivered once, not again on the roster');

# --- 3. the MCP leader assigns a correlated slice to the Coding worker -------
$r = mcp_call($s, 'jawnos_team', {
	action => 'send', id => $tid, to => "team:$tid/$coding_agent",
	type => 'assign', priority => 'high', correlation_id => 'corr-mixed-1',
	text => 'wire the mixed runtime e2e', worktree => 'task', scope => $mcp_scope,
});
$t = mcp_text($r);
is($r->{result}{isError}, 0, 'MCP assign succeeds') or diag($t);
like($t, qr/corr-mixed-1/, 'assign carries the correlation id');
my $ro = tload($tid);
is($ro->{assignments}{'corr-mixed-1'}{state}, 'queued', 'mixed assignment queued');
is($ro->{assignments}{'corr-mixed-1'}{worker}, $coding_agent, 'assignment targets the Coding worker');
ok($ro->{assignments}{'corr-mixed-1'}{lease_until}, 'assignment carries a lease');
is($ro->{members}{$coding_agent}{status}, 'busy', 'Coding worker marked busy');

$msgs = team_messages($tid);
my ($assign) = grep { ($_->{type} // '') eq 'assign' && ($_->{correlation_id} // '') eq 'corr-mixed-1' } @$msgs;
ok($assign, 'the assign is on the shared board');
is_deeply($assign->{to_agents}, [$coding_agent], 'assign resolves to the Coding worker only');
ok(subs::claim_message_is_piggyback($assign), 'assign is a piggyback for the Coding runtime');

# --- 4. the Coding thread receives, acks and results the slice ----------------
my $cout = coding_act($coding_scope, { do => 'receive', id => $tid });
like($cout, qr/corr-mixed-1/, 'Coding team receive sees the assign') or diag($cout);
like($cout, qr/"type":"assign"/, 'Coding receive returns the assign type');

$cout = coding_act($coding_scope, { do => 'ack', id => $tid, correlation_id => 'corr-mixed-1' });
like($cout, qr/"ok":true/, 'Coding team ack succeeds') or diag($cout);
like($cout, qr/"type":"ack"/, 'Coding ack posts an ack message');
is(tload($tid)->{assignments}{'corr-mixed-1'}{state}, 'acked',
	'assignment queued -> acked across runtimes');

$cout = coding_act($coding_scope, {
	do => 'result', id => $tid, correlation_id => 'corr-mixed-1',
	text => 'mixed runtime slice wired',
});
like($cout, qr/"ok":true/, 'Coding team result succeeds') or diag($cout);
like($cout, qr/mixed runtime slice wired/, 'Coding result keeps the text');
$ro = tload($tid);
is($ro->{assignments}{'corr-mixed-1'}{state}, 'replied', 'assignment acked -> replied');
$msgs = team_messages($tid);
my ($result_msg) = grep { ($_->{type} // '') eq 'result' && ($_->{correlation_id} // '') eq 'corr-mixed-1' } @$msgs;
ok($result_msg, 'the result is on the shared board');
is($ro->{assignments}{'corr-mixed-1'}{result_message_id}, $result_msg->{id}, 'result linked on the assignment');
is_deeply($result_msg->{to_agents}, [$mcp_self], 'the Coding result routes to the MCP leader');
is($ro->{members}{$coding_agent}{status}, 'done', 'Coding worker done after the result');

# --- 5. the MCP leader collects the ack + result from the Coding runtime ------
$r = mcp_call($s, 'jawnos_team', { action => 'receive', id => $tid, worktree => 'task', scope => $mcp_scope });
$t = mcp_text($r);
is($r->{result}{isError}, 0, 'MCP leader receive succeeds') or diag($t);
like($t, qr/"type":"ack"/, 'the MCP leader collects the ack from the Coding worker');
like($t, qr/"type":"result"/, 'the MCP leader collects the result from the Coding worker');
like($t, qr/corr-mixed-1/, 'the collected replies carry the correlation');
like($t, qr/mixed runtime slice wired/, 'the result text reaches the MCP leader');

# --- 6. a second Coding worker is lost, reaped and requeued across runtimes ---
$r = mcp_call($s, 'jawnos_team', {
	action => 'add', id => $tid, member => $coding_agent2, role => 'worker',
	worktree => 'task', scope => $mcp_scope,
});
$t = mcp_text($r);
is($r->{result}{isError}, 0, 'MCP adds a second Coding worker') or diag($t);
$r = mcp_call($s, 'jawnos_team', {
	action => 'send', id => $tid, to => "team:$tid/$coding_agent2",
	type => 'assign', priority => 'high', correlation_id => 'corr-mixed-2',
	text => 'slice lost in the Coding runtime', worktree => 'task', scope => $mcp_scope,
});
$t = mcp_text($r);
is($r->{result}{isError}, 0, 'MCP assign to the second Coding worker succeeds') or diag($t);
like($t, qr/corr-mixed-2/, 'second assign carries its correlation');

# Expire the Coding worker's lease on the roster (the seam t/2124/t/2149 use).
my ($rr, $re) = subs::agent_team_load($common, $tid);
$rr->{assignments}{'corr-mixed-2'}{lease_until} = time() - 30;
subs::agent_team_save($common, $rr);
cmp_ok(tload($tid)->{assignments}{'corr-mixed-2'}{lease_until}, '<', time(),
	'second Coding worker lease is expired');

# The Coding runtime reaps through its team verb (a separate Coding thread id).
$cout = coding_act($reaper_scope, { do => 'reap', id => $tid });
like($cout, qr/"ok":true/, 'Coding team reap succeeds') or diag($cout);
like($cout, qr/corr-mixed-2/, 'the reap reports the lost Coding slice');
$ro = tload($tid);
is($ro->{assignments}{'corr-mixed-2'}{state}, 'queued', 'lost Coding slice requeued');
cmp_ok($ro->{assignments}{'corr-mixed-2'}{attempts}, '>=', 2, 'requeue bumped attempts');
ok(!$ro->{assignments}{'corr-mixed-2'}{lease_until}, 'requeued slice has no active lease');
is($ro->{members}{$coding_agent2}{status}, 'lost', 'second Coding worker marked lost');
$msgs = team_messages($tid);
my ($lost) = grep { ($_->{type} // '') eq 'error' && ($_->{correlation_id} // '') eq 'corr-mixed-2' } @$msgs;
ok($lost, 'reap posted one lost-worker note');
is_deeply($lost->{to_agents}, [$mcp_self], 'lost-worker note routes to the MCP leader');
ok(subs::claim_message_is_piggyback($lost), 'lost-worker note is a piggyback');

# The MCP leader's next tool result carries the lost-worker note once.
$r = mcp_call($s, 'jawnos_team', { action => 'roster', id => $tid, worktree => 'task', scope => $mcp_scope });
$t = mcp_text($r);
like($t, qr/\[claim board\] unread high-priority message:/, 'the lost-worker note piggybacks on the MCP tool result');
like($t, qr/#\Q$lost->{id}\E from coding-agent\/\Q$reaper_scope\E .*worker \Q$coding_agent2\E lost after lease expiry; slice corr-mixed-2 requeued/,
	'the piggyback names the lost Coding worker and requeued slice');
$r = mcp_call($s, 'jawnos_team', { action => 'roster', id => $tid, worktree => 'task', scope => $mcp_scope });
$t = mcp_text($r);
unlike($t, qr/lost after lease expiry; slice corr-mixed-2 requeued/,
	'the lost-worker piggyback is delivered once');

# --- 7. the finished Coding worker closes gracefully --------------------------
$cout = coding_act($coding_scope, {
	do => 'close', id => $tid, text => 'standing down after the mixed slice',
});
like($cout, qr/"ok":true/, 'Coding team close succeeds') or diag($cout);
like($cout, qr/standing down after the mixed slice/, 'close keeps the shutdown text');
$msgs = team_messages($tid);
my ($shutdown) = grep { ($_->{type} // '') eq 'shutdown' && ($_->{from} // '') eq $coding_agent } @$msgs;
ok($shutdown, 'the Coding shutdown is on the shared board');
is_deeply($shutdown->{to_agents}, [$mcp_self], 'shutdown routes to the MCP leader');
$r = mcp_call($s, 'jawnos_team', { action => 'receive', id => $tid, worktree => 'task', scope => $mcp_scope });
$t = mcp_text($r);
like($t, qr/"type":"shutdown"/, 'the MCP leader receives the Coding shutdown');
like($t, qr/standing down after the mixed slice/, 'shutdown text reaches the MCP leader');

close $s->{in};
waitpid($s->{pid}, 0);
is($? >> 8, 0, 'mixed MCP session exits 0') or diag('stderr: ' . ($s->{se} // ''));

done_testing;
