# tests-for: lib/JawnOS/Domain/Network.pm lib/JawnOS/Domain/Chirp.pm lib/JawnOS/Domain/Loader.pm lib/JawnOS/Controller/manager_misc2.pm lib/JawnOS/Routes/manager_misc2.pm templates/apps/network.html.ep public/js/manager/network.js public/js/manager/network/02_tabs_bluetooth_remote.js public/js/manager/network/03_p2p.js perl/help/topics_web.pl
# covers:    The Network app's P2P map: the device roster, ultrasonic neighbours
#            with their place type, BLE devices, the planned ESP-NOW transport,
#            the P2P tab and its map/legend/list wiring.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);
use RepoSource;
require JawnOS::Domain::Chirp;
require JawnOS::Domain::ChirpAudio;
require JawnOS::Domain::Network;
require JawnOS::Domain::Loader;

my $root = repo_root();
my $now = 1_700_000_000_000;
my $self_sig = 'laptop-signatorial';
my $phone_sig = 'phone-signatorial';
my $phone_origin = subs::chirp_short_id($phone_sig);
my $relayed_origin = 0x4242;
my $relayed_id = "chirp:$relayed_origin";

my $map = subs::p2p_network_map({
	now_ms => $now,
	signatorial => $self_sig,
	self_name => 'Laptop',
	self_kind => 'computer',
	place_rating => 1,
	ultrasonic_state => 'on',
	ble_state => 'on',
	decks => [],
	sent => [],
	machines => [
		{ signatorial => $self_sig, hostname => 'Laptop', device => 'computer', connection => 'active' },
		{ signatorial => $phone_sig, hostname => 'Phone', device => 'mobile', connection => 'active' },
		{ signatorial => 'table-sig', hostname => 'Table', device => 'computer', connection => 'inactive' },
	],
	chirp => [
		{
			origin => $phone_origin, roles => subs::chirp_role_mask(qw(phone homebase ivr)),
			state => subs::chirp_state_id('has_homebase'), slot => 42,
			heard_at => $now - 1000, until => $now + 14_000, direct_until => $now + 14_000,
			relayed => 0, quality => 6.5, rating => 1, place => 'private',
			volume => 20, level_peak => 18000, level_rms => 5000,
		},
		{
			origin => $relayed_origin, roles => subs::chirp_role_mask('relay'), state => 0,
			slot => 43, heard_at => $now - 500, until => $now + 14_500, direct_until => 0,
			relayed => 1, quality => 2, rating => 2, place => 'public',
		},
	],
	ble => [
		{ id => 'AA:BB:CC:DD:EE:01', name => 'Watch', hostname => 'Phone', ble_seen => $now - 1000, seen_display => 'now' },
		{ id => 'AA:BB:CC:DD:EE:02', name => 'Board', ble_seen => $now - 500, seen_display => 'now' },
	],
});

is($map->{'ok'}, 1, 'the P2P map answers ok');
is($map->{'generated_at'}, $now, 'it carries its generation time');
is($map->{'self'}->{'name'}, 'Laptop', 'the centre names this machine');
is($map->{'self'}->{'place'}, 'private', 'and its own place');
is($map->{'self'}->{'place_rating'}, 1, 'with its rating');

my %transport = map { $_->{'id'} => $_ } @{ $map->{'transports'} };
is($transport{'ultrasonic'}->{'state'}, 'on', 'ultrasonic is listed as on');
is($transport{'ultrasonic'}->{'peers'}, 2, 'with its neighbour count');
is($transport{'espnow'}->{'state'}, 'planned', 'ESP-NOW is shown as planned');
is($transport{'espnow'}->{'peers'}, 0, 'with no peers yet');
is($transport{'ble'}->{'state'}, 'on', 'BLE is listed as on');
is($transport{'ble'}->{'peers'}, 2, 'with its seen device count');

