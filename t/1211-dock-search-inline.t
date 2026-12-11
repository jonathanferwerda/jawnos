# tests-for: public/js/manager/keyboard.js public/js/manager/keyboard/01_side_dock.js public/js/manager/shell_layout.js public/css/manager.css templates/pseudonyms.html.ep
# covers:    on device=computer the search that lives in a row dock rides the
#            dock's own icon row instead of taking a band above it. The finder
#            gives it a fixed slot at the head of the row, the box is one band
#            tall, and the whole compact row is the strip a tuck would keep.
#            Phones, tablets, side docks, floating docks and a dock with the
#            icons hidden keep the old stacked search.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);
use RepoSource;

my $root = repo_root();
my $dock_js  = read_file("$root/public/js/manager/keyboard.js");
my $side_js  = read_file("$root/public/js/manager/keyboard/01_side_dock.js");
my $css      = read_file("$root/public/css/manager.css");
my $template = read_file("$root/templates/pseudonyms.html.ep");

# --- the desk rule is device=computer, and only for a row --------------------
like($dock_js, qr/function pseudonymDockSearchInline\(\)/,
	'the finder asks one helper whether the search rides the row');
like($dock_js, qr/typeof device == 'undefined' \|\| device !== 'computer'/,
	'it answers only on the computer');
like($dock_js, qr/jawnosSideDock\(\)\) \{ return false; \}/,
	'a side dock keeps its search panel');
like($dock_js, qr/jawnosDockIconsHidden\(\)\) \{ return false; \}/,
	'with the icons hidden there is no row to join');
like($dock_js, qr/return \$\('#search_entanglement'\)\.closest\('#pseudonym_home'\)\.length > 0;/,
	'and the search has to live in this dock');

# --- the finder places the search like a face --------------------------------
like($dock_js, qr/var inline_search = reserve_search && pseudonymDockSearchInline\(\) && !icons_hidden;/,
	'the row branch turns the inline layout on');
like($dock_js, qr/home\.toggleClass\('dock_search_inline', inline_search\);/,
	'the home wears the mode so the CSS and the tuck can see it');
like($dock_js, qr/var search_w = inline_search \? Math\.max\(160, Math\.min\(260, Math\.round\(lane \* 0\.28\)\)\) : 0;/,
	'the row gives the input a slot first');
like($dock_js, qr/var icon_start = start \+ \(inline_search \? search_w \+ gap : 0\);/,
	'the icons follow it in the same band');
like($dock_js, qr/'position': 'fixed',\s*\n\s*'left': start \+ 'px',/,
	'the search is placed like a face');
like($dock_js, qr/pseudonymDockInlineRow = row_h \+ 30;/,
	'the compact row is the strip a tuck would keep');
like($dock_js, qr/'padding-top': '0px',\s*\n\s*'height': \(row_h \+ 30\) \+ 'px'/,
	'the home wraps one band, not a search band plus an icon band');
like($dock_js, qr/if \(reserve_search && !dock_side && !inline_search\) \{/,
	'the old stacked-layout nudge stands down for the inline search');

# --- the strip and the tuck know about the inline search ---------------------
like($dock_js, qr/if \(pseudonymDockSearchInline\(\) && pseudonymDockInlineRow > 0\) \{ return pseudonymDockInlineRow; \}/,
	'a tucked row keeps the inline row rather than a half-cut search strip');
like($side_js, qr/#pseudonym_bar \.pseudonym\.bar, #pseudonym_home\.dock_search_inline #search_entanglement/,
	'the tuck carries the inline search with the faces');
my $shell_js = read_file("$root/public/js/manager/shell_layout.js");
like($shell_js, qr/pseudonymDockSearchInlineClear\(\);/, 'a floating dock drops the inline mode the shell no longer places');
like($dock_js, qr/function pseudonymDockSearchInlineClear\(\)/,
	'the inline placement has one place that takes it back off');
like($dock_js, qr/'position': '', 'left': '', 'top': '', 'width': '', 'height': '', 'right': ''/,
	'and clears the fixed geometry it wrote');

# --- the CSS makes the slot a flex line --------------------------------------
like($css, qr/#pseudonym_home\.dock_search_inline #search_entanglement \{/,
	'the inline slot has its own rule');
my ($inline_rule) = $css =~ /(#pseudonym_home\.dock_search_inline #search_entanglement \{[^}]*\})/s;
ok(defined $inline_rule, 'the inline rule is readable');
like($inline_rule // '', qr/position: fixed;/, 'it is a fixed slot');
like($inline_rule // '', qr/display: flex;/, 'the input and its button share one line');
like($css, qr/#pseudonym_home\.dock_search_inline #search \{[^}]*min-width: 0 !important;/s,
	'the input may shrink into the slot');

# --- the dock still owns the search in its markup ----------------------------
like($template, qr/<div id="search_entanglement">/,
	'the search is still the dock\'s own child');
like($template, qr/id="pseudonym_bar"/,
	'and the faces are still the row it joins');

done_testing();
