package JawnOS::Stage::Alias;

# The scene alias/referent index: how a name a person says reaches a stored
# scene. The roadmap (10.6, 16) asks for this before the Music/Video apps grab
# "watch TV", and for "the kitchen" to reach the stored kitchen scene.
#
# The index is built from JawnOS::Stage::Store::stage_scene_list() and never
# writes. It matches, in order:
#
#   1. the scene's own stored name (and room, when one is given),
#   2. one of the scene's explicit `aliases` (or single `alias`),
#   3. the words in the name, aliases or room.
#
# A match is returned as `{ scene => <hash>, reason => 'exact'|'alias'|'words'
# |'substring', name => ..., room => ... }`. No match returns undef, so the
# caller can keep the name it was given and let the store report a missing
# scene. A scene is never invented here, and the index never edits a scene.

use strict;
use warnings;

require JawnOS::Stage::Store;

my %STOP_WORD = map { $_ => 1 } qw(a an the in on at of for to and);

sub _text {
	my ($value) = @_;
	return '' if !defined $value || ref $value;
	$value = "$value";
	$value =~ s/^\s+|\s+$//g;
	return $value;
}

sub _key {
	my ($name) = @_;
	return '' if !defined $name || ref $name;
	my $key = eval { &subs::unformat_name($name) };
	return $key if defined $key && !ref $key;
	$name = "$name";
	$name =~ s/[\x00-\x1f\x7f]+//g;
	$name = lc $name;
	$name =~ s/\s+/_/g;
	$name =~ s/_+/_/g;
	$name =~ s/^_+|_+$//g;
	return $name;
}

sub _tokens {
	my ($value) = @_;
	return grep { length } split /_+/, _key($value);
}

# A room named by a person may carry or omit "the"; a room is the same place as
# long as one spelling's words contain the other's. Empty means no narrowing.
sub _room_matches {
	my ($scene_room, $room_key) = @_;
	require JawnOS::Stage::Store;
	return JawnOS::Stage::Store::stage_room_match($scene_room, $room_key);
}

sub _match {
	my ($entry, $reason) = @_;
	return {
		scene   => $entry->{'scene'},
		reason  => $reason,
		name    => $entry->{'name'},
		room    => $entry->{'room'},
		aliases => [ @{ $entry->{'aliases'} } ],
	};
}

# The deterministic index: one entry per stored scene, in stored order. Stored
# order is the tie-breaker for a word match, so "living room" reaches the first
# stored living-room scene rather than whichever hash happened to be read.
sub stage_scene_alias_list {
	my $scenes = eval { JawnOS::Stage::Store::stage_scene_list() };
	$scenes = [] unless ref $scenes eq 'ARRAY';

	my @entries;
	my $order = 0;
	for my $scene ( @{ $scenes } ) {
		next unless ref $scene eq 'HASH';
		my $name = _key($scene->{'name'});
		next unless length $name;

		my $raw = ref $scene->{'aliases'} eq 'ARRAY'
			? $scene->{'aliases'}
			: (defined $scene->{'alias'} && !ref $scene->{'alias'}
				? [ $scene->{'alias'} ] : []);
		my (@aliases, %seen);
		for my $alias ( @{ $raw } ) {
			next if ref $alias;
			my $key = _key($alias);
			next unless length $key;
			next if $seen{$key}++;
			push @aliases, $key;
		}

		my $room_aliases = [];
		my $room_keys = eval { JawnOS::Stage::Store::stage_room_keys($scene->{'room'} // '') };
		$room_aliases = [ grep { defined $_ && !ref $_ && length $_ } @{ $room_keys } ]
			if ref $room_keys eq 'ARRAY';

		push @entries, {
			name    => $name,
			room    => _key($scene->{'room'}),
			room_aliases => $room_aliases,
			aliases => \@aliases,
			order   => $order++,
			scene   => $scene,
		};
	}
	return \@entries;
}

# Resolve a name and optional room to a stored scene. Exact name, then explicit
# alias, then words/substring. A room, when given, narrows every stage.
sub stage_scene_resolve {
	my ($name, $room) = @_;
	my $input = _key($name);
	my $room_key = _key($room);
	return undef unless length $input || length $room_key;

	my $index = stage_scene_alias_list();
	my @candidate = grep { _room_matches($_->{'room'}, $room_key) } @{ $index };
	return undef unless @candidate;

	if (length $input) {
		for my $entry (@candidate) {
			return _match($entry, 'exact') if $entry->{'name'} eq $input;
		}
		for my $entry (@candidate) {
			return _match($entry, 'alias')
				if grep { $_ eq $input } @{ $entry->{'aliases'} };
		}
	}

	my @query = length $input ? _tokens($input) : _tokens($room_key);
	my @meaningful = grep { !$STOP_WORD{$_} } @query;
	@meaningful = @query unless @meaningful;

	my $best;
	for my $entry (@candidate) {
		my (%in_name, %in_room);
		$in_name{$_}++ for _tokens($entry->{'name'});
		$in_name{$_}++ for map { _tokens($_) } @{ $entry->{'aliases'} };
		$in_room{$_}++ for _tokens($entry->{'room'});
		$in_room{$_}++ for map { _tokens($_) } @{ $entry->{'room_aliases'} || [] };

		my $name_hits = grep { $in_name{$_} } @meaningful;
		my %matched;
		$matched{$_}++ for grep { $in_name{$_} || $in_room{$_} } @meaningful;
		my $total = scalar keys %matched;
		next unless $total;

		# A partial phrase is still a match when it names part of the scene
		# ("watch tv" -> watch_movie). A room-only overlap needs every word.
		my $all = $total >= scalar @meaningful ? 1 : 0;
		next unless $all || $name_hits;

		my $score = {
			entry     => $entry,
			all       => $all,
			name_hits => $name_hits,
			total     => $total,
		};
		if (!$best
			|| $score->{'all'} > $best->{'all'}
			|| ($score->{'all'} == $best->{'all'}
				&& $score->{'name_hits'} > $best->{'name_hits'})
			|| ($score->{'all'} == $best->{'all'}
				&& $score->{'name_hits'} == $best->{'name_hits'}
				&& $score->{'total'} > $best->{'total'})) {
			$best = $score;
		}
	}
	return _match($best->{'entry'}, 'words') if $best;

	# A short fragment of the scene name still reaches it ("mov" ->
	# watch_movie); a stop word alone does not.
	my $needle = join ' ', @meaningful;
	$needle = $input unless length $needle;
	$needle =~ s/_/ /g;
	if (length($needle) >= 3 && !$STOP_WORD{$needle}) {
		for my $entry (@candidate) {
			for my $hay (_text($entry->{'name'}), _text($entry->{'room'}),
				map { _text($_) } @{ $entry->{'aliases'} },
				map { _text($_) } @{ $entry->{'room_aliases'} || [] }) {
				next unless length $hay;
				$hay =~ s/_/ /g;
				return _match($entry, 'substring') if index($hay, $needle) >= 0;
			}
		}
	}

	return undef;
}

1;
