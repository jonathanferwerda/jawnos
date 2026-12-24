#!/usr/bin/perl
# tests-for: public/js/manager/thejawn_companion.js public/css/soft_keyboard.css perl/help/topics_apps.pl docs/personality-roadmap.md
# covers:    With the speech bubble and the soft keyboard or IME open, the bubble
#            anchors to the keyboard's top edge as a fixed strip the same way the
#            search row lifts, so it no longer flashes while the keyed container
#            resizes; when the keys go it returns to its usual size beside his face.
use strict;
use warnings;
use Test::More;
use File::Slurp qw(read_file);
use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use RepoSource;

my $root = repo_root();
my $js = js_source('public/js/manager/thejawn_companion.js');
my $css = read_file("$root/public/css/soft_keyboard.css");
my $help = read_file("$root/perl/help/topics_apps.pl");
my $doc = read_file("$root/docs/personality-roadmap.md");

# --- the keyboard band is measured from either keyboard ----------------------
like($js, qr/function thejawnCompanionKeyboardLift\(\)/,
	'the companion measures the band the soft keyboard takes');
like($js, qr/getPropertyValue\('--soft_kb_h'\)/,
	'the in-app keyboard publishes its top edge as --soft_kb_h, as the search row reads');
like($js, qr/innerH - bandBottom > 120/,
	'a native keyboard that shrank the visual viewport is detected too');
like($js, qr/if \(h > 0\) \{ return h; \}/,
	'the in-app dock answers first');

# --- the bubble lifts into the search row's strip ----------------------------
like($js, qr/function thejawnBubbleAnchor\(bubble, lift\)/,
	'the bubble has its own anchored placement');
like($js, qr/bubble\.addClass\('thejawn_bubble_kb'\)/,
	'which marks the bubble while it rides the keys');
like($js, qr/bubble\.removeClass\('thejawn_bubble_kb'\)/,
	'and clears the mark when the keys go');
like($js, qr/setProperty\('--thejawn_bubble_kb', Math\.round\(lift\) \+ 'px'\)/,
	'the keyboard height rides a CSS custom property');
like($js, qr/if \(thejawnBubbleAnchor\(bubble, thejawnCompanionKeyboardLift\(\)\)\) \{ return; \}/,
	'the placement anchors before the side-of-face choice');
like($js, qr/thejawnCompanionDockWatcher = new MutationObserver[\s\S]{0,400}thejawnBubblePlace\(el\)/,
	'the dock watcher lifts the bubble or puts it back when the dock shows or hides');

# --- the anchored bubble is the search row's fixed strip ---------------------
my ($anchor) = $css =~ m!(#thejawn_companion \.thejawn_bubble\.thejawn_bubble_kb \{[^}]*\})!s;
ok(defined $anchor, 'the anchored bubble has its own stylesheet rule');
like($anchor, qr/position: fixed !important;/, 'it is fixed to the glass');
like($anchor, qr/left: 10px !important;[\s\S]*?right: 10px !important;/, 'pinned across the glass like the lifted search row');
like($anchor, qr/top: auto !important;/, 'its top is released');
like($anchor, qr/bottom: var\(--thejawn_bubble_kb, 0px\) !important;/, 'its foot sits on the keyboard top');
like($anchor, qr/width: auto !important;/, 'the regular bubble width is given up while anchored');
like($anchor, qr/transform: none !important;/, 'the bubble centring transform is cleared');
like($anchor, qr/max-height: calc\(100vh - var\(--thejawn_bubble_kb, 0px\) - 16px\)/, 'it never runs past the top of the glass');
like($css, qr/#thejawn_companion \.thejawn_bubble\.thejawn_bubble_kb::before,\s*#thejawn_companion \.thejawn_bubble\.thejawn_bubble_kb::after \{\s*display: none/,
	'the tail is hidden while it rides the keys');

# --- docs and the help topic describe the anchored bubble --------------------
like($doc, qr/bubble anchors to\s+the keyboard's top edge/,
	'the roadmap records the anchored bubble');
like($help, qr/bubble anchors to the keyboard top edge across the screen like the search row/,
	'the help topic describes it in the on-screen words');
like($help, qr/returns to its usual size when they close/,
	'and that it returns to its usual size when the keys go');

done_testing();
