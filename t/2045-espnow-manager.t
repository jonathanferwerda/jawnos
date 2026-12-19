# tests-for: lib/JawnOS/Domain/Embedded.pm lib/JawnOS/Domain/Network.pm lib/JawnOS/Domain/Lan.pm lib/JawnOS/Domain/Loader.pm perl/help/topics_web.pl templates/apps/network.html.ep docs/voice-inputs.md docs/AGENTS-firmware.md
# covers:    Manager-side ESP-NOW: /device_query's espnow/espnow_ready/espnow_peers
#            is parsed onto the board's levels entry, the P2P map draws a direct
#            radio link from the reporting board to its peer, and a peer of a
#            board already in this place counts as being in the same place.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);
use RepoSource;
use JawnOSTest;
use JSON::PP ();

require JawnOS::Domain::Embedded;
require JawnOS::Domain::Network;
require JawnOS::Domain::Lan;
require JawnOS::Domain::Loader;

my $root = repo_root();
my $now = 1_800_000_000_000;

my $embedded = [
	{
		chip_id => 'deckA', name => 'T-Deck', purpose => 'teletype', kind => 'deck',
		seen => $now - 1000,
		espnow => {
			state => 'on', ready => 1,
			peers => [ { chip_id => 'watchB', purpose => 1, rssi => -60, age_ms => 2000, seq => 9 } ],
		},
	},
	{
		chip_id => 'watchB', name => 'T-Watch', purpose => 'watch', kind => 'watch',
		seen => $now - 1000,
		espnow => { state => 'on', ready => 1, peers => [] },
	},
];

# --------------------------------------------------------------- sightings
my $sightings = subs::espnow_peer_sightings({ embedded => $embedded, now_ms => $now });
is(ref $sightings, 'ARRAY', 'espnow_peer_sightings returns a list');
is(scalar @{$sightings}, 1, 'one direct radio sighting');
my $s = $sightings->[0];
is($s->{'anchor'}, 'deckA', 'the reporting board is the anchor');
is($s->{'peer'}, 'watchB', 'and the heard board is the peer');
is($s->{'rssi'}, -60, 'the RSSI is carried');
is($s->{'at'}, $now - 3000, 'the manager converts the board age to a timestamp');
is($s->{'peer_name'}, 'T-Watch', 'the peer name comes from the embedded list');

my $stale = [
	{ %{$embedded->[0]}, espnow => { state => 'on', ready => 1,
		peers => [ { chip_id => 'watchB', purpose => 1, rssi => -60, age_ms => 200_000 } ] } },
];
is_deeply(subs::espnow_peer_sightings({ embedded => $stale, now_ms => $now }), [],
	'a sighting older than the manager window is dropped');

# ------------------------------------------------------------------ P2P map
my $map = subs::p2p_network_map({
	now_ms => $now,
	signatorial => 'laptop-sig',
	self_name => 'Laptop',
	self_kind => 'computer',
	place_rating => 1,
	ultrasonic_state => 'on',
	ble_state => 'on',
	machines => [
		{ signatorial => 'laptop-sig', hostname => 'Laptop', device => 'computer', connection => 'active' },
	],
	chirp => [], ble => [], sent => [],
	embedded => $embedded,
});
my %transport = map { $_->{'id'} => $_ } @{ $map->{'transports'} };
is($transport{'espnow'}->{'state'}, 'on', 'the P2P map shows ESP-NOW as on when a board reports it ready');
is($transport{'espnow'}->{'peers'}, 1, 'with its direct peer count');

my %devices = map { $_->{'id'} => $_ } @{ $map->{'devices'} };
ok($devices{'deck:deckA'}, 'the reporting deck is on the map');
my $watch = $devices{'watch:watchB'};
ok($watch, 'the ESP-NOW peer watch is on the map');
my ($watch_espnow) = grep { $_->{'id'} eq 'espnow' } @{ $watch->{'transports'} || [] };
ok($watch_espnow, 'and carries an ESP-NOW transport');
is($watch_espnow->{'from'}, 'deck:deckA', 'reported by the deck');
is($watch_espnow->{'rssi'}, -60, 'with its RSSI');
cmp_ok($watch_espnow->{'distance_m'}, '>', 0, 'and a distance estimate');

my ($link) = grep { $_->{'transport'} eq 'espnow' && $_->{'from'} eq 'deck:deckA' && $_->{'to'} eq 'watch:watchB' } @{ $map->{'links'} };
ok($link, 'the map has a direct ESP-NOW link between the boards');
is($link->{'state'}, 'near', 'marked near');
is($link->{'direct'}, 1, 'and direct');

my ($ping) = grep { $_->{'transport'} eq 'espnow' && $_->{'device'} eq 'watch:watchB' } @{ $map->{'pings'} };
ok($ping, 'the radio sighting is a ping event');
is($ping->{'at'}, $now - 3000, 'with the heard time');

{
	my $off_map = subs::p2p_network_map({
		now_ms => $now, signatorial => 'laptop-sig', self_name => 'Laptop', self_kind => 'computer',
		ultrasonic_state => 'on', ble_state => 'on',
		machines => [ { signatorial => 'laptop-sig', hostname => 'Laptop', device => 'computer', connection => 'active' } ],
		chirp => [], ble => [], sent => [],
		embedded => [ { chip_id => 'deckA', name => 'T-Deck', purpose => 'teletype',
			espnow => { state => 'off', ready => 0, peers => [] } } ],
	});
	my %off_transport = map { $_->{'id'} => $_ } @{ $off_map->{'transports'} };
	is($off_transport{'espnow'}->{'state'}, 'off', 'a board reporting ESP-NOW off marks the transport off');
	my $planned = subs::p2p_network_map({
		now_ms => $now, signatorial => 'laptop-sig', self_name => 'Laptop', self_kind => 'computer',
		ultrasonic_state => 'on', ble_state => 'on',
		machines => [ { signatorial => 'laptop-sig', hostname => 'Laptop', device => 'computer', connection => 'active' } ],
		chirp => [], ble => [], sent => [],
		embedded => [ { chip_id => 'deckA', name => 'T-Deck', purpose => 'teletype' } ],
	});
	my %planned_transport = map { $_->{'id'} => $_ } @{ $planned->{'transports'} };
	is($planned_transport{'espnow'}->{'state'}, 'planned', 'a board without ESP-NOW reporting still shows planned');
}

