# tests-for: scripts/tinyasr_run.c scripts/tinyasr_build.pl scripts/jawnos_deps.pl lib/JawnOS/Domain/Ai.pm lib/JawnOS/Domain/Loader.pm templates/configure/plat_setting_list.html.ep perl/help/topics_functions.pl
# suite: slots 2
# covers: the optional local:tinyasr transcription engine: the installed tree,
#         the 16-house-language map and pack resolution, runner argv and word
#         joining, the whisper fallback when tinyasr or a pack is absent, the
#         Plat role option, the deps extras entry, and the builder's pack
#         version rule.
use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Path qw(make_path);
use File::Slurp qw(read_file write_file);
use File::Temp qw(tempdir);
use JSON::PP ();

use JawnOSTest;

require(root() . '/lib/JawnOS/Domain/Ai.pm');

my $repo = root();
my $tmp = tempdir(CLEANUP => 1);
my $root = "$tmp/tinyasr";
make_path("$root/models");
write_file("$root/tinyasr-run", "#!/bin/sh\nexit 0\n");
chmod 0755, "$root/tinyasr-run";
write_file("$root/models/silero_vad.onnx", 'vad' x 400);
write_file("$root/models/tinypar.tpar", 'para' x 100);
write_file("$root/models/en-ru-uk.tzf", 'en' x 400);
write_file("$root/models/fr-de.tzf", 'fr' x 400);
my $state = {
	library_version => 10,
	languages => {
		en => 'en-ru-uk', ru => 'en-ru-uk',
		fr => 'fr-de', de => 'fr-de',
		'zh-Hans' => 'zh',
	},
	packs => {
		'en-ru-uk' => { file => 'en-ru-uk.tzf', version => 10, installed => 1 },
		'fr-de' => { file => 'fr-de.tzf', version => 10, installed => 1 },
		zh => { file => 'zh.tzf', version => 10, installed => 0 },
	},
	helpers => { vad => 'silero_vad.onnx', para => 'tinypar.tpar' },
};
write_file("$root/packs.json", JSON::PP->new->canonical->encode($state));
local $ENV{'JAWNOS_TINYASR_DIR'} = $root;
local $ENV{'JAWNOS_TINYASR_MODELS'} = "$root/models";
local $ENV{'JAWNOS_TINYASR_RUN'} = "$root/tinyasr-run";
$subs::tinyasr_state_cache = {};

# ------------------------------------------------------------ the installed tree
is(subs::tinyasr_root(), $root, 'the installed tinyasr tree is found');
is(subs::tinyasr_models_dir(), "$root/models", 'and its models directory');
is(subs::tinyasr_run_bin(), "$root/tinyasr-run", 'the runner binary is the CLI');
is(subs::tinyasr_vad_file(), "$root/models/silero_vad.onnx", 'the VAD file is named');
is(subs::tinyasr_para_file(), "$root/models/tinypar.tpar", 'the paragraph model is found');
ok(subs::tinyasr_available(), 'runner, VAD and a pack make tinyasr available');

# ------------------------------------------------------------ the language map
my %house = (
	en => 'en', zh => 'zh-Hans', fr => 'fr', es => 'es',
	de => 'de', pt => 'pt', hi => 'hi-Deva', ar => 'ar',
	bn => 'bn', ru => 'ru', ja => 'ja', pa => 'pa',
	id => 'id', ko => 'ko', it => 'it', tr => 'tr',
);
foreach my $code (sort keys %house) {
	is(subs::tinyasr_lang_code($code), $house{$code}, "house $code maps to $house{$code}");
}
is(subs::tinyasr_lang_code(undef), 'en', 'an absent language reads as English');
is(subs::tinyasr_lang_code('auto'), 'en', 'auto reads as English');
is(subs::tinyasr_lang_code('zh-Hant'), 'zh-Hant', 'a project code passes through');

