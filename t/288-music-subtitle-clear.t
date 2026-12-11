# tests-for: public/js/music.js
# covers:    A film's subtitle track was reset wrongly across a search and a
#            reload, and the Subtitles control was a hiding toggle. It is now a
#            None / Existing / Always choice: None never loads a track,
#            Existing uses a sidecar or the container's own text stream, and
#            Always asks /music/subtitle to transcribe an episode that has
#            neither. A new load starts from a bare track, only a film asks for
#            subtitles, the one-second tick shows a cue only when the cues have
#            parsed and the film has not ended, and a reset drops the source.

use strict;
use warnings;

use FindBin;
use Test::More;
use File::Slurp qw(read_file);
use File::Temp qw(tempdir);
use JSON::PP qw(decode_json);

my $music = read_file("$FindBin::Bin/../public/js/music.js");

# --- the helpers ------------------------------------------------------------
my ($hide) = $music =~ /(function musicSubtitleHide\(\)\s*\{.*?\n\})/s;
my ($reset) = $music =~ /(function musicSubtitleReset\(\)\s*\{.*?\n\})/s;
ok(defined $hide && defined $reset, 'the subtitle helpers are found');
like($hide // '', qr/track\.track\.mode = 'hidden'/,
	'hiding the cue is a mode switch, so a seek back can re-arm it');
like($hide // '', qr/musicSubtitleStopPoll\(\)/,
	'hiding a cue stops any generation poll as well');
like($reset // '', qr/musicSubtitleHide\(\);.*?removeAttribute\('src'\)/s,
	'a new track hides the old cue and drops its source with it');

# --- the None / Existing / Always choice ------------------------------------
like($music, qr/function musicSubtitleModeNormalise\(mode\)/,
	'the stored mode is normalised before use');
like($music, qr/mode === 'showing'/, "a stored 'showing' reads as Existing");
like($music, qr/mode === 'hidden'/, "a stored 'hidden' reads as None");
like($music, qr/mode === 'existing' \|\| mode === 'always'/,
	'only Existing and Always are choices of their own');
like($music, qr/function musicSubtitleMode\(\)/,
	'the choice is read live from the dropdown');
like($music, qr/music_intro_entry_key|musicIntroEntryKey/, 'the row key is shared with the intro controls');
like($music, qr/\$\(document\)\.on\('change', '\.music_subtitle_mode'/,
	'the dropdown change is handled');
like($music, qr/musicSettingSave\(\{ app: 'music', setting: 'subtitles', value: mode \}\)/,
	'the choice is saved as the music subtitles setting');
like($music, qr/musicSubtitlePost\('prepare'/, 'Always asks the server to prepare the episode');
like($music, qr/musicSubtitlePost\('status'/, 'the player polls the readiness status');
like($music, qr/musicSubtitlePost\('generate'/, 'the season button starts a run');
like($music, qr/musicSubtitleSeasonCheck\(\)/, 'the tick reads the season status');
like($music, qr/function musicSubtitleSetSrc\(url\)/, 'a ready subtitle sets the track source');
like($music, qr/'\/music\/subtitle'/, 'the endpoint is the subtitle route');

# --- a new load starts from a bare track and only a film asks for subs ------
my ($load) = $music =~ /(musicSubtitleReset\(\);\s*if \(tree\.songs\[0\].*?\n\t+\})/s;
ok(defined $load, 'the load path resets the subtitle track');
like($load // '', qr/if \(tree\.songs\[0\] && tree\.songs\[0\]\.type == 'video'\)/,
	'only a film is asked for subtitles, never a song');
like($load // '', qr/musicSubtitleTrackStart\(url, tree\.songs\[0\]\);/,
	'the film gets its subtitle track through the mode-aware entry');
unlike($music, qr/document\.getElementById\('video_subtitles'\)\.src = st_url;/,
	'the old unconditional assignment is gone');
unlike($music, qr/subtitle_track\.src = url \+ '&subtitle=yes';/,
	'the old Always-on <track> source is gone');

# --- the tick only shows a parsed cue, and never for an ended film ----------
like($music, qr/var subtitle_parsed = !!\(subtitle_cues && subtitle_cues\.length\);/,
	'a cue is shown only when the cues themselves have parsed');
unlike($music, qr/subtitle_text\.readyState/,
	'readiness comes from the cues, not TextTrack.readyState (undefined in the desktop engine)');
like($music, qr/subtitle_text\.mode = \(subtitle_parsed && !tree\.sound\.ended && subtitle_showing\) \? 'showing' : 'hidden';/,
	'an ended film has no line to show, whichever picture returns');
like($music, qr/var subtitle_showing = musicSubtitleMode\(\) !== 'none';/,
	'the overlay follows the choice, not a button attribute');
unlike($music, qr/\$\('#video_subtitle_toggle'\)\.(?:show|hide)\(\)/,
	'the control stays in the More tools panel instead of appearing and vanishing');
like($music, qr/tree\.sound\.onended = in_window\(function\(\) \{[\s\S]*?clearInterval\(interval\);[\s\S]*?musicVideoStop\(\);[\s\S]*?musicSubtitleHide\(\);/,
	'the end of the film hides the cue');
like($music, qr/if \(tree\.sound\.ended\) \{ musicSubtitleHide\(\); \}/,
	'a restore that lands at the end hides the restored cue');

# --- the helpers themselves, run in node ------------------------------------
my $node = `command -v node 2>/dev/null`;
chomp $node;
SKIP: {
	skip 'node is not installed', 3 unless length $node;
	skip 'the helpers were not found', 3 unless defined $hide && defined $reset;

	my $code = "var musicSubtitle = { poll: 0 };\n"
		. "function musicSubtitleStopPoll() { musicSubtitle.poll = 0; }\n"
		. "var track = {\n"
		. "\ttrack: { mode: 'showing' },\n"
		. "\tremoved: [],\n"
		. "\tremoveAttribute: function(n) { this.removed.push(n); }\n"
		. "};\n"
		. "global.document = { getElementById: function(id) { return id == 'video_subtitles' ? track : null; } };\n"
		. $hide . "\n" . $reset . "\n"
		. "musicSubtitleHide();\n"
		. "console.log(JSON.stringify({ step: 'hide', mode: track.track.mode, removed: track.removed }));\n"
		. "musicSubtitleReset();\n"
		. "console.log(JSON.stringify({ step: 'reset', mode: track.track.mode, removed: track.removed }));\n";
	my $dir = tempdir(CLEANUP => 1);
	my $tmp = "$dir/music-subtitle.js";
	open(my $fh, '>', $tmp) or die "$tmp: $!";
	print {$fh} $code;
	close $fh;
	my @out = split /\n/, `$node "$tmp" 2>&1`;
	is_deeply(eval { decode_json($out[0] // '') } || {},
		{ step => 'hide', mode => 'hidden', removed => [] },
		'hiding a showing cue switches the mode and leaves the source alone');
	is_deeply(eval { decode_json($out[1] // '') } || {},
		{ step => 'reset', mode => 'hidden', removed => ['src'] },
		'a reset removes the source as well');
	is(scalar @out, 2, 'the helpers run without throwing');
}

done_testing();
