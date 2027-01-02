# tests-for: lib/JawnOS/Domain/Subtitle.pm lib/JawnOS/Domain/Ai.pm lib/JawnOS/Domain/Loader.pm scripts/tinyasr_run.c scripts/subtitle_generate.pl perl/Music/08_music_routes.pl templates/apps/video/markup.html.ep perl/help/topics_apps.pl
# suite: slots 2
# covers:    tinyasr as the optional CPU subtitle engine: its word-pieces to
#            WebVTT cue builder, the model picker option and route check, the
#            tinyasr branch (language pack choice, tinylid Auto detection,
#            glossary as context, progress and sidecar write) and the whisper
#            fallback when tinyasr or a language pack is absent.
use strict;
use warnings;
no warnings 'once';
no warnings 'redefine';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use File::Path qw(make_path);
use File::Slurp qw(read_file write_file);
use File::Temp qw(tempdir);
use JSON::PP ();
use RepoSource;

my $root = repo_root();
my $tmp  = tempdir(CLEANUP => 1);
require "$root/lib/JawnOS/Domain/Intro.pm";
require "$root/lib/JawnOS/Domain/Ai.pm";
require "$root/lib/JawnOS/Domain/Subtitle.pm";

# ------------------------------------------------------------ the VTT builder
my $pieces = [
	[
		{ text => 'Hello', start => 0.0, end => 0.4 },
		{ text => ',', join => JSON::PP::true, start => 0.4, end => 0.45 },
		{ text => 'world', start => 0.45, end => 0.9 },
		{ text => '.', join => JSON::PP::true, start => 0.9, end => 1.0 },
	],
	[
		{ text => 'Second', start => 2.0, end => 2.4 },
		{ text => 'sentence.', start => 2.4, end => 3.1 },
	],
	[
		{ text => "\n", join => JSON::PP::true, start => 3.1, end => 3.1 },
		{ text => '[MUSIC]', start => 3.2, end => 3.6 },
		{ text => "\n", join => JSON::PP::true, start => 3.6, end => 3.6 },
		{ text => 'After', start => 6.0, end => 6.4 },
		{ text => 'gap.', start => 6.4, end => 7.0 },
	],
];
my $words = subs::music_subtitle_words($pieces);
is(scalar(@$words), 11, 'every word piece is flattened, punctuation included');
is($words->[1]->{'join'}, 1, 'the join flag is kept');
is($words->[6]->{'blank'}, 1, 'a paragraph marker is marked blank');

my $vtt = subs::music_subtitle_vtt_text($words);
like($vtt, qr/\AWEBVTT\n\n/, 'the sidecar starts with the WebVTT header');
like($vtt, qr/1\n00:00:00\.000 --> 00:00:01\.000\nHello, world\.\n\n/,
	'join=true punctuation attaches and the sentence ends the cue');
like($vtt, qr/2\n00:00:02\.000 --> 00:00:03\.100\nSecond sentence\.\n\n/,
	'the next sentence is its own cue with its own times');
like($vtt, qr/3\n00:00:06\.000 --> 00:00:07\.000\nAfter gap\.\n\n/,
	'a paragraph marker and a long silence start a new cue');
unlike($vtt, qr/MUSIC/, 'annotation-only cues are dropped');
is(subs::music_subtitle_vtt_text([]), '', 'no words makes no VTT');
my $narrow = subs::music_subtitle_vtt_text(subs::music_subtitle_words([
	[ { text => 'alpha', start => 0, end => 1 }, { text => 'bravo', start => 1, end => 2 },
	  { text => 'charlie', start => 2, end => 3 }, { text => 'delta', start => 3, end => 4 } ],
]), 20);
like($narrow, qr/1\n00:00:00\.000 --> 00:00:03\.000\nalpha bravo charlie\n\n/,
	'a character limit splits the cue at the last word that fits');
like($narrow, qr/2\n00:00:03\.000 --> 00:00:04\.000\ndelta\n\n/,
	'and the next cue starts at the split word');

my $weird = subs::music_subtitle_vtt_text(subs::music_subtitle_words([
	[ { text => 'a-->b.', start => -5, end => 2 }, { text => 'c', start => 1, end => 1 } ],
]));
like($weird, qr/a-- >b\./, 'a literal arrow in cue text is neutralized');
like($weird, qr/1\n00:00:00\.000 --> 00:00:02\.000\n/, 'a negative start clamps to zero');
like($weird, qr/2\n00:00:02\.000 --> 00:00:02\.300\nc\n/, 'later cues stay monotonic with a minimum length');

