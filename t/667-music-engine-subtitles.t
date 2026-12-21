# tests-for: public/js/music.js lib/JawnOS/Domain/Subtitle.pm lib/JawnOS/Manager/Part04.pm templates/apps/video/markup.html.ep templates/apps/video/style.html.ep perl/help/topics_apps.pl
# covers:    A container only the video engine can open (AVI, MPEG and the
#            like) has no browser text track, so its sidecar is fetched and its
#            cues are drawn in an overlay above the engine picture. The sidecar
#            is cleaned on the way out: whisper's `>> ` turn markers and its
#            non-speech annotations (`[MUSIC]`, `(Music)`, a line of notes) are
#            removed, and a cue with several sentences is split so the next
#            line is not on screen from the start of the previous one. The
#            parser accepts the VTT the route emits and the same cues feed the
#            remote viewer.

use strict;
use warnings;

use FindBin;
use Test::More;
use File::Slurp qw(read_file);
use File::Temp qw(tempdir);
use JSON::PP qw(decode_json encode_json);

my $root = "$FindBin::Bin/..";
require "$root/lib/JawnOS/Domain/Subtitle.pm";

my $js = read_file("$root/public/js/music.js");
my $markup = read_file("$root/templates/apps/video/markup.html.ep");
my $style = read_file("$root/templates/apps/video/style.html.ep");
my $help = read_file("$root/perl/help/topics_apps.pl");
my $manager = read_file("$root/lib/JawnOS/Manager/Part04.pm");
my $subtitle = read_file("$root/lib/JawnOS/Domain/Subtitle.pm");

# --- the engine path ---------------------------------------------------------
like($js, qr/function musicSubtitleEngineOnly\(file\)/, 'the engine-only test exists');
like($js, qr/function musicSubtitleLoadText\(url\)/, 'the sidecar is fetched for the overlay');
like($js, qr/function musicSubtitleParseVtt\(text\)/, 'and parsed into cues');
like($js, qr/function musicSubtitleOverlayPaint\(\)/, 'the active cue is painted');
like($js, qr/function musicSubtitleOverlayArm\(\)/, 'the overlay is armed on a timer');
like($js, qr/if \(musicSubtitleEngineOnly\(\)\) \{ musicSubtitleLoadText\(url\); return; \}/,
	'a container the browser cannot open fetches the sidecar instead of a track');
like($js, qr/if \(!text && musicSubtitle\.cues && musicSubtitle\.cues\.length\)/,
	'the remote viewer falls back to the parsed cues');
like($markup, qr/id="<%= \$miss %>_subtitle_overlay"/, 'the player markup has the overlay');
like($markup, qr/class="media_subtitle_overlay"/, 'with its own class');
like($style, qr/\.media_subtitle_overlay\.shown \{ display: flex; \}/, 'and the style shows it as a flex box');
like($style, qr/\.media_subtitle_overlay \{[^}]*z-index: 14;/s,
	'the overlay stays under the player bar (z-index 16), so its More tools panel is never covered');
like($js, qr/function musicSubtitleOverlayHide\(\)/, 'a new track or mode clears the line');
like($js, qr/function musicSubtitleOverlayPlace\(\)/, 'the line is laid on the picture rectangle');
like($js, qr/function musicSubtitlePictureEl\(\)/, 'the picture is the engine overlay or #video');
like($js, qr/function musicSubtitleNow\(v\)/, 'cues read the presented picture time');
like($js, qr/musicPicture\.lag/, 'the measured picture lag is the correction');
like($js, qr/music_video_mse\.awaiting \|\| !music_video_mse\.anchored/,
	'a rebuilding engine clock is not read as the start of the episode');
like($js, qr/now = at - program;/, 'the recorded playhead supplies the cue time instead');
like($js, qr/v\.currentTime - \(primary \? program : 0\)/,
	'the overlay\'s program clock is removed from the file-relative cue time');
