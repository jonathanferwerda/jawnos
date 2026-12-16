# tests-for: jw/jw_01_globals.ino jw/jw_03_setup.ino jw/jw_04_loop.ino jw/jw_05_loop2.ino jw/jw_06_net_face.ino jw/jw_11_configure.ino jw/jw_14_settings.ino jw/jw_15_config_files.ino
# covers:    The watch's raw LoRa path stops aborting its own transmits. A
#            startTransmit() is asynchronous, so the old "transmit then
#            startReceive()" sequence killed every frame; one loraSend/loraService
#            pair now owns the radio, finishes a transmit on DIO1 (with a 5 s
#            timeout), captures RSSI/SNR, files a mesh copy once by its id, and
#            shows the channel and last signal on the Radio tab. The channel and
#            power come from Now Me and config.json instead of a hardcoded 433,
#            and setup no longer parks in a while(true) when the radio is absent.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);
use RepoSource;

my $root = repo_root();
my $jw_globals = read_file("$root/jw/jw_01_globals.ino");
my $jw_setup   = read_file("$root/jw/jw_03_setup.ino");
my $jw_loop    = read_file("$root/jw/jw_04_loop.ino");
my $jw_loop2   = read_file("$root/jw/jw_05_loop2.ino");
my $jw_net     = read_file("$root/jw/jw_06_net_face.ino");
my $jw_doze    = read_file("$root/jw/jw_11_configure.ino");
my $jw_save    = read_file("$root/jw/jw_14_settings.ino");
my $jw_config  = read_file("$root/jw/jw_15_config_files.ino");

# --- the settings live in globals and are persisted --------------------------
like($jw_globals, qr/float\s+lora_frequency = 433\.0;/, 'the channel has a global with a default');
like($jw_globals, qr/uint8_t\s+lora_spreading_factor = 9;/, 'and a spreading factor');
like($jw_globals, qr/static bool\s+hasRadio = true;/, 'hasRadio gates every radio path');
like($jw_globals, qr/static bool\s+loraTxPending = false;/, 'the pending-transmit flag is global');
like($jw_globals, qr/static uint32_t lora_msg_counter = 0;/, 'broadcasts get a counter');
like($jw_globals, qr/static String\s+lora_seen_ids\[8\];/, 'and a ring of seen ids');
like($jw_globals, qr/lv_obj_t \*lora_signal_label = nullptr;/, 'the Radio tab label starts null');

like($jw_save, qr/conf\["lora_frequency"\] = String\(lora_frequency, 3\);/, 'configSave writes the channel');
like($jw_save, qr/conf\["lora_spreading_factor"\] = String\(\(unsigned\)lora_spreading_factor\);/, 'and the SF');
like($jw_save, qr/conf\["lora_bandwidth"\] = String\(lora_bandwidth, 1\);/, 'and the bandwidth');
like($jw_save, qr/conf\["lora_tx_power"\] = String\(\(int\)lora_tx_power\);/, 'and the power');
like($jw_save, qr/lora_frequency = 433\.0;/, 'configDefaults resets the channel');
like($jw_save, qr/lora_spreading_factor = 9;/, 'and the SF');
like($jw_config, qr/conf\["lora_frequency"\]/, 'configRestore reads the channel');
like($jw_config, qr/loraApplyRequested = true;/, 'and asks the radio to come up on it');

# --- setup brings the radio up with the saved values, not a hardcoded 433 -----
like($jw_setup, qr/loraApply\(\);/, 'setup brings the modem up through loraApply');
unlike($jw_setup, qr/radio\.begin\(433\)/, 'the hardcoded 433 begin is gone');
unlike($jw_setup, qr/radio\.setOutputPower\(22\)/, 'the pre-begin output power is gone');
unlike($jw_setup, qr/while \(true\);/, 'a failed bring-up no longer freezes the watch');
my $restore_at = index($jw_setup, 'configRestore();');
my $apply_at   = index($jw_setup, 'loraApply();');
ok($restore_at >= 0 && $apply_at > $restore_at,
	'the saved channel is loaded before the modem comes up');

