#!/usr/bin/perl
package subs;

# Studio recording note chart (job 00000588, parent 00000575).
#
# When a take finishes recording, the audio is read once and an invisible chart
# of the notes played is kept beside the song. The page decodes the take it
# records and runs the same maths in public/js/manager/studio/18_note_chart.js;
# this module is the server's copy for a saved take's WAV (and the place the
# Studio AI reads the key from). It is deliberately pure: bytes and plain hashes
# in, chart and key out, with no Mojo request, database or engine socket, so the
# detector and the companion writer are unit-testable on a generated WAV.
#
# The chart is not drawn anywhere. It carries `key` (Krumhansl-Schmuckler
# major/minor correlation over the take's chroma), `chroma` (12 pitch-class
# energies), `segments` (t/d seconds plus MIDI notes) and the take it came from.
# `studio_notes_companion` turns the key into a synth note clip (bass + chord
# pad in the detected key) that fits the slot `transport synth_clips` and the
# note editor already use: notes in beats, {n,t,d,v}, a patch and a length.

use strict;
use warnings;
no warnings 'uninitialized';
use POSIX qw(floor);

my @STUDIO_NOTES_NAMES = ('C', 'C#', 'D', 'D#', 'E', 'F', 'F#', 'G', 'G#', 'A', 'A#', 'B');
my @STUDIO_NOTES_SCALE_MAJOR = (0, 2, 4, 5, 7, 9, 11);
my @STUDIO_NOTES_SCALE_MINOR = (0, 2, 3, 5, 7, 8, 10);

# Krumhansl-Kessler key profiles, tonic first.
my @STUDIO_NOTES_KRUMHANSL_MAJOR = (6.35, 2.23, 3.48, 2.33, 4.38, 4.09, 2.52, 5.19, 2.39, 3.66, 2.29, 2.88);
my @STUDIO_NOTES_KRUMHANSL_MINOR = (6.33, 2.68, 3.52, 5.38, 2.60, 3.53, 2.54, 4.75, 3.98, 2.69, 3.34, 3.17);

# The analysis grid: 4 kHz mono, 2048-sample frames (512 ms) with 1024-sample
# hop (256 ms). The longer window gives 1.95 Hz bins so a low guitar note (G2
# is 98 Hz, semitone 5.8 Hz) has its own spectral peak instead of leaking into
# its semitone neighbours; the 256 ms hop keeps note timing useful.
my $STUDIO_NOTES_RATE = 4000;
my $STUDIO_NOTES_FRAME = 2048;
my $STUDIO_NOTES_HOP = 1024;
my $STUDIO_NOTES_MIN_MIDI = 36;
my $STUDIO_NOTES_MAX_MIDI = 84;
my $STUDIO_NOTES_GATE = 0.008;
my $STUDIO_NOTES_MAX_SECONDS = 180;
my $STUDIO_NOTES_MAX_SEGMENTS = 2048;

my %STUDIO_NOTES_FFT_PLAN;
my %STUDIO_NOTES_HANN;

sub studio_notes_note_names {
	return [ @STUDIO_NOTES_NAMES ];
}

# A MIDI note as its pitch name and octave (60 is C4).
sub studio_notes_note_name {
	my ($midi) = @_;
	return '' unless defined $midi && $midi =~ /\A-?\d+(?:\.\d+)?\z/;
	my $n = int($midi + ($midi < 0 ? -0.5 : 0.5));
	return $STUDIO_NOTES_NAMES[(($n % 12) + 12) % 12] . (int(floor($n / 12)) - 1);
}

sub studio_notes_midi_hz {
	my ($midi) = @_;
	return 0 unless defined $midi;
	return 440 * (2 ** (($midi - 69) / 12));
}

sub studio_notes_hz_midi {
	my ($hz) = @_;
	return undef unless defined $hz && $hz > 0;
	return 69 + 12 * log($hz / 440) / log(2);
}

# ---- WAV input -------------------------------------------------------------

# Read the RIFF header and the fmt/data chunks. Supports the shapes a Studio
# take writes or imports: PCM 8/16/24/32-bit and IEEE float 32-bit, mono or
# stereo (more channels are averaged). Returns ($info, undef) or (undef, error).
sub studio_notes_wav_info {
	my ($bytes) = @_;
	return (undef, 'not an audio file') unless defined $bytes && !ref $bytes && length($bytes) >= 44;
	return (undef, 'not a RIFF WAVE file') unless substr($bytes, 0, 4) eq 'RIFF' && substr($bytes, 8, 4) eq 'WAVE';
	my ($format, $channels, $rate, $block, $bits, $data_off, $data_size);
	my $pos = 12;
	my $len = length $bytes;
	while ($pos + 8 <= $len) {
		my $id = substr($bytes, $pos, 4);
		my $size = unpack('V', substr($bytes, $pos + 4, 4));
		my $body = $pos + 8;
		my $avail = $len - $body;
		my $take = $size < $avail ? $size : $avail;
		if ($id eq 'fmt ' && $take >= 16) {
			($format, $channels, $rate, my $byte_rate, $block, $bits) =
				unpack('vvVVvv', substr($bytes, $body, 16));
			# WAVE_FORMAT_EXTENSIBLE carries the real format in the first two
			# bytes of its SubFormat GUID.
			if ($format == 0xFFFE && $take >= 26) {
				$format = unpack('v', substr($bytes, $body + 24, 2));
			}
		}
		elsif ($id eq 'data') {
			$data_off = $body;
			$data_size = $take;
		}
		$pos = $body + $size + ($size % 2);
		$pos = $len if $pos > $len;
	}
	return (undef, 'the WAV has no fmt chunk') unless defined $format;
	return (undef, 'the WAV has no data chunk') unless defined $data_off;
	$channels ||= 1;
	$bits ||= 16;
	$block ||= $channels * int(($bits + 7) / 8);
	return (undef, 'the WAV has an unsupported channel count') unless $channels >= 1 && $channels <= 32;
	return (undef, 'the WAV has an unsupported sample rate') unless $rate >= 1000 && $rate <= 384000;
	return (undef, 'the WAV has an unsupported block size') unless $block >= $channels;
	return (undef, 'the WAV has an unsupported sample width') unless $format == 1 || $format == 3;
	return (undef, 'the WAV float samples must be 32-bit') if $format == 3 && $bits != 32 && $bits != 64;
	return (undef, "the WAV's $bits-bit PCM is unsupported") if $format == 1 && !($bits == 8 || $bits == 16 || $bits == 24 || $bits == 32);
	my $frames = int($data_size / $block);
	return (undef, 'the WAV has no audio frames') unless $frames > 0;
	my $step = int($rate / $STUDIO_NOTES_RATE);
	$step = 1 if $step < 1;
	my $out_rate = $rate / $step;
	return ({
		format => $format, channels => $channels, rate => $rate, bits => $bits,
		block => $block, data_offset => $data_off, data_size => $data_size,
		frames => $frames, step => $step, out_rate => $out_rate,
	}, undef);
}

# One frame's mixed sample, in -1..1. Kept simple for tests and short reads.
sub studio_notes_wav_frame {
	my ($info, $bytes, $frame) = @_;
	my $ch = $info->{channels};
	my $off = $info->{data_offset} + $frame * $info->{block};
	my $sum = 0;
	for my $c (0 .. $ch - 1) {
		if ($info->{format} == 3) {
			$sum += $info->{bits} == 64
				? unpack('d<', substr($bytes, $off + $c * 8, 8))
				: unpack('f<', substr($bytes, $off + $c * 4, 4));
		}
		elsif ($info->{bits} == 8) {
			$sum += (ord(substr($bytes, $off + $c, 1)) - 128) / 128;
		}
		elsif ($info->{bits} == 16) {
			$sum += unpack('s<', substr($bytes, $off + $c * 2, 2)) / 32768;
		}
		elsif ($info->{bits} == 24) {
			my $b = substr($bytes, $off + $c * 3, 3);
			my $v = ord(substr($b, 0, 1)) | (ord(substr($b, 1, 1)) << 8) | (ord(substr($b, 2, 1)) << 16);
			$v -= 16777216 if $v & 0x800000;
			$sum += $v / 8388608;
		}
		else {
			$sum += unpack('l<', substr($bytes, $off + $c * 4, 4)) / 2147483648;
		}
	}
	return $sum / $ch;
}

