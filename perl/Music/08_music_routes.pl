package Manager;

use strict;
use warnings;
no warnings 'uninitialized';
use feature 'signatures';

use Mojo::JSON qw(decode_json encode_json);
use File::Basename qw(dirname);

our ($music_device, $music_config, $music_permissive);

# A scroll or a details press looks at the machine whose library is loaded, the
# same way /music/search does. The reply is handed back as text; the browser
# parses it as JSON. A failed relay answers an empty object rather than reading
# this machine's paths for a library that is not here.
sub music_window_relay($c, $settings) {
	return 0 unless (($settings->{'library'} // 'local') ne 'local' && ($c->param('remoted') // '') ne 'yes');
	my $rm = &subs::db_query('select * from remote_machines where uuid=? and connection=?', $settings->{'library'}, 'active')->hashes->[0];
	# a saved library with no live machine stays a remote view: answer nothing
	# rather than probing this machine's paths for files that are not here
	unless ($rm->{'uuid'}) { $c->render(text => '{}'); return 1; }
	$c->param('remote_uuid' => $rm->{'uuid'});
	$c->param('subprocess' => 'yes');
	my $result = &Manager::remote_relay_request($c);
	$c->render(text => (defined $result && length $result) ? $result : '{}');
	return 1;
}

Manager::app->routes->post('/music/search' => sub ($c) {
	my $title = 'music';
	my $search = lc $c->param('search');
	my $unlock = $c->param('unlock');
	my $window_maker = $c->param('window_maker');
	# the window's own unlock token, not the secret in settings: a fresh open
	# has none and lists no sealed track; the refresh after a phone signs does
	my $unlocked = &Manager::media_unlock_open($c, 'music') ? 1 : 0;
	# the lit folder buttons from the window, by location name, so the machine
	# that walks the folders looks in the ones the panel shows as on. No param
	# at all means the stored toggles still decide; an empty list means nothing
	# is lit and nothing is walked.
	my $folders = $c->param('folders');
	$folders = defined $folders ? (eval { return decode_json $folders } || []) : undef;
	my $new_settings = eval { return decode_json $c->param('new_settings') } || {};
	my $resizes = $c->param('resizes');
	my $misses = eval { return decode_json $c->param('misses') } || {};
	if (!$misses->{'video'}) {
		$misses->{'video'} = &subs::random_string_creator(25,"Aa");
	}
	# A relayed search is this window asking another machine for its library;
	# the answer is this window's, not that machine's. Writing the viewer's
	# shuffle, layout and search onto the host is how changing the laptop's
	# view changed the table's. Apply them to this render only.
	my $remote_render = (($c->param('remoted') // '') eq 'yes') ? 1 : 0;
	# A remote view is the host's own window asked for by its controller: the
	# host's saved search, artist and album stay in force, and its remembered
	# queue is the list. The controller's search and selections are not sent
	# over the host's own.
	my $remote_view = $c->param('remote_view') ? 1 : 0;
	# A Remote Music window is the face of the host's own Music app, so its
	# search is the host's search. The older "play a remote library here" view
	# only borrows the list and leaves the host's own search alone.
	my $remote_control = $c->param('remote_control') ? 1 : 0;
	# A controller that keeps its own window shell while showing a peer's
	# library asks for the remoted list without writing that library onto its
	# own settings: its shell stays local and its remote target stays set.
	my $keep_library = $c->param('keep_library') ? 1 : 0;
	# A controller drawing a peer's window keeps its own shape: a laptop must
	# not get the phone's stacked shelves just because the library lives there.
	my $mirror_phone;
	$mirror_phone = ($c->param('mirror_phone') ? 1 : 0)
		if $remote_render && defined $c->param('mirror_phone');
	unless ($remote_render) {
		foreach my $ns ( keys %{$new_settings} ) {
			&subs::setting_setter({ app => 'music', setting => $ns, value => $new_settings->{$ns} });
		}
	}


	my $port = $c->req->url->base->port;
	my $list = eval { return decode_json $c->param('list') } || [];
	my $now_playing = eval { return decode_json $c->param('now_playing') } || {};
	my $same_order = $c->param('same_order');
	&subs::cache_delete({ app => 'music', context => 'content' }) unless $remote_render || $unlocked;
	my $artist = $c->param('artist');
	my $album = $c->param('album');
	my $misc_settings = &Manager::misc_setting_list();
	$music_permissive = $unlocked;

	
	unless ($remote_render) {
		&subs::setting_setter({ app => 'music', setting => 'resizes', value => $resizes });
		&subs::setting_setter({ app => 'music', setting => 'album', value => $album });
		&subs::setting_setter({ app => 'music', setting => 'artist', value => $artist });
		&subs::setting_setter({ app => 'music', setting => 'search', value => $search });
		# the library choice rides in with the search: written as its own request it
		# raced the search, and whenever the search won it relayed to the old
		# machine again, which looked like being stuck on a remote library. It is a
		# local-machine choice, so it is not forwarded as new_settings.
		if (my $library = $c->param('library')) {
			&subs::setting_setter({ app => 'music', setting => 'library', value => $library }) unless $keep_library;
		}
	}
	my $settings = &subs::settings_grabber({ app => 'music' });
	if ($remote_render) {
		if ($remote_view) {
			$search = $settings->{'search'} // '';
			my $remembered = &music_queue_recall($settings, $unlocked, 1);
			if ($remembered && scalar @{$remembered->{'files'}}) {
				$list = $remembered->{'files'};
				$same_order = 1;
			}
			# The host's own player cache is what the controller is mirroring, so
			# its current row is marked here rather than by the controller's
			# (empty) now-playing.
			my $player = &subs::cache_get({ app => 'music', context => 'player' }) || {};
			if ($player->{'file'}) {
				$now_playing = { file => $player->{'file'}, key => ($player->{'key'} || '') };
			}
			$settings->{'search'} = $search;
		}
		else {
			foreach my $ns ( keys %{$new_settings} ) {
				$settings->{$ns} = $new_settings->{$ns};
			}
			$settings->{'resizes'} = $resizes if defined $resizes;
			$settings->{'album'} = $album if defined $album;
			$settings->{'artist'} = $artist if defined $artist;
			$settings->{'search'} = $search;
			# A Remote Music window's search is this machine's search: the
			# window it is driving is this Music app, so the word and the lit
			# shelves are written here. A cleared box then stays cleared when
			# the window is taken again, instead of the host's previous word
			# coming back. A borrowed library (remote_control off) leaves the
			# host's own view untouched, as it always has.
			if ($remote_control) {
				&subs::setting_setter({ app => 'music', setting => 'search', value => $search });
				&subs::setting_setter({ app => 'music', setting => 'artist', value => $artist });
				&subs::setting_setter({ app => 'music', setting => 'album', value => $album });
			}
		}
	}

	my $library_want = ($keep_library && defined $c->param('library') && length $c->param('library'))
		? $c->param('library')
		: ($settings->{'library'} // 'local');
	if ($library_want ne 'local' && $library_want ne 'none' && $c->param('remoted') ne 'yes') {
		$c->param('resizes' => undef);
		my $rm = &subs::db_query('select * from remote_machines where uuid=? and connection=?', $library_want, 'active')->hashes->[0];
		if ($rm->{'uuid'}) {
			$c->param('remote_uuid' => $rm->{'uuid'});
			$c->param('library_name' => &music_remote_label($rm));
			$c->param('subprocess' => 'yes');
			my $result = &Manager::remote_relay_request($c);
			if ($result =~ /music/gi) {
				# the relay hands the remote's reply back as a plain string; the
				# browser's search handler expects JSON, so put the content type
				# back or the response arrives as text and the list never reloads
				my $reply = eval { return decode_json $result };
				if ($reply && ref $reply eq 'HASH') {
					$c->render(json => $reply);
				}
				else {
					$c->render(text => $result);
				}
				return;
			}
		}
		else { &subs::setting_setter({ app => 'music', setting => 'library', value => 'local' }) unless $keep_library; $settings->{'library'} = 'local'; }
	}

	$settings->{'artist'} = eval { return decode_json $settings->{'artist'} } || [];
	$settings->{'album'} = eval { return decode_json $settings->{'album'} } || [];
	# A search writes the shell under the same video-keyed subcontext the
	# /manager/music read looks for; new_settings may have just changed it.
	my $content_cache = &music_content_cache_key(&subs::jawn_version() . ($unlocked ? '-unlocked' : '-locked'), $settings);
	# the window this render draws. A fresh search always starts at the top (the
	# shell it caches must carry the initial slice); the client asks for other
	# slices on its own route.
	my $window = { offset => 0, limit => $c->param('limit') };
	my $crate;
	if (scalar @{$list} > 0) {
		$crate = &song_maker({ c => $c, config => $music_config, port => $port, files => $list, settings => $settings, now_playing => $now_playing, same_order => $same_order, misc_settings => $misc_settings, window => $window });
	}
	else {
		$crate = &music_search({ c => $c, search => $search, now_playing => $now_playing, settings => $settings, port => $port, misc_settings => $misc_settings, folders => $folders, permissive => $unlocked, window => $window });
	}
	$crate->{'unlock'} = $unlocked ? $unlock : '';
	$crate->{'unlocked'} = $unlocked;
	# a search, a folder pick and a layout change all land here, and each of them
	# leaves a queue on the screen that a reopen should come back to
	my $queue_key = &music_queue_remember($crate, $settings, $unlocked);
	
	my @interface_color= qw/yellow green blue orange black fuschia pink navy purple brown/;
	my $random_number = rand(0..8);
	my $timestamp = &subs::rightNow();
	my $jmao = &subs::setting_grabber({ app => 'music', setting => 'mao' });
	$artist = eval { return decode_json $artist } || [];
	$album = eval { return decode_json $album } || [];
	$resizes = eval { return decode_json $resizes } || {};
	my $render_device = &subs::device_setter();
	$render_device = $mirror_phone ? 'mobile' : 'computer' if defined $mirror_phone;
	my $contents;
	if ($c->param('window_maker')) {
		$contents = $c->render_to_string(
			crate => $crate,
			interface_colour => $interface_color[$random_number],
			template => 'apps/music/music',
			window_maker => 'yes',
			folders => $misc_settings,
			device => $render_device,
			search => $search,
			resizes => $resizes,
			misses => $misses
		);
		my $website = &Manager::window_maker({ app => 'music', title => $title, contents => $contents }, $timestamp);
		# A remote view is the host's own window: its selected artists and albums
		# light the shelves. The controller's own selections describe its list.
		my $selected_artist = $remote_view ? ($crate->{'artist'} || []) : $artist;
		my $selected_album = $remote_view ? ($crate->{'album'} || []) : $album;
		$c->render(json => { artist => $selected_artist, album => $selected_album, search => $search, html => $website });
	}
	else {
		$contents = $c->render_to_string(
			template => 'apps/music/files',
			crate => $crate,
			search => $search,
			# the phone's own list (see apps/music/music.html.ep): this bare
			# fragment draws whatever the window would have, in the shape the
			# controller asked for
			phone => (($render_device // '') eq 'mobile') ? 1 : 0,
		);
		$c->render(text => $contents);
	}
	&subs::cache_set({ app => 'music', context => 'content', subcontext => ($content_cache . ($queue_key ? '-q' . $queue_key : '')) }, { contents => $contents }) unless $remote_render || $unlocked;
});

# One slice of the queue, for a scroll. The client sends back the manifest
# entries it already holds, so this never re-walks the library, and the reply
# carries only the rows asked for plus their enriched manifest entries. It
# must not touch the content cache or the saved settings: a scroll is a view,
# not a new search.
Manager::app->routes->post('/music/window' => sub ($c) {
	my $settings = &subs::settings_grabber({ app => 'music' });
	return if &music_window_relay($c, $settings);
	my $rows = &music_json_param($c, 'rows') || [];
	my $now_playing = &music_json_param($c, 'now_playing') || {};
	my $offset = $c->param('offset');
	$offset = 0 unless defined $offset && $offset =~ /^\d+$/;
	my $unlocked = &Manager::media_unlock_open($c, 'music') ? 1 : 0;
	my $payload = &music_window_songs($rows, {
		permissive => $unlocked,
		now_playing => $now_playing,
		remote_uuid => $c->param('remote_uuid'),
	});
	my $html = $c->render_to_string(
		template => 'apps/music/track_rows',
		songs => $payload->{'songs'},
		crate => { settings => $settings, remote_uuid => $c->param('remote_uuid') },
		offset => $offset,
	);
	$c->render(json => { html => $html, rows => $payload->{'rows'}, offset => $offset });
});

# The appointment name the player files a track under: the same cleaned
# artist - album - track join musicTitleMaker writes, so a count can find rows
# recorded before the digest existed.
sub music_appointment_name($f) {
	my $song = $f->{'display_track'} // '';
	my $drop_album = ($song =~ /^S\d{1,3}[EXM]\d{1,3}$/i) ? 1 : 0;
	my @kept;
	my @parts = ($f->{'display_artist'}, $f->{'display_album'}, $f->{'display_track'});
	for my $i (0 .. 2) {
		my $part = $parts[$i];
		next if !defined $part || $part eq '';
		next if $i == 1 && $drop_album;
		next if scalar @kept && lc($part) eq lc($kept[-1]);
		push @kept, $part;
	}
	return &subs::unformat_name(join(' - ', @kept));
}

# How often this track was played and how long it was watched. A play is a
# source='music' appointment; the same rows are found by content digest (which
# follows a moved file), then the media key, the path, or the title the row was
# filed under. Watched time is each row's span, less the pause a merged
# stop/start left in its data; an open row (playing now) is read to this moment,
# bounded by the track's own length so a stale row cannot claim days.
sub music_play_stats($f) {
	my $filename = $f->{'filename'} || $f->{'file'} || '';
	my $key = $f->{'file_uuid'} || '';
	my $digest = ($filename && -e $filename) ? (eval { &subs::music_media_digest($filename) } || '') : '';
	my $app = &music_appointment_name($f);
	my (@match, @args);
	if (length $filename) { push @match, 'file = ?'; push @args, $filename; }
	if (length $digest) { push @match, 'data like ?'; push @args, '%"digest":"' . $digest . '"%'; }
	if (length $key) { push @match, 'data like ?'; push @args, '%"media_key":"' . $key . '"%'; }
	if (length $app) { push @match, 'app = ?'; push @args, $app; }
	my $stats = { plays => 0, played_ms => 0 };
	return $stats unless scalar @match;
	my $rows = eval {
		return &subs::db_query('select timestamp, stop_timestamp, stop_seen, type, data from appointments where source = ? and (' . join(' or ', @match) . ')', 'music', @args)->hashes;
	} || [];
	my $now = &subs::rightNow();
	my $length_ms = (ref $f->{'info'} eq 'HASH' && $f->{'info'}->{'duration'}) ? int($f->{'info'}->{'duration'} * 1000) : 0;
	foreach my $row ( @{$rows} ) {
		my $start = int($row->{'timestamp'} // 0);
		next unless $start > 0;
		my $closed = (defined $row->{'stop_seen'} && length $row->{'stop_seen'});
		my $stop = (defined $row->{'stop_timestamp'} && $row->{'stop_timestamp'} =~ /^\d+$/) ? int($row->{'stop_timestamp'}) : undef;
		my $end = $closed ? $stop : $now;
		next unless defined $end;
		my $span = $end - $start;
		if (!$closed && $length_ms > 0 && $span > $length_ms) { $span = $length_ms; }
		next unless $span > 0;
		my $dat = (defined $row->{'data'} && length $row->{'data'}) ? eval { decode_json($row->{'data'}) } : undef;
		$dat = {} if $@ || ref $dat ne 'HASH';
		if ($dat->{'pause_ms'}) {
			my $pause = int($dat->{'pause_ms'} // 0);
			$span -= $pause if $pause > 0;
		}
		# A play counts only once it clears the floor - ten seconds watched or
		# ten percent of the file, whichever is lower - judged on the watched
		# reading when the row carries one, else on its watched span. A row
		# still open and never flagged played has not counted yet, and a
		# surviving legacy row under the floor (flagged on position alone)
		# does not count either.
		my $length_s = ($dat->{'dur_s'} || 0) + 0;
		$length_s = ($length_ms / 1000) if !$length_s && $length_ms > 0;
		my $need_s = $length_s > 0 ? (0.10 * $length_s > 10 ? 10 : 0.10 * $length_s) : 0;
		my $watched_s = (defined $dat->{'watched_s'} && $dat->{'watched_s'} =~ /\A-?\d+(?:\.\d+)?\z/)
			? $dat->{'watched_s'} + 0 : ($span > 0 ? $span / 1000 : 0);
		if ($need_s > 0 && $watched_s < $need_s) { next; }
		if (!$closed && !($dat->{'played'} && $dat->{'played'} == 1) && $need_s > 0) { next; }
		$stats->{'plays'}++;
		$stats->{'played_ms'} += $span if $span > 0;
	}
	return $stats;
}

# The details panel for one track, drawn on first press. Same partial the list
# used to include in every card, so the labels are still settled on the server
# and the words can never drift between the card and the panel.
Manager::app->routes->post('/music/details' => sub ($c) {
	my $settings = &subs::settings_grabber({ app => 'music' });
	return if &music_window_relay($c, $settings);
	my $entry = &music_json_param($c, 'row') || {};
	my $unlocked = &Manager::media_unlock_open($c, 'music') ? 1 : 0;
	my $f = &music_row_from_entry($entry);
	my $visible = length($f->{'filename'}) && &music_queue_file_visible($f->{'filename'}, $unlocked);
	my $ctx = &music_probe_context();
	$f = &music_song_probe($ctx, $f) if $visible;
	&music_flush_information($ctx);
	my $html = $visible
		? $c->render_to_string(
			template => 'apps/music/track_description',
			f => $f,
			play_stats => &music_play_stats($f),
			crate => { remote_uuid => $c->param('remote_uuid') },
		)
		: '';
	$c->render(json => { html => $html, row => $visible ? &music_manifest_entry($f, $c->param('remote_uuid')) : $entry });
});

# A taught or learned introduction for one video. The file is the authority for
# the folder: the client never names a directory, so a window can only be
# stored for a file the library would list. `detect` queues the season's audio
# detector and answers at once; the player polls /music/details for the result.
Manager::app->routes->post('/music/intro' => sub ($c) {
	my $settings = &subs::settings_grabber({ app => 'music' });
	return if &music_window_relay($c, $settings);
	my $action = lc($c->param('action') // '');
	my $file = $c->param('file') // '';
	my $unlocked = &Manager::media_unlock_open($c, 'music') ? 1 : 0;
	unless (length $file && &music_queue_file_visible($file, $unlocked)) {
		$c->render(json => { ok => 0, error => 'that file is not in this library' });
		return;
	}
	my $folder = dirname($file);
	# A window is either the introduction or the end credits. Both are stored the
	# same way, under the file's content digest and the archive's place key, so a
	# peer holding the same bytes finds them. An unknown kind is an introduction.
	my $kind = lc($c->param('kind') // 'intro');
	$kind = 'credits' if $kind eq 'credits';
	$kind = 'intro' if $kind ne 'credits';
	# The client may hand back the archive row's portable identity. It is only a
	# settings key, and a location the house does not know is ignored rather
	# than trusted as a path.
	my $location = $c->param('location') // '';
	my $relative = $c->param('relative') // '';
	my $digest = $c->param('digest') // '';
	$digest = '' unless $digest =~ /^[0-9a-f]{25}$/;
	my %locations = map { $_ => 1 } &subs::location_types();
	unless (length $location && $locations{$location} && length $relative) {
		$location = '';
		$relative = '';
	}
	# A local file's digest is checked against its bytes; an archive row has no
	# local bytes, so the digest its manifest carried is the only identity there.
	if (length $digest && -f $file) {
		my $local = &subs::music_media_digest($file);
		$digest = '' if length $local && $local ne $digest;
	}
	my $f = { filename => $file, location => $location, relative => $relative, digest => $digest };
	# The mark controls share this route: Drop a mark is a small write to the
	# same per-file key, and a separate path would only be a second door.
	if ($action eq 'mark') {
		my $mark_action = lc($c->param('mark_action') // '');
		my $time = $c->param('time');
		if ($mark_action eq 'clear') {
			&subs::music_marks_set($f, []);
		}
		elsif ($mark_action eq 'add' || $mark_action eq 'remove') {
			unless (defined $time && $time =~ /^\d+(?:\.\d+)?$/ && $time >= 0) {
				$c->render(json => { ok => 0, error => 'a mark needs a time in seconds' });
				return;
			}
			$mark_action eq 'add'
				? &subs::music_marks_add($f, $time)
				: &subs::music_marks_remove($f, $time);
		}
		else {
			$c->render(json => { ok => 0, error => 'choose add, remove or clear for a mark' });
			return;
		}
		$c->render(json => { ok => 1, marks => &subs::music_marks_get($f) });
		return;
	}
	if ($action eq 'cancel') {
		my $result = &subs::music_intro_cancel($folder, $file);
		$c->render(json => { %{$result}, folder => $folder });
		return;
	}
	if ($action eq 'detect') {
		# A show folder owns a season intro run. A file loose in a media root (a
		# movie in ~/Videos) would ask for a scan of every unrelated video there,
		# so only that file's end credits are read; the intro pass is skipped.
		my %root = map { &subs::home($_) } @{($music_config->{'folders'} || [])};
		my $credits_only = $root{$folder} ? 1 : 0;
		# The Learn button may force a run past the hour marker; the status
		# tells the player whether this file is cached, a run is in flight, or
		# this call queued one.
		my $force = $c->param('force') ? 1 : 0;
		# The player asks for a chapter pass when a video has none but its season
		# already has its windows, so the library runs only the subtitle pass.
		my $chapters = $c->param('chapters') ? 1 : 0;
		my $status = &subs::music_intro_detect_status($folder, $file, $force, $credits_only, $chapters);
		$c->render(json => { %{$status}, season_learned => ($status->{'season_learned'} ? 1 : 0), folder => $folder });
		return;
	}
	if ($action eq 'status') {
		# The client's frequent poll: report a running scan and change nothing,
		# so a queue is only ever created by detect.
		my %root = map { &subs::home($_) } @{($music_config->{'folders'} || [])};
		my $credits_only = $root{$folder} ? 1 : 0;
		my $status = &subs::music_intro_scan_status($folder, $file, $credits_only);
		$c->render(json => { %{$status}, season_learned => ($status->{'season_learned'} ? 1 : 0), folder => $folder });
		return;
	}
	if ($action eq 'clear') {
		&subs::music_window_forget($kind, $f);
		# The detector's cache is a foldered map; only an introduction has one.
		&subs::music_intro_forget($folder, $file) if $kind eq 'intro';
		$c->render(json => { ok => 1, $kind => undef });
		return;
	}
	if ($action eq 'set') {
		my $start = $c->param('start');
		my $end = $c->param('end');
		unless (defined $start && defined $end && $start =~ /^\d+(?:\.\d+)?$/ && $end =~ /^\d+(?:\.\d+)?$/ && $end > $start + 5) {
			$c->render(json => { ok => 0, error => "the $kind needs a start and an end at least five seconds apart" });
			return;
		}
		my $win = &subs::music_window_set($kind, $f, $start, $end, 'manual');
		unless ($win) {
			$c->render(json => { ok => 0, error => "the $kind could not be saved" });
			return;
		}
		$c->render(json => { ok => 1, $kind => $win });
		return;
	}
	$c->render(json => { ok => 0, error => 'unknown intro action' });
});

# The subtitle controls and the season generator. `status` is the player's
# read-only poll (the folder's sidecar counts, this file's readiness, and any
# running job); `prepare` is Always mode asking for this episode now; and
# `generate` starts, or reports, a run over the folder the playing episode is
# in. A file loose in a media root may still be prepared - a film deserves
# subtitles too - but only a show folder gets the season run.
Manager::app->routes->post('/music/subtitle' => sub ($c) {
	my $settings = &subs::settings_grabber({ app => 'music' });
	return if &music_window_relay($c, $settings);
	my $action = lc($c->param('action') // '');
	my $file = $c->param('file') // '';
	# The Quality picker's models are chosen before a run and are not a library
	# file, so these answer before the visibility guard. The download runs as a
	# Minion job; the client polls model_status while it arrives.
	if ($action eq 'model' || $action eq 'model_install' || $action eq 'model_status') {
		my $model = $c->param('model') // '';
		# tinyasr is a CPU engine with its own language packs, not a whisper
		# ggml file: choosing it succeeds only where it is installed.
		if ($model eq 'tinyasr') {
			my $installed = eval { &subs::tinyasr_available() } ? 1 : 0;
			unless ($installed) {
				$c->render(json => { ok => 0, error => 'tinyasr is not installed on this machine; run scripts/jawnos_deps.pl --extras-only --install --only=tinyasr' });
				return;
			}
			$c->render(json => { ok => 1, model => 'tinyasr', installed => 1, state => 'ready' });
			return;
		}
		my $spec = &subs::whisper_model_spec($model);
		unless ($spec) {
			$c->render(json => { ok => 0, error => 'that whisper model is not known' });
			return;
		}
		delete $spec->{'file'};
		delete $spec->{'url'};
		if ($action eq 'model_install') {
			my $status = &subs::whisper_model_install_start($model);
			$c->render(json => { ok => 1, model => $model, %{$spec}, %{$status} });
			return;
		}
		$c->render(json => { ok => 1, model => $model, %{$spec}, %{ &subs::whisper_model_status($model) } });
		return;
	}
	my $unlocked = &Manager::media_unlock_open($c, 'music') ? 1 : 0;
	unless (length $file && &music_queue_file_visible($file, $unlocked)) {
		$c->render(json => { ok => 0, error => 'that file is not in this library' });
		return;
	}
	my $folder = dirname($file);
	if ($action eq 'status') {
		my $status = &subs::music_subtitle_scan_status($folder, $file);
		$c->render(json => { %{$status}, ok => 1, folder => $folder });
		return;
	}
	if ($action eq 'cancel') {
		my $scope = lc($c->param('scope') // '');
		# An episode scope can mean "take this one back off the queue" while a
		# season run keeps going; only when there is no queued request does it
		# cancel the run in the folder.
		if ($scope eq 'episode' && &subs::music_subtitle_priority_drop($folder, $file)) {
			$c->render(json => { ok => 1, cancelled => 0, dropped => 1, folder => $folder });
			return;
		}
		my $result = &subs::music_subtitle_cancel($folder, $file);
		# The run that owned any remaining queue is gone, so the queued episodes
		# go with it instead of starting a run nothing asked for.
		&subs::music_subtitle_priority_clear($folder);
		$c->render(json => { %{$result}, folder => $folder });
		return;
	}
	if ($action eq 'prepare') {
		my $status = &subs::music_subtitle_prepare($file);
		$c->render(json => { %{$status}, folder => $folder });
		return;
	}
	if ($action eq 'generate') {
		# The scope says how far the press reaches: one episode, or the whole
		# season. The season button belongs to a show folder, not to the root that
		# holds every unrelated video, but a single episode may be transcribed
		# wherever it sits because the run is that file alone. Always mode still
		# prepares one film in a root too.
		my $force = $c->param('force') ? 1 : 0;
		my $scope = lc($c->param('scope') // '');
		my $one = ($scope eq 'episode') ? $file : undef;
		unless (defined $one && length $one) {
			my %root = map { &subs::home($_) } @{($music_config->{'folders'} || [])};
			if ($root{$folder}) {
				$c->render(json => {
					ok => 1, queued => 0, scanning => 0, done => 0,
					season_total => 0, season_ready => 0, season_missing => 0,
					file_ready => 0,
					whisper => &subs::whisper_available() ? 1 : 0,
					reason => 'the file is not in a show folder', folder => $folder,
				});
				return;
			}
		}
		my $status = &subs::music_subtitle_generate_status($folder, $one, $force);
		$c->render(json => { %{$status}, folder => $folder, scope => (defined $one && length $one) ? 'episode' : 'season' });
		return;
	}
	if ($action eq 'glossary') {
		# Ask the configured model for the show's canonical names and write
		# subtitles.glossary beside the episodes.
		my $force = $c->param('force') ? 1 : 0;
		# A domain sub is lazy: `defined &subs::...` is false until its module
		# has loaded, so ask the loader's map first. A tree without the module
		# answers plainly instead of dying.
		my $have_glossary = (subs->can('provides') && subs->provides('subtitle_glossary_generate'))
			|| defined &subs::subtitle_glossary_generate;
		unless ($have_glossary) {
			$c->render(json => { ok => 0, error => 'the glossary module is not installed' });
			return;
		}
		my $result = eval { &subs::subtitle_glossary_generate($folder, { force => $force }) };
		if ($@) {
			$c->render(json => { ok => 0, error => 'could not learn the names' });
			return;
		}
		$result = {} unless ref $result eq 'HASH';
		if (exists $result->{'ok'} && !$result->{'ok'}) {
			$c->render(json => {
				ok => 0, error => $result->{'error'} || 'could not learn the names', folder => $folder,
			});
			return;
		}
		my $source = $result->{'source'} // '';
		my $prompt = $result->{'prompt'} // '';
		my $path = $result->{'path'} // '';
		my $replacements = $result->{'replacements'};
		$replacements = ref $replacements eq 'ARRAY' ? scalar @{$replacements}
			: (defined $replacements ? int($replacements) : 0);
		my $message = ($source eq 'prompt')
			? 'Wrote a prompt-only glossary'
			: 'Learned ' . $replacements . ' name' . ($replacements == 1 ? '' : 's') . ' for this show';
		$c->render(json => {
			ok => 1, path => $path, source => $source, prompt => $prompt,
			replacements => $replacements, message => $message, folder => $folder,
		});
		return;
	}
	$c->render(json => { ok => 0, error => 'unknown subtitle action' });
});

Manager::app->routes->post('/music/folder_toggle' => sub($c) {
	my $timestamp = $c->param('timestamp');
	my $location = $c->param('location');
	my $status = $c->param('status');
	# A relayed click is the viewer's choice, not the library host's: the host
	# is asked for its folders already, so its own saved buttons must not move.
	my $remote_render = (($c->param('remoted') // '') eq 'yes') ? 1 : 0;
	&subs::setting_setter({ app => 'music_folder_toggle', setting => $location, value => $status, timestamp => $timestamp }) unless $remote_render;
	# the toggle flips the local button and also steers the scanning of the
	# machine whose library is loaded, so a remote library gets the same click
	my $settings = &subs::settings_grabber({ app => 'music' });
	if ($settings->{'library'} ne 'local' && $c->param('remoted') ne 'yes') {
		my $rm = &subs::db_query('select * from remote_machines where uuid=? and connection=?', $settings->{'library'}, 'active')->hashes->[0];
		if ($rm->{'uuid'}) {
			$c->param('remote_uuid' => $rm->{'uuid'});
			$c->param('subprocess' => 'yes');
			my $result = &Manager::remote_relay_request($c);
			if ($result && $result =~ /^\s*(on|off)\s*$/) {
				$c->render(text => $result);
				return;
			}
		}
	}
	my $setting = &subs::setting_grabber({ app => 'music_folder_toggle', setting => $location });
	$setting = $status if $remote_render;
	$c->render(text => $setting);
});

# Whether a listing also carries what the archives hold. Like the folder
# toggles, it steers the machine whose library is loaded, so a remote library
# gets the same choice.
Manager::app->routes->post('/music/archive_toggle' => sub($c) {
	my $status = $c->param('status');
	my $remote_render = (($c->param('remoted') // '') eq 'yes') ? 1 : 0;
	&subs::setting_setter({ app => 'music', setting => 'archive', value => $status, timestamp => $c->param('timestamp') }) unless $remote_render;
	my $settings = &subs::settings_grabber({ app => 'music' });
	if ($settings->{'library'} ne 'local' && $c->param('remoted') ne 'yes') {
		my $rm = &subs::db_query('select * from remote_machines where uuid=? and connection=?', $settings->{'library'}, 'active')->hashes->[0];
		if ($rm->{'uuid'}) {
			$c->param('remote_uuid' => $rm->{'uuid'});
			$c->param('subprocess' => 'yes');
			my $result = &Manager::remote_relay_request($c);
			if ($result && $result =~ /^\s*(on|off)\s*$/) {
				$c->render(text => $result);
				return;
			}
		}
	}
	$c->render(text => $remote_render ? $status : &subs::setting_grabber({ app => 'music', setting => 'archive' }));
});

Manager::app->routes->post('/music/audio_output_select' => sub ($c) {
	my $output = $c->param('output');
	my $state = $c->param('state') // 'off';
	$state = 'off' unless $state =~ /^(?:off|on|stereo|left|right)$/;
	my $mao = eval { return decode_json &subs::setting_grabber({ app => 'music', setting => 'mao' }) } || {};
	$mao->{$output} = $state;
	my $jmao = encode_json $mao;
	&subs::setting_setter({ app => 'music', setting => 'mao', value => $jmao });
	$c->render(json => $mao);
});

# The Audio drawer belongs to this machine even when the library is remote: it
# is rendered from this machine's settings and output list, so a remote render of
# the Music window (which would carry the remote's mao) never supplies it.
Manager::app->routes->get('/music/video/outputs' => sub ($c) {
	unless ($c->session('authentication') eq 'approved') { $c->rendered(403); return; }
	my $video = eval { return decode_json(&subs::setting_grabber({ app => 'music', setting => 'video' }) // '') } || {};
	$c->render(json => { machines => &music_video_machines(), settings => $video, me => &music_video_local_enabled(), mvo => &music_video_settings() });
});

Manager::app->routes->get('/music/audio' => sub ($c) {
	my $settings = &subs::settings_grabber({ app => 'music' });
	my $jmao = $settings->{'mao'};
	my $mao = eval { return decode_json $jmao } || {};
	my $eq = eval { return decode_json($settings->{'equalizer'} // '') } || {};
	my $video = eval { return decode_json($settings->{'video'} // '') } || {};
	my $mvo = eval { return decode_json($settings->{'mvo'} // '') } || {};
	my $html = $c->render_to_string(
		template => 'apps/music/audio',
		folders => &Manager::misc_setting_list(),
		device => &subs::device_setter(),
		mao => $mao,
		jmao => $jmao,
		settings => $settings,
		video_machines => &music_video_machines(),
		mvo => $mvo,
		crate => { settings => $settings }
	);
	$c->render(json => { html => $html, equalizer => $eq, video => $video, mvo => $mvo, mao => $mao, video_machines => &music_video_machines(), video_me => &music_video_local_enabled() });
});

Manager::app->routes->get('/music/configuration' => sub ($c) {
	my $returner = {};
	my $settings = &subs::settings_grabber({ app => 'music' });
	my $jmao = $settings->{'mao'};
	# the panel belongs to this machine even when the library does not: it is
	# rendered from the local settings, and the loaded remote is shown by name
	# rather than as a bare uuid
	my $remote_uuid = $c->param('remote_uuid');
	my $remote_hostname;
	if ($remote_uuid) {
		my $rm = &subs::db_query('select * from remote_machines where uuid=?', $remote_uuid)->hashes->[0];
		$remote_hostname = $rm->{'hostname'} if $rm;
	}
	$returner->{'html'} = $c->render_to_string(
		template => 'apps/music/configuration',
		folders => &Manager::misc_setting_list(),
		device => &subs::device_setter(),
		mao => eval { return decode_json $jmao } || {},
		jmao => $jmao,
		settings => $settings,
		crate => { remote_uuid => $remote_uuid, remote_hostname => $remote_hostname, settings => $settings }
	);
	$c->render(json => $returner);
});

1;
