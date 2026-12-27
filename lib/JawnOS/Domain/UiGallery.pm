package subs;

# UiGallery: the Gallery app's protocol screen (read-only).
#
# Home lists the appointment-file albums (GuideGallery::_guide_gallery_tiles,
# grouped by the tile's app); opening an album lists its photos and videos,
# with Back and Refresh. It is read-only: opening media stays the open_gallery
# tool's and capture stays the camera actions'. It keeps the same visibility
# rule as the spoken Gallery answer and re-reads on Refresh. Loaded by UiProtocol.
use strict;
use warnings;
use utf8;

our %UI_PROTOCOL_GALLERY_VIEW = (
	scroll => 0, scroll_max => 0, album => '', albums => [],
);

sub _ui_protocol_gallery_view {
	return \%UI_PROTOCOL_GALLERY_VIEW;
}

sub _ui_protocol_gallery_clean {
	my ($value) = @_;
	my $text = defined $value ? "$value" : '';
	$text =~ s/\s+/ /g;
	$text =~ s/^\s+|\s+$//g;
	return $text;
}

sub _ui_protocol_gallery_album_name {
	my ($key) = @_;
	my $name = eval { &subs::format_name($key) };
	$name = $key unless defined $name && length $name;
	return _ui_protocol_gallery_clean($name);
}

