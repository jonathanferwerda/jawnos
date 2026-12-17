# tests-for: lib/JawnOS/Controller/manager_configure.pm lib/JawnOS/Routes/manager_configure.pm
# covers:    the one authenticated door for the native Android capabilities
#           (media, BLE presence, Health Connect, passkeys, NFC, USB, OCR,
#           playback capture, displays, UWB, VoIP, device owner, live updates).
#           The route must exist, the action must refuse an unknown method, and
#           the allowlist must keep naming the verbs apps rely on.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);

my $route = read_file("$FindBin::Bin/../lib/JawnOS/Routes/manager_configure.pm");
like($route, qr{\[99830, 'post', '/manager/configure/device_capability', 'action_99830'\]},
	'the device capability route is registered');

my $controller = read_file("$FindBin::Bin/../lib/JawnOS/Controller/manager_configure.pm");
like($controller, qr/sub action_99830\b/, 'the action exists');
like($controller, qr/method_not_allowed/, 'an unknown method is refused');
like($controller, qr/bridge_unavailable/, 'a missing phone bridge is reported');

for my $method (qw(media.nowplaying media.control ble.presence_status health.read
	auth.passkey_available nfc.hce_status usb.list image.ocr audio.playback_capture
	display.list uwb.status voip.call device.owner_status notification.progress_start
	activity.status)) {
	like($controller, qr/\Q$method\E/, "the allowlist names $method");
}


for my $cue (qw(ble_presence_check activity_check uwb_check)) {
	like($route, qr{/manager/configure/\Q$cue\E}, "the $cue cue route is registered");
}
like($controller, qr/sub action_99831\b/, 'the BLE presence cue action exists');
like($controller, qr/sub action_99832\b/, 'the activity cue action exists');
like($controller, qr/sub action_99833\b/, 'the UWB cue action exists');

done_testing();
