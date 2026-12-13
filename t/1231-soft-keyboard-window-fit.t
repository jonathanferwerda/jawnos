# tests-for: public/js/manager/windows/02_fit.js public/js/manager/soft_keyboard.js
# covers:    With the on-screen keyboard up, the window holding the field gives
#            up the band the keys cover, so the row the person types into stays
#            above the keys. windowFit treats the keys' top edge as the foot and
#            saves the height it took as fit_height, so the same window takes it
#            back when the keys go. The keys' own edge is published as
#            --soft_kb_h while they are up and removed when the dock closes,
#            and closing the dock refits every window.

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
like($fit, qr/if \(win\.attr\('fit_shrunk'\) == 'yes' && wanted && winTop \+ wanted <= viewH\) \{/,
	'and handed back once the wanted height fits the viewport again');

# --- the keyboard raises its own edge and refits the holder ----------------
like($kb, qr/document\.body\.style\.setProperty\('--soft_kb_h', lift \+ 'px'\);/,
	'the keys publish their lift as --soft_kb_h');
like($kb, qr/var holder = \$\(jawnSoftField\)\.closest\('\.wind'\);/,
	'the reserve finds the window holding the field');
like($kb, qr/if \(holder\.length && typeof windowFit == 'function'\) \{ windowFit\(holder\); \}/,
	'and refits it against the keys');
like($kb, qr/if \(!dock\.is\(':visible'\) \|\| !jawnSoftField\) \{[\s\S]*?removeProperty\('--soft_kb_h'\)/,
	'a dock that is away takes its edge back');
like($kb, qr/if \(typeof windowFitAllSoon == 'function'\) \{ windowFitAllSoon\(1\); \}/,
	'closing the dock refits every window with the band restored');
like($kb, qr/document\.body\.style\.removeProperty\('--soft_kb_h'\);/,
	'the closed dock leaves no keyboard edge behind');

done_testing;
