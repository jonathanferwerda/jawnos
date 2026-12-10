package subs;

# Chapters for a Music video, found from its subtitles. A file may carry its
# own chapter marks; this fills the gap for one that does not. The WebVTT
# sidecar (or the first text subtitle stream, extracted beside the file) gives
# the dialogue; a long quiet between two lines marks a possible scene turn, and
# a short look at the picture around that candidate (a fade to black) picks the
# cut when there is one. Each chapter is named after the first real line spoken
# in it. The windows are stored under the same portable per-file keys as an
# intro, so a copy on another machine or an archive finds them without scanning
# again.
#
# The pass is folded into the intro/credits scan (Intro.pm calls it), and a
# `chapter_detect` setting turns it off. It never transcribes: a file with no
# text subtitle stream and no sidecar is skipped, so the expensive whisper path
# stays the person's own choice.

use strict;
use warnings;
use feature 'signatures';

use File::Basename qw(basename dirname);
use IPC::Open3 qw(open3);
use JSON::PP ();
use Symbol qw(gensym);

# Aim for a chapter every five minutes, never cut one shorter than two, and
# treat a quiet this long between lines as a possible scene turn. A file under
# four minutes is a clip, not something to chapter.
our $music_chapters_target = 300;
our $music_chapters_min    = 120;
our $music_chapters_gap    = 8;
our $music_chapters_short  = 240;
our $music_chapters_max    = 60;

# A boundary at a fade to black is a real scene cut; a quiet line only says no
# one spoke. The look decodes only a short window around each candidate, never
# the file, so a season pays a few seconds per chapter rather than minutes.
our $music_chapters_dark_window = 5;    # seconds either side of the candidate
our $music_chapters_dark_bound  = 6;    # seconds the window's decode may take
our $music_chapters_dark_amount = 95;   # percent of the frame that must be dark
our $music_chapters_dark_level  = 32;   # luma below which a pixel is dark
our $music_chapters_dark_scans  = 12;   # windows looked at per file, at most

# The switch in the Detection section. The library machine reads it when the
# scan runs; `off` is the only value that turns the pass off.
sub music_chapters_enabled() {
	my $raw = eval { &subs::setting_grabber({ app => 'music', setting => 'chapter_detect' }) };
	return 0 if defined $raw && !ref $raw && $raw eq 'off';
	return 1;
}

# The containers the chapter pass reads. Mirrors the intro detector's list; a
# file that is not one of these never triggers a chapter run.
sub music_chapters_video_file($file) {
	return 0 unless defined $file && length $file && !ref $file;
	my $name = $file;
	$name =~ s/\.enc$//i;
	return $name =~ /\.(?:mp4|mkv|webm|m4v|avi|mov|mpg|mpeg|ts|m2ts|mts|3gp|3g2|ogv|flv|asf|qt|m2v|vob)$/i ? 1 : 0;
}

# The word a chapter without a line gets. It is translated through the ordinary
# helper when the tree has one; a unit test that loads only this file still gets
# a readable label.
sub music_chapters_label($index) {
	my $word = 'Chapter';
	my $translated = eval { &subs::ui('Chapter') };
	$word = $translated if defined $translated && !ref $translated && length $translated;
	return $word . ' ' . ($index + 1);
}

# A stored list is JSON: [ [start, end, title], ... ]. The client wants the
# probe's chapter shape (start_time/end_time/tags.title), so decode expands it
# here once and every reader sees the same thing.
sub music_chapters_decode($raw) {
	return [] unless defined $raw && !ref $raw && length $raw;
	my $doc = eval { JSON::PP->new->decode($raw) };
	return [] unless ref $doc eq 'ARRAY';
	my @out;
	for my $row ( @{$doc} ) {
		my ($start, $end, $title);
		if (ref $row eq 'ARRAY') {
			($start, $end, $title) = @{$row};
		}
		elsif (ref $row eq 'HASH') {
			$start = exists $row->{'start'} ? $row->{'start'} : $row->{'start_time'};
			$end   = exists $row->{'end'} ? $row->{'end'} : $row->{'end_time'};
			$title = $row->{'title'};
			$title = $row->{'tags'}->{'title'} if !defined $title && ref $row->{'tags'} eq 'HASH';
		}
		next unless defined $start && defined $end;
		next unless $start =~ /^\d+(?:\.\d+)?$/ && $end =~ /^\d+(?:\.\d+)?$/;
		$start += 0;
		$end += 0;
		next unless $end > $start + 5;
		$title = '' unless defined $title && !ref $title;
		$title =~ s/\s+/ /g;
		$title =~ s/^\s+|\s+$//g;
		$title = substr($title, 0, 120);
		$title = &music_chapters_label(scalar @out) unless length $title;
		push @out, {
			start_time => $start,
			end_time   => $end,
			id         => 'subtitle_' . scalar(@out),
			source     => 'subtitle',
			tags       => { title => $title },
		};
		last if scalar @out >= $music_chapters_max;
	}
	return \@out;
}

