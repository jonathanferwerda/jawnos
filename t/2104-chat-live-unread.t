# tests-for: lib/JawnOS/Domain/Sync.pm lib/JawnOS/Manager/Part37.pm lib/JawnOS/Manager/Core2_worker_boot.pm lib/JawnOS/Controller/mail_ws.pm lib/JawnOS/Manager/Part25.pm lib/JawnOS/Controller/manager_misc10.pm templates/mail/chat_recent_group.html.ep templates/apps/chat.html.ep templates/mail/conversation.html.ep public/js/manager/chat.js public/js/manager/chat/05_live.js public/js/mailbox.js public/css/chat.css perl/help/topics_mail.pl
# covers:    an incoming sms or mms updates Chat as it lands - the Recent rail
#           moves and marks the conversation unread, the open thread appends the
#           bubble, and an unread message raises a notification when no thread
#           is on screen.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use File::Slurp qw(read_file);
use JawnOSTest;
use RepoSource;

my $root = repo_root();
sub source { return read_file("$root/$_[0]"); }

require "$FindBin::Bin/../lib/JawnOS/Manager/Part37.pm";

{ package gb; our %mailws; }
{ package FakeMailC;
  sub new { my ($class, $p) = @_; return bless { params => $p }, $class; }
  sub param { my ($self, $k) = @_; return $self->{'params'}->{$k}; }
  sub session { my ($self, $k) = @_; return $self->{'params'}->{$k}; }
}
{ package FakeTx;
  sub new { my ($class) = @_; return bless { sent => [] }, $class; }
  sub send { my ($self, $wire) = @_; push @{$self->{'sent'}}, $wire; return 1; }
}

# ---------------------------------------------------------------- the socket
my $chat_c = FakeMailC->new({
	privilege => 'citizen', chat_live => 1, chat_view => 1,
	phone => '5555550101', mail_contact => 't1',
});
my $chat_address = Manager::mailws_address($chat_c, {});
is($chat_address->{'chat_live'}, 1, 'a Chat thread socket hears every chat message for the rail');
is($chat_address->{'chat_view'}, 1, 'and names the thread it is showing');
is($chat_address->{'contact'}, 't1', 'a ticket person keeps their contact id');
is($chat_address->{'phone'}, '5555550101', 'and the phone line beside it');

my $list_c = FakeMailC->new({ privilege => 'citizen', chat_live => 1 });
my $list_address = Manager::mailws_address($list_c, {});
is($list_address->{'chat_live'}, 1, 'the Chat list socket hears every chat message');
ok(!$list_address->{'chat_view'}, 'without claiming to be reading a thread');
ok(!$list_address->{'phone'} && !$list_address->{'contact'}, 'and without a stale conversation');

is(Manager::mailws_address_matches($chat_address, { phone => '5555550101', contact => 't1' }, undef), 1,
	'a ticket thread catches a text filed on its ticket');
is(Manager::mailws_address_matches($chat_address, { phone => '1036428', contact => 't1' }, undef), 1,
	'even on the person\'s other line');
is(Manager::mailws_address_matches($chat_address, { phone => '5555550102' }, undef), 0,
	'but not another number');
is(Manager::mailws_address_matches($list_address, { phone => '5555550101' }, undef), 0,
	'a list watcher is not the thread viewer');

my $group_c = FakeMailC->new({
	privilege => 'citizen', chat_live => 1, chat_view => 1,
	mail_thread => 'mms:42',
});
my $group_address = Manager::mailws_address($group_c, {});
is($group_address->{'thread'}, 'mms:42', 'a group thread registers its phone thread id');
is(Manager::mailws_address_matches($group_address, { thread => 'mms:42' }, undef), 1,
	'and catches a group message');
is(Manager::mailws_address_matches($group_address, { phone => '5555550101' }, undef), 0,
	'a member\'s one-to-one text is not the group');

# ---------------------------------------------------------------- delivery
my (@marks, @sent);
{
	no warnings 'redefine';
	local *subs::db_update = sub {
		my ($table, $data, $where) = @_;
		push @marks, [ $table, $data, $where ];
		return 1;
	};
	local $gb::mailws = {
		list => { tx => FakeTx->new, address => { chat_live => 1 } },
		view => { tx => FakeTx->new, address => { chat_live => 1, chat_view => 1, phone => '5555550101' } },
		other => { tx => FakeTx->new, address => { chat_live => 1, chat_view => 1, phone => '5555550102' } },
	};
	my ($sent, $viewed) = Manager::mailws_sender({
		uuid => 'u1', phone => '5555550101', status => 'inbox', body => 'hi',
	});
	is($sent, 3, 'every open Chat tab hears a chat message for its rail');
	is($viewed, 1, 'only the thread on screen counts as viewing');
	is(scalar @marks, 1, 'the viewed message is marked read');
	is($marks[0]->[0], 'mailbox', 'in the mailbox table');
	is($marks[0]->[1]->{'seen'}, 'yes', 'as seen');
	is($marks[0]->[2]->{'uuid'}, 'u1', 'for the delivered row');
	my ($sent_out, $viewed_out) = Manager::mailws_sender({
		uuid => 'u2', phone => '5555550101', status => 'sent', body => 'mine',
	});
	is($sent_out, 3, 'an outgoing text still reaches the open chat windows');
	is($viewed_out, 1, 'the open thread matches it, but an outgoing text is not news');
	is(scalar @marks, 1, 'and nothing else is marked read');
	my ($sent_mail, $viewed_mail) = Manager::mailws_sender({
		uuid => 'e1', email => 'testingser@example.com', status => 'inbox', subject => 'Hi',
	});
	is($sent_mail, 0, 'an email does not go to Chat watchers');
	ok(!$viewed_mail, 'and is not a chat message');
}