# ------------------------------------------------------------ the picker and route
my $markup = read_file("$root/templates/apps/video/markup.html.ep");
like($markup, qr/<option value="tinyasr"/, 'the quality picker offers tinyasr');
like($markup, qr/&subs::ui\('Tinyasr on CPU'\)/, 'with a translated label');

my $routes = read_file("$root/perl/Music/08_music_routes.pl");
like($routes, qr/\$model eq 'tinyasr'/, 'the subtitle model route knows tinyasr');
like($routes, qr/tinyasr is not installed on this machine/, 'and refuses when it is not installed');
like($routes, qr/tinyasr_available/, 'checking the installed engine');

my $script = read_file("$root/scripts/subtitle_generate.pl");
like($script, qr/tinyasr_available/, 'the generator counts tinyasr as an installed engine');

my $runner_src = read_file("$root/scripts/tinyasr_run.c");
like($runner_src, qr/--detect/, 'the runner has a language detection mode');
like($runner_src, qr/tinylid_detect/, 'using tinylid');
like($runner_src, qr/--progress/, 'and emits decode progress');
like($runner_src, qr/tinyasr progress = %d%%/, 'as tinyasr progress lines');

my $help = read_file("$root/perl/help/topics_apps.pl");
like($help, qr/Tinyasr on CPU/, 'the subtitles help names tinyasr');

my $loader = read_file("$root/lib/JawnOS/Domain/Loader.pm");
for my $name (qw(music_subtitle_tinyasr music_subtitle_words music_subtitle_vtt_text)) {
	like($loader, qr/\b\Q$name\E\b/, "$name is in the domain loader");
}

# ------------------------------------------------------------ the engine path
my $ffmpeg = `command -v ffmpeg 2>/dev/null`;
chomp $ffmpeg;
SKIP: {
	skip 'no ffmpeg on PATH', 22 unless length $ffmpeg;

	my $tn = "$tmp/tinyasr";
	make_path("$tn/models");
	write_file("$tn/models/silero_vad.onnx", 'vad' x 40);
	write_file("$tn/models/en-ru-uk.tzf", 'en' x 200);
	write_file("$tn/models/fr-de.tzf", 'fr' x 200);
	write_file("$tn/models/tinypar.tpar", 'para' x 20);
	write_file("$tn/models/tinylid.bin", 'lid' x 40);
	write_file("$tn/packs.json", JSON::PP->new->canonical->encode({
		library_version => 10,
		languages => { en => 'en-ru-uk', fr => 'fr-de' },
		packs => {
			'en-ru-uk' => { file => 'en-ru-uk.tzf', installed => 1 },
			'fr-de'    => { file => 'fr-de.tzf', installed => 1 },
		},
		helpers => { vad => 'silero_vad.onnx', para => 'tinypar.tpar', lid => 'tinylid.bin' },
	}));
	my $stub = "$tn/tinyasr-run";
	write_file($stub, <<'SH');
#!/bin/sh
if [ -n "$TINY_STUB_LOG" ]; then
  printf '%s' "$*" >> "$TINY_STUB_LOG"
  printf '\n' >> "$TINY_STUB_LOG"
fi
case " $* " in
  *" --detect "*)
    printf '{"ok":1,"lang":"fr","p":0.9000}\n'
    ;;
  *)
    printf 'tinyasr progress = 25%%\n' >&2
    printf 'tinyasr progress = 75%%\n' >&2
    if [ -n "$TINY_STUB_JSON" ] && [ -f "$TINY_STUB_JSON" ]; then
      cat "$TINY_STUB_JSON"
    else
      printf '%s\n' '{"ok":1,"version":10,"pieces":[[{"text":"Hello","start":0.0,"end":0.4},{"text":",","join":true,"start":0.4,"end":0.45},{"text":"world","start":0.45,"end":0.9},{"text":".","join":true,"start":0.9,"end":1.0}]]}'
    fi
    ;;
