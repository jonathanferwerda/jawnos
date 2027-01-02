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
is($notes[0][0]{'conversation'}, 'msg-agent-agent-a', 'the notification names the message conversation');
my $tick2 = subs::intelligence_person_message_tick(dir => $ac, name => 'Marie', notify => sub { push @notes, [@_]; 1 });
is($tick2->{'sent'}, 0, 'a second tick does not notify the same message again');

# The inbox token is each note's stat signature and the rows come from the
# decoded-file cache: a new note appears, a rewritten note decodes again, a
# removed note goes, and a corrupt note is skipped without emptying the inbox.
my $cdir = "$tmp/cached-claims";
make_path("$cdir/messages");
put_file("$cdir/names.json", $JSON->encode({ 'agent-a' => { agent => 'agent-a', name => 'Alice' } }));
put_file("$cdir/messages/00000001.json", $JSON->encode({ id => '00000001', from => 'agent-a', to => 'me', person => 1, text => 'first note', time => 1000 }));
put_file("$cdir/messages/00000002.json", $JSON->encode({ id => '00000002', from => 'agent-b', to => 'Marie', text => 'second note', time => 1001 }));
put_file("$cdir/messages/00000003.json", $JSON->encode({ id => '00000003', from => 'Marie', to => 'team:alpha', text => 'third note', time => 1002 }));
my $vcache = subs::intelligence_person_messages($cdir, name => 'Marie');
is(scalar @{ $vcache->{'messages'} }, 3, 'the inbox reads every note');
my $vcache2 = subs::intelligence_person_messages($cdir, name => 'Marie');
is($vcache2->{'messages'}[0]{'id'}, '00000003', 'an unchanged store answers from cache');
put_file("$cdir/messages/00000007.json", $JSON->encode({ id => '00000007', from => 'agent-b', to => 'me', person => 1, text => 'a fresh note', time => 1007 }));
my $vnew = subs::intelligence_person_messages($cdir, name => 'Marie');
is($vnew->{'messages'}[0]{'id'}, '00000007', 'a new note invalidates the inbox token');
put_file("$cdir/messages/00000001.json", $JSON->encode({ id => '00000001', from => 'agent-a', to => 'me', person => 1, text => 'first note, rewritten', time => 1000 }));
my ($vold) = grep { $_->{'id'} eq '00000001' } @{ subs::intelligence_person_messages($cdir, name => 'Marie')->{'messages'} };
is($vold->{'text'}, 'first note, rewritten', 'a rewritten note is decoded again');
unlink "$cdir/messages/00000002.json" or die "unlink: $!";
my $vdel = subs::intelligence_person_messages($cdir, name => 'Marie');
ok(!(grep { $_->{'id'} eq '00000002' } @{ $vdel->{'messages'} }), 'a removed note leaves the inbox');
put_file("$cdir/messages/00000008.json", '{not json');
my $vbad = subs::intelligence_person_messages($cdir, name => 'Marie');
ok($vbad->{'ok'}, 'a corrupt note does not break the inbox');
is(scalar @{ $vbad->{'messages'} }, 3, 'and a corrupt note is skipped');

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
like($boardt, qr/data-person-unread=/, 'the claims board carries the unread count for the toolbar badge');
unlike($boardt, qr/ide_claim_message_btn/, 'the Message button is no longer in the claims pill row');
my $ide = slurp("$root/templates/ide.html.ep");
like($ide, qr/ide_claim_message_log_list/, 'the modal carries the chat log list');
like($ide, qr/No messages from agents yet\./, 'the chat log has an empty state');
like($ide, qr/ide_claim_message_badge/, 'the badge is styled');
like($ide, qr/class="ide_claim_message_btn"[^>]*data-claim-message="open"/, 'the Message button sits in the IDE toolbar (Claims mode)');
like($ide, qr/<% if \(\$ide_mode eq 'files'\) \{ %>\s*<img id="ide_hamburger"/, 'the file-panel icons (sidebar, New file, Save) show only in Files mode');
like($ide, qr/#ide_claim_message \.ide_claim_message_card \{[^}]*max-width:100%; max-height:100%;[^}]*overflow:hidden/s, 'the message card is bounded to its overlay (a zoomed IDE keeps its top and bottom)');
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
like($js, qr/\Q.prop('hidden', shownRows > 0)\E/, 'the chat log empty state toggles hidden as a boolean property');
like($ide, qr/<textarea name="text" rows="1"/, 'the message field starts one line tall');
like($ide, qr/textarea\[name="text"\] \{[^}]*resize:none/s, 'the message field auto-grows instead of manual resize');
like($ide, qr/ide_claim_message_actions[^}]*ide_claim_message_status[^}]*ide_claim_message_submit/s, 'the sending status sits on the Send button line');
like($ide, qr/ide_claim_message_submit\.is_sent[^}]*background:var\(--success/s, 'a sent Send button turns green');
like($js, qr/function ideClaimMessageAutoGrow\b/, 'the message field auto-grow helper exists');
like($js, qr/function ideClaimMessageMarkSent\b/, 'the message sent marker exists');
like($js, qr/Message sent\./, 'a landed send reports Message sent');
like($js, qr/\}, 4000\)/, 'the sent state lasts 4s before hiding and resetting the button');
like($js, qr/\$\(document\)\.on\('keydown', '#ide_claim_message textarea\[name="text"\]'/, 'Enter in the Message box is handled');
like($js, qr/\$\(document\)\.on\('keydown', '#ide_claim_message textarea\[name="reply_text"\]'/, 'Enter in an inline Reply box is handled');
like($js, qr/if \(e\.key !== 'Enter' \|\| e\.shiftKey \|\| e\.altKey \|\| e\.ctrlKey \|\| e\.metaKey\) \{ return; \}/, 'Shift+Enter (and Alt, Ctrl or Meta with Enter) keeps the browser action, so Shift+Enter adds a new line');
like($js, qr/e\.isComposing \|\| \(e\.originalEvent && e\.originalEvent\.isComposing\) \|\| e\.keyCode === 229/, 'an IME composition leaves Enter to the input method');
like($js, qr/e\.preventDefault\(\);\s*ideClaimMessageSubmit\(\$\(this\)\.closest\('form\.ide_claim_message_form'\)\);/, 'Enter sends through the existing message send handler');
like($js, qr/e\.preventDefault\(\);\s*ideClaimMessageReplySubmit\(\$\(this\)\.closest\('form\.ide_claim_message_reply_form'\)\);/, 'Enter sends an inline reply through the existing reply send handler');
like($js, qr/if \(btn\.prop\('disabled'\)\) \{ return; \}/, 'the send handler refuses a second send while one is in flight');
like($ctrl, qr/agent_host_forward\(\$host, 'post', '\/manager\/agent\/host\/claims', \\%form, \{ connect_timeout => 30, inactivity_timeout => 60, request_timeout => 120 \}\)/, 'the claims relay bounds connect, inactivity and request time so a busy board host does not 400 at the 10s default');
like($ctrl, qr/claims relay ' . \$op . ' to ' . \$host . ' failed/, 'a failed claims relay logs the op, host and transport cause');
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
like($help, qr/'All conversations'/, 'the help controls name the conversation filter');
like($help, qr/'Conversations'/, 'the help controls name the conversation rail');
like($help, qr/'New message'/, 'the help controls name the New message button');
like($help, qr/Enter sends the message from the Message box and from a Reply box/, 'the help topic says Enter sends the message');
like($help, qr/Shift\+Enter adds a new line/, 'the help topic says Shift+Enter adds a new line');
like($help, qr/an IME composition are left to the browser/, 'the help topic says an IME composition keeps Enter');
like(slurp("$root/docs/AGENTS-web.md"), qr/Enter sends the message from the Message\s+box and from an inline Reply box, and Shift\+Enter adds a new line/, 'the web doc records the message modal Enter and Shift+Enter keys');
my $docs = slurp("$root/docs/agent-teams.md");
like($docs, qr/person-state\.json/, 'the agent-teams doc names the person state file');
like($docs, qr/intelligence_person_message_tick/, 'the agent-teams doc names the notification tick');
like($docs, qr/Message modal keyboard: Enter sends, Shift\+Enter adds a new line/, 'the agent-teams doc records the Message modal Enter and Shift+Enter keys');

like($ide, qr/Ferwerda charm rule: a modal never exceeds the web UI/, 'the modal bound is written as a Ferwerda charm rule');
like($ide, qr/<aside class="ide_claim_message_rail">.*?ide_claim_message_filter_select.*?name="agent".*?name="team".*?name="priority".*?ide_claim_message_conv_list/s, 'the Conversations dropdown, relevant Agent/Team list and Priority sit in the left rail above the conversation list');
unlike($ide, qr/name="target"/, 'the Send to radio buttons are gone (the Conversations dropdown picks the target)');
like($js, qr/function ideClaimMessageTarget\b/, 'the target kind follows the Conversations dropdown or the open conversation');
like($js, qr/function ideClaimMessageNewVisibility\b/, 'New message hides when the composer is already empty and nothing is selected');
like($ide, qr/form="ide_claim_message_form"/, 'the left-rail pickers submit with the message form');
like($ide, qr/#ide_claim_report \.ide_claim_report_card \{[^}]*max-height:100%/s, 'the report card is bounded to its overlay too');
like($ide, qr/#ide_claim_message \{ position:fixed; inset:var\(--taskbar_top_h, 0px\) 0 var\(--taskbar_bottom_h, 0px\) 0;/, 'the message overlay stops at the taskbar edge');
like($ide, qr/#ide_claim_report \{ position:fixed; inset:var\(--taskbar_top_h, 0px\) 0 var\(--taskbar_bottom_h, 0px\) 0;/, 'the report overlay stops at the taskbar edge');
like($ide, qr/#ide_claim_detail \{ --ide-accent:#2f6feb; position:fixed; inset:var\(--taskbar_top_h, 0px\) 0 var\(--taskbar_bottom_h, 0px\) 0;/, 'the claims detail overlay stops at the taskbar edge');
like($ide, qr/#ide_claims \.claim_team\.is_open::before, #ide_claims \.claim_team\.is_closing::before \{ content:''; position:fixed; inset:var\(--taskbar_top_h, 0px\) 0 var\(--taskbar_bottom_h, 0px\) 0;/, 'the open-team backdrop stops at the taskbar edge');
my $charm = slurp("$root/docs/ferwerda-charm-roadmap.md");
like($charm, qr/Nothing covers the taskbar unless it is set to autohide/, 'the Ferwerda charm roadmap records the taskbar rule');
like($ide, qr/#ide_claim_detail \.claim_job_detail_inner \{[^}]*height:min\(800px, 100%\);[^}]*max-height:100%/s, 'the job detail card is bounded to its overlay too');

# ---- conversation tokens for the chat panel ---------------------------------
is(subs::intelligence_person_message_conversation({ from => 'agent-a', to => 'me' }, {}, { 'agent-a' => 'Alice' })->{'token'}, 'msg-agent-agent-a', 'an individual agent message has its own conversation token');
is(subs::intelligence_person_message_conversation({ from => 'agent-a', to => 'me' }, {}, { 'agent-a' => 'Alice' })->{'kind'}, 'agent', 'an agent note is an individual conversation');
is(subs::intelligence_person_message_conversation({ from => 'agent-a', to => 'me' }, {}, { 'agent-a' => 'Alice' })->{'name'}, 'Alice', 'the conversation is named with the agent name');
is(subs::intelligence_person_message_conversation({ from => 'Marie', to => 'team:alpha', outgoing => 1 })->{'token'}, 'msg-team-alpha', 'a note to a team is a team conversation');
is(subs::intelligence_person_message_conversation({ from => 'Marie', to => 'team:alpha', outgoing => 1 })->{'kind'}, 'team', 'a note to a team is kind team');
is(subs::intelligence_person_message_conversation({ from => 'Marie', to => 'all', outgoing => 1, team_id => 'alpha' })->{'token'}, 'msg-all-all', 'a broadcast to all agents is one All conversation');
is(subs::intelligence_person_message_conversation({ from => 'Marie', to => 'leader', outgoing => 1, team_id => 'alpha' })->{'token'}, 'msg-leader-alpha', 'a note to a team leader is that team leader conversation');
is(subs::intelligence_person_message_conversation({ from => 'lead-a', to => 'me' }, { 'lead-a' => 'alpha' }, {})->{'token'}, 'msg-leader-alpha', 'a team leader note lands in the same Team leader conversation');
my $cvdm = subs::intelligence_person_message_conversation({ from => 'Marie', to => 'team:alpha/worker-a', outgoing => 1 }, { 'lead-a' => 'alpha' }, { 'worker-a' => 'Wanda' });
is($cvdm->{'token'}, 'msg-agent-worker-a', 'a note to one team member is an individual conversation');
is($cvdm->{'name'}, 'Wanda', 'the individual conversation uses the agent name');
is($view->{'messages'}[0]{'conversation'}, 'msg-team-alpha', 'an outgoing team note carries its conversation token');
is($view->{'messages'}[2]{'conversation'}, 'msg-agent-agent-a', 'an incoming agent note carries its conversation token');
ok($view->{'messages'}[2]{'unread'}, 'an unread incoming note is flagged per row');

my $convdir = "$tmp/conv/agent-claims";
make_path("$convdir/messages", "$convdir/teams");
put_file("$convdir/teams/alpha.json", $JSON->encode({ id => 'alpha', leader => 'lead-a', members => { 'lead-a' => { agent => 'lead-a', role => 'leader' }, 'worker-a' => { agent => 'worker-a', role => 'worker' } }, task => 'alpha' }));
put_file("$convdir/names.json", $JSON->encode({ 'lead-a' => { agent => 'lead-a', name => 'Lea' }, 'worker-a' => { agent => 'worker-a', name => 'Wanda' } }));
put_file("$convdir/messages/00000001.json", $JSON->encode({ id => '00000001', from => 'lead-a', to => 'me', person => 1, text => 'lead note', time => 2000 }));
put_file("$convdir/messages/00000002.json", $JSON->encode({ id => '00000002', from => 'worker-a', to => 'me', person => 1, team_id => 'alpha', text => 'team note', time => 2001 }));
put_file("$convdir/messages/00000003.json", $JSON->encode({ id => '00000003', from => 'Marie', to => 'leader', team_id => 'alpha', text => 'to the lead', time => 2002 }));
put_file("$convdir/messages/00000004.json", $JSON->encode({ id => '00000004', from => 'Marie', to => 'all', team_id => 'alpha', text => 'to everyone', time => 2003 }));
my $cview = subs::intelligence_person_messages($convdir, name => 'Marie');
my %by_id = map { ($_->{'id'} => $_) } @{ $cview->{'messages'} || [] };
is($by_id{'00000001'}{'conversation'}, 'msg-leader-alpha', 'a team leader note lands in the team leader conversation');
is($by_id{'00000002'}{'conversation'}, 'msg-team-alpha', 'a team mailbox note lands in the team conversation');
is($by_id{'00000003'}{'conversation'}, 'msg-leader-alpha', 'a note to the leader uses the same team leader conversation');
is($by_id{'00000004'}{'conversation'}, 'msg-all-all', 'a broadcast to all agents is the All conversation');
is($by_id{'00000003'}{'conversation_kind'}, 'leader', 'the leader conversation is kind leader');

like($ide, qr/ide_claim_message_filter_select/, 'the modal has a conversation filter dropdown');
like($ide, qr/ide_claim_message_conv_list/, 'the modal has a conversation list rail');
like($ide, qr/ide_claim_message_list_toggle/, 'the modal has a mobile list toggle');
like($ide, qr/grid-template-columns:minmax\(150px, 1fr\) minmax\(0, 2\.6fr\)/, 'the conversation pane takes about three quarters of the modal');
like($ide, qr/All conversations/, 'the filter names all conversations');
like($js, qr/function ideClaimMessageConversations\b/, 'the JS groups messages into conversations');
like($js, qr/function ideClaimMessageNotice\b/, 'the JS opens the modal at a conversation from a notice');
like($js, qr/msg-/, 'the conversation token prefix is msg-');
my $toast = slurp("$root/public/js/manager/notifications_toast.js");
like($toast, qr/function jawnosNotificationConversationOpen\b/, 'a notice press opens the conversation it names');
like($toast, qr/data-notice-conversation/, 'the notice card remembers its conversation');
like($toast, qr/conversation && typeof appWindowOpener === 'function'/, 'a conversation notice opens the app window, not the appointment wrapper');
my $back = slurp("$root/public/js/manager/manager/09_app_back.js");
like($back, qr/ideClaimMessageNotice/, 'the /manager?app=ide&conversation= deep link opens the message conversation');
like($back, qr/appWindowOpener\(app, timestamp \|\| jawnosWindowTimestamp\(\), \{ visible: 'yes' \}\)/, 'the conversation deep link opens the app window, not the appointment wrapper');
my $notify = slurp("$root/lib/JawnOS/Domain/Notify.pm");
like($notify, qr/conversation => \$conversation/, 'the notification frame carries the conversation');
my $ntpl = slurp("$root/templates/notification.html.ep");
like($ntpl, qr/conversation="<%= \$n->\{'conversation'\}/, 'the notification row carries its conversation');

done_testing();
