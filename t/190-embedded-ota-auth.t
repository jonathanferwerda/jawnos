# tests-for: lib/JawnOS/Controller/manager_embedded.pm lib/JawnOS/Domain/Firmware.pm jp/alarmclock/alarmclock_02_ble_handlers_wifi_setup.ino jp/alarmclock/alarmclock_03_loop_house_inputs_jobs.ino
# covers:    The Pico's raw OTA upload never parses query arguments, so the
#            manager sends the device authorization as a header the board
#            collects, and the board falls back to the query copy for an older
#            manager. The uploaded image is padded to a 4 KB page (the OTA shim
#            programs whole pages) and is left in LittleFS for the shim to read
#            after the reboot instead of being removed before it. The ESP32
#            route reads the newest token for the chip (not this machine's
#            device-class row) and dials the board's own port, so a non-homebase
#            like the table can update the watch without a stale token or :80.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);
use RepoSource;

my $root = repo_root();
my $controller = read_file("$root/lib/JawnOS/Controller/manager_embedded.pm");
my $firmware   = read_file("$root/lib/JawnOS/Domain/Firmware.pm");
my $handlers   = read_file("$root/jp/alarmclock/alarmclock_02_ble_handlers_wifi_setup.ino");
my $loop       = read_file("$root/jp/alarmclock/alarmclock_03_loop_house_inputs_jobs.ino");

# --- the manager names the authorization in a header ------------------------

my ($ota) = $controller =~ /(sub action_43561 \{.*?\n\})/s;
ok($ota, 'the pico OTA route is still one action');
like($ota, qr/&subs::firmware_push\(/, 'the route sends through the one push path');
# The header and the streamed body moved into firmware_push, so the panel button
# and the auto-OTA sweep cannot drift into sending an image differently.
my ($push) = $firmware =~ /(sub firmware_push\(.*?\n\})/s;
ok($push, 'firmware_push is still one function');
like($push, qr/read_file\(\s*\$file\s*,\s*binmode\s*=>\s*':raw'\s*\)/,
	'the upload reads the staged image as bytes');
like($push, qr/post\([^{;]*\{[^}]*authorization\s*=>\s*\$auth[^}]*\}[^;]*\$image\s*\)/s,
	'and sends it as the body with the authorization header');
unlike($push, qr/add_generator/,
	'no streaming generator can change shape on a failed-connect retry');
like($push, qr/total_size='\s*\.\s*length\(\s*\$image\s*\)/,
	'the query names the body length');
like($push, qr/eval \{ \$ua->post\(/,
	'a board that closes the connection is caught instead of a 500');
like($push, qr/closed the connection/,
	'and the push says the board closed it');

# --- the board reads that header --------------------------------------------

my ($upload) = $loop =~ /(void handleCreateProcess\(\)\s*\{.*?\n\})/s;
ok($upload, 'handleCreateProcess is still one function');
my $feeds = () = $upload =~ /rp2040\.wdt_reset\(\)/g;
ok($feeds >= 3, "the upload feeds the 45 s watchdog through a long image ($feeds feeds)");
like($upload, qr/server\.header\(\s*"authorization"\s*\)/,
	'the board reads the authorization from a collected header');
like($upload, qr/server\.arg\(\s*"authorization"\s*\)/,
	'and falls back to the query copy for an older manager');

# A collected header has to be registered before the server handles the upload.
like($handlers, qr/collectHeaders\(\s*"authorization"\s*\)/,
	'the authorization header is collected in setup');
my $collect_at = index($handlers, 'collectHeaders');
my $upload_at  = index($handlers, 'server.on(UriRegex("/upload/');
ok($collect_at >= 0 && $upload_at > $collect_at,
	'the header is collected before the upload route is registered');

# --- the image is page-aligned and survives the reboot ----------------------

my $end_at = index($upload, 'raw.status == RAW_END');
ok($end_at >= 0, 'the upload still finishes on RAW_END');
my $end = $end_at >= 0 ? substr($upload, $end_at) : '';
like($end, qr/4096/, 'the image is padded to the OTA shim page size');
like($end, qr/0xFF/, 'with erased-flash bytes, not zeroes');
unlike($end, qr/LittleFS\.end\(\)/, 'the filesystem is not unmounted before the reboot');
# A failed staging removes its partial file (that is how the space comes
# back), but a successful one must survive until the shim has read it.
my $commit_at = index($end, 'picoOTA.commit()');
my $success = $commit_at >= 0 ? substr($end, $commit_at) : '';
unlike($success, qr/LittleFS\.remove\(/, 'the successful image survives until the shim reads it');
like($end, qr/picoOTA\.commit\(\)/, 'the OTA command is still committed');
like($end, qr/rebooting\s*=\s*1/, 'and the board still reboots');

# --- the ESP32 board route: newest token, board port, no 500 --------------
my ($wifi_ota) = $controller =~ /(sub action_43620 \{.*?\n\})/s;
ok($wifi_ota, 'the ESP32 OTA route is still one action');
like($wifi_ota, qr/&subs::embedded_operator_door\(\$edt, \$chip_id\)/,
	'it reads the newest token for the chip, not this machine\'s class row');
unlike($wifi_ota, qr/setting_grabber\([^)]*device\s*=>\s*\$device/s,
	'no device-class grabber can send a stale token');
like($wifi_ota, qr/\$ENV\{'PORT_BOARD'\}\s*\|\|\s*3000/,
	'it dials the board\'s own port (3000), not :80');
like($wifi_ota, qr/eval \{\s*\$ua->post\(/s,
	'a refused board is caught instead of a 500');
like($wifi_ota, qr/the board did not answer/,
	'and the result names the failure');

done_testing();
