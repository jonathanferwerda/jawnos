package subs;

# Usual paths and one-time spots: from the recorded `continent` fixes, derive the
# ground walked repeatedly and the ground stood at once. Fixes are bucketed into
# a ~50 m grid; a cell seen on at least three distinct days is "usual", an edge
# between consecutive cells of one appointment/track traversed at least three
# times is "usual", and a cell seen on exactly one distinct day (and not in any
# usual edge) is "once". One house-wide cache row keeps the answer for a day.
#
# Honest limits, stated in the output rather than hidden: a phone parked at a
# spot with jitter looks like a cell seen many days, so a cell counts as a visit
# to that place; the edges are from consecutive fixes of the same session, so
# two short sessions' endpoints never make an edge. A bounded window (default 90
# days, at most 5000 fixes) keeps the rebuild cheap.

use strict;
use warnings;
use utf8;
use feature 'signatures';
no warnings 'experimental::signatures';
no warnings 'uninitialized';

use constant TRAVEL_PATHS_CONTEXT => 'travel_paths';
use constant TRAVEL_PATHS_WARRANTY => '-1d';
use constant TRAVEL_PATHS_WINDOW_MS => 90 * 86400 * 1000;
use constant TRAVEL_PATHS_LIMIT => 5000;
use constant TRAVEL_PATHS_CELL_M => 50;
use constant TRAVEL_PATHS_ASSEMBLY_M => 500;
use constant TRAVEL_PATHS_USUAL_DAYS => 3;
use constant TRAVEL_PATHS_USUAL_EDGE => 3;
use constant TRAVEL_PATHS_TOP => 40;

sub _travel_paths_num {
	my ($value) = @_;
	return undef unless defined $value && !ref $value && "$value" =~ /^-?\d+(?:\.\d+)?$/;
	return 0 + $value;
}

# The grid cell a point falls in at ~50 m: the same patch of ground named the
# same way on every fix, computed about that latitude so the cell size holds
# everywhere.
sub travel_paths_cell {
	my ($lat, $lon, $size) = @_;
	$size = TRAVEL_PATHS_CELL_M unless defined $size && $size >= 5;
	my $a = _travel_paths_num($lat);
	my $b = _travel_paths_num($lon);
	return undef unless defined $a && defined $b;
	return undef unless $a >= -90 && $a <= 90 && $b >= -180 && $b <= 180;
	my $lat_step = $size / 111194.9;
	my $lon_step = $size / (111194.9 * cos($a * 3.14159265358979 / 180));
	$lon_step = $lat_step if $lon_step < $lat_step;
	my $y = int($a / $lat_step);
	my $x = int($b / $lon_step);
	return $y . ':' . $x;
}

# The epoch-millisecond day a moment falls on (UTC), for the "distinct days"
# count.
sub travel_paths_day {
	my ($ts) = @_;
	my $t = _travel_paths_num($ts);
	return undef unless defined $t;
	my $seconds = $t > 1e11 ? $t / 1000 : $t;
	return int($seconds / 86400);
}

