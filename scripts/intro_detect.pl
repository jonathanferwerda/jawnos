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

use Digest::SHA qw(sha1_hex);
use File::Basename qw(basename);
use File::Find ();
use File::Path qw(make_path);
use File::Temp qw(tempdir);
use Getopt::Long qw(GetOptionsFromArray);
use IPC::Open3 qw(open3);
use JSON::PP ();
use POSIX ();
use Symbol qw(gensym);

my $RATE   = 8.08;    # raw chromaprint frames per second
my $W      = 160;     # ~20 s sliding window, in frames
my $HOP    = 80;      # ~10 s between windows
my $SHIFT  = 12;      # +/- ~1.5 s of alignment per window
my $REFINE = 40;      # +/- frames around the coarse offset, after the window
my $HD     = 12;      # frames match when the Hamming distance is this or less
my $STRONG = 8;       # a real repeat matches far closer than a coincidental one
my $DENSITY = 0.55;   # a run must be this matched to count as the intro
# The shortest opening a scan keeps, unless --min overrides it. The Music
# player draws Skip Intro only for a window longer than six seconds, so eight
# leaves the trim a short form can lose at either edge while still refusing a
# one-off sting. Fifteen was the old floor and missed short title sequences.
my $MIN = 8;
my @EXTS   = qw(mp4 mkv webm m4v avi mov mpg mpeg ts);

# popcount for every 16-bit half, so two lookups cover a 32-bit Hamming distance
my @POP = map {
	my $v = $_;
	my $c = 0;
	$c += ($v >> $_) & 1 for 0 .. 15;
	$c;
} 0 .. 65535;

my %opt = (
	json => 0, progress => 0, limit => 420, min => $MIN, max => 120, coverage => 0.6,
	# A season scan compares a few spread episodes first. `fast` uses a coarser
	# window grid; it is on by default once the season has enough episodes to
	# make the grid safe. --full is the old exhaustive, precise pass.
	anchors => 4, fast => undef, fallback => 1, full => 0,
	# Fingerprinting decodes the first minutes of every episode and is the
	# largest part of a scan. Four workers (the house build cap) and a per-file
	# cache keep a re-run from decoding the same prefix twice.
	workers => 4, cache => 1,
);
my $reference_filled = 0;
# The test suite loads this file with INTRO_DETECT_LIB=1 to exercise the pure
# helpers without parsing a command line or scanning. It is not a user option.
return 1 if $ENV{INTRO_DETECT_LIB};
my @args = @ARGV;
my $parsed = GetOptionsFromArray(
	\@args, \%opt,
	'json', 'progress', 'limit=i', 'min=i', 'max=i', 'coverage=f',
	'anchors=i', 'fast!', 'fallback!', 'full', 'workers=i', 'cache!',
);

usage_error('bad options') unless $parsed;
usage_error('no files or directories given') unless @args;
usage_error('--limit must be a positive number of seconds') unless $opt{limit} > 0;
usage_error('--min must be positive') unless $opt{min} > 0;
usage_error('--max must be at least --min') unless $opt{max} >= $opt{min};
usage_error('--coverage must be greater than 0 and at most 1')
	unless $opt{coverage} > 0 && $opt{coverage} <= 1;
usage_error('--anchors must be a positive number')
	unless $opt{anchors} > 0;
