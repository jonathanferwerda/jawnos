# tests-for: jt/jt_20_espnow.ino jw/jw_21_espnow.ino jt/jt.ino jw/jw.ino jt/jt_01_globals_ble_house.ino jw/jw_01_globals.ino jt/jt_03_setup.ino jt/jt_05_loop.ino jw/jw_03_setup.ino jw/jw_04_loop.ino jw/jw_13_serial_lowpower.ino
# covers:    ESP-NOW peer mesh between the T-Deck (jt_20) and T-Watch (jw_21):
#            the shared packed JWNP v1 ping/pong protocol, on-demand init only
#            when WiFi already has a mode, broadcast peer, periodic ping,
#            loop-side logging/reply (callback stays allocation/log free),
#            status counters and console commands on both boards.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);
use RepoSource;

my $root = repo_root();
my $jt20      = read_file("$root/jt/jt_20_espnow.ino");
my $jw21      = read_file("$root/jw/jw_21_espnow.ino");
my $jt_index  = read_file("$root/jt/jt.ino");
my $jw_index  = read_file("$root/jw/jw.ino");
my $jt_glob   = read_file("$root/jt/jt_01_globals_ble_house.ino");
my $jw_glob   = read_file("$root/jw/jw_01_globals.ino");
my $jt_setup  = read_file("$root/jt/jt_03_setup.ino");
my $jw_setup  = read_file("$root/jw/jw_03_setup.ino");
my $jt_loop   = read_file("$root/jt/jt_05_loop.ino");
my $jw_loop   = read_file("$root/jw/jw_04_loop.ino");
my $jw_serial = read_file("$root/jw/jw_13_serial_lowpower.ino");