sub music_chapters_encode($list) {
	my @rows;
	for my $chapter ( ref $list eq 'ARRAY' ? @{$list} : () ) {
		next unless ref $chapter eq 'HASH';
		my $start = exists $chapter->{'start'} ? $chapter->{'start'} : $chapter->{'start_time'};
		my $end   = exists $chapter->{'end'} ? $chapter->{'end'} : $chapter->{'end_time'};
		next unless defined $start && defined $end;
		next unless $start =~ /^\d+(?:\.\d+)?$/ && $end =~ /^\d+(?:\.\d+)?$/;
		$start += 0;
		$end += 0;
		next unless $end > $start + 5;
		my $title = $chapter->{'title'};
		$title = $chapter->{'tags'}->{'title'} if !defined $title && ref $chapter->{'tags'} eq 'HASH';
		$title = '' unless defined $title && !ref $title;
		$title =~ s/\s+/ /g;
		$title =~ s/^\s+|\s+$//g;
		push @rows, [ $start, $end, substr($title, 0, 120) ];
		last if @rows >= $music_chapters_max;
	}
	return '' unless @rows;
	my $json = JSON::PP->new->canonical->encode(\@rows);
	# The settings store is bytes; a title the parser read as characters must not
	# reach SQLite as wide characters.
	utf8::encode($json) if utf8::is_utf8($json);
	return $json;
}

# The first stored list under any of this file's portable keys, plus whether the
# file has been read at all. A list written on another machine (or for an archive
# copy) is found by its content digest or its archive place, exactly as a window
# or a mark is. An empty stored list is the "read, no chapters" marker, so the
# state carries `scanned` separately from the list.
sub music_chapters_state($f, $deep = 1) {
	my $state = { chapters => [], scanned => 0 };
	return $state unless ref $f eq 'HASH';
	$deep = 1 unless defined $deep;
	for my $key ( @{ &music_media_keys($f, $deep) } ) {
		my $raw = &setting_grabber({ app => 'music_chapters', setting => $key });
		next unless defined $raw && !ref $raw && length $raw;
		$state->{'scanned'} = 1;
		next if scalar @{ $state->{'chapters'} };
		my $list = &music_chapters_decode($raw);
		$state->{'chapters'} = $list if scalar @{$list};
	}
	return $state;
}

sub music_chapters_get($f, $deep = 1) {
	return ( &music_chapters_state($f, $deep) )->{'chapters'};
}

sub music_chapters_scanned($f, $deep = 1) {
	return ( &music_chapters_state($f, $deep) )->{'scanned'} ? 1 : 0;
}

# File the list under every identity this file has, so a copy at another path
# (or on another machine) finds it. A write that changes nothing is skipped.
sub music_chapters_set($f, $list) {
	my $value = &music_chapters_encode($list);
	# An empty list is still a fact: the file was read and has no chapters. The
	# marker stops the next playback from asking for a pass that cannot improve.
	$value = '[]' unless length $value;
	my @keys = @{ &music_media_keys($f) };
	return [] unless @keys;
	for my $key (@keys) {
		my $old = &setting_grabber({ app => 'music_chapters', setting => $key });
		next if defined $old && !ref $old && $old eq $value;
		&setting_setter({ app => 'music_chapters', setting => $key, value => $value });
	}
	return &music_chapters_decode($value);
}

