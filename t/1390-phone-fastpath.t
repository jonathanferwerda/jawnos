# tests-for: lib/JawnOS/Domain/VoiceFunnel.pm lib/JawnOS/Domain/Guide.pm lib/JawnOS/Domain/Loader.pm lib/JawnOS/Domain/GuidePhone.pm perl/help.pl
# covers:    the fast path for phone questions: spoken and typed recent
#           calls, who called, the call log, missed calls and their
#           counts, callers waiting for a call back, voicemail, screened
#           calls and the words a caller left, the screening switch's
#           state, whether a call is up now, and calls from a named
#           person or number settle without the model in the watch
#           funnel, the Guide's deterministic rule and its learned fast
#           path - while the parser declines chat/text shapes (the chat
#           lane owns texting), who-is-person and roster/contact shapes
#           (People owns them), last-saw shapes (history owns them),
#           other panels and every command (dialling, screening toggles
#           and arming stay with the staged phone actions). Commands are
#           asserted only as declined reads / staged plans elsewhere;
#           nothing here places a call. Fixture rows use the sanctioned
#           test number and 555 fixture numbers only.

use strict;
use warnings;
use utf8;
$| = 1;
no warnings 'once';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use File::Temp qw(tempfile);
use Mojo::SQLite;
use Mojo::JSON qw(encode_json);
use JawnOSTest;

my ($fh, $dbfile) = tempfile('jawnos-phonefp-XXXXXX', TMPDIR => 1, UNLINK => 1);
close $fh;
my $sql = Mojo::SQLite->new('sqlite:' . $dbfile);
my $db  = $sql->db;
$db->query('create table appointments (uuid text, app text, model text, type text, subtype text, timestamp text, duration text, stop_timestamp text, stop_seen text, status text, notes text, start_notes text, end_notes text, total text, quantity text, amount text, unit text, measures text, server_time text, source text, account text, movement text, data text, item text, vendor text, file text, warranty text, project text, club text, pos text, ost text)');
$db->query('create table settings (setting text, value text, timestamp text, id integer primary key autoincrement, '
	. 'app text, server_time text, device text, browser_tab_id text, uuid text, ost text, subsetting text)');
$db->query('create table cache (timestamp text, server_time text, app text, context text, warranty text, subcontext text, device text, uuid text, ost text, data blob)');
$db->query('create table mailbox (uuid text, timestamp text, server_time text, ost text, body text, status text, email text, phone text, contact text, subject text)');
$db->query('create table people (app text, name text, status text)');
$db->query('create table notes (uuid text, timestamp text, server_time text, app text, device text, text text, ost text, category text, status text)');
$db->query('create table magazine (uuid text, timestamp text, server_time text, category text, content text, status text, title text, warranty text, teaser text)');
$db->query('create table warehouse (uuid text, timestamp text, server_time text, item text, quantity text, place text)');
$db->query('create table guide_turn (uuid text, timestamp text, server_time text, device text, surface text, topic text, window_app text, question text, answer text, action text, action_args text, action_ok text, action_app text, verdict text, outcome text)');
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