is(subs::tinyasr_model_file('en'), "$root/models/en-ru-uk.tzf", 'en resolves through packs.json');
is(subs::tinyasr_model_file('fr'), "$root/models/fr-de.tzf", 'fr resolves through packs.json');
is(subs::tinyasr_model_file('zh'), '', 'a pack that is not on disk answers nothing');
is(subs::tinyasr_model_file('es'), '', 'a language with no pack answers nothing');

# A tree staged by hand without packs.json falls back to the default pack name.
{
	my $plain = "$tmp/plain";
	make_path("$plain/models");
	write_file("$plain/models/silero_vad.onnx", 'vad' x 400);
	write_file("$plain/models/en-ru-uk.tzf", 'en' x 400);
	write_file("$plain/tinyasr-run", "#!/bin/sh\nexit 0\n");
	chmod 0755, "$plain/tinyasr-run";
	local $ENV{'JAWNOS_TINYASR_DIR'} = $plain;
	local $ENV{'JAWNOS_TINYASR_MODELS'} = "$plain/models";
	local $ENV{'JAWNOS_TINYASR_RUN'} = "$plain/tinyasr-run";
	$subs::tinyasr_state_cache = {};
	is(subs::tinyasr_model_file('en'), "$plain/models/en-ru-uk.tzf",
		'without packs.json English finds its default pack');
	is(subs::tinyasr_model_file('fr'), '', 'and a missing pack still answers nothing');
	ok(subs::tinyasr_available(), 'and a hand-staged tree is available');
}

# Without a runner the engine is unavailable.
{
	local $ENV{'JAWNOS_TINYASR_DIR'} = "$tmp/empty";
	local $ENV{'JAWNOS_TINYASR_MODELS'} = "$tmp/empty/models";
	local $ENV{'JAWNOS_TINYASR_RUN'} = '';
	$subs::tinyasr_state_cache = {};
	ok(!subs::tinyasr_available(), 'no runner means tinyasr is not available');
}

# ------------------------------------------------------------ the engine seam
is(ref(subs::transcribe_local_engine('local:tinyasr')), 'CODE',
	'local:tinyasr is a local engine');
is(ref(subs::transcribe_local_engine('local:whisper.cpp')), 'CODE',
	'and whisper.cpp is still one too');
is(subs::transcribe_local_engine('groq:whisper-large-v3'), undef,
	'a cloud model is not a local engine');

