# tests-for: lib/JawnOS/Domain/Network.pm lib/JawnOS/Domain/Ble.pm lib/JawnOS/Domain/Chirp.pm lib/JawnOS/Domain/Loader.pm lib/JawnOS/Controller/manager_misc2.pm lib/JawnOS/Routes/manager_misc2.pm templates/apps/network.html.ep public/js/manager/network.js public/js/manager/network/02_tabs_bluetooth_remote.js public/js/manager/network/03_p2p.js perl/help/topics_web.pl docs/voice-inputs.md
# covers:    The Network app's P2P map: the device roster, ultrasonic neighbours
#            with their place type, BLE devices, the planned ESP-NOW transport,
#            the P2P tab and its map/legend/list wiring.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use JSON::PP ();
use File::Slurp qw(read_file);
use RepoSource;
require JawnOS::Domain::Chirp;
require JawnOS::Domain::ChirpAudio;
require JawnOS::Domain::Network;
require JawnOS::Domain::Ble;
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
		{ id => 'AA:BB:CC:DD:EE:01', name => 'Watch', hostname => 'Phone', ble_seen => $now - 1000, seen_display => 'now',
		  rssi => -46, rssi_samples => 3, rssi_seen => $now - 1000 },
		{ id => 'AA:BB:CC:DD:EE:02', name => 'Board', ble_seen => $now - 500, seen_display => 'now',
		  rssi => -80, rssi_samples => 5, rssi_seen => $now - 500 },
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
is($phone_ble->{'rssi'}, -46, 'the BLE transport carries its RSSI');
cmp_ok($phone_ble->{'distance_m'}, '>', 0, 'and a distance estimate in metres');
cmp_ok($phone_ble->{'distance_m'}, '<', 2, 'that is close for a strong reading');

my $relayed = $device{$relayed_id};
ok($relayed, 'an unrostered chirp makes its own device');
my ($relayed_ultra) = grep { $_->{'id'} eq 'ultrasonic' } @{ $relayed->{'transports'} };
is($relayed_ultra->{'state'}, 'relayed', 'a relayed frame is shown as relayed');
is($relayed_ultra->{'direct'}, 0, 'and not as near');

my $board = $device{'ble:AA:BB:CC:DD:EE:02'};
ok($board, 'a BLE device the roster does not know still appears');
is($board->{'transports'}->[0]->{'id'}, 'ble', 'with a BLE link');
my $board_ble = $board->{'transports'}->[0];
is($board_ble->{'rssi'}, -80, 'the far BLE row carries its RSSI');
cmp_ok($board_ble->{'distance_m'}, '>', $phone_ble->{'distance_m'}, 'and a farther distance estimate than the strong reading');
cmp_ok($board_ble->{'distance_m'}, '<=', 50, 'clamped to the map\'s maximum range');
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
my ($board_link) = grep { $_->{'to'} eq 'ble:AA:BB:CC:DD:EE:02' && $_->{'transport'} eq 'ble' } @links;
ok($board_link, 'the BLE sighting has a link');
is($board_link->{'rssi'}, -80, 'the BLE link carries the RSSI');
is($board_link->{'distance_m'}, $board_ble->{'distance_m'}, 'and the same distance estimate');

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
is($ble_ping->{'rssi'}, -46, 'the BLE ping carries its RSSI');
is($ble_ping->{'distance_m'}, $phone_ble->{'distance_m'}, 'and its distance estimate');
is($pings[0]->{'at'} >= $pings[-1]->{'at'}, 1, 'the newest ping comes first');

ok(subs::provides('p2p_network_map'), 'the P2P map helper is in the domain loader');
ok(subs::provides('p2p_network_zones'), 'the remote zone reader is in the domain loader');
ok(subs::provides('chirp_place_type'), 'the place-type helper is in the domain loader');
ok(subs::provides('chirp_send_period'), 'the live send period helper is in the domain loader');
ok(subs::provides('chirp_listen_phases'), 'the live-phase helper is in the domain loader');
ok(subs::provides('chirp_embedded_origins'), 'the embedded origin candidates helper is in the domain loader');