# Structured source over the existing GuideGallery tiles. Home groups visual
# tiles (images/videos; audio recordings stay in the spoken answer) by album;
# an open album filters to that app's tiles. No controller/session is needed.
sub _ui_protocol_gallery_source {
	local $@;
	eval { require JawnOS::Domain::GuideGallery; 1; };
	my $tiles = eval { &subs::_guide_gallery_tiles(undef) };
	$tiles = [] unless ref $tiles eq 'ARRAY';
	my @visual = grep { ref $_ eq 'HASH' && ( $_->{'kind'} // '' ) ne 'audio' } @{$tiles};

	my $album = _ui_protocol_gallery_clean($UI_PROTOCOL_GALLERY_VIEW{'album'});
	my ( %groups, @order );
	foreach my $tile (@visual) {
		my $key = defined $tile->{'app'} ? "$tile->{'app'}" : '';
		next unless length $key;
		unless (exists $groups{$key}) {
			$groups{$key} = { key => $key, images => 0, videos => 0, count => 0 };
			push @order, $key;
		}
		my $kind = $tile->{'kind'} // 'image';
		if ($kind eq 'video') { $groups{$key}{'videos'}++; }
		elsif ($kind eq 'image') { $groups{$key}{'images'}++; }
		$groups{$key}{'count'}++;
	}

	my @albums;
	foreach my $key (sort {
		_ui_protocol_gallery_album_name($a) cmp _ui_protocol_gallery_album_name($b)
	} @order) {
		my $g = $groups{$key};
		push @albums, {
			key    => $key,
			name   => _ui_protocol_gallery_album_name($key),
			images => int($g->{'images'} || 0),
			videos => int($g->{'videos'} || 0),
			count  => int($g->{'count'}  || 0),
		};
	}
	$UI_PROTOCOL_GALLERY_VIEW{'albums'} = [ map { $_->{'key'} } @albums ];

	my @rows;
	if (length $album) {
		@rows = grep { ( defined $_->{'app'} ? "$_->{'app'}" : '' ) eq $album } @visual;
	}

	return {
		album  => $album,
		albums => \@albums,
		rows   => \@rows,
		total  => scalar(@visual),
		scroll => int($UI_PROTOCOL_GALLERY_VIEW{'scroll'} || 0),
	};
}

sub _ui_protocol_gallery_album_line {
	my ($album) = @_;
	my @parts;
	push @parts, $album->{'images'} . ' ' . _ui_protocol_ui('photos') if $album->{'images'};
	push @parts, $album->{'videos'} . ' ' . _ui_protocol_ui('videos') if $album->{'videos'};
	my $line = $album->{'name'};
	$line .= ' (' . join(', ', @parts) . ')' if @parts;
	return $line;
}

sub _ui_protocol_gallery_tile_line {
	my ($tile) = @_;
	my $name = _ui_protocol_gallery_clean($tile->{'name'});
	if (!length $name && defined $tile->{'label'}) {
		$name = _ui_protocol_gallery_clean($tile->{'label'});
	}
	my $kind = _ui_protocol_gallery_clean($tile->{'kind'});
	my $when = eval { &subs::_guide_gallery_when($tile->{'timestamp'}) };
	$when = '' unless defined $when;
	my $line = $name;
	$line .= ' (' . $kind . ')' if length $kind;
	$line .= ' - ' . $when if length $when;
	return $line;
}

sub _ui_protocol_gallery_screen {
	my ($raw, $width, $height) = @_;
	my $state = ref $raw eq 'HASH' ? $raw : {};
	my $albums_in = ref $state->{'albums'} eq 'ARRAY' ? $state->{'albums'} : [];
	my @albums = grep { ref $_ eq 'HASH' } @{$albums_in};
	my $rows_in = ref $state->{'rows'} eq 'ARRAY' ? $state->{'rows'} : [];
	my @rows = grep { ref $_ eq 'HASH' } @{$rows_in};
	my $in_album = length _ui_protocol_gallery_clean($state->{'album'});

	my $w = int($width || 0) || 480;
	$w = 240 if $w < 240;
	my $h = int($height || 0) || 320;
	$h = 180 if $h < 180;
	my $pad = int($w / 24);
	$pad = 12 if $pad < 12;
	$pad = 24 if $pad > 24;
	my $text_w = $w - $pad * 2;

	my @out = (
		ui_protocol_panel('bg', [ 0, 0, $w, $h ], '#0d1117'),
		ui_protocol_text('title', [ $pad, $pad, $text_w, 14 ],
			_ui_protocol_ui('Gallery'), '#ffffff', 2),
	);

	my $count = $in_album ? scalar(@rows) : scalar(@albums);
	my $summary;
	if ($in_album) {
		$summary = _ui_protocol_gallery_clean($state->{'album'}) . ' - '
			. $count . ' ' . _ui_protocol_ui('items');
	}
	else {
		$summary = !$count ? _ui_protocol_ui('No albums')
			: sprintf('%d %s', $count, _ui_protocol_ui('albums'));
	}
	push @out, ui_protocol_text('count', [ $pad, $pad + 20, $text_w, 7 ],
		ui_protocol_fit_text($summary, $text_w, 1), '#a0afc3', 1);

	my $button_h = 28;
	my $button_y = $h - $pad - $button_h;
	my $list_y = $pad + 30;
	my $list_h = $button_y - $pad - $list_y;
	$list_h = 40 if $list_h < 40;
	my $row_h = 24;
	my $viewport = $list_h - 8;
	$viewport = 1 if $viewport < 1;
	my $scroll_max = $count * $row_h - $viewport;
	$scroll_max = 0 if $scroll_max < 0;
	my $scroll = int($state->{'scroll'} || 0);
	$scroll = 0 if $scroll < 0;
	$scroll = $scroll_max if $scroll > $scroll_max;
	$UI_PROTOCOL_GALLERY_VIEW{'scroll'} = $scroll;
	$UI_PROTOCOL_GALLERY_VIEW{'scroll_max'} = $scroll_max;

	my $list_id = $in_album ? 'tiles' : 'albums';
	push @out, ui_protocol_list($list_id, [ $pad, $list_y, $text_w, $list_h ],
		'#111927', $scroll, $scroll_max, text_color => '#ffffff', radius => 6);
	my $clip = [ $pad + 2, $list_y + 2, $text_w - 10, $list_h - 4 ];

	if (!$count) {
		my $empty = $in_album ? _ui_protocol_ui('This album is empty')
			: _ui_protocol_ui('No photos or videos yet');
		push @out, ui_protocol_text('empty',
			[ $pad + 8, $list_y + 10, $text_w - 16, 7 ],
			ui_protocol_fit_text($empty, $text_w - 16, 1), '#8c96a5', 1, clip => $clip);
	}
	elsif (!$in_album) {
		for my $i (0 .. $#albums) {
			my $y = $list_y + 4 + $i * $row_h - $scroll;
			my $line = ui_protocol_fit_text(
				_ui_protocol_gallery_album_line($albums[$i]), $text_w - 20, 1);
			push @out, ui_protocol_button("album_$i",
				[ $pad + 4, $y, $text_w - 16, $row_h - 2 ],
				$line, '#182636', '#ffffff', "gallery.open:$i",
				radius => 4, clip => $clip, scale => 1);
		}
	}
	else {
		for my $i (0 .. $#rows) {
			my $y = $list_y + 4 + $i * $row_h - $scroll;
			my $line = ui_protocol_fit_text(
				_ui_protocol_gallery_tile_line($rows[$i]), $text_w - 20, 1);
			push @out, ui_protocol_text("tile_$i",
				[ $pad + 6, $y, $text_w - 20, $row_h - 4 ],
				$line, '#ffffff', 1, clip => $clip);
		}
	}

	if ($in_album) {
		push @out, ui_protocol_button('back', [ $pad, $button_y, 110, $button_h ],
			_ui_protocol_ui('Back'), '#233044', '#ffffff', 'gallery.back', radius => 6);
		push @out, ui_protocol_button('refresh', [ $pad + 122, $button_y, 110, $button_h ],
			_ui_protocol_ui('Refresh'), '#233044', '#ffffff', 'gallery.refresh', radius => 6);
	}
	else {
		push @out, ui_protocol_button('refresh', [ $pad, $button_y, 110, $button_h ],
			_ui_protocol_ui('Refresh'), '#233044', '#ffffff', 'gallery.refresh', radius => 6);
	}
	return \@out;
}

sub _ui_protocol_gallery_scroll {
	my ($delta) = @_;
	my $max = int($UI_PROTOCOL_GALLERY_VIEW{'scroll_max'} || 0);
	my $next = int($UI_PROTOCOL_GALLERY_VIEW{'scroll'} || 0) + int($delta || 0);
	$next = 0 if $next < 0;
	$next = $max if $next > $max;
	$UI_PROTOCOL_GALLERY_VIEW{'scroll'} = $next;
	return { handled => 1, changed => 1 };
}

sub _ui_protocol_gallery_open {
	my ($index) = @_;
	my $keys = ref $UI_PROTOCOL_GALLERY_VIEW{'albums'} eq 'ARRAY'
		? $UI_PROTOCOL_GALLERY_VIEW{'albums'} : [];
	return { handled => 1 } unless $index >= 0 && $index < scalar @{$keys};
	my $key = $keys->[$index];
	return { handled => 1 } unless defined $key && length $key;
	$UI_PROTOCOL_GALLERY_VIEW{'album'} = "$key";
	$UI_PROTOCOL_GALLERY_VIEW{'scroll'} = 0;
	return { handled => 1, changed => 1 };
}

sub _ui_protocol_gallery_back {
	$UI_PROTOCOL_GALLERY_VIEW{'album'} = '';
	$UI_PROTOCOL_GALLERY_VIEW{'scroll'} = 0;
	return { handled => 1, changed => 1 };
}

sub _ui_protocol_gallery_action {
	my ($message) = @_;
	return { handled => 0 } unless ref $message eq 'HASH';
	my $kind = defined $message->{'kind'} ? $message->{'kind'} : '';
	my $target = defined $message->{'target'} ? $message->{'target'} : '';
	my $value = defined $message->{'value'} ? $message->{'value'} : '';

	if (($kind eq 'press' || !length $kind)
		&& ($value eq 'gallery.refresh' || $target eq 'refresh')) {
		return { handled => 1, force => 1 };
	}
	if (($kind eq 'press' || !length $kind) && $value =~ /^gallery\.open:(\d+)$/) {
		return _ui_protocol_gallery_open(int($1));
	}
	if (($kind eq 'press' || !length $kind)
		&& ($value eq 'gallery.back' || $target eq 'back')) {
		return _ui_protocol_gallery_back();
	}
	if ($kind eq 'scroll' && ($target eq 'albums' || $target eq 'tiles')) {
		my $delta = int($value);
		my $notches = abs($delta) >= 120 ? int(abs($delta) / 120) : 1;
		$notches = 1 if $notches < 1;
		my $step = ($delta >= 0 ? 24 : -24) * $notches;
		return _ui_protocol_gallery_scroll($step);
	}
	if ($kind eq 'key' && ($target eq 'albums' || $target eq 'tiles')) {
		my %steps = (
			Down => 24, Up => -24, PageDown => 96, PageUp => -96,
			Home => -999999, End => 999999,
		);
		return _ui_protocol_gallery_scroll($steps{$value}) if exists $steps{$value};
		return { handled => 1 };
	}
	return { handled => 0 };
}

ui_protocol_register(
	app => 'gallery',
	title => 'Gallery',
	source => sub { return _ui_protocol_gallery_source(); },
	screen => sub {
		my ($state, $width, $height) = @_;
		return _ui_protocol_gallery_screen($state, $width, $height);
	},
	action => sub {
		my ($message) = @_;
		return _ui_protocol_gallery_action($message);
	},
);

1;
