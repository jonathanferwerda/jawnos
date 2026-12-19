# tests-for: lib/JawnOS/Domain/House.pm lib/JawnOS/Domain/Remote.pm lib/JawnOS/Domain/Loader.pm lib/JawnOS/Controller/manager_misc3.pm lib/JawnOS/Controller/manager_misc14.pm lib/JawnOS/Routes/manager_misc14.pm lib/JawnOS/AuthPolicy.pm lib/JawnOS/Manager/Part08.pm lib/JawnOS/Manager/Part36.pm public/js/manager/manager/11_lock_session.js
# covers:    The shared peer route plan: a machine's routes ordered quickest
#            first (VPN/tailnet, same LAN, other literals, names), retagged by
#            cached latency/throughput measurements refreshed at most every ten
#            minutes while pinging, the signed speed probe, and relay-through-a-
#            peer fallback for sync and relays.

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

subs::preload(qw(network_interface_reporter peer_route_plan peer_route_measure
	_peer_route_measure_read _peer_route_measure_write _peer_route_measure_one
	peer_literal_addresses peer_probe_candidates peer_on_our_lan peer_address_rank
	peer_manager_url peer_manager_host peer_port_for remote_relay_routes tailnet_address
	peer_host_is_literal peer_host_is_loopback peer_hop_relays peer_hop_call relay_refused
	db_select remote_machine_lister cache_get cache_set setting_grabber));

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

