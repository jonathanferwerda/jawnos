# tests-for: jt/jt_01_globals_ble_house.ino jt/jt_07_lorawan_house_net.ino jt/jt_11_chat_ble_net.ino jt/jt_13_config_files.ino perl/watch.pl lib/JawnOS/Manager/Part35.pm
# covers:    The deck's Pen page can address the Guide instead of a Pen
#            conversation. The typed turn is a voice_brain turn whose answer is
#            handed back through reply_sink rather than spoken, so the room
#            shows it in the HTTP reply. A Pen turn names its conversation, and
#            Now Me hands the deck the conversation list to pick from.

use strict;
use warnings;
no warnings 'once';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);
use RepoSource;

my $root = repo_root();
my $watch  = read_file("$root/perl/watch.pl");
my $part35 = read_file("$root/lib/JawnOS/Manager/Part35.pm");
my $jt_01  = read_file("$root/jt/jt_01_globals_ble_house.ino");
my $jt_07  = read_file("$root/jt/jt_07_lorawan_house_net.ino");
my $jt_11  = read_file("$root/jt/jt_11_chat_ble_net.ino");
my $jt_13  = read_file("$root/jt/jt_13_config_files.ino");

# --- the Guide route ---------------------------------------------------------
my $guide_at = index($watch, "get '/teletype/guide'");
ok($guide_at >= 0, '/teletype/guide is registered');
my $guide_block = $guide_at >= 0 ? substr($watch, $guide_at, 1600) : '';
like($guide_block, qr/&embeddedAuthorizer\(\$c\)/,
	'the Guide route is behind embeddedAuthorizer');
like($guide_block, qr/reply_sink => sub \{ \$reply = \$_\[0\] if defined \$_\[0\] \}/,
	'the answer is caught by reply_sink');
like($guide_block, qr/&subs::voice_brain\(\$text, \\%meta\)/,
	'and comes from voice_brain');
like($guide_block, qr/\$meta\{'chip_id'\}|\bchip_id => \$c->param\('chip_id'\)/,
	'the turn carries the deck chip id');
like($guide_block, qr/edt => 'teletype'/, 'and the teletype surface');

# --- the Pen route names its conversation ------------------------------------
my $pen_at = index($watch, "get '/teletype/pen'");
ok($pen_at >= 0, '/teletype/pen is still registered');
my $pen_block = $pen_at >= 0 ? substr($watch, $pen_at, 900) : '';
like($pen_block, qr/&embeddedAuthorizer\(\$c\)/,
	'the Pen route is behind embeddedAuthorizer');
like($pen_block, qr/conversation_uuid => \$conversation_uuid/,
	'the Pen route hands the chosen conversation to pen_message');
like($pen_block, qr/conversation_uuid => \$conversation_uuid,\n/,
	'and files the message in that conversation');
like($pen_block, qr/&subs::pen_message\(/, 'and still calls pen_message');

# --- Now Me publishes the conversation list ----------------------------------
like($part35, qr/\{'__specs'\}->\{'pen'\}->\{'room_names'\}/,
	'now_me publishes the Pen room names');
like($part35, qr/\{'__specs'\}->\{'pen'\}->\{'room_uuids'\}/,
	'and their UUIDs');
like($part35, qr/chatbot_conversations/, 'read from the mail chatbot_conversations setting');
like($part35, qr/\{'__specs'\}->\{'pen'\}->\{'default'\}/,
	'with the saved default conversation');

# --- the deck sends both shapes ---------------------------------------------
like($jt_01, qr/String pen_target = "pen";/, 'the deck keeps the Pen target');
like($jt_01, qr/String pen_room_uuid = "";/, 'and the chosen conversation');
like($jt_13, qr/conf\["pen_target"\] = pen_target;/, 'configSave persists the target');
like($jt_13, qr/conf\["pen_room_uuid"\] = pen_room_uuid;/, 'and the conversation');
like($jt_11, qr/lv_dropdown_set_options\(target_dd, "Guide\\nPen\\n"\);/,
	'the Pen page offers Guide and Pen');
like($jt_07, qr{/teletype/guide\?message=}, 'the deck can call /teletype/guide');
like($jt_07, qr{/teletype/pen\?message=}, 'and /teletype/pen');
like($jt_07, qr/&conversation_uuid=" \+ urlEncode\(pen_room_uuid\)/,
	'with the conversation UUID when one is picked');
like($jt_07, qr/https\.setTimeout\(30000\);/,
	'a model turn is not cut off by the default deadline');

done_testing();
