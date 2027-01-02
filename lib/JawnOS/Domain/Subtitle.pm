package subs;

# Subtitles for a Music video: a WebVTT sidecar beside the file, made from a
# subtitle stream the container already carries or from whisper.cpp when it
# carries none. The sidecar is what the player's <track> and the media route
# read, so the same bytes serve this machine, a peer and the archive.
#
# One season runner writes a folder's missing sidecars outside the tree, in its
# own session, the same way the intro detector runs. That matters for two
# reasons: a transcription takes minutes per episode (far past an HTTP request)
# and an update restart must not kill a half-done season. The runner writes its
# progress and its answer to the cache; the player polls the read-only status.

use strict;
use warnings;
use feature 'signatures';

use Cwd qw(abs_path);
use File::Basename qw(basename dirname);
use IO::Select;
use IPC::Open3 qw(open3);
use JSON::PP ();
use POSIX ();
use Symbol qw(gensym);
use Time::HiRes ();

# Text subtitle codecs ffmpeg can turn into WebVTT. The image kinds (PGS, VobSub,
# DVB, XSUB) are deliberately absent: they carry pixels, not text, and mapping
# one to webvtt produces a broken file that the browser then ignores. A show
# whose only subtitle stream is image-based reaches whisper instead.
our %music_subtitle_text_codec = map { $_ => 1 } qw(
	subrip srt ass ssa mov_text webvtt text microdvd sami realtext mpl2
	pjs subviewer subviewer1 vplayer jacosub lrc
);

# The containers the Music library plays and the intro detector reads. A
# sidecar is looked for beside one of these; no other file is ever transcribed.
our %music_subtitle_video_ext = map { $_ => 1 } qw(
	mp4 mkv webm m4v avi mov mpg mpeg ts m2ts mts 3gp 3g2 ogv flv asf qt m2v vob
);

# A whisper sidecar carries two things a viewer does not want: the model's
# speaker-turn marker (`>> `) at the start of many cues and its non-speech
# annotations (`[MUSIC]`, `(Music)`, `[Sighs]`, a line of only notes). It also
# keeps a whole sentence run in one cue, so the next sentence appears as soon
# as the segment starts and can sit on screen long before it is spoken.
#
# This rewrites the sidecar on the way out: markers and annotation-only cues are
# removed, and a cue with several sentences is split into one cue per sentence,
# each getting a share of the segment's time in proportion to its words. The
# bytes on disk stay as the transcriber wrote them, so a future change to this
# pass only has to be read again, not re-transcribed.

sub music_subtitle_vtt_seconds($value) {
	$value = '' unless defined $value;
	$value =~ s/\s+//g;
	$value =~ s/,/./;
	my @parts = split /:/, $value;
	return undef if scalar @parts < 2 || scalar @parts > 3;
	my $seconds = $parts[-1] + 0;
	my $minutes = $parts[-2] + 0;
	my $hours = scalar @parts == 3 ? $parts[0] + 0 : 0;
	return $hours * 3600 + $minutes * 60 + $seconds;
}

sub music_subtitle_vtt_stamp($seconds) {
	$seconds = 0 unless defined $seconds && $seconds =~ /^\d+(?:\.\d+)?$/;
	my $ms = int($seconds * 1000 + 0.5);
	my $h = int($ms / 3600000); $ms -= $h * 3600000;
	my $m = int($ms / 60000);   $ms -= $m * 60000;
	my $s = int($ms / 1000);    $ms -= $s * 1000;
	return sprintf('%02d:%02d:%02d.%03d', $h, $m, $s, $ms);
}

# A cue that is only a sound description, not speech. Bracketed or
# parenthesised text, a run of notes, and the common un-bracketed whisper
# markers all count; a line that merely contains a bracket does not.
sub music_subtitle_annotation($text) {
	$text = '' unless defined $text;
	my $bare = $text;
	$bare =~ s/^\s+|\s+$//g;
	$bare =~ s/^>+\s*//;
	return 1 unless length $bare;
	return 1 if $bare =~ /^[\[\(（【].*[\]\)）】]$/s;
	return 1 if $bare =~ /^[♪♫\s]+$/;
	return 1 if $bare =~ /^(?:music|musique|applause|laughter|laughs|sighs|sigh|inaudible|blank_audio|silence|noise|static|wind|door closes|door opens)$/i;
	return 0;
}

sub music_subtitle_clean_vtt($text, $folder = undef) {
	return '' unless defined $text && length $text;
	# A folder's glossary rewrites the words a recogniser got wrong. Apply it once
	# to the whole sidecar before parsing: the glossary apply routine preserves the
	# header, timestamps and NOTE/STYLE blocks, so this is one file read per episode
	# instead of one per cue. The module is optional, so a tree without it is
	# unchanged; the loader is asked by name and the call is dynamic so neither an
	# unmapped tree nor a unit test that loads only this file dies on it.
	if (defined $folder && length $folder) {
		my $glossary_name = 'subs' . '::subtitle_glossary_apply';
		my $live = 0;
		{
			no strict 'refs';
			$live = defined &{$glossary_name} ? 1 : 0;
		}
		$live = 1 if !$live && eval { subs::provides('subtitle_glossary_apply') };
		if ($live) {
			my $mapped = eval {
				no strict 'refs';
				&{$glossary_name}($folder, $text);
			};
			$text = $mapped if defined $mapped && !ref $mapped;
		}
	}
	my $clean = "WEBVTT\n\n";
	my @blocks;
	my @current;
	for my $line (split /\r?\n/, $text) {
		if ($line =~ /^\s*$/) {
			push @blocks, [@current] if scalar @current;
			@current = ();
			next;
		}
		push @current, $line;
	}
	push @blocks, [@current] if scalar @current;

	my @cues;
	for my $block (@blocks) {
		my @lines = @{$block};
		next if scalar @lines && $lines[0] =~ /^WEBVTT/;
		next if scalar @lines && $lines[0] =~ /^(?:NOTE|STYLE|REGION)\b/;
		my $at = -1;
		for my $i (0 .. $#lines) {
			if ($lines[$i] =~ /-->/) { $at = $i; last; }
		}
		next if $at < 0;
		my ($left, $right) = split /\s*-->\s*/, $lines[$at], 2;
		next unless defined $right;
		my ($start_token) = $left =~ /(\d{1,2}:\d{2}(?::\d{2})?[.,]\d{1,3})/;
		my ($end_token) = $right =~ /(\d{1,2}:\d{2}(?::\d{2})?[.,]\d{1,3})/;
		next unless defined $start_token && defined $end_token;
		my $start = &music_subtitle_vtt_seconds($start_token);
		my $end = &music_subtitle_vtt_seconds($end_token);
		next unless defined $start && defined $end && $end > $start;
		my @body;
		for my $i ($at + 1 .. $#lines) {
			my $line = $lines[$i];
			$line =~ s/^\s+//;
			$line =~ s/^>+\s*//;
			$line =~ s/\s+$//;
			push @body, $line if length $line;
		}
		next unless scalar @body;
		my $text_body = join(' ', @body);
		$text_body =~ s/\s+/ /g;
		$text_body =~ s/^\s+|\s+$//g;
		next unless length $text_body;
		next if &music_subtitle_annotation($text_body);

		my @sentences = grep { length } map {
			my $sentence = $_;
			$sentence =~ s/^\s+|\s+$//g;
			$sentence;
		} split /(?<=[.!?])\s+/, $text_body;
		@sentences = ($text_body) unless scalar @sentences;
		if (scalar @sentences < 2) {
			push @cues, [ $start, $end, $text_body ];
			next;
		}
		my @weights;
		my $total = 0;
		for my $sentence (@sentences) {
			my $words = () = $sentence =~ /\S+/g;
			$words = 1 if $words < 1;
			push @weights, $words;
			$total += $words;
		}
		my $cursor = $start;
		for my $index (0 .. $#sentences) {
			my $slice = ($end - $start) * ($weights[$index] / $total);
			my $s_end = $index == $#sentences ? $end : $cursor + $slice;
			$s_end = $end if $s_end > $end;
			if ($s_end - $cursor < 0.6 && scalar @cues) {
				$cues[-1]->[1] = $s_end;
				$cues[-1]->[2] .= ' ' . $sentences[$index];
			}
			else {
				push @cues, [ $cursor, $s_end, $sentences[$index] ];
			}
			$cursor = $s_end;
		}
	}

	for my $cue (@cues) {
		next unless $cue->[1] > $cue->[0] && length $cue->[2];
		$clean .= &music_subtitle_vtt_stamp($cue->[0]) . ' --> ' . &music_subtitle_vtt_stamp($cue->[1]) . "\n";
		$clean .= $cue->[2] . "\n\n";
	}
	return $clean;
}

