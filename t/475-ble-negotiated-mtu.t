# tests-for: desktop/jawnos_desktop/ble.py lib/JawnOS/Sco/Reconnect.pm
# covers:    The desktop bridge reports the MTU the peer actually agreed to,
#            not the 512 it asked for. Framing a notify at the request when the
#            ATT link settled at 23 is what silently drops parts; reading
#            BlueZ's GattCharacteristic1.MTU makes status and framing honest,
#            and an older BlueZ without the property keeps the old fallback.
#            Measured on the watch/phone link: the request of 512 is granted,
#            so the phone's bridge reports 512 and BLE audio keeps up.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);

my $ble = read_file("$FindBin::Bin/../desktop/jawnos_desktop/ble.py");

like($ble, qr/def _char_prop\(self, path, name\):/,
	'a characteristic property reader exists');
like($ble, qr/Get\(GATT_CHAR_IFACE, name\)/,
	'and reads the characteristic interface, not Device1');
like($ble, qr/negotiated = int\(self\._char_prop\(notify_char, "MTU"\)\)/,
	'the connected link asks BlueZ for the negotiated MTU');
like($ble, qr/if negotiated >= 23:\s*\n\s*link\.mtu = negotiated/,
	'and frames at that value when the stack reports one');
like($ble, qr/link\.mtu = int\(link\.target\.get\("mtu"\) or DEFAULT_MTU\)/,
	'the request is still the fallback when the property is absent');
like($ble, qr/except \(dbus\.exceptions\.DBusException, TypeError, ValueError\)/,
	'an older BlueZ without MTU does not break the connect');

# A daemon that restores every stored target at startup makes two machines race
# for one peripheral (the T-Deck's homebase is the laptop, but the table also
# remembered it), and each BlueZ Connected change becomes a desktop
# notification. The manager asks for the radios this machine may serve instead.
like($ble, qr/def __init__\(self, port=BRIDGE_PORT, log=None, restore=False\)/,
	'the bridge takes an explicit restore choice, defaulting off');
like($ble, qr/^\s*if self\.restore:\n\s*stored = sorted\(load_targets\(\)\.values\(\)/m,
	'stored targets are restored only when asked');
like($ble, qr/parser\.add_argument\("--restore", action="store_true"/,
	'and a standalone daemon can still opt in');
like($ble, qr/Bridge\(port=args\.port, log=log, restore=args\.restore\)\.run\(\)/,
	'which reaches the bridge');

# The phone's SCO prewarm must not treat a connect that drops at once as stable.
my $reconnect = read_file("$FindBin::Bin/../lib/JawnOS/Sco/Reconnect.pm");
like($reconnect, qr/stable => defined \$args\{'stable'\}/,
	'a successful connect is only stable after a window');
like($reconnect, qr/if \(\$proving\) \{ \$self->\{'flap'\} = 1; \}/,
	'a link that drops inside that window is a flap');
like($reconnect, qr/flap_max => \$args\{'flap_max'\} \|\| 300/,
	'and a flap backs off much longer than a phone that is merely away');

done_testing();
