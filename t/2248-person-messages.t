#!/usr/bin/perl
# tests-for: lib/JawnOS/Domain/Intelligence.pm lib/JawnOS/Domain/ClaimMessages.pm lib/JawnOS/Domain/AgentTeams.pm lib/JawnOS/Domain/Loader.pm lib/JawnOS/Controller/manager_intelligence.pm lib/JawnOS/Controller/manager_agent_host.pm lib/JawnOS/Routes/manager_intelligence.pm templates/apps/intelligence/claim_board.html.ep templates/ide.html.ep public/js/manager/ide_agent.js scripts/agent_claim.pl perl/utility_jobs.pl perl/help/topics_apps.pl docs/agent-teams.md
# covers:    personal messages from agents to the person (me / Me → My name),
#            the unread badge on the Message button, the notification tick and
#            the Messages chat log in the Message modal.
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
require "$root/lib/JawnOS/Domain/ClaimMessages.pm";
require "$root/lib/JawnOS/Domain/AgentTeams.pm";
require "$root/lib/JawnOS/Domain/Intelligence.pm";

my $JSON = JSON::PP->new->utf8->canonical;
sub slurp {
	my ($path) = @_;
	open(my $fh, '<:raw', $path) or return '';
	local $/;
	my $text = <$fh>;
	close $fh;
	return defined $text ? $text : '';
}
sub put_file {
	my ($path, $content) = @_;
	open(my $fh, '>:raw', $path) or die "write $path: $!";
	print $fh $content;
	close $fh;
}

# ---- shared person-target rules ---------------------------------------------
is(subs::claim_message_person_name('', 'Marie'), 'Marie', 'the person name override wins');
ok(subs::claim_message_person_target('me', 'Marie'), 'me addresses the person');
ok(subs::claim_message_person_target('owner', 'Marie'), 'owner addresses the person');
ok(subs::claim_message_person_target('Marie', 'Marie'), 'the My name spelling addresses the person');
ok(subs::claim_message_person_target('marie ', 'Marie'), 'the My name match ignores case and spaces');
ok(!subs::claim_message_person_target('bob', 'Marie'), 'another agent is not the person');
my $pm = { id => '00000001', from => 'agent-a', to => 'me', person => 1 };
ok(subs::claim_message_is_person($pm, 'Marie'), 'a marked note is a person message');
ok(subs::claim_message_is_person({ to => 'Marie' }, 'Marie'), 'an addressed note is a person message');
ok(!subs::claim_message_is_person({ to => 'bob' }, 'Marie'), 'a note to an agent is not');
ok(subs::claim_message_from_person({ from => 'Marie' }, 'Marie'), 'an outgoing note is from the person');
ok(!subs::claim_message_from_person({ from => 'agent-a' }, 'Marie'), 'an incoming note is not from the person');

# ---- inbox read, unread, seen, notification tick ----------------------------
my $tmp = tempdir(CLEANUP => 1);
my $ac = "$tmp/agent-claims";
make_path("$ac/messages");
put_file("$ac/names.json", $JSON->encode({ 'agent-a' => { agent => 'agent-a', name => 'Alice' } }));
put_file("$ac/messages/00000001.json", $JSON->encode({
	id => '00000001', from => 'agent-a', to => 'me', person => 1, priority => 'high',
	text => 'build is green', time => 1000, type => 'note',
}));
put_file("$ac/messages/00000002.json", $JSON->encode({
	id => '00000002', from => 'agent-b', to => 'Marie', priority => 'normal',
	text => 'question about the deploy', time => 1001,
}));
put_file("$ac/messages/00000003.json", $JSON->encode({
	id => '00000003', from => 'Marie', to => 'team:alpha', text => 'carry on', time => 1002,
}));
put_file("$ac/messages/00000004.json", $JSON->encode({
	id => '00000004', from => 'agent-a', to => 'agent-b', text => 'not for the person', time => 1003,
}));

