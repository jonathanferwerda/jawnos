#!/usr/bin/perl
# tests-for: lib/JawnOS/Domain/Peasantry.pm lib/JawnOS/Domain/AgentTeams.pm lib/JawnOS/Domain/Loader.pm
# covers:    Team leaders are never idle or available in the peasantry: making
#            an agent leader holds its pool record busy on the team, the pool
#            list omits leaders, take/conscript, register, await and loiter
#            refuse a team leader, and a named leader is not auto-parked.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/../lib";
use File::Path qw(make_path);
use File::Temp qw(tempdir);
use Test::More;

my $root = "$FindBin::Bin/..";
chdir $root or die "cannot chdir to $root: $!";

require JawnOS::Domain::Loader;
require JawnOS::Domain::AgentTeams;
require JawnOS::Domain::Peasantry;

my $common = tempdir(CLEANUP => 1);
make_path("$common/agent-claims");

# ---- a leader created from an idle peasant is held busy on its team ---------
my ($p1, $p1err) = subs::agent_peasant_register($common, agent => 'lead-create', ttl => 60);
ok(ref $p1 eq 'HASH' && !$p1err, 'the future leader starts idle in the pool') or diag($p1err // '');
is($p1->{'status'}, 'idle', 'the pool record starts idle');

my ($team, $terr) = subs::agent_team_create($common, id => 'team-a', leader => 'lead-create');
ok(ref $team eq 'HASH' && !$terr, 'a team with an idle peasant as leader is created') or diag($terr // '');
my $rec = subs::agent_peasant_load($common, 'lead-create');
ok(ref $rec eq 'HASH', 'the leader keeps its pool binding');
is($rec->{'status'}, 'busy', 'the leader record is busy, not idle');
is($rec->{'team_id'}, 'team-a', 'the leader record points at its team');

my ($rows) = subs::agent_peasant_list($common);
is(scalar(grep { ($_->{'agent'} // '') eq 'lead-create' } @$rows), 0, 'the pool list omits a team leader');
my ($idle_rows) = subs::agent_peasant_list($common, status => 'idle');
is(scalar(grep { ($_->{'agent'} // '') eq 'lead-create' } @$idle_rows), 0, 'the idle list omits a team leader');

my ($taken, $take_err) = subs::agent_peasant_take($common, 'lead-create', 'team-b', notify => 0);
ok(!$taken && $take_err, 'a team leader cannot be conscripted into another team');
like($take_err // '', qr/leads team team-a/, 'the take refusal names the team the agent leads');

my ($reg, $reg_err) = subs::agent_peasant_register($common, agent => 'lead-create');
ok(!$reg && $reg_err, 'register refuses a team leader');
like($reg_err // '', qr/leads team team-a/, 'the register refusal names the team the agent leads');

my ($aw, $aw_err) = subs::agent_peasant_await($common, 'lead-create', wait => 0);
ok(!$aw && $aw_err, 'await refuses a team leader');
like($aw_err // '', qr/leads team team-a/, 'the await refusal names the leading team');

my ($lm, $lm_err) = subs::agent_peasant_loiter_mark($common, 'lead-create');
ok(!$lm && $lm_err, 'loiter refuses a team leader');
like($lm_err // '', qr/leads team team-a/, 'the loiter refusal names the leading team');

# ---- taking the lead on a leaderless team holds an idle record as well ------
my ($p2, $p2err) = subs::agent_peasant_register($common, agent => 'lead-set', ttl => 60);
ok(ref $p2 eq 'HASH' && !$p2err, 'a second idle peasant parks') or diag($p2err // '');
my ($lt, $lterr) = subs::agent_team_create($common, id => 'team-b');
ok(ref $lt eq 'HASH' && !$lterr, 'a leaderless team is created') or diag($lterr // '');
my ($set, $set_err) = subs::agent_team_set_leader($common, 'team-b', 'lead-set');
ok(ref $set eq 'HASH' && !$set_err, 'the idle peasant takes the leader seat') or diag($set_err // '');
my $rec2 = subs::agent_peasant_load($common, 'lead-set');
is($rec2->{'status'} // '', 'busy', 'the new leader pool record is busy');
is($rec2->{'team_id'} // '', 'team-b', 'the new leader record points at its team');
my ($taken2, $take2_err) = subs::agent_peasant_take($common, 'lead-set', 'team-a', notify => 0);
ok(!$taken2 && $take2_err, 'the new leader cannot be conscripted by another team');
like($take2_err // '', qr/leads team team-b/, 'the refusal names team-b');

# ---- a member added straight to a team is held busy, not idle ----------------
my ($p3, $p3err) = subs::agent_peasant_register($common, agent => 'member-add', ttl => 60);
ok(ref $p3 eq 'HASH' && !$p3err, 'a worker parks idle before being added') or diag($p3err // '');
my ($add, $add_err) = subs::agent_team_add_member($common, 'team-a', 'member-add');
ok(ref $add eq 'HASH' && !$add_err, 'the worker is added straight to the team') or diag($add_err // '');
my $rec3 = subs::agent_peasant_load($common, 'member-add');
is($rec3->{'status'} // '', 'busy', 'an added member pool record is busy');
is($rec3->{'team_id'} // '', 'team-a', 'an added member record points at the team');

# ---- transferring the leader holds the old leader as a team member ----------
my ($p4, $p4err) = subs::agent_peasant_register($common, agent => 'lead-new', ttl => 60);
ok(ref $p4 eq 'HASH' && !$p4err, 'the incoming leader parks idle') or diag($p4err // '');
my ($xfer, $xfer_err) = subs::agent_team_set_leader($common, 'team-b', 'lead-new');
ok(ref $xfer eq 'HASH' && !$xfer_err, 'the leader seat transfers to the incoming agent') or diag($xfer_err // '');
my $rec4 = subs::agent_peasant_load($common, 'lead-new');
is($rec4->{'status'} // '', 'busy', 'the transferred leader is busy');
is($rec4->{'team_id'} // '', 'team-b', 'the transferred leader points at team-b');
my $old_rec = subs::agent_peasant_load($common, 'lead-set');
is($old_rec->{'status'} // '', 'busy', 'the former leader stays busy as a team member');
is($old_rec->{'team_id'} // '', 'team-b', 'the former leader still points at team-b');
my ($old_list) = subs::agent_peasant_list($common);
is(scalar(grep { ($_->{'agent'} // '') eq 'lead-new' } @$old_list), 0, 'the transferred leader is absent from the pool list');

# ---- a named team leader is not auto-parked in the peasantry ----------------
my $ncommon = tempdir(CLEANUP => 1);
make_path("$ncommon/agent-claims");
my ($nt, $nterr) = subs::agent_team_create($ncommon, id => 'named-team', leader => 'mcp:zed/leader-n');
ok(ref $nt eq 'HASH' && !$nterr, 'a team is created for the naming check') or diag($nterr // '');
my ($nr, $nre) = subs::agent_name_set($ncommon, 'mcp:zed/leader-n', 'Leda');
ok(ref $nr eq 'HASH' && !$nre, 'the team leader takes a name') or diag($nre // '');
ok(!subs::agent_peasant_load($ncommon, 'mcp:zed/leader-n'), 'a named team leader is not parked in the peasantry');

# ---- holding an agent with no pool record creates none ----------------------
subs::agent_peasant_hold_in_team($common, 'no-record', 'team-a');
ok(!subs::agent_peasant_load($common, 'no-record'), 'holding a member with no pool record creates none');

done_testing();