sub music_subtitle_sidecar($file) {
	return '' unless defined $file && length $file && !ref $file;
	return $file . '.vtt';
}

# A sidecar is ready when it is a WebVTT file with something in it. The size
# floor rejects the empty file a killed ffmpeg leaves behind; the header check
# rejects an .srt that was renamed or a garbage write.
sub music_subtitle_ready($file) {
	my $side = &music_subtitle_sidecar($file);
	return 0 unless length $side && -e $side && -s _ > 20;
	open(my $fh, '<', $side) or return 0;
	my $first = <$fh>;
	close($fh);
	$first = '' unless defined $first;
	$first =~ s/\A(?:\x{feff}|\xEF\xBB\xBF)//;
	return $first =~ /\AWEBVTT\b/ ? 1 : 0;
}

# The episodes of one show folder: the files directly inside it, in name order.
# A show is a folder of episodes, so a subfolder is not walked; that keeps a
# season sheet's Generate button from transcribing a whole library by accident.
sub music_subtitle_episodes($folder) {
	return () unless defined $folder && length $folder && -d $folder;
	opendir(my $dh, $folder) or return ();
	my @found;
	while (defined(my $name = readdir($dh))) {
		next if $name eq '.' || $name eq '..';
		next if $name =~ /\A\./;
		next if $name =~ /\.enc\z/i;
		my ($ext) = $name =~ /\.([^.]+)\z/;
		next unless defined $ext && $music_subtitle_video_ext{lc $ext};
		my $path = $folder . '/' . $name;
		next unless -f $path;
		push @found, $path;
	}
	closedir($dh);
	return sort @found;
}

sub music_subtitle_counts($folder) {
	my @episodes = &music_subtitle_episodes($folder);
	my $ready = 0;
	$ready++ for grep { &music_subtitle_ready($_) } @episodes;
	return {
		total   => scalar(@episodes),
		ready   => $ready,
		missing => scalar(@episodes) - $ready,
	};
}