# A block of decimated mono samples at the analysis rate, averaging `step`
# source frames per output sample so high-frequency aliases are damped.
sub studio_notes_wav_block {
	my ($info, $bytes, $out_start, $count) = @_;
	my @out;
	my $frames = $info->{frames};
	my $step = $info->{step};
	my $ch = $info->{channels};
	my $bits = $info->{bits};
	my $format = $info->{format};
	my $block = $info->{block};
	my $base = $info->{data_offset};
	my $bpc = int(($bits + 7) / 8);
	for my $j (0 .. $count - 1) {
		my $first = ($out_start + $j) * $step;
		last if $first >= $frames;
		my $last = $first + $step - 1;
		$last = $frames - 1 if $last >= $frames;
		my $n = $last - $first + 1;
		my $sum = 0;
		if ($format == 1 && $bits == 16 && $ch == 1 && $n > 1) {
			my @v = unpack('s<*', substr($bytes, $base + $first * $block, $n * 2));
			$sum += $_ for @v;
			$sum /= 32768;
		}
		elsif ($format == 1 && $bits == 16 && $n > 1) {
			my @v = unpack('s<*', substr($bytes, $base + $first * $block, $n * $block));
			$sum += $_ for @v;
			$sum /= 32768 * $ch;
		}
		else {
			for my $f ($first .. $last) {
				$sum += studio_notes_wav_frame($info, $bytes, $f);
			}
			$sum /= $n;
		}
		push @out, $sum;
	}
	return \@out;
}

# Decode a whole WAV to a plain array of mono floats, capped for tests/short
# clips. The analysis itself stays streaming through studio_notes_wav_block.
sub studio_notes_wav_decode {
	my ($bytes, %opts) = @_;
	my ($info, $error) = studio_notes_wav_info($bytes);
	return (undef, $error) unless $info;
	my $max = $opts{max_seconds} || 30;
	$max = 600 if $max > 600;
	my $count = int($max * $info->{out_rate});
	$count = int($info->{frames} / $info->{step} + 0.999999) if $count > int($info->{frames} / $info->{step} + 0.999999);
	my $samples = studio_notes_wav_block($info, $bytes, 0, $count);
	return ({
		ok => 1, rate => $info->{out_rate}, original_rate => $info->{rate},
		channels => $info->{channels}, bits => $info->{bits},
		frames => $info->{frames}, duration => $info->{frames} / $info->{rate},
		samples => $samples,
	}, undef);
}

# ---- FFT and the pitch/key maths -------------------------------------------

sub studio_notes_hann {
	my ($n) = @_;
	return $STUDIO_NOTES_HANN{$n} if $STUDIO_NOTES_HANN{$n};
	my @w;
	for my $i (0 .. $n - 1) {
		push @w, 0.5 - 0.5 * cos(2 * 3.141592653589793 * $i / ($n - 1));
	}
	$STUDIO_NOTES_HANN{$n} = \@w;
	return \@w;
}

sub studio_notes_fft_plan {
	my ($n) = @_;
	return $STUDIO_NOTES_FFT_PLAN{$n} if $STUDIO_NOTES_FFT_PLAN{$n};
	my $bits = 0;
	my $x = $n;
	while ($x > 1) { $x >>= 1; $bits++; }
	die "studio_notes_fft_plan needs a power of two\n" if (1 << $bits) != $n;
	my (@rev, @cos, @sin);
	for my $i (0 .. $n - 1) {
		my ($r, $v) = (0, $i);
		for (1 .. $bits) { $r = ($r << 1) | ($v & 1); $v >>= 1; }
		$rev[$i] = $r;
	}
	for my $k (0 .. $n / 2 - 1) {
		my $a = -2 * 3.141592653589793 * $k / $n;
		$cos[$k] = cos($a);
		$sin[$k] = sin($a);
	}
	my $plan = { rev => \@rev, cos => \@cos, sin => \@sin, bits => $bits };
	$STUDIO_NOTES_FFT_PLAN{$n} = $plan;
	return $plan;
}

sub studio_notes_fft {
	my ($plan, $re, $im, $n) = @_;
	my $rev = $plan->{rev};
	for my $i (0 .. $n - 1) {
		my $j = $rev->[$i];
		next unless $j > $i;
		my ($tr, $ti) = ($re->[$i], $im->[$i]);
		$re->[$i] = $re->[$j]; $im->[$i] = $im->[$j];
		$re->[$j] = $tr; $im->[$j] = $ti;
	}
	my ($cos, $sin) = ($plan->{cos}, $plan->{sin});
	my $size = 2;
	while ($size <= $n) {
		my $half = $size / 2;
		my $step = $n / $size;
		for (my $i = 0; $i < $n; $i += $size) {
			for my $k (0 .. $half - 1) {
				my $t = $k * $step;
				my ($wr, $wi) = ($cos->[$t], $sin->[$t]);
				my $a = $i + $k;
				my $b = $a + $half;
				my $tr = $re->[$b] * $wr - $im->[$b] * $wi;
				my $ti = $re->[$b] * $wi + $im->[$b] * $wr;
				$re->[$b] = $re->[$a] - $tr;
				$im->[$b] = $im->[$a] - $ti;
				$re->[$a] += $tr;
				$im->[$a] += $ti;
			}
		}
		$size *= 2;
	}
}

sub studio_notes_round {
	my ($value, $places) = @_;
	$places = 3 unless defined $places;
	my $f = 10 ** $places;
	return int($value * $f + ($value < 0 ? -0.5 : 0.5)) / $f;
}

my $STUDIO_NOTES_TWO_PI = 2 * 3.141592653589793;

# Correlation of a 12-bin chroma with one rotated major or minor profile.
sub studio_notes_key_score {
	my ($chroma, $profile, $tonic) = @_;
	my ($n, $sx, $sy, $sxx, $syy, $sxy) = (12, 0, 0, 0, 0, 0);
	for my $i (0 .. 11) {
		my $x = $chroma->[$i] || 0;
		my $y = $profile->[($i - $tonic + 12) % 12];
		$sx += $x; $sy += $y; $sxx += $x * $x; $syy += $y * $y; $sxy += $x * $y;
	}
	my $den = sqrt(($n * $sxx - $sx * $sx) * ($n * $syy - $sy * $sy));
	return 0 unless $den > 1e-12;
	return ($n * $sxy - $sx * $sy) / $den;
}

# The best major/minor key for a 12-bin chroma histogram, plus its relative.
sub studio_notes_key {
	my ($chroma) = @_;
	return undef unless ref $chroma eq 'ARRAY' && scalar @$chroma >= 12;
	my $total = 0;
	for my $i (0 .. 11) { $total += ($chroma->[$i] || 0); }
	return undef unless $total > 1e-9;
	my ($best_t, $best_m, $best_score, $second) = (0, 'major', -2, -2);
	for my $mode (qw(major minor)) {
		my $profile = $mode eq 'major' ? \@STUDIO_NOTES_KRUMHANSL_MAJOR : \@STUDIO_NOTES_KRUMHANSL_MINOR;
		for my $t (0 .. 11) {
			my $score = studio_notes_key_score($chroma, $profile, $t);
			if ($score > $best_score) {
				$second = $best_score;
				$best_score = $score;
				$best_t = $t;
				$best_m = $mode;
			}
			elsif ($score > $second) {
				$second = $score;
			}
		}
	}
	my $rel_t = $best_m eq 'major' ? ($best_t + 9) % 12 : ($best_t + 3) % 12;
	my $rel_m = $best_m eq 'major' ? 'minor' : 'major';
	my $conf = $best_score < 0 ? 0 : $best_score;
	$conf = 1 if $conf > 1;
	my $margin = $best_score - $second;
	$margin = 0 if $margin < 0;
	return {
		tonic => $best_t,
		mode => $best_m,
		name => $STUDIO_NOTES_NAMES[$best_t],
		label => $STUDIO_NOTES_NAMES[$best_t] . ' ' . $best_m,
		confidence => studio_notes_round($conf, 2),
		margin => studio_notes_round($margin, 2),
		relative => {
			tonic => $rel_t,
			mode => $rel_m,
			name => $STUDIO_NOTES_NAMES[$rel_t],
			label => $STUDIO_NOTES_NAMES[$rel_t] . ' ' . $rel_m,
		},
	};
}

