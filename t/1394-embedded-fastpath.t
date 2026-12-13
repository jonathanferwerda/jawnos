# tests-for: lib/JawnOS/Domain/VoiceFunnel.pm lib/JawnOS/Domain/Guide.pm lib/JawnOS/Domain/Loader.pm lib/JawnOS/Domain/GuideEmbedded.pm
# covers:    the fast path for embedded questions: spoken and
#           typed questions about a watch, deck or board's
#           battery (one named, all, or the lowest), who is
#           online, how many rooms a watch or deck shows,
#           firmware status and the torch/NFC no-state answers
#           settle without the model in the watch funnel, the
#           Guide's deterministic rule and its learned fast
#           path, while the parser declines host-computer
#           battery, house climate/lights, people presence and
#           every command shape. No route is ever executed:
#           commands decline here and are asserted only at the
#           plan layer in t/1393.
#           OTA routes are never executed here, no firmware is ever
#           read-verb maps.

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

my ($fh, $dbfile) = tempfile('jawnos-embf-XXXXXX', TMPDIR => 1, UNLINK => 1);
close $fh;
my $sql = Mojo::SQLite->new('sqlite:' . $dbfile);
my $db  = $sql->db;
$db->query('create table settings (setting text, value text, timestamp text, id integer primary key autoincrement, '
	. 'app text, server_time text, device text, browser_tab_id text, uuid text, ost text, subsetting text)');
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
	my ($app, $setting, $value, $subsetting) = @_;
	$set_n++;
	$db->query('insert into settings (setting, value, app, device, uuid, server_time, subsetting) values (?,?,?,?,?,?,?)',
		$setting, $value, $app, $device, 'set-' . $set_n, $now, $subsetting // '');
}
sub door {
	my ($purpose, $chip, $specs) = @_;
	setting($purpose, 'operator_door', encode_json({ __specs => $specs }), $chip);
}
door('watch', 'chip-watch-1', { room_count => 3, fw_version => '1.2', auto_ota => 'off', name => 'Testing Watch' });
door('teletype', 'chip-deck-1', { room_count => 2, fw_version => '2.0', name => 'Testings Deck' });
door('microcontroller', 'chip-board-1', { fw_version => '0.9', auto_ota => 'on', name => 'Testing Board' });
# chip-board-2 and chip-watch-2 have no door on record.
setting('me', 'room_count', '4', 'chip-watch-2');

my @devices = (
	{ chip_id => 'chip-watch-1', name => 'Testing Watch', model => 'Watch', purpose => 'watch',
		ip => '192.0.2.11', bt => '', battery => 84, battery_mv => 3900, status => 'discharging',
		link => 'wifi', online => 1, seen => $now - 300000, host => 'Test Machine' },
	{ chip_id => 'chip-deck-1', name => 'Testings Deck', model => 'Deck', purpose => 'teletype',
		ip => '', bt => 'aa:bb', battery => 57, battery_mv => 3650, status => 'charging',
		link => 'bluetooth', online => 1, seen => $now - 120000, host => 'Test Machine' },
	{ chip_id => 'chip-board-1', name => 'Testing Board', model => 'Pico 2 W', purpose => 'microcontroller',
		ip => '192.0.2.13', bt => '', battery => 12, battery_mv => 3100, status => 'discharging',
		link => '', online => 0, seen => $now - 7200000, host => 'Test Machine' },
	{ chip_id => 'chip-board-2', name => 'Testingser Board', model => 'Pico W', purpose => 'microcontroller',
		ip => '', bt => '', battery => undef, battery_mv => undef, status => '',
		link => '', online => 0, seen => 0, host => 'Test Machine' },
	{ chip_id => 'chip-watch-2', name => 'Spare Watch', model => 'Watch', purpose => 'watch',
		ip => '192.0.2.15', bt => '', battery => undef, battery_mv => undef, status => '',
		link => 'wifi', online => 1, seen => $now - 60000, host => 'Test Machine' },
);
# An older, staler copy of the watch in this machine's own embedded cache:
# the newest sighting wins, as levels_devices keeps it.
my @stale = (
	{ chip_id => 'chip-watch-1', name => 'Testing Watch', model => 'Watch', purpose => 'watch',
		ip => '192.0.2.11', battery => 40, battery_mv => 3500, status => 'discharging',
		link => 'wifi', online => 1, seen => $now - 86400000, host => 'Test Machine' },
);

