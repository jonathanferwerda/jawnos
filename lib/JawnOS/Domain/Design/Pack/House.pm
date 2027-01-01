package subs;

# House pack (slice 7): the floorplan model and its advisory checks. The pack
# is data plus this kernel-side helper: the Design document's `entities` graph
# carries the typed house entities (storey, wall, opening); rooms are derived
# from the wall centrelines (closed faces) and never stored.
#
# All lengths are stored in SI millimetres. The design's display unit (mm, cm,
# in) only formats a dimension or an area. Loaded on demand by
# lib/JawnOS/Domain/Loader.pm; the JS part public/js/manager/design/packs/house.js
# registers the pack in jawnosDesignPacks.
use strict;
use warnings;
use utf8;

my $PI = 3.14159265358979323846;
my @HOUSE_TYPES = qw(storey wall opening);
my $DEFAULT_THICKNESS = 100;
my $DEFAULT_HEIGHT = 2700;
my $DEFAULT_DOOR_WIDTH = 900;
my $DEFAULT_DOOR_HEIGHT = 2100;
my $DEFAULT_WINDOW_WIDTH = 1200;
my $DEFAULT_WINDOW_HEIGHT = 1200;
my $DEFAULT_WINDOW_SILL = 900;
my $DEFAULT_STOREY_MIN = 2100;
my $DEFAULT_STOREY_MAX = 4000;
my @HOUSE_PRIMITIVES = qw(geometry mass_cg beam_deflection lumped_thermal);

sub _house_num {
	my ($v) = @_;
	return undef if !defined $v || ref $v;
	$v =~ s/^\s+|\s+$//g;
	return undef unless $v =~ /\A[-+]?(?:\d+\.?\d*|\.\d+)(?:[eE][-+]?\d+)?\z/;
	return 0 + $v;
}