# The fixes the derivation reads: the newest $limit rows inside the window, with
# their appointment/session prefix (the uuid before the first '-') and their day.
# A bounded, read-only query.
sub travel_paths_fixes {
	my ($opts) = @_;
	$opts = {} unless ref $opts eq 'HASH';
	my $now = _travel_paths_num($opts->{'now'});
	$now = &subs::rightNow() unless defined $now;
	my $window = _travel_paths_num($opts->{'window_ms'});
	$window = TRAVEL_PATHS_WINDOW_MS unless defined $window && $window > 0;
	my $limit = _travel_paths_num($opts->{'limit'});
	$limit = TRAVEL_PATHS_LIMIT unless defined $limit && $limit > 0;
	$limit = TRAVEL_PATHS_LIMIT if $limit > TRAVEL_PATHS_LIMIT;
	$limit = int($limit);
	my $rows = eval {
		&subs::db_query(
			'select uuid, app, latitude, longitude, timestamp from continent where cast(timestamp as integer) >= ? and cast(timestamp as integer) <= ? and latitude is not null and latitude != \'\' and longitude is not null and longitude != \'\' and (type is null or (type != ? and type != ?)) order by cast(timestamp as integer) desc limit ' . $limit,
			int($now - $window), int($now), 'temporary', 'archived_temporary'
		)->hashes;
	} || [];
	my @fixes;
	foreach my $r ( @{$rows} ) {
		next unless ref $r eq 'HASH';
		my $lat = _travel_paths_num($r->{'latitude'});
		my $lon = _travel_paths_num($r->{'longitude'});
		my $ts  = _travel_paths_num($r->{'timestamp'});
		next unless defined $lat && defined $lon && defined $ts;
		my $uuid = defined $r->{'uuid'} ? "$r->{'uuid'}" : '';
		(my $session = $uuid) =~ s/-.*$//;
		push @fixes, {
			lat => $lat,
			lon => $lon,
			timestamp => int($ts),
			day => travel_paths_day($ts),
			session => $session,
			app => ($r->{'app'} // ''),
		};
	}
	# oldest first: edges read in the order the person walked
	return [ sort { $a->{'timestamp'} <=> $b->{'timestamp'} } @fixes ];
}

# From fixes to the summary: usual cells (>= 3 distinct days), usual edges
# (>= 3 traversals of one session's consecutive cells), and once cells (one
# distinct day, no usual edge). Each entry names its cell and how many days /
# traversals it had; an edge also names the two cells' centres so a line
# overlay can draw it.
sub travel_paths_build {
	my ($fixes, $opts) = @_;
	$fixes = [] unless ref $fixes eq 'ARRAY';
	$opts = {} unless ref $opts eq 'HASH';
	my $cell_size = _travel_paths_num($opts->{'cell_m'}) // TRAVEL_PATHS_CELL_M;
	my $assembly = _travel_paths_num($opts->{'assembly_m'}) // TRAVEL_PATHS_ASSEMBLY_M;
	my $usual_days = _travel_paths_num($opts->{'usual_days'}) // TRAVEL_PATHS_USUAL_DAYS;
	my $usual_edge = _travel_paths_num($opts->{'usual_edge'}) // TRAVEL_PATHS_USUAL_EDGE;
	my %cell;
	my %edge;
	my %last_cell_for_session;
	foreach my $f ( @{$fixes} ) {
		next unless ref $f eq 'HASH';
		my $key = travel_paths_cell($f->{'lat'}, $f->{'lon'}, $cell_size);
		next unless defined $key;
		my $day = defined $f->{'day'} ? $f->{'day'} : travel_paths_day($f->{'timestamp'});
		my $c = $cell{$key} ||= { key => $key, days => {}, lat => $f->{'lat'}, lon => $f->{'lon'}, sessions => {}, fixes => 0 };
		$c->{'days'}{$day} = 1 if defined $day;
		$c->{'fixes'}++;
		my $session = $f->{'session'} // '';
		$c->{'sessions'}{$session} = 1 if length $session;
		# an edge only between consecutive fixes of one session that are close
		# enough to be one walk: a gap over the assembly distance is a ride or a
		# silent phone, not a path the person took
		if (length $session) {
			my $prev = $last_cell_for_session{$session};
			if ($prev && $prev->{'key'} ne $key) {
				my $d = &subs::geodesic_offset($prev->{'lat'}, $prev->{'lon'}, $f->{'lat'}, $f->{'lon'})->{'metres'};
				if (defined $d && $d > 0 && $d <= $assembly) {
					my $ek = $prev->{'key'} . '>' . $key;
					my $e = $edge{$ek} ||= { from => $prev->{'key'}, to => $key, count => 0, sessions => {}, from_lat => $prev->{'lat'}, from_lon => $prev->{'lon'}, to_lat => $f->{'lat'}, to_lon => $f->{'lon'} };
					$e->{'count'}++;
					$e->{'sessions'}{$session} = 1;
				}
			}
			$last_cell_for_session{$session} = { key => $key, lat => $f->{'lat'}, lon => $f->{'lon'} };
		}
	}
	my %in_usual_edge;
	my @usual_edges;
	foreach my $e ( values %edge ) {
		next unless $e->{'count'} >= $usual_edge;
		$in_usual_edge{$e->{'from'}} = 1;
		$in_usual_edge{$e->{'to'}} = 1;
		push @usual_edges, {
			from => $e->{'from'}, to => $e->{'to'},
			count => $e->{'count'},
			from_lat => $e->{'from_lat'}, from_lon => $e->{'from_lon'},
			to_lat => $e->{'to_lat'}, to_lon => $e->{'to_lon'},
		};
	}
	@usual_edges = sort { $b->{'count'} <=> $a->{'count'} || $a->{'from'} cmp $b->{'from'} || $a->{'to'} cmp $b->{'to'} } @usual_edges;
	my (@usual_cells, @once);
	foreach my $c ( values %cell ) {
		my $days = scalar keys %{ $c->{'days'} };
		if ($days >= $usual_days) {
			push @usual_cells, {
				key => $c->{'key'}, days => $days, sessions => scalar keys %{ $c->{'sessions'} },
				lat => $c->{'lat'}, lon => $c->{'lon'}, fixes => $c->{'fixes'},
			};
		}
		elsif ($days == 1 && !$in_usual_edge{$c->{'key'}}) {
			push @once, {
				key => $c->{'key'}, days => $days, lat => $c->{'lat'}, lon => $c->{'lon'},
				at => (sort { $b <=> $a } keys %{ $c->{'days'} })[0],
			};
		}
	}
	@usual_cells = sort { $b->{'days'} <=> $a->{'days'} || $b->{'fixes'} <=> $a->{'fixes'} || $a->{'key'} cmp $b->{'key'} } @usual_cells;
	@once = sort { ($b->{'at'} || 0) <=> ($a->{'at'} || 0) || $a->{'key'} cmp $b->{'key'} } @once;
	my $top = _travel_paths_num($opts->{'top'}) // TRAVEL_PATHS_TOP;
	$top = int($top);
	$top = 1 if $top < 1;
	splice(@usual_cells, $top) if @usual_cells > $top;
	splice(@usual_edges, $top) if @usual_edges > $top;
	splice(@once, $top) if @once > $top;
	return {
		at => &subs::rightNow(),
		cell_m => $cell_size,
		fixes => scalar @{$fixes},
		usual_cells => \@usual_cells,
		usual_edges => \@usual_edges,
		once => \@once,
	};
}

# The usual-paths summary: reads the cached row when fresh, else builds it
# (bounded) and stores it for a day.
sub travel_paths_summary {
	my ($opts) = @_;
	$opts = {} unless ref $opts eq 'HASH';
	my $now = _travel_paths_num($opts->{'now'}) // &subs::rightNow();
	my $cached = eval { &subs::cache_get({ app => 'travel', context => TRAVEL_PATHS_CONTEXT, subcontext => 'house' }) };
	if (ref $cached eq 'HASH' && ref $cached->{'usual_cells'} eq 'ARRAY'
		&& (($cached->{'at'} || 0) + 0) > $now - 86400 * 1000) {
		return $cached;
	}
	my $fixes = &travel_paths_fixes({ now => $now });
	my $built = &travel_paths_build($fixes, {});
	eval { &subs::cache_set({ app => 'travel', context => TRAVEL_PATHS_CONTEXT, subcontext => 'house', warranty => TRAVEL_PATHS_WARRANTY }, $built) };
	return $built;
}

# The names a panel context can cite: the top usual cells' nearest measured
# place names (within 2 km) and the newest one-time spots' names, never a
# coordinate string.
sub travel_paths_named {
	my ($summary, $places) = @_;
	$summary = {} unless ref $summary eq 'HASH';
	$places = [] unless ref $places eq 'ARRAY';
	my @names;
	foreach my $c ( @{ $summary->{'usual_cells'} || [] }[ 0 .. 7 ] ) {
		next unless ref $c eq 'HASH';
		my ($near) = sort { $a->[0] <=> $b->[0] }
			map { [ &subs::geodesic_offset($c->{'lat'}, $c->{'lon'}, $_->{'lat'}, $_->{'lon'})->{'metres'}, $_->{'name'} ] }
			grep { ref $_ eq 'HASH' && defined $_->{'lat'} && defined $_->{'lon'} && length($_->{'name'} // '') }
			@{$places};
		if ($near && defined $near->[0] && $near->[0] <= 2000) {
			push @names, $near->[1] . ' (' . int($c->{'days'}) . ' days)';
		}
		else {
			push @names, 'an unnamed spot visited ' . int($c->{'days'}) . ' days';
		}
	}
	return { names => \@names, once => scalar @{ $summary->{'once'} || [] } };
}

1;
