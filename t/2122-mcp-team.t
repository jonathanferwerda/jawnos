#!/usr/bin/perl
# tests-for: scripts/agent_write_mcp.pl scripts/agent_teams.pl lib/JawnOS/Domain/AgentTeams.pm docs/agent-write-mcp.md
# covers:    jawnos_team MCP tool - tools/list, create, roster, add and list through
#            the shared agent-team board in a temp git worktree; the Zed MCP runtime
#            wraps scripts/agent_teams.pl with the thread identity, like jawnos_jobs.

use strict;
use warnings;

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

sub copy_exe {
	my ($src, $dst) = @_;
	copy($src, $dst) or die "copy $src -> $dst: $!";
	chmod(0755, $dst);
}
copy_exe("$root/scripts/agent_write_mcp.pl", "$repo/scripts/agent_write_mcp.pl");
copy_exe("$root/scripts/agent_claim.pl", "$repo/scripts/agent_claim.pl");
copy_exe("$root/scripts/agent_teams.pl", "$repo/scripts/agent_teams.pl");
copy("$root/lib/JawnOS/Domain/PrivacyFilter.pm", "$repo/lib/JawnOS/Domain/PrivacyFilter.pm")
	or die "copy PrivacyFilter.pm: $!";
copy("$root/lib/JawnOS/Domain/ClaimMessages.pm", "$repo/lib/JawnOS/Domain/ClaimMessages.pm")
	or die "copy ClaimMessages.pm: $!";
copy("$root/lib/JawnOS/Domain/McpSurvey.pm", "$repo/lib/JawnOS/Domain/McpSurvey.pm")
	or die "copy McpSurvey.pm: $!";
copy("$root/lib/JawnOS/Domain/Loiter.pm", "$repo/lib/JawnOS/Domain/Loiter.pm")
	or die "copy Loiter.pm: $!";
copy("$root/lib/JawnOS/Domain/AgentTeams.pm", "$repo/lib/JawnOS/Domain/AgentTeams.pm")
	or die "copy AgentTeams.pm: $!";
copy("$root/lib/JawnOS/Domain/AgentTeamsFeedback.pm", "$repo/lib/JawnOS/Domain/AgentTeamsFeedback.pm")
	or die "copy AgentTeamsFeedback.pm: $!";
copy("$root/lib/JawnOS/Domain/AgentTeamsAssign.pm", "$repo/lib/JawnOS/Domain/AgentTeamsAssign.pm")
	or die "copy AgentTeamsAssign.pm: $!";
copy("$root/lib/JawnOS/Domain/AgentNames.pm", "$repo/lib/JawnOS/Domain/AgentNames.pm")
	or die "copy AgentNames.pm: $!";
copy("$root/lib/JawnOS/Domain/Peasantry.pm", "$repo/lib/JawnOS/Domain/Peasantry.pm")
	or die "copy Peasantry.pm: $!";
copy_exe("$root/scripts/agent_jobs.pl", "$repo/scripts/agent_jobs.pl");

is(git_in($repo, 'init', '-q'), 0, 'temp repo initialised');
git_in($repo, 'config', 'user.email', 'team-mcp@example.test');
git_in($repo, 'config', 'user.name',  'team mcp test');
git_in($repo, 'checkout', '-q', '-b', 'working');
git_in($repo, 'add', '.');
is(git_in($repo, 'commit', '-q', '-m', 'seed'), 0, 'seed commit');
is(git_in($repo, 'worktree', 'add', '-q', "$repo/.worktrees/task", '-b', 'agent/task'), 0, 'fixture worktree');

my $JSON = JSON::PP->new->utf8;

sub mcp_line {
	return JSON::PP->new->utf8->encode($_[0]) . "\n";
}

