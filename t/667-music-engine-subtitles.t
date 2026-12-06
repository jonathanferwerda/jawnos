# tests-for: public/js/music.js templates/apps/video/markup.html.ep templates/apps/video/style.html.ep perl/help/topics_apps.pl
# covers:    A container only the video engine can open (AVI, MPEG and the
#            like) has no browser text track, so its sidecar is fetched and its
#            cues are drawn in an overlay above the engine picture. The same
#            parsed cues feed the remote viewer. The parser accepts the VTT the
#            sidecar route emits: HH:MM:SS.mmm, MM:SS.mmm, comma times, cue
#            settings, multi-line text and inline tags.

use strict;
use warnings;

use FindBin;
use Test::More;
use File::Slurp qw(read_file);
use File::Temp qw(tempdir);
use JSON::PP qw(decode_json encode_json);

my $js = read_file("$FindBin::Bin/../public/js/music.js");
my $markup = read_file("$FindBin::Bin/../templates/apps/video/markup.html.ep");
my $style = read_file("$FindBin::Bin/../templates/apps/video/style.html.ep");
my $help = read_file("$FindBin::Bin/../perl/help/topics_apps.pl");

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
like($style, qr/\.media_subtitle_overlay\.shown \{ display: block; \}/, 'and the style shows it');
like($help, qr/fetches the sidecar and draws its cues over the engine picture/,
	'the help says the engine picture draws the sidecar');

# --- the parser, run in node ------------------------------------------------
my ($pure) = $js =~ /(function musicSubtitleTime\(value\)\s*\{.*?function musicSubtitleCueAt\(cues, now\)\s*\{.*?\n\})/s;
ok(defined $pure, 'the pure parser functions are found');

my $node = `command -v node 2>/dev/null`;
chomp $node;
SKIP: {
	skip 'node is not installed', 7 unless length $node;
	skip 'the parser was not found', 7 unless defined $pure;

	my $vtt = "WEBVTT\n\n"
		. "00:00:01.000 --> 00:00:03.000\n"
		. "Hello <i>world</i>\n\n"
		. "00:03.500 --> 00:05.000 align:start\n"
		. "Second line\nstays here\n\n"
		. "NOTE ignored\n\n"
		. "00:00:06.000 --> 00:00:07.000\n"
		. "Fish &amp; Chips\n";
	my $code = $pure . "\n"
		. 'var cues = musicSubtitleParseVtt(' . encode_json($vtt) . ");\n"
		. "console.log(JSON.stringify({\n"
		. "\tcount: cues.length,\n"
		. "\tfirst: cues.length ? cues[0].text : '',\n"
		. "\tfirst_start: cues.length ? cues[0].start : null,\n"
		. "\tmulti: cues.length > 1 ? cues[1].text : '',\n"
		. "\tbetween: musicSubtitleCueAt(cues, 5.5),\n"
		. "\tlast: musicSubtitleCueAt(cues, 6.5),\n"
		. "\tamp: musicSubtitleCueAt(cues, 6.5)\n"
		. "}));\n";
	my $dir = tempdir(CLEANUP => 1);
	my $tmp = "$dir/subtitle-parser.js";
	open(my $fh, '>', $tmp) or die "$tmp: $!";
	print {$fh} $code;
	close $fh;
	my @out = split /\n/, `$node "$tmp" 2>&1`;
	my $got = eval { decode_json($out[0] // '') } || {};
	is($got->{'count'}, 3, 'the header and NOTE blocks are not cues');
	is($got->{'first'}, 'Hello world', 'inline tags are stripped from a cue');
	is($got->{'first_start'}, 1, 'HH:MM:SS.mmm is read in seconds');
	is($got->{'multi'}, "Second line\nstays here", 'a multi-line cue keeps its lines');
	is($got->{'between'}, '', 'no cue is drawn between cues');
	is($got->{'last'}, 'Fish & Chips', 'entities are decoded and the last cue shows');
	is(scalar @out, 1, 'the parser runs without throwing');
}

done_testing();
