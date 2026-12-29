package subs;

# Named place to ground: find a place on OpenStreetMap by name, take its real
# boundary polygon(s), and hand them back as plate areas. This is the half that
# needs no network: it cleans the name, builds the Overpass query, and turns
# Overpass's JSON (way geometry or a multipolygon relation's members) into
# plate polygons. The controller owns the HTTP call and the seven-day cache,
# the same shape as the branch lookup.
#
# A boundary is returned as the plate model's own shape, `{ shape => 'polygon',
# points => [{ lat, lon }, ...] }`, so `plate_normalize`, `plate_fix_relation`
# and the map's area drawing need no new reader. A ring is simplified to at
# most TRAVEL_PLACE_POINTS points by even thinning: enough for a home-plate
# observation, small enough for a setting row. Nothing is invented: a place
# Overpass has no boundary for returns no candidates and the route says so.

use strict;
use warnings;
use utf8;
use feature 'signatures';
no warnings 'experimental::signatures';
no warnings 'uninitialized';

use List::Util qw(min max);

use constant TRAVEL_PLACE_CONTEXT => 'travel_place_shape';
use constant TRAVEL_PLACE_WARRANTY => '-7d';
use constant TRAVEL_PLACE_POINTS => 200;
use constant TRAVEL_PLACE_RADIUS_MIN => 1000;
use constant TRAVEL_PLACE_RADIUS_MAX => 50000;
use constant TRAVEL_PLACE_RADIUS_DEFAULT => 20000;
use constant TRAVEL_PLACE_NAME_LIMIT => 80;

sub _travel_place_num {
	my ($value) = @_;
	return undef unless defined $value && !ref $value && "$value" =~ /^-?\d+(?:\.\d+)?$/;
	return 0 + $value;
}

# A person's place name, trimmed and bounded. Control characters have no place
# in a query and an over-long name is not a place name.
sub travel_place_clean_name {
	my ($name) = @_;
	return '' unless defined $name && !ref $name;
	my $n = "$name";
	$n =~ s/[\x00-\x1f\x7f]//g;
	$n =~ s/^\s+|\s+$//g;
	$n =~ s/\s+/ /g;
	return '' unless length $n;
	return substr($n, 0, TRAVEL_PLACE_NAME_LIMIT);
}

# The radius a caller asked for, clamped to 1..50 km, or the default when none
# was given. Undef when the caller named a radius that is not a number.
sub travel_place_radius {
	my ($radius) = @_;
	return TRAVEL_PLACE_RADIUS_DEFAULT unless defined $radius && length "$radius";
	return undef unless "$radius" =~ /^\d+$/;
	my $r = 0 + $radius;
	$r = TRAVEL_PLACE_RADIUS_MIN if $r < TRAVEL_PLACE_RADIUS_MIN;
	$r = TRAVEL_PLACE_RADIUS_MAX if $r > TRAVEL_PLACE_RADIUS_MAX;
	return $r;
}

# The search centre the caller named, if any: { lat, lon } or undef. A centre
# that is half given or out of range is not a centre.
sub travel_place_centre {
	my ($lat, $lon) = @_;
	my $a = _travel_place_num($lat);
	my $b = _travel_place_num($lon);
	return undef unless defined $a && defined $b;
	return undef unless $a >= -90 && $a <= 90 && $b >= -180 && $b <= 180;
	return { lat => $a, lon => $b };
}

# The Overpass query for a named place across the boundary-like tag groups: an
# administrative or protected boundary, a park or nature reserve, a forest or
# conservation landuse, and a wood or wetland. `out geom` returns each way's
# own point list and each relation's member geometry, which is what the parser
# below reads. A centre adds an `around` box; without one the query is a
# worldwide name search, bounded by the name itself.
sub travel_place_query {
	my ($name, $centre, $radius) = @_;
	my $clean = travel_place_clean_name($name);
	return '' unless length $clean;
	my $escaped = &subs::plate_branch_escape($clean);
	return '' unless length $escaped;
	my $r = travel_place_radius($radius);
	$r = TRAVEL_PLACE_RADIUS_DEFAULT unless defined $r;
	my $near = '';
	if (ref $centre eq 'HASH' && defined $centre->{'lat'} && defined $centre->{'lon'}) {
		$near = '(around:' . $r . ',' . sprintf('%.7f', $centre->{'lat'}) . ',' . sprintf('%.7f', $centre->{'lon'}) . ')';
	}
	my $name_tag = '["name"~"' . $escaped . '",i]';
	my @clauses = (
		'nwr' . $name_tag . '["boundary"]' . $near . ';',
		'nwr' . $name_tag . '["leisure"~"park|nature_reserve|golf_course"]' . $near . ';',
		'nwr' . $name_tag . '["landuse"~"forest|meadow|recreation_ground|conservation"]' . $near . ';',
		'nwr' . $name_tag . '["natural"~"wood|wetland"]' . $near . ';',
	);
	return "[out:json][timeout:25];\n(\n  " . join("\n  ", @clauses) . "\n);\nout geom;\n";
}

