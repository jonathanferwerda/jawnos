# tests-for: lib/JawnOS/Domain/House.pm lib/JawnOS/Domain/Remote.pm lib/JawnOS/Domain/Loader.pm lib/JawnOS/Controller/manager_misc3.pm public/js/manager/manager/11_lock_session.js
# covers:    The shared peer route plan: a machine's routes ordered quickest
#            first (VPN/tailnet, same LAN, other literals, names) and tagged
#            with their transport, used by the probe, remote relay routes,
#            remote sync and Go's fallback route list.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);
use JSON::PP ();
use Mojo::URL ();
use Mojo::Log ();
use RepoSource;
use JawnOSTest;

subs::preload(qw(network_interface_reporter peer_route_plan peer_literal_addresses
	peer_probe_candidates peer_on_our_lan peer_address_rank peer_manager_url
	peer_manager_host peer_port_for remote_relay_routes tailnet_address
	peer_host_is_literal peer_host_is_loopback db_select remote_machine_lister));

sub at_lan {
	my ($ip, $code) = @_;
	no warnings qw(redefine once);
	local *subs::network_interface_reporter = sub {
		return { eth0 => { ip => $ip }, public_address => { ip => '203.0.113.9' } };
	};
	return $code->();
}

my $peer = {
	signatorial => 'peer-route-sig',
	uuid        => 'peer-route-uuid',
	ip          => '192.168.1.155',
	tailnet_ip  => '100.64.0.3',
	fqdn        => 'peer.example',
	hostname    => 'peer',
	port        => 45545,
	manager     => 'https://192.168.1.155:45545',
	tunnel      => 'no',
	network     => JSON::PP::encode_json({
		eth0       => { ip => '192.168.1.155', port => 45545 },
		tailscale0 => { ip => '100.64.0.3', port => 45545 },
	}),
};

my $plan;
at_lan('192.168.1.50', sub { $plan = subs::peer_route_plan($peer); });
is($plan->[0]->{'host'}, '100.64.0.3', 'the VPN/tailnet route is first');
is($plan->[0]->{'transport'}, 'vpn', 'and tagged as the VPN transport');
is($plan->[0]->{'url'}, 'https://100.64.0.3:45545', 'with its manager URL');
my ($lan) = grep { $_->{'host'} eq '192.168.1.155' } @{$plan};
ok($lan, 'the same-LAN literal is in the plan');
is($lan->{'transport'}, 'lan', 'tagged as the LAN transport');
is($lan->{'url'}, 'https://192.168.1.155:45545', 'with its own URL');
my ($name) = grep { $_->{'host'} eq 'peer.example' } @{$plan};
ok($name, 'the peer name is last in the plan');
is($name->{'transport'}, 'name', 'tagged as a name');
is($name->{'url'}, 'https://peer.example:45545', 'with a name URL');

my $other_plan;
at_lan('10.20.0.10', sub { $other_plan = subs::peer_route_plan($peer); });
my ($private) = grep { $_->{'host'} eq '192.168.1.155' } @{$other_plan};
ok($private, 'a LAN address this machine is not on is still a fallback');
is($private->{'transport'}, 'private', 'but not tagged as the local LAN');

at_lan('192.168.1.50', sub {
	my $candidates = subs::peer_probe_candidates($peer);
	is_deeply([ map { $_->{'host'} } @{$candidates} ],
		[ map { $_->{'host'} } @{$plan} ],
		'probe candidates are the same route plan');
});

my @routes;
at_lan('10.20.0.10', sub {
	@routes = subs::remote_relay_routes({ %{$peer}, manager => 'https://192.168.1.155:45545' });
});
is($routes[0], 'https://192.168.1.155:45545', 'the stored route is tried first');
ok(scalar(grep { $_ eq 'https://100.64.0.3:45545' } @routes), 'the VPN route is a relay fallback');
ok(scalar(grep { $_ eq 'https://peer:45545' } @routes), 'the hostname is a relay fallback');
ok(scalar(grep { $_ eq 'https://100.64.0.3:45551' } @routes), 'the listener port is a relay fallback');

# The Go endpoint returns the chosen manager and the rest of the plan as routes.
require 'JawnOS/Controller/manager_misc3.pm';
$Manager::log = Mojo::Log->new(level => 'fatal') unless $Manager::log;
{
	package GoRouteReq;
	sub new { bless { url => Mojo::URL->new('https://127.0.0.1:3001/manager/remote_manager') }, $_[0] }
	sub url { return $_[0]->{'url'} }
	package GoRouteProbe;
	sub new { my ($class, $params) = @_; return bless { params => $params || {}, session => {}, answer => undef }, $class; }
	sub param { my ($s, $k) = @_; return $s->{'params'}->{$k} }
	sub session { my ($s, $k) = @_; return $s->{'session'}->{$k} }
	sub render { my ($s, %o) = @_; $s->{'answer'} = $o{'json'}; return $s }
	sub req { return $_[0]->{'req'} ||= GoRouteReq->new }
	package main;
}
subs::db_delete('remote_machines', { signatorial => 'go-route-peer' });
subs::db_insert('remote_machines', {
	uuid        => 'go-route-uuid',
	signatorial => 'go-route-peer',
	hostname    => 'phone',
	ip          => '10.9.9.9',
	tailnet_ip  => '100.64.0.4',
	fqdn        => 'go-route.invalid',
	port        => 45545,
	manager     => 'https://10.9.9.9:45545',
	connection  => 'active',
	tunnel      => 'no',
	device      => 'mobile',
});
my $go = GoRouteProbe->new({ uuid => 'go-route-uuid', desktop => '0', bridge => '0' });
at_lan('192.168.50.10', sub { Manager::action_11740($go); });
is($go->{'answer'}->{'manager'}, 'https://100.64.0.4:45545/manager',
	'Go opens the quickest plan route');
ok(ref $go->{'answer'}->{'routes'} eq 'ARRAY' && scalar @{$go->{'answer'}->{'routes'}} > 1,
	'and returns the rest of the plan as fallback routes');
is($go->{'answer'}->{'routes'}->[0], $go->{'answer'}->{'manager'},
	'with the chosen route first');
ok(scalar(grep { $_ eq 'https://phone:45545/manager' } @{$go->{'answer'}->{'routes'}}),
	'and the hostname fallback in the list');
ok(!scalar(grep { m{^https?://(?:127\.0\.0\.1|localhost)} } @{$go->{'answer'}->{'routes'}}),
	'and never this house loopback');

my $go_js = read_file(repo_root() . '/public/js/manager/manager/11_lock_session.js');
like($go_js, qr/r\.routes/, 'the Go window reads the fallback routes');
like($go_js, qr/function jawnosRemoteManagerWindow\(url, uuid, name, device, manager, fallbacks\)/,
	'and the window opener accepts fallbacks');
like($go_js, qr/tryNext\(idx \+ 1\)/, 'trying the next route when one does not open');
like($go_js, qr/var tu = new URL\(jawnosRemoteUrl\(r\.ticket_url, base\)\)/,
	'and carrying the peer ticket path onto a fallback origin');
my $remote_src = read_file(repo_root() . '/lib/JawnOS/Domain/Remote.pm');
like($remote_src, qr/sub remote_relay_routes\b.*?peer_route_plan/s,
	'the relay routes read the shared plan');
my $go_src = read_file(repo_root() . '/lib/JawnOS/Controller/manager_misc3.pm');
like($go_src, qr/sub action_11740\b.*?peer_route_plan.*?routes => \\\@fallback_routes/s,
	'Go builds its routes from the shared plan');

done_testing();
