# tests-for: public/js/manager/manager.js public/js/chunks/assistant.js public/js/chunks/assistant/01_conversation.js public/js/manager/agents.js public/js/manager/coding/02_panels.js public/js/manager/keyboard.js perl/help/topics_functions.pl perl/help/topics_features.pl perl/help/topics_devices.pl templates/manager.html.ep public/css/manager.css
# covers:    The floating panels - the dock's keyboard panels, the floating soft
#            keyboard, the Guide associate, the Coding agent and the Agents list
#            - are all sized by their edge or corner, and the size they were
#            left at is remembered per device with their place. The dock panel
#            restore no longer overwrites a saved width with the default. The
#            associate is kept out of the button shelf and moved into #browser
#            with the windows, so its z-index orders with theirs instead of a
#            band above every window. An associate that was open is remembered
#            by the browser, so a reload brings the same conversation back in
#            the same place, like a window - at the same z, over or under the
#            same windows, whether the raise came from a press or a drag.
#            An associate opens at a fresh
#            window's size (480x640), clamps to the glass on a small screen, and
#            shares the press order: a press raises it over the other panels. Its composer grows to five wrapped lines and then
#            scrolls, and the log above follows the grown row.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use RepoSource;
use File::Slurp qw(read_file);

my $root = repo_root();
my $manager_core = js_source('public/js/manager/manager.js');
my $assistant_chunk = js_source('public/js/chunks/assistant.js');
my $conversation_chunk = js_source('public/js/chunks/assistant/01_conversation.js');
# The associate moved out of manager.js; these tests still read the whole
# picture (shell helpers plus the chunk), so a path move does not hide a fact.
my $manager = $manager_core . "\n" . $assistant_chunk . "\n" . $conversation_chunk;
my $guide = $assistant_chunk . "\n" . $conversation_chunk;
my $agents = js_source('public/js/manager/agents.js');
my $coding = js_source('public/js/manager/coding/02_panels.js');
my $keyboard = js_source('public/js/manager/keyboard.js');
my $template = template_source('manager');
my $manager_css = read_file("$root/public/css/manager.css");
my $help = help_source();

# --- the shared chat-panel memory keeps the size ----------------------------
like($manager, qr/function jawnosPanelPosSave\(key, panel\)/, 'the panel spot saver exists');
like($manager, qr/var spot = \{ left: Math\.round\(left\), top: Math\.round\(top\) \};/,
	'the spot still carries its place');
like($manager, qr/var width = parseFloat\(panel\.css\('width'\)\), height = parseFloat\(panel\.css\('height'\)\);/,
	'the save reads the panel size');
like($manager, qr/spot\.width = Math\.round\(width\)/, 'the width rides with the place');
like($manager, qr/spot\.height = Math\.round\(height\)/, 'the height rides with the place');
like($manager, qr/function jawnosPanelPosRestore\(key, panel\)/, 'the panel spot restorer exists');
like($manager, qr/panel\.css\('width', saved_w \+ 'px'\)/, 'a saved width is applied');
like($manager, qr/panel\.css\('height', saved_h \+ 'px'\)/, 'a saved height is applied');
like($manager, qr/saved_w = Math\.min\(s\.width, Math\.max\(160, \$\(window\)\.width\(\) - 8\)\)/,
	'a saved width is clamped to the screen');
like($manager, qr/saved_h = Math\.min\(s\.height, Math\.max\(120, \$\(window\)\.height\(\) - limit - bar - 8\)\)/,
	'a saved height is clamped above the taskbar, under the ceiling');
like($manager, qr/var limit = \(typeof panelTopLimit == 'function'\) \? panelTopLimit\(\) : 0;/,
	'the panel place is held under the clothesline ceiling');
like($manager, qr/var top = Math\.max\(limit, Math\.min\(s\.top, \$\(window\)\.height\(\) - h - bar\)\);/,
	'a saved spot never puts the header behind a top taskbar or the clothesline');

# --- the spot keeps the layer, and a reload puts it back ---------------------
like($manager, qr/if \(inline\.zIndex && !isNaN\(z\)\) \{ spot\.z = z; \}/,
	'the inline z of the panel rides with its saved place');
like($manager, qr/key\.indexOf\('guide:'\) === 0 && typeof s\.z == 'number'/,
	'only the saved z of a Guide associate is laid back on the panel');
like($manager, qr/panel\.css\('z-index', s\.z\);/,
	'a restored associate wears the z it was left at');
like($manager, qr/if \(typeof top_level_now != 'undefined' && s\.z > \(Number\(top_level_now\) \|\| 0\)\) \{ top_level_now = s\.z; \}/,
	'the raise counter is pulled up to the restored z, so the next raise lands over it');
like($manager, qr/panel\.data\('restored_z', s\.z\);/,
	'the restore marks the panel so its opening keeps that z');
