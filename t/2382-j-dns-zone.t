# tests-for: lib/JawnOS/Domain/Dns.pm lib/JawnOS/Domain/Loader.pm docs/house-dns.md kernel/crates/j-dns/src/lib.rs
# covers:    the house name service core (job 00001323, docs/house-dns.md):
#            the dedicated house zone built from roster rows, split horizon by
#            path, PTR/SRV, the guest refusal, the upstream failure refusal (no
#            stale cache answers) and the digest-keyed TTL cache.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);

require "$FindBin::Bin/../lib/JawnOS/Domain/Dns.pm";

my @rows = (
	{ hostname => 'hub', fqdn => 'hub.house.internal', ip => '192.168.1.10', tailnet_ip => '100.64.0.5', ws_port => '45545', signatorial => 'hub-sign' },
	{ hostname => 'laptop', fqdn => 'laptop.jonferwerda.com', ip => '10.0.0.7', tailnet_ip => '100.64.0.9', signatorial => 'laptop-sign' },
	{ hostname => 'phone', ip => '100.64.0.12', tailnet_ip => '100.64.0.12', signatorial => 'phone-sign' },
);
my $zone = subs::house_dns_zone_build(\@rows, { ttl => 30, now_ms => 1000 });

is(subs::house_dns_zone_name(), 'house.internal', 'the dedicated house zone is the decided one');
is($zone->{'zone'}, 'house.internal', 'the built zone carries the dedicated zone name');
is($zone->{'ttl'}, 30, 'the TTL option is honoured');
is_deeply($zone->{'order'}, [ 'hub', 'laptop', 'phone' ], 'the roster order is kept');
is_deeply($zone->{'names'}{'hub'}{'a_lan'}, ['192.168.1.10'], 'the hub keeps its LAN address');
is_deeply($zone->{'names'}{'hub'}{'a_vpn'}, ['100.64.0.5'], 'and its VPN address');
is_deeply($zone->{'names'}{'phone'}{'a_lan'}, [], 'a CGNAT-only phone has no LAN address');
is_deeply($zone->{'names'}{'phone'}{'a_vpn'}, ['100.64.0.12'], 'but it answers on the VPN path');

my $crate = read_file("$FindBin::Bin/../kernel/crates/j-dns/src/lib.rs");
like($crate, qr/HOUSE_ZONE: &str = "house\.internal"/, 'the j-dns codec pins the same house zone');

my $vpn = subs::house_dns_lookup($zone, 'hub.house.internal', 'A', 'vpn');
is($vpn->{'rcode'}, 'NOERROR', 'the hub answers on the VPN path');
is($vpn->{'records'}[0]{'address'}, '100.64.0.5', 'with the VPN address');
my $lan = subs::house_dns_lookup($zone, 'hub.house.internal', 'A', 'lan');
is($lan->{'rcode'}, 'NOERROR', 'and on the LAN path');
is($lan->{'records'}[0]{'address'}, '192.168.1.10', 'with the LAN address');
isnt($lan->{'records'}[0]{'address'}, $vpn->{'records'}[0]{'address'}, 'split horizon: the two paths differ');

my $upper = subs::house_dns_lookup($zone, 'HUB.House.Internal.', 'A', 'vpn');
is($upper->{'rcode'}, 'NOERROR', 'a name is matched ignoring case and a trailing dot');
is($upper->{'records'}[0]{'address'}, '100.64.0.5', 'and answers the same address');

my $nx = subs::house_dns_lookup($zone, 'ghost.house.internal', 'A', 'vpn');
is($nx->{'rcode'}, 'NXDOMAIN', 'a name not in the roster is NXDOMAIN');
ok($nx->{'authoritative'}, 'and authoritative: no cache resurrection of a retired machine');

my $out = subs::house_dns_lookup($zone, 'example.com', 'A', 'vpn');
is($out->{'rcode'}, 'OUT_OF_HOUSE', 'an out-of-house name is not answered from the zone');
ok($out->{'forward'}, 'it is marked for the upstream forwarder');

is(subs::house_dns_lookup($zone, 'hub.house.internal', 'AAAA', 'vpn')->{'rcode'}, 'NODATA', 'an unset type is NODATA');

my $srv = subs::house_dns_lookup($zone, 'hub.house.internal', 'SRV', 'vpn');
is($srv->{'rcode'}, 'NOERROR', 'the hub has an SRV record');
is($srv->{'records'}[0]{'port'}, 45545, 'with its ws port');
is($srv->{'records'}[0]{'target'}, 'hub.house.internal', 'and its own name as the target');

