# tests-for: public/js/manager/windows.js public/js/manager/windows/01_storage.js public/js/manager/windows/02_fit.js public/js/manager/windows/03_stack.js public/js/manager/manager.js public/js/chunks/assistant.js public/js/chunks/assistant/01_conversation.js public/js/manager/manager/09_app_back.js public/js/manager/taskbar_edit/01_window_events.js lib/JawnOS/Manager/Core1_tables_hooks.pm perl/help/topics_functions.pl perl/help/topics_devices.pl
# covers:    The Guide associate is a tile member, not only a floating panel.
#            It joins a pile when dropped over a window or another associate,
#            starts a pile on a free one, reorders by its bar, walks to the foot
#            of its pile on a bar press, leaves the pile on a drag-out, and
#            takes the left or right half of the screen at an edge. The tile
#            helpers read both .wind and .assistant_view, each member's own bar
#            is the step, the pile map saves the associate by its conversation,
#            and a half-snapped associate keeps its side and its free box.
#            Its bar carries the window's own minimize and close controls, a
#            half drag-out returns the free size it started with, and minimize
#            leaves the thread, pile and half in place. The associate lives in
#            #browser with the windows, so a free one shares their z order and a
#            window press can cover it again. A reload keeps that order: a
#            free member is a layer at its own z when the piles are laid out
#            again, the pile map carries each pile's depth on the z scale, and
#            a press or scroll sees an associate over a window as not-front.
#            A phone keeps the same order: its cascade layers a visible
#            associate in at the z it wears, without moving its place.
#            Its bar is a window top_navbar in
#            the Help window's own theme colour, and its drag crosses the desk
#            edges like a window's rather than pinning the whole panel inside
#            the glass.
#            Static only: no browser.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);
use RepoSource qw(repo_root js_source help_source template_source);

my $root    = repo_root();
my $windows = js_source('public/js/manager/windows.js');
my $storage = js_source('public/js/manager/windows/01_storage.js');
my $stackjs = js_source('public/js/manager/windows/03_stack.js');
my $manager = js_source('public/js/manager/manager.js');
my $assistant = js_source('public/js/chunks/assistant.js');
my $conversation = js_source('public/js/chunks/assistant/01_conversation.js');
my $app_back = js_source('public/js/manager/manager/09_app_back.js');
my $window_events = js_source('public/js/manager/taskbar_edit/01_window_events.js');
my $help    = help_source();
my $template = template_source('manager');