# ----------------------------------------------------------- same place
{
	no warnings 'redefine';
	local *subs::chirp_neighbours = sub { return [] };
	local *subs::ble_presence_window = sub { return 7_200_000 };
	local *subs::machine_hostname = sub { return 'Tester' };
	local *subs::signatorial_designer = sub { return 'self-sig' };
	local $subs::config = { %{ $subs::config || {} }, name => 'Laptop' };
	my $nics = [ { nic => 'wlan0', ip => '192.168.1.123' } ];
	my $ble = [ { id => 'deckA', hostname => 'Tester', ble_seen => $now - 1000 } ];
	is_deeply(subs::same_place_evidence({
		chip_id => 'watchB', nics => $nics, now_ms => $now, chirp => [],
		ble => $ble, embedded => $embedded,
	}), [ 'espnow' ], 'a peer of a Bluetooth-seen board is in the same place over ESP-NOW');
	ok(subs::same_place_peer({
		chip_id => 'watchB', nics => $nics, now_ms => $now, chirp => [],
		ble => $ble, embedded => $embedded,
	}), 'same_place_peer answers yes for the ESP-NOW peer');
	is_deeply(subs::same_place_evidence({
		chip_id => 'watchB', nics => $nics, now_ms => $now, chirp => [],
		ble => [], embedded => $embedded,
	}), [], 'a peer of a board that is not in this place is not in this place');
	is_deeply(subs::same_place_evidence({
		chip_id => 'deckA', nics => $nics, now_ms => $now, chirp => [],
		ble => $ble, embedded => $embedded,
	}), [ 'ble' ], 'the reporting board still proves its own place by Bluetooth');
}

# ----------------------------------------------------- /device_query parse
{
	package E::Rows;
	sub new { return bless { rows => $_[1] }, $_[0] }
	sub hashes { return $_[0]->{'rows'} }
	package E::TX;
	sub result { return bless { body => $_[0]->{'body'} }, 'E::Res' }
	package E::Res;
	sub is_success { return 1 }
	sub body { return $_[0]->{'body'} }
	package E::UA;
	sub new { return bless { body => $_[1] }, $_[0] }
	sub connect_timeout { return $_[0] }
	sub inactivity_timeout { return $_[0] }
	sub get { return bless { body => $_[0]->{'body'} }, 'E::TX' }
}
{
	no warnings 'redefine';
	my $device_body = JSON::PP::encode_json({
		battery => 80, battery_mv => 4000, battery_status => 'discharging',
		espnow => 'on', espnow_ready => 1,
		espnow_peers => [ { chip_id => 'watchB', purpose => 1, rssi => -66, age_ms => 1500, seq => 3 } ],
	});
	my $rows = [ {
		hostname => 'Laptop', chip_ids => '[]',
		address => JSON::PP::encode_json({
			wlan0 => { ip => '192.168.1.123', neigh => [
				{ chip_id => 'deckA', purpose => 'teletype', ip => '192.168.1.19', name => 'T-Deck' },
			] },
		}),
	} ];
	local *subs::embedded_levels_cached = sub { return [] };
	local *subs::rightNow = sub { return $now };
	local *subs::cache_get = sub { return {} };
	local *subs::cache_set = sub { return 1 };
	local *subs::battery_slope = sub { return (undef, 0, 0, undef, undef, 0) };
	local *subs::battery_eta_estimate = sub { return 1 };
	local *subs::db_select = sub { return E::Rows->new($rows) };
	local *Mojo::UserAgent::new = sub { return E::UA->new($device_body) };
	my $found = subs::embedded_levels_scan();
	is($found->[0]->{'chip_id'}, 'deckA', 'the levels scan reads the deck');
	my $es = $found->[0]->{'espnow'};
	ok(ref $es eq 'HASH', 'the levels entry keeps the ESP-NOW block');
	is($es->{'state'}, 'on', 'with its reported state');
	is($es->{'ready'}, 1, 'and readiness');
	is(scalar @{ $es->{'peers'} }, 1, 'and its peer list');
	is($es->{'peers'}->[0]->{'chip_id'}, 'watchB', 'naming the peer chip');
	is($es->{'peers'}->[0]->{'rssi'}, -66, 'with its RSSI');
	is($es->{'peers'}->[0]->{'age_ms'}, 1500, 'and its age');
}

# ------------------------------------------------------------- help and docs
ok(subs::provides('espnow_peer_sightings'), 'the ESP-NOW sighting helper is in the domain loader');
like(read_file("$root/perl/help/topics_web.pl"), qr/ESP-NOW draws dashed red/, 'the P2P help names live ESP-NOW links');
like(read_file("$root/templates/apps/network.html.ep"), qr/ESP-NOW is dashed red/, 'the P2P note names live ESP-NOW links');
like(read_file("$root/docs/AGENTS-firmware.md"), qr/espnow_peers/, 'the firmware doc names the /device_query fields');
like(read_file("$root/docs/voice-inputs.md"), qr/ESP-NOW links drawn/, 'the voice doc names live ESP-NOW links');

done_testing();
