package subs;

# Media and documents: how many photos the house holds, what the last drawing
# was, and the next episode of a show. The fast path calls this before history,
# so a photo count is not read as a visit. A question it cannot answer from the
# house's own records returns undef and the Guide keeps the turn.
#
# This is a natural-language funnel, not a command parser: several phrasings
# reach each intent, and an album or count that does not resolve to exactly one
# answer is left to the Guide rather than guessed. The count reads the same
# `appointments` rows the Gallery reads (an image appointment's `file` list), and
# the drawing reads the same marker session rows `GET /manager/marker/session/list`
# serves. "Next episode" needs a current track and a remembered queue: the
# queue is cached by the Music window and the current track is read from the
# player cache the browser writes (app=music, context=player). A caller may name
# the current track itself; when neither knows it, the resolver declines rather
# than guessing.
use strict;
use warnings;
use utf8;
use feature 'signatures';
no warnings 'experimental::signatures';

use Mojo::JSON qw(decode_json);
use Scalar::Util qw(blessed);

my %MEDIA_IMAGE_EXT = map { $_ => 1 } qw(jpg jpeg png gif webp avif bmp tif tiff heic heif);
my %MEDIA_VIDEO_EXT = map { $_ => 1 } qw(mp4 m4v mkv webm mov wmv avi mpg mpeg ogv 3gp 3g2 ts m2ts mts);

# The scope words that name no file: connectives and the intent verbs a
# "last/first episode" question carries. They are dropped before a token has to
# appear in a path, so "of the" cannot hide a show the library holds.
my %MEDIA_SCOPE_STOP = map { $_ => 1 }
	qw( of the a an to in on at from play start open begin please
	    last latest final newest most recent first earliest opening beginning
	    episode episodes track tracks song songs video videos one );

# The ordered files a "last/first episode" question plays, and the show words to
# name in the reply. The queue is the Music window's remembered one (or a
# caller's), whose walk order is the album/episode order. No current track is
# needed: the person named an end of the run, not a position in it, so the scope
# is only the show or season named in the words. A scope that matches nothing is
# a decline, never a guess.
my $media_episode_scope = sub {
	my ($low, $meta) = @_;
	$meta ||= {};
	my $queue = $meta->{'queue'};
	if (ref $queue ne 'ARRAY') {
		my $remembered = eval { &subs::cache_get({ app => 'music', context => 'queue' }) };
		$queue = $remembered->{'files'} if ref $remembered eq 'HASH' && ref $remembered->{'files'} eq 'ARRAY';
	}
	return undef unless ref $queue eq 'ARRAY' && @{$queue};
	my @files = grep { defined $_ && length $_ } @{$queue};
	return undef unless @files;

	# "<episode> of <scope>" names the run; otherwise the whole words are the
	# scope. The intent is dropped so "play the last episode" scopes to all.
	my $scope = '';
	if ($low =~ /\b(?:episodes?|tracks?|songs?|videos?|one)\s+(?:of|from|in|at|on)\s+(?:the\s+)?(.+?)\s*[?.!]*$/) {
		$scope = $1;
	}
	my $scoped_words = length $scope ? $scope : $low;
	if (length $scope) {
		$scoped_words =~ s/\b(?:the|a|an)\b/ /g;
	}
	else {
		$scoped_words =~ s/\b(?:play|start|open|begin|please|the|a|an|last|latest|final|newest|most|recent|first|earliest|opening|beginning|episodes?|tracks?|songs?|videos?|one)\b/ /g;
	}
	$scoped_words =~ s/\s+/ /g;
	$scoped_words =~ s/^\s+|\s+$//g;

	# what the reply calls the run: the season and a leading article are not
	# part of the show's name
	my $show = $scoped_words;
	$show =~ s/^\s*season\s+[a-z0-9]+\s*(?:of|in|from|at|on)?\s*//i;
	$show =~ s/^\s*(?:the|my|our)\s+//i;
	$show =~ s/\s*[?.!]+$//;
	$show =~ s/\s+/ /g;
	$show =~ s/^\s+|\s+$//g;

	# A season is a numbered phrase, not a loose number: \"season 2\" must not
	# match the second episode of season 1. Pull it out before tokens are
	# matched and require the phrase itself in the path.
	my $season = '';
	if ($scoped_words =~ /\bseason\s+([a-z0-9]+)\b/i) {
		$season = lc($1);
		$scoped_words =~ s/\bseason\s+[a-z0-9]+\b/ /gi;
	}

	# every significant word must appear as a whole token in a file's path
	my @want = grep { length && !$MEDIA_SCOPE_STOP{$_} } split ' ', &_media_name_key($scoped_words);
	my @scoped;
	if (@want || length $season) {
		foreach my $file ( @files ) {
			my $have = ' ' . &_media_name_key($file) . ' ';
			my $all = 1;
			if (length $season && index($have, ' season ' . $season . ' ') < 0) { $all = 0; }
			if ($all) {
				for my $word ( @want ) {
					if (index($have, ' ' . $word . ' ') < 0) { $all = 0; last; }
				}
			}
			push @scoped, $file if $all;
		}
	}
	else {
		@scoped = @files;
	}
	return undef unless @scoped;
	return { show => $show, files => \@scoped };
};