# ------------------------------------------------------- the tile's members
like($windows, qr/function windowTileMembers\(\) \{\s*return \$\('\.wind, \.assistant_view'\);/,
	'the tile reads a window and an associate alike');
like($windows, qr/function windowTileBar\(el\) \{[\s\S]*?find\('\.assistant_header'\)/,
	'an associate steps by its header when it has no window bar');
like($windows, qr/var associate = node\.attr\('data-tile-kind'\) === 'assistant';/,
	'the pile map names an associate by its own kind');
like($windows, qr/instance = node\.attr\('data-terminal-id'\) \|\| node\.attr\('data-window-id'\)\s*\|\| \(associate \? \(node\.attr\('conversation'\) \|\| 'assistant'\) : ''\);/,
	'and tells two associates apart by their conversation');

# ------------------------------------------- every pile pass sees the associate
for my $fn (qw(windowTiledStackIds windowTiledAnchor windowTiledStackTopZ
	windowNextTileSlot windowTiledStepUp windowTiledOverArea
	windowTiledInsertSlot windowTiledRelayout windowTiledFront
	windowTiledBump windowTiledSettle windowTiledByKey windowTiledInsertAt
	windowTiledWindowAt windowTiledStackJoin)) {
	like($windows, qr/function \Q$fn\E\b[\s\S]*?windowTileMembers\(\)/,
		"$fn reads the tile's members");
}
like($windows, qr/function windowTiledPlace\(win, slot, stack\) \{[\s\S]*?var bar = windowTileBar\(win\);/,
	'a pile steps by each member\'s own bar');
like($windows, qr/function windowTiledInsertSlot[\s\S]*?var bar = windowTileBar\(this\);/,
	'the drop slot measures the bar of the member under it');

# ----------------------------------------------- joining a pile sizes it right
like($windows, qr/function windowTiledSizeReset[\s\S]*?windowTileDefaultWidth[\s\S]*?win\.css\(\{ 'width': width \+ 'px', 'height': height \+ 'px' \}\);/,
	'a joining associate takes the standard window size');
like($windows, qr/function windowTiledSizeReset[\s\S]*?if \(win\.attr\('data-tile-kind'\) === 'assistant'\)/,
	'and the associate gets its own follow-up');
like($windows, qr/function windowTiledSizeReset[\s\S]*?win\.find\('\.assistant_question'\)\.each\(function \(\) \{ assistantGrowInput\(this\); \}\);/,
	'its composer measures itself in the joined box');

# ------------------------------------------- the pile map keeps the association
like($windows, qr/var piles = \{\};\s*windowTileMembers\(\)\.each\(function\(\) \{/,
	'windowSaver writes the associate into its pile');

# ------------------------------------------------------- the half snap sticks
like($windows, qr/function windowAssociateFit\(\)/,
	'a half-snapped associate has its own fit');
like($windows, qr/\$\('\.assistant_view\[view="left"\], \.assistant_view\[view="right"\]'\)/,
	'the fit follows both halves');
like($windows, qr/if \(typeof windowAssociateFit == 'function'\) \{ windowAssociateFit\(\); \}/,
	'a desk resize refits the half associate');

# ------------------------------------------------------ the associate's drag
like($conversation, qr/var dragFromStack = null;/,
	'the associate drag remembers the pile it left');
like($conversation, qr/dragFromStack = \(typeof windowTiledSlot == 'function' && windowTiledSlot\(p\) >= 0\) \? windowTiledStackId\(p\) : null;/,
	'it reads its pile before the hand moves it');
like($conversation, qr/windowTiledPreview\(p, mouse_position\(\), dragFromTile, dragFromStack, \[\]\);/,
	'the hand draws the pile slot or the half it would take');
like($conversation, qr/var edge = \(typeof windowHalfEdgeAt == 'function'\) \? windowHalfEdgeAt\(d\.x\) : '';/,
	'a release near an edge asks for the half');
like($conversation, qr/windowTiledLeave\(p, true\)/,
	'the half takes it out of its pile');
like($conversation, qr/windowHalfski\(p, edge\)/,
	'the edge applies the same half box a window takes');
like($conversation, qr/windowTiledJoinOrLeave\(p, \{ x: d\.x, y: d\.y \}, dragFromTile, dragFromStack, \[\]\);/,
	'every other release joins or leaves the pile under it');
like($conversation, qr/if \(typeof windowTiledSlot != 'function' \|\| windowTiledSlot\(p\) < 0\) \{\s*jawnosPanelPosSave/,
	'only a free associate keeps its own panel place');

# --------------------------------------------- a press and an open follow the pile
like($assistant, qr/if \(typeof windowTiledSlot == 'function' && windowTiledSlot\(panel\) >= 0 && typeof windowTiledStackRaise == 'function'\) \{\s*windowTiledStackRaise\(windowTiledStackId\(panel\)\);/,
	'raising a tiled associate raises its pile');
like($assistant, qr/if \(typeof top_level_now != 'undefined'\) \{[\s\S]*?top_level_now = \(Number\(top_level_now\) \|\| 100\) \+ 1;[\s\S]*?panel\.css\('z-index', top_level_now\);/, 'a free associate joins the window z order');
like($conversation, qr/var host = \$\('#browser'\);[\s\S]*?host\.append\(this\);/, 'the associate is moved in with the windows');
like($conversation, qr/\(host\.length \? host : \$\(document\.body\)\)\.append\(clone\);/, 'a spawned associate joins them too');
like($assistant, qr/function assistantPanelBarClick\(e\) \{[\s\S]*?windowTiledBump\(panel\);/,
	'a press on its bar walks it to the foot of its pile');
like($assistant, qr/var tiled = \(typeof windowTiledSlot == 'function' && windowTiledSlot\(panel\) >= 0\);/,
	'opening an associate asks whether it is in a pile');
like($assistant, qr/if \(tiled && typeof windowTiledRelayout == 'function'\) \{ windowTiledRelayout\(windowTiledStackId\(panel\)\); \}/,
	'and a tiled one takes its place from the pile');
like($assistant, qr/if \(!tiled && typeof jawnosPanelPosSave == 'function'\)/,
	'a tiled one does not overwrite its free place');

# ----------------------------------------------- a half is remembered as a place
like($manager, qr/if \(view === 'left' \|\| view === 'right'\) \{ spot\.view = view; \}/,
	'the panel place keeps the half');
like($manager, qr/if \(s\.view === 'left' \|\| s\.view === 'right'\) \{/,
	'a reload reads the half back');
like($manager, qr/var half = windowHalfRect\(s\.view\);/,
	'and measures the half afresh on this screen');
like($manager, qr/if \(p\.attr\('view'\) === 'left' \|\| p\.attr\('view'\) === 'right'\) \{ p\.removeAttr\('view'\); \}/,
	'a hand resize releases the half');

# ------------------------------------------- a reload keeps the depth order
like($windows, qr/var free = \[\];/,
	'a member with no slot is collected as a free layer');
like($windows, qr/free\.push\(\{ el: this, z: z \}\);/,
	'a free member lays out at the z it wears');
like($windows, qr/layers\.push\(\{ key: windowTiledStackTouch\[id\], members: stacks\[id\] \}\);/,
	'a pile is a layer at its touch depth');
like($windows, qr/layers\.push\(\{ key: f\.z, members: \[/,
	'a free member is a layer at its own z, sorted in with the piles');
like($windows, qr/\$\('\.wind, \.assistant_view'\)\.each\(function\(\) \{\s*if \(\$\(this\)\.attr\('always_on_top'\) == 'yes'\) \{ return; \}\s*var z = parseInt\(\$\(this\)\.css\('z-index'\), 10\);/,
	'the layout base counts the z of an associate too');
like($storage, qr/pile_map\.push\(\{ id: p\.id, at: p\.at, z: isFinite\(p\.z\) \? p\.z : null, members: keys \}\);/,
	'the pile map saves each pile\'s depth');
like($windows, qr/windowTiledStackTouch\[stack\] = !isNaN\(saved_z\) \? saved_z :/,
	'the restore seeds a pile\'s depth from its saved z, on the z scale');
like($stackjs, qr/function windowIsFront\(win\) \{[\s\S]*?jawnosWindowStackLayerEls\(\)/,
	'a window an associate covers is not at the front');
like($stackjs, qr/jawnosWindowStackLayerEls\(\)\)\)\.each\(function\(i,v\) \{[\s\S]{0,200}if \(z > top_level_now\)/,
	'a window press keeps the counter step with the associates too');
like($stackjs, qr/var layered = stacked\.slice\(\);/,
	'a phone cascade layers its windows with the associates');
like($stackjs, qr/jawnosWindowStackProvidedLayers\(\)/,
	'a visible associate joins the phone cascade as a layer');
like($stackjs, qr/layered\.splice\(pos, 0, el\);/,
	'an associate takes its place in the phone order at the z it wears');
like($stackjs, qr/top_level_now = top_level_now \+ layered\.length;/,
	'the phone counter advances over the layered associates too');

# ------------------------------------------------------------- the words
like($help, qr/drag it over a window or another associate and it joins that pile/,
	'the agents topic explains joining a pile');
like($help, qr/a drop at the left or right edge takes that half of the screen/,
	'the agents topic explains the half snap');
like($help, qr/a press on its bar walks it to the foot of its pile/,
	'the agents topic explains the pile walk');

# ------------------------------------------- its own bar, a window's range
like($template, qr/class="assistant_header top_navbar"/,
	'the associate bar is a window top bar');
like($template, qr/data-appt-tint="yes"/,
	'the bar takes the themed light and dark pair');
like($template, qr/background-color:var\(--window, var\(--panel\)\);color:var\(--ink\)/,
	'and falls back to the theme window surface');
like($conversation, qr/function assistantBarPaint\(panel\)/,
	'the bar is painted from the app colour map');
like($conversation, qr/jawnos_app_colours[\s\S]*?\['help'\]/,
	'from the Help window\'s own colour');
like($conversation, qr/setProperty\('--appt-dark', colours\.dark \|\| colours\.colour\)/,
	'with the dark counterpart a window carries');
like($template, qr/top:var\(--navbar_h, 36px\)/,
	'the chat starts under the window bar');
like($template, qr/class="navbar_buttons"/,
	'the window controls sit in the window buttons strip');
unlike($conversation, qr/ui\.position\.left = Math\.max\(0, Math\.min\(ui\.position\.left/,
	'the associate drag is not clamped to the glass');
unlike($conversation, qr/ui\.position\.top = Math\.max\(panelTopLimit\(\), Math\.min\(ui\.position\.top/,
	'nor held above the taskbar while moving');
like($conversation, qr/if \(d && d\.y < limit \+ 10\) \{ p\.css\(\{ 'top': limit \+ 'px' \}\); \}/,
	'a drop near the top snaps under the window line');
like($app_back, qr/on\('touchend', '\.wind > \.top_navbar'/,
	'the phone title-bar walk stays on window bars');
like($window_events, qr/on\('contextmenu', '\.wind > \.top_navbar'/,
	'the window menu stays on window bars');
like($window_events, qr/jawnosContextMenuOn\('\.wind > \.top_navbar'\)/,
	'and so does the long-press menu');
like($help, qr/own top bar is the Help window/,
	'the agents topic names the Help window top bar');
like($help, qr/minimize and close controls/,
	'the agents topic names the window controls');
like($help, qr/joins a pile and takes a half of the screen like a window/,
	'the help topic names the associate as a tile member');

# ------------------------------------------- window controls and the way back
like($template, qr/class="assistant_minimize window_action"/,
	'the associate wears the window minimize control');
like($template, qr/class="assistant_close window_action"/,
	'and the window close control');
like($template, qr/&subs::icon_path\('minimize', ''\)/,
	'the minimize icon comes from the same set as a window');
like($template, qr/&subs::icon_path\('close', ''\)/,
	'and so does close');
like($template, qr/class="window_control_icon"/,
	'both ride the window control icon tile');
like($assistant, qr/ctx\.on\(document, 'click', '\.assistant_minimize', assistantMinimizeClick\)/,
	'minimize has its own press');
like($assistant, qr/\.assistant_header \.assistant_minimize/,
	'a press on minimize never begins a drag');
like($assistant, qr/function assistantMinimizeClick\(e\) \{[\s\S]*?panel\.hide\(\);/,
	'minimize puts the panel away');
like($assistant, qr/function assistantMinimizeClick\(e\) \{[\s\S]*?panel\.hide\(\);[\s\S]*?jawnosAgentOpenForget\('guide:'/,
	'and does not make a reload reopen it');
like($conversation, qr/assistant_minimize[\s\S]*?assistant_config, \.assistant_confirm/,
	'the drag cancels on minimize as it does on close');

# ----------------------------------------------- leaving the half keeps the size
like($conversation, qr/if \(!p\.attr\('free_dimensions'\) && dragFromTile\) \{/,
	'a half drop keeps the free box this drag started with');
like($conversation, qr/free_dimensions[\s\S]*?'width': dragFromTile\.width, 'height': dragFromTile\.height/,
	'and it is the size the associate had before the half');
like($conversation, qr/if \(snapped == 'left' \|\| snapped == 'right'\) \{[\s\S]*?JSON\.parse\(p\.attr\('free_dimensions'\)/,
	'coming out of the half restores that free box');
like($help, qr/minimize and close controls/,
	'the agents topic names the window controls');
like($help, qr/restoring the size it had before on the next drag-out/,
	'and says the free size comes back');

# ------------------------------------------- the associate is a classic chunk
# The conversation is no longer part of the shell: it registers a factory and
# every handler is bound through the tracked ctx, so a chunks refresh swaps it
# without doubling a listener.
my $chunk_all = $assistant . "\n" . $conversation;
like($assistant, qr/jawnosChunkRegister\('assistant'/, 'the associate registers a chunk factory');
like($assistant, qr/mount: function \(root, ctx, props, state\)/, 'the factory mounts with root, ctx, props and state');
like($assistant, qr/function assistantBindHandlers\(ctx\)/, 'the handlers are bound in one ctx-aware pass');
like($assistant, qr/ctx\.on\(document, 'click', '\.assistant_close'/, 'the close press goes through ctx');
like($assistant, qr/ctx\.on\(document, 'mousedown pointerdown touchstart', '\.assistant_header/, 'the header drag guard goes through ctx');
like($assistant, qr/ctx\.listen\(window, 'beforeunload', assistantThreadFlush\)/, 'the save flush listener goes through ctx');
like($assistant, qr/assistantInitializer\(\);\n\t\treturn \{/, 'mount starts the initializer once');
like($assistant, qr/destroy: function \(\)/, 'the instance exposes destroy()');
unlike($chunk_all, qr/^\$\(document\)\.on/m, 'no delegated handler is bound at top level');
unlike($chunk_all, qr/^\$\(function/m, 'no ready callback is registered at top level');
unlike($chunk_all, qr/^window\.addEventListener/m, 'no native listener is bound at top level');
unlike($chunk_all, qr/^setTimeout\(/m, 'no timer is started at top level');
ok(!-e "$root/public/js/manager/manager/01_assistant_conversation.js", 'the old manager part path is gone');
ok(-e "$root/public/js/chunks/assistant/01_conversation.js", 'the conversation lives in the chunk folder');

# The maps and the lazy-loader stubs name the chunk and its cross-file callers.
my $core = read_file("$root/lib/JawnOS/Manager/Core1_tables_hooks.pm");
like($core, qr{/js/chunks/assistant\.js}, 'the chunk is a manager bundle entry');
like($core, qr/assistant\s*=>\s*\[qw\(\/js\/chunks\/assistant\.js\)\]/, 'the assistant app names its chunk');
like($core, qr/assistant\s*=>\s*\[qw\([^)]*assistantOpen[^)]*assistantOpenPanel[^)]*\)\]/, 'the entry stubs name the core callers');

# The shell ready block asks the loader instead of starting the app itself.
like($manager, qr/jawnosLoadApp\('assistant'/, 'the shell loads the chunk for a restored panel');
unlike($manager, qr/^\s*assistantInitializer\(\);/m, 'the shell no longer calls the initializer unconditionally');

done_testing();