usage_error('--workers must be a positive number')
	unless $opt{workers} > 0;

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
my $workers = $opt{workers};
$workers = 1 if $^O eq 'MSWin32';
$workers = scalar @files if $workers > scalar @files;
$workers = 1 if $workers < 1;
my $tmpdir = tempdir(CLEANUP => 1);
my @results;
for (my $i = 0; $i < @files; $i += $workers) {
	my $last = $i + $workers - 1;
	$last = $#files if $last > $#files;
	my @jobs;
	for my $j ($i .. $last) {
		my $file = $files[$j];
		my $out = $tmpdir . '/' . $j . '.json';
		my $pid;
		if ($workers > 1) {
			$pid = fork();
			if (defined $pid && $pid == 0) {
				my $fp = fingerprint($file, $opt{limit}, $fpcalc);
				if (open(my $fh, '>', $out)) {
					print {$fh} JSON::PP->new->encode({ fp => $fp || [] });
					close $fh;
				}
				POSIX::_exit(0);
			}
		}
		unless (defined $pid) {
			my $fp = fingerprint($file, $opt{limit}, $fpcalc);
			if (open(my $fh, '>', $out)) {
				print {$fh} JSON::PP->new->encode({ fp => $fp || [] });
				close $fh;
			}
			$pid = 0;
		}
		push @jobs, { pid => $pid, out => $out, file => $file, idx => $j };
	}
	for my $job (@jobs) {
		waitpid($job->{pid}, 0) if $job->{pid};
		my $fp = [];
		if (open(my $fh, '<', $job->{out})) {
			local $/;
			my $raw = <$fh> // '';
			close $fh;
			my $doc = eval { JSON::PP->new->decode($raw) };
			$fp = $doc->{fp} if ref $doc eq 'HASH' && ref $doc->{fp} eq 'ARRAY';
		}
		$fp_done++;
		progress(phase => 'fingerprint', done => $fp_done, total => scalar(@files), label => basename($job->{file}));
		$results[$job->{idx}] = { file => $job->{file}, fp => $fp } if @$fp;
	}
}
@episodes = grep { defined } @results;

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
# A fingerprint cache beside the house state, keyed by the file's identity and
# the prefix length. The first scan writes it; a re-learn reads it without
# decoding the audio again. A changed file (size/mtime) misses, and an entry
# older than six months is ignored.
sub fingerprint_cache_file {
	my ($file, $limit) = @_;
	return '' unless $opt{cache};
	my $home = $ENV{HOME} // '';
	return '' unless length $home;
	my @st = stat($file) or return '';
	my $key = sha1_hex(join("\0", 'intro-fp1', $file, $st[7] + 0, $st[9] + 0, $limit));
	return $home . '/.president/intro_fp/' . substr($key, 0, 32) . '.json';
}

sub fingerprint_cache_read {
	my $path = shift;
	return undef unless length $path;
	open(my $fh, '<', $path) or return undef;
	local $/;
	my $raw = <$fh> // '';
	close $fh;
	my $doc = eval { JSON::PP->new->decode($raw) };
	return undef unless ref $doc eq 'HASH' && ref $doc->{fp} eq 'ARRAY';
	return undef unless ($doc->{at} || 0) > time - 6 * 30 * 24 * 3600;
	return $doc->{fp};
}

sub fingerprint_cache_write {
	my ($path, $fp) = @_;
	return unless length $path && ref $fp eq 'ARRAY' && @$fp;
	my ($dir) = $path =~ m{^(.*)/[^/]*$};
	eval { make_path($dir) } if length $dir && !-d $dir;
	my $tmp = $path . '.' . $$ . '.tmp';
	open(my $fh, '>', $tmp) or return;
	print {$fh} JSON::PP->new->encode({ at => time, fp => $fp });
	close $fh;
	rename($tmp, $path) or unlink($tmp);
	return;
}

sub fingerprint {
	my ($file, $limit, $fpcalc) = @_;
	my $cache = &fingerprint_cache_file($file, $limit);
	my $cached = &fingerprint_cache_read($cache);
	return $cached if $cached;
	my $fp = &fingerprint_raw($file, $limit, $fpcalc);
	&fingerprint_cache_write($cache, $fp) if $fp;
	return $fp;
}

