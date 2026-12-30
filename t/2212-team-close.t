# tests-for: lib/JawnOS/Domain/AgentTeams.pm lib/JawnOS/Domain/AgentTeamsClose.pm scripts/agent_teams.pl lib/JawnOS/Domain/Loader.pm lib/JawnOS/Controller/manager_intelligence.pm lib/JawnOS/Routes/manager_intelligence.pm templates/apps/intelligence/claim_board.html.ep public/js/manager/ide_agent.js public/js/manager/dialog.js perl/help/topics_apps.pl docs/agent-teams.md
# covers:    Peasantry S14 (board job 00000377, roadmap 00000373): closing a team
#            marks every member done, terminates queued/acked assignments without
#            requeue, sends the shutdown note and releases each member's active
#            claim on the shared claim board.
#
# suite: fresh-perl
# The close pass takes the shared board lock and spawns the CLI; run in a clean
# interpreter (same reason as t/2124-agent-teams-wake.t).

use strict;
use warnings;
use utf8;

use FindBin;
use lib "$FindBin::Bin/../lib";
use Cwd qw(abs_path);
use File::Path qw(make_path);
use File::Slurp qw(read_file);
use File::Temp qw(tempdir);
use IPC::Open3 qw(open3);
use JSON::PP ();
use Symbol qw(gensym);
use Test::More;

my $root = abs_path("$FindBin::Bin/..");
chdir $root or die "cannot chdir to $root: $!";
require "$root/lib/JawnOS/Domain/AgentTeams.pm";
require "$root/lib/JawnOS/Domain/AgentTeamsClose.pm";
require "$root/lib/JawnOS/Domain/ClaimMessages.pm";

my $JSON = JSON::PP->new->utf8->canonical;
my $common = tempdir(CLEANUP => 1);
make_path("$common/agent-claims");

sub roster_of {
	my ($id) = @_;
	my ($r, $e) = subs::agent_team_load($common, $id);
	die "load failed: $e" if $e || !$r;
	return $r;
}

sub write_claim {
	my ($id, $agent, $task) = @_;
	my $path = "$common/agent-claims/$id.json";
	open(my $fh, '>:raw', $path) or die "cannot write $path: $!";
	print $fh $JSON->encode({ id => $id, agent => $agent, task => $task, updated => time(), worktree => '/tmp/not-a-worktree' });
	close $fh;
	return $path;
}

sub run_cli {
	my (@args) = @_;
	local $ENV{'AGENT_TEAMS_COMMON'} = $common;
	my $err = gensym;
	my ($in, $out);
	my $pid = eval { open3($in, $out, $err, $^X, '-Ilib', "$root/scripts/agent_teams.pl", @args) };
	return (-1, undef, 'open3 failed: ' . $@) unless $pid;
	close $in;
	local $/;
	my $stdout = <$out> // '';
	my $stderr = <$err> // '';
	close $out;
	close $err;
	waitpid($pid, 0);
	my $rc = $? >> 8;
	my $data = eval { $JSON->decode($stdout) };
	return ($rc, $data, $stderr);
}

