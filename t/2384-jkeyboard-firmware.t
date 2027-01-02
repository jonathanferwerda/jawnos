# tests-for: jp/alarmclock/alarmclock_06_hid_serial_relay.ino jp/alarmclock/alarmclock_05_device_ws.ino jp/alarmclock/alarmclock_02_ble_handlers_wifi_setup.ino jp/alarmclock/alarmclock_01_globals_clock_ble.ino jp/alarmclock/alarmclock_03_loop_house_inputs_jobs.ino jp/alarmclock/alarmclock_04_jobs_clock_config_net.ino jp/alarmclock/platformio.ini
# covers:    Slice 1 jkeyboard: the Pico 2 W alarmclock sketch is a composite USB
#            device (CDC serial + Keyboard/Mouse HID from the arduino-pico core).
#            HID is off by default (`hid.armed=0`), starts only when armed, runs
#            on core 0, is capped, releases every key/button on disarm, link/host
#            loss and idle timeout, and carries JAWNREPORT/JAWNCMD host lines over
#            the existing /device/ws (BLE NUS fallback) transport. BLE NUS is
#            unauthenticated and explicitly refuses hid/host_cmd.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);
use RepoSource;

my $root = repo_root();
my $hid      = read_file("$root/jp/alarmclock/alarmclock_06_hid_serial_relay.ino");
my $device   = read_file("$root/jp/alarmclock/alarmclock_05_device_ws.ino");
my $handlers = read_file("$root/jp/alarmclock/alarmclock_02_ble_handlers_wifi_setup.ino");
my $globals  = read_file("$root/jp/alarmclock/alarmclock_01_globals_clock_ble.ino");
my $loop     = read_file("$root/jp/alarmclock/alarmclock_03_loop_house_inputs_jobs.ino");
my $config   = read_file("$root/jp/alarmclock/alarmclock_04_jobs_clock_config_net.ino");
my $ini      = read_file("$root/jp/alarmclock/platformio.ini");

