# tests-for: lib/JawnOS/Domain/GuideEmbedded.pm lib/JawnOS/Domain/Loader.pm lib/JawnOS/Domain/VoiceFunnel.pm lib/JawnOS/Controller/manager_help.pm lib/JawnOS/Routes/manager_help.pm lib/JawnOS/Manager/Part29.pm lib/JawnOS/Domain/Ai.pm perl/gb/03_engines_and_tools.pl perl/gb/guide_tools.jawncode perl/gb/guide_tools_generated.pl perl/help.pl public/js/manager/help.js
# covers:    embedded statements a normal person would use on the
#           Embedded panel: reads against a fixture levels cache and
#           operator doors (board status and counts, each board's
#           battery and the lowest, a named board's presence, how
#           many rooms a watch or deck shows, firmware status against
#           a stubbed staged image, and the torch/NFC no-state
#           answers) and commands asserted ONLY at the plan/staging
#           layer (embedded_intent_plan returns the staged flashlight,
#           rooms or nfc action; the flashlight, room_count, NFC and
#           OTA routes are never executed here, no firmware is ever
#           pushed and the staged-image check is never even called).
#           Plus declaration, route, controller, browser branch and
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

my ($fh, $dbfile) = tempfile('jawnos-embq-XXXXXX', TMPDIR => 1, UNLINK => 1);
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

sub qa {
	my ($extra) = @_;
	return { timestamp => $now, %{ $extra } };
}

