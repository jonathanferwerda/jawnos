package Manager;
use strict;
use warnings;
no warnings 'uninitialized';
use feature 'signatures';

use List::Util qw(shuffle);
use File::Find;
use Digest::SHA qw(sha256_hex);
use Mojo::JSON qw(decode_json);

our ($music_thumb_files);

# How many cards one render draws. The window is a view of the queue, not the
# queue itself: song_maker describes every queued file in the manifest but
# probes (ffprobe, folder scans) and draws only this many. The client asks for
# the next window as it scrolls.
our $music_window_limit = 60;

# The whole library is the queue now: a render describes every file the walk
# found and draws only the window near the viewport. There is no max_files cap.

# Which slice of the ordered queue this render draws. The queue is the capped,
# ordered list; offset 0 is its first row. A request asking for a window past
# the end simply gets no rows (the total in the reply tells the client so).
sub music_window_window($data) {
	my $win = (ref $data->{'window'} eq 'HASH') ? $data->{'window'} : {};
	my $offset = $win->{'offset'};
	$offset = 0 unless defined $offset && $offset =~ /^\d+$/;
	my $limit = $win->{'limit'};
	$limit = $music_window_limit unless defined $limit && $limit =~ /^\d+$/ && $limit > 0;
	# a scroll asks for at most a few screens; refuse a request that would turn
	# the window back into the whole list
	$limit = 500 if $limit > 500;
	return ($offset, $limit);
}

sub music_song_key($f) {
	return '' unless ref $f eq 'HASH';
	return $f->{'file_uuid'} || $f->{'filename'} || $f->{'file'} || '';
}

