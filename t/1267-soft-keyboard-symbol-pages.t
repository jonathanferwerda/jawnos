# tests-for: templates/soft_keyboard.html.ep public/js/manager/soft_keyboard/01_scroll_dictate.js public/js/manager/soft_keyboard/04_eval_text.js public/css/soft_keyboard.css perl/help/topics_mail.pl
# covers:    The special characters are two pages, split the way the phone
#            keyboards people already know do it (Gboard, iOS, Samsung): page
#            one is punctuation and the everyday symbols, page two currency,
#            maths, arrows, marks and fractions. Both pages carry six rows so
#            the dock keeps its height, the panel's 1/2 key flips them and
#            prints 2/2 on the second page, and #+= opens on page one again.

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
like($tpl, qr{<div class="soft_kb_symbols" data-kb_sym_page="1"><%== \$symbols_page->\(\\\@symbols_page1\) %>},
	'the first special-character page draws its rows');
like($tpl, qr{<div class="soft_kb_symbols" data-kb_sym_page="2" hidden><%== \$symbols_page->\(\\\@symbols_page2\) %>},
	'the second page is in the panel, hidden');
like($tpl, qr/data-kb_action="sym_page"[\s\S]{0,140}?>1\/2</,
	'the bottom row carries the 1/2 page key');
like($tpl, qr/my \$symbols_page = sub \{[\s\S]*?return \$html;[\s\S]*?\}; %>/,
	'the renderer returns the rows it builds, so a page is not drawn empty');
like($tpl, qr/class="soft_kb_key soft_kb_space" data-kb_key="space"/,
	'the character pages keep a space bar');
like($tpl, qr/class="soft_kb_key soft_kb_mod" data-kb_key="backspace"/,
	'and a backspace key, as a phone keyboard does');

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

is(scalar(@rows1), 6, 'the first page is six rows');
is(scalar(@rows2), 6, 'the second page is six rows, so the dock keeps one height');
is_deeply($rows1[0], [ '[', ']', '{', '}', '#', '%', '^', '*', '+' ],
	'the first page opens on brackets and everyday symbols, as Gboard and iOS lay it out');
is_deeply($rows1[2], [ '.', ',', '?', '!', q{'}, '"', '-', ':', ';' ],
	'the punctuation row a thumb knows is here');
is_deeply($rows2[0], [ '±', '×', '÷', '−', '≠', '≈', '≤', '≥', '∞' ],
	'the second page opens on the maths operators');

ok((grep { @$_ > 9 } (@rows1, @rows2)) == 0, 'no row is wider than nine keys');

my @all = ( ( map { @$_ } @rows1 ), ( map { @$_ } @rows2 ) );
is(scalar(@all), 103, 'every character the old single page held still has a key');

my %seen;
my @dupes = grep { $seen{$_}++ } @all;
is_deeply(\@dupes, [], 'no character is repeated across the two pages');

my %on1 = map { $_ => 1 } map { @$_ } @rows1;
my %on2 = map { $_ => 1 } map { @$_ } @rows2;
ok($on1{'.'} && $on1{','} && $on1{'?'} && $on1{'!'},
	'punctuation and the full stop stay on the first page');
ok($on2{'←'} && $on2{'→'} && $on2{'½'} && $on2{'©'},
	'arrows, fractions and marks moved to the second page');
ok(!$on1{'∞'} && !$on2{'.'}, 'the pages do not repeat each other');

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
like($css, qr/\.soft_kb_sym_page_key \{/,
	'the 1/2 key has a face of its own');
unlike($css, qr/\.soft_kb_symbols \{[^}]*max-height: 34vh/s,
	'the old scrolling symbol box is gone');

# --- the help says four pages ----------------------------------------------
like($help, qr/It has four pages in all - letters, a calculator, and two pages of special characters/,
	'the keyboard help names the four pages');
like($help, qr/a 1\/2 key on the character pages flips to the other page/,
	'and the key that flips them');
unlike($help, qr/It has three pages - letters, a calculator and a page of special characters/,
	'the old one-page sentence is gone');

done_testing();
