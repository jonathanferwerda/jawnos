package subs;

# The introduction window for a Music video: where a show's opening titles
# start and end, in seconds. A window can come from three places, in this
# order: what the person taught for this file, a chapter the file itself
# labels as the intro, and the season's shared audio the detector learned.
# The Music player draws its Skip Intro button from this shape, so nothing
# else has to know how the window was found.

use strict;
use warnings;
use feature 'signatures';
use Digest::SHA qw(sha1_hex);
use File::Basename qw(dirname);
use IO::Select;
use IPC::Open3 qw(open3);
use JSON::PP ();
use POSIX ();
use Symbol qw(gensym);
use Time::HiRes ();

# The cache and settings key for a path. `subcontext` is a short column, so a
# digest is the only safe key for a folder or a file that can be long.
sub music_intro_key($text) {
	return '' unless defined $text && length $text;
	my $bytes = $text;
	# Digest::SHA hashes bytes; a string with a code point above 255 croaks.
	utf8::encode($bytes) if utf8::is_utf8($bytes);
	return substr(sha1_hex($bytes), 0, 25);
}

# A file's identity is its bytes, not the path it happens to sit at. A copy on
# another machine, or in another archive, must find the same intro or marks.
# Reading a whole film is too expensive, so the digest is the size and a hash
# of the first and last quarter-megabyte: a media container's header and tail
# are stable across copies, and two different files with the same size and the
# same head and tail are not a distinction the Music library needs.
our %music_media_digest_memo;
sub music_media_digest($file) {
	return '' unless defined $file && length $file && !ref $file;
	my @stat = stat($file);
	return '' unless @stat && -f _;
	my $memo = join "\0", $file, $stat[7], $stat[9];
	return $music_media_digest_memo{$memo} if exists $music_media_digest_memo{$memo};
	my $span = 256 * 1024;
	my $size = $stat[7] + 0;
	open(my $fh, '<:raw', $file) or return '';
	my $head = '';
	my $n = read($fh, $head, $span);
	$head = '' unless defined $n && $n > 0;
	my $tail = '';
	my $offset = $size > $span ? $size - $span : 0;
	if (seek($fh, $offset, 0)) {
		my $m = read($fh, $tail, $span);
		$tail = '' unless defined $m && $m > 0;
	}
	close $fh;
	my $digest = substr(sha1_hex(join("\0", 'm2', $size, sha1_hex($head), sha1_hex($tail))), 0, 25);
	$music_media_digest_memo{$memo} = $digest;
	%music_media_digest_memo = () if keys(%music_media_digest_memo) > 4096;
	return $digest;
}

# An archive row is portable by its location and relative path, not by the
# absolute path of the drive on the machine that holds it. This key lets a
# viewer with only the manifest find what the drive's own machine learned.
sub music_media_place_key($location, $relative) {
	return '' unless defined $location && length $location && defined $relative;
	my $rel = $relative;
	$rel =~ s{^/+}{};
	return '' unless length $rel;
	my $text = join("\0", 'p1', $location, $rel);
	utf8::encode($text) if utf8::is_utf8($text);
	return substr(sha1_hex($text), 0, 25);
}