# --- measurements reorder the plan and are cached for ten minutes ----------
my $speed_state = {};
my $measured = subs::peer_route_measure($peer, {
	now_ms => 1_000_000,
	state => $speed_state,
	measure => sub {
		my ($entry) = @_;
		return { ok => 1, latency_ms => 2, throughput_bps => 50_000_000 }
			if ($entry->{'host'} // '') eq '192.168.1.155';
		return { ok => 1, latency_ms => 12, throughput_bps => 5_000_000 };
	},
});
is($measured->{'due'}, 1, 'a missing speed record is measured');
my $ordered = subs::peer_route_plan($peer, undef, { state => $speed_state, now_ms => 1_000_000 });
is($ordered->[0]->{'host'}, '192.168.1.155', 'the measured faster LAN route moves first');
is($ordered->[0]->{'latency_ms'}, 2, 'carrying its measured latency');
cmp_ok($ordered->[0]->{'score_ms'}, '<', $ordered->[1]->{'score_ms'},
	'and its lower latency-plus-transfer score');
is($ordered->[1]->{'host'}, '100.64.0.3', 'the VPN route follows when it measures slower');
my $not_due = subs::peer_route_measure($peer, {
	now_ms => 1_599_999,
	state => $speed_state,
	measure => sub { die "must not measure inside the window\n" },
});
is($not_due->{'due'}, 0, 'a record inside ten minutes is not measured again');
my $due_again = subs::peer_route_measure($peer, {
	now_ms => 1_600_000,
	state => $speed_state,
	measure => sub { return { ok => 1, latency_ms => 1, throughput_bps => 60_000_000 } },
});
is($due_again->{'due'}, 1, 'and the next pass after ten minutes measures again');
my $fast_vpn_state = { at => 2_000_000, routes => {
	'192.168.1.155:45545' => { ok => 1, latency_ms => 30, throughput_bps => 2_000_000, at => 2_000_000 },
	'100.64.0.3:45545' => { ok => 1, latency_ms => 1, throughput_bps => 40_000_000, at => 2_000_000 },
} };
my $vpn_first = subs::peer_route_plan($peer, undef, { state => $fast_vpn_state, now_ms => 2_000_000 });
is($vpn_first->[0]->{'host'}, '100.64.0.3', 'when VPN measures faster it moves first');

# --- relay-through-a-peer selection and hop call ----------------------------
{
	package FakeHopHeaders;
	sub new { my ($class, $h) = @_; return bless { h => $h || {} }, $class; }
	sub header { my ($s, $k) = @_; return $s->{'h'}->{$k}; }
	package FakeHopRes;
	sub new { my ($class, %a) = @_; return bless \%a, $class; }
	sub headers { return FakeHopHeaders->new($_[0]->{'headers'} || {}); }
	sub is_success { return $_[0]->{'success'} // 1; }
	sub code { return $_[0]->{'code'} // 200; }
	sub body { return $_[0]->{'body'} // ''; }
	package main;
}
my $target_row = { signatorial => 'target-sig', hostname => 'Target', connection => 'active' };
my $relay_rows = [
	$target_row,
	{ signatorial => 'me-sig', hostname => 'Me', connection => 'active' },
	{ signatorial => 'hub-sig', hostname => 'hub', device => 'server', connection => 'active' },
	{ signatorial => 'peer-sig', hostname => 'peer', connection => 'active' },
	{ signatorial => 'old-sig', hostname => 'old', connection => 'inactive' },
];
my @hops;
{
	no warnings qw(redefine once);
	local *subs::signatorial_designer = sub { return 'me-sig' };
	local *subs::remote_machine_lister = sub { return $relay_rows };
	local *subs::setting_grabber = sub { return 'hub-sig' };
	@hops = subs::peer_hop_relays($target_row);
}
is($hops[0]->{'signatorial'}, 'hub-sig', 'the hub/server is the first relay candidate');
is($hops[1]->{'signatorial'}, 'peer-sig', 'another active peer is next');
	ok(!grep({ ($_->{'signatorial'} || '') eq 'target-sig' || ($_->{'signatorial'} || '') eq 'me-sig' } @hops),
	'the target and this machine are not relay candidates');
my @sent;
my ($hop_res, $hop_sig, $hop_base, $hop_fail);
{
	no warnings qw(redefine once);
	local *subs::signatorial_designer = sub { return 'me-sig' };
	local *subs::remote_machine_lister = sub { return $relay_rows };
	local *subs::setting_grabber = sub { return 'hub-sig' };
	local *subs::remote_relay_routes = sub { return ('https://relay.example:45545') };
	($hop_res, $hop_sig, $hop_base, $hop_fail) = subs::peer_hop_call(
		$target_row,
		{ method => 'GET', path => '/manager/sync_rows?table=appointments' },
		{ send => sub {
			my ($url, $payload, $relay, $base) = @_;
			push @sent, { url => $url, payload => $payload, relay => $relay->{'signatorial'} };
			return FakeHopRes->new(headers => { 'X-Jawn-Hop' => 'hub-sig' }, body => 'sealed', success => 1);
		} },
	);
}
ok($hop_res, 'a hop call returns the target response');
is($hop_sig, 'hub-sig', 'naming the relay that carried it');
is($hop_fail, '', 'with no failure');
is($sent[0]->{'url'}, 'https://relay.example:45545/manager/relay/hop?signatorial=me-sig',
	'the hop request goes to the relay with the caller signatorial');
is($sent[0]->{'payload'}->{'target'}, 'target-sig', 'and names the target');
is($sent[0]->{'payload'}->{'path'}, '/manager/sync_rows?table=appointments', 'and the forwarded path');
my $remote_hop = read_file(repo_root() . '/lib/JawnOS/Domain/Remote.pm');
like($remote_hop, qr/sub peer_hop_call\b/, 'the relay hop helper exists');
like($remote_hop, qr/sub peer_hop_relays\b/, 'with relay candidate selection');
like($remote_hop, qr/sub remote_relay_request\b.*?peer_hop_call/s, 'remote relays fall back through a peer');
my $sync_hop = read_file(repo_root() . '/lib/JawnOS/Manager/Part08.pm');
like($sync_hop, qr/sub sync_peer_fetch\b.*?peer_hop_call/s, 'remote sync falls back through a peer');
my $speed_ctl = read_file(repo_root() . '/lib/JawnOS/Controller/manager_misc14.pm');
like($speed_ctl, qr/sub action_48417\b/, 'the signed peer speed action exists');
like($speed_ctl, qr{/manager/peer_speed}, 'using the peer speed path');
like($speed_ctl, qr/sub action_48418\b/, 'the signed relay hop action exists');
like($speed_ctl, qr{relay\/hop}, 'using the relay hop path');
my $routes14 = read_file(repo_root() . '/lib/JawnOS/Routes/manager_misc14.pm');
like($routes14, qr{/manager/peer_speed}, 'the speed route is registered');
like($routes14, qr{/manager/relay/hop}, 'and the relay hop route');
my $part36 = read_file(repo_root() . '/lib/JawnOS/Manager/Part36.pm');
like($part36, qr/peer_route_measure\(\$rm\)/, 'the ping pass starts a measurement when one is due');

# The signed speed endpoint returns a bounded padded block.
require 'JawnOS/Controller/manager_misc14.pm';
{
	package FakeSpeedHeaders;
	sub new { return bless { h => {} }, $_[0]; }
	sub header { my ($s, $k, $v) = @_; $s->{'h'}->{$k} = $v if @_ > 2; return $s->{'h'}->{$k}; }
	package FakeSpeedRes;
	sub new { my $s = bless {}, $_[0]; $s->{'headers'} = FakeSpeedHeaders->new; return $s; }
	sub headers { return $_[0]->{'headers'}; }
	package SpeedProbe;
	sub new { my ($class, $params) = @_; return bless { params => $params || {}, res => FakeSpeedRes->new }, $class; }
	sub param { my ($s, $k) = @_; return $s->{'params'}->{$k} }
	sub res { return $_[0]->{'res'} }
	sub render { my ($s, %o) = @_; $s->{'render'} = \%o; return $s; }
	package main;
}
{
	no warnings qw(redefine once);
	local *Manager::health_allowed = sub { return 1 };
	my $small = SpeedProbe->new({ size => 1 });
	Manager::action_48417($small);
	is(length($small->{'render'}->{'data'}), 16, 'the peer speed route floors the block at 16 bytes');
	my $big = SpeedProbe->new({ size => 999999 });
	Manager::action_48417($big);
	is(length($big->{'render'}->{'data'}), 65536, 'and caps it at 64 KiB');
	is($big->{'render'}->{'content_type'}, 'application/octet-stream', 'as an octet stream');
}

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
