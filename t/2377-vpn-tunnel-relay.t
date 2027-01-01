# tests-for: perl/tunnel.pl lib/JawnOS/Domain/Tunnel.pm lib/JawnOS/Domain/Loader.pm scripts/jawnos_network.pl docs/home-vpn-engine.md
# covers:    VPN engine job 00001315: the VPN datagram/control channel kind on
#            the signed Tunnel websocket relay (reserved channel-id space,
#            HMAC-SHA256 signed control frames, authenticated-roster session
#            gates with guests refused), the direct-UDP hole-punch / relay
#            fallback state machine with mock sockets, roster hub target
#            resolution, and the raw TCP frame shape unchanged.

use strict;
use warnings;

use Cwd qw(abs_path);
use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;

my $root = abs_path("$FindBin::Bin/..");

sub slurp {
	my ($path) = @_;
	open my $fh, '<', $path or die "read $path: $!\n";
	local $/;
	my $text = <$fh>;
	close $fh;
	return defined $text ? $text : '';
}

my $tunnel_src = slurp("$root/perl/tunnel.pl");
like($tunnel_src, qr/our \$VPN_CHANNEL_BASE\s+=\s+0xF0000000;/, 'the VPN channel id space is reserved');
like($tunnel_src, qr/sub vpn_datagram_frame \{/, 'the VPN datagram frame codec exists');
like($tunnel_src, qr/sub vpn_control_frame \{/, 'the signed VPN control frame codec exists');
like($tunnel_src, qr/hmac_sha256_hex/, 'control frames use HMAC-SHA256 (standard primitive, no own cipher)');
like($tunnel_src, qr/sub vpn_session_accept_control \{/, 'the VPN session gates control frames');
like($tunnel_src, qr/sub vpn_path_offer \{/, 'the hole-punch decision exists');
like($tunnel_src, qr/sub vpn_path_tick \{/, 'the relay fallback tick exists');
like($tunnel_src, qr/if \(vpn_channel_id\(\$ch\)\)/, 'the relay routes reserved channel ids to the VPN kind');
my $domain_src = slurp("$root/lib/JawnOS/Domain/Tunnel.pm");
like($domain_src, qr/sub vpn_hub_targets \{/, 'roster hub targets resolve from remote_machines');
like($domain_src, qr/legacy_tailnet/, 'tailnet_ip stays a legacy relay target');
like($domain_src, qr/guests get no relay and no DNS/, 'non-roster guests get no relay target');
my $loader_src = slurp("$root/lib/JawnOS/Domain/Loader.pm");
like($loader_src, qr/qw\([^)]*\bvpn_hub_targets\b[^)]*\)/, 'vpn_hub_targets is registered in the domain loader');
my $net_src = slurp("$root/scripts/jawnos_network.pl");
like($net_src, qr/sub house_vpn_plan \{/, 'the network script reports the house VPN transport plan');
like($net_src, qr/guest_dns\s*=>\s*'none'/, 'guests get no DNS in the VPN plan');
like($net_src, qr/fallback\s*=>\s*'tunnel-relay'/, 'relay fallback is the plan fallback');
like($net_src, qr/\$command eq 'vpn_engine'/, 'the vpn_engine command answers the plan');
my $doc = slurp("$root/docs/home-vpn-engine.md");
like($doc, qr/VPN channel kind/, 'the VPN design note records the Tunnel relay channel kind');

# --- VPN channel kind over the signed Tunnel relay --------------------------
require "$root/perl/tunnel.pl";
my $key = 'K' x 32;

# Datagram frames: reserved channel id space, opaque j-vpn packet, bounded.
my $pkt = 'JVPN0001' . ('x' x 100);
my $frame = Tunnel::vpn_datagram_frame(1, $pkt);
ok(Tunnel::vpn_channel_id(unpack('N', substr($frame, 0, 4))), 'a VPN datagram frame uses the reserved channel space');
my $parsed = Tunnel::vpn_datagram_parse($frame);
is($parsed->{ok}, 1, 'the VPN datagram frame parses');
is($parsed->{channel}, 1, 'the datagram channel round-trips');
is($parsed->{datagram}, $pkt, 'the opaque j-vpn packet round-trips');
is(Tunnel::vpn_channel_id(1), 0, 'a forwarded TCP channel id is not a VPN channel');
is(Tunnel::_frame_bin(7, 'abc'), pack('N', 7) . 'abc', 'the raw TCP binary frame shape is unchanged');
is(Tunnel::vpn_datagram_parse(pack('N', 7) . 'abc')->{error}, 'not_vpn_channel', 'a TCP frame is not parsed as VPN');
is(Tunnel::vpn_datagram_parse(Tunnel::_frame_bin(0xF0000000 | 9, $pkt))->{error}, 'bad_channel', 'an out-of-range VPN channel is refused');
eval { Tunnel::vpn_datagram_frame(1, 'x' x 1661) };
like($@, qr/oversize/, 'an oversize VPN datagram is refused');
eval { Tunnel::vpn_datagram_frame(1, '') };
like($@, qr/empty/, 'an empty VPN datagram is refused');
eval { Tunnel::vpn_datagram_frame(9, $pkt) };
like($@, qr/bad channel/, 'a VPN datagram frame for an unknown channel is refused');

# Signed control frames.
my $offer = Tunnel::vpn_control_frame($key, 'vpn_offer', channel => 1, transport => 'direct',
	candidates => [ { addr => '10.0.0.2', port => 51820 } ]);
my $ok = Tunnel::vpn_control_parse($key, $offer);
is($ok->{ok}, 1, 'a signed control frame verifies');
is($ok->{op}, 'vpn_offer', 'the control op round-trips');
is($ok->{fields}{alg}, 'hmac-sha256', 'the control frame names its standard algorithm');
is(Tunnel::vpn_control_parse('otherkey', $offer)->{error}, 'bad_signature', 'a frame signed with another key is refused');
my $unsigned = $offer;
$unsigned =~ s/"sig":"[0-9a-f]+"/"sig":""/;
is(Tunnel::vpn_control_parse($key, $unsigned)->{error}, 'unsigned', 'an unsigned control frame is refused');
my $bad_alg = $offer;
$bad_alg =~ s/"alg":"hmac-sha256"/"alg":"own-cipher"/;
is(Tunnel::vpn_control_parse($key, $bad_alg)->{error}, 'bad_alg', 'an unknown algorithm id is refused');
is(Tunnel::vpn_control_parse($key, 'x' x 5000)->{error}, 'oversize', 'an oversize control frame is refused');
isnt(Tunnel::vpn_control_canonical({ path => "a\nx=y" }), Tunnel::vpn_control_canonical({ path => 'a', x => 'y' }),
	'the canonical form cannot collide across different field sets');
is(Tunnel::vpn_control_canonical({ path => "a\nx=y" }), Tunnel::vpn_control_canonical({ path => "a\nx=y" }),
	'the canonical form is deterministic');
my $v0 = Tunnel::vpn_control_frame($key, 'vpn_ping', path => 'relay');
$v0 =~ s/"v":1/"v":0/;
is(Tunnel::vpn_control_parse($key, $v0)->{error}, 'bad_version', 'an unknown control-frame version is refused');

# Session gates: authenticated roster only; guests refused; rate bounded.
my $now = 1_000_000;
my $hub = Tunnel::vpn_session_new(authenticated => 1, roster => 1, key => $key, now => $now);
is(Tunnel::vpn_session_accept_control($hub, Tunnel::vpn_control_frame($key, 'vpn_open', channel => 1), $now)->{action}, 'open', 'a signed vpn_open opens a VPN channel');
my $ans = Tunnel::vpn_session_accept_control($hub, Tunnel::vpn_control_frame($key, 'vpn_offer', channel => 1, transport => 'direct',
	candidates => [ { addr => '10.0.0.2', port => 51820 }, { addr => 'bad addr', port => 1 }, { addr => '10.0.0.3', port => 0 } ]), $now);
is($ans->{action}, 'offer', 'a signed offer is accepted on the open channel');
is(scalar(@{$ans->{candidates}}), 1, 'invalid hole-punch candidates are dropped');
my $dg = Tunnel::vpn_session_accept_datagram($hub, $frame, $now);
is($dg->{action}, 'datagram', 'a VPN datagram on an open channel is accepted');
is($dg->{datagram}, $pkt, 'the relayed datagram is the opaque j-vpn packet');
is(Tunnel::vpn_session_accept_datagram($hub, Tunnel::vpn_datagram_frame(2, $pkt), $now)->{error}, 'unknown_channel', 'a datagram on an unopened channel is refused');
is(Tunnel::vpn_session_accept_control($hub, Tunnel::vpn_control_frame($key, 'vpn_bogus_op'), $now)->{error}, 'unknown_op', 'an unknown signed vpn_ op is refused');
my $guest = Tunnel::vpn_session_new(authenticated => 1, roster => 0, key => $key, now => $now);
is(Tunnel::vpn_session_accept_control($guest, Tunnel::vpn_control_frame($key, 'vpn_open', channel => 1), $now)->{error}, 'not_roster', 'a guest (non-roster) session is refused the VPN channel');
is(Tunnel::vpn_session_accept_datagram($guest, $frame, $now)->{error}, 'not_roster', 'a guest session is refused VPN datagrams');
my $anon = Tunnel::vpn_session_new(authenticated => 0, roster => 1, key => $key, now => $now);
is(Tunnel::vpn_session_accept_control($anon, Tunnel::vpn_control_frame($key, 'vpn_open', channel => 1), $now)->{error}, 'unauthenticated', 'an unauthenticated session is refused the VPN channel');
my $nokey = Tunnel::vpn_session_new(authenticated => 1, roster => 1, now => $now);
is(Tunnel::vpn_session_accept_control($nokey, $offer, $now)->{error}, 'no_key', 'a session without a VPN key is refused');
my $rl = Tunnel::vpn_session_new(authenticated => 1, roster => 1, key => $key, now => $now);
my $open = Tunnel::vpn_control_frame($key, 'vpn_open', channel => 1);
Tunnel::vpn_session_accept_control($rl, $open, $now);
Tunnel::vpn_session_accept_control($rl, $open, $now) for (1 .. 250);
is(Tunnel::vpn_session_accept_control($rl, $open, $now)->{error}, 'rate_limited', 'VPN frames are rate limited');
is(Tunnel::vpn_session_accept_control($rl, $open, $now + 1000)->{ok}, 1, 'the rate limit refills with time');

# --- Hole-punch / relay fallback state machine (mock sockets) ---------------
my @direct_tx;
my @relay_tx;
my $fx = { direct => sub { push @direct_tx, shift }, relay => sub { push @relay_tx, shift } };
my $path = Tunnel::vpn_path_new(now => 1000);
my $s1 = Tunnel::vpn_path_offer($path, 1000,
	[ { addr => '192.168.1.5', port => 51820 } ],
	[ { addr => '10.0.2.9', port => 51820 } ], nat => 'cone');
is($s1->{decision}, 'probe', 'both peers with candidates start a hole-punch probe');
is($s1->{action}, 'vpn_ping_direct', 'the probe sends a direct ping');
is(scalar(@{$s1->{targets}}), 1, 'the remote candidate is the ping target');
is(Tunnel::vpn_path_send($path, $pkt, $fx)->{via}, 'relay', 'datagrams use the relay while the probe is unproven');
is(scalar(@relay_tx), 1, 'the relay socket carried the datagram');
my $pong = Tunnel::vpn_path_on_pong($path, 1100, 'direct');
is($pong->{mode}, 'direct', 'a direct pong switches the path to direct');
is(Tunnel::vpn_path_send($path, $pkt, $fx)->{via}, 'direct', 'datagrams then use the direct socket');
is(scalar(@direct_tx), 1, 'the direct socket carried the datagram');
my $fall = Tunnel::vpn_path_tick($path, 1100 + 15001);
is($fall->{mode}, 'relay', 'direct loss falls back to the relay');
is($fall->{switched}, 'relay', 'the fallback is recorded as a switch');
is($fall->{keep_session}, 1, 'the fallback keeps the session');
is(Tunnel::vpn_path_send($path, $pkt, $fx)->{via}, 'relay', 'datagrams resume over the relay');
is(scalar(@relay_tx), 2, 'the relay socket carries the datagram again');
my $re = Tunnel::vpn_path_tick($path, 1100 + 15001 + 30000);
is($re->{action}, 'reprobe', 'while on the relay the path re-probes direct');
my $sym = Tunnel::vpn_path_offer(Tunnel::vpn_path_new(now => 1000), 1000,
	[ { addr => '192.168.1.5', port => 51820 } ],
	[ { addr => '10.0.2.9', port => 51820 } ], nat => 'symmetric');
is($sym->{decision}, 'relay', 'a symmetric NAT stays on the relay');
is($sym->{reason}, 'symmetric_nat', 'the symmetric-NAT reason is named');
my $none = Tunnel::vpn_path_offer(Tunnel::vpn_path_new(now => 1000), 1000, [],
	[ { addr => '10.0.2.9', port => 51820 } ]);
is($none->{decision}, 'relay', 'missing local candidates stay on the relay');
is($none->{reason}, 'no_candidates', 'the missing-candidates reason is named');
my @many = map { { addr => "10.0.0.$_", port => 51820 } } (1 .. 20);
my $capped = Tunnel::vpn_path_offer(Tunnel::vpn_path_new(now => 1000), 1000,
	[ { addr => '192.168.1.5', port => 51820 } ], \@many);
is(scalar(@{$capped->{targets}}), 8, 'hole-punch candidates are capped');

# --- Roster hub targets ------------------------------------------------------
require "$root/lib/JawnOS/Domain/Tunnel.pm";
my $targets = subs::vpn_hub_targets({ signatorial => 'dev-1', fqdn => 'hub.example.org', ws_port => 47900, tailnet_ip => '100.64.0.9' });
is(scalar(@{$targets}), 2, 'a roster row yields the house hub plus its legacy tailnet address');
is($targets->[0]{kind}, 'tunnel_hub', 'the fqdn Tunnel hub comes first');
is($targets->[0]{url}, 'wss://hub.example.org:47900/manager/tunnel', 'the hub url is built from fqdn and ws_port');
is($targets->[0]{legacy}, 0, 'a house fqdn hub is not legacy');
is($targets->[1]{kind}, 'legacy_tailnet', 'tailnet_ip is kept as a legacy relay target');
is($targets->[1]{legacy}, 1, 'the tailnet target is marked legacy');
is(scalar(@{ subs::vpn_hub_targets({ fqdn => 'x.example.org', ws_port => 47900 }) }), 0, 'a non-roster row gets no relay target');
is(scalar(@{ subs::vpn_hub_targets({}) }), 0, 'an empty row gets no relay target');

done_testing();