# --- USB composite: core Keyboard/Mouse libraries beside the CDC Serial ------
like($hid, qr/#include <Keyboard\.h>/, 'the firmware includes Keyboard.h');
like($hid, qr/#include <Mouse\.h>/, 'the firmware includes Mouse.h');
like($hid, qr/Keyboard\.begin\(KeyboardLayout_en_US\)/, 'arming starts the HID keyboard');
like($hid, qr/Mouse\.begin\(\)/, 'arming starts the HID mouse');
like($hid, qr/Keyboard\.end\(\)/, 'disarming stops the HID keyboard');
like($hid, qr/Mouse\.end\(\)/, 'disarming stops the HID mouse');
like($hid, qr/Keyboard\.releaseAll\(\)/, 'release-all clears every key');
like($hid, qr/Mouse\.release\(MOUSE_ALL\)/, 'release-all clears every mouse button');
like($ini, qr/\[env:pico2w\]/, 'the Pico 2 W PlatformIO environment is unchanged');
unlike($hid, qr/#include <tusb\.h>/, 'tusb.h is not included beside BTstack (HID enum clash)');
like($hid, qr/extern "C" bool tud_mounted\(void\);/, 'host presence uses the core TinyUSB symbol');

# --- default off, persisted arm flag ----------------------------------------
like($globals, qr/"hid", "__specs"|"hid".*__specs/, 'config_ensure knows the hid object');
like($globals, qr/config\["hid"\]\["armed"\] = "0"/, 'the HID arm flag defaults to off');
like($hid, qr/config\["hid"\]\["armed"\] = on \? "1" : "0"/, 'arm/disarm persists the flag');
like($hid, qr/config_writer\(\);/, 'the persisted arm flag is written');
like($config, qr/hid_apply_config\(\);/, 'config_init queues the persisted arm flag');
like($handlers, qr/"hid", "__specs"|"hid".*__specs/, 'USB provisioning keeps the hid config');
unlike($device . $handlers . $loop . $config . $globals, qr/Keyboard\.|Mouse\./, 'no HID call exists outside the firmware part');

# --- core 0 owns USB/HID; loops only queue ----------------------------------
like($loop, qr/usb_config_loop\(\);\s*\/\/ jkeyboard: HID commands/s, 'jawn_loop drains HID commands on core 0');
like($loop, qr/hid_command_poll\(\);/, 'core 0 polls the command queue');
like($loop, qr/hid_core_poll\(\);/, 'core 0 runs host/idle safety checks');
like($loop, qr/device_ws_poll\(\);\s*\/\/ Drain HID acks/s, 'loop1 drains the outbox');
like($loop, qr/hid_relay_poll\(\);/, 'loop1 relays replies and host reports');
like($device, qr/t == "hid"/, 'device ws accepts a hid frame');
like($device, qr/t == "host_cmd"/, 'device ws accepts a host_cmd frame');
like($device, qr/hid_command_submit\(raw\)/, 'device ws only queues the HID command');
like($device, qr/hid_host_cmd_submit\(hc\)/, 'device ws queues a host command');
like($handlers, qr/if \(type == "hid" \|\| type == "host_cmd"\)/, 'BLE NUS refuses hid and host_cmd');
like($handlers, qr/untrusted_ble/, 'the BLE refusal names the trust boundary');
my ($ble_hid) = $handlers =~ /(if \(type == "hid" \|\| type == "host_cmd"\) \{.*?\n  \})/s;
ok($ble_hid, 'the BLE refusal is one branch');
unlike($ble_hid // '', qr/hid_command_submit|hid_host_cmd_submit/, 'unauthenticated BLE never queues HID or host commands');
like($handlers, qr/ATT_SECURITY_NONE/, 'the NUS characteristics stay unauthenticated in the source, hence the refusal');
like($hid, qr/void hid_relay_poll\(\)/, 'the relay poll exists');
like($hid, qr/dev_ws_send_out\(frame\)/, 'replies go over the device socket first');
like($hid, qr/ble_send_json\(frame\)/, 'and fall back to BLE NUS');

# --- CDC serial relay lines --------------------------------------------------
like($handlers, qr/JAWNARM\?|JAWNHID\?/, 'the CDC console reports HID status');
like($handlers, qr/line == "JAWNARM 1"/, 'JAWNARM 1 arms from the USB console');
like($handlers, qr/line == "JAWNARM 0"/, 'JAWNARM 0 disarms from the USB console');
like($handlers, qr/line\.startsWith\("JAWNHID "\)/, 'JAWNHID carries a local HID command');
like($handlers, qr/line\.startsWith\("JAWNREPORT "\)/, 'JAWNREPORT carries a host report');
like($handlers, qr/hid_host_report_submit\(json\)/, 'JAWNREPORT is validated before forwarding');
like($hid, qr/Serial\.print\("JAWNCMD "\)/, 'host_cmd is written to the host as a JAWNCMD line');
like($hid, qr/host_report/, 'a host report is wrapped as a host_report frame');
like($hid, qr/\\"report\\":/, 'and carries the report object');
like($handlers, qr/jonfig\["hid_armed"\]/, '/device_query reports hid_armed');
like($handlers, qr/jonfig\["hid_host"\]/, '/device_query reports hid_host');

# --- safety: release on disarm, link loss, host loss and idle ---------------
like($hid, qr/if \(op == "arm"\)/, 'the arm operation exists');
like($hid, qr/if \(op == "disarm" \|\| op == "off"\)/, 'the disarm operation exists');
like($hid, qr/if \(!hid_armed \|\| !hid_begun\) \{\s*hid_send_error\(op, id, "not_armed"\);/, 'commands refuse while unarmed');
like($device, qr/void dev_ws_close\(\) \{.*?hid_request_release\(\);/s, 'losing /device/ws requests a release');
like($handlers, qr/ble_rssi_last_req = 0;\s*hid_request_release\(\);/, 'losing BLE requests a release');
like($hid, qr/hid_host_last && !mounted/, 'host loss releases held input');
like($hid, qr/HID_IDLE_RELEASE_MS/, 'an idle release timeout exists');
like($hid, qr/millis\(\) - hid_last_cmd_ms\) > HID_IDLE_RELEASE_MS/, 'the idle timeout is enforced');
like($hid, qr/#define HID_TEXT_MAX 96/, 'typed text is length-capped');
like($hid, qr/hid_clamp\(dx, -127, 127\)/, 'mouse motion is clamped to HID range');
like($hid, qr/if \(op == "wheel"\) \{\s*\/\/ A scroll is vertical wheel only; never yank the pointer by dy too\.\s*if \(wheel == 0\) \{ wheel = dy; \}\s*dx = 0;\s*dy = 0;/, 'wheel-only scroll does not move the pointer');
like($hid, qr/if \(text\.length\(\) > HID_TEXT_MAX\)/, 'the text cap is enforced at execution');
like($hid, qr/hid_input_pump\(\)/, 'typing and key taps are pumped from core 0');
like($hid, qr/hid_type_active/, 'typing is a non-blocking state machine');
like($hid, qr/hid_tap_active/, 'key taps are a non-blocking state machine');
unlike($hid, qr/\bdelay\s*\(\s*\d+\s*\)/, 'HID execution never blocks core 0 with delay()');
like($hid, qr/if \(hid_cmd_used >= HID_CMD_SLOTS\)/, 'the command queue is bounded');
like($hid, qr/if \(hid_out_used >= HID_OUT_SLOTS\)/, 'the outbox is bounded');

# --- no secrets or typed text in logs ---------------------------------------
unlike($hid, qr/Serial\.(?:print|println)\([^\n]*\btext\b/, 'typed text is never printed to serial');
unlike($hid, qr/passphrase|LUKS/, 'no passphrase handling is added to firmware');

done_testing();
