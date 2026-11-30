# tests-for: public/js/manager/studio/07_layout.js templates/studio/style.html.ep perl/help/topics_apps.pl
# covers:    Studio panels wear the desk's window effects. A panel travels into
#            and out of its own taskbar entry when minimized or restored, the
#            maximize/restore stretch, a raise gives the jiggle and a pin the
#            lock, and a dragged title bar leans like a soft sheet. Every motion
#            obeys the shared Window Effects level and the reduced-motion rule,
#            and the drag saves an untransformed box. Structure only; pixels are
#            not asserted here.

use strict;
use warnings;

use FindBin;
use Test::More;

sub slurp {
	my ($path) = @_;
	open my $fh, '<', $path or die "cannot read $path: $!";
	local $/;
	my $text = <$fh>;
	close $fh;
	return $text;
}

my $root = $FindBin::Bin;
$root =~ s{/t$}{};
my $layout = slurp("$root/public/js/manager/studio/07_layout.js");
my $style  = slurp("$root/templates/studio/style.html.ep");
my $help   = slurp("$root/perl/help/topics_apps.pl");

# --- the effects are the desk's own machinery, not a second copy ------------
like($layout, qr/function studioPanelEffectsOn\(\)\s*\{[\s\S]*?jawnosWindowEffectsOn/,
	'a panel asks the desk whether Window Effects are on');
like($layout, qr/function studioPanelEffect\(name, effect, aimed\)/,
	'one helper applies a window one-shot to a panel');
like($layout, qr/jawnosWindowEffect\(panel, effect\)/,
	'the panel wears the same effect class a desk window does');
like($layout, qr/function studioPanelEffectAim\(panel, control\)/,
	'the minimise and restore are aimed at a control');
like($layout, qr/--je-out-x/, 'the aim writes the horizontal travel');
like($layout, qr/--je-out-y/, 'the aim writes the vertical travel');
like($layout, qr/--je-in-y/, 'the aim writes the shorter restore travel');
like($layout, qr/--je-out-sx/, 'the aim writes the control width');
like($layout, qr/--je-out-sy/, 'the aim writes the control height');
like($layout, qr/\.studio_panel_task\[data-panel="' \+ name \+ '"\]/,
	'a panel travels into its own taskbar entry');
like($layout, qr/function studioPanelEffectControlShown\(node\)/,
	'an entry that is scrolled off screen is not chased');

# --- minimize waits for the out motion, and a restore can cancel it ---------
my ($minimize) = $layout =~ /(function studioPanelMinimizeOut\(name\)\s*\{.*?\n\})/s;
ok($minimize, 'the minimize-out helper is found');
like($minimize, qr/studioPanelEffect\(name, 'out', true\)/, 'the minimize plays the out motion');
like($minimize, qr/el\.studioHideToken = token;/, 'the pending hide carries a token');
like($minimize, qr/addEventListener\('animationend', finish\)/, 'the hide waits for the motion to end');
like($minimize, qr/panel\.addClass\('studio_panel_minimized'\)/, 'the hide happens when the motion ends');
like($layout, qr/function studioPanelEffectsCancelHide\(name\)/,
	'a restore can cancel the pending hide');
like($layout, qr/studioPanelEffectsCancelHide\(name\);\s*\n\tif \(minimized\)/,
	'a toggle cancels any hide still in flight before it decides');

my ($set_min) = $layout =~ /(function studioPanelSetMinimized\(name, minimized, persist\)\s*\{.*?\n\})/s;
ok($set_min, 'the minimize/restore entry point is found');
like($set_min, qr/var was_visible = !state\.minimized;/, 'the toggle knows whether the panel was showing');
like($set_min, qr/was_visible && studioPanelMinimizeOut\(name\)/,
	'a visible panel leaves through the out motion');
like($set_min, qr/var was_minimized = !!state\.minimized;/, 'the restore knows whether the panel was hidden');
like($set_min, qr/if \(was_minimized\) \{ studioPanelRestoreIn\(name\); \}/,
	'a hidden panel returns through the in motion');

# --- the other motions ------------------------------------------------------
my ($maximize) = $layout =~ /(function studioPanelToggleMaximized\(name, persist\)\s*\{.*?\n\})/s;
ok($maximize, 'the maximize/restore helper is found');
like($maximize, qr/studioPanelEffect\(name, 'stretch'\)/, 'maximize and restore stretch');

# --- the aimed motion crosses the desk edge without being cut off ----------
like($layout, qr/function studioPanelEffectUnclip\(\)/,
	'the desk lets go of its clip for the aimed motion');
like($layout, qr/studio_grid_effect/, 'the unclip is a desk class');
like($layout, qr/if \(aimed_ok\) \{[\s\S]{0,160}?studioPanelEffectUnclip\(\);/,
	'only an aimed motion opens the clip');
like($style, qr/\.studio_grid\.studio_grid_effect\s*\{[^}]*overflow:\s*visible/s,
	'the class opens the desk clip so a panel can reach the taskbar');
like($layout, qr/studioPanelSetPinned\(name, !state\.pinned, true\);[\s\S]{0,200}?studioPanelEffect\(name, 'lock'\)/,
	'the pin gives the lock kick');
like($layout, qr/if \(!was_minimized\) \{ studioPanelEffect\(panel_keys\[key\], 'jiggle'\); \}/,
	'a restored shortcut keys the in motion, not a second jiggle');

# --- the drag leans, then saves an untransformed box ------------------------
like($layout, qr/studioPanelWobbleStart\(name\);/, 'a drag starts the soft-sheet wobble');
like($layout, qr/studioPanelWobbleMove\(studioPanelDrag\.name, original\.clientX, original\.clientY\);/,
	'pointermove feeds the wobble');
like($layout, qr/studioPanelWobbleStop\(drag\.name\);/, 'the release settles the wobble');
like($layout, qr/function studioCapturePanelCssBox\(name\)/,
	'a dragged box is read from CSS, not a transformed rect');
like($layout, qr/studioCapturePanelCssBox\(drag\.name\)/, 'the drag release uses the CSS capture');
unlike($layout, qr/studioCapturePanelBox\(drag\.name\)/, 'the drag release never saves a transformed rect');
like($layout, qr/jawnosWindowWobbleStart\(panel\)/, 'the wobble is the desk window physics');

# --- the stylesheet names the same keyframes -------------------------------
like($style, qr/\.studio_panel\.jawnos_wobbling\s*\{/, 'a held panel gets the wobble pivot');
like($style, qr/\.studio_panel\.jawnos_effect_stretch\s*\{[^}]*jawnos_window_stretch/s,
	'the stretch uses the spread keyframes');
like($style, qr/\.studio_panel\.jawnos_effect_in\s*\{[^}]*jawnos_window_bounce_in/s,
	'the restore uses the bounce-in keyframes');
like($style, qr/\.studio_panel\.jawnos_effect_out\s*\{[^}]*jawnos_window_bounce_out/s,
	'the minimize uses the bounce-out keyframes');
like($style, qr/\.studio_panel\.jawnos_effect_in\.jawnos_effect_control\s*\{[^}]*jawnos_window_from_control/s,
	'the restore travels out of the taskbar entry');
like($style, qr/\.studio_panel\.jawnos_effect_out\.jawnos_effect_control\s*\{[^}]*jawnos_window_into_control/s,
	'the minimize travels into the taskbar entry');
like($style, qr/\.studio_panel\.jawnos_effect_lock\s*\{[^}]*jawnos_window_lock/s,
	'the pin uses the lock keyframes');
like($style, qr/\.studio_panel\.jawnos_effect_jiggle\s*\{[^}]*jawnos_window_jiggle/s,
	'the raise uses the jiggle keyframes');
like($style, qr/prefers-reduced-motion: reduce[\s\S]{0,600}?\.studio_panel\.jawnos_effect_stretch[\s\S]{0,300}?animation-duration:\s*1ms/s,
	'reduced motion finishes the panel motions at once');

# --- the help says the panels wear the desk's effects -----------------------
like($help, qr/A panel moves with the same Window Effects as the desk/,
	'help names the panel window effects');
like($help, qr/leans while its title bar is dragged/, 'help describes the drag lean');
like($help, qr/the level is chosen in Configure, under Window Effects/,
	'help points at the Window Effects level');

done_testing();
