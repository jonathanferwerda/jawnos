#!/usr/bin/perl
#
# credits_detect.pl - find the end-credits window of a video.
#
# End credits are text over picture at the end of a movie or an episode. The
# detector samples the tail of each file, reads the frame with tesseract, and
# finds the longest sustained run of text-heavy frames. The densest frames in
# the tail set the bar, so a busy final scene (a newspaper, a sign) does not
# raise it high enough to hide the credits, and a movie in a library root has
# no season peer to compare. A scene cut near the first strong frame snaps the
# start to the cut, so the button appears at the cut rather than at a sample
# boundary.
#
# The window is written by the caller to the same per-file settings as an
# intro, under the file's content digest, so another machine holding the same
# bytes finds it without scanning again.
#
#   perl scripts/credits_detect.pl --json --progress [--file FILE] DIR
#
# STDOUT carries one JSON report. STDERR carries one JSON progress object per
# line when --progress is given. This file is standalone (core Perl only; it
# runs ffmpeg and tesseract) and is meant to be called by the Music server.

use strict;
use warnings;

use File::Basename qw(basename);
use File::Find ();
use File::Temp qw(tempdir);
use Getopt::Long qw(GetOptionsFromArray);
use IPC::Open3 qw(open3);
use JSON::PP ();
use POSIX ();
use Symbol qw(gensym);

# CLI text is arbitrary Unicode; the layer encodes character strings on the way out.
binmode(STDOUT, ':encoding(UTF-8)');
binmode(STDERR, ':encoding(UTF-8)');

my @EXTS = qw(mp4 mkv webm m4v avi mov mpg mpeg ts);

my %opt = (
	json       => 0,
	progress   => 0,
	file       => '',
	step       => 0,
	tail       => 0,
	min        => 20,
	max        => 1800,
	min_lines  => 2,
	strong     => 0.5,
	snap       => 1,
	workers    => 4,
);

# The test suite loads this file with CREDITS_DETECT_LIB=1 to exercise the pure
# helpers without parsing a command line or reading a file.
return 1 if $ENV{CREDITS_DETECT_LIB};

my @args = @ARGV;
my $parsed = GetOptionsFromArray(
	\@args, \%opt,
	'json', 'progress', 'file=s', 'step=i', 'tail=i', 'min=i', 'max=i',
	'min-lines=i', 'strong=f', 'snap!', 'workers=i',
);
usage_error('bad options') unless $parsed;
usage_error('no file or directory given') unless @args || length $opt{file};
usage_error('--step must be positive') unless $opt{step} >= 0;
usage_error('--tail must be positive') unless $opt{tail} >= 0;
usage_error('--min must be positive') unless $opt{min} > 0;
usage_error('--max must be at least --min') unless $opt{max} >= $opt{min};
usage_error('--min-lines must be at least 1') unless $opt{min_lines} >= 1;
usage_error('--strong must be greater than 0 and at most 1')
	unless $opt{strong} > 0 && $opt{strong} <= 1;
usage_error('--workers must be a positive number')
	unless $opt{workers} > 0;

if ($opt{progress}) {
	my $old = select(STDERR);
	$| = 1;
	select($old);
}

my $folder = $args[0] // '';
if (length $opt{file}) {
	usage_error('the file is not here') unless -f $opt{file};
}
else {
	usage_error('the folder is not here') unless length $folder && -d $folder;
}

my @files = collect(\%opt, $folder);
my $scanned = scalar @files;

if ($^O eq 'MSWin32' || !has_cmd('sh')) {
	emit({ ok => 1, scanned => $scanned, episodes => [], skipped => 'credits detection needs a Unix shell' });
}
if (!has_cmd('ffmpeg') || !has_cmd('ffprobe') || !has_cmd('tesseract')) {
	emit({ ok => 1, scanned => $scanned, episodes => [], skipped => 'ffmpeg, ffprobe and tesseract are needed to read the credits' });
}