sub run_mcp_steps {
	my ($cwd, $env, @requests) = @_;
	$env = {} unless ref $env eq 'HASH';
	my %want = (
		JAWNOS_MCP_LOG_OFF => '1',
		JAWNOS_WHERE_DB => undef,
	);
	$want{$_} = $env->{$_} for keys %{$env};
	my @saved;
	for my $k (keys %want) {
		push @saved, [ $k, defined $ENV{$k} ? $ENV{$k} : undef ];
		if (defined $want{$k}) { $ENV{$k} = $want{$k} }
		else { delete $ENV{$k} }
	}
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
				if (fileno($fh) == fileno($out)) { $buf .= $chunk; }
				else { $se .= $chunk; }
			}
		}
		my $msg = eval { JSON::PP->new->utf8->decode($buf) };
		push @msgs, defined $msg ? $msg : { parse_error => $@ };
	}
	close $in;
	waitpid($pid, 0);
	for my $s (@saved) {
		if (defined $s->[1]) { $ENV{$s->[0]} = $s->[1] }
		else { delete $ENV{$s->[0]} }
	}
	return ($? >> 8, \@msgs, $se);
}

sub call {
	my ($id, $name, $args) = @_;
	return {
		jsonrpc => '2.0', id => $id, method => 'tools/call',
		params => { name => $name, arguments => $args },
	};
}

