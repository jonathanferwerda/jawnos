# tests-for: templates/studio/markup.html.ep templates/studio/style.html.ep public/js/manager/studio.js public/js/manager/studio/20_media.js t/508-studio-media-panel.t
# covers:    The Media button on the Studio layout bar and its floating Media
#            sheet: a list of every take in the song with its track, kind,
#            start and duration; video rows carry a thumbnail slot, note clips
#            read as Notes, and a row selects its take and moves the playhead.
#            Escape and an outside press dismiss the sheet. Structure only;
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

my $root  = $FindBin::Bin;
$root =~ s{/t$}{};
my $markup = slurp("$root/templates/studio/markup.html.ep");
my $style  = slurp("$root/templates/studio/style.html.ep");
my $index  = slurp("$root/public/js/manager/studio.js");
my $media  = slurp("$root/public/js/manager/studio/20_media.js");

# --- the button on the layout bar -------------------------------------------
like($markup, qr/<button id="studio_media" class="hover" aria-expanded="false"/,
	'the layout bar carries a Media button');
like($markup, qr/id="studio_media"[^\n]*<%= &subs::ui\('Media'\) %>/,
	'the button is labelled Media');
like($markup, qr/id="studio_media"[^\n]*hint="<%= &subs::ui\('Show every take in this song'\) %>"/,
	'the button says what it shows');
like($markup, qr/id="studio_layout_bar"[\s\S]*id="studio_arrange"[\s\S]*id="studio_media"[\s\S]*id="studio_panel_taskbar"/,
	'the Media button sits beside Arrange in the layout bar');
like($index, qr/20_media\.js/,
	'the studio index names the media part in its manifest');

# --- the floating sheet, not a seventh interior window ----------------------
like($markup, qr/id="studio_open_dialog"[\s\S]*id="studio_media_panel"/,
	'the Media sheet follows the Open sheet in the markup');
like($markup, qr/id="studio_media_panel"[^\n]*class="studio_dialog studio_media_dialog"/,
	'the sheet uses the lighter studio_dialog card');
unlike($markup, qr/id="studio_media_panel"[^\n]*class="[^"]*\bstudio_panel\b/,
	'the sheet is not an interior panel window');
like($markup, qr/id="studio_media_panel"[^\n]*role="dialog"/,
	'the sheet is a dialog');
like($markup, qr/id="studio_media_panel"[^\n]*aria-label="<%= &subs::ui\('Media in this song'\) %>"/,
	'the sheet has an accessible name');
like($markup, qr/id="studio_media_panel"[\s\S]*Media in this song[\s\S]*id="studio_media_refresh"[\s\S]*id="studio_media_close"/,
	'the sheet has a title, a Refresh button and a Close button');
like($markup, qr/id="studio_media_list"[^\n]*class="studio_dialog_list"/,
	'the sheet list reuses the dialog list surface');
like($markup, qr/id="studio_media_list"[\s\S]*class="studio_dialog_empty"/,
	'the sheet says when the song has no media');

# --- the list model ----------------------------------------------------------
like($media, qr/function studioMediaText\(text\)/, 'the sheet can translate its own text');
like($media, qr/function studioMediaTime\(seconds\)/, 'a take time is formatted');
like($media, qr/function studioMediaKind\(take\)/, 'a take kind is classified');
like($media, qr/function studioMediaTakeName\(ch, take, ir\)/, 'a take gets a readable name');
like($media, qr/function studioMediaCollect\(\)/, 'the takes are collected into rows');
like($media, qr/function studioMediaRows\(\)/, 'the rows are rebuilt from the model');
like($media, qr/mixer\[ch\]\.media\.out|m\.media\.out/,
	'the collection walks each channel\'s media.out');