# --- shared protocol constants and packed layout -----------------------------
my @constants = qw(
	ESPNOW_MAGIC ESPNOW_VERSION ESPNOW_KIND_PING ESPNOW_KIND_PONG
	ESPNOW_PURPOSE_WATCH ESPNOW_PURPOSE_DECK ESPNOW_CHIP_ID_LEN
	ESPNOW_PING_INTERVAL_MS ESPNOW_INIT_RETRY_MS
	ESPNOW_PEER_SLOTS ESPNOW_PEER_LEASE_MS
);
for my $name (@constants) {
	my ($a) = $jt20 =~ /^#define\s+\Q$name\E\s+(\S+)/m;
	my ($b) = $jw21 =~ /^#define\s+\Q$name\E\s+(\S+)/m;
	ok(defined $a, "deck defines $name");
	is($a, $b, "both sides define $name identically");
}
like($jt20, qr/#define ESPNOW_MAGIC\s+0x4A574E50UL/, 'the magic spells JWNP');
like($jw21, qr/#define ESPNOW_MAGIC\s+0x4A574E50UL/, 'the magic spells JWNP on the watch too');
like($jt20, qr/#define ESPNOW_VERSION\s+1\b/, 'protocol version is 1');
like($jt20, qr/#define ESPNOW_KIND_PING\s+1\b/, 'kind 1 is ping');
like($jt20, qr/#define ESPNOW_KIND_PONG\s+2\b/, 'kind 2 is pong');
like($jt20, qr/#define ESPNOW_PURPOSE_WATCH\s+1\b/, 'purpose 1 is watch');
like($jt20, qr/#define ESPNOW_PURPOSE_DECK\s+2\b/, 'purpose 2 is deck');

for my $case ([ 'deck', $jt20, 'ESPNOW_PURPOSE_DECK' ],
              [ 'watch', $jw21, 'ESPNOW_PURPOSE_WATCH' ]) {
	my ($name, $src, $purpose) = @$case;

	like($src, qr/#include <esp_now\.h>/, "$name includes esp_now.h");
	like($src, qr/#include <esp_wifi\.h>/, "$name includes esp_wifi.h");
	like($src, qr/little-endian/i, "$name documents the little-endian layout");

	my ($body) = $src =~ /typedef struct __attribute__\(\(packed\)\)\s*\{(.*?)\}\s*EspNowMeshPacket;/s;
	ok($body, "$name has the packed EspNowMeshPacket struct") or next;
	like($body, qr/uint32_t\s+magic;/, 'magic is uint32');
	like($body, qr/uint8_t\s+version;/, 'version is uint8');
	like($body, qr/uint8_t\s+kind;/, 'kind is uint8');
	like($body, qr/uint8_t\s+purpose;/, 'purpose is uint8');
	like($body, qr/char\s+chip_id\[ESPNOW_CHIP_ID_LEN\];/, 'chip id is a fixed ASCII buffer');
	like($body, qr/uint16_t\s+origin;/, 'origin is uint16');
	like($body, qr/uint32_t\s+seq;/, 'seq is uint32');
	like($body, qr/uint32_t\s+uptime_ms;/, 'uptime is uint32');
	my @at;
	for my $field (qw(magic version kind purpose chip_id origin seq uptime_ms)) {
		my $pos = index($body, $field);
		ok($pos >= 0, "$name struct carries $field");
		push @at, $pos;
	}
	is_deeply(\@at, [ sort { $a <=> $b } @at ], "$name fields keep the shared order");
	like($src, qr/static_assert\(sizeof\(EspNowMeshPacket\) <= 250/, "$name pins the packet under the 250-byte limit");
	like($src, qr/pkt\.purpose = $purpose;/, "$name stamps its own purpose");
	like($src, qr/pkt\.chip_id/, "$name fills chip_id from chip_id_maker");
	like($src, qr/chip_id_maker\(\)/, "$name uses the house chip id");

	like($src, qr/esp_now_init\(\)/, "$name initialises ESP-NOW on demand");
	like($src, qr/esp_now_register_recv_cb\(espnow_on_recv\)/, "$name registers the receive callback");
	like($src, qr/esp_now_register_send_cb\(espnow_on_sent\)/, "$name registers the send callback");
	like($src, qr/ESPNOW_BROADCAST\[6\] = \{0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF\}/, "$name uses the broadcast peer");
	like($src, qr/esp_now_add_peer\(&peer\)/, "$name adds the broadcast peer");
	like($src, qr/peer\.channel = 0;/, "$name follows the current channel");
	like($src, qr/peer\.ifidx = WIFI_IF_STA;/, "$name uses the default station interface");
	like($src, qr/peer\.encrypt = false;/, "$name disables peer encryption");
	like($src, qr/esp_now_send\(ESPNOW_BROADCAST/, "$name sends to the broadcast peer");

	like($src, qr/WiFi\.getMode\(\) == WIFI_OFF/, "$name waits for WiFi instead of starting it");
	unlike($src, qr/WiFi\.(?:mode|begin)\s*\(/, "$name never changes the WiFi mode or joins");
	like($src, qr/now - espnow_last_ping >= ESPNOW_PING_INTERVAL_MS/, "$name has the periodic ping guard");
	like($src, qr/ESPNOW_INIT_RETRY_MS/, "$name retries init periodically");
	like($src, qr/espnow_handle_rx\(\);/, "$name drains received packets from the loop");
	like($src, qr/espnow_send_kind\(ESPNOW_KIND_PONG\);/, "$name answers a ping with a pong");
	like($src, qr/\[espnow\] ready /, "$name logs readiness");
	like($src, qr/\[espnow\] tx ping seq=%u/, "$name logs outgoing pings");
	like($src, qr/\[espnow\] rx %s from=%s chip=%s purpose=%u rssi=%d/, "$name logs receives with source, chip, purpose and RSSI");
	like($src, qr/espnow_rx_ping/, "$name counts received pings");
	like($src, qr/espnow_rx_pong/, "$name counts received pongs");
	like($src, qr/espnow_tx/, "$name counts sent packets");
	like($src, qr/espnow_last_rssi/, "$name keeps the last RSSI");
	like($src, qr/\[espnow\] status .*espnow_rx_ping.*espnow_rx_pong.*espnow_tx.*espnow_last_rssi/s, "$name status prints all counters");

	like($src, qr/typedef struct \{.*?\} EspNowPeer;/s, "$name keeps a peer snapshot table");
	like($src, qr/static EspNowPeer espnow_peers\[ESPNOW_PEER_SLOTS\]/, "$name sizes the peer table");
	like($src, qr/static void espnow_peer_record\(/, "$name records a peer on the loop side");
	like($src, qr/void espnow_status_json\(JSONVar &g\)/, "$name reports ESP-NOW state as JSON for /device_query");
	like($src, qr/g\["espnow"\] = espnow_on \? "on" : "off";/, "$name reports its on/off state");
	like($src, qr/g\["espnow_ready"\] = espnow_ready \? 1 : 0;/, "$name reports readiness");
	like($src, qr/g\["espnow_peers"\] = peers;/, "$name reports the peer array");
	like($src, qr/p\["chip_id"\] = String\(espnow_peers\[i\]\.chip\);/, "$name reports each peer chip id");
	like($src, qr/p\["rssi"\] = \(int\)espnow_peers\[i\]\.rssi;/, "$name reports each peer RSSI");
	like($src, qr/p\["age_ms"\] = \(unsigned long\)age;/, "$name reports each peer age");
	like($src, qr/age > ESPNOW_PEER_LEASE_MS/, "$name drops peers past the lease");
	like($src, qr/espnow_peer_record\(snap\.mac, snap\.chip, snap\.purpose, snap\.kind,/, "$name updates the table from the loop receive drain");

	my ($cb) = $src =~ /(static void espnow_on_recv\(.*?\n\})/s;
	ok($cb, "$name has the receive callback body") or next;
	like($cb, qr/const esp_now_recv_info_t \*info/, 'the callback uses the IDF 5.5 recv info signature');
	like($cb, qr/info->src_addr/, 'the callback reads the source address');
	like($cb, qr/info->rx_ctrl->rssi/, 'the callback reads the RSSI');
	unlike($cb, qr/\b(?:Serial|deckLog|espnow_log|delay|vTaskDelay|malloc|calloc|realloc|free|String)\b/,
		'the callback does not log, allocate or block');
	unlike($cb, qr/esp_now_send\(/, 'the callback does not send; the loop answers');
	like($src, qr/\[\s*espnow\s*\]/, 'the log prefix is consistent');
}

# --- wiring: globals prototypes, setup, loop, console, index parts ----------
for my $pair ([ 'deck', $jt_glob, $jt_setup, $jt_loop ],
              [ 'watch', $jw_glob, $jw_setup, $jw_loop ]) {
	my ($name, $glob, $setup, $loop) = @$pair;
	for my $proto (qw(espnow_setup espnow_loop espnow_send_ping espnow_status espnow_set_enabled espnow_status_json)) {
		like($glob, qr/void \Q$proto\E\([^)]*\);/, "$name declares $proto in globals");
	}
	like($setup, qr/\bespnow_setup\(\);/, "$name setup starts ESP-NOW");
	ok(index($setup, 'configRestore();') >= 0 &&
	   index($setup, 'configRestore();') < index($setup, 'espnow_setup();'),
		"$name starts ESP-NOW after configRestore");
	like($loop, qr/\bespnow_loop\(\);/, "$name loop ticks ESP-NOW once per pass");
}

like($jt_setup, qr/espnow_status_json\(g\);/, 'the deck /device_query reports ESP-NOW state and peers');
like($jw_setup, qr/espnow_status_json\(g\);/, 'the watch /device_query reports ESP-NOW state and peers');

like($jt_loop, qr/hostLine\.startsWith\("JAWNESPNOW"\)/, 'the deck console accepts JAWNESPNOW');
like($jt_loop, qr/arg == "ping"/, 'the deck console accepts JAWNESPNOW ping');
like($jt_loop, qr/arg == "on" \|\| arg == "off"/, 'the deck console accepts JAWNESPNOW on|off');
like($jt_loop, qr/espnow_send_ping\(\);/, 'the deck console triggers an immediate ping');
like($jt_loop, qr/espnow_status\(\);/, 'the deck console prints status');
like($jt_loop, qr/espnow_set_enabled\(/, 'the deck console toggles ESP-NOW');

like($jw_serial, qr/line == "espnow" \|\| line == "espnow status"/, 'the watch console accepts espnow status');
like($jw_serial, qr/line == "espnow ping"/, 'the watch console accepts espnow ping');
like($jw_serial, qr/line == "espnow on" \|\| line == "espnow off"/, 'the watch console accepts espnow on|off');
like($jw_serial, qr/espnow_send_ping\(\);/, 'the watch console triggers an immediate ping');
like($jw_serial, qr/espnow_status\(\);/, 'the watch console prints status');
like($jw_serial, qr/espnow_set_enabled\(/, 'the watch console toggles ESP-NOW');

like($jt_index, qr/jt_20_espnow\.ino/, 'the deck index names the ESP-NOW part');
like($jw_index, qr/jw_21_espnow\.ino/, 'the watch index names the ESP-NOW part');

done_testing();
