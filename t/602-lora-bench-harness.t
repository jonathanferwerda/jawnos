# tests-for: jt/jt_18_lora_bench.ino jw/jw_17_lora_bench.ino jt/jt_05_loop.ino jw/jw_13_serial_lowpower.ino jt/jt_01_globals_ble_house.ino jw/jw_01_globals.ino jt/jt_06_ui_lora_keypad.ino jw/jw_06_net_face.ino jt/jt_13_config_files.ino jw/jw_15_config_files.ino jw/boards/twatchs3.json
# covers:    A console harness for the raw LoRa link, the same commands on the
#            deck and the watch: INFO, RX/TX on|off, CFG sf/bw/freq/pwr, and a
#            bounded PING run that reports time-on-air and duty. The payload is
#            JSON so it crosses the ordinary receive path without being filed as
#            chat, every heard packet is counted where RSSI/SNR are read, and one
#            packet is in flight at a time. Also pins the boot-hang fix: a damaged
#            FAT reports a size its cluster chain cannot deliver, so readFile()
#            is bounded and stops on a read error instead of spinning for ever.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);
use RepoSource;

my $root = repo_root();
my $jt_bench  = read_file("$root/jt/jt_18_lora_bench.ino");
my $jw_bench  = read_file("$root/jw/jw_17_lora_bench.ino");
my $jt_loop   = read_file("$root/jt/jt_05_loop.ino");
my $jw_serial = read_file("$root/jw/jw_13_serial_lowpower.ino");
my $jt_glob   = read_file("$root/jt/jt_01_globals_ble_house.ino");
my $jw_glob   = read_file("$root/jw/jw_01_globals.ino");
my $jt_read   = read_file("$root/jt/jt_06_ui_lora_keypad.ino");
my $jw_read   = read_file("$root/jw/jw_06_net_face.ino");
my $jt_config = read_file("$root/jt/jt_13_config_files.ino");
my $jw_config = read_file("$root/jw/jw_15_config_files.ino");