# A track's identity is the place it lives, not a fresh random string. The
# client keys the queue, the playing row and the saved position on file_uuid,
# so it must come back the same from one render to the next. A random one made
# every re-render look like a different list: treeMaker could not match the old
# queue keys, fell back to the whole list, and the restored player advanced
# from the top (the second row) instead of the track after the one it was
# playing. The machine is part of the identity so two peers holding the same
# path are still two tracks.
# The path is a character string: the walk decodes UTF-8 names (process_file)
# and a JSON param arrives decoded. Digest::SHA hashes bytes, and handing it a
# string with a code point above 255 croaks "Wide character in subroutine
# entry" - which is how a single non-ASCII track name (a curly apostrophe was
# enough) turned every whole-library render into a 500. Encode to UTF-8 first:
# it is a no-op on a byte string, so an already-encoded path keeps its hash.
sub music_track_uuid($remote_uuid, $path) {
	my $identity = join "\x1f", ($remote_uuid // ''), ($path // '');
	utf8::encode($identity);
	return substr(sha256_hex($identity), 0, 21);
}

# The picture a card and the theatre draw, as a URL the client can put in src.
# Audio uses the album's cover; a video uses its own poster frame.
sub music_song_thumb($f, $remote_uuid) {
	my $remote = defined $remote_uuid ? $remote_uuid : ($f->{'remote_uuid'} // '');
	my $suffix = length $remote ? '&remote_uuid=' . &subs::url_escape_utf8($remote) : '';
	if (($f->{'type'} // '') eq 'audio') {
		my $thumb = (ref $f->{'thumbs'} eq 'ARRAY' && scalar @{$f->{'thumbs'}}) ? $f->{'thumbs'}->[0] : '';
		return '' unless length $thumb;
		return '/file_open?file=' . &subs::url_escape_utf8($thumb) . $suffix;
	}
	my $info = ref $f->{'info'} eq 'HASH' ? $f->{'info'} : {};
	if (($f->{'type'} // '') eq 'video' && $info->{'duration'} && $info->{'height'}) {
		return '/file_open?file=' . &subs::url_escape_utf8($f->{'filename'})
			. '&thumb=ya&duration=' . &subs::url_escape_utf8($info->{'duration'}) . $suffix;
	}
	return '';
}

# The chapters a card and the theatre draw. A file's own probe chapters are the
# authority; when it has none, the chapter pass's subtitle-derived list (stored by
# content digest under the same portable keys as a window) fills the row. Audio
# rows never read it: the strip is a video thing.
sub music_row_chapters($f) {
	return $f unless ref $f eq 'HASH';
	return $f unless (($f->{'type'} // '') eq 'video');
	my $info = ref $f->{'info'} eq 'HASH' ? $f->{'info'} : {};
	my $probe = ref $info->{'chapters'} eq 'ARRAY' ? $info->{'chapters'} : [];
	return $f if scalar @{$probe};
	my $state = &subs::music_chapters_state($f);
	$f->{'chapters'} = $state->{'chapters'} if ref $state eq 'HASH' && scalar @{ $state->{'chapters'} || [] };
	$f->{'chapters_scanned'} = 1 if ref $state eq 'HASH' && $state->{'scanned'};
	return $f;
}

# The compact description of one track. The queue is made of these, not of the
# rendered cards: a scroll can replace every card without changing this list,
# and the player's next/previous/restore all read it. Only the fields a card
# and the player need are carried, so 5,000 rows stay small.
sub music_manifest_entry($f, $remote_uuid) {
	my $info = ref $f->{'info'} eq 'HASH' ? $f->{'info'} : {};
	my $entry = {
		key => &music_song_key($f),
		file => $f->{'filename'} || '',
		file_uuid => $f->{'file_uuid'} || '',
		type => $f->{'type'} || '',
		app => $f->{'app'} || '',
		remote_uuid => (defined $f->{'remote_uuid'} && length $f->{'remote_uuid'}) ? $f->{'remote_uuid'} : ($remote_uuid // ''),
		computer_name => $f->{'computer_name'} || '',
		colour => $f->{'colour'} || '',
		dark_colour => $f->{'dark_colour'} || '',
		artist_name => $f->{'artist_name'} || '',
		album_name => $f->{'album_name'} || '',
		artist_folder => $f->{'artist_folder'} || '',
		album_folder => $f->{'album_folder'} || '',
		song => $f->{'song'} || '',
		full_title => $f->{'full_title'} || '',
		formatted_name => $f->{'formatted_name'} || '',
		display_artist => $f->{'display_artist'} || '',
		display_album => $f->{'display_album'} || '',
		display_track => $f->{'display_track'} || '',
		display_code => $f->{'display_code'} || '',
		display_meta => $f->{'display_meta'} || '',
		duration => defined $info->{'duration'} ? $info->{'duration'} : '',
		thumb => &music_song_thumb($f, $remote_uuid),
		chapters => (ref $f->{'chapters'} eq 'ARRAY') ? $f->{'chapters'}
			: ((ref $info->{'chapters'} eq 'ARRAY') ? $info->{'chapters'} : []),
		chapters_scanned => $f->{'chapters_scanned'} ? 1 : 0,
		archive => $f->{'archive'} ? 1 : 0,
		probed => $f->{'probed'} ? 1 : 0,
		# The archive's portable identity and content digest travel with the row:
		# the client hands them back when it teaches a window or a mark, and an
		# archive viewer without the bytes can still find what its host learned.
		location => $f->{'location'} || '',
		relative => $f->{'relative'} || '',
		digest => $f->{'digest'} || '',
	};
	# A season's rows draw a tile from one cached montage sheet. Only a probed
	# (or archived) entry carries the layout, because a folder listing is not
	# free and only the drawn window is probed.
	$entry->{'montage'} = $f->{'montage'} if ref $f->{'montage'} eq 'HASH';
	# Only a probed or archived row carries its facts. An unprobed row is
	# described from its path; the window that draws it fills the rest in.
	$entry->{'info'} = $info if $f->{'probed'} || $f->{'archive'};
	$entry->{'noise'} = $f->{'noise'} if ref $f->{'noise'} eq 'HASH' && scalar keys %{$f->{'noise'}};
	$entry->{'intro'} = $f->{'intro'} if ref $f->{'intro'} eq 'HASH';
	$entry->{'credits'} = $f->{'credits'} if ref $f->{'credits'} eq 'HASH';
	$entry->{'marks'} = (ref $f->{'marks'} eq 'ARRAY') ? $f->{'marks'} : [];
	return $entry;
}

sub music_probe_context {
	return { file_information => {}, thumb_cache => {}, archive => {} };
}

# What a file really is, once it has been probed. An extension is only a guess:
# .webm, .weba, .ogg, .opus and .aac can carry sound alone. A file the path
# called video that has no video stream but a duration is audio. A probe that
# proved neither (a failed read) leaves the path's guess alone, so a broken
# probe never silently becomes a track. Only the drawn window and the playing
# track are probed, so the cheap path stays cheap.
sub music_probe_effective_type($type, $info) {
	return $type unless defined $type && $type eq 'video';
	return $type unless ref $info eq 'HASH';
	my $has_video = 0;
	foreach my $dim ( qw(width height) ) {
		my $value = $info->{$dim};
		$has_video = 1 if defined $value && $value =~ /\A\d+\z/ && $value > 0;
	}
	return $type if $has_video;
	my $has_sound = (defined $info->{'duration'} && $info->{'duration'} =~ /\d/);
	return $has_sound ? 'audio' : $type;
}

# The kind a journal recording was filed as, read for the one track that is
# playing. The appointments.file column is a JSON list, so the path's slashes
# arrive escaped and a whole-path match misses; the base name carries no slash
# and is what the list holds. One lookup per render, never one per library row.
sub music_now_playing_type($file) {
	return undef unless defined $file && length $file && !ref $file;
	my $base = $file;
	$base =~ s{.*/}{}s;
	return undef unless length $base;
	my $row = eval {
		&subs::db_query(
			"select type from appointments where instr(coalesce(file,''), ?) > 0 and type in ('audio','video') order by cast(timestamp as integer) desc limit 1",
			$base
		)->hash;
	};
	return undef unless ref $row eq 'HASH';
	my $type = $row->{'type'} // '';
	return ($type eq 'audio' || $type eq 'video') ? $type : undef;
}

# The one write back to the ffprobe cache: only folders this render actually
# probed are touched, so walking a window never rewrites the whole library.
sub music_flush_information($ctx) {
	foreach my $finfo ( keys %{ $ctx->{'file_information'} || {} } ) {
		&subs::cache_set({ app => 'music', context => 'file_information', subcontext => $finfo, warranty => '-6M' }, $ctx->{'file_information'}->{$finfo});
	}
}

# The cheap half: everything the path and the archive manifest already say.
# No ffprobe, no folder scan. This is what makes a 5,000-track manifest cheap
# enough to build on every render.
sub music_row_new($path, $ctx, $archive_row, $noise) {
	my @t = split '/', $path;
	my $base = $t[-1];
	# An encrypted file is still the media it wraps: a trailing .enc is not
	# part of its name or its kind. Without this every .mp3.enc was typed as a
	# video and took the theatre and subtitle path instead of the audio one.
	my $media = $base;
	$media =~ s/\.enc$//i;
	# do not let a capture from an earlier match become the extension: in this
	# loop no match used to leave $1 holding the caller's directory capture,
	# which then made every video look like audio
	my $extension = '';
	if ($media =~ s/(\.(?:mp3|m4a|wav|flac|ogg|oga|opus|aac|aiff|aif|wma|m4b|mp2|mka|spx|weba))$//gi) { $extension = $1; }
	my $stem = $media;
	my $type;
	if ($archive_row) { $type = ($archive_row->{'type'} eq 'video') ? 'video' : 'audio'; }
	elsif ($extension) { $type = 'audio'; }
	else { $type = 'video'; }

	my $tree = $ctx->{'tree'} || {};
	# The inventory description the search and the shelves have always kept.
	$tree->{lc $stem} = $t[-3];
	$tree->{lc $stem} .= "\n" . $t[-2] if $t[-2];
	$tree->{lc $stem} .= "\n" . $tree->{lc $stem};
	$ctx->{'tree'} = $tree;

	my @ancestors = @t;
	pop @ancestors;
	my $album_folder = join '/', @ancestors;
	pop @ancestors;
	my $artist_folder = join '/', @ancestors;

	my $app = &subs::unformat_name($t[-2]);
	$app = $t[-2] if $base =~ /\.enc$/gi;

	my $remote_uuid = $archive_row ? ($archive_row->{'remote_uuid'} // '') : '';

	my $f = {
		filename => $path,
		file => $path,
		type => $type,
		track => $stem,
		extension => $extension,
		artist => $t[-3],
		artist_name => $t[-3],
		artist_folder => $artist_folder,
		album => $t[-2],
		album_name => $t[-2],
		app => $app,
		album_folder => $album_folder,
		folder_artist_key => $t[-3],
		folder_album_key => $t[-2],
		thumbs => [],
		info => {},
		song => $t[-1],
		full_title => $stem,
		formatted_name => &subs::format_name(join '.', $stem),
		track_number => 0,
		file_uuid => &music_track_uuid($remote_uuid, $path),
		description => $tree->{lc $stem},
		computer_name => $ctx->{'computer_name'} || '',
		colour => $ctx->{'background_colour'} || '',
		dark_colour => $ctx->{'dark_background_colour'} || '',
		noise => $noise || {},
		archive => $archive_row ? 1 : 0,
		probed => 0,
	};
	if ($archive_row) {
		# nothing here to probe: the manifest carried the facts, and the tags
		# keep the shape the rest of the code and the template expect
		$f->{'info'} = $archive_row->{'info'} || {};
		$f->{'info'}->{'tags'} = {} unless ref $f->{'info'}->{'tags'};
		$f->{'remote_uuid'} = $archive_row->{'remote_uuid'};
		$f->{'archive_host'} = $archive_row->{'remote_hostname'};
		$f->{'location'} = $archive_row->{'location'} if defined $archive_row->{'location'};
		$f->{'relative'} = $archive_row->{'relative'} if defined $archive_row->{'relative'};
		# Older manifests have no digest; the place key still finds a window
		# taught on the drive's own machine.
		$f->{'digest'} = $archive_row->{'digest'} if defined $archive_row->{'digest'} && length $archive_row->{'digest'};
	}
	&music_row_labels($f);
	return $f;
}

# Settle the three words a card draws. Called once from the path and again
# after a probe, because a tag may name the track better than the path does.
sub music_row_labels($f) {
	my $labels = &music_media_labels($f, $f->{'noise'} || {});
	$f->{'display_artist'} = $labels->{'artist'};
	$f->{'display_album'} = $labels->{'album'};
	$f->{'display_track'} = $labels->{'track'};
	$f->{'display_code'} = $labels->{'code'};
	$f->{'display_meta'} = $labels->{'meta'};
	$f->{'formatted_name'} = $labels->{'track'} if length $labels->{'track'};
	return $f;
}

# The expensive half: the folder's cover, ffprobe, and the tags. Only the
# window that is drawn (and the track that is playing) pays for this.
sub music_song_probe($ctx, $f) {
	if ($f->{'archive'}) {
		# The bytes are elsewhere, so nothing is probed; the windows and marks
		# still come from the shared settings, keyed by the manifest's digest
		# or by the archive's portable place.
		my $info = ref $f->{'info'} eq 'HASH' ? $f->{'info'} : {};
		if (($f->{'type'} // '') eq 'video') {
			$f->{'intro'} = &subs::music_intro_lookup($f, $info);
			$f->{'credits'} = &subs::music_credits_lookup($f, $info);
			&music_row_chapters($f);
		}
		$f->{'marks'} = &subs::music_marks_get($f);
		return $f;
	}
	my $filename = $f->{'filename'};
	# a stale manifest can name a file the library no longer holds; do not
	# spend an ffprobe on a ghost
	return $f unless $filename && -e $filename;

	# A sealed file is never probed, so its kind comes from the record that made
	# it. For the track that is playing, the journal appointment is the authority
	# - one cheap lookup, keyed by the file, never one per library row.
	if (($ctx->{'now_playing_file'} // '') eq $filename && length $filename) {
		my $np_type = $ctx->{'now_playing_type'} // '';
		$f->{'type'} = $np_type if $np_type eq 'audio' || $np_type eq 'video';
	}

	if (($f->{'type'} // '') eq 'audio') {
		my $folder = $f->{'album_folder'} || '';
		unless (exists $ctx->{'thumb_cache'}->{$folder}) {
			$music_thumb_files = [];
			find(\&process_thumbfile, $folder) if length $folder && -d $folder;
			$ctx->{'thumb_cache'}->{$folder} = [ @{ $music_thumb_files || [] } ];
		}
		$f->{'thumbs'} = [ @{ $ctx->{'thumb_cache'}->{$folder} } ];
	}

	if ($filename !~ /\.enc$/gi) {
		my $folder = $f->{'artist_folder'} || '';
		unless (exists $ctx->{'file_information'}->{$folder}) {
			$ctx->{'file_information'}->{$folder} = &subs::cache_get({ app => 'music', context => 'file_information', subcontext => $folder }) || {};
		}
		my $file_information = $ctx->{'file_information'}->{$folder};
		# A cached answer is only reused when it carries the facts a card draws.
		# Entries written by a failed probe ({ chapters => undef }) were truthy
		# and stayed for ever, hiding every thumbnail in the folder.
		if (&subs::music_info_usable($file_information->{$filename})) {
			$f->{'info'} = $file_information->{$filename};
		}
		else {
			# The raw path: file_media_information quotes it for ffprobe itself.
			# Passing terminal_name's backslash-escaped path made the two quoting
			# layers fight (a space became \\ inside ffprobe's own quotes), so
			# every re-probe failed on a name with a space, a bracket or an
			# apostrophe.
			$f = &subs::file_media_information($f, $filename);
			if (&subs::music_info_usable($f->{'info'})) {
				$file_information->{$filename} = $f->{'info'};
			}
			else {
				# do not store a failed probe: the next render tries again
				delete $file_information->{$filename};
				$f->{'info'} = {};
			}
		}
		# The extension is a guess; the probe is the authority. A name that says
		# video can wrap sound alone (an audio-only WebM, Ogg, Opus or AAC), so a
		# probe that finds no video stream but a duration has proven it audio. This
		# runs on the cached answer too, so a row stays audio once it has been read.
		my $effective = &music_probe_effective_type($f->{'type'}, $f->{'info'});
		$f->{'type'} = $effective if defined $effective && $effective ne ($f->{'type'} // '');
		my $tags = (ref $f->{'info'} eq 'HASH' && ref $f->{'info'}->{'tags'} eq 'HASH') ? $f->{'info'}->{'tags'} : {};
		foreach my $i ( qw/artist album track genre title date composer publisher lyrics lyrics-eng/ ) {
			if ($i =~ /lyrics/ && $tags->{$i}) {
				$f->{'lyrics'} = $tags->{$i};
				$f->{'lyrics'} =~ s/\\\n|\\\r/<br>/gi;
			}
			else {
				$f->{$i} = $tags->{$i} if $tags->{$i};
			}
		}
	}
	# A video may already know its introduction: a chapter that names it,
	# what the person taught for this file, or the season detector's shared
	# audio. This is the only place the window enters the queue entry.
	$f->{'intro'} = &subs::music_intro_lookup($f, $f->{'info'})
		if (($f->{'type'} // '') eq 'video');
	$f->{'credits'} = &subs::music_credits_lookup($f, $f->{'info'})
		if (($f->{'type'} // '') eq 'video');
	&music_row_chapters($f);
	# Marks are chapters the person dropped; a track's own probe never carries
	# them, so they are read from the same shared settings as a window. An audio
	# row off the current track is read by its path and archive place only: the
	# content digest would read part of every track in a scroll. The playing
	# track and every video do pay for it, so another machine's marks are found.
	my $deep_marks = (($f->{'type'} // '') eq 'video') ? 1 : 0;
	$deep_marks = 1 if defined $ctx->{'now_playing_file'} && length $ctx->{'now_playing_file'}
		&& $ctx->{'now_playing_file'} eq $filename;
	$f->{'marks'} = &subs::music_marks_get($f, $deep_marks);
	$f->{'probed'} = 1;
	&music_row_labels($f);
	# A folder of episodes shares one montage sheet, so the row carries its tile
	# instead of a per-row /file_open poster request. A miss stays pending and
	# the client asks /manager/music_montage until the background job is done.
	# A `defined &` check cannot be the gate: Declarations.pm only
	# forward-declares the helper, so it stays undefined in the live worker until
	# the first call loads Part38 through AUTOLOAD. Ask the Manager index, which
	# names every helper AUTOLOAD can resolve and is absent in a standalone Music
	# test that must not call a helper it does not have.
	my $montage_helper = do {
		no warnings 'once';
		exists $JawnOS::Manager::Index::SUB{'music_montage_row'};
	};
	if ($montage_helper
		&& ($f->{'type'} // '') eq 'video' && !$f->{'archive'} && !length($f->{'remote_uuid'} // '')) {
		my $montage = &music_montage_row($f);
		$f->{'montage'} = $montage if ref $montage eq 'HASH';
	}
	return $f;
}

# Rebuild one track from its manifest entry. The client hands entries back for
# a scroll, so the server never re-walks the library to draw the next slice.
sub music_row_from_entry($entry) {
	my $file = $entry->{'file'} || $entry->{'filename'} || '';
	return {
		filename => $file,
		file => $file,
		file_uuid => $entry->{'file_uuid'} || '',
		type => $entry->{'type'} || '',
		app => $entry->{'app'} || '',
		remote_uuid => $entry->{'remote_uuid'} || '',
		computer_name => $entry->{'computer_name'} || '',
		colour => $entry->{'colour'} || '',
		dark_colour => $entry->{'dark_colour'} || '',
		artist_name => $entry->{'artist_name'} || '',
		album_name => $entry->{'album_name'} || '',
		artist_folder => $entry->{'artist_folder'} || '',
		album_folder => $entry->{'album_folder'} || '',
		song => $entry->{'song'} || '',
		full_title => $entry->{'full_title'} || '',
		formatted_name => $entry->{'formatted_name'} || '',
		display_artist => $entry->{'display_artist'} || '',
		display_album => $entry->{'display_album'} || '',
		display_track => $entry->{'display_track'} || '',
		display_code => $entry->{'display_code'} || '',
		display_meta => $entry->{'display_meta'} || '',
		info => (ref $entry->{'info'} eq 'HASH' ? $entry->{'info'} : {}),
		thumbs => [],
		noise => (ref $entry->{'noise'} eq 'HASH' ? $entry->{'noise'} : {}),
		archive => $entry->{'archive'} ? 1 : 0,
		probed => $entry->{'probed'} ? 1 : 0,
		location => $entry->{'location'} || '',
		relative => $entry->{'relative'} || '',
		digest => $entry->{'digest'} || '',
		intro => (ref $entry->{'intro'} eq 'HASH' ? $entry->{'intro'} : undef),
		credits => (ref $entry->{'credits'} eq 'HASH' ? $entry->{'credits'} : undef),
		marks => (ref $entry->{'marks'} eq 'ARRAY' ? $entry->{'marks'} : []),
		chapters_scanned => $entry->{'chapters_scanned'} ? 1 : 0,
		montage => (ref $entry->{'montage'} eq 'HASH' ? $entry->{'montage'} : undef),
	};
}

# One JSON value the window handed back as a form param. Mojolicious decodes a
# form value to text, but Mojo::JSON reads UTF-8 bytes: one accented title in
# the slice made decode_json die, the route answered an empty slice, and the
# client mounted it - the list went blank on the first scroll and only a fresh
# search brought it back. Encode before decoding, the same guard a route that
# reads a JSON param by hand already uses.
sub music_json_param($c, $name) {
	my $raw = $c->param($name);
	return undef unless defined $raw && length $raw;
	$raw = "$raw";
	utf8::encode($raw) if utf8::is_utf8($raw);
	return eval { return decode_json($raw) };
}

# The rows a scroll asks for: the client hands back the manifest entries it
# already holds, so the server renders only that slice and returns the enriched
# entries (labels, duration, thumb, chapters) for the client's queue.
sub music_window_songs($rows, $data) {
	my $ctx = $data->{'context'} || &music_probe_context();
	my $now_playing = $data->{'now_playing'} || {};
	# The playing track's kind is worth one lookup: a sealed recording is never
	# probed, so the appointment that filed it is the only cheap authority.
	if (($now_playing->{'file'} // '') =~ /\S/ && !defined $ctx->{'now_playing_file'}) {
		$ctx->{'now_playing_file'} = $now_playing->{'file'};
		$ctx->{'now_playing_type'} = &music_now_playing_type($now_playing->{'file'});
	}
	my $remote_uuid = $data->{'remote_uuid'};
	# a window is a few screens; do not let one request turn into a whole
	# library of probes
	my @wanted = @{ (ref $rows eq 'ARRAY') ? $rows : [] };
	@wanted = @wanted[0 .. 499] if scalar @wanted > 500;
	my (@songs, @out);
	# A scroll hands back the entries it already holds. Probe them in small
	# batches and write each batch to the cache: a request that is slow (or
	# killed) must not lose every probe and redo them on the next scroll.
	my $since_flush = 0;
	foreach my $entry ( @wanted ) {
		next unless ref $entry eq 'HASH';
		my $file = $entry->{'file'} || $entry->{'filename'} || '';
		next unless length $file;
		# never probe a path the queue would not have listed
		next unless &music_queue_file_visible($file, $data->{'permissive'} ? 1 : 0);
		my $f = &music_row_from_entry($entry);
		$f = &music_song_probe($ctx, $f);
		$f->{'playing'} = 'yes' if $now_playing->{'file'} && $now_playing->{'file'} eq $f->{'filename'};
		push @songs, $f;
		push @out, &music_manifest_entry($f, $remote_uuid);
		if (++$since_flush >= 8) { &music_flush_information($ctx); $since_flush = 0; }
	}
	&music_flush_information($ctx);
	return { songs => \@songs, rows => \@out };
}

sub song_maker($data) {
	my $files = $data->{'files'};
	my $settings = $data->{'settings'};
	my $now_playing = $data->{'now_playing'} || {};
	my $c = $data->{'c'};
	my $misc_settings = $data->{'misc_settings'};
	my $port = $data->{'port'};
	my $config = $data->{'config'};
	my $archive = $data->{'archive'} || {};
	my @local_files;
	my $background_colour = &subs::config_reader()->{'manager'}->{'background_colour'} || &subs::setting_grabber({ app => 'misc', setting => 'manager_background_colour'});
	# the track cards wear the manager's colour; on a dark desk they wear its
	# dark counterpart, so a light manager colour does not glare through the music
	my $dark_background_colour = &subs::dark_colour_for($background_colour);
	my $computer_name = &subs::config_reader()->{'name'} || &subs::setting_grabber({ app => 'me', setting => 'computer_name' });
	my ($cache_artists,$cache_albums);
	if ($data->{'settings'}->{'all_albums'} eq 'yes') {
		$cache_albums = &subs::cache_get({ app => 'music', context => 'albums' }) || {};
	}
	if ($data->{'settings'}->{'all_artists'} eq 'yes') {
		$cache_artists = &subs::cache_get({ app => 'music', context => 'artists' }) || {};
	}

	if ($data->{'same_order'} != 1) {
		if ($settings->{'shuffle'} eq 'on') {
			@local_files = shuffle(@{$files});
		}
		else {
			@local_files = sort @{$files};
		}
	}
	else {
		@local_files = @{$files};
	}
	my $remote_uuid = $c ? $c->param('remote_uuid') : undef;
	my $ctx = &music_probe_context();
	$ctx->{'tree'} = &subs::inventory_grabber();
	$ctx->{'computer_name'} = $computer_name;
	$ctx->{'background_colour'} = $background_colour;
	$ctx->{'dark_background_colour'} = $dark_background_colour;
	# The playing track's kind is worth one lookup: a sealed recording is never
	# probed, so the appointment that filed it is the only cheap authority.
	if (($now_playing->{'file'} // '') =~ /\S/) {
		$ctx->{'now_playing_file'} = $now_playing->{'file'};
		$ctx->{'now_playing_type'} = &music_now_playing_type($now_playing->{'file'});
	}
	my $artists = {};
	my $albums = {};
	my $songs = [];
	my @manifest;
	my @queue;
	my $current_track;

	# Which slice this render draws, and (for that slice plus the playing
	# track) which rows are worth probing.
	my ($window_offset, $window_limit) = &music_window_window($data);

	# A local copy is the one the person wants; the archive is the fallback for
	# what is not on this disk. Both are in the queue; only the window near the
	# viewport is probed and drawn.
	if ($now_playing->{'file'}) {
		unshift @local_files, $now_playing->{'file'} unless grep { $_ eq $now_playing->{'file'} } @local_files;
	}

	# A tag repeated through one folder is part of the release, not the track
	# (GalaxyTV, SAiNTS, 2CH). Work it out per folder, so one show's group tag
	# is never applied to a track from another show.
	my %noise_by_folder;
	my %files_by_folder;
	foreach my $path ( @local_files ) {
		my ($dir) = $path =~ m{^(.*)/[^/]*$};
		$dir = '' unless defined $dir;
		push @{$files_by_folder{$dir}}, $path;
	}
	foreach my $dir ( keys %files_by_folder ) {
		$noise_by_folder{$dir} = &music_common_noise($files_by_folder{$dir});
	}

	# A window of a slow season must persist what it has learned as it goes.
	my $probed_since_flush = 0;

	for (my $n = 0; $n <= $#local_files; $n++) {
		my $path = $local_files[$n];
		last unless defined $path;
		# an archived track is not on this disk: the manifest already said what
		# it is, and its machine is where the player fetches the bytes from
		my $archive_row = $archive->{$path};
		unless ($archive_row || -e $path) {
			next;
		}
		my ($dir) = $path =~ m{^(.*)/[^/]*$};
		$dir = '' unless defined $dir;
		my $f = &music_row_new($path, $ctx, $archive_row, $noise_by_folder{$dir} || {});

		my $q = scalar @manifest;
		my $in_window = ($q >= $window_offset && $q < $window_offset + $window_limit) ? 1 : 0;
		my $is_now = ($now_playing->{'file'} && $now_playing->{'file'} eq $f->{'filename'}) ? 1 : 0;
		$f = &music_song_probe($ctx, $f) if ($in_window || $is_now);
		if ($in_window || $is_now) {
			# Write each batch of probes as it finishes: a slow AVI window must
			# not lose its work (and re-probe the same season) when the request
			# is killed or a later row is slow.
			if (++$probed_since_flush >= 8) {
				&music_flush_information($ctx);
				$probed_since_flush = 0;
			}
		}
		if ($is_now) {
			$current_track = $q;
			$f->{'playing'} = 'yes';
		}

		push @queue, $f->{'filename'};
		push @manifest, &music_manifest_entry($f, $remote_uuid);
		push @{$songs}, $f if $in_window;

		my $artist_key = $f->{'folder_artist_key'};
		my $album_key = $f->{'folder_album_key'};
		$artists->{$artist_key}->{'path'} = $f->{'artist_folder'};
		push @{$artists->{$artist_key}->{'tracks'}}, $f;
		$albums->{$album_key}->{'path'} = $f->{'album_folder'};
		push @{$albums->{$artist_key}->{'tracks'}}, $f;

		if ($data->{'settings'}->{'all_artists'} eq 'yes') {
			$cache_artists->{lc $f->{'artist'}} = { path => $f->{'artist_folder'}, artist => $f->{'artist'} };
		}
		if ($data->{'settings'}->{'all_albums'} eq 'yes') {
			$cache_albums->{lc $f->{'album'}} = { path => $f->{'album_folder'}, album => $f->{'album'} };
		}
	}
	&music_flush_information($ctx);
	if ($data->{'settings'}->{'all_artists'} eq 'yes') {
		&subs::cache_set({ app => 'music', context => 'artists' }, $cache_artists);
		$artists = $cache_artists;
	}
	if ($data->{'settings'}->{'all_albums'} eq 'yes') {
		&subs::cache_set({ app => 'music', context => 'albums' }, $cache_albums);
		$albums = $cache_albums;
	}

	# A token over the ordered queue: the client uses it to tell a real list
	# change from a scroll that merely swapped the rendered slice.
	my $queue_join = join("\x01", @queue);
	my ($queue_sum, $queue_len) = (0, 0);
	foreach my $ch ( split //, $queue_join ) {
		$queue_sum = ($queue_sum * 31 + ord($ch)) % 4294967296;
		$queue_len++;
	}

	my $crate = {
		config => $config,
		remote_uuid => $remote_uuid,
		library_name => &music_library_label($settings, $c),
		current_track => $current_track,
		artist => $settings->{'artist'},
		album => $settings->{'album'},
		artists => $artists,
		albums => $albums,
		# songs is the drawn slice; manifest is the whole ordered queue. The
		# player and the queue saver read the manifest, never the slice.
		songs => $songs,
		manifest => \@manifest,
		queue => \@queue,
		queue_total => scalar @manifest,
		queue_token => sprintf('%08x%08x', $queue_len % 4294967296, $queue_sum),
		window_offset => $window_offset,
		window_limit => $window_limit,
		settings => $settings,
	};
	return $crate;
}

1;