# The BLE distance estimate is a log-distance path-loss estimate clamped for the
# map; an RSSI outside -127..-1 has no answer.
my $ble_d46 = subs::ble_rssi_distance_m(-46);
my $ble_d48 = subs::ble_rssi_distance_m(-48);
my $ble_d68 = subs::ble_rssi_distance_m(-68);
my $ble_d80 = subs::ble_rssi_distance_m(-80);
cmp_ok($ble_d46, '>', 0, 'a strong BLE reading has a distance');
cmp_ok($ble_d48, '>=', 0.3, 'a near reading lands in the sub-metre band');
cmp_ok($ble_d48, '<=', 0.5, 'and stays close for a device on the desk');
cmp_ok($ble_d68, '>', 3, 'a reading at a table a few metres away estimates metres');
cmp_ok($ble_d68, '<', 5, 'without overshooting the room');
cmp_ok($ble_d80, '>', $ble_d46, 'a weak reading estimates farther');
cmp_ok($ble_d80, '<', 50, 'and the estimate is clamped at the far end');
is($ble_d46, $phone_ble->{'distance_m'}, 'Ble.pm and the P2P map agree on the estimate');
ok(!defined subs::ble_rssi_distance_m(0), 'RSSI 0 is not a usable reading');
ok(!defined subs::ble_rssi_distance_m(5), 'a positive RSSI is not a usable reading');
ok(!defined subs::ble_rssi_distance_m('bad'), 'a non-integer RSSI is not a usable reading');

