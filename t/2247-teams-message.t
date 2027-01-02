#!/usr/bin/perl
# tests-for: lib/JawnOS/Domain/Intelligence.pm lib/JawnOS/Domain/Loader.pm lib/JawnOS/Controller/manager_intelligence.pm lib/JawnOS/Controller/manager_agent_host.pm lib/JawnOS/Routes/manager_intelligence.pm templates/apps/intelligence/claim_board.html.ep templates/ide.html.ep public/js/manager/ide_agent.js perl/help/topics_apps.pl docs/agent-teams.md
# covers:    the Teams board Message button and route: sending a note to all
#            running agents, one agent, a team or a team leader with a priority,
#            through the team mailbox or a direct claim note.
#
# suite: fresh-perl

use strict;
use warnings;
use utf8;

use Cwd qw(abs_path);
use File::Path qw(make_path);
use File::Temp qw(tempdir);
use FindBin;
use JSON::PP ();
use Test::More;

my $root = abs_path("$FindBin::Bin/..");
chdir $root or die "cannot chdir to $root: $!";
delete $ENV{'JAWNOS_AGENT'};
require "$root/lib/JawnOS/Domain/Loader.pm";
require "$root/lib/JawnOS/Domain/AgentTeams.pm";
require "$root/lib/JawnOS/Domain/Peasantry.pm";
require "$root/lib/JawnOS/Domain/Intelligence.pm";

my $JSON = JSON::PP->new->utf8;
sub slurp {
	my ($path) = @_;
	open(my $fh, '<:raw', $path) or return '';
	local $/;
	my $text = <$fh>;
	close $fh;
	return defined $text ? $text : '';
}

# ---- source pins ------------------------------------------------------------
my $ctrl = slurp("$root/lib/JawnOS/Controller/manager_intelligence.pm");
like($ctrl, qr/sub action_92046\b/, 'the message route action lives in the controller');
like($ctrl, qr/intelligence_claim_message_send/, 'the message action calls the domain');
my $routes = slurp("$root/lib/JawnOS/Routes/manager_intelligence.pm");
like($routes, qr{/manager/intelligence/claims/message}, 'the message route is registered');
my $host = slurp("$root/lib/JawnOS/Controller/manager_agent_host.pm");
like($host, qr/claim_message\s*=>\s*'action_92046'/, 'the host relays the message action');
my $loader = slurp("$root/lib/JawnOS/Domain/Loader.pm");
like($loader, qr/\bintelligence_claim_message_send\b/, 'the loader maps the message domain sub');
my $domain = slurp("$root/lib/JawnOS/Domain/Intelligence.pm");
like($domain, qr/sub intelligence_claim_message_send\b/, 'the domain defines the message sub');