# Parse the cleaned WebVTT into cues the detector can read. The subtitle domain
# already drops annotations and splits run-on sentences; this only lifts the
# timing and the words.
sub music_chapters_vtt_cues($vtt) {
	return [] unless defined $vtt && length $vtt;
	my @cues;
	my @block;
	my $flush = sub {
		my @lines = @block;
		@block = ();
		return unless @lines;
		my $at = -1;
		for my $i (0 .. $#lines) {
			if ($lines[$i] =~ /-->/) { $at = $i; last; }
		}
		return if $at < 0;
		my ($left, $right) = split /\s*-->\s*/, $lines[$at], 2;
		return unless defined $right;
		my ($start_token) = $left =~ /(\d{1,2}:\d{2}(?::\d{2})?[.,]\d{1,3})/;
		my ($end_token) = $right =~ /(\d{1,2}:\d{2}(?::\d{2})?[.,]\d{1,3})/;
		return unless defined $start_token && defined $end_token;
		my $start = &music_subtitle_vtt_seconds($start_token);
		my $end = &music_subtitle_vtt_seconds($end_token);
		return unless defined $start && defined $end && $end > $start;
		my @body;
		for my $i ( $at + 1 .. $#lines ) {
			my $line = $lines[$i];
			$line =~ s/^\s+//;
			$line =~ s/\s+$//;
			$line =~ s/^>+\s*//;
			push @body, $line if length $line;
		}
		return unless @body;
		my $text = join(' ', @body);
		$text =~ s/\s+/ /g;
		$text =~ s/^\s+|\s+$//g;
		return unless length $text;
		push @cues, { start => $start, end => $end, text => $text };
	};
	for my $line (split /\r?\n/, $vtt) {
		if ($line =~ /^\s*$/) { $flush->(); next; }
		push @block, $line;
	}
	$flush->();
	return \@cues;
}

# The cues for one file. A sidecar the subtitle feature already wrote is read
# as it is; a container that carries a text subtitle stream is extracted beside
# the file (the same sidecar the player would use). No text stream and no
# sidecar means nothing to read, and this returns empty rather than transcribing.
sub music_chapters_cues($file) {
	return [] unless defined $file && length $file && -f $file;
	unless (&music_subtitle_ready($file)) {
		my $extracted = eval { &music_subtitle_extract($file) };
		return [] unless $extracted;
	}
	my $side = &music_subtitle_sidecar($file);
	my $raw = '';
	if (open(my $fh, '<', $side)) {
		local $/;
		$raw = <$fh> // '';
		close($fh);
	}
	return [] unless length $raw;
	my $clean = &music_subtitle_clean_vtt($raw, dirname($file));
	return &music_chapters_vtt_cues($clean);
}

