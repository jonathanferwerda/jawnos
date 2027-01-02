# tests-for: scripts/tinyasr_run.c scripts/tinyasr_stream.py lib/JawnOS/Domain/Ai.pm lib/JawnOS/Domain/Loader.pm lib/JawnOS/Sco/Gateway.pm desktop/jawnos_desktop/voice.py
# suite: slots 2
# covers:    tinyasr streaming partials: the runner's --stream session mode,
#            the tinyasr_stream.py line protocol (ready/partial/line/eou),
#            the Ai live-pack resolver, the gateway's local:tinyasr choice
#            with whisper fallback, and the desktop listener's streaming feed.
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
use IPC::Open3 qw(open3);
use JSON::PP ();
use Symbol qw(gensym);
use RepoSource;

my $root = repo_root();
my $tmp = tempdir(CLEANUP => 1);
require "$root/lib/JawnOS/Domain/Ai.pm";

# ------------------------------------------------------------ source pieces
my $runner = read_file("$root/scripts/tinyasr_run.c");
like($runner, qr/"--stream"/, 'the runner has a stream mode');
like($runner, qr/run_stream_mode/, 'with a streaming session loop');
like($runner, qr/tinyasr_session_new/, 'using the tinyasr session API');
like($runner, qr/emit_events/, 'and emits events as JSON lines');
like($runner, qr/"--rate"/, 'accepting an 8 kHz or 16 kHz input rate');

my $stream = read_file("$root/scripts/tinyasr_stream.py");
like($stream, qr/--pcm-stdin/, 'the streamer reads raw PCM on stdin');
like($stream, qr/--fifo/, 'and a screened call FIFO');
like($stream, qr/def join_words/, 'joining words with the join rule');
like($stream, qr/"eou"/, 'closing lines on end-of-turn');
like($stream, qr/15\.0/, 'with a 15 s line ceiling');
like($stream, qr/"engine": "tinyasr"/, 'and a ready event naming tinyasr');

my $ai = read_file("$root/lib/JawnOS/Domain/Ai.pm");
like($ai, qr/sub tinyasr_live_model/, 'Ai carries the live pack resolver');
like($ai, qr/sub tinyasr_streamer/, 'and the streamer path');

my $loader = read_file("$root/lib/JawnOS/Domain/Loader.pm");
for my $name (qw(tinyasr_live_model tinyasr_streamer)) {
	like($loader, qr/\b\Q$name\E\b/, "$name is in the domain loader");
}

my $gateway = read_file("$root/lib/JawnOS/Sco/Gateway.pm");
like($gateway, qr/transcription_service_for\('ivr'\)/, 'the gateway resolves the call role');
like($gateway, qr/tinyasr_live_model/, 'checks the tinyasr live pack');
like($gateway, qr/using whisper for this call/, 'and falls back to whisper with a note');
like($gateway, qr/-x \$live->\{'bin'\} && -s \$live->\{'pack'\} && -s \$live->\{'vad'\}/,
	'checking the runner, pack and VAD before spawning tinyasr');
like($gateway, qr/\$event->\{'engine'\} \|\| 'whisper\.cpp'/, 'a ready event carries the engine name');

my $voice = read_file("$root/desktop/jawnos_desktop/voice.py");
like($voice, qr/def tinyasr_stream_paths\(\)/, 'the desktop listener finds the tinyasr tree');
like($voice, qr/def _tiny_stream_start/, 'and starts a streaming child');
like($voice, qr/def _tiny_feed/, 'feeding captured frames to it');
like($voice, qr/def _tiny_stream_stop/, 'stopping it at finish or cancel');
like($voice, qr/if self\.tiny_stream is not None:\n\s+return/, 'skipping rolling reads while it streams');
like($voice, qr/select\.select\(\[\], \[proc\.stdin\], \[\], 0\)/, 'feeding non-blocking so a stalled streamer cannot hold capture');
like($voice, qr/def _tiny_stream_abandon/, 'abandoning a stalled streamer off the audio path');
like($voice, qr/def _tiny_stream_reap/, 'and reaping it on a background thread');
like($stream, qr/len\(text\) > 2000/, 'capping emitted text defensively');
like($stream, qr/while True:\n\s+data = proc\.stderr\.read\(4096\)/, 'draining stderr until EOF');
like($stream, qr/reconfigure\(encoding="utf-8"\)/, 'forcing a UTF-8 stdout layer');

