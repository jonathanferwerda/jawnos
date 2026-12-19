# tests-for: jp/alarmclock/alarmclock_01_globals_clock_ble.ino jp/alarmclock/alarmclock_02_ble_handlers_wifi_setup.ino
# covers:    The Pico 2 W alarm clock puts its JawnOS manufacturer identity in the
#            primary BLE advertising packet (so passive/active scans see the chip
#            id and RSSI without a scan response) and moves the NUS UUID plus the
#            JawnPico name into the scan response. It answers a BLE "ping" with a
#            "pong" over the NUS bridge and exposes a JAWNPING console command that
#            refreshes the advertisement and prints one liveness line.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);
use RepoSource;

my $root = repo_root();
my $read = sub { scalar read_file("$root/$_[0]") };
my $globals  = $read->('jp/alarmclock/alarmclock_01_globals_clock_ble.ino');
my $handlers = $read->('jp/alarmclock/alarmclock_02_ble_handlers_wifi_setup.ino');

# --- primary advertising packet carries the JawnOS identity ----------------
my ($adv_builder) = $globals =~ /(static void ble_build_adv\(\) \{.*?\n\})/s;
ok($adv_builder, 'the primary advertisement has its own builder');
like($globals, qr/static\s+uint8_t\s+ble_adv\[31\]/, 'the primary packet is a mutable 31-byte buffer');
like($globals, qr/static\s+size_t\s+ble_adv_len/, 'with a tracked length');
like($globals, qr/static_assert\(\s*3\s*\+\s*1\s*\+\s*1\s*\+\s*2\s*\+\s*2\s*\+\s*1\s*\+\s*1\s*\+\s*1\s*\+\s*16\s*<=\s*31/,
  'the 16-char chip id layout is compile-time checked to fit 31 bytes');
like($adv_builder, qr/ble_adv\[n\+\+\]\s*=\s*0x02;.*?ble_adv\[n\+\+\]\s*=\s*0x01;.*?ble_adv\[n\+\+\]\s*=\s*0x06;/s,
  'the primary packet starts with the flags AD (0x02,0x01,0x06)');
like($adv_builder, qr/ble_adv\[n\+\+\]\s*=\s*0xFF;\s*\/\/ manufacturer specific data.*?ble_adv\[n\+\+\]\s*=\s*0xFF;\s*\/\/ company id 0xFFFF.*?ble_adv\[n\+\+\]\s*=\s*0xFF;/s,
  'manufacturer AD with company id 0xFFFF');
like($adv_builder, qr/ble_adv\[n\+\+\]\s*=\s*'J';.*?ble_adv\[n\+\+\]\s*=\s*'W';/s, 'JW magic');
like($adv_builder, qr/ble_adv\[n\+\+\]\s*=\s*1;\s*\/\/ version/, 'version 1');
like($adv_builder, qr/ble_adv\[n\+\+\]\s*=\s*1;\s*\/\/ flags: bit0 = relay capable/, 'flags 1');
like($adv_builder, qr/ble_adv\[n\+\+\]\s*=\s*3;\s*\/\/ purpose: microcontroller/, 'purpose 3');
like($adv_builder, qr/rp2040\.getChipID\(\)/, 'chip id from the RP2040');
like($adv_builder, qr/ble_adv\[ad\]\s*=\s*\(uint8_t\)\(n\s*-\s*ad\s*-\s*1\)/, 'the manufacturer AD length is filled in');
like($adv_builder, qr/ble_adv_len\s*=\s*n/, 'the built length is recorded');
like($adv_builder, qr/if\s*\(ble_adv_len\s*>\s*31\)\s*\{\s*ble_adv_len\s*=\s*31;\s*\}/, 'and guarded at 31 bytes');

# --- scan response carries the NUS UUID and the JawnPico name ---------------
my ($scan_builder) = $globals =~ /(static void ble_build_scan_response\(\) \{.*?\n\})/s;
ok($scan_builder, 'the scan response builder is kept');
like($globals, qr/static_assert\(\s*18\s*\+\s*10\s*<=\s*31/, 'the scan response size is compile-time checked');
like($scan_builder, qr/ble_scan_rsp\[n\+\+\]\s*=\s*0x11;.*?ble_scan_rsp\[n\+\+\]\s*=\s*0x07;/s,
  '128-bit service UUID AD header');
like($scan_builder, qr/0x9e.*?0xca.*?0xdc.*?0x24.*?0x0e.*?0xe5.*?0xa9.*?0xe0.*?0x93.*?0xf3.*?0xa3.*?0xb5.*?0x01.*?0x00.*?0x40.*?0x6e/s,
  'the Nordic UART service UUID is advertised');
like($scan_builder, qr/ble_scan_rsp\[n\+\+\]\s*=\s*0x09;.*?ble_scan_rsp\[n\+\+\]\s*=\s*0x09;.*?'J'.*?'a'.*?'w'.*?'n'.*?'P'.*?'i'.*?'c'.*?'o'/s,
  'complete local name JawnPico');
like($globals, qr/static void ble_build_advertising\(\) \{.*?ble_build_adv\(\);.*?ble_build_scan_response\(\);/s,
  'one builder builds both packets');

# --- ble_start installs the built lengths and keeps advertising on ---------
my ($ble_start) = $handlers =~ /(static void ble_start\(\) \{.*?\n\})/s;
ok($ble_start, 'ble_start is found');
like($ble_start, qr/ble_build_advertising\(\);/, 'ble_start builds both packets');
like($ble_start, qr/gap_advertisements_set_data\(\(uint8_t\)ble_adv_len,\s*ble_adv\)/,
  'the primary packet uses the built length');
like($ble_start, qr/gap_scan_response_set_data\(ble_scan_rsp_len,\s*ble_scan_rsp\)/,
  'the scan response uses the built length');
like($ble_start, qr/gap_advertisements_enable\(1\);/, 'advertising is enabled');
like($ble_start, qr/advertising as JawnPico \/ BLE ping ready/, 'the log names JawnPico and BLE ping readiness');
like($ble_start, qr/async_context_add_when_pending_worker\(cyw43_arch_async_context\(\),\s*&ble_ping_worker\)/,
  'the ping worker is registered before power on');

# --- BLE ping is answered with a pong over NUS ------------------------------
my ($handle) = $handlers =~ /(static void ble_handle_json\(String json\) \{.*?\n\})/s;
ok($handle, 'ble_handle_json is found');
like($handle, qr/type == "ping"/, 'the ping message type is handled');
like($handle, qr/\\"type\\":\\"pong\\"/, 'the reply says type pong');
like($handle, qr/chip_id\\":\\"/, 'the pong carries chip_id');
like($handle, qr/edt\\":\\"microcontroller\\"/, 'and edt microcontroller');
like($handle, qr/uptime\\":/, 'and uptime as a JSON number');
like($handle, qr/ble_send_json\(pong\)/, 'the pong goes out over the NUS bridge');
like($handle, qr/JawnPico/, 'the pong falls back to the name JawnPico');
like($handle, qr/type == "now_me".*ble_apply_now_me/s, 'now_me handling is intact');
like($handle, qr/type == "board_config".*ble_apply_board_config/s, 'board_config handling is intact');

# --- periodic ping stays lightweight and off the console path ---------------
like($handlers, qr/static void ble_ping_worker_fn\(async_context_t \*context, async_when_pending_worker_t \*worker\)/,
  'the ping refresh runs in the async-context worker');
my ($ping_worker) = $handlers =~ /(static void ble_ping_worker_fn\(.*?\n\})/s;
like($ping_worker, qr/gap_advertisements_enable\(1\);/, 'the worker restarts advertising');
like($ping_worker, qr/\[ble\] ping refresh/, 'and logs the refresh');
like($handlers, qr/static void ble_ping_tick\(\)/, 'the periodic ping tick exists');
my ($ble_loop) = $handlers =~ /(static void ble_loop\(\) \{.*?\n\})/s;
like($ble_loop, qr/ble_ping_tick\(\);/, 'ble_loop calls the ping tick');
like($ble_loop, qr/async_context_set_work_pending\(cyw43_arch_async_context\(\),\s*&ble_ping_worker\)/,
  'a pending ping wakes the worker without taking the radio lock');

# --- connected-link RSSI uses the async worker, never a blocking lock ------
like($handlers, qr/static void ble_rssi_worker_fn\(async_context_t \*context, async_when_pending_worker_t \*worker\)/,
  'the RSSI request runs in the async-context worker');
my ($rssi_worker) = $handlers =~ /(static void ble_rssi_worker_fn\(.*?\n\})/s;
like($rssi_worker, qr/hci_send_cmd\(&hci_read_rssi,\s*ble_con_handle\)/,
  'the worker sends the HCI Read RSSI command under the stack lock');
like($handlers, qr/static void ble_rssi_tick\(\)/, 'the periodic RSSI tick exists');
my ($rssi_tick) = $handlers =~ /(static void ble_rssi_tick\(\) \{.*?\n\})/s;
like($rssi_tick, qr/async_context_set_work_pending\(cyw43_arch_async_context\(\),\s*&ble_rssi_worker\)/,
  'the tick wakes the worker without taking the radio lock');
unlike($rssi_tick, qr/BluetoothLock/, 'the main-loop RSSI tick never takes the blocking BluetoothLock');
like($ble_start, qr/async_context_add_when_pending_worker\(cyw43_arch_async_context\(\),\s*&ble_rssi_worker\)/,
  'the RSSI worker is registered before power on');

# --- JAWNPING console command ----------------------------------------------
my ($usb) = $handlers =~ /(static void usb_config_loop\(\) \{.*?\n\})\s*\nstatic void ble_nus_handler/s;
ok($usb, 'usb_config_loop is found');
like($usb, qr/line == "JAWNPING\?" \|\| line == "JAWNPING"/, 'JAWNPING and JAWNPING? are handled');
like($usb, qr/ble_ping_requested = true;/, 'JAWNPING requests an advertisement refresh');
like($usb, qr/async_context_set_work_pending\(cyw43_arch_async_context\(\),\s*&ble_ping_worker\)/,
  'the refresh is scheduled on the async context, not run blocking');
like($usb, qr/Serial\.println\(String\("JAWNPING "\)/, 'it prints a JAWNPING line');
like($usb, qr/adv=.*ble=.*chip=.*uptime=/s, 'with advertising state, BLE state, chip id and uptime');

done_testing();
