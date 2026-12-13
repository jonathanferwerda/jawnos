# tests-for: lib/JawnOS/Domain/VoiceFunnel.pm lib/JawnOS/Domain/Guide.pm lib/JawnOS/Domain/Loader.pm lib/JawnOS/Domain/GuideChat.pm
# covers:    the fast path for chat questions: spoken and typed
#           questions about the conversation list, the latest
#           message, one person's messages, a word search, one
#           conversation read whole, unread counts and the
#           read-aloud state settle without the model in the watch
#           funnel, the Guide's deterministic rule and its learned
#           fast path, while the parser declines email, pen-room,
#           phone-call, who-is-person, history and command shapes.
#           No send is ever executed: commands decline here and are
#           asserted only at the plan layer in t/1391.

use strict;
use warnings;
use utf8;
$| = 1;
no warnings 'once';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use File::Slurp qw(read_file);
use File::Temp qw(tempfile);
use Mojo::JSON qw(encode_json);
use Mojo::SQLite;
use Mojolicious;
use Mojo::Transaction::HTTP;
use JawnOSTest;

require './perl/gb/03_engines_and_tools.pl';
require './perl/help.pl';
require 'JawnOS/Routes.pm';
require 'JawnOS/Controller/manager_help.pm';

subs::preload('suds_grabber');
local *subs::suds_grabber = sub { return 'chat-query-fixture-key' };

my ($fh, $dbfile) = tempfile('jawnos-chatq-XXXXXX', TMPDIR => 1, UNLINK => 1);
close $fh;
my $sql = Mojo::SQLite->new('sqlite:' . $dbfile);
my $db  = $sql->db;
$db->query('create table mailbox (uuid text, timestamp text, server_time text, body text, app text, manager_file text, status text, project text, club text, team text, community text, contact text, account text, person text, institution text, government text, corporation text, place text, vendor text, event text, ost text, phone text, email text, subject text, attachments text, from_email text, file text, sender text, email_server text, conversation_uuid text, cc text, bcc text, seen text, starred text, thread text, message_id text, in_reply_to text, thread_refs text)');
$db->query('create table settings (setting text, value text, timestamp text, id integer primary key autoincrement, '
	. 'app text, server_time text, device text, browser_tab_id text, uuid text, ost text, subsetting text)');
$db->query('create table people (uuid text, name text, privilege text, status text, created text, ost text, server_time text, app text, roles text, pin_hash text, pin_salt text, pin_set_at text, till_token_hash text, till_token_at text)');
$db->query('create table tickets (uuid text, name text, app text, server_time text)');
$db->query('create table guide_turn (uuid text, timestamp text, server_time text, device text, surface text, topic text, window_app text, question text, answer text, action text, action_args text, action_ok text, action_app text, verdict text, outcome text)');
$db->query('create table cache (timestamp text, server_time text, app text, context text, warranty text, subcontext text, device text, uuid text, ost text, data blob)');
my @st = stat($dbfile);
$gb::database_holder = {
	server_time => &subs::rightNow(),
	database    => $dbfile,
	db          => $db,
	dbh         => $db->dbh,
	sql         => $sql,
	pid         => $$,
	dev         => $st[0],
	ino         => $st[1],
};
$subs::say_quiet = 1;
require 'JawnOS/Domain/Clock.pm';
local *subs::clock_zone_house = sub { 'UTC' };

my $device = &subs::device_setter();
my $now    = ts(2026, 11, 7, 12, 0, 0);
$db->query('insert into settings (setting, value, app, device, uuid, server_time) values (?,?,?,?,?,?)',
	'clock_timezone', 'UTC', 'misc', $device, 'set-clock-zone', $now);

my $set_n = 0;
sub setting {
	my ($app, $setting, $value) = @_;
	$set_n++;
	$db->query('insert into settings (setting, value, app, device, uuid, server_time) values (?,?,?,?,?,?)',
		$setting, $value, $app, $device, 'set-' . $set_n, $now);
}
foreach my $app (qw(testing email_test testings testingser testing_two)) {
	setting($app, 'pos', 'person');
	setting($app, 'uuid', 'uuid-' . $app);
}
setting('testing', 'phone', '555-0101');
setting('testing', 'phones', encode_json([{ value => '555-0111', type => 'work' }]));
setting('testings', 'phone', '555-0102');
setting('email_test', 'phone', '555-0103');
setting('testing_two', 'phone', '555-0104');
# testingser keeps no phone line: a text to them cannot settle a number.