my $view = subs::intelligence_person_messages($ac, name => 'Marie');
ok($view->{'ok'}, 'the person inbox reads');
is(scalar @{ $view->{'messages'} }, 3, 'two incoming and one outgoing personal messages');
is($view->{'unread'}, 2, 'both incoming messages are unread');
is($view->{'messages'}[0]{'id'}, '00000003', 'the newest message is first');
is($view->{'last_id'}, '00000003', 'the last_id field still names the newest message');
is($view->{'messages'}[2]{'from_name'}, 'Alice', 'the sender name comes from names.json');
ok(!$view->{'messages'}[2]{'outgoing'}, 'the agent note is incoming');
ok($view->{'messages'}[0]{'outgoing'}, 'the person note is outgoing');

my $seen = subs::intelligence_person_message_seen($ac, '', name => 'Marie');
ok($seen->{'ok'}, 'marking seen works');
is($seen->{'unread'}, 0, 'the unread count clears');
my $after = subs::intelligence_person_messages($ac, name => 'Marie');
is($after->{'unread'}, 0, 'nothing is unread after seen');

my @notes;
my $seed = subs::intelligence_person_message_tick(dir => $ac, name => 'Marie', notify => sub { push @notes, [@_]; 1 });
ok($seed->{'ok'}, 'the notification tick runs');
is($seed->{'sent'}, 0, 'the first tick seeds without notifying history');
is(scalar @notes, 0, 'no notification for old messages');

put_file("$ac/messages/00000006.json", $JSON->encode({
	id => '00000006', from => 'agent-a', to => 'me', person => 1, priority => 'emergency',
	text => 'please look at the build', time => 1004,
}));
my $tick = subs::intelligence_person_message_tick(dir => $ac, name => 'Marie', notify => sub { push @notes, [@_]; 1 });
is($tick->{'sent'}, 1, 'a new personal message is notified once');
is(scalar @notes, 1, 'one notification was sent');
is($notes[0][0]{'app'}, 'ide', 'the notification is for the ide app');
like($notes[0][0]{'title'}, qr/Message from Alice/, 'the notification names the sender');
like($notes[0][0]{'message'}, qr/\[emergency\] please look at the build/, 'the notification carries priority and text');
like($notes[0][0]{'dedupe'}, qr/person-message-00000006/, 'the notification is deduped by message id');
my $tick2 = subs::intelligence_person_message_tick(dir => $ac, name => 'Marie', notify => sub { push @notes, [@_]; 1 });
is($tick2->{'sent'}, 0, 'a second tick does not notify the same message again');

# A fresh board with no messages persists an empty notified mark, so the first
# personal message that arrives later is notified instead of seeded as history.
my $fresh = "$tmp/fresh/agent-claims";
make_path("$fresh/messages");
my $fseed = subs::intelligence_person_message_tick(dir => $fresh, name => 'Marie', notify => sub { push @notes, [@_]; 1 });
ok($fseed->{'ok'}, 'the empty board tick runs');
is($fseed->{'sent'}, 0, 'an empty board sends nothing');
put_file("$fresh/messages/00000001.json", $JSON->encode({
	id => '00000001', from => 'agent-a', to => 'me', person => 1,
	text => 'first note', time => 1005,
}));
my $ffirst = subs::intelligence_person_message_tick(dir => $fresh, name => 'Marie', notify => sub { push @notes, [@_]; 1 });
is($ffirst->{'sent'}, 1, 'the first personal message on a fresh board is notified');

