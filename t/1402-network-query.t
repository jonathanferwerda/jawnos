# tests-for: lib/JawnOS/Domain/GuideNetwork.pm lib/JawnOS/Domain/Loader.pm lib/JawnOS/Controller/manager_help.pm lib/JawnOS/Routes/manager_help.pm lib/JawnOS/Manager/Part29.pm lib/JawnOS/Domain/Ai.pm lib/JawnOS/Domain/VoiceFunnel.pm lib/JawnOS/Domain/Guide.pm perl/gb/03_engines_and_tools.pl perl/gb/guide_tools.jawncode perl/gb/guide_tools_generated.pl public/js/manager/help.js perl/help.pl
# covers:    the Network app's stored record as network_query reads it:
#           the whole stored status, the last applied connection (network,
#           interface, method, address, gateway, DNS), the Wi-Fi name in
#           that record and the saved Wi-Fi names, the saved networks and
#           profiles (listed, filtered, counted, or one named exactly or
#           loosely), the default profile, the management switch with its
#           fresh cached manager reading and takeover ledger, the stored
#           public-IP lookup (fresh and stale), the public relay settings,
#           the JawnOS Bluetooth devices lately seen, and the declined
#           live-only modes (internet, interfaces, VPN/tailscale, radio,
#           signal, scan, Bluetooth power, peers) with their reasons.
#           Commands are asserted at the plan/staging layer only:
#           help::network_intent_plan returns staged network app actions
#           (join_saved_wifi for a named saved network, vpn tailscale
#           up/down, bluetooth_off) - nothing is executed, no network
#           route or helper is invoked, and nothing scans, connects or
#           probes. Fixtures are temp settings/cache/config/state files
#           and a fixture database only; a bogus passphrase field in the
#           raw fixture config proves no credential is ever spoken.

use strict;
use warnings;
use utf8;
$| = 1;
no warnings 'once';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use File::Slurp qw(read_file write_file);
use File::Temp qw(tempfile tempdir);
use Mojo::SQLite;
use Mojolicious;
use Mojo::Transaction::HTTP;
use Mojo::JSON qw(encode_json decode_json);
use JawnOSTest;

require './perl/gb/03_engines_and_tools.pl';
require './perl/help.pl';
require 'JawnOS/Routes.pm';
require 'JawnOS/Controller/manager_help.pm';

my ($fh, $dbfile) = tempfile('jawnos-netq-XXXXXX', TMPDIR => 1, UNLINK => 1);
close $fh;
my $sql = Mojo::SQLite->new('sqlite:' . $dbfile);
my $db  = $sql->db;
$db->query('create table settings (setting text, value text, timestamp text, id integer primary key autoincrement, '
	. 'app text, server_time text, device text, browser_tab_id text, uuid text, ost text, subsetting text)');
$db->query('create table cache (timestamp text, server_time text, app text, context text, warranty text, subcontext text, device text, uuid text, ost text, data blob)');
$db->query('create table devices (uuid text, hostname text, chip_ids text, address text, timestamp text)');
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
local *subs::ble_presence_window = sub { return 7200000 };

# The network helper must never be reached by a read: count any call.
my $helper_calls = 0;
local *subs::network_command = sub { $helper_calls++; die 'the network helper was called' };