like($manager, qr/panel\.css\('z-index', top_level_now\);[\s\S]{0,400}jawnosPanelPosSave\('guide:' \+ \(panel\.attr\('conversation'\)/,
	'a raise saves the new layer at once, so a press alone (no drag) still leaves it saved');
like($manager, qr/panel\.removeData\('restored_z'\);/,
	'an opening clears the mark, so only a place restored by that opening keeps its z');
like($manager, qr/var keep_saved_layer = restoring && \(panel\.data\('restored_z'\) \|\| \(typeof windowTiledSlot == 'function' && windowTiledSlot\(panel\) >= 0\)\);/,
	'a reload opening keeps its saved layer, free or tiled');
like($manager, qr/if \(!keep_saved_layer\) \{ assistantRaise\(panel\); \}/,
	'a reload opening is not raised over a desk whose windows have not arrived yet');
like($agents, qr/jawnos_assistant_restoring \+= 1;/,
	'the reload restore marks the pass it puts remembered panels back in');
like($help, qr/a reload puts it back in that same order/,
	'the agents topic says a reload keeps the front-to-back order');

# --- a panel opened from the taskbar keeps its header in reach ---------------
like($manager, qr/function assistantOpenPanel\(panel\)/, 'the associate opener exists');
like($manager, qr/panel\.css\('max-height', Math\.max\(180, \$\(window\)\.height\(\) - limit - bar - 16\) \+ 'px'\);/,
	'the associate is capped to the room under the ceiling');
like($manager, qr/var top = Math\.max\(limit, Math\.min\(\$\(window\)\.height\(\) - h - 70, Math\.max\(limit, \$\(window\)\.height\(\) - h - bar - 6\)\)\);/,
	'a fresh associate opens under the ceiling, with its header and close in reach');

# --- the associate is out of the shelf and shares the window z order --------
my ($shelf) = $template =~ m{<div id="top_right_buttons">(.*?)\n</div>}s;
like($shelf // '', qr/start_menu_toggle/, 'the shelf still holds the corner buttons');
unlike($shelf // '', qr/id="assistant_view"/, 'the associate does not sit inside the button shelf');
like($template, qr{%>\n\t<div id="assistant_view"}, 'the associate ships as a page-level shell');
unlike($manager_css, qr/#top_right_buttons #assistant_view/, 'the associate does not borrow the shelf for pointer events');
like($manager_css, qr/\.assistant_view \{[^}]*text-align: left;/, 'the associate carries its own text alignment');
like($guide, qr/var host = \$\('#browser'\);[\s\S]*?host\.append\(this\);/, 'the associate is moved in with the windows');
like($guide, qr/\(host\.length \? host : \$\(document\.body\)\)\.append\(clone\);/, 'a spawned associate joins them too');
like($manager, qr/if \(typeof top_level_now != 'undefined'\) \{[\s\S]*?top_level_now = \(Number\(top_level_now\) \|\| 100\) \+ 1;[\s\S]*?panel\.css\('z-index', top_level_now\);/, 'a free associate shares the window z order');

# --- a reload brings the associate back like a window -----------------------
like($manager, qr/jawnosAgentOpenRemember\('guide:' \+ \(panel\.attr\('conversation'\) \|\| 'thejawn_bubble'\)\)/,
	'showing an associate remembers it open');
like($manager, qr/jawnosAgentOpenForget\('guide:' \+ \(panel\.attr\('conversation'\) \|\| 'thejawn_bubble'\)\)/,
	'closing it forgets it, so it stays closed');
like($manager, qr/jawnosPanelPosSave\('guide:' \+ \(panel\.attr\('conversation'\) \|\| 'thejawn_bubble'\), panel\)/,
	'its opening place is saved with the conversation');
like($guide, qr/function assistantRestoreConversation\b/, 'a panel the layout already ships is restored, not skipped');
like($guide, qr/function assistantThreadReplay\b/, 'its remembered turns are fetched and replayed');
like($guide, qr/panel\.data\('thread_loaded', 1\)/, 'a finished replay is not fetched again');
like($guide, qr/function assistantSpawn\(source, reopened, conversation\)/,
	'a named conversation is spawned under its own name');
like($guide, qr/jawnosAgentOpenRemember\('guide:' \+ name\)/,
	'opening a named conversation remembers it');
like($agents, qr/assistantRestoreConversation\(name\)/,
	'the reload path restores an existing associate instead of skipping it');
like($agents, qr/var panel = \$\(\'\.assistant_view\'\)\.filter/,
	'the existing panel is found by its conversation');

# --- one resizable helper, by edge and corner -------------------------------
like($manager, qr/function jawnosPanelResizable\(panel, keyOf\)/, 'the resizable helper exists');
like($manager, qr/handles: 'e, s, se'/, 'the edge and corner handles are offered');
like($manager, qr/minWidth: 240,\s*minHeight: 180,/, 'a panel keeps a usable minimum');
like($manager, qr/jawnosPanelPosSave\(\(typeof keyOf == 'function'\) \? keyOf\(p\) : keyOf, p\);/,
	'the size is saved under the panel\'s own key');
like($manager, qr/function jawnosPanelAnchor\(panel\)/, 'right/bottom anchored panels are normalised first');
like($manager, qr/panel\.css\(\{ left: rect\.left \+ 'px', top: rect\.top \+ 'px', right: 'auto', bottom: 'auto' \}\)/,
	'and keep their visual spot');

# --- every chat/agent panel is armed ----------------------------------------
like($manager, qr/jawnosPanelResizable\(panel, function \(p\) \{ return 'guide:' \+ \(p\.attr\('conversation'\) \|\| 'thejawn_bubble'\)/,
	'the Guide associate is resizable, keyed by its conversation');
like($coding, qr/jawnosPanelResizable\(panel, function \(p\) \{ return 'coding:' \+ \(p\.attr\('conversation'\) \|\| p\.attr\('mount'\)\)/,
	'a Coding agent is resizable, keyed by its conversation');
like($agents, qr/jawnosPanelResizable\(panel, 'agents'\)/, 'the Agents list is resizable');

# --- the dock keyboard panels are resizable and keep a saved width ---------
like($keyboard, qr/k\.resizable\(\{/, 'a dock keyboard panel is resizable');
like($keyboard, qr/handles: 'e, s, se'/, 'with edge and corner handles');
like($keyboard, qr/function keyboardPanelSave\(panel\)/, 'one save writes its whole style');
like($keyboard, qr/jawnosWindowStyleSet\(id, jcss\);/, 'the style dump is kept per device');
like($keyboard, qr/stop: function\(\) \{ keyboardPanelSave\(\$\(this\)\); \}/,
	'the resize stop saves the new size');
like($keyboard, qr/stop: function\(p\) \{\s*keyboardPanelSave\(\$\(this\)\);\s*\}/,
	'the drag stop saves through the same helper');

# --- an associate is a window: default size, press raises, composer grows -----
like($manager_css, qr/\.assistant_view \{[^}]*width: 480px; height: 640px;/, 'an associate opens at the default window size');
like($manager_css, qr/\.assistant_view \{[^}]*max-width: 100%/, 'a small screen clamps it like a window');
like($manager_css, qr/\.assistant_view \{[^}]*box-sizing: border-box/, 'the border is counted in that size');
like($manager, qr/function assistantRaise\(panel\)/, 'the raise helper exists');
like($manager, qr/panel\.css\('z-index', \+\+jawnos_assistant_top\);/, 'a page without the window order still has the old fallback');
like($guide, qr/on\(document, 'mousedown', '\.assistant_view'/, 'a press on an associate is the raise');
like($guide, qr/assistantRaise\(panel\)/, 'the press raises the panel over the others');
like($manager, qr/function assistantGrowInput\(input\)/, 'the composer grow helper exists');
like($manager, qr/var max = Math\.max\(one, line \* 5 \+ pad \+ border\);/, 'the composer grows to five lines at most');
like($manager, qr/el\.style\.overflowY = wanted > max \+ 0\.5 \? 'auto' : 'hidden';/, 'more than five lines scrolls');
like($manager, qr/log\.css\('bottom', rowHeight \+ 'px'\);/, 'the log ends where the grown composer begins');
like($manager, qr/panel\.find\('\.assistant_question'\)\.each\(function \(\) \{ assistantGrowInput\(this\); \}\);/, 'opening a panel sizes its composer');
like($guide, qr/assistantGrowInput\(this\)/, 'typing grows the composer');
like($template, qr/class="assistant_input_row"[^>]*min-height:46px/, 'the input row is a minimum, not a fixed height');
like($template, qr/class="assistant_question"[\s\S]*?overflow-y:hidden/, 'the composer starts clipped to its lines');
unlike($template, qr/class="assistant_question"[\s\S]*?max-height:32px/, 'the composer is not capped to one line');
like($help, qr/opens at the same size as a fresh window/, 'the agents topic names the window size');
like($help, qr/grows the box to five lines/, 'the agents topic explains the five-line composer');
like($help, qr/a press on its bar walks it to the foot of its pile/, 'the agents topic explains the pile walk');
like($help, qr/chat panel that opens at a window\\'s size/, 'the help topic names the associate window size');

# --- the guide explains it ---------------------------------------------------
like($help, qr/Drag its edge or corner to size it/, 'the agents topic explains resizing');
like($help, qr/It opens under the top edge/, 'the agents topic says a panel opens under the top edge');
like($help, qr/Drag the associate\\'s button onto a picture and the guide describes what it sees; drag it onto an icon or a control instead and it explains that part of the program/,
	'the agents topic tells a picture from a piece of the program');
like($manager, qr/onto a picture and I'll look, onto an icon or a control and I'll explain it/,
	'the associate\'s greeting offers both gestures');
like($template, qr/hint="Drag me onto a picture and the guide will look at it, or onto an icon or control and it will explain it"/,
	'the anchor says which drop is which');
like($help, qr/resized by its edge or corner, and both its place and its size are remembered/,
	'the dock topic explains the dock panels\' size memory');

done_testing();
