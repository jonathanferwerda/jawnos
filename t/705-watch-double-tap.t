# tests-for: jw/jw_01_globals.ino jw/jw_14_settings.ino jw/jw_11_configure.ino jw/jw_13_serial_lowpower.ino
# covers:    A double tap wakes the watch screen. The sensor library arms tap
#            detection and latches the event, but SENSOR_INT is deliberately not
#            an ESP wake source (wiring it up crash-looped the radio), so the
#            flag is read by the doze beat and by the <=100 ms light-sleep nap
#            instead. Only a double tap requests the screen; a single tap, steps,
#            tilt, activity and any-motion still feed sportsIrq and stay dark.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", ".";
use Test::More;
use File::Slurp qw(read_file);
use RepoSource;

my $root       = repo_root();
my $jw_globals = read_file("$root/jw/jw_01_globals.ino");
my $jw_save    = read_file("$root/jw/jw_14_settings.ino");
my $jw_doze    = read_file("$root/jw/jw_11_configure.ino");
my $jw_sleep   = read_file("$root/jw/jw_13_serial_lowpower.ino");

# --- the flag exists beside sportsIrq ----------------------------------------
like( $jw_globals, qr/static bool sportsIrq = false;[\s\S]{0,400}?static bool tapWake = false;/,
	'tapWake is declared beside sportsIrq' );

# --- the tap detector runs at the 200 Hz sample rate it requires -------------
# SensorLib's own BMA423 tap example says "A minimum sampling frequency of 200Hz
# is required for tapping", but BMASensorHelper::beginSensor configures the
# accelerometer at 100 Hz. At 100 Hz a light double tap most often falls between
# samples; re-raise the ODR and re-arm the tap detector in settingSensor().
like( $jw_save,
	qr/configAccelerometer\(\s*OperationMode::NORMAL,\s*AccelFullScaleRange::FS_2G,\s*200\.0f,/,
	'the accelerometer is reconfigured to 200 Hz for tap detection' );
like( $jw_save, qr/enableTapDetector\(true, true\)/, 'and the tap detector is re-armed' );
like( $jw_save, qr/200 Hz accelerometer for tap detection/, 'the console names the change' );

# --- only a double tap sets it ------------------------------------------------
my ($cb) = $jw_save =~ /watch\.onEvent\(SENSOR_EVENT, \[\]\(const DeviceEvent &event, void \*user_data\) \{(.*?)\n  \}\);/s;
ok( $cb, 'the sensor-event subscription was found' );
my @sets = $cb =~ /tapWake = true;/g;
is( scalar(@sets), 1, 'tapWake is assigned in exactly one place' );

my ($double) = $cb =~ /(case SENSOR_DOUBLE_TAP_DETECTED:.*?break;)/s;
ok( $double, 'the double-tap case was found' );
like( $double, qr/tapWake = true;/, 'and that place is the double-tap case' );
like( $double, qr/Serial\.println\("\[tap\] double tap: wake requested"\);/,
	'the double tap is named on the console' );

my ($movement) = $cb =~ /(case SENSOR_STEP_DETECTED:.*?break;)/s;
ok( $movement, 'the movement/single-tap group was found' );
unlike( $movement, qr/tapWake/,
	'steps, tilt, activity and a single tap do not request the screen' );

# --- a fresh sleep forgets any earlier tap ------------------------------------
like( $jw_sleep, qr/sportsIrq = false;\s*tapWake = false;[^\n]*\n\s*pmuIrq = false;/,
	'tapWake is cleared on sleep entry' );
like( $jw_sleep, qr/watch\.loopSensor\(\);\s*tapWake = false;/,
	'the pre-sleep sensor drain drops a re-delivered tap' );

# --- the doze beat wakes on it like the crown ---------------------------------
like( $jw_doze, qr/if \(tapWake\) \{\s*\/\/[\s\S]{0,300}?Serial\.println\("\[tap\] double tap: lighting the screen"\);\s*tapWake = false;\s*tilt_wake_short = true;\s*pmuIrq = true;\s*break;/,
	'the doze beat wakes on a double tap like a crown click' );
like( $jw_doze, qr/millis\(\) - sensor_poll_at >= 100[\s\S]{0,500}?watch\.loopSensor\(\);\s*\n\s*\}\s*\n\s*if \(tapWake\)/,
	'and polls the latched tap at the ~100 ms nap cadence, not only every 500 ms' );

# --- the light-sleep nap reads it after sampling ------------------------------
like( $jw_sleep, qr/wakeup_reason == ESP_SLEEP_WAKEUP_TIMER && tiltWake\) \{[\s\S]{0,900}?if \(tapWake\) \{/,
	'the tap is read on a nap-timer wake' );
like( $jw_sleep, qr/watch\.loopSensor\(\);\s*nap_phase = 5;[\s\S]{0,500}?if \(tapWake\) \{\s*tapWake = false;\s*tap_wake = true;[\s\S]{0,160}?break;/,
	'the light-sleep nap consumes a double tap after sampling' );
like( $jw_sleep, qr/if \(tap_wake\) \{\s*Serial\.println\("\[tap\] double tap: lighting the screen"\);\s*tilt_wake_short = true;/,
	'and the wake tail lights the screen for it' );

# --- SENSOR_INT is still not an ESP wake source -------------------------------
# The any-motion / sensor-interrupt wake path crashed the radio, so the tap is
# read on the existing <=100 ms nap cadence and never armed for the chip.
unlike( $jw_sleep, qr/esp_sleep_enable_ext1_wakeup\([^;]*SENSOR_INT/,
	'SENSOR_INT is not an EXT1 wake source' );
unlike( $jw_sleep, qr/esp_sleep_enable_timer_wakeup\([^;]*SENSOR_INT/,
	'nor a timer wake source' );
unlike( $jw_doze, qr/(?:esp_sleep_enable_ext1_wakeup|gpio_wakeup_enable)[^;]*SENSOR_INT/,
	'the doze never arms the sensor line' );
like( $jw_sleep, qr/esp_sleep_enable_ext1_wakeup\(_BV\(PMU_INT\), ESP_EXT1_WAKEUP_ALL_LOW\)/,
	'the nap wakes on the crown (PMU_INT) only' );
like( $jw_sleep, qr/sleeptest[\s\S]{0,1200}?gpio_wakeup_enable\(\(gpio_num_t\)SENSOR_INT, GPIO_INTR_HIGH_LEVEL\);[\s\S]{0,300}?esp_sleep_disable_wakeup_source\(ESP_SLEEP_WAKEUP_ALL\)/,
	'the only SENSOR_INT wake config is the sleeptest probe, which disarms at once' );

done_testing();
