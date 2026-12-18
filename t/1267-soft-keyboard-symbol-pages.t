# tests-for: templates/soft_keyboard.html.ep public/js/manager/soft_keyboard.js public/js/manager/soft_keyboard/01_scroll_dictate.js public/js/manager/soft_keyboard/04_eval_text.js public/js/manager/soft_keyboard/05_vault_ime.js public/js/manager/soft_keyboard/06_variants.js public/css/soft_keyboard.css perl/help/topics_mail.pl
# covers:    The two special-character pages are the stock phone keyboard's own
#            four rows (digits on top, punctuation below, the 1/2 row with the
#            backspace at its right). The house's remaining maths, arrows,
#            currencies, marks and fractions ride on the keys as held variants,
#            opened above the finger by a long press, so the pages stand at the
#            stock keyboard's height and no character is lost. #+= opens on page
#            one, and the 1/2 key flips and prints 2/2. A URL field swaps the
#            bottom row for the address bar's (slash, www., Go); the input
#            method gets that fact from the app's URI variation.

use strict;
use warnings;
use utf8;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);
use RepoSource;

my $tpl = read_file(repo_root() . '/templates/soft_keyboard.html.ep');
utf8::decode($tpl);
my $js  = js_source('public/js/manager/soft_keyboard.js');
my $vars = read_file(repo_root() . '/public/js/manager/soft_keyboard/06_variants.js');
my $css = read_file(repo_root() . '/public/css/soft_keyboard.css');
my $help = help_source();

# --- the panels ------------------------------------------------------------
like($tpl, qr{<div class="soft_kb_symbols" data-kb_sym_page="1"><%== \$symbols_page->\(1, \\\@symbols_page1\) %>},
	'the first special-character page draws its rows');
like($tpl, qr{<div class="soft_kb_symbols" data-kb_sym_page="2" hidden><%== \$symbols_page->\(2, \\\@symbols_page2\) %>},
	'the second page is in the panel, hidden');
like($tpl, qr/class="soft_kb_sym soft_kb_sym_mod soft_kb_sym_page_key" data-kb_action="sym_page"/,
	'the fourth row carries the 1/2 page key as a wider end key');
like($tpl, qr/class="soft_kb_sym soft_kb_sym_mod" data-kb_key="backspace"/,
	'and the backspace as the other wider end key');
like($tpl, qr/\$html \.= \$page_key if \$row_number == 4;/,
	'the renderer puts the page key at the start of the fourth row');
like($tpl, qr/\$html \.= \$backspace if \$row_number == 4;/,
	'and the backspace at its end');
like($tpl, qr/\$variants_attr->\(\$_\)/,
	'the renderer gives a key the marks it holds');
like($tpl, qr/class="soft_kb_key"<%== \$variants_attr->\('\.'\) %> data-kb_char="\."/,
	'the bottom full stop holds the ellipsis and middle dot too');

# the bottom row keeps the space bar and the full stop, as a phone keyboard does
my ($bottom) = $tpl =~ m{<div class="soft_kb_row">\s*<button[^>]*data-kb_mode="letters">abc</button>\s*<button[^>]*data-kb_mode="calc">123</button>([\s\S]*?)</div>}s;
ok($bottom, 'the bottom row is found');
like($bottom, qr/data-kb_key="space"/, 'the bottom row keeps a space bar');
like($bottom, qr/data-kb_char="\." aria-label="<%= &subs::ui\('Full stop'\) %>">\.</,
	'and a full stop, as the stock keyboard puts one there');
unlike($bottom, qr/data-kb_action="sym_page"|data-kb_key="backspace"/,
	'the page switch and backspace live in the character grid, not the bottom row');