# ---- domain: team with a queued assignment and member claims ----------------
my ($t, $te) = subs::agent_team_create($common, id => 'web1', leader => 'lead-close');
ok(ref $t eq 'HASH' && !$te, 'team web1 created') or diag($te // '');
subs::agent_team_add_member($common, 'web1', 'worker-close', role => 'worker');
subs::agent_team_add_member($common, 'web1', 'worker-idle', role => 'worker');

my ($a, $ae) = subs::agent_team_send($common, 'web1', 'lead-close', 'team:web1/worker-close',
	'do the close slice', type => 'assign', priority => 'high');
ok(!$ae && $a, 'assignment sent') or diag($ae // '');
my $corr = $a->{'correlation_id'};
ok(length $corr, 'assignment has a correlation id');

my $claim_w = write_claim('00000091', 'worker-close', 'slice-close');
my $claim_x = write_claim('00000092', 'other-agent', 'unrelated');
my $claim_l = write_claim('00000093', 'lead-close', 'lead-work');
ok(-f $claim_w && -f $claim_x && -f $claim_l, 'three claim files written');

my ($res, $err) = subs::agent_team_close($common, 'web1', from => 'lead-close', text => 'done for today');
ok(ref $res eq 'HASH' && !$err, 'team close ok') or diag($err // '');
is($res->{'ok'}, 1, 'close answer is ok');
is($res->{'team'}, 'web1', 'close answer names the team');
is($res->{'closed_by'}, 'lead-close', 'close answer names the closer');
is($res->{'members_done'}, 3, 'all three members marked done');
is($res->{'team_removed'}, 1, 'the team roster file is removed');
is($res->{'members_retired'}, 3, 'all three members retired');
my @retired_who = sort map { $_->{'agent'} // '' } @{ $res->{'retired'} || [] };
is_deeply(\@retired_who, [ 'lead-close', 'worker-close', 'worker-idle' ], 'retired names the members');
is($res->{'assignments_closed'}, 1, 'the open assignment terminated');
is(scalar(@{ $res->{'claims_released'} || [] }), 2, 'two member claims released');
my @released_ids = sort map { $_->{'id'} // '' } @{ $res->{'claims_released'} || [] };
is_deeply(\@released_ids, [ '00000091', '00000093' ], 'released exactly the member claims');

ok(!-f "$common/agent-claims/teams/web1.json", 'team web1 roster removed from the board');
my ($gone, $gone_err) = subs::agent_team_load($common, 'web1');
ok(!$gone && $gone_err =~ /no team/, 'closed team is gone from the store');
my ($gone_close, $gone_close_err) = subs::agent_team_close($common, 'web1', from => 'lead-close');
ok(!$gone_close && $gone_close_err && $gone_close_err =~ /no team/, 'closing a removed team is refused');

ok(!-f $claim_w, 'worker claim released');
ok(!-f $claim_l, 'leader claim released');
ok(-f $claim_x, 'unrelated claim kept');

# The shutdown note is advisory and reaches the other members at high priority.
my @shut;
if (opendir(my $mdh, "$common/agent-claims/messages")) {
	my @mnames = sort grep { /^\d+[.]json$/ } readdir($mdh);
	closedir $mdh;
	for my $name (@mnames) {
		my $m = subs::agent_team_read_json("$common/agent-claims/messages/$name");
		next unless ref $m eq 'HASH' && ($m->{'team_id'} // '') eq 'web1';
		push @shut, $m if ($m->{'type'} // '') eq 'shutdown';
	}
}
is(scalar(@shut), 1, 'one shutdown note written for web1');
if (@shut) {
	is($shut[0]->{'from'}, 'lead-close', 'shutdown note comes from the closer');
	is_deeply([ sort @{ $shut[0]->{'to_agents'} || [] } ], [ 'worker-close', 'worker-idle' ], 'shutdown note reaches the other members');
	like($shut[0]->{'text'} // '', qr/done for today/, 'shutdown note carries the text');
	ok(subs::claim_message_is_piggyback($shut[0]), 'shutdown note is high/piggyback');
}

# Reap after close must not requeue a deliberately closed assignment.
my ($reaped, $reap_err) = subs::agent_team_reap_expired($common, id => 'web1', agent => 'reaper');
ok(!$reap_err, 'reap after close ok');
is(scalar(@{ $reaped || [] }), 0, 'a removed team has nothing to reap');

# ---- stale roster members retired after an hour -----------------------------
is(subs::agent_team_stale_secs(), 3600, 'the roster staleness window is one hour');
my ($st, $ste) = subs::agent_team_create($common, id => 'stale-team', leader => 'stale-lead');
ok(ref $st eq 'HASH' && !$ste, 'stale-team created') or diag($ste // '');
subs::agent_team_add_member($common, 'stale-team', 'stale-worker', role => 'worker');
subs::agent_team_add_member($common, 'stale-team', 'fresh-worker', role => 'worker');
{
	my $roster = roster_of('stale-team');
	my $old = time() - 7200;
	$roster->{'members'}{'stale-lead'}{'last_seen'} = $old;
	$roster->{'members'}{'stale-worker'}{'last_seen'} = $old;
	$roster->{'members'}{'fresh-worker'}{'last_seen'} = time() - 60;
	subs::agent_team_save($common, $roster);
}
my ($retired, $rerr) = subs::agent_team_retire_stale($common, now => time());
ok(!$rerr && ref $retired eq 'ARRAY', 'stale retirement answers') or diag($rerr // '');
my @stale_gone = sort map { $_->{'agent'} // '' } grep { ($_->{'team'} // '') eq 'stale-team' } @$retired;
is_deeply(\@stale_gone, [ 'stale-lead', 'stale-worker' ], 'members unseen for over an hour are retired');
my $sr = roster_of('stale-team');
ok(!$sr->{'members'}{'stale-lead'} && !$sr->{'members'}{'stale-worker'}, 'stale members leave the roster');
ok($sr->{'members'}{'fresh-worker'}, 'the freshly seen member stays');
is($sr->{'leader'}, '', 'the stale leader seat drops instead of transferring');
is($sr->{'members'}{'fresh-worker'}{'role'}, 'worker', 'the remaining live member keeps the worker role');

# ---- preflight, uncommitted work and stop-all -------------------------------
{
	my $wt = "$common/dirty-wt";
	make_path($wt);
	system('git', 'init', '-q', $wt);
	open(my $fh, '>', "$wt/notes.txt") or die $!;
	print $fh "uncommitted\n";
	close $fh;
	my $claim_w = "$common/agent-claims/00000095.json";
	subs::agent_team_write_json_atomic($claim_w,
		{ id => '00000095', agent => 'guard-worker', task => 'guard-slice', updated => time(), worktree => $wt });
	my $claim_d = write_claim('00000096', 'guard-dead', 'dead-slice');
	my ($gt) = subs::agent_team_create($common, id => 'guarded', leader => 'guard-lead');
	ok(ref $gt eq 'HASH', 'guarded team created');
	subs::agent_team_add_member($common, 'guarded', 'guard-worker', role => 'worker', thread => 'thread-live', host => 'box');
	subs::agent_team_add_member($common, 'guarded', 'guard-dead', role => 'worker');

	my @cancelled;
	my $cur_state = {
		'thread-live' => { run => 4242, state => 'active', worktree => $wt, conversation => 'thread-live' },
	};
	no warnings 'redefine';
	local *subs::coding_run_current = sub {
		my ($th) = @_;
		return $cur_state->{$th} ? { %{ $cur_state->{$th} } } : { run => 0, state => 'none', worktree => '' };
	};
	local *subs::coding_run_cancel = sub {
		my ($id) = @_;
		push @cancelled, $id;
		return 1;
	};

	my ($pf, $pferr) = subs::agent_team_close($common, 'guarded', preflight => 1);
	ok(ref $pf eq 'HASH' && !$pferr, 'preflight answers') or diag($pferr // '');
	is(scalar(@{ $pf->{'active_threads'} || [] }), 1, 'preflight names one active thread');
	my $at = $pf->{'active_threads'}[0] || {};
	is($at->{'thread'}, 'thread-live', 'active thread names the conversation');
	is($at->{'run'}, 4242, 'active thread carries its run id');
	is($at->{'state'}, 'active', 'active thread carries its state');
	is(scalar(@{ $pf->{'claims'} || [] }), 2, 'preflight lists the member claims');
	my $un = $pf->{'uncommitted'}[0] || {};
	is($un->{'path'}, $wt, 'preflight names the dirty worktree');
	ok((grep { $_ eq 'notes.txt' } @{ $un->{'files'} || [] }), 'preflight lists the uncommitted file');

	# Peasant records tied to the team: the kept-claim worker (live thread +
# dirty worktree) has not said goodbye, so close must not park it idle;
# the released worker returns to the pool idle as before.
make_path("$common/agent-claims/peasants");
subs::agent_team_write_json_atomic("$common/agent-claims/peasants/guard-worker.json",
	{ agent => 'guard-worker', team_id => 'guarded', status => 'busy' });
subs::agent_team_write_json_atomic("$common/agent-claims/peasants/guard-dead.json",
	{ agent => 'guard-dead', team_id => 'guarded', status => 'busy' });

my ($c1, $e1) = subs::agent_team_close($common, 'guarded', from => 'guard-lead');
	ok(ref $c1 eq 'HASH' && !$e1, 'close without the checkbox ok') or diag($e1 // '');
	is(scalar(@{ $c1->{'threads_stopped'} || [] }), 0, 'no thread is stopped without the checkbox');
	is(scalar(@cancelled), 0, 'coding_run_cancel is not called without the checkbox');
	is(scalar(@{ $c1->{'claims_kept'} || [] }), 1, 'the active/dirty member claim is kept');
	ok(-f $claim_w, 'the active/dirty claim stays on the board');
	ok(!-f $claim_d, 'the inactive member claim is returned');
my $pw = subs::agent_team_read_json("$common/agent-claims/peasants/guard-worker.json");
is($pw->{'status'}, 'busy', 'a kept-claim peasant is not parked idle in the pool');
my $pd = subs::agent_team_read_json("$common/agent-claims/peasants/guard-dead.json");
is($pd->{'status'}, 'idle', 'a released-claim peasant returns idle');
ok((grep { ($_->{'agent'} // '') eq 'guard-worker' && $_->{'kept'} } @{ $c1->{'peasants_released'} || [] }),
	'close reports the kept peasant as not returned');

	my ($gt2) = subs::agent_team_create($common, id => 'guarded2', leader => 'guard-lead');
	subs::agent_team_add_member($common, 'guarded2', 'stop-worker', role => 'worker', thread => 'thread-live', host => 'box');
	subs::agent_team_write_json_atomic("$common/agent-claims/00000097.json",
		{ id => '00000097', agent => 'stop-worker', task => 'guard-slice', updated => time(), worktree => $wt });
	my ($c2, $e2) = subs::agent_team_close($common, 'guarded2', from => 'guard-lead', stop_threads => 1);
	ok(ref $c2 eq 'HASH' && !$e2, 'close with stop_threads ok') or diag($e2 // '');
	is(scalar(@{ $c2->{'threads_stopped'} || [] }), 1, 'the live thread is reported stopped');
	is($c2->{'threads_stopped'}[0]->{'run'}, 4242, 'stopped thread carries its run id');
	ok($c2->{'threads_stopped'}[0]->{'stopped'}, 'the cancel succeeded');
	is_deeply(\@cancelled, [ 4242 ], 'coding_run_cancel called with the live run');
	is(scalar(@{ $c2->{'claims_released'} || [] }), 1, 'the stopped member claim is returned');
	ok(!-f "$common/agent-claims/00000097.json", 'the stopped claim leaves the board');
}

# ---- refusal leaves state alone ---------------------------------------------
my ($bad, $bad_err) = subs::agent_team_close($common, 'no-such-team', from => 'lead-close');
ok(!$bad && $bad_err, 'closing an unknown team is refused');
like($bad_err // '', qr/no team/, 'refusal names the missing team');
my ($nolead) = subs::agent_team_create($common, id => 'nolead', leader => 'tmp-lead');
subs::agent_team_add_member($common, 'nolead', 'w-nolead', role => 'worker');
my $nr = roster_of('nolead');
$nr->{'leader'} = '';
subs::agent_team_save($common, $nr);
my ($bad2, $bad2_err) = subs::agent_team_close($common, 'nolead');
ok(!$bad2 && $bad2_err, 'closing without a closer is refused');
is(roster_of('nolead')->{'members'}{'w-nolead'}{'status'}, 'joined', 'refused close left the roster unchanged');

# ---- CLI close-team ----------------------------------------------------------
my ($rc, $cd, $cerr) = run_cli('create', '--leader', 'lead-cli', '--json');
is($rc, 0, 'cli create rc=0') or diag('stderr=' . ($cerr // ''));
my $cli_team = $cd && $cd->{'team'}{'id'};
ok($cli_team, 'cli created a team');
run_cli('add', '--id', $cli_team, '--agent', 'w-cli', '--role', 'worker', '--from', 'owner', '--json');
my $cli_claim = write_claim('00000094', 'w-cli', 'cli-slice');
($rc, $cd, $cerr) = run_cli('close-team', '--id', $cli_team, '--from', 'lead-cli', '--text', 'closing from cli', '--json');
is($rc, 0, 'cli close-team rc=0') or diag('stderr=' . ($cerr // ''));
ok($cd && $cd->{'ok'}, 'cli close-team ok');
is($cd->{'members_done'}, 2, 'cli close marked both members done');
is($cd->{'team_removed'}, 1, 'cli close removed the team');
is($cd->{'members_retired'}, 2, 'cli close retired both members');
ok(!-f "$common/agent-claims/teams/$cli_team.json", 'cli close removed the roster file');
ok(!-f $cli_claim, 'cli close released the member claim');
($rc, $cd, $cerr) = run_cli('close-team', '--id', 'missing-team', '--from', 'x', '--json');
cmp_ok($rc, '!=', 0, 'cli close-team refuses an unknown team');

# ---- wiring, board control and docs -----------------------------------------
my $loader = read_file("$root/lib/JawnOS/Domain/Loader.pm");
like($loader, qr/JawnOS::Domain::AgentTeamsClose.*agent_team_close|agent_team_close.*JawnOS::Domain::AgentTeamsClose/s,
	'Loader maps agent_team_close to AgentTeamsClose.pm');
like($loader, qr/agent_team_retire_stale/, 'Loader maps agent_team_retire_stale');
like($loader, qr/agent_team_stale_secs/, 'Loader maps agent_team_stale_secs');
my $script = read_file("$root/scripts/agent_teams.pl");
like($script, qr/close-team/, 'the CLI knows the close-team command');
my $routes = read_file("$root/lib/JawnOS/Routes/manager_intelligence.pm");
like($routes, qr/\[\s*92034\s*,\s*'post'\s*,\s*'\/manager\/intelligence\/claims\/team\/close'\s*,\s*'action_92034'\s*\]/,
	'the team close route is 92034 POST /manager/intelligence/claims/team/close');
like($routes, qr/\[\s*92045\s*,\s*'post'\s*,\s*'\/manager\/intelligence\/claims\/team\/close_check'\s*,\s*'action_92045'\s*\]/,
	'the close preflight route is 92045 POST /manager/intelligence/claims/team/close_check');
my $controller = read_file("$root/lib/JawnOS/Controller/manager_intelligence.pm");
like($controller, qr/sub\s+action_92034\b/, 'the controller defines the team close action');
like($controller, qr/agent_team_close/, 'the team close action calls agent_team_close');
like($controller, qr/sub\s+action_92045\b/, 'the controller defines the close preflight action');
like($controller, qr/preflight\s*=>\s*1/, 'the close preflight action asks for preflight');
like($controller, qr/stop_threads/, 'the team close action forwards stop_threads');
my $board = read_file("$root/templates/apps/intelligence/claim_board.html.ep");
like($board, qr/class="claim_team_close"/, 'a team card has a Close team control');
my $js = read_file("$root/public/js/manager/ide_agent.js");
like($js, qr/\/manager\/intelligence\/claims\/team\/close/, 'the JS posts to the team close route');
like($js, qr/claim_team_close/, 'the JS binds the Close team control');
like($js, qr/\/manager\/intelligence\/claims\/team\/close_check/, 'the JS asks the close preflight route first');
like($js, qr/stop all running threads and return claims/, 'the dialog offers the stop-all checkbox label');
like($js, qr/stop_threads\s*=\s*1/, 'the checked box sends stop_threads=1');
my $dialog = read_file("$root/public/js/manager/dialog.js");
like($dialog, qr/alert_confirm_checkbox/, 'the confirm dialog renders a checkbox when asked');
like($dialog, qr/yes\(value, checked\)/, 'the confirm callback receives the checkbox state');
my $help = read_file("$root/perl/help/topics_apps.pl");
like($help, qr/Close team/, 'the help topic names the Close team control');
like($help, qr/stop all running threads and return claims/, 'the help topic names the stop-all checkbox');
my $docs = read_file("$root/docs/agent-teams.md");
like($docs, qr/agent_team_close/, 'docs/agent-teams.md records agent_team_close');

done_testing();
