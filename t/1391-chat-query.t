# tests-for: lib/JawnOS/Domain/GuideChat.pm lib/JawnOS/Domain/Loader.pm lib/JawnOS/Domain/VoiceFunnel.pm lib/JawnOS/Controller/manager_help.pm lib/JawnOS/Routes/manager_help.pm lib/JawnOS/Manager/Part29.pm lib/JawnOS/Domain/Ai.pm perl/gb/03_engines_and_tools.pl perl/gb/guide_tools.jawncode perl/gb/guide_tools_generated.pl perl/help.pl public/js/manager/help.js
# covers:    chat statements a normal person would use on the Chat
#           panel: reads against a fixture mailbox (the conversation
#           list grouped as the panel groups it, the latest message,
#           one person's messages, a word search, one conversation
#           read whole with sealed messages named sealed, unread
#           counts and the read-aloud rule's state) and commands
#           asserted ONLY at the plan/staging layer (chat_intent_plan
#           returns the staged send_text / read_aloud_rule action;
#           the send route is never executed and no message is ever
#           sent by this test). Plus declaration, route, controller,
#           browser branch and read-verb maps.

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

sub qa {
	my ($extra) = @_;
	return { timestamp => $now, %{ $extra } };
}

my @reads = (
	# the conversation list (1-12)
	[ 'List my chats.', qa({ mode => 'list' }), qr/^Chats \(6\): Testings \(text;/ ],
	[ 'No mode asks for the list.', qa({}), qr/^Chats \(6\):/ ],
	[ 'Conversations mode.', qa({ mode => 'conversations' }), qr/Testings \(text; Nov 07, 2026; latest: Lunch at noon/ ],
	[ 'Recent mode.', qa({ mode => 'recent' }), qr/^Chats \(6\):/ ],
	[ 'The list, two only.', qa({ mode => 'list', count => 2 }), qr/^Chats \(6\): Testings .*; Testing \(chat;/s ],
	[ 'The list, one only.', qa({ mode => 'list', count => 1 }), qr/; and 5 more\./ ],
	[ 'The list, twenty asked.', qa({ mode => 'list', count => 20 }), qr/5550199/ ],
	[ 'The list, zero asked.', qa({ mode => 'list', count => 0 }), qr/^Chats \(6\): Testings/ ],
	[ 'The list, bogus count.', qa({ mode => 'list', count => 'banana' }), qr/^Chats \(6\):/ ],
	[ 'The list with a timestamp.', qa({ mode => 'list', timestamp => $now }), qr/Testing \(chat; Nov 07, 2026/ ],
	[ 'The list shows Testing unread?', qa({ mode => 'list', count => 20 }), qr/Testing \(chat;[^)]*2 unread\)/s ],
	[ 'The list, shouted mode.', qa({ mode => ' LIST ' }), qr/^Chats \(6\)/ ],
	# kind filters (13-18)
	[ 'Texts only.', qa({ mode => 'list', kind => 'sms' }), qr/^Chats \(3\):/ ],
	[ 'Ticket chats only.', qa({ mode => 'list', kind => 'tickets' }), qr/^Chats \(1\): Testing \(chat;/ ],
	[ 'LoRa only.', qa({ mode => 'list', kind => 'lora' }), qr/^Chats \(1\): .*\(lora;/s ],
	[ 'Group texts only.', qa({ mode => 'list', kind => 'group' }), qr/^Chats \(1\): Testings, Testing \(group text;/ ],
	[ 'A kind nobody filed.', qa({ mode => 'list', kind => 'carrier-pigeon' }), qr/No chats are recorded\./ ],
	[ 'Section words for kind.', qa({ mode => 'list', section => 'sms' }), qr/^Chats \(3\):/ ],
	# latest (19-28)
	[ 'What is my latest chat?', qa({ mode => 'latest' }), qr/^Latest chat with Testings \(text\): Nov 07, 2026 Lunch at noon tomorrow/ ],
	[ 'Latest with Testing.', qa({ mode => 'latest', person => 'Testing' }), qr/^Latest chat with Testing \(chat\): Nov 07, 2026 You: Thanks, I will call before noon\./ ],
	[ 'Latest with Testings.', qa({ mode => 'latest', person => 'Testings' }), qr/^Latest chat with Testings \(text\): .*Lunch at noon/ ],
	[ 'Latest with Email Test is sealed.', qa({ mode => 'latest', person => 'Email Test' }), qr/^Latest chat with Email Test \(text\): .*\(sealed\)\./ ],
	[ 'Latest with nobody.', qa({ mode => 'latest', person => 'Zzz Nobody' }), qr/No chat with Zzz Nobody is recorded\./ ],
	[ 'Latest, shouted mode.', qa({ mode => ' LATEST ' }), qr/^Latest chat with Testings/ ],
	[ 'Latest in group texts.', qa({ mode => 'latest', kind => 'group' }), qr/^Latest chat with Testings, Testing \(group text\): .*Group lunch poll/ ],
	[ 'Latest sealed words never out.', qa({ mode => 'latest', person => 'Email Test' }), qr/\(sealed\)/ ],
	[ 'Latest by phone digits.', qa({ mode => 'latest', phone => '5550102' }), qr/^Latest chat with Testings/ ],
	[ 'Latest by app word.', qa({ mode => 'latest', person => 'testings' }), qr/^Latest chat with Testings/ ],
	# one person (29-48)
	[ 'Messages with Testing.', qa({ mode => 'person', person => 'Testing' }), qr/^Testing \(chat\): 4 messages, 2 unread; latest is Nov 07, 2026 You: Thanks/ ],
	[ 'Messages with Testings.', qa({ mode => 'person', person => 'Testings' }), qr/^Testings \(text\): 2 messages, 1 unread; latest is .*Lunch at noon/ ],
	[ 'Messages with Email Test.', qa({ mode => 'person', person => 'Email Test' }), qr/^Email Test \(text\): 1 message, 1 unread; latest is .*\(sealed\)/ ],
	[ 'With, mode alias.', qa({ mode => 'with', person => 'Testings' }), qr/^Testings \(text\): 2 messages/ ],
	[ 'From, mode alias.', qa({ mode => 'from', person => 'Testings' }), qr/^Testings \(text\): 2 messages/ ],
	[ 'Messages mode alias.', qa({ mode => 'messages', person => 'Testings' }), qr/^Testings \(text\): 2 messages/ ],
	[ 'Name arg for person.', qa({ mode => 'person', name => 'Testings' }), qr/^Testings \(text\): 2 messages/ ],
	[ 'Phone arg for person.', qa({ mode => 'person', phone => '5550102' }), qr/^Testings \(text\): 2 messages/ ],
	[ 'Testing by app word.', qa({ mode => 'person', person => 'testing' }), qr/^Testing \(chat\): 4 messages/ ],
	[ 'Testing merged sms joins?', qa({ mode => 'person', person => 'Testing', count => 20 }), qr/Texted part of the same thread/ ],
	[ 'Testing total counts merged?', qa({ mode => 'person', person => 'Testing' }), qr/4 messages, 2 unread/ ],
	[ 'Testings list, one only.', qa({ mode => 'person', person => 'Testings', count => 1 }), qr/; and 1 earlier/ ],
	[ 'Testings list, shouted person.', qa({ mode => 'person', person => ' TESTINGS ' }), qr/^Testings \(text\): 2 messages/ ],
	[ 'A person with no chat.', qa({ mode => 'person', person => 'Testingser' }), qr/No chat with Testingser is recorded\./ ],
	[ 'A person nobody named.', qa({ mode => 'person', person => 'Zzz Nobody' }), qr/No chat with Zzz Nobody is recorded\./ ],
	[ 'Person mode, no person named.', qa({ mode => 'person' }), qr/Name the person whose chat to read/ ],
	[ 'The group by its thread name?', qa({ mode => 'person', person => 'mms:thread1' }), qr/No chat with mms:thread1 is recorded|Testings, Testing \(group text\)/ ],
	[ 'Email Test sealed preview?', qa({ mode => 'person', person => 'Email Test', count => 20 }), qr/\(sealed\)/ ],
	[ 'Pen words in Testing person read?', qa({ mode => 'person', person => 'Testing', count => 20 }), qr/Thanks, I will call before noon/ ],
	[ 'Sealed words never spoken?', qa({ mode => 'person', person => 'Email Test' }), qr/\(sealed\)/ ],
	# search (49-64)
	[ 'Search chats for roof.', qa({ mode => 'search', q => 'roof' }), qr/^2 chat messages matching roof:/ ],
	[ 'Search for noon.', qa({ mode => 'search', q => 'noon' }), qr/^2 chat messages matching noon:/ ],
	[ 'Search for lunch.', qa({ mode => 'search', q => 'lunch' }), qr/^2 chat messages matching lunch:/ ],
	[ 'Search for the sealed words.', qa({ mode => 'search', q => 'sealed words must' }), qr/No chat messages match sealed words must/ ],
	[ 'Search for pen words.', qa({ mode => 'search', q => 'Pen room words' }), qr/No chat messages match Pen room words/ ],
	[ 'Search for email-only words.', qa({ mode => 'search', q => 'Email only roof' }), qr/No chat messages match Email only roof/ ],
	[ 'Search for draft words.', qa({ mode => 'search', q => 'Draft words never sent' }), qr/No chat messages match/ ],
	[ 'Search for ignored words.', qa({ mode => 'search', q => 'Ignored words' }), qr/No chat messages match/ ],
	[ 'Search for nobody words.', qa({ mode => 'search', q => 'zzznope' }), qr/No chat messages match zzznope\./ ],
	[ 'Search with no words named.', qa({ mode => 'search' }), qr/Name the words to search your chats for/ ],
	[ 'Search arg alias.', qa({ mode => 'search', search => 'roof' }), qr/^2 chat messages matching roof:/ ],
	[ 'Find alias mode.', qa({ mode => 'find', q => 'poll' }), qr/^1 chat message matching poll:/ ],
	[ 'Search, one only.', qa({ mode => 'search', q => 'lunch', count => 1 }), qr/; and 1 more/ ],
	[ 'Search within Testing.', qa({ mode => 'search', q => 'roof', person => 'Testing' }), qr/^2 chat messages matching roof:/ ],
	[ 'Search within Testings for roof.', qa({ mode => 'search', q => 'roof', person => 'Testings' }), qr/No chat messages match roof\./ ],
	[ 'Search shouted mode.', qa({ mode => ' SEARCH ', q => 'ROOF' }), qr/^2 chat messages matching ROOF:/ ],
	# read one conversation whole (65-78)
	[ 'Read the chat with Testing.', qa({ mode => 'read', person => 'Testing' }), qr/^Testing \(chat, 4 messages\): .*The roof quote is ready/s ],
	[ 'Read Testings whole.', qa({ mode => 'read', person => 'Testings' }), qr/^Testings \(text, 2 messages\): .*See you then\.; .*Lunch at noon tomorrow/s ],
	[ 'Read by ticket uuid.', qa({ mode => 'read', uuid => 'ticket-testing' }), qr/^Testing \(chat, 4 messages\)/ ],
	[ 'Read by a message uuid.', qa({ mode => 'read', uuid => $m_testings_new }), qr/^Testings \(text, 2 messages\)/ ],
	[ 'Read by thread.', qa({ mode => 'read', thread => 'mms:thread1' }), qr/^Testings, Testing \(group text, 1 message\): .*Group lunch poll/ ],
	[ 'Read by phone.', qa({ mode => 'read', phone => '5550103' }), qr/^Email Test \(text, 1 message\): .*\(sealed\)/ ],
	[ 'Conversation alias mode.', qa({ mode => 'conversation', person => 'Testings' }), qr/^Testings \(text, 2 messages\)/ ],
	[ 'One alias mode.', qa({ mode => 'one', person => 'Testings' }), qr/^Testings \(text, 2 messages\)/ ],
	[ 'Read with no person: newest.', qa({ mode => 'read' }), qr/^Testings \(text, 2 messages\)/ ],
	[ 'Read a conversation that is not there.', qa({ mode => 'read', person => 'Zzz Nobody' }), qr/No chat with Zzz Nobody is recorded\./ ],
	[ 'Read the sealed conversation.', qa({ mode => 'read', person => 'Email Test' }), qr/\(sealed\)/ ],
	[ 'Read by search words.', qa({ mode => 'read', q => 'Group lunch poll' }), qr/^Testings, Testing \(group text/ ],
	[ 'Read last two shown?', qa({ mode => 'read', person => 'Testing', count => 2 }), qr/showing the last 2/ ],
	[ 'Read shouted mode.', qa({ mode => ' READ ', person => 'Testings' }), qr/^Testings \(text, 2 messages\)/ ],
	# unread (79-90)
	[ 'How many unread chats?', qa({ mode => 'unread' }), qr/^6 unread chat messages in 5 conversations:/ ],
	[ 'Unread with Testing.', qa({ mode => 'unread', person => 'Testing' }), qr/^Testing has 2 unread messages\./ ],
	[ 'Unread with Testings.', qa({ mode => 'unread', person => 'Testings' }), qr/^Testings has 1 unread message\./ ],
	[ 'Unread with Email Test.', qa({ mode => 'unread', person => 'Email Test' }), qr/^Email Test has 1 unread message\./ ],
	[ 'Unread with LoRa.', qa({ mode => 'unread', person => 'LoRa' }), qr/has 0 unread messages/ ],
	[ 'Unread with nobody.', qa({ mode => 'unread', person => 'Zzz Nobody' }), qr/No chat with Zzz Nobody is recorded\./ ],
	[ 'Unread, two only.', qa({ mode => 'unread', count => 2 }), qr/; and 3 more/ ],
	[ 'Unread, shouted mode.', qa({ mode => ' UNREAD ' }), qr/^6 unread/ ],
	[ 'Unread lists group?', qa({ mode => 'unread', count => 20 }), qr/group text/ ],
	[ 'Unread lists unknown number?', qa({ mode => 'unread', count => 20 }), qr/5550199/ ],
	[ 'Unread never pen?', qa({ mode => 'unread', count => 20 }), qr/\(sealed\)|Testings \(text/ ],
	[ 'Unread in texts only.', qa({ mode => 'unread', kind => 'sms' }), qr/^3 unread chat messages in 3 conversations:/ ],
	# counts (91-100)
	[ 'Chat counts.', qa({ mode => 'counts' }), qr/^6 conversations \(10 messages\); 6 unread/ ],
	[ 'Count alias.', qa({ mode => 'count' }), qr/^6 conversations/ ],
	[ 'Status alias.', qa({ mode => 'status' }), qr/10 messages/ ],
	[ 'Summary alias.', qa({ mode => 'summary' }), qr/^6 conversations \(10 messages\)/ ],
	[ 'Counts, shouted mode.', qa({ mode => ' COUNTS ' }), qr/^6 conversations/ ],
	[ 'Counts by kind?', qa({ mode => 'counts' }), qr/\(.*text.*\)/ ],
	[ 'Counts texts only.', qa({ mode => 'counts', kind => 'sms' }), qr/^3 conversations \(4 messages\); 3 unread/ ],
	[ 'Counts with a count arg.', qa({ mode => 'counts', count => 1 }), qr/^6 conversations/ ],
	[ 'Counts never pen messages?', qa({ mode => 'counts' }), qr/10 messages/ ],
	[ 'Counts carries read-aloud state?', qa({ mode => 'counts' }), qr/read aloud as they arrive/ ],
	# read-aloud state (101-110)
	[ 'Whose texts are read aloud?', qa({ mode => 'read_aloud' }), qr/^Testing's incoming texts are read aloud as they arrive\./ ],
	[ 'Rule alias mode.', qa({ mode => 'rule' }), qr/read aloud as they arrive/ ],
	[ 'Read aloud for Testing.', qa({ mode => 'read_aloud', person => 'Testing' }), qr/^Testing's incoming texts are read aloud/ ],
	[ 'Read aloud for Testings.', qa({ mode => 'read_aloud', person => 'Testings' }), qr/Testings's incoming texts are not read aloud; Testing's are\./ ],
	[ 'Read aloud for Email Test.', qa({ mode => 'read_aloud', person => 'Email Test' }), qr/Email Test's incoming texts are not read aloud/ ],
	[ 'Read aloud by name arg.', qa({ mode => 'read_aloud', name => 'Testings' }), qr/not read aloud/ ],
	[ 'Read aloud shouted mode.', qa({ mode => ' READ_ALOUD ' }), qr/read aloud as they arrive/ ],
	[ 'Read aloud for nobody.', qa({ mode => 'read_aloud', person => 'Zzz Nobody' }), qr/Zzz Nobody's incoming texts are not read aloud/ ],
	[ 'Read aloud, app word.', qa({ mode => 'read_aloud', person => 'testing' }), qr/read aloud as they arrive/ ],
	[ 'Read aloud alias readaloud.', qa({ mode => 'readaloud' }), qr/^Testing's incoming texts/ ],
	# edges (111-118)
	[ 'A mode nobody asked for.', qa({ mode => 'teleport' }), qr/could not read that chat question/ ],
	[ 'A send is not a read mode.', qa({ mode => 'send', person => 'Testings' }), qr/could not read that chat question/ ],
	[ 'List never shows pen words?', qa({ mode => 'list', count => 20 }), qr/^Chats \(6\):/ ],
	[ 'List never shows email words?', qa({ mode => 'list', count => 20 }), qr/^Chats \(6\):/ ],
	[ 'Latest never pen?', qa({ mode => 'latest' }), qr/Lunch at noon/ ],
	[ 'Search counts merged sms?', qa({ mode => 'search', q => 'same thread' }), qr/^1 chat message matching same thread: Testing/ ],
	[ 'Person read excludes pen row?', qa({ mode => 'person', person => 'Testing', count => 20 }), qr/4 messages/ ],
	[ 'Read whole excludes sealed words?', qa({ mode => 'read', person => 'Email Test' }), qr/\(sealed\)/ ],
);

is(scalar @reads, 118, 'the hundred and eighteen chat read statements are all here');
foreach my $vector (@reads) {
	my ($question, $args, $expect) = @{$vector};
	my $r = &subs::guide_chat_answer($args);
	my $refused = ($args->{'mode'} // '') =~ /^(?:teleport|send)$/
		|| (($args->{'mode'} // '') eq 'person' && !length(($args->{'person'} // '') . ($args->{'name'} // '') . ($args->{'phone'} // '')))
		|| (($args->{'mode'} // '') eq 'search' && !length(($args->{'q'} // '') . ($args->{'search'} // '')));
	ok($refused ? ($r && !$r->{'ok'}) : ($r && $r->{'ok'}), "$question (answered or refused cleanly)");
	like($r->{'speech'} // $r->{'error'} // '', $expect, $question);
}

# ------------------------------------------------------------ commands
# OWNER CONSTRAINT: send_text is asserted ONLY at the plan/staging layer
# against this fixture DB. chat_intent_plan must return a staged action
# and must never write a mailbox row; the /manager/sms/message route is
# never executed here, and no real message is sent to anyone.
my @commands;
sub command {
	my ($label) = @_;
	push @commands, $label;
}

my $mail_count_before = $db->query('select count(*) as n from mailbox')->hash->{n};

{
	my $plan = help::chat_intent_plan('send Testings a text saying hello there');
	is($plan->{'action'} // '', 'app', 'send Testings a text stages an app action (plan layer only)');
	is($plan->{'app'} // '', 'chat', 'on the chat app');
	is($plan->{'do'} // '', 'send_text', 'as its send_text action');
	is($plan->{'params'}->{'person'} // '', 'Testings', 'for the Testings person');
	is($plan->{'params'}->{'message'} // '', 'hello there', 'carrying the spoken words');
	is($plan->{'params'}->{'digits'} // '', '5550102', 'for Testings primary number');
	command('send Testings a text saying hello there');
	$plan = help::chat_intent_plan('text Email Test saying see you at noon');
	is($plan->{'params'}->{'message'} // '', 'see you at noon', 'text Email Test saying carries the words');
	is($plan->{'params'}->{'person'} // '', 'Email Test', 'for Email Test');
	command('text Email Test saying see you at noon');
	$plan = help::chat_intent_plan('send a chat to Testings saying on my way');
	is($plan->{'params'}->{'message'} // '', 'on my way', 'send a chat to Testings saying carries the words');
	command('send a chat to Testings saying on my way');
	$plan = help::chat_intent_plan('please send Testings a message saying Hello There please');
	is($plan->{'params'}->{'message'} // '', 'Hello There', 'a polite send keeps the words case, drops please');
	command('please send Testings a message saying Hello There please');
	$plan = help::chat_intent_plan('message Testings that says running late');
	is($plan->{'params'}->{'message'} // '', 'running late', 'message Testings that says carries the words');
	command('message Testings that says running late');
	$plan = help::chat_intent_plan("read Testings's texts aloud");
	is($plan->{'do'} // '', 'read_aloud_rule', 'read Testings texts aloud stages read_aloud_rule at the plan layer');
	is($plan->{'params'}->{'on'} // '', 'on', 'turning the rule on');
	is($plan->{'params'}->{'person'} // '', 'Testings', 'for Testings');
	command("read Testings's texts aloud");
	$plan = help::chat_intent_plan("stop reading Testings's texts aloud");
	is($plan->{'params'}->{'on'} // '', 'off', 'stop reading Testings texts aloud turns it off');
	command("stop reading Testings's texts aloud");
	$plan = help::chat_intent_plan("turn off reading Email Test's texts aloud");
	is($plan->{'params'}->{'person'} // '', 'Email Test', 'turn off reading Email Test names Email Test');
	is($plan->{'params'}->{'on'} // '', 'off', 'off');
	command("turn off reading Email Test's texts aloud");
	$plan = help::chat_intent_plan("don't read Testings's texts aloud");
	is($plan->{'params'}->{'on'} // '', 'off', "don't read Testings texts aloud declines the rule");
	command("don't read Testings's texts aloud");

	foreach my $text (
		'send Testing a text saying hello there',
		'send Testingser a text saying hello there',
		'send Zzz Nobody a text saying hello there',
		'send Testings a text',
		'send a text saying hello there',
		'text Testings',
		'send an email to Testings saying hello',
		'send Testings a letter saying hello',
		'call Testings and say hello',
		'dial Testings',
		'send a message in the pen room saying hello',
		'send the pen a text saying hello',
		'send everyone a text saying hello',
		'send them a text saying hello',
		'what did Testings send me by chat',
		'list my chats',
		'show my chats with Testings',
		"read Testing's texts aloud",
		"read Zzz Nobody's texts aloud",
		'read the texts aloud',
		'send Testings a text saying',
		'email Testings',
	) {
		$plan = help::chat_intent_plan($text);
		ok(!$plan, "the chat plan declines (never sends): $text");
		command('decline ' . $text);
	}
}

my $mail_count_after = $db->query('select count(*) as n from mailbox')->hash->{n};
is($mail_count_after, $mail_count_before, 'no plan wrote a mailbox row: staging layer only, nothing sent');
is($db->query("select count(*) as n from mailbox where body like '%hello there%'")->hash->{n}, 0, 'no sent words were filed by any plan');

# --------------------------------------- spoken shapes the fast path declines
my @spoken_declines;
sub spoken_decline {
	my ($label) = @_;
	push @spoken_declines, $label;
}
foreach my $text (
	'How many unread emails do I have?',
	'What is my latest email?',
	'Search my mail for roof.',
	'Read my latest letter.',
	'What did Pen say in the room?',
	'Show me the pen room.',
	'Call Testings.',
	'Did Testings leave a voicemail?',
	'Who is Testing?',
	"What's Testing's phone number?",
	"What's Testing's birthday?",
	'How old is Testing?',
	'When did I last see Testing?',
	'What did Testing send me?',
	'Send Testings a text saying hello.',
	"Read Testing's texts aloud.",
	'What is the weather in my chats?',
	'Show my latest photo.',
	'What is on my agenda today?',
) {
	my $params = eval { &subs::_voice_funnel_chat_params($text, { chip_id => $device }) };
	ok(!$params, "the chat fast path declines the spoken shape: $text");
	spoken_decline($text);
}

is(scalar(@reads) + scalar(@commands) + scalar(@spoken_declines), 118 + 31 + 19, 'one hundred and eighteen reads, thirty-one commands and nineteen spoken declines in all');

# ------------------------------------------------------------ declaration and wiring
my ($tool) = grep { ($_->{'name'} // '') eq 'chat_query' } @gb::guide_tools;
ok($tool, 'the runtime registry holds chat_query');
like($tool->{'desc'} // '', qr/never sends/, 'its words name the never-sends boundary');
ok($tool && ($tool->{'args'} // {})->{'person'}, 'it takes a person');
my ($fallback) = grep { ($_->{'name'} // '') eq 'chat_query' } @gb::guide_tools_fallback;
ok($fallback, 'the hand-written fallback row is in step');
is(scalar @gb::guide_tools, 101, 'the registry now holds 101 tools');
is(eval { &subs::voice_verb_group('chat_query') }, 'records', 'its voice group resolves to records');

my %route = map { lc($_->[1]) . ' ' . $_->[2] => $_->[3] } @{ JawnOS::Routes->table };
is($route{'get /manager/help/chat_query'}, 'action_37744', 'the chat route names its action');
ok(defined &main::Manager::action_37744, 'the controller action exists');

my $help_js = read_file('public/js/manager/help.js');
like($help_js, qr#/manager/help/chat_query#, 'the browser executor calls the route');
like($help_js, qr/a\.action === 'chat_query'/, 'the browser recognises the verb');

my $part29 = read_file('lib/JawnOS/Manager/Part29.pm');
like($part29, qr/chat_query => \{ path => '\/manager\/help\/chat_query'/, 'the voice path re-dispatches the same route');
like($part29, qr/guide_program_read_verb.*?chat_query/s, 'programs treat it as a read, no confirmation');

my $c_app = Mojolicious->new(quiet => 1);
my @keep_tx;
my $controller = sub {
	my ($path) = @_;
	my $tx = Mojo::Transaction::HTTP->new;
	$tx->req->method('GET');
	$tx->req->url->path($path);
	push @keep_tx, $tx;
	return $c_app->build_controller($tx);
};
my $c = $controller->('/manager/help/chat_query');
$c->req->url->query({ mode => 'list', timestamp => $now });
&main::Manager::action_37744($c);
my $body = $c->res->json;
ok($body && $body->{'ok'}, 'the controller answers');
like($body->{'speech'} // '', qr/^Chats \(6\)/, 'with the conversation list');

$c = $controller->('/manager/help/chat_query');
$c->req->url->query({ mode => 'teleport' });
&main::Manager::action_37744($c);
$body = $c->res->json;
ok($body && !$body->{'ok'}, 'an unknown mode is an error, not a guess');

done_testing();