# Turn a reader of blocks (each up to 512 decimated samples) into a chart.
sub studio_notes_analyze_reader {
	my ($reader, $rate, $opts) = @_;
	$opts ||= {};
	$rate = $STUDIO_NOTES_RATE unless $rate && $rate > 0;
	return undef unless ref $reader eq 'CODE';
	my $frame = $STUDIO_NOTES_FRAME;
	my $hop = $STUDIO_NOTES_HOP;
	my $bin_hz = $rate / $frame;
	my $plan = studio_notes_fft_plan($frame);
	my $hann = studio_notes_hann($frame);
	my $max_seconds = defined $opts->{max_seconds} ? $opts->{max_seconds} : $STUDIO_NOTES_MAX_SECONDS;
	$max_seconds = $STUDIO_NOTES_MAX_SECONDS if $max_seconds > $STUDIO_NOTES_MAX_SECONDS;
	$max_seconds = 1 if $max_seconds < 1;
	my $max_frames = int($max_seconds * $rate / $hop);
	my $start_time = defined $opts->{start} ? $opts->{start} + 0 : 0;
	my $gate = defined $opts->{gate} ? $opts->{gate} : $STUDIO_NOTES_GATE;

	# Precompute the bin centres, harmonic weights and fundamental position for
	# every note.
	my @note_info;
	for my $m ($STUDIO_NOTES_MIN_MIDI .. $STUDIO_NOTES_MAX_MIDI) {
		my $f0 = studio_notes_midi_hz($m);
		my @bins;
		for my $h (1 .. 4) {
			my $f = $f0 * $h;
			last if $f >= ($rate / 2 - $bin_hz);
			push @bins, [ $f / $bin_hz, 1 / ($h ** 1.3), $h ];
		}
		push @note_info, { midi => $m, pc => $m % 12, bins => \@bins, f0_pos => $f0 / $bin_hz };
	}

	my @chroma = (0) x 12;
	my @segments;
	my $cur;
	my $frames_done = 0;
	my @re; my @im; my @mag;

	my $close = sub {
		return unless $cur;
		if (($cur->{d} || 0) >= 0.05) {
			push @segments, {
				t => studio_notes_round($cur->{t}, 3),
				d => studio_notes_round($cur->{d}, 3),
				notes => [ @{ $cur->{notes} } ],
				names => [ map { studio_notes_note_name($_) } @{ $cur->{notes} } ],
				bass => $cur->{bass},
				conf => studio_notes_round($cur->{conf}, 2),
			};
		}
		$cur = undef;
	};

	my $raw = $reader->($frame);
	$raw = [] unless ref $raw eq 'ARRAY';
	my $block = [ @$raw ];
	$block->[$_] = 0 for scalar(@$block) .. $frame - 1;
	for (my $fi = 0; $fi < $max_frames; $fi++) {
		last unless @$block;
		$frames_done++;
		my ($sum, $sum2) = (0, 0);
		for my $i (0 .. $frame - 1) {
			my $v = $block->[$i] + 0;
			$sum += $v;
			$sum2 += $v * $v;
		}
		my $mean = $sum / $frame;
		my $energy = $sum2 / $frame - $mean * $mean;
		my $rms = $energy > 0 ? sqrt($energy) : 0;
		if ($rms >= $gate) {
			for my $i (0 .. $frame - 1) {
				$re[$i] = ($block->[$i] - $mean) * $hann->[$i];
				$im[$i] = 0;
			}
			studio_notes_fft($plan, \@re, \@im, $frame);
			my $peak = 0;
			$mag[0] = 0;
			for my $k (1 .. $frame / 2 - 1) {
				my $m = sqrt($re[$k] * $re[$k] + $im[$k] * $im[$k]);
				$mag[$k] = $m;
				$peak = $m if $m > $peak;
			}
			if ($peak > 1e-9) {
				studio_notes_analyze_frame_notes($fi, \@mag, $peak, $rate, $frame, \@note_info, \@chroma, \@segments, \$cur, $close);
			}
			else { $close->(); }
		}
		else { $close->(); }
		my $next = $reader->($hop);
		$next = [] unless ref $next eq 'ARRAY';
		last unless @$next;
		splice @$block, 0, $hop;
		push @$block, @$next;
		$block->[$_] = 0 for scalar(@$block) .. $frame - 1;
	}
	$close->();

	my $total_dur = $frames_done * $hop / $rate;
	my $cmax = 0;
	for my $c (@chroma) { $cmax = $c if $c > $cmax; }
	my @chroma_norm = $cmax > 0 ? map { studio_notes_round($_ / $cmax, 4) } @chroma : (0) x 12;
	my $key = studio_notes_key(\@chroma_norm);
	if (@segments > $STUDIO_NOTES_MAX_SEGMENTS) {
		@segments = @segments[0 .. $STUDIO_NOTES_MAX_SEGMENTS - 1];
	}
	my $chart = {
		version => 1,
		duration => studio_notes_round($total_dur, 3),
		rate => $rate,
		start => studio_notes_round($start_time, 3),
		segments => \@segments,
		chroma => \@chroma_norm,
		key => $key,
		notes_heard => studio_notes_heard(\@segments),
	};
	studio_notes_chords($chart);
	return $chart;
}

# One voiced frame: score the notes (each needs a local spectral peak at its
# fundamental), collect the chord tones, merge the segment.
sub studio_notes_analyze_frame_notes {
	my ($fi, $mag, $peak, $rate, $frame, $note_info, $chroma, $segments, $cur_ref, $close) = @_;
	my @scores;
	my @fund;
	my $top_score = 0;
	for my $ni (@$note_info) {
		my ($score, $h1) = (0, 0);
		my $fpos = $ni->{f0_pos};
		my $f0i = int($fpos);
		my $peak_ok = 0;
		if ($f0i >= 1 && $f0i + 1 < $frame / 2) {
			my $a = $mag->[$f0i]; my $b = $mag->[$f0i + 1];
			$peak_ok = 1 if ($a >= $mag->[$f0i - 1] && $a >= $b)
				|| ($b >= $a && $b >= $mag->[$f0i + 2]);
		}
		if ($peak_ok) {
			for my $b (@{ $ni->{bins} }) {
				my ($pos, $weight, $harm) = @$b;
				my $i0 = int($pos);
				next if $i0 < 1 || $i0 >= $frame / 2 - 1;
				my $frac = $pos - $i0;
				my $mval = $mag->[$i0] * (1 - $frac) + $mag->[$i0 + 1] * $frac;
				$h1 = $mval if $harm == 1;
				$score += $mval * $weight;
			}
		}
		$scores[$ni->{midi}] = $score;
		$fund[$ni->{midi}] = $h1;
		$top_score = $score if $score > $top_score;
	}
	return unless $top_score > 0;
	my $thr = $top_score * 0.30;
	my %best_pc;
	my $low_midi;
	for my $ni (@$note_info) {
		my $m = $ni->{midi};
		next unless ($scores[$m] || 0) >= $thr;
		next unless ($fund[$m] || 0) >= $peak * 0.10;
		$low_midi = $m if !defined $low_midi || $m < $low_midi;
		my $pc = $ni->{pc};
		if (!$best_pc{$pc} || $scores[$m] > $scores[$best_pc{$pc}]) { $best_pc{$pc} = $m; }
	}
	my @top = sort { ($scores[$b] || 0) <=> ($scores[$a] || 0) } values %best_pc;
	splice @top, 6 if @top > 6;
	if (!@top) { $close->(); return; }
	for my $m (@top) { $chroma->[$m % 12] += ($scores[$m] || 0); }
	my @notes = sort { $a <=> $b } @top;
	my $bass = defined $low_midi ? $low_midi : $notes[0];
	my $phone = $top[0];
	my $pc_top = $phone % 12;
	my $dur = $STUDIO_NOTES_HOP / $rate;
	my $frame_t = $fi * $dur;
	my $conf = $top_score > 0 ? 1 - exp(-$top_score / (($peak * 3) || 1)) : 0;
	my $cur = $$cur_ref;
	my $merge = 0;
	if ($cur && $cur->{pc} == $pc_top) {
		my %have = map { $_ => 1 } @{ $cur->{notes} };
		my $ov = grep { $have{$_} } @notes;
		my $maxlen = scalar(@notes) > scalar(@{ $cur->{notes} }) ? scalar(@notes) : scalar(@{ $cur->{notes} });
		$merge = 1 if $maxlen > 0 && $ov * 5 >= $maxlen * 3;
	}
	if ($merge) {
		$cur->{d} += $dur;
		$cur->{conf} = $conf if $conf > $cur->{conf};
	}
	else {
		$close->();
		$$cur_ref = { t => $frame_t, d => $dur, notes => \@notes, bass => $bass, conf => $conf, pc => $pc_top };
	}
}

