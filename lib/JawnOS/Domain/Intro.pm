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

# What the person taught for this file. One row per file, so two episodes
# whose cold opens are different lengths can still each be skipped correctly.
sub music_intro_manual($file) {
	my $key = &music_intro_key($file);
	return undef unless length $key;
	my $value = &setting_grabber({ app => 'music_intro', setting => $key });
	return undef unless defined $value && length $value;
	my $intro = eval { JSON::PP->new->decode($value) };
	return undef unless ref $intro eq 'HASH';
	return &music_intro_normalise($intro, 'manual');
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
	my $manual = &music_intro_manual($file);
	return $manual if $manual;
	my $chapter = &music_intro_from_chapters($info);
	return $chapter if $chapter;
	my $learned = &music_intro_learned($folder, $file);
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

# The Minion job body. The detector is a script so it can be run by hand on a
# laptop too; this is the same command the worker runs, once per show folder.
# STDERR carries one JSON progress object per line while STDOUT carries the
# final report, so both are read at once rather than risking a full pipe.
sub music_intro_detect_job($job, $args) {
	my $folder = ref $args eq 'HASH' ? ($args->{'folder'} || '') : '';
	unless (length $folder && -d $folder) {
		&cache_delete({ app => 'music', context => 'intro_job', subcontext => &music_intro_key($folder) }) if length $folder;
		$job->finish({ ok => 0, error => 'the show folder is not here' });
		return;
	}
	my $key = &music_intro_key($folder);
	my $start = Time::HiRes::time();
	my $output = '';

	my $err = gensym;
	my ($in, $out, $pid);
	my $opened = eval {
		$pid = open3($in, $out, $err, $^X, 'scripts/intro_detect.pl', '--json', '--progress', $folder);
		1;
	};
	unless ($opened && $pid) {
		&cache_delete({ app => 'music', context => 'intro_job', subcontext => $key }) if length $key;
		$job->finish({ ok => 0, error => 'could not start the intro detector' });
		return;
	}
	close $in;
	binmode $out;
	binmode $err;

	my $select = IO::Select->new($out, $err);
	my $out_fd = fileno($out);
	my $errbuf = '';
	my $last_write = 0;
	my $last_phase = '';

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
		my $percent = $total > 0 ? int($done / $total * 1000) / 10 : 0;
		my $ok = eval {
			&cache_set(
				{ app => 'music', context => 'intro_job', subcontext => $key, warranty => '-1h' },
				{
					at      => int($now),
					start   => int($start),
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
	# A final progress line may arrive without its newline before the pipe closes.
	if (length $errbuf) {
		my $p = eval { JSON::PP->new->decode($errbuf) };
		$write_progress->($p) if ref $p eq 'HASH';
	}
	waitpid($pid, 0);
	my $status = $? >> 8;

	my $result = eval { JSON::PP->new->decode($output || '') };
	unless ($status == 0 && ref $result eq 'HASH' && $result->{'ok'}) {
		# The detector failed to run, so its row must go: a status route that
		# kept answering "scanning" would have the player poll a dead scan.
		&cache_delete({ app => 'music', context => 'intro_job', subcontext => $key }) if length $key;
		my $error = (ref $result eq 'HASH' && $result->{'error'}) ? $result->{'error'} : 'the intro detector failed';
		$job->finish({ ok => 0, error => $error });
		return;
	}

	my $episodes = (ref $result->{'episodes'} eq 'ARRAY') ? $result->{'episodes'} : [];
	my $written = &music_intro_cache_write($folder, $episodes);
	$job->finish({
		ok => 1,
		episodes => $written,
		skipped => ($result->{'skipped'} || ''),
		error => ($result->{'error'} || ''),
	});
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
sub music_intro_scan_status($folder, $file) {
	my $idle = { ok => 1, state => 'idle', season_learned => 0, cached => 0, file_cached => 0 };
	return $idle unless defined $folder && length $folder && -d $folder;
	my $key = &music_intro_key($folder);
	return $idle unless length $key;
	my $file_cached = &music_intro_learned($folder, $file) ? 1 : 0;
	my $flags = {
		season_learned => &music_intro_season_learned($folder),
		cached         => $file_cached,
		file_cached    => $file_cached,
	};
	my $running = &cache_get({ app => 'music', context => 'intro_job', subcontext => $key });
	return { %{$idle}, %{$flags} } unless ref $running eq 'HASH';
	my $at = $running->{'at'} || 0;
	return { %{$idle}, %{$flags} } unless $at && $at > time - 3600;
	return { ok => 1, &music_intro_progress_fields($running), %{$flags} };
}

# Find a show's intro once, in the background. A one-hour marker stops a
# second job when the window is opened repeatedly before the first finishes. A
# manual force may ask again while that marker is fresh, but not more than once
# a minute, so a held button cannot fill the queue. A forced ask also ignores
# the folder cache: that is the re-learn, and the job overwrites the windows.
sub music_intro_detect_enqueue($folder, $force) {
	return 0 unless defined $folder && length $folder && -d $folder;
	my $key = &music_intro_key($folder);
	return 0 unless length $key;
	unless ($force) {
		my $cached = &cache_get({ app => 'music', context => 'intro', subcontext => $key });
		return 0 if ref $cached eq 'HASH' && scalar keys %{$cached};
	}
	my $running = &cache_get({ app => 'music', context => 'intro_job', subcontext => $key });
	my $at = ref $running eq 'HASH' ? ($running->{'at'} || 0) : 0;
	my $floor = $force ? 60 : 3600;
	return 0 if $at && $at > time - $floor;
	&cache_set({ app => 'music', context => 'intro_job', subcontext => $key, warranty => '-1h' }, { at => time });
	my $id = eval { &minion_grabber()->enqueue('music_intro_detect' => [ { folder => $folder } ] => { attempts => 1 }) };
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
sub music_intro_detect_status($folder, $file, $force) {
	my $not_show = {
		ok => 1, queued => 0, cached => 0, scanning => 0,
		season_learned => 0, file_cached => 0,
		reason => 'the file is not in a show folder',
	};
	return $not_show unless defined $folder && length $folder && -d $folder;
	my $key = &music_intro_key($folder);
	return $not_show unless length $key;
	my $season = &music_intro_season_learned($folder);
	my $file_cached = &music_intro_learned($folder, $file) ? 1 : 0;
	if ($file_cached && !$force) {
		return { ok => 1, queued => 0, cached => 1, scanning => 0, season_learned => $season, file_cached => 1 };
	}
	my $cached = &cache_get({ app => 'music', context => 'intro', subcontext => $key });
	if (!$force && ref $cached eq 'HASH' && scalar keys %{$cached}) {
		# The folder has already been scanned; this file got no window from it.
		# Do not queue another run, and do not claim it was found.
		return { ok => 1, queued => 0, cached => 0, scanning => 0, season_learned => $season, file_cached => $file_cached, reason => 'this season has already been scanned' };
	}
	my $running = &cache_get({ app => 'music', context => 'intro_job', subcontext => $key });
	my $at = ref $running eq 'HASH' ? ($running->{'at'} || 0) : 0;
	if ($at && $at > time - ($force ? 60 : 3600)) {
		return { ok => 1, queued => 0, cached => 0, scanning => 1, season_learned => $season, file_cached => $file_cached, &music_intro_progress_fields($running) };
	}
	my $queued = &music_intro_detect_enqueue($folder, $force);
	if ($queued) {
		# The job has only just been created, so the first progress line has not
		# arrived yet; the player paints an estimating bar until it does.
		return {
			ok => 1, queued => 1, cached => 0, scanning => 0,
			season_learned => $season, file_cached => $file_cached,
			state => 'scanning', phase => '', done => 0, total => 0,
			percent => 0, label => '', start => time, elapsed => 0, stalled => 0,
		};
	}
	return { ok => 1, queued => 0, cached => 0, scanning => 0, season_learned => $season, file_cached => $file_cached };
}

# Forget a taught or learned window for one file. The detector's row is a map
# for the whole folder, so the file is removed from the map rather than from
# every episode of the show.
sub music_intro_forget($folder, $file) {
	my $key = &music_intro_key($file);
	&setting_setter({ app => 'music_intro', setting => $key, value => '' }) if length $key;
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
