# tests-for: templates/soft_keyboard.html.ep public/js/manager/soft_keyboard/01_scroll_dictate.js public/js/manager/soft_keyboard/04_eval_text.js public/css/soft_keyboard.css perl/help/topics_mail.pl
# covers:    The special characters are two pages laid out like the stock phone
#            keyboard (Samsung, Gboard, iOS): digits across the top, punctuation
#            below, and a fourth row with the 1/2 page key and backspace at its
#            ends. The stock set fills those four rows; three rows beneath each
#            keep the house's maths, arrows, marks and fractions, so nothing the
#            keyboard could type is lost. The 1/2 key flips the pages and prints
#            2/2 on the second, and #+= opens on page one again.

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

is_deeply([ map { scalar @$_ } @rows1 ], [ 10, 10, 10, 7, 10, 10, 10 ],
	'the first page is the stock seven rows, with the page row carrying seven characters');
is_deeply([ map { scalar @$_ } @rows2 ], [ 10, 10, 10, 7, 10, 10, 9 ],
	'the second page is the same seven rows, so the dock keeps one height');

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
is(scalar(@all), 133, 'the two pages carry every key, with the digit row on both');

my %seen;
my @dupes = sort grep { $seen{$_}++ } @all;
is_deeply(\@dupes, [ '0', '1', '2', '3', '4', '5', '6', '7', '8', '9' ],
	'only the digits repeat across the two pages');

my %uniq = map { $_ => 1 } @all;
is(scalar(keys %uniq), 123, 'every character the keyboard could type still has a key');
ok($uniq{'₩'} && $uniq{'◦'} && $uniq{'○'} && $uniq{'●'} && $uniq{'□'} && $uniq{'■'}
	&& $uniq{'◇'} && $uniq{'▪'} && $uniq{'¤'} && $uniq{'ı'},
	'the stock keyboard\'s marks are there too');
ok($uniq{'←'} && $uniq{'⅔'} && $uniq{'₹'} && $uniq{'—'} && $uniq{'™'},
	'and the house\'s maths, arrows, currencies and marks are kept on the rows beneath');

# --- the page key ----------------------------------------------------------
like($js, qr/var jawnSoftSymPage = 1;/,
	'the dock remembers which special-character page is showing');
like($js, qr/function softKbSymPageShow\(page\) \{/,
	'one function shows a page and names the key');
like($js, qr/\.text\(jawnSoftSymPage == 2 \? '2\/2' : '1\/2'\)/,
	'the key prints 1/2 or 2/2, the way Samsung does');
like($js, qr/if \(mode == 'symbols' && jawnSoftMode != 'symbols'\) \{ jawnSoftSymPage = 1; \}/,
	'#+= opens on the first page again');
like($js, qr/if \(mode == 'symbols'\) \{ softKbSymPageShow\(jawnSoftSymPage\); \}/,
	'the panel follows the remembered page');
like($js, qr/if \(b\.attr\('data-kb_action'\) == 'sym_page'\) \{ softKbSymPageToggle\(\); return; \}/,
	'the 1/2 key flips the pages');

# --- a keyboard grid, not a wrapping scroll box ---------------------------
like($css, qr/\.soft_kb_symbols \{[^}]*flex-direction: column/s,
	'a page is a column of keyboard rows');
like($css, qr/\.soft_kb_symbols\[hidden\] \{\s*display: none;?\s*\}/s,
	'a hidden page is not drawn');
like($css, qr/\.soft_kb_sym \{[^}]*flex: 1 1 0;/s,
	'keys share a row, so the grid lines up like a keyboard');
like($css, qr/\.soft_kb_sym \{[^}]*height: 32px;/s,
	'the seven rows keep the dock to a phone keyboard\'s height');
like($css, qr/\.soft_kb_sym_mod \{[^}]*flex: 0 0 52px;/s,
	'the page key and backspace are the wider end keys');
unlike($css, qr/\.soft_kb_symbols \{[^}]*max-height: 34vh/s,
	'the old scrolling symbol box is gone');

# --- the help names the stock layout --------------------------------------
like($help, qr/two pages of special characters laid out like the stock phone keyboard: digits across the top/,
	'the keyboard help names the stock layout');
like($help, qr/a 1\/2 key in the fourth row that flips to the other page/,
	'and the key that flips them');
unlike($help, qr/It has three pages - letters, a calculator and a page of special characters/,
	'the old one-page sentence is gone');

done_testing();