# The spoken media resolver. Returns { handled => 1, kind => 'media', ... } for
# a question it can answer from the person's own records, undef for everything
# else. Its callers are voice_funnel_fast and GET /manager/help/media.
sub voice_media_answer($text, $meta = {}) {
	$meta ||= {};
	my $low = lc(defined $text ? $text : '');
	$low =~ s/[\x{2018}\x{2019}]/'/g;
	$low =~ s/\s+/ /g;
	$low =~ s/^\s+|\s+$//g;
	return undef unless length $low;

	my $answer = &_media_count_answer($low, $meta);
	return $answer if $answer;
	$answer = &_media_next_answer($low, $meta);
	return $answer if $answer;
	if ($low =~ /\b(?:last|latest|final|newest|most\s+recent)\b/
		&& $low =~ /\bepisodes?\b/) {
		$answer = &_media_last_answer($low, $meta);
		return $answer if $answer;
	}
	if ($low =~ /\b(?:first|earliest|opening|beginning)\b/
		&& $low =~ /\bepisodes?\b/) {
		$answer = &_media_first_answer($low, $meta);
		return $answer if $answer;
	}
	$answer = &_media_drawing_answer($low, $meta);
	return $answer if $answer;
	# Wave 3's media rows. A read runs through the app's declared action and
	# answers now; a write is staged for the next "yes" by the same bridge, so
	# the resolver never claims an action it did not perform.
	$answer = &_media_now_playing($low, $meta);
	return $answer if $answer;
	$answer = &_media_queue_next($low, $meta);
	return $answer if $answer;
	$answer = &_media_subtitles($low, $meta);
	return $answer if $answer;
	$answer = &_media_normalize($low, $meta);
	return $answer if $answer;
	$answer = &_media_fullscreen($low, $meta);
	return $answer if $answer;
	$answer = &_media_output($low, $meta);
	return $answer if $answer;
	$answer = &_media_gallery_sort($low, $meta);
	return $answer if $answer;
	$answer = &_media_gallery_archive($low, $meta);
	return $answer if $answer;
	$answer = &_media_studio_last_song($low, $meta);
	return $answer if $answer;
	$answer = &_media_latency($low, $meta);
	return $answer if $answer;
	return undef;
}