# One probe answers what the detector needs before it reads a line: the length
# (so the last chapter can end at the file's end) and whether the file already
# carries its own chapters (so a human-authored set is never shadowed).
sub music_chapters_probe($file) {
	my %out = (duration => 0, embedded => 0);
	return \%out unless defined $file && length $file;
	my $err = gensym;
	my ($in, $out, $pid);
	my $opened = eval {
		$pid = open3($in, $out, $err, 'ffprobe',
			'-v', 'error',
			'-show_chapters',
			'-show_entries', 'format=duration',
			'-of', 'json',
			$file,
		);
		1;
	};
	return \%out unless $opened && $pid;
	close $in;
	my $json = do { local $/; <$out> // '' };
	close $out;
	close $err;
	waitpid($pid, 0);
	return \%out unless ($? >> 8) == 0 && length $json;
	my $data = eval { JSON::PP->new->decode($json) };
	return \%out unless ref $data eq 'HASH';
	if (ref $data->{'chapters'} eq 'ARRAY') {
		$out{'embedded'} = scalar @{ $data->{'chapters'} };
	}
	my $duration = ref $data->{'format'} eq 'HASH' ? $data->{'format'}->{'duration'} : undef;
	$out{'duration'} = 0 + $duration if defined $duration && $duration =~ /^\d+(?:\.\d+)?$/;
	return \%out;
}

# Find a chapter's first real line. The earliest line with at least three words
# reads as a title better than an interjection ("Oh."), and a chapter whose
# opening is only short lines takes its longest. The line is cut to a label
# length, never mid-word.
sub music_chapters_clean_line($text) {
	$text = '' unless defined $text && !ref $text;
	$text =~ s/^\s*[-–—]\s*//;
	$text =~ s/^["“'‘]+//;
	$text =~ s/\s+/ /g;
	$text =~ s/^\s+|\s+$//g;
	$text =~ s/\A(.{1,80}?)[.!?](?:\s|\z).*/$1/;
	return '' unless length $text;
	my $raw = $text;
	$text = substr($text, 0, 60);
	$text =~ s/\s+\S*$// if length($raw) > 60;
	$text =~ s/\s+$//;
	return $text;
}

sub music_chapters_first_line($cues, $start, $stop) {
	my @lines;
	for my $cue ( @{$cues} ) {
		next unless ref $cue eq 'HASH';
		my $at = $cue->{'start'};
		next unless defined $at;
		next if $at < $start - 0.001;
		last if $at >= $stop;
		my $line = &music_chapters_clean_line($cue->{'text'});
		push @lines, $line if length $line;
		last if scalar @lines >= 12;
	}
	return '' unless @lines;
	for my $line (@lines) {
		my $words = () = $line =~ /\S+/g;
		return $line if $words >= 3;
	}
	my ($best) = sort { length($b) <=> length($a) } @lines;
	return defined $best ? $best : '';
}

# The black runs in one blackframe log, as { start, end } pairs. With -copyts
# ffmpeg prints the file's own time; a run is frames no more than a fifth of a
# second apart. Pure, so the parser is tested without a decoder.
sub music_chapters_black_runs($log) {
	my @stamps;
	for my $line (split /\n/, (defined $log ? $log : '')) {
		next unless $line =~ /blackframe/i;
		next unless $line =~ /\bt:(\d+(?:\.\d+)?)/;
		push @stamps, 0 + $1;
	}
	my @runs;
	for my $t (sort { $a <=> $b } @stamps) {
		if (@runs && $t - $runs[-1]->{'end'} <= 0.2) { $runs[-1]->{'end'} = $t; }
		else { push @runs, { start => $t, end => $t }; }
	}
	return \@runs;
}

# The black run nearest a candidate boundary, or undef when none is inside the
# window. The window is in seconds either side of the candidate.
sub music_chapters_nearest_black($runs, $at, $window = undef) {
	return undef unless ref $runs eq 'ARRAY' && defined $at;
	my ($best, $dist);
	for my $run ( @{$runs} ) {
		next unless ref $run eq 'HASH' && defined $run->{'start'} && defined $run->{'end'};
		my $d = ($at < $run->{'start'}) ? $run->{'start'} - $at
			: ($at > $run->{'end'}) ? $at - $run->{'end'} : 0;
		if (!defined $dist || $d < $dist) { $dist = $d; $best = $run; }
	}
	return undef unless $best;
	return undef if defined $window && $dist > $window;
	return $best;
}

# Can this machine look at the picture? The look needs ffmpeg and the timeout
# wrapper the rest of the pass uses; without them the quiet-line cuts stand,
# rather than paying a failed process per boundary.
our $music_chapters_dark_tools;
sub music_chapters_dark_tools() {
	return $music_chapters_dark_tools if defined $music_chapters_dark_tools;
	my (%found);
	for my $dir (split /:/, $ENV{'PATH'} // '') {
		next unless length $dir;
		$found{'ffmpeg'} = 1 if -x "$dir/ffmpeg";
		$found{'timeout'} = 1 if -x "$dir/timeout";
	}
	$music_chapters_dark_tools = ($found{'ffmpeg'} && $found{'timeout'}) ? 1 : 0;
	return $music_chapters_dark_tools;
}

# The nearest fade to black around a candidate boundary, in the file's own
# seconds, or undef when the short window has none. Only the window is decoded,
# on one thread, so a season's pass stays cheap.
sub music_chapters_dark_cut($file, $at, $duration = 0) {
	return undef unless defined $file && length $file && -f $file;
	return undef unless defined $at && $at =~ /^\d+(?:\.\d+)?$/;
	$at += 0;
	my $half = $music_chapters_dark_window;
	my $start = $at - $half;
	$start = 0 if $start < 0;
	my $span = $half * 2;
	if ($duration > 0 && $start + $span > $duration) { $span = $duration - $start; }
	return undef if $span < 1;
	my $err = gensym;
	my ($in, $out, $pid);
	my $opened = eval {
		$pid = open3($in, $out, $err, 'timeout', $music_chapters_dark_bound,
			'ffmpeg', '-nostdin', '-hide_banner', '-loglevel', 'info', '-copyts',
			'-ss', sprintf('%.3f', $start), '-t', sprintf('%.3f', $span),
			'-i', $file, '-an', '-sn', '-threads', '1',
			'-vf', 'scale=160:-2,blackframe=amount=' . $music_chapters_dark_amount
				. ':threshold=' . $music_chapters_dark_level,
			'-f', 'null', '-',
		);
		1;
	};
	return undef unless $opened && $pid;
	close($in);
	my $log = do { local $/; <$err> // '' };
	close($err);
	close($out) if $out;
	waitpid($pid, 0);
	my $run = &music_chapters_nearest_black(&music_chapters_black_runs($log), $at, $half);
	return $run ? $run->{'start'} : undef;
}

# The pure detector: cues, a length and an optional scene-cut look in; chapter
# list out. Boundaries are the middle of a quiet long enough to be a scene turn,
# chosen near a five-minute target; a file with no such quiet snaps each
# boundary to the nearest line, so a chapter never starts mid-sentence. The
# caller may pass a $refine callback (it owns the video) to move a boundary to a
# fade to black; the detector itself stays file-free. The first chapter starts
# at zero and the last ends at the file's end.
sub music_chapters_from_cues($cues, $duration = 0, $refine = undef) {
	return [] unless ref $cues eq 'ARRAY' && scalar @{$cues} >= 6;
	my @cues = sort { $a->{'start'} <=> $b->{'start'} } grep {
		ref $_ eq 'HASH'
			&& defined $_->{'start'} && defined $_->{'end'}
			&& $_->{'start'} =~ /^\d+(?:\.\d+)?$/ && $_->{'end'} =~ /^\d+(?:\.\d+)?$/
			&& $_->{'end'} > $_->{'start'}
	} @{$cues};
	return [] unless scalar @cues >= 6;
	$duration = 0 unless defined $duration && $duration =~ /^\d+(?:\.\d+)?$/;
	my $last = $cues[-1]->{'end'};
	my $end = ($duration > $last) ? $duration : $last + 30;
	return [] if $end < $music_chapters_short;

	my @candidates;
	for my $i (1 .. $#cues) {
		my $gap = $cues[$i]->{'start'} - $cues[$i - 1]->{'end'};
		next unless $gap >= $music_chapters_gap;
		push @candidates, ($cues[$i - 1]->{'end'} + $cues[$i]->{'start'}) / 2;
	}

	my @bounds = (0);
	my $target = $music_chapters_target;
	my $min = $music_chapters_min;
	while ($target < $end - $min && scalar(@bounds) < $music_chapters_max) {
		my ($pick, $best);
		for my $candidate (@candidates) {
			next unless $candidate > $bounds[-1] + $min;
			my $distance = abs($candidate - $target);
			if (!defined $best || $distance < $best) {
				$best = $distance;
				$pick = $candidate;
			}
		}
		$pick = undef if defined $best && $best > $music_chapters_target * 0.6;
		unless (defined $pick) {
			my $near;
			for my $cue (@cues) {
				my $at = $cue->{'start'};
				next unless $at > $bounds[-1] + $min && $at < $end - $min;
				$near = $at if !defined $near || abs($at - $target) < abs($near - $target);
			}
			$pick = $near;
		}
		last unless defined $pick;
		# A fade to black is a real scene cut; the caller's look can move this
		# boundary to one when it finds it. It may not cross into a neighbour.
		if (ref $refine eq 'CODE') {
			my $dark = $refine->($pick);
			$pick = 0 + $dark
				if defined $dark && $dark =~ /^\d+(?:\.\d+)?$/
					&& $dark > $bounds[-1] + $min && $dark < $end - $min;
		}
		push @bounds, $pick;
		$target = $pick + $music_chapters_target;
	}
	return [] unless scalar @bounds >= 2;

	my @chapters;
	for my $i (0 .. $#bounds) {
		my $start = $bounds[$i];
		my $stop = ($i == $#bounds) ? $end : $bounds[$i + 1];
		next unless $stop > $start + 5;
		my $title = &music_chapters_first_line(\@cues, $start, $stop);
		$title = &music_chapters_label($i) unless length $title;
		push @chapters, {
			start_time => 0 + sprintf('%.3f', $start),
			end_time   => 0 + sprintf('%.3f', $stop),
			id         => 'subtitle_' . $i,
			source     => 'subtitle',
			tags       => { title => $title },
		};
	}
	return [] unless scalar @chapters >= 2;
	return \@chapters;
}

# One file: skip one that already names its own chapters, otherwise read its
# subtitles and file the list. Returns how many chapters the file has now (0
# when it has none or was skipped), so a caller can count without a second read.
sub music_chapters_detect_file($file, $force = 0) {
	return 0 unless defined $file && length $file && -f $file;
	my $f = { filename => $file };
	unless ($force) {
		my $state = &music_chapters_state($f, 0);
		return scalar @{ $state->{'chapters'} } if scalar @{ $state->{'chapters'} };
		return 0 if $state->{'scanned'};
	}
	my $probe = &music_chapters_probe($file);
	# A file that names its own chapters is left alone, and marked so the next
	# playback does not ask for a chapter pass it cannot improve.
	if (($probe->{'embedded'} // 0) > 0) {
		&music_chapters_set($f, []);
		return 0;
	}
	my $cues = &music_chapters_cues($file);
	unless (ref $cues eq 'ARRAY' && scalar @{$cues} >= 6) {
		&music_chapters_set($f, []);
		return 0;
	}
	my $refine;
	if (&music_chapters_dark_tools()) {
		my $dur = $probe->{'duration'} || 0;
		my $scans = 0;
		$refine = sub {
			my ($at) = @_;
			return undef if $scans++ >= $music_chapters_dark_scans;
			my $dark = &music_chapters_dark_cut($file, $at, $dur);
			return undef unless defined $dark;
			# Never begin inside a spoken line: start at its nearer edge.
			for my $cue ( @{$cues} ) {
				next unless ref $cue eq 'HASH';
				my $s = $cue->{'start'};
				my $e = $cue->{'end'};
				next unless defined $s && defined $e && $e > $s;
				next unless $dark > $s && $dark < $e;
				return (($dark - $s) < ($e - $dark)) ? $s : $e;
			}
			return $dark;
		};
	}
	my $list = &music_chapters_from_cues($cues, $probe->{'duration'}, $refine);
	unless (ref $list eq 'ARRAY' && scalar @{$list}) {
		&music_chapters_set($f, []);
		return 0;
	}
	my $saved = &music_chapters_set($f, $list);
	return scalar @{$saved || []};
}

# One file as its own small pass, with one progress line. The playing file uses
# this so its chapters can be filed while the season is still being read.
sub music_chapters_detect_one($file, $progress = undef) {
	my $report = { ok => 1, files => 0, chapters => 0, skipped => 0 };
	return $report unless defined $file && length $file && -f $file;
	$progress->({ phase => 'chapters', done => 1, total => 1, label => basename($file) })
		if ref $progress eq 'CODE';
	$report->{'files'} = 1;
	my $count = &music_chapters_detect_file($file);
	if ($count > 0) { $report->{'chapters'} = 1; }
	else { $report->{'skipped'} = 1; }
	return $report;
}

# A show folder's episodes, or a season's whole pass. A file that already has
# stored chapters is left alone, so a re-run after a partial scan is cheap.
sub music_chapters_detect_folder($folder, $progress = undef) {
	my $report = { ok => 1, files => 0, chapters => 0, skipped => 0 };
	return $report unless defined $folder && length $folder && -d $folder;
	my @files = &music_intro_episode_files($folder);
	my $total = scalar @files;
	return $report unless $total;
	$report->{'files'} = $total;
	my $done = 0;
	for my $file (@files) {
		$done++;
		$progress->({ phase => 'chapters', done => $done, total => $total, label => basename($file) })
			if ref $progress eq 'CODE';
		my $count = &music_chapters_detect_file($file);
		if ($count > 0) { $report->{'chapters'}++ }
		else { $report->{'skipped'}++ }
	}
	return $report;
}

1;
