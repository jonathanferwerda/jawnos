package subs;

# Ai: extracted from subroutines.pl (package subs). Loaded on
# demand by lib/JawnOS/Domain/Loader.pm.
use strict;

# A Domain Loader name is lazy: `defined &subs::x` never triggers AUTOLOAD,
# so it reads false in a fresh worker until the module happens to load. Ask the
# Loader map (subs::provides) when the Loader is loaded; in a bare harness with
# no Loader fall back to the symbol table.
my $_subs_provides = sub {
	my ($name) = @_;
	return subs::provides($name) ? 1 : 0 if defined &subs::provides;
	no strict "refs";
	return defined &{"subs::$name"} ? 1 : 0;
};
use warnings;
use utf8;
use feature 'signatures';
no warnings 'experimental::signatures';
no warnings 'experimental::args_array_with_signatures';

use Clone qw(clone);
use Data::Dumper;
use Date::Parse;
use Digest::SHA qw(sha256_hex);
use Encode qw(encode_utf8);
use Errno qw(EEXIST);
use Fcntl qw(:flock O_CREAT O_EXCL O_WRONLY);
use File::Copy;
use File::Find;
use File::Path qw(make_path);
use File::Slurp;
use IPC::Open2;
use JSON::PP ();
use List::Util qw(shuffle);
use MIME::Base64;
use Math::Trig qw(cartesian_to_spherical spherical_to_cartesian great_circle_distance rad2deg deg2rad great_circle_bearing great_circle_direction great_circle_destination);
use Mojo::IOLoop;
use Mojo::JSON qw(decode_json encode_json);
use Mojo::Util qw/md5_sum xml_escape html_unescape term_escape quote unquote secure_compare url_escape url_unescape network_contains punycode_decode punycode_encode b64_decode b64_encode/;
use POSIX ();   # mktime: a local-time epoch that still predates 1970
use JawnOS::Platform ();
use JawnOS::Platform::Process ();
use Text::Unidecode;
use Time::Duration;
use Time::HiRes qw(gettimeofday time);
use Time::Local;
use Time::Piece;
use Unicode::Normalize qw(NFC);

our %M;
our %Y;

# A clip the watch's Rec button records is a voice memo, not a command: the
# capture is tagged with this mode (jw_07_house_audio.ino) and always lands in
# the Notes app. VOICE_NOTE_LIMIT is how many such memos a device keeps: a quick
# jot is useful, an endless pile of spoken fragments is not a notebook. The cap
# is keyed by the device that spoke them, so a manually written note is never
# touched.
our $VOICE_NOTE_MODE  = 'note';
our $VOICE_NOTE_LIMIT = 10;
our %ble_event_seen;
our $database;
our $device;
our $gb;
our $log;
our %m;
our $warm_piper_at;

# Speech -> text through a cloud model. The transcription model (Configure -> Plat)
# is either Cloudflare's @cf/openai/whisper or an OpenAI-compatible /audio/
# transcriptions endpoint (Groq whisper-large-v3*, OpenAI whisper-1). '' on any
# failure, so the caller falls back to the local whisper.cpp pipeline.
sub ai_transcribe_cloud {
	my ($text) = &ai_transcribe_cloud_result(@_);
	return defined $text ? $text : '';
}

