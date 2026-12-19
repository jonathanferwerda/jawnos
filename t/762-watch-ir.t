# tests-for: jw/jw_16_ir.ino jw/jw_05_loop2.ino jw/jw_01_globals.ino jw/jw_13_serial_lowpower.ino jw/jw.ino
# covers:    the watch is the house's IR blaster: a BLE "ir" message (NEC or a
#            learned raw sequence) is dispatched from loop2 to jw_16, sent on
#            GPIO 2 through the ESP32 RMT peripheral, and answered honestly over
#            the same link as "ir_result".

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);
use RepoSource;

my $root = repo_root();
my $read = sub { scalar read_file("$root/$_[0]") };

my $ir   = $read->('jw/jw_16_ir.ino');
my $loop = $read->('jw/jw_05_loop2.ino');
my $glob = $read->('jw/jw_01_globals.ino');
my $idx  = $read->('jw/jw.ino');
my $serial = $read->('jw/jw_13_serial_lowpower.ino');

# --- (a) the emitter is the S3's own pin, not LilyGoLib's V3 macro ----------
like($glob, qr/#define JW_IR_PIN\s+2\b/, 'the emitter is GPIO 2');
like($ir, qr/the hardware note|Infrared transmitter \| 2/i, 'the comment cites the S3 pin table');
like($ir, qr/#include <driver\/rmt_tx\.h>/, 'the sender uses the ESP32 RMT driver');

# --- (b) the channel and carrier are configured for microseconds ------------
like($ir, qr/cfg\.resolution_hz = JW_IR_RES_HZ;/,
	'the RMT clock is set from the resolution constant');
like($ir, qr/#define JW_IR_RES_HZ\s+1000000u/, 'the resolution is 1 MHz: one tick per microsecond');
like($ir, qr/rmt_new_tx_channel\(&cfg, &jw_ir_chan\)/, 'a TX channel is created');
like($ir, qr/rmt_new_copy_encoder\(&ecfg, &jw_ir_enc\)/, 'the copy encoder emits the symbols as given');
like($ir, qr/rmt_apply_carrier\(jw_ir_chan, &carrier\)/, 'the carrier is applied by the hardware');
like($ir, qr/carrier\.duty_cycle = JW_IR_DUTY;/, 'the carrier duty cycle is set');
like($ir, qr/carrier\.frequency_hz = khz \? khz \* 1000u : 0;/,
	'khz selects the carrier, and 0 turns it off');
like($ir, qr/rmt_transmit\(jw_ir_chan, jw_ir_enc, b\.sym,/, 'the built symbols are transmitted');
like($ir, qr/rmt_tx_wait_all_done\(jw_ir_chan, 3000\)/, 'the wait is bounded under the loop2 watchdog');
unlike($ir, qr/delayMicroseconds\(13\)/, 'nothing bit-bangs a 38 kHz carrier');

# --- (c) NEC timing and framing --------------------------------------------
like($ir, qr/jw_ir_push\(b, 1, 9000\);/, 'the NEC leader is a 9 ms mark');
like($ir, qr/jw_ir_push\(b, 0, 4500\);/, 'followed by a 4.5 ms space');
like($ir, qr/\(\(code >> i\) & 1\) \? 1690 : 560/, 'a one is a 1690 us space; a zero is 560');
like($ir, qr/jw_ir_push\(b, 0, 2250\);/, 'the repeat frame uses a 2.25 ms space');
like($ir, qr/return a \| \(\(~a & 0xFF\) << 8\) \| \(c << 16\) \| \(\(~c & 0xFF\) << 24\);/,
	'an 8-bit address and command carry their complements');
like($ir, qr/repeats > JW_IR_MAX_REPEATS/, 'repeats are bounded');

# --- (d) raw sequences are the learned comma-separated microseconds ---------
like($ir, qr/strtoul\(tok\.c_str\(\), nullptr, 10\)/, 'each raw leg is a microsecond value');
like($ir, qr/raw\[i\] != ','/, 'raw legs are comma-separated');
like($ir, qr/\(leg & 1\) \? 0 : 1/, 'even legs are marks, as the alarm clock learned them');
like($ir, qr/#define JW_IR_MAX_LEGS\s+1024/, 'the raw leg count is bounded');
like($ir, qr/#define JW_IR_MAX_FRAME_US\s+1500000UL/, 'the whole raw frame is bounded');

# A leg taller than the 15-bit RMT half is split instead of wrapping.
like($ir, qr/uint32_t piece = \(us > JW_IR_PIECE_US\) \? JW_IR_PIECE_US : us;/,
	'a long leg is split into RMT-sized pieces');
like($ir, qr/if \(idx >= b\.cap\) \{ b\.overflow = true; return; \}/,
	'filling the symbol buffer is noticed, not overrun');

# --- (e) the message is dispatched from loop2 ------------------------------
like($loop, qr/String\(\(const char \*\)btMsg\["type"\]\) == "ir"/, 'loop2 recognises the ir type');
like($loop, qr/jw_ir_handle\(btMsg\);/, 'and hands the whole message to the IR part');
like($glob, qr/void jw_ir_handle\(JSONVar &m\);/, 'the entry point is declared before loop2 uses it');

# --- (f) the USB diagnostic names the carrier and can send a test frame -----
like($ir, qr/esp_err_t carrier_err = rmt_apply_carrier\(jw_ir_chan, &carrier\);/,
	'the carrier apply result is checked');
like($ir, qr/\[ir\] carrier %s %u Hz duty/, 'the carrier result is logged');
like($ir, qr/\[ir\] transmit %s symbols=%d/, 'the transmit result is logged');
like($ir, qr/bool jw_ir_test_nec\(int \*symbols_out, const char \*\*error\)/,
	'a known NEC frame can be sent by the console');
like($serial, qr/line == "irtest"/, 'the console accepts irtest');
like($serial, qr/what == "burst" \|\| what == "on" \|\| what == "off"/,
	'with burst, on and off variants');
like($serial, qr/jw_ir_send_raw\(String\("200000"\), khz/,
	'the burst is a 200 ms mark at the chosen carrier');

# --- (f) the reply is honest -----------------------------------------------
like($ir, qr/void jw_ir_handle\(JSONVar &m\) \{/, 'the handler takes the parsed message');
like($ir, qr/reply\["type"\] = "ir_result";/, 'the reply is an ir_result');
like($ir, qr/reply\["ok"\] = ok \? 1 : 0;/, 'ok reflects whether the transmission finished');
like($ir, qr/reply\["symbols"\] = symbols;/, 'the reply reports how many RMT symbols went out');
like($ir, qr/reply\["error"\] = "tx_failed";/, 'a failed send names tx_failed');
like($ir, qr/ble_send\(reply\);/, 'the reply goes back over the BLE link');
for my $err (qw(no_mem bad_raw raw_not_string bad_protocol too_long)) {
	like($ir, qr/"\Q$err\E"/, "the $err refusal is named");
}
like($ir, qr/bool built = jw_ir_build_raw\(b, raw\);/,
	'raw is only sent when it parsed');
like($ir, qr/free\(sym\);/, 'the symbol buffer is released after the send');

# --- (g) the index still names its parts -----------------------------------
like($idx, qr/jw_01_\*\.ino \.\. jw_21_espnow\.ino/, 'the index comment covers the new part');

done_testing();
