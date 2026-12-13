# tests-for: public/js/manager/windows/02_fit.js public/js/manager/soft_keyboard.js public/js/manager/soft_keyboard/01_scroll_dictate.js
# covers:    With the on-screen keyboard up, the window holding the field gives
#            up the band the keys cover, so the row the person types into stays
#            above the keys. windowFit treats the keys' top edge as the foot and
#            saves the height it took as fit_height, so the same window takes it
#            back when the keys go. The keys' own edge is published as
#            --soft_kb_h while they are up and removed when the dock closes,
#            and closing the dock refits every window. A phone window shrinks
#            while the keys are up too (its deck is only spared the desk fit),
#            and a field in a floating panel - the Coding agent, the Guide
#            associate, which codingChatFloat detaches to the body so no .wind
#            ever held it - shrinks the panel itself: softKbPanelShrink brings
#            its foot to the keys' top edge (height for a top-anchored panel,
#            bottom edge for a bottom-anchored one, each handing the rest to
#            the other at the floor or the ceiling) after saving the inline
#            box it wore, and softKbPanelFitRestore puts that box back when
#            the keys go or the field moves to a window. The scroll the keys
#            do to bring the field into view is remembered with the position
#            each scroller held before and the place the keys left it;
#            softKbScrollRestore (from softKbHide) puts a scroller back to
#            its before only while it still sits where the keys left it, so
#            a scroll of the person's own while typing is kept. A whole-glass
#            window (window_full_viewport / full_app_window) is fitted by
#            t/340's marker class instead. A piled or decked card holding the
#            field climbs to the top of its pile while the keys are up - over
#            the clothesline band when one hangs there, never over a top
#            taskbar or dock, which stay permanent - saving its place as
#            fit_top beside fit_height, and the reserve fits the previous
#            holder again when the field moves windows so it comes back down.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use RepoSource;

my $fit = js_source('public/js/manager/windows/02_fit.js');
my $kb  = js_source('public/js/manager/soft_keyboard.js');

