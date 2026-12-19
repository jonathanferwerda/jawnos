# tests-for: lib/JawnOS/Domain/Lan.pm lib/JawnOS/Domain/Embedded2.pm lib/JawnOS/Domain/Headless.pm lib/JawnOS/Domain/Loader.pm lib/JawnOS/Controller/manager_misc5.pm perl/help/topics_features.pl docs/voice-inputs.md
# covers:    A phone or T-Deck GPS fix is trusted by a peer in the same place:
#            same physical LAN (even when the nav packet arrives over the tailnet),
#            a direct ultrasonic/ESP-NOW/BLE peer-mesh frame, or a fresh Bluetooth
#            sighting. A relayed frame or stale LAN notice is not enough; a T-Deck
#            fix carries gps_source and can be shared; a phone without GPS may
#            borrow a co-located deck, while a phone with its own GPS keeps its own.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Temp qw(tempdir);
use JawnOSTest;
use Mojo::JSON qw(encode_json);

subs::preload($_) for qw(
	same_place_evidence same_place_peer navigation_share_fix lan_navigation_accept
	embedded_location_grabber
	ip_is_private same_net_test lan_physical_network chirp_short_id chirp_embedded_origins
	ble_device_listing ble_presence_window machine_hostname
	rightNow db_select db_delete db_insert cache_delete navigation_hold_warranty
	random_string_creator log_writer shell_quote device_lister
	peer_pubkey peer_sign_blob lan_presence_canonical
	lan_presence_verify navigation_gps_present device_setter signatorial_designer
});

{
	package T::Rows;
	sub hashes { return $_[0]->{'rows'} }
	package T::Sock;
	sub new { return bless { sent => [] }, shift }
	sub send {
		my ($self, $data, $flags, $addr) = @_;
		push @{ $self->{'sent'} }, { data => $data, addr => $addr };
		return length $data;
	}
	sub close { return 1 }
	package T::UA;
	sub new { my ($class, %args) = @_; return bless { %args }, $class }
	sub connect_timeout { return $_[0] }
	sub inactivity_timeout { return $_[0] }
	sub request_timeout { return $_[0] }
	sub get { return bless { body => $_[0]->{'body'} }, 'T::TX' }
	package T::TX;
	sub result { return bless { body => $_[0]->{'body'} }, 'T::Res' }
	package T::Res;
	sub is_success { return 1 }
	sub body { return $_[0]->{'body'} }
}

my $now = 1_800_000_000_000;
my $phone_sig = 'phone-signatorial';
my $self_sig = 'self-signatorial';
my $deck_chip = '13495436';
my $nics = [ { nic => 'wlan0', ip => '192.168.1.123' } ];
my $chirp = [];
my $ble = [];
my $ble_window = 7200000;

no warnings 'redefine';
local *subs::rightNow = sub { return $now };
local *subs::lan_physical_network = sub { return $nics };
local *subs::chirp_neighbours = sub { return $chirp };
local *subs::ble_device_listing = sub { return $ble };
local *subs::ble_presence_window = sub { return $ble_window };
local *subs::machine_hostname = sub { return 'Tester' };
local *subs::signatorial_designer = sub { return $self_sig };
local $subs::config = { %{ $subs::config || {} }, name => 'Laptop', port => 3000 };

# ---------------------------------------------------------------- same place
is_deeply(subs::same_place_evidence({ peer_ip => '192.168.1.69', nics => $nics }), [ 'lan' ],
	'a peer on our physical subnet is in the same place');

my $fresh_lan = {
	signatorial => $phone_sig,
	ip => '100.64.0.9',
	network => encode_json({ lan => { ip => '192.168.1.69', timestamp => $now - 1000 } }),
};
is_deeply(subs::same_place_evidence({
	peer_ip => '100.64.0.9', nics => $nics, now_ms => $now, machine => $fresh_lan,
}), [ 'lan' ], 'a tailnet-sourced packet from a peer with a fresh LAN notice is same place');

my $stale_lan = {
	signatorial => $phone_sig,
	ip => '100.64.0.9',
	network => encode_json({ lan => { ip => '192.168.1.69', timestamp => $now - 600_000 } }),
};
is_deeply(subs::same_place_evidence({
	peer_ip => '100.64.0.9', nics => $nics, now_ms => $now, machine => $stale_lan,
}), [], 'a stale LAN notice and a tailnet source do not place a peer');

