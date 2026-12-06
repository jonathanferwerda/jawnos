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
use JSON::PP ();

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
sub music_intro_detect_job($job, $args) {
	my $folder = ref $args eq 'HASH' ? ($args->{'folder'} || '') : '';
	unless (length $folder && -d $folder) {
		&cache_delete({ app => 'music', context => 'intro_job', subcontext => &music_intro_key($folder) }) if length $folder;
		$job->finish({ ok => 0, error => 'the show folder is not here' });
		return;
	}
	my $output = '';
	if (open(my $pipe, '-|', $^X, 'scripts/intro_detect.pl', '--json', $folder)) {
		local $/;
		$output = <$pipe>;
		close $pipe;
	}
	my $result = eval { JSON::PP->new->decode($output || '') } || {};
	my $episodes = (ref $result eq 'HASH' && ref $result->{'episodes'} eq 'ARRAY') ? $result->{'episodes'} : [];
	my $written = &music_intro_cache_write($folder, $episodes);
	$job->finish({
		ok => 1,
		episodes => $written,
		skipped => ($result->{'skipped'} || ''),
		error => ($result->{'error'} || ''),
	});
}

# Find a show's intro once, in the background. A one-hour marker stops a
# second job when the window is opened repeatedly before the first finishes. A
# manual force may ask again while that marker is fresh, but not more than once
# a minute, so a held button cannot fill the queue.
sub music_intro_detect_enqueue($folder, $force) {
	return 0 unless defined $folder && length $folder && -d $folder;
	my $key = &music_intro_key($folder);
	return 0 unless length $key;
	my $cached = &cache_get({ app => 'music', context => 'intro', subcontext => $key });
	return 0 if ref $cached eq 'HASH' && scalar keys %{$cached};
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
sub music_intro_detect_status($folder, $file, $force) {
	my $not_show = { ok => 1, queued => 0, cached => 0, scanning => 0, reason => 'the file is not in a show folder' };
	return $not_show unless defined $folder && length $folder && -d $folder;
	my $learned = &music_intro_learned($folder, $file);
	return { ok => 1, queued => 0, cached => 1, scanning => 0 } if $learned;
	my $key = &music_intro_key($folder);
	return $not_show unless length $key;
	my $cached = &cache_get({ app => 'music', context => 'intro', subcontext => $key });
	if (ref $cached eq 'HASH' && scalar keys %{$cached}) {
		# The folder has already been scanned; this file got no window from it.
		# Do not queue another run, and do not claim it was found.
		return { ok => 1, queued => 0, cached => 0, scanning => 0, reason => 'this season has already been scanned' };
	}
	my $running = &cache_get({ app => 'music', context => 'intro_job', subcontext => $key });
	my $at = ref $running eq 'HASH' ? ($running->{'at'} || 0) : 0;
	if ($at && $at > time - ($force ? 60 : 3600)) {
		return { ok => 1, queued => 0, cached => 0, scanning => 1 };
	}
	my $queued = &music_intro_detect_enqueue($folder, $force);
	return { ok => 1, queued => $queued ? 1 : 0, cached => 0, scanning => 0 };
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