# --- windowFit counts the keys as a foot ------------------------------------
like($fit, qr/if \(typeof softKbLift == 'function' && \$\('body'\)\.hasClass\('soft_kb_open'\)\) \{/,
	'windowFit asks the keys for their edge only while they are up');
like($fit, qr/var keys = softKbLift\(\$\('#jawn_soft_keyboard'\)\) \|\| 0;/,
	'it measures the keyboard dock itself');
like($fit, qr/if \(keys > 0\) \{ foot = Math\.min\(foot, viewH - keys\); \}/,
	'the keys\' top edge lowers the foot a window may reach');
like($fit, qr/var keys = softKbLift[\s\S]*?if \(win\.attr\('fit_shrunk'\) != 'yes'\) \{/,
	'the keys are counted before a window is told to shrink');
like($fit, qr/win\.attr\('fit_height', win\.height\(\)\)\.attr\('fit_shrunk', 'yes'\);/,
	'the height it gives up is saved as fit_height');
like($fit, qr/winTop \+ wanted <= viewH[\s\S]{0,160}win\.attr\('fit_top'\) !== undefined && !\$\('body'\)\.hasClass\('soft_kb_open'\)/,
	'and handed back once the wanted height fits the viewport again - or, for a card that climbed, as soon as the keys close');
like($fit, qr/if \(win\.attr\('fit_top'\) !== undefined\) \{ win\.css\('top', win\.attr\('fit_top'\) \+ 'px'\); \}/,
	'the place in its pile is handed back with the height');
like($fit, qr/if \(\(!windowPhoneChecker\(\) \|\| \$\('body'\)\.hasClass\('soft_kb_open'\)\) && winTop \+ win\.height\(\) > foot\) \{/,
	'a phone window is spared the desk fit but not the band the keys cover: it shrinks while they are up');

# --- the keyboard raises its own edge and refits the holder ----------------
like($kb, qr/document\.body\.style\.setProperty\('--soft_kb_h', lift \+ 'px'\);/,
	'the keys publish their lift as --soft_kb_h');
like($kb, qr/var holder = \$\(jawnSoftField\)\.closest\('\.wind'\);/,
	'the reserve finds the window holding the field');
like($kb, qr/if \(holder\.length && typeof windowFit == 'function'\) \{/,
	'and refits it against the keys');
like($kb, qr/if \(jawnSoftHolderWin && jawnSoftHolderWin !== holder\[0\]\) \{ windowFit\(\$\(jawnSoftHolderWin\)\); \}/,
	'a previous holder is fitted again first, so it comes back down when the field moves windows');
like($kb, qr/if \(!dock\.is\(':visible'\) \|\| !jawnSoftField\) \{[\s\S]*?removeProperty\('--soft_kb_h'\)/,
	'a dock that is away takes its edge back');
like($kb, qr/if \(typeof windowFitAllSoon == 'function'\) \{ windowFitAllSoon\(1\); \}/,
	'closing the dock refits every window with the band restored');
like($kb, qr/document\.body\.style\.removeProperty\('--soft_kb_h'\);/,
	'the closed dock leaves no keyboard edge behind');

# --- a floating panel holding the field shrinks itself -----------------------
like($kb, qr/var panel = \$\(jawnSoftField\)\.closest\('\.coding_chat, \.assistant_view'\);/,
	'with no window to refit, the reserve finds the floating panel holding the field');
like($kb, qr/if \(panel\.length\) \{ softKbPanelShrink\(panel, lift\); \}/,
	'and shrinks the panel against the keys');
like($kb, qr/var overlap = Math\.min\(rect\.bottom, window\.innerHeight\) - dockTop;/,
	'the shrink is the part of the panel the keys cover, measured to their top edge');
like($kb, qr/jawnSoftPanelFit = \{ el: el, height: el\.style\.height \|\| '', top: el\.style\.top \|\| '', bottom: el\.style\.bottom \|\| '' \};/,
	'the inline box the panel wore is saved before it moves');
like($kb, qr/el\.style\.height = fit\.height;\s*el\.style\.top = fit\.top;\s*el\.style\.bottom = fit\.bottom;/,
	'and put back exactly when the keys go');
like($kb, qr/function softKbPanelShrink\(panel, lift\) \{\s*softKbPanelFitRestore\(\);/,
	're-measuring first restores the panel\'s own box, so a taller dock shrinks it from full size');
like($kb, qr/if \(cs\.top != 'auto'\) \{[\s\S]*?el\.style\.height = Math\.round\(want - extra\)/,
	'a top-anchored panel gives up height');
like($kb, qr/el\.style\.bottom = Math\.round\(\(parseFloat\(cs\.bottom\) \|\| 0\) \+ rise\) \+ 'px';/,
	'a bottom-anchored panel rises by its bottom edge rather than shrinking');
my $hide = substr($kb, index($kb, 'function softKbHide'));
like(substr($hide, 0, 900), qr/softKbPanelFitRestore\(\);/,
	'closing the dock restores the panel before the windows are refitted');

# --- the scroll the keys do is handed back on hide ---------------------------
my $scroll = js_source('public/js/manager/soft_keyboard/01_scroll_dictate.js');
like($scroll, qr/\(node\.scrollHeight \|\| 0\) > \(node\.clientHeight \|\| 0\) \+ 4 && out\.indexOf\(node\) < 0\) \{ out\.push\(node\); \}/,
	'the capture remembers every ancestor that overflows, the scrollers a scrollIntoView can move');
like($scroll, qr/jawnSoftScrollSave\.push\(\{ node: node, before: node\.scrollTop \|\| 0, after: null \}\);/,
	'each with the position it held before the keys scrolled');
like($scroll, qr/if \(jawnSoftScrollSave\) \{[\s\S]{0,300}row\.after = row\.node\.scrollTop/,
	'and where the keys left it, recorded right after their scroll');
like($scroll, qr/if \(Math\.abs\(now - after\) <= 2\) \{ node\.scrollTop = row\.before; \}/,
	'a scroller still where the keys left it goes back to where it was');
like($kb, qr/if \(typeof softKbScrollRestore == 'function'\) \{ softKbScrollRestore\(\); \}/,
	'closing the dock hands the scroll back');
like($kb, qr/\$\('\.wind\.soft_kb_shrunk_full'\)\.removeClass\('soft_kb_shrunk_full'\);/,
	'and a whole-glass window takes its full height back');

# --- a piled card holding the field climbs its pile ---------------------------
like($fit, qr/if \(piled && !half_box && \$\('body'\)\.hasClass\('soft_kb_open'\)/,
	'only a piled or decked card climbs, and a half window (whose rail moved away) never does');
like($fit, qr/jawnSoftField\.closest && jawnSoftField\.closest\('\.wind'\) === win\[0\]/,
	'and only the card holding the field: the others keep their places');
like($fit, qr/kb_top = Math\.max\(0, top_limit - clothesLineHeight[\s\S]{0,160}clothesLinePos\['bordersize'\]/,
	'the climb stops under a top taskbar or dock but covers the clothesline band');
like($fit, qr/win\.attr\('fit_height', win\.height\(\)\)\.attr\('fit_shrunk', 'yes'\)\.attr\('fit_top', winTop\);/,
	'the place it climbed from is saved beside its height');
like($fit, qr/win\.css\('top', kb_top \+ 'px'\);/,
	'and it climbs there, covering the cards under it until the keys go');

done_testing;
