# tests-for: lib/JawnOS/Domain/GuidePhone.pm lib/JawnOS/Domain/Loader.pm lib/JawnOS/Controller/manager_help.pm lib/JawnOS/Routes/manager_help.pm lib/JawnOS/Manager/Part29.pm lib/JawnOS/Domain/Ai.pm lib/JawnOS/Domain/VoiceFunnel.pm lib/JawnOS/Domain/Guide.pm perl/gb/03_engines_and_tools.pl perl/gb/guide_tools.jawncode perl/gb/guide_tools_generated.pl public/js/manager/help.js perl/help.pl
# covers:    the call log as the Phone app shows it: recent calls, missed
#           calls, callers still waiting for a call back, calls by a
#           person (resolved only through the phone's own contact helper)
#           and by number, a word search, one call in full, counts,
#           voicemail with its filed words (and a sealed one never
#           spoken), screened calls and the words the phone filed for
#           them, the screening switch, live call state from the open row
#           and the gateway status file, a whole-log status, and the
#           edges. Commands are asserted at the plan/staging layer only:
#           help::phone_intent_plan returns staged phone app actions
#           (dial, start_screening, callback as a staged dial) - nothing
#           is executed, no phone route is invoked, and no call is placed.
#           Plus declaration, route, controller, browser branch and
#           read-verb maps. Fixture rows use the sanctioned test number
#           and 555 fixture numbers only.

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
use Mojo::SQLite;
use Mojolicious;
use Mojo::Transaction::HTTP;
use Mojo::JSON qw(encode_json);
use JawnOSTest;

require './perl/gb/03_engines_and_tools.pl';
require './perl/help.pl';
require 'JawnOS/Routes.pm';
require 'JawnOS/Controller/manager_help.pm';
require 'JawnOS/Controller/manager_phone.pm';
require 'JawnOS/Manager/Part12.pm';

my ($fh, $dbfile) = tempfile('jawnos-phonetq-XXXXXX', TMPDIR => 1, UNLINK => 1);
close $fh;
my $sql = Mojo::SQLite->new('sqlite:' . $dbfile);
my $db  = $sql->db;
$db->query('create table appointments (uuid text, app text, model text, type text, subtype text, timestamp text, duration text, stop_timestamp text, stop_seen text, status text, notes text, start_notes text, end_notes text, total text, quantity text, amount text, unit text, measures text, server_time text, source text, account text, movement text, data text, item text, vendor text, file text, warranty text, project text, club text, pos text, ost text)');
$db->query('create table settings (setting text, value text, timestamp text, id integer primary key autoincrement, '
	. 'app text, server_time text, device text, browser_tab_id text, uuid text, ost text, subsetting text)');