# ---- team mailbox marks a note to the person --------------------------------
my $common = "$tmp/common";
mkdir $common;
subs::agent_team_create($common, id => 'alpha', leader => 'lead-a', task => 'alpha');
my ($mh, $err) = subs::agent_team_send($common, 'alpha', 'worker-a', 'me', 'hello person', type => 'note', priority => 'high');
ok(!$err && ref $mh eq 'HASH', 'a team note addressed to me is sent') or diag($err // '');
ok($mh->{'person'} && $mh->{'person'} == 1, 'the team note is marked person');
my ($mt) = subs::agent_team_send($common, 'alpha', 'worker-a', 'team:alpha', 'team only', type => 'note');
ok(!$mt->{'person'}, 'a team-only note is not a person message');

# ---- the board carries the person inbox and unread badge --------------------
my $board = subs::intelligence_claim_board(
	raw => { ok => 1, claims => [], stale => [], worktrees => [], overlaps => [] },
	dir => $ac, person_name => 'Marie',
);
ok($board->{'ok'}, 'the board reads');
is($board->{'person_unread'}, 1, 'the board carries the person unread count');
is($board->{'person_name'}, 'Marie', 'the board carries the person name');
ok((grep { ($_->{'id'} // '') eq '00000006' } @{ $board->{'person_messages'} || [] }), 'the board carries the person messages');
my $sig1 = $board->{'signature'};
subs::intelligence_person_message_seen($ac, '', name => 'Marie');
my $board2 = subs::intelligence_claim_board(
	raw => { ok => 1, claims => [], stale => [], worktrees => [], overlaps => [] },
	dir => $ac, person_name => 'Marie',
);
is($board2->{'person_unread'}, 0, 'the badge clears after seen');
isnt($board2->{'signature'}, $sig1, 'a change in unread moves the board signature');

# ---- source pins ------------------------------------------------------------
my $ctrl = slurp("$root/lib/JawnOS/Controller/manager_intelligence.pm");
like($ctrl, qr/sub action_92047\b/, 'the person messages route action exists');
like($ctrl, qr/sub action_92048\b/, 'the person seen route action exists');
like($ctrl, qr/intelligence_person_messages/, 'the messages action calls the domain');
like($ctrl, qr/intelligence_person_message_seen/, 'the seen action calls the domain');
my $routes = slurp("$root/lib/JawnOS/Routes/manager_intelligence.pm");
like($routes, qr{/manager/intelligence/claims/person/messages}, 'the person messages route is registered');
like($routes, qr{/manager/intelligence/claims/person/messages/seen}, 'the person seen route is registered');
my $host = slurp("$root/lib/JawnOS/Controller/manager_agent_host.pm");
like($host, qr/claim_person_messages\s*=>\s*'action_92047'/, 'the host relays the person messages read');
like($host, qr/claim_person_seen\s*=>\s*'action_92048'/, 'the host relays the person seen write');
my $loader = slurp("$root/lib/JawnOS/Domain/Loader.pm");
like($loader, qr/\bintelligence_person_messages\b/, 'the loader maps the person messages sub');
like($loader, qr/\bintelligence_person_message_tick\b/, 'the loader maps the notification tick');
like($loader, qr/\bclaim_message_person_target\b/, 'the loader maps the person target helper');
my $claim = slurp("$root/scripts/agent_claim.pl");
like($claim, qr/claim_message_person_target/, 'the claim CLI marks a note to the person');
my $utility = slurp("$root/perl/utility_jobs.pl");
like($utility, qr/intelligence_person_message_tick/, 'the utility tick turns personal messages into notifications');
my $boardt = slurp("$root/templates/apps/intelligence/claim_board.html.ep");
like($boardt, qr/ide_claim_message_badge/, 'the Message button renders the unread badge');
like($boardt, qr/person_unread/, 'the badge reads the board unread count');
my $ide = slurp("$root/templates/ide.html.ep");
like($ide, qr/ide_claim_message_log_list/, 'the modal carries the chat log list');
like($ide, qr/No messages from agents yet\./, 'the chat log has an empty state');
like($ide, qr/ide_claim_message_badge/, 'the badge is styled');
like($ide, qr/#ide_claim_message \.ide_claim_message_card \{[^}]*max-height:calc\(100dvh - 32px\)[^}]*overflow:hidden/s, 'the message card is viewport-bounded and keeps its bottom inside the card');
like($ide, qr/#ide_claim_message \.ide_claim_message_log_list \{[^}]*min-height:0[^}]*overflow-y:auto/s, 'the chat log scrolls inside the bounded card');
like($ide, qr/#ide_claims \.claim_team\.is_open \.claim_team_detail[^}]*max-height:calc\(100dvh - 32px\)[^}]*overflow:auto/s, 'the Teams modal is viewport-bounded and scrollable');
my $js = slurp("$root/public/js/manager/ide_agent.js");
like($js, qr/function ideClaimMessageLoad\b/, 'the chat log loader exists');
like($js, qr/function ideClaimMessageMarkSeen\b/, 'the seen marker exists');
like($js, qr{/manager/intelligence/claims/person/messages}, 'the JS reads the person messages');
like($js, qr{/manager/intelligence/claims/person/messages/seen}, 'the JS marks the person messages seen');
like($js, qr/ide_claim_message_reply_btn/, 'an incoming agent message has a reply button');
like($js, qr/ideClaimMessageReplySubmit/, 'the inline reply form has a send handler');
like($js, qr/reply_to/, 'the inline reply sends the parent message id');
like($js, qr/function ideClaimMessagePaintBadge\b/, 'the badge painter exists');
like($js, qr/\Q.prop('hidden', messages.length > 0)\E/, 'the chat log empty state toggles hidden as a boolean property');
like($ide, qr/<textarea name="text" rows="1"/, 'the message field starts one line tall');
like($ide, qr/textarea\[name="text"\] \{[^}]*resize:none/s, 'the message field auto-grows instead of manual resize');
like($ide, qr/ide_claim_message_actions[^}]*ide_claim_message_status[^}]*ide_claim_message_submit/s, 'the sending status sits on the Send button line');
like($ide, qr/ide_claim_message_submit\.is_sent[^}]*background:var\(--success/s, 'a sent Send button turns green');
like($js, qr/function ideClaimMessageAutoGrow\b/, 'the message field auto-grow helper exists');
like($js, qr/function ideClaimMessageMarkSent\b/, 'the message sent marker exists');
like($js, qr/Message sent\./, 'a landed send reports Message sent');
like($js, qr/\}, 4000\)/, 'the sent state lasts 4s before hiding and resetting the button');
like($ctrl, qr/agent_host_forward\(\$host, 'post', '\/manager\/agent\/host\/claims', \\%form, \{ inactivity_timeout => 60/, 'the claims relay waits out a congested board host instead of 400ing at the 10s default');
like($js, qr/ideClaimMessageLoadBusy/, 'the messages panel poll does not overlap itself when the host is slow');
like($js, qr/var THEJAWN_CLAIM_MESSAGE_POLL_MS = 15000;/, 'the message modal poll is a 15s fallback beside the push');
like($js, qr/function ideClaimMessagePushed\b/, 'an agent message push refreshes an open message modal');
like($js, qr/if \(typeof ideClaimMessagePushed === 'function'\) \{ ideClaimMessagePushed\(\); \}/, 'the websocket agent message hook calls the modal refresh');
like($js, qr/data-message-key/, 'an unchanged message list skips the DOM repaint');
like($js, qr/var same = !!opts\.keepScroll && box\.attr\('data-message-key'\) === key;/, 'the repaint skip only applies to a background refresh');
unlike($js, qr/\$\(document\)\.on\('input', '#ide_claim_message textarea\[name="text"\]'/, 'the message textarea no longer has a duplicate input grow handler');
like($js, qr/var overflow = el\.scrollHeight - el\.clientHeight;/, 'the message field grows by its overflow without the auto collapse');
my $help = slurp("$root/perl/help/topics_apps.pl");
like($help, qr/'No messages from agents yet\.'/, 'the help controls name the chat log empty state');
like($help, qr/'Messages'/, 'the help controls name the Messages log');
my $docs = slurp("$root/docs/agent-teams.md");
like($docs, qr/person-state\.json/, 'the agent-teams doc names the person state file');
like($docs, qr/intelligence_person_message_tick/, 'the agent-teams doc names the notification tick');

done_testing();
