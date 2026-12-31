#!/usr/bin/perl
# tests-for: lib/JawnOS/Domain/Ble2.pm lib/JawnOS/Domain/Loader.pm lib/JawnOS/Domain/Network.pm lib/JawnOS/Domain/Device.pm scripts/jawn-bt
# covers:    The BLE bridge listener used to restart every 30 s forever when the
#           companion refused the token (an old jawn-bt, or ~/.jawn/ble.token
#           unreadable), flooding manager.log with "Starting BLE bridge listener"
#           and the refusal line. ble_listener_retry_delay keeps the ordinary
#           30 s retry for a healthy run or the first quick close and backs off
#           to a long bounded interval on a streak, logging the diagnosis once.
#           Also pins that the p2p network/device poll path stays warning-free
#           for an interface with no address ("unknown" CIDR) and a neighbour
#           row with no ip.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use JawnOSTest;

my $root = root();

subs::preload($_) for qw(network_groups ip_sort_key subnet_cidr neighbour_own_ip ble_listener_retry_delay);

ok(subs::provides('ble_listener_retry_delay'), 'the domain loader maps ble_listener_retry_delay');
require JawnOS::Domain::Ble2;
ok(defined &subs::ble_listener_retry_delay, 'Domain::Ble2 defines ble_listener_retry_delay');

# ---- restart backoff -------------------------------------------------------
is_deeply([ subs::ble_listener_retry_delay(600, 0) ], [ 30, 0 ],
	'a listener that ran a while before closing retries in 30 s');
is_deeply([ subs::ble_listener_retry_delay(600, 5) ], [ 30, 0 ],
	'a long healthy run resets a failure streak');
is_deeply([ subs::ble_listener_retry_delay(5, 1) ], [ 30, 0 ],
	'the first quick close keeps the ordinary 30 s retry');
is_deeply([ subs::ble_listener_retry_delay(5, 2) ], [ 300, 1 ],
	'a persistent refusal backs off and asks to log once');
is_deeply([ subs::ble_listener_retry_delay(5, 3) ], [ 600, 1 ],
	'and the backoff grows with the streak');
is_deeply([ subs::ble_listener_retry_delay(5, 99) ], [ 1800, 1 ],
	'but stays bounded at 30 minutes');

# the close handler routes its retry through the helper (no unconditional 30 s)
open(my $bfh, '<', "$root/lib/JawnOS/Domain/Ble2.pm") or die $!;
my $ble = do { local $/; <$bfh> };
close $bfh;
like($ble, qr/ble_listener_retry_delay\(\$uptime/, 'the close handler computes the retry delay');
like($ble, qr/timer\(\$delay => sub \{ &ble_listener_start\(\); \}/, 'the close handler schedules the computed delay');
unlike($ble, qr/on\(close => sub \{.*?timer\(30 =>/s, 'the close handler no longer hard-codes a 30 s retry');

# ---- the p2p/device poll path stays warning-free ---------------------------
{
	my @w;
	local $SIG{__WARN__} = sub { push @w, $_[0] };
	my $groups = subs::network_groups([
		{ uuid => 'm1', hostname => 'phoney', address => {
			eth0 => { ip => '192.168.1.5', netmask => '255.255.255.0', neigh => [ { ip => '192.168.1.9' } ] },
			wlan0 => { neigh => [ { ip => '192.168.1.10' } ] },
		} },
	]);
	is(scalar @{$groups}, 2, 'network_groups keeps a neighbour row from an address-less iface');
	ok(!grep({ /isn't numeric in sprintf/ } @w), 'no unknown-CIDR sprintf warning: ' . join(' || ', @w));
}
{
	my @w;
	local $SIG{__WARN__} = sub { push @w, $_[0] };
	is(subs::neighbour_own_ip({ eth0 => { ip => '192.168.1.5' } }, {}), '', 'an ip-less neighbour is not this machine');
	is(subs::neighbour_own_ip({ eth0 => { ip => '192.168.1.5' } }, { ip => '192.168.1.5' }), '192.168.1.5', 'a matching address is this machine');
	ok(!grep({ /uninitialized value in string eq/ } @w), 'no undef string-eq warning: ' . join(' || ', @w));
}

done_testing();
