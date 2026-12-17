# tests-for: jw/jw_06_net_face.ino jw/jw_13_serial_lowpower.ino jw/jw_01_globals.ino jw/jw_03_setup.ino jw/jw_05_loop2.ino jw/jw_19_nap_journal.ino
# covers:    The SX1262 used to listen through the whole light sleep. The nap
#            arms only PMU_INT and the timer, so no packet can wake the chip
#            (DIO1 is a plain GPIO and only gets a normal interrupt), yet the
#            modem kept drawing its receive current through every nap. The
#            modem is now parked in sleep() once, before the nap loop, and the
#            receive is re-armed on every way out - the timer, the crown, a tap,
#            a raise, a sleep the chip refused - and before anything that can
#            run the doze loop, whose readRadio() still has to hear packets. The
#            Receive setting cannot change while the chip sleeps, so the cached
#            follow state still matches and the wake has to force the re-arm.
#            The AXP2101 has no battery-current ADC, so the saving is priced by
#            the nap journal (jw_19): a CSV row as the screen goes down and one
#            as it comes back (mV, percent, vbus, the rx experiment flag, naps),
#            dumped over USB after an overnight run. "nap rx=on" skips the park
#            for the counterfactual run on the same watch.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);
use RepoSource;

my $root = repo_root();
my $jw_net   = read_file("$root/jw/jw_06_net_face.ino");
my $jw_sleep = read_file("$root/jw/jw_13_serial_lowpower.ino");
my $jw_doze  = read_file("$root/jw/jw_11_configure.ino");
my $jw_bench = read_file("$root/jw/jw_17_lora_bench.ino");
my $jw_jour  = read_file("$root/jw/jw_19_nap_journal.ino");
my $jw_setup = read_file("$root/jw/jw_03_setup.ino");
my $jw_loop2 = read_file("$root/jw/jw_05_loop2.ino");