# The most frequent notes across a chart's segments, for a compact AI summary.
sub studio_notes_heard {
	my ($segments) = @_;
	my %count;
	for my $seg (@{ $segments || [] }) {
		next unless ref $seg eq 'HASH' && ref $seg->{notes} eq 'ARRAY';
		my $w = ($seg->{d} || 0) > 0 ? $seg->{d} : 1;
		for my $m (@{ $seg->{notes} }) {
			next unless defined $m && $m =~ /\A\d+\z/;
			$count{$m} += $w;
		}
	}
	my @list = sort { $b->[1] <=> $a->[1] } map { [ $_, $count{$_} ] } keys %count;
	splice @list, 8 if @list > 8;
	return [ map { { midi => int($_->[0]), name => studio_notes_note_name($_->[0]), weight => studio_notes_round($_->[1], 2) } } @list ];
}

# ---- chord recognition -----------------------------------------------------#
#
# A broad template library, simple qualities first. A recording is matched
# against every root and quality: the score rewards observed pitch classes that
# belong to the chord, penalises missing chord tones, and lets the bass note
# decide inversions and lookalikes (C6 vs Am7). Extended and altered qualities
# win when their extra tones are actually present, so Cmaj7 does not collapse
# to C and C9 keeps its D and Bb.

my @STUDIO_NOTES_CHORDS = (
	[ '', [ 0, 4, 7 ] ],
	[ 'm', [ 0, 3, 7 ] ],
	[ '5', [ 0, 7 ] ],
	[ 'sus2', [ 0, 2, 7 ] ],
	[ 'sus4', [ 0, 5, 7 ] ],
	[ 'dim', [ 0, 3, 6 ] ],
	[ 'aug', [ 0, 4, 8 ] ],
	[ '6', [ 0, 4, 7, 9 ] ],
	[ 'm6', [ 0, 3, 7, 9 ] ],
	[ '7', [ 0, 4, 7, 10 ] ],
	[ 'maj7', [ 0, 4, 7, 11 ] ],
	[ 'm7', [ 0, 3, 7, 10 ] ],
	[ 'm7b5', [ 0, 3, 6, 10 ] ],
	[ 'dim7', [ 0, 3, 6, 9 ] ],
	[ 'mMaj7', [ 0, 3, 7, 11 ] ],
	[ '7sus4', [ 0, 5, 7, 10 ] ],
	[ 'add9', [ 0, 2, 4, 7 ] ],
	[ 'madd9', [ 0, 2, 3, 7 ] ],
	[ '6/9', [ 0, 2, 4, 7, 9 ] ],
	[ 'm6/9', [ 0, 2, 3, 7, 9 ] ],
	[ '9', [ 0, 2, 4, 7, 10 ] ],
	[ 'maj9', [ 0, 2, 4, 7, 11 ] ],
	[ 'm9', [ 0, 2, 3, 7, 10 ] ],
	[ '7b5', [ 0, 4, 6, 10 ] ],
	[ '7#5', [ 0, 4, 8, 10 ] ],
	[ '7b9', [ 0, 1, 4, 7, 10 ] ],
	[ '7#9', [ 0, 3, 4, 7, 10 ] ],
	[ '9sus4', [ 0, 2, 5, 7, 10 ] ],
	[ '7sus2', [ 0, 2, 7, 10 ] ],
	[ 'm7#5', [ 0, 3, 8, 10 ] ],
	[ '11', [ 0, 2, 4, 5, 7, 10 ] ],
	[ 'm11', [ 0, 2, 3, 5, 7, 10 ] ],
	[ 'maj7#11', [ 0, 4, 6, 7, 11 ] ],
	[ '13', [ 0, 2, 4, 7, 9, 10 ] ],
	[ 'maj13', [ 0, 2, 4, 7, 9, 11 ] ],
	[ 'm13', [ 0, 2, 3, 7, 9, 10 ] ],
	[ 'add11', [ 0, 4, 5, 7 ] ],
	[ 'maj7#5', [ 0, 4, 8, 11 ] ],
);

my @STUDIO_NOTES_FLAT_NAMES = ( 'C', 'Db', 'D', 'Eb', 'E', 'F', 'Gb', 'G', 'Ab', 'A', 'Bb', 'B' );
my @STUDIO_NOTES_CHORD_NAMES = ( 'C', 'C#', 'D', 'Eb', 'E', 'F', 'F#', 'G', 'Ab', 'A', 'Bb', 'B' );

sub studio_notes_chord_templates {
	return [ map { { suffix => $_->[0], intervals => [ @{ $_->[1] } ] } } @STUDIO_NOTES_CHORDS ];
}

sub studio_notes_chord_template {
	my ($suffix) = @_;
	return undef unless defined $suffix;
	for my $t (@STUDIO_NOTES_CHORDS) {
		return [ @{ $t->[1] } ] if lc($suffix) eq lc($t->[0]);
	}
	return undef;
}

# Flat keys spell their black notes with flats (Bb, Eb, Ab...), sharp keys with
# sharps; chord symbols and the staff's note names both follow the key.
sub studio_notes_prefer_flats {
	my ($key) = @_;
	return 0 unless ref $key eq 'HASH';
	my $tonic = defined $key->{tonic} && $key->{tonic} =~ /\A\d+\z/ ? int($key->{tonic}) : 0;
	my $mode = (defined $key->{mode} && lc($key->{mode}) eq 'minor') ? 'minor' : 'major';
	my %flat_major = map { $_ => 1 } ( 5, 10, 3, 8, 1, 6 );
	my %flat_minor = map { $_ => 1 } ( 2, 7, 0, 5, 10, 3, 8 );
	return $mode eq 'minor' ? ($flat_minor{$tonic} ? 1 : 0) : ($flat_major{$tonic} ? 1 : 0);
}

sub studio_notes_pc_name {
	my ($pc, $flat) = @_;
	return '' unless defined $pc && !ref $pc && $pc =~ /\A\d+\z/;
	$pc = int($pc) % 12;
	return $flat ? $STUDIO_NOTES_FLAT_NAMES[$pc] : $STUDIO_NOTES_NAMES[$pc];
}

# Chord symbols use the common spelling (Bb, Eb, Ab; C#, F#) regardless of the
# key's staff spelling, so a slash bass reads F7/Eb rather than F7/D#.
sub studio_notes_chord_pc_name {
	my ($pc) = @_;
	return '' unless defined $pc && !ref $pc && $pc =~ /\A\d+\z/;
	return $STUDIO_NOTES_CHORD_NAMES[int($pc) % 12];
}