# The global stream index of the first text subtitle stream, or undef. The
# index is global (not the subtitle ordinal) because the extraction maps it as
# `-map 0:<index>`, which cannot pick the wrong stream.
sub music_subtitle_text_stream($file) {
	return undef unless defined $file && length $file && -f $file;
	my $err = gensym;
	my ($in, $out, $pid);
	my $opened = eval {
		$pid = open3($in, $out, $err, 'ffprobe',
			'-v', 'error',
			'-select_streams', 's',
			'-show_entries', 'stream=index,codec_name',
			'-of', 'json',
			$file,
		);
		1;
	};
	return undef unless $opened && $pid;
	close($in);
	my $json = do { local $/; <$out> // '' };
	close($out);
	close($err);
	waitpid($pid, 0);
	return undef unless ($? >> 8) == 0 && length $json;
	my $data = eval { JSON::PP->new->decode($json) };
	return undef unless ref $data eq 'HASH' && ref $data->{'streams'} eq 'ARRAY';
	for my $stream ( @{ $data->{'streams'} } ) {
		next unless ref $stream eq 'HASH';
		my $codec = lc($stream->{'codec_name'} // '');
		next unless length $codec && $music_subtitle_text_codec{$codec};
		my $index = $stream->{'index'};
		return $index + 0 if defined $index && $index =~ /^\d+$/;
	}
	return undef;
}

# Extract the first text subtitle stream to a sidecar. The write lands on a
# temporary name and is renamed only after the header validates, so a reader
# never sees a half-written file and a killed run leaves no sidecar that looks
# ready.
sub music_subtitle_extract($file, $out = undef) {
	return 0 unless defined $file && length $file && -f $file;
	my $stream = &music_subtitle_text_stream($file);
	return 0 unless defined $stream;
	my $side = ($out && length $out) ? $out : &music_subtitle_sidecar($file);
	return 0 unless length $side;
	my $tmp = $side . '.tmp' . &random_string_creator(8);
	my $ok = system('timeout', '60', 'ffmpeg',
		'-nostdin', '-loglevel', 'error', '-y',
		'-i', $file,
		'-map', '0:' . $stream,
		'-c:s', 'webvtt',
		'-f', 'webvtt',
		$tmp,
	) == 0;
	unless ($ok && -e $tmp && -s _ > 20) {
		unlink($tmp) if -e $tmp;
		return 0;
	}
	open(my $fh, '<', $tmp) or do { unlink($tmp); return 0; };
	my $first = <$fh> // '';
	close($fh);
	$first =~ s/\A(?:\x{feff}|\xEF\xBB\xBF)//;
	unless ($first =~ /\AWEBVTT\b/) {
		unlink($tmp);
		return 0;
	}
	unless (rename($tmp, $side)) {
		unlink($tmp);
		return 0;
	}
	return 1;
}

# A WebVTT sidecar needs a whisper-cli that understands -ovtt and -of. The
# pywhispercpp wrapper is a shell script around whisper_tool.py; an older
# installed wrapper silently ignored those flags, so the transcription exited 0
# with no file and read as "whisper.cpp did not write a subtitle file". Prefer
# the hand-built binary (always VTT-capable), then any wrapper whose text - or
# whose sibling whisper_tool.py - names the flags.
sub music_subtitle_cli_writes_vtt($bin) {
	return 0 unless defined $bin && length $bin && -x $bin;
	return 1 if -B $bin;
	my $text = '';
	if (open(my $fh, '<', $bin)) { local $/; $text = <$fh> // ''; close($fh); }
	return 1 if $text =~ /(?:-ovtt|--output-vtt|output_vtt|write_vtt)/;
	my ($dir) = $bin =~ m{\A(.*)/[^/]*\z};
	$dir = '.' unless defined $dir && length $dir;
	my $tool = $dir . '/whisper_tool.py';
	if (-f $tool && open(my $th, '<', $tool)) {
		local $/;
		my $body = <$th> // '';
		close($th);
		return 1 if $body =~ /(?:-ovtt|--output-vtt|output_vtt|write_vtt)/;
	}
	return 0;
}

sub music_subtitle_cli_bin() {
	my @candidates;
	# A native build is preferred over the Python wrapper: it is the one that can
	# carry the iGPU (Vulkan) backend, and an older installed wrapper silently
	# ignored the VTT flags. The Vulkan marker is written only after a successful
	# build and start, so a half-finished build is not chosen.
	my $marker = &home('~/.local/share/jawnos/whisper/whisper-vulkan.json');
	if (-e $marker && open(my $mh, '<', $marker)) {
		local $/;
		my $body = <$mh> // '';
		close($mh);
		my $info = eval { JSON::PP->new->decode($body) };
		push @candidates, $info->{'path'}
			if ref $info eq 'HASH' && defined $info->{'path'} && !ref $info->{'path'} && length $info->{'path'};
	}
	push @candidates, &home('~/whisper.cpp/build-vulkan/bin/whisper-cli');
	push @candidates, &home('~/whisper.cpp/build/bin/whisper-cli');
	push @candidates, &whisper_cli_bin();
	foreach my $dir (split /:/, ($ENV{'PATH'} // '')) {
		next unless length $dir;
		push @candidates, $dir . '/whisper-cli';
	}
	push @candidates, &whisper_root() . '/venv/bin/whisper-cli';
	my %seen;
	for my $bin (@candidates) {
		next unless defined $bin && length $bin && -x $bin && !$seen{$bin}++;
		return $bin if &music_subtitle_cli_writes_vtt($bin);
	}
	return '';
}

# The recogniser options the music app stores, read once per episode. A coderef
# rather than a named sub: the domain loader maps every public name, and this is
# only ever called from this file. Defaults are the command this tree ran before
# the settings existed: base, auto-detect, four threads, no VAD, no beam, and
# whisper's own context default (-1). A folder's glossary, when the glossary
# module is installed, rides in as the initial prompt.
#
# A test reaches the same value through $subs::music_subtitle_options.
our $music_subtitle_options = sub ($folder, $opts = undef) {
	$opts = {} unless ref $opts eq 'HASH';
	my $read = sub ($key, $setting, $default) {
		return $opts->{$key} if exists $opts->{$key} && defined $opts->{$key};
		# The call itself is the load: in the runner the settings module is lazy,
		# so a `defined &subs::setting_grabber` guard would silently skip every
		# setting. A tree without the loader (a unit test) dies here and the eval
		# falls back to the default.
		my $value = eval { &subs::setting_grabber({ app => 'music', setting => $setting }) };
		return $value if defined $value;
		return $default;
	};

	my $model = $read->('model', 'subtitles_model', 'base');
	$model = '' unless defined $model && !ref $model;
	$model =~ s/^\s+|\s+$//g;
	$model = 'base' unless length $model;

	my $language = $read->('language', 'subtitles_language', 'auto');
	$language = '' unless defined $language && !ref $language;
	$language =~ s/^\s+|\s+$//g;
	$language = 'auto' unless $language eq 'auto' || $language =~ /^[A-Za-z]{2,3}$/;

	my $threads = $read->('threads', 'subtitles_threads', 4);
	$threads = 4 unless defined $threads && $threads =~ /^\d+$/ && $threads > 0;
	$threads = 64 if $threads > 64;

	my $vad = $read->('vad', 'subtitles_vad', 0);
	$vad = (defined $vad && $vad =~ /^\s*(?:1|true|on|yes)\s*$/i) ? 1 : 0;

	my $beam = $read->('beam', 'subtitles_beam', '');
	my $beam_size = 0;
	if (defined $beam && $beam =~ /^\s*\d+\s*$/) { $beam_size = $beam + 0; }
	elsif (defined $beam && $beam =~ /^\s*(?:1|true|on|yes)\s*$/i) { $beam_size = 5; }
	$beam_size = 0 if $beam_size < 2;

	my $context = $read->('context', 'subtitles_context', -1);
	$context = -1 unless defined $context && $context =~ /^\s*-?\d+\s*$/;

	my $prompt;
	if (exists $opts->{'prompt'}) {
		$prompt = $opts->{'prompt'};
	}
	else {
		$prompt = '';
		if (defined $folder && length $folder) {
			my $glossary_for = 'subs' . '::subtitle_glossary_for';
			my $live = 0;
			{
				no strict 'refs';
				$live = defined &{$glossary_for} ? 1 : 0;
			}
			$live = 1 if !$live && eval { subs::provides('subtitle_glossary_for') };
			if ($live) {
				my $got = eval {
					no strict 'refs';
					&{$glossary_for}($folder);
				};
				# subtitle_glossary_for returns the whole glossary; accept a bare
				# prompt too, so a different module shape cannot silently disable it.
				if (ref $got eq 'HASH') {
					$prompt = $got->{'prompt'}
						if defined $got->{'prompt'} && !ref $got->{'prompt'};
				}
				elsif (defined $got && !ref $got) {
					$prompt = $got;
				}
			}
		}
	}
	$prompt = '' if !defined $prompt || ref $prompt;
	$prompt =~ s/^\s+|\s+$//g;

	return {
		model    => $model,
		language => $language,
		threads  => $threads + 0,
		vad      => $vad,
		beam     => $beam_size,
		context  => $context + 0,
		prompt   => $prompt,
	};
};

# Transcribe one video with whisper.cpp into a WebVTT sidecar. ffmpeg decodes
# the first audio track to 16 kHz mono and whisper-cli reads it from stdin, the
# same pipeline the one-shot transcriber uses. The settings choose the model,
# language and threads, an optional glossary prompt, and VAD/beam/context. `-pp`
# prints a percentage on stderr (the pywhispercpp wrapper does too); the
# callback is handed the newest one, so a long episode has moving progress
# instead of one long silence. A named model that is not installed falls back to
# base, then tiny, so an unconfigured machine behaves as it always did.
# --- tinyasr: the optional CPU engine for a video's subtitles ---------------
# tinyasr's file mode returns one word object per word with start and end
# times (seconds) and a join flag for punctuation and paragraph breaks. This
# turns those words into a WebVTT sidecar, the same file (header, cues,
# timestamps) the whisper branch writes, so the player, the media route and a
# peer read it unchanged. A language pack that is not installed, or a decode
# that fails, leaves the caller free to fall back to whisper.cpp.

sub music_subtitle_words($pieces) {
	# tinyasr-run's pieces array (an array of word arrays) flattened to word
	# hashes with numeric start/end seconds and the join flag. A paragraph
	# break word (text of only whitespace, usually "\n") is kept with blank => 1
	# so the cue builder can start a new cue there.
	my $words = [];
	foreach my $piece (@{ ref $pieces eq 'ARRAY' ? $pieces : [] }) {
		next unless ref $piece eq 'ARRAY';
		foreach my $word (@$piece) {
			next unless ref $word eq 'HASH';
			my $text = defined $word->{'text'} && !ref $word->{'text'} ? $word->{'text'} : '';
			next unless length $text;
			my $start = (defined $word->{'start'} && $word->{'start'} =~ /^-?\d+(?:\.\d+)?$/)
				? $word->{'start'} + 0 : 0;
			my $end = (defined $word->{'end'} && $word->{'end'} =~ /^-?\d+(?:\.\d+)?$/)
				? $word->{'end'} + 0 : $start;
			$start = 0 if $start < 0;
			$start = 86_400 if $start > 86_400;
			$end = $start if $end < $start;
			$end = 86_400 if $end > 86_400;
			push @$words, {
				text  => $text,
				start => $start,
				end   => $end,
				join  => ($word->{'join'} ? 1 : 0),
				blank => ($text =~ /^\s+$/ ? 1 : 0),
			};
		}
	}
	return $words;
}

sub music_subtitle_vtt_text($words, $max_chars = 84, $max_seconds = 6.0) {
	# Words to a stripped WebVTT sidecar. Cues break at a sentence end, a
	# paragraph marker, a long silence (1.5 s), 84 characters or 6 seconds, so
	# lines read like the cleaner's sentence-split whisper output. Returns ''
	# when there is no speech to show.
	$max_chars = 84 unless defined $max_chars && $max_chars =~ /^\d+$/ && $max_chars >= 20;
	$max_seconds = 6.0 unless defined $max_seconds && $max_seconds =~ /^\d+(?:\.\d+)?$/ && $max_seconds > 0;
	$words = [] unless ref $words eq 'ARRAY';
	my (@cues, @cur);
	my ($cur_text, $last_end, $prev_end) = ('', undef, 0);
	my $flush = sub {
		return unless @cur;
		my $text = $cur_text;
		$text =~ s/\s+/ /g;
		$text =~ s/^\s+|\s+$//g;
		$text =~ s/-->/-- >/g;
		my $start = $cur[0]->{'start'} + 0;
		my $end = $cur[-1]->{'end'} + 0;
		@cur = ();
		$cur_text = '';
		return unless length $text;
		return if &music_subtitle_annotation($text);
		$start = 0 if $start < 0;
		$start = $prev_end if $start < $prev_end;
		$end = $start + 0.3 if $end <= $start;
		$prev_end = $end;
		push @cues, { start => $start, end => $end, text => $text };
	};
	foreach my $word (@$words) {
		next unless ref $word eq 'HASH';
		my $text = $word->{'text'} // '';
		my $start = $word->{'start'} + 0;
		my $end = $word->{'end'} + 0;
		if ($word->{'blank'}) {
			$flush->();
			$last_end = $end if !defined $last_end || $end > $last_end;
			next;
		}
		my $gap = (defined $last_end && ($start - $last_end) > 1.5) ? 1 : 0;
		$flush->() if $gap && @cur;
		my $candidate = length $cur_text
			? ($word->{'join'} ? $cur_text . $text : $cur_text . ' ' . $text)
			: $text;
		if (@cur && (length($candidate) > $max_chars
			|| ($end - $cur[0]->{'start'}) > $max_seconds)) {
			$flush->();
			$candidate = $text;
		}
		push @cur, $word;
		$cur_text = $candidate;
		$last_end = $end if !defined $last_end || $end > $last_end;
		if ($text =~ /[.!?\x{2026}]["'\x{201D}\x{2019}\)\]]*\z/) {
			$flush->();
		}
	}
	$flush->();
	return '' unless @cues;
	my $vtt = "WEBVTT\n\n";
	my $i = 0;
	foreach my $cue (@cues) {
		$i++;
		$vtt .= $i . "\n"
			. &music_subtitle_vtt_stamp($cue->{'start'}) . ' --> '
			. &music_subtitle_vtt_stamp($cue->{'end'}) . "\n"
			. $cue->{'text'} . "\n\n";
	}
	return $vtt;
}

sub music_subtitle_tinyasr($file, $out, $progress = undef, $opts = undef, $settings = undef) {
	return (0, 'no file') unless defined $file && length $file && -f $file;
	$opts = {} unless ref $opts eq 'HASH';
	my $folder = (defined $opts->{'folder'} && !ref $opts->{'folder'} && length $opts->{'folder'})
		? $opts->{'folder'} : dirname($file);
	$settings = $music_subtitle_options->($folder, $opts) unless ref $settings eq 'HASH';
	my $bin = &tinyasr_run_bin();
	return (0, 'tinyasr is not installed on this machine') unless length $bin;
	my $vad = &tinyasr_vad_file();
	return (0, 'tinyasr is not installed on this machine') unless length $vad;
	my $side = ($out && length $out) ? $out : &music_subtitle_sidecar($file);
	return (0, 'no sidecar path') unless length $side;
	my $language = $settings->{'language'} // 'auto';
	my $auto = ($language eq 'auto') ? 1 : 0;
	my @candidates;
	my $code = '';
	if ($auto) {
		foreach my $house (qw(en es fr de it pt ja ko zh)) {
			my $pack = &tinyasr_model_file($house);
			next unless length $pack;
			push @candidates, &tinyasr_lang_code($house);
		}
		return (0, 'tinyasr has no language pack installed') unless @candidates;
		if (scalar @candidates == 1) {
			$code = $candidates[0];
			$auto = 0;
		}
		elsif (!length &tinyasr_lid_file()) {
			return (0, 'tinyasr has no language model (tinylid) for Auto');
		}
	}
	else {
		$code = &tinyasr_lang_code($language);
		my $pack = &tinyasr_model_file($language);
		return (0, "tinyasr has no language pack installed for $language")
			unless length $pack && -s $pack;
	}
	require File::Temp;
	my ($tfh, $wavfile) = eval {
		File::Temp::tempfile('jawnos-subtitle-XXXXXX', SUFFIX => '.wav', TMPDIR => 1, UNLINK => 0);
	};
	return (0, 'could not make a temporary audio file') unless defined $wavfile && length $wavfile;
	close($tfh) if $tfh;
	my $cleanup = sub { unlink $wavfile if defined $wavfile && -e $wavfile; };
	my ($ff_status) = &_run_bounded(
		['ffmpeg', '-nostdin', '-y', '-loglevel', 'error', '-i', $file,
			'-map', '0:a:0', '-vn', '-f', 'wav', '-ar', '16000', '-ac', '1',
			'-acodec', 'pcm_s16le', $wavfile], undef, 120);
	unless ($ff_status == 0 && -s $wavfile) {
		$cleanup->();
		return (0, $ff_status == -1 ? 'ffmpeg took too long to decode the audio'
			: 'the audio track could not be decoded');
	}
	if ($auto) {
		my $lid = &tinyasr_lid_file();
		my @dargs = ($bin, '--detect', '--lid', $lid, '--vad', $vad,
			'--candidates', join(',', @candidates), '--file', $wavfile);
		my ($dstatus, $djson) = &_run_bounded(\@dargs, undef, 120);
		my $ddoc = eval { JSON::PP->new->decode($djson) };
		if ($dstatus != 0 || ref $ddoc ne 'HASH' || ($ddoc->{'ok'} // 0) != 1
			|| !defined $ddoc->{'lang'} || !length $ddoc->{'lang'}) {
			$cleanup->();
			return (0, 'tinyasr could not detect the spoken language');
		}
		my $detected = $ddoc->{'lang'};
		my $safe = $detected =~ /^[A-Za-z][A-Za-z0-9_-]{0,31}$/ ? 1 : 0;
		unless ($safe && length &tinyasr_model_file($detected)) {
			$cleanup->();
			return (0, 'tinyasr detected a language with no installed pack');
		}
		$code = $detected;
		$auto = 0;
	}
	my $pack = &tinyasr_model_file($code);
	if (!length $pack || !-s $pack) {
		my $en = &tinyasr_model_file('en');
		if (length $en && -s $en) {
			$pack = $en;
			$code = 'en';
		}
		else {
			$cleanup->();
			return (0, "tinyasr has no language pack installed for $code");
		}
	}
	my $para = &tinyasr_para_file();
	my $threads = $settings->{'threads'};
	$threads = 2 unless defined $threads && $threads =~ /^\d+$/ && $threads >= 1 && $threads <= 64;
	my @argv = ($bin, '--model', $pack, '--vad', $vad, '--lang', $code,
		'--threads', $threads, '--progress');
	push @argv, '--para', $para if length $para;
	push @argv, '--context', $settings->{'prompt'} if defined $settings->{'prompt'} && length $settings->{'prompt'};
	push @argv, '--file', $wavfile;
	my ($in, $stdout);
	my $errh = gensym;
	my $pid = eval { open3($in, $stdout, $errh, @argv) };
	unless ($pid) {
		$cleanup->();
		return (0, 'could not start tinyasr');
	}
	close($in);
	my $select = IO::Select->new($stdout, $errh);
	my $out_fd = fileno($stdout);
	my $timeout = $ENV{'JAWNOS_TINYASR_SUBTITLE_TIMEOUT'};
	$timeout = 1800 unless defined $timeout && $timeout =~ /^\d+$/ && $timeout >= 30 && $timeout <= 14400;
	my $deadline = Time::HiRes::time() + $timeout;
	my ($json, $buf, $last_pct) = ('', '', -1);
	my $timed_out = 0;
	while ($select->count) {
		my $left = $deadline - Time::HiRes::time();
		if ($left <= 0) {
			$timed_out = 1;
			last;
		}
		my @ready = $select->can_read($left > 5 ? 5 : $left);
		next unless @ready;
		for my $fh (@ready) {
			my $chunk = '';
			my $n = sysread($fh, $chunk, 8192);
			if (defined $n && $n == 0) { $select->remove($fh); next; }
			next unless defined $n && $n > 0;
			if (fileno($fh) == $out_fd) { $json .= $chunk; next; }
			$buf .= $chunk;
			while ($buf =~ s/\A([^\n]*)\n//) {
				my $line = $1;
				if ($line =~ /tinyasr progress = (\d+)%/) {
					my $pct = $1 + 0;
					$pct = 100 if $pct > 100;
					next if $pct <= $last_pct;
					$last_pct = $pct;
					$progress->($pct) if ref $progress eq 'CODE';
				}
			}
			$buf = substr($buf, -4096) if length($buf) > 8192;
		}
	}
	if ($timed_out) {
		eval { close($stdout) };
		eval { close($errh) };
		&_reap_bounded($pid);
		$cleanup->();
		return (0, 'tinyasr took too long to transcribe the audio');
	}
	waitpid($pid, 0);
	my $status = $? >> 8;
	$cleanup->();
	return (0, 'tinyasr could not transcribe the audio') unless $status == 0 && length $json;
	$progress->(100) if ref $progress eq 'CODE' && $last_pct < 100;
	my $doc = eval { JSON::PP->new->decode($json) };
	return (0, 'tinyasr wrote an unreadable result')
		unless ref $doc eq 'HASH' && ref $doc->{'pieces'} eq 'ARRAY';
	my $words = &music_subtitle_words($doc->{'pieces'});
	my $vtt = &music_subtitle_vtt_text($words);
	return (0, 'tinyasr heard no speech in the file') unless length $vtt;
	my $tmpbase = $file . '.subtitle' . &random_string_creator(8);
	my $tmpvtt = $tmpbase . '.vtt';
	my $fh;
	unless (open($fh, '>', $tmpvtt)) {
		return (0, 'the subtitle file could not be written');
	}
	binmode($fh);
	print {$fh} $vtt;
	close($fh);
	unless (rename($tmpvtt, $side)) {
		unlink $tmpvtt if -e $tmpvtt;
		return (0, 'the subtitle file could not be saved');
	}
	return (1, '');
}

sub music_subtitle_whisper($file, $out, $progress = undef, $opts = undef) {
	return (0, 'no file') unless defined $file && length $file && -f $file;
	$opts = {} unless ref $opts eq 'HASH';
	my $folder = (defined $opts->{'folder'} && !ref $opts->{'folder'} && length $opts->{'folder'})
		? $opts->{'folder'} : dirname($file);
	my $settings = $music_subtitle_options->($folder, $opts);
	my $tiny_note = '';
	if (($settings->{'model'} // '') eq 'tinyasr') {
		my ($t_ok, $t_err) = &music_subtitle_tinyasr($file, $out, $progress, $opts, $settings);
		return (1, '') if $t_ok;
		$tiny_note = defined $t_err ? $t_err : '';
	}
	my $bin = &music_subtitle_cli_bin();
	unless (length $bin) {
		return (0, $tiny_note && length $tiny_note ? $tiny_note
			: 'no whisper.cpp here can write WebVTT; run scripts/jawnos_deps.pl --extras-only --install or build whisper.cpp');
	}
	my $model = &whisper_model_file($settings->{'model'});
	$model = &whisper_model_file('base') unless length $model && -e $model;
	$model = &whisper_model_file('tiny') unless length $model && -e $model;
	unless (length $model && -e $model) {
		return (0, $tiny_note && length $tiny_note ? $tiny_note : 'whisper.cpp has no model installed');
	}
	my $side = ($out && length $out) ? $out : &music_subtitle_sidecar($file);
	return (0, 'no sidecar path') unless length $side;
	my $tmpbase = $file . '.subtitle' . &random_string_creator(8);
	my $tmpvtt = $tmpbase . '.vtt';
	my $runner = join(' ', map { &shell_quote($_) } &whisper_launch_argv($bin));
	my @flags = (
		'-m', &shell_quote($model), '-f', '-', '-ovtt', '-of', &shell_quote($tmpbase),
		'-t', $settings->{'threads'}, '-l', &shell_quote($settings->{'language'}), '-pp', '-np',
	);
	if (length $settings->{'prompt'}) {
		push @flags, '--prompt', &shell_quote($settings->{'prompt'}), '--carry-initial-prompt';
	}
	push @flags, '--vad' if $settings->{'vad'};
	push @flags, '-bs', $settings->{'beam'} if $settings->{'beam'} > 1;
	push @flags, '-mc', $settings->{'context'} if $settings->{'context'} >= 0;
	my $cmd = sprintf(
		'nice -n 19 ffmpeg -nostdin -loglevel error -i %s -map 0:a:0 -vn -f wav -ar 16000 -ac 1 -acodec pcm_s16le - | nice -n 19 %s %s',
		&shell_quote($file), $runner, join(' ', @flags)
	);
	my $err = gensym;
	my ($in, $stdout, $pid);
	my $opened = eval { $pid = open3($in, $stdout, $err, 'sh', '-c', $cmd); 1; };
	unless ($opened && $pid) {
		unlink($tmpvtt) if -e $tmpvtt;
		return (0, 'could not start whisper.cpp');
	}
	close($in);
	binmode($stdout);
	binmode($err);
	my $select = IO::Select->new($stdout, $err);
	my $out_fd = fileno($stdout);
	my $buf = '';
	my $last = -1;
	while ($select->count) {
		my @ready = $select->can_read(5);
		next unless @ready;
		for my $fh (@ready) {
			my $chunk = '';
			my $n = sysread($fh, $chunk, 8192);
			if (defined $n && $n == 0) {
				$select->remove($fh);
				next;
			}
			next unless defined $n && $n > 0;
			next if fileno($fh) == $out_fd;   # the transcript text, not wanted
			$buf .= $chunk;
			while ($buf =~ /progress\s*=\s*(\d+)%/g) {
				my $pct = $1 + 0;
				next if $pct <= $last;
				$last = $pct;
				$progress->($pct) if ref $progress eq 'CODE';
			}
			# The callback line is short and repeats; keep only a tail so a long
			# episode's stderr cannot grow without bound.
			$buf = substr($buf, -4096) if length($buf) > 8192;
		}
	}
	waitpid($pid, 0);
	my $status = $? >> 8;
	unless ($status == 0 && -e $tmpvtt && -s _ > 20) {
		unlink($tmpvtt) if -e $tmpvtt;
		return (0, 'whisper.cpp did not write a subtitle file');
	}
	open(my $fh, '<', $tmpvtt) or do { unlink($tmpvtt); return (0, 'the subtitle file could not be read'); };
	my $first = <$fh> // '';
	close($fh);
	$first =~ s/\A(?:\x{feff}|\xEF\xBB\xBF)//;
	unless ($first =~ /\AWEBVTT\b/) {
		unlink($tmpvtt);
		return (0, 'whisper.cpp wrote something that is not WebVTT');
	}
	unless (rename($tmpvtt, $side)) {
		unlink($tmpvtt);
		return (0, 'the subtitle file could not be saved');
	}
	return (1, '');
}

# The tree the runner and the generator live in. A relative script path is
# resolved against the worker's cwd, which is normally the tree root but is not
# guaranteed after a restart or when a hand-run script has chdir'd elsewhere;
# the module's own absolute path is the stable answer.
sub music_subtitle_root() {
	my $file = abs_path(__FILE__) // '';
	if (length $file) {
		my $root = $file;
		$root =~ s{/lib/JawnOS/Domain/[^/]+\.pm\z}{};
		return $root if $root ne $file && length $root;
	}
	return abs_path('.') // '';
}

# The job body the detached runner and the Minion fallback share. It starts
# scripts/subtitle_generate.pl once, reads its JSON progress lines from stderr
# and its final report from stdout, and keeps the cache row the player polls.
sub music_subtitle_run($folder, $file, $pid, $force = 0) {
	my $key = &music_subtitle_key($folder);
	unless (defined $folder && length $folder && -d $folder) {
		&cache_delete({ app => 'music', context => 'subtitle_job', subcontext => $key }) if length $key;
		return { ok => 0, error => 'the show folder is not here' };
	}
	$pid = 0 unless defined $pid && $pid =~ /^\d+$/;
	my $seed = &cache_get({ app => 'music', context => 'subtitle_job', subcontext => $key });
	my $start = (ref $seed eq 'HASH' && $seed->{'start'}) ? $seed->{'start'} : Time::HiRes::time();
	# The runner knows the denominator before the child's first episode: one
	# file, or the folder's episode count. The player can then say "0 of 12"
	# from the first poll instead of waiting for the generator's first line.
	my $total = (defined $file && length $file) ? 1 : &music_subtitle_counts($folder)->{'total'};
	# Claim the row with this runner's pid before the child's first progress line.
	# The launcher writes a pidless "starting" row; a status poll that sees no pid
	# after 30 s treats it as dead and deletes it, and a busy database can delay
	# the child's first write past that window. The pid makes the run visible at
	# once and keeps the poll from clearing it.
	if (length $key) {
		&cache_set(
			{ app => 'music', context => 'subtitle_job', subcontext => $key, warranty => '-2h' },
			{
				at => time, start => int($start), pid => $pid + 0, runner => ($pid ? 1 : 0),
				phase => 'starting', done => 0, total => $total + 0, percent => 0, label => '',
			},
		);
	}
	my $output = '';
	my $err = gensym;
	my ($in, $out, $child);
	my $root = &music_subtitle_root();
	my $generator = length $root ? $root . '/scripts/subtitle_generate.pl' : 'scripts/subtitle_generate.pl';
	my @args = ($^X, $generator, '--json', '--progress');
	push @args, '--force' if $force;
	push @args, '--file', $file if defined $file && length $file;
	push @args, $folder;
	my $opened = eval { $child = open3($in, $out, $err, @args); 1; };
	unless ($opened && $child) {
		&cache_delete({ app => 'music', context => 'subtitle_job', subcontext => $key }) if length $key;
		return { ok => 0, error => 'could not start the subtitle generator' };
	}
	close($in);
	binmode($out);
	binmode($err);

	my $select = IO::Select->new($out, $err);
	my $out_fd = fileno($out);
	my $errbuf = '';
	my $last_write = 0;
	my $last_phase = '';

	# Same shape as the intro scan's row: about one write a second within a
	# phase, and one on every phase change. A supplied percent is honoured, so
	# whisper's own progress moves the bar between episodes instead of only at
	# each boundary.
	my $write_progress = sub {
		my ($p) = @_;
		return unless length $key && ref $p eq 'HASH';
		my $phase = $p->{'phase'} // '';
		my $done = $p->{'done'} // 0;
		my $total = $p->{'total'} // 0;
		my $now = Time::HiRes::time();
		my $phase_changed = $phase ne $last_phase;
		return if !$phase_changed && ($now - $last_write) < 1;
		my $percent = defined $p->{'percent'}
			? $p->{'percent'} + 0
			: ($total > 0 ? int($done / $total * 1000) / 10 : 0);
		$percent = 0 if $percent < 0;
		$percent = 100 if $percent > 100;
		my $ok = eval {
			&cache_set(
				{ app => 'music', context => 'subtitle_job', subcontext => $key, warranty => '-2h' },
				{
					at      => int($now),
					start   => int($start),
					pid     => $pid + 0,
					runner  => ($pid ? 1 : 0),
					phase   => $phase,
					done    => $done + 0,
					total   => $total + 0,
					percent => $percent,
					label   => ($p->{'label'} // ''),
				},
			);
			1;
		};
		if ($ok) {
			$last_write = $now;
			$last_phase = $phase;
		}
		return;
	};

	while ($select->count) {
		my @ready = $select->can_read(5);
		next unless @ready;
		for my $fh (@ready) {
			my $buf = '';
			my $n = sysread($fh, $buf, 8192);
			if (defined $n && $n == 0) {
				$select->remove($fh);
				next;
			}
			next unless defined $n && $n > 0;
			if (fileno($fh) == $out_fd) {
				$output .= $buf;
				next;
			}
			$errbuf .= $buf;
			while ($errbuf =~ s/\A([^\n]*)\n//) {
				my $line = $1;
				next unless length $line;
				my $p = eval { JSON::PP->new->decode($line) };
				$write_progress->($p) if ref $p eq 'HASH';
			}
		}
	}
	if (length $errbuf) {
		my $p = eval { JSON::PP->new->decode($errbuf) };
		$write_progress->($p) if ref $p eq 'HASH';
	}
	waitpid($child, 0);
	my $status = $? >> 8;

	my $result = eval { JSON::PP->new->decode($output || '') };
	unless ($status == 0 && ref $result eq 'HASH' && $result->{'ok'}) {
		&cache_delete({ app => 'music', context => 'subtitle_job', subcontext => $key }) if length $key;
		my $error = (ref $result eq 'HASH' && $result->{'error'}) ? $result->{'error'} : 'the subtitle generator failed';
		return { ok => 0, error => $error };
	}

	my $failed = (ref $result->{'failed'} eq 'ARRAY') ? $result->{'failed'} : [];
	if (scalar @{$failed}) {
		my @why;
		for my $row (@{$failed}[0 .. ($#{$failed} > 2 ? 2 : $#{$failed})]) {
			next unless ref $row eq 'HASH';
			push @why, ($row->{'file'} || '') . ': ' . ($row->{'error'} || 'failed');
		}
		&log_writer('subtitle generate: ' . join('; ', @why)) if scalar @why;
	}
	&cache_delete({ app => 'music', context => 'subtitle_job', subcontext => $key }) if length $key;
	return {
		ok        => 1,
		total     => ($result->{'total'} // 0) + 0,
		present   => ($result->{'present'} // 0) + 0,
		extracted => ($result->{'extracted'} // 0) + 0,
		generated => ($result->{'generated'} // 0) + 0,
		failed    => $failed,
		whisper   => ($result->{'whisper'} ? 1 : 0),
	};
}

# The Minion fallback, for a platform without fork (Windows).
sub music_subtitle_job($job, $args) {
	my $folder = ref $args eq 'HASH' ? ($args->{'folder'} || '') : '';
	my $file = ref $args eq 'HASH' ? ($args->{'file'} || '') : '';
	my $force = (ref $args eq 'HASH' && $args->{'force'}) ? 1 : 0;
	$job->finish(&music_subtitle_run($folder, $file, 0, $force));
}

sub music_subtitle_key($folder) {
	return &music_intro_key($folder);
}

# A one-episode request made while the folder already has a run in flight is
# queued for the next episode boundary instead of starting a second whisper.
# The request is a small JSON-lines file beside the runner locks: the generator
# reads it between episodes, so the episode is transcribed next, and the runner
# drains whatever is left when the run ends. A file the run has already passed
# is processed again as an extra, so an explicit Replace is not lost.
#
# The directory is a package variable so a test can point it at a tempdir; the
# runner and generator use the default, which is the same `~/.president` as the
# lock files.
our $music_subtitle_priority_dir;

sub _music_subtitle_priority_path($folder) {
	my $key = &music_subtitle_key($folder);
	return '' unless length $key;
	my $dir = (defined $music_subtitle_priority_dir && length $music_subtitle_priority_dir)
		? $music_subtitle_priority_dir : &home('~/.president');
	return $dir . '/subtitle_priority.' . $key;
}

sub _music_subtitle_priority_read($path) {
	my @rows;
	return \@rows unless defined $path && length $path && -e $path;
	open(my $fh, '<', $path) or return \@rows;
	while (defined(my $line = <$fh>)) {
		$line =~ s/^\s+|\s+$//g;
		next unless length $line;
		my $row = eval { JSON::PP->new->decode($line) };
		next unless ref $row eq 'HASH' && defined $row->{'file'} && !ref $row->{'file'};
		push @rows, { file => $row->{'file'}, force => ($row->{'force'} ? 1 : 0) };
	}
	close($fh);
	return \@rows;
}

sub _music_subtitle_priority_write($path, $rows) {
	return 0 unless defined $path && length $path;
	my $tmp = $path . '.tmp' . &random_string_creator(8);
	open(my $fh, '>', $tmp) or return 0;
	for my $row ( @{$rows} ) {
		print {$fh} JSON::PP->new->canonical->encode({
			file => $row->{'file'}, force => ($row->{'force'} ? 1 : 0),
		}), "\n";
	}
	close($fh) or do { unlink($tmp); return 0; };
	unless (rename($tmp, $path)) { unlink($tmp); return 0; }
	return 1;
}

# Add or replace this file's request. A later press wins, so a Replace after a
# Generate (or the reverse) is what the generator sees.
sub music_subtitle_priority_push($folder, $file, $force = 0) {
	return 0 unless defined $file && length $file;
	my $path = &_music_subtitle_priority_path($folder);
	return 0 unless length $path;
	my $rows = &_music_subtitle_priority_read($path);
	my @kept = grep { ($_->{'file'} // '') ne $file } @{$rows};
	push @kept, { file => $file, force => ($force ? 1 : 0) };
	return &_music_subtitle_priority_write($path, \@kept);
}

# Remove one file's request. True when one was there, which is how a scoped
# Cancel tells a queued episode apart from the run it is waiting behind.
sub music_subtitle_priority_drop($folder, $file) {
	return 0 unless defined $file && length $file;
	my $path = &_music_subtitle_priority_path($folder);
	return 0 unless length $path && -e $path;
	my $rows = &_music_subtitle_priority_read($path);
	my @kept = grep { ($_->{'file'} // '') ne $file } @{$rows};
	return 0 if scalar @kept == scalar @{$rows};
	return &_music_subtitle_priority_write($path, \@kept);
}

sub music_subtitle_priority_clear($folder) {
	my $path = &_music_subtitle_priority_path($folder);
	return 0 unless length $path;
	unlink($path);
	return 1;
}

# Take everything queued so far. The file is renamed out of the way first, so a
# request written while this reads lands in a fresh file instead of being
# unlinked with the one just taken.
sub music_subtitle_priority_take($folder) {
	my $path = &_music_subtitle_priority_path($folder);
	my $empty = [];
	return $empty unless length $path && -e $path;
	my $take = $path . '.take.' . $$ . '.' . &random_string_creator(6);
	return $empty unless rename($path, $take);
	my $rows = &_music_subtitle_priority_read($take);
	unlink($take);
	return $rows;
}

# Merge the queued one-episode requests into the run's remaining queue. A file
# still waiting is moved to the front; a file the run already passed is added as
# an extra, so an explicit Replace is not lost. The extra and force sets are
# carried across merges, so a request already waiting keeps its flag when a
# different one arrives. Pure so the order can be tested without a runner.
sub music_subtitle_queue_merge($queue, $rows, $extra = undef, $force = undef) {
	my @next = ref $queue eq 'ARRAY' ? @{$queue} : ();
	my %extra_now = ref $extra eq 'HASH' ? %{$extra} : ();
	my %force_now = ref $force eq 'HASH' ? %{$force} : ();
	for my $row ( reverse @{ ref $rows eq 'ARRAY' ? $rows : [] } ) {
		next unless ref $row eq 'HASH';
		my $file = $row->{'file'} // '';
		next unless length $file;
		$force_now{$file} = $row->{'force'} ? 1 : 0;
		my $at = -1;
		for (my $i = 0; $i < @next; $i++) {
			if ($next[$i] eq $file) { $at = $i; last; }
		}
		if ($at >= 0) {
			splice(@next, $at, 1);
			unshift(@next, $file);
		}
		else {
			unshift(@next, $file);
			$extra_now{$file} = 1;
		}
	}
	return (\@next, \%force_now, \%extra_now);
}

# Start the season runner outside the tree. Its own session and its own log,
# and a double fork so the Manager worker never reaps it. It is not one of the
# programs manager_killer matches, so an update that restarts the tree leaves a
# long transcription running.
# Remove the temp files a stopped whisper/ffmpeg leaves beside a season. A
# sidecar that validated is never touched; only the in-flight `.subtitle…` and
# `.vtt.tmp…` names are.
sub music_subtitle_temp_clean($folder) {
	return unless defined $folder && length $folder && -d $folder;
	opendir(my $dh, $folder) or return;
	while (defined(my $name = readdir($dh))) {
		next unless $name =~ /\.subtitle[A-Za-z0-9]+(?:\.vtt)?\z/ || $name =~ /\.vtt\.tmp[A-Za-z0-9]+\z/;
		my $path = $folder . '/' . $name;
		unlink($path) if -f $path;
	}
	closedir($dh);
	return;
}

# Stop this folder's subtitle run. The cache row is the fast path; the process
# scan finds a runner started outside the app (or one a worker's read view does
# not include). Sidecars already written stay; only the job row and the temp
# files go.
sub music_subtitle_cancel($folder, $file) {
	my $key = &music_subtitle_key($folder);
	my $pid = 0;
	if (length $key) {
		my $row = &cache_get({ app => 'music', context => 'subtitle_job', subcontext => $key });
		$pid = $row->{'pid'} + 0 if ref $row eq 'HASH'
			&& defined $row->{'pid'} && $row->{'pid'} =~ /^\d+$/;
	}
	$pid = eval { &job_runner_pid('subtitle_generate_runner.pl', $folder) } || 0 unless $pid > 1;
	my $stopped = $pid > 1 ? (eval { &job_runner_stop($pid) } ? 1 : 0) : 0;
	&cache_delete({ app => 'music', context => 'subtitle_job', subcontext => $key }) if length $key;
	&music_subtitle_temp_clean($folder);
	return { ok => 1, cancelled => ($stopped ? 1 : 0), pid => $pid };
}

# The role of a fork() result in the runner's detach: 0 is the grandchild that
# execs the runner, a positive pid is the intermediate child that must exit,
# undef is a failed fork. The direction is easy to invert (the tree carried the
# inverted condition and left the starting process waiting on the runner for
# the whole season), so the decision is a pure function the test can pin.
sub _music_subtitle_fork_action($pid) {
	return 'fail' unless defined $pid;
	return 'exit' if $pid > 0;
	return 'run';
}

sub music_subtitle_runner_start($folder, $file, $force = 0) {
	return 0 unless defined $folder && length $folder && -d $folder;
	return 0 if $^O eq 'MSWin32' || !defined &POSIX::setsid;
	my $key = &music_subtitle_key($folder);
	return 0 unless length $key;
	my $total = (defined $file && length $file) ? 1 : &music_subtitle_counts($folder)->{'total'};
	my $log = &home('~/.president/subtitle_generate.log');
	&cache_set(
		{ app => 'music', context => 'subtitle_job', subcontext => $key, warranty => '-2h' },
		{
			at => time, start => time, phase => 'starting',
			done => 0, total => $total + 0, percent => 0, label => '',
			pid => 0, runner => 1,
		},
	);
	my $pid = fork();
	unless (defined $pid) {
		&cache_delete({ app => 'music', context => 'subtitle_job', subcontext => $key });
		return 0;
	}
	if ($pid == 0) {
		POSIX::setsid();
		my $grandchild = fork();
		my $role = &_music_subtitle_fork_action($grandchild);
		POSIX::_exit(1) if $role eq 'fail';
		# The intermediate child exits now, so the caller's waitpid returns and
		# the Manager worker is free; the grandchild is reparented to init and is
		# the only process that runs the season in its own session.
		POSIX::_exit(0) if $role eq 'exit';
		open(STDIN, '<', '/dev/null');
		open(STDOUT, '>>', $log);
		open(STDERR, '>>', $log);
		my $root = &music_subtitle_root();
		my $script = length $root ? $root . '/scripts/subtitle_generate_runner.pl' : 'scripts/subtitle_generate_runner.pl';
		my @args = ($^X, $script, '--folder', $folder);
		push @args, '--file', $file if defined $file && length $file;
		push @args, '--force' if $force;
		exec(@args) or POSIX::_exit(1);
	}
	waitpid($pid, 0);
	return 1;
}

# A runner row is checked by its pid. A Minion row (runner false) keeps the
# old fresh/stalled rule; a "starting" row with no pid yet is given a moment to
# exec.
sub music_subtitle_runner_alive($running) {
	return 0 unless ref $running eq 'HASH';
	return 1 unless $running->{'runner'};
	my $pid = $running->{'pid'};
	return 0 unless defined $pid && $pid =~ /^\d+$/;
	if ($pid > 0) {
		my $ok = eval { require JawnOS::Platform::Process; 1 };
		return 1 unless $ok;
		return JawnOS::Platform::Process::running($pid) ? 1 : 0;
	}
	my $at = $running->{'at'} || 0;
	return ($at && $at > time - 30) ? 1 : 0;
}

sub music_subtitle_progress_fields($running) {
	return () unless ref $running eq 'HASH';
	my $now = time;
	my $start = $running->{'start'} || $running->{'at'} || $now;
	my $at = $running->{'at'} || $start;
	my $done = $running->{'done'} || 0;
	my $total = $running->{'total'} || 0;
	my $percent = $running->{'percent'};
	$percent = $total > 0 ? int($done / $total * 1000) / 10 : 0 unless defined $percent;
	return (
		state   => 'scanning',
		phase   => ($running->{'phase'} // ''),
		done    => $done + 0,
		total   => $total + 0,
		percent => $percent + 0,
		label   => ($running->{'label'} // ''),
		start   => $start + 0,
		elapsed => ($now - $start > 0 ? $now - $start : 0),
		stalled => (($now - $at) > 180 ? 1 : 0),
	);
}

# A read-only look for the player's poll: the folder's episode counts from the
# sidecars on disk, whether this file has one, whether whisper is installed,
# and a running job's progress. It never queues anything.
sub music_subtitle_scan_status($folder, $file) {
	my $idle = {
		ok => 1, state => 'idle',
		season_total => 0, season_ready => 0, season_missing => 0,
		file_ready => 0, whisper => 0,
	};
	$idle->{'whisper'} = &whisper_available() ? 1 : 0;
	return $idle unless defined $folder && length $folder && -d $folder;
	my $counts = &music_subtitle_counts($folder);
	my $flags = {
		season_total   => $counts->{'total'} + 0,
		season_ready   => $counts->{'ready'} + 0,
		season_missing => $counts->{'missing'} + 0,
		file_ready     => (defined $file && length $file && &music_subtitle_ready($file)) ? 1 : 0,
		whisper        => $idle->{'whisper'},
	};
	my $key = &music_subtitle_key($folder);
	return { %{$idle}, %{$flags} } unless length $key;
	my $running = &cache_get({ app => 'music', context => 'subtitle_job', subcontext => $key });
	if (ref $running eq 'HASH') {
		if (&music_subtitle_runner_alive($running)) {
			my $at = $running->{'at'} || 0;
			return { ok => 1, &music_subtitle_progress_fields($running), %{$flags} }
				if $at && $at > time - 7200;
		}
		else {
			&cache_delete({ app => 'music', context => 'subtitle_job', subcontext => $key });
		}
	}
	# A runner outside the app (or one a worker's read view does not include) is
	# still a live run; the process scan lets the panel show it and cancel it.
	my $pid = eval { &job_runner_pid('subtitle_generate_runner.pl', $folder) } || 0;
	if ($pid) {
		return {
			ok => 1, state => 'scanning', phase => 'running', done => 0,
			total => $flags->{'season_total'} + 0, percent => 0, label => '',
			start => time, elapsed => 0, stalled => 0, %{$flags},
		};
	}
	return { %{$idle}, %{$flags} };
}

# Queue one file or a whole folder. A fresh, live job or a folder that already
# has every sidecar answers 0; nothing else is started twice.
sub music_subtitle_generate_enqueue($folder, $file, $force) {
	return 0 unless defined $folder && length $folder && -d $folder;
	my $key = &music_subtitle_key($folder);
	return 0 unless length $key;
	unless ($force) {
		if (defined $file && length $file) {
			return 0 if &music_subtitle_ready($file);
		}
		else {
			my $counts = &music_subtitle_counts($folder);
			return 0 unless $counts->{'missing'} > 0;
		}
	}
	my $running = &cache_get({ app => 'music', context => 'subtitle_job', subcontext => $key });
	if (ref $running eq 'HASH' && !&music_subtitle_runner_alive($running)) {
		&cache_delete({ app => 'music', context => 'subtitle_job', subcontext => $key });
		$running = undef;
	}
	if (ref $running eq 'HASH' && &music_subtitle_runner_alive($running)) {
		return 0;
	}
	return 0 if eval { &job_runner_pid('subtitle_generate_runner.pl', $folder) };
	if (&music_subtitle_runner_start($folder, $file, $force)) { return 1; }
	&cache_set({ app => 'music', context => 'subtitle_job', subcontext => $key, warranty => '-2h' }, { at => time, runner => 0 });
	my $id = eval { &minion_grabber()->enqueue('music_subtitle_generate' => [ { folder => $folder, file => ($file // ''), force => ($force ? 1 : 0) } ] => { attempts => 2 }) };
	unless ($id) {
		&cache_delete({ app => 'music', context => 'subtitle_job', subcontext => $key });
		return 0;
	}
	return 1;
}

# What the Generate subtitles button reads. With a file it answers for that one
# episode (done means its sidecar exists); without one it answers for the folder
# (done means every episode has a sidecar). A forced press ignores that and runs
# again.
sub music_subtitle_generate_status($folder, $file, $force) {
	my $not_show = {
		ok => 1, queued => 0, scanning => 0, done => 0,
		season_total => 0, season_ready => 0, season_missing => 0,
		file_ready => 0,
		whisper => &whisper_available() ? 1 : 0,
		reason => 'the file is not in a show folder',
	};
	return $not_show unless defined $folder && length $folder && -d $folder;
	my $one = (defined $file && length $file) ? 1 : 0;
	my $counts = &music_subtitle_counts($folder);
	my $flags = {
		season_total   => $counts->{'total'} + 0,
		season_ready   => $counts->{'ready'} + 0,
		season_missing => $counts->{'missing'} + 0,
		file_ready     => ($one && &music_subtitle_ready($file)) ? 1 : 0,
		whisper        => &whisper_available() ? 1 : 0,
	};
	return { %{$not_show}, %{$flags}, reason => 'there are no episodes in this folder' }
		if !$one && $counts->{'total'} < 1;
	if (!$force) {
		return { ok => 1, queued => 0, scanning => 0, done => 1, %{$flags} }
			if $one && $flags->{'file_ready'};
		return { ok => 1, queued => 0, scanning => 0, done => 1, %{$flags} }
			if !$one && $counts->{'missing'} < 1;
	}
	my $key = &music_subtitle_key($folder);
	my $running = &cache_get({ app => 'music', context => 'subtitle_job', subcontext => $key });
	if (ref $running eq 'HASH' && !&music_subtitle_runner_alive($running)) {
		&cache_delete({ app => 'music', context => 'subtitle_job', subcontext => $key });
		$running = undef;
	}
	if (ref $running eq 'HASH' && &music_subtitle_runner_alive($running)) {
		if ($one) {
			# The folder already has a run; queue this episode for the next
			# boundary rather than starting a second whisper beside it.
			unless (&music_subtitle_priority_push($folder, $file, $force)) {
				return { ok => 1, queued => 0, scanning => 1, done => 0, %{$flags},
					reason => 'this episode could not be queued behind the running job' };
			}
			return { ok => 1, queued => 1, scanning => 1, deferred => 1,
				next_label => basename($file), %{$flags},
				&music_subtitle_progress_fields($running) };
		}
		return { ok => 1, queued => 0, scanning => 1, done => 0, %{$flags}, &music_subtitle_progress_fields($running) };
	}
	if (eval { &job_runner_pid('subtitle_generate_runner.pl', $folder) }) {
		if ($one) {
			unless (&music_subtitle_priority_push($folder, $file, $force)) {
				return { ok => 1, queued => 0, scanning => 1, done => 0, %{$flags},
					reason => 'this episode could not be queued behind the running job' };
			}
			return { ok => 1, queued => 1, scanning => 1, deferred => 1,
				next_label => basename($file), %{$flags},
				state => 'scanning', phase => 'running', done => 0, total => $flags->{'season_total'},
				percent => 0, label => '', start => time, elapsed => 0, stalled => 0 };
		}
		return { ok => 1, queued => 0, scanning => 1, done => 0, %{$flags},
			state => 'scanning', phase => 'running', done => 0, total => $flags->{'season_total'},
			percent => 0, label => '', start => time, elapsed => 0, stalled => 0 };
	}
	my $queued = &music_subtitle_generate_enqueue($folder, $one ? $file : undef, $force);
	if ($queued) {
		return {
			ok => 1, queued => 1, scanning => 0, done => 0, %{$flags},
			state => 'scanning', phase => '', done => 0, total => ($one ? 1 : $counts->{'total'}),
			percent => 0, label => '', start => time, elapsed => 0, stalled => 0,
		};
	}
	return { ok => 1, queued => 0, scanning => 0, done => 0, %{$flags} };
}

# What the player asks before it sets a track's source in Always mode. A sidecar
# or a text stream in the container answers ready; otherwise whisper is queued
# for this file (or the folder's running job already covers it).
sub music_subtitle_prepare($file) {
	return { ok => 0, ready => 0, error => 'no file' }
		unless defined $file && length $file && -f $file;
	return { ok => 1, ready => 1, source => 'sidecar' } if &music_subtitle_ready($file);
	my $stream = &music_subtitle_text_stream($file);
	return { ok => 1, ready => 1, source => 'embedded' } if defined $stream;
	my $folder = dirname($file);
	unless (&whisper_available()) {
		return { ok => 1, ready => 0, queued => 0, scanning => 0, unavailable => 1, error => 'whisper.cpp is not installed on this machine' };
	}
	my $queued = &music_subtitle_generate_enqueue($folder, $file, 0);
	my $scanning = 0;
	if (!$queued) {
		my $key = &music_subtitle_key($folder);
		my $running = length $key ? &cache_get({ app => 'music', context => 'subtitle_job', subcontext => $key }) : undef;
		$scanning = (&music_subtitle_runner_alive($running)) ? 1 : 0;
		$scanning = 1 if !$scanning && eval { &job_runner_pid('subtitle_generate_runner.pl', $folder) };
	}
	return {
		ok => 1, ready => 0, queued => ($queued ? 1 : 0), scanning => $scanning,
		reason => ($queued || $scanning) ? '' : 'the subtitle could not be queued',
	};
}

1;
