#!/usr/bin/perl
#
# intro_detect.pl - find a show's repeated opening-title audio.
#
# Most seasons use the same opening title in every episode; some use a long
# form and a short form (The Simpsons). The cold open in front of it differs, so
# the intro lands at a different offset in each file. Fingerprint the first
# minutes of each video (fpcalc when present, the ffmpeg chromaprint muxer
# otherwise), then look for the window pair with the most Hamming-similar
# frames. Lossy encodes never repeat a fingerprint bit for bit, so equality is
# useless; two raw frames "match" when their Hamming distance is <= 12.
#
# The window search is coarse (W = 160 frames, hop = 80) and the alignment is
# refined to the frame around the best window, then extended left and right
# (two consecutive misses allowed) to recover the whole musical run. A run is
# kept when it is between --min and --max seconds and appears in at least
# --coverage of the fingerprinted episodes. Windows are then grouped by their
# own length, so a short-form episode is repaired against the short form and
# not stretched to a long one. The report carries one window per episode, the
# lengths the season actually uses, and the median start/end across episodes.
# This file is standalone (core Perl only) and is meant to be called by the
# Music server.

use strict;
use warnings;

use File::Basename qw(basename);
use File::Find ();
use Getopt::Long qw(GetOptionsFromArray);
use IPC::Open3 qw(open3);
use JSON::PP ();
use Symbol qw(gensym);

my $RATE   = 8.08;    # raw chromaprint frames per second
my $W      = 160;     # ~20 s sliding window, in frames
my $HOP    = 80;      # ~10 s between windows
my $SHIFT  = 12;      # +/- ~1.5 s of alignment per window
my $REFINE = 40;      # +/- frames around the coarse offset, after the window
my $HD     = 12;      # frames match when the Hamming distance is this or less
my $STRONG = 8;       # a real repeat matches far closer than a coincidental one
my $DENSITY = 0.55;   # a run must be this matched to count as the intro
my @EXTS   = qw(mp4 mkv webm m4v avi mov mpg mpeg ts);

# popcount for every 16-bit half, so two lookups cover a 32-bit Hamming distance
my @POP = map {
	my $v = $_;
	my $c = 0;
	$c += ($v >> $_) & 1 for 0 .. 15;
	$c;
} 0 .. 65535;

my %opt = (json => 0, progress => 0, limit => 420, min => 15, max => 120, coverage => 0.6);
my $reference_filled = 0;
# The test suite loads this file with INTRO_DETECT_LIB=1 to exercise the pure
# helpers without parsing a command line or scanning. It is not a user option.
return 1 if $ENV{INTRO_DETECT_LIB};
my @args = @ARGV;
my $parsed = GetOptionsFromArray(
	\@args, \%opt,
	'json', 'progress', 'limit=i', 'min=i', 'max=i', 'coverage=f',
);

usage_error('bad options') unless $parsed;
usage_error('no files or directories given') unless @args;
usage_error('--limit must be a positive number of seconds') unless $opt{limit} > 0;
usage_error('--min must be positive') unless $opt{min} > 0;
usage_error('--max must be at least --min') unless $opt{max} >= $opt{min};
usage_error('--coverage must be greater than 0 and at most 1')
	unless $opt{coverage} > 0 && $opt{coverage} <= 1;

# Progress is one JSON object per line on STDERR, unbuffered so the job that
# reads this pipe sees each phase as it happens. STDOUT stays the report.
if ($opt{progress}) {
	my $old = select(STDERR);
	$| = 1;
	select($old);
}

my @files = collect(@args);
my $scanned = scalar @files;

my $fpcalc = has_cmd('fpcalc');
my $ffmpeg = has_cmd('ffmpeg');
if (!$fpcalc && !$ffmpeg) {
	missing_tools($scanned, 'ffmpeg and fpcalc are not installed');
}

# --- fingerprint every candidate --------------------------------------------

my @episodes;
my $fp_done = 0;
for my $file (@files) {
	my $fp = fingerprint($file, $opt{limit}, $fpcalc);
	$fp_done++;
	progress(phase => 'fingerprint', done => $fp_done, total => scalar(@files), label => basename($file));
	next unless $fp && @$fp;
	push @episodes, { file => $file, fp => $fp };
}

