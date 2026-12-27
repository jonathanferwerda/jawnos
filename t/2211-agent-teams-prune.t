# tests-for: lib/JawnOS/Domain/AgentTeams.pm lib/JawnOS/Domain/AgentTeamsPrune.pm scripts/agent_teams.pl lib/JawnOS/Domain/Loader.pm lib/JawnOS/Domain/Peasantry.pm docs/agent-teams.md
# covers:    Peasantry S13 (board job 00000376, roadmap 00000373): TTL/prune for
#            team rosters, team mailbox messages and stale delivered ids, run by
#            the CLI and the lifecycle tick's daily cadence, never touching a
#            live team, a live member or a queued/acked assignment.
#
# suite: fresh-perl
# The prune pass takes the shared board lock and spawns the CLI; run in a clean
# interpreter (same reason as t/2124-agent-teams-wake.t).

use strict;
use warnings;
use utf8;

use Cwd qw(abs_path);
use Digest::SHA qw(sha1_hex);
use File::Path qw(make_path);
use File::Slurp qw(read_file);
use File::Temp qw(tempdir);
use FindBin;
use IPC::Open3 qw(open3);
use JSON::PP ();
use Symbol qw(gensym);
use Test::More;

my $root = abs_path("$FindBin::Bin/..");
chdir $root or die "cannot chdir to $root: $!";
require "$root/lib/JawnOS/Domain/AgentTeams.pm";
require "$root/lib/JawnOS/Domain/AgentTeamsPrune.pm";
require "$root/lib/JawnOS/Domain/ClaimMessages.pm";

my $JSON = JSON::PP->new->utf8->canonical;
my $common = tempdir(CLEANUP => 1);
my $base = "$common/agent-claims";
make_path("$base/messages", "$base/delivered");
my $tdir = subs::agent_team_teams_dir($common);

my $now = time() + 1;
my $DAY = 86400;

sub write_json {
	my ($path, $data) = @_;
	open(my $fh, '>:raw', $path) or die "cannot write $path: $!";
	print $fh $JSON->encode($data);
	close $fh;
	return $path;
}

sub make_team {
	my ($id, $leader, $members, %f) = @_;
	my ($t, $err) = subs::agent_team_create($common, id => $id, leader => $leader);
	die "create $id failed: $err" if $err || !$t;
	for my $m (@$members) { subs::agent_team_add_member($common, $id, $m, role => 'worker'); }
	my ($r) = subs::agent_team_load($common, $id);
	$r->{'updated_at'} = $f{'updated_at'} if exists $f{'updated_at'};
	if (exists $f{'status'}) {
		$r->{'members'}{$_}{'status'} = $f{'status'} for keys %{ $r->{'members'} };
	}
	subs::agent_team_write_json_atomic("$tdir/$id.json", $r);
	return $r;
}

