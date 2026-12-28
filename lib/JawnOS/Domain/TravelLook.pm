package subs;

# Travel looks: the ground a Travel window settled on, kept for a year and
# refreshed whenever the person looks at the same ground again.
#
# A look is one `cache` row (`app = 'travel'`, `context = 'travel_look'`,
# `subcontext = <tile cell>`, `warranty` one year ahead), not a map picture:
# cheap, bounded, and swept by the alarm when its warranty runs out. The key is
# the map-engine tile cell at the view's rounded zoom, so panning a metre does
# not make a new look - one cell, refreshed in place.
#
# `cache_get` does not check a row's warranty (Domain/File.pm says so), and a
# context returns only its newest row, so the list here reads the `cache` rows
# itself and drops any whose warranty is behind now.

use strict;
use warnings;
use utf8;
use feature 'signatures';
no warnings 'experimental::signatures';

use Sereal::Decoder qw(decode_sereal);
use Math::Trig qw(tan pi);

use constant TRAVEL_LOOK_CONTEXT => 'travel_look';
use constant TRAVEL_LOOK_WARRANTY => '-1y';
use constant TRAVEL_LOOK_LIMIT => 200;

# A finite number from a string or a number, or undef. An empty value is not a
# zero here: a missing latitude must never fold the look onto the equator.
sub _travel_look_number {
	my ($value) = @_;
	return undef unless defined $value && !ref $value && "$value" =~ /^-?\d+(?:\.\d+)?$/;
	return 0 + $value;
}

sub _travel_look_ok {
	my ($look) = @_;
	return 0 unless ref $look eq 'HASH';
	return 0 unless ref $look->{'nw'} eq 'HASH' && ref $look->{'se'} eq 'HASH';
	my ($nlat, $nlon) = map { _travel_look_number($_) } @{ $look->{'nw'} }{qw(lat lon)};
	my ($slat, $slon) = map { _travel_look_number($_) } @{ $look->{'se'} }{qw(lat lon)};
	return 0 unless defined $nlat && defined $nlon && defined $slat && defined $slon;
	return 0 unless $nlat >= -90 && $nlat <= 90 && $slat >= -90 && $slat <= 90;
	return 0 unless $nlon >= -180 && $nlon <= 180 && $slon >= -180 && $slon <= 180;
	return 0 unless $nlat > $slat && $slon > $nlon;
	return 1;
}

# The tile cell a view's ground maps to: the centre of the bounds at the
# view's rounded zoom, in the same Web Mercator cells jawnosMap fetches tiles
# from, so the client and the server name the same ground the same way.
sub travel_look_key {
	my ($nw_lat, $nw_lon, $se_lat, $se_lon, $z) = @_;
	my $look = {
		nw => { lat => _travel_look_number($nw_lat), lon => _travel_look_number($nw_lon) },
		se => { lat => _travel_look_number($se_lat), lon => _travel_look_number($se_lon) },
	};
	return undef unless _travel_look_ok($look);
	my $zoom = _travel_look_number($z);
	$zoom = 15 unless defined $zoom;
	$zoom = 1 if $zoom < 1;
	$zoom = 20 if $zoom > 20;
	$zoom = int($zoom + 0.5);
	my $lat = ($look->{'nw'}{'lat'} + $look->{'se'}{'lat'}) / 2;
	my $lon = ($look->{'nw'}{'lon'} + $look->{'se'}{'lon'}) / 2;
	my $n = 2 ** $zoom;
	my $tx = int((($lon + 180) / 360) * $n);
	my $latr = $lat * pi / 180;
	my $ty = 0;
	if (abs($latr) < pi / 2) {
		$ty = int((1 - log(tan($latr) + (1 / cos($latr))) / pi) / 2 * $n);
	}
	$tx = 0 if $tx < 0;
	$tx = $n - 1 if $tx > $n - 1;
	$ty = 0 if $ty < 0;
	$ty = $n - 1 if $ty > $n - 1;
	return 'z' . $zoom . ':' . $tx . ':' . $ty;
}

