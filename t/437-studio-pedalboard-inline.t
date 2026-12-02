# tests-for: public/js/manager/studio/03_editing.js public/js/manager/studio/07_layout.js public/js/manager/studio/09_pedals.js templates/studio/style.html.ep
# covers:    The Studio pedalboard as a row of the Tracks panel instead of a
#            bottom sheet: opening carries #pedalboard into #studio_viewer,
#            right after the calling track's row, with the inline class and a
#            data-channel; the board follows the selection (a track panel, a
#            mixer strip, a colour swatch, a delete and a remote select) and
#            closes when there is no row left to sit under; an FX press on the
#            track the board already sits under folds it away; the CSS stops
#            the absolute bottom-sheet placement inside the viewer; and the
#            Synth taskbar entry is a pure visibility toggle. Structure only;
#            pixels are not asserted here.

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
my $edit   = slurp("$root/public/js/manager/studio/03_editing.js");
my $layout = slurp("$root/public/js/manager/studio/07_layout.js");
my $pedals = slurp("$root/public/js/manager/studio/09_pedals.js");
my $style  = slurp("$root/templates/studio/style.html.ep");

# --- the board is placed under the calling track's row ----------------------
like($edit, qr/function\s+studioPedalboardTrackRow\s*\(/,
	'the board has one notion of the row it belongs under');
like($edit, qr/studioPedalboardTrackRow\s*\([\s\S]*?'#studio_track_row_'\s*\+\s*ch/,
	'that row is the selected channel\'s track row');
like($edit, qr/function\s+studioPedalboardPlace\s*\(/,
	'the placement is one helper');
like($edit, qr/function\s+studioPedalboardPlace\s*\([\s\S]*?\.insertAfter\(\s*row\s*\)/,
	'the board is carried into the panel after the track row');
like($edit, qr/function\s+studioPedalboardPlace\s*\([\s\S]*?studio_board_inline/,
	'the inline placement wears its own class');
like($edit, qr/function\s+studioPedalboardPlace\s*\([\s\S]*?\.attr\(\s*'data-channel'/,
	'the inline board names the track it belongs to');
like($edit, qr/function\s+studioPedalboardOpen\s*\(show\)\s*\{[\s\S]*?board\.show\(\);[\s\S]*?studioPedalboardPlace\(\);/,
	'opening places the board under the selected track before it is drawn');

# --- it follows the selection, and closes when the row is gone --------------
like($edit, qr/function\s+studioPedalboardFollow\s*\(/,
	'a follow helper exists');
like($edit,
	qr/function\s+studioPedalboardFollow\s*\(\)\s*\{[\s\S]*?is\(\s*':visible'\s*\)[\s\S]*?studioPedalboardPlace\(\)[\s\S]*?studioPedalboardOpen\(\s*false\s*\)/,
	'a visible board re-places itself, and closes when it has no row');
like($layout,
	qr/'#studio_pedalboard_close'[\s\S]*?studioPedalboardOpen\(\s*false\s*\)/,
	'the Close button still hides it');

# --- FX folds an already-open board for its own track -----------------------
like($layout,
	qr/'\.studio_track_fx'[\s\S]*?is\(\s*':visible'\s*\)[\s\S]*?attr\(\s*'data-channel'\s*\)[\s\S]*?studioPedalboardOpen\(\s*false\s*\)[\s\S]*?return;[\s\S]*?studioRackRender\(\s*ch\s*\)/,
	'FX on the track the board is under closes it; any other track opens it');
like($layout,
	qr/'\.studio_track_fx'[\s\S]*?studioPedalboardOpen\(\s*true\s*\)/,
	'FX still opens the board');

# --- the selection clicks move the board ------------------------------------
like($layout,
	qr/click',\s*'\.studio_track_panel,\s*\.channel,\s*\.studio_track_colour'[\s\S]*?studioPedalboardFollow\(\)/,
	'a click on a track panel, a strip or a colour swatch moves the board');
like($layout,
	qr/studioRemoveTrack\(\s*ch\s*\);\s*\n?\s*\/\/ The board may have been sitting[\s\S]*?studioPedalboardFollow\(\)\s*;/,
	'a track deleted from the panel menu leaves the board following the new selection');
like($layout,
	qr/function\s+studioRemoteSelectTrack[\s\S]*?studioSelectedChannel\s*=\s*ch;[\s\S]*?studioPedalboardFollow\(\)/,
	'a remote select moves the board with the selection');

# --- the board's Audio/Video mode -------------------------------------------
like($pedals, qr/var studioBoardMode = 'audio'/,
	'the board starts in Audio mode');
like($pedals, qr/function studioBoardModeApply\(mode\)/,
	'one helper applies the mode');
like($pedals,
	qr/function studioBoardModeApply\(mode\)[\s\S]*?attr\(\s*'data-board-mode'[\s\S]*?studio_video_fx_slot/,
	'the helper tags the board and finds the video slot');
like($pedals, qr/#studio_pedalboard_rack[^\n]*\.studio_board_presets[^\n]*#studio_palette_effect[^\n]*#studio_palette_add/,
	'video mode hides the audio-only controls');
like($pedals, qr/fx\.appendTo\(\s*target\s*\)/,
	'it moves the single video rack into the slot and back');
like($pedals, qr/studioVideoFxBuild\(\)/,
	'video mode builds the rack if it is not built yet');
like($pedals, qr/'#studio_pedalboard_chain \[data-board-mode\]'/,
	'the mode buttons are delegated');
like($pedals, qr/studioBoardMode === 'video'[\s\S]*?studioLayoutText\('Video'\)/,
	'the label names Video mode');
like($edit,
	qr/function studioPedalboardOpen[\s\S]*?studioBoardModeApply\(\s*'audio'\s*\)/,
	'closing the board restores Audio mode');

# --- the inline CSS clears the bottom sheet's absolute placement ------------
like($style, qr/#studio_viewer\s*>\s*#pedalboard/,
	'the panel placement is scoped to the viewer, or to the inline class');
like($style, qr/#pedalboard\.studio_board_inline/,
	'the inline class is styled');
like($style,
	qr/#pedalboard\.studio_board_inline\s*\{[^}]*position:\s*relative/s,
	'the inline board is in the flow, not absolute');
like($style,
	qr/#pedalboard\.studio_board_inline\s*\{[^}]*left:\s*auto/s,
	'left:auto clears the sheet');
like($style,
	qr/#pedalboard\.studio_board_inline\s*\{[^}]*bottom:\s*auto/s,
	'bottom:auto clears the sheet');
like($style,
	qr/#pedalboard\.studio_board_inline\s*\{[^}]*z-index:\s*3/s,
	'the board sits above the selection overlay');
like($style, qr/#studio_pedalboard_rack\s*\{[^}]*overflow-x:\s*auto/s,
	'the rack keeps its horizontal scroll');
like($style, qr/\.studio_board_mode\[aria-pressed="true"\]\s*\{/,
	'the chosen mode button is highlighted');
like($style, qr/#studio_video_fx_slot\s*\{[^}]*overflow-y:\s*auto/s,
	'the video slot scrolls vertically');
like($style, qr/\.video_fx_pedal_grip\s*\{/, 'the drag grip is styled');
like($style, qr/\.video_fx_pedal_stomp\s*\{/, 'the stomp button is reset');
like($style,
	qr/#pedalboard\.studio_board_inline\s*\{[^}]*max-height:\s*min\(calc\(344px \* var\(--studio-pedal-zoom, 1\)\), 80vh\)/s,
	'the inline board grows with the pedal size, so a bigger tile is not clipped');
like($style,
	qr/\.studio_pedal_foot\s*\{[^}]*position:\s*absolute/s,
	'the stomp plate is pinned to its box, so its on/off state cannot move it');
like($style, qr/#pedalboard\s*\{[^}]*position:\s*absolute/s,
	'the bottom-sheet rule stays for the moment before the reparent');

# --- every taskbar entry is a visibility switch -----------------------------
my ($task_click) = $layout =~ /(\$\(document\)\.on\('click', '\.studio_panel_task'.*?\n\}\))/s;
ok($task_click, 'the taskbar click handler is found');
like($task_click,
	qr/if\s*\(state\.minimized\)\s*\{\s*studioPanelSetMinimized\(\s*name,\s*false,\s*true\s*\);\s*studioPanelRaise\(\s*name\s*\);/,
	'a minimized panel comes back and is raised');
like($task_click, qr/studioPanelSetMinimized\(name, true, true\)/,
	'an open panel minimizes, Synth included');
unlike($task_click, qr/name\s*===\s*'synth'/, 'the Synth is no longer a special case');
unlike($task_click, qr/studioPanelFront\(\)/, 'a panel hides whatever window is in front');
like($layout,
	qr/panel_keys[\s\S]*?'5':\s*'synth'[\s\S]*?studioPanelSetMinimized\(\s*panel_keys\[key\],\s*false,\s*true\s*\);\s*studioPanelRaise\(\s*panel_keys\[key\]\s*\)/,
	'Ctrl+Alt+5 still shows the synth');

done_testing;
