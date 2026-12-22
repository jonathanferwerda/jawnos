package subs;

# Say: extracted from subroutines.pl (package subs). Loaded on
# demand by lib/JawnOS/Domain/Loader.pm.
use strict;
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
use Fcntl qw(:flock);
use File::Copy;
use File::Find;
use File::Path;
use File::Slurp;
use File::Spec ();
use JawnOS::Platform ();
use JawnOS::Platform::Audio ();
use IO::Select;
use IPC::Open2;
use JSON::PP ();
use List::Util qw(shuffle);
use MIME::Base64;
use Math::Trig qw(cartesian_to_spherical spherical_to_cartesian great_circle_distance rad2deg deg2rad great_circle_bearing great_circle_direction great_circle_destination);
use Mojo::IOLoop;
use Mojo::JSON qw(decode_json encode_json);
use Mojo::Util qw/md5_sum xml_escape html_unescape term_escape quote unquote secure_compare url_escape url_unescape network_contains punycode_decode punycode_encode b64_decode b64_encode/;
use POSIX ();   # mktime: a local-time epoch that still predates 1970
use Text::Unidecode;
use Time::Duration;
use Time::HiRes qw(gettimeofday time);
use Time::Local;
use Time::Piece;
use Unicode::Normalize qw(NFC);

our $config;
our $database;
our $device;
our $device_bridge_memo;
our $device_bridge_seq;
# The pid that opened the socket. A forked worker inherits the handle, and two
# processes reading one stream take each other's replies.
our $device_bridge_sock_pid;
our $device_bridge_sock;
our $gb;
our $log;
our %m;
our $say_quiet;

sub say_voice_spec {
	my $pick = shift;
	foreach my $v ( &subs::say_voices() ) {
		return $v if $v->{'value'} eq $pick;
	}
	# A cloud voice chosen from the TTS options (ai_tts_options):
	# "cloud:provider:model". The picker lists the label; the synth path needs
	# only the embedded provider:model.
	if (defined $pick && $pick =~ /^cloud:(.+)$/ && length $1) {
		return { value => $pick, label => $1, engine => 'cloud', model => $1 };
	}
	return undef;
}

# The local voice spoken when the chosen voice cannot answer (a cloud voice
# rate-limited or down): the misc say_voice_fallback setting when it names a
# staged piper voice, else the house default. An unset, unknown or unstaged
# fallback is the default, never silence.
sub say_fallback_voice {
	my $pick = eval { &subs::misc_setting('say_voice_fallback') };
	if (defined $pick && length $pick) {
		my $spec = &subs::say_voice_spec($pick);
		if ($spec && (($spec->{'engine'} || '') eq 'piper')) {
			my $model = &subs::voices_dir() . '/' . $spec->{'model'} . '.onnx';
			return $pick if -e $model;
		}
	}
	return &subs::say_default_voice();
}

# Where the piper binary is on this device. It is arch-specific, so the voice
# sync never carries it - only the models (which are arch-independent). The
# dependency step's copy wins, then a piper on PATH; the repo's own bundle is the
# desktop last resort (on the phone it is the wrong architecture).
sub say_piper_binary {
	if ($device eq 'mobile') {
		# The app runtime's APK carries the patched glibc piper CLI (bin/piper);
		# prefer it to the bundle's stock binary when its glibc loader is present.
		my $loader = &subs::home('~/../usr/bin/ld-linux-aarch64.so.1');
		if (-x $loader) {
			my $apk = JawnOS::Platform::tool_path('piper');
			return $apk if defined $apk && length $apk;
		}
	}
	# installed by the dependency step (scripts/jawnos_deps.pl --extras); a glibc
	# build, run through the APK's glibc loader on Android (see say_piper_argv)
	my $installed = &subs::home('~/.local/share/jawnos/piper/piper');
	return $installed if -x $installed;
	# a piper on PATH (a distribution package, or a Termux install)
	my $onpath = JawnOS::Platform::tool_path('piper');
	return $onpath if $onpath;
	# the copy staged in the repo's blob store (fine on a desktop)
	return '' if $device eq 'mobile';
	my $bundled = &subs::voices_dir() . '/piper/piper';
	return $bundled if -x $bundled;
	return '';
}

# Piper has no emotion model; these are its only delivery levers, chosen by a
# named mood. A person sets `say_prosody` (Configure, Misc, Speech); empty means
# off, so nothing changes until someone turns it on. Keep the numbers close to
# neutral - the point is a little life, and a high noise_scale or a very slow
# length_scale trades naturalness for artifacts.
our %say_prosody_profiles = (
	natural => { length_scale => 1.00, noise_scale => 0.70, noise_w => 0.82, sentence_silence => 0.20 },
	warm    => { length_scale => 1.03, noise_scale => 0.72, noise_w => 0.84, sentence_silence => 0.30 },
	calm    => { length_scale => 1.08, noise_scale => 0.66, noise_w => 0.78, sentence_silence => 0.42 },
	excited => { length_scale => 0.96, noise_scale => 0.76, noise_w => 0.86, sentence_silence => 0.14 },
	sad     => { length_scale => 1.10, noise_scale => 0.64, noise_w => 0.76, sentence_silence => 0.46 },
);

# The mood this machine speaks with, or '' for off. Precedence:
#   - unset or empty   -> no prosody (opt-in; Piper's own defaults)
#   - off / none       -> no prosody (explicit disable)
#   - a named profile  -> that manual profile wins
#   - persona          -> the Guide's own mood, via the_jawn_mood_voice(),
#                         falling back to natural when it has none to give
#   - anything else    -> no prosody
# Read through an eval because a render can run where no database answers (a
# unit test, a boot-time chime), and the voice must still speak there - just at
# Piper's own defaults. The persona read is guarded the same way so a render
# with no persona module still speaks.
sub say_prosody_profile {
	my $value = eval { &subs::misc_setting('say_prosody') };
	return '' unless defined $value && length $value;
	$value = lc $value;
	return '' if $value eq 'off' || $value eq 'none';
	if ($value eq 'persona') {
		my $mood = eval { &subs::the_jawn_mood_voice() };
		$mood = lc $mood if defined $mood && length $mood;
		return (defined $mood && exists $say_prosody_profiles{$mood}) ? $mood : 'natural';
	}
	return exists $say_prosody_profiles{$value} ? $value : '';
}

# The Piper CLI arguments for a mood, in the C++ build's own spelling
# (--length_scale, not --length-scale). Empty for '' or an unknown name.
sub say_prosody_flags {
	my ($profile) = @_;
	return () unless defined $profile && length $profile;
	my $p = $say_prosody_profiles{ lc $profile };
	return () unless $p;
	return (
		'--length_scale',     $p->{'length_scale'},
		'--noise_scale',      $p->{'noise_scale'},
		'--noise_w',          $p->{'noise_w'},
		'--sentence_silence', $p->{'sentence_silence'},
	);
}

# One short instruction line per profile, for the OpenAI models that accept
# free-form delivery directions. Kept close to the Piper profiles' intent so the
# local voice and the cloud voice colour the same mood the same way.
my %say_cloud_mood_instructions = (
	natural => 'Speak naturally and clearly, at an easy pace.',
	warm    => 'Speak warmly, with a friendly, gentle tone.',
	calm    => 'Speak calmly and slowly, with steady pauses.',
	excited => 'Speak with bright, upbeat energy.',
	sad     => 'Speak softly, with a low, subdued tone.',
);

# The mood options a cloud speech model understands, from the same profile the
# local voice uses. Only OpenAI's speech endpoint takes these: a speed factor
# derived from the profile's length_scale (a longer scale means slower speech),
# and, for gpt-4o-mini-tts, a short delivery instruction. Everything else -
# Groq, Cloudflare's MeloTTS and Deepgram Aura - gets an empty hash: those
# providers expose no speed or style field, and a mood may not invent one.
sub say_cloud_mood_options {
	my ($model, $profile) = @_;
	return {} unless defined $profile && !ref $profile && length $profile;
	$profile = lc $profile;
	my $p = $say_prosody_profiles{$profile};
	return {} unless $p;
	my ($provider, $real) = &subs::ai_tts_provider($model);
	return {} unless defined $provider && $provider eq 'openai';
	my $length = $p->{'length_scale'};
	my $speed = (defined $length && $length > 0) ? 1 / $length : 1;
	$speed = 0.9 if $speed < 0.9;
	$speed = 1.1 if $speed > 1.1;
	my %opts = ( speed => $speed );
	if (defined $real && $real =~ /gpt-4o-mini-tts/) {
		my $instructions = $say_cloud_mood_instructions{$profile};
		$opts{'instructions'} = $instructions if defined $instructions && length $instructions;
	}
	return \%opts;
}

# How a mood is dressed once rendered, as one ffmpeg -af chain: trim rumble and
# fizz, even the level, and warm the low mids a little. '' when the mood is off,
# so the caller keeps the raw Piper clip. Offline only: the audio engine is a
# live mixer (record/play/listen/patch), not a file transformer.
sub say_post_filter_chain {
	my ($profile) = @_;
	return '' unless defined $profile && length $profile;
	return '' unless $say_prosody_profiles{ lc $profile };
	return 'highpass=f=85,lowpass=f=11000,acompressor=threshold=-20dB:ratio=2.5:attack=8:release=180:makeup=1.5,equalizer=f=220:t=q:w=1.0:g=0.8';
}