{
	my @given;
	local *subs::ai_role_models = sub { ('local:tinyasr', '') };
	local *subs::tinyasr_available = sub { 1 };
	local *subs::tinyasr_local_transcribe = sub { push @given, [@_]; return 'tiny heard' };
	is(subs::whisper_transcribe('RIFF', 'en', 'guide'), 'tiny heard',
		'a role naming local:tinyasr decodes on this machine');
	like($given[0][2] // '', qr/wake word/, 'the guide clip carries the wake-word context');
	is(subs::whisper_transcribe('RIFF', 'fr', 'guide'), 'tiny heard',
		'a non-English clip reaches the same engine');
	is($given[1][2] // '', '', 'a non-English clip has no English context');
}

{
	local *subs::ai_role_models = sub { ('local:tinyasr', '') };
	local *subs::tinyasr_available = sub { 0 };
	local *subs::whisper_peer_transcribe = sub { '' };
	local *subs::whisper_available = sub { 1 };
	local *subs::whisper_local_transcribe = sub { 'whisper fallback' };
	is(subs::whisper_transcribe('RIFF', 'en', 'guide'), 'whisper fallback',
		'without tinyasr the clip falls back to whisper');
}

{
	local *subs::ai_role_models = sub { ('local:tinyasr', '') };
	local *subs::tinyasr_available = sub { 1 };
	local *subs::tinyasr_local_transcribe = sub { '' };
	local *subs::whisper_available = sub { 1 };
	local *subs::whisper_local_transcribe = sub { 'whisper last' };
	is(subs::whisper_transcribe('RIFF', 'en', 'keyboard'), 'whisper last',
		'a failed tinyasr decode still lands on whisper');
}

{
	local *subs::ai_role_models = sub { ('local:tinyasr', '') };
	my $wmodel = "$tmp/base.en-q5_1.bin";
	write_file($wmodel, 'model');
	local *subs::whisper_model_file = sub { $_[0] eq 'base.en-q5_1' ? $wmodel : '' };
	local *subs::whisper_models_dir = sub { $tmp };
	my ($model, $note) = subs::whisper_stream_model('ivr');
	is($model, $wmodel, 'a live call still uses the local whisper model');
	like($note, qr/not ready for a live call/, 'and says tinyasr is not ready for the live call');
}

# The Test button branch.
{
	local *subs::tinyasr_available = sub { 0 };
	my ($ok, $msg) = subs::ai_transcribe_test('local:tinyasr');
	ok(!$ok, 'a machine without tinyasr fails the Test');
	like($msg, qr/not installed/, 'saying it is not installed');
}
{
	local *subs::tinyasr_available = sub { 1 };
	local *subs::transcription_test_wav = sub { return 'RIFF-test-wav' };
	local *subs::tinyasr_local_transcribe = sub { return 'hello world' };
	my ($ok, $msg) = subs::ai_transcribe_test('local:tinyasr');
	ok($ok, 'an installed tinyasr passes the Test');
	like($msg, qr/heard: hello world/, 'and names what it heard');
}
{
	local *subs::tinyasr_available = sub { 1 };
	local *subs::transcription_test_wav = sub { return 'RIFF-test-wav' };
	local *subs::tinyasr_local_transcribe = sub { return '' };
	my ($ok, $msg) = subs::ai_transcribe_test('local:tinyasr');
	ok(!$ok, 'an installed engine that heard nothing fails the Test');
	like($msg, qr/did not hear/, 'with a plain reason');
}

# ------------------------------------------------------------ the runner call
{
	my $ffmpeg = `command -v ffmpeg 2>/dev/null`;
	chomp $ffmpeg;
	SKIP: {
		skip 'no ffmpeg on PATH', 10 unless length $ffmpeg;
		my $stub = "$tmp/stub-run";
		my $args = "$tmp/stub-args";
		my $json = "$tmp/stub.json";
		write_file($stub, "#!/bin/sh\nprintf '%s\\n' \"\$@\" > '$args'\n"
			. "cat >/dev/null\ncat '$json'\n");
		chmod 0755, $stub;
		write_file($json, JSON::PP->new->canonical->encode({
			ok => 1, version => 10, audio_s => 0.2,
			pieces => [
				[ { text => 'hello' }, { text => ',', join => JSON::PP::true }, { text => 'world' } ],
			],
		}));
		local $ENV{'JAWNOS_TINYASR_RUN'} = $stub;
		local $ENV{'JAWNOS_TINYASR_THREADS'} = '1';
		my $pcm = "\x00\x00" x 3200;
		my $wav = 'RIFF' . pack('V', 36 + length($pcm))
			. 'WAVEfmt ' . pack('VvvVVvv', 16, 1, 1, 16_000, 32_000, 2, 16)
			. 'data' . pack('V', length($pcm)) . $pcm;
		my $text = subs::tinyasr_local_transcribe($wav, 'en', 'Hey Jawn, wake word');
		is($text, 'hello, world', 'words are joined with tinyasr\'s join rule');
		my @argv = grep { length } split /\n/, read_file($args);
		my %opt;
		for my $i (0 .. $#argv - 1) {
			$opt{$argv[$i]} = $argv[$i + 1] if $argv[$i] =~ /^--/;
		}
		is($opt{'--model'}, "$root/models/en-ru-uk.tzf", 'the runner gets the resolved pack');
		is($opt{'--vad'}, "$root/models/silero_vad.onnx", 'and the VAD');
		is($opt{'--lang'}, 'en', 'and the tinyasr language code');
		is($opt{'--context'}, 'Hey Jawn, wake word', 'the guide prompt rides as context');
		ok((grep { $_ eq '--file' } @argv), 'the converted WAV is passed as a file');
		ok((grep { $_ eq '--para' } @argv), 'the paragraph model is passed when installed');

		write_file($json, JSON::PP->new->canonical->encode({
			ok => 1, version => 10, audio_s => 0.2,
			pieces => [ [ { text => 'Thank you' } ] ],
		}));
		is(subs::tinyasr_local_transcribe($wav, 'en'), '',
			'a stock silence line is dropped');
	}
}

# ------------------------------------------------------------ the templates, docs and installer
my $plat = read_file("$repo/templates/configure/plat_setting_list.html.ep");
like($plat, qr/my \$tinyasr_local_page = &subs::tinyasr_available\(\)/,
	'the Plat page asks whether tinyasr is installed');
like($plat, qr/\$tinyasr_here = \(\$cap eq 'audio' && \$tinyasr_local_page\)/,
	'every transcription row offers it, not other roles');
like($plat, qr/value="local:tinyasr"/, 'the role picker offers local:tinyasr');
like($plat, qr/tinyasr · this machine · free/, 'labelled as this machine and free');

my $deps = read_file("$repo/scripts/jawnos_deps.pl");
like($deps, qr/id => 'tinyasr'/, 'the installer lists tinyasr as an optional application');
like($deps, qr/sub have_tinyasr/, 'with a check');
like($deps, qr/sub install_tinyasr/, 'and an installer');
like($deps, qr/tinyasr_build\.pl/, 'that runs the builder script');

my $help = read_file("$repo/perl/help/topics_functions.pl");
like($help, qr/tinyasr/, 'the configure help topic names tinyasr');

my $runner_src = read_file("$repo/scripts/tinyasr_run.c");
like($runner_src, qr/tinyasr_load_file/, 'the runner loads a pack and VAD');
like($runner_src, qr/--version/, 'it reports the library version');
like($runner_src, qr/--stdin/, 'and accepts an ffmpeg WAV on stdin');
like($runner_src, qr/MAX_AUDIO_BYTES/, 'and caps a crafted WAV data size');
like($runner_src, qr/parse_uint/, 'and bounds --threads and --beam');
like($runner_src, qr/skip_bytes/, 'and skips chunks by reading so stdin pipes work');

# ------------------------------------------------------------ the builder's pure helpers
{
	local $ENV{'JAWNOS_TINYASR_BUILD_LIB'} = 1;
	require "$repo/scripts/tinyasr_build.pl";
	my $entries = [
		{ languages => [ 'en', 'ru', 'uk' ], model => 'https://h/old/en-ru-uk.tzf.gz', version => 9 },
		{ languages => [ 'en', 'ru', 'uk' ], model => 'https://h/en-ru-uk.tzf.gz', version => 10 },
		{ languages => [ 'uk' ], model => 'https://h/uk.tzf.gz', version => 11 },
		{ languages => [ 'es', 'it', 'pt' ], model => 'https://h/en-es-it-pt.tzf.gz', version => 10 },
		{ languages => [ 'fr', 'de' ], model => 'https://h/fr-de.tzf.gz', version => 10 },
		{ languages => [ 'hi', 'hi-Deva', 'mr', 'ur' ], model => 'https://h/hi-mr-ur.tzf.gz', version => 10 },
		{ languages => [ 'bn' ], model => 'https://h/bn.tzf.gz', version => 10 },
		{ languages => [ 'gu', 'bn', 'pa', 'si', 'or', 'as' ], model => 'https://h/gu-bn-pa-si-or-as.tzf.gz', version => 10 },
		{ languages => [ 'zh-Hans', 'zh-Hant' ], model => 'https://h/zh.tzf.gz', version => 10 },
		{ languages => [ 'ja' ], model => 'https://h/ja.tzf.gz', version => 10 },
		{ languages => [ 'ko' ], model => 'https://h/ko.tzf.gz', version => 10 },
		{ languages => [ 'ar' ], model => 'https://h/ar.tzf.gz', version => 10 },
		{ languages => [ 'id', 'ms' ], model => 'https://h/id-ms.tzf.gz', version => 10 },
		{ languages => [ 'tr', 'az' ], model => 'https://h/tr-az.tzf.gz', version => 10 },
		{ languages => [ 'nl', 'sv', 'no-Bokmål', 'no-Nynorsk', 'da', 'is', 'af' ], model => 'https://h/nl-sv-no-da-is-af.tzf.gz', version => 10 },
		{ languages => [ 'silero-vad' ], model => 'https://h/silero_vad.onnx.gz', version => 10 },
		{ languages => [ 'tinypar' ], model => 'https://h/tinypar.tpar.gz', version => 10 },
		{ languages => [ 'tinylid' ], model => 'https://h/tinylid.bin.gz', version => 10 },
	];
	my $r10 = main::resolve_models($entries, 10);
	is($r10->{'en'}{'version'}, 10, 'the highest version <= the library wins');
	is($r10->{'uk'}{'version'}, 10, 'an entry newer than the library is ignored');
	my $r11 = main::resolve_models($entries, 11);
	is($r11->{'uk'}{'version'}, 11, 'a newer library takes the newer package');
	is($r11->{'en'}{'version'}, 10, 'while other codes keep theirs');
	is(main::lang_code('zh'), 'zh-Hans', 'the installer maps zh to zh-Hans');
	is(main::lang_code('hi'), 'hi-Deva', 'and hi to hi-Deva');

	my @house16 = qw(en zh fr es de pt hi ar bn ru ja pa id ko it tr);
	my $plan = main::packs_for_languages($r10, \@house16);
	is(scalar(@{ $plan->{'missing'} }), 0, 'all 16 house languages resolve to packs');
	is(scalar(@{ $plan->{'packs'} }), 12, 'they need 12 packs');
	is(scalar(@{ $plan->{'helpers'} }), 3, 'plus the three helper models');

	my $st = main::state_payload($r10, 10, { 'en-ru-uk.tzf' => 1 });
	is($st->{'library_version'}, 10, 'the state records the library version');
	is($st->{'languages'}{'en'}, 'en-ru-uk', 'and resolves en to en-ru-uk');
	is($st->{'languages'}{'zh-Hans'}, 'zh', 'and zh-Hans to zh');
	is($st->{'packs'}{'en-ru-uk'}{'installed'}, 1, 'marking the installed pack');
	is($st->{'packs'}{'zh'}{'installed'}, 0, 'and the absent one');
	is($st->{'helpers'}{'vad'}, 'silero_vad.onnx', 'with the VAD helper name');
	is($st->{'helpers'}{'para'}, 'tinypar.tpar', 'and the paragraph helper');

	# A resolved code with a non-ASCII character (no-Bokmål in a full
	# multi-language install) must still produce valid UTF-8 JSON: the runtime
	# decodes packs.json with Mojo::JSON, which rejected Latin-1 bytes and lost
	# the whole language map.
	my $utf8_state = main::state_json($st);
	utf8::decode(my $round = $utf8_state);
	ok(utf8::is_utf8($round), 'packs.json is written as valid UTF-8 bytes');
	require Mojo::JSON;
	my $decoded = eval { Mojo::JSON::decode_json($utf8_state) };
	ok(ref $decoded eq 'HASH' && ($decoded->{'languages'}{'no-Bokmål'} || '') eq 'nl-sv-no-da-is-af',
		'the runtime decoder reads the non-ASCII language code back');
}

my $bhelp = qx{$^X '$repo/scripts/tinyasr_build.pl' --help 2>&1};
is($? >> 8, 0, 'the builder prints its help');
like($bhelp, qr/--install/, 'documenting --install');
like($bhelp, qr/--languages/, 'and --languages');

done_testing();