esac
exit 0
SH
	chmod 0755, $stub;

	my $log = "$tn/args.log";
	local $ENV{'TINY_STUB_LOG'} = $log;
	my $empty = "$tn/empty.json";
	write_file($empty, '{"ok":1,"version":10,"pieces":[]}');
	local $ENV{'TINY_STUB_JSON'} = '';
	local $ENV{'JAWNOS_TINYASR_DIR'} = $tn;
	local $ENV{'JAWNOS_TINYASR_MODELS'} = "$tn/models";
	local $ENV{'JAWNOS_TINYASR_RUN'} = $stub;
	my $nowhisper = "$tmp/nowhisper";
	make_path("$nowhisper/models");
	local $ENV{'JAWNOS_WHISPER_DIR'} = $nowhisper;
	local $ENV{'JAWNOS_WHISPER_MODELS'} = "$nowhisper/models";
	local $ENV{'JAWNOS_WHISPER_CLI'} = '';
	local $ENV{'JAWNOS_WHISPER_SERVER'} = '';
	$subs::tinyasr_state_cache = {};
	*subs::random_string_creator = sub { 'TINYTEST' };
	*subs::home = sub { my $p = shift; $p =~ s/^~\///; return "$nowhisper/$p"; };
	*subs::setting_grabber = sub { return undef };
	*subs::subtitle_glossary_for = sub { return { prompt => '' } };

	my $video = "$tmp/Show S01E01.mkv";
	system('ffmpeg', '-nostdin', '-loglevel', 'error', '-y', '-f', 'lavfi',
		'-i', 'sine=frequency=440:duration=0.6', '-ar', '16000', '-ac', '1',
		'-c:a', 'pcm_s16le', $video);
	ok(-s $video, 'the test clip is a real media file');

	my $opts = sub {
		return { model => 'tinyasr', language => $_[0], threads => 2, vad => 0,
			beam => 0, context => -1, prompt => ($_[1] // '') };
	};

	# Explicit English with the guide's glossary prompt as context.
	my @pcts;
	my ($ok, $err) = subs::music_subtitle_whisper($video, undef, sub { push @pcts, $_[0] },
		$opts->('en', 'Jawn, Zed'));
	is($ok, 1, "an explicit English subtitle run succeeds ($err)");
	my $side = "$video.vtt";
	ok(-e $side, 'the WebVTT sidecar is written');
	my $side_vtt = read_file($side);
	like($side_vtt, qr/\AWEBVTT\n\n1\n00:00:00\.000 --> 00:00:01\.000\nHello, world\.\n\n/,
		'with cues built from tinyasr word times');
	ok((grep { $_ == 25 } @pcts) && (grep { $_ == 100 } @pcts),
		'progress reaches the callback');
	my $args = read_file($log);
	like($args, qr/--model \Q$tn\E\/models\/en-ru-uk\.tzf/, 'the English pack is passed');
	like($args, qr/--lang en/, 'with the tinyasr language code');
	like($args, qr/--context Jawn, Zed/, 'the glossary prompt rides as context');
	like($args, qr/--para \Q$tn\E\/models\/tinypar\.tpar/, 'the paragraph model is used when installed');
	ok((read_file($log) =~ /--progress/), 'progress is requested from the runner');

	# Auto language hears the speech with tinylid and loads the detected pack.
	unlink $side if -e $side;
	unlink $log if -e $log;
	($ok, $err) = subs::music_subtitle_whisper($video, undef, undef, $opts->('auto'));
	is($ok, 1, "an Auto language run succeeds ($err)");
	my $auto_args = read_file($log);
	like($auto_args, qr/--detect --lid \Q$tn\E\/models\/tinylid\.bin .*--candidates en,fr/,
		'Auto detects among the installed packs with tinylid');
	like($auto_args, qr/--model \Q$tn\E\/models\/fr-de\.tzf/, 'and loads the detected language pack');
	like($auto_args, qr/--lang fr/, 'passing the detected code');
	ok(-s $side, 'and writes the sidecar');

	# A language with no installed pack fails to tinyasr and has no whisper here.
	unlink $side if -e $side;
	($ok, $err) = subs::music_subtitle_whisper($video, undef, undef, $opts->('ja'));
	is($ok, 0, 'a language with no pack fails when whisper is absent');
	like($err, qr/tinyasr has no language pack installed for ja/, 'naming the missing pack');

	# No speech: tinyasr returns no cues, and whisper is absent too.
	local $ENV{'TINY_STUB_JSON'} = $empty;
	($ok, $err) = subs::music_subtitle_whisper($video, undef, undef, $opts->('en'));
	is($ok, 0, 'an empty result fails');
	like($err, qr/tinyasr heard no speech/, 'reporting no speech heard');
	ok(!-e $side, 'and writes no sidecar');
}

done_testing();