# Detect the chord in one segment (notes array) or a chroma histogram.
# `$source` may be a segment hash ({notes, bass, chroma}) or an array of MIDI
# notes. `$opts` may give bass (MIDI), key ({tonic,mode}) and prefer_flats.
# Returns undef when fewer than two pitch classes were heard.
sub studio_notes_chord_detect {
	my ($source, $opts) = @_;
	$opts ||= {};
	my @notes;
	my @chroma;
	my $bass_midi = $opts->{bass};
	if (ref $source eq 'ARRAY') {
		@notes = @$source;
	}
	elsif (ref $source eq 'HASH') {
		@notes = @{ $source->{notes} || [] };
		@chroma = @{ $source->{chroma} || [] };
		$bass_midi = $source->{bass} if defined $source->{bass};
	}
	else { return undef; }
	my @weights = (0) x 12;
	if (!@notes && @chroma >= 12) {
		for my $i (0 .. 11) {
			my $v = studio_notes_number($chroma[$i]);
			$weights[$i] = (defined $v && $v > 0) ? $v : 0;
		}
	}
	else {
		for my $n (@notes) {
			next unless defined $n && !ref $n && $n =~ /\A\s*-?\d+\s*\z/;
			$weights[int($n) % 12] += 1;
		}
	}
	my $total = 0;
	$total += $_ for @weights;
	return undef unless $total > 0;
	my $seen = 0;
	for my $w (@weights) { $seen++ if $w > $total * 0.015; }
	return undef if $seen < 2;
	my $bass_pc = defined $bass_midi && $bass_midi =~ /\A\s*\d+\s*\z/ ? int($bass_midi) % 12 : undef;
	my ($best_root, $best_suffix, $best_intervals, $best_score, $best_cov);
	for my $tpl (@STUDIO_NOTES_CHORDS) {
		my ($suffix, $ivs) = @$tpl;
		for my $root (0 .. 11) {
			my %in;
			my ($n, $present, $inside) = (0, 0, 0);
			for my $iv (@$ivs) {
				my $pc = ($root + $iv) % 12;
				next if $in{$pc}++;
				$n++;
				my $w = $weights[$pc];
				$inside += $w;
				$present++ if $w > $total * 0.015;
			}
			my $cov = $inside / $total;
			my $presence = $n ? $present / $n : 0;
			my $score = 0.70 * $cov + 0.30 * $presence;
			$score += 0.04 * ($weights[$root] / $total);
			if (defined $bass_pc) {
				$score += 0.12 if $bass_pc == $root;
				$score += 0.03 if $in{$bass_pc};
			}
			$score -= 0.18 unless $weights[$root] > $total * 0.015;
			$score -= 0.0005 * scalar(@$ivs);
			if (!defined $best_score || $score > $best_score + 1e-9) {
				($best_root, $best_suffix, $best_intervals, $best_score, $best_cov) = ($root, $suffix, $ivs, $score, $cov);
			}
		}
	}
	return undef unless defined $best_root;
	my $flat = defined $opts->{prefer_flats} ? $opts->{prefer_flats} : studio_notes_prefer_flats($opts->{key});
	my $base = studio_notes_chord_pc_name($best_root) . $best_suffix;
	my $symbol = $base;
	if (defined $bass_pc && $bass_pc != $best_root) {
		$symbol .= '/' . studio_notes_chord_pc_name($bass_pc);
	}
	my $conf = $best_score;
	$conf = 0 if $conf < 0;
	$conf = 1 if $conf > 1;
	return {
		root => $best_root,
		quality => $best_suffix,
		suffix => $best_suffix,
		symbol => $symbol,
		bass => $bass_pc,
		bass_name => defined $bass_pc ? studio_notes_chord_pc_name($bass_pc) : undef,
		intervals => [ @$best_intervals ],
		confidence => studio_notes_round($conf, 2),
		score => studio_notes_round($best_score, 3),
		coverage => studio_notes_round($best_cov, 3),
	};
}

# Annotate every segment with its chord and build the run-length chord list
# (`chords`) plus `progression` (the symbols in order). A run merges adjacent
# segments of the same chord so a held chord is one entry, not one per frame.
sub studio_notes_chords {
	my ($chart) = @_;
	return $chart unless ref $chart eq 'HASH';
	my $key = $chart->{key};
	my @chords;
	my $cur;
	for my $seg (@{ $chart->{segments} || [] }) {
		next unless ref $seg eq 'HASH';
		if (($seg->{d} || 0) < 0.35) { delete $seg->{chord}; next; }
		my $chord = studio_notes_chord_detect($seg, { key => $key, bass => $seg->{bass} });
		if ($chord) { $seg->{chord} = $chord; }
		else { delete $seg->{chord}; }
		next unless $chord;
		my $t = studio_notes_number($seg->{t}) || 0;
		my $d = studio_notes_number($seg->{d}) || 0;
		my $same = $cur
			&& $cur->{root} == $chord->{root}
			&& $cur->{quality} eq $chord->{quality}
			&& ((defined $cur->{bass} ? $cur->{bass} : -1) == (defined $chord->{bass} ? $chord->{bass} : -1))
			&& $t <= $cur->{t} + $cur->{d} + 0.12;
		if ($same) {
			my $end = $t + $d;
			$cur->{d} = studio_notes_round($end - $cur->{t}, 3) if $end > $cur->{t} + $cur->{d};
			$cur->{confidence} = $chord->{confidence} if $chord->{confidence} > $cur->{confidence};
		}
		else {
			$cur = {
				t => studio_notes_round($t, 3), d => studio_notes_round($d, 3),
				symbol => $chord->{symbol}, root => $chord->{root}, quality => $chord->{quality},
				bass => $chord->{bass}, bass_name => $chord->{bass_name},
				intervals => [ @{ $chord->{intervals} } ], confidence => $chord->{confidence},
			};
			push @chords, $cur;
		}
	}
	$chart->{chords} = \@chords;
	$chart->{progression} = [ map { $_->{symbol} } @chords ];
	return $chart;
}

# The chord list for any chart shape (a take's own segments or a song summary's
# takes), offset by each take's start on the song timeline.
sub studio_notes_all_chords {
	my ($chart) = @_;
	return [] unless ref $chart eq 'HASH';
	if (ref $chart->{chords} eq 'ARRAY' && @{ $chart->{chords} }) {
		my $offset = studio_notes_number($chart->{start}) || 0;
		return [ map { { %{ $_ }, t => studio_notes_round((studio_notes_number($_->{t}) || 0) + $offset, 3) } } @{ $chart->{chords} } ];
	}
	my @out;
	if (ref $chart->{takes} eq 'HASH') {
		for my $take_key (sort { ($chart->{takes}{$a}{start} || 0) <=> ($chart->{takes}{$b}{start} || 0) } keys %{ $chart->{takes} }) {
			my $one = $chart->{takes}{$take_key};
			next unless ref $one eq 'HASH';
			my $offset = studio_notes_number($one->{start}) || 0;
			my $list = ref $one->{chords} eq 'ARRAY' ? $one->{chords} : [];
			if (!@$list && ref $one->{segments} eq 'ARRAY' && @{ $one->{segments} }) {
				my $tmp = { segments => $one->{segments}, key => $chart->{key} };
				studio_notes_chords($tmp);
				$list = $tmp->{chords} || [];
			}
			for my $c (@$list) {
				next unless ref $c eq 'HASH';
				push @out, { %$c, t => studio_notes_round((studio_notes_number($c->{t}) || 0) + $offset, 3) };
			}
		}
	}
	elsif (ref $chart->{segments} eq 'ARRAY') {
		my $tmp = { segments => $chart->{segments}, key => $chart->{key}, start => $chart->{start} };
		studio_notes_chords($tmp);
		@out = @{ $tmp->{chords} || [] };
	}
	@out = sort { $a->{t} <=> $b->{t} } @out;
	my @merged;
	for my $c (@out) {
		my $last = @merged ? $merged[-1] : undef;
		if ($last && $last->{root} == $c->{root} && $last->{quality} eq $c->{quality}
			&& ((defined $last->{bass} ? $last->{bass} : -1) == (defined $c->{bass} ? $c->{bass} : -1))
			&& $c->{t} <= $last->{t} + $last->{d} + 0.12) {
			my $end = $c->{t} + ($c->{d} || 0);
			$last->{d} = studio_notes_round($end - $last->{t}, 3) if $end > $last->{t} + $last->{d};
		}
		else {
			push @merged, { %$c };
		}
	}
	return \@merged;
}

