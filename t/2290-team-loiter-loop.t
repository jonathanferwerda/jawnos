# tests-for: lib/JawnOS/Domain/Peasantry.pm lib/JawnOS/Domain/AgentTeamsAssign.pm lib/JawnOS/Domain/Coding2.pm lib/JawnOS/Domain/Loader.pm scripts/agent_teams.pl docs/agent-teams.md perl/help/topics_apps.pl
# covers:    The peasant loiter loop and the team leader cycle: a peasant loiters
#            in the pool until a job is assigned, returns to loitering after a
#            result, and stops the loop when its context is at or over 70% full;
#            a leader finds the team's ready slices, assigns them to loitering
#            members, and returns a completed member to the peasantry.
#
# suite: fresh-perl
# The pool and team helpers take the shared board lock; run in a clean interpreter.

use strict;
use warnings;
use utf8;

use Cwd qw(abs_path);
use File::Path qw(make_path);
use File::Slurp qw(read_file);
use File::Temp qw(tempdir);
use FindBin;
use JSON::PP ();
use Test::More;

my $root = abs_path("$FindBin::Bin/..");
chdir $root or die "cannot chdir to $root: $!";
use lib "$root/lib";
require "$root/lib/JawnOS/Domain/AgentTeams.pm";
require "$root/lib/JawnOS/Domain/AgentTeamsAssign.pm";
require "$root/lib/JawnOS/Domain/Peasantry.pm";
require "$root/lib/JawnOS/Domain/AgentNames.pm";
require "$root/lib/JawnOS/Domain/ClaimMessages.pm";
require "$root/lib/JawnOS/Domain/Coding.pm";
require "$root/lib/JawnOS/Domain/Coding2.pm";

my $JSON = JSON::PP->new->utf8->canonical;
my $common = tempdir(CLEANUP => 1);
my $base = "$common/agent-claims";
make_path("$base/jobs");

sub write_json {
	my ($path, $data) = @_;
	open(my $fh, '>:raw', $path) or die "cannot write $path: $!";
	print $fh $JSON->encode($data);
	close $fh;
	return $path;
}

# A roadmap root with a ready slice, a blocked slice, a claimed slice, a done
# slice, a non-slice child and an unrelated roadmap slice.
write_json("$base/jobs/00000698.json", { id => '00000698', title => 'roadmap', status => 'open', labels => [ 'roadmap' ], task => 'loiter-roadmap' });
write_json("$base/jobs/00000810.json", { id => '00000810', title => 'ready slice one', status => 'open', parent_id => '00000698', labels => [ 'slice' ], order => 1, paths => [ 'a.pm' ] });
write_json("$base/jobs/00000811.json", { id => '00000811', title => 'blocked slice', status => 'open', parent_id => '00000698', labels => [ 'slice' ], order => 2, depends_on => [ '00000812' ] });
write_json("$base/jobs/00000812.json", { id => '00000812', title => 'unfinished dependency', status => 'open', parent_id => '00000698', labels => [ 'slice' ], order => 3 });
write_json("$base/jobs/00000813.json", { id => '00000813', title => 'claimed slice', status => 'claimed', claimed_by => 'someone-else', parent_id => '00000698', labels => [ 'slice' ], order => 4 });
write_json("$base/jobs/00000814.json", { id => '00000814', title => 'done slice', status => 'done', parent_id => '00000698', labels => [ 'slice' ], order => 5 });
write_json("$base/jobs/00000815.json", { id => '00000815', title => 'a caveat', status => 'open', parent_id => '00000698', labels => [ 'caveat' ] });
write_json("$base/jobs/00000816.json", { id => '00000816', title => 'other roadmap slice', status => 'open', parent_id => '00000700', labels => [ 'slice' ] });
write_json("$base/jobs/00000700.json", { id => '00000700', title => 'other roadmap', status => 'open', labels => [ 'roadmap' ], task => 'other' });
# a second root to prove purview isolation
write_json("$base/jobs/00000900.json", { id => '00000900', title => 'root two', status => 'open', labels => [ 'roadmap' ], task => 'second-roadmap' });
write_json("$base/jobs/00000901.json", { id => '00000901', title => 'second slice', status => 'open', parent_id => '00000900', labels => [ 'slice' ], order => 1 });