sub text { my ($m) = @_; return $m && $m->{result}{content}[0]{text} // '' }

require "$root/lib/JawnOS/Domain/AgentTeams.pm";
my @name_pool = subs::agent_team_name_pool();

my ($code, $msgs, $err) = run_mcp_steps($repo, {},
	{ jsonrpc => '2.0', id => 1, method => 'tools/list' },
	call(2, 'jawnos_team', {
		action => 'create', id => '00000001', leader => 'lead-1', root_job => '00000031',
		worktree => 'task', scope => 'teamscope01',
	}),
	call(3, 'jawnos_team', {
		action => 'roster', id => '00000001', worktree => 'task', scope => 'teamscope01',
	}),
	call(4, 'jawnos_team', {
		action => 'add', id => '00000001', member => 'worker-1', role => 'worker',
		worktree => 'task', scope => 'teamscope01',
	}),
	call(5, 'jawnos_team', {
		action => 'list', worktree => 'task', scope => 'teamscope01',
	}),
	call(6, 'jawnos_team', {
		action => 'create', id => 'web', leader => 'lead-web',
		worktree => 'task', scope => 'teamscope01',
	}),
	call(7, 'jawnos_team', {
		action => 'create', id => 'web', leader => 'other', if_missing => 1,
		worktree => 'task', scope => 'teamscope01',
	}),
	call(8, 'jawnos_team', {
		action => 'join', id => 'web', agent => 'helper-mcp',
		worktree => 'task', scope => 'teamscope01',
	}),
	call(9, 'jawnos_team', {
		action => 'wait', id => 'web', agent => 'lead-web', joins => 1, wait => 1,
		worktree => 'task', scope => 'teamscope01',
	}),
	call(10, 'jawnos_team', {
		action => 'feedback', op => 'add', id => 'web', kind => 'suggestion',
		text => 'leases should default to ten minutes',
		worktree => 'task', scope => 'teamscope01',
	}),
	call(11, 'jawnos_team', {
		action => 'feedback', op => 'list', id => 'web', kind => 'suggestion',
		worktree => 'task', scope => 'teamscope01',
	}),
	call(12, 'jawnos_team', {
		action => 'feedback', op => 'status', feedback_id => '00000001',
		status => 'addressed', worktree => 'task', scope => 'teamscope01',
	}),
	call(13, 'jawnos_team', {
		action => 'feedback', op => 'add', id => 'web', kind => 'suggestion',
		text => 'Second recommendation for promotion',
		worktree => 'task', scope => 'teamscope01',
	}),
	call(14, 'jawnos_team', {
		action => 'feedback', op => 'promote', feedback_id => '00000002', queue => 1,
		worktree => 'task', scope => 'teamscope01',
	}),
	call(15, 'jawnos_team', {
		action => 'feedback', op => 'list', status => 'addressed',
		worktree => 'task', scope => 'teamscope01',
	}),
	call(16, 'jawnos_team', {
		action => 'leader', id => 'web',
		worktree => 'task', scope => 'teamscope01',
	}),
	call(17, 'jawnos_team', {
		action => 'peasant', op => 'register', member => 'pool-worker',
		worktree => 'task', scope => 'teamscope01',
	}),
	call(18, 'jawnos_team', {
		action => 'peasant', op => 'return',
		worktree => 'task', scope => 'teamscope01',
	}),
	call(19, 'jawnos_team', {
		action => 'peasant', op => 'remove',
		worktree => 'task', scope => 'teamscope01',
	}),
	call(20, 'jawnos_team', {
		action => 'peasant', op => 'return', agent => 'pool-worker',
		worktree => 'task', scope => 'teamscope01',
	}),
	call(21, 'jawnos_team', {
		action => 'peasant', op => 'register', member => 'pool-worker2',
		worktree => 'task', scope => 'teamscope01',
	}),
	call(22, 'jawnos_team', {
		action => 'peasant', op => 'return', member => 'pool-worker2',
		worktree => 'task', scope => 'teamscope01',
	}),
);

is($code, 0, 'team MCP session exits 0') or diag("stderr: $err");
my @tools = map { $_->{name} } @{ $msgs->[0]{result}{tools} // [] };
ok((grep { $_ eq 'jawnos_team' } @tools), 'tools/list offers jawnos_team');

my $create_text = $msgs->[1]{result}{content}[0]{text} // '';
is($msgs->[1]{result}{isError}, 0, 'create succeeds through MCP') or diag($create_text);
like($create_text, qr/"ok":true/, 'create returns a JSON ok payload');
my ($tid) = ($create_text =~ /"id":"([^"]+)"/);
ok(defined $tid && length $tid, 'create returns a team id') or diag($create_text);
is($tid, '00000001', 'create with an explicit id uses that id');
like($create_text, qr/lead-1/, 'create records the leader');

my $roster = $msgs->[2]{result}{content}[0]{text} // '';
is($msgs->[2]{result}{isError}, 0, 'roster succeeds');
like($roster, qr/lead-1/, 'roster shows the leader');

my $add = $msgs->[3]{result}{content}[0]{text} // '';
is($msgs->[3]{result}{isError}, 0, 'add member succeeds through MCP') or diag($add);
like($add, qr/worker-1/, 'add names the new worker');

my $list = $msgs->[4]{result}{content}[0]{text} // '';
is($msgs->[4]{result}{isError}, 0, 'list succeeds');
like($list, qr/\Q$tid\E/, 'list shows the team');

my $named = $msgs->[5]{result}{content}[0]{text} // '';
is($msgs->[5]{result}{isError}, 0, 'named create succeeds through MCP') or diag($named);
like($named, qr/"id":"web"/, 'create uses the explicit team id');
like($named, qr/"created":1/, 'named create reports created=1');
my $reuse = $msgs->[6]{result}{content}[0]{text} // '';
is($msgs->[6]{result}{isError}, 0, 'create if_missing succeeds through MCP') or diag($reuse);
like($reuse, qr/"existing":1/, 'if_missing reports the existing team');
like($reuse, qr/"leader":"lead-web"/, 'if_missing keeps the existing leader');
my $join = $msgs->[7]{result}{content}[0]{text} // '';
is($msgs->[7]{result}{isError}, 0, 'join succeeds through MCP') or diag($join);
like($join, qr/"member":"helper-mcp"/, 'join adds the acting agent');
like($join, qr/"type":"join"/, 'join posts a join note');
my $wj = $msgs->[8]{result}{content}[0]{text} // '';
is($msgs->[8]{result}{isError}, 0, 'wait --joins succeeds through MCP') or diag($wj);
like($wj, qr/"ready":true/, 'wait --joins reports ready');
like($wj, qr/"joined":1/, 'wait --joins counts the helper');
my $fb_add = $msgs->[9]{result}{content}[0]{text} // '';
is($msgs->[9]{result}{isError}, 0, 'feedback add succeeds through MCP') or diag($fb_add);
like($fb_add, qr/"kind":"suggestion"/, 'feedback add records the kind');
like($fb_add, qr/"team":"web"/, 'feedback add records the team');
like($fb_add, qr/"from":"[^"]*teamscope01"/, 'feedback add attributes the MCP thread');
my $fb_list = $msgs->[10]{result}{content}[0]{text} // '';
is($msgs->[10]{result}{isError}, 0, 'feedback list succeeds through MCP') or diag($fb_list);
like($fb_list, qr/leases should default to ten minutes/, 'feedback list returns the recommendation');
like($fb_list, qr/"count":1/, 'feedback list reports the count');
my $fb_status = $msgs->[11]{result}{content}[0]{text} // '';
is($msgs->[11]{result}{isError}, 0, 'feedback status succeeds through MCP') or diag($fb_status);
like($fb_status, qr/"status":"addressed"/, 'feedback status saves addressed');
like($fb_status, qr/"id":"00000001"/, 'feedback status names the record');
my $fb_add2 = $msgs->[12]{result}{content}[0]{text} // '';
is($msgs->[12]{result}{isError}, 0, 'second feedback add succeeds through MCP') or diag($fb_add2);
like($fb_add2, qr/"id":"00000002"/, 'second feedback gets the next id');
my $fb_promote = $msgs->[13]{result}{content}[0]{text} // '';
is($msgs->[13]{result}{isError}, 0, 'feedback promote succeeds through MCP') or diag($fb_promote);
like($fb_promote, qr/"created":1/, 'feedback promote reports created=1');
like($fb_promote, qr/"job":"00000001"/, 'feedback promote returns the new board job id');
like($fb_promote, qr/"status":"addressed"/, 'feedback promote marks the record addressed');
ok(-f "$repo/.git/agent-claims/jobs/00000001.json", 'the promoted feedback job is on the shared temp board');
like($fb_promote, qr/"queued":1/, 'feedback promote queues the job on the feedback team');
like($fb_promote, qr/"queue_team":"web"/, 'feedback promote names the queued team');
my $web_roster = eval { $JSON->decode(read_raw("$repo/.git/agent-claims/teams/web.json")) } || {};
my @web_q = grep { ($_->{job} // '') eq '00000001' } @{ $web_roster->{queue} || [] };
is(scalar @web_q, 1, 'the promoted job is queued on the team roster');
my $fb_list2 = $msgs->[14]{result}{content}[0]{text} // '';
is($msgs->[14]{result}{isError}, 0, 'addressed feedback list succeeds through MCP') or diag($fb_list2);
like($fb_list2, qr/"count":2/, 'the addressed filter finds both triaged records');
like($fb_list2, qr/Second recommendation for promotion/, 'the list includes the promoted recommendation');
my $lead_self = $msgs->[15]{result}{content}[0]{text} // '';
is($msgs->[15]{result}{isError}, 0, 'leader without member succeeds through MCP') or diag($lead_self);
like($lead_self, qr/"leader":"[^"]*teamscope01"/, 'leader without member takes the lead as the MCP thread');
my $preg = $msgs->[16]{result}{content}[0]{text} // '';
is($msgs->[16]{result}{isError}, 0, 'peasant register through MCP succeeds') or diag($preg);
like($preg, qr/"status":"idle"/, 'peasant register parks the worker idle');
my $pret_self = $msgs->[17]{error}{message} // '';
ok(defined $msgs->[17]{error}, 'member-less peasant return by a leader is refused');
like($pret_self, qr/peasant return wants member/, 'return refusal asks for a member');
my $prem_self = $msgs->[18]{error}{message} // '';
ok(defined $msgs->[18]{error}, 'member-less peasant remove by a leader is refused');
like($prem_self, qr/peasant remove wants member/, 'remove refusal asks for a member');
my $pret_self_ok = $msgs->[19]{result}{content}[0]{text} // '';
is($msgs->[19]{result}{isError}, 0, 'a peasant may return itself') or diag($pret_self_ok);
like($pret_self_ok, qr/"agent":"pool-worker"/, 'self-return returns the worker to the pool');
like($pret_self_ok, qr/"status":"idle"/, 'self-returned worker is idle');
my $prem_named = $msgs->[21]{result}{content}[0]{text} // '';
is($msgs->[21]{result}{isError}, 0, 'peasant return with an explicit member succeeds') or diag($prem_named);
like($prem_named, qr/"agent":"pool-worker2"/, 'named return returns the worker to the pool');
like($prem_named, qr/"status":"idle"/, 'named return marks the worker idle');

my @team_files = glob("$repo/.git/agent-claims/teams/*.json");
ok(@team_files >= 1, 'team roster persisted to the shared temp board');

# An MCP create without an id names the team in the pool and returns a few
# shuffled alternative names.
my ($acode, $amsgs, $aerr) = run_mcp_steps($repo, {},
	call(1, 'jawnos_team', {
		action => 'create', leader => 'lead-auto', task => 'mcp-auto-name-demo',
		worktree => 'task', scope => 'teamscope01',
	}),
);
is($acode, 0, 'auto-named team MCP session exits 0') or diag("stderr: $aerr");
my $auto_text = text($amsgs->[0]);
is($amsgs->[0]{result}{isError}, 0, 'MCP create without an id succeeds') or diag($auto_text);
my ($auto_id) = $auto_text =~ /"team":\{.*?"id":"([^"]+)"/;
$auto_id = '' unless defined $auto_id;
ok(length $auto_id, 'MCP create without an id returns a team name') or diag($auto_text);
unlike($auto_id, qr/^\d+$/, 'the auto-named MCP team id is a name, not a number');
ok((grep { $_ eq $auto_id } @name_pool), 'the auto-named MCP team id comes from the 200-name pool');
my ($auto_alts_txt) = $auto_text =~ /"alternatives":\[([^\]]*)\]/;
my @auto_alts = ($auto_alts_txt // '') =~ /"([^"]+)"/g;
is(scalar(@auto_alts), 3, 'MCP create returns only three alternative names');
is(scalar(keys %{ { map { lc($_) => 1 } @auto_alts } }), 3, 'the MCP alternative names are distinct');
ok(!(grep { lc($_) eq lc($auto_id) } @auto_alts), 'the MCP alternatives exclude the chosen id');
ok((grep { $_ eq ($auto_alts[0] // '') } @name_pool), 'the MCP alternatives come from the 200-name pool');

my ($team_tool) = grep { ($_->{name} // '') eq 'jawnos_team' } @{ $msgs->[0]{result}{tools} || [] };
my $action_enum = $team_tool->{inputSchema}{properties}{action}{enum} || [];
ok((grep { $_ eq 'reap' } @$action_enum), 'the schema offers the reap action');
ok((grep { $_ eq 'join' } @$action_enum), 'the schema offers the join action');
ok(exists $team_tool->{inputSchema}{properties}{joins}, 'the schema offers joins');
ok(exists $team_tool->{inputSchema}{properties}{if_missing}, 'the schema offers if_missing');
ok((grep { $_ eq 'feedback' } @$action_enum), 'the schema offers the feedback action');
ok(exists $team_tool->{inputSchema}{properties}{kind}, 'the schema offers kind for feedback');
ok(exists $team_tool->{inputSchema}{properties}{limit}, 'the schema offers limit for feedback list');
ok(exists $team_tool->{inputSchema}{properties}{feedback_id}, 'the schema offers feedback_id for feedback status/promote');
ok(exists $team_tool->{inputSchema}{properties}{job}, 'the schema offers job for feedback status');
ok(exists $team_tool->{inputSchema}{properties}{queue}, 'the schema offers queue for feedback promote');
like($team_tool->{description} // '', qr/agent_teams\.pl/, 'the description names the team CLI');

# --- a team wait is exempt from the survey budget and the repeat breaker ----
my $WS = 'waitscope0001';
my ($wcode, $wmsgs, $werr) = run_mcp_steps($repo,
	{
		JAWNOS_MCP_SURVEY_TURNS_SOFT => '2',
		JAWNOS_MCP_SURVEY_TURNS_HARD => '3',
		JAWNOS_MCP_SURVEY_TURN_GAP => '0',
	},
	call(1, 'jawnos_privacy_scope', { id => $WS }),
	call(2, 'jawnos_read', { path => 'README', offset => 1, limit => 1, scope => $WS }),
	call(3, 'jawnos_read', { path => 'README', offset => 1, limit => 2, scope => $WS }),
	call(4, 'jawnos_read', { path => 'README', offset => 1, limit => 3, scope => $WS }),
	call(5, 'jawnos_team', { action => 'wait', id => 'web', agent => 'lead-web', wait => 1, worktree => 'task', scope => $WS }),
	call(6, 'jawnos_team', { action => 'wait', id => 'web', agent => 'lead-web', wait => 1, worktree => 'task', scope => $WS }),
	call(7, 'jawnos_team', { action => 'wait', id => 'web', agent => 'lead-web', wait => 1, worktree => 'task', scope => $WS }),
	call(8, 'jawnos_read', { path => 'README', offset => 1, limit => 4, scope => $WS }),
);
is($wcode, 0, 'team wait survey session exits 0') or diag("stderr: $werr");
like(text($wmsgs->[3]), qr/Survey budget spent: 3 turns/, 'three reads spend the three-turn survey budget');
for my $i (4, 5, 6) {
	my $t = text($wmsgs->[$i]);
	unlike($t, qr/\Arefused:/, 'a team wait is not refused after the survey is spent');
	like($t, qr/"messages"/, 'the wait still answers the team mailbox');
	unlike($t, qr/\ASurvey/, 'the exempt wait answer carries no survey line');
}
unlike(text($wmsgs->[6]), qr/already answered/, 'repeated identical team waits are not refused as repeats');
like(text($wmsgs->[7]), qr/\Arefused: survey budget spent/,
	'the next read is still refused - a team wait neither resets nor spends the survey');


# --- a tool pulse renews the agent's active team assignment lease -------------
my $PS = 'pulsescope001';
my ($pscode, $psmsgs, $pserr) = run_mcp_steps($repo, {},
	call(1, 'jawnos_team', { action => 'create', id => 'pulseteam', task => 'pulse', scope => $PS }),
);
is($pscode, 0, 'pulse identity session exits 0') or diag("stderr: $pserr");
my ($pagent) = text($psmsgs->[0]) =~ /"leader"\s*:\s*"([^"]+)"/;
$pagent = '' unless defined $pagent;
ok(length $pagent, 'the MCP team create reports the acting agent as leader') or diag(text($psmsgs->[0]));
my $pcommon = "$repo/.git";
subs::agent_team_add_member($pcommon, 'pulseteam', 'lead-pulse', role => 'worker');
my ($pa2, $pae2) = subs::agent_team_send($pcommon, 'pulseteam', 'lead-pulse', "team:pulseteam/$pagent",
	'pulse job', type => 'assign', priority => 'high');
ok(!$pae2 && $pa2->{correlation_id}, 'pulse assignment sent') or diag("pae2=$pae2");
my $pcorr = $pa2->{correlation_id};
my ($pr0, $pre0) = subs::agent_team_load($pcommon, 'pulseteam');
$pr0->{assignments}{$pcorr}{lease_until} = time() - 10;
$pr0->{members}{$pagent}{last_seen} = time() - 500;
subs::agent_team_save($pcommon, $pr0);
my ($pcode2, $pmsgs2, $perr2) = run_mcp_steps($repo, {},
	call(1, 'jawnos_claims', { action => 'list', scope => $PS }),
);
is($pcode2, 0, 'pulse tool call session exits 0') or diag("stderr: $perr2");
my ($pr1, $pre1) = subs::agent_team_load($pcommon, 'pulseteam');
cmp_ok($pr1->{assignments}{$pcorr}{lease_until}, '>', time(), 'an MCP tool pulse renews the active assignment lease');
ok($pr1->{members}{$pagent}{last_seen} >= time() - 2, 'and refreshes the member last_seen');

# --- a loiter pauses the agent's active assignment lease ----------------------
my $LS = 'loiterleasestop1';
my ($lcode, $lmsgs, $lerr) = run_mcp_steps($repo, {},
	call(1, 'jawnos_team', { action => 'create', id => 'loiterteam', task => 'loiter-lease', scope => $LS }),
);
is($lcode, 0, 'loiter lease session exits 0') or diag("stderr: $lerr");
my ($lagent) = text($lmsgs->[0]) =~ /"leader"\s*:\s*"([^"]+)"/;
$lagent = '' unless defined $lagent;
ok(length $lagent, 'the loiter team leader is the acting agent') or diag(text($lmsgs->[0]));
subs::agent_team_add_member($pcommon, 'loiterteam', 'lead-loiter', role => 'worker');
my ($la, $lae) = subs::agent_team_send($pcommon, 'loiterteam', 'lead-loiter', "team:loiterteam/$lagent",
	'loiter job', type => 'assign', priority => 'normal');
ok(!$lae && $la->{correlation_id}, 'loiter assignment sent') or diag("lae=$lae");
my $lcorr = $la->{correlation_id};
my ($lr0) = subs::agent_team_load($pcommon, 'loiterteam');
$lr0->{assignments}{$lcorr}{lease_until} = time() + 5;
subs::agent_team_save($pcommon, $lr0);
my $obs_file = "$tmp/loiter_pause_obs.txt";
my $obs_pid = fork();
if (defined $obs_pid && $obs_pid == 0) {
	select(undef, undef, undef, 1.0);
	my ($orr) = subs::agent_team_load($pcommon, 'loiterteam');
	open(my $of, '>', $obs_file);
	print $of (defined $orr->{assignments}{$lcorr}{lease_paused_at} ? $orr->{assignments}{$lcorr}{lease_paused_at} : 'none');
	close $of;
	exit 0;
}
my ($l2code, $l2msgs, $l2err) = run_mcp_steps($repo, { JAWNOS_MCP_KEEP_WARM_SECONDS => '0' },
	call(1, 'jawnos_loiter', { for => 'time', seconds => 2, timeout => 6, scope => $LS }),
);
waitpid($obs_pid, 0) if defined $obs_pid && $obs_pid > 0;
is($l2code, 0, 'loiter session exits 0') or diag("stderr: $l2err");
like(text($l2msgs->[0]), qr/loiter: time reached/, 'the loiter completes');
my $obs = '';
if (-f $obs_file && open(my $ofh, '<', $obs_file)) { local $/; $obs = <$ofh>; close $ofh; }
like($obs // '', qr/^\d+$/, 'the assignment lease is marked paused while the loiter runs') or diag("obs=$obs");
my ($lr1) = subs::agent_team_load($pcommon, 'loiterteam');
ok(!defined $lr1->{assignments}{$lcorr}{lease_paused_at}, 'the lease pause is cleared after the loiter');
cmp_ok($lr1->{assignments}{$lcorr}{lease_until}, '>', time() + 200, 'the lease resumed with its remaining time, not run down');

done_testing;
