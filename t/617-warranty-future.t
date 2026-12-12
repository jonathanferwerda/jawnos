# tests-for: lib/JawnOS/Domain/Resolve.pm lib/JawnOS/Controller/manager_configure4.pm lib/JawnOS/Controller/manager_misc14.pm lib/JawnOS/Manager/Part14.pm public/js/manager/configure.js public/js/manager/configure/04_currency_backup.js public/js/manager/time_preview.js public/js/manager/soft_keyboard/03_convert.js public/css/manager.css perl/help/topics_mail.pl perl/help/topics_features.pl perl/help/topics_configure.pl t/lib/configure_blur_save.js
# covers:    A warranty is always a moment ahead of its record. A length typed
#            either way ("10y", "-10y") is stored in the house's negative form
#            and reads ahead; a written date behind now is refused, the
#            appointment field wears a red edge, and the press keeps the app's
#            default. A Configure input that saved wears a light-green edge for
#            five seconds. Leaving the field saves it even when the keys wrote
#            the value by script (no native change fires for those edits).

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);
use JawnOSTest;

my $now = ts(2026, 12, 4, 12, 0, 0);

# ---------------------------------------------------------- the value stored
is(&subs::warranty_setting_normalize('10y', $now), '-10y',
	'a length ahead is stored in the house form, whichever sign was typed');
is(&subs::warranty_setting_normalize('-10y', $now), '-10y',
	'the negative form stays negative');
is(&subs::warranty_setting_normalize('+10y', $now), '-10y',
	'a plus sign is dropped');
is(&subs::warranty_setting_normalize('ten years', $now), '-10 years',
	'words become digits so the stored form reads back');
is(&subs::warranty_setting_normalize('in 2 days', $now), '-2 days',
	'an "in" length is stored as the same span ahead');
is(&subs::warranty_setting_normalize('Nov 12 2032', $now), 'Nov 12 2032',
	'a written date ahead is kept as written');
ok(!defined &subs::warranty_setting_normalize('Nov 12 2022', $now),
	'a written date behind now is refused');
ok(!defined &subs::warranty_setting_normalize('yesterday', $now),
	'a past day-word is refused');
ok(!defined &subs::warranty_setting_normalize('', $now), 'a blank warranty stores nothing');

# the stored forms really are ahead when the rest of the house reads them
ok(&subs::ago_calc('-10y', $now) > $now, 'the stored length reads ahead');
ok(&subs::ago_calc('-10 years', $now) > $now, 'the stored words read ahead');
ok(&subs::ago_calc('-2 days', $now) > $now, 'the stored "in" span reads ahead');
is(&subs::ago_calc('Nov 12 2032', $now), ts(2032, 11, 12, 12), 'the stored date reads as written');

# ------------------------------------------------------------------- wiring
my $configure = read_file(root() . '/lib/JawnOS/Controller/manager_configure4.pm');
like($configure, qr/warranty_setting_normalize\(\$value/,
	'the Configure save normalizes a warranty before writing it');
like($configure, qr/warranty_not_ahead/,
	'a refused warranty answers with an error the field can show');
like($configure, qr/if \(\$setting eq 'warranty'\) \{\s*&Websocket::send.*\$c->render\(json/s,
	'the saved warranty comes back as JSON with its canonical value, before the redraw');

my $preview = read_file(root() . '/lib/JawnOS/Controller/manager_misc14.pm');
like($preview, qr/my \$warranty_anchor =/,
	'the preview anchors the warranty on the record moment');
like($preview, qr/ahead => \$warranty_ahead/,
	'and says whether the warranty is ahead of it');

my $reset = read_file(root() . '/lib/JawnOS/Manager/Part14.pm');
like($reset, qr/my \$warranty_typed =/, 'a press knows whether a warranty was typed');
like($reset, qr/\$warranty <= \$warranty_holder/,
	'a typed warranty behind its record is refused');

my $tp = read_file(root() . '/public/js/manager/time_preview.js');
like($tp, qr/warranty_not_ahead/, 'the appointment field is marked when it is behind');
my $css = read_file(root() . '/public/css/manager.css');
like($css, qr/\.configure_input\.configure_saved/, 'a saved input wears the light-green edge');
like($css, qr/\.configure_input\.configure_bad/, 'a refused input wears red');
like($css, qr/\.warranty\.main_input\.warranty_not_ahead/, 'the appointment warranty field wears red');

my $configure_js = read_file(root() . '/public/js/manager/configure.js');
like($configure_js, qr/function jawnosConfigureFlash/, 'the panel has one save flash');
like($configure_js, qr/\}, 5000\)/, 'the flash lasts five seconds');
like($configure_js, qr/configure_saved/, 'the flash is the light-green class');
like($configure_js, qr/response\.ok === 0/, 'a refused save is not painted as saved');
my $grabber = read_file(root() . '/public/js/manager/configure/04_currency_backup.js');
like($grabber, qr/data\['flash'\]/, 'a redrawn ability carries the flash to its new input');

# --- leaving the field saves a script-written value ---------------------------
# The soft keys write with setRangeText/value=, and Chromium fires no change
# on blur for those edits, so a warranty typed on the keys and left never
# posted. The panel snapshots the value at focus and posts any moved value
# on focusout, once.
like($configure_js, qr/function jawnosConfigureSaveValue/, 'one reader of the value a save posts');
like($configure_js, qr/\$\(document\)\.on\('focusin', '\.configure_input'/,
	'the value at focus is remembered');
like($configure_js, qr/\$\(document\)\.on\('focusout', '\.configure_input'/,
	'leaving the field is a save too');
like($configure_js, qr/configure_inflight_value/, 'a native change in flight is not posted twice');
like($configure_js, qr/error: function\(\) \{ jawnosConfigureFlash\(e, false\); \}/,
	'a refused request wears the red edge instead of silence');

my $node = `command -v node 2>/dev/null`;
chomp $node if defined $node;
if ($node && -x $node) {
	my $cmd = $node . ' "' . $FindBin::Bin . '/lib/configure_blur_save.js" "' . root() . '/public/js/manager/configure.js" 2>&1';
	my $out = `$cmd`;
	my $status = $? >> 8;
	my @lines = grep { /^(?:not )?ok / } split /\n/, $out;
	ok(scalar @lines >= 8, 'the blur-save harness ran');
	for my $line (@lines) {
		my ($verdict, $name) = $line =~ /^(ok|not ok) (.*)$/;
		ok($verdict eq 'ok', $name);
	}
	is($status, 0, 'the blur-save harness exits clean');
}
else {
	skip 'node is not installed', 10;
}


my $kb = read_file(root() . '/public/js/manager/soft_keyboard/03_convert.js');
unlike($kb, qr/jawnSoftContext == 'warranty'\) \{ v = '-'/,
	'a warranty chip is no longer forced negative');
like($kb, qr/items: \['1d', '1w', '1M', '3M', '6M', '1y', '2y', '5y', '10y'\]/,
	'the fixed warranty chips read forward');

my $kb_help = read_file(root() . '/perl/help/topics_mail.pl');
like($kb_help, qr/a warranty offers 1d through 10y/,
	'the keyboard help says a warranty chip is a length ahead');
my $features = read_file(root() . '/perl/help/topics_features.pl');
like($features, qr/A written date behind the record is refused/,
	'the appointment help explains the red edge');
my $configure_help = read_file(root() . '/perl/help/topics_configure.pl');
like($configure_help, qr/10y and -10y both mean ten years from now/,
	'the Configure help explains the house-wide form');

done_testing();