# ---- peasant loiter mark, clear and recognition ------------------------------
my ($team, $terr) = subs::agent_team_create($common, id => 'loiter-team', leader => 'lead-loiter', root_job => '00000698');
ok(ref $team eq 'HASH' && !$terr, 'loiter-team created') or diag($terr // '');
my ($p1, $pe1) = subs::agent_peasant_register($common, agent => 'pea-1', name => 'Pea One');
ok(ref $p1 eq 'HASH' && !$pe1, 'pea-1 parked in the peasantry') or diag($pe1 // '');
my ($tk1, $te1) = subs::agent_peasant_take($common, 'pea-1', 'loiter-team', from => 'lead-loiter', notify => 0);
ok(ref $tk1 eq 'HASH' && !$te1, 'pea-1 conscripted into loiter-team') or diag($te1 // '');

my ($lm, $lme) = subs::agent_peasant_loiter_mark($common, 'pea-1');
ok(ref $lm eq 'HASH' && !$lme && $lm->{'loitering'}, 'loiter mark answers loitering') or diag($lme // '');
ok(subs::agent_peasant_loitering($common, 'pea-1'), 'agent_peasant_loitering sees the mark');
my $pr = subs::agent_peasant_load($common, 'pea-1');
ok($pr && $pr->{'loitering'} && $pr->{'loiter_since'}, 'pool record carries loitering and loiter_since');
my ($roster) = subs::agent_team_load($common, 'loiter-team');
ok($roster && $roster->{'members'}{'pea-1'}{'loitering'}, 'roster member row is marked loitering');
my ($lrows, $lre) = subs::agent_team_loitering_members($common, 'loiter-team');
ok(ref $lrows eq 'HASH' && !$lre, 'loitering members read ok') or diag($lre // '');
is($lrows->{'count'}, 1, 'one member is loitering');
is($lrows->{'loitering'}[0]{'agent'}, 'pea-1', 'the loitering member is pea-1');

# a member with an open assignment is not loitering
my ($as1, $ase1) = subs::agent_team_assign_job($common, 'loiter-team', from => 'lead-loiter', worker => 'pea-1', job => '00000810', text => 'work it');
ok(ref $as1 eq 'HASH' && !$ase1, 'assign job to pea-1 ok') or diag($ase1 // '');
my ($lrows2) = subs::agent_team_loitering_members($common, 'loiter-team');
is($lrows2->{'count'}, 0, 'a member with an open assignment is not loitering');
ok(!subs::agent_peasant_loitering($common, 'pea-1'), 'an assigned member is not loitering');

# ---- the context gate: loop continues under 70%, stops at/over it -----------
my ($nx0, $nxe0) = subs::agent_peasant_loop_next($common, 'pea-1', context_pct => 10);
ok(ref $nx0 eq 'HASH' && !$nxe0, 'loop gate ok') or diag($nxe0 // '');
is(subs::agent_peasant_context_max(), 70, 'the context limit is 70%');
is($nx0->{'loop'}, 1, '10% context keeps looping');
is($nx0->{'stop'}, 0, '10% context does not stop');
is($nx0->{'context_limit'}, 70, 'the answer names the 70% limit');

my ($nx1) = subs::agent_peasant_loop_next($common, 'pea-1', context_pct => 70);
is($nx1->{'loop'}, 0, '70% context stops the loop');
is($nx1->{'stop'}, 1, '70% context flags stop');
like($nx1->{'reason'} // '', qr/70%/, 'stop reason names the threshold');
my $pr2 = subs::agent_peasant_load($common, 'pea-1');
is($pr2->{'context_pct'}, 70, 'the last context percentage is stored on the pool record');
ok(!$pr2->{'loitering'}, 'stopping clears the loitering mark');

my ($nx2) = subs::agent_peasant_loop_next($common, 'pea-1', context_pct => 69);
is($nx2->{'loop'}, 1, '69% context keeps looping');

# a stored percentage is reused when the caller does not pass one
my ($nx3) = subs::agent_peasant_loop_next($common, 'pea-1', context_pct => 75);
is($nx3->{'stop'}, 1, '75% context stops the loop');
my ($nx4) = subs::agent_peasant_loop_next($common, 'pea-1');
is($nx4->{'context_pct'}, 75, 'the stored percentage is read on the next check');
is($nx4->{'stop'}, 1, 'the stored 75% still stops the loop');

# ---- await loiters and the gate stops it ------------------------------------
my ($p2) = subs::agent_peasant_register($common, agent => 'pea-2', name => 'Pea Two');
my ($aw0, $aw0e) = subs::agent_peasant_await($common, 'pea-2', wait => 0, context_pct => 20);
ok(ref $aw0 eq 'HASH' && !$aw0e, 'await with no assignment answers') or diag($aw0e // '');
ok($aw0->{'pending'}, 'an unassigned peasant waits pending');
ok($aw0->{'loitering'}, 'pending await is loitering');
ok(subs::agent_peasant_load($common, 'pea-2')->{'loitering'}, 'the pool record is marked loitering');
my ($aw1, $aw1e) = subs::agent_peasant_await($common, 'pea-2', wait => 0, context_pct => 80);
ok(ref $aw1 eq 'HASH' && !$aw1e, 'await over the limit answers') or diag($aw1e // '');
is($aw1->{'stop'}, 1, 'await over 70% context stops instead of waiting');
is($aw1->{'waited'}, 0, 'the stopped await does not wait');
ok(!subs::agent_peasant_load($common, 'pea-2')->{'loitering'}, 'stopped await clears the loitering mark');

# a result that completes the job puts the worker back into the peasantry
# (pea-1 is busy on loiter-team and its assigned job, 00000810, is marked done)
write_json("$base/jobs/00000810.json", { id => '00000810', title => 'ready slice one', status => 'done', parent_id => '00000698', labels => [ 'slice' ], order => 1, paths => [ 'a.pm' ] });
my $corr1 = $as1->{'corr'} // $as1->{'correlation_id'} // '';
my ($up1, $upe1) = subs::agent_team_assignment_update($common, 'loiter-team', from => 'pea-1', corr => $corr1, action => 'result', text => 'landed');
ok(ref $up1 eq 'HASH' && !$upe1, 'result update ok') or diag($upe1 // '');
is($up1->{'state'}, 'replied', 'the assignment is replied');
is($up1->{'job_complete'}, 1, 'the completed job is reported');
is($up1->{'peasant_returned'}, 1, 'the worker is returned to the peasantry');
my $pr3 = subs::agent_peasant_load($common, 'pea-1');
ok($pr3 && ($pr3->{'status'} // '') eq 'idle', 'pea-1 is idle in the peasantry again');
ok($pr3->{'loitering'}, 'a returned peasant loiters for the next job');
my ($roster2) = subs::agent_team_load($common, 'loiter-team');
ok(!$roster2->{'members'}{'pea-1'}, 'the returned worker left the team roster');

# ---- a result on an unfinished job does not return the worker ----------------
my ($p3) = subs::agent_peasant_register($common, agent => 'pea-3', name => 'Pea Three');
subs::agent_peasant_take($common, 'pea-3', 'loiter-team', from => 'lead-loiter', notify => 0);
write_json("$base/jobs/00000817.json", { id => '00000817', title => 'partial job', status => 'open', parent_id => '00000698', labels => [ 'slice' ], order => 6 });
my ($as3) = subs::agent_team_assign_job($common, 'loiter-team', from => 'lead-loiter', worker => 'pea-3', job => '00000817', text => 'work');
my $corr3 = $as3->{'corr'} // '';
my ($up3) = subs::agent_team_assignment_update($common, 'loiter-team', from => 'pea-3', corr => $corr3, action => 'result', text => 'part one landed');
ok(ref $up3 eq 'HASH', 'partial result update ok');
ok(!$up3->{'job_complete'}, 'an unfinished job is not complete');
ok(!$up3->{'peasant_returned'}, 'the worker stays on the team for an unfinished job');
my ($r3) = subs::agent_team_load($common, 'loiter-team');
ok($r3->{'members'}{'pea-3'}, 'pea-3 is still a member');

# ---- team slices: only ready slices under the team's root --------------------
my ($sl, $sle) = subs::agent_team_find_slices($common, 'loiter-team');
ok(ref $sl eq 'HASH' && !$sle, 'find_slices ok') or diag($sle // '');
my @ids = map { $_->{'id'} } @{ $sl->{'slices'} };
ok(grep({ $_ eq '00000812' } @ids), 'the unfinished dependency slice is ready');
ok(!grep({ $_ eq '00000811' } @ids), 'a blocked slice is excluded');
ok(!grep({ $_ eq '00000813' } @ids), 'a claimed slice is excluded');
ok(!grep({ $_ eq '00000814' } @ids), 'a done slice is excluded');
ok(!grep({ $_ eq '00000815' } @ids), 'a non-slice caveat is excluded');
ok(!grep({ $_ eq '00000816' } @ids), 'another roadmap slice is excluded');
ok(!grep({ $_ eq '00000810' } @ids), 'a done job is excluded');

# ---- the leader cycle assigns ready slices to loitering members --------------
my ($p4) = subs::agent_peasant_register($common, agent => 'pea-4', name => 'Pea Four');
subs::agent_peasant_take($common, 'pea-4', 'loiter-team', from => 'lead-loiter', notify => 0);
subs::agent_peasant_loiter_mark($common, 'pea-4', context_pct => 30);
my ($cy) = subs::agent_team_leader_cycle($common, 'loiter-team', from => 'lead-loiter');
ok(ref $cy eq 'HASH', 'leader cycle answers');
is($cy->{'from'}, 'lead-loiter', 'the cycle runs as the leader');
is($cy->{'loitering_count'}, 1, 'the cycle sees one loitering member');
ok($cy->{'assigned_count'} >= 1, 'the cycle assigned at least one ready slice');
my ($first) = grep { $_->{'worker'} eq 'pea-4' } @{ $cy->{'assigned'} || [] };
ok($first && $first->{'ok'}, 'pea-4 was assigned a slice');
ok($first->{'job'} =~ /^000008(11|12|17)$/, 'pea-4 got a ready slice from the team purview');
is($cy->{'awaiting'}, 0, 'an assigning cycle is not awaiting');
ok(!subs::agent_peasant_load($common, 'pea-4')->{'loitering'}, 'an assigned member is no longer loitering');
my ($r4) = subs::agent_team_load($common, 'loiter-team');
my $as = $r4->{'assignments'};
ok(grep({ ($_->{'worker'} // '') eq 'pea-4' && lc($_->{'state'} // '') eq 'queued' } values %$as), 'the assignment is recorded queued on the roster');

# a cycle with no loitering member only reports waiting
my ($cy2) = subs::agent_team_leader_cycle($common, 'loiter-team', from => 'lead-loiter');
ok(ref $cy2 eq 'HASH', 'empty cycle answers');
is($cy2->{'assigned_count'}, 0, 'no loitering member means no assignment');
is($cy2->{'awaiting'}, 1, 'an empty cycle says loiter and await');
is($cy2->{'wait'}, 1, 'wait is set for the leader loop');

# ---- the lead status digest: what each agent is doing and who is loitering ---
write_json("$base/jobs/00000850.json", { id => '00000850', title => 'status slice', status => 'building', paths => [ 'lib/Status.pm' ] });
my ($stt) = subs::agent_team_create($common, id => 'status-team', leader => 'status-lead');
ok(ref $stt eq 'HASH', 'status-team created') or diag($stt // '');
subs::agent_team_add_member($common, 'status-team', 'status-busy', role => 'worker', name => 'Status Busy');
subs::agent_team_add_member($common, 'status-team', 'status-idle', role => 'worker', name => 'Status Idle');
subs::agent_peasant_register($common, agent => 'status-loop', name => 'Status Loop');
subs::agent_peasant_take($common, 'status-loop', 'status-team', from => 'status-lead', notify => 0);
subs::agent_team_add_member($common, 'status-team', 'status-loop', role => 'worker', name => 'Status Loop');
subs::agent_peasant_loiter_mark($common, 'status-loop', context_pct => 40);
my ($sbusy) = subs::agent_team_assign_job($common, 'status-team', from => 'status-lead', worker => 'status-busy', job => '00000850', text => 'work the status slice');
ok(ref $sbusy eq 'HASH', 'status-busy assigned the status slice') or diag($sbusy // '');
my $st_now = time();
my ($st, $ste) = subs::agent_team_lead_status($common, 'status-team', agent => 'status-lead', now => $st_now + 125);
ok(ref $st eq 'HASH' && !$ste, 'lead status answers') or diag($ste // '');
is($st->{'team'}, 'status-team', 'lead status names the team');
is($st->{'leader'}, 'status-lead', 'lead status names the leader');
is($st->{'count'}, 3, 'lead status lists the three agents, not the lead');
is($st->{'loitering_count'}, 1, 'lead status counts the one loitering agent');
my ($lrow) = grep { $_->{'agent'} eq 'status-loop' } @{ $st->{'agents'} || [] };
ok($lrow && $lrow->{'loitering'}, 'the loitering agent is marked loitering');
ok($lrow->{'loitering_for'} >= 125 && $lrow->{'loitering_for'} <= 127, 'and its loitering duration is reported');
is($lrow->{'loitering_text'}, '2m', 'the duration is formatted');
is($lrow->{'context_pct'}, 40, 'and carries its context percentage');
my ($brow) = grep { $_->{'agent'} eq 'status-busy' } @{ $st->{'agents'} || [] };
ok($brow && @{ $brow->{'assignments'} || [] } == 1, 'the busy agent has one open assignment');
is($brow->{'assignments'}[0]{'job'}, '00000850', 'naming its job');
is($brow->{'assignments'}[0]{'state'}, 'queued', 'and its state');
is($brow->{'assignments'}[0]{'title'}, 'status slice', 'and its title');
my ($irow) = grep { $_->{'agent'} eq 'status-idle' } @{ $st->{'agents'} || [] };
ok($irow && !$irow->{'loitering'} && !@{ $irow->{'assignments'} || [] }, 'the idle agent has no assignment and is not loitering');
like($st->{'text'}, qr/team lead status: team status-team \(leader status-lead\): 3 agent\(s\)/, 'the text names the team and count');
is($lrow->{'status'}, 'ready', 'the loitering member status is ready');
like($st->{'text'}, qr/Status Loop \(status-loop\)/, 'the loitering row names the agent');
like($st->{'text'}, qr/loitering for 2m \(context 40%\)/, 'the loitering row names the duration and context');
like($st->{'text'}, qr/Status Busy \(status-busy\) \[busy\] job 00000850 queued \(status slice\)/, 'the busy row names its job');
like($st->{'text'}, qr/Status Idle \(status-idle\) \[joined\] no job, waiting for one/, 'the idle row says it is waiting for a job');
like($st->{'text'}, qr/loitering: Status Loop \(status-loop\) for 2m/, 'the text ends with the loitering summary');
is($st->{'waiting_count'}, 2, 'the digest counts the two agents waiting for a job');
like($st->{'text'}, qr/waiting for a job: Status Idle \(status-idle\), Status Loop \(status-loop\) \(loitering 2m\)/, 'and names every waiting agent');
unlike($st->{'text'}, qr/^  status-lead/m, 'the lead itself is not listed as an agent');
my ($self_st) = subs::agent_team_lead_status($common, 'status-team', now => $st_now + 125);
is($self_st->{'count'}, 4, 'without an agent the digest includes the leader');
my ($no_team_st, $no_team_err) = subs::agent_team_lead_status($common, '', agent => 'status-lead');
ok(!defined $no_team_st && $no_team_err, 'lead status needs a team id');

# ---- an idle team member reminds its leader it is waiting for a job ---------
my ($rem1, $rem1e) = subs::agent_team_waiting_reminder($common, 'status-idle', now => $st_now, cooldown => 300);
ok(ref $rem1 eq 'HASH' && !$rem1e, 'waiting reminder answers') or diag($rem1e // '');
is($rem1->{'sent'}, 1, 'an idle member sends the leader a waiting reminder');
my ($rm) = @{ $rem1->{'teams'} || [] };
is($rm->{'team'}, 'status-team', 'for its team');
is($rm->{'leader'}, 'status-lead', 'addressed to the leader');
my @mails = subs::agent_team_scan_mail($common, 'status-team', 'status-lead');
my ($wm) = grep { ($_->{'from'} // '') eq 'status-idle' } @mails;
ok($wm, 'the leader has the reminder in its mailbox');
is($wm->{'type'}, 'ready', 'as a ready note');
like($wm->{'text'} // '', qr/Status Idle \(status-idle\) has no job and is waiting for a job on team status-team/, 'naming the agent and team');
my ($rem2) = subs::agent_team_waiting_reminder($common, 'status-idle', now => $st_now + 10, cooldown => 300);
is($rem2->{'sent'}, 0, 'a second reminder inside the cooldown is not sent');
my ($rem3) = subs::agent_team_waiting_reminder($common, 'status-idle', now => $st_now + 301, cooldown => 300);
is($rem3->{'sent'}, 1, 'a reminder after the cooldown is sent again');
my ($rem_busy) = subs::agent_team_waiting_reminder($common, 'status-busy', now => $st_now);
is($rem_busy->{'sent'}, 0, 'an agent with an open assignment does not remind');
my ($rem_lead) = subs::agent_team_waiting_reminder($common, 'status-lead', now => $st_now);
is($rem_lead->{'sent'}, 0, 'the leader does not remind itself');
my ($rem_none) = subs::agent_team_waiting_reminder($common, 'not-on-a-team', now => $st_now);
is($rem_none->{'sent'}, 0, 'an agent on no team does not remind');

# ---- context estimate against the model window -------------------------------
my $ctx = subs::coding_conversation_context('demo-conv',
	config => { model => 'demo-model', thinking => '' },
	turns => [ { role => 'user', content => ('x' x 1000) } ],
	system_chars => 0, cap => 2042);
ok(ref $ctx eq 'HASH', 'context estimate answers') or diag('undef');
is($ctx->{'pct'}, 50, 'half the window reads 50%');
is($ctx->{'used_chars'}, 1020, 'used chars count the thread lines');
is($ctx->{'cap_chars'}, 2042, 'cap chars echo the seam');
my $full = subs::coding_context_full('demo-conv',
	config => { model => 'demo-model', thinking => '' },
	turns => [ { role => 'user', content => ('x' x 1000) } ],
	system_chars => 0, cap => 2042, limit => 50);
ok($full->{'full'}, '50% context at a 50% limit is full');
my $notfull = subs::coding_context_full('demo-conv',
	config => { model => 'demo-model', thinking => '' },
	turns => [ { role => 'user', content => ('x' x 1000) } ],
	system_chars => 0, cap => 100000);
ok(!$notfull->{'full'}, '1% context is not full');
ok(!defined subs::coding_conversation_context('demo-conv', config => { model => '' }, cap => 100),
	'a conversation with no model has no estimate');

# ---- the CLI: peasant loiter/context and lead-cycle --------------------------
my $cli = "$root/scripts/agent_teams.pl";
my $cli_common = tempdir(CLEANUP => 1);
make_path("$cli_common/agent-claims/jobs");
sub cli {
	my (@args) = @_;
	local $ENV{'AGENT_TEAMS_COMMON'} = $cli_common;
	my $cmd = "$^X '$cli' " . join(' ', map { "'" . s/'/'\\''/gr . "'" } @args) . ' 2>&1';
	my $out = `$cmd`;
	return ($out // '', $? >> 8);
}
write_json("$cli_common/agent-claims/jobs/00000698.json", { id => '00000698', title => 'cli roadmap', status => 'open', labels => [ 'roadmap' ] });
write_json("$cli_common/agent-claims/jobs/00000910.json", { id => '00000910', title => 'cli ready slice', status => 'open', parent_id => '00000698', labels => [ 'slice' ], order => 1 });
my ($c_team) = subs::agent_team_create($cli_common, id => 'cli-team', leader => 'cli-lead', root_job => '00000698');
my ($c_p) = subs::agent_peasant_register($cli_common, agent => 'cli-pea', name => 'Cli Pea');
subs::agent_peasant_take($cli_common, 'cli-pea', 'cli-team', from => 'cli-lead', notify => 0);

my ($out_loit, $rc_loit) = cli('peasant', 'loiter', '--agent', 'cli-pea', '--json');
is($rc_loit, 0, 'peasant loiter exits 0') or diag($out_loit);
like($out_loit, qr/"loitering":1/, 'peasant loiter answers loitering');
my ($out_ctx, $rc_ctx) = cli('peasant', 'context', '--agent', 'cli-pea', '--context', '75', '--json');
is($rc_ctx, 0, 'peasant context exits 0') or diag($out_ctx);
like($out_ctx, qr/"stop":1/, 'peasant context at 75% stops the loop');
my ($out_loit2, $rc_loit2) = cli('peasant', 'loiter', '--agent', 'cli-pea', '--json');
is($rc_loit2, 0, 'peasant loiter again exits 0') or diag($out_loit2);
my ($out_ros, $rc_ros) = cli('roster', '--id', 'cli-team', '--json');
is($rc_ros, 0, 'roster exits 0') or diag($out_ros);
my ($out_cy, $rc_cy) = cli('lead-cycle', '--id', 'cli-team', '--json');
is($rc_cy, 0, 'lead-cycle exits 0') or diag($out_cy);
like($out_cy, qr/"assigned_count":1/, 'lead-cycle assigned the ready slice');

# ---- Loader, docs and help pins ----------------------------------------------
require "$root/lib/JawnOS/Domain/Loader.pm";
for my $name (qw(agent_peasant_context_max agent_peasant_loiter_mark agent_peasant_loiter_clear
	agent_peasant_loitering agent_peasant_loop_next agent_team_loitering_members
	agent_team_find_slices agent_team_leader_cycle agent_team_agent_leads
	coding_conversation_context coding_context_full)) {
	ok(subs::provides($name), "Loader maps $name");
}
is(subs::agent_team_agent_leads($common, 'lead-loiter'), 'loiter-team', 'agent_team_agent_leads finds the team led by the agent');
is(subs::agent_team_agent_leads($common, 'pea-1'), '', 'a non-leader leads no team');
like(subs::coding_survey_note(5, 99_999, 99_999), qr/leader.*exempt/s, 'the Coding survey note tells a lead it is exempt');
like(read_file("$root/lib/JawnOS/Domain/Coding.pm"), qr/agent_team_agent_leads/, 'the Coding survey limit exempts a team lead');
my $docs = read_file("$root/docs/agent-teams.md");
like($docs, qr/agent_team_leader_cycle/, 'docs name the leader cycle');
like($docs, qr/agent_teams\.pl lead-cycle/, 'docs name the lead-cycle CLI');
like($docs, qr/70%/, 'docs name the 70% context loop gate');
like($docs, qr/agent_team_loitering_members/, 'docs name the loitering member read');
my $help = read_file("$root/perl/help/topics_apps.pl");
like($help, qr/loiter/i, 'the help topic mentions loitering');

# ---- team leads are exempt from the survey budget ----------------------------
require "$root/lib/JawnOS/Domain/McpSurvey.pm";
my $lstate = { intent => 'leader', turns => 500, started => time() - 3600, last => time(), total => 500, spent => 600, topups => 0 };
my $now = time();
my $mlimits = subs::mcp_survey_limits({});
is(subs::mcp_survey_intent($lstate), 'leader', 'leader intent is preserved');
is(subs::mcp_survey_verdict($lstate, $mlimits, $now), 'leader', 'a leader verdict is exempt, not hard');
is(subs::mcp_survey_refusal($lstate, $mlimits, $now), '', 'a leader is never refused a read');
like(subs::mcp_survey_note($lstate, $mlimits, $now), qr/Survey \(leader\).*exempt/s, 'the leader note says exempt');
is(subs::mcp_survey_repeat_refusal(5, 'jawnos_read', 'leader'), '', 'a leader is not refused for repeating a read');
my $lstep = subs::mcp_survey_step($lstate, 'progress', $now);
is($lstep->{'intent'}, 'leader', 'a leader keeps its intent after a progress step');
my $lstep2 = subs::mcp_survey_step($lstate, 'read', $now, 60);
is($lstep2->{'intent'}, 'leader', 'a leader keeps its intent across a read step');
my $lgrant = subs::mcp_survey_agent_grant($lstate, $now, $mlimits, 1);
ok(!$lgrant->{'ok'} && ($lgrant->{'error'} // '') =~ /leader/, 'a leader needs no survey allowance');
my $mcp = read_file("$root/scripts/agent_write_mcp.pl");
like($mcp, qr/mcp_team_leader_scope/, 'the server detects a team-leader scope');
like($mcp, qr/status: leader/, 'the privacy scope reports status: leader');
like($mcp, qr/mcp_survey_mark_leader/, 'the server marks a leader scope in the survey state');
my $mcp_docs = read_file("$root/docs/agent-write-mcp.md");
like($mcp_docs, qr/status: leader|team lead.*exempt|leader.*exempt.*survey/i, 'the MCP docs describe the leader exemption');

# ---- a leader message wakes a loitering peasant (await) ---------------------
my ($p5, $pe5) = subs::agent_peasant_register($common, agent => 'pea-5', name => 'Pea Five');
make_path("$base/messages");
write_json("$base/messages/00000001.json", { id => '00000001', from => 'lead-loiter', to => 'pea-5', type => 'note', priority => 'normal', text => 'status please', time => time() });
write_json("$base/messages/00000002.json", { id => '00000002', from => 'lead-loiter', to => 'someone-else', type => 'note', priority => 'normal', text => 'not for pea-5', time => time() });
write_json("$base/messages/00000003.json", { id => '00000003', from => 'pea-5', to => 'lead-loiter', type => 'note', priority => 'normal', text => 'my own note', time => time() });
my ($aw2, $aw2e) = subs::agent_peasant_await($common, 'pea-5', wait => 1, since_id => 0, context_pct => 10);
ok(ref $aw2 eq 'HASH' && !$aw2e, 'a message wakes the awaited peasant') or diag($aw2e // '');
is($aw2->{'woken'}, 'message', 'the await reports a message wake');
ok(ref $aw2->{'messages'} eq 'ARRAY' && @{$aw2->{'messages'}} == 1, 'exactly the addressed message is returned');
is($aw2->{'messages'}[0]{'id'}, '00000001', 'the addressed message is #00000001') if ref $aw2->{'messages'} eq 'ARRAY';
is($aw2->{'messages'}[0]{'text'}, 'status please', 'the message text is returned') if ref $aw2->{'messages'} eq 'ARRAY';
ok($aw2->{'loitering'}, 'a message-woken peasant is still loitering');
ok(subs::agent_peasant_loitering($common, 'pea-5'), 'and its loitering mark stays set');
my ($aw3) = subs::agent_peasant_await($common, 'pea-5', wait => 0, since_id => 3, context_pct => 10);
ok(!ref($aw3) || ($aw3->{'woken'} // '') ne 'message', 'a message at or before since_id does not wake the await');

# ---- cycle and loiter are wired into the MCP and Coding team tools -----------
my $mcp_src = read_file("$root/scripts/agent_write_mcp.pl");
like($mcp_src, qr/'reap','cycle','peasant'/, 'the MCP jawnos_team action enum offers cycle');
like($mcp_src, qr/\$do eq 'cycle' \? 'lead-cycle'/, 'the MCP team tool maps cycle to lead-cycle');
like($mcp_src, qr/loiter\|context\|loop/, 'the MCP peasant ops accept loiter and context');
like($mcp_src, qr/loiter: new message for/, 'the MCP job-loiter wakes on a new addressed message');
my $part29_src = read_file("$root/lib/JawnOS/Manager/Part29.pm");
like($part29_src, qr/heartbeat reap cycle peasant feedback/, 'the Coding team verb accepts cycle');
like($part29_src, qr/\$do eq 'cycle' \? 'lead-cycle'/, 'the Coding team verb maps cycle to lead-cycle');
like($part29_src, qr/loiter\|context\|loop/, 'the Coding peasant ops accept loiter and context');
my $docs2 = read_file("$root/docs/agent-teams.md");
like($docs2, qr/jawnos_team action:"cycle"|team do:"cycle"/, 'docs name the cycle verb');
like($docs2, qr/without a job id/, 'docs name the message wake on job-loiter/await');
like($mcp_docs, qr/`cycle`/, 'the MCP docs name the cycle action');
like($mcp_docs, qr/without a job id ends the job-loiter/, 'the MCP docs name the job-loiter message wake');
# ---- team leaders grant members extended survey budgets --------------------
my ($gt, $gterr) = subs::agent_team_create($common, id => 'grant-team', leader => 'lead-grant');
ok(ref $gt eq 'HASH' && !$gterr, 'grant-team created') or diag($gterr // '');
my ($gm1, $gmerr) = subs::agent_team_add_member($common, 'grant-team', 'member-grant', role => 'worker');
ok(ref $gm1 eq 'HASH' && !$gmerr, 'member-grant added') or diag($gmerr // '');
my ($gr, $gre) = subs::agent_team_survey_grant($common, team => 'grant-team', from => 'lead-grant',
	member => 'member-grant', turns => 4, minutes => 9, reason => 'finish the landing tests');
ok(ref $gr eq 'HASH' && !$gre && $gr->{'grant'}, 'the team leader grants a member a survey extension') or diag($gre // '');
is($gr->{'grant'}{'turns'}, 4, 'the grant records the turns');
is($gr->{'grant'}{'minutes'}, 9, 'and the minutes');
is($gr->{'grant'}{'agent'}, 'member-grant', 'addressed to the member agent id');
ok($gr->{'message_id'}, 'a high-priority notice is sent to the member');
my $grows = subs::agent_team_survey_grants_for($common, 'member-grant');
is(scalar(@$grows), 1, 'the grant is stored for the member');
my ($ngr, $ngre) = subs::agent_team_survey_grant($common, team => 'grant-team', from => 'member-grant',
	member => 'member-grant', turns => 1, minutes => 1);
ok(!$ngr && ($ngre // '') =~ /only the team leader/, 'a non-leader cannot grant a survey extension');
my ($lgr, $lgre) = subs::agent_team_survey_grant($common, team => 'grant-team', from => 'lead-grant',
	member => 'lead-grant', turns => 1, minutes => 1);
ok(!$lgr && ($lgre // '') =~ /is the leader/, 'the leader cannot grant itself');
my ($ugr, $ugre) = subs::agent_team_survey_grant($common, team => 'grant-team', from => 'lead-grant',
	member => 'nobody-here', turns => 1, minutes => 1);
ok(!$ugr && ($ugre // '') =~ /no member/, 'an unknown member is refused');
my ($cgr, $cgre) = subs::agent_team_survey_grant($common, team => 'grant-team', from => 'lead-grant',
	member => 'member-grant', turns => 1, minutes => 1, max_grants => 1);
ok(!$cgr && ($cgre // '') =~ /already has 1 team-leader survey grant/, 'the per-member grant cap is enforced');
my ($taken, $takerr) = subs::agent_team_survey_grant_take($common, 'member-grant');
ok(ref $taken eq 'ARRAY' && !$takerr && scalar(@$taken) == 1, 'the member consumes its pending grant');
is($taken->[0]{'turns'}, 4, 'with the granted turns');
ok($taken->[0]{'consumed_at'} > 0, 'and marks it consumed');
my ($taken2) = subs::agent_team_survey_grant_take($common, 'member-grant');
is(scalar(@{ $taken2 || [] }), 0, 'a consumed grant is not applied twice');
my ($cli_g, $cli_gc) = cli('grant', '--id', 'cli-team', '--from', 'cli-lead', '--member', 'cli-pea', '--turns', '5', '--minutes', '8', '--reason', 'cli grant', '--json');
is($cli_gc, 0, 'the CLI grant exits 0') or diag($cli_g);
like($cli_g, qr/"turns":5/, 'the CLI grant records the turns');
like($cli_g, qr/"minutes":8/, 'and the minutes');
like($cli_g, qr/"agent":"cli-pea"/, 'addressed to the named member');
my $teams_docs = read_file("$root/docs/agent-teams.md");
like($teams_docs, qr/agent_team_survey_grant/, 'docs name the team survey grant rule');
like($teams_docs, qr/agent_teams\.pl grant/, 'docs name the grant CLI');
my $mcp_docs2 = read_file("$root/docs/agent-write-mcp.md");
like($mcp_docs2, qr/team-leader survey extension|leader survey grant|jawnos_team.*grant/i, 'MCP docs name the team-leader survey grant');

done_testing();