my $phone_origin = subs::chirp_short_id($phone_sig);
$chirp = [
	{ origin => $phone_origin, direct_until => $now + 5000, relayed => 0 },
];
is_deeply(subs::same_place_evidence({
	signatorial => $phone_sig, nics => $nics, now_ms => $now, machine => $stale_lan,
}), [ 'ultrasonic' ], 'a direct ultrasonic frame places the peer');
ok(subs::same_place_peer({
	signatorial => $phone_sig, nics => $nics, now_ms => $now, machine => $stale_lan,
}), 'same_place_peer answers yes');
$chirp = [
	{ origin => $phone_origin, direct_until => $now + 5000, relayed => 0, transport => 'espnow' },
];
is_deeply(subs::same_place_evidence({
	signatorial => $phone_sig, nics => $nics, now_ms => $now, machine => $stale_lan,
}), [ 'espnow' ], 'a direct ESP-NOW mesh frame places the peer');
$chirp = [
	{ origin => $phone_origin, direct_until => $now + 5000, relayed => 1 },
];
is_deeply(subs::same_place_evidence({
	signatorial => $phone_sig, nics => $nics, now_ms => $now, machine => $stale_lan,
}), [], 'a relayed frame is membership, not closeness');
$chirp = [];

$ble = [ { id => $deck_chip, hostname => 'Tester', ble_seen => $now - 1000 } ];
is_deeply(subs::same_place_evidence({
	chip_id => $deck_chip, nics => $nics, now_ms => $now,
}), [ 'ble' ], 'a fresh Bluetooth sighting by this machine places the deck');
$ble = [ { id => $deck_chip, hostname => 'Elsewhere', ble_seen => $now - 1000 } ];
is_deeply(subs::same_place_evidence({
	chip_id => $deck_chip, nics => $nics, now_ms => $now,
}), [], 'another machine\'s Bluetooth sighting is not this machine seeing the deck');
$ble = [ { id => $deck_chip, hostname => 'Tester', ble_seen => $now - 8_000_000 } ];
is_deeply(subs::same_place_evidence({
	chip_id => $deck_chip, nics => $nics, now_ms => $now,
}), [], 'a stale Bluetooth sighting does not place the deck');
$ble = [
	{ id => 'shared-chip', hostname => 'Tester', ble_seen => $now - 1000 },
	{ id => 'shared-chip', hostname => 'Phone', ble_seen => $now - 1000 },
];
is_deeply(subs::same_place_evidence({
	signatorial => $phone_sig, nics => $nics, now_ms => $now,
	machine => { signatorial => $phone_sig, hostname => 'Phone', network => '{}' },
}), [ 'ble' ], 'two machines seeing the same BLE device share a place over Bluetooth');
$ble = [];