local *subs::rightNow = sub { $now };
local *subs::appointment_private_now = sub { 0 };
local *subs::private_reachable_now = sub { 1 };
local *subs::private_revealed = sub { 1 };
local *Manager::help_app_visible = sub { 1 };
subs::preload('suds_grabber');
local *subs::suds_grabber = sub { return 'phone-fixture-key' };
local *Manager::phone_blocked = sub { return [] };
local *subs::phone_ivr_settings = sub { return { enabled => 'yes' } };
local *subs::contact_for_name = sub {
	my ($name) = @_;
	return '5555550102' if lc($name // '') eq 'testing';
	return '5199188319' if lc($name // '') eq 'email test';
	return '';
};
require './perl/gb/03_engines_and_tools.pl';
require './perl/help.pl';
require 'JawnOS/Controller/manager_phone.pm';
require 'JawnOS/Manager/Part12.pm';

$ENV{'JAWNOS_SCO_STATUS_FILE'} = "$dbfile.sco-status.json";
{
	open(my $fh, '>', $ENV{'JAWNOS_SCO_STATUS_FILE'}) or die $!;
	print $fh encode_json({ state => 'idle', updated => time(), line_up => 0 });
	close $fh;
}

my $fixture_number = '5199188319';   # the sanctioned test number (t/496)
my $call_n = 0;
sub call_row {
	my ($fields) = @_;
	$call_n++;
	my %row = (
		uuid => 'call-' . $call_n, app => 'phone', type => 'stop', subtype => 'phone',
		timestamp => $now, duration => 0, stop_timestamp => '', stop_seen => 'yes', status => '',
		notes => '', start_notes => '', end_notes => '', total => '', quantity => '',
		amount => '', unit => '', measures => '', server_time => $now, source => 'test',
		account => '', movement => '', data => '', item => '', vendor => '', file => '',
		warranty => '', project => '', club => '', pos => '', ost => '',
	);
	$row{$_} = $fields->{$_} foreach keys %{$fields};
	$db->query(
		'insert into appointments (uuid, app, type, subtype, timestamp, duration, stop_timestamp, stop_seen, status, notes, start_notes, end_notes, total, quantity, amount, unit, measures, server_time, source, account, movement, data, item, vendor, file, warranty, project, club, pos, ost) values (?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)',
		map { $row{$_} } qw(uuid app type subtype timestamp duration stop_timestamp stop_seen status notes start_notes end_notes total quantity amount unit measures server_time source account movement data item vendor file warranty project club pos ost),
	);
	return $row{'uuid'};
}

call_row({ uuid => 'call-1', app => 'email_test', type => 'stop', timestamp => ts(2026, 11, 7, 9), duration => 120000, account => $fixture_number });
call_row({ uuid => 'call-2', app => 'email_test', type => 'cancel', timestamp => ts(2026, 11, 7, 10), account => $fixture_number });
call_row({ uuid => 'call-3', app => 'testing', type => 'stop', timestamp => ts(2026, 11, 7, 11), duration => 60000, account => '5555550102' });
call_row({ uuid => 'call-4', app => 'phone', type => 'cancel', timestamp => ts(2026, 11, 7, 11, 30), account => '5555550104' });
$db->query('insert into mailbox (uuid, timestamp, server_time, ost, body, status, phone, contact) values (?,?,?,?,?,?,?,?)',
	'vm-note-1', $now - 60000, $now, '',
	&subs::note_encrypter('phone-fixture-key', 'The roof quote is ready. Please call before noon.'),
	'inbox', $fixture_number, 'email_test');
call_row({ uuid => 'call-5', app => 'email_test', type => 'stop', timestamp => ts(2026, 11, 5, 9), duration => 30000, account => $fixture_number,
	file => encode_json([{ f => '/tmp/test-voicemail.wav', uuid => 'vm-file-1', type => 'audio', note_uuid => 'vm-note-1', server_time => $now }]) });
$db->query('insert into mailbox (uuid, timestamp, server_time, ost, body, status, phone, contact) values (?,?,?,?,?,?,?,?)',
	'scr-note-1', ts(2026, 11, 7, 9, 2), $now, '',
	&subs::note_encrypter('phone-fixture-key', "Call from: Email Test\n\nHello about the roof quote, is it ready?"),
	'inbox', $fixture_number, 'email_test');

# ------------------------------------------------------------ phone questions, spoken
my @phone_questions = (
	[ 'What are my recent calls?', qr/Recent calls \(5\)/ ],
	[ 'Who called me?', qr/Recent calls \(5\)/ ],
	[ 'Show my recent calls.', qr/Recent calls \(5\)/ ],
	[ 'Show my call log.', qr/Recent calls \(5\)/ ],
	[ 'List my last calls.', qr/Recent calls \(5\)/ ],
	[ 'Any missed calls?', qr/Missed calls \(2\)/ ],
	[ 'Show my missed calls.', qr/Missed calls \(2\)/ ],
	[ 'How many missed calls do I have?', qr/^5 calls: 3 answered, 2 missed/ ],
	[ 'How many calls have I had?', qr/^5 calls: 3 answered, 2 missed/ ],
	[ 'Who is waiting for a call back?', qr/still waiting for a call back \(2\)/ ],
	[ 'Do I have any voicemail?', qr/Voicemail \(1\): Email Test at Thursday, November 05, 2026/ ],
	[ 'Play my latest voicemail.', qr/Voicemail \(1\)/ ],
	[ 'Show my screened calls.', qr/Screened calls \(1\): Email Test at Saturday/ ],
	[ 'What did the caller say?', qr/Screened calls \(1\)/ ],
	[ 'Is call screening on?', qr/Call screening is on:/ ],
	[ 'Is screening on?', qr/Call screening is on:/ ],
	[ 'Am I on a call now?', qr/No call is up now/ ],
	[ 'Who am I talking to now?', qr/No call is up now/ ],
	[ 'Calls from testing.', qr/Calls with testing \(1\)/ ],
	[ 'List calls from testing.', qr/Calls with testing \(1\)/ ],
	[ 'Calls from 5199188319.', qr/Calls for 5199188319 \(3\)/ ],
);
foreach my $case (@phone_questions) {
	my ($text, $expect) = @{$case};
	my $r = eval { &subs::voice_funnel_phone_answer($text, { chip_id => $device }) };
	ok($r && $r->{'handled'} && ($r->{'kind'} // '') eq 'phone_query', "phone fast path handles: $text");
	like($r->{'speech'} // '', $expect, "phone fast path answers: $text");
}

my @declines = (
	# chat texting is the chat lane's
	'Text testing about the roof.',
	'Send a message to testing.',
	'Message testing please.',
	'Text 5199188319.',
	'Chat with testing.',
	# People owns who a person is
	'Who is testing?',
	'Who are my contacts?',
	'Show my contacts.',
	'List my roster.',
	'Who are my people?',
	# history keeps last-saw
	'When did I last talk to testing?',
	'When did I last call testing?',
	'When did I last see testing?',
	# commands stay with the staged phone actions
	'Call testing.',
	'Dial 5199188319.',
	'Ring testing.',
	'Turn call screening on.',
	'Stop call screening.',
	'Arm the receptionist.',
	'Send testing straight to voicemail.',
	'Block 5555550102.',
	'Call back the last missed call.',
	# other panels
	'List my appointments today.',
	'How many unread emails do I have?',
	'What is the weather today?',
	'List my notes.',
	'Show my travel fixes for today.',
);
foreach my $text (@declines) {
	my $r = eval { &subs::voice_funnel_phone_answer($text, { chip_id => $device }) };
	ok(!$r || !$r->{'handled'}, "phone fast path declines: $text");
	my $p = eval { &subs::_voice_funnel_phone_params($text, {}) };
	ok(!$p, "phone parser declines: $text");
}

# ------------------------------------------------------------ through the whole funnel
{
	my $r = eval { &subs::voice_funnel_fast('Who called me?', { chip_id => $device }) };
	ok($r && $r->{'handled'} && ($r->{'kind'} // '') eq 'phone_query', 'the chain hands who-called to phone_query');
}
{
	my $r = eval { &subs::voice_funnel_fast('Any missed calls?', { chip_id => $device }) };
	ok($r && $r->{'handled'} && ($r->{'kind'} // '') eq 'phone_query', 'the chain hands missed calls to phone_query');
}
{
	my $r = eval { &subs::voice_funnel_fast('Text testing about the roof.', { chip_id => $device }) };
	ok(!$r || ($r->{'kind'} // '') ne 'phone_query', 'the chain leaves texting to the chat lane');
}
{
	my $r = eval { &subs::voice_funnel_fast('Who is testing?', { chip_id => $device }) };
	ok(!$r || ($r->{'kind'} // '') ne 'phone_query', 'the chain leaves who-is to People');
}
{
	my $r = eval { &subs::voice_funnel_fast('When did I last talk to testing?', { chip_id => $device }) };
	ok(!$r || ($r->{'kind'} // '') ne 'phone_query', 'the chain leaves last-talked to history');
}
{
	my $r = eval { &subs::voice_funnel_fast('Call testing.', { chip_id => $device }) };
	ok(!$r || ($r->{'kind'} // '') ne 'phone_query', 'the chain leaves a dial to the staged plan');
}
{
	my $r = eval { &subs::voice_funnel_fast('When did I last see testing?', { chip_id => $device }) };
	ok(!$r || ($r->{'kind'} // '') ne 'phone_query', 'the chain leaves last-seen away from phone');
}

# ------------------------------------------------------------ the seams: sibling parsers decline these shapes
foreach my $text (
	'Who called me?',
	'Any missed calls?',
	'Show my call log.',
	'Do I have any voicemail?',
	'Is call screening on?',
) {
	my $people = eval { &subs::_voice_funnel_people_params($text, {}) };
	ok(!$people, "people parser declines the phone shape: $text");
	my $travel = eval { &subs::_voice_funnel_travel_params($text, {}) };
	ok(!$travel, "travel parser declines the phone shape: $text");
	my $appt = eval { &subs::_voice_funnel_appointments_params($text, {}) };
	ok(!$appt, "appointments parser declines the phone shape: $text");
	my $studio = eval { &subs::_voice_funnel_studio_params($text, {}) };
	ok(!$studio, "studio parser declines the phone shape: $text");
	my $synth = eval { &subs::_voice_funnel_synth_params($text, {}) };
	ok(!$synth, "synth parser declines the phone shape: $text");
}

# ------------------------------------------------------------ the Guide's rule
{
	my $rule = eval { &subs::guide_turn_action_rule({ question => 'Who called me?' }) };
	is($rule->{'action'} // '', 'phone_query', 'the Guide rule routes who-called');
	is($rule->{'params'}->{'mode'} // '', 'recent', 'as recent calls');
}
{
	my $rule = eval { &subs::guide_turn_action_rule({ question => 'Any missed calls?' }) };
	is($rule->{'action'} // '', 'phone_query', 'the Guide rule routes missed calls');
	is($rule->{'params'}->{'mode'} // '', 'missed', 'as missed');
}
{
	my $rule = eval { &subs::guide_turn_action_rule({ question => 'Is call screening on?' }) };
	is($rule->{'action'} // '', 'phone_query', 'the Guide rule routes the screening state');
	is($rule->{'params'}->{'mode'} // '', 'screening', 'as screening');
}
{
	my $rule = eval { &subs::guide_turn_action_rule({ question => 'Calls from testing.' }) };
	is($rule->{'action'} // '', 'phone_query', 'the Guide rule routes calls by person');
	is($rule->{'params'}->{'person'} // '', 'testing', 'naming the person');
}
foreach my $text (
	'Text testing about the roof.',
	'Who is testing?',
	'When did I last talk to testing?',
	'Call testing.',
	'Turn call screening on.',
	'List my appointments today.',
) {
	my $rule = eval { &subs::guide_turn_action_rule({ question => $text }) };
	ok(!$rule || ($rule->{'action'} // '') ne 'phone_query', "the Guide rule leaves it alone: $text");
}

# ------------------------------------------------------------ the learned fast path
$db->query("insert into guide_turn (uuid, timestamp, surface, question, answer, action, verdict) values ('turn-phone-1', ?, 'act', 'who called me', 'Recent calls (5).', 'phone_query', '1')", $now);
$db->query("insert into guide_turn (uuid, timestamp, surface, question, answer, action, verdict) values ('turn-phone-2', ?, 'act', 'any missed calls', 'Missed calls (2).', 'phone_query', '1')", $now);
{
	my $fast = eval { &subs::guide_turn_action_fast({ question => 'Who called me?' }) };
	is($fast->{'action'} // '', 'phone_query', 'a labelled phone turn makes the same question fast');
	is($fast->{'params'}->{'mode'} // '', 'recent', 'with the mode the extractor settled');
}
{
	my $fast = eval { &subs::guide_turn_action_fast({ question => 'Any missed calls?' }) };
	is($fast->{'action'} // '', 'phone_query', 'a labelled missed turn makes the same question fast');
	is($fast->{'params'}->{'mode'} // '', 'missed', 'with the missed mode the extractor settled');
}

done_testing();