# A WAV file or buffer as a chart, with a duration cap.
sub studio_notes_analyze_wav {
	my ($bytes, %opts) = @_;
	my ($info, $error) = studio_notes_wav_info($bytes);
	return (undef, $error) unless $info;
	my $pos = 0;
	my $reader = sub {
		my ($count) = @_;
		my $block = studio_notes_wav_block($info, $bytes, $pos, $count);
		$pos += scalar(@$block);
		return $block;
	};
	my $max = $opts{max_seconds} || $STUDIO_NOTES_MAX_SECONDS;
	$max = $STUDIO_NOTES_MAX_SECONDS if $max > $STUDIO_NOTES_MAX_SECONDS;
	my $chart = studio_notes_analyze_reader($reader, $info->{out_rate}, { %opts, max_seconds => $max });
	return (undef, 'the WAV could not be analysed') unless $chart;
	$chart->{duration} = studio_notes_round(($info->{frames} / $info->{rate} < $max ? $info->{frames} / $info->{rate} : $max), 3);
	return ($chart, undef);
}

# Raw mono signed 16-bit little-endian PCM (what ffmpeg writes for a browser
# take's WebM) as a chart. `rate` is the PCM's own sample rate.
sub studio_notes_analyze_pcm16le {
	my ($bytes, $rate, %opts) = @_;
	$rate = $STUDIO_NOTES_RATE unless $rate && $rate > 0;
	return (undef, 'not raw PCM audio') unless defined $bytes && !ref $bytes && length($bytes) >= 2;
	my $step = int($rate / $STUDIO_NOTES_RATE);
	$step = 1 if $step < 1;
	my $out_rate = $rate / $step;
	my $frames = int(length($bytes) / 2);
	my $pos = 0;
	my $reader = sub {
		my ($count) = @_;
		return [] if $pos >= $frames;
		my $first = $pos * $step;
		my $last = $first + $count * $step - 1;
		$last = $frames - 1 if $last >= $frames;
		$pos += $count;
		my $n = $last - $first + 1;
		my @v = unpack('s<*', substr($bytes, $first * 2, $n * 2));
		my @out;
		if ($step == 1) {
			@out = map { $_ / 32768 } @v;
		}
		else {
			for (my $i = 0; $i < @v; $i += $step) {
				my $sum = 0;
				my $cnt = 0;
				for my $j ($i .. $i + $step - 1) { last if $j >= @v; $sum += $v[$j]; $cnt++; }
				push @out, $cnt ? $sum / (32768 * $cnt) : 0;
			}
		}
		return \@out;
	};
	my $chart = studio_notes_analyze_reader($reader, $out_rate, \%opts);
	return (undef, 'the PCM could not be analysed') unless $chart;
	$chart->{duration} = studio_notes_round($frames / $rate, 3);
	return ($chart, undef);
}

# ---- chart validation and merge --------------------------------------------

sub studio_notes_number {
	my ($value) = @_;
	return undef unless defined $value && !ref $value;
	return undef unless $value =~ /\A\s*[-+]?(?:\d+(?:\.\d*)?|\.\d+)(?:[eE][-+]?\d+)?\s*\z/;
	my $n = $value + 0;
	return undef unless $n == $n && abs($n) < 1e308;
	return $n;
}

# Clean a chart sent by the page (or stored from an older run) so a route never
# keeps arbitrary shape. Returns ($error, clean_chart).
sub studio_notes_chart_clean {
	my ($chart) = @_;
	return ('a note chart must be an object', undef) unless ref $chart eq 'HASH';
	my %out = (version => 1);
	my $dur = studio_notes_number($chart->{duration});
	$out{duration} = $dur >= 0 ? studio_notes_round($dur, 3) : 0;
	my $start = studio_notes_number($chart->{start});
	$out{start} = $start >= 0 ? studio_notes_round($start, 3) : 0;
	my $segments = $chart->{segments};
	$segments = [] unless ref $segments eq 'ARRAY';
	return ('a note chart carries too many segments', undef) if scalar(@$segments) > $STUDIO_NOTES_MAX_SEGMENTS;
	my @clean_seg;
	for my $seg (@$segments) {
		next unless ref $seg eq 'HASH';
		my $t = studio_notes_number($seg->{t});
		my $d = studio_notes_number($seg->{d});
		next unless defined $t && $t >= 0 && defined $d && $d > 0;
		my $notes = ref $seg->{notes} eq 'ARRAY' ? $seg->{notes} : [];
		my @clean_notes;
		for my $n (@$notes) {
			next unless defined $n && !ref $n && $n =~ /\A\s*\d+\s*\z/;
			next if $n < 0 || $n > 127;
			push @clean_notes, int($n);
			last if @clean_notes >= 8;
		}
		next unless @clean_notes;
		@clean_notes = sort { $a <=> $b } @clean_notes;
		my $conf = studio_notes_number($seg->{conf});
		$conf = 0 unless defined $conf && $conf >= 0;
		$conf = 1 if $conf > 1;
		my %clean_seg = (
			t => studio_notes_round($t, 3),
			d => studio_notes_round($d, 3),
			notes => \@clean_notes,
			names => [ map { studio_notes_note_name($_) } @clean_notes ],
			conf => studio_notes_round($conf, 2),
		);
		my $bass = $seg->{bass};
		$clean_seg{bass} = int($bass) if defined $bass && !ref $bass && $bass =~ /\A\s*\d+\s*\z/ && $bass <= 127;
		push @clean_seg, \%clean_seg;
	}
	my $chroma = ref $chart->{chroma} eq 'ARRAY' ? $chart->{chroma} : [];
	my @clean_chroma;
	for my $i (0 .. 11) {
		my $v = studio_notes_number($chroma->[$i]);
		$v = 0 unless defined $v && $v >= 0;
		$v = 1 if $v > 1;
		push @clean_chroma, studio_notes_round($v, 4);
	}
	my $key = studio_notes_clean_key($chart->{key});
	$out{chroma} = \@clean_chroma;
	$out{key} = $key if $key;
	# The chords are recomputed from the cleaned notes and bass, so a client
	# cannot post a chord that the notes do not support.
	my $tmp = { segments => \@clean_seg, chroma => \@clean_chroma, key => $key };
	studio_notes_chords($tmp);
	$out{segments} = $tmp->{segments};
	$out{chords} = $tmp->{chords};
	$out{progression} = $tmp->{progression};
	$out{notes_heard} = studio_notes_heard($tmp->{segments});
	return (undef, \%out);
}

sub studio_notes_clean_key {
	my ($key) = @_;
	return undef unless ref $key eq 'HASH';
	my $tonic = $key->{tonic};
	return undef unless defined $tonic && !ref $tonic && $tonic =~ /\A\s*\d+\s*\z/ && $tonic >= 0 && $tonic <= 11;
	$tonic = int($tonic);
	my $mode = defined $key->{mode} && !ref $key->{mode} ? lc $key->{mode} : '';
	return undef unless $mode eq 'major' || $mode eq 'minor';
	my $conf = studio_notes_number($key->{confidence});
	$conf = 0 unless defined $conf && $conf >= 0;
	$conf = 1 if $conf > 1;
	my $rel_t = $mode eq 'major' ? ($tonic + 9) % 12 : ($tonic + 3) % 12;
	my $rel_m = $mode eq 'major' ? 'minor' : 'major';
	return {
		tonic => $tonic,
		mode => $mode,
		name => $STUDIO_NOTES_NAMES[$tonic],
		label => $STUDIO_NOTES_NAMES[$tonic] . ' ' . $mode,
		confidence => studio_notes_round($conf, 2),
		relative => {
			tonic => $rel_t,
			mode => $rel_m,
			name => $STUDIO_NOTES_NAMES[$rel_t],
			label => $STUDIO_NOTES_NAMES[$rel_t] . ' ' . $rel_m,
		},
	};
}

