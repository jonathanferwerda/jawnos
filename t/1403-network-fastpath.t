# tests-for: lib/JawnOS/Domain/VoiceFunnel.pm lib/JawnOS/Domain/Guide.pm lib/JawnOS/Domain/Loader.pm lib/JawnOS/Domain/GuideNetwork.pm perl/help.pl
# covers:    the fast path for network questions: spoken and typed stored
#           status, the last applied connection (gateway, IP address,
#           interface), the Wi-Fi name in the stored record, saved
#           networks/profiles (listed, counted, one named), the default
#           profile, the management switch, the stored public-IP lookup,
#           the public relay and the lately seen JawnOS Bluetooth devices
#           settle without the model in the watch funnel, the Guide's
#           deterministic rule and its learned fast path - while the
#           parser declines live-only readings (internet reachability,
#           the interface list, VPN/tailscale state, Wi-Fi radio/signal,
#           Bluetooth power), embedded board radios, phone signal/call
#           shapes, power/battery shapes, weather-station shapes and
#           every command (joining a saved network, tailscale toggles
#           and bluetooth off stay with the staged network actions).
#           Nothing here scans, connects, probes or toggles anything:
#           fixtures are temp settings/cache/config/state files and a
#           fixture database only, and the live network helper is
#           stubbed to die if ever called.

use strict;
use warnings;
use utf8;
$| = 1;
no warnings 'once';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use File::Slurp qw(write_file);
use File::Temp qw(tempfile tempdir);
use Mojo::SQLite;
use Mojo::JSON qw(encode_json);
use JawnOSTest;

my ($fh, $dbfile) = tempfile('jawnos-netfp-XXXXXX', TMPDIR => 1, UNLINK => 1);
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
$db->query('create table devices (uuid text, hostname text, chip_ids text, address text, timestamp text)');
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
$db->query('insert into settings (setting, value, app, device, uuid, server_time) values (?,?,?,?,?,?)',
	'derp_public_relay', 'on', 'network', 'all', 'set-derp-relay', $now);
$db->query('insert into settings (setting, value, app, device, uuid, server_time) values (?,?,?,?,?,?)',
	'derp_public_regions', 'all', 'network', 'all', 'set-derp-regions', $now);

local *subs::rightNow = sub { $now };
local *subs::appointment_private_now = sub { 0 };
local *subs::private_reachable_now = sub { 1 };
local *subs::private_revealed = sub { 1 };
local *Manager::help_app_visible = sub { 1 };
local *subs::ble_presence_window = sub { return 7200000 };

my $helper_calls = 0;
local *subs::network_command = sub { $helper_calls++; die 'the network helper was called' };

require './perl/gb/03_engines_and_tools.pl';
require './perl/help.pl';

my $dir = tempdir('jawnos-netfp-store-XXXXXX', TMPDIR => 1, CLEANUP => 1);
$ENV{'JAWNOS_NETWORK_CONFIG_FILE'} = "$dir/config.json";
$ENV{'JAWNOS_NETWORK_STATE_FILE'}  = "$dir/state.json";
$ENV{'JAWNOS_NETWORK_TAKEOVER_FILE'} = "$dir/takeover.json";
write_file($ENV{'JAWNOS_NETWORK_CONFIG_FILE'}, encode_json({
	manage => 1, auto => 1, takeover => 1,
	default => { method => 'dhcp', dns => ['192.168.1.53'] },
	profiles => {
		'wifi:testing-wifi' => { kind => 'wifi', key => 'wifi:testing-wifi', ssid => 'testing-wifi', interface => 'wlan0', method => 'dhcp', dns => ['192.168.1.53'] },
		'wifi:testing-office' => { kind => 'wifi', key => 'wifi:testing-office', ssid => 'testing-office', interface => 'wlan0', method => 'static', address => '192.168.1.60', prefix => 24, gateway => '192.168.1.1', dns => ['192.168.1.53'] },
		'ethernet:eth0' => { kind => 'ethernet', key => 'ethernet:eth0', interface => 'eth0', method => 'dhcp', dns => [] },
	},
}));
write_file($ENV{'JAWNOS_NETWORK_STATE_FILE'}, encode_json({
	kind => 'wifi', key => 'wifi:testing-wifi', interface => 'wlan0', method => 'dhcp',
	address => '192.168.1.50', prefix => 24, gateway => '192.168.1.1', dns => ['192.168.1.53'],
	ok => 1, at => $now - 3600000, stack => 'systemd-networkd', error => '',
}));
write_file($ENV{'JAWNOS_NETWORK_TAKEOVER_FILE'}, encode_json([{ unit => 'dhcpcd.service', enabled => 1 }]));

