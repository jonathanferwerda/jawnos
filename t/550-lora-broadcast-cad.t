# tests-for: lib/JawnOS/Controller/mail_ws.pm jw/jw_01_globals.ino jw/jw_04_loop.ino jw/jw_06_net_face.ino
# covers:    The house sends one Chat broadcast, not R copies: the raw LoRa
#            fan-out sits after the remote-machine loop and picks a single
#            reachable device (teletype/deck, then watch, then microcontroller),
#            so only one frame goes on the air. The watch's own transmit now
#            listens first - CAD, a one-slot jittered retry dropped after four
#            tries - before the asynchronous transmit it already had.

use strict;
use warnings;
no warnings 'once';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);
use RepoSource;

my $root       = repo_root();
my $mailws     = read_file("$root/lib/JawnOS/Controller/mail_ws.pm");
my $jw_globals = read_file("$root/jw/jw_01_globals.ino");
my $jw_loop    = read_file("$root/jw/jw_04_loop.ino");
my $jw_net     = read_file("$root/jw/jw_06_net_face.ino");

# The index of the brace that closes the block opened at $open, or -1.
sub matching_brace {
	my ($text, $open) = @_;
	my $depth = 0;
	for (my $i = $open; $i < length $text; $i++) {
		my $ch = substr($text, $i, 1);
		$depth++ if $ch eq '{';
		$depth-- if $ch eq '}';
		return $i if $depth == 0 && $i >= $open;
	}
	return -1;
}

# --- 1. the fan-out is hoisted out of the remote-machine loop ----------------
my $loop_at = index($mailws, 'foreach my $rm ( @{$remote_machines} ) {');
ok($loop_at >= 0, 'the remote-machine loop is still there');
my $body_open  = index($mailws, '{', index($mailws, ')', $loop_at));
my $loop_close = matching_brace($mailws, $body_open);
ok($loop_close > $body_open, 'the remote-machine loop closes where expected');

my $toggle_at = index($mailws, "setting_grabber({ app => 'mail', setting => 'lora_toggle' })");
ok($toggle_at > $loop_close,
	'the mail lora_toggle fan-out runs after the remote-machine loop, once per message');

my $toggles = () = $mailws =~ /setting_grabber\(\{ app => 'mail', setting => 'lora_toggle' \}\)/g;
is($toggles, 1, 'there is exactly one mail lora_toggle fan-out');

my $lister_at = index($mailws, "device_lister(&subs::rightNow(), \$device_type, undef, 'all')");
ok($lister_at > $loop_close, 'the device_lister selection is outside the remote-machine loop');

# --- 2. one broadcaster, tried deck -> watch -> microcontroller -------------
like($mailws, qr/qw\/teletype watch microcontroller\//,
	'the candidate order prefers teletype, then watch, then microcontroller');
like($mailws, qr/\$broadcaster = \$device;\s*\n\s*last;/,
	'the first reachable device becomes the broadcaster and the search stops');
like($mailws, qr/last if \$broadcaster;/, 'the device-type search stops once one answers');
my $lora_posts = () = $mailws =~ /name => 'lora embedded sender'/g;
is($lora_posts, 1, 'there is a single lora post, not one per device');
unlike($mailws, qr/qw\/watch teletype microcontroller\//,
	'the old per-device order (watch before teletype) is gone');

# --- 3. the watch listens before it talks -----------------------------------
like($jw_net, qr/int16_t cad = radio\.scanChannel\(\);/, 'the watch scans the channel first');
like($jw_net, qr/if \(cad == RADIOLIB_LORA_DETECTED\)/, 'a busy channel is detected');
like($jw_net, qr/loraPendingPayload = payload;/, 'a busy channel holds the payload for a retry');
like($jw_net, qr/if \(loraPendingTries <= 4\)/, 'the retry is bounded to four tries');
like($jw_net, qr/channel busy, dropped after %u tries/, 'a fifth try drops the payload');
like($jw_net, qr/millis\(\) \+ 80 \+ \(esp_random\(\) % 120\)/, 'the retry waits a jittered 80-200ms');
like($jw_net, qr/radio\.scanChannel\(\);.{0,300}?operationDone = false;/s,
	'the CAD DIO1 is cleared, not mistaken for a packet');
like($jw_net, qr/if \(cad != RADIOLIB_CHANNEL_FREE\)/, 'a failed scan still sends');

# loraSend refuses a second send while one is in flight or pending
like($jw_net, qr/a transmit is already in flight/, 'a second send during a transmit is refused');
like($jw_net, qr/a retry is already pending/, 'a second send during a retry is refused');

# loraService re-enters the CAD path for a pending payload
like($jw_net, qr/if \(loraPendingPayload\.length\(\) && millis\(\) >= loraPendingAt\)/,
	'the service retries a pending payload when its time comes');
like($jw_net, qr/String pending = loraPendingPayload;\s*\n\s*loraQueuePayload\(pending\);/,
	'and re-enters the same CAD/transmit helper');

# the pending fields live in the globals
like($jw_globals, qr/static String\s+loraPendingPayload/, 'the pending payload has a global');
like($jw_globals, qr/static uint32_t loraPendingAt/, 'so does its retry time');
like($jw_globals, qr/static uint8_t\s+loraPendingTries/, 'and the try count');

# loraApply drops a stale pending retry
like($jw_net, qr/loraPendingPayload = "";\s*\n\s*loraPendingAt = 0;\s*\n\s*loraPendingTries = 0;/,
	'loraApply clears the pending retry on a re-apply');

# the existing TX-done handling and timeout are intact
like($jw_net, qr/if \(operationDone && loraTxPending\)/, 'the DIO1-done path still finishes a transmit');
like($jw_net, qr/millis\(\) - loraTxAt > 5000/, 'the 5 s transmit timeout stays');

# the loop still services the radio every pass
like($jw_loop, qr/loraService\(\);/, 'the loop still calls loraService each pass');

done_testing();