sub fingerprint_raw {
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
	my ($a, $b, $opt) = @_;
	my $na = @$a;
	my $nb = @$b;
	my $mn = $na < $nb ? $na : $nb;
	my $hop = ($opt && $opt->{'fast'}) ? 120 : $HOP;
	my $shift = ($opt && $opt->{'fast'}) ? 8 : $SHIFT;
	my $kstep = ($opt && $opt->{'fast'}) ? 4 : 2;
	my $w = $W;
	$w = int($mn / 2) if $mn < $W + $hop;
	$w = 40 if $w < 40;
	return (0, $w, 0, 0, 0) if $w > $na || $w > $nb || $w < 20;

	my ($best, $bi, $bj, $bs) = (-1, 0, 0, 0);
	for (my $i = 0; $i + $w <= $na; $i += $hop) {
		for (my $j = 0; $j + $w <= $nb; $j += $hop) {
			for my $s (-$shift .. $shift) {
				my ($ok, $n) = (0, 0);
				for (my $k = 0; $k < $w; $k += $kstep) {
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

# A few episodes spread across the season stand in for the whole season. A
# normal intro repeats, so an anchor pair places almost every episode; the
# reference pass then fills the rest. A season whose anchors find too little
# falls back to every pair, so the fast path never loses a season it could
# have found.
sub anchor_indexes {
	my ($n, $k) = @_;
	$k = 4 unless defined $k && $k > 0;
	$k = $n if $k > $n;
	return (0 .. $n - 1) if $k >= $n;
	my (%seen, @out);
	for my $i (0 .. $k - 1) {
		my $idx = int($i * ($n - 1) / ($k - 1) + 0.5);
		push @out, $idx unless $seen{$idx}++;
	}
	return sort { $a <=> $b } @out;
}

# One unordered pair, scored with the same window/refine/run rules as before.
sub compare_pair {
	my ($episodes, $x, $y, $opt) = @_;
	my ($frac, $w, $bi, $bj, $bs) = best_window($episodes->[$x]{fp}, $episodes->[$y]{fp}, $opt);
	return undef if $frac <= 0;
	my $d = refine_offset($episodes->[$x]{fp}, $episodes->[$y]{fp}, $bi, $w, $bj + $bs - $bi);
	my $run = run_at($episodes->[$x]{fp}, $episodes->[$y]{fp}, $d, $bi, $bi + $w - 1);
	return undef unless $run;
	my ($cs) = strong_core($episodes->[$x]{fp}, $episodes->[$y]{fp}, $d, $run->{s}, $run->{e});
	my ($ts, $te) = trim_run($episodes->[$x]{fp}, $episodes->[$y]{fp}, $d, $cs, $run->{e});
	my $m = 0;
	for my $t ($ts .. $te) {
		$m++ if matches($episodes->[$x]{fp}[$t], $episodes->[$y]{fp}[$t + $d]);
	}
	my $span = $te - $ts + 1;
	my $secs = $span / $RATE;
	my $density = $span > 0 ? $m / $span : 0;
	return undef if $secs < $opt->{min} || $secs > $opt->{max} || $density < $DENSITY;
	return {
		x => $x, y => $y, d => $d,
		s => $ts, e => $te,
		m => $m, density => $density,
	};
}

# The one-window-per-episode union, the per-length repair and the reference
# fill, run once for the anchor pairs and again if the fallback adds the rest.
sub build_windows {
	my ($episodes, $pairs, $n, $opt) = @_;
	my @windows;
	for my $e (0 .. $n - 1) {
		my @runs;
		for my $p (@$pairs) {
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
		if (($hi - $lo + 1) / $RATE > $opt->{max}) {
			($lo, $hi, $conf) = ($best->{s}, $best->{e}, $best->{density});
		}
		my $secs = ($hi - $lo + 1) / $RATE;
		next if $secs < $opt->{min} || $secs > $opt->{max};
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
	repair_window_groups(\@windows, $opt);
	$reference_filled = apply_reference_pass($episodes, \@windows, $opt);
	# A fast anchor pair may stop at a point where two encodes diverge, leaving a
	# placed window shorter than the season's common form. The dominant form is a
	# real consensus; if it matches further, extend the short window. A genuine
	# short form (The Simpsons) has different audio after its cut, so the same
	# match cannot stretch it.
	refresh_short_windows($episodes, \@windows, $opt);
	repair_window_groups(\@windows, $opt);
	return \@windows;
}

sub detect {
	my ($episodes, $opt) = @_;
	$opt ||= \%opt;
	my $n = @$episodes;
	$opt->{'anchors'} = $n if $opt->{'full'};
	$opt->{'fast'} = 0 if $opt->{'full'};
	$opt->{'fast'} = ($n >= 8 ? 1 : 0) unless defined $opt->{'fast'};

	my @anchors = anchor_indexes($n, $opt->{'anchors'});
	my (%done, @queue);
	for my $x (@anchors) {
		for my $y (0 .. $n - 1) {
			next if $x == $y;
			my ($a, $b) = $x < $y ? ($x, $y) : ($y, $x);
			next if $done{"$a:$b"}++;
			push @queue, [$a, $b];
		}
	}

	my @pairs;
	my $pairs_total = scalar @queue;
	my $pair_done = 0;
	for my $pair (@queue) {
		$pair_done++;
		progress(
			phase => 'match', done => $pair_done, total => $pairs_total,
			label => 'Comparing episodes ' . ($pair->[0] + 1) . ' and ' . ($pair->[1] + 1),
		);
		my $p = compare_pair($episodes, $pair->[0], $pair->[1], $opt);
		push @pairs, $p if $p;
	}

	my $windows = build_windows($episodes, \@pairs, $n, $opt);
	my $detected = scalar grep { defined } @$windows;
	my $covered = $n > 0 ? $detected / $n : 0;

	# An atypical anchor (a pilot, a special, a different cut) can leave too
	# many episodes unplaced; the old exhaustive pass is the safety net.
	if ($opt->{'fallback'} && ($detected < 2 || $covered < $opt->{coverage})) {
		my @more;
		for my $x (0 .. $n - 1) {
			for my $y ($x + 1 .. $n - 1) {
				next if $done{"$x:$y"}++;
				push @more, [$x, $y];
			}
		}
		if (@more) {
			$pairs_total += scalar @more;
			for my $pair (@more) {
				$pair_done++;
				progress(
					phase => 'match', done => $pair_done, total => $pairs_total,
					label => 'Comparing episodes ' . ($pair->[0] + 1) . ' and ' . ($pair->[1] + 1),
				);
				my $p = compare_pair($episodes, $pair->[0], $pair->[1], $opt);
				push @pairs, $p if $p;
			}
			$windows = build_windows($episodes, \@pairs, $n, $opt);
			$detected = scalar grep { defined } @$windows;
			$covered = $n > 0 ? $detected / $n : 0;
		}
	}

	return () if $detected < 2 || $covered < $opt->{coverage};
	return @$windows;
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

# A fast anchor pair can stop where two encodes diverge, leaving a placed window
# shorter than the season's common form. The dominant form is a consensus; the
# direct pairs with its episodes are the fallback when the majority vote is too
# strict. A genuine short form (The Simpsons) has different audio after its cut,
# so neither match can stretch it.
sub refresh_short_windows {
	my ($episodes, $windows, $opt) = @_;
	my @groups = window_duration_groups($windows);
	return 0 unless @groups > 1;
	my ($dominant) = sort { scalar(@$b) <=> scalar(@$a) } @groups;
	return 0 unless $dominant && scalar(@$dominant) >= 2;
	my %in_dominant = map { $_ => 1 } @$dominant;
	my @indexes;
	for my $i (0 .. $#$windows) {
		push @indexes, $i if defined $windows->[$i] && $in_dominant{$windows->[$i]};
	}
	return 0 unless scalar @indexes >= 2;
	my $median = &median(map { $_->{'end'} - $_->{'start'} } @$dominant);
	my @short = grep {
		defined $windows->[$_]
			&& !$in_dominant{$windows->[$_]}
			&& ($windows->[$_]{'end'} - $windows->[$_]{'start'}) < $median - 10
	} 0 .. $#$windows;
	return 0 unless @short;
	my $changed = 0;

	my $consensus = consensus_frames($episodes, \@indexes, $windows, $opt);
	if ($consensus && @$consensus) {
		for my $i (@short) {
			my $w = $windows->[$i];
			next unless defined $w;
			my $len = $w->{'end'} - $w->{'start'};
			my $win = match_reference($episodes->[$i]{'fp'}, $consensus, $opt);
			next unless $win;
			next unless ($win->{'end'} - $win->{'start'}) > $len + 2;
			next unless $win->{'confidence'} >= ($w->{'confidence'} - 0.05);
			$windows->[$i] = $win;
			$changed++;
		}
	}

	# The majority vote can be too strict for an encode that differs after the
	# short cut. A direct pair with a dominant episode is the second chance; a
	# real short form still has no longer matching audio to find.
	my $done = 0;
	for my $i (@short) {
		$done++;
		progress(phase => 'reference', done => $done, total => scalar(@short), label => basename($episodes->[$i]{'file'}));
		my $w = $windows->[$i];
		next unless defined $w;
		next if $in_dominant{$w};
		my $len = $w->{'end'} - $w->{'start'};
		next unless $len < $median - 10;
		my $best = $w;
		my $best_len = $len;
		for my $j (@indexes) {
			next if $i == $j;
			my $p = compare_pair($episodes, $i, $j, $opt);
			next unless $p;
			my $plen = ($p->{'e'} - $p->{'s'} + 1) / $RATE;
			next unless $plen > $best_len + 2;
			next unless $p->{'density'} >= (($best->{'confidence'} // 0) - 0.05);
			$best = {
				start      => $p->{'s'} / $RATE,
				end        => ($p->{'e'} + 1) / $RATE,
				confidence => $p->{'density'},
			};
			$best_len = $plen;
		}
		if ($best != $w) {
			$windows->[$i] = $best;
			$changed++;
		}
	}
	return $changed;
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
			# --max is the longest window, not an absolute second: a start past
			# --max (a late cold open) must not cap the end before the start.
			my $cap = $w->{'start'} + ($opt->{'max'} || 120);
			$end = $cap if $end > $cap;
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
	my ($frac, $w, $bi, $bj, $bs) = best_window($ep_fp, $consensus, $opt);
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
	my $min = $opt->{'min'} || $MIN;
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
