# tests-for: jt/jt_01_globals_ble_house.ino jt/jt_11_chat_ble_net.ino jt/jt_05_loop.ino jw/jw_01_globals.ino jw/jw_02_ble.ino jw/jw_05_loop2.ino jp/alarmclock/alarmclock_01_globals_clock_ble.ino jp/alarmclock/alarmclock_02_ble_handlers_wifi_setup.ino lib/JawnOS/Domain/Ble2.pm
# covers:    Connected-link RSSI: the watch and T-Deck query NimBLE for the
#            live connection's RSSI and report a ble_rssi message every 15 s;
#            the Pico does the same with BTstack's HCI Read RSSI command; the
#            manager records the reading as the anchor's fresh sighting so a
#            connected board that is no longer advertising can be ranged.

use strict;
use warnings;
no warnings qw(redefine once);

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);
use RepoSource;

my $root = repo_root();
my $jw01 = read_file("$root/jw/jw_01_globals.ino");
my $jw02 = read_file("$root/jw/jw_02_ble.ino");
my $jw05 = read_file("$root/jw/jw_05_loop2.ino");
my $jt01 = read_file("$root/jt/jt_01_globals_ble_house.ino");
my $jt11 = read_file("$root/jt/jt_11_chat_ble_net.ino");
my $jt05 = read_file("$root/jt/jt_05_loop.ino");
my $jp01 = read_file("$root/jp/alarmclock/alarmclock_01_globals_clock_ble.ino");
my $jp02 = read_file("$root/jp/alarmclock/alarmclock_02_ble_handlers_wifi_setup.ino");
my $ble2 = read_file("$root/lib/JawnOS/Domain/Ble2.pm");

like($jw01, qr/static volatile uint16_t ble_conn_handle = 0;/, 'the watch keeps the live connection handle');
like($jw01, qr/static volatile bool ble_conn_handle_ok = false;/, 'and whether the handle is valid');
like($jw01, qr/#define BLE_RSSI_INTERVAL_MS 15000UL/, 'the watch asks for RSSI every fifteen seconds');
like($jw02, qr/ble_conn_handle = \(uint16_t\)pServer->getConnId\(\);/, 'onConnect records the NimBLE connection handle');
like($jw02, qr/ble_gap_conn_rssi\(\(uint16_t\)ble_conn_handle, &rssi\)/, 'the watch reads the live connection RSSI');
unlike($jw02, qr/esp_ble_gap_read_rssi/, 'the NimBLE board does not use the Bluedroid API');
like($jw02, qr/msg\["type"\] = "ble_rssi";/, 'the watch builds a ble_rssi message');
like($jw02, qr/msg\["edt"\] = "watch";/, 'naming the watch purpose');
like($jw02, qr/msg\["chip_id"\] = chip_id_maker\(\);/, 'and its chip id');
like($jw02, qr/msg\["rssi"\] = \(int\)rssi;/, 'and the measured RSSI');
like($jw05, qr/ble_rssi_tick\(\);/, 'loop2 drives the RSSI tick');

like($jt01, qr/static volatile uint16_t ble_conn_handle = 0;/, 'the deck keeps the live connection handle');
like($jt01, qr/ble_conn_handle = \(uint16_t\)pServer->getConnId\(\);/, 'the deck records it on connect');
like($jt01, qr/ble_gap_conn_rssi\(\(uint16_t\)ble_conn_handle, &rssi\)/, 'the deck reads the live connection RSSI');
like($jt01, qr/msg\["type"\] = "ble_rssi";/, 'the deck builds a ble_rssi message');
like($jt01, qr/msg\["edt"\] = "teletype";/, 'naming the deck purpose');
like($jt01, qr/msg\["rssi"\] = \(int\)rssi;/, 'and the measured RSSI');
like($jt05, qr/ble_rssi_tick\(\);/, 'the deck loop drives the RSSI tick');

like($jp01, qr/static volatile bool ble_rssi_ready = false;/, 'the Pico keeps an RSSI result slot');
like($jp01, qr/static btstack_packet_callback_registration_t ble_rssi_reg;/, 'and an HCI event registration');
like($jp02, qr/static void ble_rssi_handler\(/, 'the Pico registers a BLE RSSI event handler');
like($jp02, qr/hci_event_command_complete_get_command_opcode\(packet\) != HCI_OPCODE_HCI_READ_RSSI/, 'it matches the Read RSSI command complete');
like($jp02, qr/const uint8_t \*rp = hci_event_command_complete_get_return_parameters\(packet\);/, 'it reads the return parameters');
like($jp02, qr/int8_t rssi = \(int8_t\)rp\[3\];/, 'and takes the signed RSSI byte');
like($jp02, qr/hci_send_cmd\(&hci_read_rssi, ble_con_handle\)/, 'the Pico asks BTstack for the live RSSI');
like($jp02, qr/\\"type\\":\\"ble_rssi\\"/, 'the Pico reports a ble_rssi message');
like($jp02, qr/\\"edt\\":\\"microcontroller\\"/, 'naming the microcontroller purpose');
like($jp02, qr/hci_add_event_handler\(&ble_rssi_reg\)/, 'ble_start registers the handler');
like($jp02, qr/ble_rssi_tick\(\);/, 'ble_loop drives the RSSI tick');

like($ble2, qr/\$type eq 'ble_rssi'/, 'the manager handles the ble_rssi message type');
like($ble2, qr/&subs::ble_rssi_record\(\{/, 'and records the reading in the anchor sighting');

require JawnOS::Domain::Network;
require JawnOS::Domain::Ble;
require JawnOS::Domain::Ble2;
my $recorded;
my $seen;
{
	local *subs::ble_device_record = sub { $seen = $_[0]; return { ok => 1 }; };
	local *subs::firmware_version_note = sub { return 1; };
	local *subs::ble_rssi_record = sub { $recorded = $_[0]; return { ok => 1 }; };
	&subs::ble_message_processor(
		'{"type":"ble_rssi","chip_id":"4929592","edt":"watch","rssi":-58,"version":"0.1.2326"}',
		'AA:BB:CC:DD:EE:01'
	);
}
is($recorded->{'chip_id'}, '4929592', 'the manager records the reporting chip');
is($recorded->{'rssi'}, -58, 'with the signed RSSI');
is($recorded->{'samples'}, 1, 'and as one fresh sample');
is($seen->{'chip_id'}, '4929592', 'the sighting names the device');
is($seen->{'edt'}, 'watch', 'and its purpose');
$recorded = undef;
{
	local *subs::ble_device_record = sub { $seen = $_[0]; return { ok => 1 }; };
	local *subs::firmware_version_note = sub { return 1; };
	local *subs::ble_rssi_record = sub { $recorded = $_[0]; return { ok => 1 }; };
	&subs::ble_message_processor('{"type":"ble_rssi","chip_id":"x","rssi":5}', 'AA:BB');
}
ok(!defined $recorded, 'an impossible positive RSSI is not recorded');

done_testing();