# --- the park uses RadioLib's low-current state, gated like every radio path --
my ($park) = $jw_net =~ /(static void radio_park_for_nap\(\).*?\n\})/s;
ok($park, 'the nap park helper exists');
like($park, qr/radio\.sleep\(\);/, 'it puts the modem in sleep(), the low-current state');
unlike($park, qr/radio\.standby\(\)/, 'and not standby(), which still draws current');
like($park, qr/if \(!hasRadio \|\| !loraBegun \|\| loraTxPending \|\| radio_parked_for_nap\) \{/,
	'no radio, no begin, a transmit in flight, or an already parked chip: no SPI');
like($park, qr/radio_parked_for_nap = true;/, 'the park is recorded for the wake');
my $park_logs = () = $park =~ /\[lora\] radio asleep for the nap/g;
is($park_logs, 1, 'the park is logged once, not once per nap');

# --- the wake re-applies the state, because the cached one still matches -----
my ($rearm) = $jw_net =~ /(static void radio_rearm_after_nap\(\).*?\n\})/s;
ok($rearm, 'the wake re-arm helper exists');
like($rearm, qr/if \(!radio_parked_for_nap\) \{/, 'a wake with nothing parked does not touch the chip');
like($rearm, qr/radio_parked_for_nap = false;/, 'and the park is cleared for the next nap');
like($rearm, qr/radio_follow_receive\(true\);/, 'the re-arm is forced');
unlike($rearm, qr/loraApply\(\)/, 'and it is not loraApply(), which re-runs begin()');

# The cached guard is why the force is needed: the toggle cannot change while
# the chip is asleep, so an unforced call would see no change and return.
like($jw_net, qr/if \(!force && known && armed == loraChatReceiver\) \{/,
	'the follow helper skips a state it already applied');

sub follow {
	my ($force, $known, $armed, $toggle) = @_;
	return 'skip' if !$force && $known && $armed == $toggle;
	return $toggle ? 'startReceive' : 'sleep';
}
is(follow(0, 1, 1, 1), 'skip', 'an unforced follow after a nap would leave the chip asleep');
is(follow(1, 1, 1, 1), 'startReceive', 'the forced one re-arms it');
is(follow(1, 1, 0, 0), 'sleep', 'and keeps receive off while the toggle is off');
is(follow(1, 0, 0, 1), 'startReceive', 'a first call arms it too');

# --- the park covers exactly the nap, and only the branch that naps ----------
# One call site each: a second park would fight the first, and a park anywhere
# but the real-sleep branch would silence the doze loop that must still listen.
is(scalar(() = $jw_sleep =~ /radio_park_for_nap\(\)/g), 1, 'one park call in the sleep path');
is(scalar(() = $jw_sleep =~ /radio_rearm_after_nap\(\)/g), 1, 'one re-arm call in the sleep path');

my $doze_linger = index($jw_sleep, 'doze_until_crown(millis() + BLE_LINGER_MS)');
my $gate        = index($jw_sleep, 'if (want_sleep && !pmuIrq) {');
my $park_at     = index($jw_sleep, 'radio_park_for_nap();');
my $sleep_at    = index($jw_sleep, 'esp_light_sleep_start();');
my $rearm_at    = index($jw_sleep, 'radio_rearm_after_nap();');
my $doze_cable  = index($jw_sleep, 'doze_until_crown(0, lightSleep && watch.isUsbIn());');

ok($doze_linger >= 0 && $gate > $doze_linger,
	'the bridge linger dozes before the real-sleep branch');
ok($park_at > $gate, 'the park is inside the branch that actually naps');
cmp_ok($park_at, '<', $sleep_at, 'the park precedes the first nap');
cmp_ok($rearm_at, '>', $sleep_at, 'the re-arm follows the naps');
cmp_ok($rearm_at, '<', $doze_cable,
	'and precedes the refused-sleep doze, whose readRadio() still hears packets');

# Every break out of the nap loop falls through to one re-arm, so no exit is
# left parked; a `return` in that span would skip it. The checks below read the
# code, not the comment that explains it.
my $between = substr($jw_sleep, $park_at, $rearm_at - $park_at);
my $between_code = $between;
$between_code =~ s{//[^\n]*}{}g;
like($between, qr/esp_light_sleep_start\(\);/, 'the CPU sleeps between the park and the re-arm');
unlike($between_code, qr/readRadio\(\)/, 'nothing between them reads a radio that is asleep');
unlike($between_code, qr/^\s*return\b/m, 'no exit from the nap loop skips the re-arm');
like($between, qr/ESP_SLEEP_WAKEUP_TIMER/, 'a timer wake is one of those exits');
like($between, qr/ESP_SLEEP_WAKEUP_EXT1/, 'and a crown (EXT1) wake is another');
like($between, qr/ESP_SLEEP_WAKEUP_UNDEFINED/, 'and a refused sleep, which is the cable-in case');

# --- the doze loop is not light sleep and keeps its ears ---------------------
like($jw_doze, qr/readRadio\(\);/, 'the doze loop still reads packets');
unlike($jw_doze, qr/radio_park_for_nap|radio_rearm_after_nap/,
	'and the doze neither parks nor re-arms the modem');

# --- the bench harness is left alone ----------------------------------------
unlike($jw_bench, qr/radio_park_for_nap|radio_rearm_after_nap/,
	'the [lorabench] console harness never parks the radio');
like($jw_bench, qr/\[lorabench\]/, 'and still reports under its own tag');

# --- the nap journal prices the park on the watch itself ---------------------
# A meter cannot measure the nap: the cable that would carry a reading is the
# one that keeps the watch out of it. The journal brackets each sleep with the
# PMU's own numbers, so an overnight run gives the drain and the duty cycle.
like($jw_jour, qr/#define NAP_LOG_PATH "\/nap\.csv"/, 'the journal lives on FFat at /nap.csv');
like($jw_jour, qr/"[^"]*%lu,%s,%d,%d,%d,%d,%lu\\n"/,
	'each row is time, uptime, event, mV, percent, vbus, the rx flag and the nap count');
like($jw_jour, qr/FFat\.open\(NAP_LOG_PATH, FILE_APPEND\)/, 'rows are appended, not rewritten');
like($jw_jour, qr/FFat\.remove\(NAP_LOG_PATH\);\s*\n\s*f = FFat\.open\(NAP_LOG_PATH, FILE_APPEND\);/,
	'and the file starts over at the cap instead of growing without bound');
like($jw_jour, qr/nap_rx_during_nap \? 1 : 0/, 'the row says whether the modem listened through the nap');

# One row as the screen goes down, one when it is back: not one per nap.
my $sleep_rows = () = $jw_sleep =~ /nap_log_write\("sleep"\)/g;
my $wake_rows  = () = $jw_sleep =~ /nap_log_write\("wake"\)/g;
my $boot_rows  = () = $jw_setup =~ /nap_log_write\("boot"\)/g;
is($sleep_rows, 1, 'one sleep row per sleep');
is($wake_rows, 1, 'and one wake row');
is($boot_rows, 1, 'a boot row from setup, after the PMU is up');

my $sleep_row_at = index($jw_sleep, 'nap_log_write("sleep")');
my $bright_at    = index($jw_sleep, 'watch.setBrightness(brightnessLevel);');
my $wake_row_at  = index($jw_sleep, 'nap_log_write("wake")');
ok($sleep_row_at >= 0 && $park_at > $sleep_row_at, 'the sleep row precedes the park');
ok($wake_row_at > $bright_at, 'and the wake row follows the screen coming back, not the nap exit');
like($jw_sleep, qr/if \(nap_log_wake_pending\) \{\s*\n\s*nap_log_wake_pending = false;\s*\n\s*nap_log_write\("wake"\);/,
	'a wake that returns early leaves the row owed for the next one');
like($jw_sleep, qr/nap_log_write\("sleep"\);\s*\n\s*nap_log_wake_pending = true;/, 'and the sleep row owes it');

# --- the counterfactual run is a switch, not a build ------------------------
like($jw_net, qr/if \(nap_rx_during_nap\) \{\s*\n\s*return;\s*\n\s*\}/,
	'"nap rx=on" skips the park so one watch can run both ways');
like($jw_sleep, qr/what == "rx=on"/, 'the console sets it');
like($jw_sleep, qr/what == "rx=off"/, 'and clears it');
like($jw_sleep, qr/nap_log_clear\(\);/, '"nap clear" starts a run from an empty journal');
like($jw_sleep, qr/else if \(line == "dump"\) \{/, '"dump" prints the CSV over USB');
like($jw_jour, qr/while \(\(n = f\.read\(\(uint8_t \*\)buf, sizeof\(buf\)\)\) > 0\)/,
	'which copies the file in blocks rather than a byte per CDC write');

# --- the battery figure is millivolts, not volts -----------------------------
# getBattVoltage() already returns mV (XPowersLib reads the ADC into a uint16_t),
# and the house divides the figure by 1000 to show it. Multiplying it here is
# what made the embedded page read "4248.00 V" and what the journal must not
# copy: the run's whole point is the millivolts.
unlike($jw_setup, qr/getBattVoltage\(\) \* 1000/, 'the state reports the PMU value as it comes');
unlike($jw_loop2, qr/getBattVoltage\(\) \* 1000/, 'the battery reply does too');
unlike($jw_jour, qr/getBattVoltage\(\) \* 1000/, 'and the journal writes millivolts');
like($jw_jour, qr/int mv = \(int\)watch\.getBattVoltage\(\);/, 'read once, unmultiplied');

done_testing();
