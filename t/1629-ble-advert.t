# tests-for: desktop/jawnos_desktop/ble.py desktop/tests/test_ble_beacon.py
# covers:    The gateway's BLE beacon is a managed bluetoothctl child: it is
#            started with "advertise on", turned off on shutdown, can be
#            disabled by the environment, and is restarted if it exits.

use strict;
use warnings;

use FindBin;
use Test::More;
use File::Slurp qw(read_file);

my $root = "$FindBin::Bin/..";
my $suite = "$root/desktop/tests/test_ble_beacon.py";

plan skip_all => 'the desktop BLE bridge is not in this tree'
	unless -f "$root/desktop/jawnos_desktop/ble.py" && -f $suite;

my $python = `command -v python3 2>/dev/null`;
chomp $python;
plan skip_all => 'python3 is not installed' unless length $python;

my $output = qx{cd "$root" && "$python" -m unittest discover -s desktop/tests -p 'test_ble_beacon.py' 2>&1};
my $status = $? >> 8;
is($status, 0, 'the gateway beacon tests pass')
	or diag($output);

my $ble = read_file("$root/desktop/jawnos_desktop/ble.py");
like($ble, qr/\["bluetoothctl"\]/, 'the beacon runs bluetoothctl');
like($ble, qr/advertise on/, 'and asks it to advertise');
like($ble, qr/advertise off/, 'and turns it off on shutdown');
like($ble, qr/JAWNOS_BLE_GATEWAY/, 'the beacon can be turned off');

done_testing();