# Fixture profile/state stores (the helpers' own temp-file seams).
my $dir = tempdir('jawnos-netq-store-XXXXXX', TMPDIR => 1, CLEANUP => 1);
my $config_file = "$dir/config.json";
my $state_file  = "$dir/state.json";
my $take_file   = "$dir/takeover.json";
$ENV{'JAWNOS_NETWORK_CONFIG_FILE'} = $config_file;
$ENV{'JAWNOS_NETWORK_STATE_FILE'}  = $state_file;
$ENV{'JAWNOS_NETWORK_TAKEOVER_FILE'} = $take_file;
write_file($config_file, encode_json({
	manage => 1, auto => 1, takeover => 1,
	default => { method => 'dhcp', dns => ['192.168.1.53'] },
	profiles => {
		'wifi:testing-wifi' => {
			kind => 'wifi', key => 'wifi:testing-wifi', ssid => 'testing-wifi',
			interface => 'wlan0', method => 'dhcp', dns => ['192.168.1.53'],
			passphrase => 'testing-secret-never-spoken',
		},
		'wifi:testing-office' => {
			kind => 'wifi', key => 'wifi:testing-office', ssid => 'testing-office',
			interface => 'wlan0', method => 'static', address => '192.168.1.60',
			prefix => 24, gateway => '192.168.1.1', dns => ['192.168.1.53'],
		},
		'ethernet:eth0' => {
			kind => 'ethernet', key => 'ethernet:eth0', interface => 'eth0',
			method => 'dhcp', dns => [],
		},
	},
}));
write_file($state_file, encode_json({
	kind => 'wifi', key => 'wifi:testing-wifi', interface => 'wlan0',
	method => 'dhcp', address => '192.168.1.50', prefix => 24,
	gateway => '192.168.1.1', dns => ['192.168.1.53'],
	ok => 1, at => $now - 3600000, stack => 'systemd-networkd', error => '',
}));
write_file($take_file, encode_json([{ unit => 'dhcpcd.service', enabled => 1 }]));

&subs::cache_set({ app => 'network', context => 'manager', warranty => '30s' },
	{ at => $now, manager => { stack => 'systemd-networkd', name => 'systemd-networkd',
		competitors => [{ unit => 'NetworkManager.service' }] } });
&subs::cache_set({ app => 'network', context => 'public_ip_lookup', warranty => '-15m' },
	{ ok => 1, ip => '203.0.113.10', family => 'IPv4', at => $now - 60000, source => 'lookup' });
&subs::cache_set({ app => 'network', context => 'derp_region_catalog', warranty => '-6h' },
	{ at => $now, regions => [{ id => 1, name => 'Testing One' }, { id => 2, name => 'Testing Two' }] });

$db->query('insert into devices (uuid, hostname, chip_ids) values (?,?,?)',
	'dev-1', 'testingbox', encode_json([
		{ id => 'testing-ble-1', name => 'Testing Hub', ble => 1, bluetooth => 1, ble_seen => $now - 60000 },
	]));
$db->query('insert into devices (uuid, hostname, chip_ids) values (?,?,?)',
	'dev-2', 'oldbox', encode_json([
		{ id => 'testing-ble-old', name => 'Testing Old', ble => 1, ble_seen => $now - 99999999 },
	]));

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