subs::preload($_) for qw(cache_get firmware_staged guide_embedded_answer _guide_embedded_devices _guide_embedded_resolve);
local *subs::cache_get = sub {
	my ($params) = @_;
	my $sub = $params->{'subcontext'} // '';
	# The snapshot also carries this machine's own row: a laptop battery
	# that must never be listed as a board.
	return { at => $now, machines => [{ hostname => 'Test Machine', battery => { percentage => 91 } }],
		devices => [@devices] } if $sub eq 'current';
	return { at => $now, devices => [@stale, @devices] } if $sub eq 'embedded';
	return {};
};
my $firmware_calls = 0;
local *subs::firmware_staged = sub {
	my ($edt) = @_;
	$firmware_calls++;
	if (($edt // '') eq 'watch') {
		return { edt => $edt, name => 'watch', exists => 1, sidecar => 1, current => 1,
			staged_version => '1.3', version => '1.3', reason => '' };
	}
	if (($edt // '') eq 'teletype') {
		return { edt => $edt, name => 'deck', exists => 1, sidecar => 1, current => 0,
			staged_version => '2.0', version => '2.0',
			reason => 'the staged image does not match its sidecar - run perl scripts/stage_firmware.pl' };
	}
	return { edt => $edt, name => 'alarmclock', exists => 0, sidecar => 0, current => 0,
		staged_version => '', version => '1.0',
		reason => 'no image staged at jp/alarmclock/build - run perl scripts/stage_firmware.pl' };
};

local *subs::rightNow = sub { $now };

$db->query('create table guide_turn (uuid text, timestamp text, server_time text, device text, surface text, topic text, window_app text, question text, answer text, action text, action_args text, action_ok text, action_app text, verdict text, outcome text)');

# ------------------------------------------------------------ claimed questions
my @embedded_questions = (
	[ 'What is the battery on Testing Watch?', qr/^Testing Watch battery: 84%/ ],
	[ 'Testing Watch\'s battery?', qr/^Testing Watch battery: 84%/ ],
	[ 'How much battery does Testing Watch have?', qr/^Testing Watch battery:/ ],
	[ 'Is Testing Watch\'s battery low?', qr/^Testing Watch battery: 84%/ ],
	[ 'Which board has the lowest battery?', qr/^Lowest battery: Testing Board/ ],
	[ 'What is the lowest battery?', qr/^Lowest battery: Testing Board \(board\), 12%/ ],
	[ 'Watch batteries?', qr/^Batteries, lowest first: Testing Board/ ],
	[ 'Board batteries?', qr/^Batteries, lowest first/ ],
	[ 'Is Testing Watch online?', qr/^Testing Watch \(watch\) is online over wifi/ ],
	[ 'Is Testing Board online?', qr/^Testing Board \(board\) is offline/ ],
	[ 'Which boards are online?', qr/^Online now: Spare Watch/ ],
	[ 'How many rooms does Testing Watch show?', qr/^Testing Watch shows 3 rooms\./ ],
	[ 'How many rooms does Testings Deck show?', qr/^Testings Deck shows 2 rooms\./ ],
	[ 'What firmware is Testing Watch running?', qr/Testing Watch firmware: running v1\.2/ ],
	[ 'Testing Watch firmware version?', qr/^Testing Watch firmware: running v1\.2/ ],
	[ 'Is Testings Deck up to date?', qr/Testings Deck firmware: running v2\.0; up to date/ ],
	[ 'What version is Testing Watch running?', qr/Testing Watch firmware:/ ],
	[ 'Is the flashlight on?', qr/do not hold a reading of the phone torch's state/ ],
	[ 'Is NFC on?', qr/^NFC here is one-shot/ ],
	[ 'List my boards.', qr/^Boards \(5\): Spare Watch/ ],
	[ 'Show my watches.', qr/^Boards \(5\): Spare Watch/ ],
	[ 'How many boards do I have?', qr/^5 boards \(2 boards, 1 deck, 2 watches\)/ ],
	[ 'Board status please.', qr/^Boards \(5\): 3 online, 2 offline/ ],
);

foreach my $case (@embedded_questions) {
	my ($text, $expect) = @{$case};
	my $r = eval { &subs::voice_funnel_embedded_answer($text, { chip_id => $device }) };
	ok($r && $r->{'handled'} && ($r->{'kind'} // '') eq 'embedded', "embedded fast path handles: $text");
	like($r->{'speech'} // '', $expect, "embedded fast path answers: $text");
}

# ------------------------------------------------------------ the parameters settle
{
	my $p = &subs::_voice_funnel_embedded_params('What is the battery on Testing Watch?', {});
	is($p->{'mode'} // '', 'battery', 'a named battery settles battery mode');
	is($p->{'name'} // '', 'testing watch', 'with the named board');
	$p = &subs::_voice_funnel_embedded_params('Which board has the lowest battery?', {});
	is($p->{'mode'} // '', 'lowest', 'the lowest battery settles lowest mode');
	$p = &subs::_voice_funnel_embedded_params('Is Testing Watch online?', {});
	is($p->{'mode'} // '', 'presence', 'a named online settles presence mode');
	is($p->{'name'} // '', 'testing watch', 'with the named board');
	$p = &subs::_voice_funnel_embedded_params('How many rooms does Testing Watch show?', {});
	is($p->{'mode'} // '', 'rooms', 'a rooms question settles rooms mode');
	$p = &subs::_voice_funnel_embedded_params('Testing Watch firmware version?', {});
	is($p->{'mode'} // '', 'ota', 'a firmware question settles ota status mode');
	$p = &subs::_voice_funnel_embedded_params('Is the flashlight on?', {});
	is($p->{'mode'} // '', 'flashlight', 'a torch state question settles flashlight mode');
	$p = &subs::_voice_funnel_embedded_params('List my boards.', {});
	is($p->{'mode'} // '', 'list', 'a board list settles list mode');
	$p = &subs::_voice_funnel_embedded_params('How many boards do I have?', {});
	is($p->{'mode'} // '', 'counts', 'a boards count settles counts mode');
}

# ------------------------------------------------------------ declines
foreach my $text (
	# host-computer battery stays the power app's (and a bare battery
	# question with no board word settles nothing)
	'How much battery does my laptop have?',
	'What is the phone battery?',
	'Is my computer battery low?',
	'What is the battery on this machine?',
	'How much battery left?',
	'What is its battery?',
	# house room climate and lights stay the house app's
	'What is the temperature in the kitchen?',
	'How many rooms are in the kitchen?',
	'Turn the kitchen lights on.',
	'Are the lights on in the bedroom?',
	# people presence and identity stay people's / travel's
	'Is Testing online?',
	'Is Testing home?',
	'Where is Testing?',
	'Who is Testing?',
	'When did I last see Testing?',
	"What's Testing's birthday?",
	# commands decline here (plan layer only, t/1393); a firmware send
	# declines outright everywhere
	'Turn on the flashlight.',
	'Turn the flashlight off.',
	'Start an NFC scan.',
	'Set Testing Watch to show 3 rooms.',
	'Update Testing Watch firmware.',
	'Send the firmware to Testing Board.',
	'Flash the pico firmware.',
	'Pair Testing Watch.',
	# no board word: the device does not settle
	'Is it online?',
	'How is it doing online?',
	# other panels
	'What is the weather on my watch?',
	'Show my latest photo.',
	'What is on my agenda today?',
) {
	my $params = eval { &subs::_voice_funnel_embedded_params($text, { chip_id => $device }) };
	ok(!$params, "the embedded fast path declines: $text");
	my $r = eval { &subs::voice_funnel_embedded_answer($text, { chip_id => $device }) };
	ok(!$r || !$r->{'handled'}, "the embedded answer declines: $text");
}

# ------------------------------------------------------------ through the whole funnel
{
	my $r = eval { &subs::voice_funnel_fast('What is the battery on Testing Watch?', { chip_id => $device }) };
	ok($r && $r->{'handled'} && ($r->{'kind'} // '') eq 'embedded', 'the chain hands the watch battery question to embedded');
}
{
	my $r = eval { &subs::voice_funnel_fast('List my boards.', { chip_id => $device }) };
	ok($r && $r->{'handled'} && ($r->{'kind'} // '') eq 'embedded', 'the chain hands the board list question to embedded');
}
foreach my $text (
	'How much battery does my laptop have?',
	'What is the temperature in the kitchen?',
	'Is Testing online?',
	'Update Testing Watch firmware.',
	'Turn on the flashlight.',
	'Set Testing Watch to show 3 rooms.',
) {
	my $r = eval { &subs::voice_funnel_fast($text, { chip_id => $device }) };
	ok(!$r || ($r->{'kind'} // '') ne 'embedded', "the chain leaves it alone: $text");
}

# ------------------------------------------------------------ the Guide's rule
{
	my $rule = eval { &subs::guide_turn_action_rule({ question => 'What is the battery on Testing Watch?' }) };
	is($rule->{'action'} // '', 'embedded_query', 'the Guide rule routes the watch battery question');
	is($rule->{'params'}->{'mode'} // '', 'battery', 'as the battery');
}
{
	my $rule = eval { &subs::guide_turn_action_rule({ question => 'Which boards are online?' }) };
	is($rule->{'action'} // '', 'embedded_query', 'the Guide rule routes the online question');
	is($rule->{'params'}->{'mode'} // '', 'presence', 'as presence');
}
{
	my $rule = eval { &subs::guide_turn_action_rule({ question => 'List my boards.' }) };
	is($rule->{'action'} // '', 'embedded_query', 'the Guide rule routes the board list question');
}
foreach my $text (
	'How much battery does my laptop have?',
	'What is the temperature in the kitchen?',
	'Is Testing online?',
	'Update Testing Watch firmware.',
	'Turn on the flashlight.',
	'When did I last see Testing?',
) {
	my $rule = eval { &subs::guide_turn_action_rule({ question => $text }) };
	ok(!$rule || ($rule->{'action'} // '') ne 'embedded_query', "the Guide rule leaves it alone: $text");
}

# ------------------------------------------------------------ the learned fast path
$db->query("insert into guide_turn (uuid, timestamp, surface, question, answer, action, verdict) values ('turn-emb-1', ?, 'act', 'list my boards', 'Boards (5).', 'embedded_query', '1')", $now);
$db->query("insert into guide_turn (uuid, timestamp, surface, question, answer, action, verdict) values ('turn-emb-2', ?, 'act', 'what is the battery on testing watch', 'Testing Watch battery: 84%.', 'embedded_query', '1')", $now);
{
	my $fast = eval { &subs::guide_turn_action_fast({ question => 'List my boards.' }) };
	is($fast->{'action'} // '', 'embedded_query', 'a labelled board-list turn makes the same question fast');
	is($fast->{'params'}->{'mode'} // '', 'list', 'with the mode the extractor settled');
}
{
	my $fast = eval { &subs::guide_turn_action_fast({ question => 'What is the battery on Testing Watch?' }) };
	is($fast->{'action'} // '', 'embedded_query', 'a labelled battery turn makes the same question fast');
	is($fast->{'params'}->{'mode'} // '', 'battery', 'with the battery mode the extractor settled');
}

done_testing();