# The same call, with the reason a failure failed and with silence told apart
# from an outage: a 2xx that heard nothing is still a working model, which is
# what the Plat Test needs to know. ai_transcribe_cloud keeps its old '' answer.
sub ai_transcribe_cloud_result {
	my ($model, $raw, $lang) = @_;
	return (undef, 'no transcription model is set') unless $model && defined $raw && length $raw;
	my $provider = 'groq';
	my $real = $model;
	if ($model =~ /^\@cf/) { $provider = 'cloudflare'; }
	elsif ($model =~ /^([a-z][a-z0-9_]*):(.+)$/) { ($provider, $real) = ($1, $2); }
	eval { require 'JawnOS/Domain/PrivacyFilter.pm' } unless defined &subs::privacy_filter_policy;
	return (undef, 'the privacy filter is unavailable') unless defined &subs::privacy_filter_policy;
	my $pf = eval { &subs::privacy_filter_policy($provider, 'transcription', {}) } || {};
	if (ref $pf eq 'HASH' && $pf->{'enabled'}
		&& !(ref $pf->{'media'} eq 'HASH' && $pf->{'media'}{'audio'})) {
		return (undef, 'cloud transcription would send raw speech; set privacy_filter media.audio=1 or use local whisper');
	}
	my @key_settings = &subs::ai_key_settings();
	my $settings = &subs::settings_grabber({ app => 'mail', settings => [ 'cloudflare_account', 'cloudflare_token', @key_settings ] });
	my $suds = &subs::suds_grabber();
	my $secret = sub {
		my $v = shift;
		return '' unless defined $v && length $v;
		my $d = eval { &subs::note_decrypter($suds, $v) };
		return ($d && length $d) ? $d : $v;
	};
	my $ua = Mojo::UserAgent->new(connect_timeout => 6, inactivity_timeout => 30, request_timeout => 45);
	if ($model =~ /^\@cf/) {
		my $account = $settings->{'cloudflare_account'};
		my $token = $secret->($settings->{'cloudflare_token'});
		return (undef, 'no Cloudflare account is set (Configure, Plat, Provider access)') unless $account;
		return (undef, 'no Cloudflare token is set (Configure, Plat, Provider access)') unless $token;
		my $tx = $ua->post('https://api.cloudflare.com/client/v4/accounts/' . $account . '/ai/run/' . $model => {
			'Authorization' => 'Bearer ' . $token,
			'Content-Type' => 'application/json'
		} => json => { audio => encode_base64($raw, '') });
		return (undef, 'could not reach Cloudflare: ' . $tx->error->{'message'}) if $tx->error;
		my $res = $tx->res;
		return (undef, 'the transcription model answered ' . $res->code . ': ' . substr(($res->body || ''), 0, 200)) unless $res->is_success;
		my $d = eval { $res->json } || {};
		my $text = $d->{'result'}->{'text'} || $d->{'result'}->{'transcription'} || $d->{'result'};
		$text = '' if ref $text;
		return ($text // '', undef);
	}
	# openai-compatible transcription: groq, openai, mistral (any provider whose
	# /audio/transcriptions speaks the same multipart shape), and any custom
	# OpenAI-compatible endpoint.
	my ($url, $key_setting);
	if (&subs::ai_provider_is_custom($provider)) {
		my $spec = &subs::ai_custom_model_spec($model);
		return (undef, 'no transcription endpoint for ' . $model) unless ref $spec eq 'HASH';
		my $endpoint = $spec->{'endpoint'} || {};
		$url = &subs::ai_custom_endpoint_url($endpoint->{'base_url'}, 'audio/transcriptions');
		$key_setting = $endpoint->{'key_setting'};
	}
	else {
		my %ep = ( openai => 'https://api.openai.com/v1/audio/transcriptions', groq => 'https://api.groq.com/openai/v1/audio/transcriptions' );
		return (undef, 'no transcription endpoint for ' . $provider) unless $ep{$provider};
		$url = $ep{$provider};
		my %key = ( openai => 'openai_key', groq => 'groq_key' );
		$key_setting = $key{$provider};
	}
	my $key = $secret->($settings->{ $key_setting });
	return (undef, 'no ' . $provider . ' key is set (Configure, Plat, Provider access)') unless $key;
	# A test clip is a WAV; a phone's real clip is webm. Name the file by its own
	# header, so a provider that trusts the name still sees the right container.
	my $is_wav = substr($raw, 0, 4) eq 'RIFF';
	my %form = (
		model => $real,
		file => {
			content => $raw,
			filename => ($is_wav ? 'clip.wav' : 'clip.webm'),
			'Content-Type' => ($is_wav ? 'audio/wav' : 'audio/webm'),
		},
		response_format => 'json'
	);
	$form{'language'} = $lang if defined $lang && $lang =~ /^[a-z]{2,3}$/ && $lang ne 'auto';
	my $tx = $ua->post($url => {
		'Authorization' => 'Bearer ' . $key
	} => form => \%form);
	return (undef, 'could not reach ' . $provider . ': ' . $tx->error->{'message'}) if $tx->error;
	my $res = $tx->res;
	return (undef, 'the transcription model answered ' . $res->code . ': ' . substr(($res->body || ''), 0, 200)) unless $res->is_success;
	my $d = eval { $res->json } || {};
	return ($d->{'text'} // '', undef);
}

# The clip the transcription Test sends: a short, known sentence rendered by
# the house's libritts_r voice at 16 kHz mono, committed with the tree. Silence
# only proved that a provider answered; a model that heard nothing at all read
# as healthy. The words are the test's fixed point - the sentence and the
# committed WAV are the same on every machine.
sub transcription_test_wav {
	my @paths;
	# a unit test may load this module without Key.pm, which is where the
	# install dir is defined; the relative path is the fallback there
	my $install = ($_subs_provides->('install_dir')) ? &subs::install_dir() : '';
	push @paths, "$install/public/sounds/transcribe-test.wav" if defined $install && length $install;
	push @paths, 'public/sounds/transcribe-test.wav';
	foreach my $path (@paths) {
		next unless -f $path && (-s _) > 44;
		my $bytes = eval { read_file($path, binmode => ':raw') };
		return $bytes if defined $bytes && length $bytes;
	}
	return undef;
}

# The Plat panel's Test for the transcription role. A cloud model is asked to
# transcribe the committed test sentence, so the answer names what it heard and
# a model that returns nothing is not mistaken for a working one. A 2xx with no
# words still passes (the provider answered) but says so. whisper.cpp is run on
# the same clip when it is installed, which proves the model file as well as the
# binary; a machine without it is told, not silently passed.
sub ai_transcribe_test {
	my ($model) = @_;
	$model = '' unless defined $model;
	$model =~ s/^\s+|\s+$//g;
	return (0, 'Pick a model first.') unless length $model;
	if (&transcription_service_is_client($model)) {
		return (1, $model eq 'android:tinyasr'
			? 'the phone runs tinyasr offline; the Test runs on the phone'
			: 'the phone recogniser runs on the device, not here');
	}
	my $wav = &transcription_test_wav();
	if ($model eq 'local:tinyasr') {
		return (0, 'tinyasr is not installed on this machine') unless &tinyasr_available();
		if (defined $wav && length $wav) {
			my $heard = &tinyasr_local_transcribe($wav, 'en');
			$heard = '' unless defined $heard;
			$heard =~ s/^\s+|\s+$//g;
			$heard =~ s/\s+/ /g;
			return (1, 'tinyasr heard: ' . $heard) if length $heard;
			return (0, 'tinyasr is installed but did not hear the test sentence');
		}
		return (1, 'tinyasr is ready on this machine');
	}
	if ($model eq 'local:whisper.cpp' || $model eq 'local:vosk') {
		return (0, 'whisper.cpp is not installed on this machine') unless &whisper_available();
		if (defined $wav && length $wav) {
			my $heard = &whisper_cli_transcribe($wav, 'en');
			$heard = '' unless defined $heard;
			$heard =~ s/^\s+|\s+$//g;
			$heard =~ s/\s+/ /g;
			return (1, 'whisper.cpp heard: ' . $heard) if length $heard;
			return (0, 'whisper.cpp is installed but did not hear the test sentence');
		}
		return (1, 'whisper.cpp is ready on this machine');
	}
	# A tree without the clip still gets the old silence probe, so the button
	# never does nothing on a hand-trimmed install.
	unless (defined $wav && length $wav) {
		my $rate = 8000;
		my $frames = int($rate / 2);
		my $pcm = "\x80\x00" x $frames;
		$wav = 'RIFF' . pack('V', 36 + length($pcm))
			. 'WAVEfmt ' . pack('VvvVVvv', 16, 1, 1, $rate, $rate * 2, 2, 16)
			. 'data' . pack('V', length($pcm)) . $pcm;
	}
	my ($heard, $err) = &ai_transcribe_cloud_result($model, $wav, 'en');
	return (0, $err) if $err;
	$heard = '' unless defined $heard;
	$heard =~ s/^\s+|\s+$//g;
	$heard =~ s/\s+/ /g;
	return (1, 'the model heard: ' . $heard) if length $heard;
	return (1, 'the transcription model answered, but heard nothing');
}

sub voice_silence_hallucination {
	# Both transcribers invent a stock phrase when a clip said nothing: whisper.cpp
	# writes "Thank you." and the cloud models "Thanks for watching!" - the well
	# known silence hallucinations. Near-empty clips do happen (a wake phrase that
	# no command followed, and whatever the phone's listener sends), and a
	# transcript that is nothing but one of these is silence, not speech. Without
	# saying so, the guide associate answers a sentence nobody spoke - which is
	# exactly the "it always thinks I said thank you" reply.
	#
	# Only a transcript that is *entirely* one of them counts. A lone word can never
	# be acted on anyway - voice_command_parse needs a verb and a target, and
	# voice_note_store wants three words - so trimming these costs nothing.
	my ($text) = @_;
	return 0 unless defined $text && length $text;
	my $bare = lc $text;
	$bare =~ s/[\[\(][^\]\)]*[\]\)]//g;   # [BLANK_AUDIO], (music), [ Silence ]
	$bare =~ s/[^a-z0-9' ]+/ /g;
	$bare =~ s/\s+/ /g;
	$bare =~ s/^\s+|\s+$//g;
	return 1 unless length $bare;
	my %stock = map { $_ => 1 } (
		'thank you', 'thanks', 'thank you very much', 'thanks very much',
		'thank you so much', 'thanks a lot', 'many thanks', 'thank you thank you',
		'thank you for watching', 'thanks for watching',
		'thank you for watching everyone', 'thanks for watching everyone',
		'thank you for watching this video', 'thanks for watching this video',
		'thank you so much for watching', 'thanks for watching and see you next time',
		'please subscribe', 'please like and subscribe', 'like and subscribe',
		'subscribe to my channel', 'please subscribe to my channel',
		'you', 'yeah', 'yep', 'okay', 'ok', 'hmm', 'mm hmm', 'uh huh',
		'bye', 'bye bye', 'goodbye', 'the end', 'that is it', 'so', 'oh',
	);
	return $stock{$bare} ? 1 : 0;
}

# The warm whisper.cpp server's loopback port. It is an accelerator for this
# machine, never a service offered to the network.
sub whisper_server_port { return 8178; }

# The warm server is started by demand, not at boot: it holds the model (base,
# a 148 MB file and more resident) and a machine that takes no dictation and
# no call should not pay for it. Every transcription request touches this
# marker; President.pl's own loop starts the server while the marker is fresh
# and stops the one it started after four quiet hours. Returns the marker's
# mtime, 0 when nothing has ever asked.
sub whisper_server_wanted {
	my ($touch) = @_;
	my $file = &subs::home('~/.president/whisper-want');
	if (!-e $file) {
		return 0 unless $touch;
		open(my $fh, '>>', $file) or return 0;
		close($fh);
	}
	utime(undef, undef, $file) if $touch;
	my $mtime = (stat($file))[9];
	return $mtime || 0;
}

# A whisper server outlives the tree that started it: its loop is killed with the
# restart and the process stays, reparented to init (PPid 1). Nothing would ever
# stop it, and the demand logic in President.pl would keep it as "already up" and
# hold the model for good - base, a 148 MB file and more resident, on a machine
# that may never transcribe again. Stop those once, when that loop starts, and
# only those: a server a person started by hand has a shell for a parent and is
# left alone.
sub whisper_server_stop_orphans {
	my $port = &whisper_server_port();
	my $stopped = 0;
	my @rows = @{ JawnOS::Platform::Process::table() };
	my %by_pid = map { $_->{'pid'} => $_ } @rows;
	foreach my $row (@rows) {
		my $pid = $row->{'pid'};
		next if $pid == $$;
		my $ppid = $row->{'ppid'};
		next unless defined $ppid;
		# Reparented to PID 1 in a plain session, or to systemd --user in a
		# user session (the laptop). A server a person started still has a
		# shell for a parent, and one another live tree owns has a perl parent;
		# both are left alone.
		my $parent = $by_pid{$ppid};
		my $parent_cmd = $parent ? ($parent->{'cmdline'} // '') : '';
		my $parent_comm = $parent ? ($parent->{'comm'} // '') : '';
		my $orphan = $ppid eq '1'
			|| !$parent
			|| $parent_comm =~ /^(?:systemd|init)$/
			|| $parent_cmd =~ m{(?:^|/)(?:systemd|init)(?:\s|$)};
		next unless $orphan;
		my $cmd = $row->{'cmdline'} || '';
		next unless length $cmd;
		# The compiled binary is whisper-server; the pip wrapper installs as
		# whisper_tool.py. Both spell the name differently, and the underscore is
		# the one this house actually runs (the Gou's server is a wrapper).
		next unless $cmd =~ /whisper[-_](?:server|tool\.py)/;
		next unless $cmd =~ /--port\s+\Q$port\E/;
		JawnOS::Platform::Process::signal('TERM', $pid);
		$stopped++;
	}
	return $stopped;
}

# The native whisper.cpp server reads WAV only, and both servers are started
# without --convert because this pass already makes the exact 16 kHz mono WAV
# they read (measured ~0.5 s per clip on the laptop). '' when ffmpeg is missing
# or refuses the clip; the warm server is skipped and the CLI path falls back
# to its own ffmpeg pass.
sub whisper_server_wav {
	my ($raw) = @_;
	return '' unless defined $raw && length $raw;
	# Already the exact WAV both servers read (16 kHz mono s16le PCM): hand it
	# over as-is instead of paying an ffmpeg spawn to rewrite it. Anything
	# else - the watch's IMA ADPCM clips, 8 kHz PCM, a webm - still converts.
	# Header layout: audioFormat u16 LE at 20, channels at 22, rate u32 at 24,
	# bits per sample u16 at 34.
	if (length($raw) >= 44 && substr($raw, 0, 4) eq 'RIFF' && substr($raw, 8, 4) eq 'WAVE'
		&& substr($raw, 12, 4) eq 'fmt '
		&& unpack('v', substr($raw, 20, 2)) == 1
		&& unpack('v', substr($raw, 22, 2)) == 1
		&& unpack('V', substr($raw, 24, 4)) == 16000
		&& unpack('v', substr($raw, 34, 2)) == 16) {
		return $raw;
	}
	require IPC::Open3;
	require Symbol;
	my ($in, $out, $err);
	$err = Symbol::gensym();
	my $pid = eval {
		IPC::Open3::open3($in, $out, $err, 'ffmpeg',
			'-nostdin', '-loglevel', 'error', '-i', '-',
			'-f', 'wav', '-ar', '16000', '-ac', '1', '-acodec', 'pcm_s16le', '-');
	};
	return '' unless $pid;
	binmode($in);
	binmode($out);
	print {$in} $raw;
	close($in);
	my $wav = do { local $/; <$out> // '' };
	close($out);
	close($err);
	waitpid($pid, 0);
	return '' unless ($? >> 8) == 0;
	return $wav;
}

# A warm server keeps the model loaded, so a clip skips the model load the
# one-shot CLI pays on every call. '' when it is not running or did not answer.
sub whisper_server_transcribe {
	my ($raw, $lang, $prompt) = @_;
	return '' unless defined $raw && length $raw;
	my $timing = $subs::GUIDE_TIMING_CURRENT;
	# Ask for the warm server even though this request may fall back to the CLI
	# while the model loads: the next clip is the one that finds it up.
	&whisper_server_wanted(1);
	&subs::guide_timing_mark($timing, 'whisper.want') if $timing;
	# A cold machine (the first clip after four quiet hours) has no server
	# listening yet, and the caller falls back to the one-shot CLI - which
	# converts with its own ffmpeg. Converting here first only to fail the
	# POST paid that ffmpeg twice on exactly the clips that already wait
	# longest. A refused loopback connect answers at once; a listening-but-
	# loading server still accepts, so this costs the warm path one connect.
	require IO::Socket::INET;
	my $probe = IO::Socket::INET->new(PeerAddr => '127.0.0.1', PeerPort => &whisper_server_port(), Proto => 'tcp', Timeout => 0.5);
	&subs::guide_timing_mark($timing, 'whisper.probe', warm => ($probe ? 1 : 0)) if $timing;
	return '' unless $probe;
	close $probe;
	my $ua = Mojo::UserAgent->new(connect_timeout => 2, inactivity_timeout => 30, request_timeout => 45);
	my $convert_start = &subs::guide_timing_clock() if $timing;
	my $wav = &whisper_server_wav($raw);
	&subs::guide_timing_span($timing, 'whisper.convert', $convert_start,
			converted => (length $wav ? 1 : 0)) if $timing;
	# The server is started without --convert: whisper_server_wav has already
	# made the 16 kHz mono WAV both servers read. A conversion failure is the
	# caller's cue to fall back to the CLI, not to post bytes the server cannot
	# decode.
	return '' unless length $wav;
	my $form = {
		file => { content => $wav, filename => 'clip.wav', 'Content-Type' => 'audio/wav' },
		response_format => 'json'
	};
	# the keyboard's chosen layout names the language; whisper itself treats
	# 'auto' as detect
	$form->{'language'} = $lang if defined $lang && $lang =~ /^[a-z]{2,3}$/ && $lang ne 'auto';
	# An initial prompt biases the small English model toward the house's
	# wake phrases; whisper.cpp takes it as `prompt`.
	$form->{'prompt'} = $prompt if defined $prompt && length $prompt;
	my $server_start = &subs::guide_timing_clock() if $timing;
	my $tx = eval {
		$ua->post('http://127.0.0.1:' . &whisper_server_port() . '/inference' => form => $form);
	};
	&subs::guide_timing_span($timing, 'whisper.server', $server_start,
			ok => (($tx && !$tx->error && $tx->res->is_success) ? 1 : 0)) if $timing;
	return '' unless $tx && !$tx->error && $tx->res->is_success;
	my $d = eval { $tx->res->json } || {};
	my $text = $d->{'text'} || '';
	$text =~ s/\r//g;
	$text =~ s/^\s+|\s+$//g;
	$text =~ s/\n+/ /g;
	return $text;
}

# The one-shot CLI path. It is also the local path on a machine whose warm
# server is not up yet.
sub whisper_cli_transcribe {
	my ($raw, $lang, $wanted, $prompt) = @_;
	return '' unless $raw;
	require IPC::Open3;
	require Symbol;
	# base.en-q5_1 for English when installed (60 MB, English-only), multilingual
	# base otherwise; tiny is the last fallback. A caller that names a model still
	# passes it. An explicit non-English language code never gets the English-only
	# file.
	my $model = ($wanted && -e $wanted) ? $wanted : &whisper_warm_model();
	if (!defined $wanted && &whisper_model_is_english($model) && !&whisper_lang_is_english($lang)) {
		my $multi = &whisper_model_file('base');
		$multi = &whisper_model_file('tiny') unless length $multi && -e $multi;
		$model = $multi if length $multi && -e $multi;
	}
	my $bin   = &whisper_cli_bin($model);
	return '' unless $bin && length $model && -e $model;
	my $timing = $subs::GUIDE_TIMING_CURRENT;
	my $cli_start = &subs::guide_timing_clock() if $timing;
	my $language = (defined $lang && $lang =~ /^[a-z]{2,3}$/ && $lang ne 'auto') ? ' -l ' . $lang : '';
	my $prompt_arg = (defined $prompt && length $prompt)
		? ' --prompt ' . &subs::shell_quote($prompt) : '';
	# A screened call still has prompts to play while its name is read: base
	# held ~3 of 4 ARM cores for 27 s and starved the Piper voice. Both stages
	# yield with nice 19 so ffmpeg and whisper-cli give the CPU back to the call.
	# The launcher, not the path: on the app runtime the wrapper is read by sh
	# and a native binary is opened by the linker, because exec is refused.
	my $runner = join(' ', map { &subs::shell_quote($_) } &whisper_launch_argv($bin));
	my $cmd = sprintf(
		'nice -n 19 ffmpeg -nostdin -loglevel error -i - -blocksize 4096 -f wav -ar 16000 -ac 1 -acodec pcm_s16le - | nice -n 19 %s -m %s%s%s --output-txt --file - 2>/dev/null',
		$runner, &subs::shell_quote($model), $language, $prompt_arg
	);
	my ($in, $out, $err);
	$err = Symbol::gensym();
	my $pid = IPC::Open3::open3($in, $out, $err, 'sh', '-c', $cmd);
	return '' unless $pid;
	binmode($in);
	print {$in} $raw;
	close($in);
	my $text = do { local $/; <$out> // '' };
	close($out);
	close($err);
	waitpid($pid, 0);
	&subs::guide_timing_span($timing, 'whisper.cli', $cli_start,
			ok => (($? >> 8) == 0 ? 1 : 0)) if $timing;
	$text =~ s/\r//g;
	$text =~ s/^\s+|\s+$//g;
	$text =~ s/\n+/ /g;
	return $text;
}

# --- whisper.cpp: the local recogniser -------------------------------------
# Every machine transcribes with the same engine. scripts/whisper_stream.py
# reads a screened call; the one-shot paths use the warm server on loopback or
# whisper-cli. scripts/jawnos_deps.pl puts the pywhispercpp wheel, the models
# and both wrappers under ~/.local/share/jawnos/whisper; a machine that built
# whisper.cpp by hand into ~/whisper.cpp is still found. Termux cannot run the
# glibc wheel, so a phone leaves its screened call's audio on the gateway.

sub whisper_root {
	my $dir = $ENV{'JAWNOS_WHISPER_DIR'};
	return $dir if defined $dir && length $dir;
	return &subs::home('~/.local/share/jawnos/whisper');
}

sub whisper_models_dir {
	my $dir = $ENV{'JAWNOS_WHISPER_MODELS'};
	return $dir if defined $dir && length $dir;
	my $installed = &whisper_root() . '/models';
	return $installed if -d $installed;
	my $built = &subs::home('~/whisper.cpp/models');
	return $built if -d $built;
	return $installed;
}

sub whisper_model_file {
	# 'base', 'tiny' or a path; '' when that model is not installed.
	my ($name) = @_;
	$name = 'base' unless defined $name && length $name;
	return $name if $name =~ m{/} && -e $name;
	my $dir = &whisper_models_dir();
	foreach my $candidate ("ggml-$name.bin", "$name.bin") {
		my $path = $dir . '/' . $candidate;
		return $path if -e $path;
	}
	return '';
}

# The subtitle Quality picker's models. The key is what music.subtitles_model
# stores, the label is what the panel shows, and bytes is the size the download
# dialog and the progress line name. The URL is the same ggml release
# scripts/jawnos_deps.pl downloads.
our %whisper_model_catalog = (
	'base'           => { label => 'Fast',             bytes => 147_951_465 },
	'base.en-q5_1'   => { label => 'Fast English',     bytes =>  59_700_000 },
	'small.en-q5_1'  => { label => 'Balanced English', bytes => 190_098_681 },
	'medium.en-q5_1' => { label => 'Accurate English', bytes => 539_000_000 },
	'small'          => { label => 'Multilingual',     bytes => 466_000_000 },
);

sub whisper_model_catalog { return \%whisper_model_catalog; }

# A known model's name, label, size, local path and download URL. An unknown
# name answers undef: request data never becomes a path or a URL.
sub whisper_model_spec($name) {
	return undef unless defined $name && !ref $name && $whisper_model_catalog{$name};
	my $spec = $whisper_model_catalog{$name};
	my $file = &whisper_model_file($name);
	$file = &whisper_models_dir() . "/ggml-$name.bin" unless length $file;
	return {
		name  => $name,
		label => $spec->{'label'},
		bytes => $spec->{'bytes'} + 0,
		file  => $file,
		url   => 'https://huggingface.co/ggerganov/whisper.cpp/resolve/main/ggml-' . $name . '.bin',
	};
}

sub whisper_model_installed($name) {
	my $file = &whisper_model_file($name);
	return ($file && -s $file) ? 1 : 0;
}

# What the Quality picker asks before it uses a model: installed, or the
# download row's state and the bytes the .part file has reached.
sub whisper_model_status($name) {
	my $spec = &whisper_model_spec($name);
	return { installed => 0, state => 'unknown' } unless $spec;
	my $installed = &whisper_model_installed($name) ? 1 : 0;
	my $row = &cache_get({ app => 'music', context => 'whisper_model', subcontext => $name });
	my $got = -s ($spec->{'file'} . '.part') || 0;
	my $bytes = $spec->{'bytes'} + 0;
	my $percent = $bytes > 0 ? int($got / $bytes * 100) : 0;
	$percent = 100 if $percent > 100;
	return {
		installed => $installed,
		state     => $installed ? 'ready' : (ref $row eq 'HASH' ? ($row->{'state'} || 'idle') : 'idle'),
		got       => $got + 0,
		bytes     => $bytes,
		percent   => $percent + 0,
		error     => (ref $row eq 'HASH' ? ($row->{'error'} || '') : ''),
	};
}

# Queue a model download. A fresh downloading row answers at once; the Minion
# job does the transfer, so the request never waits on the network.
sub whisper_model_install_start($name) {
	my $spec = &whisper_model_spec($name);
	return { ok => 0, error => 'that whisper model is not known' } unless $spec;
	return { ok => 1, installed => 1, state => 'ready' } if &whisper_model_installed($name);
	my $row = &cache_get({ app => 'music', context => 'whisper_model', subcontext => $name });
	if (ref $row eq 'HASH' && ($row->{'state'} || '') eq 'downloading'
		&& ($row->{'at'} || 0) > time - 7200) {
		return { ok => 1, queued => 1, state => 'downloading' };
	}
	&cache_set({ app => 'music', context => 'whisper_model', subcontext => $name, warranty => '-2h' },
		{ state => 'downloading', at => time, started => time });
	my $id = eval { &minion_grabber()->enqueue('whisper_model_install' => [ { name => $name } ] => { attempts => 1 }) };
	unless ($id) {
		&cache_set({ app => 'music', context => 'whisper_model', subcontext => $name, warranty => '-2h' },
			{ state => 'failed', at => time, error => 'could not queue the download' });
		return { ok => 0, error => 'could not queue the download' };
	}
	return { ok => 1, queued => 1, state => 'downloading' };
}

sub whisper_model_install_job($job, $args) {
	my $name = ref $args eq 'HASH' ? ($args->{'name'} || '') : '';
	$job->finish(&whisper_model_install($name));
}

# Fetch one model into the models directory. The body is written beside the
# final name and renamed only after a plausible file arrived, so a broken
# download never replaces a model the player could use.
sub whisper_model_install($name) {
	my $spec = &whisper_model_spec($name);
	return { ok => 0, error => 'that whisper model is not known' } unless $spec;
	return { ok => 1, installed => 1 } if &whisper_model_installed($name);
	my $dir = &whisper_models_dir();
	eval { &make_path($dir); } unless -d $dir;
	unless (-d $dir) {
		&cache_set({ app => 'music', context => 'whisper_model', subcontext => $name, warranty => '-2h' },
			{ state => 'failed', at => time, error => 'the model directory could not be created' });
		return { ok => 0, error => 'the model directory could not be created' };
	}
	my $file = $spec->{'file'};
	my $tmp = $file . '.part';
	open(my $lock, '>>', $file . '.lock') or do {
		&cache_set({ app => 'music', context => 'whisper_model', subcontext => $name, warranty => '-2h' },
			{ state => 'failed', at => time, error => 'could not open the model lock' });
		return { ok => 0, error => 'could not open the model lock' };
	};
	unless (flock($lock, LOCK_EX | LOCK_NB)) {
		close($lock);
		return { ok => 1, queued => 1, state => 'downloading' };
	}
	unlink($tmp);
	my $status;
	eval {
		$status = system('curl', '-L', '--fail', '--retry', '2', '--max-time', '1800', '-o', $tmp, $spec->{'url'});
		1;
	};
	my $size = -s $tmp || 0;
	my $error = '';
	if ($@ || !defined $status || $status != 0) {
		$error = ($status == -1) ? 'curl is not available' : 'the model download failed';
	}
	elsif ($size < 1_000_000) {
		$error = 'the downloaded model was empty';
	}
	elsif (!rename($tmp, $file)) {
		$error = 'the model could not be saved';
	}
	if (length $error) {
		unlink($tmp);
		close($lock);
		&log_writer('whisper model ' . $name . ': ' . $error);
		&cache_set({ app => 'music', context => 'whisper_model', subcontext => $name, warranty => '-2h' },
			{ state => 'failed', at => time, error => $error });
		return { ok => 0, error => $error };
	}
	close($lock);
	&cache_delete({ app => 'music', context => 'whisper_model', subcontext => $name });
	return { ok => 1, installed => 1 };
}

sub whisper_python {
	my $venv = &whisper_root() . '/venv/bin/python3';
	return $venv if -x $venv;
	foreach my $dir (split /:/, ($ENV{'PATH'} // '')) {
		next unless defined $dir && length $dir;
		my $py = "$dir/python3";
		return $py if -x $py;
	}
	return '';
}

# The Vulkan build records what it measured in the marker. A backend is only
# preferred when that measurement says it is faster for the exact model this
# call will load: base can be slower on an iGPU even when small wins. $kind is
# 'cli' or 'server'; $model is the ggml file about to run ('' asks only whether
# a Vulkan build exists, the caller's last-resort candidate).
sub whisper_vulkan_bin {
	my ($kind, $model) = @_;
	$kind = 'cli' unless defined $kind && length $kind;
	my $marker = &subs::home('~/.local/share/jawnos/whisper/whisper-vulkan.json');
	return '' unless -e $marker;
	my $info;
	if (open(my $fh, '<', $marker)) {
		local $/;
		my $body = <$fh> // '';
		close $fh;
		$info = eval { JSON::PP->new->decode($body) };
	}
	return '' unless ref $info eq 'HASH';
	my $path = $info->{'path'};
	return '' unless defined $path && !ref $path && length $path;
	my $bin = $path;
	if ($kind eq 'server') {
		$bin =~ s{/[^/]+$}{/whisper-server};
	}
	return '' unless -x $bin;
	return $bin unless defined $model && length $model;
	my $key = $model;
	$key =~ s{.*/}{};
	my $bench = ref $info->{'benches'} eq 'HASH' ? $info->{'benches'}{$key} : undef;
	if (ref $bench ne 'HASH' && ref $info->{'bench'} eq 'HASH') {
		my $measured = $info->{'bench'}{'model'} // '';
		$bench = $info->{'bench'} if $measured =~ m{(?:^|/)\Q$key\E$};
	}
	return '' unless ref $bench eq 'HASH' && ($bench->{'faster'} // '') eq 'vulkan';
	return $bin;
}

# The warm server holds one model. base.en-q5_1 is the English sweet spot:
# 60 MB against base's 148 MB (and small.en's 190 MB). On the Iris Xe laptop
# over 170 clips it measured 3.9% clean / 6.4% command WER at 0.59-0.82 s cold
# and 0.36-0.48 s warm, against multilingual base's 5.5% / 5.8% at 0.71-0.93 s
# cold and 0.73-0.82 s warm. It is used when installed; a machine without it
# keeps multilingual base (tiny when base is missing). Requests that name
# another language skip an English-only model (whisper_lang_is_english).
sub whisper_warm_model {
	my $english = &whisper_model_file('base.en-q5_1');
	return $english if length $english && -e $english;
	my $base = &whisper_model_file('base');
	$base = &whisper_model_file('tiny') unless length $base && -e $base;
	return $base;
}

# A language code of 'auto' or absent means the caller did not name one; the
# English-only warm model is chosen for that case. An explicit code (fr, hi,
# de, ...) must use the multilingual model instead.
sub whisper_lang_is_english {
	my ($lang) = @_;
	return 1 unless defined $lang && length $lang;
	$lang = lc $lang;
	return 1 if $lang eq 'auto' || $lang eq 'en';
	return $lang =~ /^en[-_]/ ? 1 : 0;
}

# The guide's spoken commands get the house's wake vocabulary as an initial
# prompt. base.en-q5_1 reads a quick "enable the wake word" as "the way
# forward" or "the rate worked" and "disable the wake word" as "the way
# quirt"; the prompt spells Jawn and the wake phrases right (measured on the
# laptop's microphone). English only, and only the guide surface, so
# dictation and the call-name reader keep their own bias.
sub _whisper_guide_prompt {
	my ($consumer, $lang) = @_;
	$consumer = defined $consumer ? lc $consumer : '';
	return '' unless $consumer eq 'guide';
	return '' unless &whisper_lang_is_english($lang);
	return 'Hey Jawn, wake word, wake listener, enable the wake word, disable the wake word, turn the wake word on, turn the wake word off.';
}

# ggml-base.en.bin and ggml-small.en-q5_1.bin are English-only; the multilingual
# files have no .en in the name.
sub whisper_model_is_english {
	my ($path) = @_;
	return 0 unless defined $path && length $path;
	my $name = $path;
	$name =~ s{.*/}{};
	return $name =~ /\.en(?:[-.]|$)/ ? 1 : 0;
}

sub whisper_cli_bin {
	my ($model) = @_;
	my $bin = $ENV{'JAWNOS_WHISPER_CLI'};
	return $bin if defined $bin && length $bin && -x $bin;
	if (defined $model && length $model) {
		my $vulkan = &whisper_vulkan_bin('cli', $model);
		return $vulkan if length $vulkan;
	}
	foreach my $candidate (
		&subs::home('~/whisper.cpp/build/bin/whisper-cli'),
		&whisper_root() . '/whisper-cli',
		&whisper_root() . '/venv/bin/whisper-cli',
	) {
		return $candidate if -x $candidate;
	}
	foreach my $dir (split /:/, ($ENV{'PATH'} // '')) {
		next unless defined $dir && length $dir;
		my $path = "$dir/whisper-cli";
		return $path if -x $path;
	}
	# A machine with only the Vulkan build still transcribes; it is measured
	# only when --bench has recorded this model, which is why it is last.
	my $fallback = &whisper_vulkan_bin('cli', undef);
	return $fallback if length $fallback;
	return '';
}

sub whisper_server_bin {
	my ($model) = @_;
	my $bin = $ENV{'JAWNOS_WHISPER_SERVER'};
	return $bin if defined $bin && length $bin && -x $bin;
	if (defined $model && length $model) {
		my $vulkan = &whisper_vulkan_bin('server', $model);
		return $vulkan if length $vulkan;
	}
	foreach my $candidate (
		&subs::home('~/whisper.cpp/build/bin/whisper-server'),
		&whisper_root() . '/whisper-server',
		&whisper_root() . '/venv/bin/whisper-server',
	) {
		return $candidate if -x $candidate;
	}
	foreach my $dir (split /:/, ($ENV{'PATH'} // '')) {
		next unless defined $dir && length $dir;
		my $path = "$dir/whisper-server";
		return $path if -x $path;
	}
	my $fallback = &whisper_vulkan_bin('server', undef);
	return $fallback if length $fallback;
	return '';
}

# Android's app data directory is mounted noexec, so an ELF copied into
# $PREFIX or ~/.local/share cannot be exec'd at all ("Permission denied",
# even with 0755). The system linker can still map it. Termux papers over the
# same mount with termux-exec; the app runtime has no such shim, so the tree
# asks the linker itself. Any package's data dir is the same mount, so the test
# is the path, not the package name. JAWNOS_ANDROID_LINKER forces the answer for
# a test (an empty value turns it off) and skips the path check.
sub _whisper_android_linker {
	my ($bin) = @_;
	my $forced = $ENV{'JAWNOS_ANDROID_LINKER'};
	return $forced if defined $forced;
	return '' unless -e '/system/bin/linker64';
	return '' unless defined $bin && $bin =~ m{^/data/(?:data|user/\d+)/};
	return '/system/bin/linker64';
}

sub whisper_launch_argv {
	# The argv that runs $bin, for a call that must not go through a shell (the
	# warm server) or for the one that does (the CLI pipeline). A shell wrapper
	# is text: `sh file` reads it where exec would be refused. A binary on the
	# app runtime goes through the linker; everywhere else it runs as itself.
	my ($bin) = @_;
	return () unless defined $bin && length $bin;
	return ($bin) unless -f $bin;
	if (!-B $bin) {
		# Only a shell script can be handed to sh; a Python console script
		# still needs its own interpreter and its exec bit.
		my $first = '';
		if (open(my $fh, '<', $bin)) {
			$first = <$fh> // '';
			close $fh;
		}
		return ('sh', $bin) if $first !~ m{^#!} || $first =~ m{^#!.*\b(?:ba|da)?sh\b};
		return ($bin);
	}
	my $linker = &_whisper_android_linker($bin);
	return ($linker, $bin) if length $linker;
	return ($bin);
}

sub whisper_streamer {
	my $streamer = $ENV{'JAWNOS_WHISPER_STREAMER'};
	return $streamer if defined $streamer && length $streamer;
	return &subs::home('~/jawnos/scripts/whisper_stream.py');
}

# The Plat page and the Crew rail both ask this; one probe a minute is enough.
our $whisper_probe;
# Set while a Crew whisper.transcribe job runs on a peer: the job must use that
# machine's own engine and never dispatch the same clip onward.
our $whisper_no_peer = 0;
sub whisper_available {
	# The file engine is the command and a model. The Python streamer is the
	# screened-call reader's, not this path's: the app runtime on a phone/tablet
	# has no Python, and it still transcribes a clip. A gateway that cannot start
	# the reader says so when it tries.
	my $now = time;
	return $whisper_probe->{'ok'} if $whisper_probe && $now - $whisper_probe->{'at'} < 60;
	my $model = &whisper_warm_model();
	my $ok = (length $model && (length &whisper_cli_bin() || length &whisper_server_bin())) ? 1 : 0;
	$whisper_probe = { at => $now, ok => $ok };
	return $ok;
}

sub whisper_peer_transcribe {
	# A machine without the local engine can still use the house's: the Crew rail
	# has a whisper.transcribe job with `needs => ['whisper']`, so placement runs
	# it on a peer that advertises the tool. The audio rides base64 on the wire.
	# '' when no peer answers (the caller then tries its own fallback).
	my ($raw, $lang) = @_;
	eval { require 'JawnOS/Domain/PrivacyFilter.pm' } unless defined &subs::privacy_filter_policy;
	return '' unless defined &subs::privacy_filter_policy;
	my $pf = eval { &subs::privacy_filter_policy('peer', 'transcription', {}) };
	return '' unless ref $pf eq 'HASH';
	if ($pf->{'enabled'} && !(ref $pf->{'media'} eq 'HASH' && $pf->{'media'}{'audio'})) {
		return '';
	}
	my $timing = $subs::GUIDE_TIMING_CURRENT;
	return '' if $whisper_no_peer;
	my $peer_start = &subs::guide_timing_clock() if $timing;
	eval { require './perl/crew.pl' } unless defined &crew::dispatch;
	return '' unless defined &crew::dispatch;
	my $out = eval {
		&crew::dispatch('whisper.transcribe', {
			audio_b64 => encode_base64($raw, ''),
			lang      => ($lang || 'auto'),
		});
	};
	&subs::guide_timing_span($timing, 'whisper.peer', $peer_start,
			ok => (($out && ref $out eq 'HASH' && $out->{'ok'}) ? 1 : 0)) if $timing;
	return '' unless $out && ref $out eq 'HASH' && $out->{'ok'};
	my $result = $out->{'result'};
	return '' unless ref $result eq 'HASH';
	return $result->{'text'} // '';
}

sub whisper_house_available {
	# True when this machine has whisper.cpp, or a house peer that advertises it
	# can run the Crew's whisper.transcribe job. The Plat page offers the engine
	# on that basis: a phone cannot run the wheel itself, but the house can.
	return 1 if &whisper_available();
	eval { require './perl/crew.pl' } unless defined &crew::place;
	return 0 unless defined &crew::place;
	my $me = eval { &subs::signatorial_designer() } || '';
	my $where = eval { &crew::place('whisper.transcribe', {}, from => $me) };
	return ($where && ref $where eq 'HASH' && $where->{'ok'} && !$where->{'local'}) ? 1 : 0;
}

sub _python_has_module {
	my ($python, $module) = @_;
	return 0 unless $python && $module;
	require IPC::Open3;
	require Symbol;
	my ($in, $out, $err);
	$err = Symbol::gensym();
	my $pid = eval { IPC::Open3::open3($in, $out, $err, $python, '-c', "import $module") };
	return 0 unless $pid;
	close $in;
	do { local $/; <$out> };
	close $out;
	do { local $/; <$err> };
	close $err;
	waitpid($pid, 0);
	return $? == 0 ? 1 : 0;
}

# The WebRTC bridge is its own extra and its own venv now that the transcript
# no longer needs one. A machine that has not re-run the installer may still
# have aiortc in the old shared venv, so that location is read but not written.
sub rtc_root {
	my $dir = $ENV{'JAWNOS_RTC_DIR'};
	return $dir if defined $dir && length $dir;
	return &subs::home('~/.local/share/jawnos/rtc');
}

sub rtc_python {
	my $venv = &rtc_root() . '/venv/bin/python3';
	return $venv if -x $venv;
	my $legacy = &subs::home('~/.local/share/jawnos/vosk/venv/bin/python3');
	return $legacy if -x $legacy && &_python_has_module($legacy, 'aiortc');
	foreach my $dir (split /:/, ($ENV{'PATH'} // '')) {
		next unless defined $dir && length $dir;
		my $py = "$dir/python3";
		return $py if -x $py;
	}
	return '';
}

sub rtc_bridge {
	my $script = $ENV{'JAWNOS_RTC_BRIDGE'};
	return $script if defined $script && length $script;
	return &subs::home('~/jawnos/scripts/rtc_bridge.py');
}

sub whisper_local_transcribe {
	# whisper.cpp alone: the warm server first (the model is already loaded),
	# then the one-shot CLI. A stock silence line is not a transcript. An
	# English-only warm model is skipped for an explicit non-English language.
	my ($raw, $lang, $prompt) = @_;
	my $warm = &whisper_warm_model();
	my $skip_warm = &whisper_model_is_english($warm) && !&whisper_lang_is_english($lang);
	my $text = $skip_warm ? '' : &whisper_server_transcribe($raw, $lang, $prompt);
	$text = &whisper_cli_transcribe($raw, $lang, undef, $prompt) unless length $text;
	return '' unless length $text;
	if (&subs::voice_silence_hallucination($text)) {
		$log->info('voice: dropping a stock silence transcript ("' . $text . '")') if $log;
		return '';
	}
	return $text;
}

# --- tinyasr: the optional second local recogniser ---------------------------
# tinyasr (dkaraush/tinyasr, Apache-2.0) is a Rust library with a C API and
# INT4 language packs. scripts/tinyasr_build.pl builds libtinyasr.a and the
# scripts/tinyasr_run.c runner into ~/.local/share/jawnos/tinyasr and stages
# the packs; a transcription role names it as 'local:tinyasr'. whisper.cpp
# stays the default local engine and the last resort: a machine without
# tinyasr, a missing language pack, or a failed decode all fall back to
# whisper, and a role naming only tinyasr still gets whisper at the end.
our %tinyasr_house_lang = (
	en => 'en',   zh => 'zh-Hans', fr => 'fr',  es => 'es',
	de => 'de',   pt => 'pt',      hi => 'hi-Deva', ar => 'ar',
	bn => 'bn',   ru => 'ru',      ja => 'ja',  pa => 'pa',
	id => 'id',   ko => 'ko',      it => 'it',  tr => 'tr',
);
# House language -> the default pack file when no packs.json was written.
our %tinyasr_default_pack = (
	en => 'en-ru-uk.tzf', ru => 'en-ru-uk.tzf', uk => 'en-ru-uk.tzf',
	es => 'en-es-it-pt.tzf', it => 'en-es-it-pt.tzf', pt => 'en-es-it-pt.tzf',
	fr => 'fr-de.tzf', de => 'fr-de.tzf',
	hi => 'hi-mr-ur.tzf', mr => 'hi-mr-ur.tzf', ur => 'hi-mr-ur.tzf',
	bn => 'bn.tzf',
	pa => 'gu-bn-pa-si-or-as.tzf', gu => 'gu-bn-pa-si-or-as.tzf',
	zh => 'zh.tzf', ja => 'ja.tzf', ko => 'ko.tzf', ar => 'ar.tzf',
	id => 'id-ms.tzf', ms => 'id-ms.tzf', tr => 'tr-az.tzf', az => 'tr-az.tzf',
);

sub tinyasr_root {
	my $dir = $ENV{'JAWNOS_TINYASR_DIR'};
	return $dir if defined $dir && length $dir;
	return &subs::home('~/.local/share/jawnos/tinyasr');
}

sub tinyasr_models_dir {
	my $dir = $ENV{'JAWNOS_TINYASR_MODELS'};
	return $dir if defined $dir && length $dir;
	return &tinyasr_root() . '/models';
}

sub tinyasr_run_bin {
	my $bin = $ENV{'JAWNOS_TINYASR_RUN'};
	return $bin if defined $bin && length $bin && -x $bin;
	my $path = &tinyasr_root() . '/tinyasr-run';
	return $path if -x $path;
	return '';
}

# tinyasr takes exactly one language per recognition. An absent or 'auto'
# language reads as English (the house default, as whisper's English-only warm
# model); an explicit non-English house code maps to the project's code.
sub tinyasr_lang_code {
	my ($lang) = @_;
	return 'en' unless defined $lang && length $lang;
	my $code = lc $lang;
	$code =~ tr/_/-/;
	return 'en' if $code eq 'auto';
	return $tinyasr_house_lang{$code} if exists $tinyasr_house_lang{$code};
	return $lang;
}

# packs.json is written by scripts/tinyasr_build.pl --install: every code
# resolves to a pack id under tinyasr's version rule. Cached by file mtime.
our %tinyasr_state_cache;
sub tinyasr_state {
	my $root = &tinyasr_root();
	my $path = $root . '/packs.json';
	return {} unless -f $path;
	my $mtime = (stat($path))[9] || 0;
	my $cached = $tinyasr_state_cache{$root};
	return $cached->{'state'} if $cached && ($cached->{'mtime'} // -1) == $mtime;
	my $body = '';
	if (open(my $fh, '<', $path)) { local $/; $body = <$fh> // ''; close $fh; }
	my $state = eval { decode_json($body) };
	$state = {} unless ref $state eq 'HASH';
	$tinyasr_state_cache{$root} = { mtime => $mtime, state => $state };
	return $state;
}

sub tinyasr_vad_file {
	my $dir = &tinyasr_models_dir();
	my $state = &tinyasr_state();
	my $name = ref $state->{'helpers'} eq 'HASH' ? ($state->{'helpers'}{'vad'} || '') : '';
	$name = 'silero_vad.onnx' unless length $name;
	foreach my $file ($dir . '/' . $name, $dir . '/silero_vad.onnx') {
		return $file if defined $file && -s $file;
	}
	return '';
}

sub tinyasr_para_file {
	my $dir = &tinyasr_models_dir();
	my $state = &tinyasr_state();
	my $name = ref $state->{'helpers'} eq 'HASH' ? ($state->{'helpers'}{'para'} || '') : '';
	$name = 'tinypar.tpar' unless length $name;
	foreach my $file ($dir . '/' . $name, $dir . '/tinypar.tpar') {
		return $file if defined $file && -s $file;
	}
	return '';
}

sub tinyasr_lid_file {
	my $dir = &tinyasr_models_dir();
	my $state = &tinyasr_state();
	my $name = ref $state->{'helpers'} eq 'HASH' ? ($state->{'helpers'}{'lid'} || '') : '';
	$name = 'tinylid.bin' unless length $name;
	foreach my $file ($dir . '/' . $name, $dir . '/tinylid.bin') {
		return $file if defined $file && -s $file;
	}
	return '';
}

sub tinyasr_streamer {
	my $streamer = $ENV{'JAWNOS_TINYASR_STREAMER'};
	return $streamer if defined $streamer && length $streamer;
	return &subs::home('~/jawnos/scripts/tinyasr_stream.py');
}

# The pack and helper paths a live stream needs: English when its pack is
# installed, otherwise the first installed house language. Returns (hashref,
# note); undef with the reason when no pack or VAD is on disk.
sub tinyasr_live_model {
	return (undef, 'tinyasr is not installed on this machine') unless &tinyasr_available();
	my $lang = 'en';
	my $pack = &tinyasr_model_file('en');
	if (!length $pack || !-s $pack) {
		my $found = 0;
		foreach my $house (qw(en es fr de it pt ja ko zh)) {
			my $candidate = &tinyasr_model_file($house);
			next unless length $candidate && -s $candidate;
			$pack = $candidate;
			$lang = &tinyasr_lang_code($house);
			$found = 1;
			last;
		}
		return (undef, 'tinyasr has no language pack installed') unless $found;
	}
	my $vad = &tinyasr_vad_file();
	return (undef, 'tinyasr VAD is missing') unless length $vad;
	return ({
		pack => $pack,
		vad  => $vad,
		para => &tinyasr_para_file(),
		lang => $lang,
		bin  => &tinyasr_run_bin(),
		lid  => &tinyasr_lid_file(),
	}, '');
}

# The installed pack for a house language ('' when that language has no pack
# on disk). A packs.json resolution wins; a tree staged by hand falls back to
# the project's default pack file for the language.
sub tinyasr_model_file($lang) {
	my $code = &tinyasr_lang_code($lang);
	return '' unless length $code;
	my $dir = &tinyasr_models_dir();
	my $state = &tinyasr_state();
	my $languages = ref $state->{'languages'} eq 'HASH' ? $state->{'languages'} : {};
	my $pack_id = $languages->{$code};
	if (!defined $pack_id) {
		my $lc = lc $code;
		foreach my $k (sort keys %$languages) {
			if (lc($k) eq $lc) { $pack_id = $languages->{$k}; last; }
		}
	}
	if (defined $pack_id && length $pack_id) {
		my $info = ref $state->{'packs'} eq 'HASH' ? $state->{'packs'}{$pack_id} : undef;
		my $file = ref $info eq 'HASH' && length($info->{'file'} // '') ? $info->{'file'} : "$pack_id.tzf";
		my $path = "$dir/$file";
		return $path if -s $path;
	}
	my $base = lc $code;
	$base =~ s/-.*//;
	my $default = $tinyasr_default_pack{$base};
	return '' unless defined $default && length $default;
	my $path = "$dir/$default";
	return $path if -s $path;
	return '';
}

# True when tinyasr-run, the VAD and at least one language pack are installed.
sub tinyasr_available {
	return 0 unless length &tinyasr_run_bin();
	return 0 unless length &tinyasr_vad_file();
	return 1 if &tinyasr_model_file('en') ne '';
	my $dir = &tinyasr_models_dir();
	my $state = &tinyasr_state();
	if (ref $state->{'packs'} eq 'HASH') {
		foreach my $info (values %{ $state->{'packs'} }) {
			next unless ref $info eq 'HASH' && length($info->{'file'} // '');
			return 1 if -s "$dir/$info->{'file'}";
		}
	}
	return 0;
}

sub tinyasr_pieces_text($pieces) {
	# tinyasr's word rule: a space between words unless the word's join is true
	# (punctuation, paragraph breaks); newlines collapse into spaces for the
	# house transcript.
	my $text = '';
	foreach my $piece (@{ ref $pieces eq 'ARRAY' ? $pieces : [] }) {
		next unless ref $piece eq 'ARRAY';
		foreach my $word (@$piece) {
			next unless ref $word eq 'HASH';
			my $part = $word->{'text'} // '';
			next unless length $part;
			if ($word->{'join'}) { $text .= $part; }
			else { $text .= ' ' if length $text; $text .= $part; }
		}
	}
	$text =~ s/\r//g;
	$text =~ s/\s+/ /g;
	$text =~ s/^\s+|\s+$//g;
	return $text;
}

sub _reap_bounded {
	my ($pid) = @_;
	kill('TERM', $pid) if $pid;
	for (1 .. 20) {
		my $got = waitpid($pid, POSIX::WNOHANG());
		return if $got == $pid || $got == -1;
		select(undef, undef, undef, 0.05);
	}
	kill('KILL', $pid) if $pid;
	waitpid($pid, 0);
	return;
}

sub _run_bounded {
	# Run one command with argv (no shell), feed $stdin_bytes, and capture
	# stdout/stderr under a wall-clock budget. Returns (status, out, err);
	# status -1 when the alarm fired and the child was killed, 127 when it
	# could not start. Bounds the clip decode/transcribe so a hung child
	# cannot hold the request thread and whisper's fallback still runs.
	my ($argv, $stdin_bytes, $timeout) = @_;
	return (127, '', 'no command') unless ref $argv eq 'ARRAY' && @$argv;
	require IPC::Open3;
	require Symbol;
	my ($in, $out, $err);
	$err = Symbol::gensym();
	my $pid = eval { IPC::Open3::open3($in, $out, $err, @$argv) };
	return (127, '', 'cannot start ' . $argv->[0]) unless $pid;
	$timeout = 60 unless defined $timeout && $timeout =~ /^\d+$/ && $timeout >= 1;
	my ($stdout, $stderr, $code, $timed_out) = ('', '', 127, 0);
	eval {
		local $SIG{'ALRM'} = sub { die "tinyasr-timeout\n" };
		alarm($timeout);
		binmode($in) if $in;
		binmode($out) if $out;
		if (defined $stdin_bytes && length $stdin_bytes) { print {$in} $stdin_bytes; }
		close($in) if $in;
		$stdout = do { local $/; <$out> // '' } if $out;
		$stderr = do { local $/; <$err> // '' } if $err;
		close($out) if $out;
		close($err) if $err;
		waitpid($pid, 0);
		$code = $? >> 8;
		alarm(0);
		1;
	} or do {
		$timed_out = ($@ && $@ =~ /tinyasr-timeout/) ? 1 : 0;
		eval { alarm(0) };
		&_reap_bounded($pid);
		$code = $timed_out ? -1 : 126;
	};
	return ($code, $stdout, $stderr);
}

sub tinyasr_local_transcribe {
	# One shot: ffmpeg makes the 16 kHz mono WAV, tinyasr-run decodes it with
	# the pack for the language and prints word pieces. '' on any failure or a
	# stock silence line, so the caller falls back to whisper.
	my ($raw, $lang, $prompt) = @_;
	return '' unless defined $raw && length $raw;
	my $bin  = &tinyasr_run_bin();
	my $vad  = &tinyasr_vad_file();
	my $pack = &tinyasr_model_file($lang);
	return '' unless length $bin && length $vad && length $pack;
	my $code = &tinyasr_lang_code($lang);
	return '' unless length $code;
	my $para = &tinyasr_para_file();
	my $threads = $ENV{'JAWNOS_TINYASR_THREADS'};
	$threads = 2 unless defined $threads && $threads =~ /^\d+$/ && $threads >= 1 && $threads <= 64;
	my $timing = $subs::GUIDE_TIMING_CURRENT;
	my $start = &subs::guide_timing_clock() if $timing;
	require File::Temp;
	my ($tfh, $wavfile) = eval {
		File::Temp::tempfile('jawnos-tinyasr-XXXXXX', SUFFIX => '.wav', TMPDIR => 1, UNLINK => 0);
	};
	return '' unless defined $wavfile && length $wavfile;
	close($tfh) if $tfh;
	my ($ff_status) = &_run_bounded(
		['ffmpeg', '-nostdin', '-y', '-loglevel', 'error', '-i', '-',
			'-f', 'wav', '-ar', '16000', '-ac', '1', '-acodec', 'pcm_s16le', $wavfile],
		$raw, 30);
	unless ($ff_status == 0 && -s $wavfile) {
		unlink $wavfile if -e $wavfile;
		&subs::guide_timing_span($timing, 'tinyasr.convert', $start, ok => 0) if $timing;
		return '';
	}
	my @runner = ($bin, '--model', $pack, '--vad', $vad, '--lang', $code, '--threads', $threads);
	push @runner, '--para', $para if length $para;
	push @runner, '--context', $prompt if defined $prompt && length $prompt;
	push @runner, '--file', $wavfile;
	my $timeout = $ENV{'JAWNOS_TINYASR_TIMEOUT'};
	$timeout = 60 unless defined $timeout && $timeout =~ /^\d+$/ && $timeout >= 1 && $timeout <= 600;
	my ($status, $json) = &_run_bounded(\@runner, undef, $timeout);
	unlink $wavfile if -e $wavfile;
	&subs::guide_timing_span($timing, 'tinyasr.cli', $start, ok => ($status == 0 ? 1 : 0)) if $timing;
	return '' unless $status == 0 && length $json;
	my $doc = eval { decode_json($json) };
	return '' unless ref $doc eq 'HASH' && ref $doc->{'pieces'} eq 'ARRAY';
	my $text = &tinyasr_pieces_text($doc->{'pieces'});
	return '' unless length $text;
	if (&subs::voice_silence_hallucination($text)) {
		$log->info('voice: dropping a stock silence transcript ("' . $text . '")') if $log;
		return '';
	}
	return $text;
}

sub transcribe_local_engine {
	# The local engine a role value names, as a coderef, or undef for a cloud
	# model. An older settings row may still say local:vosk; that engine is
	# gone, and the value is read as whisper.cpp so the role keeps working.
	my ($value) = @_;
	$value = '' unless defined $value;
	$value = 'local:whisper.cpp' if $value eq 'local:vosk';
	return \&whisper_local_transcribe if $value eq 'local:whisper.cpp';
	return \&tinyasr_local_transcribe if $value eq 'local:tinyasr';
	return undef;
}

# Which transcription service answers which surface. A consumer names what is
# speaking - keyboard, guide, watch, teletype - and its own role
# (transcription_<consumer>) wins once the Plat page has set one. A surface with
# no row of its own reads the shared transcription_assistant row, so a house
# that has never opened the new rows behaves exactly as it did.
sub transcription_role_for {
	my ($consumer) = @_;
	$consumer = '' unless defined $consumer;
	$consumer = lc $consumer;
	$consumer =~ s/[^a-z0-9_]//g;
	$consumer = substr($consumer, 0, 24);
	return 'transcription_assistant' unless length $consumer;
	my $role = 'transcription_' . $consumer;
	my $chosen = &subs::setting_grabber({ app => 'mail', setting => $role });
	# A surface whose reader may be another machine - the screened call's gateway,
	# a clip that lands on whichever manager receives it - is set house-wide from
	# the phone pane (device 'all'). The machine's own row still wins when it has one.
	$chosen = &subs::setting_grabber({ app => 'mail', setting => $role, device => 'all' })
		unless defined $chosen && length $chosen;
	return (defined $chosen && length $chosen) ? $role : 'transcription_assistant';
}

# The concrete service a surface's transcription role resolves to: the role its
# own row names (or the shared role), read through ai_role_models so the caller
# sees the model value ('android:oem', 'android:tinyasr', 'local:whisper.cpp', a
# cloud model) and never the role's name. The page uses it to decide whether
# the phone's own recogniser should answer a microphone press; the primary is
# the chosen service, and the fallback stands in only when no primary is set.
sub transcription_service_for {
	my ($consumer) = @_;
	my $role = &transcription_role_for($consumer);
	my ($primary, $fallback) = &ai_role_models($role);
	return $primary if defined $primary && length $primary;
	return defined $fallback ? $fallback : '';
}

# The phone recogniser is a service the house can name but never run: the app
# holds the microphone, not this process. It is offered only for the surfaces
# the phone itself speaks to, and a clip that still finds it in a role is
# skipped rather than posted to a provider that does not exist. android:oem is
# the phone's own recogniser; android:tinyasr is the app's bundled tinyasr
# engine, which recognises the speech on the phone with a pack the app
# downloaded into its own storage.
sub transcription_service_is_client {
	my ($service) = @_;
	return (defined $service && ($service eq 'android:oem' || $service eq 'android:tinyasr')) ? 1 : 0;
}

# The model a screened call's live reader loads. The gateway runs
# scripts/whisper_stream.py, so only the local engine can answer a call here:
# a role naming a cloud model or the phone's own recogniser is read as no role
# at all (the local model, base.en-q5_1 when installed) and the note says why. The surface's own
# row (transcription_ivr) wins once the Plat page or the Phone pane sets it;
# until then the shared transcription_assistant row answers. A role that names
# whisper.cpp gets the concrete installed file, so the streamer never has to
# choose a model from the directory itself. Returns (path, note); the note is
# '' when nothing needs explaining.
sub whisper_stream_model {
	my ($consumer) = @_;
	$consumer = 'ivr' unless defined $consumer && length $consumer;
	my $role = &transcription_role_for($consumer);
	my ($primary, $fallback) = &ai_role_models($role);
	my @named = grep { defined $_ && length $_ } ($primary, $fallback);
	my $base = &whisper_model_file('base.en-q5_1');
	$base = &whisper_model_file('base') unless length $base && -e $base;
	$base = &whisper_model_file('tiny') unless length $base && -e $base;
	$base = &whisper_models_dir() unless length $base;
	foreach my $value (@named) {
		next unless $value eq 'local:whisper.cpp' || $value eq 'local:vosk';
		return ($base, '');
	}
	return ($base, '') unless @named;
	if (($named[0] // '') eq 'local:tinyasr') {
		return ($base, $named[0] . ' is not ready for a live call here; using the local whisper model');
	}
	return ($base, $named[0] . ' cannot read a call on this gateway; using the local model');
}

sub whisper_transcribe {
	# Speech -> text. The transcription role names a primary and a fallback,
	# tried in that order; either may be the local engine (whisper.cpp) or a
	# cloud model. whisper.cpp is always the last resort when it is not already
	# in the list. An older role value of local:vosk is read as whisper.cpp.
	# Raw audio bytes in (any container ffmpeg reads), the transcript out. ''
	# on any failure or on a stock silence line, so a caller only has to check
	# for text. $lang is the keyboard layout's language ('fr', 'hi', ...);
	# 'auto' lets the engine decide. $consumer names what is speaking
	# (keyboard, guide, watch, teletype); its own role is read when the Plat
	# page has set one, otherwise the shared transcription role answers.
	my ($raw, $lang, $consumer) = @_;
	return '' unless $raw;
	my $timing = $subs::GUIDE_TIMING_CURRENT;
	my $total_start = &subs::guide_timing_clock() if $timing;
	my $role = &transcription_role_for($consumer);
	my ($primary, $fallback) = &ai_role_models($role);
	my $prompt = &_whisper_guide_prompt($consumer, $lang);
	&subs::guide_timing_mark($timing, 'whisper.role',
			consumer => ($consumer // '')) if $timing;
	my @order = grep { defined && length } ($primary, $fallback);
	my %seen;
	foreach my $m (@order) {
		my $engine = ($m eq 'local:vosk') ? 'local:whisper.cpp' : $m;
		next if $seen{$engine}++;
		# a service only the app can run: this clip goes to the next choice
		next if &transcription_service_is_client($engine);
		my $local = &transcribe_local_engine($engine);
		my $text;
		if ($local) {
			# The role names this machine; if the engine is not installed here, the
			# house's own engine is the next best thing (the fallback model below is
			# still tried when no peer answers).
			my $here = ($engine eq 'local:tinyasr') ? &tinyasr_available() : &whisper_available();
			$text = $here ? $local->($raw, $lang, $prompt) : &whisper_peer_transcribe($raw, $lang);
		}
		else {
			$text = &ai_transcribe_cloud($engine, $raw, $lang);
		}
		next if $text && &subs::voice_silence_hallucination($text);
		if ($text) {
			&subs::guide_timing_span($timing, 'whisper.total', $total_start,
				ok => 1, engine => $engine) if $timing;
			return $text;
		}
	}
	if (grep { $_ eq 'local:whisper.cpp' || $_ eq 'local:vosk' } @order) {
		&subs::guide_timing_span($timing, 'whisper.total', $total_start, ok => 0) if $timing;
		return '';
	}
	my $text = &whisper_available() ? &whisper_local_transcribe($raw, $lang, $prompt) : &whisper_peer_transcribe($raw, $lang);
	&subs::guide_timing_span($timing, 'whisper.total', $total_start,
		ok => (length $text ? 1 : 0)) if $timing;
	return $text;
}

sub whisper_name_transcribe {
	# The one thing a screened call leaves is who called, and the words are a
	# handful over a narrowband 8 kHz link. The warm server is asked first: its
	# model is already loaded, so the clip skips the one-shot CLI's load. The
	# local default is base - tiny once read such a clip as "Listen strong." where
	# base read "This is John.", through ffmpeg, sox and miniaudio alike - and
	# when the server is down or says nothing usable the niced CLI at base is the
	# fallback, even at the cost of holding the CPU while Piper plays the call's
	# remaining prompts. What comes back is the words as heard; the caller is
	# filed under name_from_transcript of them, and the raw line is kept beside it
	# because a surname over this link is often only close. '' when nobody spoke.
	my ($raw, $lang) = @_;
	return '' unless defined $raw && length $raw;
	my $text = &whisper_lang_is_english($lang)
		? &whisper_server_transcribe($raw, $lang || 'auto')
		: '';
	$text = '' if defined $text && &voice_silence_hallucination($text);
	if (!defined $text || !length $text) {
		my $base = &whisper_model_file('base');
		$text = ($base && -e $base)
			? &whisper_cli_transcribe($raw, $lang || 'auto', $base)
			: &whisper_transcribe($raw, $lang || 'auto');
	}
	return '' if !defined $text || !length $text || &voice_silence_hallucination($text);
	return $text;
}

sub name_from_transcript {
	# A caller answers "who are you" with a sentence - "This is Jon", "It's Jon
	# speaking", "My name is Jon Smith". What the house files is the name itself.
	my ($text) = @_;
	return '' unless defined $text;
	my $name = $text;
	$name =~ s/^\s*[-\x{2013}\x{2014}]\s*//;
	$name =~ s/^\s*(?:well|okay|ok|hi|hello),?\s+//i;
	$name =~ s/^\s*(?:this is|the is|that'?s|it'?s|i'?m|i am|my name is|you'?re speaking (?:to|with)|speaking to|here is|call me)\s+//i;
	$name =~ s/\s+(?:speaking|here|on the line)[\s.,!?;:]*$//i;
	$name =~ s/[\s.,!?;:]+$//;
	$name =~ s/^\s+//;
	return $name;
}

sub dictation_punctuate {
	# The Guide's model, not whisper, restores sentence punctuation and capital
	# letters to a dictated phrase. It is told to change nothing but punctuation;
	# the word guard below enforces that, so a model that rewrites the phrase
	# cannot lose what the person said. Returns (text, error).
	my ($text) = @_;
	return (undef, 'nothing to punctuate') unless defined $text && length $text;
	return (undef, 'too long') if length($text) > 6000;
	my ($primary, $fallback) = &ai_role_models('help_assistant');
	return (undef, 'no guide model') unless $primary;
	my $system = 'You are the punctuation pass for dictated text in JawnOS. '
		. 'Return ONLY the same text with correct sentence punctuation, capitalisation and spacing. '
		. 'Never add, remove, reorder or reword anything: keep every word, name, number and filler exactly as given. '
		. 'Do not translate, do not explain, and do not wrap the answer in quotes. '
		. 'If the text is already correct, return it unchanged.';
	my ($out, $err) = &evaluation_model_call_with_fallback($primary, $fallback, $system, $text, &ai_role_thinking_effective('help_assistant'), 'help_assistant', { request_timeout => 45, inactivity_timeout => 25 });
	return (undef, $err || 'no answer') if $err || !defined $out || !length $out;
	$out =~ s/^\s+|\s+$//g;
	$out =~ s/^["'`\x{201C}\x{201D}]+|["'`\x{201C}\x{201D}]+$//g;
	$out =~ s/\s+/ /g;
	return (undef, 'empty') unless length $out;
	my $norm = sub {
		my $s = shift;
		utf8::decode($s) if length $s && !utf8::is_utf8($s);
		$s = lc $s;
		$s =~ s/[^\p{L}\p{N}]+/ /g;
		$s =~ s/^\s+|\s+$//g;
		return $s;
	};
	return (undef, 'words changed') unless $norm->($text) eq $norm->($out);
	return ($out, undef);
}

sub voice_command_parse {
	# The words after the wake phrase, split into a verb and a target app. Only a
	# command that actually follows "hey jawn" counts, so a stray "start" in
	# conversation does nothing.
	#
	# This is a generic fast lane, not a command surface. The on/off words below
	# are English synonyms for the two toggle states; the target is whatever
	# follows them, and voice_command_apply writes that app's own toggle and a
	# start/stop appointment. There is deliberately no app vocabulary here and no
	# registry verb table to derive: any app the house can name is startable, and
	# an unknown target still writes a toggle row rather than being refused. The
	# compiled registry (help::live_verb_names / help::actions_prompt) is the
	# surface for everything else.
	#
	# $wake_optional is set for a clip that came from a wake-word capture: the
	# phrase was already consumed by the on-device trigger, so the transcript IS
	# the command and no "hey jawn" appears in it to match.
	my ($transcript, $wake_optional) = @_;
	my $low = lc($transcript || '');
	$low =~ s/[^a-z0-9 ]+/ /g;
	$low =~ s/\s+/ /g;
	my @w = split ' ', $low;
	my @rest;
	my $woke = 0;
	# The wake phrase is "hey jawn", matched as a pair: whisper mangles both
	# halves of it (hey -> hay/a/ay, jawn -> john/dawn/yawn), and requiring the two
	# together is what stops a lone "john"/"dawn" in stray speech from running a
	# command. The command is whatever follows the pair.
	my %hey  = map { $_ => 1 } qw/hey hay a ay eh hei hej heya/;
	my %jawn = map { $_ => 1 } qw/jawn jaun jauns jawns john johns jon dawn dawns down downs don dons dun yawn yawns yon/;
	for (my $i = 1; $i < @w; $i++) {
		next unless $jawn{$w[$i]} && $hey{$w[$i-1]};
		$woke = 1;
		@rest = @w[ $i + 1 .. $#w ];
		last;
	}
	if (!$woke && $wake_optional) {
		# a wake-word capture: the phrase was consumed on the watch, so treat the
		# whole transcript as the command
		$woke = 1;
		@rest = @w;
	}
	return { status => 'no_wake', said => $transcript } unless $woke && scalar @rest;
	my $verb = shift @rest;
	my %on  = map { $_ => 1 } qw/start begin open launch play run resume/;
	my %off = map { $_ => 1 } qw/stop end close finish pause halt quit/;
	my $want = $on{$verb} ? 'on' : $off{$verb} ? 'off' : undef;
	return { status => 'no_verb', verb => $verb, said => $transcript } unless $want;
	my $target = join ' ', @rest;
	$target =~ s/^\s+|\s+$//g;
	return { status => 'no_target', said => $transcript } unless length $target;
	return { status => 'ok', want => $want, target => $target, said => $transcript };
}

# The app a spoken wake-word target names, or undef. The wake lane is a generic
# on/off fast lane, so this resolves only against apps the settings table
# already holds: the plain key first, then the spelled-out key, then a unique
# sound-alike among the apps with a toggle ("Anzuko" for anzupgo). An unknown
# target returns undef so the Guide keeps the turn.
sub voice_command_app_find {
	my ($target) = @_;
	$target = defined $target ? "$target" : '';
	$target =~ s/^\s+|\s+$//g;
	return undef unless length $target;
	my $settings_rows = sub {
		my ($where) = @_;
		my $raw = eval { &subs::db_select('settings', undef, $where)->hashes };
		return [] unless ref $raw;
		my $list = ref $raw eq 'ARRAY' ? $raw : eval { $raw->to_array } || [];
		return ref $list eq 'ARRAY' ? $list : [];
	};
	my $app = &subs::unformat_name($target);
	if (length $app) {
		my $exact = $settings_rows->({ app => $app });
		return $app if @{$exact};
	}
	my $rows = $settings_rows->({ setting => 'toggle' });
	my %seen;
	my @names;
	foreach my $r ( @{$rows} ) {
		next unless ref $r eq 'HASH';
		my $name = $r->{'app'};
		next unless defined $name && !ref $name && length $name;
		next if $seen{$name}++;
		push @names, $name;
		return $name if length $app && &subs::unformat_name($name) eq $app;
	}
	# A long transcript is not a spoken app name; refuse it before the
	# edit-distance scan so a verbose clip never pays for the comparison.
	return undef if length($target) > 80;
	my (%sound, $best);
	foreach my $name (@names) {
		my $sd;
		foreach my $alias ($name, &subs::unformat_name($name)) {
			my $d = eval { &subs::guide_name_sounds($alias, $target) };
			next unless defined $d;
			$sd = $d if !defined $sd || $d < $sd;
		}
		next unless defined $sd;
		$sound{$name} = $sd;
		$best = $sd if !defined $best || $sd < $best;
	}
	return undef unless defined $best;
	my @top = grep { $sound{$_} == $best } sort keys %sound;
	return @top == 1 ? $top[0] : undef;
}

sub voice_command_apply {
	# Act on a command by the same writes a watch button makes - a toggle and a
	# start/stop appointment - but without touching the watch's own operator_door,
	# because voice is not a button press.
	my ($app, $want, $meta) = @_;
	my $now = &subs::rightNow();
	my $settings = &subs::settings_grabber({ app => $app }) || {};
	# The person is asking NOW. The clip's own stamp is when they started speaking,
	# and the watch's RTC can lag the house by minutes; feeding that to the toggle
	# write made the settings layer refuse it as "older than the stored toggle", so
	# "start email test" did nothing and the reply said so. The utterance stamp
	# still rides along on the clip for the note's own sort order (voice_note_store).
	my $written = &subs::setting_setter({ app => $app, setting => 'toggle', value => $want, timestamp => $now });
	my $db_data = {
		app => $app,
		server_time => $now,
		# a spoken movement starts now; a stale clip is not a scheduled start
		timestamp => $now,
		type => ($want eq 'on' ? 'start' : 'stop'),
		toggle => ($want eq 'on' ? 1 : 0),
		duration => &subs::time_abbrev_translator($settings->{'duration'}),
		warranty => &subs::ago_calc(&subs::setting_grabber({ app => $app, setting => 'warranty' }) || &subs::setting_grabber({ app => 'me', setting => 'warranty' }), $now),
		project => $settings->{'t_project'},
		pos => $settings->{'pos'},
		seen => 'yes'
	};
	# A start mints its own row id. A stop names no session: appointment_writer
	# resolves the app's oldest open session itself. Passing a fresh uuid here
	# made the writer treat it as the id of the session to close, find no row
	# with that id, and drop every spoken stop as "nothing running".
	$db_data->{'uuid'} = &subs::random_string_creator(21) if $want eq 'on';
	my $written_appt = &Manager::appointment_writer(&subs::controller_builder(), $db_data);
	$db_data->{'appointment_written'} = (ref $written_appt eq 'HASH' && scalar keys %{$written_appt}) ? 1 : 0;
	&Websocket::send('tab', { console => &Websocket::console_command('appointmentDetailGrabber', $app, $db_data->{'uuid'})});
	# What the app now holds, read from the row this write landed on rather than
	# assumed: a device-less read can answer with a peer's synced row (the phone's
	# stale "off" made the wrist say a start that had just happened had failed), and
	# a refused write must not be reported as one that landed.
	my $state;
	if (ref $written eq 'HASH' && !$written->{'refused'}) {
		$state = $written->{'value'};
		if (defined $written->{'device'} && length $written->{'device'}) {
			my $read = &subs::setting_grabber({ app => $app, setting => 'toggle', device => $written->{'device'} });
			$state = $read if defined $read;
		}
	}
	$db_data->{'state'} = (defined $state && $state =~ /^\s*(?:1|on|true|yes)\s*$/i) ? 'on' : 'off';
	return $db_data;
}

sub voice_clip_shape {
	# What a received clip actually IS, in one log-safe line. "The watch's Rec did
	# nothing" has two very different causes - the bytes never arrived, or they
	# arrived as silence - and whisper's stock hallucination ("you",
	# "[BLANK_AUDIO]") cannot tell them apart. This reads the WAV header the watch
	# sends (IMA ADPCM or PCM) and counts the non-zero bytes in the data chunk, so
	# the next arrival says bytes=N wav=kind rate=R data=D nonzero=Z. A clip of
	# silence is all zeroes; good samples are not.
	my ($raw) = @_;
	my $n = defined $raw ? length $raw : 0;
	return 'bytes=0' unless $n;
	my $shape = 'bytes=' . $n;
	if ($n >= 44 && substr($raw, 0, 4) eq 'RIFF' && substr($raw, 8, 4) eq 'WAVE') {
		my ($fmt, $ch, $rate, $bits, $dlen, $doff) = (undef, undef, undef, undef, 0, 0);
		my $at = 12;
		while ($at + 8 <= $n) {
			my $id = substr($raw, $at, 4);
			my $len = unpack('V', substr($raw, $at + 4, 4));
			if ($id eq 'fmt ' && $at + 24 <= $n) {
				($fmt, $ch, $rate) = unpack('vvV', substr($raw, $at + 8, 8));
				$bits = unpack('v', substr($raw, $at + 22, 2));
			}
			elsif ($id eq 'data') {
				$doff = $at + 8;
				$dlen = $len;
				last;
			}
			$at += 8 + $len + ($len % 2);
		}
		my $kind = !defined $fmt ? 'wav?'
			: $fmt == 0x11 ? 'adpcm'
			: $fmt == 1 ? 'pcm'
			: 'fmt' . $fmt;
		$shape .= ' wav=' . $kind;
		$shape .= ' rate=' . $rate if defined $rate;
		$shape .= ' ch=' . $ch if defined $ch;
		$shape .= ' bits=' . $bits if defined $bits;
		if ($doff && $dlen && $doff <= $n) {
			my $avail = $n - $doff;
			my $probe = substr($raw, $doff, $dlen < $avail ? $dlen : $avail);
			$probe = substr($probe, 0, 65536) if length($probe) > 65536;
			my $copy = $probe;
			my $zeros = ($copy =~ tr/\x00//);
			$shape .= ' data=' . $dlen . ' nonzero=' . (length($probe) - $zeros) . '/' . length($probe);
		}
	}
	else {
		my $probe = substr($raw, 0, 65536);
		my $copy = $probe;
		my $zeros = ($copy =~ tr/\x00//);
		$shape .= ' raw nonzero=' . (length($probe) - $zeros) . '/' . length($probe);
	}
	return $shape;
}

# A phone clip is usually the browser's webm/ogg/mp4, not a WAV, and
# voice_prosody reads PCM/ADPCM WAV only. Whisper already depends on ffmpeg, so
# decode the clip once here into a mono 8 kHz WAV. The conversion is bounded
# (timeout, and twenty seconds of audio) and lands in a temp file so a long clip
# is not held twice in memory; '' means the caller keeps its transcript and
# writes no prosody. A RIFF WAVE clip is returned untouched.
sub voice_prosody_wav {
	my ($raw) = @_;
	return '' unless defined $raw && length $raw;
	return $raw
		if length($raw) >= 12 && substr($raw, 0, 4) eq 'RIFF' && substr($raw, 8, 4) eq 'WAVE';
	# ffmpeg can refuse a clip and close its stdin before the upload is written;
	# the write must then fail quietly instead of killing this child on SIGPIPE
	# and taking the transcript with it.
	local $SIG{'PIPE'} = 'IGNORE';
	require File::Temp;
	require File::Spec;
	require IPC::Open3;
	require Symbol;
	my ($fh, $tmp) = eval {
		File::Temp::tempfile('jawn-prosody-XXXXXX', TMPDIR => 1, SUFFIX => '.wav', UNLINK => 1);
	};
	return '' unless defined $tmp && length $tmp;
	close $fh;
	my $devnull = File::Spec->devnull();
	open(my $err, '>', $devnull) or return '';
	my ($in, $out);
	my $pid = eval {
		IPC::Open3::open3($in, $out, $err, 'timeout', '10', 'ffmpeg',
			'-nostdin', '-loglevel', 'error', '-y',
			'-i', '-', '-t', '20',
			'-f', 'wav', '-ar', '8000', '-ac', '1', '-acodec', 'pcm_s16le', $tmp);
	};
	return '' unless $pid;
	binmode($in);
	binmode($out);
	eval {
		print {$in} $raw;
		close($in);
		my $sink = do { local $/; <$out> // '' };  # the WAV is in $tmp, not on stdout
		close($out);
		close($err);
		1;
	};
	waitpid($pid, 0);
	return '' unless ($? >> 8) == 0;
	my $wav = eval {
		open(my $rfh, '<', $tmp) or die "cannot read $tmp: $!";
		binmode($rfh);
		my $bytes = do { local $/; <$rfh> // '' };
		close($rfh);
		$bytes;
	};
	return defined $wav ? $wav : '';
}

# The voice's own energy, read from the whole clip the watch sent. This is the
# acoustic half of a feeling: RMS and peak say how loud the person was, the
# zero-crossing rate a rough voicing/tension cue, the seconds how long the turn
# ran, the pitch (F0) and speaking rate how it was said, and the voiced ratio
# how much of the clip carried voice. No valence is claimed here - words decide
# that - so a caller stores these as an arousal hint, never as the feeling
# itself.
#
# Coverage is a whole clip from the watch, the deck, or the Guide's own browser
# microphone. The phone's OEM speech-to-text keyboard path delivers text and no
# audio, so a dictated keyboard turn still carries no prosody: JawnSpeech would
# need EXTRA_GET_AUDIO (or an AudioRecord tap) and an APK release. That is an
# app/vendor limit, not a missing branch here, and this parser does not invent
# audio for it. The Guide's own getUserMedia clip is converted by
# voice_prosody_wav above.
sub voice_prosody {
	my ($raw) = @_;
	my $n = defined $raw ? length $raw : 0;
	return { ok => 0, reason => 'empty' } unless $n >= 44;
	return { ok => 0, reason => 'not wav' }
		unless substr($raw, 0, 4) eq 'RIFF' && substr($raw, 8, 4) eq 'WAVE';
	my ($fmt, $ch, $rate, $bits, $align, $doff, $dlen);
	my $at = 12;
	while ($at + 8 <= $n) {
		my $id = substr($raw, $at, 4);
		my $len = unpack('V', substr($raw, $at + 4, 4));
		if ($id eq 'fmt ' && $at + 24 <= $n) {
			($fmt, $ch, $rate, undef, $align, $bits) = unpack('vvVVvv', substr($raw, $at + 8, 16));
		}
		elsif ($id eq 'data') {
			$doff = $at + 8;
			$dlen = $len;
			last;
		}
		$at += 8 + $len + ($len % 2);
	}
	return { ok => 0, reason => 'no fmt' } unless defined $fmt;
	return { ok => 0, reason => 'no data' } unless defined $doff;
	$ch = 1 unless $ch && $ch > 0;
	$dlen = $n - $doff if !defined $dlen || $doff + $dlen > $n;
	return { ok => 0, reason => 'no samples' } unless $dlen > 0;

	my @samples;
	if ($fmt == 1) {
		my $bytes = int(($bits || 16) / 8);
		$bytes = 1 if $bytes < 1;
		my $frame = $bytes * $ch;
		my $frames = int($dlen / $frame);
		for (my $f = 0; $f < $frames; $f++) {
			my $sum = 0;
			for (my $c = 0; $c < $ch; $c++) {
				my $off = $doff + $f * $frame + $c * $bytes;
				my $v = 0;
				if ($bits == 8) { $v = (ord(substr($raw, $off, 1)) - 128) / 128; }
				elsif ($bits == 24) {
					my $i = unpack('V', substr($raw, $off, 3) . "\0");
					$i -= 16777216 if $i >= 8388608;
					$v = $i / 8388608;
				}
				elsif ($bits == 32) { $v = unpack('l<', substr($raw, $off, 4)) / 2147483648; }
				else { $v = unpack('s<', substr($raw, $off, 2)) / 32768; }
				$sum += $v;
			}
			push @samples, $sum / $ch;
		}
	}
	elsif ($fmt == 0x11 && ($bits || 4) == 4) {
		# IMA ADPCM: each block carries one 4-byte header per channel (a
		# 16-bit predictor, a step index and a reserved byte), then 4-bit
		# samples. Mono is the watch's shape. A stereo block is decoded with
		# its own predictor and step per channel, four bytes at a time per
		# channel, and the two channels are averaged into one envelope.
		my @idx = (-1,-1,-1,-1,2,4,6,8,-1,-1,-1,-1,2,4,6,8);
		my @stp = (
			7,8,9,10,11,12,13,14,16,17,19,21,23,25,28,31,34,37,41,45,50,55,60,66,
			73,80,88,97,107,118,130,143,157,173,190,209,230,253,279,307,337,371,408,
			449,494,544,598,658,724,796,876,963,1060,1166,1282,1411,1552,1707,1878,
			2066,2272,2499,2749,3024,3327,3660,4026,4428,4871,5358,5894,6484,7132,
			7845,8630,9493,10442,11487,12635,13899,15289,16818,18500,20350,22385,
			24623,27086,29794,32767,
		);
		my $next = sub {
			my ($pred, $nib, $stepref) = @_;
			my $step = $stp[$$stepref] // 7;
			my $diff = int($step / 8);
			$diff += $step if $nib & 1;
			$diff += int($step / 2) if $nib & 2;
			$diff += int($step / 4) if $nib & 4;
			$diff = -$diff if $nib & 8;
			$pred += $diff;
			$pred = 32767 if $pred > 32767;
			$pred = -32768 if $pred < -32768;
			$$stepref += $idx[$nib];
			$$stepref = 0 if $$stepref < 0;
			$$stepref = 88 if $$stepref > 88;
			return $pred;
		};
		my $header = 4 * $ch;
		my $ba = ($align && $align >= $header + 1) ? $align : ($dlen + 1);
		my $off = $doff;
		my $end = $doff + $dlen;
		while ($off + $header <= $end) {
			my (@pred, @step);
			for (my $c = 0; $c < $ch; $c++) {
				$pred[$c] = unpack('s<', substr($raw, $off + $c * 4, 2));
				my $s = ord(substr($raw, $off + $c * 4 + 2, 1));
				$step[$c] = $s > 88 ? 0 : $s;
			}
			$off += $header;
			my $block_end = $off + ($ba - $header);
			$block_end = $end if $block_end > $end;
			my $first = 0;
			$first += $pred[$_] for 0 .. $#pred;
			push @samples, $first / $ch / 32768;
			if ($ch == 1) {
				for (my $b = $off; $b < $block_end; $b++) {
					my $byte = ord(substr($raw, $b, 1));
					for my $v ($byte & 0x0f, ($byte >> 4) & 0x0f) {
						$pred[0] = $next->($pred[0], $v, \$step[0]);
						push @samples, $pred[0] / 32768;
					}
				}
			}
			else {
				# Four data bytes are eight samples of one channel, then the
				# same eight for the next channel; average each frame.
				my @held;
				my $c = 0;
				my $in = 0;
				for (my $b = $off; $b < $block_end; $b++) {
					my $byte = ord(substr($raw, $b, 1));
					for my $v ($byte & 0x0f, ($byte >> 4) & 0x0f) {
						$pred[$c] = $next->($pred[$c], $v, \$step[$c]);
						push @{$held[$c]}, $pred[$c] / 32768;
						if (++$in >= 8) {
							$in = 0;
							$c = ($c + 1) % $ch;
							if ($c == 0) {
								for my $i (0 .. 7) {
									my $sum = 0;
									$sum += $held[$_][$i] for 0 .. $ch - 1;
									push @samples, $sum / $ch;
								}
								@held = ();
							}
						}
					}
				}
				if (@held && $held[0]) {
					my $len = scalar @{$held[0]};
					for my $i (0 .. $len - 1) {
						my ($sum, $n) = (0, 0);
						for my $cc (0 .. $ch - 1) {
							next unless $held[$cc] && defined $held[$cc][$i];
							$sum += $held[$cc][$i];
							$n++;
						}
						push @samples, $sum / $n if $n;
					}
				}
			}
			$off = $block_end;
		}
	}
	else {
		return { ok => 0, reason => 'unsupported format' };
	}

	my $count = scalar @samples;
	return { ok => 0, reason => 'no samples' } unless $count;
	my ($sum2, $peak, $zc) = (0, 0, 0);
	for (my $i = 0; $i < $count; $i++) {
		my $s = $samples[$i];
		$sum2 += $s * $s;
		my $a = $s < 0 ? -$s : $s;
		$peak = $a if $a > $peak;
		if ($i && (($samples[$i - 1] < 0 && $s >= 0) || ($samples[$i - 1] >= 0 && $s < 0))) { $zc++; }
	}
	my $rms = sqrt($sum2 / $count);
	my $seconds = ($rate && $rate > 0) ? $count / $rate : 0;

	# Pitch (F0) and speaking rate, read from the same decoded clip so a caller
	# can store them without re-recording. F0 is the median of ~25 ms frames:
	# the first strong autocorrelation peak in the 50-400 Hz band. The speaking
	# rate counts energy-envelope peaks at least 100 ms apart, per second.
	my ($pitch_hz, $rate_hz, $voiced_ratio) = (0, 0, 0);
	if ($rate && $rate > 0 && $count >= 32) {
		my $frame = int($rate * 0.025);
		$frame = 32 if $frame < 32;
		my $lag_min = int($rate / 400);
		$lag_min = 2 if $lag_min < 2;
		my $lag_max = int($rate / 50);
		$lag_max = $frame - 2 if $lag_max > $frame - 2;
		my $voiced_gate = $rms * 0.3;
		$voiced_gate = 0.005 if $voiced_gate < 0.005;
		my @frame_pitch;
		for (my $start = 0; $start + $frame <= $count; $start += $frame) {
			my $mean = 0;
			$mean += $samples[$_] for $start .. $start + $frame - 1;
			$mean /= $frame;
			my $energy = 0;
			for (my $i = $start; $i < $start + $frame; $i++) {
				my $d = $samples[$i] - $mean;
				$energy += $d * $d;
			}
			my $pitch = 0;
			if (sqrt($energy / $frame) >= $voiced_gate && $lag_max > $lag_min) {
				my @corr;
				my $best = 0;
				for (my $lag = $lag_min; $lag <= $lag_max; $lag++) {
					my ($num, $e1, $e2) = (0, 0, 0);
					for (my $i = $start; $i + $lag < $start + $frame; $i++) {
						my $a = $samples[$i] - $mean;
						my $b = $samples[$i + $lag] - $mean;
						$num += $a * $b;
						$e1 += $a * $a;
						$e2 += $b * $b;
					}
					my $den = sqrt($e1 * $e2);
					my $c = $den > 0 ? $num / $den : 0;
					push @corr, [ $lag, $c ];
					$best = $c if $c > $best;
				}
				if ($best >= 0.4) {
					# The first local maximum near the best lag avoids the
					# octave error a bare argmax makes on a clean tone.
					my $pick = 0;
					for (my $i = 1; $i < $#corr; $i++) {
						my $c = $corr[$i][1];
						next unless $c >= 0.4 && $c >= $best * 0.9;
						next unless $c >= $corr[$i - 1][1] && $c >= $corr[$i + 1][1];
						$pick = $corr[$i][0];
						last;
					}
					$pick = $corr[-1][0] unless $pick;
					$pitch = $rate / $pick;
				}
			}
			push @frame_pitch, $pitch;
		}
		my @voiced = sort { $a <=> $b } grep { $_ > 0 } @frame_pitch;
		if (@voiced && @frame_pitch) {
			my $mid = int(@voiced / 2);
			$pitch_hz = (@voiced % 2)
				? $voiced[$mid]
				: ($voiced[$mid - 1] + $voiced[$mid]) / 2;
			$pitch_hz = 400 if $pitch_hz > 400;
			$pitch_hz = 50 if $pitch_hz < 50;
			$voiced_ratio = @voiced / scalar @frame_pitch;
		}

		# Speaking rate: a 10 ms hop energy envelope, its local maxima above
		# 30% of the loudest, at least 100 ms apart.
		my $hop = int($rate * 0.01);
		$hop = 1 if $hop < 1;
		my $win = int($rate * 0.02);
		$win = $hop if $win < $hop;
		my @env;
		for (my $start = 0; $start + $win <= $count; $start += $hop) {
			my $e = 0;
			for (my $i = $start; $i < $start + $win; $i++) {
				$e += $samples[$i] * $samples[$i];
			}
			push @env, sqrt($e / $win);
		}
		if (@env >= 3) {
			my $top = 0;
			foreach my $v (@env) { $top = $v if $v > $top; }
			my $gate = $top * 0.3;
			my $gap = int(0.1 * $rate / $hop + 0.5);
			$gap = 1 if $gap < 1;
			my @peaks;
			for (my $i = 1; $i < $#env; $i++) {
				next unless $env[$i] >= $env[$i - 1] && $env[$i] > $env[$i + 1];
				next unless $env[$i] >= $gate;
				if (@peaks && $i - $peaks[-1] < $gap) {
					$peaks[-1] = $i if $env[$i] > $env[$peaks[-1]];
					next;
				}
				push @peaks, $i;
			}
			my $env_seconds = @env * $hop / $rate;
			$rate_hz = $env_seconds > 0 ? @peaks / $env_seconds : 0;
		}
	}
	return {
		ok => 1, format => $fmt, rate => 0 + ($rate || 0), channels => $ch,
		bits => 0 + ($bits || 0), samples => $count,
		seconds => 0 + sprintf('%.3f', $seconds),
		rms => 0 + sprintf('%.4f', $rms),
		peak => 0 + sprintf('%.4f', $peak),
		zcr => 0 + sprintf('%.4f', $count > 1 ? $zc / ($count - 1) : 0),
		pitch_hz => 0 + sprintf('%.1f', $pitch_hz),
		speaking_rate => 0 + sprintf('%.2f', $rate_hz),
		voiced => 0 + sprintf('%.3f', $voiced_ratio),
	};
}

sub voice_note_store {
	# A spoken clip with no wake word is not a failed command, it is a note: keep
	# the transcript so it turns up in the Notes app, to be sorted out later. This
	# is the whole 'audio that did not match the command word' path - the clip
	# already reached us (over BLE or WiFi), so nothing extra has to be collected.
	#
	# $at is the clip's own time (when the utterance began); the note is stamped
	# there, not at our processing time, so a note sorts where it was said.
	#
	# $device is the watch that recorded a Rec-button memo. When it is given, the
	# device keeps only its newest $VOICE_NOTE_LIMIT memos: the older rows are
	# tombstoned, not erased, so every peer learns they are gone. A note written
	# by hand names no device and is never counted or pruned here.
	my ($text, $at, $device) = @_;
	return unless defined $text;
	my $clean = $text;
	$clean =~ s/\s+/ /g;
	$clean =~ s/^\s+|\s+$//g;
	# whisper annotates non-speech as [BLANK_AUDIO] / (music) / [ Silence ]; with
	# those removed, a clip that actually said nothing is not a note
	my $spoken = $clean;
	$spoken =~ s/[\[\(][^\]\)]*[\]\)]//g;
	$spoken =~ s/\s+/ /g;
	$spoken =~ s/^\s+|\s+$//g;
	return unless length $spoken;
	# a single word, a clipped fragment, or a two-word noise is not a note: the
	# wake word already filters ", the room"; this keeps the rest of the mumbles out.
	my @words = split ' ', $spoken;
	if (scalar @words < 3) {
		$log->info('voice: note dropped (fewer than three words): "' . $clean . '"') if $log;
		return;
	}
	my $now = &subs::rightNow();
	# A plain note row, not an appointment: the Notes app reads this table, and the
	# server_time column rides the generic peer sync so the note still reaches
	# every machine. The device column carries the watch, which is what the memo
	# cap counts.
	my %row = (
		app => 'notes',
		timestamp => $at || $now,
		server_time => $now,
		text => $clean,
		uuid => &subs::random_string_creator(21)
	);
	$row{'device'} = $device if defined $device && length $device;
	# A failed write must not take the worker down with it: the watch is waiting
	# for voice_done, and a note that did not land has to say so in the log.
	my $stored = eval { &subs::db_insert('notes', \%row); 1 };
	unless ($stored) {
		$log->error('voice: note store failed (' . ($@ =~ s/\s+/ /gr) . ')') if $log;
		return;
	}
	&voice_note_prune($device) if defined $device && length $device;
	$log->info('voice: note stored (' . $clean . ')') if $log;
	return $clean;
}

sub voice_note_prune {
	# Keep the newest $VOICE_NOTE_LIMIT memos for one device. The rows are read
	# newest-first the way the app lists them, and everything past the limit is
	# tombstoned through the Notes domain's own delete, so the house and its peers
	# agree the old memos are gone without losing the row a peer may still hold.
	my ($device) = @_;
	return unless defined $device && length $device;
	my $rows = &subs::db_query(
		"select uuid from notes where device = ? and app = 'notes' "
		. "and coalesce(text, '') != '' and coalesce(ost, '') != ? "
		. "order by cast(coalesce(timestamp, '0') as integer) desc, "
		. "cast(coalesce(server_time, '0') as integer) desc",
		$device, &subs::notes_delete_marker()
	) || return;
	my $kept = 0;
	foreach my $row ( @{ $rows->hashes } ) {
		next if ++$kept <= $VOICE_NOTE_LIMIT;
		&subs::notes_tombstone($row->{'uuid'});
	}
	return $kept;
}

sub voice_clip_fresh {
	# One clip, one transcription. The watch streams a clip while it is being spoken
	# and still keeps the file as a fallback, so the same clip can legitimately
	# arrive twice (an ack lost, a link that died mid-stream); a second pass would
	# run the person's command twice. Keyed by the watch's own clip stamp.
	#
	# The claim is a marker file, not process memory: the BLE ingest runs in a
	# forked worker while /watch/voice runs in a request worker, so a map here
	# would see only its own process. O_CREAT|O_EXCL makes the create the race -
	# exactly one process wins it - and a marker older than the same 300 s window
	# the map used is pruned by mtime. The directory sits with the house's other
	# runtime markers under ~/.president, reached through subs::home() so a HOME
	# override lands in the same place whisper-want's marker does.
	my ($chip_id, $ts) = @_;
	return 1 unless $chip_id && $ts;
	my $key = $chip_id . '|' . $ts;
	my $now = time();
	my $dir = &subs::home('~/.president/voice-seen');
	eval { make_path($dir) } unless -d $dir;
	if (-d $dir && opendir(my $dh, $dir)) {
		# A marker past the window is no longer a duplicate: forget it, as the
		# in-memory sweep did.
		foreach my $name (readdir $dh) {
			next if $name eq '.' || $name eq '..';
			my $path = $dir . '/' . $name;
			my $mtime = (stat($path))[9] || 0;
			unlink $path if $now - $mtime > 300;
		}
		closedir $dh;
		my $file = $dir . '/' . &subs::path_name($key) . '.seen';
		my $fh;
		if (sysopen($fh, $file, O_CREAT | O_EXCL | O_WRONLY, 0600)) {
			close($fh);
			return 1;
		}
		if ($!{EEXIST}) {
			$log->info('voice: clip ' . $key . ' already handled; ignoring the duplicate');
			return 0;
		}
		# A marker that cannot be written (a read-only home, a full disk) must not
		# drop the clip: fall back to this process's map and say why.
		$log->error('voice: could not claim clip ' . $key . ' (' . $! . '); using memory');
	}
	delete $gb::voice_seen->{$_} for grep { $now - $gb::voice_seen->{$_} > 300 } keys %{ $gb::voice_seen || {} };
	if ($gb::voice_seen->{$key}) {
		$log->info('voice: clip ' . $key . ' already handled; ignoring the duplicate');
		return 0;
	}
	$gb::voice_seen->{$key} = $now;
	return 1;
}

sub voice_stream_chunk {
	# One chunk of the WiFi upload stream (the watch POSTs a clip while it is still
	# recording). Chunks are appended to a per-session file under
	# ~/.president/voice-stream, so a prefork watch worker can take the next chunk
	# on any process; the last chunk reads the assembly back, wraps it in the same
	# 60-byte IMA ADPCM WAV header the whole-clip path carries (adpcm_wav_wrap) and
	# hands it to the caller. Bounded on purpose: one chunk is at most 512 KB, one
	# session at most 4 MB, and a session abandoned mid-stream is swept after two
	# minutes so a dead watch cannot fill the home.
	#
	# Returns { status => 'ok', ... } for a chunk, { status => 'complete', wav =>
	# $bytes, ... } for the last one, and a non-'ok' status the route can turn into
	# a 4xx (so the watch keeps the whole-clip fallback) for anything unusable.
	# Chunks must run seq 0, 1, 2, ... with no gap or repeat ('bad_seq'): a
	# holed assembly would otherwise be wrapped and ingested as a whole clip.
	my ($chunk, $meta) = @_;
	$meta ||= {};
	my $chip = defined $meta->{'chip_id'} ? $meta->{'chip_id'} : '';
	my $ts   = defined $meta->{'ts'} ? $meta->{'ts'} : '';
	my $session = defined $meta->{'session'} ? $meta->{'session'} : '';
	my $seq  = defined $meta->{'seq'} ? (0 + $meta->{'seq'}) : 0;
	my $last = $meta->{'last'} ? 1 : 0;
	$chunk = '' unless defined $chunk;
	return { status => 'bad_session' } unless $session =~ /\A[A-Za-z0-9_.-]{1,64}\z/ && length $chip && $ts =~ /\A\d{1,20}\z/;
	my $rate = (defined $meta->{'rate'} && $meta->{'rate'} =~ /\A(?:8000|16000|22050|32000|44100|48000)\z/)
		? 0 + $meta->{'rate'} : 8000;
	return { status => 'too_large' } if length($chunk) > 512 * 1024;
	my $dir = &subs::home('~/.president/voice-stream');
	eval { make_path($dir) } unless -d $dir;
	return { status => 'no_dir' } unless -d $dir;
	my $base = &subs::path_name($chip . '|' . $ts . '|' . $session);
	my $part = $dir . '/' . $base . '.part';
	my $meta_path = $dir . '/' . $base . '.meta';
	if (opendir(my $dh, $dir)) {
		my $now = time;
		foreach my $name (readdir $dh) {
			next if $name eq '.' || $name eq '..';
			my $path = $dir . '/' . $name;
			unlink $path if $now - ((stat($path))[9] || 0) > 120;
		}
		closedir $dh;
	}
	my $opened = 0;
	if ($seq == 0) {
		# A second seq 0 for a session that already holds chunks is a repeat,
		# not a fresh start: truncating and restarting here would silently
		# drop the earlier chunks and assemble the tail as a whole clip.
		# Refuse it (the route answers 400, so the watch keeps its whole-file
		# fallback) and drop the poisoned session with it.
		my $existing = (-f $part && -f $meta_path)
			? eval { decode_json(read_file($meta_path)) } : undef;
		if ($existing && ($existing->{'chunks'} || 0) > 0) {
			unlink $part;
			unlink $meta_path;
			return { status => 'bad_seq', bytes => ($existing->{'bytes'} || 0) };
		}
		write_file($part, { binmode => ':raw' }, '');
		write_file($meta_path, encode_json({
			rate => $rate,
			voice => ($meta->{'voice'} // ''),
			chip_id => $chip,
			ts => $ts,
			t_arrival => ($meta->{'t_arrival'} || &subs::rightNow()),
			bytes => 0,
			chunks => 0,
		}));
		$opened = 1;
	}
	return { status => 'no_session' } unless -f $part;
	my $info = eval { decode_json(read_file($meta_path)) } || {};
	my $have = -s $part || 0;
	# Chunks must arrive in the order their seq numbers name: the meta's chunk
	# count is the next expected seq (seq 0 was chunks 0 -> 1 on acceptance).
	# A gap or a repeat appended blindly would assemble a holed/duplicated
	# clip that reads as whole, so refuse it - the 400 keeps the watch's
	# whole-file fallback alive - and drop the session.
	my $expected = $opened ? 0 : (0 + ($info->{'chunks'} || 0));
	if ($seq != $expected) {
		unlink $part;
		unlink $meta_path;
		return { status => 'bad_seq', bytes => $have };
	}
	if ($have + length($chunk) > 4 * 1024 * 1024) {
		# The session is over the cap: drop it now instead of holding the bytes
		# until the idle sweep, and answer 4xx so the watch falls back to the file.
		unlink $part;
		unlink $meta_path;
		return { status => 'too_large', bytes => $have };
	}
	if (length $chunk) {
		open(my $fh, '>>', $part) or return { status => 'write_failed' };
		binmode($fh);
		print {$fh} $chunk;
		close($fh);
		$have += length $chunk;
	}
	$info->{'bytes'} = $have;
	$info->{'chunks'} = (0 + ($info->{'chunks'} || 0)) + 1;
	$info->{'rate'} = $rate if $seq == 0;
	eval { write_file($meta_path, encode_json($info)) };
	my $result = {
		status => 'ok',
		bytes => $have,
		chunks => $info->{'chunks'},
		seq => $seq,
		last => $last,
		rate => ($info->{'rate'} || 8000),
		voice => ($info->{'voice'} // ''),
		t_arrival => ($info->{'t_arrival'} || &subs::rightNow()),
	};
	return $result unless $last;
	my $data = eval { read_file($part, binmode => ':raw') } // '';
	unlink $part;
	unlink $meta_path;
	return { status => 'empty', bytes => length($data) } unless length($data) > 100;
	# A firmware that sends whole WAV chunks instead of raw blocks is not wrapped
	# twice; anything else is the raw IMA ADPCM the watch's encoder emits.
	my $wav = (substr($data, 0, 4) eq 'RIFF') ? $data : &subs::adpcm_wav_wrap($data, $result->{'rate'});
	return {
		status => 'complete',
		wav => $wav,
		bytes => length($data),
		rate => $result->{'rate'},
		voice => $result->{'voice'},
		t_arrival => $result->{'t_arrival'},
		chunks => $result->{'chunks'},
	};
}

sub adpcm_wav_wrap {
	# The 60-byte header the watch's voice_compress_clip writes around these same
	# blocks, rebuilt here because a streamed clip arrives without it: IMA ADPCM,
	# mono, 1024-byte blocks of 2041 samples. ffmpeg reads it natively, so the
	# streamed and whole-clip paths meet at the very same file. The rate is the
	# clip's capture rate - 16 kHz when WiFi carried it, 8 kHz otherwise - and an
	# absent rate means 8 kHz, so an older watch's stream stays byte-identical.
	# The block layout is rate-independent; only this header follows the rate.
	my ($data, $rate) = @_;
	$rate = 8000 unless $rate;
	my ($block, $spb) = (1024, 2041);
	my $blocks = int(length($data) / $block);
	my $samples = $blocks * $spb;
	my $abps = int($rate * $block / $spb);
	my $head = 'RIFF' . pack('V', 52 + length($data)) . 'WAVE'
		. 'fmt ' . pack('V', 20) . pack('v', 0x11) . pack('v', 1)
		. pack('V', $rate) . pack('V', $abps) . pack('v', $block) . pack('v', 4)
		. pack('v', 2) . pack('v', $spb)
		. 'fact' . pack('V', 4) . pack('V', $samples)
		. 'data' . pack('V', length($data));
	return $head . $data;
}

sub voice_clip_ack {
	# The clip was transcribed and filed, so the watch no longer needs its local
	# copy: tell it over the bridge to drop the file (/voice.wav). Keyed by the
	# clip's own timestamp so an ack that arrives after the watch has started a
	# new capture cannot delete the newer clip.
	my ($meta) = @_;
	return unless $meta && $meta->{'chip_id'};
	&subs::bluetooth_sender_async({
		intent => 'com.jawn.president.bt.connect',
		chip_id => $meta->{'chip_id'},
		edt => $meta->{'edt'} || 'watch',
		# echo the watch's own clock (seconds), which voice_ingest parks in ts_watch
		# while ts carries the normalized ms everything else reads
		message => { type => 'voice_done', ts => (0 + ($meta->{'ts_watch'} || $meta->{'ts'} || 0)) }
	});
}

sub guide_set_message {
	# Set a message to the Guide: a transcript the house heard addressed to it (a
	# wake-word capture, or a clip that opened with the phrase) is put into the
	# Guide's chat, so the spoken message is there to read and the Guide answers it
	# in the conversation - alongside the spoken answer voice_brain sends back to
	# the device. The Guide's window may not be open; the push is a no-op then.
	# A plain command ('start email test') never comes through here: that is a
	# movement, not a message for the Guide.
	my ($text, $meta) = @_;
	return unless defined $text && length $text;
	&Websocket::send('tab', {
		console => &Websocket::console_command('helpChatIngest', $text),
	});
	return 1;
}

sub json_from_model {
	# A model's reply parsed as JSON. A model call hands back Perl characters
	# (already UTF-8 decoded), but Mojo::JSON::decode_json wants UTF-8 bytes: one
	# em dash or curly apostrophe makes the decode die, and callers that wrap it
	# in eval read that as "nothing". Encode to bytes first; fall back to a
	# braced substring when the model wrapped the object in prose.
	my ($out) = @_;
	return undef unless defined $out && length $out;
	my $decode = sub {
		my ($s) = @_;
		return undef unless defined $s && length $s;
		my $bytes = $s;
		utf8::encode($bytes) if utf8::is_utf8($bytes);
		return eval { decode_json $bytes };
	};
	my $parsed = $decode->($out);
	$parsed = $decode->($1) if !$parsed && $out =~ /(\{.*\})/s;
	# The greedy span above still fails when the model appends an example after
	# its one object: the span covers both braces and decodes neither. The house
	# promise is one JSON object, so scan for the first top-level balanced object
	# - braces inside strings and their escapes do not count - and read that. An
	# object that never closes is genuinely truncated and stays unread.
	if (!$parsed) {
		my $first_balanced = sub {
			my ($s) = @_;
			return undef unless defined $s && length $s;
			my ($start, $depth, $in_string, $escaped) = (undef, 0, 0, 0);
			for (my $i = 0; $i < length $s; $i++) {
				my $ch = substr($s, $i, 1);
				if ($in_string) {
					if ($escaped) { $escaped = 0 }
					elsif ($ch eq '\\') { $escaped = 1 }
					elsif ($ch eq '"') { $in_string = 0 }
					next;
				}
				if ($ch eq '"' && defined $start) { $in_string = 1; next }
				if ($ch eq '{') {
					if (defined $start) { $depth++ }
					else { $start = $i; $depth = 1 }
					next;
				}
				next unless defined $start;
				if ($ch eq '}') {
					$depth--;
					next if $depth > 0;
					my $candidate = substr($s, $start, $i - $start + 1);
					$start = undef;
					my $candidate_parsed = $decode->($candidate);
					return $candidate_parsed if $candidate_parsed;
				}
			}
			return undef;
		};
		$parsed = $first_balanced->($out);
	}
	# A model that answers with a single-quoted object is not JSON, but a
	# conversational action still names the words to say. Pull them out rather
	# than showing the object to the person.
	if (!$parsed && $out =~ /['"]action['"]\s*:\s*['"](say|ask|done)['"]/) {
		my $verb = $1;
		my $text = '';
		if ($out =~ /['"]text['"]\s*:\s*(['"])(.*)\1\s*[,}]/s) {
			$text = $2;
			$text =~ s/\\n/\n/g;
			$text =~ s/\\t/\t/g;
			$text =~ s/\\(['"\\])/$1/g;
		}
		$parsed = { action => $verb };
		$parsed->{'text'} = $text if length $text;
	}
	return $parsed;
}

sub voice_confirmation_kind {
	# Which answer an utterance is to a question the Guide just asked: 'yes',
	# 'no', or '' for something else. Matching is on whole words after the
	# transcript is lowercased and its punctuation turned into spaces, so "yes"
	# does not match "yesterday" while "Yes." and "don't." still read plainly.
	my ($text) = @_;
	$text = '' unless defined $text;
	$text = lc $text;
	$text =~ s/\x{2018}|\x{2019}/'/g;
	$text =~ s/[^\p{L}\p{N}'\s]+/ /g;
	$text =~ s/\s+/ /g;
	$text =~ s/^\s+|\s+$//g;
	return '' unless length $text;
	my $padded = ' ' . $text . ' ';
	my @yes = ('yes', 'yeah', 'yep', 'sure', 'ok', 'okay',
		'do it', 'go ahead', 'please do', 'confirm');
	my @no = ('no', 'nope', 'cancel', "don't", 'do not', 'stop');
	return 'yes' if grep { $padded =~ / \Q$_\E / } @yes;
	return 'no' if grep { $padded =~ / \Q$_\E / } @no;
	return '';
}

# ---- the last spoken reply ------------------------------------------------
# A voice turn is a run of clips with no screen to scroll back, so "read that
# again" has to repeat the words the house just spoke. The store is keyed by the
# speaker (the watch's chip, or this machine's device when there is none), lives
# machine-locally under ~/.president/voice-last, and is written by every spoken
# reply. Repeating is read-only: it never reaches the app actions, so a write is
# never run twice.
sub _voice_reply_key($meta) {
	my $chip = (defined $meta && ref $meta eq 'HASH') ? ($meta->{'chip_id'} // '') : '';
	my $key = length $chip ? 'chip_' . $chip : '';
	unless (length $key) {
		my $dev = $subs::request_device_uuid // $subs::device // '';
		$key = length $dev ? 'dev_' . $dev : 'local';
	}
	$key =~ s/[^A-Za-z0-9_.-]+/_/g;
	return substr($key, 0, 80);
}

sub _voice_reply_file($meta) {
	my $dir = &subs::home('~/.president/voice-last');
	mkdir $dir unless -d $dir;
	return $dir . '/' . _voice_reply_key($meta);
}

sub voice_last_reply_store($meta, $speech) {
	return 0 unless defined $speech && length $speech;
	my $file = eval { _voice_reply_file($meta) } or return 0;
	my $tmp = $file . '.tmp.' . $$;
	open(my $fh, '>', $tmp) or return 0;
	print $fh $speech;
	close $fh;
	unless (rename $tmp, $file) { unlink $tmp; return 0; }
	return 1;
}

sub voice_last_reply_take($meta) {
	my $file = eval { _voice_reply_file($meta) } or return '';
	return '' unless -e $file;
	open(my $fh, '<', $file) or return '';
	local $/;
	my $speech = <$fh>;
	close $fh;
	return defined $speech ? $speech : '';
}

sub voice_repeat_requested($text) {
	my $s = lc(defined $text ? $text : '');
	$s =~ s/\x{2018}|\x{2019}/'/g;
	$s =~ s/[^\p{L}\p{N}'\s]+/ /g;
	$s =~ s/\s+/ /g;
	$s =~ s/^\s+|\s+$//g;
	return 1 if $s =~ /\b(?:read|say|repeat|tell)\s+(?:that|it)\s+again\b/;
	return 1 if $s =~ /\brepeat\s+(?:that|it)\b/;
	return 1 if $s =~ /\bwhat\s+did\s+you\s+say\b/;
	return 1 if $s =~ /\bwhat\s+was\s+that\b/;
	return 0;
}

# ---- voice controls --------------------------------------------------------
# What a spoken turn may do is a per-device decision, stored on the device's
# operator_door row like its listening mode and audio replies. The level says
# how far a turn may go; the type switches say which families of action it may
# reach. Both are read on every turn, so a change in embedded takes effect at
# once without a restart or a push to the device.
#
# A missing setting means the old behaviour - every type on and the full level -
# so upgrading a house does not narrow an existing device on its own.
our %VOICE_ACTION_GROUP = (
	email => 'comms', chat => 'comms', phone => 'comms', pen => 'comms',
	music => 'media', studio => 'media', marker => 'media', gallery => 'media',
	camera => 'media', scan => 'media',
	house => 'house', clothesline => 'house', sound => 'house', stage => 'house', notifications => 'house',
	embedded => 'system', power => 'system', network => 'system', security => 'system',
	packages => 'system', configure => 'system', folders => 'system', ide => 'system',
	process_monitor => 'system', agents => 'system', remote => 'system',
	games => 'apps',
);

our %VOICE_VERB_GROUP = (
	say => 'always', ask => 'always', done => 'always', handoff => 'always', help => 'always', app => 'always',
	program => 'always',
	find => 'records', lookup => 'records', weather => 'records', history => 'records',
	person => 'records', place => 'records', note => 'records', task => 'records',
	measure => 'records', agenda => 'records', recall => 'records', travel => 'records',
	media => 'records', money => 'records', records => 'records', data => 'records', brief => 'records', inventory_query => 'records', warehouse_query => 'records', budget_query => 'records', accounting_query => 'records', market_query => 'records', email_query => 'records', gallery_query => 'records', news_query => 'records', store_query => 'records', office_query => 'records', music_query => 'records', people_query => 'records', travel_query => 'records', appointments_query => 'records', studio_query => 'records', synth_query => 'records', phone_query => 'records', chat_query => 'records', embedded_query => 'records', folders_query => 'records', network_query => 'records', health_query => 'records', security_query => 'records', stage_query => 'records', sound_query => 'records', notifications_query => 'records', ide_query => 'records', power_query => 'records', clock_query => 'records',
	capabilities => 'records', translate => 'records', translate_languages => 'records',
	workspace_query => 'records',
	create => 'records', remind => 'records', update => 'records', delete => 'records',
	undo => 'records', promote => 'records', discard => 'records', stop => 'records',
	alias => 'records', unalias => 'records', schedule => 'records',
	open_app => 'apps', close_app => 'apps', open_gallery => 'apps', open_url => 'apps',
	show_place => 'apps', page => 'apps', translate_page => 'apps', browser => 'apps',
	close_windows => 'apps', window => 'apps', video => 'media',
	play_music => 'media',
	remote => 'remote', generate => 'generate',
	request_tool => 'system', learn => 'system',
	screen_context => 'records', accessibility_action => 'system',
	# The phone's own sensors as the house keeps them: a read, in the house group
	# so the House voice controls gate it like the other house reads.
	house_environment => 'house',
	# A remembered rule is a house write, like the other system settings; the
	# device's Voice controls keep it behind the full level.
	remember_rule => 'system', forget_rule => 'system',
	# The Guide cast's own reads (lib/JawnOS/Domain/CastTools.pm).
	jawn_house => 'records', froggoli_quick => 'records', shrobbes_stores => 'records',
	pillow_rest => 'records', president_record => 'records', sun_day => 'records',
	strawbeery_kitchen => 'records', leonard_wander => 'records', appetite_wants => 'records',
	alien_outside => 'records', canary_alerts => 'records', squirrelly_lost => 'records',
	madam_quiet => 'records', doctor_check => 'records', scarapy_route => 'records',
	lilys_boyfriend_company => 'records', disoriented_cat_gentle => 'records',
);

our %VOICE_READ_VERB = map { $_ => 1 } qw(
	find lookup weather history person place note task measure agenda recall
	travel media money records data brief capabilities translate translate_languages inventory_query warehouse_query budget_query accounting_query market_query email_query gallery_query news_query store_query office_query music_query people_query travel_query appointments_query studio_query synth_query phone_query chat_query embedded_query folders_query network_query health_query security_query sound_query notifications_query stage_query ide_query power_query clock_query workspace_query
	jawn_house froggoli_quick shrobbes_stores pillow_rest president_record sun_day strawbeery_kitchen
	leonard_wander appetite_wants alien_outside canary_alerts squirrelly_lost madam_quiet
	doctor_check scarapy_route lilys_boyfriend_company disoriented_cat_gentle
	house_environment
	screen_context
);

sub voice_type_allowed($controls, $type) {
	return 1 unless ref $controls eq 'HASH';
	my $types = $controls->{'types'};
	return 1 unless ref $types eq 'HASH';
	my $v = $types->{$type};
	return (defined $v && !$v) ? 0 : 1;
}

sub voice_controls_for($edt, $chip_id) {
	$edt = 'watch' unless defined $edt && length $edt;
	$chip_id = '' unless defined $chip_id;
	my $raw = eval { &subs::embedded_operator_door($edt, $chip_id) } || '';
	my $od = eval { decode_json $raw } || {};
	my $specs = ref $od->{'__specs'} eq 'HASH' ? $od->{'__specs'} : {};
	my $level = lc($specs->{'voice_level'} // '');
	$level = 'full' unless $level =~ /^(?:answers|act|full)$/;
	my %types;
	foreach my $type (qw(records apps media comms house system generate remote)) {
		my $v = $specs->{'voice_type_' . $type};
		$types{$type} = (defined $v && $v =~ /^(?:off|0|no|false)$/i) ? 0 : 1;
	}
	return { level => $level, types => \%types };
}

sub voice_action_group($entry) {
	my $app = ref $entry eq 'HASH' ? ($entry->{'app'} // '') : '';
	return $VOICE_ACTION_GROUP{$app} // 'records';
}

sub voice_action_allowed($controls, $entry) {
	return 1 unless ref $controls eq 'HASH';
	return 1 unless ref $entry eq 'HASH';
	my $level = $controls->{'level'} // 'full';
	my $group = &voice_action_group($entry);
	my $kind = (($entry->{'kind'} // 'read') eq 'write') ? 'write' : 'read';
	return 0 unless &voice_type_allowed($controls, $group);
	return 0 if $level eq 'answers' && $kind eq 'write';
	return 0 if $level eq 'act' && $kind eq 'write'
		&& ($group eq 'system' || $group eq 'remote' || $group eq 'generate');
	return 1;
}

sub voice_verb_group($name) {
	return $VOICE_VERB_GROUP{$name} // 'system';
}

sub voice_verb_allowed($controls, $name) {
	return 1 unless ref $controls eq 'HASH';
	my $level = $controls->{'level'} // 'full';
	my $group = &voice_verb_group($name);
	return 1 if $group eq 'always';
	return 0 unless &voice_type_allowed($controls, $group);
	return 0 if ($group eq 'system' || $group eq 'remote' || $group eq 'generate') && $level ne 'full';
	return 0 if $level eq 'answers' && !$VOICE_READ_VERB{$name};
	return 1;
}

# ---- voice conversation memory ---------------------------------------------
# A spoken turn used to be one-shot. The conversation is now a short window,
# keyed to the speaker, so a follow-up can say "and tomorrow?" or answer the
# Guide's own question. The row lives in the machine-local cache and is never
# synced; the durable record of what was said is guide_turn, written by
# voice_brain after the answer. Five minutes of quiet starts a new conversation.
sub voice_conversation_for($meta, $opts = undef) {
	$meta ||= {};
	$opts ||= {};
	my $given = $meta->{'conversation'} // '';
	return $given if length $given && !$opts->{'force_new'};
	# A voice match names a person across a person's devices: the watch and the
	# phone then share one thread. A turn with no match keeps its device key.
	my $person_uuid = (ref $meta->{'speaker'} eq 'HASH')
		? ($meta->{'speaker'}{'person_uuid'} // '') : '';
	my $speaker = (defined $person_uuid && !ref $person_uuid && length $person_uuid)
		? ('person:' . $person_uuid)
		: ($meta->{'chip_id'} // '') ne ''
		? ('chip:' . $meta->{'chip_id'})
		: (($meta->{'edt'} // '') ne '' ? ('edt:' . $meta->{'edt'}) : 'voice');
	my $key = substr(md5_sum('voice_conversation|' . $speaker), 0, 24);
	my $now = &subs::rightNow();
	my $ttl = 300000;
	my $row = eval { &subs::cache_get({ app => '__president', context => 'voice_conversation', subcontext => $key }) };
	my $conversation;
	if (!$opts->{'force_new'} && ref $row eq 'HASH'
		&& ($row->{'conversation'} // '') ne ''
		&& $now - ($row->{'at'} // 0) < $ttl) {
		$conversation = $row->{'conversation'};
	}
	else {
		$conversation = &subs::random_string_creator(20);
	}
	eval {
		&subs::cache_set({ app => '__president', context => 'voice_conversation', subcontext => $key, warranty => '-15m' },
			{ conversation => $conversation, at => $now });
	};
	return $conversation;
}

# A spoken follow-up is keyed to the speaker, not the five-minute conversation:
# the question must survive the conversation key rotating under it, and only the
# pending itself expires (ten minutes, in Guide memory). The key is stable for
# the person when a voice match named one, else for the device.
sub _voice_feel_key($meta) {
	$meta ||= {};
	my $person_uuid = (ref $meta->{'speaker'} eq 'HASH')
		? ($meta->{'speaker'}{'person_uuid'} // '') : '';
	my $speaker = (defined $person_uuid && !ref $person_uuid && length $person_uuid)
		? ('person:' . $person_uuid)
		: ($meta->{'chip_id'} // '') ne ''
		? ('chip:' . $meta->{'chip_id'})
		: (($meta->{'edt'} // '') ne '' ? ('edt:' . $meta->{'edt'}) : 'voice');
	return 'voice_feel:' . substr(md5_sum('voice_feel|' . $speaker), 0, 24);
}

# A spoken feeling goes through the Health window's parser, not only the model's
# guess at the words: the same split and the same one short follow-up. A pending
# answer is handled before the model, so it can land even after the five-minute
# conversation key rotated. A neutral turn never reaches the parser. When the
# parser is missing or fails, undef lets the turn continue to the model and its
# existing direct health/feel write; nothing here asks twice. The Health window's
# `health/guide_feel` switch is not read (see health_voice_feel_turn); the spoken
# read has its own `health/voice_feel` switch, and off the turn goes straight to
# the model and its direct health/feel write, which still records what the person
# asked for. The house padlock already refused a locked clip in voice_ingest.
sub _voice_feel_turn($text, $meta) {
	$meta ||= {};
	return undef unless defined $text && length $text;
	# The automatic read is the Health window's `health/voice_feel` switch. Off,
	# this returns before a stored follow-up is taken and before any parser or
	# rule read, and the turn falls through to the model: an explicit "record
	# that I feel X" is a direct health/feel write and still lands.
	return undef unless &subs::health_voice_feel_on();
	# A money write is a different deterministic intent, planned later in the
	# voice turn; let it run rather than reading "I paid ... for a headache" as
	# a feeling.
	return undef if eval { &help::ledger_write_intent($text) };
	my $key = &subs::_voice_feel_key($meta);
	my $pending = eval { &subs::guide_memory_pending_feel_take($key) };
	return undef unless ref $pending eq 'HASH' || &subs::_guide_feel_words($text);
	my $r = eval { &subs::health_voice_feel_turn({
		question => $text,
		conversation => ($meta->{'conversation'} // $key),
		surface => 'voice',
		pending => $pending,
		write => {
			prosody => $meta->{'prosody'},
			prosody_source => ($meta->{'prosody_source'} // 'recording'),
		},
	}) };
	return undef unless ref $r eq 'HASH';
	return undef if ($r->{'skipped'} // '') eq 'parser';
	if ($r->{'ask'}) {
		my $ask = $r->{'ask'};
		eval { &subs::guide_memory_pending_feel_set($key, $r->{'pending'}) }
			if ref $r->{'pending'} eq 'HASH';
		return { handled => 1, said => $ask, ask => $ask };
	}
	my $feelings = ref $r->{'feelings'} eq 'ARRAY' ? $r->{'feelings'} : [];
	# A parser read that named nothing is not a feeling turn: let the model
	# answer the words it can read ("I feel like playing music").
	return undef unless @{$feelings};
	return { handled => 1,
		said => 'Recording ' . join(' and ', map { &subs::format_name($_) } @{$feelings}) . '.',
		feelings => $feelings };
}

sub _voice_conversation_clip($text, $cap) {
	return '' unless defined $text && length $text;
	my $s = "$text";
	$s =~ s/[\x00-\x1f\x7f]+/ /g;
	$s =~ s/\s+/ /g;
	$s =~ s/^\s+|\s+$//g;
	$s = substr($s, 0, $cap) if length($s) > $cap;
	return $s;
}

sub voice_conversation_prompt($conversation, $text) {
	return '' unless defined $conversation && length $conversation;
	my $rows = eval { &subs::guide_turn_recent({ conversation => $conversation, limit => 6 }) } || [];
	$rows = [] unless ref $rows eq 'ARRAY';
	my $memory = eval { &subs::guide_memory_load($conversation) };
	return '' unless ref $memory eq 'HASH';
	# A first turn has neither history nor a focus, so it carries no block.
	return '' unless @{$rows} || $memory->{'focus'} || length($memory->{'summary'} // '');
	my $now = &subs::rightNow();
	# guide_turn_recent is newest first; the memory window is oldest to newest.
	my $recent = &subs::memory_window([ reverse @{$rows} ], 6);
	my $recalled = eval {
		&subs::guide_memory_recall($conversation, $text,
			{ now => $now, exclude_recent => 6, limit => 3,
				exclude_uuids => [ map { $_->{'uuid'} } @{$rows} ] })
	} || [];
	my $block = eval {
		&subs::memory_prompt_block($memory, $recent, $recalled,
			{ now => $now, omit_final_guard => 1 })
	};
	return '' unless defined $block && length $block;
	return "\nCONVERSATION MEMORY (current focus, last action and recent turns; the current request is the USER line after this block):\n"
		. $block . "\n";
}

sub voice_lessons_prompt($scope, $text) {
	my $topic = ref $scope eq 'HASH' ? ($scope->{'id'} // '') : '';
	my $app = ref $scope eq 'HASH' ? ($scope->{'app'} // '') : '';
	my $lessons = eval { &subs::guide_turn_lessons({ topic => $topic, keywords => $text, limit => 3 }) } || '';
	my $hint = eval { &subs::guide_turn_action_hint({ question => $text, topic => $topic, window_app => $app }) } || '';
	my $out = '';
	$out .= "\n" . $lessons if length $lessons;
	$out .= "\n" . $hint if length $hint;
	return $out;
}

our $VOICE_TURN_LEDGER_OK;
sub _voice_turn_ledger_ok {
	return 1 if $VOICE_TURN_LEDGER_OK;
	# A test database without the guide_turn table must not turn a spoken answer
	# into a failed insert (db_insert would log it, and the log itself writes a
	# setting). A plain read is silent when the table is missing; a miss is not
	# cached, so a database that is seeded later starts recording on its next turn.
	$VOICE_TURN_LEDGER_OK = 1 if eval { &subs::db_query('select 1 from guide_turn limit 1') };
	return $VOICE_TURN_LEDGER_OK ? 1 : 0;
}

# The voice turn's view of the Guide's short answer cache. A spoken read is the
# same read the screen asked: it uses the same cache row, the same key shape (the
# surface is 'voice', and the key still binds the person, the device and the
# resolved conversation) and the same 30-second expiry. The caller checks only a
# turn that would otherwise reach the model, after every deterministic intent, so
# a held write, a funnel answer and a ledger plan never look here. A hit is the
# whole turn; a miss leaves `_answer_cache_checked` on the meta so the ledger row
# says the cache was consulted - the audit's known denominator then includes the
# voice surface instead of the screen alone.
sub voice_answer_cache_check {
	my ($text, $meta, $window_app, $person) = @_;
	$meta ||= {};
	return undef unless defined $text && !ref $text && length $text;
	my $conversation = defined $meta->{'conversation'} && !ref $meta->{'conversation'}
		? "$meta->{'conversation'}" : '';
	my $device = eval { &subs::device_setter() } || '';
	my $key = eval {
		&Manager::_guide_answer_key($text, 'voice', $window_app // '', $device,
			(defined $person && !ref $person) ? "$person" : '', $conversation)
	} || '';
	return undef unless length $key;
	my $subcontext = eval { &Manager::_guide_answer_subcontext($key) } || '';
	return undef unless length $subcontext;
	$meta->{'_answer_cache_checked'} = 1;
	$meta->{'_answer_cache_subcontext'} = $subcontext;
	$meta->{'_answer_cache_question'} = $text;
	# A caller may hand back the same meta for another turn; a stale hit must
	# never make a fresh miss read as one.
	delete $meta->{'_answer_cache_hit'};
	my $row = eval { &subs::cache_get({
		app => '__president', context => 'guide_answer', subcontext => $subcontext,
	}) };
	my $now = eval { &subs::rightNow() };
	return undef unless ref $row eq 'HASH'
		&& defined $row->{'answer'} && !ref $row->{'answer'} && length $row->{'answer'}
		&& defined $row->{'expires'} && !ref $row->{'expires'} && "$row->{'expires'}" =~ /^\d+$/
		&& defined $now && (0 + $row->{'expires'}) > $now;
	$meta->{'_answer_cache_hit'} = 1;
	return "$row->{'answer'}";
}

# Keep a terminal read's answer for the next spoken repeat. Same rule as the
# screen's verb route: only a successful terminal read lands here, and the entry
# expires after the Guide's own short TTL.
sub voice_answer_cache_store {
	my ($meta, $answer) = @_;
	$meta ||= {};
	return 0 unless length($meta->{'_answer_cache_subcontext'} // '');
	return 0 unless defined $answer && !ref $answer && length $answer;
	my $ttl = eval { &Manager::_guide_answer_ttl_ms() } || 30_000;
	my $now = eval { &subs::rightNow() } || 0;
	return eval {
		&subs::cache_set({
			app => '__president', context => 'guide_answer',
			subcontext => $meta->{'_answer_cache_subcontext'},
		}, {
			answer => "$answer",
			question => ($meta->{'_answer_cache_question'} // ''),
			expires => $now + $ttl,
		});
		1;
	} ? 1 : 0;
}

# A failed read must not leave the answer a previous success stored behind.
sub voice_answer_cache_forget {
	my ($meta) = @_;
	$meta ||= {};
	return 0 unless length($meta->{'_answer_cache_subcontext'} // '');
	return eval {
		&subs::cache_delete({
			app => '__president', context => 'guide_answer',
			subcontext => $meta->{'_answer_cache_subcontext'},
		});
		1;
	} ? 1 : 0;
}

# A successful write moved the house, so every cached read answer is stale. The
# 30s expiry would retire them anyway; this drops them at once, exactly as the
# screen's verb route does.
sub voice_answer_cache_drop {
	return eval {
		&subs::cache_delete({ app => '__president', context => 'guide_answer' });
		1;
	} ? 1 : 0;
}

sub voice_brain {
	# The spoken turn is wrapped so every handled answer lands in the Guide's
	# turn ledger (guide_turn): the conversation then carries history, the
	# lessons loop learns from an action that worked, and the guide_audit sees
	# voice beside the screen. The inner turn is the old voice_brain body.
	my ($text, $meta) = @_;
	$meta ||= {};
	return undef unless defined $text && length $text;
	# A new spoken command settles every pending second look at an earlier
	# action, so its delayed retry cannot fight what the person just asked.
	eval { &Manager::guide_command_mark('') };
	my $started = &subs::rightNow();
	$meta->{'conversation'} = &subs::voice_conversation_for($meta);
	$meta->{'voice_controls'} = eval { &subs::voice_controls_for($meta->{'edt'} || 'watch', $meta->{'chip_id'} || '') }
		|| { level => 'full', types => {} };
	my $result = &_voice_brain_turn($text, $meta);
	# The spoken and returned reply both stop at the same short bound, so a
	# deterministic list or a long answer cannot be read back as an inventory.
	if (ref $result eq 'HASH' && $result->{'handled'}) {
		foreach my $key (qw(said observation)) {
			$result->{$key} = &subs::guide_reply_trim($result->{$key})
				if defined $result->{$key} && !ref $result->{$key};
		}
	}
	my $volatile = (ref $result eq 'HASH'
		&& ($result->{'volatile'}
			|| (ref $result->{'app_action'} eq 'HASH' && $result->{'app_action'}{'volatile'}))) ? 1 : 0;
	# The private-unlock core (GuidePrivate.pm): a private answer (flagged
	# needs_fingerprint/ephemeral by its module, or a private verb/kind this
	# layer can name) never reaches the answer cache or the ledger. Locked:
	# start the 30s episode and the padlock prompt (honest two-step spoken:
	# the locked speech already named the fingerprint; the prompt follows
	# it, and the next turn after unlocking proceeds with the pending
	# question in ephemeral context). Unlocked: ephemeral context only.
	my $priv_needs = 0;
	my $priv_eph = 0;
	if (ref $result eq 'HASH' && $result->{'handled'}) {
		my $app_action = ref $result->{'app_action'} eq 'HASH' ? $result->{'app_action'} : {};
		my $private_turn = (!$volatile
			&& ($result->{'needs_fingerprint'} || $app_action->{'needs_fingerprint'}
				|| $result->{'ephemeral'} || $app_action->{'ephemeral'}
				|| ($result->{'kind'} // '') eq 'folders'
				|| eval { &subs::guide_private_verb($result->{'action'} // '') })) ? 1 : 0;
		if ($private_turn) {
			my $vdevice = $meta->{'chip_id'} // '';
			$vdevice = eval { &subs::device_setter() } unless defined $vdevice && !ref $vdevice && "$vdevice" =~ /^[A-Za-z0-9]{8,64}$/;
			my $vopen = eval { &subs::guide_private_open($vdevice) } ? 1 : 0;
			if (!$vopen) {
				$priv_needs = 1;
				my $episode = eval {
					&subs::guide_private_unlock_begin({
						device => $vdevice,
						conversation => $meta->{'conversation'} // '',
						question => $text,
					})
				};
				eval { &Manager::guide_private_unlock_prompt(undef, $vdevice, '') };
				$result->{'needs_fingerprint'} = 1;
				$result->{'private_unlock'} = { episode => ($episode->{'episode'} // ''), deadline => ($episode->{'deadline'} // 0) };
			}
			else {
				$priv_eph = 1;
				eval {
					&subs::guide_private_ephemeral_store({
						device => $vdevice,
						conversation => $meta->{'conversation'} // '',
						question => $text,
						answer => ($result->{'said'} // $result->{'observation'} // ''),
						action => $result->{'action'} // '',
						surface => 'voice',
					});
				};
				$result->{'ephemeral'} = 1;
			}
		}
	}
	# Keep the shared answer cache honest after the turn: a successful write
	# drops every cached read answer (the house moved), a failed read drops the
	# entry it was checking, and a terminal read keeps its answer for the next
	# spoken repeat. This runs whether or not the ledger table exists, because the
	# cache is a separate store.
	if (ref $result eq 'HASH' && $result->{'handled'} && !$priv_needs && !$priv_eph && !$volatile) {
		my $cache_answer = $result->{'said'} // $result->{'observation'} // '';
		my $cache_action = $result->{'action'} // '';
		my $wrote = 0;
		$wrote = 1 if ref $result->{'app_action'} eq 'HASH' && $result->{'app_action'}{'ok'}
			&& (($result->{'app_action'}{'kind'} // 'read') eq 'write');
		$wrote = 1 if $result->{'saved'} || $result->{'resumed'};
		$wrote = 1 if ($cache_action eq 'undo' || $cache_action eq 'stop') && !$result->{'error'};
		if ($wrote) {
			&subs::voice_answer_cache_drop();
		}
		elsif ($meta->{'_answer_cache_checked'}) {
			if ($result->{'error'}) {
				&subs::voice_answer_cache_forget($meta);
			}
			elsif (&subs::guide_terminal_read($cache_action) && length $cache_answer) {
				&subs::voice_answer_cache_store($meta, $cache_answer);
			}
		}
	}
	if (ref $result eq 'HASH' && $result->{'handled'} && !$priv_needs && !$priv_eph && !$volatile && &_voice_turn_ledger_ok()) {
		my $answer = $result->{'said'} // $result->{'observation'} // '';
		my $action = $result->{'action'} // '';
		my $ok = 0;
		$ok = 1 if ref $result->{'app_action'} eq 'HASH' && $result->{'app_action'}->{'ok'}
			&& (($result->{'app_action'}->{'kind'} // 'read') eq 'write');
		$ok = 1 if $result->{'saved'} || $result->{'resumed'};
		$ok = 1 if $action eq 'undo' || $action eq 'stop';
		# A plain read is recorded for the conversation and the audit, but it is
		# not marked good automatically: a weather answer that worked today would
		# otherwise be taught as a fact tomorrow. The lessons loop learns from
		# actions that landed and from the thumbs a person gives on the screen.
		my $app_action = ref $result->{'app_action'} eq 'HASH' ? $result->{'app_action'} : {};
		my $app = $app_action->{'app'} // '';
		# The executor's own result refines LAST ACTION: the uuid of the thing it
		# made and the honest outcome (a staged proposal is not a plain run).
		my $result_uuid;
		my $outcome;
		if (($app_action->{'confirm'} // 0) && !($app_action->{'ok'} // 0)) {
			$result_uuid = $app_action->{'staged'};
			$outcome = 'staged';
		}
		elsif (%$app_action) {
			$result_uuid = $app_action->{'uuid'};
			$result_uuid = $app_action->{'data'}{'uuid'}
				if (!defined $result_uuid || !length $result_uuid)
				&& ref $app_action->{'data'} eq 'HASH';
			$outcome = $app_action->{'ok'}
				? (defined $app_action->{'verified'}
					? ($app_action->{'verified'} ? 'verified' : 'unverified')
					: 'ran')
				: 'failed';
		}
		elsif (ref $result->{'data'} eq 'HASH' && length($result->{'data'}{'outcome'} // '')) {
			$outcome = $result->{'data'}{'outcome'};
		}
		elsif ($ok) {
			# No app result (undo/stop): keep the ledger's own word.
			$outcome = 'worked';
		}
		# The speaker the paired device belongs to; only the person id is kept. A
		# voice match, when one was taken, is the person for this turn instead.
		my $person = (ref $meta->{'speaker'} eq 'HASH' && ($meta->{'speaker'}{'person_uuid'} // '') ne '')
			? eval { &subs::db_select('people', undef, { uuid => $meta->{'speaker'}{'person_uuid'}, status => 'active' })->hash }
			: eval { &subs::person_for_device($meta->{'chip_id'}) };
		my $person_uuid = (ref $person eq 'HASH'
			&& defined $person->{'uuid'} && !ref $person->{'uuid'} && length $person->{'uuid'})
			? $person->{'uuid'} : undef;
		eval {
			&subs::guide_turn_open({
				surface => 'voice',
				path => 'voice_brain',
				device => ($meta->{'chip_id'} || $meta->{'edt'} || 'voice'),
				person => $person_uuid,
				conversation => $meta->{'conversation'},
				topic => $meta->{'topic'},
				window_app => $meta->{'scope_app'},
				question => $text,
				answer => $answer,
				action => $action,
				action_app => $app,
				action_ok => ($ok ? 1 : undef),
				verdict => ($ok ? 1 : undef),
				action_result_uuid => $result_uuid,
				outcome => $outcome,
				model => $meta->{'voice_model'},
				# Only a turn that actually looked at the shared answer cache
				# says hit or miss; a deterministic funnel, a held write or a
				# greeting leaves the column empty and stays out of the rate.
				cache_hit => $meta->{'_answer_cache_checked'}
					? ($meta->{'_answer_cache_hit'} ? 1 : 0) : undef,
				latency_ms => &subs::rightNow() - $started,
				rescue => ($meta->{'_choice_rescue'} ? 'choice' : undef),
				error => $result->{'error'},
			});
		};
		eval { &subs::guide_turn_prune() } if int(rand(25)) == 0;
	}
	# The evidence-only semantic shadow for the voice surface. The answer has
	# already been spoken, so this can change neither the words nor the
	# action; a private, ephemeral or volatile turn never reaches it, and the
	# helper writes only its own path=semantic_shadow row.
	if (!$volatile && !$priv_needs && !$priv_eph) {
		my $shadow_c = eval { &subs::controller_builder() };
		eval { &subs::guide_semantic_shadow($text, {
			surface => 'voice', controller => $shadow_c,
			device => ($meta->{'chip_id'} || $meta->{'edt'} || ''),
			conversation => $meta->{'conversation'},
			person => (ref $meta->{'speaker'} eq 'HASH' ? $meta->{'speaker'}{'person_uuid'} : undef),
		}) };
	}
	return $result;
}

# Whether a spoken turn is about the body or the week: a health, feeling, rest
# or energy word. Only such a turn may read the Health projection, so a general
# command never carries a private health fact into the prompt. Whole-word
# matched, because "rest" must not fire on "interest".
sub _voice_health_interest {
	my ($text) = @_;
	return 0 unless defined $text && length $text;
	my $words = lc "$text";
	return $words =~ /\b(?:health|feel\w*|tired|exhaust\w*|rest|mood|energy|sleep\w*|pain\w*|hurt\w*|sore\w*|stress\w*|anxious|anxiety|low|flat)\b/ ? 1 : 0;
}

# Whether a spoken turn is only a greeting (or the wake words alone): the voice
# may then speak first with the Handbook's Today hint. Whole-turn matched, not a
# word inside it, so "hi, play music" is still a command and "play music" never
# carries a health fact. The wake word "hey jawn" counts as a greeting by itself.
sub _voice_health_greeting {
	my ($text) = @_;
	return 0 unless defined $text && length $text;
	my $words = lc "$text";
	$words =~ s/^\s+//;
	$words =~ s/\s+$//;
	$words =~ s/[.!?,;:]+$//;
	return 0 unless length $words;
	return $words =~ /\A(?:hi|hello|hey|hey jawn|good morning|good afternoon|good evening|morning|afternoon|evening)\z/ ? 1 : 0;
}

# The projection surface a spoken turn reads. A watch turn is the same brain but
# a smaller screen, so it reads the wrist form (the compact count); any other
# spoken turn reads the voice form. The fact list is identical either way.
sub _voice_health_surface {
	my ($meta) = @_;
	$meta ||= {};
	return 'wrist' if (defined $meta->{'chip_id'} && length $meta->{'chip_id'})
		|| (defined $meta->{'edt'} && $meta->{'edt'} eq 'watch');
	return 'voice';
}

# "New topic", "start over" and a bare "forget that" end the thread on purpose.
# The whole line is matched, as the screens match it: "forget that rule" is a
# request about a rule and "start over with the music" is a media command, and
# neither may rotate the conversation. An utterance that carries a reset phrase
# plus a question is left to the guide, which can read the question.
sub _voice_new_conversation_asked {
	my ($text) = @_;
	return 0 unless defined $text && length $text;
	my $said = lc $text;
	$said =~ s/[\x{2018}\x{2019}]/'/g;
	$said =~ s/[^a-z0-9' ]+/ /g;
	$said =~ s/\s+/ /g;
	$said =~ s/\A\s+|\s+\z//g;
	return 0 unless length $said;
	return $said =~ /\A(?:(?:ok|okay|alright|hey jawn|jawn) )?(?:(?:let'?s|lets) )?(?:new (?:topic|conversation|thread)|start (?:over|fresh|again)|fresh (?:start|conversation)|forget (?:that|this|it))(?: (?:please|now))?\z/ ? 1 : 0;
}

# A spoken money write is the Accounting action with its account and category
# already filled, so it does not depend on the model choosing an action whose
# two required values are not in the sentence. The plan itself is tested beside
# the Guide's; this wrapper keeps the voice call site one expression.
sub voice_ledger_plan($text, $opts = undef) {
	return undef unless defined $text && length $text;
	return undef unless eval { &help::ledger_write_intent($text) };
	my $plan = eval { &help::ledger_intent_plan($text, $opts) };
	my $action = ref $plan eq 'HASH' ? ($plan->{'action'} // '') : '';
	return ($action eq 'app' || $action eq 'ask') ? $plan : undef;
}

sub _voice_brain_turn {
	# The voice assistant's brain: an utterance addressed to us that is not a
	# plain start/stop command goes to the guide's action vocabulary, so a spoken
	# request can act (make an appointment, play something), answer aloud, or ask
	# back. The guide's own model reads it; the verbs offered are only the ones a
	# voice turn can carry out (there is no screen and no follow-up turn).
	#
	#   $text  the transcript. For a wake-word capture the phrase was already
	#          consumed on the watch; for a VAD capture it opens with the phrase.
	#   $meta  { edt, chip_id, ts, voice } - ts is when the utterance began (the
	#          wake word), voice is the capture mode ('vad' or a wake phrase).
	#
	# Return a hashref { handled => 1, ... } to claim the utterance: the caller
	# then acks the clip and stops. Return undef and the caller files it as a
	# note. Must keep the database handle it was given: no forking here beyond
	# say_it's own child, which touches no database.
	my ($text, $meta) = @_;
	$meta ||= {};
	$meta->{'_choice_rescue'} = 0;
	return undef unless defined $text && length $text;
	# The device's voice controls (Embedded -> Voice controls). The wrapper sets
	# this from the operator door; a direct caller with no policy keeps the old
	# full behaviour.
	my $controls = ref $meta->{'voice_controls'} eq 'HASH' ? $meta->{'voice_controls'} : { level => 'full', types => {} };
	# A reply to a watch-addressed utterance lands on the watch (text on screen,
	# the spoken answer over its speaker); any other utterance speaks locally.
	# The local say_it path honours the associate's response-type switches: its
	# action confirmations stay silent unless Actions is ticked. The watch keeps
	# its own audio-replies control.
	my $reply_kind = 'answer';
	my $reply = sub {
		my ($speech, $kind) = @_;
		$speech = &subs::guide_reply_trim($speech);
		return unless defined $speech && length $speech;
		$kind = $reply_kind unless defined $kind && length $kind;
		if ($speech =~ /^(?:I could not|I cannot|I do not know a machine called)\b/i) {
			$kind = 'error';
		}
		elsif ($speech =~ /\b(?:Say yes to (?:confirm|save|apply)|is still waiting for your yes)\b/i) {
			$kind = 'question';
		}
		# Keep the words for "read that again", keyed to the speaker. A failed
		# store must never stop the reply.
		eval { &subs::voice_last_reply_store($meta, $speech) };
		# The question and the answer also land on the screen the person last
		# touched; a display failure must never stop the spoken reply.
		eval { &subs::voice_card_show($text, $speech) };
		# A typed deck turn answers in its own HTTP reply, so the caller can put
		# the words in the Pen room instead of speaking them on the device. The
		# card and the repeat store above still happen, so the same answer is
		# visible and can be asked for again.
		if (ref $meta->{'reply_sink'} eq 'CODE') {
			eval { $meta->{'reply_sink'}->($speech) };
			return;
		}
		if (($meta->{'chip_id'} || '') ne '') {
			return if &subs::guide_speech_muted();
			&subs::watch_reply($meta, $speech);
		}
		else {
			return unless &subs::guide_speech_allowed($kind);
			&subs::say_it($speech);
		}
	};
	# "Read that again" repeats the last reply for this speaker. It is read-only
	# and sits before the pending write and the model, so it can never re-run a
	# write. With no stored reply the Guide keeps the turn.
	if (voice_repeat_requested($text)) {
		my $speech = &subs::voice_last_reply_take($meta);
		return undef unless length $speech;
		$reply->($speech);
		$log->info('voice: brain repeated the last reply');
		return { handled => 1, action => 'repeat', said => $speech };
	}
	# A reminder's standalone Clock alarm now carries the moment it is for, so a
	# later day sets it too; nothing here recomputes the day.
	# A write proposed on an earlier turn rides on the next utterance from the
	# watch that heard it - and only that watch. A spoken "yes" runs it now; "no"
	# drops it; anything else drops it too, so an unrelated answer cannot confirm
	# a proposal the person has moved on from. The take removes the row either
	# way; this is the only path that confirms a voice write.
	{
		$reply_kind = 'action';
		my $pending = eval { &Manager::app_action_pending_take({ chip_id => ($meta->{'chip_id'} // '') }) };
		if (ref $pending eq 'HASH') {
			my $answer = &subs::voice_confirmation_kind($text);
			# A staged appointment is held the same way an app write is: the
			# wrist's "yes" promotes it, "no" discards it, and anything else
			# drops the proposal.
			if (($pending->{'kind'} // '') eq 'promote') {
				if ($answer eq 'yes') {
					my $r = eval { &Manager::guide_promote_staged(&subs::controller_builder(), $pending->{'uuid'}) } || {};
					# A reminder's held row also carries the Clock alarm, now with the
					# moment it is for, so it is set for any day once the appointment it
					# belongs to is saved.
					my $alarm = (!$r->{'error'} && ref $pending->{'alarm'} eq 'HASH')
						? $pending->{'alarm'} : undef;
					if ($alarm) {
						eval { &Manager::app_action_execute(&subs::controller_builder(), {
							action => 'app', app => 'clock', do => 'alarm',
							params => $alarm,
						}, {
							voice => 1, resume => 1,
							chip_id => ($meta->{'chip_id'} // ''),
						}) };
					}
					my $speech = $r->{'error'}
						? ('I could not save it: ' . $r->{'error'} . '.')
						: ('Saved ' . ($pending->{'label'} || 'the appointment') . '.');
					$reply->($speech);
					$log->info('voice: brain promoted a staged appointment "' . $speech . '"');
					my $out = { handled => 1, action => 'promote', saved => 1, said => $speech };
					$out->{'alarm'} = $alarm if $alarm;
					return $out;
				}
				if ($answer eq 'no') {
					eval { &subs::db_update('staged_appointments', { status => 'discarded' }, { uuid => $pending->{'uuid'} }) };
					my $speech = 'Okay, I left it unsaved.';
					$reply->($speech);
					$log->info('voice: brain discarded a staged appointment (no)');
					return { handled => 1, action => 'promote', dropped => 1, said => $speech };
				}
				$log->info('voice: brain dropped a staged appointment (not an answer)');
			}
			elsif (($pending->{'kind'} // '') eq 'verb') {
				if ($answer eq 'yes') {
					my %act = %{ $pending->{'args'} || {} };
					$act{'action'} = $pending->{'action'};
					my $r = eval { &Manager::guide_verb_execute(&subs::controller_builder(), \%act, {
						voice => 1, resume => 1, voice_controls => $controls,
						chip_id => ($meta->{'chip_id'} // ''),
					}) };
					my $speech = ref $r eq 'HASH'
						? ($r->{'speech'} || $r->{'error'} || '')
						: (defined $r && !ref $r ? $r : '');
					if (length $speech) {
						$reply->($speech);
						$log->info('voice: brain resumed the held learned verb "' . $speech . '"');
						my $ok = !(ref $r eq 'HASH' && !$r->{'ok'}) && $speech !~ /^That control is turned off/;
						return { handled => 1, action => ($pending->{'action'} // 'verb'), said => $speech,
							($ok ? (resumed => 1) : (dropped => 1)) };
					}
					return undef;
				}
				if ($answer eq 'no') {
					my $speech = 'Okay, I did not do it.';
					$reply->($speech);
					$log->info('voice: brain dropped the held learned verb (no)');
					return { handled => 1, action => ($pending->{'action'} // 'verb'), said => $speech, dropped => 1 };
				}
				$log->info('voice: brain dropped the held learned verb (not an answer)');
			}
			elsif (($pending->{'kind'} // '') eq 'program') {
				if ($answer eq 'yes') {
					my $r = eval { &Manager::guide_verb_execute(&subs::controller_builder(), {
						action => 'program', steps => $pending->{'steps'},
					}, {
						voice => 1, resume => 1, voice_controls => $controls,
						chip_id => ($meta->{'chip_id'} // ''),
						($pending->{'definition'} ? (definition => 1) : ()),
					}) };
					my $speech = ref $r eq 'HASH'
						? ($r->{'speech'} || $r->{'error'} || '')
						: (defined $r && !ref $r ? $r : '');
					if (length $speech) {
						$reply->($speech);
						$log->info('voice: brain resumed the held program "' . $speech . '"');
						my $ok = !(ref $r eq 'HASH' && !$r->{'ok'});
						return { handled => 1, action => 'program', said => $speech,
							($ok ? (resumed => 1) : (dropped => 1)) };
					}
					return undef;
				}
				if ($answer eq 'no') {
					my $speech = 'Okay, I did not do it.';
					$reply->($speech);
					$log->info('voice: brain dropped the held program (no)');
					return { handled => 1, action => 'program', said => $speech, dropped => 1 };
				}
				$log->info('voice: brain dropped the held program (not an answer)');
			}
			elsif (($pending->{'kind'} // '') eq 'ledger_draft') {
				# The watch asked which account and held the partial write. The
				# next utterance may name it; anything else is not an answer and
				# the normal turn reads it (the take already dropped the draft).
				my $filled = eval { &help::ledger_draft_answer($pending, $text) };
				if (ref $filled eq 'HASH' && ($filled->{'action'} // '') eq 'app') {
					my $r = eval { &Manager::app_action_execute(&subs::controller_builder(), $filled, {
						voice => 1, voice_controls => $controls,
						chip_id => ($meta->{'chip_id'} // ''), scope_app => '',
					}) } || {};
					my $speech = $r->{'speech'} || $r->{'error'} || '';
					if (length $speech) {
						$reply->($speech);
						$log->info('voice: brain completed the ledger draft "' . $speech . '"');
						return { handled => 1, action => 'app', said => $speech, app_action => $r, resumed => 1 };
					}
					return undef;
				}
				if (ref $filled eq 'HASH') {
					my $ask = $filled->{'text'} || 'Which account should I record that in?';
					eval { &Manager::app_action_pending_store({ chip_id => ($meta->{'chip_id'} // '') }, $filled) };
					$reply->($ask);
					$log->info('voice: brain asked again which ledger account');
					return { handled => 1, action => 'ask', said => $ask };
				}
				$log->info('voice: brain dropped the ledger draft (not an answer)');
			}
			elsif ($answer eq 'yes' && ($pending->{'app'} // '') ne '') {
				my $r = eval { &Manager::app_action_execute(&subs::controller_builder(), {
					action => 'app', app => $pending->{'app'}, do => $pending->{'do'},
					params => ($pending->{'params'} || {}),
				}, {
					voice => 1, resume => 1,
					chip_id => ($meta->{'chip_id'} // ''),
					scope_app => ($pending->{'scope_app'} // ''),
				}) } || {};
				my $speech = $r->{'speech'} || $r->{'error'} || '';
				if (length $speech) {
					$reply->($speech);
					$log->info('voice: brain resumed the held app write "' . $speech . '"');
					return { handled => 1, action => 'app', said => $speech,
						app_action => $r, resumed => 1 };
				}
				return undef;
			}
			elsif ($answer eq 'no') {
				my $speech = 'Okay, I did not do it.';
				$reply->($speech);
				$log->info('voice: brain dropped the held app write (no)');
				return { handled => 1, action => 'app', said => $speech, dropped => 1 };
			}
			else {
				$log->info('voice: brain dropped the held write (not an answer)');
			}
		}
		$reply_kind = 'answer';
	}
	# A conversation can be ended on purpose. "new topic", "start over" and
	# "forget that" rotate the speaker's conversation key; the turn itself is
	# recorded under the new conversation, so the next thing said is a fresh
	# start. The whole line must be the reset, so "forget that rule" still
	# reaches the rule action.
	if (&subs::_voice_new_conversation_asked($text)) {
		$meta->{'conversation'} = &subs::voice_conversation_for($meta, { force_new => 1 });
		my $speech = 'Okay, a fresh conversation.';
		$reply->($speech);
		$log->info('voice: brain started a fresh conversation');
		return { handled => 1, action => 'new_conversation', said => $speech };
	}
	# What did I just ask is read from the same ledger the prompt uses, so it
	# answers before any model is configured. "Read that again" is the answer;
	# this is the question.
	if ($text =~ /\b(?:what\s+did\s+i\s+(?:just\s+)?ask|what\s+was\s+my\s+last\s+question|repeat\s+(?:the|my)\s+question)\b/i) {
		my $rows = eval { &subs::guide_turn_recent({ conversation => ($meta->{'conversation'} // ''), limit => 4 }) } || [];
		my ($last) = grep { ref $_ eq 'HASH' && (($_->{'question'} // '') ne '') && (($_->{'question'} // '') !~ /what\s+did\s+i\s+(?:just\s+)?ask/i) } @{$rows};
		my $speech;
		if ($last) {
			my $q = $last->{'question'} // '';
			$q =~ s/\s+/ /g;
			$q = substr($q, 0, 200) if length $q > 200;
			$speech = 'You asked: ' . $q . '.';
		}
		else {
			$speech = 'I do not have an earlier question in this conversation.';
		}
		$reply->($speech);
		$log->info('voice: brain repeated the last question');
		return { handled => 1, action => 'last_question', said => $speech };
	}
	# A few data questions need no model at all. Weather is the first: the
	# answer is read from the same forecast the Weather app shows, so a spoken
	# "what's the weather" is fast even before a Guide model is configured.
	my $funnel_on = &subs::voice_funnel_enabled();
	my $fast_answer = ($funnel_on && &subs::voice_type_allowed($controls, 'records'))
		? eval { &subs::voice_funnel_fast($text, $meta) } : undef;
	if ($fast_answer && $fast_answer->{'handled'}) {
		# A fast answer may carry an ordered list to play as well as words to
		# say (the next episode). The Music window owns the queue; hand it over
		# before speaking, and a failed push must not swallow the reply.
		my $play = $fast_answer->{'play'};
		if (ref $play eq 'ARRAY' && @{$play}) {
			eval {
				&Websocket::send('server', {
					console => &Websocket::console_command('musicToggle', $play, 1),
				});
			};
		}
		my $speech = $fast_answer->{'speech'} || '';
		if (length $speech) {
			$reply->($speech);
			$log->info('voice: funnel ' . ($fast_answer->{'kind'} // 'fast') . ' "' . $speech . '"');
			return { handled => 1, action => 'funnel', kind => ($fast_answer->{'kind'} // 'fast'), said => $speech,
				($fast_answer->{'ephemeral'} ? (ephemeral => 1) : ()),
				($fast_answer->{'needs_fingerprint'} ? (needs_fingerprint => 1) : ()) };
		}
	}
	# "What can I say?" is a command list, not a question for the Guide. It is
	# built from the help registry and this turn's own scope, so it answers even
	# when no model is configured and never calls one. The phrase map is the
	# spoken vocabulary, not the internal tool names.
	my $can_say = sub {
		my %phrase = (
			weather => 'ask about the weather',
			agenda => "ask what's on your calendar",
			measure => 'ask about your weight, steps or sleep',
			where_when => 'ask where you were at a time',
			find => 'search your records by name',
			person => 'ask about a person you know',
			place => 'ask where you have been',
			note => 'read your notes',
			task => 'read your tasks',
			create => 'make an appointment',
			remind => 'set a reminder',
			update => 'move an appointment',
			delete => 'cancel an appointment',
			undo => 'undo a change',
			play_music => 'play music or video',
			open_app => 'open an app',
			close_app => 'close a window',
			close_windows => 'close a window or every window',
			window => 'move or resize a window',
			video => 'make the video full screen',
			remember_rule => 'remember a rule for your words',
			forget_rule => 'forget a rule',
			remote => 'tell another machine what to do',
			generate => 'make an image, a sound or a video',
			show_place => 'show a place on the map',
			open_gallery => 'show your photos',
			translate => 'translate words into another language',
			translate_languages => 'list the languages I can translate',
			lookup => 'read a value from your records',
		);
		my $sc = eval { &subs::voice_funnel_scope($text) };
		my $verbs;
		if ($sc && $sc->{'ok'} && ref $sc->{'verbs'} eq 'HASH') {
			$verbs = $sc->{'verbs'};
		} else {
			my $live = eval { &help::live_verb_names('voice') } || {};
			$verbs = { %{$live}, map { $_ => 1 } keys %phrase };
		}
		$verbs = { map { $_ => 1 } grep { &subs::voice_verb_allowed($controls, $_) } keys %{$verbs} }
			if ref $controls eq 'HASH';
		my @order = qw/
			weather agenda task note measure where_when find place person
			create remind update delete undo play_music open_app
			show_place open_gallery translate translate_languages lookup
			remember_rule forget_rule remote generate close_app close_windows window video
		/;
		my @say = map { $phrase{$_} } grep { $verbs->{$_} && $phrase{$_} } @order;
		return 'Ask me about your records, the weather, your calendar, your notes and tasks, or tell me to open an app, play something, show a place on the map, or translate words.' unless @say;
		my $cap = ($sc && $sc->{'ok'}) ? 5 : 7;
		@say = @say[0 .. ($#say > $cap - 1 ? $cap - 1 : $#say)] if @say > $cap;
		my $intro = ($sc && $sc->{'ok'} && ($sc->{'title'} // '') ne '')
			? ('For ' . $sc->{'title'} . ', try: ')
			: 'Try: ';
		return $intro . join('; ', @say) . '.';
	};
	my $voice_flat = lc $text;
	$voice_flat =~ s/\x{2018}|\x{2019}/'/g;
	$voice_flat =~ s/[^\p{L}\p{N}'\s]+/ /g;
	$voice_flat =~ s/\s+/ /g;
	$voice_flat =~ s/^\s+|\s+$//g;
	if ($voice_flat =~ /\bwhat can (?:i|you) (?:say|ask|do)\b/
		|| $voice_flat =~ /\bwhat (?:commands|can i ask)\b/
		|| $voice_flat =~ /\b(?:list|show) (?:the |your )?commands\b/
		|| $voice_flat =~ /\bwhat are (?:the|my) (?:voice )?commands\b/) {
		my $speech = $can_say->();
		$reply->($speech);
		$log->info('voice: brain what-can-i-say "' . $speech . '"');
		return { handled => 1, action => 'help', said => $speech };
	}
	# The home address is one saved setting, not a record search. Answer it here
	# from that setting so the common question never depends on a model choosing
	# the lookup verb from an unscoped turn.
	if ($voice_flat =~ /\b(?:my|home)\s+(?:home\s+)?address\b/
		|| $voice_flat =~ /\bwhere\s+(?:do|does)\s+i\s+live\b/) {
		if (!&subs::voice_verb_allowed($controls, 'lookup')) {
			my $speech = 'That control is turned off for this device\'s voice.';
			$reply->($speech);
			return { handled => 1, action => 'refused', said => $speech };
		}
		my $obs = eval { &Manager::remote_command_execute(&subs::controller_builder(), {
			action => 'lookup', query => 'address',
		}) };
		if (defined $obs && length $obs) {
			$reply->($obs);
			$log->info('voice: brain address "' . $obs . '"');
			return { handled => 1, action => 'lookup', observation => $obs };
		}
	}
	# A rule stated in words is a write to the shared rule list, not a model
	# guess: read it with the same planner the Guide panel uses and save it here,
	# so a spoken "when I say X, do Y" lands even with no model configured. The
	# device's Voice controls still decide whether this device may write rules.
	if (&subs::voice_verb_allowed($controls, 'remember_rule')) {
		my $rule_intent = eval { &help::_rule_intent_plan($text) };
		if (ref $rule_intent eq 'HASH' && ($rule_intent->{'action'} // '') eq 'remember_rule') {
			my $r = &subs::guide_rule_remember(
				$rule_intent->{'match'}, $rule_intent->{'rule'},
				$rule_intent->{'app'}, $rule_intent->{'when'},
			);
			my $speech = (ref $r eq 'HASH' && defined $r->{'text'}) ? $r->{'text'} : '';
			if (length $speech) {
				$reply->($speech);
				$log->info('voice: brain remembered a rule "' . $speech . '"');
				return { handled => 1, action => 'remember_rule', said => $speech,
					((ref $r eq 'HASH' && $r->{'ok'}) ? (saved => 1) : (dropped => 1)) };
			}
		}
	}
	# A spoken feeling is read with the Health window's own parser before the
	# model, so a vague description gets the same one short follow-up the Guide
	# window asks and the answer is written with source `voice`. The turn's words
	# must pass the Guide's cheap word gate (or answer a stored follow-up); a
	# neutral turn never reaches the parser. The pending question is keyed to the
	# speaker, not the five-minute conversation, and expires on Guide memory's own
	# clock. The Health window's `health/guide_feel` switch is not consulted: it
	# governs the Guide window's read. The automatic read has its own
	# `health/voice_feel` switch, read inside _voice_feel_turn; off, this returns
	# undef at once and the turn reaches the model and the direct health/feel
	# intercept below, so an explicit "record that I feel X" still writes. The
	# house padlock is upstream in voice_ingest, so a locked house never gets this
	# far.
	my $feel_turn = eval { &subs::_voice_feel_turn($text, $meta) };
	if (ref $feel_turn eq 'HASH' && $feel_turn->{'handled'}) {
		my $speech = $feel_turn->{'said'} // '';
		$reply->($speech) if length $speech;
		$log->info('voice: brain feel "' . $speech . '"');
		return { handled => 1, action => 'feel', said => $speech, feeling => $feel_turn };
	}
	# A clear ledger write becomes the Accounting action here, with its account
	# and category filled, before the model is asked and even with no model
	# configured. The action branch below runs it through the same executor (and
	# the same confirmation rule) as a model-chosen app action. With more than one
	# account and none named, ask which it is and hold the draft for this watch's
	# next utterance.
	my $ledger_plan = &voice_ledger_plan($text, { ask_missing => 1 });
	if (ref $ledger_plan eq 'HASH' && ($ledger_plan->{'action'} // '') eq 'ask') {
		my $draft = ref $ledger_plan->{'draft'} eq 'HASH' ? { %{ $ledger_plan->{'draft'} } } : undef;
		my $ask = $ledger_plan->{'text'} || 'Which account should I record that in?';
		if ($draft) {
			$draft->{'kind'} = 'ledger_draft';
			$draft->{'text'} = $ask;
			eval { &Manager::app_action_pending_store({ chip_id => ($meta->{'chip_id'} // '') }, $draft) };
		}
		$reply->($ask);
		$log->info('voice: brain asked which ledger account');
		return { handled => 1, action => 'ask', said => $ask };
	}
	# The panel and the voice share one deterministic intent chain: a request the
	# typed Guide can settle without a model (a music transport, an app write, a
	# start, a quick reply) must not be left to the spoken model or the desktop's
	# panel fallback. The device's Voice controls are still the only ceiling.
	my $det_plan;
	my $det_source = '';
	unless (ref $ledger_plan eq 'HASH') {
		eval { require './perl/help.pl' } unless defined &help::guide_intent_plan;
		my $conv = $meta->{'conversation'} // '';
		my $mute_plan = eval { &help::speech_mute_plan($text) };
		if (ref $mute_plan eq 'HASH' && defined $mute_plan->{'mute'}) {
			my $mute_on = $mute_plan->{'mute'} ? 1 : 0;
			&subs::guide_speech_mute_set($mute_on);
			my $speech = $mute_on
				? 'Okay. I will not speak my replies until you ask me to speak again.'
				: 'Okay. I will speak my replies again.';
			$reply->($speech, 'answer');
			$log->info('voice: brain speech mute ' . ($mute_on ? 'on' : 'off'));
			return { handled => 1, action => 'speech_mute', muted => $mute_on, said => $speech };
		}
		my $wake_plan = eval { &help::wake_word_plan($text) };
		if (ref $wake_plan eq 'HASH' && defined $wake_plan->{'mode'}) {
			my $wmode = $wake_plan->{'mode'};
			my $wake = eval {
				require JawnOS::Domain::Voice;
				$wmode eq 'off'
					? JawnOS::Domain::Voice::voice_control('disable', {})
					: JawnOS::Domain::Voice::voice_control('enable', { mode => $wmode })
			} || {};
			my $wok = $wake->{'ok'} ? 1 : 0;
			my $speech = $wok
				? ($wmode eq 'vad' ? 'Okay. I am listening for any speech without the wake word.'
					: $wmode eq 'off' ? 'Okay. I stopped listening.'
					: 'Okay. I am listening for the wake word again.')
				: ('I could not change the wake word: ' . ($wake->{'error'} || 'unknown error') . '.');
			$reply->($speech, $wok ? 'answer' : 'error');
			$log->info('voice: brain wake word ' . $wmode . ' ' . ($wok ? 'ok' : 'failed'));
			return { handled => 1, action => 'wake_word', mode => $wmode, said => $speech,
				($wok ? () : (error => ($wake->{'error'} || 'failed'))) };
		}
		my $delayed_answer;
		if (length $conv) {
			my $pending = eval { &subs::guide_memory_pending_get($conv) };
			if (ref $pending eq 'HASH' && &subs::voice_verb_allowed($controls, 'create')) {
				$delayed_answer = eval { &help::delayed_intent_answer($text, $pending) };
				eval { &subs::guide_memory_pending_clear($conv) } if ref $delayed_answer eq 'HASH';
			}
		}
		my $intent = $delayed_answer || eval { &help::guide_intent_plan($text, app => '') };
		if (ref $intent eq 'HASH' && length($intent->{'action'} // '')) {
			my %out = %{$intent};
			my $held_choice = delete $out{'pending_choice'};
			if (ref $held_choice eq 'HASH' && length $conv
				&& &subs::voice_verb_allowed($controls, 'create')) {
				$held_choice->{'question'} = $text;
				$held_choice->{'asked_at'} = &subs::rightNow();
				eval { &subs::guide_memory_pending_set($conv, $held_choice) };
			}
			delete $out{'final'};
			$det_plan = \%out;
			$det_source = 'intent';
		}
		# A clear money question uses the same deterministic balance rule as the
		# typed Guide, so the voice totals the accounts instead of letting the
		# model pick the single-account budget action.
		if (!$det_plan && &subs::voice_verb_allowed($controls, 'money')) {
			my $money_rule = eval { &subs::guide_turn_action_rule({ question => $text }) };
			if (ref $money_rule eq 'HASH' && ($money_rule->{'action'} // '') eq 'money'
				&& ref $money_rule->{'params'} eq 'HASH') {
				$det_plan = { action => 'money', %{ $money_rule->{'params'} } };
				$det_source = 'intent';
			}
		}
	}
	# Server-side setting writes and the birthday read run here, exactly as the
	# typed Guide runs them. They are system changes, so the device's controls
	# still gate them.
	if (!$det_plan && &subs::voice_verb_allowed($controls, 'set_setting')) {
		my $voice_plan = eval { &help::speech_voice_plan($text) };
		if (ref $voice_plan eq 'HASH'
			&& (($voice_plan->{'action'} // '') eq 'set_speech_voice'
				|| ($voice_plan->{'action'} // '') eq 'set_speech_fallback')
			&& length($voice_plan->{'value'} // '')) {
			my $voice_setting = ($voice_plan->{'action'} // '') eq 'set_speech_fallback'
				? 'say_voice_fallback' : 'say_voice';
			my $voice_device = eval { &subs::signatorial_designer() } || '';
			my $saved = eval { &subs::setting_setter({
				app => 'misc', setting => $voice_setting, value => $voice_plan->{'value'},
				($voice_device ? (device => $voice_device) : ()),
			}) };
			if ($saved) {
				my $speech = ($voice_setting eq 'say_voice_fallback'
					? 'Fallback voice set to ' . ($voice_plan->{'label'} // $voice_plan->{'value'})
						. ' - used when the cloud voice cannot answer.'
					: 'Speech voice set to ' . ($voice_plan->{'label'} // $voice_plan->{'value'}) . '.');
				$reply->($speech);
				$log->info('voice: brain speech voice "' . $speech . '"');
				return { handled => 1, action => 'say', said => $speech };
			}
		}
		elsif (ref $voice_plan eq 'HASH' && ($voice_plan->{'action'} // '') eq 'say'
			&& length($voice_plan->{'text'} // '')) {
			$det_plan = { action => 'say', text => $voice_plan->{'text'} };
			$det_source = 'intent';
		}
	}
	if (!$det_plan && &subs::voice_verb_allowed($controls, 'set_setting')) {
		my $misc_plan = eval { &help::misc_setting_intent_plan($text) };
		if (ref $misc_plan eq 'HASH' && ($misc_plan->{'action'} // '') eq 'set_misc_setting'
			&& length($misc_plan->{'setting'} // '')
			&& defined $misc_plan->{'value'} && !ref $misc_plan->{'value'}) {
			my $misc_device = (($misc_plan->{'scope'} // '') eq 'all')
				? 'all'
				: ((eval { &subs::signatorial_designer() } || eval { &subs::device_setter() }) || '');
			my $saved = eval { &subs::setting_setter({
				app => 'misc', setting => $misc_plan->{'setting'}, value => $misc_plan->{'value'},
				($misc_device ? (device => $misc_device) : ()),
			}) };
			if ($saved) {
				my $value_label = $misc_plan->{'value'};
				my $roster = eval { &subs::misc_setting_roster() };
				if (ref $roster eq 'ARRAY') {
					my ($mine) = grep { ref $_ eq 'HASH' && ($_->{'setting'} // '') eq $misc_plan->{'setting'} } @{$roster};
					if (ref $mine eq 'HASH') {
						my ($opt) = grep { ref $_ eq 'HASH' && defined $_->{'value'} && $_->{'value'} eq $misc_plan->{'value'} }
							grep { ref $_ eq 'HASH' } @{ $mine->{'options'} || [] };
						$value_label = $opt->{'label'}
							if ref $opt eq 'HASH' && length($opt->{'label'} // '');
					}
				}
				my $speech = ($misc_plan->{'label'} // $misc_plan->{'setting'}) . ' set to ' . $value_label . '.';
				$reply->($speech);
				$log->info('voice: brain misc setting "' . $speech . '"');
				return { handled => 1, action => 'say', said => $speech };
			}
		}
		elsif (ref $misc_plan eq 'HASH' && ($misc_plan->{'action'} // '') eq 'say'
			&& length($misc_plan->{'text'} // '')) {
			$det_plan = { action => 'say', text => $misc_plan->{'text'} };
			$det_source = 'intent';
		}
	}
	if (!$det_plan) {
		my $bday = eval { &subs::guide_birthday_intent($text) };
		if (ref $bday eq 'HASH' && ($bday->{'action'} // '') eq 'say'
			&& length($bday->{'text'} // '')) {
			$det_plan = { action => 'say', text => $bday->{'text'} };
			$det_source = 'intent';
		}
	}
	# The typed data planner: a high-confidence analytical question becomes the
	# `data` action; a last-time, span or usual-time question returns its own
	# spoken answer. The data verb is a read of the person's own records, so the
	# records Voice control is its ceiling.
	if (!$det_plan && &subs::voice_verb_allowed($controls, 'data')) {
		my $data_plan = eval { &help::data_plan_question($text, app => '') };
		if (ref $data_plan eq 'HASH') {
			if (($data_plan->{'action'} // '') eq 'say' && length($data_plan->{'text'} // '')) {
				$det_plan = { action => 'say', text => $data_plan->{'text'} };
				$det_source = 'intent';
			}
			elsif (ref $data_plan->{'plan'} eq 'HASH') {
				my $floor = eval { $help::DATA_PLAN_CONFIDENCE_MIN } || 0.75;
				if ((0 + ($data_plan->{'confidence'} // 0)) >= $floor) {
					$det_plan = { action => 'data', %{ $data_plan->{'plan'} } };
					$det_source = 'data'; 
				}
			}
		}
	}
	# The guide's own model (Configure -> Plat); without one the caller keeps the
	# note fallback. A voice turn has to answer in seconds, and the guide's chat
	# model can be a large cloud one (gemma4:cloud measured 147 s for one turn), so
	# an explicitly chosen voice_assistant model is tried first with the guide's
	# model as its own fallback. Without one, the role's configured primary is the
	# voice's primary with the role fallback behind it: silently using the fallback
	# as the primary made every spoken turn pay that model's latency (for example
	# glm-5.3-flash median 4.5 s against deepseek-v4.1-flash around 1 s).
	my ($model, $fallback) = &subs::ai_role_models('help_assistant');
	my $has_plan = (ref $ledger_plan eq 'HASH' || ref $det_plan eq 'HASH') ? 1 : 0;
	return undef unless $model || $has_plan;
	my $fast = &subs::setting_grabber({ app => 'mail', setting => 'voice_assistant' });
	$fast = '' unless defined $fast && length $fast;
	$meta->{'voice_model'} = $det_plan ? 'intent' : ($fast || $model || 'ledger');
	# The funnel gives the model one app's help topic instead of every app's. A
	# clear word match is deterministic; only a weak or tied match asks the small
	# router model to choose a topic. If neither can choose, the old unscoped
	# vocabulary remains the fallback, so voice never becomes narrower than before.
	# A follow-up that leans on the current subject ("pause it", "turn it up")
	# is scoped from the conversation memory before the word matcher: the focus is
	# the authority for an ellipsis. A line that names a new subject is refused by
	# voice_memory_scope, so the matcher and router still see it.
	my $scope;
	if ($funnel_on && !$has_plan) {
		$scope = eval { &subs::voice_memory_scope($text, $meta->{'conversation'}) };
		if (!($scope && $scope->{'ok'})) {
			$scope = eval { &subs::voice_funnel_scope($text) };
		}
		if (!($scope && $scope->{'ok'})) {
			my $routed = eval { &subs::voice_funnel_router($text, ($fast || $model), ($fast ? $model : '')) };
			$scope = $routed if $routed && $routed->{'ok'};
		}
	}
	if ($scope && $scope->{'ok'}) {
		$log->info('voice: funnel scope ' . $scope->{'id'} . ' by ' . $scope->{'why'} . ' (' . ($scope->{'score'} // 0) . ')');
		$meta->{'topic'} = $scope->{'id'};
		$meta->{'scope_app'} = $scope->{'app'};
	}
	elsif (!$has_plan) {
		$log->info('voice: funnel no scope');
	}
	# The House persona needs to know who is speaking: a voice match when one was
	# taken, else the watch's own person (with their privilege), else unknown.
	# The person id is also part of the answer-cache key, so it is resolved
	# before the cache check rather than after the prompt is built.
	my $jawn_person;
	if (ref $meta->{'speaker'} eq 'HASH' && ($meta->{'speaker'}{'person_uuid'} // '') ne '') {
		$jawn_person = eval { &subs::db_select('people', undef, { uuid => $meta->{'speaker'}{'person_uuid'}, status => 'active' })->hash };
	}
	$jawn_person = eval { &subs::person_for_device($meta->{'chip_id'}) }
		unless ref $jawn_person eq 'HASH';
	# A spoken question the Guide answered in the last 30 seconds is answered
	# from its short cache without another model call. The check sits after every
	# deterministic intent, so a held write, a funnel answer, a greeting or a
	# ledger plan never looks here, and before the prompt is built so a hit never
	# pays for the registry, lesson and learned-hint reads. A miss is recorded on
	# the turn ledger so the audit's cache denominator includes the voice surface.
	if (ref $ledger_plan ne 'HASH') {
		my $speaker_person = (ref $jawn_person eq 'HASH' && defined $jawn_person->{'uuid'})
			? $jawn_person->{'uuid'} : '';
		my $cached = &subs::voice_answer_cache_check($text, $meta,
			($scope && $scope->{'ok'}) ? ($scope->{'app'} // '') : '', $speaker_person);
		if (defined $cached && length $cached) {
			$reply->($cached);
			$log->info('voice: answer cache hit "' . $cached . '"');
			return { handled => 1, action => 'say', said => $cached, cache_hit => 1 };
		}
	}
	# The topic's scoped set is a prompt hint, never a ceiling: the voice shares the
	# local Guide's registry and executor, so a live verb or an approved binding is
	# always allowed even when this turn matched an app whose topic does not list
	# it. Without the union a spoken money/weather/records turn or a binding the
	# house approved could not run at all.
	my $live = eval { &help::live_verb_names('voice') } || {};
	$live = {} unless ref $live eq 'HASH';
	# A narrow load without help.pl still reads the same registry rather than a
	# second hand-written vocabulary.
	unless (keys %{$live}) {
		no warnings 'once';
		$live = { map { $_->{'name'} => 1 } grep { !$_->{'planned'} } @gb::guide_tools };
	}
	my $bindings = eval { &help::binding_verb_names() } || [];
	$bindings = [] unless ref $bindings eq 'ARRAY';
	my %binding_name = map { ($_->{'name'} // '') => 1 }
		grep { ref $_ eq 'HASH' && ($_->{'name'} // '') =~ /^[a-z][a-z0-9_]{1,40}$/ } @{$bindings};
	# The allow-list is the compiled registry, never a second vocabulary: a
	# topic's scoped verbs are a hint, the live verbs and approved bindings are
	# added, and `help` is the voice's own "what can I say" turn (handled above,
	# not a Guide tool). A guide tool added to the registry reaches the wrist with
	# no change here.
	my $verbs = ($scope && $scope->{'ok'} && ref $scope->{'verbs'} eq 'HASH')
		? { %{ $scope->{'verbs'} } }
		: {};
	$verbs->{$_} = 1 for keys %{$live};
	$verbs->{$_} = 1 for keys %binding_name;
	$verbs->{'help'} = 1;
	# The three capabilities the screen's Guide has and the compiled tool list
	# does not: a remembered rule is a house write, and closing a window is a
	# screen press. They are named here so the spoken turn can reach them, and
	# the device's controls still narrow them below.
	$verbs->{$_} = 1 for qw(remember_rule forget_rule close_windows window video);
	# The general data read is a read of the person's own records, on the same
	# surface as the typed Guide. The records Voice control is its ceiling.
	$verbs->{'data'} = 1 if &subs::voice_verb_allowed($controls, 'data');
	# The device's controls are the only ceiling now: every live verb has a
	# voice branch, so the prompt and the hard gate below agree, and no verb is
	# hidden from a device that is allowed to use it.
	if (ref $controls eq 'HASH') {
		$verbs = { map { $_ => 1 } grep { &subs::voice_verb_allowed($controls, $_) } keys %{$verbs} };
	}
	$verbs->{'app'} = 1 if $has_plan;
	# A deterministic ledger plan runs its own action below and never asks the
	# model, so it skips the prompt (registry, lessons and learned-hint reads).
	my $system = '';
	if (!$has_plan) {
	my $jawn_relation = &subs::the_jawn_relation_for({ person => $jawn_person, privilege => ($jawn_person ? &subs::person_privilege($jawn_person) : '') });
	my $contract = eval { &subs::guide_contract_enabled('voice') } ? 1 : 0;
	$system = &help::actions_prompt($verbs, 0, $text, 1, 'voice',
		($scope && $scope->{'ok'}) ? ($scope->{'app'} // '') : '', $jawn_relation, '', $contract) . "\n\n";
	$system .= "Only the actions listed above exist on this turn; ignore any rule that names an action not listed.\n";
	$system .= "This is a spoken conversation to the person's watch or deck, transcribed on-device: "
		. "words may be misheard. Use the conversation so far to resolve a follow-up or an answer "
		. "to your own question; when the intent is clear, act or answer. Keep spoken answers to one "
		. "or two short sentences.\n";
	# The house clock, not the worker's UTC or the LLM host's continent.
	$system .= &subs::clock_agent_time_line() . "\n";
	$system .= &subs::voice_speaker_prompt($meta);
	if (!(ref $meta->{'speaker'} eq 'HASH' && (($meta->{'speaker'}{'speaker'} // '') ne ''))
		&& ref $jawn_person eq 'HASH' && (($jawn_person->{'name'} // '') ne '')) {
		$system .= 'You are speaking with ' . $jawn_person->{'name'} . ".\n";
	}
	$system .= &subs::voice_funnel_prompt_block($scope, $controls, $text, $contract);
	$system .= &subs::voice_conversation_prompt($meta->{'conversation'}, $text);
	$system .= &subs::voice_lessons_prompt($scope, $text);
	# The house gate is the voice's door: while the house is locked (or the
	# padlock cannot be read) a spoken turn reads no health fact at all. The
	# media padlock belongs to the screen - the Health window - not to a turn
	# spoken to a watch.
	if (&subs::_voice_health_interest($text)) {
		my $locked = eval { &Manager::padlock_global_locked() };
		$system .= &subs::health_logic_projection_block(&subs::_voice_health_surface($meta), {
			since => &subs::rightNow() - 7 * 24 * 3600 * 1000,
			allow => (defined $locked && !$locked) ? 1 : 0,
		});
	}
	# A greeting is the voice speaking first. Only a greeting-only turn (never a
	# command) may open with the Handbook's Today hint, and only while the house
	# gate is open; the hint writes nothing and is not re-derived here.
	if (&subs::_voice_health_greeting($text) && !&subs::_voice_health_interest($text)) {
		# A greeting turn is the person saying hello: let it nudge the persona's
		# mood a little. Best-effort, once per turn, and never fatal to the turn.
		eval { &subs::the_jawn_mood_event('greeting') };
		my $unlocked = eval { !&Manager::padlock_global_locked() };
		if ($unlocked) {
			my $hint = eval { &subs::health_initiative_hint({ allow => 1, now => &subs::rightNow() }) } || {};
			if (ref $hint eq 'HASH' && $hint->{'ok'} && defined $hint->{'text'} && length $hint->{'text'}) {
				$system .= "\nHEALTH NOTE - the Handbook's Today hint: " . $hint->{'text'}
					. " If the person only greeted you, open with this and ask whether they want to log it; do not diagnose.\n";
			}
		}
	}
	$meta->{'voice_model'} = $fast || $model;
	}
	my $brain_started = &subs::rightNow();
	my $out;
	if (ref $ledger_plan eq 'HASH') {
		$ledger_plan->{'det_ledger'} = 1;
		$out = encode_json($ledger_plan);
		$log->info('voice: ledger plan account=' . ($ledger_plan->{'params'}{'account'} // '')
			. ' total=' . ($ledger_plan->{'params'}{'total'} // '')
			. ' app=' . ($ledger_plan->{'params'}{'app'} // ''));
	}
	elsif (ref $det_plan eq 'HASH') {
		$det_plan->{'det_intent'} = 1;
		$out = encode_json($det_plan);
		$log->info('voice: ' . $det_source . ' plan action=' . ($det_plan->{'action'} // '')
			. ' app=' . ($det_plan->{'app'} // ''));
	}
	else {
		my $voice_opt = { json => 1, connect_timeout => 5, inactivity_timeout => 12, request_timeout => 20 };
		($out) = $fast
			? &subs::evaluation_model_call_with_fallback($fast, $model, $system, 'USER: ' . $text . "\n\nReply with the single JSON action.", &subs::ai_role_thinking_effective('help_assistant'), 'help_assistant', $voice_opt)
			: &subs::evaluation_model_call_role('help_assistant', $system, 'USER: ' . $text . "\n\nReply with the single JSON action.", &subs::ai_role_thinking_effective('help_assistant'), $voice_opt);
		$log->info('voice: brain call ' . (&subs::rightNow() - $brain_started) . 'ms on ' . ($fast || $model)
			. ' raw ' . (defined $out ? substr($out, 0, 240) : 'undef'));
	}
	my $action = &json_from_model($out);
	# A typed contract object ({verb:...}) becomes the legacy action the executor
	# and the voice branches below already run; a legacy object passes untouched.
	if ($action && ref $action eq 'HASH') {
		my $normalized = eval { &subs::guide_contract_normalize($action) };
		$action = $normalized if ref $normalized eq 'HASH';
	}
	if ($action && ref $action eq 'HASH' && $action->{'action'}) {
		$log->info('voice: brain action ' . $action->{'action'});
	}
	else {
		$log->info('voice: brain found no action in that reply');
	}
	# A selection the model answered in prose is still a selection: replay the
	# stored pending action instead of losing the spoken turn.
	if (my $rescued = &subs::guide_choice_rescue($action,
			conversation => ($meta->{'conversation'} // ''), question => $text)) {
		$action = $rescued;
		$meta->{'_choice_rescue'} = 1;
	}
	return undef unless $action && ref $action eq 'HASH' && $action->{'action'};
	my $a = $action->{'action'};
	# Resolve the name before anything acts on it. A clear answer is rewritten
	# to the canonical app key; a tie becomes a spoken question, never a guess.
	$action = &subs::guide_resolve_action($action, conversation => ($meta->{'conversation'} // ''), question => $text);
	if (($action->{'action'} || '') eq 'ask') {
		$reply_kind = 'question';
		my $speech = $action->{'text'} || 'Which one did you mean?';
		$reply->($speech);
		$log->info('voice: brain asked "' . $speech . '"');
		return { handled => 1, action => 'ask', said => $speech };
	}
	$a = $action->{'action'};
	$reply_kind = &subs::guide_response_kind($a, { handled => 1, action => $a });
	# The device's controls are a hard boundary. The prompt already omits these,
	# but a model that invents one anyway gets a spoken refusal rather than a
	# silent drop or a run.
	if (ref $controls eq 'HASH' && !&subs::voice_verb_allowed($controls, $a)) {
		my $speech = 'That control is turned off for this device\'s voice.';
		$reply->($speech);
		$log->info('voice: brain refused ' . $a . ' (voice control off)');
		return { handled => 1, action => 'refused', said => $speech };
	}
	# A turn may only use a verb the shared registry offered. The union above is
	# that registry: a binding the house approved is always allowed, whatever the
	# matched topic happened to list. Without this a model that read the help page
	# could still invent a verb the voice path has nowhere to run.
	if (ref $verbs eq 'HASH' && !$verbs->{$a}) {
		$log->info('voice: funnel refused action ' . $a . ' (not in the shared registry)');
		return undef;
	}
	# An agenda question reads the appointments in a period, or the next one, from
	# the same resolver the fast path uses. The model only chooses the shape; the
	# row gating and the words stay in the resolver.
	if ($a eq 'agenda') {
		my $period = lc($action->{'period'} // '');
		my $which = lc($action->{'which'} // '');
		my $text = $which =~ /^next$/ ? 'what is my next appointment'
			: $period =~ /week/ ? "what's on this week"
			: $period =~ /tomorrow/ ? "what's on tomorrow"
			: $period =~ /today/ ? "what's on today"
			: '';
		return undef unless length $text;
		my $r = eval { &subs::voice_funnel_agenda_answer($text, $meta) };
		return undef unless ref $r eq 'HASH' && $r->{'handled'} && length($r->{'speech'} // '');
		my $speech = $r->{'speech'};
		$reply->($speech);
		$log->info('voice: brain agenda "' . $speech . '"');
		return { handled => 1, action => 'agenda', kind => ($r->{'kind'} // 'agenda'), said => $speech };
	}
	# A recall question reads the appointment analytics the fast path answers:
	# what was being done at a moment, the longest or total time on an app,
	# friends, who was seen or not seen, the last talk, and who got the most time.
	# The model only chooses the shape; the resolver reads the rows and the words.
	if ($a eq 'recall') {
		my $r = eval { &subs::voice_recall_action($action, $meta) };
		return undef unless ref $r eq 'HASH' && $r->{'handled'} && length($r->{'speech'} // '');
		my $speech = $r->{'speech'};
		$reply->($speech);
		$log->info('voice: brain recall "' . $speech . '"');
		return { handled => 1, action => 'recall', kind => ($r->{'kind'} // 'recall'), said => $speech };
	}
	# The cast's own reads. Each character's tool is a read over the house's own
	# records; cast_tool composes the readers and keeps their visibility and the
	# Health padlock rules. A failed read leaves the turn to the model.
	my $cast_tools = eval { &subs::cast_tool_names() };
	if (ref $cast_tools eq 'ARRAY' && grep { $_ eq $a } @{$cast_tools}) {
		my $r = eval { &subs::cast_tool($a, $action, { chip_id => $meta->{'chip_id'} }) } || {};
		return undef unless ref $r eq 'HASH' && $r->{'ok'} && length($r->{'speech'} // '');
		my $speech = $r->{'speech'};
		$reply->($speech);
		$log->info('voice: brain cast ' . $a . ' "' . $speech . '"');
		return { handled => 1, action => $a, said => $speech };
	}
	# An app host puts a character in charge of an app: the Guide's face and
	# voice whenever that app is in front. The assignment normalises both names;
	# an omitted character means the character speaking now, so resolve the live
	# one before the call (an empty id would clear the override instead). The
	# foundation may not carry the function yet - then the turn is the model's.
	if ($a eq 'app_host') {
		my $app = $action->{'app'} // '';
		my $character = $action->{'character'} // '';
		$character = eval { &subs::guide_active_character({ app => ($meta->{'app'} // '') }) } || ''
			unless length $character;
		my $assigned = eval {
			&subs::guide_app_host_assign({
				app => $app, character => $character, by => 'voice',
			});
		};
		return undef unless ref $assigned eq 'HASH';
		my $app_name = &subs::format_name($assigned->{'app'} || $app) || 'the app';
		unless ($assigned->{'ok'}) {
			my $speech = 'I could not put ' . ($character ne '' ? &subs::format_name($character) : 'that character')
				. ' in charge of ' . $app_name . '.';
			$reply->($speech);
			$log->info('voice: brain app_host refused "' . $speech . '"');
			return { handled => 1, action => 'app_host', ok => 0, said => $speech };
		}
		my $name = $assigned->{'name'} || &subs::format_name($assigned->{'character'} || $character) || 'That character';
		my $speech = 'Done. ' . $name . ' is in charge of the ' . $app_name . ' app.';
		$reply->($speech);
		$log->info('voice: brain app_host ' . $app_name . ' -> ' . $name);
		return {
			handled => 1, action => 'app_host', app => ($assigned->{'app'} || $app),
			character => ($assigned->{'character'} || $character), said => $speech,
		};
	}
	# A make/create is the Guide's write path: stage a proposal, and the
	# Confirmation Requirement decides whether the same breath saves it (the
	# Confirm tick in the Guide's associate; off = save without asking).
	if ($a eq 'create') {
		my $when = $action->{'when'};
		# no time named: the clip's own onset, so the appointment sits where the
		# person said it, not where whisper finished
		my $timestamp = (defined $when && length $when)
			? &subs::guide_resolve_when($when)
			: ($meta->{'ts'} || &subs::rightNow());
		my $staged = eval { &Manager::guide_stage_appointment(&subs::controller_builder(), {
			app => $action->{'app'}, type => $action->{'type'}, timestamp => $timestamp,
			title => $action->{'title'}, notes => $action->{'notes'},
		}) };
		return undef unless $staged && $staged->{'staged'};
		my $what = $staged->{'title'} || &subs::format_name($staged->{'app'}) || 'it';
		# Say the moment in the words the person hears: the clock time on the house
		# clock, not the worker's (the box is UTC while the person reads Eastern),
		# and how far ahead it is - "Staging Email Test at 5pm, in 3h 59m" - so the
		# confirmation repeats back what is about to be saved, not just its name.
		my $clock = &subs::clock_zone_text($staged->{'timestamp'}, undef, '%I:%M%P');
		$clock =~ s/^0//;
		$clock =~ s/:00(?=[ap]m\z)//;
		$clock = lc $clock;
		$clock = 'that time' unless length $clock;
		my $delta = ($staged->{'timestamp'} // 0) - &subs::rightNow();
		my $ahead = $delta > 60000 ? (', in ' . &Manager::guide_length_words($delta)) : '';
		my $detail = $what . ' at ' . $clock . $ahead;
		my $confirm = &subs::setting_grabber({ app => '__president', setting => 'guide_confirm', device => 'all' });
		if (defined $confirm && $confirm eq 'off') {
			my $promoted = eval { &Manager::guide_promote_staged(&subs::controller_builder(), $staged->{'staged'}) };
			if ($promoted && !$promoted->{'error'}) {
				my $speech = 'Saved ' . $detail . '.';
				$reply->($speech);
				$log->info('voice: brain saved "' . $detail . '"');
				return { handled => 1, action => 'create', saved => 1, said => $speech };
			}
		}
		# The wrist has no screen to promote on: hold the staged id for its next
		# "yes", the same handoff a spoken app write uses.
		eval { &Manager::app_action_pending_store({ chip_id => ($meta->{'chip_id'} // '') }, {
			kind => 'promote', uuid => $staged->{'staged'}, label => $detail,
		}) };
		my $speech = 'Staging ' . $detail . '. Say yes to save it.';
		$reply->($speech);
		$log->info('voice: brain staged "' . $detail . '"');
		return { handled => 1, action => 'create', staged => $staged->{'staged'}, said => $speech };
	}
	# A reminder inside the Clock timer's own length is a Clock notification: the
	# timer route records the countdown and, when the person named an activity,
	# starts that app as it fires - no appointment behind it. An explicit
	# "kind":"appointment", or a moment beyond the timer's length, is the Guide's
	# write path with a start appointment plus the clock alarm that makes it fire.
	# That path stages exactly like create and holds the uuid for the wrist's next
	# "yes"; the alarm rides on the same held row, so a voice turn still cannot
	# certify its own write.
	if ($a eq 'remind') {
		my $text = $action->{'text'} // $action->{'title'} // '';
		my $when = $action->{'when'};
		my $timestamp = (defined $when && length $when)
			? &subs::guide_resolve_when($when)
			: ($meta->{'ts'} || &subs::rightNow());
		# Only an app the person actually named attaches to the notification; the
		# turn's scope is not an app naming. An explicit "kind":"appointment" (or a
		# moment beyond the Clock timer's length) keeps the Guide's write path.
		my $kind = lc($action->{'kind'} // '');
		my $app = &subs::unformat_name($action->{'app'} // '');
		my $silent = (($action->{'silent'} // '') =~ /^(?:1|true|yes)$/i) ? 1 : 0;
		# The machines the notification should ring on, in the person's words; the
		# route resolves them. Left out or empty means this machine only.
		my $machines = $action->{'machines'} // '';
		my $ahead_ms = ($timestamp // 0) - &subs::rightNow();
		my $timer_cap = 359_999_000;
		# The timer route owns a notification, so a moment inside its length is one.
		# When the person named an activity, its app rides along and starts as the
		# notification fires. app_action_execute stages the write (or runs it when
		# the Confirmation Requirement is off), and the wrist's next "yes" resumes it
		# like any other held app write - this block stores no second pending row.
		if ($kind ne 'appointment' && $ahead_ms >= 1 && $ahead_ms <= $timer_cap) {
			my $r = eval { &Manager::app_action_execute(&subs::controller_builder(), {
				app => 'clock', do => 'timer', params => {
					action => 'start', at => int($timestamp), label => $text,
					silent => $silent, kind => 'notification',
					($app ? (app => $app) : ()),
					((defined $machines && length $machines) ? (machines => $machines) : ()),
				},
			}, {
				voice => 1, chip_id => ($meta->{'chip_id'} // ''), scope_app => '',
			}) };
			$r = {} unless ref $r eq 'HASH';
			my $clock = &subs::clock_zone_text($timestamp, undef, '%I:%M%P');
			$clock =~ s/^0//;
			$clock =~ s/:00(?=[ap]m\z)//;
			$clock = lc $clock;
			$clock = 'that time' unless length $clock;
			my $named = length $app ? &subs::format_name($app) : '';
			my $what = $silent ? 'a silent notification' : 'a reminder';
			my $speech;
			if (length($r->{'error'} // '')) {
				$speech = 'I could not set that: ' . $r->{'error'} . '.';
			}
			elsif ($r->{'staged'}) {
				$speech = 'Staging ' . $what . ' for ' . $clock;
				$speech .= ' to ' . $text if length $named && length $text;
				$speech .= ', and I will start ' . $named . ' when it fires' if length $named;
				$speech .= '. Say yes to confirm.';
			}
			else {
				$speech = 'Set ' . $what . ' for ' . $clock;
				$speech .= ' to ' . $text if length $named && length $text;
				$speech .= ', and I will start ' . $named . ' when it fires' if length $named;
				$speech .= '.';
			}
			$reply->($speech);
			$log->info('voice: brain ' . ($r->{'staged'} ? 'staged' : 'set') . ' a '
				. ($silent ? 'silent notification' : 'reminder') . ' for ' . $clock
				. ($named ? (' to start ' . $named) : ''));
			return { handled => 1, action => 'remind', said => $speech,
				staged => $r->{'staged'}, timer => $r };
		}
		$app = 'reminders' unless length $app;
		my $staged = eval { &Manager::guide_stage_appointment(&subs::controller_builder(), {
			app => $app, type => 'start', timestamp => $timestamp,
			title => $text, notes => $action->{'notes'},
		}) };
		return undef unless $staged && $staged->{'staged'};
		my $what = $staged->{'title'} || $text || &subs::format_name($staged->{'app'}) || 'it';
		# The same words create uses: the house clock's time and how far ahead it is.
		my $clock = &subs::clock_zone_text($staged->{'timestamp'}, undef, '%I:%M%P');
		$clock =~ s/^0//;
		$clock =~ s/:00(?=[ap]m\z)//;
		$clock = lc $clock;
		$clock = 'that time' unless length $clock;
		my $delta = ($staged->{'timestamp'} // 0) - &subs::rightNow();
		my $ahead = $delta > 60000 ? (', in ' . &Manager::guide_length_words($delta)) : '';
		my $detail = $what . ' at ' . $clock . $ahead;
		# The Clock app already owns the alarm; the reminder supplies its words,
		# the time as the hour and minute that route takes, and the one-off moment
		# it fires at. The stage helper read the day, hour and minute in the house
		# zone and handed them back, so the wrist no longer reads the worker's own
		# clock, and a later day sets a dated alarm rather than relying on the
		# appointment alone.
		my $staged_alarm = ref $staged->{'alarm'} eq 'HASH' ? $staged->{'alarm'} : {};
		my $alarm = (defined $staged_alarm->{'hour'} && defined $staged_alarm->{'minute'}) ? {
			action => 'add', hour => $staged_alarm->{'hour'},
			minute => $staged_alarm->{'minute'},
			label => ($staged_alarm->{'label'} // $what),
			app => $staged->{'app'}, enabled => 1,
			date => ($staged_alarm->{'date'} // ''),
			at => (defined $staged_alarm->{'at'} ? $staged_alarm->{'at'} : $staged->{'timestamp'}),
		} : undef;
		my $carry = $alarm ? '' : ' The appointment will remind you then.';
		my $confirm = &subs::setting_grabber({ app => '__president', setting => 'guide_confirm', device => 'all' });
		if (defined $confirm && $confirm eq 'off') {
			my $promoted = eval { &Manager::guide_promote_staged(&subs::controller_builder(), $staged->{'staged'}) };
			if ($promoted && !$promoted->{'error'}) {
				if ($alarm) {
					eval { &Manager::app_action_execute(&subs::controller_builder(), {
						action => 'app', app => 'clock', do => 'alarm', params => $alarm,
					}, { voice => 1, resume => 1, chip_id => ($meta->{'chip_id'} // '') }) };
				}
				my $speech = 'Saved the reminder to ' . $detail . '.' . $carry;
				$reply->($speech);
				$log->info('voice: brain saved a reminder "' . $detail . '"');
				my $out = { handled => 1, action => 'remind', saved => 1, said => $speech };
				$out->{'alarm'} = $alarm if $alarm;
				return $out;
			}
		}
		# The held row carries its timestamp so a later "yes" still has the moment
		# the reminder is for; the alarm alongside it is already dated.
		my $held = { kind => 'promote', uuid => $staged->{'staged'},
			label => ('the reminder to ' . $detail), timestamp => $staged->{'timestamp'} };
		$held->{'alarm'} = $alarm if $alarm;
		eval { &Manager::app_action_pending_store({ chip_id => ($meta->{'chip_id'} // '') }, $held) };
		my $speech = 'Staging a reminder to ' . $detail . '.' . $carry . ' Say yes to save it.';
		$reply->($speech);
		$log->info('voice: brain staged a reminder "' . $detail . '"');
		my $out = { handled => 1, action => 'remind', staged => $staged->{'staged'}, said => $speech };
		$out->{'alarm'} = $alarm if $alarm;
		return $out;
	}
	# The rest of the appointment loop. A change or a delete stages a proposal
	# the next "yes" applies; undo acts at once. Without these a spoken create
	# could never be finished, moved or removed from the wrist.
	if ($a eq 'update' || $a eq 'delete') {
		my $app = &subs::unformat_name($action->{'app'} // '');
		return undef unless length $app;
		my $params = {
			app => $app,
			app_uuid => $action->{'app_uuid'},
			title => $action->{'title'},
			when => $action->{'when'},
			which => $action->{'which'},
			delay => $action->{'delay'},
			duration => $action->{'duration'},
			notes => $action->{'notes'},
		};
		my $r = $a eq 'update'
			? eval { &Manager::guide_stage_update(&subs::controller_builder(), $params) }
			: eval { &Manager::guide_stage_delete(&subs::controller_builder(), $params) };
		$r = {} unless ref $r eq 'HASH';
		my $speech = $r->{'error'}
			? ('I could not ' . ($a eq 'update' ? 'change' : 'delete') . ' it: ' . $r->{'error'} . '.')
			: ('I staged ' . ($r->{'summary'} || ($a eq 'update' ? 'the change' : 'the delete')) . '. Say yes to apply it.');
		if (!$r->{'error'} && $r->{'staged'}) {
			eval { &Manager::app_action_pending_store({ chip_id => ($meta->{'chip_id'} // '') }, {
				kind => 'promote', uuid => $r->{'staged'}, label => ($r->{'summary'} || 'the change'),
			}) };
		}
		$reply->($speech);
		$log->info('voice: brain ' . $a . ' "' . $speech . '"');
		return { handled => 1, action => $a, staged => $r->{'staged'}, said => $speech };
	}
	if ($a eq 'schedule') {
		my $r = eval { &Manager::guide_apply_schedule(&subs::controller_builder(), $action->{'token'} // '', $action->{'text'} // '') } || {};
		my $summary = $r->{'summary'} || 'Applied the schedule';
		$summary =~ s/[.!?]\s*$//;
		my $speech = $r->{'ask'} ? $r->{'ask'}
			: $r->{'error'} ? ('I could not apply that schedule: ' . $r->{'error'} . '.')
			: (ucfirst($summary) . '.');
		$reply->($speech);
		$log->info('voice: brain schedule "' . $speech . '"');
		return { handled => 1, action => 'schedule', said => $speech };
	}
	if ($a eq 'discard') {
		my $id = $action->{'uuid'} // $action->{'id'} // '';
		if (!length $id) {
			my $held = eval { &Manager::app_action_pending_list(&subs::controller_builder(), $meta->{'chip_id'} // '') } || [];
			my $row = ref $held eq 'ARRAY' && @{$held} ? $held->[0] : undef;
			$id = ($row->{'id'} // '') if ref $row eq 'HASH';
		}
		my $speech = 'There is nothing waiting to drop.';
		if (length $id) {
			my $r = eval { &Manager::app_action_pending_cancel(&subs::controller_builder(), $id) } || {};
			$speech = $r->{'ok'} ? 'Dropped it.' : 'I could not drop that.';
		}
		$reply->($speech);
		$log->info('voice: brain discard "' . $speech . '"');
		return { handled => 1, action => 'discard', said => $speech };
	}
	if ($a eq 'promote') {
		my $uuid = $action->{'uuid'} // '';
		return undef unless length $uuid;
		my $r = eval { &Manager::guide_promote_staged(&subs::controller_builder(), $uuid) } || {};
		my $speech = $r->{'error'} ? ('I could not save it: ' . $r->{'error'} . '.') : 'Saved it.';
		$reply->($speech);
		$log->info('voice: brain promote "' . $speech . '"');
		return { handled => 1, action => 'promote', said => $speech };
	}
	if ($a eq 'undo') {
		my $r = eval { &Manager::guide_undo_appointment(&subs::controller_builder()) } || {};
		my $speech = $r->{'error'}
			? ('I could not undo it: ' . $r->{'error'} . '.')
			: (ucfirst($r->{'summary'} || 'Put the last change back') . '.');
		$reply->($speech);
		$log->info('voice: brain undo "' . $speech . '"');
		return { handled => 1, action => 'undo', said => $speech, undo => $r };
	}
	# The Guide makes media through the matching agent; a spoken "make an image
	# of ..." runs the same helper its own route does, so generation is one path
	# and the reply names where the file landed.
	if ($a eq 'generate') {
		my $kind = lc($action->{'kind'} // 'image');
		# The same house key a Camera capture is sealed with, so the wrist's picture
		# opens on every machine; a caller with no session falls back to the worker's.
		my $suds;
		eval { $suds = &subs::session_suds(&subs::controller_builder()) };
		my $r = eval { &Manager::guide_generate_media($kind, $action->{'prompt'} // '', $action->{'app'} // '', $suds) } || {};
		if ($r->{'error'}) {
			my $speech = 'I could not make the ' . $kind . ': ' . $r->{'error'} . '.';
			$reply->($speech);
			$log->info('voice: brain could not generate "' . $speech . '"');
			return { handled => 1, action => 'generate', said => $speech, error => $r->{'error'} };
		}
		my $made = $r->{'kind'} // $kind;
		my $speech = 'I made the ' . $made
			. ($r->{'app'} ? (' and filed it on ' . $r->{'app'}) : ' and left it in the Camera pool') . '.';
		$reply->($speech);
		$log->info('voice: brain generated a ' . $made . ' "' . $speech . '"');
		return { handled => 1, action => 'generate', media => $r, said => $speech };
	}
	# "What can I say" chosen as a verb (the deterministic phrase branch above
	# catches the usual wording, but a model may also return it as an action).
	if ($a eq 'help') {
		my $speech = $can_say->();
		$reply->($speech);
		$log->info('voice: brain help "' . $speech . '"');
		return { handled => 1, action => 'help', said => $speech };
	}
	# speaking verbs: answer out loud, nothing else to run
	if ($a eq 'say' || $a eq 'ask' || $a eq 'done') {
		my $speech = $action->{'text'} || '';
		return undef unless length $speech;
		$reply->($speech);
		$log->info('voice: brain said "' . $speech . '"');
		return { handled => 1, action => $a, said => $speech };
	}
	# teaching a word for a thing is stored here; it is not a screen action
	if ($a eq 'alias' || $a eq 'unalias') {
		my $r = $a eq 'alias'
			? &subs::guide_alias_add($action->{'alias'}, $action->{'target'})
			: &subs::guide_alias_remove($action->{'alias'});
		my $speech = $r->{'text'} || ($r->{'ok'} ? 'Done.' : 'I could not do that.');
		$reply->($speech);
		$log->info('voice: brain ' . $a . ' "' . $speech . '"');
		return { handled => 1, action => $a, said => $speech };
	}
	# A rule the model chose to remember or forget is the same write the
	# controller performs for the screen: the shared rule list, answered in words.
	if ($a eq 'remember_rule') {
		my $r = &subs::guide_rule_remember(
			$action->{'match'}, $action->{'rule'},
			$action->{'app'}, $action->{'when'},
		);
		my $speech = (ref $r eq 'HASH' && defined $r->{'text'}) ? $r->{'text'} : '';
		return undef unless length $speech;
		$reply->($speech);
		$log->info('voice: brain remember_rule "' . $speech . '"');
		return { handled => 1, action => 'remember_rule', said => $speech,
			((ref $r eq 'HASH' && $r->{'ok'}) ? (saved => 1) : (dropped => 1)) };
	}
	if ($a eq 'forget_rule') {
		my $r = &subs::guide_rule_forget($action->{'match'} // $action->{'which'});
		my $speech = (ref $r eq 'HASH' && defined $r->{'text'}) ? $r->{'text'} : '';
		return undef unless length $speech;
		$reply->($speech);
		$log->info('voice: brain forget_rule "' . $speech . '"');
		return { handled => 1, action => 'forget_rule', said => $speech,
			((ref $r eq 'HASH' && $r->{'ok'}) ? (saved => 1) : (dropped => 1)) };
	}
	# Closing windows is the browser's own press, sent the way open_app is: the
	# last active screen runs it, so a spoken "close the music window" shuts the
	# window rather than only saying it did. An empty target closes every window,
	# which is what the screen's own helper does with no app.
	if ($a eq 'close_windows') {
		my $all = (($action->{'all'} // '') =~ /^(?:1|true|yes)$/i) ? 1 : 0;
		my $target = $all ? '' : &subs::unformat_name($action->{'app'} // '');
		my $js = &Websocket::console_command('appWindowsCloseAll', $target);
		&Websocket::send('server', { console => $js });
		my $what = ($all || !length $target) ? 'the open windows'
			: ('the ' . &subs::format_name($target) . ' window');
		my $speech = 'Closing ' . $what . '.';
		$reply->($speech);
		$log->info('voice: brain close_windows "' . $what . '"');
		return { handled => 1, action => 'close_windows', said => $speech };
	}
	# Window layout and video full screen are the browser's own state, sent the
	# way close_windows is: the active screen runs the same client helper the
	# typed Guide calls. The browser finds the named app's window (or the window
	# in front when none is named) and the video the person is looking at.
	if ($a eq 'window') {
		my $wapp = &subs::unformat_name($action->{'app'} // '');
		$wapp = '' unless defined $wapp && !ref $wapp;
		my $what = lc(($action->{'do'} // $action->{'action'} // $action->{'op'} // '') . '');
		$what =~ s/^\s+|\s+$//g;
		$what =~ s/[-\s]+/_/g;
		my %alias = (
			maximise => 'maximize', max => 'maximize',
			minimise => 'minimize',
			unmaximize => 'restore', unmaximise => 'restore', demaximize => 'restore',
			unminimize => 'restore',
			full_screen => 'fullscreen',
			exit_full_screen => 'exit_fullscreen', leave_fullscreen => 'exit_fullscreen',
			unfullscreen => 'exit_fullscreen',
		);
		$what = $alias{$what} if defined $alias{$what};
		my %known = map { $_ => 1 } qw(left right maximize restore minimize fullscreen exit_fullscreen activate);
		unless ($known{$what}) {
			my $speech = 'Which window move: left, right, maximize, restore, minimize, full screen or bring to the front?';
			$reply->($speech);
			return { handled => 1, action => 'ask', said => $speech };
		}
		my $js = &Websocket::console_command('guideWindowAction', $wapp, $what);
		&Websocket::send('server', { console => $js });
		my $name = length $wapp ? &subs::format_name($wapp) : 'the window';
		my %said = (
			left => 'Moving ' . $name . ' to the left half.',
			right => 'Moving ' . $name . ' to the right half.',
			maximize => 'Maximizing ' . $name . '.',
			restore => 'Restoring ' . $name . '.',
			minimize => 'Minimizing ' . $name . '.',
			fullscreen => 'Putting ' . $name . ' in full screen.',
			exit_fullscreen => 'Taking ' . $name . ' out of full screen.',
			activate => 'Bringing ' . $name . ' to the front.',
		);
		my $speech = $said{$what} || ('Moving ' . $name . '.');
		$reply->($speech);
		$log->info('voice: brain window ' . $what . ' ' . $wapp);
		return { handled => 1, action => 'window', said => $speech };
	}
	if ($a eq 'video') {
		my $do = lc(($action->{'do'} // $action->{'action'} // $action->{'media_action'} // 'fullscreen') . '');
		$do =~ s/^\s+|\s+$//g;
		$do =~ s/[-\s]+/_/g;
		my $val = $action->{'value'} // $action->{'on'};
		my $on = ($do =~ /^(?:exit|leave|off|false|0)/ || (defined $val && "$val" =~ /^(?:0|off|false|no)$/i)) ? 0 : 1;
		my $js = &Websocket::console_command('guideVideoFullscreen', $on);
		&Websocket::send('server', { console => $js });
		my $speech = $on ? 'Putting the video in full screen.' : 'Leaving full screen.';
		$reply->($speech);
		$log->info('voice: brain video ' . ($on ? 'fullscreen' : 'exit_fullscreen'));
		return { handled => 1, action => 'video', said => $speech };
	}
	# A feeling is a private record, so the screen keeps its media padlock. The
	# watch records through the house lock voice_ingest already passed, not a
	# media token it can never carry: file the appointment directly.
	if (($a eq 'app'
			&& &subs::unformat_name($action->{'app'} // '') eq 'health'
			&& lc($action->{'do'} // '') eq 'feel')
		|| $a eq 'feel') {
		my $p = ref $action->{'params'} eq 'HASH' ? $action->{'params'} : $action;
		my $r = &subs::health_feel_write(&subs::controller_builder(), {
			feeling => $p->{'feeling'}, person => $p->{'person'},
			subtype => $p->{'subtype'}, intensity => $p->{'intensity'},
			polarity => $p->{'polarity'}, notes => $p->{'notes'},
			kind => $p->{'kind'}, zone => $p->{'zone'}, source => 'voice',
			symptom => $p->{'symptom'}, custom => $p->{'custom'}, zone_raw => $p->{'zone_raw'},
			part => $p->{'part'}, pattern => $p->{'pattern'}, onset => $p->{'onset'},
			trend => $p->{'trend'}, evidence => $p->{'evidence'},
			certainty => $p->{'certainty'}, care => $p->{'care'},
			treatment => $p->{'treatment'}, treatment_response => $p->{'treatment_response'},
			prosody => $meta->{'prosody'},
			# The whole clip is a recording; a source the person turned off must
			# not attach its acoustic data to the feeling either.
			prosody_source => ($meta->{'prosody_source'} // 'recording'),
		});
		my $appt = ref $r->{'appointment'} eq 'HASH' ? $r->{'appointment'} : {};
		my $speech = $r->{'ok'}
			? ('Recording ' . &subs::format_name($appt->{'feeling'} // 'that feeling') . '.')
			: ('I could not record that: ' . ($r->{'error'} // 'unknown') . '.');
		$reply->($speech);
		$log->info('voice: brain feel "' . $speech . '"');
		return { handled => 1, action => 'feel', said => $speech, feeling => $r };
	}
	# The general data read: the same typed plan engine the Guide's verb route
	# runs, formatted for speech. The answer is a terminal read, so the wrapper
	# caches it and the ledger records it like any other spoken read.
	if ($a eq 'data') {
		my $dev = eval { &subs::device_setter() } || $meta->{'chip_id'} || $meta->{'edt'} || '';
		my $r = eval { &subs::data_action_execute($action, device => $dev) } || {};
		my $speech = $r->{'observation'} || $r->{'error'} || '';
		return undef unless length $speech;
		$reply->($speech);
		$log->info('voice: brain data ' . ($r->{'ok'} ? 'ran' : 'failed') . ' "' . $speech . '"');
		return { handled => 1, action => 'data', said => $speech, data => $r,
			(!$r->{'ok'} && $r->{'error'} ? (error => $r->{'error'}) : ()) };
	}
	# The app-action bridge: one declared action of the app this turn was scoped
	# to. The executor holds the closed registry and the app's own route, checks
	# visibility, and speaks a summary. A write is only proposed here: voice has
	# no follow-up turn, so it runs only when the house has turned the
	# Confirmation Requirement off.
	if ($a eq 'app') {
		# A Clock notification's time is resolved from the words, never the
		# model's epoch arithmetic; no readable time is a question.
		$action = &subs::guide_notification_action($action, $text);
		if (($action->{'action'} // '') eq 'ask') {
			my $speech = $action->{'text'} || 'When should I set that notification?';
			$reply->($speech);
			$log->info('voice: brain asked "' . $speech . '"');
			return { handled => 1, action => 'ask', said => $speech };
		}
		my $r = eval { &Manager::app_action_execute(&subs::controller_builder(), $action, {
			voice => 1,
			voice_controls => $controls,
			# The held write is keyed to the watch that heard the proposal, so the
			# staging turn must name the same chip the next turn will present.
			chip_id => ($meta->{'chip_id'} // ''),
			# The scope is a prompt hint, never a ceiling: the same action the
			# typed Guide would run must not be refused because the word matcher
			# chose another topic. The action's own app is already carried here.
			scope_app => '',
		}) } || {};
		my $speech = $r->{'speech'} || $r->{'error'} || '';
		return undef unless length $speech;
		$reply->($speech);
		$log->info('voice: brain app ' . ($r->{'ok'} ? 'ran' : ($r->{'confirm'} ? 'confirm' : 'refused')) . ' "' . $speech . '"');
		return { handled => 1, action => 'app', said => $speech, app_action => $r };
	}
	# find answers "when did I last ..." and "where is ..." from the house's own
	# records. It is the first read the funnel adds beyond the old voice set.
	if ($a eq 'find') {
		my $q = $action->{'query'} // '';
		return undef unless length $q;
		my $r = eval { &Manager::help_search($q, $meta->{'chip_id'}) } || {};
		my $summary = eval { &Manager::help_search_summary($r) } || '';
		my $speech = (length $summary && $summary ne 'nothing found')
			? $summary
			: 'I found nothing for ' . $q . '.';
		$reply->($speech);
		$log->info('voice: brain find "' . $speech . '"');
		return { handled => 1, action => 'find', said => $speech, found => $r };
	}
	# stop is the same write the watch's stop command makes, but named by the
	# Guide instead of the start/stop grammar.
	if ($a eq 'stop') {
		my $app = &subs::unformat_name($action->{'app'} // '');
		return undef unless length $app;
		my $did = eval { &subs::voice_command_apply($app, 'off', $meta) };
		return undef unless defined $did;
		my $nothing = (ref $did eq 'HASH' && exists $did->{'appointment_written'}
			&& !$did->{'appointment_written'} && !$did->{'refused'}) ? 1 : 0;
		my $speech = $nothing
			? ('There was nothing running for ' . &subs::format_name($app) . ' to stop.')
			: ('Stopped ' . &subs::format_name($app) . '.');
		$reply->($speech);
		$log->info('voice: brain stop ' . $app);
		return { handled => 1, action => 'stop', app => $app, said => $speech,
			($nothing ? (error => 'nothing running') : ()) };
	}
	# "tell the table to ..." - the named machine's own Guide reads the words
	# there, over the peer rail. The name is resolved here, with the same helper
	# the Network panel's command box uses.
	if ($a eq 'remote') {
		my $machine = $action->{'machine'} // $action->{'target'} // '';
		my $relay = $action->{'text'} // $action->{'command'} // '';
		return undef unless length $machine && length $relay;
		my $uuid = eval { &Manager::remote_machine_by_words($machine) } || '';
		unless (length $uuid) {
			my $speech = 'I do not know a machine called ' . $machine . '.';
			$reply->($speech);
			return { handled => 1, action => 'remote', said => $speech };
		}
		my $r = eval { &Manager::remote_command_send({
			uuid => $uuid, text => $relay,
			# a voice turn waits less than the panel: a sleeping peer cannot answer
			# before the person has moved on.
			inactivity_timeout => 10, request_timeout => 12,
		}) } || {};
		my $speech = $r->{'observation'} || $r->{'error'} || '';
		return undef unless length $speech;
		$reply->($speech);
		$log->info('voice: brain remote ' . $machine . ' ("' . $speech . '")');
		return { handled => 1, action => 'remote', said => $speech, remote => $r };
	}
	# the acting verbs the server can run itself: measure/where read our own
	# records, play_music/open_app/close_app reach the open JawnOS tabs over the
	# socket, and the newer tool verbs (show a place, open the gallery, translate)
	# run in the same server executor. A page turn has no attached window here,
	# so its executor answer is empty and the turn is left for the note fallback.
	if ($a eq 'measure' || $a eq 'where_when' || $a eq 'play_music'
		|| $a eq 'open_app' || $a eq 'close_app'
		|| $a eq 'show_place' || $a eq 'open_gallery'
		|| $a eq 'translate' || $a eq 'translate_languages'
		|| $a eq 'lookup' || $a eq 'page' || $a eq 'translate_page') {
		my $obs = eval { &Manager::remote_command_execute(&subs::controller_builder(), $action) };
		if ((!defined $obs || !length $obs) && $a eq 'page') {
			# A voice turn has no page form of its own, but the screen may be
			# attached to a window's page agent. Send the page request there the
			# way an approved gesture is sent.
			my $p = { %{$action} };
			my $target = eval { &subs::activity_most_recent('') } || '';
			if (length $target) {
				$p->{'device_uuid'} = $target;
				eval { require Websocket; 1 };
				my $sent = eval { &Websocket::send('server', {
					console => &Websocket::console_command('pageAgentRun', $p),
				}) };
				$obs = 'Sent that to the screen.' if $sent;
			}
		}
		return undef unless defined $obs && length $obs;
		$reply->($obs);
		$log->info('voice: brain ' . $a . ' (' . $obs . ')');
		return { handled => 1, action => $a, observation => $obs };
	}
	# The rest of the local Guide's vocabulary: the declared reads that run as GET
	# routes in the browser (weather, history, person, place, media, note, task,
	# travel, records, brief), the server-side reads (money, capabilities,
	# request_tool) and an approved binding. One executor serves the screen and the
	# voice. A string is the answer to speak; a hash with confirm/staged is a write
	# already held for the next "yes" through the same app_action_pending_store row
	# the app tool uses, so the wrist cannot certify a write in the same breath.
	if ($live->{$a} || $binding_name{$a}) {
		my $r = eval { &Manager::guide_verb_execute(&subs::controller_builder(), $action, {
			voice => 1,
			voice_controls => $controls,
			chip_id => ($meta->{'chip_id'} // ''),
			scope_app => '',
		}) };
		if (ref $r eq 'HASH') {
			# A learned reading declared as a definition comes back as a page
			# gesture for the browser. A voice turn has no browser loop, so send
			# it to the screen the way an approved gesture is sent.
			if (ref $r->{'gesture'} eq 'HASH') {
				my $g = { %{ $r->{'gesture'} } };
				my $target = eval { &subs::activity_most_recent('') } || '';
				$g->{'device_uuid'} = $target if length $target;
				eval { require Websocket; 1 };
				eval { &Websocket::send('server', { console => &Websocket::console_command('pageAgentRun', $g) }) };
				my $gspeech = $r->{'speech'} || 'I sent that to the screen.';
				$reply->($gspeech);
				$log->info('voice: brain ' . $a . ' gesture sent to the screen');
				return { handled => 1, action => $a, said => $gspeech, gesture => 1 };
			}
			my $speech = $r->{'speech'} || $r->{'error'} || '';
			return undef unless length $speech;
			$reply->($speech);
			if ($r->{'volatile'}) {
				# Screen context is ephemeral: never write its text to the log,
				# answer cache or Guide turn ledger.
				$log->info('voice: brain ' . $a . ' (not saved)');
				return { handled => 1, action => $a, said => $speech, volatile => 1 };
			}
			$log->info('voice: brain ' . $a . (defined $r->{'staged'} ? ' held' : ' ran') . ' "' . $speech . '"');
			my $out = { handled => 1, action => $a, said => $speech };
			$out->{'staged'} = $r->{'staged'} if defined $r->{'staged'};
			$out->{'app_action'} = $r if $r->{'confirm'} || defined $r->{'staged'};
			return $out;
		}
		if (defined $r && length $r && $r !~ /^no such command:/) {
			$reply->($r);
			$log->info('voice: brain ' . $a . ' (' . $r . ')');
			return { handled => 1, action => $a, observation => $r };
		}
	}
	# anything else: undef lets the note fallback keep the transcript
	return undef;
}

# A voice clip is the moment before a spoken reply. Ask the Crew to warm a
# Piper model now, in the background, so the render after whisper and the Guide
# does not pay the model load - the whole point of a repeat reply being fast.
# Best effort only: the turn never waits on it, and a peer with piper is warmed
# exactly the same way as this machine's own demand loop.
sub voice_warm_piper {
	eval { require './perl/crew.pl' } unless defined &crew::dispatch;
	return 0 unless defined &crew::dispatch;
	# The warm-up is a child process. A platform without fork would run the
	# peer HTTP call inline and make the turn wait, so it keeps the cold path.
	return 0 unless JawnOS::Platform::use_fork();
	my $now = time();
	return 0 if $warm_piper_at && $now - $warm_piper_at < 20;
	$warm_piper_at = $now;
	# A machine with its own piper touches the marker here too, so its demand
	# loop starts even if the Crew dispatch below finds nothing to place.
	eval { &subs::piper_server_wanted(1) } if eval { length &subs::say_piper_binary() };
	&subs::subprocessor(sub {
		eval { &crew::dispatch('say.warm', {}); 1 };
	}, { name => 'say warm', fork => 1, args => {} });
	return 1;
}

sub voice_ingest {
	# Audio -> text -> action. The single entry both the WiFi route and the BLE
	# bridge funnel into; the caller says whether its bytes are the whole-clip file
	# or the stream, because which copy is the truth depends on what was recorded.
	my ($raw, $meta) = @_;
	$meta ||= {};
	# The watch stamps the clip with its own clock in epoch SECONDS
	# (timestamp_maker in jw.ino). Everything downstream - appointment_writer,
	# notes, guide_when_ms - wants epoch ms, so a bare seconds stamp filed the
	# appointment at the start of the epoch (a 'start email test' landed in 1970).
	# Normalize once here. The raw seconds ride along as ts_watch: the voice_done
	# ack must echo the watch's own clock, because the watch compares the echo
	# against voice_clip_ts - ms would never match and its clip would never delete.
	if (($meta->{'ts'} || 0) && (0 + $meta->{'ts'}) < 100000000000) {
		$meta->{'ts_watch'} = 0 + $meta->{'ts'};
		$meta->{'ts'} = $meta->{'ts_watch'} * 1000;
	}
	# Which copy of the clip is the truth differs by what was recorded. A memo has
	# two copies in flight (the always-on stream and the whole-clip file the watch
	# keeps as a fallback), and only the file is complete enough to be the
	# transcript: a streamed memo is deferred here, before whisper, before an ack,
	# so the file is the one that is filed. The trade a person must know: a memo
	# whose file never ships is not filed at all - but the watch retries the file,
	# and the stream no longer acks a memo, so nothing is deleted before it lands.
	my $mode   = $meta->{'voice'} || '';
	my $source = $meta->{'source'} || 'file';
	$meta->{'source'} = $source;
	# Arrival, before anything decides to drop the clip: source, mode, and what
	# the bytes actually are. This one line separates "never arrived" from
	# "arrived but silent" in the next Rec/Com report, which whisper's stock
	# hallucination alone cannot do.
	$log->info('voice: arrival source=' . $source
		. ' mode=' . (length($mode) ? $mode : '-')
		. ' chip=' . ($meta->{'chip_id'} // '-')
		. ' ts=' . ($meta->{'ts_watch'} // $meta->{'ts'} // '-')
		. ' ' . &subs::voice_clip_shape($raw)) if $log;
	# The house padlock is the one lock the house and its devices share. While it
	# is locked the watch and the deck may not start a movement, file a memo or run
	# a command: refuse the clip before whisper (no cost, no write) and answer the
	# device. This is not the per-app media padlock - gallery, music, folders and
	# health keep their own screen lock - and not the private place's reveal.
	if (eval { &Manager::padlock_global_locked() }) {
		$log->info('voice: refused, the house is locked (chip=' . ($meta->{'chip_id'} // '-')
			. ' mode=' . (length($mode) ? $mode : '-') . ')') if $log;
		my $speech = 'The house is locked.';
		my $who = $meta->{'chip_id'} // '';
		eval { &subs::voice_last_reply_store($meta, $speech) };
		if (length $who) { &subs::watch_reply($meta, $speech); }
		else { &subs::say_it($speech); }
		eval { &subs::voice_clip_ack($meta) };
		return { status => 'locked', said => $speech };
	}
	# One ledger line per stage, so "it took 30 s" can be answered without
	# guessing. The watch stamps the clip when the person STARTED speaking
	# (ts), so since_onset is the wall clock the person actually feels; the
	# caller's t_arrival separates the network from whisper and the Guide.
	my $t0 = (defined $meta->{'t_arrival'} && $meta->{'t_arrival'})
		? $meta->{'t_arrival'} : &subs::rightNow();
	my $timing = sub {
		my ($stage, $extra) = @_;
		my $now = &subs::rightNow();
		my $onset = (defined $meta->{'ts'} && $meta->{'ts'}) ? ($now - $meta->{'ts'}) : undef;
		$log->info('voice: timing stage=' . $stage
			. ' chip=' . ($meta->{'chip_id'} // '-')
			. ' source=' . $source
			. ' since_onset=' . (defined $onset ? $onset : '-') . 'ms'
			. ' since_arrival=' . ($now - $t0) . 'ms'
			. ((defined $extra && length $extra) ? ' ' . $extra : ''));
	};
	if ($mode eq $VOICE_NOTE_MODE && $source eq 'stream') {
		$log->info('voice: memo streamed; waiting for the whole-clip file (chip=' . ($meta->{'chip_id'} // '-') . ')') if $log;
		return { status => 'deferred' };
	}
	# A command is the opposite: whichever copy arrives first wins. Claim the clip
	# once here, before paying for whisper - the same clip over both transports (a
	# WiFi file after a BLE stream, or the reverse) would otherwise run the
	# person's command twice. A memo is not claimed: its file still follows the
	# deferred stream above and must be allowed through.
	if ($mode ne $VOICE_NOTE_MODE) {
		# Two devices that heard the same utterance but could not claim (no
		# radio, a hub that was down) still must not both answer. The first clip
		# in the group owns the room for a few seconds; the second is yielded
		# before whisper and acknowledged so the device drops its copy.
		my $guard = eval { &subs::voice_claim_ingest_guard($meta->{'chip_id'}, $meta->{'group'}, $meta->{'ts'}) };
		if (ref $guard eq 'HASH' && $guard->{'yield'}) {
			$log->info('voice: clip yielded to ' . ($guard->{'holder'} // '?')
				. ' (chip=' . ($meta->{'chip_id'} // '-') . ' mode=' . $mode
				. ' source=' . $source . ')') if $log;
			&subs::voice_clip_ack($meta);
			return { status => 'yielded', holder => ($guard->{'holder'} // '') };
		}
	}
	if ($mode ne $VOICE_NOTE_MODE
		&& !&subs::voice_clip_fresh($meta->{'chip_id'}, $meta->{'ts'})) {
		$log->info('voice: duplicate clip dropped (chip=' . ($meta->{'chip_id'} // '-')
			. ' mode=' . $mode . ' source=' . $source . ')') if $log;
		return { status => 'duplicate' };
	}
	if ($mode ne $VOICE_NOTE_MODE) {
		&subs::voice_warm_piper();
	}
	my $text = &subs::whisper_transcribe($raw, undef, $meta->{'edt'} || 'watch');
	if (!$text) {
		$log->info('voice: stt empty (chip=' . ($meta->{'chip_id'} // '-')
			. ' mode=' . ($mode || '-') . ' source=' . $source . ')') if $log;
		$timing->('silence');
		return { status => 'silence' };
	}
	$timing->('asr');
	$log->info('voice: heard "' . $text . '"');
	# The acoustic half of the turn, from the whole clip the watch sent. A stream
	# fragment is not a complete signal, so it is skipped; a non-WAV clip has no
	# prosody. The result rides on the turn's meta for a feeling to store.
	# A watch/deck whole clip is the `recording` source: the log and a spoken
	# feeling both honour the person's source choice.
	$meta->{'prosody_source'} = 'recording';
	if ($source ne 'stream' && defined $raw && length $raw && substr($raw, 0, 4) eq 'RIFF') {
		my $p = eval { &subs::voice_prosody($raw) };
		if (ref $p eq 'HASH' && $p->{'ok'}) {
			$meta->{'prosody'} = $p;
			# Every turn leaves its energy in the log, not only a spoken feeling,
			# so an unspoken low day can be noticed later.
			eval { &subs::health_prosody_log($p, $meta) };
		}
	}
	# Who is speaking: a hint from the whole clip, never a gate. It runs only
	# when a profile is enrolled and the embedder is staged, and a score below
	# the threshold names nobody. The house lock already refused the clip above,
	# and the policy gate still decides what the turn may do (docs/voice-speaker.md).
	if ($source ne 'stream' && defined $raw && length $raw && substr($raw, 0, 4) eq 'RIFF'
		&& eval { &subs::voice_speaker_enabled() }) {
		my $match = eval { &subs::voice_speaker_measure($raw) };
		$meta->{'speaker'} = $match
			if ref $match eq 'HASH' && $match->{'ok'} && ($match->{'profiles'} // 0) > 0;
	}
	# The watch's Rec button records a memo, not a command: file it in Notes and
	# stop. It is the one path that turns speech into a note now.
	if ($mode eq $VOICE_NOTE_MODE) {
		if (&subs::voice_note_store($text, $meta->{'ts'}, $meta->{'chip_id'})) {
			&Websocket::send('tab', { console => &Websocket::console_command('notesReload')});
			&subs::voice_clip_ack($meta);
			$timing->('note');
			return { status => 'note', said => $text };
		}
		$log->info('voice: note not stored ("' . $text . '")') if $log;
		$timing->('note_empty');
		return { status => 'note_empty', said => $text };
	}
	# "Only answer when it's me" (Sound app's wake row): on a command or request,
	# the diarized speaker clusters must match the house owner's enrolled voice.
	# A refused turn is acknowledged so the device drops its clip; a memo above
	# was already filed. Non-authentication policy gate.
	if (eval { &subs::voice_print_only_me_on() }) {
		my $gate = eval { &subs::voice_print_owner_gate($raw) };
		$gate = { ok => 0, allowed => 0, reason => 'gate_failed' } unless ref $gate eq 'HASH';
		unless ($gate->{'allowed'}) {
			$log->info('voice: only-me gate refused (chip=' . ($meta->{'chip_id'} // '-')
				. ' reason=' . ($gate->{'reason'} // '?') . ')') if $log;
			&subs::voice_clip_ack($meta);
			$timing->('gate_refused', 'reason=' . ($gate->{'reason'} // '?'));
			return { status => 'gate_refused', reason => ($gate->{'reason'} // ''), said => '' };
		}
	}
	# A wake-word capture already consumed the phrase on the watch, so its
	# transcript is the command itself; a VAD capture must still open with the
	# phrase, so a stray "start" in the room does nothing. Command first: a
	# recognised start/stop with a target we know runs exactly as before. Anything
	# else addressed to us goes to the Guide - only the Rec button makes a note.
	my $wake_optional = ($mode ne '' && $mode ne 'vad');
	my $cmd = &subs::voice_command_parse($text, $wake_optional);
	my $addressed = $wake_optional || (($cmd->{'status'} || '') ne 'no_wake');
	# A held write is the house's own question, so its answer is addressed even
	# in a capture mode that still asks for a wake phrase on a new command. The
	# brain takes and clears it; here we only decide whether to hand it the text.
	$addressed ||= eval { &Manager::app_action_pending_peek({ chip_id => ($meta->{'chip_id'} // '') }) } ? 1 : 0;
	if (($cmd->{'status'} || '') eq 'ok') {
		# Match the target against the apps the system actually knows (the settings
		# table), not the static known_appts list - the user's apps (breakfast,
		# music, ...) live in the database. The helper matches the plain key, the
		# spelled-out name, and then a unique sound-alike the speech-to-text spelled
		# differently ("Anzuko" for anzupgo).
		my $app = &subs::voice_command_app_find($cmd->{'target'});
		if (defined $app && length $app) {
			my $applied = eval { &subs::voice_command_apply($app, $cmd->{'want'}, $meta) };
			unless (defined $applied) {
				$log->error('voice: apply failed for ' . $app . ': ' . ($@ || 'unknown'));
				return { status => 'apply_failed', app => $app, said => $text };
			}
			$log->info('voice: ' . $app . ' -> ' . $cmd->{'want'} . ' (' . $text . ')');
			# A Com clip is a spoken command, so a recognised movement answers
			# too: the watch shows the words and speaks them. The answer names
			# what the app actually holds now; a write that did not land (or a
			# stale peer) is reported instead of a claimed state.
			my $state = (ref $applied eq 'HASH' && defined $applied->{'state'})
				? $applied->{'state'} : $cmd->{'want'};
			my $speech = ($state eq $cmd->{'want'})
				? &subs::format_name($app) . ($state eq 'on' ? ' on.' : ' off.')
				: 'I could not ' . ($cmd->{'want'} eq 'on' ? 'start ' : 'stop ') . &subs::format_name($app) . '.';
			my $who = $meta->{'chip_id'} // '';
			eval { &subs::voice_last_reply_store($meta, $speech) };
			unless (&subs::guide_speech_muted()) {
				if (length $who) { &subs::watch_reply($meta, $speech); }
				else { &subs::say_it($speech); }
			}
			# The command consumed the clip: tell the watch to drop its copy. The
			# arrival receipt (voice_recv) stops the retry, but only voice_done
			# deletes the file - a command used to leave every clip on disk.
			&subs::voice_clip_ack($meta);
			$log->info('voice: command reply "' . $speech . '"') if $log;
			$timing->('command', 'app=' . $app . ' want=' . $cmd->{'want'});
			return { status => 'done', app => $app, want => $cmd->{'want'}, said => $text, reply => $speech };
		}
		# The verb was heard but no app matches the target: fall through to the
		# Guide so "start a conversation about the roof" is answered, not dropped.
		$log->info('voice: no app for "' . $cmd->{'target'} . '" (' . $text . ')');
	}
	else {
		$log->info('voice: ' . ($cmd->{'status'} || '?') . ' (' . $text . ')');
	}

	# Anything addressed to us that we could not run goes to the Guide. The clip
	# is consumed either way: the Guide's window may be closed and its model
	# absent, and that is not the watch's reason to keep retrying it.
	if ($addressed) {
		&subs::guide_set_message($text, $meta);
		my $brain = eval { &subs::voice_brain($text, $meta) };
		my $handled = ($brain && ref $brain eq 'HASH' && $brain->{'handled'}) ? 1 : 0;
		$log->info($handled ? 'voice: brain handled "' . $text . '"' : 'voice: guide left "' . $text . '"');
		&subs::voice_clip_ack($meta);
		$timing->($handled ? 'brain' : 'guide');
		return { status => ($handled ? 'brain' : 'guide'), said => $text,
			($handled ? %{$brain} : ()) };
	}
	# A VAD clip of the room (no phrase) is not addressed: nothing to do.
	$timing->('unaddressed');
	return $cmd;
}

sub event_duplicate {
	# True when this physical event was already applied a moment ago. Two bridge
	# radios (or an older board that ran both of its input scanners) can deliver
	# the same movement twice; acting on it twice is a toggle that flashes and a
	# relay that clicks. Key on the board, the component and the state, never on
	# the arrival time. A person cannot complete a full off/on cycle inside the
	# window, so a real second press is never swallowed.
	my ($key, $ttl) = @_;
	$ttl = 2 unless defined $ttl;
	my $now = time();
	foreach my $k ( keys %ble_event_seen ) {
		delete $ble_event_seen{$k} if $now - $ble_event_seen{$k} > 10;
	}
	return 1 if $ble_event_seen{$key} && $now - $ble_event_seen{$key} < $ttl;
	$ble_event_seen{$key} = $now;
	return 0;
}

1;