sub person_row {
	my ($app, $name, $uuid) = @_;
	$db->query('insert into people (uuid, name, privilege, status, created, app, roles, pin_hash, till_token_hash) values (?,?,?,?,?,?,?,?,?)',
		$uuid, $name, 'resident', 'active', $now, $app, encode_json([]), '', '');
}
person_row('testing', 'Testing', 'p-testing');
person_row('email_test', 'Email Test', 'p-email');
person_row('testings', 'Testings', 'p-testings');
person_row('testingser', 'Testingser', 'p-testingser');
person_row('testing_two', 'Testing', 'p-testing-two');

$db->query("insert into settings (setting, value, app, device, uuid, server_time) values (?,?,?,?,?,?)",
	'sms_read_aloud', 'testing', '__president', 'all', 'set-read-aloud', $now);

$db->query("insert into tickets (uuid, name, app, server_time) values ('ticket-testing', 'Testing', 'testing', ?)", $now);

my $mail_n = 0;
sub mail_row {
	my ($fields) = @_;
	$mail_n++;
	my %row = (
		uuid => 'chat-' . $mail_n, timestamp => $now, server_time => $now, body => '',
		app => 'mail', manager_file => '', status => 'inbox', project => '', club => '',
		team => '', community => '', contact => '', account => '', person => '',
		institution => '', government => '', corporation => '', place => '', vendor => '',
		event => '', ost => '', phone => '', email => '', subject => '', attachments => '',
		from_email => '', file => '', sender => '', email_server => '', conversation_uuid => '',
		cc => '', bcc => '', seen => '', starred => '', thread => '', message_id => 'msg-' . $mail_n,
		in_reply_to => '', thread_refs => '',
	);
	$row{$_} = $fields->{$_} foreach keys %{$fields};
	if (defined $fields->{'plain'}) {
		$row{'body'} = &subs::note_encrypter('chat-query-fixture-key', $fields->{'plain'});
	}
	if ($fields->{'sealed'}) {
		$row{'body'} = &subs::note_encrypter('another-house-key', 'sealed words must not be spoken');
	}
	my @cols = qw(uuid timestamp server_time body app manager_file status project club team community contact account person institution government corporation place vendor event ost phone email subject attachments from_email file sender email_server conversation_uuid cc bcc seen starred thread message_id in_reply_to thread_refs);
	$db->query('insert into mailbox (' . join(',', @cols) . ') values (' . join(',', ('?') x @cols) . ')',
		map { $row{$_} } @cols);
	return $row{'uuid'};
}

# Testing's ticket thread (with the sms filed under their number joined in).
my $m_ticket_late = mail_row({ timestamp => ts(2026, 11, 7, 10), contact => 'ticket-testing', phone => '5550101', status => 'sent', seen => 'yes', manager_file => 'me-fixture', plain => 'Thanks, I will call before noon.' });
my $m_ticket_new  = mail_row({ timestamp => ts(2026, 11, 7, 9),  contact => 'ticket-testing', phone => '5550101', status => 'inbox', seen => '', plain => 'The roof quote is ready for review.' });
my $m_sms_merged  = mail_row({ timestamp => ts(2026, 11, 7, 8),  phone => '5550101', status => 'inbox', seen => '', plain => 'Texted part of the same thread.' });
my $m_ticket_old  = mail_row({ timestamp => ts(2026, 11, 6, 9),  contact => 'ticket-testing', phone => '5550101', status => 'inbox', seen => 'yes', plain => 'One more thing about the roof.' });
# Testings by sms.
my $m_testings_new = mail_row({ timestamp => ts(2026, 11, 7, 11), phone => '5550102', status => 'inbox', seen => '', plain => 'Lunch at noon tomorrow at the usual place.' });
my $m_testings_old = mail_row({ timestamp => ts(2026, 11, 6, 10), phone => '5550102', status => 'sent', seen => 'yes', manager_file => 'me-fixture', plain => 'See you then.' });
# Email Test, sealed.
my $m_sealed = mail_row({ timestamp => ts(2026, 11, 7, 7), phone => '5550103', status => 'inbox', seen => '', sealed => 1 });
# A group text naming Testings and Testing.
my $m_group = mail_row({ timestamp => ts(2026, 11, 5, 9), phone => '5550102', cc => '5550101', thread => 'mms:thread1', status => 'inbox', seen => '', plain => 'Group lunch poll is open.' });
# LoRa.
my $m_lora = mail_row({ timestamp => ts(2026, 11, 4, 9), contact => 'lora', status => 'inbox', seen => 'yes', plain => 'LoRa mesh hello.' });
# An unknown number.
my $m_unknown = mail_row({ timestamp => ts(2026, 11, 3, 9), phone => '5550199', status => 'inbox', seen => '', plain => 'Unknown caller text.' });
# Rows that must never group into a chat conversation:
my $m_pen   = mail_row({ timestamp => ts(2026, 11, 7, 12, 30), contact => 'pen', person => 'testing', phone => '5550101', status => 'inbox', seen => '', plain => 'Pen room words must not appear.' });
my $m_email = mail_row({ timestamp => ts(2026, 11, 7, 12, 31), email => 'testing@example.com', status => 'inbox', seen => '', plain => 'Email only roof words here.' });
my $m_draft = mail_row({ timestamp => ts(2026, 11, 7, 12, 32), phone => '5550101', status => 'draft', seen => '', plain => 'Draft words never sent.' });
my $m_ignored = mail_row({ timestamp => ts(2026, 11, 7, 12, 33), phone => '5550102', status => 'ignored', seen => '', plain => 'Ignored words too.' });