# The place's own tag summary: the boundary-like tag that named it, so a list
# can show "protected_area" beside the name.
sub travel_place_kind {
	my ($tags) = @_;
	return '' unless ref $tags eq 'HASH';
	foreach my $key (qw(boundary leisure landuse natural)) {
		my $v = $tags->{$key};
		next unless defined $v && length "$v";
		$v =~ s/^\s+|\s+$//g;
		my $kind = $v;
		$kind = 'administrative' if $key eq 'boundary' && $v eq 'administrative' && defined $tags->{'admin_level'};
		return $kind;
	}
	return '';
}

# A ring's closed point list: valid points only, the first point repeated at the
# end so a shoelace and a point-in-polygon both see a closed ring. A ring with
# fewer than three distinct points is not a polygon.
sub travel_place_close_ring {
	my ($points) = @_;
	return [] unless ref $points eq 'ARRAY';
	my @out;
	foreach my $p ( @{$points} ) {
		next unless ref $p eq 'HASH';
		my $lat = _travel_place_num($p->{'lat'} // $p->{'latitude'});
		my $lon = _travel_place_num($p->{'lon'} // $p->{'longitude'});
		next unless defined $lat && defined $lon;
		next unless $lat >= -90 && $lat <= 90 && $lon >= -180 && $lon <= 180;
		push @out, { lat => $lat, lon => $lon };
	}
	return [] unless scalar @out >= 3;
	my $first = $out[0];
	my $last = $out[-1];
	push @out, { lat => $first->{'lat'}, lon => $first->{'lon'} }
		unless $first->{'lat'} == $last->{'lat'} && $first->{'lon'} == $last->{'lon'};
	return \@out;
}

# An open ring thinned to at most `$max` points by even stride, then closed
# again. The first point is always kept, so the ring still starts where the
# boundary did. A ring already at or under the cap is returned unchanged.
sub travel_place_simplify {
	my ($points, $max) = @_;
	my $ring = travel_place_close_ring($points);
	return [] unless scalar @{$ring};
	$max = TRAVEL_PLACE_POINTS unless defined $max && $max >= 4;
	my @open = @{$ring};
	pop @open if scalar @open > 1;   # drop the closing repeat
	my $n = scalar @open;
	if ($n > $max) {
		my $stride = $n / ($max - 1);
		my @kept;
		for (my $i = 0; $i < $max - 1; $i++) {
			my $idx = int($i * $stride + 0.5);
			$idx = $n - 1 if $idx > $n - 1;
			push @kept, $open[$idx] unless @kept && $kept[-1]{'lat'} == $open[$idx]{'lat'} && $kept[-1]{'lon'} == $open[$idx]{'lon'};
		}
		my $last = $open[-1];
		push @kept, $last unless @kept && $kept[-1]{'lat'} == $last->{'lat'} && $kept[-1]{'lon'} == $last->{'lon'};
		@open = @kept;
	}
	return [] unless scalar @open >= 3;
	push @open, { lat => $open[0]{'lat'}, lon => $open[0]{'lon'} };
	return \@open;
}

# A closed ring's area in square metres, planar about its first point: plenty
# for a place boundary and the same arithmetic the plate matcher uses.
sub travel_place_area_m2 {
	my ($points) = @_;
	my $ring = travel_place_close_ring($points);
	return 0 unless scalar @{$ring} >= 4;
	my $lat0 = $ring->[0]{'lat'};
	my $lon0 = $ring->[0]{'lon'};
	my $mpd_lat = 111194.9;
	my $mpd_lon = $mpd_lat * cos($lat0 * 3.14159265358979 / 180);
	my @xy = map { [ ($_->{'lon'} - $lon0) * $mpd_lon, ($_->{'lat'} - $lat0) * $mpd_lat ] } @{$ring};
	my $sum = 0;
	for (my $i = 0; $i < scalar @xy - 1; $i++) {
		$sum += ($xy[$i][0] * $xy[$i + 1][1]) - ($xy[$i + 1][0] * $xy[$i][1]);
	}
	my $area = abs($sum) / 2;
	return $area > 0 ? $area : 0;
}

# One candidate: its tag identity, its polygon areas (outer rings only - the
# plate model has no holes, so an inner ring is dropped rather than drawn as
# land), its bbox and centre.
sub _travel_place_candidate {
	my ($id, $type, $tags, $rings) = @_;
	$tags = {} unless ref $tags eq 'HASH';
	my @areas;
	my @all;
	foreach my $ring ( @{$rings || []} ) {
		my $simp = travel_place_simplify($ring, TRAVEL_PLACE_POINTS);
		next unless scalar @{$simp} >= 4;
		push @areas, { shape => 'polygon', points => [ map { { lat => $_->{'lat'}, lon => $_->{'lon'} } } @{$simp} ] };
		push @all, @{$simp};
	}
	return undef unless @areas;
	my $name = $tags->{'name'} // $tags->{'name:en'} // '';
	$name =~ s/^\s+|\s+$//g;
	my $lat_min = min(map { $_->{'lat'} } @all);
	my $lat_max = max(map { $_->{'lat'} } @all);
	my $lon_min = min(map { $_->{'lon'} } @all);
	my $lon_max = max(map { $_->{'lon'} } @all);
	my $area = 0;
	$area += travel_place_area_m2($_->{'points'}) for @areas;
	return {
		id => "$type/$id",
		name => $name,
		kind => travel_place_kind($tags),
		areas => \@areas,
		bbox => {
			nw => { lat => $lat_max, lon => $lon_min },
			se => { lat => $lat_min, lon => $lon_max },
		},
		centre => { lat => ($lat_min + $lat_max) / 2, lon => ($lon_min + $lon_max) / 2 },
		area_m2 => int($area),
	};
}

# Overpass JSON to candidates. A way's own geometry is one ring; a relation's
# outer members are polygons and its inner members are dropped (the plate model
# has no holes), which is the safe reading of a multipolygon. A node is never
# a boundary ground and is skipped.
sub travel_place_parse {
	my ($body) = @_;
	my $elements = (ref $body eq 'HASH' && ref $body->{'elements'} eq 'ARRAY') ? $body->{'elements'} : [];
	my @out;
	foreach my $el ( @{$elements} ) {
		next unless ref $el eq 'HASH';
		my $type = $el->{'type'} // '';
		my $id = $el->{'id'} // '';
		my $tags = ref $el->{'tags'} eq 'HASH' ? $el->{'tags'} : {};
		my @rings;
		if ($type eq 'way' && ref $el->{'geometry'} eq 'ARRAY') {
			push @rings, $el->{'geometry'};
		}
		elsif ($type eq 'relation' && ref $el->{'members'} eq 'ARRAY') {
			foreach my $m ( @{ $el->{'members'} } ) {
				next unless ref $m eq 'HASH';
				next unless ($m->{'type'} // '') eq 'way';
				next unless ($m->{'role'} // '') eq 'outer' || ($m->{'role'} // '') eq '';
				next unless ref $m->{'geometry'} eq 'ARRAY';
				push @rings, $m->{'geometry'};
			}
		}
		next unless @rings;
		my $cand = _travel_place_candidate($id, $type, $tags, \@rings);
		push @out, $cand if $cand;
	}
	# biggest ground first: the main boundary before a small annex
	@out = sort { ($b->{'area_m2'} || 0) <=> ($a->{'area_m2'} || 0) || $a->{'name'} cmp $b->{'name'} } @out;
	splice(@out, 20) if @out > 20;
	return \@out;
}

# The candidates whose name is the one asked for (case- and space-insensitive).
# A single exact match is the default the caller offers without a pick.
sub travel_place_exact {
	my ($candidates, $name) = @_;
	my $want = lc(travel_place_clean_name($name));
	$want =~ s/\s+/ /g;
	return [] unless length $want;
	my @exact = grep {
		my $n = lc(travel_place_clean_name($_->{'name'} // ''));
		$n =~ s/\s+/ /g;
		$n eq $want;
	} @{ ref $candidates eq 'ARRAY' ? $candidates : [] };
	return \@exact;
}

# The cache key for one lookup: name, centre (when given) and radius.
sub travel_place_cache_key {
	my ($name, $centre, $radius) = @_;
	my $clean = join ' ', split ' ', lc(travel_place_clean_name($name));
	my $r = travel_place_radius($radius);
	$r = TRAVEL_PLACE_RADIUS_DEFAULT unless defined $r;
	my $at = '';
	if (ref $centre eq 'HASH' && defined $centre->{'lat'} && defined $centre->{'lon'}) {
		$at = sprintf('%.3f,%.3f', $centre->{'lat'}, $centre->{'lon'});
	}
	return $clean . '|' . $at . '|' . $r;
}

1;
