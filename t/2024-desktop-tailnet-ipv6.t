# tests-for: desktop/jawnos_desktop/core.py desktop/jawnos_desktop/qt_panel.py
# covers:    The desktop's tailnet network signature must see an IPv6-only
#            network. The laptop on an IPv6 router had no IPv4 address row, so
#            physical_interfaces() returned empty, the tick returned before it
#            could notice the switch, and a running tunnel stayed pinned to the
#            old route. The signature now carries IPv6 prefixes (not rotating
#            privacy addresses) and both default routes, and the Qt panel - the
#            default panel - runs the same network restart rule the GTK
#            dashboard already ran.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Temp qw(tempdir);
use File::Path qw(make_path);
use File::Slurp qw(read_file write_file);
use RepoSource;

my $root = repo_root();
my $core = read_file("$root/desktop/jawnos_desktop/core.py");
my $qt_panel = read_file("$root/desktop/jawnos_desktop/qt_panel.py");

# --- the source shape -------------------------------------------------------
like($core, qr/\["ip", "-o", "addr", "show", "up", "scope", "global"\]/,
	'the address read is not pinned to IPv4');
unlike($core, qr/\["ip", "-o", "-4"/, 'no IPv4-only address read remains');
like($core, qr/\["ip", "-6", "route", "show", "default"\]/,
	'the IPv6 default route is read too');
like($core, qr/ip_interface\(value\)\.network/,
	'an IPv6 signature is the network prefix, not a rotating address');
like($qt_panel, qr/data\["tail"\] = core\.tailnet_network_tick\(self\._tail\)/,
	'the Qt panel runs the network restart rule on its tick');

my $python = qx{python3 --version 2>/dev/null};

SKIP: {
	skip 'python3 is not installed', 11 unless $python;

	my $dir = tempdir(CLEANUP => 1);
	my $bin = "$dir/bin";
	make_path($bin);
	my $ip = "$bin/ip";
	write_file($ip, <<'SH');
#!/bin/sh
case "$*" in
  *"-6 route show default"*) printf '%s' "$FAKE_IP6_ROUTE" ;;
  *"route show default"*)    printf '%s' "$FAKE_IP_ROUTE" ;;
  *"addr show"*)             printf '%s' "$FAKE_IP_ADDR" ;;
esac
SH
	chmod 0755, $ip;

	my $py = "$dir/probe.py";
	write_file($py, <<'PY');
import os
import sys

os.environ['PATH'] = sys.argv[2] + os.pathsep + os.environ.get('PATH', '')
sys.path.insert(0, sys.argv[1] + '/desktop')
from jawnos_desktop import core

def signature(label, addr, route, route6):
    os.environ['FAKE_IP_ADDR'] = addr
    os.environ['FAKE_IP_ROUTE'] = route
    os.environ['FAKE_IP6_ROUTE'] = route6
    print(label + ':' + '|'.join(core.physical_interfaces()))

signature('v4', '2: wlan0    inet 192.168.1.50/24 brd 192.168.1.255 scope global dynamic wlan0\n',
          'default via 192.168.1.1 dev wlan0 proto dhcp metric 600\n', '')
signature('v6', '2: wlan0    inet6 2001:db8:1:2::abcd/64 scope global temporary dynamic\n',
          '', 'default via fe80::1 dev wlan0 proto ra metric 600 pref medium\n')
signature('v6b', '2: wlan0    inet6 2001:db8:3:4::1234/64 scope global dynamic mngtmpaddr\n',
          '', 'default via fe80::1 dev wlan0 proto ra metric 600 pref medium\n')
signature('dual', '2: eth0    inet 10.20.0.10/24 brd 10.20.0.255 scope global eth0\n'
                  '2: eth0    inet6 2001:db8:5:6::5/64 scope global dynamic\n',
          'default via 10.20.0.1 dev eth0\n',
          'default via fe80::1 dev eth0 proto ra metric 600 pref medium\n')
signature('tunnel', '2: wlan0    inet 192.168.1.50/24 scope global wlan0\n'
                    '3: tailscale0    inet 100.64.0.9/32 scope global tailscale0\n'
                    '3: tailscale0    inet6 fd7a:115c:a1e0::9/128 scope global\n',
          'default via 192.168.1.1 dev wlan0\n', '')

# The restart rule: a second network is noticed, and a running tunnel is
# stopped and started again once the switch settles for more than the brake.
calls = []
seq = iter([('a',), ('b',), ('b',)])
core.physical_interfaces = lambda: next(seq, ('b',))
def fake_tail(args, timeout=25):
    calls.append(' '.join(args))
    return True, 'ok'
core._tailscale = fake_tail
core.time.sleep = lambda seconds: None
clock = [1000.0]
core.time.monotonic = lambda: clock[0]
core._TAILNET_NET.update({'ifaces': None, 'changed_at': 0.0, 'restarted_for': 0.0})
state = {'running': True}
core.tailnet_network_tick(state)
print('tick1:' + ','.join(calls))
core.tailnet_network_tick(state)
print('tick2:' + ','.join(calls))
clock[0] = 1004.0
core.tailnet_network_tick(state)
print('tick3:' + ','.join(calls) + ':' + str(bool(state.get('network_restart'))))
PY

	my $out = qx{FAKE_IP_ADDR= FAKE_IP_ROUTE= FAKE_IP6_ROUTE= python3 "$py" "$root" "$bin" 2>&1};
	is($? >> 8, 0, 'the probe ran');

	like($out, qr/^v4:gateway\|wlan0\|192\.168\.1\.1\|wlan0\|192\.168\.1\.50\/24$/m,
		'an IPv4 network keeps its address and gateway');
	like($out, qr/^v6:gateway\|wlan0\|fe80::1\|wlan0\|2001:db8:1:2::\/64$/m,
		'an IPv6-only network has a non-empty signature');
	like($out, qr/^v6b:gateway\|wlan0\|fe80::1\|wlan0\|2001:db8:3:4::\/64$/m,
		'a different IPv6 prefix is a different network');
	unlike($out, qr/^v6b:.*2001:db8:1:2/,
		'and the temporary address did not leak into the old signature');
	like($out, qr/^dual:eth0\|10\.20\.0\.10\/24\|eth0\|2001:db8:5:6::\/64\|gateway\|eth0\|10\.20\.0\.1\|gateway\|eth0\|fe80::1$/m,
		'a dual-stack network carries both families');
	like($out, qr/^tunnel:gateway\|wlan0\|192\.168\.1\.1\|wlan0\|192\.168\.1\.50\/24$/m,
		'the physical network is still the signature');
	unlike($out, qr/^tunnel:.*tailscale0/,
		'the tunnel coming up is not a network switch');
	like($out, qr/^tick1:$/m, 'the first tick records the network without a restart');
	like($out, qr/^tick2:$/m, 'a changed signature waits out the brake');
	like($out, qr/^tick3:down,up:True$/m,
		'a settled switch stops and starts a running tunnel');
}

done_testing();