# Save (or refresh) one look. The row is the cache's own; the warranty is a
# year ahead of the moment of the look, so a relook of the same cell moves the
# expiry forward and a cell nobody looks at again falls away on the next sweep.
# Returns the stored look, or undef when the bounds are not a real box.
sub travel_look_save {
	my ($look) = @_;
	return undef unless _travel_look_ok($look);
	my $key = travel_look_key(
		$look->{'nw'}{'lat'}, $look->{'nw'}{'lon'},
		$look->{'se'}{'lat'}, $look->{'se'}{'lon'},
		$look->{'z'}
	);
	return undef unless defined $key;
	my $now = &subs::rightNow();
	my $stored = {
		key      => $key,
		nw       => { lat => $look->{'nw'}{'lat'}, lon => $look->{'nw'}{'lon'} },
		se       => { lat => $look->{'se'}{'lat'}, lon => $look->{'se'}{'lon'} },
		z        => (defined _travel_look_number($look->{'z'}) ? int(_travel_look_number($look->{'z'}) + 0.5) : 15),
		provider => (defined $look->{'provider'} && !ref $look->{'provider'} ? "$look->{'provider'}" : ''),
		name     => (defined $look->{'name'} && !ref $look->{'name'} ? "$look->{'name'}" : ''),
		placed   => ($look->{'placed'} ? 1 : 0),
		fixes    => int(_travel_look_number($look->{'fixes'}) // 0),
		visits   => int(_travel_look_number($look->{'visits'}) // 0),
		at       => $now,
	};
	$stored->{'z'} = 1 if $stored->{'z'} < 1;
	$stored->{'z'} = 20 if $stored->{'z'} > 20;
	my $ok = eval {
		&subs::cache_set({
			app        => 'travel',
			context    => TRAVEL_LOOK_CONTEXT,
			subcontext => $key,
			warranty   => TRAVEL_LOOK_WARRANTY,
		}, $stored);
		1;
	};
	return $ok ? $stored : undef;
}

# The looks still alive on this device, newest first. A row whose warranty is
# at or behind $now is dropped here even when the alarm has not swept it yet.
sub travel_look_list {
	my ($opts) = @_;
	$opts = {} unless ref $opts eq 'HASH';
	my $now = _travel_look_number($opts->{'now'});
	$now = &subs::rightNow() unless defined $now;
	my $limit = _travel_look_number($opts->{'limit'});
	$limit = TRAVEL_LOOK_LIMIT unless defined $limit && $limit > 0;
	$limit = TRAVEL_LOOK_LIMIT if $limit > TRAVEL_LOOK_LIMIT;
	$limit = int($limit);
	my $device = &subs::device_setter();
	my $rows = eval {
		&subs::db_query(
			"select subcontext, data, warranty, server_time from cache where app = 'travel' and context = ? and device = ?",
			TRAVEL_LOOK_CONTEXT, $device
		)->hashes;
	} || [];
	my @out;
	foreach my $row ( @{$rows} ) {
		next unless ref $row eq 'HASH';
		my $warranty = $row->{'warranty'};
		next unless defined $warranty && "$warranty" =~ /^\d+$/ && ($warranty + 0) > $now;
		my $look = eval { decode_sereal($row->{'data'}) };
		next unless ref $look eq 'HASH';
		my $key = defined $row->{'subcontext'} ? "$row->{'subcontext'}" : '';
		next unless length $key;
		$look->{'key'} = $key;
		$look->{'expires'} = $warranty + 0;
		next unless _travel_look_ok($look);
		push @out, $look;
	}
	@out = sort {
		(0 + ($b->{'at'} || 0)) <=> (0 + ($a->{'at'} || 0))
			|| $a->{'key'} cmp $b->{'key'}
	} @out;
	@out = @out[ 0 .. $limit - 1 ] if scalar @out > $limit;
	return \@out;
}

# Whether a position lies inside a look's ground box.
sub travel_look_contains {
	my ($look, $lat, $lon) = @_;
	return 0 unless _travel_look_ok($look);
	my $la = _travel_look_number($lat);
	my $lo = _travel_look_number($lon);
	return 0 unless defined $la && defined $lo;
	return ($la <= $look->{'nw'}{'lat'} && $la >= $look->{'se'}{'lat'}
		&& $lo >= $look->{'nw'}{'lon'} && $lo <= $look->{'se'}{'lon'}) ? 1 : 0;
}

# The house's own reading of a look's ground: how many fixes sit inside the
# box and how many appointment sessions they belong to (a fix carries its
# appointment's uuid as a prefix; a fix naming no appointment is not a visit).
# Bounded: the newest 1000 fixes in the box and one lookup for their sessions.
sub travel_look_context {
	my ($look) = @_;
	return { fixes => 0, visits => 0 } unless _travel_look_ok($look);
	my $rows = eval {
		&subs::db_query(
			'select uuid from continent where cast(latitude as real) between ? and ? and cast(longitude as real) between ? and ? and (type is null or (type != ? and type != ?)) order by cast(timestamp as integer) desc limit 1000',
			$look->{'se'}{'lat'}, $look->{'nw'}{'lat'},
			$look->{'nw'}{'lon'}, $look->{'se'}{'lon'},
			'temporary', 'archived_temporary'
		)->hashes;
	} || [];
	my %cand;
	foreach my $row ( @{$rows} ) {
		next unless ref $row eq 'HASH';
		my $uuid = defined $row->{'uuid'} ? "$row->{'uuid'}" : '';
		next unless length $uuid;
		(my $prefix = $uuid) =~ s/-.*$//;
		$cand{$prefix} = 1 if length $prefix;
	}
	my $visits = 0;
	if (%cand) {
		my @keys = sort keys %cand;
		splice(@keys, 400) if @keys > 400;
		my $appts = eval {
			&subs::db_query(
				'select uuid from appointments where uuid in (' . join(',', map { '?' } @keys) . ')',
				@keys
			)->hashes;
		} || [];
		$visits = scalar @{$appts};
	}
	return { fixes => scalar @{$rows}, visits => $visits };
}

1;