# the whole stored status
reads(qr/^Network: JawnOS manages networking on; last applied Wi-Fi 'testing-wifi' on wlan0 by dhcp, address 192\.168\.1\.50\/24, gateway 192\.168\.1\.1, DNS 192\.168\.1\.53; 3 saved profiles \(2 Wi-Fi, 1 wired\); default dhcp; public relay on; stored record only, not a live reading\.$/, 3, sub { return qa({ mode => 'status' }); });
reads(qr/^Network: JawnOS manages networking on;/, 2, sub { return qa({ mode => 'summary' }); });
reads(qr/^Network: /, 2, sub { return qa({}); });
reads(qr/^Network: /, 1, sub { return qa({ mode => ' STATUS ' }); });
reads(qr/^Network: /, 1, sub { return qa({ mode => 'overview' }); });
# the last applied connection
reads(qr/The last applied connection is Wi-Fi 'testing-wifi' on wlan0 by dhcp, address 192\.168\.1\.50\/24, gateway 192\.168\.1\.1, DNS 192\.168\.1\.53 \(applied successfully at /, 3, sub { return qa({ mode => 'connection' }); });
reads(qr/applied successfully at Saturday, November 07, 2026 at 11:00 AM through systemd-networkd\)\. This is the stored record, not a live reading\./, 2, sub { return qa({ mode => 'current' }); });
reads(qr/The last applied connection is Wi-Fi/, 2, sub { return qa({ mode => 'applied' }); });
reads(qr/The last applied connection is Wi-Fi/, 1, sub { return qa({ mode => 'now' }); });
# the Wi-Fi name in the stored record, plus the saved names (never a password)
reads(qr/The stored record is Wi-Fi 'testing-wifi' on wlan0; saved Wi-Fi networks \(2\): 'testing-office', 'testing-wifi'; I have no stored radio or signal reading/, 3, sub { return qa({ mode => 'wifi' }); });
reads(qr/saved Wi-Fi networks \(2\)/, 2, sub { return qa({ mode => 'ssid' }); });
reads(qr/saved Wi-Fi networks \(2\)/, 1, sub { return qa({ mode => 'wi_fi' }); });
# saved networks and profiles listed / filtered
reads(qr/Saved networks and profiles \(3\): 'eth0' \(wired profile, dhcp\); 'testing-office' \(Wi-Fi network, static\) 192\.168\.1\.60\/24, gateway 192\.168\.1\.1, DNS 192\.168\.1\.53; 'testing-wifi'/, 3, sub { return qa({ mode => 'saved' }); });
reads(qr/Saved networks and profiles \(3\)/, 2, sub { return qa({ mode => 'list' }); });
reads(qr/Saved networks and profiles \(3\)/, 2, sub { return qa({ mode => 'profiles' }); });
reads(qr/Saved networks and profiles \(2\): .*testing-wifi.*testing-office|Saved networks and profiles \(2\)/, 2, sub { return qa({ mode => 'saved', q => 'testing' }); });
reads(qr/Saved networks and profiles \(1\): 'eth0'/, 2, sub { return qa({ mode => 'saved', q => 'eth0' }); });
reads(qr/No saved network or profile matches zzznope\./, 2, sub { return qa({ mode => 'saved', q => 'zzznope' }); });
reads(qr/Saved networks and profiles \(3\): .*and 1 more/, 1, sub { return qa({ mode => 'saved', count => 2 }); });
reads(qr/Saved networks and profiles \(3\):/, 1, sub { return qa({ mode => 'saved', count => 20 }); });
# one saved profile, exact and loose
reads(qr/^Saved profile 'testing-wifi' \(Wi-Fi network, dhcp\), DNS 192\.168\.1\.53\.$/, 3, sub { return qa({ mode => 'one', name => 'testing-wifi' }); });
reads(qr/^Saved profile 'testing-office' \(Wi-Fi network, static\) 192\.168\.1\.60\/24, gateway 192\.168\.1\.1, DNS 192\.168\.1\.53\.$/, 3, sub { return qa({ mode => 'one', name => 'testing-office' }); });
reads(qr/^Saved profile 'testing-office'/, 2, sub { return qa({ mode => 'one', name => 'office' }); });
reads(qr/^Saved profile 'eth0' \(wired profile, dhcp\)\.$/, 2, sub { return qa({ mode => 'one', name => 'eth0' }); });
reads(qr/^Saved profile 'testing-wifi'/, 2, sub { return qa({ mode => 'profile', q => 'wifi:testing-wifi' }); });
reads(qr/^Saved profile /, 1, sub { return qa({ mode => 'detail', name => 'testing-office wifi' }); });
reads(qr/No saved network or profile matches zzznope\./, 2, sub { return qa({ mode => 'one', name => 'zzznope' }); });
reads(qr/matches more than one saved network/, 2, sub { return qa({ mode => 'one', name => 'testing' }); });
reads(qr/Name a saved network or interface/, 1, sub { return qa({ mode => 'one' }); });
# the default profile
reads(qr/^The default profile is dhcp, DNS 192\.168\.1\.53\. A network without a profile of its own follows the default\.$/, 3, sub { return qa({ mode => 'default' }); });
# the management switch, fresh cached manager reading, takeover ledger
reads(qr/^Networking management: JawnOS manages networking on; automatic switching on; daemon takeover enabled; the cached manager reading names systemd-networkd; also running: NetworkManager\.service; takeover ledger: dhcpcd\.service\.$/, 3, sub { return qa({ mode => 'manage' }); });
reads(qr/the cached manager reading names systemd-networkd/, 1, sub { return qa({ mode => 'manage', timestamp => $now }); });
# the stored public-IP lookup, fresh
reads(qr/The last stored public-IP lookup gave 203\.0\.113\.10 \(IPv4\) at /, 3, sub { return qa({ mode => 'public_ip' }); });
reads(qr/The last stored public-IP lookup gave 203\.0\.113\.10/, 1, sub { return qa({ mode => 'public' }); });
reads(qr/The last stored public-IP lookup gave 203\.0\.113\.10/, 1, sub { return qa({ mode => 'outward' }); });
# the public relay settings and the stored catalog count
reads(qr/^The public relay \(Tailnet relay\) is on, for regions all; the stored region catalog offers 2\.$/, 3, sub { return qa({ mode => 'derp' }); });
reads(qr/public relay.*is on/, 2, sub { return qa({ mode => 'relay' }); });
reads(qr/public relay.*is on/, 1, sub { return qa({ mode => 'public_relay' }); });
# lately seen JawnOS Bluetooth devices (the old sighting is out of window)
reads(qr/^JawnOS Bluetooth devices lately seen \(1\): Testing Hub \(testingbox\)\.$/, 3, sub { return qa({ mode => 'bluetooth_devices' }); });
reads(qr/JawnOS Bluetooth devices lately seen \(1\)/, 2, sub { return qa({ mode => 'ble_devices' }); });
reads(qr/JawnOS Bluetooth devices lately seen/, 1, sub { return qa({ mode => 'ble' }); });
# counts
reads(qr/^3 saved profiles: 2 Wi-Fi, 1 wired\.$/, 3, sub { return qa({ mode => 'counts' }); });
reads(qr/^3 saved profiles: 2 Wi-Fi, 1 wired\.$/, 2, sub { return qa({ mode => 'count' }); });
# declined live-only modes, each with its reason (never a probe)
reads(qr/no stored internet-reachable result/, 2, sub { return qa({ mode => 'internet' }); });
reads(qr/no stored internet-reachable result/, 1, sub { return qa({ mode => 'reachable' }); });
reads(qr/no stored list of this machine's interfaces/, 2, sub { return qa({ mode => 'interfaces' }); });
reads(qr/no stored VPN state/, 2, sub { return qa({ mode => 'vpn' }); });
reads(qr/no stored VPN state/, 1, sub { return qa({ mode => 'tailscale' }); });
reads(qr/no stored Wi-Fi radio or signal/, 2, sub { return qa({ mode => 'radio' }); });
reads(qr/no stored Wi-Fi signal/, 1, sub { return qa({ mode => 'signal' }); });
reads(qr/do not scan for Wi-Fi/, 1, sub { return qa({ mode => 'scan' }); });
reads(qr/no stored Bluetooth power/, 2, sub { return qa({ mode => 'bluetooth' }); });
reads(qr/do not list the neighbouring devices/, 1, sub { return qa({ mode => 'peers' }); });
reads(qr/Saved networks and profiles \(1\): 'testing-office'/, 2, sub { return qa({ mode => 'saved', q => 'office' }); });
reads(qr/^Saved profile 'eth0'/, 2, sub { return qa({ mode => 'one', name => 'ethernet:eth0' }); });
reads(qr/The last applied connection is Wi-Fi/, 2, sub { return qa({ mode => 'live' }); });
reads(qr/no longer fresh/, 2, sub { return qa({ mode => 'public_ip', timestamp => $now + 7200000 }); });
reads(qr/no fresh cached manager reading/, 2, sub { return qa({ mode => 'manage', timestamp => $now + 60000 }); });
reads(qr/JawnOS Bluetooth devices lately seen \(1\): Testing Hub/, 2, sub { return qa({ mode => 'bluetooth_devices', count => 1 }); });
reads(qr/^Network: /, 2, sub { return qa({ mode => 'status', count => 1 }); });
reads(qr/^The default profile is dhcp/, 2, sub { return qa({ mode => 'default', count => 3 }); });
reads(qr/Saved networks and profiles \(1\): 'testing-wifi'/, 2, sub { return qa({ mode => 'saved', search => 'testing-wifi' }); });
# edges
reads(qr/could not read that network question/, 2, sub { return qa({ mode => 'teleport' }); });
reads(qr/^Network: /, 1, sub { return qa({ mode => 'status', count => 0 }); });

foreach my $vector (@reads) {
	my ($question, $args, $expect) = @{$vector};
	my $r = &subs::guide_network_answer($args);
	my $expect_refused = ($expect =~ /no stored internet-reachable|no stored list of this machine|no stored VPN state|no stored Wi-Fi radio or signal|no stored Wi-Fi signal|do not scan for Wi-Fi|no stored Bluetooth power|do not list the neighbouring|could not read that network|Name a saved|matches more than one/)
		? 1 : 0;
	ok($expect_refused ? ($r && !$r->{'ok'}) : ($r && $r->{'ok'}), "$question (answered or refused cleanly)");
	like($r->{'speech'} // $r->{'error'} // '', $expect, $question);
}

# no credential is ever spoken, though the raw fixture row carried one
{
	my $joined = join(' ', map { &subs::guide_network_answer($_)->{'speech'} // '' }
		(qa({ mode => 'saved' }), qa({ mode => 'one', name => 'testing-wifi' }), qa({ mode => 'wifi' }), qa({ mode => 'status' })));
	unlike($joined, qr/testing-secret-never-spoken/, 'a passphrase field in the store is never spoken');
	my $clean = &subs::network_config();
	ok(!exists $clean->{'profiles'}->{'wifi:testing-wifi'}->{'passphrase'}, 'the profile helper strips the passphrase field before any read');
}

{
	# A stale stored lookup says so; it is never refreshed live from here.
	&subs::cache_set({ app => 'network', context => 'public_ip_lookup', warranty => '-15m' },
		{ ok => 1, ip => '203.0.113.10', family => 'IPv4', at => $now - 3600000, source => 'lookup' });
	my $r = &subs::guide_network_answer(qa({ mode => 'public_ip' }));
	ok($r && $r->{'ok'}, 'a stale stored lookup still answers');
	like($r->{'speech'}, qr/no longer fresh/, 'a stale stored lookup is named stale, not refreshed');
	&subs::cache_set({ app => 'network', context => 'public_ip_lookup', warranty => '-15m' },
		{ ok => 1, ip => '203.0.113.10', family => 'IPv4', at => $now - 60000, source => 'lookup' });
	$r = &subs::guide_network_answer(qa({ mode => 'public_ip' }));
	like($r->{'speech'}, qr/gave 203\.0\.113\.10/, 'the fresh stored lookup is back');
}

{
	# An empty store reads as empty, never as an invented network.
	write_file($config_file, encode_json({ manage => 0, profiles => {}, default => { method => 'dhcp', dns => [] } }));
	write_file($state_file, encode_json({}));
	my $r = &subs::guide_network_answer(qa({ mode => 'status' }));
	ok($r && $r->{'ok'}, 'an empty store still answers');
	like($r->{'speech'}, qr/no applied connection recorded; 0 saved profiles/, 'an empty store says nothing is applied or saved');
	$r = &subs::guide_network_answer(qa({ mode => 'connection' }));
	like($r->{'speech'}, qr/No connection is recorded as applied yet/, 'no applied record says so');
	$r = &subs::guide_network_answer(qa({ mode => 'saved' }));
	like($r->{'speech'}, qr/No saved networks or profiles are stored\./, 'no saved profiles says so');
	$r = &subs::guide_network_answer(qa({ mode => 'counts' }));
	like($r->{'speech'}, qr/^0 saved profiles: 0 Wi-Fi, 0 wired\.$/, 'empty counts say zero');
	$r = &subs::guide_network_answer(qa({ mode => 'wifi' }));
	like($r->{'speech'}, qr/not a Wi-Fi connection; no saved Wi-Fi networks/, 'the wifi answer on an empty store invents nothing');
}

# ------------------------------------------------------------ commands: staged plan layer only, never executed
my @commands;
sub command {
	my ($label) = @_;
	push @commands, $label;
}

{
	# The staged network actions are live and confirm-gated in the
	# registry; the plan only ever names them.
	require './perl/gb/11_voice_actions_system.pl';
	my %by;
	foreach my $a (@gb::app_actions) {
		next unless ($a->{'app'} // '') eq 'network';
		$by{ $a->{'do'} } = $a;
	}
	foreach my $do (qw(join_saved_wifi vpn bluetooth_off)) {
		ok($by{$do}, "the staged network $do action is declared");
		ok(length($by{$do}->{'confirm'} // ''), "the $do action is confirm-gated");
		command("staged action $do");
	}
}

# Restore the fixture store the empty-store edge replaced.
write_file($config_file, encode_json({
	manage => 1, auto => 1, takeover => 1,
	default => { method => 'dhcp', dns => ['192.168.1.53'] },
	profiles => {
		'wifi:testing-wifi' => { kind => 'wifi', key => 'wifi:testing-wifi', ssid => 'testing-wifi', interface => 'wlan0', method => 'dhcp', dns => ['192.168.1.53'] },
		'wifi:testing-office' => { kind => 'wifi', key => 'wifi:testing-office', ssid => 'testing-office', interface => 'wlan0', method => 'static', address => '192.168.1.60', prefix => 24, gateway => '192.168.1.1', dns => ['192.168.1.53'] },
		'ethernet:eth0' => { kind => 'ethernet', key => 'ethernet:eth0', interface => 'eth0', method => 'dhcp', dns => [] },
	},
}));
write_file($state_file, encode_json({
	kind => 'wifi', key => 'wifi:testing-wifi', interface => 'wlan0', method => 'dhcp',
	address => '192.168.1.50', prefix => 24, gateway => '192.168.1.1', dns => ['192.168.1.53'],
	ok => 1, at => $now - 3600000, stack => 'systemd-networkd', error => '',
}));

{
	my $plan = help::network_intent_plan('join my saved testing-wifi network');
	is($plan->{'action'} // '', 'app', 'joining a saved wifi stages at the plan layer');
	is($plan->{'app'} // '', 'network', 'for the network app');
	is($plan->{'do'} // '', 'join_saved_wifi', 'as a staged join_saved_wifi');
	is($plan->{'params'}->{'name'} // '', 'testing-wifi', 'the saved name it settled on');
	ok($plan->{'final'}, 'the join plan is final (staged for confirmation, never run here)');
	ok(!exists $plan->{'params'}->{'passphrase'}, 'the join plan carries no passphrase');
	command('join saved wifi');
	$plan = help::network_intent_plan('connect to testing-office wifi');
	is($plan->{'params'}->{'name'} // '', 'testing-office', 'a wifi-suffixed name settles on the saved profile');
	command('connect saved office wifi');
	$plan = help::network_intent_plan('join the testing-wifi network');
	is($plan->{'params'}->{'name'} // '', 'testing-wifi', 'a network-suffixed name settles');
	command('join saved wifi by network word');
	$plan = help::network_intent_plan('connect to testing');
	ok(!$plan, 'a name matching two saved networks declines - never a guess');
	command('decline ambiguous saved name');
	$plan = help::network_intent_plan('connect to zzznope');
	ok(!$plan, 'an unsaved name declines - never a new join through chat');
	command('decline unsaved name');
	$plan = help::network_intent_plan('connect to a new network with password testing-secret-never-spoken');
	ok(!$plan, 'a new join carrying a password declines - passwords are never asked or stored');
	command('decline new join with password');
	$plan = help::network_intent_plan('join testing-wifi with passphrase testing-secret-never-spoken');
	ok(!$plan, 'a saved join carrying a passphrase declines too');
	command('decline saved join with passphrase');
	$plan = help::network_intent_plan('turn tailscale on');
	is($plan->{'do'} // '', 'vpn', 'tailscale on stages the vpn toggle');
	is($plan->{'params'}->{'action'} // '', 'tailscale_up', 'as tailscale_up');
	command('tailscale on');
	$plan = help::network_intent_plan('turn tailscale off');
	is($plan->{'params'}->{'action'} // '', 'tailscale_down', 'tailscale off stages tailscale_down');
	command('tailscale off');
	$plan = help::network_intent_plan('stop tailscale');
	is($plan->{'params'}->{'action'} // '', 'tailscale_down', 'stop tailscale stages down');
	command('stop tailscale');
	$plan = help::network_intent_plan('turn the vpn on');
	ok(!$plan, 'a bare vpn toggle declines - it does not say which vpn');
	command('decline bare vpn toggle');
	$plan = help::network_intent_plan('start wireguard testing-wg');
	ok(!$plan, 'a named vpn unit declines - no stored list settles it');
	command('decline named vpn unit');
	$plan = help::network_intent_plan('turn bluetooth off');
	is($plan->{'do'} // '', 'bluetooth_off', 'bluetooth off stages bluetooth_off');
	is($plan->{'params'}->{'action'} // '', 'power', 'as the power action');
	is($plan->{'params'}->{'state'} // '', 'off', 'as state off');
	command('bluetooth off');
	$plan = help::network_intent_plan('turn bluetooth on');
	ok(!$plan, 'bluetooth on declines - no staged bluetooth-on action is declared');
	command('decline bluetooth on');
	foreach my $text (
		'turn the wifi radio off',
		'scan for wifi networks',
		'disconnect the wifi',
		'forget the testing-wifi network',
		'look up my public ip',
		'is the internet up',
		'what is my network status',
		'which wifi am i on',
		'list my saved networks',
		'how many saved networks do i have',
		'connect to the internet',
		'join me',
	) {
		ok(!help::network_intent_plan($text), "network plan declines (radio, scan, read or unsettled): $text");
		command("decline: $text");
	}
}

{
	my $rule = eval { &subs::guide_turn_action_rule({ question => 'Join my saved testing-wifi network.' }) };
	ok(!$rule || ($rule->{'action'} // '') ne 'network_query', 'the Guide rule leaves a join to the staged plan');
	command('rule leaves join alone');
	my $rule2 = eval { &subs::guide_turn_action_rule({ question => 'Turn bluetooth off.' }) };
	ok(!$rule2 || ($rule2->{'action'} // '') ne 'network_query', 'the Guide rule leaves bluetooth off to the staged plan');
	command('rule leaves bluetooth off alone');
}

is($helper_calls, 0, 'no read or plan ever called the live network helper');

# ------------------------------------------------------------ declaration and wiring
my ($tool) = grep { ($_->{'name'} // '') eq 'network_query' } @gb::guide_tools;
ok($tool, 'the runtime registry holds network_query');
like($tool->{'desc'} // '', qr/stay the panel's/, 'its words name the live-panel boundary');
like($tool->{'desc'} // '', qr/never asked or stored through chat/, 'its words say passwords stay out of chat');
like($tool->{'desc'} // '', qr/never scans, connects, probes/, 'its words say it only reads stored rows');
ok($tool && ($tool->{'args'} // {})->{'name'}, 'it takes a name');
my ($fallback) = grep { ($_->{'name'} // '') eq 'network_query' } @gb::guide_tools_fallback;
ok($fallback, 'the hand-written fallback row is in step');
is(scalar @gb::guide_tools, 101, 'the registry now holds 101 tools');
is(eval { &subs::voice_verb_group('network_query') }, 'records', 'its voice group resolves to records');

my %route = map { lc($_->[1]) . ' ' . $_->[2] => $_->[3] } @{ JawnOS::Routes->table };
is($route{'get /manager/help/network_query'}, 'action_37747', 'the network route names its action');
ok(defined &main::Manager::action_37747, 'the controller action exists');

my $help_js = read_file('public/js/manager/help.js');
like($help_js, qr#/manager/help/network_query#, 'the browser executor calls the route');
like($help_js, qr/a\.action === 'network_query'/, 'the browser recognises the verb');

my $part29 = read_file('lib/JawnOS/Manager/Part29.pm');
like($part29, qr/network_query => \{ path => '\/manager\/help\/network_query'/, 'the voice path re-dispatches the same route');
like($part29, qr/guide_program_read_verb.*?network_query/s, 'programs treat it as a read, no confirmation');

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
my $c = $controller->('/manager/help/network_query');
$c->req->url->query({ mode => 'status', timestamp => $now });
&main::Manager::action_37747($c);
my $body = $c->res->json;
ok($body && $body->{'ok'}, 'the controller answers');
like($body->{'speech'} // '', qr/^Network: /, 'with the stored status');

$c = $controller->('/manager/help/network_query');
$c->req->url->query({ mode => 'internet', timestamp => $now });
&main::Manager::action_37747($c);
$body = $c->res->json;
ok($body && !$body->{'ok'}, 'a live-only mode is a declined error, not a probe');
like($body->{'error'} // '', qr/no stored internet-reachable result/, 'with the reason');

is($helper_calls, 0, 'the controller route never called the live network helper either');

diag('reads: ' . scalar(@reads) . ', commands: ' . scalar(@commands) . ', statements: ' . (scalar(@reads) + scalar(@commands)));
done_testing();
