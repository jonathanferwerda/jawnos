# tests-for: desktop/jawnos_desktop/ble.py desktop/jawnos_desktop/ble_adv.py desktop/tests/test_ble_adv.py
# covers:    The gateway's BLE beacon: the adapter name is the local name, a
#            long name is truncated, the payload is "JG" (never the board's
#            "JW"), and the bridge registers and releases it.

use strict;
use warnings;

use FindBin;
use Test::More;
use File::Slurp qw(read_file);

my $root = "$FindBin::Bin/..";
my $suite = "$root/desktop/tests/test_ble_adv.py";

plan skip_all => 'the desktop BLE bridge is not in this tree'
	unless -f "$root/desktop/jawnos_desktop/ble.py"
		&& -f "$root/desktop/jawnos_desktop/ble_adv.py"
		&& -f $suite;

my $python = `command -v python3 2>/dev/null`;
chomp $python;
plan skip_all => 'python3 is not installed' unless length $python;

my $output = qx{cd "$root" && "$python" -m unittest discover -s desktop/tests -p 'test_ble_adv.py' 2>&1};
my $status = $? >> 8;
is($status, 0, 'the gateway beacon tests pass')
	or diag($output);

my $ble = read_file("$root/desktop/jawnos_desktop/ble.py");
like($ble, qr/RegisterAdvertisement/, 'the bridge registers the beacon');
like($ble, qr/UnregisterAdvertisement/, 'and releases it on shutdown');
like($ble, qr/RegisterAdvertisement\([^;]*reply_handler=/s,
	'the registration is asynchronous, so BlueZ can ask for GetAll while it is in flight');
like($ble, qr/def GetAll\(self, interface\)/, 'GetAll takes the Properties interface argument');
like($ble, qr/def Get\(self, interface, name\)/, 'Get takes the interface and the property name');
like($ble, qr/adapter_name\(/, 'the beacon uses the adapter alias, not the host name');
like($ble, qr/JAWNOS_BLE_GATEWAY/, 'the beacon can be turned off');

done_testing();
