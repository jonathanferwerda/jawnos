# tests-for: desktop/jawnos_desktop/ble.py desktop/jawnos_desktop/ble_scan.py desktop/tests/test_ble_scan.py
# covers:    the desktop BLE scan's pure bookkeeping - a seed without an RSSI,
#            a live PropertiesChanged reading, the median over a window, and
#            the invalidated-RSSI case - with no radio and no D-Bus

use strict;
use warnings;

use FindBin;
use Test::More;

my $root = "$FindBin::Bin/..";
my $suite = "$root/desktop/tests/test_ble_scan.py";

plan skip_all => 'the desktop BLE bridge is not in this tree'
	unless -f "$root/desktop/jawnos_desktop/ble.py"
		&& -f "$root/desktop/jawnos_desktop/ble_scan.py"
		&& -f $suite;

my $python = `command -v python3 2>/dev/null`;
chomp $python;
plan skip_all => 'python3 is not installed' unless length $python;

my $output = qx{cd "$root" && "$python" -m unittest discover -s desktop/tests -p 'test_ble_scan.py' 2>&1};
my $status = $? >> 8;
is($status, 0, 'the desktop BLE scan RSSI tests pass')
	or diag($output);

done_testing();