my @windows = @episodes >= 2 ? detect(\@episodes) : ();

# --- report -----------------------------------------------------------------

progress(phase => 'save', done => 0, total => 1, label => 'Saving the intro windows');

my @found;
for my $i (0 .. $#episodes) {
	push @found, $windows[$i] if defined $windows[$i];
}

if (!$opt{json}) {
	print "scanned $scanned file", ($scanned == 1 ? '' : 's'), "\n";
	if (@found) {
		for my $i (0 .. $#episodes) {
			my $w = $windows[$i];
			next unless defined $w;
			printf "  %7.2f - %-7.2f  (%.2f)  %s\n",
				$w->{start}, $w->{end}, $w->{confidence}, $episodes[$i]{file};
		}
		my $series = series(\@windows, \@episodes);
		printf "series median start %.2fs, end %.2fs (%d episode%s)\n",
			$series->{start_median}, $series->{end_median},
			$series->{episodes}, $series->{episodes} == 1 ? '' : 's';
		my @variants = variant_summary(\@windows);
		if (scalar @variants > 1) {
			print "  " . scalar(@variants) . " intro lengths: ";
			print join(', ', map {
				sprintf '%.2fs (%d episode%s)', $_->{'duration'}, $_->{'episodes'},
					($_->{'episodes'} == 1 ? '' : 's');
			} @variants), "\n";
		}
		if ($reference_filled) {
			print "  filled $reference_filled episode" . ($reference_filled == 1 ? '' : 's') . " from the season reference\n";
		}
	} else {
		print "no intro found\n";
	}
	progress(phase => 'done', done => 1, total => 1);
	exit 0;
}

if (!@found) {
	progress(phase => 'done', done => 1, total => 1);
	emit({ ok => 1, scanned => $scanned, episodes => [], series => undef, variants => [], reference_filled => 0 });
}

my @out;
for my $i (0 .. $#episodes) {
	my $w = $windows[$i];
	next unless defined $w;
	push @out, {
		file       => $episodes[$i]{file},
		start      => num2($w->{start}),
		end        => num2($w->{end}),
		confidence => num2($w->{confidence}),
	};
}
progress(phase => 'done', done => 1, total => 1);
emit({
	ok       => 1,
	scanned  => $scanned,
	episodes => \@out,
	series   => series(\@windows, \@episodes),
	variants => [ variant_summary(\@windows) ],
	reference_filled => $reference_filled,
});

# --- helpers ----------------------------------------------------------------

sub usage_error {
	my $msg = shift;
	emit({ ok => 0, error => $msg }, 2);
}

sub missing_tools {
	my ($n, $msg) = @_;
	if ($opt{json}) {
		emit({ ok => 1, scanned => $n, episodes => [], skipped => $msg });
	}
	print "scanned $n file", ($n == 1 ? '' : 's'), ", skipped: $msg\n";
	exit 0;
}

