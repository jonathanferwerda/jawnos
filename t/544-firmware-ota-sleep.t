# tests-for: jw/jw_03_setup.ino jt/jt_02_lorawan_radio_gps.ino
# covers:    The board's WebServer reads an OTA upload one byte at a time and
#            gives up after its 5 s client timeout. With the default WiFi modem
#            sleep the radio stopped draining the socket long enough to abort
#            every image larger than the socket buffer, so an OTA never landed.
#            Both the watch and the deck quietly disable modem sleep for the
#            duration of the transfer and restore the mode they had afterwards,
#            on a finished image and on an aborted one.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);
use RepoSource;

my $root  = repo_root();
my $watch = read_file("$root/jw/jw_03_setup.ino");
my $deck  = read_file("$root/jt/jt_02_lorawan_radio_gps.ino");

for my $case ([ 'watch', $watch ], [ 'deck', $deck ]) {
	my ($name, $src) = @{$case};

	like($src, qr/static wifi_ps_type_t ota_saved_ps = WIFI_PS_MIN_MODEM;/,
		"$name remembers a power-save mode to restore");
	like($src, qr/static void ota_sleep_restore\(\)/,
		"$name has one restore helper");
	like($src, qr/if \(ota_ps_quiet\) \{\s*\n\s*ota_ps_quiet = false;\s*\n\s*WiFi\.setSleep\(ota_saved_ps\);/,
		"$name puts the saved mode back, once");
	like($src, qr/ota_saved_ps = WiFi\.getSleep\(\);/,
		"$name reads the mode it is in before touching it");
	like($src, qr/WiFi\.setSleep\(WIFI_PS_NONE\);/,
		"$name keeps the radio awake for the transfer");
	like($src, qr/UPLOAD_FILE_END[\s\S]{0,400}?ota_sleep_restore\(\);/,
		"$name restores after a finished image");
	like($src, qr/else if \(upload\.status == UPLOAD_FILE_ABORTED\) \{\s*\n\s*ota_sleep_restore\(\);/,
		"$name restores after an aborted one");

	# The sleep has to be quieted before the first body byte is read: the
	# START callback runs, then the WebServer starts pulling the file.
	my $quiet = index($src, 'WiFi.setSleep(WIFI_PS_NONE);');
	my $begin = index($src, 'Update.begin(UPDATE_SIZE_UNKNOWN)');
	ok($quiet > 0 && $begin > 0 && $quiet < $begin,
		"$name quiets sleep before starting the write");

	# The auth refusal must not leave the radio quiet for ever.
	my ($refusal) = $src =~ /(if \(authorization\.length\(\) == 0 \|\| rauth != authorization\) \{.*?\n    \})/s;
	ok($refusal && $refusal !~ /WiFi\.setSleep\(WIFI_PS_NONE\)/,
		"$name leaves an unauthorized request's sleep mode alone");
}

done_testing();
