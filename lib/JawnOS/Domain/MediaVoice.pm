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

my %MEDIA_IMAGE_EXT = map { $_ => 1 } qw(jpg jpeg png gif webp avif bmp tif tiff heic heif);
my %MEDIA_VIDEO_EXT = map { $_ => 1 } qw(mp4 m4v mkv webm mov wmv avi mpg mpeg ogv 3gp 3g2 ts m2ts mts);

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
	$answer = &_media_drawing_answer($low, $meta);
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

1;