sub _house_id { my ($v) = @_; return '' if !defined $v || ref $v; $v = "$v"; $v =~ s/[^A-Za-z0-9_]//g; return substr($v, 0, 40); }

sub _house_pt {
	my ($p) = @_;
	return undef unless ref $p eq 'HASH';
	my $x = _house_num($p->{'x'});
	my $y = _house_num($p->{'y'});
	return undef unless defined $x && defined $y;
	return { x => $x, y => $y };
}

sub _house_clean {
	my ($e) = @_;
	return undef unless ref $e eq 'HASH';
	my $type = defined $e->{'type'} && !ref $e->{'type'} ? lc $e->{'type'} : '';
	return undef unless $type eq 'storey' || $type eq 'wall' || $type eq 'opening';
	my $id = _house_id($e->{'id'});
	return undef unless length $id;
	my $props = ref $e->{'props'} eq 'HASH' ? $e->{'props'} : {};
	my %out = ( type => $type, id => $id, props => {}, relations => ref $e->{'relations'} eq 'ARRAY' ? [ @{ $e->{'relations'} } ] : [] );
	if ($type eq 'storey') {
		my $name = defined $props->{'name'} && !ref $props->{'name'} ? "$props->{'name'}" : 'Ground';
		my $elev = _house_num( $props->{'elevation_mm'} );
		my $height = _house_num( $props->{'height_mm'} );
		$out{'props'} = {
			name => $name,
			elevation_mm => defined $elev ? $elev : 0,
			height_mm => defined $height ? $height : $DEFAULT_HEIGHT,
		};
	}
	elsif ($type eq 'wall') {
		my $from = _house_pt( $props->{'from'} );
		my $to = _house_pt( $props->{'to'} );
		return undef unless $from && $to;
		my $th = _house_num( $props->{'thickness_mm'} );
		my $h = _house_num( $props->{'height_mm'} );
		my $kind = defined $props->{'kind'} && !ref $props->{'kind'} && $props->{'kind'} =~ /\A(?:interior|exterior)\z/ ? $props->{'kind'} : 'interior';
		my $storey = _house_id( $props->{'storey'} );
		$out{'props'} = {
			from => $from, to => $to,
			thickness_mm => defined $th ? $th : $DEFAULT_THICKNESS,
			height_mm => defined $h ? $h : $DEFAULT_HEIGHT,
			kind => $kind,
			( length $storey ? ( storey => $storey ) : () ),
		};
		$out{'relations'} = [ { type => 'belongs', to => $storey } ] if length $storey;
	}
	elsif ($type eq 'opening') {
		my $kind = defined $props->{'kind'} && !ref $props->{'kind'} && lc $props->{'kind'} eq 'window' ? 'window' : 'door';
		my $width = _house_num( $props->{'width_mm'} );
		my $height = _house_num( $props->{'height_mm'} );
		my $sill = _house_num( $props->{'sill_mm'} );
		my $offset = _house_num( $props->{'offset_mm'} );
		my $wall = _house_id( $props->{'wall'} );
		$out{'props'} = {
			kind => $kind,
			width_mm => defined $width ? $width : ( $kind eq 'window' ? $DEFAULT_WINDOW_WIDTH : $DEFAULT_DOOR_WIDTH ),
			height_mm => defined $height ? $height : ( $kind eq 'window' ? $DEFAULT_WINDOW_HEIGHT : $DEFAULT_DOOR_HEIGHT ),
			sill_mm => defined $sill ? $sill : ( $kind eq 'window' ? $DEFAULT_WINDOW_SILL : 0 ),
			offset_mm => defined $offset ? $offset : 0,
			( length $wall ? ( wall => $wall ) : () ),
		};
		$out{'relations'} = [ { type => 'on', to => $wall } ] if length $wall;
	}
	return \%out;
}

# Normalise a Design document (or a house subset with `entities`): keep the
# house entities clean and drop derived rooms; non-house entities pass through.
sub design_house_normalise {
	my ($doc) = @_;
	$doc = {} unless ref $doc eq 'HASH';
	my %out = %{$doc};
	my @entities;
	foreach my $e ( @{ ref $doc->{'entities'} eq 'ARRAY' ? $doc->{'entities'} : [] } ) {
		next unless ref $e eq 'HASH';
		my $type = defined $e->{'type'} && !ref $e->{'type'} ? lc $e->{'type'} : '';
		if ( $type eq 'room' ) { next; }
		if ( $type eq 'storey' || $type eq 'wall' || $type eq 'opening' ) {
			my $clean = _house_clean($e);
			push @entities, $clean if $clean;
		}
		else {
			push @entities, $e;
		}
	}
	$out{'entities'} = \@entities;
	return \%out;
}

sub _house_entities {
	my ($doc) = @_;
	$doc = design_house_normalise($doc);
	return @{ $doc->{'entities'} };
}

sub _house_next_id {
	my ($doc, $prefix) = @_;
	my $n = 1;
	foreach my $e ( _house_entities($doc) ) {
		my $id = $e->{'id'} // '';
		$n = $1 + 1 if $id =~ /\A\Q$prefix\E(\d+)\z/ && $1 + 1 > $n;
	}
	return $prefix . $n;
}

sub _house_wall_length {
	my ($w) = @_;
	my $p = $w->{'props'};
	return sqrt( ( $p->{'to'}{'x'} - $p->{'from'}{'x'} ) ** 2 + ( $p->{'to'}{'y'} - $p->{'from'}{'y'} ) ** 2 );
}

# The pack declaration the kernel validates with subs::design_pack_validate.
sub design_house_schema {
	return {
		id => 'house',
		title => 'House',
		entity_schema => {
			storey => { required => [ 'id', 'name' ], props => { name => 'string', elevation_mm => 'number', height_mm => 'number' } },
			wall => {
				required => [ 'id', 'from', 'to' ],
				props => { from => 'point', to => 'point', thickness_mm => 'number', height_mm => 'number', kind => [ 'interior', 'exterior' ], storey => 'string' },
			},
			opening => {
				required => [ 'id', 'wall' ],
				props => { kind => [ 'door', 'window' ], width_mm => 'number', height_mm => 'number', sill_mm => 'number', offset_mm => 'number', wall => 'string' },
			},
			room => { derived => 1, props => { name => 'string', area_mm2 => 'number', polygon => 'array' } },
		},
		primitives => [ @HOUSE_PRIMITIVES ],
		rules => [
			{ id => 'wall_no_thickness', severity => 'error', check => 'design_house_rules', message => 'A wall has no thickness.' },
			{ id => 'opening_wider_than_wall', severity => 'error', check => 'design_house_rules', message => 'An opening is wider than its wall or extends past it.' },
			{ id => 'open_room', severity => 'warning', check => 'design_house_rules', message => 'A wall chain is open (no closed room).' },
			{ id => 'storey_height_range', severity => 'warning', check => 'design_house_rules', message => 'A storey height is outside the configured range.' },
		],
		views => [ qw(sketch view3d sheet) ],
		libraries => { fields => 'hash', provenance => 'hash', source => 'string' },
		exporters => [
			{ id => 'plan_svg', format => 'svg', label => 'Plan SVG', run => 'plan_svg' },
			{ id => 'plan_pdf', format => 'pdf', label => 'Plan PDF', run => 'plan_pdf' },
		],
	};
}

# Add a wall to the plan. from/to in millimetres; thickness_mm and height_mm
# default to 100 and 2700. A zero-length wall is refused.
sub design_house_add_wall {
	my ($doc, %a) = @_;
	$doc = design_house_normalise($doc);
	my $from = _house_pt( $a{'from'} );
	my $to = _house_pt( $a{'to'} );
	return { ok => 0, reason => 'a wall needs from and to points', entities => $doc->{'entities'} } unless $from && $to;
	my $len = sqrt( ( $to->{'x'} - $from->{'x'} ) ** 2 + ( $to->{'y'} - $from->{'y'} ) ** 2 );
	return { ok => 0, reason => 'a wall needs two different points', entities => $doc->{'entities'} } if $len < 1e-6;
	my $id = _house_next_id( $doc, 'w' );
	my $th = _house_num( $a{'thickness_mm'} );
	my $h = _house_num( $a{'height_mm'} );
	my $kind = defined $a{'kind'} && $a{'kind'} =~ /\A(?:interior|exterior)\z/ ? $a{'kind'} : 'interior';
	my $storey = _house_id( $a{'storey'} );
	my $wall = {
		type => 'wall', id => $id,
		props => {
			from => $from, to => $to,
			thickness_mm => defined $th ? $th : $DEFAULT_THICKNESS,
			height_mm => defined $h ? $h : $DEFAULT_HEIGHT,
			kind => $kind,
			( length $storey ? ( storey => $storey ) : () ),
		},
		relations => length $storey ? [ { type => 'belongs', to => $storey } ] : [],
	};
	push @{ $doc->{'entities'} }, $wall;
	$doc = design_house_normalise($doc);
	return { ok => 1, id => $id, wall => $wall, entities => $doc->{'entities'}, length_mm => 0 + sprintf( '%.6g', $len ) };
}

# Add a door or window on a wall: width_mm, height_mm, sill_mm and offset_mm
# (from the wall's from point along its centreline). A wider-than-wall opening
# is allowed here and flagged by the opening_wider_than_wall rule.
sub design_house_add_opening {
	my ($doc, %a) = @_;
	$doc = design_house_normalise($doc);
	my $wall_id = _house_id( $a{'wall'} );
	my ($wall) = grep { ( $_->{'type'} // '' ) eq 'wall' && ( $_->{'id'} // '' ) eq $wall_id } _house_entities($doc);
	return { ok => 0, reason => 'no such wall', entities => $doc->{'entities'} } unless $wall;
	my $kind = defined $a{'kind'} && lc $a{'kind'} eq 'window' ? 'window' : 'door';
	my $width = _house_num( $a{'width_mm'} );
	$width = $kind eq 'window' ? $DEFAULT_WINDOW_WIDTH : $DEFAULT_DOOR_WIDTH unless defined $width;
	return { ok => 0, reason => 'the opening width must be positive', entities => $doc->{'entities'} } unless $width > 0;
	my $height = _house_num( $a{'height_mm'} );
	$height = $kind eq 'window' ? $DEFAULT_WINDOW_HEIGHT : $DEFAULT_DOOR_HEIGHT unless defined $height;
	my $sill = _house_num( $a{'sill_mm'} );
	$sill = $kind eq 'window' ? $DEFAULT_WINDOW_SILL : 0 unless defined $sill;
	$sill = 0 if $kind ne 'window' && $sill < 0;
	my $offset = _house_num( $a{'offset_mm'} );
	if ( !defined $offset ) {
		my $len = _house_wall_length($wall);
		$offset = ( $len - $width ) / 2;
		$offset = 0 if $offset < 0;
	}
	$offset = 0 if $offset < 0;
	my $id = _house_next_id( $doc, 'o' );
	my $opening = {
		type => 'opening', id => $id,
		props => { kind => $kind, width_mm => $width, height_mm => $height, sill_mm => $sill, offset_mm => $offset, wall => $wall_id },
		relations => [ { type => 'on', to => $wall_id } ],
	};
	push @{ $doc->{'entities'} }, $opening;
	$doc = design_house_normalise($doc);
	return { ok => 1, id => $id, opening => $opening, entities => $doc->{'entities'} };
}

# Change a wall's thickness/height/kind (or its endpoints).
sub design_house_set_wall {
	my ($doc, $id, %a) = @_;
	$doc = design_house_normalise($doc);
	$id = _house_id($id);
	my ($wall) = grep { ( $_->{'type'} // '' ) eq 'wall' && ( $_->{'id'} // '' ) eq $id } @{ $doc->{'entities'} };
	return { ok => 0, reason => "no wall '$id'", entities => $doc->{'entities'} } unless $wall;
	foreach my $k (qw(thickness_mm height_mm)) {
		my $v = _house_num( $a{$k} );
		$wall->{'props'}{$k} = $v if defined $v;
	}
	if ( defined $a{'kind'} && !ref $a{'kind'} && $a{'kind'} =~ /\A(?:interior|exterior)\z/ ) { $wall->{'props'}{'kind'} = $a{'kind'}; }
	if ( ref $a{'from'} eq 'HASH' || ref $a{'to'} eq 'HASH' ) {
		my $from = ref $a{'from'} eq 'HASH' ? _house_pt( $a{'from'} ) : $wall->{'props'}{'from'};
		my $to = ref $a{'to'} eq 'HASH' ? _house_pt( $a{'to'} ) : $wall->{'props'}{'to'};
		return { ok => 0, reason => 'bad wall endpoints', entities => $doc->{'entities'} } unless $from && $to;
		$wall->{'props'}{'from'} = $from;
		$wall->{'props'}{'to'} = $to;
	}
	$doc = design_house_normalise($doc);
	return { ok => 1, id => $id, wall => $wall, entities => $doc->{'entities'} };
}

# Delete a house entity by id; deleting a wall removes its openings.
sub design_house_delete {
	my ($doc, $id) = @_;
	$doc = design_house_normalise($doc);
	$id = _house_id($id);
	my $before = scalar @{ $doc->{'entities'} };
	my %drop = ( $id => 1 );
	foreach my $e ( _house_entities($doc) ) {
		if ( ( $e->{'type'} // '' ) eq 'opening' && ( $e->{'props'}{'wall'} // '' ) eq $id ) { $drop{ $e->{'id'} } = 1; }
	}
	my @keep = grep { !$drop{ $_->{'id'} // '' } } @{ $doc->{'entities'} };
	return { ok => 0, reason => "no item '$id'", entities => $doc->{'entities'} } if scalar(@keep) == $before;
	$doc->{'entities'} = \@keep;
	$doc = design_house_normalise($doc);
	return { ok => 1, entities => $doc->{'entities'} };
}

# ---- room detection and areas ---------------------------------------------
sub _house_shoelace {
	my ($pts) = @_;
	my $sum = 0;
	for my $i ( 0 .. $#$pts ) {
		my $a = $pts->[$i];
		my $b = $pts->[ ( $i + 1 ) % scalar @{$pts} ];
		$sum += $a->{'x'} * $b->{'y'} - $b->{'x'} * $a->{'y'};
	}
	return $sum / 2;
}

sub _house_centroid {
	my ($pts) = @_;
	my ( $cx, $cy, $a2 ) = ( 0, 0, 0 );
	for my $i ( 0 .. $#$pts ) {
		my $a = $pts->[$i];
		my $b = $pts->[ ( $i + 1 ) % scalar @{$pts} ];
		my $cross = $a->{'x'} * $b->{'y'} - $b->{'x'} * $a->{'y'};
		$a2 += $cross;
		$cx += ( $a->{'x'} + $b->{'x'} ) * $cross;
		$cy += ( $a->{'y'} + $b->{'y'} ) * $cross;
	}
	return { x => 0, y => 0 } if abs($a2) < 1e-9;
	return { x => $cx / ( 3 * $a2 ), y => $cy / ( 3 * $a2 ) };
}

# Detect the closed rooms from the wall centrelines: planar face traversal over
# the endpoint graph (endpoints within `tol` mm are one vertex). Each face with
# a positive signed area is a room; dangling wall ends are returned open_ends.
sub design_house_rooms {
	my ($doc, %opt) = @_;
	$doc = design_house_normalise($doc);
	my $tol = _house_num( $opt{'tol'} );
	$tol = 5 unless defined $tol && $tol > 0;
	my @walls = grep { ( $_->{'type'} // '' ) eq 'wall' } _house_entities($doc);
	my @verts;
	my $vertex_for = sub {
		my ($p) = @_;
		for my $i ( 0 .. $#verts ) {
			return $i if abs( $verts[$i]{'x'} - $p->{'x'} ) <= $tol && abs( $verts[$i]{'y'} - $p->{'y'} ) <= $tol;
		}
		push @verts, { x => $p->{'x'}, y => $p->{'y'} };
		return $#verts;
	};
	foreach my $w (@walls) {
		$vertex_for->( $w->{'props'}{'from'} );
		$vertex_for->( $w->{'props'}{'to'} );
	}
	my @edges;
	# Split each wall at any vertex that lies on it (a wall meeting another
	# wall's middle is a T-junction): the planar graph needs the crossing vertex
	# on both walls so the faces close at the joint.
	foreach my $w (@walls) {
		my $p = $w->{'props'}{'from'};
		my $q = $w->{'props'}{'to'};
		my ( $dx, $dy ) = ( $q->{'x'} - $p->{'x'}, $q->{'y'} - $p->{'y'} );
		my $len2 = $dx * $dx + $dy * $dy;
		next if $len2 < 1e-12;
		my @on;
		for my $vi ( 0 .. $#verts ) {
			my $vx = $verts[$vi]{'x'} - $p->{'x'};
			my $vy = $verts[$vi]{'y'} - $p->{'y'};
			my $t = ( $vx * $dx + $vy * $dy ) / $len2;
			next if $t < -1e-9 || $t > 1 + 1e-9;
			my $px = $vx - $t * $dx;
			my $py = $vy - $t * $dy;
			next if sqrt( $px * $px + $py * $py ) > $tol;
			push @on, [ $t, $vi ];
		}
		@on = sort { $a->[0] <=> $b->[0] || $a->[1] <=> $b->[1] } @on;
		my @chain;
		for my $o (@on) { push @chain, $o->[1] unless @chain && $chain[-1] == $o->[1]; }
		for my $k ( 0 .. $#chain - 1 ) {
			next if $chain[$k] == $chain[ $k + 1 ];
			push @edges, { id => $w->{'id'}, a => $chain[$k], b => $chain[ $k + 1 ] };
		}
	}
	my @adj = map { [] } ( 0 .. $#verts );
	for my $ei ( 0 .. $#edges ) {
		my ( $a, $b ) = ( $edges[$ei]{'a'}, $edges[$ei]{'b'} );
		my $ang_ab = atan2( $verts[$b]{'y'} - $verts[$a]{'y'}, $verts[$b]{'x'} - $verts[$a]{'x'} );
		my $ang_ba = atan2( $verts[$a]{'y'} - $verts[$b]{'y'}, $verts[$a]{'x'} - $verts[$b]{'x'} );
		push @{ $adj[$a] }, { to => $b, edge => $ei, angle => $ang_ab };
		push @{ $adj[$b] }, { to => $a, edge => $ei, angle => $ang_ba };
	}
	for my $list (@adj) {
		@{$list} = sort { $a->{'angle'} <=> $b->{'angle'} || $a->{'edge'} <=> $b->{'edge'} } @{$list};
	}
	my %used;
	my @rooms;
	for my $ei ( 0 .. $#edges ) {
		for my $dir ( 0, 1 ) {
			my ( $su, $sv ) = $dir ? ( $edges[$ei]{'b'}, $edges[$ei]{'a'} ) : ( $edges[$ei]{'a'}, $edges[$ei]{'b'} );
			next if $used{"$ei:$su"};
			my ( $u, $v, $cur_e ) = ( $su, $sv, $ei );
			my ( @cycle, @wall_ids );
			my $guard = 0;
			while ( !$used{"$cur_e:$u"} && $guard++ < 10000 ) {
				$used{"$cur_e:$u"} = 1;
				push @cycle, $u;
				push @wall_ids, $edges[$cur_e]{'id'};
				my @out = @{ $adj[$v] };
				my $k = -1;
				for my $j ( 0 .. $#out ) {
					if ( $out[$j]{'edge'} == $cur_e && $out[$j]{'to'} == $u ) { $k = $j; last; }
				}
				last if $k < 0;
				my $next = $out[ ( $k - 1 + scalar(@out) ) % scalar(@out) ];
				( $u, $v, $cur_e ) = ( $v, $next->{'to'}, $next->{'edge'} );
			}
			my @poly = map { { x => $verts[$_]{'x'}, y => $verts[$_]{'y'} } } @cycle;
			my $area2 = _house_shoelace( \@poly );
			next unless $area2 > 1;   # mm^2; the outer boundary and dangling edges are <= 0
			my $perimeter = 0;
			for my $i ( 0 .. $#poly ) {
				my $a = $poly[$i];
				my $b = $poly[ ( $i + 1 ) % scalar @poly ];
				$perimeter += sqrt( ( $b->{'x'} - $a->{'x'} ) ** 2 + ( $b->{'y'} - $a->{'y'} ) ** 2 );
			}
			push @rooms, {
				polygon => \@poly,
				wall_ids => [ do { my %u; grep { !$u{$_}++ } @wall_ids } ],
				area_mm2 => $area2,
				perimeter_mm => $perimeter,
				centroid => _house_centroid( \@poly ),
			};
		}
	}
	@rooms = sort {
		$a->{'polygon'}[0]{'y'} <=> $b->{'polygon'}[0]{'y'}
			|| $a->{'polygon'}[0]{'x'} <=> $b->{'polygon'}[0]{'x'}
			|| $b->{'area_mm2'} <=> $a->{'area_mm2'}
	} @rooms;
	my $idx = 0;
	foreach my $r (@rooms) {
		$idx++;
		$r->{'id'} = "r$idx";
		$r->{'name'} = 'Room ' . $idx;
	}
	my @open_ends;
	for my $v ( 0 .. $#verts ) {
		next unless scalar( @{ $adj[$v] } ) == 1;
		my $e = $adj[$v][0];
		push @open_ends, { x => $verts[$v]{'x'}, y => $verts[$v]{'y'}, wall => $edges[ $e->{'edge'} ]{'id'} };
	}
	return { rooms => \@rooms, open_ends => \@open_ends, vertices => scalar(@verts), edges => scalar(@edges) };
}

sub _house_fmt {
	my ($v) = @_;
	my $s = sprintf( '%.3f', $v );
	$s =~ s/0+$//;
	$s =~ s/\.$//;
	$s = '' if $s eq '-0';
	return $s eq '' ? '0' : $s;
}

sub design_house_unit_mm {
	my ($unit) = @_;
	$unit = lc( defined $unit ? "$unit" : 'cm' );
	return 1 if $unit eq 'mm';
	return 25.4 if $unit eq 'in';
	return 10;
}

# Room areas in the design's display unit: area_m2 (m²), area_display in the
# unit squared (mm², cm², in²), and the text a person reads.
sub design_house_areas {
	my ($doc, %opt) = @_;
	my $unit = lc( defined $opt{'unit'} && !ref $opt{'unit'} && $opt{'unit'} =~ /\A(?:mm|cm|in)\z/ ? $opt{'unit'} : 'cm' );
	my $det = design_house_rooms($doc, %opt);
	my $per = design_house_unit_mm($unit);
	my $label = $unit . '²';
	my @out;
	my $total_mm2 = 0;
	foreach my $r ( @{ $det->{'rooms'} } ) {
		my $mm2 = $r->{'area_mm2'};
		$total_mm2 += $mm2;
		my $disp = $mm2 / ( $per * $per );
		push @out, {
			id => $r->{'id'}, name => $r->{'name'},
			polygon => $r->{'polygon'}, centroid => $r->{'centroid'}, wall_ids => $r->{'wall_ids'},
			area_mm2 => 0 + sprintf( '%.6g', $mm2 ),
			area_m2 => 0 + sprintf( '%.6g', $mm2 / 1e6 ),
			area_display => 0 + sprintf( '%.6g', $disp ),
			unit => $unit,
			text => _house_fmt($disp) . " $label",
			perimeter_mm => 0 + sprintf( '%.6g', $r->{'perimeter_mm'} ),
		};
	}
	return {
		ok => 1,
		unit => $unit,
		rooms => \@out,
		count => scalar @out,
		total_mm2 => 0 + sprintf( '%.6g', $total_mm2 ),
		total_m2 => 0 + sprintf( '%.6g', $total_mm2 / 1e6 ),
		total_display => 0 + sprintf( '%.6g', $total_mm2 / ( $per * $per ) ),
		total_text => _house_fmt( $total_mm2 / ( $per * $per ) ) . " $label",
		open_ends => $det->{'open_ends'},
	};
}

# Advisory house rules. Every rule is checked; an empty plan is skipped.
# Options: min_storey_height_mm (default 2100), max_storey_height_mm (default 4000).
sub design_house_rules {
	my ($doc, %opt) = @_;
	$doc = design_house_normalise($doc);
	my @entities = _house_entities($doc);
	my @walls = grep { ( $_->{'type'} // '' ) eq 'wall' } @entities;
	my @openings = grep { ( $_->{'type'} // '' ) eq 'opening' } @entities;
	my @storeys = grep { ( $_->{'type'} // '' ) eq 'storey' } @entities;
	my %wall_by_id = map { $_->{'id'} => $_ } @walls;
	my $min_h = _house_num( $opt{'min_storey_height_mm'} );
	$min_h = $DEFAULT_STOREY_MIN unless defined $min_h;
	my $max_h = _house_num( $opt{'max_storey_height_mm'} );
	$max_h = $DEFAULT_STOREY_MAX unless defined $max_h;
	my @results;

	# open_room: a dangling wall end, or walls with no closed room at all
	{
		my $det = design_house_rooms($doc);
		my @msgs;
		my @refs;
		foreach my $o ( @{ $det->{'open_ends'} } ) {
			push @msgs, "wall $o->{'wall'} has an open end at ($o->{'x'}, $o->{'y'}); close the wall chain into a room";
			push @refs, $o->{'wall'};
		}
		if ( !@msgs && @walls && !@{ $det->{'rooms'} } ) {
			push @msgs, 'the walls do not close into a room';
			push @refs, map { $_->{'id'} } @walls;
		}
		push @results, {
			id => 'open_room', rule => 'open_room', severity => 'warning',
			passed => @msgs ? 0 : 1, skipped => 0,
			refs => \@refs, message => ( @msgs ? join('; ', @msgs) : '' ),
		};
	}

	# wall_no_thickness
	{
		my ( @msgs, @refs );
		foreach my $w (@walls) {
			my $th = _house_num( $w->{'props'}{'thickness_mm'} );
			if ( !defined $th || $th <= 0 ) {
				push @msgs, "wall $w->{'id'} has no thickness (" . ( defined $th ? $th : 0 ) . ' mm)';
				push @refs, $w->{'id'};
			}
		}
		push @results, {
			id => 'wall_no_thickness', rule => 'wall_no_thickness', severity => 'error',
			passed => @msgs ? 0 : 1, skipped => 0,
			refs => \@refs, message => join('; ', @msgs),
		};
	}

	# opening_wider_than_wall
	{
		my ( @msgs, @refs );
		foreach my $o (@openings) {
			my $wall_id = $o->{'props'}{'wall'} // '';
			my $wall = $wall_by_id{$wall_id};
			if ( !$wall ) {
				push @msgs, "opening $o->{'id'} is on a missing wall '$wall_id'";
				push @refs, $o->{'id'};
				next;
			}
			my $len = _house_wall_length($wall);
			my $w = _house_num( $o->{'props'}{'width_mm'} ) // 0;
			my $off = _house_num( $o->{'props'}{'offset_mm'} ) // 0;
			if ( $w > $len + 1e-6 ) {
				push @msgs, sprintf( "opening %s is %.0f mm wide but wall %s is only %.0f mm long", $o->{'id'}, $w, $wall_id, $len );
				push @refs, $o->{'id'};
			}
			elsif ( $off < -1e-6 || $off + $w > $len + 1e-6 ) {
				push @msgs, sprintf( "opening %s extends past wall %s (offset %.0f mm + width %.0f mm > %.0f mm)", $o->{'id'}, $wall_id, $off, $w, $len );
				push @refs, $o->{'id'};
			}
		}
		push @results, {
			id => 'opening_wider_than_wall', rule => 'opening_wider_than_wall', severity => 'error',
			passed => @msgs ? 0 : 1, skipped => 0,
			refs => \@refs, message => join('; ', @msgs),
		};
	}

	# storey_height_range
	{
		my ( @msgs, @refs );
		foreach my $s (@storeys) {
			my $h = _house_num( $s->{'props'}{'height_mm'} );
			next unless defined $h;
			if ( $h < $min_h || $h > $max_h ) {
				push @msgs, sprintf( "storey %s is %.0f mm high; expected %d to %d mm", $s->{'id'}, $h, $min_h, $max_h );
				push @refs, $s->{'id'};
			}
		}
		push @results, {
			id => 'storey_height_range', rule => 'storey_height_range', severity => 'warning',
			passed => @msgs ? 0 : 1, skipped => 0,
			refs => \@refs, message => join('; ', @msgs),
		};
	}

	my %counts = ( total => scalar @results, errors => 0, warnings => 0, passed => 0, failed => 0 );
	foreach my $r (@results) {
		if ( $r->{'passed'} ) { $counts{'passed'}++; }
		else {
			$counts{'failed'}++;
			if ( $r->{'severity'} eq 'error' ) { $counts{'errors'}++; } else { $counts{'warnings'}++; }
		}
	}
	return { ok => 1, results => \@results, counts => \%counts };
}

# Wall lengths and room areas in the design's display unit.
sub design_house_dimensions {
	my ($doc, %opt) = @_;
	my $unit = lc( defined $opt{'unit'} && !ref $opt{'unit'} && $opt{'unit'} =~ /\A(?:mm|cm|in)\z/ ? $opt{'unit'} : 'cm' );
	my $per = design_house_unit_mm($unit);
	my @out;
	foreach my $w ( _house_entities($doc) ) {
		next unless ( $w->{'type'} // '' ) eq 'wall';
		my $mm = _house_wall_length($w);
		my $val = $mm / $per;
		push @out, { kind => 'wall', id => $w->{'id'}, value_mm => 0 + sprintf( '%.6g', $mm ), value => 0 + sprintf( '%.6g', $val ), unit => $unit, text => _house_fmt($val) . " $unit" };
	}
	my $areas = design_house_areas( $doc, %opt );
	foreach my $r ( @{ $areas->{'rooms'} } ) {
		push @out, { kind => 'area', id => $r->{'id'}, value_mm2 => $r->{'area_mm2'}, value => $r->{'area_display'}, unit => $unit . '²', text => $r->{'text'} };
	}
	return { ok => 1, unit => $unit, dimensions => \@out };
}

# Snap a plan point: wall endpoints (corners/joints), wall midpoints, crossings
# and the grid. Reuses the sketch snap by mapping walls to lines.
sub design_house_snap {
	my ($doc, $x, $y, %opt) = @_;
	$doc = design_house_normalise($doc);
	my @geometry;
	foreach my $w ( _house_entities($doc) ) {
		next unless ( $w->{'type'} // '' ) eq 'wall';
		push @geometry, { type => 'line', id => $w->{'id'}, from => { %{ $w->{'props'}{'from'} } }, to => { %{ $w->{'props'}{'to'} } } };
	}
	my $sketch = { geometry => \@geometry, constraints => [] };
	my %args = %opt;
	$args{'grid'} = 100 unless defined $args{'grid'};
	$args{'radius'} = 150 unless defined $args{'radius'};
	return subs::design_sketch_snap( $sketch, $x, $y, %args );
}

# Space the openings on one wall evenly: equal gaps between openings and from
# the wall ends. Runs on the latest document and answers the changed openings.
sub design_house_equal_spacing {
	my ($doc, $wall_id) = @_;
	$doc = design_house_normalise($doc);
	$wall_id = _house_id($wall_id);
	my ($wall) = grep { ( $_->{'type'} // '' ) eq 'wall' && ( $_->{'id'} // '' ) eq $wall_id } _house_entities($doc);
	return { ok => 0, reason => "no wall '$wall_id'", entities => $doc->{'entities'} } unless $wall;
	my $len = _house_wall_length($wall);
	my @ops = grep { ( $_->{'type'} // '' ) eq 'opening' && ( $_->{'props'}{'wall'} // '' ) eq $wall_id } @{ $doc->{'entities'} };
	return { ok => 0, reason => 'no openings on that wall', entities => $doc->{'entities'} } unless @ops;
	@ops = sort { ( $a->{'props'}{'offset_mm'} // 0 ) <=> ( $b->{'props'}{'offset_mm'} // 0 ) || ( $a->{'id'} cmp $b->{'id'} ) } @ops;
	my $sum = 0;
	$sum += ( _house_num( $_->{'props'}{'width_mm'} ) // 0 ) for @ops;
	my $gap = ( $len - $sum ) / ( scalar(@ops) + 1 );
	return { ok => 0, reason => 'the openings are wider than the wall', entities => $doc->{'entities'} } if $gap < -1e-6;
	$gap = 0 if $gap < 0;
	my $cursor = $gap;
	foreach my $o (@ops) {
		$o->{'props'}{'offset_mm'} = 0 + sprintf( '%.6g', $cursor );
		$cursor += ( _house_num( $o->{'props'}{'width_mm'} ) // 0 ) + $gap;
	}
	return { ok => 1, gap_mm => 0 + sprintf( '%.6g', $gap ), entities => $doc->{'entities'}, wall => $wall_id };
}

# The single dispatcher the page posts to (/manager/design/house).
# op: schema | normalise | add_wall | add_opening | set_wall | delete | rooms |
# areas | rules | dimensions | snap | equal_spacing.
sub design_house_handle {
	my ($req) = @_;
	$req = {} unless ref $req eq 'HASH';
	my $op = lc( defined $req->{'op'} ? "$req->{'op'}" : 'schema' );
	my $doc = ref $req->{'document'} eq 'HASH' ? $req->{'document'} : ( ref $req->{'house'} eq 'HASH' ? $req->{'house'} : { entities => [] } );
	my %opt = ( unit => $req->{'unit'} );
	for my $k (qw(min_storey_height_mm max_storey_height_mm tol grid radius)) {
		$opt{$k} = $req->{$k} if defined $req->{$k};
	}
	my $finish = sub {
		my ($res) = @_;
		my $norm = design_house_normalise($doc);
		$res->{'entities'} = $norm->{'entities'} unless ref $res->{'entities'} eq 'ARRAY';
		$res->{'ok'} = 1 unless defined $res->{'ok'};
		return $res;
	};
	return { ok => 1, schema => design_house_schema() } if $op eq 'schema';
	return $finish->( { ok => 1 } ) if $op eq 'normalise';
	return $finish->( design_house_rooms( $doc, %opt ) ) if $op eq 'rooms';
	return $finish->( design_house_areas( $doc, %opt ) ) if $op eq 'areas';
	return $finish->( design_house_rules( $doc, %opt ) ) if $op eq 'rules';
	return $finish->( design_house_dimensions( $doc, %opt ) ) if $op eq 'dimensions';
	return $finish->( design_house_snap( $doc, $req->{'x'}, $req->{'y'}, %opt ) ) if $op eq 'snap';
	return $finish->( design_house_equal_spacing( $doc, $req->{'wall'} ) ) if $op eq 'equal_spacing';
	if ( $op eq 'add_wall' ) {
		my %args = %{$req};
		return $finish->( design_house_add_wall( $doc, %args ) );
	}
	if ( $op eq 'add_opening' ) {
		my %args = %{$req};
		return $finish->( design_house_add_opening( $doc, %args ) );
	}
	if ( $op eq 'set_wall' ) {
		my %args = %{$req};
		return $finish->( design_house_set_wall( $doc, $req->{'id'}, %args ) );
	}
	if ( $op eq 'delete' ) {
		return $finish->( design_house_delete( $doc, $req->{'id'} ) );
	}
	if ( $op eq 'solids' ) {
		my $res = design_house_solids( $doc, %opt );
		$res->{'entities'} = design_house_normalise($doc)->{'entities'} unless ref $res->{'entities'} eq 'ARRAY';
		return $res;
	}
	if ( $op eq 'export_solids' ) {
		require MIME::Base64;
		my $res = design_house_solids( $doc, %opt );
		return $res unless $res->{'ok'};
		my $glb = eval { &subs::design_geometry_export_glb( $res->{'mesh'} ) };
		return { ok => 0, error => 'export_failed', reason => "$@" } unless ref $glb eq 'HASH' && $glb->{'ok'};
		my $raw = $glb->{'data'};
		return {
			ok => 1, format => 'glb', filename => 'house.glb', encoding => 'base64',
			data => MIME::Base64::encode_base64( $raw, '' ),
			triangle_count => $res->{'mesh'}{'triangle_count'},
			volume_mm3 => $res->{'mesh'}{'volume_mm3'},
			bounds => $res->{'mesh'}{'bounds'},
			entities => design_house_normalise($doc)->{'entities'},
		};
	}
	if ( $op eq 'analyses' ) {
		my $res = design_house_analyses( $doc, %opt );
		$res->{'entities'} = design_house_normalise($doc)->{'entities'} unless ref $res->{'entities'} eq 'ARRAY';
		return $res;
	}
	if ( $op eq 'packet' ) {
		require MIME::Base64;
		my $res = eval { &subs::design_packet_build( $doc, %opt ) };
		return { ok => 0, error => 'packet_failed', reason => "$@" } unless ref $res eq 'HASH' && $res->{'ok'};
		my @files;
		foreach my $f ( @{ $res->{'files'} || [] } ) {
			my %row = %{$f};
			my $raw = delete $row{'data'};
			$row{'encoding'} = 'base64';
			$row{'data'} = MIME::Base64::encode_base64( defined $raw ? $raw : '', '' );
			push @files, \%row;
		}
		return {
			ok => 1, packet => $res->{'packet'}, files => \@files,
			exports => ref $res->{'document'}{'exports'} eq 'ARRAY' ? $res->{'document'}{'exports'} : [],
			entities => design_house_normalise($doc)->{'entities'},
		};
	}
	return { ok => 0, error => 'unknown house op', reason => "unknown house op '$op'", entities => design_house_normalise($doc)->{'entities'} };
}

# ---- slice 8: 3D solids, analyses and the contractor packet ----------------

sub _house_wall_loop {
	my ( $from, $to, $thick ) = @_;
	my $dx = $to->{'x'} - $from->{'x'};
	my $dy = $to->{'y'} - $from->{'y'};
	my $len = sqrt( $dx * $dx + $dy * $dy );
	return undef if $len < 1e-6;
	my $ux = $dx / $len;
	my $uy = $dy / $len;
	my $h = ( $thick || 100 ) / 2;
	my $px = -$uy * $h;
	my $py = $ux * $h;
	my @pts = (
		[ $from->{'x'} - $px, $from->{'y'} - $py ],
		[ $to->{'x'} - $px, $to->{'y'} - $py ],
		[ $to->{'x'} + $px, $to->{'y'} + $py ],
		[ $from->{'x'} + $px, $from->{'y'} + $py ],
	);
	return { points => \@pts, length => $len, ux => $ux, uy => $uy };
}

sub _house_elevation_of {
	my ( $doc, $wall ) = @_;
	my $pr = ref $wall->{'props'} eq 'HASH' ? $wall->{'props'} : {};
	my $sid = defined $pr->{'storey'} ? "$pr->{'storey'}" : '';
	if ( !length $sid && ref $wall->{'relations'} eq 'ARRAY' ) {
		foreach my $rel ( @{ $wall->{'relations'} } ) {
			next unless ref $rel eq 'HASH' && ( $rel->{'type'} // '' ) eq 'belongs';
			$sid = "$rel->{'to'}" if defined $rel->{'to'};
		}
	}
	return 0 unless length $sid;
	foreach my $e ( @{ design_house_normalise($doc)->{'entities'} } ) {
		next unless ( $e->{'type'} // '' ) eq 'storey' && ( $e->{'id'} // '' ) eq $sid;
		my $epr = ref $e->{'props'} eq 'HASH' ? $e->{'props'} : {};
		return _house_num( $epr->{'elevation_mm'} ) || 0;
	}
	return 0;
}

sub design_house_solids {
	my ( $doc, %opt ) = @_;
	$doc = design_house_normalise($doc);
	my @entities = @{ $doc->{'entities'} };
	my @walls = grep { ( $_->{'type'} // '' ) eq 'wall' } @entities;
	my @openings = grep { ( $_->{'type'} // '' ) eq 'opening' } @entities;
	my @rows;
	my $solid;
	my $cuts = 0;
	my @min = ( 1e300, 1e300 );
	my @max = ( -1e300, -1e300 );
	my ( $max_thick, $max_top ) = ( 0, 0 );
	foreach my $w (@walls) {
		my $pr = ref $w->{'props'} eq 'HASH' ? $w->{'props'} : {};
		my $from = ref $pr->{'from'} eq 'HASH' ? $pr->{'from'} : {};
		my $to = ref $pr->{'to'} eq 'HASH' ? $pr->{'to'} : {};
		my $thick = _house_num( $pr->{'thickness_mm'} );
		$thick = $DEFAULT_THICKNESS unless defined $thick && $thick > 0;
		my $height = _house_num( $pr->{'height_mm'} );
		$height = $DEFAULT_HEIGHT unless defined $height && $height > 0;
		my $loop = _house_wall_loop( { x => $from->{'x'} || 0, y => $from->{'y'} || 0 }, { x => $to->{'x'} || 0, y => $to->{'y'} || 0 }, $thick );
		next unless $loop;
		my $z0 = _house_elevation_of( $doc, $w );
		for my $pt ( @{ $loop->{'points'} } ) {
			$min[0] = $pt->[0] if $pt->[0] < $min[0];
			$min[1] = $pt->[1] if $pt->[1] < $min[1];
			$max[0] = $pt->[0] if $pt->[0] > $max[0];
			$max[1] = $pt->[1] if $pt->[1] > $max[1];
		}
		$max_thick = $thick if $thick > $max_thick;
		$max_top = $z0 + $height if $z0 + $height > $max_top;
		my $prism = &subs::_g_prism_polygons( { points => $loop->{'points'} }, $height, $z0 );
		next unless ref $prism eq 'HASH' && $prism->{'ok'};
		my $polys = $prism->{'polygons'};
		foreach my $o (@openings) {
			my $opr = ref $o->{'props'} eq 'HASH' ? $o->{'props'} : {};
			next unless defined $opr->{'wall'} && "$opr->{'wall'}" eq "$w->{'id'}";
			my $ow = _house_num( $opr->{'width_mm'} ) || $DEFAULT_DOOR_WIDTH;
			my $oh = _house_num( $opr->{'height_mm'} ) || $DEFAULT_DOOR_HEIGHT;
			my $osill = _house_num( $opr->{'sill_mm'} ) || 0;
			my $ooff = _house_num( $opr->{'offset_mm'} ) || 0;
			next unless $ow > 0 && $oh > 0;
			my $sx = ( $from->{'x'} || 0 ) + $loop->{'ux'} * $ooff;
			my $sy = ( $from->{'y'} || 0 ) + $loop->{'uy'} * $ooff;
			my $ex = $sx + $loop->{'ux'} * $ow;
			my $ey = $sy + $loop->{'uy'} * $ow;
			my $half = $thick / 2 + 5;
			my $px = -$loop->{'uy'} * $half;
			my $py = $loop->{'ux'} * $half;
			my @cut_pts = (
				[ $sx - $px, $sy - $py ],
				[ $ex - $px, $ey - $py ],
				[ $ex + $px, $ey + $py ],
				[ $sx + $px, $sy + $py ],
			);
			my $cut = &subs::_g_prism_polygons( { points => \@cut_pts }, $oh, $z0 + $osill );
			next unless ref $cut eq 'HASH' && $cut->{'ok'};
			$polys = &subs::_g_csg_subtract( $polys, $cut->{'polygons'} );
			$cuts++;
		}
		push @rows, { id => ( $w->{'id'} // '' ), kind => ( $pr->{'kind'} // 'interior' ), thickness_mm => $thick, height_mm => $height, elevation_mm => $z0, length_mm => 0 + sprintf( '%.1f', $loop->{'length'} ) };
		$solid = ref $solid eq 'ARRAY' ? &subs::_g_csg_union( $solid, $polys ) : $polys;
	}
	if ( @walls && ref $solid eq 'ARRAY' && $min[0] < 1e200 ) {
		my $pad = $max_thick / 2;
		my @fp = (
			[ $min[0] - $pad, $min[1] - $pad ],
			[ $max[0] + $pad, $min[1] - $pad ],
			[ $max[0] + $pad, $max[1] + $pad ],
			[ $min[0] - $pad, $max[1] + $pad ],
		);
		my $ft = _house_num( $opt{'floor_thickness_mm'} );
		$ft = 100 unless defined $ft && $ft > 0;
		my $rt = _house_num( $opt{'roof_thickness_mm'} );
		$rt = 80 unless defined $rt && $rt > 0;
		my $floor = &subs::_g_prism_polygons( { points => \@fp }, $ft, -$ft );
		if ( ref $floor eq 'HASH' && $floor->{'ok'} ) {
			$solid = &subs::_g_csg_union( $solid, $floor->{'polygons'} );
			push @rows, { id => 'floor', kind => 'floor', thickness_mm => $ft, elevation_mm => -$ft, length_mm => 0, width_mm => 0 };
		}
		my $roof = &subs::_g_prism_polygons( { points => \@fp }, $rt, $max_top );
		if ( ref $roof eq 'HASH' && $roof->{'ok'} ) {
			$solid = &subs::_g_csg_union( $solid, $roof->{'polygons'} );
			push @rows, { id => 'roof', kind => 'roof', thickness_mm => $rt, elevation_mm => $max_top, length_mm => 0, width_mm => 0 };
		}
	}
	my $built = &subs::_g_mesh_from_polygons( ref $solid eq 'ARRAY' ? $solid : [], \@rows );
	my $mesh = $built->{'mesh'};
	$mesh->{'walls'} = \@rows;
	$mesh->{'openings_cut'} = $cuts;
	return { ok => 1, mesh => $mesh, volume_mm3 => $mesh->{'volume_mm3'}, triangle_count => $mesh->{'triangle_count'}, bounds => $mesh->{'bounds'}, entities => $doc->{'entities'} };
}

sub _house_qty {
	my ( $val, $unit ) = @_;
	my $q = eval { &subs::design_quantity( $val, $unit ) };
	return $q if ref $q eq 'HASH' && $q->{'ok'};
	return { ok => 1, value => $val, unit => $unit, si => $val, display => sprintf( '%.4g %s', $val, $unit ) };
}

sub _house_record {
	my ( $doc, $id, $primitive, $title, $outputs, $inputs, $assumptions, $now ) = @_;
	my $rec = {
		id => $id, primitive => $primitive, title => $title,
		input_exprs => { plan => 'house entities' },
		inputs => $inputs, outputs => $outputs, assumptions => $assumptions,
		version => 1, primitive_version => 1, ran_at => $now, stale => 0, notes => [],
	};
	$doc->{'derived'} = {} unless ref $doc->{'derived'} eq 'HASH';
	$doc->{'derived'}{$id} = $rec;
	return $rec;
}

sub design_house_analyses {
	my ( $doc, %opt ) = @_;
	$doc = design_house_normalise($doc);
	my @entities = @{ $doc->{'entities'} };
	my @walls = grep { ( $_->{'type'} // '' ) eq 'wall' } @entities;
	my @openings = grep { ( $_->{'type'} // '' ) eq 'opening' } @entities;
	my $unit = lc( defined $opt{'unit'} && !ref $opt{'unit'} && $opt{'unit'} =~ /\A(?:mm|cm|in)\z/ ? $opt{'unit'} : 'cm' );
	my $areas = design_house_areas( $doc, unit => $unit );
	my $floor_m2 = $areas->{'total_m2'} || 0;
	my ( $wall_face_mm2, $envelope_mm2, $vol_mm3 ) = ( 0, 0, 0 );
	my %open_on;
	foreach my $o (@openings) {
		my $opr = ref $o->{'props'} eq 'HASH' ? $o->{'props'} : {};
		my $wid = defined $opr->{'wall'} ? "$opr->{'wall'}" : '';
		next unless length $wid;
		my $ow = _house_num( $opr->{'width_mm'} ) || 0;
		my $oh = _house_num( $opr->{'height_mm'} ) || 0;
		$open_on{$wid} += $ow * $oh;
	}
	foreach my $w (@walls) {
		my $pr = ref $w->{'props'} eq 'HASH' ? $w->{'props'} : {};
		my $from = ref $pr->{'from'} eq 'HASH' ? $pr->{'from'} : {};
		my $to = ref $pr->{'to'} eq 'HASH' ? $pr->{'to'} : {};
		my $len = sqrt( ( ( $to->{'x'} || 0 ) - ( $from->{'x'} || 0 ) ) ** 2 + ( ( $to->{'y'} || 0 ) - ( $from->{'y'} || 0 ) ) ** 2 );
		my $h = _house_num( $pr->{'height_mm'} ) || $DEFAULT_HEIGHT;
		my $t = _house_num( $pr->{'thickness_mm'} ) || $DEFAULT_THICKNESS;
		my $face = $len * $h;
		my $open_area = $open_on{ $w->{'id'} // '' } || 0;
		$face -= $open_area;
		$face = 0 if $face < 0;
		$wall_face_mm2 += $face;
		$envelope_mm2 += $face if ( $pr->{'kind'} // 'interior' ) eq 'exterior';
		$vol_mm3 += $face * $t;
	}
	$envelope_mm2 = $wall_face_mm2 if $envelope_mm2 <= 0;
	my $density = _house_num( $opt{'wall_density'} );
	$density = 2400 unless defined $density && $density > 0;
	my $uval = _house_num( $opt{'u_value'} );
	$uval = 0.5 unless defined $uval && $uval > 0;
	my $dt = _house_num( $opt{'delta_t'} );
	$dt = 22 unless defined $dt && $dt > 0;
	my $floor_area = 0 + sprintf( '%.3f', $floor_m2 );
	my $wall_area = 0 + sprintf( '%.3f', $wall_face_mm2 / 1e6 );
	my $envelope = 0 + sprintf( '%.3f', $envelope_mm2 / 1e6 );
	my $wall_vol = 0 + sprintf( '%.4f', $vol_mm3 / 1e9 );
	my $wall_mass = 0 + sprintf( '%.2f', $wall_vol * $density );
	my $heating = 0 + sprintf( '%.1f', $uval * $envelope * $dt );
	my $widest = 0;
	foreach my $o (@openings) {
		my $opr = ref $o->{'props'} eq 'HASH' ? $o->{'props'} : {};
		my $ow = _house_num( $opr->{'width_mm'} ) || 0;
		$widest = $ow if $ow > $widest;
	}
	$widest = $DEFAULT_DOOR_WIDTH unless $widest > 0;
	my $span_m = $widest / 1000;
	my $load = _house_num( $opt{'header_load_n'} );
	$load = 5000 unless defined $load && $load > 0;
	my $E = _house_num( $opt{'youngs_modulus_pa'} );
	$E = 10e9 unless defined $E && $E > 0;
	my $I_mm4 = _house_num( $opt{'second_moment_mm4'} );
	$I_mm4 = 1e6 unless defined $I_mm4 && $I_mm4 > 0;
	my $I_m4 = $I_mm4 * 1e-12;
	my $defl_m = $load * $span_m ** 3 / ( 48 * $E * $I_m4 );
	my $defl_mm = 0 + sprintf( '%.3f', $defl_m * 1000 );
	my $allow_mm = 0 + sprintf( '%.3f', $span_m * 1000 / 240 );
	my $moment = 0 + sprintf( '%.1f', $load * $span_m / 4 );
	my $now = eval { &subs::rightNow() };
	$now = int( time() * 1000 ) unless defined $now && !ref $now && $now =~ /\A\d+/;
	my @assumptions = (
		'Wall and floor areas come from wall centrelines and closed wall faces; corner overlaps are not deducted.',
		'Mass = wall face area (less openings) * thickness * wall density (default 2400 kg/m3).',
		'Heating load = U-value * exterior envelope area * temperature difference (defaults 0.5 W/m2K and 22 K); roof, floor, glazing and infiltration are not included.',
		'Header check: simply supported point load on a 1e6 mm4 section; a qualified person sizes structural members.',
		'These are Tier 0 estimates: not a permit set and no substitute for a licensed designer or engineer.',
	);
	my $inputs = {
		walls => { kind => 'plan', raw => scalar @walls . ' walls' },
		openings => { kind => 'plan', raw => scalar @openings . ' openings' },
		wall_density => { kind => 'scalar', value => $density, unit => 'kg/m3', display => "$density kg/m3" },
		u_value => { kind => 'scalar', value => $uval, unit => 'W/m2K', display => "$uval W/m2K" },
		delta_t => { kind => 'scalar', value => $dt, unit => 'K', display => "$dt K" },
		header_load => { kind => 'scalar', value => $load, unit => 'N', display => "$load N" },
		span => { kind => 'scalar', value => $span_m, unit => 'm', display => "$span_m m" },
	};
	my @recs;
	push @recs, _house_record( $doc, 'house_areas', 'geometry', 'House floor, wall and envelope areas', {
		floor_area => _house_qty( $floor_area, 'm2' ),
		wall_area => _house_qty( $wall_area, 'm2' ),
		envelope_area => _house_qty( $envelope, 'm2' ),
		wall_count => _house_qty( scalar @walls, '1' ),
		opening_count => _house_qty( scalar @openings, '1' ),
	}, $inputs, \@assumptions, $now );
	push @recs, _house_record( $doc, 'house_mass', 'mass_cg', 'House wall mass roll-up', {
		mass => _house_qty( $wall_mass, 'kg' ),
		wall_volume => _house_qty( $wall_vol, 'm3' ),
	}, $inputs, \@assumptions, $now );
	push @recs, _house_record( $doc, 'house_heating', 'lumped_thermal', 'House lumped heating load', {
		heating_load => _house_qty( $heating, 'W' ),
	}, $inputs, \@assumptions, $now );
	push @recs, _house_record( $doc, 'house_header', 'beam_deflection', 'House header deflection check', {
		deflection => _house_qty( $defl_mm, 'mm' ),
		allowable_deflection => _house_qty( $allow_mm, 'mm' ),
		moment => _house_qty( $moment, 'N*m' ),
		span => _house_qty( 0 + sprintf( '%.1f', $span_m * 1000 ), 'mm' ),
		loading => _house_qty( $load, 'N' ),
	}, $inputs, \@assumptions, $now );
	my %values = (
		floor_area => $doc->{'derived'}{'house_areas'}{'outputs'}{'floor_area'}{'display'},
		wall_area => $doc->{'derived'}{'house_areas'}{'outputs'}{'wall_area'}{'display'},
		envelope_area => $doc->{'derived'}{'house_areas'}{'outputs'}{'envelope_area'}{'display'},
		wall_mass => $doc->{'derived'}{'house_mass'}{'outputs'}{'mass'}{'display'},
		heating_load => $doc->{'derived'}{'house_heating'}{'outputs'}{'heating_load'}{'display'},
		header_deflection => $doc->{'derived'}{'house_header'}{'outputs'}{'deflection'}{'display'},
		header_allowable => $doc->{'derived'}{'house_header'}{'outputs'}{'allowable_deflection'}{'display'},
	);
	return {
		ok => 1, unit => $unit,
		analyses => { recorded => [ map { $_->{'id'} } @recs ], values => \%values },
		assumptions => \@assumptions,
		disclaimer => 'Estimates only: not a permit set; structural sizing needs a licensed designer or engineer.',
		entities => $doc->{'entities'},
	};
}

1;
