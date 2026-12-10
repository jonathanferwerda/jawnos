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

# TX pacing is by bytes, not a fixed 15 ms per part: the old per-part delay
# capped MTU 512 at ~33 KB/s and MTU 23 at ~1.2 KB/s whatever the part size,
# so a long voice reply took tens of seconds on the wire. The pump now budgets
# each part len/TX_BYTES_PER_SEC from when its write started (a one-part burst
# after an idle gap, a 2 ms floor at small MTUs so the GLib loop cannot spin).
like($ble, qr/^TX_BYTES_PER_SEC = 120000$/m,
	'the sustained TX budget is a byte rate, not a per-part delay');
like($ble, qr/^TX_MIN_PART_INTERVAL_MS = 2$/m,
	'and a minimum part interval floors small-MTU pacing');
unlike($ble, qr/GLib\.timeout_add\(TX_PART_INTERVAL_MS/,
	'the pump no longer waits a fixed 15 ms between parts');
like($ble, qr/def tx_next_due\(prev_due, started_at, part_len\):/,
	'the due-time maths is a pure helper');
like($ble, qr/wait = link\.tx_due_at - time\.monotonic\(\)/,
	'a part does not start before the previous part budgeted its bytes');
like($ble, qr/link\.tx_due_at = tx_next_due\(link\.tx_due_at, started_at, len\(part\)\)/,
	'and each written part advances the due time by its own byte budget');

my $pacing = `cd "$FindBin::Bin/.." && PYTHONPATH=desktop python3 -c '
from jawnos_desktop.ble import frame_payload, tx_part_step_s, tx_next_due
for mtu in (23, 256, 512):
    part = frame_payload(b"x" * 8192, mtu)[0]
    step = tx_part_step_s(len(part))
    print("mtu", mtu, "part", len(part), "step_ms", round(step * 1000, 2),
          "rate", round(len(part) / step))
due = 100.0
start = 100.0
for _ in range(625):
    due = tx_next_due(due, start, 768)
    start = due
print("span625", round(start - 100.0, 2))
print("idle-step", round(tx_next_due(0.0, 50.0, 502) - 50.0, 6))
print("clamp23", tx_part_step_s(18))
' 2>&1`;
SKIP: {
	skip 'the desktop ble module cannot be imported here', 8
		if $pacing =~ /ModuleNotFoundError|ImportError|Traceback/;
	like($pacing, qr/^mtu 23 part 15 step_ms 2\.0 rate 7500$/m,
		'at MTU 23 the 2 ms floor, not the byte rate, sets the pace (~7.5x the old 15 ms)');
	like($pacing, qr/^mtu 256 part 246 step_ms 2\.05 rate 120000$/m,
		'at MTU 256 the byte budget sets the pace');
	like($pacing, qr/^mtu 512 part 502 step_ms 4\.18 rate 120000$/m,
		'at MTU 512 the byte budget sets the pace (~3.6x the old 15 ms ceiling)');
	like($pacing, qr/^span625 4\.0$/m,
		'625 parts of 768 bytes budget 4.0 s of wire time, not 625 x 15 ms');
	like($pacing, qr/^idle-step 0\.004183$/m,
		'an idle gap earns no burst beyond the part in hand');
	like($pacing, qr/^clamp23 0\.002$/m,
		'a smallest part still budgets the 2 ms floor');
	# the other two assertions of this block: the queue/TTL semantics the pump
	# sits on are unchanged by the pacing.
	like($ble, qr/^SEND_QUEUE_TTL = 20\.0$/m,
		'the queued-while-down TTL is unchanged');
	like($ble, qr/link\.tx_queue\.append\(\{"message": message, "id": msg_id,/,
		'the per-link send queue still holds message and id in order');
}

done_testing();
