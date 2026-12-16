# tests-for: jw/jw_06_net_face.ino jw/jw_13_serial_lowpower.ino jw/jw_01_globals.ino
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

done_testing();