# ------------------------------------------------------------ the live pack resolver
{
	my $tn = "$tmp/tinyasr";
	make_path("$tn/models");
	write_file("$tn/tinyasr-run", "#!/bin/sh\nexit 0\n");
	chmod 0755, "$tn/tinyasr-run";
	write_file("$tn/models/silero_vad.onnx", 'vad' x 40);
	write_file("$tn/models/en-ru-uk.tzf", 'en' x 200);
	write_file("$tn/models/tinypar.tpar", 'p' x 20);
	write_file("$tn/models/tinylid.bin", 'l' x 20);
	write_file("$tn/packs.json", JSON::PP->new->canonical->encode({
		library_version => 10,
		languages => { en => 'en-ru-uk' },
		packs => { 'en-ru-uk' => { file => 'en-ru-uk.tzf', installed => 1 } },
		helpers => { vad => 'silero_vad.onnx', para => 'tinypar.tpar', lid => 'tinylid.bin' },
	}));
	local $ENV{'JAWNOS_TINYASR_DIR'} = $tn;
	local $ENV{'JAWNOS_TINYASR_MODELS'} = "$tn/models";
	local $ENV{'JAWNOS_TINYASR_RUN'} = "$tn/tinyasr-run";
	$subs::tinyasr_state_cache = {};
	my ($live, $why) = subs::tinyasr_live_model();
	is(ref $live, 'HASH', 'an installed English tree resolves a live model');
	is($live->{'pack'}, "$tn/models/en-ru-uk.tzf", 'with the English pack');
	is($live->{'lang'}, 'en', 'and the language code');
	is($live->{'vad'}, "$tn/models/silero_vad.onnx", 'and the VAD');
	is($live->{'para'}, "$tn/models/tinypar.tpar", 'and the paragraph model');
	is($live->{'bin'}, "$tn/tinyasr-run", 'and the runner binary');
	is($live->{'lid'}, "$tn/models/tinylid.bin", 'and the language model');
}

# ------------------------------------------------------------ the streamer protocol
my $py = `command -v python3 2>/dev/null`;
chomp $py;
{
	my $stub = "$tmp/fake-run";
	write_file($stub, <<'SH');
#!/bin/sh
cat >/dev/null
printf '%s\n' '{"type":"partial","open":[{"text":"hello"}]}'
printf '%s\n' '{"type":"commit","words":[{"text":"Hello"},{"text":",","join":true},{"text":"world"}]}'
printf '%s\n' '{"type":"partial","open":[{"text":"again"}]}'
printf '%s\n' '{"type":"eou","p":0.9}'
printf '%s\n' '{"type":"partial","open":[{"text":"second"}]}'
printf '%s\n' '{"type":"commit","words":[{"text":"second","join":true},{"text":" line"}]}'
SH
	chmod 0755, $stub;
	SKIP: {
		skip 'no python3 on PATH', 8 unless length $py;
		my ($in, $out, $err);
		my $errh = gensym;
		my $pid = open3($in, $out, $errh, $py, "$root/scripts/tinyasr_stream.py",
			'--bin', $stub, '--model', '/m/pack.tzf', '--vad', '/m/vad.onnx',
			'--lang', 'en', '--rate', '8000', '--pcm-stdin');
		binmode($in);
		print {$in} "\0" x 3200;
		close($in);
		my $raw = do { local $/; <$out> // '' };
		my $errout = do { local $/; <$errh> // '' };
		close($out);
		close($errh);
		waitpid($pid, 0);
		my @events = map { eval { JSON::PP->new->decode($_) } } grep { /\S/ } split /\n/, $raw;
		@events = grep { ref $_ eq 'HASH' } @events;
		my @kinds = map { $_->{'event'} // '' } @events;
		is($kinds[0], 'ready', 'the streamer announces ready first');
		is($events[0]->{'engine'}, 'tinyasr', 'naming the tinyasr engine');
		is($events[1]->{'text'}, 'hello', 'a partial carries the open words');
		is($events[2]->{'text'}, 'Hello, world again', 'the next partial adds the committed line');
		is($events[3]->{'event'}, 'line', 'an end-of-turn closes the line');
		is($events[3]->{'text'}, 'Hello, world', 'with the committed words only');
		is($events[4]->{'text'}, 'second', 'the next turn opens a fresh partial');
		is($events[-1]->{'text'}, 'second line', 'and finish closes the last line');
	}
}

{
	SKIP: {
		skip 'no python3 on PATH', 2 unless length $py;
		my ($in, $out, $err);
		my $errh = gensym;
		my $pid = open3($in, $out, $errh, $py, "$root/scripts/tinyasr_stream.py",
			'--bin', "$tmp/no-such-binary", '--model', '/m/pack.tzf', '--vad', '/m/vad.onnx',
			'--lang', 'en', '--pcm-stdin');
		close($in);
		my $raw = do { local $/; <$out> // '' };
		close($out);
		close($errh);
		waitpid($pid, 0);
		my $ev = eval { JSON::PP->new->decode($raw) } || {};
		is($ev->{'event'}, 'error', 'a missing binary is reported as an error event');
		is($? >> 8, 2, 'with exit code 2');
	}
}

{
	my $ffmpeg = `command -v ffmpeg 2>/dev/null`;
	chomp $ffmpeg;
	SKIP: {
		skip 'no ffmpeg on PATH', 1 unless length $ffmpeg;
		my $help = "$root/scripts/tinyasr_stream.py";
		my $o = `$py '$help' --help 2>&1`;
		is($? >> 8, 0, 'the streamer prints its help');
	}
}

# ------------------------------------------------------------ python syntax
{
	SKIP: {
		skip 'no python3 on PATH', 2 unless length $py;
		my $s1 = `$py -m py_compile '$root/scripts/tinyasr_stream.py' 2>&1`;
		is($? >> 8, 0, 'tinyasr_stream.py compiles');
		my $s2 = `$py -m py_compile '$root/desktop/jawnos_desktop/voice.py' 2>&1`;
		is($? >> 8, 0, 'voice.py compiles with the streaming hooks');
	}
}

done_testing();
