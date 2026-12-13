# tests-for: templates/apps/pen.html.ep public/js/manager/pen.js lib/JawnOS/Manager/Part39.pm
# covers:    The Pen room's compact bar (topic, who is in it, the identity badge,
#           the principal the room runs as, and the Edit door to the roster), the
#           discoverable composer placeholder, and the citizen-only sidebar. Source
#           assertions, not a Mojo render: the wiring is the change, and t/1225
#           already exercises the domain side this UI sits on. A full render would
#           need the whole mail scaffold for one template.

use strict;
use warnings;
use utf8;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use File::Slurp qw(read_file);
use JawnOSTest;

my $root = root();
my $tpl = read_file("$root/templates/apps/pen.html.ep");
my $js  = read_file("$root/public/js/manager/pen.js");
my $checker = read_file("$root/lib/JawnOS/Manager/Part39.pm");

# ---------------------------------------------------------------- the room bar
like($tpl, qr/id="pen_room_bar"/, 'a room renders a compact bar above the thread');
like($tpl, qr/class="pen_room_topic"/, 'the bar carries the room topic');
like($tpl, qr/class="pen_room_with"/, 'and who is in the room');
like($tpl, qr/class="pen_room_identity"/, 'and an identity badge');
like($tpl, qr/\$pen_conversation->\{'pen_identity'\}/, 'the badge reads the conversation pen_identity field');
like($tpl, qr/&subs::ui\('Principal'\)/, 'showing Principal when the room opts in');
like($tpl, qr/&subs::ui\('Anonymous'\)/, 'and Anonymous by default');
like($tpl, qr/subs::pen_room_owner_label\(\$pen_conversation, \$pen_live_person\)/,
	'the bar names the principal a principal room runs as, live session first');
like($tpl, qr/class="pen_room_owner"/, 'in its own owner span');
like($tpl, qr/var pen_live_owner_label =/,
	'and the page hands pen.js the live principal label');
like($tpl, qr/&subs::ui\('as'\)/, 'worded like its neighbours and translated');
like($tpl, qr/var pen_house_owner_label =/, 'the page hands pen.js the house owner label');
like($tpl, qr/&subs::format_name\(\$_->\{'name'\}\)/, 'the cast is displayed through format_name');
like($tpl, qr/id="pen_room_edit"/, 'and an Edit button opens the roster');
like($tpl, qr/if \(\$privilege eq 'citizen'\) \{ %>\s*<button[^>]*id="pen_room_edit"/s,
	'Edit is offered to citizens only');

# the bar is gated on there being a selected conversation at all
my $gate = index($tpl, "if (ref \$pen_conversation eq 'HASH')");
my $bar  = index($tpl, 'id="pen_room_bar"');
ok($gate >= 0 && $bar > $gate, 'the bar is gated on a selected conversation existing');

# and it sits above the shared conversation include
my $conversation = index($tpl, "include 'pen/conversation'");
ok($bar >= 0 && $conversation > $bar, 'the bar is rendered above the conversation thread');

# the bar names the selected thread even when it is solo, so the thread in
# front of the person is never anonymous
like($tpl, qr/if \(ref \$pen_conversation eq 'HASH'\) \{ %>\s*<% my \$pen_topic/s,
	'the bar renders for any selected conversation, solo included');
unlike($tpl, qr/Solo Pen has no\s+participants and so renders no bar/, 'and not only for rooms');

# ---------------------------------------------------------------- flex layout
like($tpl, qr/\.wind\[app="pen"\] #mail \{[^}]*display:flex; flex-direction:column/,
	'the Pen mail is a flex column so the bar can take its own height');
like($tpl, qr/\.wind\[app="pen"\] #pen_room_bar \{[^}]*flex:1 1 auto/,
	'the bar fills the space beside the hamburger');
like($tpl, qr/\.wind\[app="pen"\] #conversation \{[^}]*height:auto !important[^}]*min-height:0/,
	'the conversation shares the leftover height instead of claiming 100%');
like($tpl, qr/\.wind\[app="pen"\] #conversation \{[^}]*width:100% !important[^}]*border-radius:20px !important/,
	'and wears the list container: full width and the same rounded border');
like($tpl, qr/\.wind\[app="pen"\] #conversation #mailbox \{[^}]*border:0 !important/,
	'with no second border inside the pane');
like($tpl, qr/\.wind\[app="pen"\] #mail_sidebar \{[^}]*height:auto !important[^}]*min-height:0/,
	'and the sidebar shares it too');
like($tpl, qr/\.wind\[app="pen"\] #pen_top_row #mail_hamburger \{ position:static/,
	'the hamburger sits in the top row with the room bar');

# ---------------------------------------------------------------- composer hint
like($tpl, qr/Message the room/, 'a room composer explains @addressing');
like($tpl, qr/Type \@ to call someone/, 'and its hint invites @addressing');
like($tpl, qr/Message Pen/, 'solo Pen names the assistant');
like($tpl, qr/document\.querySelectorAll\('\.wind\[app="pen"\]'\)/,
	'the placeholder is scoped to the Pen window');

# ---------------------------------------------------------------- pen.js wiring
like($js, qr/\$\(document\)\.on\('click', '#pen_room_edit'/,
	'pen.js handles the Edit press');
like($js, qr/penConfigToggle\(this\)/,
	'and toggles the in-chat configuration panel rather than the hamburger list');
like($js, qr/function penRoomPlaceholder\(/, 'pen.js can fill the placeholder for a reused window');
like($js, qr/select\[setting="pen_owner"\]/, 'pen.js follows the Room owner picker');
like($js, qr/pen_room_owner/, 'and updates the bar\'s owner span in place');
like($js, qr/pen_house_owner_label/, 'using the house owner label the page rendered');
like($js, qr/pen_live_owner_label/, 'and the live principal label when the viewer is that person');
like($js, qr/var owner_label = live_owner \? live_owner/,
	'preferring the live principal over the scheduled owner');
like($checker, qr/pen_live\s*=>\s*\$pen_live/,
	'the controller hands the live person to the page');
like($checker, qr/pen_room_live_person\(\$c\)/,
	'derived from the session, gated by the relation');
like($js, qr/Message the room/, 'carrying the room wording');
like($js, qr/Message Pen/, 'and the solo wording');
like($js, qr/function penRoomInitialise\(force\) \{\s*penRoomPlaceholder\(\)/,
	'initialise fills the placeholder as well as the running state');

# ---------------------------------------------------------------- resident/guest fixed
unlike($tpl, qr/section="dial"/, 'the leftover disabled Dial marker is gone');
unlike($tpl, qr/disabled>Dial</, 'and the dead Dial button with it');
like($tpl, qr/if \(\$privilege eq 'citizen'\) \{ %>\s*<div id="mail_sidebar"/s,
	'only a citizen gets the sidebar');
like($tpl, qr/include 'pen\/sidebar'/, 'and with it the shell the Menu fills with the room setup');

# ---------------------------------------------------------------- solo path preserved
like($tpl, qr/section="pen"/, 'the hidden Pen section marker stays');
like($tpl, qr/include 'pen\/conversation'/, 'and the Pen conversation include');
like($tpl, qr/penRoomInitialise/, 'and the initialise hook stays');

done_testing();