&subs::cache_set({ app => 'network', context => 'manager', warranty => '30s' },
	{ at => $now, manager => { stack => 'systemd-networkd', competitors => [] } });
&subs::cache_set({ app => 'network', context => 'public_ip_lookup', warranty => '-15m' },
	{ ok => 1, ip => '203.0.113.10', family => 'IPv4', at => $now - 60000, source => 'lookup' });
&subs::cache_set({ app => 'network', context => 'derp_region_catalog', warranty => '-6h' },
	{ at => $now, regions => [{ id => 1, name => 'Testing One' }] });
$db->query('insert into devices (uuid, hostname, chip_ids) values (?,?,?)',
	'dev-1', 'testingbox', encode_json([
		{ id => 'testing-ble-1', name => 'Testing Hub', ble => 1, bluetooth => 1, ble_seen => $now - 60000 },
	]));

sub fast {
	my ($text) = @_;
	my $r = eval { &subs::voice_funnel_fast($text, {}) };
	return undef if $@;
	return $r;
}

sub params {
	my ($text) = @_;
	return eval { &subs::_voice_funnel_network_params($text, {}) };
}

# ------------------------------------------------------------ claimed reads
my @claimed = (
	['What is my network status?', 'status', qr/^Network: JawnOS manages networking on;/],
	["What's my network?", 'status', qr/^Network: /],
	['What is my network connection status?', 'status', qr/^Network: /],
	['Which Wi-Fi am I on?', 'wifi', qr/The stored record is Wi-Fi 'testing-wifi'/],
	['What Wi-Fi am I connected to?', 'wifi', qr/saved Wi-Fi networks \(2\)/],
	['What is my current Wi-Fi?', 'wifi', qr/testing-wifi/],
	['What is my gateway?', 'connection', qr/gateway 192\.168\.1\.1/],
	['What is my IP address?', 'connection', qr/address 192\.168\.1\.50\/24/],
	['Which interface am I on?', 'connection', qr/on wlan0/],
	['List my saved Wi-Fi networks.', 'saved', qr/Saved networks and profiles \(3\)/],
	['What are my saved profiles?', 'saved', qr/Saved networks and profiles \(3\)/],
	['How many saved networks do I have?', 'counts', qr/^3 saved profiles: 2 Wi-Fi, 1 wired\.$/],
	['What is the default profile?', 'default', qr/^The default profile is dhcp/],
	['Does JawnOS manage networking?', 'manage', qr/^Networking management: JawnOS manages networking on;/],
	['What is my public IP?', 'public_ip', qr/gave 203\.0\.113\.10/],
	['Is the public relay on?', 'derp', qr/public relay \(Tailnet relay\) is on/],
	['Which JawnOS Bluetooth devices are lately seen?', 'bluetooth_devices', qr/JawnOS Bluetooth devices lately seen \(1\): Testing Hub/],
	['List the saved networks.', 'saved', qr/Saved networks and profiles \(3\)/],
	['What is the SSID?', 'wifi', qr/testing-wifi/],
);