my $board = slurp("$root/templates/apps/intelligence/claim_board.html.ep");
like($board, qr/data-person-unread=/, 'the board carries the unread count for the toolbar Message badge');
my $ide = slurp("$root/templates/ide.html.ep");
like($ide, qr/ide_claim_message_btn/, 'the IDE toolbar carries the Message button');
like($ide, qr/data-claim-message="open"/, 'the Message button opens the overlay');
like($ide, qr/id="ide_claim_message"/, 'the message overlay lives beside the board');
like($ide, qr/name="conversation_filter"/, 'the overlay has a Conversation dropdown that picks the target');
unlike($ide, qr/name="target"/, 'no radio target field remains (the dropdown picks it)');
like($ide, qr/value="all"/, 'the overlay can send to all agents');
like($ide, qr/value="agent"/, 'the overlay can send to an individual');
like($ide, qr/value="team"/, 'the overlay can send to a team');
like($ide, qr/value="leader"/, 'the overlay can send to a team leader');
like($ide, qr/value="emergency"/, 'the overlay has an emergency priority');
like($ide, qr/#ide_claim_message\[hidden\]/, 'the message overlay is styled');
like($ide, qr/#ide_claims \.claim_team\.is_open \.claim_team_detail[^}]*max-height:calc\(100dvh - 32px\)[^}]*overflow:auto/s, 'the Teams modal stays inside the window');
my $js = slurp("$root/public/js/manager/ide_agent.js");
like($js, qr/function ideClaimMessageOpen\b/, 'the message overlay has an open function');
like($js, qr/function ideClaimMessageSubmit\b/, 'the message overlay has a submit function');
like($js, qr{/manager/intelligence/claims/message}, 'the overlay posts the message route');
like($js, qr/ide_claim_message_btn/, 'the Message button click is bound by delegation');
my $help = slurp("$root/perl/help/topics_apps.pl");
like($help, qr/'Message agents'/, 'the help controls name the message overlay');
like($help, qr/'Team leader'/, 'the help controls list the Team leader target');
my $docs = slurp("$root/docs/agent-teams.md");
like($docs, qr{claims/message}, 'the agent-teams doc names the message route');

# ---- domain behaviour on a temp board ---------------------------------------
my $repo = tempdir(CLEANUP => 1);
my $common = "$repo/.git";
mkdir $common;
subs::agent_team_create($common, id => 'alpha', leader => 'lead-a', task => 'alpha');
subs::agent_team_add_member($common, 'alpha', 'work-a1', role => 'worker');
subs::agent_peasant_register($common, agent => 'idle-p', note => 'waiting');

sub all_messages {
	my $mdir = "$common/agent-claims/messages";
	opendir(my $dh, $mdir) or return ();
	my @rows;
	for my $name (sort grep { /^\d+\.json$/ } readdir($dh)) {
		open(my $fh, '<:raw', "$mdir/$name") or next;
		local $/;
		my $raw = <$fh>;
		close $fh;
		my $m = eval { $JSON->decode($raw // '') };
		push @rows, $m if ref $m eq 'HASH';
	}
	closedir $dh;
	return @rows;
}

my $res = subs::intelligence_claim_message_send(common => $common, target => 'team', team => 'alpha', text => 'stand down', priority => 'high', from => 'owner');
ok($res->{'ok'}, 'a team message is sent') or diag($res->{'error'} // '');
is($res->{'count'}, 1, 'one team message sent');
is($res->{'priority'}, 'high', 'priority kept');
my @msgs = all_messages();
my ($m1) = grep { ($_->{'team_id'} // '') eq 'alpha' && ($_->{'text'} // '') eq 'stand down' } @msgs;
ok($m1, 'the team message is stored in the shared messages dir');
is($m1->{'to'}, 'team:alpha', 'team target records team:alpha');
is($m1->{'type'}, 'note', 'the message is a note');
ok((grep { $_ eq 'work-a1' } @{ $m1->{'to_agents'} || [] }), 'the team message names the members');
ok(subs::claim_message_matches_agent($m1, 'work-a1'), 'a high message matches the member for piggyback');
ok(!subs::claim_message_matches_agent($m1, 'outside'), 'it does not match an outside agent');

my $res2 = subs::intelligence_claim_message_send(common => $common, target => 'leader', team => 'alpha', text => 'lead up', priority => 'normal');
ok($res2->{'ok'}, 'a leader message is sent');
@msgs = all_messages();
my ($m2) = grep { ($_->{'text'} // '') eq 'lead up' } @msgs;
is($m2->{'to'}, 'leader', 'leader target records leader');
ok((grep { $_ eq 'lead-a' } @{ $m2->{'to_agents'} || [] }), 'the leader message names the leader');

my $res3 = subs::intelligence_claim_message_send(common => $common, target => 'agent', agent => 'work-a1', text => 'one to one');
ok($res3->{'ok'}, 'an individual team member is messaged');
@msgs = all_messages();
my ($m3) = grep { ($_->{'text'} // '') eq 'one to one' } @msgs;
is($m3->{'to'}, 'team:alpha/work-a1', 'a team member is addressed through the team');
is($m3->{'team_id'}, 'alpha', 'the member note stays on the team');

my $res4 = subs::intelligence_claim_message_send(common => $common, target => 'agent', agent => 'idle-p', text => 'parked hello', priority => 'emergency');
ok($res4->{'ok'}, 'a parked worker is messaged directly');
@msgs = all_messages();
my ($m4) = grep { ($_->{'text'} // '') eq 'parked hello' } @msgs;
is($m4->{'to'}, 'idle-p', 'the direct note addresses the worker');
is_deeply($m4->{'to_agents'}, ['idle-p'], 'the direct note names the worker');
ok(!defined $m4->{'team_id'}, 'the direct note carries no team');

my $reply = subs::intelligence_claim_message_send(common => $common, target => 'agent', agent => 'work-a1', text => 'reply to the team note', reply_to => $m3->{'id'});
ok($reply->{'ok'}, 'a reply to a team message is sent') or diag($reply->{'error'} // '');
@msgs = all_messages();
my ($reply_msg) = grep { ($_->{'text'} // '') eq 'reply to the team note' } @msgs;
is($reply_msg->{'reply_to'}, $m3->{'id'}, 'the team reply keeps the parent message id');
is($reply_msg->{'type'}, 'reply', 'the team reply is typed as a reply');

my $direct_reply = subs::intelligence_claim_message_send(common => $common, target => 'agent', agent => 'idle-p', text => 'reply to the direct note', reply_to => $m4->{'id'});
ok($direct_reply->{'ok'}, 'a reply to a direct message is sent') or diag($direct_reply->{'error'} // '');
@msgs = all_messages();
my ($direct_reply_msg) = grep { ($_->{'text'} // '') eq 'reply to the direct note' } @msgs;
is($direct_reply_msg->{'reply_to'}, $m4->{'id'}, 'the direct reply keeps the parent message id');
is($direct_reply_msg->{'type'}, 'reply', 'the direct reply is typed as a reply');

my $res5 = subs::intelligence_claim_message_send(common => $common, target => 'all', text => 'everyone please look', priority => 'emergency');
ok($res5->{'ok'}, 'the all target broadcasts');
is($res5->{'count'}, 2, 'all reaches the team and the parked worker');
@msgs = all_messages();
my @all = grep { ($_->{'text'} // '') eq 'everyone please look' } @msgs;
is(scalar @all, 2, 'one note per team and direct group');
ok((grep { ($_->{'team_id'} // '') eq 'alpha' && ($_->{'to'} // '') eq 'all' } @all), 'the team gets an all note');
ok((grep { ($_->{'to'} // '') eq 'idle-p' } @all), 'the parked worker gets the broadcast');

my $bad1 = subs::intelligence_claim_message_send(common => $common, target => 'team', team => 'nope', text => 'x');
ok(!$bad1->{'ok'}, 'an unknown team is refused');
my $bad2 = subs::intelligence_claim_message_send(common => $common, target => 'agent', text => 'x');
ok(!$bad2->{'ok'}, 'an agent target wants an agent');
my $bad3 = subs::intelligence_claim_message_send(common => $common, target => 'all', text => '   ');
ok(!$bad3->{'ok'}, 'an empty message is refused');
my $bad4 = subs::intelligence_claim_message_send(common => $common, target => 'bogus', text => 'x');
ok(!$bad4->{'ok'}, 'an unknown target is refused');

# ---- team rows: newest 60 per team, ascending, from the decoded-file cache ---
my $troot = tempdir(CLEANUP => 1);
my $tc = "$troot/agent-claims";
make_path("$tc/teams", "$tc/messages");
sub put_json {
	my ($path, $data) = @_;
	open(my $fh, '>:raw', $path) or die "write $path: $!";
	print $fh $JSON->encode($data);
	close $fh;
}
for my $id (qw(alpha beta gamma)) {
	put_json("$tc/teams/$id.json", { id => $id, leader => 'lead-a', members => { 'lead-a' => { agent => 'lead-a', role => 'leader' } }, task => $id });
}
my $n = 0;
for my $team ('alpha', 'beta') {
	my $want = $team eq 'alpha' ? 70 : 5;
	for (1 .. $want) {
		$n++;
		my $id = sprintf('%08d', $n);
		put_json("$tc/messages/$id.json", { id => $id, team_id => $team, from => 'work-a1', to => "team:$team", text => "note $n", time => 1000 + $n, type => 'note' });
	}
}
my $rows = subs::intelligence_team_rows($tc);
is(scalar @$rows, 3, 'every team has a row');
my %by_team = map { ($_->{'id'} => $_) } @$rows;
my $amsgs = $by_team{'alpha'}{'messages'} || [];
is(scalar @$amsgs, 60, 'a team keeps only its newest 60 messages');
is($amsgs->[0]{'id'}, sprintf('%08d', 11), 'the newest 60 start at note 11');
is($amsgs->[-1]{'id'}, sprintf('%08d', 70), 'and end at the newest note');
is(scalar @{ $by_team{'beta'}{'messages'} || [] }, 5, 'a short team keeps all its notes');
is(scalar @{ $by_team{'gamma'}{'messages'} || [] }, 0, 'a team with no notes is empty');
$n++;
put_json("$tc/messages/" . sprintf('%08d', $n) . '.json', { id => sprintf('%08d', $n), team_id => 'beta', from => 'work-a1', to => 'team:beta', text => 'fresh note', time => 2000, type => 'note' });
my $rows2 = subs::intelligence_team_rows($tc);
my %by_team2 = map { ($_->{'id'} => $_) } @$rows2;
is(scalar @{ $by_team2{'beta'}{'messages'} || [] }, 6, 'a new note appears on the next read');
is($by_team2{'beta'}{'messages'}[5]{'text'}, 'fresh note', 'and is the newest at the end');
put_json("$tc/messages/" . sprintf('%08d', $n) . '.json', { id => sprintf('%08d', $n), team_id => 'beta', from => 'work-a1', to => 'team:beta', text => 'fresh note, edited', time => 2000, type => 'note' });
my $rows3 = subs::intelligence_team_rows($tc);
my %by_team3 = map { ($_->{'id'} => $_) } @$rows3;
is($by_team3{'beta'}{'messages'}[5]{'text'}, 'fresh note, edited', 'an edited note is decoded again');


done_testing();
