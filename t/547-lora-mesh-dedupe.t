# tests-for: jt/jt_02_lorawan_radio_gps.ino jt/jt_06_ui_lora_keypad.ino perl/watch.pl lib/JawnOS/Controller/watch_misc.pm
# covers:    A raw 433 MHz mesh chat is filed once, not once per receiver. The
#            deck stamps every chat it broadcasts with a sender id and its clock;
#            a receiver remembers the last few ids and skips one it has already
#            filed, and posts contact=lora/transport=mesh so the row lands on the
#            LoRa thread. The queue refuses a payload too big for RadioLib's
#            packet. The house hashes the same id into the mailbox uuid, so a
#            second copy (an echo or a retry) finds its row and is skipped; the
#            LoRaWAN webhook does the same with the network's deduplication_id.
#            These are source-pattern checks, not a live HTTP exchange.

use strict;
use warnings;
no warnings 'once';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);
use RepoSource;

my $root = repo_root();
my $jt_radio = read_file("$root/jt/jt_02_lorawan_radio_gps.ino");
my $jt_key   = read_file("$root/jt/jt_06_ui_lora_keypad.ino");
my $watch    = read_file("$root/perl/watch.pl");
my $webhook  = read_file("$root/lib/JawnOS/Controller/watch_misc.pm");

# --- the deck stamps a chat it sends -----------------------------------------
my ($broadcast) = $jt_key =~ /(void loraChatBroadcast\(.*?\n\}\n)/s;
ok($broadcast, 'loraChatBroadcast was found');
like($broadcast, qr/msg\["i"\]/, 'the broadcast carries a message id (i)');
like($broadcast, qr/msg\["t"\]/, 'and the sender clock (t)');
like($broadcast, qr/chip_id_maker\(\)/, 'the id starts with the chip id');
like($jt_key, qr/static uint32_t lora_msg_counter = 0;/,
	'a per-boot counter makes the id unique');

# --- the deck dedupes a received chat and files it on the LoRa thread --------
# The packet handling (dedupe, filing) sits in loraDispatchPacket so a message
# rebuilt from long-chat fragments takes the same path as a one-frame chat.
my ($readradio) = $jt_key =~ /(static void loraDispatchPacket\(.*?\n\}\n)/s;
ok($readradio, 'loraDispatchPacket was found');
like($jt_key, qr/static String lora_seen_ids\[8\];/, 'an 8-slot ring of seen ids exists');
like($jt_key, qr/static uint8_t lora_seen_head = 0;/, 'with a head');
like($jt_key, qr/static bool loraSeen\(/, 'and a membership helper');
like($jt_key, qr/static void loraRemember\(/, 'and a remember helper');
like($readradio, qr/String id = \(const char \*\)js\["i"\];/, 'the id is read off the packet');
like($readradio, qr/loraSeen\(id\)/, 'a received chat is checked against the ring');
like($readradio, qr/loraRemember\(id\)/, 'and a new one is remembered');
like($readradio, qr/&uuid=" \+ urlEncode\(id\) \+ "&contact=lora&transport=mesh/,
	'the chat POST carries the id, contact=lora and transport=mesh');
like($readradio, qr/if \(id\.length\(\)\) \{ loraRemember\(id\); \}/,
	'an id-less packet still files, for compatibility');

# --- the queue refuses a payload too big for the radio -----------------------
my ($queue) = $jt_radio =~ /(static bool loraQueuePayload\(.*?\n\}\n)/s;
ok($queue, 'loraQueuePayload was found');
like($queue, qr/payload\.length\(\) > 240/, 'it bounds the payload at 240 bytes');
like($queue, qr/exceeds the 240-byte limit; dropped/, 'and says so when it drops one');
my $bound_at = index($queue, 'payload.length() > 240');
my $cad_at   = index($queue, 'radio.scanChannel()');
ok($bound_at >= 0 && $cad_at > $bound_at, 'the bound is checked before the channel scan');

# --- the house files each id once --------------------------------------------
like($watch, qr/use Digest::SHA qw\(sha256_hex\);/, 'watch.pl imports sha256_hex');
my ($chat) = $watch =~ /(any '\/watch\/chat_received'.*?\n\};\n)/s;
ok($chat, 'the /watch/chat_received route was found');
like($chat, qr/my \$id = \$c->param\('uuid'\);/, 'it reads the message id from uuid');
like($chat, qr/sha256_hex\(\$id\)/, 'and hashes it');
like($chat, qr/select uuid from mailbox where uuid = \?/, 'looks the row up before inserting');
like($chat, qr/if \(\$dupe\) \{\s*\n\s*\$log->debug/, 'a duplicate is recognized');
my $dupe_at   = index($chat, 'if ($dupe)');
my $insert_at = index($chat, "&subs::db_insert('mailbox'");
ok($dupe_at >= 0 && $insert_at > $dupe_at, 'the duplicate test returns before the insert');
like($chat, qr/transport eq 'mesh'/, 'the LoRa test includes transport=mesh');
like($chat, qr/my \$lo_radio = .*transport eq 'mesh'/,
	'so a raw-mesh post lands on the LoRa thread');

# --- the LoRaWAN webhook does the same ---------------------------------------
like($webhook, qr/use Digest::SHA qw\(sha256_hex\);/, 'the webhook imports sha256_hex');
like($webhook, qr/deduplication_id/, 'it accepts the network deduplication_id');
like($webhook, qr/sha256_hex\(\$dedupe_id\)/, 'and hashes it');
like($webhook, qr/select uuid from mailbox where uuid = \?/,
	'to find an already-filed uplink');
like($webhook, qr/return \$c->render\(json => \{ ok => 1, uuid => \$uuid \}\) if \$dupe;/,
	'a repeat is answered without a second insert');
like($webhook, qr/secure_compare\(\$token/, 'the token check is unchanged');

done_testing();