my @found;
my $done = 0;
my $workers = $opt{workers};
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
		my $label = basename($file);
		# The batch runs side by side, so each file's own share is reported
		# from its place in the batch; the parent's completed count still fills
		# the "done of total" text.
		my $rank = $j - $i;
		# Each file reports its own read fraction as a percent, so a one-file
		# run (a movie in a library root, or the playing file's priority pass)
		# moves the bar within the file instead of standing at zero until the
		# pass ends. The children inherit this tick and write the same lines.
		my $tick = sub {
			progress(
				phase => 'credits', done => $done, total => $scanned, label => $label,
				percent => credits_percent($done + $rank, $scanned, $_[0]),
			);
		};
		$tick->(0);
		my $out = $tmpdir . '/' . $j . '.json';
		my $pid;
		if ($workers > 1) {
			$pid = fork();
			if (defined $pid && $pid == 0) {
				my $window = detect_file($file, \%opt, $tick);
				if (open(my $fh, '>:encoding(UTF-8)', $out)) {
					print {$fh} JSON::PP->new->canonical->encode({ window => $window });
					close $fh;
				}
				POSIX::_exit(0);
			}
		}
		unless (defined $pid) {
			my $window = detect_file($file, \%opt, $tick);
			if (open(my $fh, '>:encoding(UTF-8)', $out)) {
				print {$fh} JSON::PP->new->canonical->encode({ window => $window });
				close $fh;
			}
			$pid = 0;
		}
		push @jobs, { pid => $pid, out => $out, idx => $j };
	}
	for my $job (@jobs) {
		waitpid($job->{pid}, 0) if $job->{pid};
		my $window;
		if (open(my $fh, '<', $job->{out})) {
			local $/;
			my $raw = <$fh> // '';
			close $fh;
			my $doc = eval { JSON::PP->new->decode($raw) };
			$window = $doc->{window} if ref $doc eq 'HASH' && ref $doc->{window} eq 'HASH';
		}
		$results[$job->{idx}] = $window if $window;
		$done++;
		progress(phase => 'credits', done => $done, total => $scanned, label => '',
			percent => credits_percent($done, $scanned, 0));
	}
}
@found = grep { defined } @results;
progress(phase => 'credits', done => $scanned, total => $scanned, label => '',
	percent => credits_percent($scanned, $scanned, 0));

my @out = map {
	{
		file       => $_->{file},
		start      => num2($_->{start}),
		end        => num2($_->{end}),
		confidence => num2($_->{confidence}),
	}
} @found;
emit({ ok => 1, scanned => $scanned, episodes => \@out, skipped => '' });

# --- helpers ----------------------------------------------------------------

sub usage_error {
	my $msg = shift;
	emit({ ok => 0, error => $msg }, 2);
}