# ---------------------------------------------------------------- server wiring
my $sync = source('lib/JawnOS/Domain/Sync.pm');
like($sync, qr/my \$ticket_for_app = sub \{/, 'incoming texts resolve the person\'s ticket');
like($sync, qr/\(\$ticket_uuid \? \(contact => \$ticket_uuid\) : \(\)\)/, 'and file on that ticket instead of a null contact');
like($sync, qr/seen => 'no'/, 'a delivered text starts unread');

my $part37 = source('lib/JawnOS/Manager/Part37.pm');
like($part37, qr/my \$chat_msg = \(!\$m->\{'email'\}/, 'mail delivery knows a chat message');
like($part37, qr/return wantarray \? \(\$sent, \$viewed\) : \$sent;/, 'and reports how many tabs are viewing the thread');

my $core = source('lib/JawnOS/Manager/Core2_worker_boot.pm');
like($core, qr/my \(undef, \$viewed\) = &mailws_sender\(\$m\)/, 'the worker reads the viewing count');
like($core, qr/unless \(\$viewed\) \{/, 'and only notifies when no thread is on screen');
like($core, qr/app => \(\$chat_msg \? 'chat' : 'mailbox'\)/, 'a chat notification names the Chat app');

my $mail_ws = source('lib/JawnOS/Controller/mail_ws.pm');
like($mail_ws, qr/\$address->\{'chat_live'\} && !\$address->\{'chat_view'\}/, 'the refresher catches up every conversation for a Chat list');
like($mail_ws, qr/&subs::db_update\('mailbox', \{ seen => 'yes' \}/, 'and the open thread marks caught-up messages read');

my $part25 = source('lib/JawnOS/Manager/Part25.pm');
like($part25, qr/thread, cc, seen/, 'the Recent query reads the seen flag');
like($part25, qr/\$unread\{\$key\}\+\+/, 'and counts a conversation\'s unread incoming texts');
like($part25, qr/template => 'mail\/chat_recent_group'/, 'the live rail fragment renders the shared Recent group');
like($part25, qr/update mailbox set seen = \?/, 'opening a conversation marks its texts read');
like($part25, qr/\$c->stash\('chat_identity'/, 'and tells the template which conversation is on screen');

my $controller = source('lib/JawnOS/Controller/manager_misc10.pm');
like($controller, qr/eq 'recent'/, 'the chat route answers the live Recent fragment');

# ---------------------------------------------------------------- the panel
my $recent_tpl = source('templates/mail/chat_recent_group.html.ep');
like($recent_tpl, qr/data-unread="<%= \$unread %>"/, 'a Recent row carries its unread count');
like($recent_tpl, qr/class="chat_unread_badge"/, 'and draws the unread badge');
like(source('templates/apps/chat.html.ep'), qr/include 'mail\/chat_recent_group'/, 'Chat includes the shared Recent group');
my $conv = source('templates/mail/conversation.html.ep');
like($conv, qr/data-chat-contact="<%= \$chat_ident->\{'contact'\} \|\| '' %>"/, 'the thread names its contact');
like($conv, qr/data-chat-phone="<%= \$chat_ident->\{'phone'\} \|\| '' %>"/, 'its phone line');
like($conv, qr/data-chat-thread="<%= \$chat_ident->\{'thread'\} \|\| '' %>"/, 'and its group thread');

my $chat_js = source('public/js/manager/chat.js');
like($chat_js, qr/05_live\.js/, 'the Chat index names its live part');
my $live_js = source('public/js/manager/chat/05_live.js');
like($live_js, qr/function chatViewingIdentity/, 'the client knows when a thread is on screen');
like($live_js, qr/function chatMessageMatchesThread/, 'and whether a live message belongs to it');
like($live_js, qr/function chatRecentRefresh/, 'and refreshes the Recent rail');
like($live_js, qr/fragment: 'recent'/, 'from the server fragment');

my $mailbox_js = source('public/js/mailbox.js');
like($mailbox_js, qr/address\.chat_live = 1/, 'the Chat socket asks to hear every chat message');
like($mailbox_js, qr/address\.chat_view = 1/, 'and reports the thread on screen');
like($mailbox_js, qr/&mail_thread=' \+ encodeURIComponent/, 'the socket url carries the group thread');
like($mailbox_js, qr/chatMessageMatchesThread\(mailwsWindow, data\)/, 'a message for another chat is not appended');
like($mailbox_js, qr/chatRecentRefresh\(mailwsWindow\)/, 'but the rail refreshes');
like($mailbox_js, qr/chatMessageMatchesThread\(mailwsWindow, v\)/, 'catch-up messages follow the same rule');

my $css = source('public/css/chat.css');
like($css, qr/\.chat_shell \.chat_unread_badge/, 'the unread badge is styled');
like($css, qr/\.chat_recent:not\(\[data-unread="0"\]\)/, 'an unread conversation wears a bolder name');

my $help = source('perl/help/topics_mail.pl');
like($help, qr/an incoming text or picture updates Chat as it lands/i, 'the Chat help describes the live update');
like($help, qr/unread count beside its name/i, 'and the unread count');
like($help, qr/raises a notification as unread news/i, 'and the unread notification');

done_testing();