my $ptr = subs::house_dns_lookup_ptr($zone, '100.64.0.5');
is($ptr->{'rcode'}, 'NOERROR', 'the roster address reverse-resolves');
is($ptr->{'name'}, 'hub.house.internal', 'to the hub name');
is(subs::house_dns_lookup_ptr($zone, '203.0.113.5')->{'rcode'}, 'NXDOMAIN', 'a stranger address has no PTR');

ok(subs::house_dns_client_allowed($zone, '192.168.1.10'), 'a roster client may ask');
is(subs::house_dns_client_allowed($zone, '203.0.113.5'), 0, 'a guest may not ask');
my $guest = subs::house_dns_refuse_guest('203.0.113.5');
is($guest->{'rcode'}, 'REFUSED', 'the guest is refused whole');
like($guest->{'error'}, qr/roster client/, 'with a named reason');

my $down = subs::house_dns_upstream_refusal('1.1.1.1', 'unreachable');
is($down->{'rcode'}, 'SERVFAIL', 'a WAN blackout out-of-house name fails cleanly');
is($down->{'cache'}, 'none', 'and never serves a stale cached answer');
like($down->{'error'}, qr/resolve by address/, 'the client is told to resolve by address');

is(subs::house_dns_label('Hub'), 'hub', 'a label is lowercased');
is(subs::house_dns_label('Bad.Name'), undef, 'a dot in a label is refused');
is(subs::house_dns_label('a' x 64), undef, 'an overlong label is refused');
is(subs::house_dns_host_label({ fqdn => 'Laptop.jonferwerda.com' }), 'laptop', 'the host label comes from the fqdn first label');
is(subs::house_dns_type_code('AAAA'), 28, 'the AAAA wire type is pinned');
is(subs::house_dns_type_code('NOPE'), undef, 'an unknown type has no code');
is(subs::house_dns_ipv4(' 10.0.0.7 '), '10.0.0.7', 'an address is normalised');
is(subs::house_dns_ipv4('10.0.0.999'), undef, 'an out-of-range octet is refused');

my $digest = $zone->{'digest'};
like($digest, qr/^[0-9a-f]{64}$/, 'the zone carries a sha256 digest');
my @changed = map { { %$_ } } @rows;
$changed[0]{'tailnet_ip'} = '100.64.0.77';
my $zone2 = subs::house_dns_zone_build(\@changed, { ttl => 30, now_ms => 2000 });
isnt($zone2->{'digest'}, $digest, 'a roster address change changes the digest');

my %cache;
my $key = subs::house_dns_cache_key($zone, 'hub.house.internal', 'A', 'vpn');
subs::house_dns_cache_put(\%cache, $key, $digest, $vpn, 1000);
my $hit = subs::house_dns_cache_get(\%cache, $key, $digest, 2000);
is($hit->{'records'}[0]{'address'}, '100.64.0.5', 'a cached answer is served while fresh');
is(subs::house_dns_cache_get(\%cache, $key, $zone2->{'digest'}, 2000), undef, 'a roster change invalidates the cache');
is(subs::house_dns_cache_get(\%cache, $key, $digest, 1000 + 31 * 1000), undef, 'an expired answer is not served');
is(subs::house_dns_cache_prune(\%cache, 1000 + 31 * 1000), 1, 'the prune drops the expired entry');
is(scalar(keys %cache), 0, 'the cache is empty after the prune');

my @dupe = ( @rows, { hostname => 'hub', ip => '192.168.1.99', signatorial => 'other' } );
my $dupe_zone = subs::house_dns_zone_build(\@dupe, { ttl => 30 });
is(scalar(@{ $dupe_zone->{'conflicts'} }), 1, 'a second row claiming a label is reported, not silently dropped');
ok((grep { $_ eq '192.168.1.99' } @{ $dupe_zone->{'names'}{'hub'}{'a_lan'} }), 'and its address is merged into the name');

my $loader = read_file("$FindBin::Bin/../lib/JawnOS/Domain/Loader.pm");
like($loader, qr/JawnOS::Domain::Dns.*house_dns_zone_build/s, 'the domain subs are mapped in Loader.pm');

my $doc = read_file("$FindBin::Bin/../docs/house-dns.md");
like($doc, qr/lib\/JawnOS\/Domain\/Dns\.pm/, 'the design note records the resolver core');

done_testing();
