#!/usr/bin/perl
# tests-for: lib/JawnOS/Domain/ClaimMessages.pm lib/JawnOS/Domain/AgentTeams.pm docs/agent-teams.md
# covers:    Team feedback 00000010: a message addressed to team X lands only in
#            team X's inbox and loiter; team:<id>/all resolves to that team's
#            roster; an unknown team or a non-member team:<id>/<nobody> address
#            is refused instead of falling back to to_agents:[]; an emergency
#            note with a team address stays team-scoped while owner->all and a
#            plain to:"all" emergency still fan out to every agent.

use strict;
use warnings;

use Cwd qw(abs_path);
use File::Path qw(make_path);
use File::Temp qw(tempdir);
use FindBin;
use Test::More;

my $root = abs_path("$FindBin::Bin/..");
require "$root/lib/JawnOS/Domain/AgentTeams.pm";
require "$root/lib/JawnOS/Domain/ClaimMessages.pm";

sub fresh_board {
	my $common = tempdir(CLEANUP => 1);
	make_path("$common/agent-claims/teams", "$common/agent-claims/peasants", "$common/agent-claims/jobs",
		"$common/agent-claims/messages", "$common/agent-claims/delivered");
	return $common;
}

my $common = fresh_board();
subs::agent_team_create($common, id => 'j-kernel', leader => 'mcp:zed/lead-a');
subs::agent_team_add_member($common, 'j-kernel', 'mcp:zed/worker-a', role => 'worker');
subs::agent_team_add_member($common, 'j-kernel', 'mcp:zed/other-a', role => 'worker');
subs::agent_team_create($common, id => 'ricks-team-of-chill', leader => 'mcp:zed/rick');
subs::agent_team_add_member($common, 'ricks-team-of-chill', 'mcp:zed/matt', role => 'worker');

# --- team:<id>/all reaches that roster only, even as an emergency note ---------
my ($m, $err) = subs::agent_team_send($common, 'j-kernel', 'mcp:zed/lead-a',
	'team:j-kernel/all', 'wind down', type => 'note', priority => 'emergency');
ok(ref $m eq 'HASH', 'a team:<id>/all note sends') or diag($err // 'no message');
is_deeply([ sort @{ $m->{'to_agents'} || [] } ], ['mcp:zed/other-a', 'mcp:zed/worker-a'],
	'team:<id>/all resolves to that team roster (minus the sender)');
ok(subs::claim_message_matches_agent($m, 'mcp:zed/worker-a'), 'a member of the team sees the team:<id>/all note');
ok(!subs::claim_message_matches_agent($m, 'mcp:zed/matt'), 'an agent on another team does not see the team:<id>/all note');

# --- the inbox/loiter half: the other team's unread stays empty ---------------
my $mdir = "$common/agent-claims/messages";
my $unread_matt = subs::claim_message_unread({ messages_dir => $mdir, agent => 'mcp:zed/matt', delivered => {} });
is(scalar(@$unread_matt), 0, 'the other team inbox does not carry the team note');
my $unread_worker = subs::claim_message_unread({ messages_dir => $mdir, agent => 'mcp:zed/worker-a', delivered => {} });
is(scalar(@$unread_worker), 1, 'the team member inbox carries it');
is($unread_worker->[0]{'to'}, 'team:j-kernel/all', 'addressed as team:<id>/all');

# --- an unresolvable team member address is refused ---------------------------
my ($bad, $berr) = subs::agent_team_send($common, 'j-kernel', 'mcp:zed/lead-a',
	'team:j-kernel/nobody', 'hello', type => 'note');
ok(!$bad && defined $berr && $berr =~ /not a member/, 'team:<id>/<nobody> is refused') or diag($berr // 'no error');
like($berr // '', qr/team j-kernel: nobody/, 'and the error names the team and the who');
my @after_bad = glob("$mdir/*.json");
is(scalar(@after_bad), 1, 'no message file is written for the refused address');

# --- an unknown team address is refused ---------------------------------------
my ($ghost, $gerr) = subs::agent_team_send($common, 'j-kernel', 'mcp:zed/lead-a',
	'team:ghost/all', 'hello', type => 'note');
ok(!$ghost && defined $gerr && length $gerr, 'team:<unknown>/all is refused') or diag($gerr // 'no error');
like($gerr // '', qr/ghost/, 'and the error names the unknown team');
my @after_ghost = glob("$mdir/*.json");
is(scalar(@after_ghost), 1, 'and no message file is written for the unknown team');

# --- owner->all still reaches the team roster; a plain to:"all" emergency still fans out
my ($own, $oerr) = subs::agent_team_send($common, 'ricks-team-of-chill', 'owner', 'all', 'pack up', type => 'note');
ok(ref $own eq 'HASH', 'owner->all sends') or diag($oerr // 'no message');
is_deeply([ sort @{ $own->{'to_agents'} || [] } ], ['mcp:zed/matt', 'mcp:zed/rick'], 'to:all resolves to the team roster');
ok(subs::claim_message_matches_agent($own, 'mcp:zed/matt'), 'the team sees the owner note');
ok(!subs::claim_message_matches_agent($own, 'mcp:zed/worker-a'), 'another team does not see a plain to:all note');

my ($em, $eerr) = subs::agent_team_send($common, 'ricks-team-of-chill', 'owner', 'all', 'all hands',
	type => 'note', priority => 'emergency');
ok(ref $em eq 'HASH', 'an emergency to:all sends') or diag($eerr // 'no message');
ok(subs::claim_message_matches_agent($em, 'mcp:zed/worker-a'), 'a plain to:all emergency still fans out to every agent');
ok(!subs::claim_message_matches_agent($em, 'owner'), 'and not back to the sender');

done_testing();