my %device = map { $_->{'id'} => $_ } @{ $map->{'devices'} };
ok(!exists $device{"machine:$self_sig"}, 'this machine is not its own peer');
my $phone = $device{"machine:$phone_sig"};
ok($phone, 'the roster phone is on the map');
is($phone->{'kind'}, 'mobile', 'with its purpose');
is($phone->{'place'}, 'private', 'the chirp lent the phone\'s private place');
my ($phone_ultra) = grep { $_->{'id'} eq 'ultrasonic' } @{ $phone->{'transports'} };
ok($phone_ultra, 'the phone has an ultrasonic link');
is($phone_ultra->{'state'}, 'near', 'a direct presence frame is near');
is($phone_ultra->{'direct'}, 1, 'and marked direct');
is($phone_ultra->{'place'}, 'private', 'the link carries the peer place type');
is($phone_ultra->{'volume'}, 20, 'the link carries the sender playback level');
is($phone_ultra->{'level_peak'}, 18000, 'and the received level');
cmp_ok($phone_ultra->{'distance_m'}, '>', 0, 'and a distance estimate in metres');
cmp_ok($phone_ultra->{'distance_m'}, '<', 5, 'that stays in the room range');
is_deeply($phone_ultra->{'role_names'}, [qw(homebase ivr phone)], 'the link carries the peer roles');
my ($phone_ble) = grep { $_->{'id'} eq 'ble' } @{ $phone->{'transports'} };
ok($phone_ble, 'a BLE sighting on the phone\'s hostname joins the phone');

my $relayed = $device{$relayed_id};
ok($relayed, 'an unrostered chirp makes its own device');
my ($relayed_ultra) = grep { $_->{'id'} eq 'ultrasonic' } @{ $relayed->{'transports'} };
is($relayed_ultra->{'state'}, 'relayed', 'a relayed frame is shown as relayed');
is($relayed_ultra->{'direct'}, 0, 'and not as near');

my $board = $device{'ble:AA:BB:CC:DD:EE:02'};
ok($board, 'a BLE device the roster does not know still appears');
is($board->{'transports'}->[0]->{'id'}, 'ble', 'with a BLE link');
my $table = $device{'machine:table-sig'};
ok($table, 'a roster machine with no P2P link is still listed');
is(scalar @{ $table->{'transports'} }, 0, 'with no transport claim');
is($table->{'online'}, 0, 'and its roster state');

my @links = @{ $map->{'links'} };
is(scalar @links, 4, 'one link per transport path on the map');
ok(scalar(grep { $_->{'from'} eq 'self' && $_->{'to'} eq "machine:$phone_sig" && $_->{'transport'} eq 'ultrasonic' } @links),
	'the phone ultrasonic path is a link from the centre');
ok(scalar(grep { $_->{'to'} eq $relayed_id && $_->{'state'} eq 'relayed' } @links),
	'the relayed path is a link from the centre');

my @pings = @{ $map->{'pings'} || [] };
ok(scalar(@pings) >= 4, 'each neighbour and BLE sighting is a ping event');
my ($phone_ping) = grep { $_->{'transport'} eq 'ultrasonic' && $_->{'device'} eq "machine:$phone_sig" } @pings;
ok($phone_ping, 'the phone ultrasonic hearing is a ping');
is($phone_ping->{'at'}, $now - 1000, 'the ping carries the heard time');
is($phone_ping->{'state'}, 'near', 'and its near state');
is($phone_ping->{'place'}, 'private', 'and the place type it lent');
is_deeply($phone_ping->{'roles'}, [qw(homebase ivr phone)], 'and the roles it offered');
is($phone_ping->{'quality'}, 6.5, 'and the signal quality');
is($phone_ping->{'volume'}, 20, 'and the sender volume level');
cmp_ok($phone_ping->{'distance_m'}, '>', 0, 'and the distance estimate');
my ($relayed_ping) = grep { $_->{'device'} eq $relayed_id } @pings;
ok($relayed_ping, 'the relayed hearing is a ping');
is($relayed_ping->{'state'}, 'relayed', 'marked relayed');
my ($ble_ping) = grep { $_->{'transport'} eq 'ble' && $_->{'address'} eq 'AA:BB:CC:DD:EE:01' } @pings;
ok($ble_ping, 'a BLE sighting is a ping');
is($ble_ping->{'device'}, "machine:$phone_sig", 'and joins the device it belongs to');
is($pings[0]->{'at'} >= $pings[-1]->{'at'}, 1, 'the newest ping comes first');

ok(subs::provides('p2p_network_map'), 'the P2P map helper is in the domain loader');
ok(subs::provides('p2p_network_zones'), 'the remote zone reader is in the domain loader');
ok(subs::provides('chirp_place_type'), 'the place-type helper is in the domain loader');

my $routes = read_file("$root/lib/JawnOS/Routes/manager_misc2.pm");
like($routes, qr/\[\s*7847\s*,\s*'get'\s*,\s*'\/manager\/network\/p2p'\s*,\s*'action_7847'\s*\]/,
	'the P2P route is registered');