sub emit {
	my ($hash, $code) = @_;
	print JSON::PP->new->canonical->encode($hash), "\n";
	exit($code // 0);
}

# One line per milestone on STDERR, only when --progress asked for it. The
# final report never mixes with these: STDOUT carries JSON alone.
sub progress {
	return unless $opt{progress};
	my %p = @_;
	print STDERR JSON::PP->new->canonical->encode(\%p), "\n";
}

sub num2 { return 0 + sprintf '%.2f', $_[0] }

sub has_cmd {
	my $name = shift;
	for my $dir (split /:/, $ENV{PATH} // '') {
		next unless length $dir;
		return 1 if -x "$dir/$name";
	}
	return 0;
}

# Everything a directory walk or an explicit file contributes. `.enc` is a
# sealed container, never a video we may decode.
sub collect {
	my @wanted = @_;
	my %ext = map { $_ => 1 } @EXTS;
	my @found;
	my %seen;
	for my $arg (@wanted) {
		if (-d $arg) {
			File::Find::find({
				no_chdir => 1,
				wanted   => sub {
					return unless -f $_;
					my ($ext) = $File::Find::name =~ /\.([^.]+)$/;
					return unless $ext && $ext{lc $ext};
					return if $File::Find::name =~ /\.enc$/i;
					push @found, $File::Find::name unless $seen{$File::Find::name}++;
				},
			}, $arg);
		} elsif (-f $arg) {
			next if $arg =~ /\.enc$/i;
			push @found, $arg unless $seen{$arg}++;
		} else {
			emit({ ok => 0, error => "not found: $arg" }, 2);
		}
	}
	return sort @found;
}

sub capture {
	my @cmd = @_;
	my $err = gensym;
	my $pid = open3(my $in, my $out, $err, @cmd);
	close $in;
	binmode $out;
	binmode $err;
	local $/;
	my $stdout = <$out> // '';
	my $stderr = <$err> // '';
	waitpid($pid, 0);
	return ($? >> 8, $stdout, $stderr);
}

# Raw frames as an array ref, or undef when the file yields none.
sub fingerprint {
	my ($file, $limit, $fpcalc) = @_;

	if ($fpcalc) {
		my ($rc, $out) = capture('fpcalc', '-raw', '-json', '-length', "$limit", $file);
		return undef if $rc != 0;
		my $doc = eval { JSON::PP->new->decode($out) };
		return undef unless $doc && ref $doc->{fingerprint} eq 'ARRAY';
		return $doc->{fingerprint};
	}

	my ($rc, $out) = capture(
		'ffmpeg', '-v', 'error', '-t', "$limit", '-i', $file,
		'-map', '0:a:0', '-ac', '1', '-ar', '11025',
		'-f', 'chromaprint', '-fp_format', 'raw', '-',
	);
	return undef if $rc != 0 || !length $out;
	return [ unpack 'V*', $out ];
}

# --- the detector -----------------------------------------------------------

sub hd {
	my $x = $_[0] ^ $_[1];
	return $POP[$x & 0xFFFF] + $POP[($x >> 16) & 0xFFFF];
}

sub matches { return hd($_[0], $_[1]) <= $HD }

# Best window pair for two episode fingerprints. Files shorter than the standard
# window plus one hop cannot offer two offsets, so their window shrinks to half
# the shorter file; a season's real episodes always keep the full window.
sub best_window {
	my ($a, $b) = @_;
	my $na = @$a;
	my $nb = @$b;
	my $mn = $na < $nb ? $na : $nb;
	my $w = $W;
	$w = int($mn / 2) if $mn < $W + $HOP;
	$w = 40 if $w < 40;
	return (0, $w, 0, 0, 0) if $w > $na || $w > $nb || $w < 20;

	my ($best, $bi, $bj, $bs) = (-1, 0, 0, 0);
	for (my $i = 0; $i + $w <= $na; $i += $HOP) {
		for (my $j = 0; $j + $w <= $nb; $j += $HOP) {
			for my $s (-$SHIFT .. $SHIFT) {
				my ($ok, $n) = (0, 0);
				for (my $k = 0; $k < $w; $k += 2) {
					my $jj = $j + $s + $k;
					next if $jj < 0 || $jj >= $nb;
					$ok++ if matches($a->[$i + $k], $b->[$jj]);
					$n++;
				}
				next if $n < $w / 4;
				my $frac = $ok / $n;
				if ($frac > $best) {
					($best, $bi, $bj, $bs) = ($frac, $i, $j, $s);
				}
			}
		}
	}
	return ($best, $w, $bi, $bj, $bs);
}

# A coarse window lands every HOP frames; the true offset can sit between two
# grid points, so score every whole-frame offset around the coarse one.
sub refine_offset {
	my ($a, $b, $i, $w, $d0) = @_;
	my $nb = @$b;
	my $na = @$a;
	my ($best, $bd) = (-1, $d0);
	for my $d ($d0 - $REFINE .. $d0 + $REFINE) {
		my ($ok, $n) = (0, 0);
		for (my $k = 0; $k < $w; $k += 2) {
			my $ai = $i + $k;
			my $bj = $ai + $d;
			next if $ai >= $na || $bj < 0 || $bj >= $nb;
			$ok++ if matches($a->[$ai], $b->[$bj]);
			$n++;
		}
		next if $n < $w / 4;
		my $frac = $ok / $n;
		($best, $bd) = ($frac, $d) if $frac > $best;
	}
	return $bd;
}

# Longest run at offset d (b index = a index + d), allowing two consecutive
# misses. Return the run that overlaps the window that found the offset.
sub run_at {
	my ($a, $b, $d, $lo_frame, $hi_frame) = @_;
	my $na = @$a;
	my $nb = @$b;
	my $lo = $d < 0 ? -$d : 0;
	my $hi = ($nb - 1 - $d) < ($na - 1) ? $nb - 1 - $d : $na - 1;
	return undef if $lo > $hi;

	my @runs;
	my ($s, $e, $m, $miss) = (undef, undef, 0, 0);
	my $close = sub {
		return unless defined $s;
		push @runs, { s => $s, e => $e, m => $m };
		($s, $e, $m, $miss) = (undef, undef, 0, 0);
	};
	for (my $t = $lo; $t <= $hi; $t++) {
		if (matches($a->[$t], $b->[$t + $d])) {
			if (!defined $s) { $s = $t; $e = $t; $m = 1; }
			else { $e = $t; $m++; }
			$miss = 0;
		} elsif (defined $s) {
			$close->() if ++$miss > 2;
		}
	}
	$close->();
	return undef unless @runs;

	my ($pick, $best_overlap) = (undef, 0);
	for my $r (@runs) {
		my $olo = $r->{s} > $lo_frame ? $r->{s} : $lo_frame;
		my $ohi = $r->{e} < $hi_frame ? $r->{e} : $hi_frame;
		my $overlap = $ohi - $olo + 1;
		if ($overlap > $best_overlap) {
			($pick, $best_overlap) = ($r, $overlap);
		}
	}
	return $pick;
}

# Trim low-density frames from both ends of a run. The two-miss allowance can
# drag a run a little into unrelated audio that matches by chance; a real intro
# matches almost every frame, so its edge windows are dense and survive.
sub trim_run {
	my ($a, $b, $d, $s, $e) = @_;
	my $win = 8;
	my $need = 5;
	while ($e - $s + 1 > $win) {
		my $m = 0;
		for my $t ($s .. $s + $win - 1) { $m++ if matches($a->[$t], $b->[$t + $d]); }
		last if $m >= $need;
		$s++;
	}
	while ($e - $s + 1 > $win) {
		my $m = 0;
		for my $t ($e - $win + 1 .. $e) { $m++ if matches($a->[$t], $b->[$t + $d]); }
		last if $m >= $need;
		$e--;
	}
	return ($s, $e);
}

# The loose match finds the run; the strong core inside it is the audio that
# really repeats. Two different songs can sit at hd 7-12 for a second or two by
# chance, but repeated audio stays near 0-5, so cutting to the strong core puts
# the window on the intro instead of one second of look-alike cold open.
sub strong_core {
	my ($a, $b, $d, $lo, $hi) = @_;
	my ($best_s, $best_e, $best_len) = ($lo, $lo - 1, 0);
	my ($s, $e, $miss) = (undef, undef, 0);
	my $close = sub {
		return unless defined $s && $e - $s + 1 > $best_len;
		($best_s, $best_e, $best_len) = ($s, $e, $e - $s + 1);
	};
	for (my $t = $lo; $t <= $hi; $t++) {
		if (hd($a->[$t], $b->[$t + $d]) <= $STRONG) {
			$s = $t unless defined $s;
			$e = $t;
			$miss = 0;
		} elsif (defined $s) {
			if (++$miss > 2) { $close->(); ($s, $e, $miss) = (undef, undef, 0); }
		}
	}
	$close->();
	return ($lo, $hi) unless $best_len;
	return ($best_s, $best_e);
}

sub detect {
	my $episodes = shift;
	my $n = @$episodes;

	# Every unordered pair is compared once, so progress can name the real total.
	my $pairs_total = $n * ($n - 1) / 2;
	my $pair_done = 0;

	# Pairwise runs that are long enough and dense enough to be the intro.
	my @pairs;
	for my $x (0 .. $n - 1) {
		for my $y ($x + 1 .. $n - 1) {
			$pair_done++;
			progress(
				phase => 'match', done => $pair_done, total => $pairs_total,
				label => 'Comparing episodes ' . ($x + 1) . ' and ' . ($y + 1),
			);
			my ($frac, $w, $bi, $bj, $bs) = best_window($episodes->[$x]{fp}, $episodes->[$y]{fp});
			next if $frac <= 0;
			my $d = refine_offset($episodes->[$x]{fp}, $episodes->[$y]{fp}, $bi, $w, $bj + $bs - $bi);
			my $run = run_at($episodes->[$x]{fp}, $episodes->[$y]{fp}, $d, $bi, $bi + $w - 1);
			next unless $run;
			my ($cs) = strong_core($episodes->[$x]{fp}, $episodes->[$y]{fp}, $d, $run->{s}, $run->{e});
			my ($ts, $te) = trim_run($episodes->[$x]{fp}, $episodes->[$y]{fp}, $d, $cs, $run->{e});
			my $m = 0;
			for my $t ($ts .. $te) {
				$m++ if matches($episodes->[$x]{fp}[$t], $episodes->[$y]{fp}[$t + $d]);
			}
			$run = { s => $ts, e => $te, m => $m };
			my $span = $run->{e} - $run->{s} + 1;
			my $secs = $span / $RATE;
			my $density = $run->{m} / $span;
			next if $secs < $opt{min} || $secs > $opt{max} || $density < $DENSITY;
			push @pairs, {
				x => $x, y => $y, d => $d,
				s => $run->{s}, e => $run->{e},
				m => $run->{m}, density => $density,
			};
		}
	}

	# One window per episode: the union of the runs that survived, so a pair
	# that only saw part of the theme cannot shorten the answer. A union longer
	# than --max means unrelated regions were merged; take the longest single
	# run instead.
	my @windows;
	for my $e (0 .. $n - 1) {
		my @runs;
		for my $p (@pairs) {
			my ($s, $end);
			if ($p->{x} == $e) { ($s, $end) = ($p->{s}, $p->{e}); }
			elsif ($p->{y} == $e) { ($s, $end) = ($p->{s} + $p->{d}, $p->{e} + $p->{d}); }
			else { next }
			push @runs, { s => $s, e => $end, density => $p->{density} };
		}
		next unless @runs;

		my $lo = $runs[0]{s};
		my $hi = $runs[0]{e};
		my $conf = $runs[0]{density};
		my $best = $runs[0];
		for my $r (@runs) {
			$lo = $r->{s} if $r->{s} < $lo;
			$hi = $r->{e} if $r->{e} > $hi;
			$conf = $r->{density} if $r->{density} > $conf;
			$best = $r if ($r->{e} - $r->{s}) > ($best->{e} - $best->{s});
		}
		if (($hi - $lo + 1) / $RATE > $opt{max}) {
			($lo, $hi, $conf) = ($best->{s}, $best->{e}, $best->{density});
		}
		my $secs = ($hi - $lo + 1) / $RATE;
		next if $secs < $opt{min} || $secs > $opt{max};
		$windows[$e] = {
			start      => $lo / $RATE,
			end        => ($hi + 1) / $RATE,
			confidence => $conf,
		};
	}

	# A show can have more than one opening: a long form and a short form (The
	# Simpsons), or a one-off longer premiere. A run that stopped early is still
	# the same intro cut short, but it may only be repaired against episodes of
	# its own length. Repair the pairwise windows first, so the season reference
	# is built from full-length segments; then let an episode no pair could place
	# match the season's consensus; then repair the newly found windows too.
	repair_window_groups(\@windows, \%opt);
	$reference_filled = apply_reference_pass(\@episodes, \@windows, \%opt);
	repair_window_groups(\@windows, \%opt);

	# The theme has to recur across the season, not just in one lucky pair.
	my $detected = scalar grep { defined } @windows;
	if ($detected < 2 || $detected / $n < $opt{coverage}) {
		return ();
	}
	return @windows;
}

# Windows whose own durations are within six seconds of each other are the
# same opening; a larger gap starts another. A long and a short form differ by
# far more than six seconds, while the same form's encodes vary by a fraction.
sub window_duration_groups {
	my ($windows) = @_;
	my @defined = grep { defined } @$windows;
	my @sorted = sort { ($a->{'end'} - $a->{'start'}) <=> ($b->{'end'} - $b->{'start'}) } @defined;
	my @groups;
	my $last;
	for my $w (@sorted) {
		my $duration = $w->{'end'} - $w->{'start'};
		if (@groups && $duration - $last <= 6) {
			push @{ $groups[-1] }, $w;
		}
		else {
			push @groups, [ $w ];
		}
		$last = $duration;
	}
	return @groups;
}

# The lengths a season actually uses, for the report and for a log that has to
# explain why a short-form episode was not stretched to the long form.
sub variant_summary {
	my ($windows) = @_;
	my @out;
	for my $group (window_duration_groups($windows)) {
		my @durations = map { $_->{'end'} - $_->{'start'} } @$group;
		push @out, { episodes => scalar @durations, duration => num2(&median(@durations)) };
	}
	return @out;
}

# Repair each duration group against its own median. A group of one is left as
# detected: there is no consensus for what its full length should be.
sub repair_window_groups {
	my ($windows, $opt) = @_;
	$opt ||= \%opt;
	for my $group (window_duration_groups($windows)) {
		next unless scalar @$group >= 2;
		my @durations = map { $_->{'end'} - $_->{'start'} } @$group;
		my $median = &median(@durations);
		for my $w (@$group) {
			next unless ($w->{'end'} - $w->{'start'}) < $median - 2;
			my $end = $w->{'start'} + $median;
			$end = $opt->{'max'} if $end > $opt->{'max'};
			$w->{'end'} = $end;
		}
	}
}

# A season's consensus fingerprint for one intro length: the bitwise majority of
# every placed episode's frames across the same stretch of its intro. A
# single pair has to agree frame for frame; a majority vote can still recognize
# the common opening when each encode is noisy in a different place.
sub consensus_frames {
	my ($episodes, $indexes, $windows, $opt) = @_;
	$opt ||= \%opt;
	my @segs;
	for my $i ( @{$indexes || []} ) {
		my $w = $windows->[$i];
		next unless ref $w eq 'HASH';
		my $fp = $episodes->[$i]{'fp'};
		next unless ref $fp eq 'ARRAY' && @$fp;
		my $start = int($w->{'start'} * $RATE + 0.5);
		my $end = int($w->{'end'} * $RATE + 0.5);
		my $len = $end - $start;
		next if $len <= 0;
		push @segs, { start => $start, len => $len, fp => $fp };
	}
	return undef unless scalar @segs >= 2;
	my @lengths = sort { $a <=> $b } map { $_->{'len'} } @segs;
	my $len = int(&median(@lengths));
	my $cap = int(($opt->{'max'} || 120) * $RATE);
	$len = $cap if $len > $cap;
	return undef if $len <= 0;
	my @frames;
	for my $k (0 .. $len - 1) {
		my @values;
		for my $seg (@segs) {
			next if $k >= $seg->{'len'};
			my $idx = $seg->{'start'} + $k;
			next if $idx < 0 || $idx > $#{ $seg->{'fp'} };
			push @values, $seg->{'fp'}[$idx];
		}
		last unless @values;
		my $major = 0;
		for my $bit (0 .. 31) {
			my $ones = 0;
			for my $v (@values) { $ones++ if ($v >> $bit) & 1; }
			$major |= (1 << $bit) if $ones * 2 > scalar(@values);
		}
		push @frames, $major;
	}
	return \@frames;
}

# Match one episode against a consensus segment with the same coarse window,
# refinement and run rules the pairwise pass uses.
sub match_reference {
	my ($ep_fp, $consensus, $opt) = @_;
	$opt ||= \%opt;
	return undef unless ref $ep_fp eq 'ARRAY' && @$ep_fp;
	return undef unless ref $consensus eq 'ARRAY' && @$consensus;
	my ($frac, $w, $bi, $bj, $bs) = best_window($ep_fp, $consensus);
	return undef if $frac <= 0;
	my $d = refine_offset($ep_fp, $consensus, $bi, $w, $bj + $bs - $bi);
	my $run = run_at($ep_fp, $consensus, $d, $bi, $bi + $w - 1);
	return undef unless $run;
	my ($cs) = strong_core($ep_fp, $consensus, $d, $run->{s}, $run->{e});
	my ($ts, $te) = trim_run($ep_fp, $consensus, $d, $cs, $run->{e});
	my $m = 0;
	for my $t ($ts .. $te) {
		$m++ if matches($ep_fp->[$t], $consensus->[$t + $d]);
	}
	my $span = $te - $ts + 1;
	return undef if $span <= 0;
	my $secs = $span / $RATE;
	my $density = $m / $span;
	my $min = $opt->{'min'} || 15;
	my $max = $opt->{'max'} || 120;
	return undef if $secs < $min || $secs > $max || $density < $DENSITY;
	return {
		start      => $ts / $RATE,
		end        => ($te + 1) / $RATE,
		confidence => $density,
		source     => 'reference',
	};
}

# The episodes the all-pairs pass could not place still have the season itself
# as a reference. Build one consensus per intro length from the episodes that
# were placed, then match the unplaced episodes against those segments. The
# pairwise search is already exhaustive, so this adds only the majority vote an
# individual encode cannot carry; a genuinely unique opening has no consensus
# to match, which is why the loop-point teaching remains.
sub apply_reference_pass {
	my ($episodes, $windows, $opt) = @_;
	$opt ||= \%opt;
	return 0 unless ref $episodes eq 'ARRAY' && @$episodes;
	return 0 unless ref $windows eq 'ARRAY' && @$windows;
	my @unmatched = grep { !defined $windows->[$_] } 0 .. $#$episodes;
	return 0 unless @unmatched;
	my %index_of;
	for my $i (0 .. $#$windows) {
		$index_of{ $windows->[$i] } = $i if defined $windows->[$i];
	}
	my @consensuses;
	for my $group (window_duration_groups($windows)) {
		my @indexes = grep { defined } map { $index_of{$_} } @$group;
		next unless scalar @indexes >= 2;
		my $consensus = consensus_frames($episodes, \@indexes, $windows, $opt);
		push @consensuses, $consensus if $consensus && @$consensus;
	}
	return 0 unless @consensuses;
	my $filled = 0;
	my $done = 0;
	for my $e (@unmatched) {
		$done++;
		progress(phase => 'reference', done => $done, total => scalar(@unmatched), label => basename($episodes->[$e]{'file'}));
		my $best;
		for my $consensus (@consensuses) {
			my $win = match_reference($episodes->[$e]{'fp'}, $consensus, $opt);
			next unless $win;
			if (!$best
				|| $win->{'confidence'} > $best->{'confidence'}
				|| ($win->{'confidence'} == $best->{'confidence'}
					&& ($win->{'end'} - $win->{'start'}) > ($best->{'end'} - $best->{'start'}))) {
				$best = $win;
			}
		}
		if ($best) {
			$windows->[$e] = $best;
			$filled++;
		}
	}
	return $filled;
}

sub series {
	my ($windows, $episodes) = @_;
	my @starts;
	my @ends;
	for my $i (0 .. $#$episodes) {
		next unless defined $windows->[$i];
		push @starts, $windows->[$i]{start};
		push @ends, $windows->[$i]{end};
	}
	return undef unless @starts;
	return {
		start_median => num2(median(@starts)),
		end_median   => num2(median(@ends)),
		episodes     => scalar @starts,
	};
}

sub median {
	my @v = sort { $a <=> $b } @_;
	return undef unless @v;
	return @v % 2 ? $v[@v / 2] : ($v[@v / 2 - 1] + $v[@v / 2]) / 2;
}
