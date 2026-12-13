# tests-for: templates/pen/sections.html.ep templates/pen/config.html.ep templates/pen/conversation.html.ep templates/apps/pen.html.ep public/js/manager/pen.js public/js/mailbox.js lib/JawnOS/Domain/Sent.pm
# covers:    Choosing a Pen conversation, and following its thread. The
#           conversations are a plain full-width list: pressing a row opens
#           it, the current row wears a Current badge and an edge bar, and
#           New conversation starts one and opens its configuration panel
#           inside the chat (the bar's Edit button toggles that panel; the
#           hamburger still switches between the list and the thread). A new
#           message autoscrolls
#           only while the window is pinned to the foot; reading up the
#           thread holds the scroll and raises the New message pill,
#           which the foot, a press, or sending drops again. A cast
#           speaker is told the room's read-only helpers answer when
#           addressed by name (t/1233 covers the invocation itself).

use strict;
use warnings;
use utf8;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use File::Slurp qw(read_file);
use JawnOSTest;
use RepoSource;

my $root = repo_root();
my $sections = read_file("$root/templates/pen/sections.html.ep");
my $conv     = read_file("$root/templates/pen/conversation.html.ep");
my $pen_tpl  = read_file("$root/templates/apps/pen.html.ep");
my $pen_js   = read_file("$root/public/js/manager/pen.js");
my $mail_js  = read_file("$root/public/js/mailbox.js");
my $sent     = read_file("$root/lib/JawnOS/Domain/Sent.pm");

# ---------------------------------------------------------------- choosing
like($sections, qr/class="pen_conv_row/, 'the conversations are a plain list of rows');
like($sections, qr/class="pen_current_badge"/, 'the current conversation row wears a Current badge');
like($sections, qr/id="pen_new_conversation"/, 'and the list carries a New conversation button');
like($sections, qr/\$is_current = \(\$uuid eq \$current_uuid\)/,
	'the badge rides only on the selected row');
like($pen_tpl, qr/\.pen_conv_row\.selected \{[^}]*box-shadow:inset 4px 0 0/,
	'and the selected row carries an edge bar in the Pen panel');
like($pen_tpl, qr/\.pen_conv_row \{ display:flex;/,
	'with each row a full-width flex line (avatar, name and meta, badge, stop, edit, delete)');
like($pen_tpl, qr/#mail_sidebar \{[^}]*padding-top:8px;/,
	'and the list sits right under the top bar, no dead gap above Conversations');
like($sections, qr/&subs::ui\('Solo Pen'\)/,
	'an unnamed room falls back to an automatic name in the list');
like($pen_js, qr/\$\(document\)\.on\('click', '\.pen_conv_row'/,
	'pressing a row opens its conversation');
like($pen_js, qr/closest\('\.pen_conv_delete, \.pen_conv_edit, \.pen_conv_stop'\)/,
	'except on its delete, edit and stop controls, so they never switch by accident');
like($pen_js, qr/\$\(document\)\.on\('click', '#pen_new_conversation'/,
	'New conversation creates, selects, and opens the panel');
like($pen_js, qr/function penConfigToggle\(el\)/,
	'the bar Edit button toggles the in-chat configuration panel');
like($pen_tpl, qr/id="pen_config_panel"/, 'which sits inside the chat, where the thread was');
like($pen_js, qr/function penConfigShow\(el, show\)/,
	'and opening it puts the list away, the hamburger\'s job undone');

# ---------------------------------------------------------------- following
like($conv, qr/id="pen_new_pill" class="pen_new_pill" hidden/,
	'the conversation carries the hidden New message pill');
like($conv, qr/&subs::ui\('New message'\)/, 'worded New message, translatable');
like($pen_tpl, qr/\.pen_new_pill\[hidden\] \{ display:none !important; \}/,
	'hidden until a message lands while reading up');
like($pen_js, qr/function penIsPinned\(el\)/, 'pen.js answers whether a Pen window is pinned to the foot');
like($pen_js, qr/function penMailArrived\(el, wasPinned\)/, 'and is told of each arrival');
like($pen_js, qr/\$\(document\)\.on\('click', '\.pen_new_pill'/,
	'the pill is pressable');
like($pen_js, qr/scrollTop\(box\[0\]\.scrollHeight\)/, 'and pressing it goes to the foot');
like($pen_js, qr/send_st\.penPinned = true/, 'sending a line of your own re-pins the thread');

my $pinned_checks = () = $mail_js =~ /penIsPinned\(mailwsWindow\)/g;
cmp_ok($pinned_checks, '>=', 3, 'the socket asks before appending (message, refresher, streaming)');
my $arrived = () = $mail_js =~ /penMailArrived\(mailwsWindow, penPinned\)/g;
cmp_ok($arrived, '>=', 3, 'and reports the arrival after (message, refresher, streaming)');
my $gated = () = $mail_js =~ /penPinned !== false\) \{ mailScrollBottom/g;
cmp_ok($gated, '>=', 3, 'so autoscroll holds only while pinned, on every arrival road');
like($mail_js, qr/function penMessageForAnotherRoom\(/,
	'the socket keeps another room\'s row out of the thread in front');
like($mail_js, qr/penSelectedUuid\(mailwsWindow\)/,
	'by comparing the row\'s conversation with the room on screen');

# ---------------------------------------------------------------- helpers told
like($sent, qr/Read-only helpers in this room: /,
	'a speaker is told the helpers answer when addressed by name');
like($sent, qr/Never write a helper\\'s words\./, 'and never to write their words itself');

done_testing();