like($media, qr/\/\^\[0-9\]\+\$\//, 'only numeric channel keys are read');
like($media, qr/\.sort\(/, 'the channels and rows are sorted');
like($media, qr/take\.name/, 'a take\'s own name wins');
like($media, qr/take\.data\.name/, 'an imported File\'s name is used');
like($media, qr/decodeURIComponent/, 'a URL name is decoded');
like($media, qr/\.split\('\\?'\)|\.split\('\?'\)/, 'a URL query is stripped');
like($media, qr/'Track ' \+ ch \+ ' take '/, 'a nameless take still names its place');
like($media, qr/studio_track_name\[channel=/, 'a row reads the track\'s renamed name');

# --- kinds and thumbnails ----------------------------------------------------
like($media, qr/encoding[^\n]*indexOf\('video'\)/, 'a video encoding reads as Video');
like($media, qr/note_clip[^\n]*'Notes'|'Notes'/, 'a note clip reads as Notes');
like($media, qr/take\.videoThumbUrl/, 'a ready video thumbnail URL is used');
like($media, qr/take\.videoThumb/, 'a thumbnail canvas is used');
like($media, qr/toDataURL/, 'a canvas is turned into a thumbnail URL');
like($media, qr/studioVideoThumb\(take, ch\)/, 'the video helper can make a thumbnail');
like($media, qr/setTimeout\([\s\S]*studioMediaRows\(\)/,
	'a pending thumbnail asks for one more bounded render');
like($media, qr/studioMediaThumbAttempts[\s\S]*studioMediaThumbLimit|studioMediaThumbLimit[\s\S]*studioMediaThumbAttempts/,
	'the thumbnail retries are bounded');
like($media, qr/#studio_media_panel'\)\.is\(':visible'\)/,
	'a thumbnail retry only runs while the sheet is open');

# --- rows, selection, closing ------------------------------------------------
like($media, qr/\.attr\('data-channel', entry\.ch\)/, 'a row carries its channel');
like($media, qr/\.attr\('data-index', entry\.index\)/, 'a row carries its take index');
like($media, qr/studio_media_thumb/, 'a row has a thumbnail slot');
like($media, qr/studio_media_kind/, 'a row shows its kind');
like($media, qr/studio_media_time/, 'a row shows its start, end and duration');
like($media, qr/studioMediaShow\(\)/, 'the sheet has a show function');
like($media, qr/studioMediaHide\(\)/, 'the sheet has a hide function');
like($media, qr/aria-expanded/, 'the button reflects the sheet state');
like($media, qr/\.focus\(\)/, 'the sheet focuses its first row or Close');
like($media, qr/studioSelectedChannel = ch/, 'a row selects its channel');
like($media, qr/studioSelectedTake = \{ ch: ch, take: take \}/, 'a row selects its take');
like($media, qr/studioSeek\(start\)|mixer\['time'\]\.position = start/,
	'a row moves the playhead to the take');
like($media, qr/studioTimeDisplay\(\)/, 'a row refreshes the time display');
like($media, qr/studioDrawTracks\(\)/, 'a row redraws the lanes');
like($media, qr/studioPanelSetMinimized\('tracks', false/, 'a row restores the tracks panel');
like($media, qr/studioPanelRaise\('tracks'\)/, 'a row raises the tracks panel');
like($media, qr/#studio_media_refresh/, 'the Refresh button is wired');
like($media, qr/#studio_media_close/, 'the Close button is wired');
like($media, qr/#studio_media'/, 'the Media button is wired');
like($media, qr/e\.key == 'Escape' \|\| e\.keyCode == 27/, 'Escape closes the sheet');
like($media, qr/pointerdown[\s\S]*studioMediaHide\(\)/, 'an outside press closes the sheet');
unlike($media, qr/studioOpenDialog/, 'the sheet does not reuse the Open dialog handlers');

# --- the styles --------------------------------------------------------------
like($style, qr/\.studio_media_dialog\s*\{[^}]*width:/s, 'the sheet has a sensible width');
like($style, qr/\.studio_media_dialog\s*\{[^}]*max-height:/s, 'the sheet is capped in height');
like($style, qr/\.studio_media_row\s*\{[^}]*display:\s*flex/s, 'a row is a flex line');
like($style, qr/\.studio_media_row:hover/, 'a row shows hover');
like($style, qr/\.studio_media_thumb\s*\{[^}]*object-fit:\s*cover/s, 'a thumbnail is cropped to its slot');
like($style, qr/\.studio_media_meta\s*\{/, 'the row has a meta column');
like($style, qr/\.studio_media_kind\s*\{/, 'the kind badge is styled');
like($style, qr/\.studio_media_time\s*\{/, 'the time is styled');

done_testing();