# What espeak will read, made friendlier for a voice than a screen: no markdown
# markers read aloud, dashes and ellipses as the pauses they are, and a sentence
# that ended without punctuation given one so the last word lands. Empty input
# stays empty; the caller falls back to the raw text when this is ''.
sub say_shape_text {
	my ($text) = @_;
	return '' unless defined $text && length $text;
	my $t = $text;
	$t =~ s/\r\n?/\n/g;
	$t =~ s/\s+/ /g;
	$t =~ s/\*\*([^*]+)\*\*/$1/g;
	$t =~ s/(?<!\*)\*([^*\n]+)\*(?!\*)/$1/g;
	$t =~ s/`([^`]+)`/$1/g;
	$t =~ s/\s*[\x{2014}\x{2013}]\s*/, /g;
	$t =~ s/(?:\.{3,}|\x{2026})/,/g;
	$t =~ s/\s+([,.;:!?])/$1/g;
	$t =~ s/^\s+|\s+$//g;
	$t =~ s/[\s,;:]+$//;
	$t .= '.' if length $t && $t !~ /[.!?]$/;
	return $t;
}

# A reply split into the sentences Piper will read. A mood paces a multi-
# sentence reply one sentence at a time, so this is the seam. Pure: no shaping,
# no trimming beyond whitespace. Fewer than two sentences returns an empty list,
# which tells the caller to keep the whole reply in one render.
sub say_split_sentences {
	my ($text) = @_;
	return () unless defined $text && length $text;
	my @out;
	foreach my $part (split /(?<=[.!?])\s+/, $text) {
		$part =~ s/^\s+|\s+$//g;
		push @out, $part if length $part;
	}
	return () unless scalar @out >= 2;
	return @out;
}

# The command that runs piper here, engine only (say_it appends the model and
# output args). A glibc-built bundle cannot exec directly under the app
# runtime's bionic libc: the APK ships the glibc loader (bin/ld-linux-aarch64.so.1)
# and the glibc libs it loads (libexec/glibc), so the bundle runs through that
# loader with both library directories on --library-path. A Termux host without
# those falls back to its glibc-runner launcher; a desktop runs piper directly.
sub say_piper_argv {
	my $piper = &subs::say_piper_binary();
	return () unless $piper;
	if ($device eq 'mobile') {
		my $installed = &subs::home('~/.local/share/jawnos/piper/piper');
		my $apk = JawnOS::Platform::tool_path('piper');
		if ($piper eq $installed
			|| (defined $apk && length $apk && $piper eq $apk)) {
			my $loader = JawnOS::Platform::tool_path('ld-linux-aarch64.so.1');
			$loader = $ENV{'PREFIX'} . '/bin/ld-linux-aarch64.so.1'
				if (!defined $loader || !length $loader)
					&& defined $ENV{'PREFIX'} && length $ENV{'PREFIX'};
			$loader = &subs::home('~/../usr/bin/ld-linux-aarch64.so.1')
				unless defined $loader && length $loader;
			$loader = '' unless defined $loader && length $loader && -x $loader;
			if (length $loader) {
				my $libexec = &subs::say_piper_dir(&subs::say_piper_dir($loader)) . '/libexec/glibc';
					my $piperlib = &subs::say_piper_dir(&subs::say_piper_dir($loader)) . '/libexec/piper';
				my $bundle = &subs::say_piper_dir($installed);
				$bundle = &subs::say_piper_dir($piper) unless -d $bundle;
				return ($loader, '--library-path', join(':', grep { defined $_ && length $_ && -d $_ } ($libexec, $piperlib, $bundle)), $piper)
					if -d $libexec && -d $bundle;
			}
			my $runner = JawnOS::Platform::tool_path('glibc-runner');
			return ($runner, $piper) if $runner;
			# A glibc bundle with no loader here cannot run under bionic; say so
			# rather than handing the caller a binary exec will refuse.
			return ();
		}
	}
	return ($piper);
}

# How to play a finished wav here. Android has no sox audio backend; the app
# plays the clip through the bridge instead, so there is no shell player on a
# handheld and the caller passes an empty command.
sub say_player_command {
	return '' if $device eq 'mobile';
	return join ' ', JawnOS::Platform::Audio::player_argv();
}

# The piper executable's own directory, on either platform: a Windows bundle
# names it with backslashes, and the espeak-ng data sits beside it.
sub say_piper_dir {
	my ($bin) = @_;
	return '' unless defined $bin && length $bin && $bin =~ m{[\\/]};
	(my $dir = $bin) =~ s{[\\/][^\\/]+$}{};
	return $dir;
}

# The piper invocation shared by the local player and the streaming reply:
# (argv, extra args, model path, the model's own sample rate). '' when no piper
# render is possible on this machine.
sub say_piper_parts {
	my ($pick_hint) = @_;
	my $pick = $pick_hint || &subs::misc_setting('say_voice') || &subs::say_default_voice();
	my $spec = &subs::say_voice_spec($pick) || &subs::say_voice_spec(&subs::say_default_voice());
	return () unless $spec && (($spec->{'engine'} || '') eq 'piper');
	my @argv = &subs::say_piper_argv();
	my $model = &subs::voices_dir() . '/' . $spec->{'model'} . '.onnx';
	return () unless scalar @argv && -e $model;
	# a bundle carries its own espeak-ng data; point piper at it (the glibc
	# launcher, unlike a native run, does not find it on its own)
	my $piper_dir = &subs::say_piper_dir($argv[-1] || '');
	my $espeak_dir = ($piper_dir && -d "$piper_dir/espeak-ng-data") ? "$piper_dir/espeak-ng-data" : '';
	unless (length $espeak_dir) {
		my $installed_dir = &subs::say_piper_dir(&subs::home('~/.local/share/jawnos/piper/piper'));
		$espeak_dir = "$installed_dir/espeak-ng-data" if -d "$installed_dir/espeak-ng-data";
	}
	my @espeak = length $espeak_dir ? ('--espeak_data', $espeak_dir) : ();
	# the model's own rate: piper writes raw PCM at it, and ffmpeg needs to know
	my $rate = 22050;
	if (open(my $jf, '<', $model . '.json')) {
		local $/;
		my $cfg = eval { decode_json(<$jf> // '') };
		close $jf;
		$rate = $cfg->{'audio'}->{'sample_rate'} if $cfg && $cfg->{'audio'}->{'sample_rate'};
	}
	return (\@argv, \@espeak, $model, $rate);
}

# Shell-quote one command of a pipeline ("arg with space" -> 'arg with space'),
# so the paths the voice settings name survive the sh -c that runs piper | ffmpeg.
sub pipeline_quote {
	return join ' ', map {
		my $a = defined $_ ? $_ : '';
		$a =~ s/'/'\\''/g;
		"'" . $a . "'";
	} @_;
}

# A synthesized inhale for the gap between sentences, so a paced reply sounds
# breathed rather than stitched. Pink noise through a narrow band is close
# enough at this level, and nothing is sampled or shipped. Returns a WAV path
# the caller unlinks, or '' when ffmpeg cannot build it - the join then runs
# without breaths.
sub say_breath_wav {
	my ($rate, $tmp_dir) = @_;
	$rate = 22050 unless defined $rate && $rate;
	$rate = int $rate;
	my $wav = $tmp_dir . '/jawn_say_breath_' . &subs::random_string_creator(10) . '.wav';
	my $src = "anoisesrc=d=0.12:c=pink:a=0.06:r=$rate";
	my $fx = 'bandpass=f=650:t=q:w=1.2,volume=-3dB,afade=t=in:st=0:d=0.04,afade=t=out:st=0.06:d=0.06';
	my $rc = system('ffmpeg', '-nostdin', '-loglevel', 'error', '-y',
		'-f', 'lavfi', '-i', $src, '-af', $fx,
		'-ar', $rate, '-ac', '1', '-c:a', 'pcm_s16le', $wav);
	return ($rc == 0 && -s $wav) ? $wav : '';
}

# The mood's phrased render: each sentence on its own, a breath between them,
# then the mood's post chain once over the join. Returns 1 when $wav is written,
# 0 when the caller should speak the whole reply in one piper run instead (one
# sentence, or any step failing). The reply must never be lost, so every
# failure here is fail-open; only the temp files it owns are touched, and they
# are always unlinked.
sub say_render_wav_phrased {
	my ($spoken, $argv, $espeak, $model, $rate, $profile, $wav, $tmp_dir) = @_;
	my @sentences = &subs::say_split_sentences($spoken);
	return 0 unless scalar @sentences >= 2;
	my $p = $say_prosody_profiles{ lc $profile } or return 0;
	my @temps;
	my @parts;
	my $i = 0;
	foreach my $sentence (@sentences) {
		my $part = $tmp_dir . '/jawn_say_se_' . &subs::random_string_creator(10) . '.wav';
		push @temps, $part;
		# A small deterministic sway in pace: the same words always land the same
		# way, but the line stops sounding metronomic. sentence_silence is 0
		# because the breaths below are the pauses.
		my $length = sprintf('%.4f', $p->{'length_scale'} * (1 + 0.03 * (($i % 3) - 1)));
		my @flags = (
			'--length_scale',     $length,
			'--noise_scale',      $p->{'noise_scale'},
			'--noise_w',          $p->{'noise_w'},
			'--sentence_silence', 0,
		);
		my $made = 0;
		if (my $pid = open(my $piper_in, '|-', @{$argv}, @{$espeak}, @flags, '-m', $model, '-f', $part)) {
			print {$piper_in} $sentence;
			close $piper_in;
			$made = 1 if -s $part;
		}
		unless ($made) {
			unlink @temps;
			return 0;
		}
		push @parts, $part;
		$i++;
	}
	# One breath file, listed after every sentence but the last.
	my $breath = &subs::say_breath_wav($rate, $tmp_dir);
	push @temps, $breath if length $breath;
	my @files;
	for (my $j = 0; $j <= $#parts; $j++) {
		push @files, $parts[$j];
		push @files, $breath if length $breath && $j < $#parts;
	}
	my $list = $tmp_dir . '/jawn_say_list_' . &subs::random_string_creator(10) . '.txt';
	push @temps, $list;
	my $body = '';
	foreach my $file (@files) {
		(my $q = $file) =~ s/'/'\\''/g;
		$body .= "file '$q'\n";
	}
	my $made = 0;
	if (open(my $list_out, '>', $list)) {
		print {$list_out} $body;
		$made = 1 if close $list_out;
	}
	if ($made) {
		my @cmd = ('ffmpeg', '-nostdin', '-loglevel', 'error', '-y',
			'-f', 'concat', '-safe', '0', '-i', $list);
		my $fx = &subs::say_post_filter_chain($profile);
		if (length $fx) { push @cmd, '-af', $fx; }
		else { push @cmd, '-c', 'copy'; }
		push @cmd, $wav;
		my $rc = system(@cmd);
		$made = ($rc == 0 && -s $wav) ? 1 : 0;
	}
	unlink @temps;
	unlink $wav if !$made && -e $wav;
	return $made;
}

# Piper render to a file (the local player's path). Returns the path of a fresh
# WAV, or '' when no piper render is possible. The caller owns (and unlinks) it.
sub say_render_wav {
	my ($text, $pick_hint) = @_;
	return '' unless defined $text && length $text;
	my ($argv, $espeak, $model, $rate) = &subs::say_piper_parts($pick_hint);
	return '' unless $argv && $model;
	my $tmp_dir = $gb::tmp_dir || JawnOS::Platform::Paths::tmp_dir();
	my $wav = $tmp_dir . '/jawn_say_' . &subs::random_string_creator(10) . '.wav';
	my $profile = &subs::say_prosody_profile();
	my @prosody = &subs::say_prosody_flags($profile);
	my $spoken = $text;
	if (length $profile) {
		my $shaped = &subs::say_shape_text($text);
		$spoken = $shaped if defined $shaped && length $shaped;
	}
	# A mood over a multi-sentence reply is phrased: per-sentence pacing and a
	# breath between. If that path cannot finish, the whole reply is rendered
	# below exactly as it always was.
	if (length $profile
		&& &subs::say_render_wav_phrased($spoken, $argv, $espeak, $model, $rate, $profile, $wav, $tmp_dir)) {
		return $wav;
	}
	my $made = 0;
	# the words go to piper on stdin, so nothing has to be quoted for a shell.
	# no -q: the flag exists in the 1.2.0 build but not in the newer CLI, and
	# an unknown flag is a hard argparse error there.
	if (my $pid = open(my $piper_in, '|-', @{$argv}, @{$espeak}, @prosody, '-m', $model, '-f', $wav)) {
		print {$piper_in} $spoken;
		close $piper_in;
		$made = 1 if -s $wav;
	}
	if ($made) {
		# A mood is dressed here, where the clip is full-band (the streaming
		# path is 8 kHz and loses it). ffmpeg fails soft: a machine without it,
		# or a bad chain, keeps the raw Piper clip rather than losing the reply.
		my $fx = &subs::say_post_filter_chain($profile);
		if (length $fx) {
			my $fxwav = $tmp_dir . '/jawn_say_fx_' . &subs::random_string_creator(10) . '.wav';
			my $ok = system('ffmpeg', '-nostdin', '-loglevel', 'error', '-y', '-i', $wav, '-af', $fx, $fxwav);
			if ($ok == 0 && -s $fxwav) { rename $fxwav, $wav; }
			else { unlink $fxwav; }
		}
	}
	unlink $wav if -e $wav && !$made;
	return $made ? $wav : '';
}

# Send a finished WAV to the browsers on this machine.
#
# Windows has no shell player, so the voice it renders has no sink to fork.
# The frame carries the audio itself - base64 in the message the socket already
# sends - so nothing is served from a directory and nothing outlives the
# utterance. The cap keeps a runaway render out of a socket frame; a normal
# sentence is far under it.
our $say_broadcast_max_bytes = 2 * 1024 * 1024;

sub say_broadcast_wav {
	my ($wav) = @_;
	return 0 unless defined $wav && length $wav && -f $wav && -s $wav;
	my $size = -s $wav;
	if ($size > $say_broadcast_max_bytes) {
		eval { $log->info('say: the clip is too long to send to the browser (' . $size . ' bytes)') } if $log;
		unlink $wav;
		return 0;
	}
	my $bytes = read_file($wav, binmode => ':raw');
	unlink $wav;
	return 0 unless defined $bytes && length $bytes;
	# The notification card already broadcasts through this socket, so the
	# browser hears the voice on the same channel it hears the chime.
	&Websocket::send('server', {
		type => 'speech',
		audio => encode_base64($bytes, ''),
		mime => 'audio/wav',
	});
	return 1;
}

# The browser's voice as it is made: a start frame names the sample rate, each
# chunk carries raw PCM, and an end frame closes it. A page without stream
# support still gets the whole-file `speech` frame from say_broadcast_wav.
sub say_broadcast_pcm_start {
	my ($rate) = @_;
	$rate = 8000 unless defined $rate && $rate =~ /^\d+$/;
	&Websocket::send('server', { type => 'speech_start', rate => $rate });
	return 1;
}

sub say_broadcast_pcm_chunk {
	my ($pcm) = @_;
	return 0 unless defined $pcm && length $pcm;
	&Websocket::send('server', { type => 'speech_chunk', audio => encode_base64($pcm, '') });
	return 1;
}

sub say_broadcast_pcm_end {
	&Websocket::send('server', { type => 'speech_end' });
	return 1;
}

# Cloud speech into the local player at the rate the whole-file path uses.
# Returns 1 when any audio was heard, 0 so say_speak runs that full path.
sub _speak_cloud_to_player {
	my ($text, $spec, $opts, $rate) = @_;
	my @argv = JawnOS::Platform::Audio::player_stream_argv($rate, 1);
	return 0 unless @argv;
	my $player;
	return 0 unless open($player, '|-', @argv);
	my $played = 0;
	local $SIG{'PIPE'} = 'IGNORE';   # a dead sink is not this turn's failure
	&_cloud_pcm_stream($text, $spec->{'model'}, $opts, $rate, sub {
		$played += length $_[0];
		print {$player} $_[0];
	});
	close $player;
	return $played ? 1 : 0;
}

# The same for local piper, whose raw output is already the model's own rate.
sub _speak_piper_to_player {
	my ($text, $pick) = @_;
	my ($argv, $espeak, $model, $rate) = &subs::say_piper_parts($pick);
	return 0 unless $argv && $model;
	my @play = JawnOS::Platform::Audio::player_stream_argv($rate, 1);
	return 0 unless @play;
	my $player;
	return 0 unless open($player, '|-', @play);
	my $played = 0;
	local $SIG{'PIPE'} = 'IGNORE';
	&_piper_pcm_stream($text, $argv, $espeak, $model, $rate, $rate, '', sub {
		$played += length $_[0];
		print {$player} $_[0];
	});
	close $player;
	return $played ? 1 : 0;
}

# No local player (Windows): the page is the speaker, and it takes the same
# start/chunk/end frames as the watch/deck receive over BLE.
sub _speak_cloud_to_browser {
	my ($text, $spec, $opts, $rate) = @_;
	&say_broadcast_pcm_start($rate);
	my $played = 0;
	&_cloud_pcm_stream($text, $spec->{'model'}, $opts, $rate, sub {
		$played += length $_[0];
		&say_broadcast_pcm_chunk($_[0]);
	});
	&say_broadcast_pcm_end();
	return $played ? 1 : 0;
}

sub _speak_piper_to_browser {
	my ($text, $pick) = @_;
	my ($argv, $espeak, $model, $rate) = &subs::say_piper_parts($pick);
	return 0 unless $argv && $model;
	&say_broadcast_pcm_start($rate);
	my $played = 0;
	&_piper_pcm_stream($text, $argv, $espeak, $model, $rate, $rate, '', sub {
		$played += length $_[0];
		&say_broadcast_pcm_chunk($_[0]);
	});
	&say_broadcast_pcm_end();
	return $played ? 1 : 0;
}

# The speaking, with no event loop of its own to reset. say_it runs it in a
# child - a fork on Unix, perl/subprocessor_worker.pl on a box without fork -
# because a request may speak and still have to answer (Leave says goodbye).
# Run inline it would reset the request worker's event loop, and the reply in
# flight would never leave.
# The speech that is speaking now: one small marker file names the say_it
# child (and its process group) so Mute can stop it without touching the rest
# of the tree. A finished child leaves a stale marker; say_mute checks the pid
# and start token and only unlinks it.
sub say_current_path {
	return File::Spec->catfile(JawnOS::Platform::Paths::state_dir(), 'say-current.json');
}

sub say_current_mark {
	my $pid = $$;
	my $start = '';
	eval {
		require JawnOS::Platform::Process;
		$start = JawnOS::Platform::Process::start_time($pid) || '';
	};
	my $pgid = 0;
	eval {
		my $group = getpgrp();
		$pgid = $group if defined $group && $group =~ /^\d+$/ && $group == $pid;
	};
	my $rec = {
		pid => 0 + $pid,
		pgid => 0 + $pgid,
		start => "$start",
		token => &subs::random_string_creator(12),
		at => time(),
	};
	eval {
		my $dir = JawnOS::Platform::Paths::state_dir();
		File::Path::make_path($dir) unless -d $dir;
		write_file(&say_current_path(), { binmode => ':raw' }, encode_json($rec));
	};
	return $rec->{'token'};
}

# Stop the reply speaking now, and tell every page (and the desktop wake
# listener watching voice-mute) to stop too. The next reply still speaks: this
# is a mute of one utterance, not a change to the Speak the replies setting.
sub say_mute {
	my $stopped = 0;
	my $file = eval { &say_current_path() } || '';
	if (length $file && -f $file) {
		my $rec = eval { decode_json(read_file($file, binmode => ':raw') || '') };
		if (ref $rec eq 'HASH' && ($rec->{'pid'} // '') =~ /^\d+$/) {
			my $pid = 0 + $rec->{'pid'};
			if ($pid > 1 && $pid != $$ && eval {
				require JawnOS::Platform::Process;
				JawnOS::Platform::Process::same_process($pid, $rec->{'start'} // '');
			}) {
				my $pgid = (($rec->{'pgid'} // '') =~ /^\d+$/ && $rec->{'pgid'} == $pid) ? 0 + $rec->{'pgid'} : 0;
				my $sent = 0;
				if ($pgid > 1 && $^O ne 'MSWin32') {
					$sent = eval { JawnOS::Platform::Process::signal('TERM', -$pgid) } || 0;
				}
				else {
					$sent = eval { JawnOS::Platform::Process::kill_tree($pid, 'TERM') } || 0;
				}
				$stopped = 1 if $sent;
			}
		}
		unlink $file;
	}
	eval { &Websocket::send('server', { type => 'speech_stop' }) };
	eval {
		# The manager honours XDG_STATE_HOME while the desktop voice listener's
		# systemd unit uses the fixed path, so write the token to both so a
		# mute on either side always reaches the speaker.
		my @dirs = (JawnOS::Platform::Paths::state_dir());
		my $legacy = eval { &subs::home('~/.local/state/jawnos') };
		push @dirs, $legacy if defined $legacy && length $legacy;
		my %seen;
		my $token = time() . '-' . &subs::random_string_creator(10) . "\n";
		foreach my $dir (@dirs) {
			next unless defined $dir && length $dir && !$seen{$dir}++;
			File::Path::make_path($dir) unless -d $dir;
			my $mute = File::Spec->catfile($dir, 'voice-mute');
			my $tmp = $mute . '.tmp.' . $$;
			if (open(my $fh, '>', $tmp)) {
				print {$fh} $token;
				close $fh;
				rename $tmp, $mute;
			}
		}
	};
	return $stopped;
}

sub say_speak {
	my ($text, $voice_override) = @_;
	return unless defined $text && length $text;
	return if eval { &subs::sound_muted_for('speech') };
	&subs::say_current_mark();
	my $pick = $voice_override || &subs::misc_setting('say_voice') || &subs::say_default_voice();
	my $spec = &subs::say_voice_spec($pick) || &subs::say_voice_spec(&subs::say_default_voice());
	# A cloud voice (Configure, Misc, Speech: the TTS options) synthesizes through
	# the provider. On any failure the reply falls through to the house piper.
	if (($spec->{'engine'} || '') eq 'cloud') {
		my $opts = &subs::say_cloud_mood_options($spec->{'model'}, &subs::say_prosody_profile());
		# A local player can start on the first bytes. A mobile device plays a
		# file through its bridge, and a browser that cannot stream falls through
		# to the whole-file frame below.
		if ($device ne 'mobile') {
			if (JawnOS::Platform::Audio::player_available()) {
				return if &_speak_cloud_to_player($text, $spec, $opts, 22050);
			}
			else {
				return if &_speak_cloud_to_browser($text, $spec, $opts, 22050);
			}
		}
		my ($bytes, $mime, $err) = &subs::ai_text_to_speech_result($text, $spec->{'model'}, $opts);
		if (defined $bytes && length $bytes) {
			my $tmp_dir = $gb::tmp_dir || JawnOS::Platform::Paths::tmp_dir();
			my $in = $tmp_dir . '/jawn_say_cin_' . &subs::random_string_creator(10);
			my $wav = $tmp_dir . '/jawn_say_cw_' . &subs::random_string_creator(10) . '.wav';
			my $wrote = eval { write_file($in, { binmode => ':raw' }, $bytes); 1 };
			my $ok = $wrote ? system('ffmpeg', '-nostdin', '-loglevel', 'error', '-y', '-i', $in, '-ar', '22050', '-ac', '1', $wav) : 1;
			unlink $in;
			if ($wrote && $ok == 0 && -s $wav) {
				if ($device ne 'mobile' && !JawnOS::Platform::Audio::player_available()) {
					&subs::say_broadcast_wav($wav);
					return;
				}
				my $player = &subs::say_player_command();
				my $played = $device eq 'mobile'
					? &subs::device_call('media.player', { action => 'play', path => $wav })
					: 0;
				`$player "$wav" 2>/dev/null` if !$played && length $player;
				unlink $wav;
				return;
			}
			unlink $wav if -e $wav;
		}
		# the cloud voice failed (no key, no credit, provider down): speak with
		# the house's local voice instead of going silent.
		if ($log) {
			my $why = $err || 'the speech model returned nothing';
			$why =~ s/\s+/ /g;
			$log->info('voice: cloud ' . ($spec->{'model'} // '') . ' failed: '
				. substr($why, 0, 400) . '; falling back to the house voice');
		}
		$pick = &subs::say_fallback_voice();
		$spec = &subs::say_voice_spec($pick) || $spec;
	}
	# Piper first, on every device, so the voice is uniform wherever it can
	# run: the models are shared (voice_sync), only the binary is per-device.
	if (($spec->{'engine'} || '') eq 'piper') {
		# A mood's phrased render needs the whole clip (per-sentence pacing and a
		# breath between), so streaming carries the plain voice; the full path
		# below keeps the phrased one.
		if ($device ne 'mobile' && !length &subs::say_prosody_profile()) {
			if (JawnOS::Platform::Audio::player_available()) {
				return if &_speak_piper_to_player($text, $pick);
			}
			else {
				return if &_speak_piper_to_browser($text, $pick);
			}
		}
		my $wav = &subs::say_render_wav($text, $pick);
		if ($wav) {
			# A machine with no shell player (Windows) has no sink to fork:
			# hand the finished clip to the open browser instead. The phone
			# keeps its bridge and a Linux box keeps its local voice.
			if ($device ne 'mobile' && !JawnOS::Platform::Audio::player_available()) {
				&subs::say_broadcast_wav($wav);
				return;
			}
			my $player = &subs::say_player_command();
			# the app plays it natively on a phone; only a desktop has a
			# shell player to fall back to
			my $played = $device eq 'mobile'
				? &subs::device_call('media.player', { action => 'play', path => $wav })
				: 0;
			# a headless server has no sink; a failed play is not our problem
			`$player "$wav" 2>/dev/null` if !$played && length $player;
			unlink $wav;
			return;
		}
	}
	# Fallbacks: Android's own engine where piper cannot run; espeak elsewhere.
	if ($device eq 'mobile') {
		&subs::device_call('speech.speak', { text => $text });
		return;
	}
	# espeak: the chosen espeak voice, or the fallback when piper is missing.
	# It is a Unix tool; a box without it has no speech, and probing for it
	# through the shell printed Windows' "path not found" on every backfill
	# note. system(LIST) also keeps the words out of the shell.
	my $voice = $spec->{'voice'} || 'en-us';
	my @espeak = JawnOS::Platform::Audio::speak_argv($text, $voice);
	system(@espeak) if @espeak;
	return;
}

sub say_it {
	my $text = shift;
	my $voice_override = shift;
	return unless defined $text && length $text;
	return if eval { &subs::sound_muted_for('speech') };
	# the error watch's propose runs are headless: a stand-down notice must not
	# speak (or block on audio) inside a background fork
	return if $say_quiet;
	# A request may call this (Leave says goodbye): an inline run resets the
	# request worker's event loop and the reply never leaves. Always a child -
	# the name is in %JOB, so a box without fork starts the worker by name and
	# takes the words from args.
	&subs::subprocessor(sub {
		Mojo::IOLoop->reset;
		&subs::say_speak($text, $voice_override);
	}, { name => 'say it', fork => 1, args => { text => $text, voice => $voice_override } });
}

# Where a device proved itself on the LAN: one small file per chip under
# ~/.president/watch-wifi-proof/, written whenever the device itself talks to
# this machine over WiFi (a WiFi clip's source address, a /watch/reply poll).
# A BLE clip carries no peer address, so without this the reply decision fell
# back to the device list alone - whose address for a watch seen mostly over
# BLE can be absent or a neighbour table's stale copy - and a watch that had
# shipped WiFi clips minutes earlier still took the slow BLE parts. The proof
# is only ever a probe target: freshness does not skip the board-server probe
# below, and nothing about authorization changes (the reply id stays the
# capability, the polls keep their Now Me pair). The window is an hour, the
# same span a Now Me pair stays valid (see /watch/reply_audio in watch.pl):
# a device here an hour ago is on this LAN until a DHCP lease says otherwise,
# and the probe settles that either way.
sub device_wifi_proof_file {
	my ($chip) = @_;
	return '' unless defined $chip && length $chip;
	my $dir = &subs::home('~/.president/watch-wifi-proof');
	eval { File::Path::make_path($dir) } unless -d $dir;
	return $dir . '/' . &subs::path_name($chip) . '.json';
}

sub device_wifi_proof_note {
	my ($chip, $ip) = @_;
	return unless defined $chip && length $chip && defined $ip
		&& $ip =~ /^(?:10\.\d{1,3}|192\.168|172\.(?:1[6-9]|2\d|3[01]))\.\d{1,3}\.\d{1,3}$/;
	my $file = &subs::device_wifi_proof_file($chip);
	return unless length $file;
	eval { write_file($file, encode_json({ ip => $ip, ts => &subs::rightNow() })) };
	return;
}

sub device_wifi_proof {
	my ($chip) = @_;
	my $file = &subs::device_wifi_proof_file($chip);
	return '' unless length $file && -e $file;
	my $d = eval { decode_json(read_file($file) // '') };
	return '' unless ref $d eq 'HASH' && ($d->{'ip'} || '') =~ /^\d{1,3}(?:\.\d{1,3}){3}$/;
	return '' unless $d->{'ts'} && &subs::rightNow() - $d->{'ts'} <= 3600000;
	return $d->{'ip'};
}

# Is the device on WiFi and reachable? Its own web server on the board port is the
# test: an off-LAN or powered-down device fails the connect at once, which is
# what lets the reply go to Bluetooth without waiting for a timeout. Returns
# the address the reply route is served from, or undef.
sub device_wifi_reply {
	my ($meta) = @_;
	return undef unless $meta && $meta->{'chip_id'};
	my $edt = $meta->{'edt'} || 'watch';
	# A clip that arrived over the WiFi route names the device by its source
	# address, even when the device list has no IP for it (a watch seen only over
	# BLE). That is proof the device is on this network right now, so its board
	# server is not probed: the probe stays for the BLE path, where the request's
	# source is the bridge rather than the device. The address is also noted as
	# proof, so the next turn - whose clip may ride BLE and name no address -
	# still knows where the device is.
	my $peer = $meta->{'peer_ip'} || '';
	my $dev_ip = $peer =~ /^(?:10\.\d{1,3}|192\.168|172\.(?:1[6-9]|2\d|3[01]))\.\d{1,3}\.\d{1,3}$/
		? $peer : '';
	if (!length $dev_ip) {
		# Probe targets, freshest proof first: the address the device itself
		# last proved here, then the device list's. Either may be stale (a
		# neighbour table outlives a DHCP move), so the board-server probe
		# still decides - but a missing or stale list address no longer sends
		# a WiFi-capable device down the BLE road by default.
		my @candidates;
		my $proof = &subs::device_wifi_proof($meta->{'chip_id'});
		push @candidates, $proof if length $proof;
		my $dev = &subs::device_lister(&subs::rightNow(), $edt, undef, $meta->{'chip_id'});
		my $listed = ref $dev eq 'HASH' ? ($dev->{'ip'} || '') : '';
		push @candidates, $listed if length $listed && $listed ne $proof;
		return undef unless @candidates;
		require IO::Socket::INET;
		$dev_ip = '';
		foreach my $try (@candidates) {
			next unless $try =~ /^\d{1,3}(?:\.\d{1,3}){3}$/;
			my $sock = IO::Socket::INET->new(PeerAddr => $try, PeerPort => ($ENV{PORT_BOARD} || 3000), Proto => 'tcp', Timeout => 0.7);
			next unless $sock;
			close $sock;
			$dev_ip = $try;
			last;
		}
		return undef unless length $dev_ip;
	}
	&subs::device_wifi_proof_note($meta->{'chip_id'}, $dev_ip);
	# the server's own address on the device's subnet: a fallback machine may
	# differ from the homebase the device still has stored
	my $addrs = &subs::network_interface_reporter();
	my $net = $dev_ip;
	$net =~ s/\.\d+$//;
	my $server_ip;
	foreach my $nic ( keys %{$addrs} ) {
		my $ip = $addrs->{$nic}->{'ip'};
		next unless $ip;
		my $n = $ip;
		$n =~ s/\.\d+$//;
		if ($n eq $net) { $server_ip = $ip; last; }
	}
	if (!$server_ip && %{$addrs}) {
		my ($first) = values %{$addrs};
		$server_ip = $first->{'ip'};
	}
	return undef unless $server_ip;
	# The reply id is the capability (see /watch/reply_audio), so the device needs
	# no Now Me pair to fetch the one-shot file. A missing authorization spec must
	# not push a WiFi reply back onto Bluetooth, where the sound is slow.
	return {
		ip => $dev_ip,
		edt => $edt,
		base => 'https://' . $server_ip . ':' . ($ENV{'PORT_ARM'} || ''),
	};
}

# The cloud speech model a reply falls back to when this machine has no piper.
# Piper is still preferred wherever it can speak, so the house voice does not
# change on a phone that has its bundle or on a desktop.
sub reply_speech_model {
	my $model = &subs::setting_grabber({ app => 'mail', setting => 'text_to_audio_assistant' });
	$model = &subs::setting_grabber({ app => 'mail', setting => 'text_to_audio_assistant', device => 'all' })
		unless defined $model && length $model;
	return (defined $model && length $model) ? $model : '';
}

# Piper -> 8 kHz mono s16le PCM (the rate the watch's speaker opens). '' when
# piper is absent or the pipeline fails; the caller then tries the cloud.
sub piper_pcm_8k {
	my ($text, $argv, $espeak, $model, $rate) = @_;
	return undef unless $argv && $model;
	require IPC::Open3;
	require Symbol;
	my $profile = &subs::say_prosody_profile();
	my @prosody = &subs::say_prosody_flags($profile);
	my $spoken = $text;
	if (length $profile) {
		my $shaped = &subs::say_shape_text($text);
		$spoken = $shaped if defined $shaped && length $shaped;
	}
	my @piper = (@{$argv}, @{$espeak}, @prosody, '--output_raw', '-m', $model);
	my $pipeline = join(' | ', &subs::pipeline_quote(@piper),
		"ffmpeg -nostdin -loglevel error -f s16le -ar $rate -ac 1 -i - -f s16le -ar 8000 -ac 1 -");
	my $err = Symbol::gensym();
	my ($pin, $pout);
	my $pid = eval { IPC::Open3::open3($pin, $pout, $err, 'sh', '-c', $pipeline) };
	return undef unless $pid;
	print {$pin} $spoken;
	close $pin;
	binmode($pout);
	my $pcm = do { local $/; <$pout> // '' };
	close $pout;
	close $err;
	waitpid($pid, 0);
	return ($? == 0 && length $pcm) ? $pcm : undef;
}

# Any container ffmpeg reads (the cloud hands back mp3 or wav) -> mono s16le
# PCM at the rate the caller's sink wants. The reply paths ask for 8 kHz (the
# watch's speaker); the local player keeps the fuller band it always had.
sub transcode_pcm_rate {
	my ($bytes, $rate) = @_;
	return undef unless defined $bytes && length $bytes;
	$rate = 8000 unless defined $rate && $rate =~ /^\d+$/;
	require IPC::Open3;
	require Symbol;
	my $err = Symbol::gensym();
	my ($pin, $pout);
	my $pid = eval {
		IPC::Open3::open3($pin, $pout, $err, 'ffmpeg',
			'-nostdin', '-loglevel', 'error', '-i', '-',
			'-f', 's16le', '-ar', $rate, '-ac', '1', '-')
	};
	return undef unless $pid;
	binmode($pin);
	print {$pin} $bytes;
	close $pin;
	binmode($pout);
	my $pcm = do { local $/; <$pout> // '' };
	close $pout;
	close $err;
	waitpid($pid, 0);
	return ($? == 0 && length $pcm) ? $pcm : undef;
}

# The reply paths' long-standing 8 kHz shape.
sub transcode_pcm_8k {
	return &transcode_pcm_rate($_[0], 8000);
}

# ---------------------------------------------------------------------------
# Warm Piper: a resident voice for the replies that follow each other.
#
# piper the CLI loads its model on every call, and a short sentence is most of
# that cost on a small machine. A repeat reply should not pay it twice. The
# daemon (scripts/piper_server.pl) keeps one piper process and answers loopback
# HTTP with the same 8 kHz PCM the one-shot path makes; the reply path tries it
# first and falls back to the one-shot when it is not up, not current, or slow.
#
# It follows the warm whisper server's shape (Ai.pm): a demand marker,
# ~/.president/piper-want, that a voice clip touches, a President loop that
# starts the daemon while the marker is fresh and stops the one it started after
# four quiet hours, and no server on a machine that has no piper (the Android
# app runtime). The daemon also stops itself, so a server a Crew job started on
# a peer cannot outlive its welcome either.
# ---------------------------------------------------------------------------

sub piper_server_port {
	my $port = $ENV{'JAWNOS_PIPER_WARM_PORT'};
	return $port + 0 if defined $port && $port =~ /^\d+$/;
	return 8179;
}

# The Perl CLI daemon, for a native piper that loops on stdin. A packaged
# install keeps scripts/ beside lib/.
sub piper_server_script {
	my $root = eval { &subs::install_dir() } || '';
	return '' unless length $root;
	return $root . '/scripts/piper_server.pl';
}

# The Python warm server, for the pip wheel's PiperVoice API. The wheel's CLI
# exits after one stdin line, so the CLI daemon cannot keep its model there;
# PiperVoice can. Its venv is the one the dependency step installs.
sub piper_server_python {
	my $py = &subs::home('~/.local/share/jawnos/piper18/venv/bin/python3');
	return -x $py ? $py : '';
}

sub piper_server_python_script {
	my $root = eval { &subs::install_dir() } || '';
	return '' unless length $root;
	return $root . '/scripts/piper_server.py';
}

# Can the venv import piper? A Termux venv can have the wheel without its
# espeakbridge, so the import is the honest test. Memoised: the demand loop asks
# every few seconds and the probe starts a Python interpreter.
our $piper_python_probe;
sub piper_server_python_ok {
	my $now = time;
	return $piper_python_probe->{'ok'}
		if $piper_python_probe && $now - $piper_python_probe->{'at'} < 60;
	my $py = &piper_server_python();
	my $ok = 0;
	if (length $py) {
		require IPC::Open3;
		require Symbol;
		my $err = Symbol::gensym();
		my ($in, $out);
		my $pid = eval { IPC::Open3::open3($in, $out, $err, $py, '-c', 'import piper') };
		if ($pid) {
			close $in;
			do { local $/; <$out> };
			close $out;
			close $err;
			waitpid($pid, 0);
			$ok = ($? == 0) ? 1 : 0;
		}
	}
	$piper_python_probe = { at => $now, ok => $ok };
	return $ok;
}

# True only where a warm render is possible at all: piper, a voice model for the
# chosen voice, and a server that can keep the model (the Python wheel first,
# then the CLI daemon for a native piper, which the phone runs under its glibc
# loader). A machine with no piper never starts a loop it cannot use.
sub piper_server_available {
	return 0 unless length &subs::say_piper_binary();
	my ($argv, $espeak, $model, $rate) = &subs::say_piper_parts();
	return 0 unless $argv && ref $argv eq 'ARRAY' && @{$argv} && $model && -e $model;
	my $python = &piper_server_python();
	my $py_script = &piper_server_python_script();
	return 1 if length $python && length $py_script && -f $py_script && &piper_server_python_ok();
	my $script = &piper_server_script();
	return 0 unless length $script && -f $script;
	return 1;
}

# Demand marker, the same contract as whisper-want: 0 when nothing has ever
# asked, the marker's mtime otherwise. Passing a true value touches it.
sub piper_server_wanted {
	my ($touch) = @_;
	my $file = &subs::home('~/.president/piper-want');
	if (!-e $file) {
		return 0 unless $touch;
		my $dir = &subs::home('~/.president');
		eval { File::Path::make_path($dir) } unless -d $dir;
		open(my $fh, '>>', $file) or return 0;
		close($fh);
	}
	utime(undef, undef, $file) if $touch;
	my $mtime = (stat($file))[9];
	return $mtime || 0;
}

# One request to the daemon. Returns { code, headers, body } or undef. A tiny
# hand-rolled client (rather than Mojo::UserAgent) keeps this usable inside a
# subprocessor child whose loop was reset and gives a precise timeout: a reply
# must fall back, never wait.
sub _piper_warm_http {
	my ($method, $path, $body, $timeout) = @_;
	$timeout = 3 unless defined $timeout && $timeout > 0;
	require IO::Socket::INET;
	require IO::Select;
	my $sock = IO::Socket::INET->new(
		PeerAddr => '127.0.0.1',
		PeerPort => &piper_server_port(),
		Proto    => 'tcp',
		Timeout  => 1,
	);
	return undef unless $sock;
	$sock->autoflush(1);
	$body = '' unless defined $body;
	my $req = $method . ' ' . $path . " HTTP/1.1\r\n"
		. "Host: 127.0.0.1\r\nConnection: close\r\n";
	$req .= "Content-Type: text/plain; charset=utf-8\r\n" if $method eq 'POST';
	$req .= 'Content-Length: ' . length($body) . "\r\n\r\n" . $body;
	my $wrote = eval {
		local $SIG{'PIPE'} = 'IGNORE';
		print {$sock} $req;
		1;
	};
	unless ($wrote) {
		close $sock;
		return undef;
	}
	my $sel = IO::Select->new($sock);
	my $buf = '';
	my $deadline = time + $timeout;
	while (1) {
		my $left = $deadline - time;
		last if $left <= 0;
		last unless $sel->can_read($left);
		my $n = sysread($sock, my $chunk, 65536);
		last unless defined $n && $n > 0;
		$buf .= $chunk;
		last if length($buf) > 2_000_000;
		if ($buf =~ /\r?\n\r?\n/ && $buf =~ /^Content-Length:\s*(\d+)/mi) {
			my (undef, $got) = split(/\r?\n\r?\n/, $buf, 2);
			last if defined $got && length($got) >= $1;
		}
	}
	close $sock;
	my ($head, $payload) = split(/\r?\n\r?\n/, $buf, 2);
	return undef unless defined $head && length $head;
	my ($code) = $head =~ m{^HTTP/\d\.\d\s+(\d{3})};
	return undef unless defined $code;
	my %headers;
	foreach my $line (split(/\r?\n/, $head)) {
		my ($k, $v) = $line =~ /^([^:]+):\s*(.*)$/ or next;
		$headers{lc $k} = $v;
	}
	$payload = '' unless defined $payload;
	my $len = $headers{'content-length'};
	if (defined $len && $len =~ /^\d+$/ && length($payload) > $len) {
		$payload = substr($payload, 0, $len);
	}
	return { code => $code + 0, headers => \%headers, body => $payload };
}

# The daemon's identity, or undef. The model is how the caller knows a voice
# change has made the resident process stale.
sub piper_server_health {
	my $res = &_piper_warm_http('GET', '/health', '', 2);
	return undef unless $res && $res->{'code'} == 200;
	my $d = eval { decode_json($res->{'body'}) };
	return undef unless ref $d eq 'HASH' && $d->{'ok'};
	return $d;
}

# Render words through the resident process. Undef when it is not up, answers
# with a different model, or takes longer than a reply may. The caller then uses
# the one-shot path, so a warm server is an accelerator and never a dependency.
sub piper_server_render {
	my ($text, $model) = @_;
	return undef unless defined $text && length $text;
	my $res = &_piper_warm_http('POST', '/render', $text, 10);
	return undef unless $res && $res->{'code'} == 200;
	my $seen = $res->{'headers'}->{'x-piper-model'} // '';
	if (defined $model && length $model && $seen ne $model) {
		return undef;
	}
	my $pcm = $res->{'body'};
	return (defined $pcm && length $pcm) ? $pcm : undef;
}

sub piper_server_shutdown {
	my $res = &_piper_warm_http('POST', '/shutdown', '', 2);
	return ($res && $res->{'code'} == 200) ? 1 : 0;
}

# Start the daemon detached. The child loads the model while the caller returns
# to its turn; the server's own idle timer is what eventually ends it. Only a
# platform with fork runs it (the loop and the Crew job are its two callers, and
# the no-fork desktops fall back to the one-shot render).
sub piper_server_spawn {
	my ($argv, $espeak, $model) = @_;
	return 0 unless $argv && ref $argv eq 'ARRAY' && @{$argv} && $model;
	return 0 unless JawnOS::Platform::use_fork();
	my $log = &subs::home('~/piper-warm.log');
	my @cmd;
	my $python = &piper_server_python();
	my $py_script = &piper_server_python_script();
	if (length $python && length $py_script && -f $py_script && &piper_server_python_ok()) {
		# The wheel's API keeps the model, unlike its one-shot CLI. The venv's
		# packaged espeak data is the default, so no --espeak-data here.
		@cmd = ($python, $py_script, '--model', $model,
			'--port', &piper_server_port(), '--log', $log);
	}
	else {
		my $script = &piper_server_script();
		return 0 unless length $script && -f $script;
		my $piper = $argv->[-1];
		return 0 unless defined $piper && length $piper && -x $piper;
		@cmd = ($^X, $script, '--piper', $piper, '--model', $model,
			'--port', &piper_server_port(), '--log', $log);
		# Every leading runner element (the glibc loader and its --library-path,
		# or a glibc-runner launcher) goes to the daemon ahead of the piper binary.
		# --runner=VALUE keeps a value like --library-path from looking like an option.
		push @cmd, map { ('--runner=' . $_) } @{$argv}[0 .. $#{$argv} - 1]
			if scalar(@{$argv}) > 1;
		my $espeak_dir = (@{ $espeak || [] } >= 2 && $espeak->[0] eq '--espeak_data')
			? $espeak->[1] : '';
		push @cmd, '--espeak-data', $espeak_dir if length $espeak_dir;
	}
	my $pid = fork();
	return 0 unless defined $pid;
	if ($pid == 0) {
		POSIX::setsid();
		open(STDIN, '<', File::Spec->devnull());
		open(STDOUT, '>>', $log);
		open(STDERR, '>&', STDOUT);
		exec(@cmd) or POSIX::_exit(1);
	}
	return $pid;
}

# Ask for a warm voice now. Touches the marker (so the demand loop keeps one
# alive) and starts the daemon when it is not already up. Best effort: a machine
# without piper answers 0 and nothing is started.
sub piper_server_warm {
	return 0 unless &piper_server_available();
	&piper_server_wanted(1);
	return 1 if &piper_server_health();
	my ($argv, $espeak, $model, $rate) = &subs::say_piper_parts();
	my $pid = &piper_server_spawn($argv, $espeak, $model);
	return $pid ? 1 : 0;
}

# A warm server outlives the tree that started it: its loop is killed with the
# restart and the process stays, reparented to init. Stop those once, when the
# loop starts. Only a piper_server.pl on this port is touched; a person's own
# server is not this script's business.
sub piper_server_stop_orphans {
	my $port = &piper_server_port();
	my $stopped = 0;
	require JawnOS::Platform::Process;
	foreach my $row ( @{ JawnOS::Platform::Process::table() } ) {
		my $pid = $row->{'pid'};
		next if $pid == $$;
		next unless defined $row->{'ppid'} && $row->{'ppid'} eq '1';
		my $cmd = $row->{'cmdline'} || '';
		next unless length $cmd;
		next unless $cmd =~ /piper_server\.(?:pl|py)/;
		next unless $cmd =~ /--port\s+\Q$port\E/;
		JawnOS::Platform::Process::signal('TERM', $pid);
		$stopped++;
	}
	return $stopped;
}

# The demand loop, run by President as the 'piper server' subprocessor. Started
# only where piper can run (the phone runs it under its glibc loader; a machine
# without piper skips it). The daemon stops
# itself on idle, so the loop owns a process only to reap it; a server a Crew
# job started on a peer is left to its own timer. The one thing the loop must
# act on is a voice change: the resident model is the old voice, so it is
# stopped and (while the house is still talking) the new one is started.
sub piper_server_demand_loop {
	my $idle_limit = 14400;    # four quiet hours, then the model goes back
	my $want_at = 0;
	my $server_pid = 0;
	my $orphans = &piper_server_stop_orphans();
	$log->info('piper: stopped ' . $orphans . ' orphaned warm server(s)') if $orphans && $log;
	while (1) {
		&subs::subprocessor_heartbeat();
		my $want = &piper_server_wanted();
		$want_at = $want if $want > $want_at;
		my $recent = ($want_at && (time - $want_at) <= 120) ? 1 : 0;
		my $idle   = ($want_at && (time - $want_at) > $idle_limit) ? 1 : 0;
		if ($server_pid) {
			my $reaped = waitpid($server_pid, POSIX::WNOHANG());
			$server_pid = 0 if $reaped == $server_pid || $reaped == -1;
		}
		my ($argv, $espeak, $model, $rate) = &subs::say_piper_parts();
		my $health = &piper_server_health();
		my $up = $health ? 1 : 0;
		my $up_model = $health ? ($health->{'model'} // '') : '';
		if ($up && length $model && $up_model ne $model) {
			# The chosen voice changed: the loaded model is the old one. Stop it
			# whatever started it, then let the fresh start below pick it up.
			&piper_server_shutdown();
			$up = 0;
			$server_pid = 0;
		}
		my $ready = ($argv && $model && -e $model) ? 1 : 0;
		if (!$up && !$server_pid && $recent && $ready) {
			$server_pid = &piper_server_spawn($argv, $espeak, $model);
		}
		elsif ($up && $server_pid && $idle) {
			&piper_server_shutdown();
			my $gone = 0;
			for (1 .. 50) {
				$gone = 1 if waitpid($server_pid, POSIX::WNOHANG()) != 0;
				last if $gone;
				select(undef, undef, undef, 0.1);
			}
			if (!$gone) {
				kill 'KILL', $server_pid;
				waitpid($server_pid, 0);
			}
			$server_pid = 0;
		}
		sleep($recent ? 5 : 30);
	}
}

# The phone's own voice, written to a file instead of played: its Android
# service can synthesize to a WAV (speech.synth, added in app 0.118.377), the
# fallback where the phone has no piper bundle installed. The path must be inside getFilesDir(),
# which subs::home() is on the app runtime (files/home). Returns 8 kHz PCM or
# undef; the caller logs 'device:tts' when it spoke.
sub device_tts_pcm_8k {
	my ($text) = @_;
	return undef unless defined $text && length $text;
	my $dir = &subs::home('~/.president');
	eval { File::Path::make_path($dir) } unless -d $dir;
	# Sweep a crashed render's leftovers; a reply is a few hundred KB at most.
	foreach my $old ( glob("$dir/speech_*.wav") ) {
		unlink $old if $old && time - (stat($old))[9] > 600;
	}
	my $name = &subs::random_string_creator(24);
	$name =~ s/[^A-Za-z0-9]//g;
	return undef unless length $name >= 12;
	my $wav = "$dir/speech_$name.wav";
	# A first synthesis may load the device's engine, so give the bridge longer
	# than its two-second default; the reply must still never wait on a dead one.
	my $result = eval {
		&subs::device_call('speech.synth', { text => $text, path => $wav }, 10);
	};
	unless ($result) {
		unlink $wav if -e $wav;
		return undef;
	}
	unless (-f $wav && (-s $wav) > 44) {
		unlink $wav if -e $wav;
		return undef;
	}
	my $bytes = eval { read_file($wav, binmode => ':raw') };
	unlink $wav if -e $wav;
	return undef unless defined $bytes && length $bytes;
	return &transcode_pcm_8k($bytes);
}

# Ask the Crew for a machine with piper to render the words. Returns 8 kHz
# PCM, or undef. This keeps the house voice on a homebase that cannot run
# piper (the Android app runtime) without sending the reply to a provider.
sub crew_say_render {
	my ($text) = @_;
	return undef unless defined $text && length $text;
	eval { require './perl/crew.pl' } unless defined &crew::dispatch;
	return undef unless defined &crew::dispatch;
	my $out = eval { &crew::dispatch('say.render', { text => $text }) };
	if ($out && ref $out eq 'HASH' && !$out->{'ok'}) {
		$log->info('voice: peer piper unavailable: ' . ($out->{'error'} || 'no peer')) if $log;
	}
	return undef unless $out && ref $out eq 'HASH' && $out->{'ok'};
	my $res = $out->{'result'};
	return undef unless ref $res eq 'HASH' && defined $res->{'pcm_b64'} && length $res->{'pcm_b64'};
	require MIME::Base64;
	my $pcm = MIME::Base64::decode_base64($res->{'pcm_b64'});
	return (defined $pcm && length $pcm) ? $pcm : undef;
}

# The whole clip's size is unknown while it is being made; the watch uses a
# total to decide how much to preload and the deck sizes its buffer from it.
# 8 kHz mono s16 is 16 kB/s, and 1600 bytes per character is a generous upper
# bound for speech (both firmwares clamp it), so a streamed reply never asks
# for less room than it needs.
sub reply_pcm_estimate {
	my ($text) = @_;
	my $est = 16384 + int(length($text // '') * 1600);
	$est = 1_048_576 if $est > 1_048_576;
	return $est;
}

# Piper -> PCM at $out_rate, emitted as it is made. The CLI's --output_raw
# writes samples as the model speaks, so ffmpeg hands the caller chunks before
# the sentence is finished. Returns ($ok, $bytes_emitted); the caller treats
# any emitted bytes as spoken, even if the process then failed.
sub _piper_pcm_stream {
	my ($text, $argv, $espeak, $model, $in_rate, $out_rate, $profile, $emit) = @_;
	return (0, 0) unless defined $text && length $text && $argv && ref $argv eq 'ARRAY'
		&& $model && ref $emit eq 'CODE';
	$in_rate = 22050 unless defined $in_rate && $in_rate =~ /^\d+$/;
	$out_rate = 8000 unless defined $out_rate && $out_rate =~ /^\d+$/;
	my @prosody = &subs::say_prosody_flags($profile);
	my $spoken = $text;
	if (length $profile) {
		my $shaped = &subs::say_shape_text($text);
		$spoken = $shaped if defined $shaped && length $shaped;
	}
	my @piper = (@{$argv}, @{$espeak || []}, @prosody, '--output_raw', '-m', $model);
	my $ff = "ffmpeg -nostdin -loglevel error -f s16le -ar $in_rate -ac 1 -i -";
	$ff .= " -f s16le -ar $out_rate -ac 1 -";
	my $pipeline = join(' | ', &subs::pipeline_quote(@piper), $ff);
	require IPC::Open3;
	require Symbol;
	my $err = Symbol::gensym();
	my ($pin, $pout);
	my $pid = eval { IPC::Open3::open3($pin, $pout, $err, 'sh', '-c', $pipeline) };
	return (0, 0) unless $pid;
	local $SIG{'PIPE'} = 'IGNORE';   # the pipeline may quit before the words are in
	print {$pin} $spoken;
	close $pin;
	binmode($pout);
	my $got = 0;
	while (1) {
		my $n = sysread($pout, my $chunk, 65536);
		last unless defined $n && $n > 0;
		$got += $n;
		$emit->($chunk);
	}
	close $pout;
	close $err;
	waitpid($pid, 0);
	return (($? == 0 ? 1 : 0), $got);
}

# Cloud speech -> PCM at $rate, emitted as it arrives. The HTTP read runs in a
# child that writes provider bytes into ffmpeg's stdin; this process reads
# ffmpeg's stdout, so neither pipe can wedge the other. Returns ($ok,
# $bytes_emitted). A machine without fork (Windows) decodes the whole file and
# hands it over as one chunk.
sub _cloud_pcm_stream {
	my ($text, $model, $opts, $rate, $emit) = @_;
	return (0, 0) unless defined $text && length $text && ref $emit eq 'CODE';
	$rate = 8000 unless defined $rate && $rate =~ /^\d+$/;
	unless (JawnOS::Platform::use_fork()) {
		my ($bytes, undef, undef) = &subs::ai_text_to_speech_result($text, $model, $opts);
		return (0, 0) unless defined $bytes && length $bytes;
		my $pcm = &transcode_pcm_rate($bytes, $rate);
		return (0, 0) unless defined $pcm && length $pcm;
		$emit->($pcm);
		return (1, length $pcm);
	}
	require IPC::Open3;
	require Symbol;
	my $null = Symbol::gensym();
	open($null, '>', File::Spec->devnull()) or return (0, 0);
	my ($ff_in, $ff_out);
	my $ff_pid = eval {
		IPC::Open3::open3($ff_in, $ff_out, $null, 'ffmpeg',
			'-nostdin', '-loglevel', 'error', '-i', '-',
			'-f', 's16le', '-ar', $rate, '-ac', '1', '-')
	};
	close $null;
	return (0, 0) unless $ff_pid;
	my $http_pid = fork();
	if (!defined $http_pid) {
		kill 'TERM', $ff_pid;
		waitpid($ff_pid, 0);
		return (0, 0);
	}
	if ($http_pid == 0) {
		close $ff_out;
		eval { Mojo::IOLoop->reset };
		binmode $ff_in;
		local $SIG{'PIPE'} = 'IGNORE';   # ffmpeg may quit before the provider does
		my ($ok, $serr) = &subs::ai_text_to_speech_stream($text, $model, $opts,
			sub { print {$ff_in} $_[0] });
		if (!$ok && $log) {
			my $why = $serr || 'nothing returned';
			$why =~ s/\s+/ /g;
			$log->info('voice: cloud stream ' . $model . ' failed: ' . substr($why, 0, 400));
		}
		close $ff_in;
		require POSIX;
		POSIX::_exit($ok ? 0 : 1);
	}
	close $ff_in;
	binmode $ff_out;
	my $got = 0;
	while (1) {
		my $n = sysread($ff_out, my $chunk, 65536);
		last unless defined $n && $n > 0;
		$got += $n;
		$emit->($chunk);
	}
	close $ff_out;
	my $http_ok = 0;
	$http_ok = ($? == 0) ? 1 : 0 if waitpid($http_pid, 0) == $http_pid;
	my $ff_ok = 0;
	$ff_ok = ($? == 0) ? 1 : 0 if waitpid($ff_pid, 0) == $ff_pid;
	return (($http_ok && $ff_ok) ? 1 : 0, $got);
}

# The words as 8 kHz PCM by whichever engine this machine has. Returns
# ($pcm, $source, $error); $source is 'piper-warm', 'piper', 'device:tts',
# 'piper@peer' or 'cloud:<model>', so a log line and a test can say who spoke.
sub reply_pcm_8k {
	my ($text) = @_;
	return (undef, undef, 'nothing to say') unless defined $text && length $text;
	# A cloud voice chosen in Configure speaks here first; the local piper below
	# is the fallback when the provider cannot answer.
	my $pick = &subs::misc_setting('say_voice') || &subs::say_default_voice();
	my $chosen = &subs::say_voice_spec($pick);
	if ($chosen && (($chosen->{'engine'} || '') eq 'cloud')) {
		my ($bytes, undef, $err) = &subs::ai_text_to_speech_result($text, $chosen->{'model'},
			&subs::say_cloud_mood_options($chosen->{'model'}, &subs::say_prosody_profile()));
		if (defined $bytes && length $bytes) {
			my $pcm = &transcode_pcm_8k($bytes);
			return ($pcm, 'cloud:' . $chosen->{'model'}, undef) if defined $pcm && length $pcm;
		}
		if ($log) {
			my $why = $err || 'nothing returned';
			$why =~ s/\s+/ /g;
			$log->info('voice: chosen cloud ' . $chosen->{'model'} . ' failed: '
				. substr($why, 0, 400) . '; trying piper');
		}
	}
	my ($argv, $espeak, $model, $rate) = &subs::say_piper_parts();
	# A cloud (or unset) voice leaves no piper spec; still speak locally with the
	# house's default voice rather than falling all the way to the cloud again.
	unless ($argv && $model) {
		($argv, $espeak, $model, $rate) = &subs::say_piper_parts(&subs::say_fallback_voice());
	}
	if ($argv && $model) {
		# Warm first: it skips the model load the one-shot pays on every call.
		# A repeat reply is then fast; when the daemon is not up yet this is a
		# refused loopback connect, and the one-shot below renders the reply.
		# A mood is carried only by the one-shot path (the warm daemon renders
		# at the model's defaults), so ask it only when no mood is set.
		my $profile = &subs::say_prosody_profile();
		my $warm = length $profile ? undef : &piper_server_render($text, $model);
		return ($warm, 'piper-warm', undef) if defined $warm && length $warm;
		my $pcm = &piper_pcm_8k($text, $argv, $espeak, $model, $rate);
		return ($pcm, 'piper', undef) if defined $pcm && length $pcm;
	}
	# The phone's own engine, to a file this manager can read. It is the house's
	# voice only where piper cannot run (the Android app runtime); it keeps the
	# sentence on the device, unlike the cloud fallback below.
	if ((&subs::device_setter() // '') eq 'mobile') {
		my $device = &device_tts_pcm_8k($text);
		return ($device, 'device:tts', undef) if defined $device && length $device;
	}
	# No local piper: a peer that has one renders the house voice. This is the
	# phone homebase's normal path, and it keeps the reply out of the cloud.
	my $peer = &subs::crew_say_render($text);
	return ($peer, 'piper@peer', undef) if defined $peer && length $peer;
	my $speech = &subs::reply_speech_model();
	return (undef, undef, 'no piper here and no speech model is set (Configure, Plat, Audio)') unless length $speech;
	my ($bytes, undef, $err) = &subs::ai_text_to_speech_result($text, $speech,
		&subs::say_cloud_mood_options($speech, &subs::say_prosody_profile()));
	return (undef, undef, $err || 'the speech model returned nothing') unless defined $bytes && length $bytes;
	my $pcm = &transcode_pcm_8k($bytes);
	return (undef, undef, 'the speech audio could not be transcoded (ffmpeg)') unless defined $pcm && length $pcm;
	# Name the model that actually answered: a stale groq:playai-tts setting
	# is mapped to the current Orpheus model, and the log should say so.
	my ($provider, $real) = &subs::ai_text_to_speech_spec($speech, $text);
	my $label = ($provider && $real)
		? (($speech =~ /^[a-z]+:/) ? $provider . ':' . $real : $real) : $speech;
	return ($pcm, 'cloud:' . $label, undef);
}

# The words as 8 kHz PCM, handed to $emit as each part is produced. The engine
# order matches reply_pcm_8k, but a backend that can stream does so: cloud
# providers that send an audio body, and one-shot piper's raw output. The rest
# (warm piper, the phone's own voice, a peer, Cloudflare) is a whole render
# emitted as one chunk - their full-file fallback. Returns ($source, $error),
# with the same source names reply_pcm_8k uses.
sub reply_pcm_8k_stream {
	my ($text, $emit) = @_;
	return (undef, 'nothing to say') unless defined $text && length $text && ref $emit eq 'CODE';
	my $pick = &subs::misc_setting('say_voice') || &subs::say_default_voice();
	my $chosen = &subs::say_voice_spec($pick);
	if ($chosen && (($chosen->{'engine'} || '') eq 'cloud')) {
		my ($ok, $emitted) = &_cloud_pcm_stream($text, $chosen->{'model'},
			&subs::say_cloud_mood_options($chosen->{'model'}, &subs::say_prosody_profile()),
			8000, $emit);
		return ('cloud:' . $chosen->{'model'}, undef) if $emitted;
		$log->info('voice: chosen cloud ' . $chosen->{'model'} . ' produced no audio; trying piper') if $log;
	}
	my ($argv, $espeak, $model, $rate) = &subs::say_piper_parts();
	unless ($argv && $model) {
		($argv, $espeak, $model, $rate) = &subs::say_piper_parts(&subs::say_fallback_voice());
	}
	if ($argv && $model) {
		my $profile = &subs::say_prosody_profile();
		# The warm daemon returns a whole clip; it is still first because it
		# skips the model load the one-shot pays. A mood needs the one-shot's
		# shaping, so the daemon is skipped then (as reply_pcm_8k does).
		my $warm = length $profile ? undef : &piper_server_render($text, $model);
		if (defined $warm && length $warm) {
			$emit->($warm);
			return ('piper-warm', undef);
		}
		my ($ok, $emitted) = &_piper_pcm_stream($text, $argv, $espeak, $model, $rate, 8000, $profile, $emit);
		return ('piper', undef) if $emitted;
		# Older/mocked callers: keep the one-shot whole render as the fallback.
		my $pcm = &piper_pcm_8k($text, $argv, $espeak, $model, $rate);
		if (defined $pcm && length $pcm) {
			$emit->($pcm);
			return ('piper', undef);
		}
	}
	if ((&subs::device_setter() // '') eq 'mobile') {
		my $device = &device_tts_pcm_8k($text);
		if (defined $device && length $device) {
			$emit->($device);
			return ('device:tts', undef);
		}
	}
	my $peer = &subs::crew_say_render($text);
	if (defined $peer && length $peer) {
		$emit->($peer);
		return ('piper@peer', undef);
	}
	my $speech = &subs::reply_speech_model();
	return (undef, 'no piper here and no speech model is set (Configure, Plat, Audio)') unless length $speech;
	my ($ok, $emitted) = &_cloud_pcm_stream($text, $speech,
		&subs::say_cloud_mood_options($speech, &subs::say_prosody_profile()), 8000, $emit);
	if ($emitted) {
		my ($provider, $real) = &subs::ai_text_to_speech_spec($speech, $text);
		my $label = ($provider && $real)
			? (($speech =~ /^[a-z]+:/) ? $provider . ':' . $real : $real) : $speech;
		return ('cloud:' . $label, undef);
	}
	return (undef, 'the speech audio could not be transcoded (ffmpeg)');
}

# A 44-byte PCM WAV header around 8 kHz mono s16le samples.
sub reply_wav_bytes {
	my ($pcm) = @_;
	return '' unless defined $pcm && length $pcm;
	return 'RIFF' . pack('V', 36 + length($pcm)) . 'WAVE'
		. 'fmt ' . pack('VvvVVvv', 16, 1, 1, 8000, 16000, 2, 16)
		. 'data' . pack('V', length($pcm)) . $pcm;
}

# Render the answer once as a WAV, so a WiFi device can fetch it in one
# streamed GET instead of receiving hundreds of BLE notifications. Returns the
# id (the file is ~/.president/reply_<id>.wav) or undef when neither piper nor
# the cloud speech model can produce one; the caller then keeps the BLE stream.
sub device_reply_wav {
	my ($text) = @_;
	my $dir = &subs::home('~/.president');
	foreach my $old ( glob("$dir/reply_*.wav") ) {
		unlink $old if $old && time - (stat($old))[9] > 600;
	}
	my $id = &subs::random_string_creator(32);
	$id =~ s/[^A-Za-z0-9]//g;
	$id = substr($id, 0, 24);
	return undef unless length $id >= 16;
	my $path = "$dir/reply_$id.wav";
	my $started = &subs::rightNow();
	my ($pcm, $source, $err) = &subs::reply_pcm_8k($text);
	unless (defined $pcm && length $pcm) {
		$log->info('voice: reply audio unavailable: ' . ($err || 'nothing rendered')) if $log;
		return undef;
	}
	my $wav = &subs::reply_wav_bytes($pcm);
	unless (write_file($path, { binmode => ':raw' }, $wav)) {
		$log->info('voice: reply audio could not be written to ' . $path) if $log;
		return undef;
	}
	$log->info('voice: reply audio ' . $source . ' ' . length($pcm) . ' bytes in '
		. (&subs::rightNow() - $started) . 'ms') if $log;
	return $id;
}

# A reply parked for the watch to collect over WiFi. The BLE bridge is the only
# trigger for the spoken answer today (say, say_audio_ready), so a watch that is
# on WiFi with no bridge hears nothing at all. watch_reply parks the words here
# the moment they are ready, and the rendered WAV id when Piper finishes; the
# watch polls /watch/reply after it ships and shows/speaks what it takes. The
# text is handed over once and the id once, so a poll can never repeat a line.
# The window is deliberately short: a reply is a live turn, not a mailbox.
sub watch_pending_reply_file {
	my ($chip) = @_;
	return '' unless defined $chip && length $chip;
	my $dir = &subs::home('~/.president/watch-reply');
	eval { File::Path::make_path($dir) } unless -d $dir;
	return $dir . '/' . &subs::path_name($chip) . '.json';
}

sub watch_pending_reply_put {
	my ($meta, %fields) = @_;
	my $chip = ref $meta eq 'HASH' ? ($meta->{'chip_id'} // '') : ($meta // '');
	my $file = &watch_pending_reply_file($chip);
	return unless length $file;
	my $now = &subs::rightNow();
	my $cur = {};
	if (-e $file) {
		my $raw = eval { read_file($file) };
		my $d = eval { decode_json($raw // '') };
		$cur = $d if ref $d eq 'HASH';
	}
	# an entry older than the window belongs to another turn: start afresh
	$cur = {} if $cur->{'ts'} && $now - $cur->{'ts'} > 180000;
	$cur->{'ts'} = $now;
	foreach my $k (keys %fields) {
		$cur->{$k} = $fields{$k} if defined $fields{$k};
	}
	eval { write_file($file, encode_json($cur)) };
	return;
}

sub watch_pending_reply_take {
	my ($chip) = @_;
	my $file = &watch_pending_reply_file($chip);
	return { ok => 1, wait => 1 } unless length $file && -e $file;
	my $raw = eval { read_file($file) };
	my $d = eval { decode_json($raw // '') };
	return { ok => 1, wait => 1 } unless ref $d eq 'HASH';
	my $now = &subs::rightNow();
	if ($d->{'ts'} && $now - $d->{'ts'} > 180000) {
		unlink $file;
		return { ok => 1, wait => 1 };
	}
	if (length($d->{'text'} // '') && !$d->{'text_sent'}) {
		my %out = (ok => 1, text => $d->{'text'});
		if (length($d->{'id'} // '')) {
			# both halves are ready: hand them over together and clear
			$out{'id'} = $d->{'id'};
			$out{'base'} = $d->{'base'};
			unlink $file;
		}
		else {
			$d->{'text_sent'} = 1;
			eval { write_file($file, encode_json($d)) };
		}
		return \%out;
	}
	if (length($d->{'id'} // '') && !$d->{'id_sent'}) {
		unlink $file;
		return { ok => 1, id => $d->{'id'}, base => $d->{'base'} };
	}
	return { ok => 1, wait => 1 };
}

# A spoken answer to a voice command that came from the watch: push the reply
# text (the watch shows it on screen) and the spoken answer (a short piper clip
# the watch plays) over the bridge, so the answer lands on the wrist. No local
# say_it: the machine holding the bridge would double-talk with the watch.
sub watch_reply {
	my ($meta, $text) = @_;
	return unless $meta && $meta->{'chip_id'} && defined $text && length $text;
	my $edt = $meta->{'edt'} || 'watch';
	# The person's clock, not the log's: ts is when they started speaking. The
	# reply line below is the end-to-end number they actually feel.
	my $since_onset = (defined $meta->{'ts'} && $meta->{'ts'})
		? (&subs::rightNow() - $meta->{'ts'}) . 'ms' : '-';
	# The caller that had the request stamps t_arrival; a BLE clip has none, so
	# the line says '-' rather than inventing a zero.
	my $since_arrival = (defined $meta->{'t_arrival'} && $meta->{'t_arrival'})
		? (&subs::rightNow() - $meta->{'t_arrival'}) . 'ms' : '-';
	my $who = ' chip=' . $meta->{'chip_id'} . ' since_onset=' . $since_onset
		. ' since_arrival=' . $since_arrival;
	# A WiFi clip knows the watch's address, and a watch with no BLE bridge can
	# still collect the answer: park the words for the /watch/reply poll. A BLE
	# clip has no address and keeps the bridge as its only road.
	if (($meta->{'peer_ip'} || '') ne '') {
		&subs::watch_pending_reply_put($meta, text => $text);
	}
	# One ledger line for the reply transport, so the 5 s budget has a close:
	# asr/brain say when the words were ready, this says how they went out.
	my $reply_timing = sub {
		my ($transport) = @_;
		$log->info('voice: timing stage=reply transport=' . $transport . $who) if $log;
	};
	# The words go first and must keep their place ahead of the audio below, so
	# this send is async only when we are on the loop (see bluetooth_sender_async:
	# inside a fork it runs inline).
	&subs::bluetooth_sender_async({
		intent => 'com.jawn.president.bt.connect',
		chip_id => $meta->{'chip_id'},
		edt => $edt,
		message => { type => 'say', data => { text => $text } }
	});
	# The spoken half is optional: the Embedded panel's Audio replies toggle, on
	# by default, writes audio_replies into the device's operator_door specs.
	my $op = eval { decode_json &subs::embedded_operator_door($edt, $meta->{'chip_id'}) } || {};
	my $want = $op->{'__specs'}->{'audio_replies'};
	if (defined $want && $want eq 'off') {
		$log->info('voice: reply text-only (audio replies are off)' . $who) if $log;
		$reply_timing->('text-only');
		return;
	}
	# A device on WiFi pulls one WAV instead of receiving hundreds of BLE parts;
	# an off-WiFi device gets the BLE stream immediately. The text above is the
	# small, immediate half either way.
	my $wifi = &subs::device_wifi_reply($meta);
	if ($wifi) {
		$log->info('voice: reply transport=wifi' . $who) if $log;
		$reply_timing->('wifi');
		my $args = {
			text => $text,
			chip_id => $meta->{'chip_id'},
			edt => $edt,
			base => $wifi->{'base'},
		};
		# A clip is ingested in a subprocessor child (the route answers the watch
		# before whisper). A subprocessor asked from inside that child never runs:
		# its parent's event loop is frozen, so the fork-on-next-tick never happens.
		# The text still went out (sent inline), which is why the wrist showed the
		# words and no sound ever followed. Already off the request: run it here.
		if ($gb::subprocessed) {
			$log->info('voice: reply wifi inline (already in a subprocessor)') if $log;
			&subs::watch_reply_wifi($args);
		}
		else {
			&subs::subprocessor(sub { Mojo::IOLoop->reset; &subs::watch_reply_wifi($args) },
				{ name => 'watch reply wifi', fork => 1, args => $args });
		}
		return;
	}
	# Piper synthesizes far faster than the answer is spoken, and the WiFi path
	# runs voice_ingest inline in the request: do all of this off the request. The
	# child re-dials the database itself (bluetooth_sender reads it), so forking
	# here is safe.
	$log->info('voice: reply transport=ble' . $who) if $log;
	$reply_timing->('ble');
	my $args = { text => $text, chip_id => $meta->{'chip_id'}, edt => $edt };
	# Same trap as the WiFi branch above: a nested subprocessor is never forked, so
	# a BLE clip's reply audio was silently dropped. The voice ingest is already a
	# child; stream the parts from here.
	if ($gb::subprocessed) {
		$log->info('voice: reply audio inline (already in a subprocessor)') if $log;
		&subs::watch_reply_audio($args);
	}
	else {
		&subs::subprocessor(sub { Mojo::IOLoop->reset; &subs::watch_reply_audio($args) },
			{ name => 'watch reply audio', fork => 1, args => $args });
	}
}

# The WiFi half of a watch reply, as a named body: the subprocessor starts it by
# name on a box without fork, so it must not close over the request it came from.
# It renders one WAV the watch pulls, or streams the sound over BLE when piper
# could not render.
sub watch_reply_wifi {
	my ($args) = @_;
	my $text = defined $args->{'text'} ? $args->{'text'} : '';
	my $meta = { chip_id => $args->{'chip_id'}, edt => $args->{'edt'} };
	my $edt = $args->{'edt'} || 'watch';
	my $id = &subs::device_reply_wav($text);
	if ($id) {
		# the WiFi-only watch learns the id from its poll, not from BLE
		&subs::watch_pending_reply_put({ chip_id => $meta->{'chip_id'}, edt => $edt },
			id => $id, base => $args->{'base'});
		&subs::bluetooth_sender({
			intent => 'com.jawn.president.bt.connect',
			chip_id => $meta->{'chip_id'},
			edt => $edt,
			message => { type => 'say_audio_ready', data => { id => $id, base => $args->{'base'} } }
		});
	}
	else {
		# piper/ffmpeg failed: the BLE stream still gets the sound there
		&subs::watch_reply_stream($meta, $text);
	}
	return;
}

sub watch_reply_audio {
	my ($args) = @_;
	&subs::watch_reply_stream(
		{ chip_id => $args->{'chip_id'}, edt => $args->{'edt'} },
		defined $args->{'text'} ? $args->{'text'} : '',
	);
	return;
}

# Stream the spoken answer to the watch as PCM parts, as it is synthesized.
# One engine decides who speaks (reply_pcm_8k_stream): the warm daemon first,
# then one-shot piper, the device's own voice, a peer, and finally the cloud.
# Each part is its own bridge message (all over one connection, see
# bluetooth_stream_open), so a long answer is no longer capped by the 64 KB
# message limit - and the sound starts moving before the last word is made.
sub watch_reply_stream {
	my ($meta, $text) = @_;
	require MIME::Base64;
	# the words go first as their own message; the sound rides this one connection
	my $bt = &subs::bluetooth_stream_open({
		intent => 'com.jawn.president.bt.connect',
		chip_id => $meta->{'chip_id'},
		edt => $meta->{'edt'} || 'watch'
	});
	# A bridge that can carry the words does not always expose the streaming
	# client (the Android bridge falls back to a broadcast send and has no
	# jawn-bt script). Do not throw the sound away there: send the same parts
	# through bluetooth_sender, one message at a time, which is the path the
	# text already takes. Slower, but the deck buffers to the last part anyway.
	$log->info('voice: no stream client; sending reply audio part by part') if !$bt && $log;
	# The stream pipe is block-buffered by default: a part printed here can sit
	# in this process's buffer until 4 KB of parts accumulate, which on a slow
	# synth (the cloud path) is the first sound arriving by bufferfuls instead
	# of as it is made. Flush per print: each part already goes out as its own
	# line the moment the synthesizer hands it over.
	if ($bt) { eval { my $sel = select($bt); $| = 1; select($sel); }; }
	my $send = sub {
		my ($data) = @_;
		if ($bt) {
			{
				local $SIG{'PIPE'} = 'IGNORE';
				print {$bt} encode_json($data) . "\n";
			}
		}
		else {
			&subs::bluetooth_sender({
				intent => 'com.jawn.president.bt.connect',
				chip_id => $meta->{'chip_id'},
				edt => $meta->{'edt'} || 'watch',
				message => $data
			});
		}
	};
	my $started = &subs::rightNow();
	# The watch uses total to decide how much to preload and the deck sizes its
	# buffer from it; the clip's real length is unknown until the last chunk, so
	# send a generous estimate that both firmwares clamp.
	my $estimate = &subs::reply_pcm_estimate($text);
	my $seq = 0;
	my $parts = 0;
	my $total = 0;
	my $buf = '';
	# 768 bytes of PCM per part (~1 KB base64, ~1.1 KB of JSON) - the largest
	# part both firmwares decode whole. The deck's decoder writes into a fixed
	# 768-byte static buffer and silently truncates anything longer (jt_15
	# say_audio_add), so 768 is its hard ceiling; the watch sizes its decode
	# buffer from the part's own length (jw_05_loop2), so it takes the same
	# part without complaint. The old 512 made a 30 s answer 937 bridge
	# messages; 768 makes it 625, and every message costs the daemon a fresh
	# framed-write run (and, off the stream client, a fresh client process).
	# Anything larger is not safe on the deployed deck firmware: a 4 KB part
	# was seen to arrive as text only and be dropped.
	my $part_bytes = 768;
	# How much sound the device should hold before it starts speaking, named
	# beside the clip estimate: the firmwares' own preload floor
	# (SAY_PRELOAD_MIN, 12000 bytes = 0.75 s at 8 kHz on both boards). Both
	# firmwares now honour this field, clamped to their own bounds, and fall
	# back to deriving from `total` (clamped to 2 s) when it is absent, so an
	# answer starts at its floor instead of a full two seconds of cushion.
	my $preload = 12000;
	my $flush = sub {
		while (length($buf) >= $part_bytes) {
			my $chunk = substr($buf, 0, $part_bytes, '');
			$send->({ type => 'say_audio', data => { seq => $seq, last => 0, rate => 8000, total => $estimate, pre => $preload, audio => MIME::Base64::encode_base64($chunk, '') } });
			$seq++;
			$parts++;
		}
	};
	my ($source, $err) = &subs::reply_pcm_8k_stream($text, sub {
		$buf .= $_[0];
		$total += length $_[0];
		$flush->();
	});
	if ($total) {
		if (length $buf) {
			$send->({ type => 'say_audio', data => { seq => $seq, last => 0, rate => 8000, total => $estimate, pre => $preload, audio => MIME::Base64::encode_base64($buf, '') } });
			$seq++;
			$parts++;
			$buf = '';
		}
		$send->({ type => 'say_audio', data => { seq => $seq, last => 1, rate => 8000, total => $estimate, pre => $preload, audio => '' } });
		my $streamed = $bt ? 1 : 0;
		close $bt if $bt;
		$log->info('voice: reply audio ' . $source . ' ' . $total . ' bytes in ' . $parts
			. ' part(s) in ' . (&subs::rightNow() - $started) . 'ms over '
			. ($streamed ? 'one stream' : 'BLE sends')) if $log;
		return 1;
	}
	$log->info('voice: no reply audio rendered for the watch (text only): '
		. ($err || 'nothing rendered')) if $log;
	close $bt if $bt;
	return 0;
}

# Does this path hold a picture, not just a directory entry? A synced stub can be
# a single placeholder byte, which /file_open answers with nothing; an icon must
# not take it while the real picture is still on another machine. A sealed photo
# names itself the way Note reads it back ("Salted__", an 8-byte salt, then the
# ciphertext); an open file must answer with an image magic.
sub main_image_real_file {
	return &_main_image_real_type($_[0], qr{\Aimage/});
}

# The same test for a cover: an image OR a video. A video's poster frame is a
# legitimate app picture and /file_open?thumb=ya draws it, so an icon or a Store
# cover may name a video. A sealed container is trusted the same way.
sub main_image_real_media {
	return &_main_image_real_type($_[0], qr{\A(?:image|video)/});
}

sub _main_image_real_type {
	my ($file, $wanted) = @_;
	return 0 unless defined $file && length $file && -f $file;
	my $size = -s $file || 0;
	open my $fh, '<', $file or return 0;
	binmode $fh;
	my $head = '';
	read($fh, $head, 64);
	close $fh;
	return (substr($head, 0, 8) eq 'Salted__' && $size > 16) ? 1 : 0 if $file =~ /\.enc\z/i;
	my $type = &subs::plaintext_verdict($head);
	return (defined $type && $type =~ $wanted) ? 1 : 0;
}

# The picture an app's `main_image` setting names, as an <img> can draw it. The
# row is written per device, and a synced row can name the file on the machine
# that wrote it; a path this machine can open is used as it stands, and a foreign
# one is mapped through this device's photo folder (file_device_renamer) the way
# the gallery maps a row another machine wrote. A snapshot main image is a data
# URI that carries its own bytes. Returns '' when nothing here can be shown.
sub main_image_src {
	my ($value, $app, $thumb, $require_real, $allow_media) = @_;
	return '' unless defined $value && length $value;
	return $value if $value =~ /\Adata:image\//i;
	my $file = -e $value ? $value : '';
	if (!length $file) {
		my ($destination, $asset) = &subs::file_device_renamer({ file => $value, app => $app, type => 'image' });
		my $local = (defined $destination && defined $asset) ? $destination . $asset : '';
		$file = $local if length $local && -e $local;
	}
	return '' unless length $file;
	return '' if $require_real && !($allow_media ? &main_image_real_media($file) : &main_image_real_file($file));
	my @st = stat($file);
	# The file's own stamp is the version a browser cache needs: the same path
	# can be replaced (a re-seal, a moved file) and the picture then changes
	# without the URL changing. A blank response cached under the old URL - the
	# phone's WebView kept one after a momentary refusal - is also left behind,
	# because the first stamped URL is a different key.
	my $stamp = (@st && defined $st[9]) ? ('&v=' . $st[9] . '-' . ($st[7] // 0)) : '';
	my $src = '/file_open?file=' . &subs::url_escape_utf8($file) . $stamp
		. ((defined $app && length $app) ? '&app=' . &subs::url_escape_utf8($app) : '');
	# An icon is drawn at a few dozen pixels: the cached thumbnail is the right
	# picture, and it is also the one /file_open can draw when the original is
	# sealed or not on this machine.
	$src .= '&thumb=ya' if $thumb;
	return $src;
}

# A copy of the app's main image for a notification or another native surface:
# sealed bytes are decrypted through openssl with the passphrase in the process
# environment and resized through a pipe. Nothing plaintext is written to disk,
# not even a thumbnail cache; the caller gets the bytes (and may base64 them).
sub main_image_inline_bytes {
	my $data = shift || {};
	my $app = $data->{'app'} || '';
	my $max = $data->{'max'} || 0;
	my $value = $data->{'value'};
	$value = &subs::setting_grabber({ app => $app, setting => 'main_image' })
		unless defined $value;
	return undef unless defined $value && length $value;
	if ($value =~ /\Adata:image\/[A-Za-z0-9.+-]+;base64,(.*)\z/s) {
		my $b64 = $1;
		$b64 =~ s/\s+//g;
		my $bytes = eval { decode_base64($b64) };
		return (defined $bytes && length $bytes) ? $bytes : undef;
	}
	my $suds = eval { &subs::suds_grabber() } || '';
	return undef unless length $suds;
	my $file = -e $value ? $value : '';
	if (!length $file) {
		my ($destination, $asset) = &subs::file_device_renamer({ file => $value, app => $app, type => 'image' });
		$file = (defined $destination && defined $asset) ? $destination . $asset : '';
		$file = '' unless length $file && -e $file;
	}
	return undef unless length $file;
	my $bytes;
	if ($file =~ /\.enc\z/i) {
		my $standard = $data->{'standard'}
			|| &subs::setting_grabber({ app => 'misc', setting => 'encryption_standard' })
			|| 'aes-256-ctr';
		local $ENV{'JAWNOS_INLINE_SUDS'} = $suds;
		open(my $fh, '-|', 'openssl', 'enc', '-d', '-pass', 'env:JAWNOS_INLINE_SUDS', '-' . $standard, '-pbkdf2', '-in', $file) or return undef;
		binmode $fh;
		$bytes = do { local $/; <$fh> };
		close $fh;
		return undef if $?;
	}
	else {
		$bytes = eval { read_file($file) };
	}
	return undef unless defined $bytes && length $bytes;
	return $bytes unless $max > 0;
	my $jpg = &main_image_inline_resize($bytes, $max);
	return (defined $jpg && length $jpg) ? $jpg : $bytes;
}

sub main_image_inline_b64 {
	my $bytes = &main_image_inline_bytes(shift);
	return undef unless defined $bytes && length $bytes;
	return encode_base64($bytes, '');
}

sub main_image_inline_resize {
	my ($bytes, $max) = @_;
	return undef unless defined $bytes && length $bytes;
	my ($reader, $writer);
	my $pid = eval { open2($reader, $writer, 'magick',
		'-limit', 'memory', '128MiB', '-limit', 'map', '0',
		'-', '-resize', "${max}x${max}>", '-quality', '86', 'jpg:-') };
	return undef unless $pid;
	binmode $writer;
	print {$writer} $bytes;
	close $writer;
	binmode $reader;
	my $jpg = do { local $/; <$reader> };
	close $reader;
	waitpid($pid, 0);
	return (defined $jpg && length $jpg) ? $jpg : undef;
}

# The picture an app's icon shows: the person's own main image when there is
# one, else the active icon set's version of the app's known picture, else the
# placeholder for its pos. main_icon_maker renders this in HTML; the native
# home asks /apps/icon for the same answer as a PNG it can draw. Returns ''
# when the app has no icon at all.
sub main_icon_source {
	my $data = shift;
	my $unformatted_name = $data->{'app'};
	my $settings = $data->{'settings'};
	$settings = &subs::settings_grabber({ app => $unformatted_name }) unless $settings;
	if ($settings->{'main_image'}) {
		my $src = &subs::main_image_src($settings->{'main_image'}, $unformatted_name, 1, 1, 1);
		return $src if length $src;
	}
	# the Internet app's picture lives under the web button's name
	return &icon_for('/images/make believe/web_button.png') if $unformatted_name eq 'internet';
	if ($gb::known_appts->{$unformatted_name} && $gb::known_appts->{$unformatted_name}->{'icon'}) {
		return &icon_for($gb::known_appts->{$unformatted_name}->{'icon'});
	}
	return &icon_for('/icons/pos/' . $settings->{'pos'} . '.png') if $settings->{'pos'} && -e 'public/icons/pos/' . $settings->{'pos'} . '.png';
	# A caller may name the picture to wear when the app has none: the Notices
	# rows ask for the bell, so an app that has never been drawn still reads as a
	# notice. The gear stays the default for every other surface.
	if (defined $data->{'fallback'} && length $data->{'fallback'}) {
		return &icon_for($data->{'fallback'});
	}
	# A custom app has no entry in known_appts and may have no picture yet; the
	# same gear the start menu and search index draw keeps its window and
	# taskbar button from losing the icon entirely.
	return &icon_for('/images/decipherable/gear.png');
}

sub main_icon_maker {
	my $data = shift;
	my $unformatted_name = $data->{'app'};
	my $timestamp = $data->{'timestamp'};
	my $settings = $data->{'settings'};
	my $size = $data->{'size'} || 'tiny';
	# The icon's press is a delegated action, never an inline handler: a strict
	# CSP refuses the markup's own on*= attribute. The caller may name another
	# action (the title bar's icon opens its quiet menu) or 'none' for a
	# decorative row (the clock's app picker). The default opens the app.
	my $action = $data->{'action'};
	$action = 'window-restorer' unless defined $action && length $action;
	$settings = &subs::settings_grabber({ app => $unformatted_name }) unless $settings;
	# a window may wear a name that is not its key (the accounting app is still
	# stored under 'budget'), so the caller can name the hint it shows
	my $hint = (defined $data->{'hint'} && length $data->{'hint'}) ? $data->{'hint'} : &subs::format_name($unformatted_name);
	# a caller may want the icon to read as a control (the title bar's icon opens
	# the window's quiet controls), so it can add a class of its own
	my $extra_class = (defined $data->{'class'} && length $data->{'class'}) ? ' ' . $data->{'class'} : '';
	my $src = &subs::main_icon_source({ app => $unformatted_name, settings => $settings, fallback => $data->{'fallback'} });
	my $name_attr = &subs::html_text($unformatted_name);
	my $hint_attr = &subs::html_text($hint);
	my $class_attr = &subs::html_text($extra_class);
	my $src_attr = &subs::html_text($src);
	my $action_attr = '';
	if ($action ne 'none') {
		$action_attr = ' data-jw-action="' . &subs::html_text($action) . '"'
			. ' data-jw-app="' . $name_attr . '"'
			. ' data-jw-window="' . (0 + $timestamp) . '"';
	}
	my $main_image = '<span id="window_icon_' . (0 + $timestamp) . '" style="display:none;" class="window_icon ' . $size . '_thumb' . $class_attr . '" app="' . $name_attr . '" hint="' . $hint_attr . '"' . $action_attr . '>' . &subs::initialize_name($hint) . '</span>';
	if (length $src) {
		$main_image = '<img id="window_icon_' . (0 + $timestamp) . '" class="window_icon ' . $size . '_thumb' . $class_attr . '" app="' . $name_attr . '" hint="' . $hint_attr . '" src="' . $src_attr . '"' . $action_attr . '>';
	}
	return $main_image
}

sub device_setter {
	my $device = 'computer';
	if ($config->{'device'}) {
		$device = $config->{'device'};
	}
	elsif ($^O eq 'MSWin32' || $^O eq 'darwin') {
		$device = 'computer';
	}
	elsif (-e '/system/bin/init' || $ENV{'ANDROID_ROOT'} || $ENV{'TERMUX_VERSION'}) {
		$device = 'mobile';
	}
	else {
		my $uname = `uname -a`;
		if ($uname =~ /Android/gi) {
			$device = 'mobile';
		}
		elsif ($uname =~ /Debian/gi) {
			$device = 'server';
		}
	}
	return $device;
}

# M0 contracts (docs/roadmap-handoff.md): one door for every Android device
# command. A caller names the command without its "termux-" prefix and passes
# the argument string exactly as the shell should see it, so wrapping a call
# site changes nothing at runtime. M1 replaces these three bodies with the
# DeviceService client and the call sites stay put. The literal "termux-"
# now lives only here; scripts/termux_ledger.pl counts it.
sub device_cmd {
	my ($name, $args) = @_;
	$name = '' unless defined $name;
	$name =~ s/\Atermux-//;
	my $cmd = "termux-$name";
	return (defined $args && length $args) ? "$cmd $args" : $cmd;
}

# Run a device command through the shell. The optional prefix keeps a pipeline
# or a timeout at the call site ("timeout 8 ", 'echo "$message" | ').
sub device_run {
	my ($name, $args, $prefix) = @_;
	$prefix = '' unless defined $prefix;
	my $cmd = &device_cmd($name, $args);
	return `$prefix$cmd`;
}

# Where the Termux API app's command would be, for the capability probes that
# ask "-x" before spawning one. M1 answers this from the bridge instead.
sub device_bin {
	my ($name) = @_;
	$name = '' unless defined $name;
	$name =~ s/\Atermux-//;
	# M4: the app is com.jawnos, and its prefix is whatever the app exported;
	# the old fork's absolute path was baked here and would point at nothing.
	my $prefix = $ENV{'PREFIX'};
	$prefix = '/data/data/com.jawnos/files/usr' unless defined $prefix && length $prefix;
	return "$prefix/bin/termux-$name";
}

# The host app's identity (M4). The Java package is com.jawnos.app and every
# intent action is com.jawnos.app.*, but the *installed* package is com.jawnos
# (the app's manifest package) and in the fork it was com.termux. A component
# name is relative to the installed package ("com.jawnos/.app.X"), so both the
# action and the component follow this one value: a device still on the fork
# keeps answering its own names until it is migrated.
sub app_package {
	my $package = $ENV{'JAWNOS_APP_PACKAGE'};
	return $package if defined $package && length $package;
	# A device still on the fork keeps com.termux until it is migrated; an app's
	# own data dir is readable to its own uid, and a desktop has neither.
	return 'com.termux' if !-d '/data/data/com.jawnos' && -d '/data/data/com.termux';
	return 'com.jawnos';
}

# An intent action of the host app: JAWN_WAKE -> com.jawnos.app.JAWN_WAKE.
sub app_action {
	my ($name) = @_;
	return undef unless defined $name && length $name;
	return &app_package() . '.app.' . $name;
}

# A component of the host app, named the way `am` wants it.
sub app_component {
	my ($class) = @_;
	return undef unless defined $class && length $class;
	return &app_package() . '/.app.' . $class;
}

sub device_bridge_token_file {
	my $env = $ENV{'JAWNOS_DEVICE_TOKEN'};
	return $env if defined $env && length $env;
	return &home('~/.jawn/device.token');
}

sub device_bridge_port {
	my $port = $ENV{'JAWNOS_DEVICE_BRIDGE_PORT'};
	return $port + 0 if defined $port && $port =~ /^\d+$/;
	return 46000;
}

sub device_bridge_connect {
	require IO::Socket::INET;
	my $sock = IO::Socket::INET->new(
		PeerAddr => '127.0.0.1',
		PeerPort => &device_bridge_port(),
		Proto    => 'tcp',
		Timeout  => 1,
	);
	return $sock;
}

# M1 device bridge (docs/roadmap-handoff.md): ask the host app directly instead
# of spawning a termux-* command. One JSON line in, one back, with a request
# id, on a loopback socket the app opens (the jawn-bt pattern). Returns the
# decoded result, or undef when the bridge is not there - every caller keeps
# the termux command as its fallback, so an old app with a new tree and a new
# app with an old tree both work.
#
# The token is the app's: it writes $HOME/.jawn/device.token (mode 600) because
# the app and Termux share one uid. JAWNOS_DEVICE_TOKEN/BRIDGE_PORT exist for
# the tests and an unusual install.
sub device_call {
	my ($method, $args, $wait) = @_;
	return undef unless defined $method && length $method;

	my $now = time;
	# One missed reply is usually the app being busy, not a dead bridge. Keep
	# the cooldown short so the next poll recovers; the battery sample serves
	# the last good reading while this is in force.
	my $cooldown = 5;
	return undef if $device_bridge_memo && ($device_bridge_memo->{'until'} || 0) > $now;

	my $token = '';
	my $token_file = &device_bridge_token_file();
	if (open(my $tf, '<', $token_file)) {
		$token = <$tf> // '';
		close $tf;
		$token =~ s/\s+//g;
	}
	unless (length $token) {
		$device_bridge_memo = { until => $now + $cooldown };
		return undef;
	}

	my $sock = $device_bridge_sock;
	if ($sock && ($device_bridge_sock_pid || 0) != $$) {
		# This worker inherited the parent's socket. Its replies are not ours
		# to read, so drop the handle and open one of our own.
		close $sock;
		$sock = $device_bridge_sock = undef;
		$device_bridge_sock_pid = undef;
	}
	unless ($sock) {
		$sock = &device_bridge_connect();
		unless ($sock) {
			$device_bridge_memo = { until => $now + $cooldown };
			return undef;
		}
		$sock->autoflush(1);
		$device_bridge_sock = $sock;
		$device_bridge_sock_pid = $$;
	}

	# The pid keeps two processes from ever naming the same request; the app
	# answers with it and the reply is matched below.
	my $id = $$ * 1000003 + ++$device_bridge_seq;
	my $request = eval {
		encode_json({
			id     => $id,
			token  => $token,
			method => $method,
			args   => (ref $args eq 'HASH' ? $args : {}),
		});
	};
	if (!defined $request) { return undef; }

	my $wrote = eval {
		local $SIG{'PIPE'} = 'IGNORE';
		print {$sock} $request . "\n";
	};
	if (!$wrote) {
		# The socket is gone, not the bridge: the next call reconnects. Only a
		# bridge that cannot be reached buys the cooldown below.
		close $sock;
		$device_bridge_sock = undef;
		$device_bridge_sock_pid = undef;
		return undef;
	}

	my $answer;
	my $select = IO::Select->new($sock);
	if ($select->can_read(defined $wait ? $wait : 2)) {
		$answer = <$sock>;
	}
	unless (defined $answer) {
		# The connect and the write both worked, so the bridge is there and this
		# one call was slow. Closing the socket is enough: the next call starts
		# clean. Blanking every caller for the cooldown here is what made the
		# configure panel say "phone bridge unavailable" after one slow read.
		close $sock;
		$device_bridge_sock = undef;
		$device_bridge_sock_pid = undef;
		return undef;
	}
	$answer =~ s/\s+$//;
	my $reply = eval { decode_json($answer) };
	# Every reply names the request it answers. One that names another request
	# is a reply this call must not take as its own - a shared or stale stream -
	# so the connection goes and the next call starts clean. A reply with no id
	# at all is an older app and is trusted, as before.
	if (ref $reply eq 'HASH'
		&& defined $reply->{'id'} && $reply->{'id'} ne $id) {
		close $sock;
		$device_bridge_sock = undef;
		$device_bridge_sock_pid = undef;
		return undef;
	}
	unless (ref $reply eq 'HASH' && $reply->{'ok'} && ref $reply->{'result'} eq 'HASH') {
		# A refusal or a malformed answer is not a transport failure: fall back
		# to the termux command now, but leave the bridge enabled.
		return undef;
	}
	return $reply->{'result'};
}

sub device_thumbnail {
	my ($path, $max, $at_ms) = @_;
	return undef unless defined $path && length $path;
	$max = 256 unless defined $max && $max > 0;
	my %args = (path => $path, max => int($max));
	$args{'at_ms'} = int($at_ms) if defined $at_ms;
	# A thumbnail is an optimisation; a bridge that cannot draw the file (an
	# AVI, a huge video) must not hold the request for the full call. The
	# caller's ffmpeg pipeline handles whatever this refuses.
	my $result = &device_call('media.thumbnail', \%args, 3);
	return undef unless ref $result eq 'HASH';
	my $data = $result->{'data'};
	return undef unless defined $data && length $data;
	require MIME::Base64;
	my $bytes = MIME::Base64::decode_base64($data);
	return (defined $bytes && length $bytes) ? $bytes : undef;
}

# The robust slope of a battery history, in percentage points per hour.
# Points are { t => epoch_ms, p => percent }. A fit needs $min_points samples
# across $min_span milliseconds AND at least $min_delta points of net movement:
# on a 1% gauge a three-sample five-minute window is one integer step, not a
# rate. The slope is Theil-Sen (the median of every pairwise slope), so a
# single voltage sag or bad reading is one pair's worth of noise rather than the
# answer. Returns (slope, span_ms, samples, p25, p75, movement); the first three
# are the old contract, and p25/p75 form the confidence band the card shows as a
# range. A partial answer still carries the span/movement so a caller can tell
# "not enough time yet" from "too flat to measure".
sub battery_slope {
	my ($points, $min_points, $min_span, $min_delta) = @_;
	$min_points ||= 3;
	$min_span ||= 1200000;   # twenty minutes
	$min_delta = 2 unless defined $min_delta;
	my @raw = sort { $a->{'t'} <=> $b->{'t'} }
		grep { ref $_ eq 'HASH' && defined $_->{'p'} && defined $_->{'t'} } @{ $points || [] };
	my @p;
	my $last_t;
	foreach my $point ( @raw ) {
		my $t = $point->{'t'} + 0;
		my $v = $point->{'p'} + 0;
		next if $v < 0 || $v > 100;
		next if defined $last_t && $t <= $last_t;   # a duplicate or out of order
		# A jump this large, or a gap this long, is a new segment - a battery
		# swap, a bad read, or a board that slept through the gap - not the
		# drain being measured. Keep the newest segment.
		@p = () if @p && abs($v - $p[-1]->{'p'}) > 10;
		@p = () if @p && $t - $p[-1]->{'t'} > 1800000;
		push @p, { t => $t, p => $v };
		$last_t = $t;
	}
	return (undef, 0, 0, undef, undef, 0) unless @p;
	my $span = $p[-1]->{'t'} - $p[0]->{'t'};
	my $movement = abs($p[-1]->{'p'} - $p[0]->{'p'});
	return (undef, $span, scalar @p, undef, undef, $movement) if @p < $min_points;
	return (undef, $span, scalar @p, undef, undef, $movement) if $span < $min_span;
	return (undef, $span, scalar @p, undef, undef, $movement) if $movement < $min_delta;
	my @slopes;
	for my $i ( 0 .. $#p - 1 ) {
		for my $j ( $i + 1 .. $#p ) {
			my $dt = ($p[$j]->{'t'} - $p[$i]->{'t'}) / 3600000;   # hours
			next unless $dt > 0;
			push @slopes, ($p[$j]->{'p'} - $p[$i]->{'p'}) / $dt;
		}
	}
	return (undef, $span, scalar @p, undef, undef, $movement) unless @slopes;
	@slopes = sort { $a <=> $b } @slopes;
	my $quantile = sub {
		my $f = shift;
		my $pos = $f * (scalar(@slopes) - 1);
		my $lo = int($pos);
		my $hi = $lo + 1;
		$hi = $lo if $hi > $#slopes;
		return $slopes[$lo] + ($slopes[$hi] - $slopes[$lo]) * ($pos - $lo);
	};
	my $median = $quantile->(0.5);
	my $lo = $quantile->(0.25);
	my $hi = $quantile->(0.75);
	return ($median, $span, scalar @p, $lo, $hi, $movement);
}

1;