my @reads = (
	# status (1-10)
	[ 'Board status.', qa({ mode => 'status' }), qr/^Boards \(5\): 3 online, 2 offline; 2 boards, 1 deck, 2 watches\. Lowest battery: Testing Board, 12% and discharging \(offline\)\./ ],
	[ 'No mode asks for status.', qa({}), qr/^Boards \(5\): 3 online/ ],
	[ 'Summary alias.', qa({ mode => 'summary' }), qr/^Boards \(5\)/ ],
	[ 'Status shouted.', qa({ mode => ' STATUS ' }), qr/3 online, 2 offline/ ],
	[ 'Status never lists the host battery.', qa({ mode => 'status' }), qr/91/ ], # replaced below (negative check)
	[ 'Status with a timestamp.', qa({ mode => 'status', timestamp => $now }), qr/Lowest battery: Testing Board/ ],
	[ 'Status with a bogus count.', qa({ mode => 'status', count => 'banana' }), qr/^Boards \(5\)/ ],
	[ 'Status for watches only.', qa({ mode => 'status', edt => 'watch' }), qr/^Boards \(2\): 2 online, 0 offline; 2 watches\./ ],
	[ 'Status for boards only.', qa({ mode => 'status', edt => 'microcontroller' }), qr/^Boards \(2\): 0 online, 2 offline; 2 boards\. Lowest battery: Testing Board/ ],
	[ 'unknown mode is refused', qa({ mode => 'teleport' }), qr/could not read that embedded question/ ],
	# list (11-20)
	[ 'List the boards.', qa({ mode => 'list' }), qr/^Boards \(5\): Spare Watch \(watch, online, wifi, seen by Test Machine\); Testing Board \(board, offline, 12% \(3100 mV\) discharging, seen by Test Machine\); Testing Watch \(watch, online, 84% \(3900 mV\) discharging, wifi, seen by Test Machine\); Testings Deck \(deck, online, 57% \(3650 mV\) charging, bluetooth, seen by Test Machine\); Testingser Board \(board, offline, seen by Test Machine\)\./ ],
	[ 'Boards alias.', qa({ mode => 'boards' }), qr/^Boards \(5\): Spare Watch/ ],
	[ 'Devices alias.', qa({ mode => 'devices' }), qr/^Boards \(5\)/ ],
	[ 'List, two only.', qa({ mode => 'list', count => 2 }), qr/Testing Board.*and 3 more\./s ],
	[ 'List, one only.', qa({ mode => 'list', count => 1 }), qr/^Boards \(5\): Spare Watch \(watch, online, wifi, seen by Test Machine\); and 4 more\./ ],
	[ 'List, twenty asked.', qa({ mode => 'list', count => 20 }), qr/Testingser Board \(board, offline/ ],
	[ 'List, zero asked.', qa({ mode => 'list', count => 0 }), qr/^Boards \(5\): Spare Watch/ ],
	[ 'List shows the newest watch reading, not the stale copy.', qa({ mode => 'list', count => 20 }), qr/Testing Watch \(watch, online, 84%/ ],
	[ 'List for watches only.', qa({ mode => 'list', edt => 'watch' }), qr/^Boards \(2\): Spare Watch.*Testing Watch/s ],
	[ 'List shouted mode.', qa({ mode => ' LIST ' }), qr/^Boards \(5\)/ ],
	# battery (21-36)
	[ 'Every battery, lowest first.', qa({ mode => 'battery' }), qr/^Batteries, lowest first: Testing Board 12% discharging \(offline\); Testings Deck 57% charging; Testing Watch 84% discharging\./ ],
	[ 'Batteries alias.', qa({ mode => 'batteries' }), qr/^Batteries, lowest first: Testing Board/ ],
	[ 'Charge alias.', qa({ mode => 'charge' }), qr/^Batteries, lowest first/ ],
	[ 'Levels alias.', qa({ mode => 'levels' }), qr/^Batteries, lowest first/ ],
	[ 'Batteries, two only.', qa({ mode => 'battery', count => 2 }), qr/Testing Board 12%.*Testings Deck 57%.*and 1 more/s ],
	[ 'Batteries, zero asked.', qa({ mode => 'battery', count => 0 }), qr/^Batteries, lowest first: Testing Board/ ],
	[ 'Battery of Testing Watch.', qa({ mode => 'battery', name => 'Testing Watch' }), qr/^Testing Watch battery: 84% \(3900 mV\), discharging, online over wifi\./ ],
	[ 'Battery by device arg.', qa({ mode => 'battery', device => 'Testing Watch' }), qr/^Testing Watch battery: 84%/ ],
	[ 'Battery of the board by chip.', qa({ mode => 'battery', chip_id => 'chip-board-1' }), qr/^Testing Board battery: 12% \(3100 mV\), discharging, offline, last seen Nov 07, 2026 at 10:00am\./ ],
	[ 'Battery of Testings Deck.', qa({ mode => 'battery', name => 'Testings Deck' }), qr/^Testings Deck battery: 57% \(3650 mV\), charging, online over bluetooth\./ ],
	[ 'Battery held for nobody onboard.', qa({ mode => 'battery', name => 'Spare Watch' }), qr/^Spare Watch battery: no reading is held, online over wifi\./ ],
	[ 'Battery of an unknown board.', qa({ mode => 'battery', name => 'Zzz Board' }), qr/^I do not know a watch, deck or board called Zzz Board\./ ],
	[ 'Battery, ambiguous name.', qa({ mode => 'battery', name => 'Testing' }), qr/That name matches more than one device: .*Name the watch, deck or board you mean\./ ],
	[ 'Battery, ambiguous purpose word.', qa({ mode => 'battery', name => 'watch' }), qr/That name matches more than one device: Spare Watch \(watch\), Testing Watch \(watch\)\./ ],
	[ 'Lowest battery.', qa({ mode => 'lowest' }), qr/^Lowest battery: Testing Board \(board\), 12% and discharging, offline, last seen Nov 07, 2026 at 10:00am\./ ],
	[ 'Lowest alias.', qa({ mode => 'lowest_battery' }), qr/^Lowest battery: Testing Board/ ],
	# presence (37-46)
	[ 'Who is online.', qa({ mode => 'presence' }), qr/^Online now: Spare Watch \(watch, online, wifi, seen by Test Machine\); Testing Watch \(watch, online, 84% \(3900 mV\) discharging, wifi, seen by Test Machine\); Testings Deck \(deck, online, 57% \(3650 mV\) charging, bluetooth, seen by Test Machine\)\. Offline: Testing Board \(last seen Nov 07, 2026 at 10:00am\); Testingser Board \(last seen an unknown time\)\./ ],
	[ 'Online alias.', qa({ mode => 'online' }), qr/^Online now: Spare Watch/ ],
	[ 'Is Testing Watch online.', qa({ mode => 'presence', name => 'Testing Watch' }), qr/^Testing Watch \(watch\) is online over wifi, seen Nov 07, 2026 at 11:55am\./ ],
	[ 'Is Testing Board online.', qa({ mode => 'presence', name => 'Testing Board' }), qr/^Testing Board \(board\) is offline, last seen Nov 07, 2026 at 10:00am\./ ],
	[ 'Is the deck online.', qa({ mode => 'presence', name => 'deck' }), qr/^Testings Deck \(deck\) is online over bluetooth/ ],
	[ 'Is Spare online.', qa({ mode => 'presence', name => 'Spare' }), qr/^Spare Watch \(watch\) is online/ ],
	[ 'Presence of an unknown board.', qa({ mode => 'presence', name => 'Zzz Board' }), qr/do not know a watch, deck or board called Zzz Board/ ],
	[ 'Presence, ambiguous name.', qa({ mode => 'presence', name => 'Testing' }), qr/matches more than one device/ ],
	[ 'Presence for boards only.', qa({ mode => 'presence', edt => 'microcontroller' }), qr/^No boards are online now\. Offline: Testing Board/ ],
	[ 'Seen alias.', qa({ mode => 'seen' }), qr/^Online now:/ ],
	# rooms (47-56)
	[ 'Rooms on every device.', qa({ mode => 'rooms' }), qr/^Rooms shown: Spare Watch shows 4 rooms; Testing Board has no rooms to show \(a board shows pins, not rooms\); Testing Watch shows 3 rooms; Testings Deck shows 2 rooms; Testingser Board has no rooms to show \(a board shows pins, not rooms\)\./ ],
	[ 'Room count alias.', qa({ mode => 'room_count' }), qr/^Rooms shown: Spare Watch shows 4 rooms/ ],
	[ 'Rooms on Testing Watch.', qa({ mode => 'rooms', name => 'Testing Watch' }), qr/^Testing Watch shows 3 rooms\./ ],
	[ 'Rooms on Testings Deck.', qa({ mode => 'rooms', name => 'Testings Deck' }), qr/^Testings Deck shows 2 rooms\./ ],
	[ 'Rooms fallback setting for Spare Watch.', qa({ mode => 'rooms', name => 'Spare Watch' }), qr/^Spare Watch shows 4 rooms\./ ],
	[ 'Rooms on a board.', qa({ mode => 'rooms', name => 'Testing Board' }), qr/^Testing Board has no rooms to show \(a board shows pins, not rooms\)\./ ],
	[ 'Rooms, ambiguous name.', qa({ mode => 'rooms', name => 'Testing' }), qr/matches more than one device/ ],
	[ 'Rooms, two only.', qa({ mode => 'rooms', count => 2 }), qr/Spare Watch shows 4 rooms; Testing Board has no rooms.*and 3 more/s ],
	[ 'Rooms for watches only.', qa({ mode => 'rooms', edt => 'watch' }), qr/^Rooms shown: Spare Watch shows 4 rooms; Testing Watch shows 3 rooms\./ ],
	[ 'Rooms of an unknown board.', qa({ mode => 'rooms', name => 'Zzz Watch' }), qr/do not know a watch, deck or board called Zzz Watch/ ],
	# firmware / ota status (57-68)
	[ 'Firmware for every board.', qa({ mode => 'ota' }), qr/^Firmware: Spare Watch firmware: no version on record; staged v1\.3 is newer and provably current; Testing Board firmware: running v0\.9; no image is staged on this machine; automatic updates on; Testing Watch firmware: running v1\.2; staged v1\.3 is newer and provably current; automatic updates off; Testings Deck firmware: running v2\.0; up to date; the staged image is not current \(the staged image does not match its sidecar - run perl scripts\/stage_firmware\.pl\); Testingser Board firmware: no version on record; no image is staged on this machine - run stage_firmware\. I only report firmware here: sending an update from words is out of scope, so use the Embedded panel's OTA button when you mean to send one\./s ],
	[ 'Firmware of Testing Watch.', qa({ mode => 'ota', name => 'Testing Watch' }), qr/^Testing Watch firmware: running v1\.2; staged v1\.3 is newer and provably current; automatic updates off\. I only report firmware here/s ],
	[ 'Firmware of Testings Deck is up to date but not current.', qa({ mode => 'ota', name => 'Testings Deck' }), qr/^Testings Deck firmware: running v2\.0; up to date; the staged image is not current/ ],
	[ 'Firmware of Testing Board, nothing staged.', qa({ mode => 'ota', name => 'Testing Board' }), qr/^Testing Board firmware: running v0\.9; no image is staged on this machine; automatic updates on\./ ],
	[ 'Firmware of Testingser Board, nothing on record.', qa({ mode => 'ota', name => 'Testingser Board' }), qr/^Testingser Board firmware: no version on record; no image is staged on this machine - run stage_firmware\./ ],
	[ 'Firmware alias mode.', qa({ mode => 'firmware', name => 'Testing Watch' }), qr/^Testing Watch firmware:/ ],
	[ 'Versions alias mode.', qa({ mode => 'versions', name => 'Testing Watch' }), qr/^Testing Watch firmware:/ ],
	[ 'Updates alias mode.', qa({ mode => 'updates', name => 'Testing Watch' }), qr/^Testing Watch firmware:/ ],
	[ 'Firmware by chip.', qa({ mode => 'ota', chip_id => 'chip-board-1' }), qr/^Testing Board firmware:/ ],
	[ 'Firmware of an unknown board.', qa({ mode => 'ota', name => 'Zzz Board' }), qr/do not know a watch, deck or board called Zzz Board/ ],
	[ 'Firmware, ambiguous name.', qa({ mode => 'ota', name => 'Testing' }), qr/matches more than one device/ ],
	[ 'Firmware refusal is in the words.', qa({ mode => 'ota', name => 'Testing Watch' }), qr/sending an update from words is out of scope/ ],
	# torch and NFC hold no state (69-74)
	[ 'Flashlight state.', qa({ mode => 'flashlight' }), qr/do not hold a reading of the phone torch's state: nothing records whether the flashlight is on\./ ],
	[ 'Flashlight with a name still holds no state.', qa({ mode => 'flashlight', name => 'Testing Watch' }), qr/do not hold a reading of the phone torch's state/ ],
	[ 'Torch words, shouted mode.', qa({ mode => ' FLASHLIGHT ' }), qr/nothing records whether the flashlight is on/ ],
	[ 'NFC state.', qa({ mode => 'nfc' }), qr/^NFC here is one-shot: a scan arms the phone reader for a single tag, and nothing holds a standing on\/off state to read\. Ask me to start an NFC scan and I will stage it for confirmation\./ ],
	[ 'NFC with a name.', qa({ mode => 'nfc', name => 'Testing Watch' }), qr/nothing holds a standing on\/off state/ ],
	[ 'NFC shouted mode.', qa({ mode => ' NFC ' }), qr/one-shot/ ],
	# counts (75-82)
	[ 'Counts.', qa({ mode => 'counts' }), qr/^5 boards \(2 boards, 1 deck, 2 watches\); 3 online, 2 offline; 3 with a battery reading\./ ],
	[ 'Count alias.', qa({ mode => 'count' }), qr/^5 boards/ ],
	[ 'Counts shouted.', qa({ mode => ' COUNTS ' }), qr/3 with a battery reading\./ ],
	[ 'Counts with a timestamp.', qa({ mode => 'counts', timestamp => $now }), qr/^5 boards \(2 boards/ ],
	[ 'Counts never the host machine.', qa({ mode => 'counts' }), qr/91/ ], # replaced below (negative check)
	[ 'Counts for watches only.', qa({ mode => 'counts', edt => 'watch' }), qr/^2 boards \(2 watches\); 2 online, 0 offline; 1 with a battery reading\./ ],
	[ 'Counts for boards only.', qa({ mode => 'counts', edt => 'microcontroller' }), qr/^2 boards \(2 boards\); 0 online, 2 offline; 1 with a battery reading\./ ],
	[ 'Counts with a bogus count arg.', qa({ mode => 'counts', count => 'banana' }), qr/^5 boards/ ],
	# one named board whole (83-88)
	[ 'One board whole.', qa({ mode => 'one', name => 'Testing Watch' }), qr/^Testing Watch \(watch, online, 84% \(3900 mV\) discharging, wifi, seen by Test Machine\); shows 3 rooms; Testing Watch firmware: running v1\.2; staged v1\.3 is newer and provably current; automatic updates off\./ ],
	[ 'One alias device.', qa({ mode => 'device', name => 'Testing Board' }), qr/^Testing Board \(board, offline, 12% \(3100 mV\) discharging, seen by Test Machine\); has no rooms to show; Testing Board firmware:/ ],
	[ 'One with no name.', qa({ mode => 'one' }), qr/^Name a watch, deck or board to read\./ ],
	[ 'One unknown.', qa({ mode => 'one', name => 'Zzz Board' }), qr/do not know a watch, deck or board called Zzz Board/ ],
	[ 'Detail alias.', qa({ mode => 'detail', name => 'Testings Deck' }), qr/^Testings Deck \(deck, online, 57%/ ],
	[ 'Read alias.', qa({ mode => 'read', name => 'Spare Watch' }), qr/^Spare Watch \(watch, online, wifi, seen by Test Machine\); shows 4 rooms/ ],
);

# Two of the vectors above are negative checks (the host battery never
# appears); they run as explicit unlike calls, not as like vectors.
my @negative = grep { $_->[0] =~ /never lists the host battery|never the host machine/ } @reads;
@reads = grep { $_->[0] !~ /never lists the host battery|never the host machine/ } @reads;

is(scalar @reads + scalar @negative, 88, 'the eighty-eight embedded read statements are all here');
foreach my $vector (@reads) {
	my ($question, $args, $expect) = @{$vector};
	my $r = &subs::guide_embedded_answer($args);
	my $refused = ($args->{'mode'} // '') =~ /^(?:teleport)$/;
	ok($refused ? ($r && !$r->{'ok'}) : ($r && $r->{'ok'}), "$question (answered or refused cleanly)");
	like($r->{'speech'} // $r->{'error'} // '', $expect, $question);
}
foreach my $vector (@negative) {
	my ($question, $args) = @{$vector};
	my $r = &subs::guide_embedded_answer($args);
	ok($r && $r->{'ok'}, "$question (answered)");
	unlike($r->{'speech'} // '', qr/\b91\b/, "$question: the host machine's battery is not a board");
}

# ------------------------------------------------------------ commands
# OWNER CONSTRAINT: embedded actions are asserted ONLY at the
# plan/staging layer against this fixture DB. embedded_intent_plan must
# return a staged action (or decline) and must never write a settings
# row, call the staged-image check, or execute any route: the
# flashlight, room_count, NFC and OTA routes are never run here, no
# firmware is pushed and no board is ever dialled.
my @commands;
sub command {
	my ($label) = @_;
	push @commands, $label;
}

my $settings_before = $db->query('select count(*) as n from settings')->hash->{n};
$firmware_calls = 0;

{
	my $plan = help::embedded_intent_plan('turn the flashlight on');
	is($plan->{'action'} // '', 'app', 'turn the flashlight on stages an app action (plan layer only)');
	is($plan->{'app'} // '', 'embedded', 'on the embedded app');
	is($plan->{'do'} // '', 'flashlight', 'as its flashlight action');
	is($plan->{'params'}->{'state'} // '', 'on', 'with the state on');
	is(scalar keys %{$plan->{'params'}}, 1, 'the flashlight action carries only a state (no board settles)');
	command('turn the flashlight on');
	$plan = help::embedded_intent_plan('turn off the torch');
	is($plan->{'do'} // '', 'flashlight', 'turn off the torch stages flashlight');
	is($plan->{'params'}->{'state'} // '', 'off', 'as off');
	command('turn off the torch');
	$plan = help::embedded_intent_plan("turn the phone's flashlight off");
	is($plan->{'params'}->{'state'} // '', 'off', "the phone's flashlight off stages off");
	command("turn the phone's flashlight off");
	$plan = help::embedded_intent_plan('please turn on the flashlight');
	is($plan->{'params'}->{'state'} // '', 'on', 'please turn on the flashlight stages on');
	command('please turn on the flashlight');
	$plan = help::embedded_intent_plan('switch the flashlight off');
	is($plan->{'params'}->{'state'} // '', 'off', 'switch the flashlight off stages off');
	command('switch the flashlight off');
	$plan = help::embedded_intent_plan('set Testing Watch to show 3 rooms');
	is($plan->{'do'} // '', 'rooms', 'set Testing Watch to show 3 rooms stages rooms');
	is($plan->{'params'}->{'chip_id'} // '', 'chip-watch-1', 'for chip-watch-1');
	is($plan->{'params'}->{'edt'} // '', 'watch', 'as a watch');
	is($plan->{'params'}->{'room_count'} // '', '3', 'showing 3 rooms');
	command('set Testing Watch to show 3 rooms');
	$plan = help::embedded_intent_plan('show 4 rooms on Spare Watch');
	is($plan->{'params'}->{'chip_id'} // '', 'chip-watch-2', 'show 4 rooms on Spare Watch settles chip-watch-2');
	is($plan->{'params'}->{'room_count'} // '', '4', 'showing 4 rooms');
	command('show 4 rooms on Spare Watch');
	$plan = help::embedded_intent_plan('Testing Watch to show 5 rooms');
	is($plan->{'params'}->{'room_count'} // '', '5', 'a bare to-show stages 5 rooms');
	command('Testing Watch to show 5 rooms');
	$plan = help::embedded_intent_plan('set the rooms on Testings Deck to 6');
	is($plan->{'params'}->{'chip_id'} // '', 'chip-deck-1', 'rooms on Testings Deck settles chip-deck-1');
	is($plan->{'params'}->{'edt'} // '', 'teletype', 'as a teletype');
	is($plan->{'params'}->{'room_count'} // '', '6', 'showing 6 rooms');
	command('set the rooms on Testings Deck to 6');
	$plan = help::embedded_intent_plan('start an NFC scan');
	is($plan->{'do'} // '', 'nfc', 'start an NFC scan stages nfc');
	is(scalar keys %{$plan->{'params'}}, 0, 'the nfc action carries no params');
	command('start an NFC scan');
	$plan = help::embedded_intent_plan('scan an NFC tag');
	is($plan->{'do'} // '', 'nfc', 'scan an NFC tag stages nfc');
	command('scan an NFC tag');

	foreach my $text (
		'update Testing Watch firmware',
		'send the firmware to Testing Board',
		'flash Testingser Board over wifi',
		'install the OTA update on the pico',
		'upgrade the deck firmware now',
		"turn on Testing Watch's flashlight",
		'turn the flashlight on for Testing Board',
		'switch off the pico torch',
		'set Testing Board to show 3 rooms',
		'set Zzz Watch to show 3 rooms',
		'set Testing Watch to show 300 rooms',
		'set all devices to show 3 rooms',
		'pair Testing Watch',
		'send Testing Watch its settings',
		'what is Testing Watch\'s battery',
		'show me Testing Watch\'s rooms',
		'how many rooms does Testing Watch show',
		'is the flashlight on',
		'what is the temperature in the kitchen',
		'how many boards are there',
		'list my boards',
	) {
		my $plan = help::embedded_intent_plan($text);
		ok(!$plan, "the embedded plan declines (never executes): $text");
		command('decline ' . $text);
	}
}

is($firmware_calls, 0, 'no plan called the staged-image check: nothing was ever going to be pushed');
is($db->query('select count(*) as n from settings')->hash->{n}, $settings_before, 'no plan wrote a settings row: staging layer only');

# --------------------------------------- spoken shapes the fast path declines
my @spoken_declines;
sub spoken_decline {
	my ($label) = @_;
	push @spoken_declines, $label;
}
foreach my $text (
	'How much battery does my laptop have?',
	'What is the phone battery?',
	'Is my computer battery low?',
	'What is the battery on this machine?',
	'How much battery left?',
	'What is the temperature in the kitchen?',
	'Turn the kitchen lights on.',
	'Is Testing home?',
	'Where is Testing?',
	'When did I last see Testing?',
	'Who is Testing?',
	"What's Testing's birthday?",
	'Update Testing Watch firmware.',
	'Send the firmware to Testing Board.',
	'Turn on the flashlight.',
	'Set Testing Watch to show 3 rooms.',
	'What is the weather on my watch?',
	'Show my latest photo.',
	'What is on my agenda today?',
) {
	my $params = eval { &subs::_voice_funnel_embedded_params($text, { chip_id => $device }) };
	ok(!$params, "the embedded fast path declines the spoken shape: $text");
	spoken_decline($text);
}

is(scalar(@reads) + scalar(@negative) + scalar(@commands) + scalar(@spoken_declines), 88 + 32 + 19, 'eighty-eight reads, thirty-two commands and nineteen spoken declines in all');

# ------------------------------------------------------------ declaration and wiring
my ($tool) = grep { ($_->{'name'} // '') eq 'embedded_query' } @gb::guide_tools;
ok($tool, 'the runtime registry holds embedded_query');
like($tool->{'desc'} // '', qr/never sends an update/, 'its words name the never-sends boundary');
ok($tool && ($tool->{'args'} // {})->{'mode'}, 'it takes a mode');
my ($fallback) = grep { ($_->{'name'} // '') eq 'embedded_query' } @gb::guide_tools_fallback;
ok($fallback, 'the hand-written fallback row is in step');
is(scalar @gb::guide_tools, 102, 'the registry now holds 102 tools');
is(eval { &subs::voice_verb_group('embedded_query') }, 'records', 'its voice group resolves to records');

my %route = map { lc($_->[1]) . ' ' . $_->[2] => $_->[3] } @{ JawnOS::Routes->table };
is($route{'get /manager/help/embedded_query'}, 'action_37745', 'the embedded route names its action');
ok(defined &main::Manager::action_37745, 'the controller action exists');

my $help_js = read_file('public/js/manager/help.js');
like($help_js, qr#/manager/help/embedded_query#, 'the browser executor calls the route');
like($help_js, qr/a\.action === 'embedded_query'/, 'the browser recognises the verb');

my $part29 = read_file('lib/JawnOS/Manager/Part29.pm');
like($part29, qr/embedded_query => \{ path => '\/manager\/help\/embedded_query'/, 'the voice path re-dispatches the same route');
like($part29, qr/guide_program_read_verb.*?embedded_query/s, 'programs treat it as a read, no confirmation');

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
my $c = $controller->('/manager/help/embedded_query');
$c->req->url->query({ mode => 'status', timestamp => $now });
&main::Manager::action_37745($c);
my $body = $c->res->json;
ok($body && $body->{'ok'}, 'the controller answers');
like($body->{'speech'} // '', qr/^Boards \(5\)/, 'with the board status');

$c = $controller->('/manager/help/embedded_query');
$c->req->url->query({ mode => 'teleport' });
&main::Manager::action_37745($c);
$body = $c->res->json;
ok($body && !$body->{'ok'}, 'an unknown mode is an error, not a guess');

done_testing();