# --- both consoles dispatch the harness --------------------------------------
like($jt_loop, qr/hostLine\.startsWith\("JAWNLORA"\)/, 'the deck console has a JAWNLORA verb');
like($jt_loop, qr/loraBenchCommand\(hostLine\.substring\(8\)\);/, 'and hands it the rest of the line');
like($jw_serial, qr/line\.startsWith\("lora "\)/, 'the watch console has a lora verb');
like($jw_serial, qr/loraBenchCommand\(line\.length\(\) > 4/, 'and hands it the rest of the line');
like($jw_serial, qr/buttonMillis = millis\(\);\s*\n\s*pmuIrq = true;/, 'a console lora command leaves the doze beat');

# The watch's flash hangs the ROM loader in QIO on a full USB write (ets_loader),
# so the board asks for DIO. OTA writes only the app and is unaffected.
my $jw_board = read_file("$root/jw/boards/twatchs3.json");
like($jw_board, qr/"flash_mode":\s*"dio"/, 'the watch board builds for DIO flash');
unlike($jw_board, qr/"flash_mode":\s*"qio"/, 'and not QIO');

# --- the run advances from the loop, beside the radio service ----------------
like($jt_loop, qr/loraService\(\);\s*\n\s*loraBenchTick\(\);/, 'the deck advances a run in loop()');
like(read_file("$root/jw/jw_04_loop.ino"),
	qr/loraService\(\);\s*\n\s*loraBenchTick\(\);/, 'the watch advances a run in loop()');
like($jt_glob, qr/void loraBenchTick\(\);/, 'the deck declares the tick before the loop uses it');
like($jw_glob, qr/void loraBenchTick\(\);/, 'and so does the watch');

# --- receive counting sits where the signal figures are read ------------------
like($jt_read, qr/lora_last_snr = radio\.getSNR\(\);\s*\n\s*loraBenchRx\(/, 'the deck counts a packet at its SNR read');
like($jw_read, qr/lora_last_snr = radio\.getSNR\(\);[\s\S]{0,300}?loraBenchRx\(/, 'the watch counts one at its SNR read');
like($jt_bench, qr/void loraBenchRx\(unsigned len, float rssi, float snr\)/, 'the counter is defined');
like($jt_bench, qr/rssi < loraRxMinRssi/, 'it keeps the weakest RSSI');
like($jt_bench, qr/snr > loraRxMaxSnr/, 'and the best SNR');

# --- one packet in flight, and the airtime is accounted ----------------------
like($jt_bench, qr/if \(loraTxPending \|\| loraPendingPayload\.length\(\)\) \{ return; \}/,
	'the deck waits for the previous frame');
like($jw_bench, qr/if \(loraTxPending \|\| loraPendingPayload\.length\(\)\) \{ return; \}/,
	'the watch waits for the previous frame');
like($jt_bench, qr/radio\.getTimeOnAir\(body\.length\(\)\)/, 'the time on air is read from the modem');
like($jw_bench, qr/radio\.getTimeOnAir\(body\.length\(\)\)/, 'on the watch too');
like($jt_bench, qr/getTimeOnAir\(body\.length\(\)\) \/ 1000/, 'in microseconds, reported as ms');
like($jw_bench, qr/getTimeOnAir\(body\.length\(\)\) \/ 1000/, 'and divided the same way');
like($jt_bench, qr/loraPingAir \+= air_ms;/, 'the deck sums the airtime for the duty figure');
like($jt_bench, qr/bool queued = loraQueuePayload\(body\);/, 'the deck takes the queue\'s result');
like($jw_bench, qr/bool queued = loraSend\(body\);/, 'the watch takes the send helper\'s result');
like($jt_bench, qr/if \(!queued\) \{ loraPingRefused\+\+; \}/, 'a refused frame is counted as refused');
like($jw_bench, qr/if \(!queued\) \{ loraPingRefused\+\+; \}/, 'on both');
like($jt_bench, qr/%u sent, %u refused/, 'and the summary reports both');

# --- a long chat can be exercised without a keyboard -------------------------
like($jt_bench, qr/verb == "LONG"/, 'the deck console takes a LONG verb');
like($jw_bench, qr/verb == "LONG"/, 'and the watch does too');
like($jt_bench, qr/loraChatBroadcast\("lora-bench"/, 'which goes through the real broadcast entry');
like($jw_bench, qr/loraChatBroadcast\("lora-bench"/, 'on both');
like($jt_bench, qr/loraChatBroadcaster = true;/, 'and turns the broadcaster on for the run');
like($jt_bench, qr/static unsigned loraBenchLong = 600;/, 'the long body has its own size knob');
like($jt_bench, qr/unsigned want = loraBenchLong;/, 'which the LONG verb uses');
unlike($jt_bench, qr/unsigned want = loraPingSize;/, 'not the 240-capped ping size');
like($jt_bench, qr/% of the window/, 'and reports it as a percentage of the run');
like($jw_bench, qr/loraSend\(body\);/, 'the watch sends through the one helper');
unlike($jw_bench, qr/radio\.startTransmit/, 'never by a second transmit call');
unlike($jt_bench, qr/radio\.startTransmit/, 'and the deck goes through its queue');

# --- the payload crosses the receive path without being filed ----------------
like($jt_bench, qr/\{\\"p\\":/, 'the payload is numbered JSON');
like($jw_bench, qr/\{\\"p\\":/, 'on both');
like($jt_bench, qr/loraPingSize = \(n > 0 && n <= 240\)/, 'the size is clamped to the chat frame limit');
like($jw_bench, qr/loraPingSize = \(n > 0 && n <= 240\)/, 'on both');

# --- CFG sets the four channel values and asks for a re-apply ----------------
for my $key (qw(SF BW FREQ PWR)) {
	like($jt_bench, qr/k == "$key"/, "the deck takes $key");
	like($jw_bench, qr/k == "$key"/, "the watch takes $key");
}
my $jt_applies = () = $jt_bench =~ /loraApplyRequested = true;/g;
my $jw_applies = () = $jw_bench =~ /loraApplyRequested = true;/g;
cmp_ok($jt_applies, '>=', 4, 'the deck asks the modem to come up on each value');
cmp_ok($jw_applies, '>=', 4, 'and the watch');

# --- RX is armed without stepping on a transmit ------------------------------
like($jt_bench, qr/!loraTxPending && !loraPendingPayload\.length\(\)/, 'the deck will not arm receive mid-frame');
like($jw_bench, qr/!loraTxPending\) \{\s*\n\s*radio_follow_receive\(true\);/, 'the watch goes through its receive helper');

# --- a damaged FAT cannot hang the boot --------------------------------------
for my $pair (
	['deck',  $jt_config, qr/returner\.length\(\) < 65536/],
	['watch', $jw_config, qr/returner\.length\(\) < 65536/],
) {
	my ($who, $src, $re) = @$pair;
	like($src, $re, "$who: readFile is bounded");
	like($src, qr/if \(c < 0\) \{ break; \}/, "$who: a read error ends the loop");
	unlike($src, qr/while \(file\.available\(\)\) \{/, "$who: no unbounded available() loop");
	like($src, qr/stopped at %u bytes/, "$who: a truncated read is logged, not silent");
}

done_testing();