local *subs::rightNow = sub { $now };

# ------------------------------------------------------------ handled, spoken
my @chat_questions = (
	[ 'List my chats.', qr/^Chats \(6\): Testings \(text;/ ],
	[ 'Show my recent conversations.', qr/^Chats \(6\):/ ],
	[ 'Show me my chats.', qr/^Chats \(6\):/ ],
	[ 'What is my latest chat?', qr/^Latest chat with Testings \(text\): .*Lunch at noon/ ],
	[ 'What is my latest text from Testings?', qr/^Latest chat with Testings \(text\): .*Lunch at noon/ ],
	[ 'What did Testings send me by chat?', qr/^Testings \(text\): 2 messages/ ],
	[ 'What did Testing say in a text?', qr/^Testing \(chat\): 4 messages/ ],
	[ 'What did Email Test send me in a chat?', qr/^Email Test \(text\): 1 message/ ],
	[ 'Read my chat with Testing.', qr/^Testing \(chat, 4 messages\)/ ],
	[ 'Read the conversation with Testings.', qr/^Testings \(text, 2 messages\)/ ],
	[ 'My chat with Testings.', qr/^Testings \(text\): 2 messages/ ],
	[ 'Search my chats for roof.', qr/^2 chat messages matching roof:/ ],
	[ 'Find messages about lunch in my chats.', qr/^2 chat messages matching lunch/ ],
	[ 'How many unread chats do I have?', qr/^6 unread chat messages/ ],
	[ 'How many unread texts with Testings?', qr/^Testings has 1 unread message\./ ],
	[ 'How many chats do I have?', qr/^6 conversations \(10 messages\)/ ],
	[ "Are Testing's texts read aloud?", qr/^Testing's incoming texts are read aloud/ ],
	[ 'Whose texts are read aloud?', qr/^Testing's incoming texts are read aloud/ ],
);
foreach my $case (@chat_questions) {
	my ($text, $expect) = @{$case};
	my $r = eval { &subs::voice_funnel_chat_answer($text, { chip_id => $device }) };
	ok($r && $r->{'handled'} && ($r->{'kind'} // '') eq 'chat', "chat fast path handles: $text");
	like($r->{'speech'} // '', $expect, "chat fast path answers: $text");
}

# ------------------------------------------------------------ params, parsed
{
	my $p = &subs::_voice_funnel_chat_params('What did Testings send me by text?', {});
	is($p->{'mode'} // '', 'person', 'what-did-X-send settles person mode with chat context');
	is($p->{'person'} // '', 'testings', 'for the named person');
	$p = &subs::_voice_funnel_chat_params('Search my chats for roof.', {});
	is($p->{'mode'} // '', 'search', 'search mode');
	is($p->{'q'} // '', 'roof', 'for the spoken words');
	$p = &subs::_voice_funnel_chat_params('Read my chat with Testing.', {});
	is($p->{'mode'} // '', 'read', 'read whole mode');
	$p = &subs::_voice_funnel_chat_params("Are Testings's texts read aloud?", {});
	is($p->{'mode'} // '', 'read_aloud', 'read-aloud state mode');
	is($p->{'person'} // '', 'testings', 'for the named person');
}

# ------------------------------------------------------------ declines
foreach my $text (
	# email shapes stay email_query's
	'How many unread emails do I have?',
	'What is my latest email?',
	'Search my mail for roof.',
	'Read my latest letter.',
	'What is in my inbox?',
	'Show my mailbox.',
	# pen shapes stay pen's
	'What did Pen say in the room?',
	'Show me the pen room.',
	'Read the persona messages in the room.',
	'What did Testing say in the pen room?',
	'Show my pen conversations.',
	# phone-call shapes stay phone's
	'Call Testings.',
	'Phone Testings.',
	'Did Testings leave a voicemail?',
	'What did Testing say on the phone call?',
	'Dial Testings.',
	'Ring Testings.',
	# who-is-person and history shapes stay theirs
	'Who is Testing?',
	"What's Testing's phone number?",
	"What's Testing's birthday?",
	'How old is Testing?',
	'When did I last see Testing?',
	'When did I last talk to Testing by chat?',
	'How do I know Testing?',
	# an ambiguous channel declines: no chat word settles it
	'What did Testing send me?',
	'What did Testings say to me?',
	# commands decline here (plan layer only, t/1391)
	'Send Testings a text saying hello.',
	'Text Testings saying hi.',
	'Send a chat to Testings saying hello.',
	"Read Testing's texts aloud.",
	"Turn on reading Testing's texts aloud.",
	'Stop reading texts aloud.',
	# other panels
	'What is the weather in my chats?',
	'Show my latest photo.',
	'What is on my agenda today?',
	'How many unread emails in my chats?',
) {
	my $params = eval { &subs::_voice_funnel_chat_params($text, { chip_id => $device }) };
	ok(!$params, "the chat fast path declines: $text");
	my $r = eval { &subs::voice_funnel_chat_answer($text, { chip_id => $device }) };
	ok(!$r || !$r->{'handled'}, "the chat answer declines: $text");
}

# ------------------------------------------------------------ through the whole funnel
{
	my $r = eval { &subs::voice_funnel_fast('List my chats.', { chip_id => $device }) };
	ok($r && $r->{'handled'} && ($r->{'kind'} // '') eq 'chat', 'the chain hands the chat list question to chat');
}
{
	my $r = eval { &subs::voice_funnel_fast('What did Testings send me by text?', { chip_id => $device }) };
	ok($r && $r->{'handled'} && ($r->{'kind'} // '') eq 'chat', 'the chain hands what-did-X-send-by-text to chat');
}
foreach my $text (
	'How many unread emails do I have?',
	'Who is Testing?',
	'Call Testings.',
	'What did Pen say in the room?',
	'What did Testing send me?',
	'Send Testings a text saying hello.',
) {
	my $r = eval { &subs::voice_funnel_fast($text, { chip_id => $device }) };
	ok(!$r || ($r->{'kind'} // '') ne 'chat', "the chain leaves it alone: $text");
}

# ------------------------------------------------------------ the Guide's rule
{
	my $rule = eval { &subs::guide_turn_action_rule({ question => 'List my chats.' }) };
	is($rule->{'action'} // '', 'chat_query', 'the Guide rule routes the chat list question');
	is($rule->{'params'}->{'mode'} // '', 'list', 'as the list');
}
{
	my $rule = eval { &subs::guide_turn_action_rule({ question => 'What did Testings send me by chat?' }) };
	is($rule->{'action'} // '', 'chat_query', 'the Guide rule routes what-did-X-send-by-chat');
	is($rule->{'params'}->{'mode'} // '', 'person', 'as that person');
}
{
	my $rule = eval { &subs::guide_turn_action_rule({ question => 'How many unread chats do I have?' }) };
	is($rule->{'action'} // '', 'chat_query', 'the Guide rule routes the unread question');
}
foreach my $text (
	'How many unread emails do I have?',
	'Who is Testing?',
	'Call Testings.',
	'What did Pen say in the room?',
	'What did Testing send me?',
	'Send Testings a text saying hello.',
	'When did I last see Testing?',
) {
	my $rule = eval { &subs::guide_turn_action_rule({ question => $text }) };
	ok(!$rule || ($rule->{'action'} // '') ne 'chat_query', "the Guide rule leaves it alone: $text");
}

# ------------------------------------------------------------ the learned fast path
$db->query("insert into guide_turn (uuid, timestamp, surface, question, answer, action, verdict) values ('turn-chat-1', ?, 'act', 'list my chats', 'Chats (6): Testings.', 'chat_query', '1')", $now);
$db->query("insert into guide_turn (uuid, timestamp, surface, question, answer, action, verdict) values ('turn-chat-2', ?, 'act', 'how many unread chats do i have', '6 unread chat messages.', 'chat_query', '1')", $now);
{
	my $fast = eval { &subs::guide_turn_action_fast({ question => 'List my chats.' }) };
	is($fast->{'action'} // '', 'chat_query', 'a labelled chat turn makes the same question fast');
	is($fast->{'params'}->{'mode'} // '', 'list', 'with the mode the extractor settled');
}
{
	my $fast = eval { &subs::guide_turn_action_fast({ question => 'How many unread chats do I have?' }) };
	is($fast->{'action'} // '', 'chat_query', 'a labelled unread turn makes the same question fast');
	is($fast->{'params'}->{'mode'} // '', 'unread', 'with the unread mode the extractor settled');
}

done_testing();