like($js, qr/else \{\s*musicSubtitleOverlayHide\(\);/, 'a film the engine does not draw clears the line');
like($js, qr/class="music_subtitle_line"/, 'the line has its own span');
like($style, qr/\.media_subtitle_overlay\.music_subtitle_overlay_thumb \{ z-index: 1300; \}/,
	'the list thumbnail does not cover the line');
like($style, qr/\.media_subtitle_overlay \.music_subtitle_line \{/, 'the line wraps inside the picture');
like($js, qr/var zoom = \(pic\.offsetWidth > 0 && rect\.width > 0\) \? \(rect\.width \/ pic\.offsetWidth\) : 1;/,
	'the overlay measures the window zoom before laying the line');
like($js, qr/left: \(\(rect\.left - base\.left\) \/ zoom\)/, 'the picture rectangle is unscaled by that zoom');
like($js, qr/size = Math\.max\(11, Math\.min\(34, rect\.width \* 0\.032\)\) \/ zoom;/, 'the type follows the unscaled width too');
like($style, qr/\.media_subtitle_overlay \.music_subtitle_line \{[^}]*overflow-wrap: anywhere;/s,
	'an unbroken word still wraps inside the picture');
like($help, qr/even when the window or the page is zoomed/,
	'the help says the line stays inside a zoomed window');
like($help, qr/presented moment/, 'the help says the line follows the picture');
like($help, qr/old line is cleared instead of left up/, 'and that a later film clears it');
like($help, qr/fetches the sidecar and draws its cues over the engine picture/,
	'the help says the engine picture draws the sidecar');

# --- the line sits at the picture's foot, like a browser cue --------------
like($js, qr/var bar = el\.siblings\('\.media_controls\.music_player_bar'\);/,
	'the placement reads the player bar beside the overlay');
like($js, qr/var bar_up = !!\(bar\.length && !bar\.hasClass\('music_chrome_hidden'\)\);/,
	'and knows whether its chrome is up');
like($js, qr/bar_up \? '120px' : \(Math\.max\(12, Math\.round\(rect\.height \* 0\.04\)\) \/ zoom\)/,
	'it clears the bar while up and sinks to the foot once the chrome slides away');
like($help, qr/sits at the foot of the picture like the browser/,
	'the help describes the foot placement');

# --- the sidecar is cleaned on the way out ----------------------------------
like($js, qr/replace\(\/\^\[ \\t\]\*>\+\[ \\t\]\*\/gm, ''\)/, 'the parser strips the >> turn marker');
like($subtitle, qr/sub music_subtitle_clean_vtt/, 'the server has a VTT cleaner');
like($subtitle, qr/subs::provides\('subtitle_glossary_apply'\)/, 'the cleaner asks the loader whether the glossary exists');
like($manager, qr/music_subtitle_clean_vtt\(\$text, dirname\(\$file\)\)/, 'the media route serves the cleaned VTT with its folder');

my $raw = "WEBVTT\n\n"
	. "00:00:01.000 --> 00:00:09.000\n"
	. " >> Hello there. This is the next line.\n\n"
	. "00:00:10.000 --> 00:00:12.000\n"
	. " [MUSIC]\n\n"
	. "00:00:13.000 --> 00:00:15.000\n"
	. " >> War!\n";
my $clean = subs::music_subtitle_clean_vtt($raw);
like($clean, qr/\AWEBVTT/, 'the cleaned file keeps its WebVTT header');
unlike($clean, qr/>>/, 'the >> turn marker is gone');
unlike($clean, qr/\[MUSIC\]/i, 'an annotation-only cue is dropped');
my @timestamps = ($clean =~ /-->/g);
is(scalar @timestamps, 3, 'the two-sentence cue is split and the annotation cue is dropped');
like($clean, qr/00:00:0[2-8]\.\d{3} --> .*\nThis is the next line\./,
	'the second sentence gets its own later cue');
like($clean, qr/War!/, 'real dialogue is kept');

# --- the folder glossary touches cue text, never the timestamps -------------
{
	no warnings qw(redefine once);
	*subs::subtitle_glossary_apply = sub {
		my ($folder, $text) = @_;
		return $text unless defined $folder && length $folder && $folder eq '/show';
		$text =~ s/\bWar\b/Battle/g;
		return $text;
	};
}
my $gloss_raw = "WEBVTT\n\n00:00:01.000 --> 00:00:02.000\nWar!\n";
my $glossed = subs::music_subtitle_clean_vtt($gloss_raw, '/show');
like($glossed, qr/Battle!/, 'the folder glossary rewrites cue text');
like($glossed, qr/00:00:01\.000 --> 00:00:02\.000/, 'and leaves the timestamps in place');
like($glossed, qr/\AWEBVTT/, 'and keeps the header');
my $unfoldered = subs::music_subtitle_clean_vtt($gloss_raw);
like($unfoldered, qr/War!/, 'no folder means no glossary');

# --- the parser, run in node ------------------------------------------------
my ($pure) = $js =~ /(function musicSubtitleTime\(value\)\s*\{.*?function musicSubtitleCueAt\(cues, now\)\s*\{.*?\n\})/s;
ok(defined $pure, 'the pure parser functions are found');

my $node = `command -v node 2>/dev/null`;
chomp $node;
SKIP: {
	skip 'node is not installed', 9 unless length $node;
	skip 'the parser was not found', 9 unless defined $pure;

	my $vtt = "WEBVTT\n\n"
		. "00:00:01.000 --> 00:00:03.000\n"
		. "Hello <i>world</i>\n\n"
		. "00:03.500 --> 00:05.000 align:start\n"
		. "Second line\nstays here\n\n"
		. "NOTE ignored\n\n"
		. "00:00:06.000 --> 00:00:07.000\n"
		. "Fish &amp; Chips\n\n"
		. "00:00:08.000 --> 00:00:09.000\n"
		. ">> Next line.\n\n"
		. "00:00:10.000 --> 00:00:11.000\n"
		. "[MUSIC]\n";
	my $code = $pure . "\n"
		. 'var cues = musicSubtitleParseVtt(' . encode_json($vtt) . ");\n"
		. "console.log(JSON.stringify({\n"
		. "\tcount: cues.length,\n"
		. "\tfirst: cues.length ? cues[0].text : '',\n"
		. "\tfirst_start: cues.length ? cues[0].start : null,\n"
		. "\tmulti: cues.length > 1 ? cues[1].text : '',\n"
		. "\tbetween: musicSubtitleCueAt(cues, 5.5),\n"
		. "\tlast: musicSubtitleCueAt(cues, 6.5),\n"
		. "\tnext: musicSubtitleCueAt(cues, 8.5),\n"
		. "\tannotation: musicSubtitleCueAt(cues, 10.5)\n"
		. "}));\n";
	my $dir = tempdir(CLEANUP => 1);
	my $tmp = "$dir/subtitle-parser.js";
	open(my $fh, '>', $tmp) or die "$tmp: $!";
	print {$fh} $code;
	close $fh;
	my @out = split /\n/, `$node "$tmp" 2>&1`;
	my $got = eval { decode_json($out[0] // '') } || {};
	is($got->{'count'}, 4, 'the header, NOTE and annotation blocks are not cues');
	is($got->{'first'}, 'Hello world', 'inline tags are stripped from a cue');
	is($got->{'first_start'}, 1, 'HH:MM:SS.mmm is read in seconds');
	is($got->{'multi'}, "Second line\nstays here", 'a multi-line cue keeps its lines');
	is($got->{'between'}, '', 'no cue is drawn between cues');
	is($got->{'last'}, 'Fish & Chips', 'entities are decoded and the last cue shows');
	is($got->{'next'}, 'Next line.', 'a >> marker is stripped in the parser too');
	is($got->{'annotation'}, '', 'an annotation-only cue is not drawn');
	is(scalar @out, 1, 'the parser runs without throwing');
}

done_testing();