foreach my $case (@claimed) {
	my ($text, $mode, $expect) = @{$case};
	my $p = params($text);
	ok($p && ref $p eq 'HASH', "params settle: $text");
	is($p->{'mode'} // '', $mode, "params mode is $mode: $text");
	my $r = fast($text);
	ok($r && ($r->{'kind'} // '') eq 'network_query', "the funnel handles it as network_query: $text");
	like($r->{'speech'} // '', $expect, "the funnel answers from the stored record: $text");
	my $rule = eval { &subs::guide_turn_action_rule({ question => $text }) };
	ok($rule && ($rule->{'action'} // '') eq 'network_query', "the Guide rule settles it as network_query: $text");
	my $learned = eval { &subs::_guide_fast_params('network_query', $text, {}) };
	ok($learned && ref $learned eq 'HASH', "the learned fast path settles it: $text");
}

# A named profile settles as network params and in the learned extractor,
# but the spoken "profile for X" shape is claimed earlier by the Office
# documents lane in the funnel, so the funnel/rule assertions above do not
# include it: the network neighbour boundary is that Office owns it there.
{
	my $p = params('Read the saved network profile named testing-office.');
	ok($p && ref $p eq 'HASH', 'params settle a named saved profile');
	is($p->{'mode'} // '', 'one', 'a named saved profile is mode one');
	is($p->{'name'} // '', 'testing-office', 'a named profile carries its name');
	my $learned = eval { &subs::_guide_fast_params('network_query', 'Read the saved network profile named testing-office.', {}) };
	ok($learned && ref $learned eq 'HASH' && ($learned->{'mode'} // '') eq 'one', 'the learned fast path settles a named profile');
	my $answer = eval { &subs::guide_network_answer({ mode => 'one', name => 'testing-office', timestamp => $now }) };
	like($answer->{'speech'} // '', qr/^Saved profile 'testing-office'/, 'and the one-profile answer reads it');
}

# ------------------------------------------------------------ declines: live readings
my @declined = (
	'Is the internet up?',
	'Do we have internet?',
	'Is the internet reachable?',
	'List the interfaces.',
	'Show me all the interfaces.',
	'Is the VPN on?',
	'Is Tailscale running?',
	'Turn the VPN on.',
	'Is Bluetooth on?',
	'Is Bluetooth paired with anything?',
	'What is the Wi-Fi signal?',
	'What is the radio signal?',
	'Scan for Wi-Fi networks.',
	'What Wi-Fi networks are nearby?',
);

foreach my $text (@declined) {
	ok(!params($text), "params decline the live reading: $text");
	my $r = fast($text);
	ok(!$r || ($r->{'kind'} // '') ne 'network_query', "the funnel does not answer it as network: $text");
	my $rule = eval { &subs::guide_turn_action_rule({ question => $text }) };
	ok(!$rule || ($rule->{'action'} // '') ne 'network_query', "the Guide rule declines it: $text");
}

# ------------------------------------------------------------ declines: neighbours and commands
my @neighbour_declines = (
	'What Wi-Fi is the board on?',
	'What is the embedded board radio doing?',
	'What is the phone signal?',
	'Who called me?',
	'What is the battery level?',
	'How much power is left?',
	'What does the weather station say?',
	'What is the weather forecast?',
	'Turn Bluetooth off.',
	'Join my saved testing-wifi network.',
	'Connect to testing-office Wi-Fi.',
	'Turn Tailscale on.',
	'Turn the Wi-Fi radio off.',
	'Disconnect the Wi-Fi.',
	'Forget the testing-wifi network.',
	'Join a new network with password testing-secret-never-spoken.',
);

foreach my $text (@neighbour_declines) {
	ok(!params($text), "params decline the neighbour/command shape: $text");
	my $r = fast($text);
	ok(!$r || ($r->{'kind'} // '') ne 'network_query', "the funnel leaves it to its own lane or plan: $text");
}

{
	my $rule = eval { &subs::guide_turn_action_rule({ question => 'Join my saved testing-wifi network.' }) };
	ok(!$rule || ($rule->{'action'} // '') ne 'network_query', 'the Guide rule leaves joining to the staged plan');
	$rule = eval { &subs::guide_turn_action_rule({ question => 'Turn bluetooth off.' }) };
	ok(!$rule || ($rule->{'action'} // '') ne 'network_query', 'the Guide rule leaves bluetooth off to the staged plan');
	$rule = eval { &subs::guide_turn_action_rule({ question => 'Is the internet up?' }) };
	ok(!$rule || ($rule->{'action'} // '') ne 'network_query', 'the Guide rule leaves the live internet check alone');
}

# Commands still stage at the plan layer only (asserted in t/1402); the
# fast path claiming none of them is the point here.
ok(help::network_intent_plan('join my saved testing-wifi network'), 'the join still stages as a plan for the executor');
ok(help::network_intent_plan('turn bluetooth off'), 'bluetooth off still stages as a plan for the executor');
is($helper_calls, 0, 'no fast-path read, decline or plan ever called the live network helper');

done_testing();