# Fold one take's chart into the song's invisible chart. `$meta` names the take
# key ("channel:index"), its channel and start on the song timeline. The song
# summary keeps every take plus a fresh key over the combined chroma.
sub studio_notes_chart_merge {
	my ($song, $take, $meta) = @_;
	$meta ||= {};
	my ($error, $clean) = studio_notes_chart_clean($take);
	return (undef, $error) unless $clean;
	my $summary = ref $song eq 'HASH' ? { %{ $song } } : {};
	$summary->{version} = 1;
	my $takes = ref $summary->{takes} eq 'HASH' ? { %{ $summary->{takes} } } : {};
	my $key = $meta->{take_key} || $meta->{key} || $meta->{uuid} || 'take';
	$key = 'take' unless defined $key && length $key;
	$key = substr($key, 0, 80);
	my $start = studio_notes_number($meta->{start});
	$clean->{start} = $start >= 0 ? studio_notes_round($start, 3) : 0;
	$clean->{channel} = int($meta->{channel}) if defined $meta->{channel} && $meta->{channel} =~ /\A\d+\z/;
	$clean->{take} = int($meta->{take}) if defined $meta->{take} && $meta->{take} =~ /\A\d+\z/;
	$clean->{uuid} = $meta->{uuid} if defined $meta->{uuid} && !ref $meta->{uuid} && length $meta->{uuid};
	$clean->{source} = $meta->{source} if defined $meta->{source} && !ref $meta->{source};
	$takes->{$key} = $clean;
	# Keep the summary bounded if a long session made many takes.
	if (scalar(keys %$takes) > 64) {
		my @old = sort { ($takes->{$a}{t} || 0) <=> ($takes->{$b}{t} || 0) } keys %$takes;
		my $drop = scalar(@old) - 64;
		delete $takes->{$_} for @old[0 .. $drop - 1];
	}
	my @sum = (0) x 12;
	for my $one (values %$takes) {
		my $chroma = ref $one->{chroma} eq 'ARRAY' ? $one->{chroma} : [];
		my $w = ($one->{duration} || 0) > 0 ? $one->{duration} : 1;
		for my $i (0 .. 11) { $sum[$i] += ($chroma->[$i] || 0) * $w; }
	}
	my $max = 0;
	for my $v (@sum) { $max = $v if $v > $max; }
	my @norm = $max > 0 ? map { studio_notes_round($_ / $max, 4) } @sum : (0) x 12;
	$summary->{takes} = $takes;
	$summary->{chroma} = \@norm;
	$summary->{key} = studio_notes_key(\@norm);
	my $all_chords = studio_notes_all_chords({ takes => $takes });
	$summary->{chords} = $all_chords;
	$summary->{progression} = [ map { $_->{symbol} } @$all_chords ];
	my (@uniq, %seen_chord);
	for my $c (@$all_chords) {
		next if $seen_chord{ $c->{symbol} }++;
		push @uniq, {
			symbol => $c->{symbol}, root => $c->{root}, quality => $c->{quality},
			bass => $c->{bass}, bass_name => $c->{bass_name},
			intervals => (ref $c->{intervals} eq 'ARRAY' ? [ @{ $c->{intervals} } ] : undef),
		};
	}
	$summary->{chord_chart} = \@uniq;
	$summary->{segments_count} = 0;
	$summary->{segments_count} += scalar(@{ $takes->{$_}{segments} || [] }) for keys %$takes;
	$summary->{updated} = $meta->{updated} if defined $meta->{updated};
	return ($summary, undef);
}