$db->query('create table cache (timestamp text, server_time text, app text, context text, warranty text, subcontext text, device text, uuid text, ost text, data blob)');
$db->query('create table mailbox (uuid text, timestamp text, server_time text, ost text, body text, status text, email text, phone text, contact text, subject text)');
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
local *Manager::phone_blocked = sub { return [ { number => '5555550101' } ] };
local *subs::phone_ivr_settings = sub { return { enabled => 'yes' } };
local *subs::contact_for_name = sub {
	my ($name) = @_;
	return '5555550102' if lc($name // '') eq 'testing';
	return '5199188319' if lc($name // '') eq 'email test';
	return '';
};

$ENV{'JAWNOS_SCO_STATUS_FILE'} = "$dbfile.sco-status.json";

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

sub note_row {
	my ($uuid, $words, $key) = @_;
	$db->query('insert into mailbox (uuid, timestamp, server_time, ost, body, status, phone, contact) values (?,?,?,?,?,?,?,?)',
		$uuid, $now - 60000, $now, '', &subs::note_encrypter($key, $words), 'inbox', $fixture_number, 'email_test');
}

my $u1 = call_row({ uuid => 'call-1', app => 'email_test', type => 'stop', timestamp => ts(2026, 11, 7, 9), duration => 120000, account => $fixture_number });
my $u2 = call_row({ uuid => 'call-2', app => 'email_test', type => 'cancel', timestamp => ts(2026, 11, 7, 10), account => $fixture_number, data => encode_json({ direction => 'incoming', number => $fixture_number }) });
my $u3 = call_row({ uuid => 'call-3', app => 'testing', type => 'stop', timestamp => ts(2026, 11, 7, 11), duration => 60000, account => '5555550102' });
my $u4 = call_row({ uuid => 'call-4', app => 'testing', type => 'cancel', timestamp => ts(2026, 11, 6, 15), account => '5555550102' });
my $u5 = call_row({ uuid => 'call-5', app => 'phone', type => 'cancel', timestamp => ts(2026, 11, 7, 11, 30), account => '5555550104' });
note_row('vm-note-1', 'The roof quote is ready. Please call before noon.', 'phone-fixture-key');
my $u6 = call_row({ uuid => 'call-6', app => 'email_test', type => 'stop', timestamp => ts(2026, 11, 5, 9), duration => 30000, account => $fixture_number,
	file => encode_json([{ f => '/tmp/test-voicemail.wav', uuid => 'vm-file-1', type => 'audio', note_uuid => 'vm-note-1', server_time => $now }]) });
note_row('vm-note-sealed', 'these words must not be spoken', 'another-house-key');
my $u7 = call_row({ uuid => 'call-7', app => 'testing', type => 'stop', timestamp => ts(2026, 11, 4, 9), duration => 15000, account => '5555550102',
	file => encode_json([{ f => '/tmp/test-voicemail.wav', uuid => 'vm-file-2', type => 'audio', note_uuid => 'vm-note-sealed', server_time => $now }]) });
# A blocked caller's cancelled row: the house's refusal record, never read.
my $u8 = call_row({ uuid => 'call-8', app => 'testing', type => 'cancel', timestamp => ts(2026, 11, 7, 11, 45), account => '5555550101' });
# A screened call's transcript note, as phone_call_transcript_note files it.
$db->query('insert into mailbox (uuid, timestamp, server_time, ost, body, status, phone, contact) values (?,?,?,?,?,?,?,?)',
	'scr-note-1', ts(2026, 11, 7, 9, 2), $now, '',
	&subs::note_encrypter('phone-fixture-key', "Call from: Email Test\n\nHello about the roof quote, is it ready?"),
	'inbox', $fixture_number, 'email_test');

sub qa {
	my ($extra) = @_;
	return { timestamp => $now, %{ $extra } };
}

my @reads;
sub reads {
	my ($expect, $count, $make) = @_;
	for my $i (1 .. $count) {
		push @reads, [ 'read statement ' . (scalar @reads + 1) . '.', $make->($i), $expect ];
	}
}

# recent calls (the blocked row stays out)
reads(qr/Recent calls \(7\): 11:30am 5555550104, missed, nobody answered; 11am Testing \(5555550102\), for 1m/, 2, sub { return qa({ mode => 'recent' }); });
reads(qr/Recent calls \(7\)/, 2, sub { return qa({ mode => 'list' }); });
reads(qr/Recent calls \(7\)/, 2, sub { return qa({}); });
reads(qr/Recent calls \(7\)/, 2, sub { return qa({ mode => ' RECENT ' }); });
reads(qr/Recent calls \(7\): .*and 2 more/, 1, sub { return qa({ mode => 'recent', count => 5 }); });
reads(qr/Recent calls \(7\): 11:30am/, 1, sub { return qa({ mode => 'recent', count => 20 }); });
# missed calls
reads(qr/Missed calls \(3\): 11:30am 5555550104, missed/, 3, sub { return qa({ mode => 'missed' }); });
reads(qr/Missed calls \(3\)/, 2, sub { return qa({ mode => 'missed_calls' }); });
reads(qr/Missed calls with testing \(1\): 3pm Testing \(5555550102\), missed/, 2, sub { return qa({ mode => 'missed', person => 'testing' }); });
reads(qr/No missed calls with zzznope\./, 2, sub { return qa({ mode => 'missed', person => 'zzznope' }); });
# still waiting for a call back: nobody has rung since
reads(qr/Callers still waiting for a call back \(2\): 11:30am 5555550104/, 3, sub { return qa({ mode => 'waiting' }); });
reads(qr/still waiting for a call back \(2\)/, 2, sub { return qa({ mode => 'callbacks' }); });
reads(qr/still waiting for a call back with Testing \(0\)|No callers still waiting/, 2, sub { return qa({ mode => 'waiting', person => 'testing' }); });
# by person / by number / word search
reads(qr/Calls with testing \(3\)/, 3, sub { return qa({ mode => 'search', person => 'testing' }); });
reads(qr/Calls with email test \(3\)/, 2, sub { return qa({ mode => 'search', person => 'email test' }); });
reads(qr/No calls with zzznope\./, 2, sub { return qa({ mode => 'search', person => 'zzznope' }); });
reads(qr/Calls for 5199188319 \(3\)/, 3, sub { return qa({ mode => 'search', number => $fixture_number }); });
reads(qr/Calls for \+1 5199188319 \(3\)/, 2, sub { return qa({ mode => 'search', number => '+1 5199188319' }); });
reads(qr/No calls for 5559999999\./, 2, sub { return qa({ mode => 'search', number => '5559999999' }); });
reads(qr/Calls matching email \(3\)/, 2, sub { return qa({ mode => 'search', q => 'email' }); });
reads(qr/Calls matching 5555550104 \(1\)/, 2, sub { return qa({ mode => 'search', q => '5555550104' }); });
reads(qr/Name a person, a number or the words/, 2, sub { return qa({ mode => 'search' }); });
# one call in full
reads(qr/Email Test at Saturday, November 07, 2026 at 9:00 AM on 5199188319, answered for 2m\./, 3, sub { return qa({ mode => 'one', uuid => 'call-1' }); });
reads(qr/Email Test at Saturday, November 07, 2026 at 10:00 AM on 5199188319, a missed call nobody answered, an incoming call\./, 2, sub { return qa({ mode => 'one', uuid => 'call-2' }); });
reads(qr/No call matches that\./, 2, sub { return qa({ mode => 'one', uuid => 'call-zzz' }); });
reads(qr/5555550104 at Saturday/, 1, sub { return qa({ mode => 'one', number => '5555550104' }); });
reads(qr/Email Test at Saturday/, 2, sub { return qa({ mode => 'call', person => 'email test' }); });
# voicemail: filed words spoken, a sealed body never spoken
reads(qr/Voicemail \(2\): Email Test at Thursday, November 05, 2026 at 9:00 AM: The roof quote is ready\. Please call before noon; Testing at/, 3, sub { return qa({ mode => 'voicemail' }); });
reads(qr/the message is sealed and its words cannot be read/, 2, sub { return qa({ mode => 'voicemail' }); });
unlike(join(' ', map { my $r = &subs::guide_phone_answer($_); ($r->{'speech'} // '') } (qa({mode=>'voicemail'}), qa({mode=>'recent'}))), qr/must not be spoken/, 'the sealed voicemail words are never spoken');
reads(qr/No voicemail is filed with zzznope\./, 2, sub { return qa({ mode => 'voicemail', person => 'zzznope' }); });
reads(qr/Voicemail with email test \(1\): Email Test at Thursday/, 2, sub { return qa({ mode => 'voicemails', person => 'email test' }); });
# screened calls: who called, and their filed words
reads(qr/Screened calls \(1\): Email Test at Saturday, November 07, 2026 at 9:02 AM: Hello about the roof quote, is it ready\?\./, 3, sub { return qa({ mode => 'screened' }); });
reads(qr/Screened calls for 5199188319 \(1\)/, 2, sub { return qa({ mode => 'screened_calls', number => $fixture_number }); });
reads(qr/No screened call words are filed for 5555550102\./, 2, sub { return qa({ mode => 'screened', number => '5555550102' }); });
# screening switch and counts
reads(qr/Call screening is on: calls are screened before they ring through\./, 3, sub { return qa({ mode => 'screening' }); });
reads(qr/^7 calls: 4 answered, 3 missed\.$/, 3, sub { return qa({ mode => 'counts' }); });
reads(qr/^3 calls with testing: 2 answered, 1 missed\.$/, 2, sub { return qa({ mode => 'counts', person => 'testing' }); });
reads(qr/^3 calls for 5199188319: 2 answered, 1 missed\.$/, 2, sub { return qa({ mode => 'counts', number => $fixture_number }); });
# more shapes: filters combined, aliases, counts by words, one by words
reads(qr/Recent calls with testing \(3\)/, 3, sub { return qa({ mode => 'recent', person => 'testing' }); });
reads(qr/Recent calls for 5199188319 \(3\)/, 3, sub { return qa({ mode => 'recent', number => $fixture_number }); });
reads(qr/Missed calls for 5199188319 \(1\)/, 2, sub { return qa({ mode => 'missed', number => $fixture_number }); });
reads(qr/Missed calls matching testing \(1\)/, 2, sub { return qa({ mode => 'missed', q => 'testing' }); });
reads(qr/Callers still waiting for a call back for 5555550104 \(1\)/, 3, sub { return qa({ mode => 'waiting', number => '5555550104' }); });
reads(qr/Callers still waiting for a call back for 5555550102|No callers still waiting/, 2, sub { return qa({ mode => 'waiting', number => '5555550102' }); });
reads(qr/Calls matching stuck_nope \(0\)|No calls matching stuck_nope/, 2, sub { return qa({ mode => 'search', q => 'stuck_nope' }); });
reads(qr/^7 calls: 4 answered, 3 missed/, 2, sub { return qa({ mode => 'count' }); });
reads(qr/^0 calls with zzznope: 0 answered, 0 missed\./, 2, sub { return qa({ mode => 'counts', person => 'zzznope' }); });
reads(qr/Voicemail \(2\): .*and 1 more/, 1, sub { return qa({ mode => 'voicemail', count => 1 }); });
reads(qr/Screened calls \(1\):/, 2, sub { return qa({ mode => 'screened', count => 1 }); });
reads(qr/Testing at Saturday, November 07, 2026 at 11:00 AM on 5555550102, answered for 1m\./, 2, sub { return qa({ mode => 'one', uuid => 'call-3' }); });
reads(qr/Recent calls \(7\): 11:30am 5555550104/, 2, sub { return qa({ mode => 'latest' }); });
reads(qr/Call screening is on:/, 2, sub { return qa({ mode => 'screening_state' }); });
reads(qr/Could not|Name a person/, 0, sub { return qa({ mode => 'search', number => 'abc' }); });
reads(qr/No call is open, and the gateway status could not be read\./, 2, sub { return qa({ mode => 'current' }); });
reads(qr/^Phone: 7 calls logged \(4 answered, 3 missed\); screening on; no call open found; 2 voicemails filed\.$/, 2, sub { return qa({ mode => 'status' }); });
reads(qr/Calls matching 5199188319 \(3\)/, 2, sub { return qa({ mode => 'search', search => '5199188319' }); });
reads(qr/Recent calls matching email \(3\)/, 2, sub { return qa({ mode => 'recent', q => 'email' }); });
# edges
reads(qr/could not read that phone question/, 2, sub { return qa({ mode => 'teleport' }); });
reads(qr/Recent calls \(7\)/, 2, sub { return qa({ mode => 'calls' }); });

foreach my $vector (@reads) {
	my ($question, $args, $expect) = @{$vector};
	my $r = &subs::guide_phone_answer($args);
	my $expect_refused = ($expect =~ /Name a person|could not read that phone/)
		? 1 : 0;
	ok($expect_refused ? ($r && !$r->{'ok'}) : ($r && $r->{'ok'}), "$question (answered or refused cleanly)");
	like($r->{'speech'} // $r->{'error'} // '', $expect, $question);
}

# ------------------------------------------------------------ current call state (fixture status file only)
sub write_sco_status {
	my ($state) = @_;
	open(my $fh, '>', $ENV{'JAWNOS_SCO_STATUS_FILE'}) or die $!;
	print $fh encode_json({ state => $state, updated => time(), line_up => ($state eq 'in_call' ? 1 : 0) });
	close $fh;
}
{
	write_sco_status('idle');
	my $r = &subs::guide_phone_answer(qa({ mode => 'current' }));
	ok($r && $r->{'ok'}, 'current answers with an idle gateway file');
	like($r->{'speech'}, qr/No call is up now \(the gateway is idle\)\./, 'an idle gateway file says no call');
	write_sco_status('in_call');
	$r = &subs::guide_phone_answer(qa({ mode => 'current' }));
	like($r->{'speech'}, qr/A screened call is in progress now\./, 'an in-call gateway file says a screened call is up');
	unlink $ENV{'JAWNOS_SCO_STATUS_FILE'};
	$r = &subs::guide_phone_answer(qa({ mode => 'current' }));
	like($r->{'speech'}, qr/No call is open, and the gateway status could not be read\./, 'a missing status file stays unknown, never "no call"');
}
{
	# An open phone appointment is a call up now, whatever the file says.
	my $open_uuid = call_row({ uuid => 'call-open', app => 'email_test', type => 'start', subtype => 'phone',
		timestamp => ts(2026, 11, 7, 11, 55), stop_seen => '', duration => 0, account => $fixture_number });
	my $r = &subs::guide_phone_answer(qa({ mode => 'current' }));
	ok($r && $r->{'ok'}, 'current answers with an open call row');
	like($r->{'speech'}, qr/There is a call open now: Email Test since 11:55am\./, 'the open row names the caller');
	$r = &subs::guide_phone_answer(qa({ mode => 'status' }));
	like($r->{'speech'}, qr/a call is open now/, 'status reports the open call');
	$db->query('delete from appointments where uuid = ?', $open_uuid);
}
{
	write_sco_status('idle');
	my $r = &subs::guide_phone_answer(qa({ mode => 'status' }));
	ok($r && $r->{'ok'}, 'status answers');
	like($r->{'speech'}, qr/^Phone: 7 calls logged \(4 answered, 3 missed\); screening on; no call up now; 2 voicemails filed\.$/, 'status sums the log, the switch and the voicemail count');
	$r = &subs::guide_phone_answer(qa({ mode => 'summary' }));
	like($r->{'speech'}, qr/^Phone: 7 calls logged/, 'the summary alias settles');
	unlink $ENV{'JAWNOS_SCO_STATUS_FILE'};
}

# ------------------------------------------------------------ commands: staged plan layer only, never executed
my @commands;
sub command {
	my ($label) = @_;
	push @commands, $label;
}

{
	# The staged phone app actions are live and confirm-gated in the
	# registry; the plan only ever names them.
	require './perl/gb/10_voice_actions_comms.pl';
	my %by;
	foreach my $a (@gb::app_actions) {
		next unless ($a->{'app'} // '') eq 'phone';
		$by{ $a->{'do'} } = $a;
	}
	foreach my $do (qw(dial start_screening callback_missed)) {
		ok($by{$do}, "the staged phone $do action is declared");
		ok(length($by{$do}->{'confirm'} // ''), "the $do action is confirm-gated");
		command("staged action $do");
	}
}

{
	my $plan = help::phone_intent_plan('call testing');
	is($plan->{'action'} // '', 'app', 'call testing stages at the plan layer');
	is($plan->{'app'} // '', 'phone', 'for the phone app');
	is($plan->{'do'} // '', 'dial', 'as a staged dial');
	is($plan->{'params'}->{'number'} // '', '5555550102', 'the number the contact helper settled');
	is($plan->{'params'}->{'person'} // '', 'testing', 'naming the person');
	ok($plan->{'final'}, 'the dial plan is final (staged for confirmation, never run here)');
	command('call testing');
	$plan = help::phone_intent_plan('dial 5199188319');
	is($plan->{'params'}->{'number'} // '', '5199188319', 'a said number stages as said');
	command('dial a said number');
	$plan = help::phone_intent_plan('please call 5551234 now');
	is($plan->{'params'}->{'number'} // '', '5551234', 'a polite dial stages');
	command('polite dial');
	$plan = help::phone_intent_plan('call zzznope');
	ok(!$plan, 'an unknown person declines - never a guessed number');
	command('decline unknown person');
	$plan = help::phone_intent_plan('call 123');
	ok(!$plan, 'too few digits declines');
	command('decline short number');
	$plan = help::phone_intent_plan('call me');
	ok(!$plan, 'call me declines');
	command('decline call me');
	$plan = help::phone_intent_plan('turn call screening on');
	is($plan->{'do'} // '', 'start_screening', 'screening on stages the toggle');
	is($plan->{'params'}->{'enabled'} // '', '1', 'enabled 1');
	command('screening on');
	$plan = help::phone_intent_plan('turn call screening off');
	is($plan->{'params'}->{'enabled'} // '', '0', 'screening off stages enabled 0');
	command('screening off');
	$plan = help::phone_intent_plan('stop screening my calls');
	is($plan->{'params'}->{'enabled'} // '', '0', 'stop screening stages off');
	command('stop screening');
	$plan = help::phone_intent_plan('start screening');
	is($plan->{'params'}->{'enabled'} // '', '1', 'start screening stages on');
	command('start screening');
	$plan = help::phone_intent_plan('call back the last missed call');
	is($plan->{'do'} // '', 'dial', 'calling back stages a dial');
	is($plan->{'params'}->{'number'} // '', '5555550104', 'of the newest missed caller the rows settle on');
	command('call back missed');
	$plan = help::phone_intent_plan('arm the receptionist');
	ok(!$plan, 'arming the gateway declines in this plan (its own action)');
	command('decline arm');
	foreach my $text (
		'text testing',
		'send a message to testing',
		'messaging testing',
		'who is testing',
		'when did I last talk to testing',
		'what are my recent calls',
		'who called me',
		'how many missed calls do I have',
		'call',
		'dial',
	) {
		ok(!help::phone_intent_plan($text), "phone plan declines (read, chat or unsettled): $text");
		command("decline: $text");
	}
}

{
	my $rule = eval { &subs::guide_turn_action_rule({ question => 'Call testing.' }) };
	ok(!$rule || ($rule->{'action'} // '') ne 'phone_query', 'the Guide rule leaves a dial to the staged plan');
	command('rule leaves dial alone');
	my $rule2 = eval { &subs::guide_turn_action_rule({ question => 'Text testing hello.' }) };
	ok(!$rule2 || ($rule2->{'action'} // '') ne 'phone_query', 'the Guide rule leaves texting to the chat lane');
	command('rule leaves texting alone');
}

# ------------------------------------------------------------ declaration and wiring
my ($tool) = grep { ($_->{'name'} // '') eq 'phone_query' } @gb::guide_tools;
ok($tool, 'the runtime registry holds phone_query');
like($tool->{'desc'} // '', qr/stays with the chat lane/, 'its words name the chat boundary');
like($tool->{'desc'} // '', qr/stays with People/, 'its words name the People boundary');
like($tool->{'desc'} // '', qr/never places a call/, 'its words say it only reads');
ok($tool && ($tool->{'args'} // {})->{'number'}, 'it takes a number');
my ($fallback) = grep { ($_->{'name'} // '') eq 'phone_query' } @gb::guide_tools_fallback;
ok($fallback, 'the hand-written fallback row is in step');
is(scalar @gb::guide_tools, 101, 'the registry now holds 101 tools');
is(eval { &subs::voice_verb_group('phone_query') }, 'records', 'its voice group resolves to records');

my %route = map { lc($_->[1]) . ' ' . $_->[2] => $_->[3] } @{ JawnOS::Routes->table };
is($route{'get /manager/help/phone_query'}, 'action_37743', 'the phone route names its action');
ok(defined &main::Manager::action_37743, 'the controller action exists');

my $help_js = read_file('public/js/manager/help.js');
like($help_js, qr#/manager/help/phone_query#, 'the browser executor calls the route');
like($help_js, qr/a\.action === 'phone_query'/, 'the browser recognises the verb');

my $part29 = read_file('lib/JawnOS/Manager/Part29.pm');
like($part29, qr/phone_query => \{ path => '\/manager\/help\/phone_query'/, 'the voice path re-dispatches the same route');
like($part29, qr/guide_program_read_verb.*?phone_query/s, 'programs treat it as a read, no confirmation');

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
my $c = $controller->('/manager/help/phone_query');
$c->req->url->query({ mode => 'recent', timestamp => $now });
&main::Manager::action_37743($c);
my $body = $c->res->json;
ok($body && $body->{'ok'}, 'the controller answers');
like($body->{'speech'} // '', qr/Recent calls \(7\)/, 'with the recent calls');

$c = $controller->('/manager/help/phone_query');
$c->req->url->query({ mode => 'teleport' });
&main::Manager::action_37743($c);
$body = $c->res->json;
ok($body && !$body->{'ok'}, 'an unknown mode is an error, not a guess');

diag('reads: ' . scalar(@reads) . ', commands: ' . scalar(@commands) . ', statements: ' . (scalar(@reads) + scalar(@commands)));
done_testing();