# --------------------------------------------------------- nav handoff accept
my $device = 'computer';
my $gps = 0;
my $verified = 1;
my $inserted = 0;
my @logs;
my $remote = {
	signatorial => $phone_sig,
	ip => '100.64.0.9',
	server_time => $now,
	network => '{}',
};
local *subs::db_select = sub { return bless { rows => [ $remote ] }, 'T::Rows' };
local *subs::db_delete = sub { return 1 };
local *subs::db_insert = sub { $inserted++ if ($_[0] // '') eq 'continent'; return 1 };
local *subs::cache_delete = sub { return 1 };
local *subs::navigation_hold_warranty = sub { return $now + 600_000 };
local *subs::random_string_creator = sub { return 'test-uuid' };
local *subs::log_writer = sub { push @logs, $_[0] };
local *subs::device_setter = sub { return $device };
local *subs::navigation_gps_present = sub { return $gps };
local *subs::lan_presence_verify = sub { return $verified };
local *Websocket::send = sub { return 1 };
local *Websocket::console_command = sub { return '' };

my $nav = {
	type => 'jawnos-nav',
	signatorial => $phone_sig,
	latitude => '43.0024',
	longitude => '-81.9420',
	accuracy => '12.50',
	timestamp => $now,
	ts => int(time()),
	nonce => 'testnonce',
};

$chirp = [ { origin => $phone_origin, direct_until => $now + 5000, relayed => 0 } ];
my $accepted = subs::lan_navigation_accept($nav, '100.64.0.9');
is($accepted, 1, 'a co-located phone fix arriving over the tailnet is accepted');
is($inserted, 1, 'the laptop records the borrowed place');
like($logs[-1] // '', qr/ultrasonic/, 'and the log names the transport that placed the phone');

$inserted = 0;
$chirp = [];
ok(!subs::lan_navigation_accept($nav, '100.64.0.9'), 'a peer with no co-location evidence is refused');
is($inserted, 0, 'and nothing is written');

$inserted = 0;
$chirp = [ { origin => $phone_origin, direct_until => $now + 5000, relayed => 0 } ];
$device = 'mobile';
$gps = 1;
ok(!subs::lan_navigation_accept($nav, '192.168.1.69'), 'a phone with its own GPS keeps its own fix');
$gps = 0;
$inserted = 0;
ok(subs::lan_navigation_accept($nav, '100.64.0.9'), 'a phone with no GPS may borrow a co-located real fix');
ok($inserted, 'and records it');
$device = 'computer';
$inserted = 0;
$verified = 0;
ok(!subs::lan_navigation_accept($nav, '192.168.1.123'), 'an unsigned or unverified handoff is refused');
$verified = 1;

# ----------------------------------------------------------- sharing targets
require Socket;
require IO::Socket::INET;
my $fake_sock;
local *IO::Socket::INET::new = sub { $fake_sock = T::Sock->new; return $fake_sock };
local *subs::peer_pubkey = sub { return 'PUBLIC-KEY' };
local *subs::peer_sign_blob = sub { return 'SIGNATURE' };
local *subs::lan_presence_canonical = sub { return 'CANONICAL' };
local *subs::lan_presence_port = sub { return 45552 };
local *subs::same_place_evidence = sub {
	my ($opts) = @_;
	return ($opts->{'signatorial'} // '') eq $phone_sig ? [ 'ultrasonic' ] : [];
};
$remote = {
	signatorial => $phone_sig,
	ip => '100.64.0.9',
	tailnet_ip => '100.64.0.9',
	network => encode_json({ lan => { ip => '192.168.1.69', timestamp => $now - 1000 } }),
};
$phone_sig = 'phone-signatorial';
$subs::navigation_share_at = 0;
my $share_fix = {
	latitude => '43.0024', longitude => '-81.9420', accuracy => '12.50',
	timestamp => $now, signatorial => $self_sig,
};
$gps = 1;
my $sent = subs::navigation_share_fix($share_fix);
is($sent, 1, 'a phone with real GPS shares its fix');
my @sent = @{ $fake_sock->{sent} || [] };
is(scalar @sent, 1, 'the co-located peer gets one datagram');
if (@sent) {
	my ($port, $iaddr) = Socket::sockaddr_in($sent[0]->{'addr'});
	is(Socket::inet_ntoa($iaddr), '192.168.1.69', 'the physical LAN address is preferred over the tailnet');
	is($port, 45552, 'on the house presence port');
	my $payload = eval { Mojo::JSON::decode_json($sent[0]->{'data'}) } || {};
	is($payload->{'type'}, 'jawnos-nav', 'and it is a signed nav frame');
}

$gps = 0;
$subs::navigation_share_at = 0;
$fake_sock = undef;
ok(!subs::navigation_share_fix($share_fix), 'a machine with no GPS of its own does not invent one');
$subs::navigation_share_at = 0;
$fake_sock = undef;
my $deck_fix = {
	latitude => '43.0024', longitude => '-81.9420',
	provider => 'gps', gps_source => 'teletype',
	timestamp => $now, signatorial => $self_sig,
};
is(subs::navigation_share_fix($deck_fix), 1, 'a trusted T-Deck fix is shared by a computer in the same place');
@sent = @{ $fake_sock->{sent} || [] };
ok(@sent && (eval { Mojo::JSON::decode_json($sent[0]->{'data'}) } || {})->{'gps_source'} eq 'teletype',
	'the shared frame names its T-Deck source and uses a safe accuracy');

# ------------------------------------------------------- embedded deck pull
local *subs::shell_quote = sub { return "'" . ($_[0] // '') . "'" };
my $trusted = 0;
my $listed = { chip_id => $deck_chip, purpose => 'teletype', ip => '192.168.1.19' };
local *subs::device_lister = sub { return $listed };
local *subs::same_place_peer = sub { return $trusted ? 1 : 0 };
local *Mojo::UserAgent::new = sub { return T::UA->new(body => '{"lat":43.0024,"lng":-81.9420}') };

my $borrowed = subs::embedded_location_grabber({ signatorial => $self_sig, timestamp => $now });
ok(!$borrowed->{'latitude'}, 'a deck not in this place is not asked for its position');

my $bin = tempdir(CLEANUP => 1);
open(my $ping_fh, '>', "$bin/ping") or die $!;
print {$ping_fh} "#!/bin/sh\necho ttl=64\n";
close $ping_fh;
chmod 0755, "$bin/ping";
local $ENV{'PATH'} = "$bin:" . ($ENV{'PATH'} // '');
$trusted = 1;
$borrowed = subs::embedded_location_grabber({ signatorial => $self_sig, timestamp => $now });
is($borrowed->{'latitude'}, '43.0024', 'a co-located deck\'s fix is taken');
cmp_ok($borrowed->{'longitude'}, '==', -81.9420, 'with its longitude');
is($borrowed->{'provider'}, 'gps', 'and is marked as a real GPS fix');
is($borrowed->{'gps_source'}, 'teletype', 'from the T-Deck');
is($borrowed->{'accuracy'}, '50.00', 'a deck without an accuracy field gets a safe default');

done_testing();