# A compact description the Studio AI can read from the chart's key.
sub studio_notes_describe {
	my ($chart) = @_;
	return 'no note chart yet' unless ref $chart eq 'HASH';
	my $key = ref $chart->{key} eq 'HASH' ? $chart->{key} : undef;
	return 'no notes were heard' unless $key;
	my $heard = ref $chart->{notes_heard} eq 'ARRAY' ? $chart->{notes_heard} : [];
	my $names = join(', ', map { $_->{name} } @$heard[0 .. ($#$heard > 5 ? 5 : $#$heard)]);
	my $rel = ref $key->{relative} eq 'HASH' ? $key->{relative}{label} : '';
	my $line = 'Key of ' . $key->{label} . ' (confidence ' . ($key->{confidence} // 0) . ')';
	$line .= ', relative ' . $rel if length $rel;
	$line .= '; notes heard: ' . $names if length $names;
	my $prog = ref $chart->{progression} eq 'ARRAY' ? $chart->{progression} : [];
	if (@$prog) {
		my @short = @$prog[0 .. ($#$prog > 11 ? 11 : $#$prog)];
		$line .= '; chords: ' . join(' | ', @short);
	}
	$line .= '; ' . ($chart->{segments_count} || scalar(@{ $chart->{segments} || [] })) . ' chart segments';
	return $line;
}

# ---- companion music in the detected key -----------------------------------

# Parse "C major", "A minor", "Eb maj", "F#m" into {tonic=>,mode=>}.
sub studio_notes_parse_key {
	my ($text) = @_;
	return undef unless defined $text && !ref $text;
	my $s = lc $text;
	$s =~ s/^\s+|\s+\z//g;
	return undef unless length $s;
	my %flat = (c => 0, 'c#' => 1, db => 1, d => 2, 'd#' => 3, eb => 3, e => 4, f => 5, 'f#' => 6, gb => 6,
		g => 7, 'g#' => 8, ab => 8, a => 9, 'a#' => 10, bb => 10, b => 11);
	my ($note, $rest) = $s =~ /\A([a-g](?:[#b])?)\s*(.*)\z/;
	return undef unless defined $note && exists $flat{$note};
	my $mode = 'major';
	if ($rest =~ /\A(?:m|min|minor)\z/) { $mode = 'minor'; }
	elsif ($rest =~ /\A(?:maj|major)?\z/) { $mode = 'major'; }
	else { return undef; }
	return { tonic => $flat{$note}, mode => $mode };
}

sub studio_notes_default_patch {
	return {
		engine => 'subtractive', wave => 'sine', noise => 0, voices => 8,
		osc => [ { octave => 0, detune => 0, level => 1 }, { octave => 1, detune => 0, level => 0.35 } ],
		filter => { type => 'lowpass', cutoff => 1800, q => 0.7, env => 0, keytrack => 0.4 },
		amp => { a => 0.01, d => 0.5, s => 0.65, r => 0.4 },
		fenv => { a => 0.01, d => 0.4, s => 0.4, r => 0.3 },
		lfo => { rate => 0, pitch => 0, cutoff => 0, amp => 0 },
	};
}

# Write a bass line and chord pad that complements a chart's key. When the
# chart carries detected chords, the accompaniment follows that progression
# (root, quality, extensions and slash bass) bar by bar; with no detected
# chords it falls back to a diatonic I-V-vi-IV (major) or i-VI-III-VII (minor)
# progression. Returns a synth-clip-shaped hash: notes {n,t,d,v} in beats,
# patch, start, beats, bpm, plus the chord each bar/piece plays.
sub studio_notes_companion {
	my ($chart, %opts) = @_;
	my $key;
	if (ref $opts{key} eq 'HASH') { $key = $opts{key}; }
	elsif (defined $opts{key} && !ref $opts{key}) { $key = studio_notes_parse_key($opts{key}); }
	elsif (ref $opts{key_text} eq 'HASH') { $key = $opts{key_text}; }
	if (!$key && ref $chart eq 'HASH' && ref $chart->{key} eq 'HASH') { $key = $chart->{key}; }
	$key ||= { tonic => 0, mode => 'major' };
	my $tonic = defined $key->{tonic} && $key->{tonic} =~ /\A\d+\z/ ? int($key->{tonic}) % 12 : 0;
	my $mode = (defined $key->{mode} && lc($key->{mode}) eq 'minor') ? 'minor' : 'major';
	my $scale = $mode eq 'minor' ? \@STUDIO_NOTES_SCALE_MINOR : \@STUDIO_NOTES_SCALE_MAJOR;
	my $bars = defined $opts{bars} && $opts{bars} =~ /\A\d+\z/ ? int($opts{bars}) : 4;
	$bars = 1 if $bars < 1;
	$bars = 64 if $bars > 64;
	my $bpb = defined $opts{beats_per_bar} && $opts{beats_per_bar} =~ /\A\d+\z/ ? int($opts{beats_per_bar}) : 4;
	$bpb = 1 if $bpb < 1;
	$bpb = 32 if $bpb > 32;
	my $bpm = studio_notes_number($opts{bpm});
	$bpm = 120 unless defined $bpm && $bpm > 0;
	$bpm = 400 if $bpm > 400;
	$bpm = 20 if $bpm < 20;
	my $start = studio_notes_number($opts{start});
	$start = 0 unless defined $start && $start >= 0;
	my $patch = ref $opts{patch} eq 'HASH' ? $opts{patch} : studio_notes_default_patch();
	my $flat = studio_notes_prefer_flats($key);
	my $detected = studio_notes_all_chords($chart);
	my $beat_sec = 60 / $bpm;
	my @fallback_prog = $mode eq 'minor' ? (0, 5, 2, 6) : (0, 4, 5, 3);

	my $fallback_chord = sub {
		my ($bar) = @_;
		my $deg = $fallback_prog[$bar % scalar(@fallback_prog)];
		my $rt = $scale->[$deg % 7];
		my $third = $scale->[($deg + 2) % 7];
		my $fifth = $scale->[($deg + 4) % 7];
		my $root_pc = ($tonic + $rt) % 12;
		my $iv3 = (($tonic + $third) - $root_pc + 12) % 12;
		my $iv5 = (($tonic + $fifth) - $root_pc + 12) % 12;
		my $suffix = $iv3 == 4 ? '' : ($iv3 == 3 ? 'm' : 'dim');
		return {
			source => 'key', degree => $deg + 1, root => $root_pc, quality => $suffix,
			bass => $root_pc, symbol => studio_notes_pc_name($root_pc, $flat) . $suffix,
			intervals => [ 0, $iv3, $iv5 ],
		};
	};
	my $chord_at = sub {
		my ($time, $bar) = @_;
		if (@$detected) {
			my $pick;
			for my $c (@$detected) {
				my $ct = studio_notes_number($c->{t}) || 0;
				my $cd = studio_notes_number($c->{d}) || 0.25;
				if ($time >= $ct - 0.04 && $time < $ct + $cd) { $pick = $c; last; }
			}
			if (!$pick) {
				for my $c (@$detected) {
					my $ct = studio_notes_number($c->{t}) || 0;
					if ($ct <= $time) { $pick = $c; }
					else { last; }
				}
			}
			$pick ||= $detected->[0];
			if ($pick && defined $pick->{root} && $pick->{root} =~ /\A\d+\z/) {
				my $ivs = ref $pick->{intervals} eq 'ARRAY' ? $pick->{intervals} : studio_notes_chord_template($pick->{quality});
				$ivs ||= [ 0, 4, 7 ];
				return {
					source => 'detected', root => int($pick->{root}) % 12,
					quality => ($pick->{quality} // ''),
					symbol => ($pick->{symbol} || studio_notes_pc_name($pick->{root}, $flat)),
					bass => (defined $pick->{bass} && $pick->{bass} =~ /\A\d+\z/ ? int($pick->{bass}) % 12 : int($pick->{root}) % 12),
					intervals => [ @$ivs ], confidence => $pick->{confidence},
				};
			}
		}
		return $fallback_chord->($bar);
	};

	my (@notes, @chords);
	my $fmt_t = sub { studio_notes_round($_[0], 4) };
	for my $bar (0 .. $bars - 1) {
		my $bar_t = $bar * $bpb;
		my $bar_sec = $start + $bar_t * $beat_sec;
		my @pieces;
		my $step = 0.5;
		for (my $pos = 0; $pos < $bpb - 1e-9; $pos += $step) {
			my $ch = $chord_at->($bar_sec + $pos * $beat_sec, $bar);
			my $last = @pieces ? $pieces[-1] : undef;
			if ($last && $last->{chord}{root} == $ch->{root}
				&& $last->{chord}{quality} eq $ch->{quality}
				&& $last->{chord}{bass} == $ch->{bass}) {
				$last->{beats} += $step;
			}
			else {
				push @pieces, { start => $pos, beats => $step, chord => $ch };
			}
		}
		for my $piece (@pieces) {
			my $ch = $piece->{chord};
			my $root_pc = $ch->{root};
			my $bass_pc = defined $ch->{bass} ? $ch->{bass} : $root_pc;
			my $ivs = ref $ch->{intervals} eq 'ARRAY' ? $ch->{intervals} : [ 0, 4, 7 ];
			my @uniq_iv;
			my %seen_iv;
			for my $iv (@$ivs) {
				my $pc = int($iv) % 12;
				next if $seen_iv{$pc}++;
				push @uniq_iv, $pc;
				last if @uniq_iv >= 6;
			}
			@uniq_iv = (0, 4, 7) unless @uniq_iv;
			my $base = 48 + $root_pc;
			my @pad_midi;
			# bass_only (job 00000579): the caller wants the bass line alone for
			# an arrangement region, with no chord pad above it.
			my $bass_only = $opts{bass_only} ? 1 : 0;
			for my $iv (@uniq_iv) {
				next if $bass_only;
				my $midi = $base + $iv;
				$midi -= 12 if $midi > 72;
				push @pad_midi, $midi;
				push @notes, {
					n => $midi, t => $fmt_t->($bar_t + $piece->{start}),
					d => $fmt_t->($piece->{beats}), v => ($iv == 0 ? 0.40 : 0.34),
				};
			}
			my $bass = 36 + $bass_pc;
			my $fifth_iv = 7;
			for my $iv (@uniq_iv) {
				next if $iv == 0;
				if (abs($iv - 7) < abs($fifth_iv - 7)) { $fifth_iv = $iv; }
			}
			my $bass_fifth = $bass + $fifth_iv;
			my $len = $piece->{beats};
			my $at = $bar_t + $piece->{start};
			push @notes, {
				n => $bass, t => $fmt_t->($at),
				d => $fmt_t->($len >= 2 ? 0.9 : $len), v => 0.85,
			};
			if ($len >= 2) {
				push @notes, { n => $bass, t => $fmt_t->($at + $len / 2), d => 0.85, v => 0.75 };
			}
			if ($len >= 4) {
				push @notes, { n => $bass_fifth, t => $fmt_t->($at + $len - 1), d => 0.8, v => 0.70 };
			}
			push @chords, {
				bar => $bar + 1, beat => studio_notes_round($piece->{start}, 2),
				symbol => $ch->{symbol}, root => $root_pc, quality => $ch->{quality},
				bass => $bass_pc, name => studio_notes_pc_name($root_pc, $flat),
				midi => [ sort { $a <=> $b } @pad_midi ], source => $ch->{source},
			};
		}
	}
	@notes = sort { $a->{t} <=> $b->{t} || $a->{n} <=> $b->{n} } @notes;
	my @progression;
	my $last_symbol = '';
	for my $c (@chords) {
		next if $c->{symbol} eq $last_symbol;
		push @progression, $c->{symbol};
		$last_symbol = $c->{symbol};
	}
	return {
		ok => 1,
		key => {
			name => studio_notes_pc_name($tonic, $flat),
			label => studio_notes_pc_name($tonic, $flat) . ' ' . $mode,
			tonic => $tonic,
			mode => $mode,
		},
		scale => [ do { my @pcs = map { ($tonic + $_) % 12 } @$scale; sort { $a <=> $b } @pcs } ],
		bpm => $bpm,
		beats_per_bar => $bpb,
		bars => $bars,
		beats => $bars * $bpb,
		start => studio_notes_round($start, 3),
		patch => $patch,
		notes => \@notes,
		chords => \@chords,
		progression => \@progression,
		followed => (@$detected ? 1 : 0),
	};
}

1;