sub emit {
	my ($hash, $code) = @_;
	print JSON::PP->new->canonical->encode($hash), "\n";
	exit($code // 0);
}

sub progress {
	return unless $opt{progress};
	my %p = @_;
	print STDERR JSON::PP->new->canonical->encode(\%p), "\n";
}

sub num2 { return 0 + sprintf '%.2f', $_[0] }

# The share of the season's bar a file has earned: the files already finished
# plus this file's own read fraction. A one-file run moves from 0 to 100 within
# that file instead of standing still until the whole pass ends.
sub credits_percent {
	my ($done, $scanned, $fraction) = @_;
	return 0 unless $scanned > 0;
	$fraction = 0 unless defined $fraction && $fraction > 0;
	$fraction = 1 if $fraction > 1;
	return num2((($done + $fraction) / $scanned) * 100);
}

sub has_cmd {
	my $name = shift;
	for my $dir (split /:/, $ENV{PATH} // '') {
		next unless length $dir;
		return 1 if -x "$dir/$name";
	}
	return 0;
}

sub shell_quote {
	my $text = defined $_[0] ? $_[0] : '';
	$text =~ s/'/'\\''/g;
	return "'$text'";
}

sub collect {
	my ($opt, $folder) = @_;
	my @args = length $opt->{file} ? ($opt->{file}) : ($folder);
	my %ext = map { $_ => 1 } @EXTS;
	my @found;
	my %seen;
	for my $arg (@args) {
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
		}
		elsif (-f $arg) {
			next if $arg =~ /\.enc$/i;
			push @found, $arg unless $seen{$arg}++;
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

sub capture_shell {
	my $cmd = shift;
	return capture('sh', '-c', $cmd);
}

sub duration {
	my $file = shift;
	my ($rc, $out) = capture(
		'ffprobe', '-v', 'error', '-show_entries', 'format=duration',
		'-of', 'default=nw=1:nk=1', $file,
	);
	return 0 if $rc != 0;
	$out =~ s/\s+//g;
	return ($out =~ /^\d+(?:\.\d+)?$/ && $out > 0) ? 0 + $out : 0;
}

# The text score of one OCR answer: the letters a viewer would read, and the
# number of non-empty lines. Both count; a single long line can be a sign, while
# credits have several lines of names.
sub credits_text_score {
	my ($text) = @_;
	$text = '' unless defined $text;
	my @lines = grep { /\S/ } split /\n/, $text;
	my $letters = () = $text =~ /[A-Za-z]/g;
	return { letters => $letters, lines => scalar @lines };
}

sub credits_median {
	my @values = sort { $a <=> $b } grep { defined && /^\d+(?:\.\d+)?$/ } @_;
	return 0 unless @values;
	my $mid = int(@values / 2);
	return @values % 2 ? $values[$mid] : ($values[$mid - 1] + $values[$mid]) / 2;
}

# The best sustained text run in the sampled tail. The bar comes from the
# densest frames in this file, so a low-resolution episode and a 1080p movie
# are read on their own scale; the false text of a final scene is below half of
# the credits' density and does not start the run. Two consecutive quiet
# samples are allowed inside a run (a cut between credit cards); a third ends
# it. The longest run wins, so a post-credits title card does not replace the
# credits themselves.
sub credits_find_run {
	my ($samples, $opt) = @_;
	$opt ||= {};
	return undef unless ref $samples eq 'ARRAY' && @$samples >= 2;
	my $min_lines = $opt->{min_lines} // 2;
	my $min = $opt->{min} // 20;
	my $max = $opt->{max} // 1800;
	my $step = $opt->{step} || 10;
	my @letters = map { ($_->{letters} // 0) + 0 } @$samples;
	my @desc = sort { $b <=> $a } @letters;
	my @top = @desc[0 .. ($#desc < 2 ? $#desc : 2)];
	my $reference = credits_median(@top);
	my $strong = int($reference * ($opt->{strong} // 0.5));
	$strong = 25 if $strong < 25;
	my @hit = map {
		(($letters[$_] >= $strong) && (($samples->[$_]{lines} // 0) >= $min_lines)) ? 1 : 0
	} 0 .. $#$samples;

	my @runs;
	my ($start, $end, $hits, $miss) = (undef, undef, 0, 0);
	for my $i (0 .. $#$samples) {
		if ($hit[$i]) {
			$start = $i unless defined $start;
			$end = $i;
			$hits++;
			$miss = 0;
		}
		elsif (defined $start) {
			if (++$miss > 2) {
				push @runs, { s => $start, e => $end, hits => $hits } if $hits >= 2;
				($start, $end, $hits, $miss) = (undef, undef, 0, 0);
			}
		}
	}
	push @runs, { s => $start, e => $end, hits => $hits } if defined $start && $hits >= 2;

	my ($best, $best_score);
	for my $run (@runs) {
		my $lo = $samples->[$run->{s}]{t} + 0;
		my $hi = $samples->[$run->{e}]{t} + $step;
		my $span = $hi - $lo;
		next if $span < $min || $span > $max;
		my $score = $run->{hits} * 2 + $span / $step;
		if (!defined $best_score || $score > $best_score) {
			$best = { %$run, start => $lo, end => $hi, span => $span };
			$best_score = $score;
		}
	}
	return undef unless $best;
	return {
		start      => $best->{start},
		end        => $best->{end},
		confidence => $best->{hits} / (($best->{e} - $best->{s}) + 1),
		strong     => $strong,
		reference  => $reference,
		# The run that won reaches the final sampled frame: the credits themselves
		# run to the end of the file, not a scene after them.
		ends_at_file => ($best->{e} == $#$samples ? 1 : 0),
	};
}

# The frame at one second, read by tesseract. A 1280-wide copy makes a 480p
# episode and a 4K movie the same size to the OCR engine without asking it to
# read a full-size frame.
sub ocr_frame {
	my ($file, $time) = @_;
	my $nice = has_cmd('nice') ? 'nice -n 19 ' : '';
	my $cmd = sprintf(
		'%sffmpeg -v error -ss %s -i %s -frames:v 1 -vf scale=1280:-2 '
			. '-f image2pipe -vcodec png - 2>/dev/null | %stesseract - stdout --psm 6 2>/dev/null',
		$nice, num2($time), shell_quote($file), $nice
	);
	my ($rc, $out) = capture_shell($cmd);
	return { letters => 0, lines => 0 } if $rc != 0;
	return credits_text_score($out);
}

# Scene cuts in a short slice, absolute seconds. A credits sequence usually
# begins on a cut; snapping the sampled start to it moves the button off the
# last seconds of the final scene. A failed read is not a failure of the scan.
sub scene_times {
	my ($file, $from, $length) = @_;
	return () unless $length > 0;
	my $cmd = sprintf(
		'ffmpeg -v info -nostdin -ss %s -t %s -i %s '
			. '-vf "select=\'gt(scene,0.3)\',metadata=print" -an -f null - 2>&1',
		num2($from), num2($length), shell_quote($file)
	);
	my ($rc, $out) = capture_shell($cmd);
	return () if $rc != 0 && !length $out;
	my @times;
	while ($out =~ /pts_time:([0-9]+(?:\.[0-9]+)?)/g) {
		push @times, $from + $1;
	}
	my %seen;
	return grep { !$seen{int($_ * 100)}++ } @times;
}

sub detect_file {
	my ($file, $opt, $tick) = @_;
	my $duration = duration($file);
	return undef unless $duration > 60;

	my $tail = $opt->{tail} > 0 ? $opt->{tail} : int($duration * 0.25);
	$tail = 600 if $tail < 600;
	$tail = 1800 if $tail > 1800;
	$tail = $duration if $tail > $duration;
	my $step = $opt->{step} > 0 ? $opt->{step} : int($tail / 60);
	$step = 10 if $step < 10;
	$step = 15 if $step > 15;
	my $from = $duration - $tail;
	$from = 0 if $from < 0;
	# How many samples this file will read, so the tick can report the file's
	# own share instead of the season's completed-file count.
	my $sample_total = 0;
	for (my $t = $duration - 2; $t >= $from; $t -= $step) { $sample_total++ }

	# Read backwards from the end: production and network logos sit after the
	# credits and carry little or no text, so the first sustained text run going
	# backwards is the credits. Once that run ends (three quiet samples) the scan
	# stops, leaving the rest of the tail unread. A film with no credits reads the
	# whole tail, exactly as the forward pass did.
	my @samples;
	my $sample_done = 0;
	my $text_seen = 0;
	my $miss = 0;
	my $min_lines = $opt->{min_lines} // 2;
	for (my $t = $duration - 2; $t >= $from; $t -= $step) {
		my $score = ocr_frame($file, $t);
		unshift @samples, { t => $t, %$score };
		$sample_done++;
		$tick->($sample_total > 0 ? $sample_done / $sample_total : 0)
			if $tick && $sample_done % 10 == 0;
		if (($score->{letters} // 0) >= 25 && ($score->{lines} // 0) >= $min_lines) {
			$text_seen = 1;
			$miss = 0;
		}
		elsif ($text_seen) {
			last if ++$miss > 2;
		}
	}
	return undef unless @samples;

	my $run = credits_find_run(\@samples, { %$opt, step => $step });
	return undef unless $run;

	# The run's end is the first quiet sample after the credits, which can
	# already be inside a post-credits scene. A run whose final sampled frame
	# still carries text is the credits to the end of the file; a quiet final
	# frame is a scene, a studio logo or a bonus after them, so the window stops
	# at the last credit frame and never swallows that tail. Read the one-step
	# gap at 2 s to find that last frame.
	if ($run->{ends_at_file}) {
		$run->{end} = $duration;
	}
	else {
		my $fine_strong = $run->{strong} // 25;
		$fine_strong = 25 if $fine_strong < 25;
		my $fine_from = $run->{end} - $step + 1;
		$fine_from = 0 if $fine_from < 0;
		my $fine_to = $run->{end};
		$fine_to = $duration - 1 if $fine_to > $duration - 1;
		my $fine_step = $step >= 10 ? 2 : 1;
		my $fine_end;
		for (my $t = $fine_from; $t <= $fine_to; $t += $fine_step) {
			my $score = ocr_frame($file, $t);
			if ($score->{letters} >= $fine_strong && $score->{lines} >= $min_lines) { $fine_end = $t; }
		}
		$run->{end} = defined $fine_end ? $fine_end + 1 : $fine_from;
		$run->{end} = $duration if $run->{end} > $duration;
	}

	# A cut is cheaper and usually more exact than another OCR pass: snap the
	# sampled start to the cut when the slice has one. Only when there is no cut
	# do we read the one-step window at 2 s for the first credit frame.
	my $snapped = 0;
	if ($opt->{snap}) {
		my $scene_from = $run->{start} - 20;
		$scene_from = 0 if $scene_from < 0;
		my @cuts = scene_times($file, $scene_from, 30);
		my $cut;
		for my $t (@cuts) {
			$cut = $t if $t >= $run->{start} - 15 && $t <= $run->{start} + 2;
		}
		if (defined $cut && $cut < $run->{start}) {
			$run->{start} = $cut;
			$snapped = 1;
		}
	}
	if (!$snapped) {
		my $fine_strong = int($run->{reference} * 0.25);
		$fine_strong = 20 if $fine_strong < 20;
		my $fine_from = $run->{start} - $step;
		$fine_from = $from if $fine_from < $from;
		$fine_from = 0 if $fine_from < 0;
		my $fine_to = $run->{start} + $step;
		$fine_to = $duration - 1 if $fine_to > $duration - 1;
		my $fine_step = $step >= 10 ? 2 : 1;
		my $fine_start;
		for (my $t = $fine_from; $t <= $fine_to; $t += $fine_step) {
			my $score = ocr_frame($file, $t);
			if ($score->{letters} >= $fine_strong && $score->{lines} >= $min_lines) {
				$fine_start = $t;
				last;
			}
		}
		$run->{start} = $fine_start if defined $fine_start && $fine_start < $run->{start};
	}
	$run->{start} = 0 if $run->{start} < 0;
	return undef unless $run->{end} - $run->{start} >= ($opt->{min} // 20);
	return {
		file       => $file,
		start      => $run->{start},
		end        => $run->{end},
		confidence => $run->{confidence},
	};
}
