# tests-for: public/css/universal.css templates/ide.html.ep public/js/universal/07_hints_long_press_multiselect.js public/js/universal.js
# covers:    Every explicitly clickable control wears the pointer hand, not only a <button> or an element that remembered the .hover class: buttons and button-shaped inputs, selects, links, disclosure summaries, labels that target a control, ARIA controls, inline onclick targets, ui-button/window tiles and the hinted or hover-marked images the program uses as buttons. Disabled controls keep the plain arrow.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use JawnOSTest;
use RepoSource;
use File::Slurp qw(read_file);

my $root = repo_root();
my $css = read_file("$root/public/css/universal.css");

# The shared pointer rule covers the real control tags and the house's
# clickable conventions in one place.
my ($pointer_block) = $css =~ /(\/\* ---- the pointer hand.*?cursor: var\(--jawnos-cursor-pointer, pointer\);\s*\})/s;
ok(defined $pointer_block, 'universal.css has one pointer-hand rule for clickable controls');

for my $selector (
	qw/button select summary label[for] .hover .hover_showing .ui-button .window_toggle/,
	'body .jawnos_clickable',
	'a[href]', '[onclick]',
	'input[type=button]', 'input[type=submit]', 'input[type=reset]', 'input[type=image]',
	'input[type=checkbox]', 'input[type=radio]', 'input[type=color]', 'input[type=file]',
	'[role="button"]', '[role="tab"]', '[role="option"]', '[role="menuitem"]',
	'[role="link"]', '[role="switch"]', '[role="checkbox"]',
	'img.hover', 'img[hint]', 'img[onclick]',
) {
	like($pointer_block, qr/\Q$selector\E/, "the pointer hand reaches $selector");
}

# Disabled controls do not advertise a click.
my ($disabled_block) = $css =~ /(button:disabled[^{]*\{[^}]*cursor: var\(--jawnos-cursor-default, default\);)/s;
ok(defined $disabled_block, 'disabled controls keep the plain arrow');
for my $selector ( 'button:disabled', 'select:disabled', 'input:disabled', '[aria-disabled="true"]', '.ui-state-disabled', '.disabled' ) {
	like($disabled_block, qr/\Q$selector\E/, "$selector is reset to the default cursor");
}

# The old hover-only rule keeps its one job for any sheet that still expects it.
like($css, qr/\.hover:hover\s*\{\s*cursor: var\(--jawnos-cursor-pointer, pointer\);/s,
	'a hover-marked control still asks the pointer variable on hover');

# The Claims graph's clickable job cards: the graph node had the hand but the
# work-board card beside it did not.
my $ide = read_file("$root/templates/ide.html.ep");
like($ide, qr/#ide_claims \.wb_card\[data-job-detail\]/,
	'the clickable work-board card in Claims wears the pointer hand too');

# Explicitly clickable elements that never got a class or attribute: the universal
# script marks the nearest handler-bearing ancestor on pointerover and the sheet
# dresses that mark.
my $pointer_js = read_file("$root/public/js/universal/07_hints_long_press_multiselect.js");
like($pointer_js, qr/function jawnosPointerAffordance\(\)/, 'the desk marks explicitly clickable controls');
like($pointer_js, qr/classList\.add\('jawnos_clickable'\)/, 'a clickable control gets the pointer class');
like($pointer_js, qr/document\.addEventListener\(overEvent, onOver, true\)/, 'the mark follows the pointer over the page with one capture listener');
like($pointer_js, qr/cs\.cursor !== 'auto' && cs\.cursor !== 'default'/, 'text, grab, move and resize cursors are left alone');
like($pointer_js, qr/\^\(INPUT\|TEXTAREA\|SELECT\|OPTION\|OPTGROUP\)\$/, 'form fields keep their own cursor');
like($pointer_js, qr/directClick\(node\)/, 'a direct click handler marks the control');
like($pointer_js, qr/delegatedMatch\(node\)/, 'a delegated click selector marks the control it matches');

# The desk's cursor sets rule: no literal cursor keyword escapes the map.
unlike($css, qr/cursor:\s*(?!var\()[a-z-]/, 'universal.css has no cursor that ignores the set');

done_testing();