my $controller = read_file("$root/lib/JawnOS/Controller/manager_misc2.pm");
like($controller, qr/^sub action_7847\b/m, 'the P2P action exists');
like($controller, qr/p2p_network_map\(\{\s*zones\s*=>/, 'and calls the P2P map helper with remote zones');
like($controller, qr/p2p_network_zones/, 'the P2P tab reads the other machines');
like($controller, qr/health_allowed/, 'and the route is gated like the other peer rails');
my $template = read_file("$root/templates/apps/network.html.ep");
like($template, qr/id="network_tab_p2p"[^>]*data-network-tab="p2p"/, 'the P2P tab exists');
like($template, qr/id="network_panel_p2p"[^>]*data-network-panel="p2p"/, 'and its panel');
like($template, qr/id="network_p2p_map"/, 'the map box exists');
like($template, qr/id="network_p2p_legend"/, 'the legend exists');
like($template, qr/id="network_p2p_devices"/, 'the device list exists');
like($template, qr/id="network_p2p_pings"/, 'the recent pings list exists');
like($template, qr/\@keyframes network_p2p_blip/, 'the map has a blip animation');
like($template, qr/\@keyframes network_p2p_callout/, 'and a callout fade');
like($template, qr/other house machines/, 'the note names the other machines\' readings');
like(read_file("$root/public/js/manager/network.js"), qr/03_p2p\.js/, 'the Network index names the P2P part');
my $tabs = read_file("$root/public/js/manager/network/02_tabs_bluetooth_remote.js");
like($tabs, qr/tab === 'p2p'/, 'the P2P tab is a valid Network tab');
like($tabs, qr/networkP2PRefresh\(\)/, 'and opens the map');
my $p2p_js = read_file("$root/public/js/manager/network/03_p2p.js");
like($p2p_js, qr/function networkRenderP2P/, 'the P2P script renders the map');
like($p2p_js, qr/createElementNS\(/, 'it draws the device map as SVG');
like($p2p_js, qr/espnow/, 'and names the planned ESP-NOW transport');
like($p2p_js, qr/function networkP2PBlip/, 'it blips new ping events on the map');
like($p2p_js, qr/function networkP2PProcessPings/, 'and remembers what it has already shown');
like($p2p_js, qr/network_p2p_callout/, 'and names the blip in a callout');
like($p2p_js, qr/link\.from \|\| 'self'/, 'and draws links from the machine that reported them');
like($p2p_js, qr/networkT\('via \{0\}'/, 'naming the reporting zone in callouts and pills');
like($p2p_js, qr/networkT\('~\{0\} m'/, 'showing the distance estimate in metres');
like($p2p_js, qr/\}, 2500\);/, 'the map polls every few seconds while it is open');
my $help = read_file("$root/perl/help/topics_web.pl");
like($help, qr/five tabs: Network, P2P, Bluetooth/, 'the Help topic names the P2P tab');
like($help, qr/P2P is the peer mesh map/, 'and explains the map');
like($help, qr/Recent pings/, 'and the live ping list');
like($help, qr/other house machines/, 'and the help names the other machines\' readings');

# --- outgoing beacon blips and the deck on the console ----------------------
my $deck_id = 'deck:13495436';
my $deck_origin = subs::chirp_embedded_origin('13495436', 1);
isnt($deck_origin % 4, 1, 'the deck origin avoids the host send slot');
is(subs::chirp_embedded_origin('13495436', 1), $deck_origin, 'the deck origin is stable');
is(subs::chirp_embedded_origin('13495436', [ 1, 3, 2 ]) % 4, 0,
	'an avoided phase list keeps the deck out of the house slots');
is(subs::chirp_embedded_origin('13495436', [ 1, 0, 3, 2 ]) % 4, 3,
	'when every phase is taken the deck still stays out of the host slot');
my $sent_map = subs::p2p_network_map({
	now_ms => $now,
	signatorial => $self_sig,
	self_name => 'Laptop',
	self_kind => 'computer',
	place_rating => 1,
	ultrasonic_state => 'on',
	ble_state => 'on',
	machines => [
		{ signatorial => $self_sig, hostname => 'Laptop', device => 'computer', connection => 'active' },
	],
	chirp => [ {
		origin => $deck_origin, roles => subs::chirp_role_mask(qw(controller speaker display)),
		state => subs::chirp_state_id('has_homebase'), slot => 50,
		heard_at => $now - 300, until => $now + 14_700, direct_until => $now + 14_700,
		relayed => 0, quality => 5, rating => 1, place => 'private',
	} ],
	ble => [],
	decks => [ { chip_id => '13495436', name => 'T-Deck', bluetooth => '98A316CDEC8D' } ],
	sent => [
		{ at => $now - 600, slot => 44, seq => 7, rating => 1, place => 'private',
		  roles => subs::chirp_role_mask(qw(computer speaker)),
		  role_names => [qw(speaker computer)], device => 'self' },
		{ at => $now - 500, slot => 45, seq => 8, rating => 1, place => 'private',
		  roles => subs::chirp_role_mask(qw(controller speaker display)),
		  role_names => [qw(controller speaker display)], device => $deck_id,
		  chip_id => '13495436', name => 'T-Deck' },
	],
});
my %sdev = map { $_->{'id'} => $_ } @{ $sent_map->{'devices'} };
my $deck = $sdev{$deck_id};
ok($deck, 'the deck chip id makes a device node');
is($deck->{'kind'}, 'teletype', 'marked as the deck');
is($deck->{'name'}, 'T-Deck', 'with its name');
my ($deck_ultra) = grep { $_->{'id'} eq 'ultrasonic' } @{ $deck->{'transports'} };
ok($deck_ultra, 'the deck has an ultrasonic link');
is($deck_ultra->{'state'}, 'near', 'a heard deck frame is near');
my @spings = @{ $sent_map->{'pings'} };
my ($self_sent) = grep { $_->{'state'} eq 'sent' && $_->{'device'} eq 'self' } @spings;
ok($self_sent, 'the host outgoing beacon is a sent ping on the centre');
is($self_sent->{'self'}, 1, 'marked as this machine');
is($self_sent->{'place'}, 'private', 'with the place it sent');
my ($deck_sent) = grep { $_->{'state'} eq 'sent' && $_->{'device'} eq $deck_id } @spings;
ok($deck_sent, 'the deck outgoing frame is a sent ping on the deck node');
is($deck_sent->{'name'}, 'T-Deck', 'named for the callout');
ok(scalar(grep { $_->{'to'} eq $deck_id && $_->{'transport'} eq 'ultrasonic' } @{ $sent_map->{'links'} }),
	'the deck has a link from the centre');

# --- a roster can be a blessed collection, and other machines' zones merge --
{
	my $blessed = bless [
		{ signatorial => 'watch-sig', hostname => 'Watchbox', device => 'watch', connection => 'active' },
	], 'FakeMachineRows';
	my $bmap = subs::p2p_network_map({
		now_ms => $now,
		signatorial => $self_sig,
		self_name => 'Laptop',
		self_kind => 'computer',
		place_rating => 1,
		machines => $blessed,
		chirp => [],
		ble => [],
		decks => [],
		sent => [],
	});
	my %bd = map { $_->{'id'} => $_ } @{ $bmap->{'devices'} };
	ok($bd{'machine:watch-sig'}, 'a blessed roster collection still lists its machines');
	is($bd{'machine:watch-sig'}{'name'}, 'Watchbox', 'with the machine name, not a raw origin');
}

my $watch_id = 'ble:AA:BB:CC:DD:EE:99';
my $phone_zone = {
	ok => 1, generated_at => $now,
	self => { name => 'localhost', signatorial => $phone_sig, kind => 'mobile', place => 'private', place_rating => 1, online => 1 },
	devices => [
		{ id => $watch_id, name => 'Watch', kind => 'watch', online => 1,
		  transports => [ { id => 'ble', state => 'seen', address => 'AA:BB:CC:DD:EE:99', seen_at => $now - 400 } ] },
	],
	links => [],
	pings => [
		{ id => 'ble:watch:1', transport => 'ble', device => $watch_id, name => 'Watch',
		  at => $now - 400, state => 'seen', address => 'AA:BB:CC:DD:EE:99', place => '' },
	],
};
my $table_zone = {
	ok => 1, generated_at => $now,
	self => { name => 'Table', signatorial => 'table-sig', kind => 'computer', place => 'public', place_rating => 2, online => 1 },
	devices => [
		{ id => $deck_id, name => 'T-Deck', kind => 'teletype', online => 1,
		  transports => [ { id => 'ultrasonic', state => 'near', direct => 1, relayed => 0, quality => 4,
		                    roles => subs::chirp_role_mask('controller'), role_names => ['controller'], place => 'private' } ] },
	],
	links => [],
	pings => [
		{ id => 'ultra:deck:1', transport => 'ultrasonic', device => $deck_id, name => 'T-Deck',
		  at => $now - 300, state => 'near', place => 'public', quality => 4, slot => 55 },
	],
};
my $zmap = subs::p2p_network_map({
	now_ms => $now,
	signatorial => $self_sig,
	self_name => 'Laptop',
	self_kind => 'computer',
	place_rating => 1,
	machines => [
		{ signatorial => $self_sig, hostname => 'Laptop', device => 'computer', connection => 'active' },
		{ signatorial => $phone_sig, hostname => 'Phone', device => 'mobile', connection => 'active' },
		{ signatorial => 'table-sig', hostname => 'Table', device => 'computer', connection => 'active' },
	],
	chirp => [], ble => [], decks => [], sent => [],
	zones => [ $phone_zone, $table_zone ],
});
my %zd = map { $_->{'id'} => $_ } @{ $zmap->{'devices'} };
ok($zd{$watch_id}, 'a device another machine sees appears even when this one cannot hear it');
is($zd{$watch_id}{'name'}, 'Watch', 'with the name that machine gave it');
my @zlinks = @{ $zmap->{'links'} };
ok(scalar(grep { $_->{'from'} eq "machine:$phone_sig" && $_->{'to'} eq $watch_id && $_->{'transport'} eq 'ble' } @zlinks),
	'the watch is linked from the phone zone');
ok(scalar(grep { $_->{'from'} eq 'machine:table-sig' && $_->{'to'} eq $deck_id && $_->{'transport'} eq 'ultrasonic' } @zlinks),
	'the deck is linked from the table zone');
my @zones = @{ $zmap->{'zones'} || [] };
is(scalar @zones, 3, 'the map carries this machine and both remote zones');
my ($self_zone) = grep { $_->{'id'} eq 'self' } @zones;
ok($self_zone && $self_zone->{'local'}, 'the local zone is marked local');
my ($pzone) = grep { $_->{'id'} eq "machine:$phone_sig" } @zones;
ok($pzone, 'the phone zone names the roster machine');
is($pzone->{'name'}, 'Phone', 'with the roster phone name rather than the peer hostname');
ok(scalar(grep { $_ eq $watch_id } @{ $pzone->{'devices'} }), 'and carries the watch it reported');
my ($tzone) = grep { $_->{'id'} eq 'machine:table-sig' } @zones;
ok($tzone && scalar(grep { $_ eq $deck_id } @{ $tzone->{'devices'} }), 'the table zone carries the deck it reported');
my ($watch_ping) = grep { ($_->{'device'} // '') eq $watch_id } @{ $zmap->{'pings'} };
ok($watch_ping, 'a ping from another machine is merged');
is($watch_ping->{'reporter'}, "machine:$phone_sig", 'and names the reporting zone');
is($watch_ping->{'reporter_name'}, 'Phone', 'and its display name');
like($watch_ping->{'id'}, qr/^zone:/, 'with an id that cannot collide with a local ping');
my ($watch_transport) = grep { ($_->{'id'} // '') eq 'ble' && ($_->{'from'} // '') eq "machine:$phone_sig" }
	@{ $zd{$watch_id}{'transports'} || [] };
ok($watch_transport, 'the remote transport is kept with its reporting machine');
is($watch_transport->{'reporter'}, 'Phone', 'and names that machine');

my @zone_calls;
my $zone_list = subs::p2p_network_zones({
	now_ms => $now,
	signatorial => $self_sig,
	machines => [
		{ signatorial => $self_sig, hostname => 'Laptop', connection => 'active', manager => 'https://laptop/manager' },
		{ signatorial => $phone_sig, hostname => 'Phone', connection => 'active', manager => 'https://phone/manager' },
		{ signatorial => 'table-sig', hostname => 'Table', connection => 'active', manager => 'https://table/manager' },
		{ signatorial => 'down-sig', hostname => 'Down', connection => 'active', manager => 'https://down/manager' },
	],
	fetch => sub {
		my ($rm) = @_;
		push @zone_calls, $rm->{'signatorial'};
		return $rm->{'signatorial'} eq $phone_sig ? $phone_zone
			: ($rm->{'signatorial'} eq 'table-sig' ? $table_zone : undef);
	},
});
is(scalar @{$zone_list}, 2, 'the zone reader keeps the machines that answered');
is_deeply(\@zone_calls, [ $phone_sig, 'table-sig', 'down-sig' ], 'and asks each other machine once, never itself');
is($zone_list->[0]->{'self'}{'name'}, 'localhost', 'returning the peer map it read');

done_testing();