# ---- how many photos -------------------------------------------------------
# "How many photos do I have?", "how many pictures are there?", "how many photos
# from the cottage?" The total is over the visible image files the Gallery would
# list; a named album narrows it. Two media kinds in one question, or an album
# that matches zero or several apps, is ambiguous and returns undef.
sub _media_count_answer($low, $meta) {
	return undef unless $low =~ /\bhow many\b|\bnumber of\b|\bcount of\b/;
	my %kind;
	$kind{'image'} = 1 if $low =~ /\b(?:photos?|pictures?|pics?|images?|snaps?|photographs?)\b/;
	$kind{'video'} = 1 if $low =~ /\b(?:videos?|clips?|movies?)\b/;
	return undef unless scalar keys %kind;
	return undef if scalar keys %kind > 1;
	my $media = (keys %kind)[0];

	my $scope = &_media_scope_word($low);
	my $rows = &_media_rows($media);
	my $device = $meta->{'chip_id'} // '';
	my %albums;
	my %labels;
	my $total = 0;
	foreach my $row ( @{$rows} ) {
		next unless &_media_row_visible($row, $device);
		my $app = $row->{'app'} // '';
		next unless length $app;
		my @files = @{ &_media_files($row) };
		my $count = 0;
		foreach my $file ( @files ) {
			next unless ref $file eq 'HASH';
			next unless &_media_file_kind($file, $media) eq $media;
			$count++;
		}
		next unless $count;
		$albums{$app} += $count;
		$labels{$app} //= &_media_album_label($app);
		$total += $count;
	}

	my $album;
	if (length $scope) {
		my @match = grep {
			&_media_album_match($scope, $_, $labels{$_}, \@{ &_media_rows_files($rows, $_) })
		} sort keys %albums;
		return undef unless scalar @match == 1;
		$album = $match[0];
		$total = $albums{$album};
	}
	return undef unless $total > 0;

	my $noun = &_media_noun($media, $total);
	my $where = defined $album ? ' from ' . ($labels{$album} // $album) : '';
	my $speech = 'You have ' . &_media_number($total) . ' ' . $noun . $where . '.';
	return {
		handled => 1, kind => 'media', mode => 'count', media => $media,
		count => $total, album => (defined $album ? $album : ''), speech => $speech,
	};
}

# ---- the next episode ------------------------------------------------------
# "Play the next episode", "next episode of <show>", "what's after this episode".
# The Music window remembers its ordered queue and writes the current track to
# the player cache (`file`, plus its `key`); a caller may name the current track
# itself for a test. A current track that is not in the queue is a decline, never
# a guess. The answer carries the ordered remainder in `play`, so the caller can
# act as well as speak.
sub _media_next_answer($low, $meta) {
	return undef unless $low =~ /\bnext\s+(?:episode|track|song|video|one)\b/
		|| $low =~ /\b(?:play|start)\s+the\s+next\b/
		|| $low =~ /\bafter\s+this\s+(?:episode|track|song|video|one)\b/;
	my $show = '';
	$show = $1 if $low =~ /\bnext\s+(?:episode|track|song|video|one)\s+of\s+(?:the\s+)?(.+?)\s*[?.!]*$/;
	$show = $1 if !length $show && $low =~ /\bnext\s+(?:episode|track|song|video|one)\s+(?:from|in|at)\s+(?:the\s+)?(.+?)\s*[?.!]*$/;
	$show =~ s/^\s*(?:the|my|our)\s+//;
	$show =~ s/\s+$//;

	my $queue = $meta->{'queue'};
	if (ref $queue ne 'ARRAY') {
		my $remembered = eval { &subs::cache_get({ app => 'music', context => 'queue' }) };
		$queue = $remembered->{'files'} if ref $remembered eq 'HASH' && ref $remembered->{'files'} eq 'ARRAY';
	}
	return undef unless ref $queue eq 'ARRAY' && @{$queue};
	my @files = grep { defined $_ && length $_ } @{$queue};
	return undef unless @files;

	my $current = $meta->{'now_playing'} // '';
	$current = $current->{'file'} if ref $current eq 'HASH';
	$current = '' unless defined $current;
	if (!length $current) {
		my $player = eval { &subs::cache_get({ app => 'music', context => 'player' }) } || {};
		if (ref $player eq 'HASH') {
			$current = $player->{'file'} // '';
			$current = '' unless defined $current;
			if (!length $current) {
				# `key` is the player's own row identity; trust it only when it
				# names a file the recorded queue actually holds.
				my $key = $player->{'key'} // '';
				$current = $key if length $key && grep { $_ eq $key } @files;
			}
		}
	}
	return undef unless length $current;

	my @scoped = length $show ? grep { &_media_name_match($show, $_) } @files : @files;
	return undef unless @scoped;
	my ($at) = grep { $scoped[$_] eq $current } 0 .. $#scoped;
	return undef unless defined $at;
	my $next = $scoped[$at + 1];
	return undef unless defined $next && length $next;

	my $name = $next;
	$name =~ s/\.enc$//i;
	$name =~ s{.*/}{};
	$name =~ s/\.[^.]*\z//;
	my $about = length $show ? ' of ' . &_media_title($show) : '';
	return {
		handled => 1, kind => 'media', mode => 'next', media => 'video',
		track => $next, play => [ @scoped[ $at + 1 .. $#scoped ] ],
		speech => 'Playing the next episode' . $about . ': ' . $name . '.',
	};
}

# ---- the last episode ------------------------------------------------------
# "Play the last episode", "the last episode of <show>", "the final episode of
# season 2 of <show>". The library's walk order is the episode order, so the last
# file in the scoped run is the last episode. The answer plays just that episode;
# no current track is required because the person named the end of the run.
sub _media_last_answer($low, $meta) {
	my $found = $media_episode_scope->($low, $meta);
	return undef unless $found;
	my $track = $found->{'files'}->[-1];
	return undef unless defined $track && length $track;
	my $name = $track;
	$name =~ s/\.enc$//i;
	$name =~ s{.*/}{};
	$name =~ s/\.[^.]*\z//;
	my $about = length $found->{'show'} ? ' of ' . &_media_title($found->{'show'}) : '';
	return {
		handled => 1, kind => 'media', mode => 'last', media => 'video',
		track => $track, play => [ $track ],
		speech => 'Playing the last episode' . $about . ': ' . $name . '.',
	};
}

# ---- the first episode -----------------------------------------------------
# "Play the first episode", "start from the first episode of <show>", "begin the
# first episode of season 2 of <show>". The head of the scoped run is the first
# episode, and the answer plays the whole run from it.
sub _media_first_answer($low, $meta) {
	my $found = $media_episode_scope->($low, $meta);
	return undef unless $found;
	my $track = $found->{'files'}->[0];
	return undef unless defined $track && length $track;
	my $name = $track;
	$name =~ s/\.enc$//i;
	$name =~ s{.*/}{};
	$name =~ s/\.[^.]*\z//;
	my $about = length $found->{'show'} ? ' of ' . &_media_title($found->{'show'}) : '';
	return {
		handled => 1, kind => 'media', mode => 'first', media => 'video',
		track => $track, play => [ @{ $found->{'files'} } ],
		speech => 'Playing the first episode' . $about . ': ' . $name . '.',
	};
}

# ---- the last drawing ------------------------------------------------------
# "Open my last drawing", "open the drawing I made last". The marker sessions are
# the same rows GET /manager/marker/session/list returns, newest first; the
# working autosave is not a session and the helper already skips it. With no
# saved session the answer is undef, so the Guide keeps the turn.
sub _media_drawing_answer($low, $meta) {
	# "the last thing I drew" names a drawing by its verb. The word boundary keeps
	# "drawer" and "withdraw" out, and the last+open rule below still has to hold,
	# so "open my last photo" stays undef.
	return undef unless $low =~ /\b(?:drawings?|drew|drawn|sketch(?:es)?|paintings?)\b/;
	return undef unless $low =~ /\b(?:last|latest|newest|most recent|recent)\b/;
	return undef unless $low =~ /\b(?:open|show|load|bring up|display)\b/;
	my $sessions = eval { &Manager::marker_sessions('marker') };
	return undef unless ref $sessions eq 'ARRAY' && @{$sessions};
	my ($last) = grep { ref $_ eq 'HASH' && length($_->{'uuid'} // '') } @{$sessions};
	return undef unless $last;
	my $name = $last->{'name'} // '';
	$name = 'untitled' unless length $name;
	return {
		handled => 1, kind => 'media', mode => 'drawing', app => 'marker',
		session_uuid => $last->{'uuid'}, name => $name,
		speech => 'Your last drawing is ' . $name . '.',
	};
}

# ---- reading the Gallery's rows --------------------------------------------
sub _media_rows($media) {
	my $q = eval {
		&subs::db_query(
			'select app, type, file, timestamp, uuid from appointments where file is not null and type = ? order by cast(timestamp as integer) desc',
			$media);
	};
	return [] unless $q && $q->can('hashes');
	my $rows = eval { $q->hashes } || [];
	# Mojo::SQLite::Results->hashes answers a Mojo::Collection: it dereferences
	# as an array, but ref() names the class. Turn it into one before the test.
	$rows = $rows->to_array if blessed($rows) && $rows->can('to_array');
	return ref $rows eq 'ARRAY' ? $rows : [];
}

sub _media_rows_files($rows, $app) {
	my @files;
	foreach my $row ( @{$rows} ) {
		next unless ($row->{'app'} // '') eq $app;
		push @files, @{ &_media_files($row) };
	}
	return \@files;
}

# The Gallery stores one appointment's pictures as a JSON list (or, from an older
# path, one object). Read either shape; anything unreadable contributes nothing.
sub _media_files($row) {
	my $raw = $row->{'file'};
	return [] unless defined $raw && length $raw;
	my $files = eval { decode_json($raw) };
	return [] unless ref $files;
	return ref $files eq 'ARRAY' ? $files : [ $files ];
}

# A file's media kind: its own entry says so, else its extension, else the
# appointment's type. This is the same precedence the Gallery's tile reads.
sub _media_file_kind($file, $row_type) {
	my $type = lc($file->{'type'} // '');
	return 'image' if $type eq 'image';
	return 'video' if $type eq 'video';
	my $path = $file->{'f'} // $file->{'file'} // '';
	my $name = $path;
	$name =~ s/\.enc$//i;
	$name =~ s{.*/}{};
	my $ext = ($name =~ /\.([^.]+)\z/) ? lc($1) : '';
	return 'image' if $MEDIA_IMAGE_EXT{$ext};
	return 'video' if $MEDIA_VIDEO_EXT{$ext};
	return lc($row_type // '');
}

# The Gallery's visibility rule, read without a window: a hidden album is not
# counted, a private album needs a private place, and a private record needs the
# private place and an open padlock. Absent data reads as "nothing hidden".
sub _media_row_visible($row, $device) {
	my $app = $row->{'app'} // '';
	return 0 unless length $app;
	return 0 if eval { &subs::app_hidden_now($app) } || 0;
	my $reachable = eval { &subs::private_reachable_now() } || 0;
	return 0 if (eval { &subs::app_private_now($app) } || 0) && !$reachable;
	my $revealed = eval { &subs::private_revealed($device) } || 0;
	return 0 if (eval { &subs::appointment_private_now($row) } || 0) && !($reachable && $revealed);
	return 1;
}

# ---- album words -----------------------------------------------------------
# The album a count names ("from the cottage", "in the lake house"), or '' when
# it names none. A generic place ("the gallery", "all photos") is not an album.
sub _media_scope_word($low) {
	my $scope = '';
	if ($low =~ /\b(?:from|in|at)\s+(?:the|my|our|a|an)?\s*([a-z0-9][a-z0-9 '\-_&.]{1,60})/) {
		$scope = $1;
	}
	elsif ($low =~ /\bof\s+(?:the|my|our|a|an)\s+([a-z0-9][a-z0-9 '\-_&.]{1,60})/) {
		$scope = $1;
	}
	return '' unless length $scope;
	$scope =~ s/\s+(?:photos?|pictures?|pics?|images?|videos?|clips?|gallery|album|albums)\b.*$//;
	$scope =~ s/\s+(?:on|in)\s+(?:my|this|the)\s+(?:phone|computer|gallery|house)\b.*$//;
	$scope =~ s/\s+(?:today|yesterday|this year|last year)\b.*$//;
	$scope =~ s/\s+$//;
	my %generic = map { $_ => 1 } qw(
		all total everything gallery album albums photos pictures images videos
		my phone here home house library the
	);
	return '' if $generic{ $scope };
	return $scope;
}

sub _media_album_label($app) {
	my $label = eval { &subs::format_name($app) };
	return (defined $label && length $label) ? $label : $app;
}

# Does one album answer the named scope? A label or app key that matches exactly
# is the album; otherwise a file path under the app may name it. Two apps that
# both match make the scope ambiguous, which the caller turns into undef.
sub _media_album_match($scope, $app, $label, $files) {
	my $want = &_media_name_key($scope);
	return 0 unless length $want;
	return 1 if &_media_name_key($app) eq $want;
	return 1 if &_media_name_key($label) eq $want;
	foreach my $file ( @{ $files || [] } ) {
		next unless ref $file eq 'HASH';
		my $path = $file->{'f'} // $file->{'file'} // '';
		next unless length $path;
		return 1 if index(&_media_name_key($path), $want) >= 0;
	}
	return 0;
}

sub _media_name_match($needle, $haystack) {
	my $want = &_media_name_key($needle);
	return 0 unless length $want;
	return index(&_media_name_key($haystack), $want) >= 0 ? 1 : 0;
}

sub _media_name_key($text) {
	my $key = lc(defined $text ? $text : '');
	$key =~ s/\.enc\z//;
	$key =~ s/^\s*(?:the|my|our)\s+//;
	$key =~ s/[^a-z0-9]+/ /g;
	$key =~ s/^\s+|\s+$//g;
	return $key;
}

sub _media_title($text) {
	my @word = split ' ', &_media_name_key($text);
	return join ' ', map { length ? ucfirst($_) : $_ } @word;
}

# ---- wording ---------------------------------------------------------------
sub _media_noun($media, $count) {
	my $singular = $media eq 'video' ? 'video' : 'photo';
	return $count == 1 ? $singular : $singular . 's';
}

sub _media_number($count) {
	return $count;
}

# ---- wave 3: the player, the rooms and the studio --------------------------

# Run one declared app action through the same bridge the Guide uses. A voice
# turn is marked so a write is held for the next utterance; a read runs now.
sub _media_app_action($app, $do, $params, $meta) {
	my $c = eval { &subs::controller_builder() };
	return undef unless $c;
	my $r = eval {
		&Manager::app_action_execute($c, {
			action => 'app',
			app    => $app,
			do     => $do,
			params => (ref $params eq 'HASH' ? $params : {}),
		}, {
			voice   => 1,
			chip_id => (defined $meta && ref $meta eq 'HASH' ? ($meta->{'chip_id'} // '') : ''),
		});
	};
	return ref $r eq 'HASH' ? $r : undef;
}

# A handled read or a staged write is worth speaking; an error with no confirm
# step is not (the house may hold no player, queue or song), so the Guide keeps
# the turn.
sub _media_spoken($r, $kind) {
	return undef unless ref $r eq 'HASH';
	my $speech = $r->{'speech'} // '';
	return undef unless length $speech;
	return undef unless $r->{'ok'} || $r->{'confirm'};
	return {
		handled => 1, kind => 'media', mode => $kind, speech => $speech,
		($r->{'staged'} ? (staged => $r->{'staged'}) : ()),
	};
}

# ---- 161. what's playing --------------------------------------------------
# "What's playing right now?", "what song is this?", "what are we listening
# to?". The answer is the player cache's own state, read through
# GET /music/transport_state. No current track means the house holds no player,
# so the resolver declines rather than saying "nothing" over a real question.
sub _media_now_playing($low, $meta) {
	return undef unless $low =~ /\bwhat(?:'s| is)\s+playing\b/
		|| $low =~ /\bwhat\s+song\s+is\s+(?:this|that|playing)\b/
		|| $low =~ /\bwhat(?:'s| is)\s+(?:this|that)\s+(?:song|track)\b/
		|| $low =~ /\bwhat\s+are\s+we\s+listening\s+to\b/;
	my $r = &_media_app_action('music', 'now_playing', {}, $meta);
	return undef unless $r;
	if ($r->{'ok'}) {
		my $d = ref $r->{'data'} eq 'HASH' ? $r->{'data'} : {};
		return undef unless length($d->{'file'} // '') || length($d->{'title'} // '');
	}
	return &_media_spoken($r, 'now_playing');
}

# ---- 167. what's next in the queue ----------------------------------------
# "What's next in the queue?", "what's after this?", "what's coming up?". The
# queue and the current row come from GET /music/remote_queue. No queue, or a
# queue whose current row cannot be found, is a decline, never a guess.
sub _media_queue_next($low, $meta) {
	return undef unless $low =~ /\bwhat(?:'s| is)\s+next\s+in\s+(?:the\s+)?queue\b/
		|| $low =~ /\bwhat(?:'s| is)\s+(?:coming\s+up|after\s+this|next)\b/
		|| $low =~ /\bnext\s+(?:song|track)\s+in\s+(?:the\s+)?queue\b/;
	return undef if $low =~ /\b(?:calendar|appointment|schedule|agenda)\b/;
	my $r = &_media_app_action('music', 'queue_next', {}, $meta);
	return undef unless $r;
	if ($r->{'ok'}) {
		my $d = ref $r->{'data'} eq 'HASH' ? $r->{'data'} : {};
		my $songs = ref $d->{'songs'} eq 'ARRAY' ? $d->{'songs'} : [];
		return undef unless @{$songs};
		my ($at) = grep { ref $songs->[$_] eq 'HASH' && $songs->[$_]->{'current'} } 0 .. $#{$songs};
		return undef unless defined $at;
		return undef unless defined $songs->[$at + 1];
	}
	return &_media_spoken($r, 'queue_next');
}

# ---- 163. subtitles --------------------------------------------------------
# "Turn on the subtitles", "put the captions on", "show subtitles". A question
# ("are subtitles on?") is not a command and is left to the Guide.
sub _media_subtitles($low, $meta) {
	return undef unless $low =~ /\bsubtitles?\b|\bcaptions?\b/;
	return undef if $low =~ /\b(?:are|is|do|does|were|was|why|whether)\b/ && $low !~ /\b(?:turn|put|show|switch|enable|disable|hide|stop)\b/;
	return undef unless $low =~ /\b(?:turn|put|show|switch|enable|disable|hide|stop|get)\b/;
	my $on = $low =~ /\b(?:off|disable|hide|stop|without|no)\b/ ? 0 : 1;
	my $r = &_media_app_action('music', 'subtitles', { setting => 'subtitles', value => ($on ? 'showing' : 'hidden') }, $meta);
	return &_media_spoken($r, 'subtitles');
}

# ---- 164. normalize --------------------------------------------------------
# "Even out the loud and quiet songs", "normalise the volume", "make the quiet
# songs louder". A question about the current setting stays with the Guide.
sub _media_normalize($low, $meta) {
	my $named = $low =~ /\b(?:normalis|normaliz)\w*\b/;
	my $even = $low =~ /\b(?:loud|quiet|volume|level)\b/ && $low =~ /\b(?:even|level|match|balance|louder|consistent|similar)\b/;
	return undef unless $named || $even;
	return undef if $low =~ /^(?:is|are|was|were|do|does|did|why)\b/;
	return undef if $low !~ /\b(?:turn|put|switch|enable|disable|make|even|normalis\w*|normaliz\w*|level|set|keep)\b/;
	my $on = $low =~ /\b(?:off|disable|stop|without|leave)\b/ ? 0 : 1;
	my $r = &_media_app_action('music', 'normalize', { setting => 'normalize', value => ($on ? 'mild' : 'off') }, $meta);
	return &_media_spoken($r, 'normalize');
}

# ---- 168. fullscreen -------------------------------------------------------
# "Go fullscreen", "full screen", "make the video fill the screen". Asking
# whether the picture is fullscreen is not a command, so it declines. A named
# app or window ("put the intelligence app in full screen") belongs to the
# window manager, and "make the video full screen" without "fill the screen"
# is the visible video's own full screen; the Guide's intent chain runs those.
sub _media_fullscreen($low, $meta) {
	my $full = $low =~ /\bfull\s*-?\s*screen\b/ || $low =~ /\bfill\s+the\s+screen\b/;
	return undef unless $full;
	return undef if $low =~ /^(?:is|are|was|were|does|do|did)\b/;
	return undef if $low =~ /\b(?:app|application|window)\b/;
	return undef if $low =~ /\bvideo\b/ && $low !~ /\bfill\s+the\s+screen\b/ && $low !~ /\bmusic\b/
		&& ($low =~ /\b(?:the|this|that)\s+video\b/ || $low =~ /^(?:please\s+)?(?:make|fullscreen|full\s*-?\s*screen|exit|leave|close|take|bring)\b/);
	return undef unless $low =~ /\b(?:go|switch|make|put|enter|give|take|turn|set|exit|leave|close|stop)\b/ || $low =~ /^full\s*-?\s*screen\b/;
	my $on = $low =~ /\b(?:exit|leave|stop|off|out\s+of)\b/ ? 0 : 1;
	my $r = &_media_app_action('music', 'fullscreen', { value => ($on ? '1' : '0') }, $meta);
	return &_media_spoken($r, 'fullscreen');
}

# ---- 169. the room's speakers ---------------------------------------------
# "Play the music through the kitchen's speakers", "send the music to the
# deck", "use the kitchen speaker". The place must resolve to exactly one
# output the house already lists; no match, or two, is a decline.
sub _media_output_place($low) {
	my $place = '';
	if ($low =~ /\b(?:through|to|on|in|into)\s+(?:the\s+|my\s+|our\s+)?([a-z0-9][a-z0-9 '\-]{0,40}?)(?:'s)?\s+(?:speakers?|sound|stereo|audio)\b/) {
		$place = $1;
	}
	elsif ($low =~ /\buse\s+(?:the\s+|my\s+|our\s+)?([a-z0-9][a-z0-9 '\-]{0,40}?)(?:'s)?\s+speakers?\b/) {
		$place = $1;
	}
	elsif ($low =~ /\b(?:send|play|route|pipe|stream|put)\s+(?:the\s+|this\s+|my\s+)?(?:music|sound|audio|song|track)\s+(?:to|through|on|into)\s+(?:the\s+|my\s+|our\s+)?(.+?)\s*[?.!]*$/) {
		$place = $1;
	}
	$place = lc($place // '');
	$place =~ s/\b(?:speakers?|sound|stereo|audio|system|room)\b//g;
	$place =~ s/\s+/ /g;
	$place =~ s/^\s+|\s+$//g;
	return $place;
}

sub _media_output_match($place, $outputs) {
	my $want = &_media_name_key($place);
	return undef unless length $want;
	my @match;
	foreach my $out ( @{ $outputs || [] } ) {
		next unless ref $out eq 'HASH' && length($out->{'key'} // '');
		my $key = &_media_name_key($out->{'key'} // '');
		my $label = &_media_name_key($out->{'label'} // '');
		my $hit = ($key eq $want || $label eq $want
			|| (length $label && index($label, $want) >= 0)
			|| (length $key && index($key, $want) >= 0));
		push @match, $out->{'key'} if $hit;
	}
	if (!@match) {
		# A spoken room name can misspell the output's label ("kitchin"); a
		# single clear near match is used and a tie is still a decline.
		my @near;
		foreach my $out ( @{ $outputs || [] } ) {
			next unless ref $out eq 'HASH' && length($out->{'key'} // '');
			my $s = &guide_name_near_score($place, $out->{'key'});
			my $sl = &guide_name_near_score($place, $out->{'label'});
			$s = $sl if $sl > $s;
			push @near, [ $out->{'key'}, $s ] if $s >= 0.75;
		}
		if (@near) {
			@near = sort { $b->[1] <=> $a->[1] } @near;
			return $near[0][0]
				if scalar @near == 1 || $near[0][1] - $near[1][1] >= 0.05;
		}
		return undef;
	}
	my %seen;
	@match = grep { !$seen{$_}++ } @match;
	return $match[0] if scalar @match == 1;
	return undef;
}

sub _media_output($low, $meta) {
	return undef unless $low =~ /\b(?:speakers?|sound|stereo|music|audio)\b/;
	return undef unless $low =~ /\b(?:play|send|route|pipe|stream|put|use)\b/;
	my $place = &_media_output_place($low);
	return undef unless length $place;
	# The list is the Music window's own Output picker, read through the same
	# app-action bridge so the resolver names only outputs the house shows.
	my $list = &_media_app_action('music', 'outputs', {}, $meta);
	return undef unless $list && $list->{'ok'};
	my $catalogue = ref $list->{'data'} eq 'HASH' ? $list->{'data'} : {};
	return undef unless ref $catalogue->{'outputs'} eq 'ARRAY';
	my $key = &_media_output_match($place, $catalogue->{'outputs'});
	return undef unless defined $key && length $key;
	my $r = &_media_app_action('music', 'output', { output => $key }, $meta);
	return &_media_spoken($r, 'output');
}

# ---- 173. oldest photos first ---------------------------------------------
# "Show my oldest photos first", "oldest first", "sort the gallery oldest to
# newest". The gallery's own setting is written through POST
# /manager/gallery/voice_sort. A question is left to the Guide.
sub _media_gallery_sort($low, $meta) {
	my $order = $low =~ /\boldest\b|\bearliest\b|\bascending\b|\bnewest\s+last\b/ ? 'asc'
		: $low =~ /\bnewest\b|\blatest\b|\bdescending\b|\boldest\s+last\b/ ? 'desc'
		: '';
	return undef unless length $order;
	return undef unless $low =~ /\b(?:photos?|pictures?|pics?|images?|gallery|albums?)\b/ || $low =~ /\b(?:oldest|newest)\s+first\b/;
	return undef unless $low =~ /\b(?:show|sort|order|put|display|list)\b/ || $low =~ /\b(?:oldest|newest)\s+first\b/;
	return undef if $low =~ /^(?:are|is|was|were|do|does|did|why|how\s+many|what|which)\b/;
	my $r = &_media_app_action('gallery', 'sort', { sort => $order }, $meta);
	return &_media_spoken($r, 'gallery_sort');
}

# ---- 174. the archive drive ------------------------------------------------
# "Look for old photos on the archive drive", "include the archives", "check
# the archive drive too". This is the gallery's archive switch, not a fetch.
sub _media_gallery_archive($low, $meta) {
	return undef unless $low =~ /\barchives?\b/;
	return undef unless $low =~ /\b(?:photos?|pictures?|pics?|images?|gallery|drive)\b/ || $low =~ /\b(?:include|leave|exclude|without|check|look\s+(?:at|for|in))\s+the\s+archives?\b/;
	return undef unless $low =~ /\b(?:look|check|include|use|show|search|find|add|exclude|leave|stop|turn)\b/;
	return undef if $low =~ /^(?:are|is|was|were|do|does|did|why)\b/;
	my $on = $low =~ /\b(?:without|exclude|don't|do\s+not|off|stop|hide|leave)\b/ ? 0 : 1;
	my $r = &_media_app_action('gallery', 'archive', { status => ($on ? 'on' : 'off') }, $meta);
	return &_media_spoken($r, 'gallery_archive');
}

# ---- 181. the last song ----------------------------------------------------
# "Load my last song", "open the song I was working on", "bring back my last
# song". The studio keeps the uuid in its `last_song` setting; the read route
# names it. No saved song is a decline.
sub _media_studio_last_song($low, $meta) {
	return undef unless $low =~ /\b(?:last|previous)\s+(?:song|project|session)\b/
		|| $low =~ /\bsong\s+i\s+was\s+working\s+on\b/;
	return undef unless $low =~ /\b(?:load|open|bring\s+back|pull\s+up|get|restore|continue)\b/;
	my $r = &_media_app_action('studio', 'last_song', {}, $meta);
	return undef unless $r;
	if ($r->{'ok'}) {
		my $d = ref $r->{'data'} eq 'HASH' ? $r->{'data'} : {};
		return undef unless length($d->{'uuid'} // '');
	}
	return &_media_spoken($r, 'studio_last_song');
}

# ---- 183. studio latency ---------------------------------------------------
# "Measure the studio latency", "how much delay is there?", "check the round
# trip". A music sync question is not this row, so it declines when the words
# name a remote or a sync trim without naming the studio.
sub _media_latency_backend($meta) {
	my $backend = ref $meta eq 'HASH' ? ($meta->{'latency_backend'} // '') : '';
	$backend = lc($backend // '');
	return $backend if $backend =~ /^(?:alsa|pipewire|jack)$/;
	my $status = eval { &subs::sound_status() } || {};
	my $native = lc($status->{'backend'} // '');
	return $native if $native =~ /^(?:alsa|pipewire|jack)$/;
	return 'pipewire';
}

sub _media_latency($low, $meta) {
	return undef unless $low =~ /\blatency\b|\bround\s*-?\s*trip\b/
		|| $low =~ /\bhow\s+much\s+delay\b/;
	return undef if $low =~ /\b(?:remote|sync|music|player)\b/ && $low !~ /\bstudio\b/;
	return undef unless $low =~ /\b(?:measure|check|test|what(?:'s| is)|how\s+much|read)\b/;
	my $backend = &_media_latency_backend($meta);
	my $r = &_media_app_action('studio', 'latency', { backend => $backend }, $meta);
	return &_media_spoken($r, 'latency');
}

1;