# --- pull the two pages and their rows apart -------------------------------
sub page_rows {
	my $name = shift;
	my ($block) = $tpl =~ /my \@$name = \(\n(.*?)\n\); %>/s;
	return () unless defined $block;
	my @rows;
	for my $line (split /\n/, $block) {
		next unless $line =~ /^\s*\[\s*(.*?)\s*\],?\s*$/;
		my $inner = $1;
		my @chars;
		while ($inner =~ /'((?:[^'\\]|\\.)*)'|"([^"]*)"/g) {
			my $c = defined $1 ? $1 : $2;
			$c =~ s/\\\\/\\/g;
			$c =~ s/\\'/'/g;
			push @chars, $c;
		}
		push @rows, \@chars;
	}
	return @rows;
}

my @rows1 = page_rows('symbols_page1');
my @rows2 = page_rows('symbols_page2');

is_deeply([ map { scalar @$_ } @rows1 ], [ 10, 10, 10, 7 ],
	'the first page is the stock four rows, the page row carrying seven characters');
is_deeply([ map { scalar @$_ } @rows2 ], [ 10, 10, 10, 7 ],
	'the second page is the same four rows, so the dock keeps one height');

is_deeply($rows1[0], [ '1', '2', '3', '4', '5', '6', '7', '8', '9', '0' ],
	'the first page opens on digits, as the stock keyboard does');
is_deeply($rows1[1], [ '+', '×', '÷', '=', '/', '_', '<', '>', '[', ']' ],
	'then the stock keyboard\'s operator row');
is_deeply($rows1[2], [ '!', '@', '#', '$', '%', '^', '&', '*', '(', ')' ],
	'then its punctuation row');
is_deeply($rows1[3], [ '-', q{'}, '"', ':', ';', ',', '?' ],
	'its fourth row carries the marks the page key sits beside');

is_deeply($rows2[0], [ '1', '2', '3', '4', '5', '6', '7', '8', '9', '0' ],
	'the second page opens on the same digits row');
is_deeply($rows2[1], [ '`', '~', '\\', '|', '{', '}', '€', '£', '¥', '₩' ],
	'then the stock keyboard\'s second operator row');
is_deeply($rows2[2], [ '◦', '•', '○', '●', '□', '■', '♠', '♥', '◇', '♣' ],
	'then its shape and suit row');
is_deeply($rows2[3], [ '☆', '▪', '¤', 'ı', '«', '»', '¿' ],
	'and the marks beside the 2/2 key');

ok((grep { @$_ > 10 } (@rows1, @rows2)) == 0, 'no row is wider than ten keys');

my @all = ( ( map { @$_ } @rows1 ), ( map { @$_ } @rows2 ) );
is(scalar(@all), 74, 'the two pages carry the stock seventy-four keys');
my %visited;
my @dupes = sort grep { $visited{$_}++ } @all;
is_deeply(\@dupes, [ '0', '1', '2', '3', '4', '5', '6', '7', '8', '9' ],
	'only the digits repeat across the two pages');
my %visible = map { $_ => 1 } @all;
is(scalar(keys %visible), 64, 'sixty-four distinct page keys, the stock set');

# --- the held marks --------------------------------------------------------
my ($var_block) = $tpl =~ /my %kb_variants = \((.*?)\n\); %>/s;
ok($var_block, 'the held-mark map is found');
my %variants;
for my $line (split /\n/, $var_block // '') {
	next unless $line =~ /^\s*("(?:[^"\\]|\\.)*"|'(?:[^'\\]|\\.)*')\s*=>\s*\[(.*?)\],?\s*$/;
	my ($key_lit, $inner) = ($1, $2);
	my $key = $key_lit =~ /^"(.*)"$/ ? $1 : $key_lit =~ /^'(.*)'$/ ? $1 : $key_lit;
	my @chars;
	while ($inner =~ /'((?:[^'\\]|\\.)*)'|"([^"]*)"/g) {
		my $c = defined $1 ? $1 : $2;
		$c =~ s/\\\\/\\/g;
		$c =~ s/\\'/'/g;
		push @chars, $c;
	}
	$variants{$key} = \@chars;
}

