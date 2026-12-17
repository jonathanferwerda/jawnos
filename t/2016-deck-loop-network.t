# tests-for: jt/jt_01_globals_ble_house.ino jt/jt_04_gps_wifi_helpers.ino jt/jt_05_loop.ino jt/jt_07_lorawan_house_net.ino jt/jt_08_display_touch_rooms.ino jt/jt_10_remote_auth.ino
# covers:    The deck's loop serves /device_query once per pass, so a TLS round
#            trip taken there is the house's latency. A Now Me push fetched the
#            room over HTTPS on the loop (seconds on a slow or absent house), a
#            room draw did the same through call_the_president(), a Pen/Guide
#            turn waited on a language model with the panel frozen, and the wss
#            dial after a push spent a 2 s connect plus a 3 s handshake. The
#            fetch now runs on a core-0 worker; the loop enqueues a URL, keeps
#            serving, and applies the body (LVGL only on the UI core). One room
#            fetch is in flight, a stale generation is discarded, and the dial a
#            push asks for waits for the dark panel like the existing retry.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);
use RepoSource;

my $root = repo_root();
my $jt_globals = read_file("$root/jt/jt_01_globals_ble_house.ino");
my $jt_help    = read_file("$root/jt/jt_04_gps_wifi_helpers.ino");
my $jt_loop    = read_file("$root/jt/jt_05_loop.ino");
my $jt_net     = read_file("$root/jt/jt_07_lorawan_house_net.ino");
my $jt_face    = read_file("$root/jt/jt_08_display_touch_rooms.ino");
my $jt_auth    = read_file("$root/jt/jt_10_remote_auth.ino");

# --- the loop no longer performs an HTTPS request -----------------------------
unlike($jt_loop, qr/https_request\s*\(/,
	'no HTTPS request is made on the loop');
like($jt_loop, qr/deck_net_poll\(\);/,
	'and it drains finished background work every pass');
unlike($jt_face, qr/=\s*https_request\(/,
	'the room entry point does not fetch over HTTPS on the loop');

# --- one worker on core 0 owns the fetch --------------------------------------
my ($worker) = $jt_help =~ /(static void deck_net_worker\(void \*pv\) \{.*?\n\}\n)/s;
ok($worker, 'the core-0 network worker was found');
like($worker, qr/https_request\(url\)/, 'it performs the request off the loop');
like($jt_help, qr/xTaskCreatePinnedToCore\(deck_net_worker, "NetFetch", 8192, NULL, 1, NULL, 0\)/,
	'the worker is pinned to core 0, away from LVGL and the loop');
like($jt_help, qr/if \(deck_net_room_busy\) \{ return false; \}/,
	'only one room fetch is given to the worker at a time');
like($jt_help, qr/if \(now_me\) \{[\s\S]{0,300}?deck_net_room_gen/,
	'a Now Me push invalidates the fetch already in flight');
like($jt_help, qr/if \(res->gen != deck_net_room_gen\)/,
	'a stale result is discarded instead of drawn');
like($jt_help, qr/deck_room_payload_apply\(res->body, res->now_me\);/,
	'and a fresh room body is handed to the loop to apply');

# --- the room's entry point only enqueues -------------------------------------
my ($president) = $jt_face =~ /(void call_the_president\([^)]*\) \{.*?\n\}\n)/s;
ok($president, 'call_the_president() was found');
like($president, qr/deck_net_room_fetch\(false\)/,
	'the room fetch is handed to the worker');
unlike($president, qr/https_request/, 'and it never fetches inline');

my ($apply) = $jt_face =~ /(static void deck_room_payload_apply\(.*?\n\}\n)/s;
ok($apply, 'the room apply was found');
like($apply, qr/before_me = body;/, 'it adopts the fetched body');
like($apply, qr/if \(now_me\) \{[\s\S]{0,200}?authorization_pusher\(before_me\);/,
	'a Now Me push files its payload once the body names the house');
like($apply, qr/presidents_buttons\(\);/, 'and redraws the room on the UI core');

# --- a Now Me push asks for the socket, it does not dial it -------------------
like($jt_loop, qr/now_me_requested\) \{[\s\S]{0,400}?deck_net_room_fetch\(true\);/,
	'the /now_me route asks the worker for the room');
unlike($jt_loop, qr/now_me_requested\) \{[\s\S]{0,1200}?tauth_connect\(\)/,
	'and does not dial the control socket on the loop');
like($jt_loop, qr/now_me_requested\) \{[\s\S]{0,900}?tauth_request_connect_dark\(\);/,
	'it asks for the dial instead');
like($jt_loop, qr/homebase_down_until = 0;[\s\S]{0,500}?tauth_request_connect_dark\(\);/,
	'a House-machine switch asks for the same deferred dial');
like($jt_loop, qr/!tauth_connect_dark_only \|\| screenAsleep/,
	'a push-requested dial waits for the dark panel');

my ($dark) = $jt_auth =~ /(static void tauth_request_connect_dark\(\) \{.*?\n\}\n)/s;
ok($dark, 'the deferred-dial request was found');
like($dark, qr/tauth_connect_dark_only = true;/, 'it marks the dial dark-only');
like($dark, qr/tauth_connect_pending = true;/, 'and asks loop() to make it');
unlike($dark, qr/tauth_connect\(\)/, 'without dialing on the caller');
like($jt_globals, qr/static bool tauth_connect_dark_only = false;/,
	'the gate is declared with the other auth state');

# --- the room retry hands its fetch off too -----------------------------------
like($jt_loop, qr/room_ask_tries = 0;[\s\S]{0,300}?deck_net_room_fetch\(false\);/,
	'the missing-room retry fetches on the worker');

# --- a Pen/Guide turn no longer freezes the panel -----------------------------
my ($send) = $jt_net =~ /(static void roomInputSend\(lv_event_t \*e\) \{.*?\n\}\n)/s;
ok($send, 'roomInputSend() was found');
unlike($send, qr/https_request/, 'a typed message no longer blocks on HTTPS');
like($send, qr/deck_net_post\(request\);/, 'a chat line is posted in the background');
like($send, qr/deck_net_turn_fetch\(request, "Guide"\);/, 'a Guide turn runs on the worker');
like($send, qr/deck_net_turn_fetch\(request, "Pen"\);/, 'and so does a Pen turn');

my ($turn) = $jt_net =~ /(static void deck_turn_payload_apply\(.*?\n\}\n)/s;
ok($turn, 'the turn reply apply was found');
like($turn, qr/chat_text_writer\("Guide",/, 'a Guide reply is drawn by loop()');
like($turn, qr/chat_text_writer\("Pen",/, 'and so is a Pen reply');
like($jt_globals, qr/static void deck_turn_payload_apply\(const String &tag, const String &body\);/,
	'the apply is declared for the worker poll');

# --- a LoRa downlink report is fire and forget --------------------------------
my ($lora) = $jt_net =~ /(int16_t lorawanSend\(const String& text, bool confirmed\) \{.*?\n\}\n)/s;
ok($lora, 'lorawanSend() was found');
unlike($lora, qr/https_request/, 'reporting a downlink does not block the sender');
like($lora, qr/deck_net_post\(request\);/, 'it is queued for the worker');

done_testing();