# --- one helper owns the transmit; nothing aborts it with startReceive --------
like($jw_net, qr/static bool loraSend\(const String &payload\) \{/, 'one send helper exists');
my ($send) = $jw_net =~ /(static bool loraSend\(.*?\n\})/s;
my ($queue) = $jw_net =~ /(static bool loraQueuePayload\(.*?\n\})/s;
ok($send && $queue, 'the send and listen-before-talk helpers were found');
like($queue, qr/radio\.startTransmit\(out\);/, 'the queue owns the only active transmit');
like($queue, qr/loraTxPending = true;\s*\n\s*loraTxAt = millis\(\);/, 'it marks the transmit pending and timed');
like($send, qr/payload\.length\(\) > 240/, 'and refuses a payload too big for one frame');
like($send, qr/if \(!hasRadio/, 'a missing radio refuses instead of touching it');

for my $pair (
	['loop',      $jw_loop],
	['configure', $jw_doze],
	['setup',     $jw_setup],
	['net',       $jw_net],
) {
	my ($where, $src) = @$pair;
	unlike($src,
		qr/radio\.startTransmit\([^\n]*\);\s*\n\s*(?:delay\(\d+\);\s*\n\s*)?(?:radio_follow_receive|radio\.startReceive)/,
		"$where: no receive command follows a fresh transmit");
}
unlike($jw_loop, qr/radio\.startTransmit/, 'the chat broadcast no longer transmits directly');
unlike($jw_doze, qr/radio\.startTransmit/, 'the AP/WiFi send goes through the helper');

# --- the transmit is finished on DIO1, with a timeout ------------------------
like($jw_net, qr/static void loraService\(\) \{/, 'the loop has a radio service');
like($jw_net, qr/if \(operationDone && loraTxPending\)/, 'a pending transmit is finished on its DIO1');
like($jw_net, qr/radio\.finishTransmit\(\);/, 'finishTransmit ends it');
like($jw_net, qr/millis\(\) - loraTxAt > 5000/, 'and a 5 s timeout stops a stuck transmit');
like($jw_loop, qr/loraService\(\);\s*\n\s*(?:loraBenchTick\(\);[^\n]*\n\s*)?if \(loraChatReceiver\) \{/,
	'the service runs every pass, before the receive gate');

# --- the chat names itself and its time --------------------------------------
like($jw_loop, qr/msg\["i"\] = chip_id_maker\(\) \+ "-" \+ String\(\+\+lora_msg_counter\);/, 'a broadcast carries an id');
like($jw_loop, qr/msg\["t"\] = timestamp;/, 'and the sender time');
like($jw_loop, qr/loraSend\(returns\);/, 'and goes out through the helper');

# --- receive: signal figures, one filing per id -----------------------------
# The signal figures are read in readRadio(); the packet itself goes through
# loraDispatchPacket, which a message rebuilt from fragments also enters.
my ($read) = $jw_net =~ /(void readRadio\(\) \{.*?\n\}\n)/s;
my ($dispatch) = $jw_net =~ /(static void loraDispatchPacket\(.*?\n\}\n)/s;
ok($read, 'readRadio was found');
ok($dispatch, 'loraDispatchPacket was found');
like($read, qr/lora_last_rssi = radio\.getRSSI\(\);/, 'the receive captures RSSI');
like($read, qr/lora_last_snr = radio\.getSNR\(\);/, 'and SNR');
like($read, qr/lora_last_snr = radio\.getSNR\(\);[\s\S]{0,400}?radio\.startReceive\(\);/, 
	'before the radio is put back into receive');
like($dispatch, qr/if \(id\.length\(\) && loraSeen\(id\)\)/, 'a duplicate id is dropped');
like($dispatch, qr/loraRemember\(id\);/, 'a fresh id is remembered');
like($dispatch, qr/&contact=lora&transport=mesh/, 'a mesh chat names its transport');
like($read, qr/if \(loraTxPending\) \{/, 'a transmit DIO1 is not mistaken for a packet');
like($jw_net, qr/static bool loraSeen\(const String &id\)/, 'the seen check is defined');
like($jw_net, qr/static void loraRemember\(const String &id\)/, 'and the remember');

# --- the Radio tab shows the channel and the last signal --------------------
like($jw_doze, qr/lora_signal_label = lv_label_create\(lv_scr_act\(\)\);/, 'the Radio tab has a signal line');
like($jw_doze, qr/lv_obj_set_pos\(lora_signal_label, 10, 172\);/, 'below the buttons, above the bottom row');
like($jw_doze, qr/loraSignalDirty = true;/, 'it is queued for a redraw');
like($jw_net, qr/static void loraSignalWriter\(\)/, 'the writer is defined');
like($jw_net, qr/if \(!lora_signal_label\) \{\s*\n\s*return;/, 'and does nothing without a live label');
like($jw_net, qr/no packet yet/, 'the no-packet state is named');
like($jw_net, qr/lora_signal_label = nullptr;/, 'the pointer is dropped when a screen is wiped');
like($jw_net, qr/display_exit[\s\S]{0,400}?lora_signal_label = nullptr;/,
	'by display_exit in particular');
like($jw_net, qr/if \(!hasRadio \|\| !loraBegun \|\| loraTxPending\)/, 'receive is not armed during a transmit');

# --- Now Me and device_query expose the channel -----------------------------
like($jw_setup, qr/server\.arg\("lora_frequency"\)/, 'HTTP Now Me accepts the channel');
like($jw_setup, qr/server\.arg\("lora_spreading_factor"\)/, 'and the SF');
like($jw_setup, qr/server\.arg\("lora_bandwidth"\)/, 'and the bandwidth');
like($jw_setup, qr/server\.arg\("lora_tx_power"\)/, 'and the power');
like($jw_setup, qr/if \(lf\.length\(\)\)/, 'an absent or empty value leaves the current one');
like($jw_loop2, qr/params\.hasOwnProperty\("lora_frequency"\)/, 'BLE Now Me accepts the channel too');
like($jw_loop2, qr/params\.hasOwnProperty\("lora_spreading_factor"\)/, 'and the SF');
like($jw_loop2, qr/params\.hasOwnProperty\("lora_bandwidth"\)/, 'and the bandwidth');
like($jw_loop2, qr/params\.hasOwnProperty\("lora_tx_power"\)/, 'and the power');

for my $field (qw(has_radio lora_frequency lora_spreading_factor lora_bandwidth
                  lora_tx_power lora_last_rssi lora_last_snr)) {
	like($jw_setup, qr/g\["$field"\] =/, "/device_query reports $field");
}

# --- the telephone route uses the helper ------------------------------------
like($jw_setup, qr/loraSend\(jsm\);/, '/send_telephone hands the frame to the helper');
unlike($jw_setup, qr/^\s*radio\.startTransmit/m, 'and no route transmits directly');

# --- the power comes after begin(), which resets it --------------------------
my $begin_at = index($jw_net, 'radio.begin(lora_frequency');
my $power_at = index($jw_net, 'radio.setOutputPower(lora_tx_power);');
ok($begin_at >= 0 && $power_at > $begin_at,
	'output power is applied after begin() resets it');

done_testing();