is(scalar(keys %variants), 16, 'sixteen keys own the extra marks');
my @held = map { @{ $variants{$_} } } sort keys %variants;
is(scalar(@held), 58, 'they carry the fifty-eight characters the pages no longer show');
my %held_seen;
my @held_dupes = grep { $held_seen{$_}++ } @held;
is_deeply(\@held_dupes, [], 'no held mark is offered by two keys');
# the bottom row's full stop is a character key too, though it is not in the grid
$visible{'.'} = 1;
my @on_page = grep { $visible{$_} } @held;
is_deeply(\@on_page, [], 'a held mark is never already on a page');
my %reached = ( %visible, map { $_ => 1 } @held );
is(scalar(keys %reached), 123, 'the pages and their holds still reach every character');

is_deeply($variants{"'"}, [ '‘', '’' ], 'the quote key holds the curly quotes');
is_deeply($variants{'"'}, [ '“', '”' ], 'and the double-quote key its pair');
is_deeply($variants{'<'}, [ '≤', '←', '↑', '↔', '⇐' ], 'the less-than key holds its arrows');
is_deeply($variants{'>'}, [ '≥', '→', '↓', '⇒', '⇔' ], 'and the greater-than key the rest');
is_deeply($variants{'/'}, [ '½', '¼', '¾', '⅓', '⅔' ], 'the slash holds the fractions');
is_deeply($variants{'$'}, [ '₹', '₽', '₿', '¢' ], 'the dollar sign holds the other currencies');
is_deeply($variants{'.'}, [ '…', '·' ], 'and the full stop holds the ellipsis and middle dot');

my @expected = split / /,
	'° § ¶ † ‡ “ ” ‘ ’ ¡ · … — – ± − ≠ ≈ ≤ ≥ ∞ π √ ∑ ∏ ∆ ∂ ∫ ‰ ₹ ₽ ₿ ¢ © ® ™ ✓ ✗ ★ ♦ ♪ ☀ ☾ ♀ ♂ ½ ¼ ¾ ⅓ ⅔ ← → ↑ ↓ ↔ ⇒ ⇐ ⇔';
is_deeply([ sort @held ], [ sort @expected ],
	'the held marks are exactly the characters the pages used to show');

