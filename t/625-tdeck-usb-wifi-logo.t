# tests-for: jt/jt_03_setup.ino jt/jt_05_loop.ino
# covers:    The T-Deck boot logo is drawn through TFT_eSPI's byte-swap path
#           (the header is native RGB565, the panel wants big-endian bytes), and
#           a deck whose config was cleared can be provisioned over the USB
#           console with JAWNWIFI <ssid>|<password>, which sets the station
#           credentials and asks loop() to join and save them.

use strict;
use warnings;
use Test::More;
use File::Slurp qw(read_file);

my $setup = read_file('jt/jt_03_setup.ino');
my $loop  = read_file('jt/jt_05_loop.ino');

like($setup, qr/tft\.setSwapBytes\(true\);/, 'the boot logo asks TFT_eSPI to swap bytes');
like($setup, qr/tft\.setSwapBytes\(true\);\s*tft\.pushImage\([^;]*boot_logo\);\s*tft\.setSwapBytes\(false\);/s,
	'the swap is set only around the logo push and reset afterwards');
like($setup, qr/pushImage\([^;]*BOOT_LOGO_W[^;]*BOOT_LOGO_H[^;]*boot_logo\)/,
	'the logo still uses the boot_logo header');

like($loop, qr/hostLine\.startsWith\("JAWNWIFI "\)/, 'the USB console accepts JAWNWIFI');
like($loop, qr/indexOf\([^)]*\|[^)]*\)/, 'the SSID and password are split on the pipe');
like($loop, qr/wifi_join_requested = true;/, 'the command asks loop() to join');
like($loop, qr/wifi_save_pending = true;/, 'and saves the credentials once the join lands');

done_testing();