{
	package FakeBleRows;
	sub hashes { my ($self) = @_; return $self->{'rows'} || []; }
}
{
	no warnings qw(redefine once);
	local *subs::ble_presence_window = sub { 7_200_000 };
	local *subs::rightNow = sub { $now };
	local *subs::formatted_time = sub { 'now' };
	my $chips = JSON::PP::encode_json([
		{ id => 'BLE:01', ble => 1, bluetooth => 'AA:BB:CC:DD:EE:01', ble_seen => $now - 1000,
		  rssi => -46, rssi_samples => 4, rssi_seen => $now - 1000 },
		{ id => 'BLE:02', ble => 1, ble_seen => $now - 500, rssi => 5 },
		{ id => 'BLE:03', ble => 1, ble_seen => $now - 500,
		  rssi => -68, rssi_samples => 2, rssi_seen => $now - 20 * 60 * 1000 },
	]);
	local *subs::db_select = sub { return bless { rows => [ { hostname => 'Laptop', chip_ids => $chips } ] }, 'FakeBleRows'; };
	my $listed = subs::ble_device_listing();
	is(scalar(@{$listed}), 3, 'ble_device_listing lists the fresh chips');
	my %by_id = map { $_->{'id'} => $_ } @{$listed};
	my $one = $by_id{'BLE:01'};
	is($one->{'rssi'}, -46, 'the BLE listing keeps the recorded RSSI');
	is($one->{'rssi_samples'}, 4, 'and its sample count');
	is($one->{'rssi_seen'}, $now - 1000, 'and when the RSSI was seen');
	is($one->{'distance_m'}, subs::ble_rssi_distance_m(-46), 'and puts the distance estimate on the row');
	ok(!exists $by_id{'BLE:02'}{'distance_m'}, 'an invalid RSSI leaves distance_m off the row');
	is($by_id{'BLE:03'}{'rssi'}, -68, 'a stale RSSI is still listed');
	ok(!exists $by_id{'BLE:03'}{'distance_m'}, 'but an RSSI older than the freshness window gets no distance');
}
{
	my $stale_map = subs::p2p_network_map({
		now_ms => $now,
		signatorial => $self_sig,
		self_name => 'Laptop',
		self_kind => 'computer',
		place_rating => 1,
		ultrasonic_state => 'on',
		ble_state => 'on',
		machines => [ { signatorial => $self_sig, hostname => 'Laptop', device => 'computer', connection => 'active' } ],
		chirp => [],
		decks => [],
		sent => [],
		ble => [
			{ id => 'BLE:STALE', name => 'Stale', ble_seen => $now - 1000, rssi => -70,
			  rssi_seen => $now - 20 * 60 * 1000 },
		],
	});
	my %sd = map { $_->{'id'} => $_ } @{ $stale_map->{'devices'} };
	my $sdev = $sd{'ble:BLE:STALE'};
	ok($sdev, 'a stale BLE device is still on the map');
	is($sdev->{'transports'}->[0]->{'rssi'}, -70, 'with its last RSSI');
	ok(!defined $sdev->{'transports'}->[0]->{'distance_m'}, 'but the map refuses a distance from a stale RSSI');
}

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
like($template, qr/id="network_p2p_detail"[^>]*class="network_p2p_detail"[^>]*hidden/, 'the map has a hidden detail panel');
like($template, qr/\.network_p2p_detail\b/, 'with styles for the detail panel');
like($template, qr/\.network_p2p_node\b/, 'and clickable map nodes');
like($template, qr/click|Click/, 'the note says a dot can be clicked');
like($template, qr/RSSI and an estimated distance in metres/, 'and names the BLE distance estimate');
like($template, qr/\$ble->\{'rssi'\}.*dBm/s, 'the Bluetooth tab shows the RSSI');
like($template, qr/sprintf\('%\.1f', \$ble->\{'distance_m'\}\)/, 'and the estimated distance');
like($template, qr/id="network_p2p_legend"/, 'the legend exists');
like($template, qr/id="network_p2p_devices"/, 'the device list exists');
like($template, qr/id="network_p2p_pings"/, 'the recent pings list exists');
like($template, qr/\@keyframes network_p2p_blip/, 'the map has a blip animation');
like($template, qr/\@keyframes network_p2p_callout/, 'and a callout fade');
like($template, qr/other house machines/, 'the note names the other machines\' readings');
like($template, qr/links run beside each other/, 'the note explains links beside each other');
like($template, qr/pulse along its line/, 'and the pulse along a link');
like($template, qr/\.network_p2p_pulse\b/, 'with a style for the pulse');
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
like($p2p_js, qr/var network_p2p_selected/, 'it remembers the selected device');
like($p2p_js, qr/function networkP2PSelect/, 'and can select a device from a click');
like($p2p_js, qr/function networkP2PRenderDetail/, 'rendering the pinned detail panel');
like($p2p_js, qr/function networkP2PCloseDetail/, 'and closing it');
like($p2p_js, qr/function networkP2PApplySelection/, 'highlighting the selected node');
like($p2p_js, qr/var network_p2p_layout = \{\};/, 'the map keeps a persistent layout');
like($p2p_js, qr/function networkP2PStablePositions/, 'assigning stable positions by device id');
like($p2p_js, qr/function networkP2PIdHash/, 'with a deterministic id hash');
unlike($p2p_js, qr/map\.empty\(\);\s*network_p2p_pos = \{\};/, 'and does not reset positions on every redraw');
like($p2p_js, qr/network_p2p_node/, 'the map nodes are clickable');
like($p2p_js, qr/'data-device': 'self'/, 'the centre node names this machine');
like($p2p_js, qr/'data-device': dev\.id/, 'and each device node names its device');
like($p2p_js, qr/tabindex: '0'/, 'the nodes are focusable');
like($p2p_js, qr/#network_p2p_map \.network_p2p_node/, 'a click on a dot selects it');
like($p2p_js, qr/e\.key === 'Escape'/, 'Escape closes the detail panel');
like($p2p_js, qr/network_p2p_last = data;\s*networkP2PRenderDetail\(data\);/, 'the panel updates after every poll');
like($p2p_js, qr/network_p2p_callout/, 'and names the blip in a callout');
like($p2p_js, qr/link\.from \|\| 'self'/, 'and draws links from the machine that reported them');
like($p2p_js, qr/networkT\('via \{0\}'/, 'naming the reporting zone in callouts and pills');
like($p2p_js, qr/networkT\('~\{0\} m'/, 'showing the distance estimate in metres');
like($p2p_js, qr/function networkP2PLinkStyle/, 'link colours are shared by the drawn line and its pulse');
like($p2p_js, qr/var transportRank = \{ ultrasonic: 0, lan: 1, vpn: 2, ble: 3, espnow: 4 \}/, 'links between the same pair are ordered by transport');
like($p2p_js, qr/id === 'lan'/, 'the map labels LAN routes');
like($p2p_js, qr/id === 'vpn'/, 'and VPN routes');
like($p2p_js, qr/link\.state !== 'connected'/, 'a known LAN route draws dashed');
like($p2p_js, qr/\(t\.id === 'lan' \|\| t\.id === 'vpn'\) && t\.ip/, 'the detail panel names a route address');
like($template, qr/\.network_p2p_swatch\[data-transport="lan"\]/, 'the legend swatch styles a LAN link');
like($template, qr/\.network_p2p_swatch\[data-transport="vpn"\]/, 'and a VPN link');
like($template, qr/\.network_p2p_legend_item\.is-off/, 'a hidden transport layer is styled off');
like($template, qr/Click a transport in the legend to hide or show its links/, 'the note says the legend toggles a layer');
like($p2p_js, qr/function networkP2PLegendToggle|function networkP2PToggleTransport/, 'the legend can toggle a transport layer');
like($p2p_js, qr/network_p2p_hidden_storage/, 'the hidden layers are remembered in the browser');
like($p2p_js, qr/networkP2PTransportShown\(link\.transport\)/, 'a hidden transport is left off the map');
like($p2p_js, qr/<button type="button">.*network_p2p_legend_item/s, 'the legend items are buttons');
like($p2p_js, qr/aria-pressed/, 'with their pressed state exposed');
like($p2p_js, qr/var spacing = 7/, 'and drawn beside each other');
like($p2p_js, qr/function networkP2PPulse\b/, 'each ping sends a pulse along its link');
like($p2p_js, qr/function networkP2PPulseTick/, 'the pulse travels across the map');
like($p2p_js, qr/network_p2p_pulses/, 'and the running pulses are tracked');
like($p2p_js, qr/\}, 2500\);/, 'the map polls every few seconds while it is open');
my $help = read_file("$root/perl/help/topics_web.pl");
like($help, qr/five tabs: Network, P2P, Bluetooth/, 'the Help topic names the P2P tab');
like($help, qr/P2P is the peer mesh map/, 'and explains the map');
like($help, qr/Recent pings/, 'and the live ping list');
like($help, qr/other house machines/, 'and the help names the other machines\' readings');
like($help, qr/pins its details in a panel under the map/, 'the Help topic explains the pinned detail panel');
like($help, qr/RSSI and an estimated distance in metres/, 'and the Bluetooth distance estimate');
like($help, qr/watch console can chirp too \(send-only\)/, 'and the watch console chirp');
like($help, qr/links are drawn beside each other/, 'the Help topic explains parallel links');
like($help, qr/pulse along its line/, 'and the ping pulse');
like($help, qr/speaks once every half minute/, 'and the slower chirp cadence');
like($help, qr/LAN links draw solid cyan/, 'the Help topic explains LAN links');
like($help, qr/VPN links draw dashed violet/, 'and VPN links');
like($help, qr/Click a transport in the legend to hide or show its links/, 'the Help topic explains toggling a transport layer');
like($help, qr/Go, the remote relays and remote sync all choose from the same quickest-first route list/, 'and the shared route plan');
my $voice_doc = read_file("$root/docs/voice-inputs.md");
like($voice_doc, qr/pins its details in a panel/, 'the voice doc mentions the pinned detail panel');
like($voice_doc, qr/RSSI and an estimated distance in\s+metres/, 'and the Bluetooth distance estimate');
like($voice_doc, qr/watch console can chirp too, send-only/, 'and the watch console chirp');
like($voice_doc, qr/links run beside each other/, 'the voice doc explains parallel links');
like($voice_doc, qr/pulse\s+along its line/, 'and the ping pulse');
like($voice_doc, qr/solid\s+cyan for LAN links/, 'the voice doc explains LAN links');
like($voice_doc, qr/dashed violet for VPN links/, 'and VPN links');
like($voice_doc, qr/clicking a transport in the legend hides or shows its layer/, 'the voice doc explains toggling a transport layer');
like($voice_doc, qr/same quickest-first house route list with fallbacks/, 'and the shared route plan');

# --- outgoing beacon blips and the deck on the console ----------------------
my $deck_id = 'deck:13495436';
my $deck_origin = subs::chirp_embedded_origin('13495436', 1);
isnt($deck_origin % 4, 1, 'the deck origin avoids the host send slot');
is(subs::chirp_embedded_origin('4929592', [ 1, 0, 3, 2 ]) % 4, 2,
	'a watch keeps clear of the deck slot when every phase is claimed');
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

# --- an embedded watch on the map -------------------------------------------
my $watch_chip = 'WATCH777';
my $emb_watch_id = 'watch:' . $watch_chip;
my $watch_map = subs::p2p_network_map({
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
	chirp => [],
	ble => [
		{ id => $watch_chip, name => 'T-Watch', hostname => 'Laptop', ble_seen => $now - 100, seen_display => 'now', rssi => -60, rssi_seen => $now - 200 },
	],
	embedded => [ { chip_id => $watch_chip, kind => 'watch', bluetooth => 'AA:BB:CC:DD:EE:77' } ],
	sent => [
		{ at => $now - 400, slot => 46, seq => 9, rating => 1, place => 'private',
		  roles => subs::chirp_role_mask(qw(watch speaker)),
		  role_names => [qw(watch speaker)], device => $emb_watch_id, chip_id => $watch_chip },
	],
});
my %wdev = map { $_->{'id'} => $_ } @{ $watch_map->{'devices'} };
my $watch = $wdev{$emb_watch_id};
ok($watch, 'an embedded watch makes a watch:<chip> node');
is($watch->{'kind'}, 'watch', 'marked as the watch');
is($watch->{'name'}, 'T-Watch', 'with the default watch name');
my ($watch_ultra) = grep { $_->{'id'} eq 'ultrasonic' } @{ $watch->{'transports'} };
ok($watch_ultra, 'the watch has an ultrasonic transport');
is($watch_ultra->{'state'}, 'sent', 'and the sent frame matches the watch node');
ok(scalar(grep { $_->{'to'} eq $emb_watch_id && $_->{'transport'} eq 'ultrasonic' } @{ $watch_map->{'links'} }),
	'the watch has a link from the centre');
ok(!$wdev{'ble:' . $watch_chip}, 'the watch BLE sighting joins the embedded watch node');
my ($watch_ble) = grep { $_->{'id'} eq 'ble' } @{ $watch->{'transports'} };
ok($watch_ble, 'the watch has a BLE transport on its own node');
is($watch_ble->{'rssi'}, -60, 'carrying the RSSI');
cmp_ok($watch_ble->{'distance_m'}, '>', 0, 'and a distance estimate');
my $watch_zone_map = subs::p2p_network_map({
	now_ms => $now,
	signatorial => $self_sig,
	self_name => 'Laptop',
	self_kind => 'computer',
	place_rating => 1,
	ultrasonic_state => 'on',
	ble_state => 'on',
	machines => [ { signatorial => $self_sig, hostname => 'Laptop', device => 'computer', connection => 'active' } ],
	chirp => [],
	ble => [],
	embedded => [ { chip_id => $watch_chip, kind => 'watch' } ],
	zones => [ {
		ok => 1, generated_at => $now,
		self => { name => 'Phone', signatorial => $phone_sig, kind => 'mobile', online => 1 },
		devices => [
			{ id => 'ble:' . $watch_chip, name => 'T-Watch', kind => 'watch', online => 1,
			  transports => [ { id => 'ble', state => 'seen', rssi => -62, seen_at => $now - 200 } ] },
		],
		links => [], pings => [],
	} ],
	sent => [],
});
my %wzdev = map { $_->{'id'} => $_ } @{ $watch_zone_map->{'devices'} };
ok($wzdev{$emb_watch_id}, 'a remote zone reporting the watch by BLE chip id still maps to the watch node');
ok(!$wzdev{'ble:' . $watch_chip}, 'and does not create a duplicate BLE node');
ok(scalar(grep { $_->{'to'} eq $emb_watch_id && $_->{'transport'} eq 'ble' && $_->{'from'} eq "machine:$phone_sig" } @{ $watch_zone_map->{'links'} }),
	'and links the watch from the reporting zone');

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

# --- LAN and VPN routes on the map ------------------------------------------
my $route_map = subs::p2p_network_map({
	now_ms => $now,
	signatorial => $self_sig,
	self_name => 'Laptop',
	self_kind => 'computer',
	place_rating => 1,
	ultrasonic_state => 'on',
	ble_state => 'on',
	interfaces => {
		eth0 => { ip => '192.168.1.10' },
		tailscale0 => { ip => '100.64.0.10' },
	},
	machines => [
		{ signatorial => $self_sig, hostname => 'Laptop', connection => 'active' },
		{ signatorial => 'lan-sig', hostname => 'Table', connection => 'active',
		  network => JSON::PP::encode_json({ eth0 => { ip => '192.168.1.20' }, tailscale0 => { ip => '100.64.0.20' } }) },
		{ signatorial => 'lan2-sig', hostname => 'Tablet', connection => 'active',
		  network => JSON::PP::encode_json({ eth0 => { ip => '192.168.1.21' }, tailscale0 => { ip => '100.64.0.21' } }) },
		{ signatorial => 'vpn-sig', hostname => 'Phone', connection => 'inactive',
		  ip => '100.64.0.30', tailnet_ip => '100.64.0.30' },
		{ signatorial => 'away-sig', hostname => 'Away', connection => 'active',
		  network => JSON::PP::encode_json({ wlan0 => { ip => '172.20.0.5' } }) },
	],
	chirp => [], ble => [], decks => [], sent => [],
});
my %rd = map { $_->{'id'} => $_ } @{ $route_map->{'devices'} };
my ($table_lan) = grep { $_->{'id'} eq 'lan' } @{ $rd{'machine:lan-sig'}{'transports'} };
ok($table_lan, 'a machine on this LAN gets a LAN link');
is($table_lan->{'ip'}, '192.168.1.20', 'with its LAN address');
is($table_lan->{'state'}, 'connected', 'connected while the roster row is active');
my ($table_vpn) = grep { $_->{'id'} eq 'vpn' } @{ $rd{'machine:lan-sig'}{'transports'} };
ok($table_vpn, 'and a VPN link when it also advertises a tailnet address');
is($table_vpn->{'ip'}, '100.64.0.20', 'with its tailnet address');
my ($phone_vpn) = grep { $_->{'id'} eq 'vpn' } @{ $rd{'machine:vpn-sig'}{'transports'} };
ok($phone_vpn, 'a peer on another LAN still gets a VPN link');
is($phone_vpn->{'state'}, 'known', 'marked known while the roster row is inactive');
ok(!grep({ $_->{'id'} eq 'lan' } @{ $rd{'machine:vpn-sig'}{'transports'} }), 'and no LAN link');
ok(!grep({ $_->{'id'} eq 'lan' || $_->{'id'} eq 'vpn' } @{ $rd{'machine:away-sig'}{'transports'} }),
	'a peer whose private subnet is not ours gets no LAN link');
my @rlinks = @{ $route_map->{'links'} };
ok(scalar(grep { $_->{'from'} eq 'self' && $_->{'to'} eq 'machine:lan-sig' && $_->{'transport'} eq 'lan' && ($_->{'ip'} // '') eq '192.168.1.20' } @rlinks),
	'the LAN route is a link from the centre with its address');
ok(scalar(grep { $_->{'to'} eq 'machine:vpn-sig' && $_->{'transport'} eq 'vpn' && ($_->{'ip'} // '') eq '100.64.0.30' } @rlinks),
	'the VPN route is a link from the centre');
ok(scalar(grep { $_->{'from'} eq 'machine:lan-sig' && $_->{'to'} eq 'machine:lan2-sig' && $_->{'transport'} eq 'lan' && ($_->{'ip'} // '') eq '192.168.1.21' } @rlinks),
	'two machines sharing a LAN are linked to each other with their address');
my %rt = map { $_->{'id'} => $_ } @{ $route_map->{'transports'} };
is($rt{'lan'}->{'state'}, 'on', 'LAN is listed as on when this machine has a LAN address');
is($rt{'lan'}->{'peers'}, 2, 'with its link count');
is($rt{'vpn'}->{'state'}, 'on', 'VPN is listed as on when this machine has a VPN interface');
is($rt{'vpn'}->{'peers'}, 3, 'with its link count');

like($p2p_js, qr/function networkP2PMaybeRefresh\(\) \{\s*if \(typeof document !== 'undefined' && document\.hidden\) \{ return; \}/,
	'the P2P poll skips hidden pages before DOM work');
like($p2p_js, qr/document\.addEventListener\('visibilitychange', function \(\) \{\s*if \(!document\.hidden\) \{ networkP2PMaybeRefresh\(\); \}/,
	'returning to the tab still refreshes the P2P map');

done_testing();