# --- the hold and its row --------------------------------------------------
like($vars, qr/var JAWN_VARIANT_HOLD = 320;/, 'a hold opens the marks after a short wait');
like($vars, qr/function softKbVariantsOpen\(b, chars\) \{/, 'one function opens the row of marks');
like($vars, qr/function softKbVariantsPoint\(x, y\) \{/, 'and one follows the finger across it');
like($vars, qr/function softKbHoldRelease\(\) \{/, 'the release picks the mark under the finger');
like($vars, qr/\$\(document\)\.on\('pointermove'/, 'a move before the wait is a scroll, not a hold');
like($vars, qr/\$\(document\)\.on\('pointerup'/, 'and the release types the pick');
like($vars, qr/\$\(document\)\.on\('contextmenu', '#jawn_soft_keyboard button'/, 'the hold suppresses the browser context menu');
like($js, qr/if \(\$\(this\)\.attr\('data-kb_variants'\) != null\) \{ softKbHoldStart\(\$\(this\), e\); return; \}/,
	'a press on a key with marks waits for the hold');
like($js, qr/function softKbHide\(\) \{\s*softKbMagnifyHide\(\);\s*softKbHoldCancel\(\);/s,
	'hiding the dock closes an open row');
like($js, qr/function softKbModeSet\(mode\) \{\s*softKbMagnifyHide\(\);\s*softKbHoldCancel\(\);/s,
	'and a page change does too');
like($js, qr/06_variants\.js/, 'the index names the new part in its split manifest');

# --- a URL field gets the address bar's row -------------------------------
like($tpl, qr/class="soft_kb_key soft_kb_url_key" data-kb_char="\/" aria-label="<%= &subs::ui\('Slash'\) %>" hidden>/,
	'the URL row holds a slash');
like($tpl, qr/class="soft_kb_key soft_kb_url_key" data-kb_char="www\." aria-label="www\." hidden>www\./,
	'and a www. key');
like($tpl, qr/class="soft_kb_key soft_kb_mod soft_kb_url_key soft_kb_go" data-kb_key="enter"/,
	'and a Go key that takes the enter action');
like($tpl, qr/class="soft_kb_key soft_kb_mod soft_kb_plain_key" data-kb_mode="calc">123</,
	'the calculator key stands aside in a URL field');
like($tpl, qr/class="soft_kb_key soft_kb_mod soft_kb_plain_key" data-kb_action="close"/,
	'and so does the bottom hide key');
like($js, qr/var jawnSoftUrl = false;/, 'the dock remembers whether the field is a URL');
like($js, qr/function softKbUrlField\(el\) \{/, 'one helper names a URL field');
like($js, qr/function softKbUrlApply\(\) \{/, 'and one swaps its bottom row');
like($js, qr/if \(type == 'url' \|\| mode == 'url'\) \{ return true; \}/,
	'a type or inputmode of url is enough');
like($js, qr/dock\.find\('\.soft_kb_plain_key'\)\.prop\('hidden', jawnSoftUrl\);/,
	'the plain keys step aside');
like($js, qr/dock\.find\('\.soft_kb_url_key'\)\.prop\('hidden', !jawnSoftUrl\);/,
	'and the URL keys appear');
like($js, qr/jawnSoftUrl = softKbUrlField\(el\);/, 'showing a field reads it');
like($js, qr/softKbModeSet\(jawnSoftNumeric \? 'calc' : 'letters'\);\s*softKbUrlApply\(\);/,
	'and its row is applied');
like($js, qr/window\.imeConfigure = function[\s\S]{0,900}?jawnSoftUrl = false;/,
	'a new editor starts without the URL row');
like($js, qr/window\.imeField = function[\s\S]{0,500}?jawnSoftUrl = !!\(jawnImeMeta && jawnImeMeta\.url\);/,
	'the app\'s URL fact shows it');
like($css, qr/\.soft_kb_go \{[^}]*color: #4f8cff;/s, 'the Go key wears the operator colour');

# --- a keyboard grid, not a wrapping scroll box ---------------------------
like($css, qr/\.soft_kb_symbols \{[^}]*flex-direction: column/s,
	'a page is a column of keyboard rows');
like($css, qr/\.soft_kb_symbols\[hidden\] \{\s*display: none;?\s*\}/s,
	'a hidden page is not drawn');
like($css, qr/\.soft_kb_sym \{[^}]*flex: 1 1 0;/s,
	'keys share a row, so the grid lines up like a keyboard');
like($css, qr/#jawn_soft_keyboard \[data-kb_variants\]::after/s,
	'a held key wears a small dot');
like($css, qr/\.soft_kb_variants \{/, 'the row of held marks has its own surface');
like($css, qr/\.soft_kb_variants\.on \{/, 'and shows while the finger is down');
like($css, qr/\.soft_kb_variant\.active \{/, 'the mark under the finger is highlighted');
like($css, qr/\.soft_kb_sym_mod \{[^}]*flex: 0 0 52px;/s,
	'the page key and backspace are the wider end keys');
unlike($css, qr/\.soft_kb_symbols \{[^}]*max-height: 34vh/s,
	'the old scrolling symbol box is gone');

# --- the help names the stock layout and the hold -------------------------
like($help, qr/two pages of special characters laid out like the stock phone keyboard: digits across the top/,
	'the keyboard help names the stock layout');
like($help, qr/a 1\/2 key in the fourth row that flips to the other page/,
	'and the key that flips them');
like($help, qr/A key with a small dot owns more marks: hold it until a row opens above your finger/,
	'and teaches the hold that finds the rest');
like($help, qr/answers on the release, so a hold can offer its other marks/,
	'and says a held key answers on the release');
like($help, qr/In a URL field the bottom row becomes the address bar\\'s row/,
	'and names the address-bar row a URL field gets');

done_testing();