# ---- fixtures: one old finished team, an old live team, an old team with an
#      active assignment and a recent finished team ---------------------------
make_team('oldteam', 'old-lead', [ 'old-worker' ], updated_at => $now - 40 * $DAY, status => 'done');
make_team('liveteam', 'live-lead', [ 'live-worker' ], updated_at => $now - 40 * $DAY);
make_team('activeteam', 'act-lead', [ 'act-worker' ]);
{
	my ($a, $ae) = subs::agent_team_send($common, 'activeteam', 'act-lead', 'team:activeteam/act-worker',
		'active slice', type => 'assign', priority => 'high');
	ok(!$ae && $a, 'active team assignment created') or diag($ae // '');
	my ($r) = subs::agent_team_load($common, 'activeteam');
	$r->{'updated_at'} = $now - 40 * $DAY;
	$r->{'members'}{$_}{'status'} = 'done' for keys %{ $r->{'members'} };
	subs::agent_team_write_json_atomic("$tdir/activeteam.json", $r);
}
make_team('newteam', 'new-lead', [ 'new-worker' ], updated_at => $now - 1 * $DAY, status => 'done');

# Team messages: old team messages, a fresh team message and an old non-team note.
my $m_old1 = write_json("$base/messages/00000201.json", { id => '00000201', team_id => 'oldteam', from => 'old-lead', to => 'leader', type => 'join', time => $now - 20 * $DAY, text => 'old team note' });
my $m_fresh = write_json("$base/messages/00000202.json", { id => '00000202', team_id => 'liveteam', from => 'live-lead', to => 'leader', type => 'join', time => $now - 1 * $DAY, text => 'fresh team note' });
my $m_plain = write_json("$base/messages/00000203.json", { id => '00000203', from => 'a', to => 'b', time => $now - 40 * $DAY, text => 'old plain note' });
my $m_old2 = write_json("$base/messages/00000204.json", { id => '00000204', team_id => 'activeteam', from => 'act-lead', to => 'leader', type => 'join', time => $now - 40 * $DAY, text => 'old active-team note' });

# Warranty and dead-recipient fixtures. Claim 77 is live; claim 99 is stale
# (its worktree is gone).
write_json("$base/00000077.json", { id => '00000077', agent => 'live-a', task => 'live-task', worktree => $base, updated => $now - 60, started => $now - 60 });
write_json("$base/00000099.json", { id => '00000099', agent => 'dead-a', task => 'dead-task', worktree => '/nonexistent/jawnos-worktree', updated => $now - 60, started => $now - 60 });
my $m_warranty = write_json("$base/messages/00000205.json", { id => '00000205', from => 'a', to => '00000077', time => $now - 60, warranty => $now - 10, text => 'expired warranty note' });
my $m_keep_warranty = write_json("$base/messages/00000206.json", { id => '00000206', from => 'a', to => '00000077', time => $now - 60, warranty => $now + 3600, text => 'live warranty note' });
my $m_dead = write_json("$base/messages/00000207.json", { id => '00000207', from => 'a', to => '00000099', time => $now - 2 * 3600, warranty => $now + 3600, text => 'note to a dead claim' });
my $m_live = write_json("$base/messages/00000208.json", { id => '00000208', from => 'a', to => '00000077', time => $now - 2 * 3600, warranty => $now + 3600, text => 'note to a live claim' });
my $m_broadcast = write_json("$base/messages/00000209.json", { id => '00000209', from => 'a', to => 'all', priority => 'emergency', time => $now - 2 * 3600, warranty => $now + 3600, text => 'broadcast stays' });

# Delivered ids for one agent: 201 (about to be pruned), 202 (fresh) and 999 (missing).
my $ddir = "$base/delivered";
my $dpath = subs::claim_message_delivered_path($ddir, 'agent-x');
write_json($dpath, { '00000201' => 1, '00000202' => 1, '00000999' => 1 });

# ---- dry run reports without deleting ---------------------------------------
my ($dr, $dr_err) = subs::agent_team_prune($common, now => $now, messages_days => 14, teams_days => 30, dry_run => 1);
ok(ref $dr eq 'HASH' && !$dr_err, 'dry-run prune ok') or diag($dr_err // '');
is($dr->{'dry_run'}, 1, 'dry-run answer is marked dry_run');
is($dr->{'teams_removed'}, 1, 'dry run would remove one abandoned team');
is($dr->{'messages_removed'}, 5, 'dry run would remove old, expired-warranty and dead-recipient messages');
is($dr->{'delivered_removed'}, 2, 'dry run would remove two stale delivered ids');
ok(-f "$tdir/oldteam.json", 'dry run kept the abandoned roster');
ok(-f $m_old1 && -f $m_old2, 'dry run kept the old team messages');
ok(-f $m_warranty && -f $m_dead, 'dry run kept the expired-warranty and dead-recipient notes');
is(scalar(keys %{ subs::claim_message_delivered_read($dpath) }), 3, 'dry run kept the delivered ids');

# ---- real prune --------------------------------------------------------------
my ($res, $err) = subs::agent_team_prune($common, now => $now, messages_days => 14, teams_days => 30);
ok(ref $res eq 'HASH' && !$err, 'prune ok') or diag($err // '');
is($res->{'ok'}, 1, 'prune answer is ok');
is($res->{'dry_run'}, 0, 'real prune answer is not dry_run');
is($res->{'teams_removed'}, 1, 'one abandoned roster removed');
is($res->{'messages_removed'}, 5, 'old, expired-warranty and dead-recipient messages removed');
is($res->{'delivered_removed'}, 2, 'two stale delivered ids removed');
is_deeply($res->{'teams'}, [ 'oldteam' ], 'the removed team id is reported');
my @removed_msgs = sort @{ $res->{'messages'} || [] };
is_deeply(\@removed_msgs, [ '00000201', '00000203', '00000204', '00000205', '00000207' ], 'the removed message ids are reported');

ok(!-f "$tdir/oldteam.json", 'abandoned roster removed');
ok(-f "$tdir/liveteam.json", 'team with a live member kept');
ok(-f "$tdir/activeteam.json", 'team with a queued assignment kept');
ok(-f "$tdir/newteam.json", 'recent finished team kept');
ok(!-f $m_old1, 'old message of the abandoned team removed');
ok(!-f $m_old2, 'old message of the active team removed');
ok(-f $m_fresh, 'fresh team message kept');
ok(!-f $m_plain, 'old non-team message removed by age');
ok(!-f $m_warranty, 'message past its warranty removed');
ok(-f $m_keep_warranty, 'message with a live warranty kept');
ok(-f $m_live, 'note addressed to a live claim kept');
ok(!-f $m_dead, 'note addressed only to a dead claim removed');
ok(-f $m_broadcast, 'old emergency broadcast kept by its warranty');

my $left = subs::claim_message_delivered_read($dpath);
is_deeply([ sort keys %$left ], [ '00000202' ], 'delivered ids keep only messages that still exist');

# ---- idempotent --------------------------------------------------------------
my ($res2) = subs::agent_team_prune($common, now => $now, messages_days => 14, teams_days => 30);
is($res2->{'teams_removed'}, 0, 'second prune removes no team');
is($res2->{'messages_removed'}, 0, 'second prune removes no message');
is($res2->{'delivered_removed'}, 0, 'second prune removes no delivered id');

# ---- CLI prune ---------------------------------------------------------------
sub run_cli {
	my (@args) = @_;
	local $ENV{'AGENT_TEAMS_COMMON'} = $common;
	my $cerr = gensym;
	my ($in, $out);
	my $pid = eval { open3($in, $out, $cerr, $^X, '-Ilib', "$root/scripts/agent_teams.pl", @args) };
	return (-1, undef, 'open3 failed: ' . $@) unless $pid;
	close $in;
	local $/;
	my $stdout = <$out> // '';
	my $stderr = <$cerr> // '';
	close $out;
	close $cerr;
	waitpid($pid, 0);
	return ($? >> 8, eval { $JSON->decode($stdout) }, $stderr);
}

make_team('cliold', 'cli-lead', [ 'cli-worker' ], updated_at => $now - 40 * $DAY, status => 'done');
my ($rc, $cd, $cerr) = run_cli('prune', '--messages-days', '14', '--teams-days', '30', '--dry-run', '--json');
is($rc, 0, 'cli prune --dry-run rc=0') or diag('stderr=' . ($cerr // ''));
ok($cd && $cd->{'ok'} && $cd->{'dry_run'}, 'cli dry-run prune ok');
is($cd->{'teams_removed'}, 1, 'cli dry-run would remove the old CLI team');
ok(-f "$tdir/cliold.json", 'cli dry-run kept the roster');
($rc, $cd, $cerr) = run_cli('prune', '--messages-days', '14', '--teams-days', '30', '--json');
is($rc, 0, 'cli prune rc=0') or diag('stderr=' . ($cerr // ''));
ok($cd && $cd->{'ok'}, 'cli prune ok');
is($cd->{'teams_removed'}, 1, 'cli prune removed the old CLI team');
ok(!-f "$tdir/cliold.json", 'cli prune removed the roster file');

# ---- wiring and docs ---------------------------------------------------------
my $loader = read_file("$root/lib/JawnOS/Domain/Loader.pm");
like($loader, qr/JawnOS::Domain::AgentTeamsPrune.*agent_team_prune|agent_team_prune.*JawnOS::Domain::AgentTeamsPrune/s,
	'Loader maps agent_team_prune to AgentTeamsPrune.pm');
my $prune_mod = read_file("$root/lib/JawnOS/Domain/AgentTeamsPrune.pm");
like($prune_mod, qr/sub agent_team_prune\b/, 'AgentTeamsPrune.pm defines agent_team_prune');
my $script = read_file("$root/scripts/agent_teams.pl");
like($script, qr/elsif \(\$cmd eq 'prune'\)/, 'the CLI implements prune');
my $peas = read_file("$root/lib/JawnOS/Domain/Peasantry.pm");
like($peas, qr/sub agent_peasant_lifecycle_tick\b.*agent_team_prune/s,
	'the lifecycle tick runs the prune on its daily cadence');
my $docs = read_file("$root/docs/agent-teams.md");
like($docs, qr/agent_team_prune/, 'docs/agent-teams.md records agent_team_prune');

done_testing();