# Every key a window or a mark may be filed under, newest identity first: the
# content digest when the manifest or the file can supply one, the archive's
# place key, and the old path key so a window taught before this change is
# still found.
sub music_media_keys($f, $deep = 1) {
	$deep = 1 unless defined $deep;
	my @keys;
	my %seen;
	my $given = (ref $f eq 'HASH' && defined $f->{'digest'}) ? $f->{'digest'} : '';
	push @keys, $given if length $given && !$seen{$given}++;
	my $file = (ref $f eq 'HASH') ? ($f->{'filename'} || $f->{'file'} || '') : '';
	my $digest = (!$deep || length $given) ? '' : &music_media_digest($file);
	push @keys, $digest if length $digest && !$seen{$digest}++;
	my $place = (ref $f eq 'HASH')
		? &music_media_place_key($f->{'location'} // '', $f->{'relative'} // '')
		: '';
	push @keys, $place if length $place && !$seen{$place}++;
	my $path = &music_intro_key($file);
	push @keys, $path if length $path && !$seen{$path}++;
	return \@keys;
}

# A stored window is "start,end,source" (the source is manual or audio). Rows
# written before this shape are JSON; both are read here.
sub music_window_decode($raw) {
	return undef unless defined $raw && !ref $raw && length $raw;
	if ($raw =~ /^\s*\{/) {
		my $doc = eval { JSON::PP->new->decode($raw) };
		return undef unless ref $doc eq 'HASH';
		my $start = $doc->{'start'} // $doc->{'start_time'};
		my $end = $doc->{'end'} // $doc->{'end_time'};
		return undef unless defined $start && defined $end
			&& $start =~ /^\d+(?:\.\d+)?$/ && $end =~ /^\d+(?:\.\d+)?$/;
		return { start => 0 + $start, end => 0 + $end, source => ($doc->{'source'} || 'manual') };
	}
	my ($start, $end, $source) = $raw =~ /^\s*(\d+(?:\.\d+)?)\s*,\s*(\d+(?:\.\d+)?)\s*(?:,\s*([a-z]+)\s*)?$/i;
	return undef unless defined $start && defined $end;
	return { start => 0 + $start, end => 0 + $end, source => (defined $source && length $source ? lc $source : 'manual') };
}

sub music_window_app($kind) {
	return 'music_credits' if (($kind // '') eq 'credits');
	return 'music_intro';
}

# The first window filed under any of this file's keys. The value names its own
# source, so a caller can still prefer a person's taught window over one the
# detector learned from another machine.
sub music_window_get($kind, $f) {
	my $app = &music_window_app($kind);
	for my $key ( @{ &music_media_keys($f) } ) {
		my $raw = &setting_grabber({ app => $app, setting => $key });
		my $win = &music_window_decode($raw);
		next unless $win;
		return &music_intro_normalise({ %{$win}, source => $win->{'source'} }, $win->{'source'});
	}
	return undef;
}

# File one window under every identity this file has, so a machine holding the
# same bytes at another path finds it, and an older reader still finds the path
# key. Settings is the house's synced store; the local cache is not exported.
sub music_window_set($kind, $f, $start, $end, $source) {
	return undef unless defined $start && defined $end;
	return undef unless $start =~ /^\d+(?:\.\d+)?$/ && $end =~ /^\d+(?:\.\d+)?$/;
	return undef unless $end > $start + 5;
	my $app = &music_window_app($kind);
	$source = 'manual' unless defined $source && $source =~ /^[a-z]+$/;
	my $value = join(',', sprintf('%.2f', $start), sprintf('%.2f', $end), $source);
	my @keys = @{ &music_media_keys($f) };
	return undef unless @keys;
	for my $key (@keys) {
		my $old = &setting_grabber({ app => $app, setting => $key });
		next if defined $old && !ref $old && $old eq $value;
		&setting_setter({ app => $app, setting => $key, value => $value });
	}
	return { start => 0 + $start, end => 0 + $end, source => $source };
}

sub music_window_forget($kind, $f) {
	my $app = &music_window_app($kind);
	for my $key ( @{ &music_media_keys($f) } ) {
		my $old = &setting_grabber({ app => $app, setting => $key });
		next unless defined $old && length $old;
		&setting_setter({ app => $app, setting => $key, value => '' });
	}
	return 1;
}

# Accept both the chapter probe's start_time/end_time and the API's start/end.
# A window shorter than five seconds is not an introduction; it is a stray
# chapter mark and would make a button that flashes.
sub music_intro_normalise($intro, $source) {
	return undef unless ref $intro eq 'HASH';
	my $start = exists $intro->{'start'} ? $intro->{'start'} : $intro->{'start_time'};
	my $end = exists $intro->{'end'} ? $intro->{'end'} : $intro->{'end_time'};
	return undef unless defined $start && defined $end;
	return undef unless $start =~ /^\d+(?:\.\d+)?$/ && $end =~ /^\d+(?:\.\d+)?$/;
	$start += 0;
	$end += 0;
	return undef unless $end > $start + 5;
	my $out = {
		start => $start,
		end => $end,
		source => $intro->{'source'} || $source || '',
	};
	if (defined $intro->{'confidence'} && $intro->{'confidence'} =~ /^\d+(?:\.\d+)?$/) {
		$out->{'confidence'} = 0 + $intro->{'confidence'};
	}
	$out->{'title'} = $intro->{'title'} if defined $intro->{'title'} && length $intro->{'title'};
	return $out;
}

# A chapter that names itself. The probe already carries the chapter tags, so
# this costs no extra ffprobe. A tag beats a title: `intro=1` on a chapter is
# the file saying exactly what it is, while `Main Title` is a common title.
sub music_intro_from_chapters($info) {
	my $chapters = (ref $info eq 'HASH' && ref $info->{'chapters'} eq 'ARRAY') ? $info->{'chapters'} : [];
	my $pattern = qr/\b(?:intro(?:duction)?|opening(?:\s+(?:credits|titles))?|main\s+title|title\s+(?:sequence|theme|titles)|titles)\b/i;
	for my $chapter ( @{$chapters} ) {
		next unless ref $chapter eq 'HASH';
		my $tags = ref $chapter->{'tags'} eq 'HASH' ? $chapter->{'tags'} : {};
		my $flag = defined $tags->{'intro'} ? $tags->{'intro'} : ($tags->{'skip'} // '');
		my $title = join(' ', grep { defined && length } ($tags->{'title'}, $tags->{'comment'}));
		next unless ($flag =~ /^(?:1|yes|on|intro|skip)$/i) || $title =~ $pattern;
		my $intro = &music_intro_normalise({
			start => $chapter->{'start_time'},
			end => $chapter->{'end_time'},
			title => $title,
		}, 'chapter');
		return $intro if $intro;
	}
	return undef;
}

# The end of an episode: a chapter that names itself as the credits, or a tag
# that does. An opening-credits chapter sits at the front of the file, so a
# window in the first half is never the end credits when the duration is known.
sub music_credits_from_chapters($info) {
	my $chapters = (ref $info eq 'HASH' && ref $info->{'chapters'} eq 'ARRAY') ? $info->{'chapters'} : [];
	my $duration = (ref $info eq 'HASH' && defined $info->{'duration'} && $info->{'duration'} =~ /^\d+(?:\.\d+)?$/)
		? 0 + $info->{'duration'} : 0;
	my $pattern = qr/\b(?:end\s+credits?|closing\s+credits?|credits?|outro)\b/i;
	for my $chapter ( @{$chapters} ) {
		next unless ref $chapter eq 'HASH';
		my $tags = ref $chapter->{'tags'} eq 'HASH' ? $chapter->{'tags'} : {};
		my $flag = defined $tags->{'credits'} ? $tags->{'credits'} : ($tags->{'skip'} // '');
		my $title = join(' ', grep { defined && length } ($tags->{'title'}, $tags->{'comment'}));
		next if $title =~ /\b(?:opening|main\s+title|title\s+(?:sequence|theme))\b/i;
		next unless ($flag =~ /^(?:1|yes|on|credits|end|skip)$/i) || $title =~ $pattern;
		my $start = $chapter->{'start_time'};
		next if $duration > 0 && defined $start && $start =~ /^\d+(?:\.\d+)?$/ && $start < $duration * 0.5;
		my $credits = &music_intro_normalise({
			start => $chapter->{'start_time'},
			end => $chapter->{'end_time'},
			title => $title,
		}, 'chapter');
		return $credits if $credits;
	}
	return undef;
}

sub music_credits_lookup($f, $info) {
	return undef unless ref $f eq 'HASH';
	my $taught = &music_window_get('credits', $f);
	return $taught if $taught;
	my $chapter = &music_credits_from_chapters($info);
	return $chapter if $chapter;
	return undef;
}

# The person's marks, in seconds, kept as chapters. They live in the same
# synced settings as a window, under the same keys, so a track marked on one
# machine carries its marks to every machine that holds those bytes.
sub music_marks_decode($raw) {
	return [] unless defined $raw && !ref $raw && length $raw;
	my @marks;
	for my $part (split /[,\s]+/, $raw) {
		next unless $part =~ /^\d+(?:\.\d+)?$/;
		push @marks, 0 + sprintf('%.2f', $part);
	}
	return \@marks;
}

sub music_marks_get($f, $deep = 1) {
	$deep = 1 unless defined $deep;
	my @marks;
	for my $key ( @{ &music_media_keys($f, $deep) } ) {
		my $raw = &setting_grabber({ app => 'music_marks', setting => $key });
		push @marks, @{ &music_marks_decode($raw) };
	}
	my @out;
	for my $mark (sort { $a <=> $b } @marks) {
		push @out, $mark if !@out || ($mark - $out[-1]) > 0.5;
	}
	return \@out;
}

sub music_marks_set($f, $marks) {
	my @clean;
	for my $mark ( ref $marks eq 'ARRAY' ? @{$marks} : () ) {
		next unless defined $mark && $mark =~ /^\d+(?:\.\d+)?$/ && $mark >= 0;
		push @clean, 0 + sprintf('%.2f', $mark);
	}
	my @out;
	for my $mark (sort { $a <=> $b } @clean) {
		push @out, $mark if !@out || ($mark - $out[-1]) > 0.5;
	}
	my $value = join(',', @out);
	for my $key ( @{ &music_media_keys($f) } ) {
		my $old = &setting_grabber({ app => 'music_marks', setting => $key });
		next if defined $old && !ref $old && $old eq $value;
		&setting_setter({ app => 'music_marks', setting => $key, value => $value });
	}
	return \@out;
}

sub music_marks_add($f, $time) {
	return &music_marks_get($f) unless defined $time && $time =~ /^\d+(?:\.\d+)?$/ && $time >= 0;
	my $marks = &music_marks_get($f);
	for my $mark ( @{$marks} ) {
		return $marks if abs($mark - $time) <= 1;
	}
	push @{$marks}, 0 + $time;
	return &music_marks_set($f, $marks);
}

sub music_marks_remove($f, $time) {
	my $marks = &music_marks_get($f);
	return $marks unless defined $time && $time =~ /^\d+(?:\.\d+)?$/;
	my @keep = grep { abs($_ - $time) > 1 } @{$marks};
	return &music_marks_set($f, \@keep);
}

# What the person taught for this file. One row per file, so two episodes
# whose cold opens are different lengths can still each be skipped correctly.
sub music_intro_manual($file) {
	my $win = &music_window_get('intro', { filename => $file });
	return undef unless $win && (($win->{'source'} // '') eq 'manual');
	return $win;
}

# What the season detector learned. The cache row is keyed by the show folder
# and holds one window per file, because the cold open moves from episode to
# episode.
sub music_intro_learned($folder, $file) {
	my $key = &music_intro_key($folder);
	return undef unless length $key && defined $file && length $file;
	my $data = &cache_get({ app => 'music', context => 'intro', subcontext => $key });
	return undef unless ref $data eq 'HASH';
	return &music_intro_normalise($data->{$file}, 'audio');
}

# Whether the season has been learned at all: the folder's cache row holds a
# window for at least one episode. The Learn button reads this to say Season
# Learned even on an episode whose own cold open was not matched.
sub music_intro_season_learned($folder) {
	my $key = &music_intro_key($folder);
	return 0 unless length $key;
	my $data = &cache_get({ app => 'music', context => 'intro', subcontext => $key });
	return (ref $data eq 'HASH' && scalar keys %{$data}) ? 1 : 0;
}

sub music_intro_lookup($f, $info) {
	return undef unless ref $f eq 'HASH';
	my $file = $f->{'filename'} || $f->{'file'} || '';
	my $folder = $f->{'album_folder'} || $f->{'artist_folder'} || ($file ? dirname($file) : '');
	# One settings read covers both a window this person taught and one another
	# machine learned: the stored value carries its own source. A taught window
	# still beats a chapter, which still beats what the detector found.
	my $settings = &music_window_get('intro', $f);
	return $settings if $settings && (($settings->{'source'} // '') eq 'manual');
	my $chapter = &music_intro_from_chapters($info);
	return $chapter if $chapter;
	return $settings if $settings;
	my $learned = &music_intro_learned($folder, $file);
	if ($learned) {
		# The cache is this machine's fast path, not an export. Publish the window
		# under this file's portable keys so a peer holding the same bytes finds it
		# without running the detector again.
		&music_window_set('intro', $f, $learned->{'start'}, $learned->{'end'}, $learned->{'source'} || 'audio');
	}
	return $learned if $learned;
	return undef;
}

# Store one detector run. The detector answers an episodes array of
# { file, start, end, confidence }; the cache wants a file -> window map.
sub music_intro_cache_write($folder, $episodes) {
	my $key = &music_intro_key($folder);
	my %by_file;
	if (length $key && ref $episodes eq 'ARRAY') {
		for my $episode ( @{$episodes} ) {
			next unless ref $episode eq 'HASH';
			my $file = $episode->{'file'} || '';
			my $intro = &music_intro_normalise($episode, 'audio');
			next unless length $file && $intro;
			$by_file{$file} = $intro;
			# The cache is this machine's fast path, but it is never exported.
			# Publish the window into the synced settings under the file's
			# content digest as well, so a peer holding the same episode finds it.
			&music_window_set('intro', { filename => $file }, $intro->{'start'}, $intro->{'end'}, 'audio');
		}
		if (scalar keys %by_file) {
			&cache_set({ app => 'music', context => 'intro', subcontext => $key, warranty => '-6M' }, \%by_file);
		}
	}
	# The flag is what stops a second job for the same folder; it has done its
	# work whether or not an intro was found.
	&cache_delete({ app => 'music', context => 'intro_job', subcontext => $key }) if length $key;
	return scalar keys %by_file;
}

# Run one detector script to its JSON report. Progress lines on STDERR are
# handed to $progress as they arrive; STDOUT carries the report. Shared by the
# intro pass and the credits pass, so both write the same job row and follow
# the same detached-runner rules.
sub music_window_detector_capture($script, $folder, $file, $progress, $paths = undef, $extra = undef) {
	my $err = gensym;
	my ($in, $out, $child);
	my @args = ($^X, $script, '--json', '--progress');
	push @args, @{$extra} if ref $extra eq 'ARRAY';
	# An explicit file list is the quick priority pass: the detector reads only
	# those files, so the folder and the single-file flag are left off.
	my @paths = (ref $paths eq 'ARRAY') ? grep { defined $_ && length $_ } @{$paths} : ();
	if (@paths) {
		push @args, @paths;
	}
	else {
		push @args, '--file', $file if defined $file && length $file;
		push @args, $folder if defined $folder && length $folder;
	}
	my $opened = eval { $child = open3($in, $out, $err, @args); 1; };
	unless ($opened && $child) {
		return { ok => 0, error => 'could not start the ' . $script . ' detector' };
	}
	close $in;
	binmode $out;
	binmode $err;

	my $select = IO::Select->new($out, $err);
	my $out_fd = fileno($out);
	my $output = '';
	my $errbuf = '';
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
				$progress->($p) if ref $p eq 'HASH' && ref $progress eq 'CODE';
			}
		}
	}
	# A final progress line may arrive without its newline before the pipe closes.
	if (length $errbuf) {
		my $p = eval { JSON::PP->new->decode($errbuf) };
		$progress->($p) if ref $p eq 'HASH' && ref $progress eq 'CODE';
	}
	waitpid($child, 0);
	my $status = $? >> 8;
	my $result = eval { JSON::PP->new->decode($output || '') };
	return $result if $status == 0 && ref $result eq 'HASH' && $result->{'ok'};
	return {
		ok => 0,
		error => (ref $result eq 'HASH' && $result->{'error'}) ? $result->{'error'} : 'the detector failed',
	};
}

# The credits pass writes each window under the same per-file keys as an intro,
# so a peer holding the same bytes finds it. It runs on the library machine,
# which is where the bytes are.
sub music_credits_detector_run($folder, $file, $progress) {
	my $report = &music_window_detector_capture('scripts/credits_detect.pl', $folder, $file, $progress);
	return $report unless $report->{'ok'};
	my $episodes = (ref $report->{'episodes'} eq 'ARRAY') ? $report->{'episodes'} : [];
	my $written = 0;
	for my $episode (@{$episodes}) {
		next unless ref $episode eq 'HASH';
		my $window = &music_window_set(
			'credits',
			{ filename => $episode->{'file'} },
			$episode->{'start'},
			$episode->{'end'},
			'ocr',
		);
		$written++ if $window;
	}
	return {
		ok       => 1,
		episodes => $written,
		scanned  => ($report->{'scanned'} // 0) + 0,
		skipped  => ($report->{'skipped'} // ''),
	};
}

# The video containers the intro detector reads (mirrors intro_detect.pl's
# @EXTS). The priority pass lists a folder itself so it does not have to load
# the subtitle domain for this.
sub music_intro_episode_files($folder) {
	my %ext = map { $_ => 1 } qw(mp4 mkv webm m4v avi mov mpg mpeg ts);
	return () unless defined $folder && length $folder && -d $folder;
	opendir(my $dh, $folder) or return ();
	my @found;
	while (defined(my $name = readdir($dh))) {
		next if $name eq '.' || $name eq '..';
		next if $name =~ /\A\./;
		next if $name =~ /\.enc\z/i;
		my ($extension) = $name =~ /\.([^.]+)\z/;
		next unless defined $extension && $ext{lc $extension};
		my $path = $folder . '/' . $name;
		push @found, $path if -f $path;
	}
	closedir($dh);
	return sort @found;
}

# One quick pass over the playing file and its nearest episodes, run before the
# season's full scan. The detector's own fingerprint cache makes the full pass
# reuse these reads, so the extra work is the comparison. The window is filed as
# soon as it is found, and the status route carries it to the open player on its
# next poll, so the first playback can draw its Skip Intro pill.
sub music_intro_priority_detect($folder, $file, $progress) {
	return 0 unless defined $folder && length $folder && -d $folder;
	return 0 unless defined $file && length $file && -f $file;
	my @episodes = &music_intro_episode_files($folder);
	return 0 unless grep { $_ eq $file } @episodes;
	# The episode beside the playing one shares its opening; take up to three,
	# from either side, so a pilot or a mid-season file has neighbours.
	my $at = 0;
	for my $i (0 .. $#episodes) { $at = $i if $episodes[$i] eq $file; }
	my @near;
	for my $d (1 .. scalar @episodes) {
		push @near, $episodes[$at - $d] if $at - $d >= 0;
		push @near, $episodes[$at + $d] if $at + $d <= $#episodes;
		last if @near >= 3;
	}
	my @files = ($file, @near);
	splice(@files, 4) if @files > 4;
	return 0 unless @files >= 2;
	# A lower coverage keeps the pair's answer when only the playing file and
	# one neighbour match, which is all the first playback needs.
	my $report = &music_window_detector_capture(
		'scripts/intro_detect.pl', '', '', $progress, \@files, [ '--coverage', '0.5' ],
	);
	return 0 unless ref $report eq 'HASH' && $report->{'ok'};
	my $episodes = (ref $report->{'episodes'} eq 'ARRAY') ? $report->{'episodes'} : [];
	for my $episode (@{$episodes}) {
		next unless ref $episode eq 'HASH';
		next unless ($episode->{'file'} // '') eq $file;
		my $start = $episode->{'start'};
		my $end = $episode->{'end'};
		return 0 unless defined $start && defined $end && $end > $start + 5;
		&music_window_set('intro', { filename => $file }, $start, $end, 'audio');
		# Seed the folder cache so the Learn button already reads a learned
		# season while the full pass runs; the full write replaces it later.
		my $key = &music_intro_key($folder);
		if (length $key) {
			my $data = &cache_get({ app => 'music', context => 'intro', subcontext => $key });
			$data = {} unless ref $data eq 'HASH';
			$data->{$file} = {
				start      => $start + 0,
				end        => $end + 0,
				confidence => (defined $episode->{'confidence'} ? $episode->{'confidence'} : 0) + 0,
			};
			&cache_set({ app => 'music', context => 'intro', subcontext => $key, warranty => '-6M' }, $data);
		}
		return 1;
	}
	return 0;
}

# The Minion job body. The detector is a script so it can be run by hand on a
# laptop too; this is the same command the worker runs, once per folder. The
# intro pass is skipped for a file loose in a library root (a movie), because
# the folder there is every unrelated video; the credits pass runs on that file
# alone. STDERR carries one JSON progress object per line while STDOUT carries
# the final report, so both are read at once rather than risking a full pipe.
sub music_intro_detector_run($folder, $pid, $file = '', $credits_only = 0, $priority = '', $chapters_only = 0) {
	my $key = &music_intro_key($folder);
	unless (length $folder && -d $folder) {
		&cache_delete({ app => 'music', context => 'intro_job', subcontext => $key }) if length $key;
		return { ok => 0, error => 'the folder is not here' };
	}
	$pid = 0 unless defined $pid && $pid =~ /^\d+$/;
	my $seed = &cache_get({ app => 'music', context => 'intro_job', subcontext => $key });
	my $start = (ref $seed eq 'HASH' && $seed->{'start'}) ? $seed->{'start'} : Time::HiRes::time();
	# Claim the row with this runner's pid before either child starts. The
	# launcher writes a pidless "starting" row; a status poll that sees no pid
	# after 30 s treats it as dead and deletes it, and a busy database can delay
	# the first write past that window.
	if (length $key) {
		&cache_set(
			{ app => 'music', context => 'intro_job', subcontext => $key, warranty => '-1h' },
			{
				at => time, start => int($start), pid => $pid + 0, runner => ($pid ? 1 : 0),
				phase => 'starting', done => 0, total => 0, percent => 0, label => '',
			},
		);
	}

	my $last_write = 0;
	my $last_phase = '';
	my $last_percent;
	my $last_total = -1;

	# The cache row the status route reads. A write is throttled to about once a
	# second within a phase, plus every phase change (the first line of each
	# phase), so a scan does not hammer the database once per pair. A failed
	# write is swallowed: progress is never worth aborting a running scan.
	my $write_progress = sub {
		my ($p) = @_;
		return unless length $key && ref $p eq 'HASH';
		my $phase = $p->{'phase'} // '';
		my $done = $p->{'done'} // 0;
		my $total = $p->{'total'} // 0;
		my $now = Time::HiRes::time();
		my $phase_changed = $phase ne $last_phase;
		return if !$phase_changed && ($now - $last_write) < 1;
		# A detector that knows the file's own share supplies a percent; the
		# done/total count is only the fallback, as in the subtitle job.
		my $percent = defined $p->{'percent'}
			? $p->{'percent'} + 0
			: ($total > 0 ? int($done / $total * 1000) / 10 : 0);
		$percent = 0 if $percent < 0;
		$percent = 100 if $percent > 100;
		# Files in a credits batch report side by side, so a later line can carry
		# a smaller share than one that already arrived; within one phase of one
		# pass the bar only moves forward. A new phase or total resets it, which
		# is what a second pass over the same folder needs.
		$percent = $last_percent
			if $phase eq $last_phase && $total == $last_total
				&& defined $last_percent && $percent < $last_percent;
		my $ok = eval {
			&cache_set(
				{ app => 'music', context => 'intro_job', subcontext => $key, warranty => '-1h' },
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
			$last_percent = $percent;
			$last_total = $total;
		}
		return;
	};

	# A chapters-only run is the self-heal for a season whose intro and credits
	# were learned before chapters existed: the windows are already stored, so
	# only the subtitle pass runs. A movie in a library root reads its one file;
	# a season reads the folder, backfilling every episode.
	if ($chapters_only) {
		my $report = { ok => 1, chapters => 0 };
		if (eval { &music_chapters_enabled() }) {
			$report = $credits_only
				? &music_chapters_detect_one($file, $write_progress)
				: &music_chapters_detect_folder($folder, $write_progress);
		}
		&cache_delete({ app => 'music', context => 'intro_job', subcontext => $key }) if length $key;
		return {
			ok       => 1,
			episodes => 0,
			credits  => 0,
			chapters => ($report->{'chapters'} // 0) + 0,
			skipped  => '',
			error    => '',
		};
	}

	# Read the playing file first: its windows are filed at once and the status
	# route carries them to the open player, so the first playback can skip even
	# while the rest of the season is still being read. The credits pass for that
	# file runs here too, before the season's full passes. Chapters are cheap (they
	# read the subtitles, not the picture), so they go first and the strip can fill
	# in while the credits OCR still runs.
	my $chapters_on = eval { &music_chapters_enabled() } ? 1 : 0;
	if (!$credits_only && length $priority) {
		&music_intro_priority_detect($folder, $priority, $write_progress);
		&music_chapters_detect_one($priority, $write_progress) if $chapters_on;
		eval { &music_credits_detector_run($folder, $priority, $write_progress) } if &music_credits_tools();
	}

	my $intro;
	unless ($credits_only) {
		$intro = &music_window_detector_capture('scripts/intro_detect.pl', $folder, '', $write_progress);
	}
	my $chapters = { ok => 1, files => 0, chapters => 0, skipped => 0 };
	if ($chapters_on) {
		$chapters = $credits_only
			? &music_chapters_detect_one($file, $write_progress)
			: &music_chapters_detect_folder($folder, $write_progress);
	}
	my $credits = &music_credits_detector_run($folder, $file, $write_progress);
	&log_writer('credits detect: ' . $credits->{'skipped'}) if $credits->{'skipped'};

	my $written = 0;
	if ($intro && $intro->{'ok'}) {
		my $episodes = (ref $intro->{'episodes'} eq 'ARRAY') ? $intro->{'episodes'} : [];
		$written = &music_intro_cache_write($folder, $episodes);
	}
	# The intro cache write deletes the job row; a credits-only run has no cache
	# write, so clear it here. The credits windows are already in settings.
	&cache_delete({ app => 'music', context => 'intro_job', subcontext => $key }) if length $key;

	my $ok = $credits->{'ok'} && (!$intro || $intro->{'ok'}) ? 1 : 0;
	my $error = '';
	$error = $intro->{'error'} if $intro && !$intro->{'ok'};
	$error = $credits->{'error'} if !$credits->{'ok'} && !length $error;
	return {
		ok       => $ok,
		episodes => $written + 0,
		credits  => ($credits->{'episodes'} // 0) + 0,
		chapters => ($chapters->{'chapters'} // 0) + 0,
		skipped  => ($credits->{'skipped'} // ''),
		error    => $error,
	};
}

# The Minion fallback. The detached runner is the normal path; this keeps a
# platform without fork (Windows) on the durable queue.
sub music_intro_detect_job($job, $args) {
	my $folder = ref $args eq 'HASH' ? ($args->{'folder'} || '') : '';
	my $file = ref $args eq 'HASH' ? ($args->{'file'} || '') : '';
	my $credits_only = ref $args eq 'HASH' ? ($args->{'credits_only'} ? 1 : 0) : 0;
	my $priority = ref $args eq 'HASH' ? ($args->{'priority'} || '') : '';
	my $chapters_only = ref $args eq 'HASH' ? ($args->{'chapters_only'} ? 1 : 0) : 0;
	$job->finish(&music_intro_detector_run($folder, 0, $file, $credits_only, $priority, $chapters_only));
}

# Stop this folder's intro scan. The cache row is the fast path; the process
# scan finds a runner started outside the app (or one a worker's read view does
# not include). The windows already learned stay; only the job row goes.
sub music_intro_cancel($folder, $file) {
	my $key = &music_intro_key($folder);
	my $pid = 0;
	if (length $key) {
		my $row = &cache_get({ app => 'music', context => 'intro_job', subcontext => $key });
		$pid = $row->{'pid'} + 0 if ref $row eq 'HASH'
			&& defined $row->{'pid'} && $row->{'pid'} =~ /^\d+$/;
	}
	$pid = eval { &job_runner_pid('intro_detect_runner.pl', $folder) } || 0 unless $pid > 1;
	my $stopped = $pid > 1 ? (eval { &job_runner_stop($pid) } ? 1 : 0) : 0;
	&cache_delete({ app => 'music', context => 'intro_job', subcontext => $key }) if length $key;
	return { ok => 1, cancelled => ($stopped ? 1 : 0), pid => $pid };
}

# The role of a fork() result in the runner's detach: 0 is the grandchild that
# execs the runner, a positive pid is the intermediate child that must exit, and
# undef is a failed fork. Inverting this is easy (it left the Manager worker
# waiting on the whole scan), so the decision is a pure function the test pins.
sub _music_intro_fork_action($pid) {
	return 'fail' unless defined $pid;
	return 'exit' if $pid > 0;
	return 'run';
}

# Start the detector outside the tree. It takes its own session and is not one
# of the programs manager_killer matches, so an update that restarts the tree
# does not stop a long scan. The double fork leaves the runner reparented to
# init, so the Manager worker never has to reap it. Returns 1 when the launch
# was made, and 0 when this platform has no fork (the Minion fallback runs).
sub music_intro_runner_start($folder, $file = '', $credits_only = 0, $priority = '', $chapters_only = 0) {
	return 0 unless defined $folder && length $folder && -d $folder;
	return 0 if $^O eq 'MSWin32' || !defined &POSIX::setsid;
	my $key = &music_intro_key($folder);
	return 0 unless length $key;
	my $log = &home('~/.president/intro_detect.log');
	&cache_set(
		{ app => 'music', context => 'intro_job', subcontext => $key, warranty => '-1h' },
		{
			at => time, start => time, phase => 'starting',
			done => 0, total => 0, percent => 0, label => '',
			pid => 0, runner => 1,
		},
	);
	my $pid = fork();
	unless (defined $pid) {
		&cache_delete({ app => 'music', context => 'intro_job', subcontext => $key });
		return 0;
	}
	if ($pid == 0) {
		# The launcher: its own session, then hand the work to a grandchild so
		# this pid can exit and the runner is reparented to init.
		POSIX::setsid();
		my $grandchild = fork();
		my $role = &_music_intro_fork_action($grandchild);
		POSIX::_exit(1) if $role eq 'fail';
		# The launcher exits so the caller's waitpid returns at once; the
		# grandchild, reparented to init, is the only process that runs the
		# scan.
		POSIX::_exit(0) if $role eq 'exit';
		open(STDIN, '<', '/dev/null');
		open(STDOUT, '>>', $log);
		open(STDERR, '>>', $log);
		my @args = ($^X, 'scripts/intro_detect_runner.pl', '--folder', $folder);
		push @args, '--file', $file if defined $file && length $file;
		push @args, '--priority', $priority if defined $priority && length $priority;
		push @args, '--credits-only' if $credits_only;
		push @args, '--chapters-only' if $chapters_only;
		exec(@args) or POSIX::_exit(1);
	}
	waitpid($pid, 0);
	return 1;
}

# Whether the row was written by a runner that is still there. A Minion row
# (runner false) keeps the old fresh/stalled rules; a runner row is checked by
# its pid, and a "starting" row with no pid yet is given a moment to exec.
sub music_intro_runner_alive($running) {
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

# The fields a running scan shares with the player. `at` is the last progress
# write, so a row that has not moved in two minutes is stalled; `start` is the
# job's first moment and gives the estimate its elapsed time.
sub music_intro_progress_fields($running) {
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
		stalled => (($now - $at) > 120 ? 1 : 0),
	);
}

# A read-only look at a running scan, for the client's frequent poll. Unlike
# music_intro_detect_status it never queues anything: idle means no job row is
# fresh, whether the season is scanned, scanning or untouched. `season_learned`
# is the folder's flag; `cached`/`file_cached` is this episode's own window.
sub music_intro_scan_status($folder, $file, $credits_only = 0) {
	# The file's own windows travel with the poll: the priority pass files one
	# while the season scan is still running, so the open player can draw its
	# Skip pills on the same playback instead of waiting for the details poll.
	my %windows;
	if (defined $file && length $file) {
		$windows{'intro'} = &music_window_get('intro', { filename => $file }) || undef;
		$windows{'credits'} = &music_window_get('credits', { filename => $file }) || undef;
		# The chapter pass files a file's chapters while the scan still runs, so the
		# same poll lets the open player draw its strip. A file with its own probe
		# chapters never reads this; the client only applies it to an empty row. The
		# scanned flag is the "read, none" marker the self-heal uses to stop asking.
		my $chapter_state = eval { &music_chapters_state({ filename => $file }) };
		if (ref $chapter_state eq 'HASH') {
			$windows{'chapters'} = scalar @{ $chapter_state->{'chapters'} }
				? $chapter_state->{'chapters'} : undef;
			$windows{'chapters_scanned'} = $chapter_state->{'scanned'} ? 1 : 0;
		}
	}
	my $idle = { ok => 1, state => 'idle', season_learned => 0, cached => 0, file_cached => 0, credits_cached => 0, %windows };
	return $idle unless defined $folder && length $folder && -d $folder;
	my $key = &music_intro_key($folder);
	return $idle unless length $key;
	my $file_cached = &music_intro_learned($folder, $file) ? 1 : 0;
	my $credits_cached = $windows{'credits'} ? 1 : 0;
	my $flags = {
		season_learned => $credits_only ? $credits_cached : &music_intro_season_learned($folder),
		cached         => $file_cached,
		file_cached    => $file_cached,
		credits_cached => $credits_cached,
		%windows,
	};
	my $running = &cache_get({ app => 'music', context => 'intro_job', subcontext => $key });
	if (ref $running eq 'HASH') {
		if (&music_intro_runner_alive($running)) {
			my $at = $running->{'at'} || 0;
			return { ok => 1, &music_intro_progress_fields($running), %{$flags} }
				if $at && $at > time - 3600;
		}
		else {
			&cache_delete({ app => 'music', context => 'intro_job', subcontext => $key });
		}
	}
	# A runner outside the app (or one a worker's read view does not include) is
	# still a live scan; the process scan lets the panel show it and cancel it.
	if (eval { &job_runner_pid('intro_detect_runner.pl', $folder) }) {
		return {
			ok => 1, state => 'scanning', phase => 'running', done => 0,
			total => 0, percent => 0, label => '',
			start => time, elapsed => 0, stalled => 0, %{$flags},
		};
	}
	return { %{$idle}, %{$flags} };
}

# Find a show's intro once, in the background. A one-hour marker stops a
# second job when the window is opened repeatedly before the first finishes. A
# manual force may ask again while that marker is fresh, but not more than once
# a minute, so a held button cannot fill the queue. A forced ask also ignores
# the folder cache: that is the re-learn, and the job overwrites the windows.
sub music_intro_detect_enqueue($folder, $force, $file = '', $credits_only = 0, $chapters_only = 0) {
	return 0 unless defined $folder && length $folder && -d $folder;
	my $key = &music_intro_key($folder);
	return 0 unless length $key;
	unless ($force) {
		if ($chapters_only) {
			# The file already had its pass, or has none to do.
			return 0 if &music_chapters_scanned({ filename => $file });
		}
		elsif ($credits_only) {
			return 0 if &music_window_get('credits', { filename => $file });
		}
		else {
			my $cached = &cache_get({ app => 'music', context => 'intro', subcontext => $key });
			return 0 if ref $cached eq 'HASH' && scalar keys %{$cached};
		}
	}
	my $running = &cache_get({ app => 'music', context => 'intro_job', subcontext => $key });
	if (ref $running eq 'HASH' && !&music_intro_runner_alive($running)) {
		&cache_delete({ app => 'music', context => 'intro_job', subcontext => $key });
		$running = undef;
	}
	my $at = ref $running eq 'HASH' ? ($running->{'at'} || 0) : 0;
	my $floor = $force ? 60 : 3600;
	if ($at && $at > time - $floor) {
		return 0 if &music_intro_runner_alive($running);
		&cache_delete({ app => 'music', context => 'intro_job', subcontext => $key });
	}
	# The detached runner is the normal path: it outlives an update restart and
	# writes the progress and the answer itself. A platform without fork keeps
	# the Minion fallback. A season scan names no credits file, so its credits
	# pass reads every episode; a credits-only run (a movie loose in a library
	# root) narrows that pass to the one file. Both carry the playing file as the
	# priority read, so the open player gets that episode's windows first.
	return 0 if eval { &job_runner_pid('intro_detect_runner.pl', $folder) };
	my $scan_file = $credits_only ? ($file // '') : '';
	my $priority = $file // '';
	if (&music_intro_runner_start($folder, $scan_file, $credits_only, $priority, $chapters_only)) { return 1; }
	&cache_set({ app => 'music', context => 'intro_job', subcontext => $key, warranty => '-1h' }, { at => time, runner => 0 });
	my $id = eval { &minion_grabber()->enqueue('music_intro_detect' => [ { folder => $folder, file => $scan_file, credits_only => ($credits_only ? 1 : 0), priority => $priority, chapters_only => ($chapters_only ? 1 : 0) } ] => { attempts => 2 }) };
	unless ($id) {
		&cache_delete({ app => 'music', context => 'intro_job', subcontext => $key });
		return 0;
	}
	return 1;
}

# What the Learn button reads. The answer names the outcome without starting a
# second scan: cached means this file already has a window, scanning means a run
# is already in flight, queued means this call started one. A reason is carried
# for a file that is not in a show folder, or a season already scanned without
# this file, so the player can say what happened instead of polling for nothing.
# `season_learned` is the folder's flag; `cached`/`file_cached` is this file's.
# A forced ask (the second press of Season Learned) ignores the current window
# and the folder cache so the scan really runs again.
# Whether this machine can read credits: the detector decodes a frame with
# ffmpeg and reads its text with tesseract. Both are optional; the intro scan
# and a taught credits window still work without them.
sub music_credits_tools() {
	my %found;
	for my $dir (split /:/, $ENV{PATH} // '') {
		next unless length $dir;
		$found{'ffmpeg'} = 1 if -x "$dir/ffmpeg";
		$found{'ffprobe'} = 1 if -x "$dir/ffprobe";
		$found{'tesseract'} = 1 if -x "$dir/tesseract";
	}
	return ($found{'ffmpeg'} && $found{'ffprobe'} && $found{'tesseract'}) ? 1 : 0;
}

# The self-heal for a season whose intro and credits are already learned: a
# video with no chapters asks for a chapters-only run, which leaves the windows
# alone. A movie in a library root reads its one file; a season reads the folder.
# The answer is the shape the client already polls, with `chapters_only` added.
sub music_intro_chapters_only_status($folder, $file, $credits_only, $base = undef) {
	my %out = ref $base eq 'HASH' ? %{$base} : ();
	delete $out{'reason'};
	$out{'ok'} = 1;
	$out{'chapters_only'} = 1;
	$out{'queued'} = $out{'queued'} || 0;
	$out{'scanning'} = $out{'scanning'} || 0;
	my $key = &music_intro_key($folder);
	my $running = length $key ? &cache_get({ app => 'music', context => 'intro_job', subcontext => $key }) : undef;
	if (ref $running eq 'HASH' && &music_intro_runner_alive($running)) {
		my $at = $running->{'at'} || 0;
		if ($at && $at > time - 3600) {
			return { %out, queued => 0, scanning => 1, &music_intro_progress_fields($running) };
		}
	}
	if (length $key && eval { &job_runner_pid('intro_detect_runner.pl', $folder) }) {
		return { %out, queued => 0, scanning => 1,
			state => 'scanning', phase => 'running', done => 0, total => 0, percent => 0,
			label => '', start => time, elapsed => 0, stalled => 0 };
	}
	if (&music_intro_detect_enqueue($folder, 0, $file, $credits_only, 1)) {
		return { %out, queued => 1, scanning => 0,
			state => 'scanning', phase => '', done => 0, total => 0, percent => 0,
			label => '', start => time, elapsed => 0, stalled => 0 };
	}
	return { %out, queued => 0, scanning => 0 };
}

sub music_intro_detect_status($folder, $file, $force, $credits_only = 0, $chapters_wanted = 0) {
	my $not_show = {
		ok => 1, queued => 0, cached => 0, credits_cached => 0, scanning => 0,
		season_learned => 0, file_cached => 0,
		reason => 'the file is not in a show folder',
	};
	return $not_show unless defined $folder && length $folder && -d $folder;
	my $key = &music_intro_key($folder);
	return $not_show unless length $key;
	my $credits_cached = &music_window_get('credits', { filename => $file }) ? 1 : 0;
	my $season = $credits_only ? $credits_cached : &music_intro_season_learned($folder);
	my $file_cached = &music_intro_learned($folder, $file) ? 1 : 0;
	# Chapters may be the only thing missing: a season learned before this pass
	# existed has its windows but no chapter row. Ask for a chapters-only run
	# unless the file was already read (the empty-list marker) or the setting is
	# off. The checks are defensive so a tree without the chapter module (a unit
	# test that loads only Intro.pm) simply treats chapters as already done.
	my ($chapters_needed, $chapters_scanned) = (0, 0);
	if ($chapters_wanted && eval { &music_chapters_enabled() }) {
		my $chapter_state = eval { &music_chapters_state({ filename => $file }) };
		if (ref $chapter_state eq 'HASH') {
			$chapters_scanned = $chapter_state->{'scanned'} ? 1 : 0;
			$chapters_needed = ($chapters_scanned || !eval { &music_chapters_video_file($file) }) ? 0 : 1;
		}
	}
	if ($credits_only && !$credits_cached && !&music_credits_tools()) {
		if ($chapters_needed) {
			return &music_intro_chapters_only_status($folder, $file, 1, {
				ok => 1, queued => 0, cached => 0, credits_cached => 0, scanning => 0,
				season_learned => 0, file_cached => 0, chapters_scanned => 0,
			});
		}
		return {
			ok => 1, queued => 0, cached => 0, credits_cached => 0, scanning => 0,
			season_learned => 0, file_cached => 0, chapters_scanned => 0,
			reason => 'credits detection needs ffmpeg, ffprobe and tesseract',
		};
	}
	if ($credits_only) {
		if ($credits_cached && !$force) {
			if ($chapters_needed) {
				return &music_intro_chapters_only_status($folder, $file, 1, {
					ok => 1, queued => 0, cached => 0, credits_cached => 1, scanning => 0,
					season_learned => 1, file_cached => 0, chapters_scanned => $chapters_scanned,
				});
			}
			return { ok => 1, queued => 0, cached => 0, credits_cached => 1, scanning => 0, season_learned => 1, file_cached => 0, chapters_scanned => $chapters_scanned };
		}
	}
	elsif ($file_cached && !$force) {
		if ($chapters_needed) {
			return &music_intro_chapters_only_status($folder, $file, 0, {
				ok => 1, queued => 0, cached => 1, credits_cached => $credits_cached, scanning => 0,
				season_learned => $season, file_cached => 1, chapters_scanned => $chapters_scanned,
			});
		}
		return { ok => 1, queued => 0, cached => 1, credits_cached => $credits_cached, scanning => 0, season_learned => $season, file_cached => 1, chapters_scanned => $chapters_scanned };
	}
	unless ($credits_only) {
		my $cached = &cache_get({ app => 'music', context => 'intro', subcontext => $key });
		if (!$force && ref $cached eq 'HASH' && scalar keys %{$cached}) {
			# The folder has already been scanned; this file got no window from it.
			# Do not queue another intro run, and do not claim it was found. A
			# missing chapter row still gets its own pass.
			if ($chapters_needed) {
				return &music_intro_chapters_only_status($folder, $file, 0, {
					ok => 1, queued => 0, cached => 0, credits_cached => $credits_cached, scanning => 0,
					season_learned => $season, file_cached => $file_cached, chapters_scanned => $chapters_scanned,
				});
			}
			return { ok => 1, queued => 0, cached => 0, credits_cached => $credits_cached, scanning => 0, season_learned => $season, file_cached => $file_cached, chapters_scanned => $chapters_scanned, reason => 'this season has already been scanned' };
		}
	}
	my $running = &cache_get({ app => 'music', context => 'intro_job', subcontext => $key });
	if (ref $running eq 'HASH' && !&music_intro_runner_alive($running)) {
		&cache_delete({ app => 'music', context => 'intro_job', subcontext => $key });
		$running = undef;
	}
	my $at = ref $running eq 'HASH' ? ($running->{'at'} || 0) : 0;
	if ($at && $at > time - ($force ? 60 : 3600)) {
		return { ok => 1, queued => 0, cached => 0, credits_cached => $credits_cached, scanning => 1, season_learned => $season, file_cached => $file_cached, chapters_scanned => $chapters_scanned, &music_intro_progress_fields($running) };
	}
	if (eval { &job_runner_pid('intro_detect_runner.pl', $folder) }) {
		return { ok => 1, queued => 0, cached => 0, credits_cached => $credits_cached, scanning => 1, season_learned => $season, file_cached => $file_cached, chapters_scanned => $chapters_scanned,
			state => 'scanning', phase => 'running', done => 0, total => 0, percent => 0, label => '',
			start => time, elapsed => 0, stalled => 0 };
	}
	my $queued = &music_intro_detect_enqueue($folder, $force, $file, $credits_only);
	if ($queued) {
		# The job has only just been created, so the first progress line has not
		# arrived yet; the player paints an estimating bar until it does.
		return {
			ok => 1, queued => 1, cached => 0, credits_cached => $credits_cached, scanning => 0,
			season_learned => $season, file_cached => $file_cached, chapters_scanned => $chapters_scanned,
			state => 'scanning', phase => '', done => 0, total => 0,
			percent => 0, label => '', start => time, elapsed => 0, stalled => 0,
		};
	}
	return { ok => 1, queued => 0, cached => 0, credits_cached => $credits_cached, scanning => 0, season_learned => $season, file_cached => $file_cached, chapters_scanned => $chapters_scanned };
}

# Forget a taught or learned window for one file. The detector's row is a map
# for the whole folder, so the file is removed from the map rather than from
# every episode of the show.
sub music_intro_forget($folder, $file) {
	&music_window_forget('intro', { filename => $file }) if defined $file && length $file;
	my $folder_key = &music_intro_key($folder);
	if (length $folder_key) {
		my $data = &cache_get({ app => 'music', context => 'intro', subcontext => $folder_key });
		if (ref $data eq 'HASH' && exists $data->{$file}) {
			delete $data->{$file};
			if (scalar keys %{$data}) {
				&cache_set({ app => 'music', context => 'intro', subcontext => $folder_key, warranty => '-6M' }, $data);
			}
			else {
				&cache_delete({ app => 'music', context => 'intro', subcontext => $folder_key });
			}
		}
	}
	return 1;
}

1;
