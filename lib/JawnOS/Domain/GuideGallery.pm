package subs;

# The Guide's gallery answers: photos, videos and recordings as the
# Gallery shows them - tiles from appointments file entries, newest first,
# grouped by album (the appointment's app), with the Gallery's own
# visibility rule. There is no caption column in the house data, so search
# matches the album, the file path and any stored OCR text, and says so by
# what it finds. Read-only: opening the Gallery stays the open_gallery
# tool's, and capture stays the camera actions', both staged as before.

use strict;
use warnings;
use utf8;
use feature 'signatures';
no warnings 'experimental::signatures';

use Mojo::JSON qw(decode_json);
use File::Basename qw(basename);

sub _guide_gallery_kind {
	my ($entry, $row) = @_;
	my $type = lc($entry->{'type'} // '');
	return $type if $type =~ /^(?:image|video|audio)$/;
	my $path = lc($entry->{'f'} // '');
	if ($path =~ /\.(?:jpe?g|png|gif|webp|heic|heif|bmp|tiff?)$/) { return 'image'; }
	if ($path =~ /\.(?:mp4|mov|webm|m4v|avi|mkv)$/) { return 'video'; }
	if ($path =~ /\.(?:mp3|m4a|wav|ogg|flac|aac)$/) { return 'audio'; }
	my $row_type = lc($row->{'type'} // '');
	return $row_type if $row_type =~ /^(?:image|video|audio)$/;
	return 'image';
}

sub _guide_gallery_tiles {
	my ($anchor) = @_;
	my $rows = eval {
		&subs::db_query('select * from appointments where file is not null and file != \'\' order by cast(timestamp as integer) desc')->hashes;
	} || [];
	my @tiles;
	foreach my $row (@{$rows}) {
		my $visible = eval { &subs::_media_row_visible($row, '') };
		next if defined $visible && !$visible;
		my $files = eval { decode_json($row->{'file'} // '') };
		$files = [ $files ] if ref $files eq 'HASH';
		next unless ref $files eq 'ARRAY';
		foreach my $entry (@{$files}) {
			next unless ref $entry eq 'HASH' && ($entry->{'f'} // '') ne '';
			push @tiles, {
				app => $row->{'app'} // '',
				type => $row->{'type'} // '',
				source => $row->{'source'} // '',
				timestamp => ($row->{'timestamp'} || 0) + 0,
				warranty => ($row->{'warranty'} || 0) + 0,
				kind => _guide_gallery_kind($entry, $row),
				entry => $entry,
				label => (($entry->{'label'} // '') ne '' ? $entry->{'label'} : undef),
				name => basename($entry->{'f'}),
			};
		}
	}
	@tiles = sort { $b->{'timestamp'} <=> $a->{'timestamp'} } @tiles;
	return \@tiles;
}

sub _guide_gallery_when {
	my ($ms) = @_;
	return 'an unknown time' unless defined $ms && $ms =~ /^[0-9]+$/;
	return localtime(int($ms / 1000))->strftime('%b %d, %Y');
}

sub _guide_gallery_tile_text {
	my ($tile) = @_;
	my $album = eval { &subs::format_name($tile->{'app'}) } || $tile->{'app'};
	my $text = _guide_gallery_when($tile->{'timestamp'}) . ' ' . $album . ' ' . $tile->{'name'} . ' (' . $tile->{'kind'} . ')';
	my $info = $tile->{'entry'}->{'info'};
	if (ref $info eq 'HASH' && defined $info->{'duration'}) {
		my $dur = eval { &subs::duration_sayer($info->{'duration'}) };
		$text .= ', ' . $dur if defined $dur && length $dur;
	}
	elsif (ref $info eq 'HASH' && defined $info->{'width'}) {
		$text .= ', ' . $info->{'width'} . 'x' . ($info->{'height'} // '?');
	}
	return $text;
}

sub _guide_gallery_filter {
	my ($tiles, $args) = @_;
	my $kind = lc($args->{'kind'} // '');
	$kind = 'image' if $kind =~ /^photos?$/;
	$kind = 'video' if $kind =~ /^videos?$/;
	$kind = 'audio' if $kind =~ /^(?:audios?|recordings?)$/;
	my $album_words = lc($args->{'album'} // '');
	my $search = lc($args->{'search'} // '');
	my $period = $args->{'period'} // '';
	my ($begin, $end);
	if (length $period) {
		my $w = _guide_accounting_period($period, $args->{'timestamp'} || &subs::rightNow());
		$begin = $w->[0];
		$end = $w->[1];
	}
	my $album_slug = length $album_words ? (eval { &subs::unformat_name($album_words) } || $album_words) : '';
	return [ grep {
		my $ok = 1;
		$ok = 0 if length $kind && $_->{'kind'} ne $kind;
		$ok = 0 if length $album_slug && $_->{'app'} ne $album_slug && lc(eval { &subs::format_name($_->{'app'}) } // '') ne $album_words;
		if ($ok && length $search) {
			my $hay = lc(join ' ', $_->{'app'}, $_->{'entry'}->{'f'} // '', $_->{'entry'}->{'ocr'} // '', $_->{'label'} // '');
			$ok = 0 if index($hay, $search) < 0;
		}
		$ok = 0 if defined $begin && defined $end && ($_->{'timestamp'} < $begin || $_->{'timestamp'} >= $end);
		$ok;
	} @{$tiles} ];
}

# Answer one gallery question. $args: mode (list, latest, albums, count,
# item, recordings, unclaimed), kind, album, search, period, count,
# timestamp. Returns {ok, speech} or {ok => 0, error}.
sub guide_gallery_answer {
	my ($args) = @_;
	$args = {} unless ref $args eq 'HASH';
	my $clean = sub {
		my ($v) = @_;
		$v = '' unless defined $v && !ref $v;
		$v =~ s/^\s+|\s+$//g;
		return $v;
	};
	my $anchor = _guide_accounting_num($args->{'timestamp'});
	$anchor = &subs::rightNow() unless defined $anchor && $anchor > 0;
	$args = { %{$args}, timestamp => $anchor };

	my $mode = lc($clean->($args->{'mode'}));
	$mode =~ s/\s+/_/g;
	$mode = 'list' unless length $mode;
	$mode = 'latest' if $mode eq 'newest' || $mode eq 'one';
	$mode = 'item' if $mode eq 'one_item';
	my %known = map { $_ => 1 } qw(list latest albums count item recordings unclaimed);
	return { ok => 0, error => 'I could not read that gallery question.' } unless $known{$mode};

	my $count = _guide_accounting_num($args->{'count'});
	$count = 10 unless defined $count && $count >= 1;
	$count = 20 if $count > 20;

	my $tiles = _guide_gallery_tiles($anchor);

	if ($mode eq 'albums') {
		my %by_album;
		foreach my $tile (@{$tiles}) {
			next if $tile->{'kind'} eq 'audio';
			$by_album{ $tile->{'app'} }{ $tile->{'kind'} }++;
		}
		return { ok => 1, speech => 'The gallery is empty.' } unless keys %by_album;
		my @spoken;
		foreach my $album_key (sort { (eval { &subs::format_name($a) } || $a) cmp (eval { &subs::format_name($b) } || $b) } keys %by_album) {
			my $album = eval { &subs::format_name($album_key) } || $album_key;
			my @parts;
			foreach my $kind (qw(image video)) {
				my $n = $by_album{$album_key}->{$kind} || 0;
				push @parts, $n . ' ' . $kind . ($n == 1 ? '' : 's') if $n;
			}
			push @spoken, $album . ' (' . join(', ', @parts) . ')';
		}
		return { ok => 1, speech => 'Albums: ' . join(', ', @spoken) . '.' };
	}

	if ($mode eq 'unclaimed') {
		my @pool = grep { ($_->{'source'} // '') eq 'unclaimed' } @{$tiles};
		return { ok => 1, speech => 'The camera pool is empty.' } unless @pool;
		my @spoken = map { _guide_gallery_tile_text($_) } @pool[0 .. (@pool < $count ? $#pool : $count - 1)];
		my $speech = scalar(@pool) . ' unclaimed in the camera pool: ' . join('; ', @spoken);
		my $expiry = $pool[-1]->{'warranty'};
		$speech .= '; the oldest expires ' . _guide_gallery_when($expiry) if $expiry;
		return { ok => 1, speech => $speech . '.' };
	}

	if ($mode eq 'recordings') {
		my @rec = grep { $_->{'kind'} eq 'audio' } @{$tiles};
		my $filtered = _guide_gallery_filter(\@rec, $args);
		return { ok => 1, speech => 'No recordings are kept.' } unless @{$filtered};
		my $total_seconds = 0;
		foreach my $tile (@{$filtered}) {
			my $info = $tile->{'entry'}->{'info'};
			$total_seconds += ($info->{'duration'} || 0) if ref $info eq 'HASH';
		}
		my @spoken = map { _guide_gallery_tile_text($_) } @{$filtered}[0 .. (@{$filtered} < $count ? $#{$filtered} : $count - 1)];
		my $speech = scalar(@{$filtered}) . ' recording' . (@{$filtered} == 1 ? '' : 's');
		$speech .= ' totaling ' . &subs::duration_sayer($total_seconds) if $total_seconds > 0;
		$speech .= ': ' . join('; ', @spoken) . '.';
		return { ok => 1, speech => $speech };
	}

	my $visual = [ grep { $_->{'kind'} ne 'audio' } @{$tiles} ];
	my $filtered = _guide_gallery_filter($visual, $args);

	if ($mode eq 'count') {
		my %by_kind;
		$by_kind{ $_->{'kind'} }++ foreach @{$filtered};
		my @parts;
		push @parts, ($by_kind{'image'} || 0) . ' photo' . (($by_kind{'image'} || 0) == 1 ? '' : 's') if $by_kind{'image'};
		push @parts, ($by_kind{'video'} || 0) . ' video' . (($by_kind{'video'} || 0) == 1 ? '' : 's') if $by_kind{'video'};
		push @parts, ($by_kind{'audio'} || 0) . ' recording' . (($by_kind{'audio'} || 0) == 1 ? '' : 's') if $by_kind{'audio'};
		my $album_words = $clean->($args->{'album'});
		my $where = length $album_words ? ' in ' . $album_words : '';
		return { ok => 1, speech => 'No photos or videos' . $where . ' are kept.' } unless @{$filtered};
		return { ok => 1, speech => join(' and ', @parts) . $where . ' (' . scalar(@{$filtered}) . ' tiles in all).' };
	}

	if ($mode eq 'latest') {
		return { ok => 1, speech => 'The gallery is empty.' } unless @{$filtered};
		return { ok => 1, speech => 'Latest: ' . _guide_gallery_tile_text($filtered->[0]) . '.' };
	}

	if ($mode eq 'item') {
		return { ok => 1, speech => 'The gallery is empty.' } unless @{$filtered};
		my $tile = $filtered->[0];
		my $album = eval { &subs::format_name($tile->{'app'}) } || $tile->{'app'};
		my $speech = $tile->{'name'} . ' in ' . $album . ' from ' . _guide_gallery_when($tile->{'timestamp'}) . ' (' . $tile->{'kind'} . ')';
		my $info = $tile->{'entry'}->{'info'};
		if (ref $info eq 'HASH' && defined $info->{'width'}) {
			$speech .= ', ' . $info->{'width'} . 'x' . ($info->{'height'} // '?');
		}
		elsif (ref $info eq 'HASH' && defined $info->{'duration'}) {
			$speech .= ', ' . &subs::duration_sayer($info->{'duration'});
		}
		$speech .= '.' if substr($speech, -1) ne '.';
		return { ok => 1, speech => $speech };
	}

	# list
	return { ok => 1, speech => 'The gallery is empty.' } unless @{$filtered};
	my @spoken = map { _guide_gallery_tile_text($_) } @{$filtered}[0 .. (@{$filtered} < $count ? $#{$filtered} : $count - 1)];
	my $speech = 'Gallery (' . scalar(@{$filtered}) . '): ' . join('; ', @spoken);
	$speech .= '; and ' . (@{$filtered} - $count) . ' more' if @{$filtered} > $count;
	return { ok => 1, speech => $speech . '.' };
}

1;
