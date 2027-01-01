package subs;

# Sewing pack (slice 13): measurements, garment blocks, drafted pieces, the
# piece editor (outline, seam allowance, grainline, notches, labels, fold and
# cut count), seams and the advisory sewing rules.
#
# The pack lives in the Design document's `entities` graph:
#   measurement { id, props: name, chest_mm, waist_mm, hip_mm, inseam_mm,
#                 sleeve_mm, neck_mm, height_mm, ease_mm }
#   block       { id, props: name }
#   piece       { id, props: name, block, outline, seam_allowance_mm, fold,
#                 cut_count, grainline, notches, labels }
#   seam        { id, props: piece_a, edge_a, piece_b, edge_b, seam_type }
#   fabric      { id, props: name, width_mm }
# All lengths are millimetres. Drafting is deterministic: the same
# measurements and ease produce the same piece outlines. Loaded on demand by
# lib/JawnOS/Domain/Loader.pm; the JS part public/js/manager/design/packs/sewing.js
# registers the pack in jawnosDesignPacks.
use strict;
use warnings;
use utf8;

my @SEWING_BLOCKS = ( 't-shirt', 'trousers', 'backpack', 'bag' );
my %SEWING_BLOCK_TITLE = ( 't-shirt' => 'T-shirt', trousers => 'Trousers', backpack => 'Backpack', bag => 'Simple bag' );

sub _sewing_num {
	my ($v) = @_;
	return undef if !defined $v || ref $v;
	$v =~ s/^\s+|\s+$//g;
	return undef unless $v =~ /\A[-+]?(?:\d+\.?\d*|\.\d+)(?:[eE][-+]?\d+)?\z/;
	return 0 + $v;
}

sub _sewing_id { my ($v) = @_; return '' if !defined $v || ref $v; $v = "$v"; $v =~ s/[^A-Za-z0-9_.-]//g; return substr($v, 0, 40); }

sub _sewing_pt {
	my ($p) = @_;
	return undef unless ref $p eq 'HASH';
	my $x = _sewing_num( $p->{'x'} );
	my $y = _sewing_num( $p->{'y'} );
	return undef unless defined $x && defined $y;
	return { x => $x, y => $y };
}

sub _sewing_pts {
	my ($list) = @_;
	return [] unless ref $list eq 'ARRAY';
	my @out = grep { defined } map { _sewing_pt($_) } @{$list};
	return \@out;
}

sub design_sewing_default_measurements {
	return {
		name => 'Medium', chest_mm => 960, waist_mm => 800, hip_mm => 980,
		inseam_mm => 780, sleeve_mm => 600, neck_mm => 380, height_mm => 1750, ease_mm => 40,
	};
}

sub design_sewing_blocks {
	return [ map { { id => $_, title => $SEWING_BLOCK_TITLE{$_} } } @SEWING_BLOCKS ];
}

sub design_sewing_schema {
	return {
		id => 'sewing',
		title => 'Sewing',
		entity_schema => {
			measurement => { required => [ 'id' ], props => { name => 'string', chest_mm => 'number', waist_mm => 'number', hip_mm => 'number', inseam_mm => 'number', sleeve_mm => 'number', neck_mm => 'number', height_mm => 'number', ease_mm => 'number' } },
			block => { required => [ 'id', 'name' ], props => { name => [ @SEWING_BLOCKS ] } },
			piece => { required => [ 'id', 'outline' ], props => { name => 'string', block => 'string', outline => 'array', seam_allowance_mm => 'number', fold => [ 'none', 'on-fold' ], cut_count => 'number', grainline => 'hash', notches => 'array', labels => 'array' } },
			seam => { required => [ 'id', 'piece_a', 'piece_b' ], props => { piece_a => 'string', edge_a => 'number', piece_b => 'string', edge_b => 'number', seam_type => [ 'straight', 'ease', 'overlock' ] } },
			fabric => { required => [ 'id' ], props => { name => 'string', width_mm => 'number' } },
		},
		primitives => [qw(geometry mass_cg)],
		rules => [
			{ id => 'seam_length_mismatch', severity => 'warning', check => 'design_sewing_rules', message => 'Two joined seam edges differ in length.' },
			{ id => 'seam_allowance_too_wide', severity => 'warning', check => 'design_sewing_rules', message => 'A piece seam allowance is too wide for the piece.' },
			{ id => 'missing_grainline_label', severity => 'warning', check => 'design_sewing_rules', message => 'A piece is missing its grainline or label.' },
			{ id => 'fabric_consumption', severity => 'info', check => 'design_sewing_rules', message => 'Estimated fabric consumption.' },
		],
		views => [ qw(sketch sheet) ],
		libraries => { fields => 'hash', provenance => 'hash', source => 'string' },
		exporters => [
			{ id => 'pattern_svg', format => 'svg', label => 'Pattern SVG', run => 'pattern_svg' },
			{ id => 'pattern_dxf', format => 'dxf', label => 'Pattern DXF', run => 'pattern_dxf' },
			{ id => 'pattern_aama', format => 'aama', label => 'AAMA batch', run => 'pattern_aama' },
		],
	};
}

sub _sewing_clean_measurement {
	my ($props) = @_;
	$props = {} unless ref $props eq 'HASH';
	my $def = design_sewing_default_measurements();
	my %out = %{$def};
	$out{'name'} = defined $props->{'name'} && !ref $props->{'name'} ? "$props->{'name'}" : $def->{'name'};
	for my $k (qw(chest_mm waist_mm hip_mm inseam_mm sleeve_mm neck_mm height_mm ease_mm)) {
		my $v = _sewing_num( $props->{$k} );
		$out{$k} = $v if defined $v;
	}
	return \%out;
}

sub _sewing_clean_piece {
	my ($e) = @_;
	my $props = $e->{'props'};
	return undef unless ref $props eq 'HASH';
	my $pts = _sewing_pts( $props->{'outline'} );
	return undef unless scalar @{$pts} >= 3;
	my $sa = _sewing_num( $props->{'seam_allowance_mm'} );
	$sa = 15 unless defined $sa && $sa >= 0;
	my $fold = defined $props->{'fold'} && lc( "$props->{'fold'}" ) eq 'on-fold' ? 'on-fold' : 'none';
	my $cut = _sewing_num( $props->{'cut_count'} );
	$cut = 1 unless defined $cut && $cut >= 1;
	$cut = int( $cut + 0.5 );
	$cut = 8 if $cut > 8;
	my $grain;
	if ( ref $props->{'grainline'} eq 'HASH' ) {
		my $from = _sewing_pt( $props->{'grainline'}{'from'} );
		my $to = _sewing_pt( $props->{'grainline'}{'to'} );
		$grain = { from => $from, to => $to } if $from && $to;
	}
	my @notches = grep { defined } map { _sewing_pt($_) } @{ ref $props->{'notches'} eq 'ARRAY' ? $props->{'notches'} : [] };
	my @labels;
	for my $l ( @{ ref $props->{'labels'} eq 'ARRAY' ? $props->{'labels'} : [] } ) {
		next unless ref $l eq 'HASH';
		my $p = _sewing_pt($l);
		my $t = defined $l->{'text'} && !ref $l->{'text'} ? "$l->{'text'}" : '';
		push @labels, { x => $p->{'x'}, y => $p->{'y'}, text => $t } if $p;
	}
	return {
		type => 'piece',
		id => _sewing_id( $e->{'id'} ),
		props => {
			name => defined $props->{'name'} && !ref $props->{'name'} ? "$props->{'name'}" : 'piece',
			block => _sewing_id( $props->{'block'} // '' ),
			outline => $pts,
			seam_allowance_mm => $sa,
			fold => $fold,
			cut_count => $cut,
			grainline => $grain,
			notches => \@notches,
			labels => \@labels,
		},
		relations => ref $e->{'relations'} eq 'ARRAY' ? [ @{ $e->{'relations'} } ] : [],
	};
}

sub _sewing_clean_seam {
	my ($e) = @_;
	my $props = ref $e->{'props'} eq 'HASH' ? $e->{'props'} : {};
	my $pa = _sewing_id( $props->{'piece_a'} // '' );
	my $pb = _sewing_id( $props->{'piece_b'} // '' );
	return undef unless length $pa && length $pb;
	my $ea = _sewing_num( $props->{'edge_a'} );
	$ea = 0 unless defined $ea && $ea >= 0;
	my $eb = _sewing_num( $props->{'edge_b'} );
	$eb = 0 unless defined $eb && $eb >= 0;
	my $st = defined $props->{'seam_type'} && !ref $props->{'seam_type'} && $props->{'seam_type'} =~ /\A(?:straight|ease|overlock)\z/ ? $props->{'seam_type'} : 'straight';
	return {
		type => 'seam',
		id => _sewing_id( $e->{'id'} ),
		props => { piece_a => $pa, edge_a => int( $ea + 0.5 ), piece_b => $pb, edge_b => int( $eb + 0.5 ), seam_type => $st },
		relations => [ { type => 'joins', to => $pa }, { type => 'joins', to => $pb } ],
	};
}

# Normalise the sewing entities of a Design document; other entities pass through.
sub design_sewing_normalise {
	my ($doc) = @_;
	$doc = {} unless ref $doc eq 'HASH';
	my %out = %{$doc};
	my @entities;
	foreach my $e ( @{ ref $doc->{'entities'} eq 'ARRAY' ? $doc->{'entities'} : [] } ) {
		next unless ref $e eq 'HASH';
		my $type = defined $e->{'type'} && !ref $e->{'type'} ? lc $e->{'type'} : '';
		my $id = _sewing_id( $e->{'id'} );
		if ( $type eq 'measurement' ) {
			next unless length $id;
			push @entities, { type => 'measurement', id => $id, props => _sewing_clean_measurement( $e->{'props'} ), relations => [] };
		}
		elsif ( $type eq 'piece' ) {
			next unless length $id;
			my $clean = _sewing_clean_piece($e);
			push @entities, $clean if $clean;
		}
		elsif ( $type eq 'seam' ) {
			next unless length $id;
			my $clean = _sewing_clean_seam($e);
			push @entities, $clean if $clean;
		}
		elsif ( $type eq 'block' || $type eq 'fabric' ) {
			next unless length $id;
			my $props = ref $e->{'props'} eq 'HASH' ? { %{ $e->{'props'} } } : {};
			push @entities, { type => $type, id => $id, props => $props, relations => ref $e->{'relations'} eq 'ARRAY' ? [ @{ $e->{'relations'} } ] : [] };
		}
		else {
			push @entities, $e;
		}
	}
	$out{'entities'} = \@entities;
	return \%out;
}

sub _sewing_entities {
	my ( $doc, $type ) = @_;
	$doc = design_sewing_normalise($doc);
	my @e = @{ $doc->{'entities'} };
	return defined $type ? grep { ( $_->{'type'} // '' ) eq $type } @e : @e;
}

sub _sewing_next_id {
	my ( $doc, $prefix ) = @_;
	my $n = 1;
	foreach my $e ( _sewing_entities($doc) ) {
		my $id = $e->{'id'} // '';
		$n = $1 + 1 if $id =~ /\A\Q$prefix\E(\d+)\z/ && $1 + 1 > $n;
	}
	return $prefix . $n;
}

sub _sewing_measurement {
	my ($doc) = @_;
	my ($m) = _sewing_entities( $doc, 'measurement' );
	return $m ? $m->{'props'} : design_sewing_default_measurements();
}

# Upsert the measurement profile (one per design, id m1).
sub design_sewing_set_measurement {
	my ( $doc, %a ) = @_;
	$doc = design_sewing_normalise($doc);
	my ($m) = _sewing_entities( $doc, 'measurement' );
	my $props = $m ? { %{ $m->{'props'} } } : design_sewing_default_measurements();
	for my $k (qw(chest_mm waist_mm hip_mm inseam_mm sleeve_mm neck_mm height_mm ease_mm)) {
		my $v = _sewing_num( $a{$k} );
		$props->{$k} = $v if defined $v && $v >= 0;
	}
	$props->{'name'} = "$a{'name'}" if defined $a{'name'} && !ref $a{'name'} && length "$a{'name'}";
	if ($m) {
		$m->{'props'} = $props;
	}
	else {
		unshift @{ $doc->{'entities'} }, { type => 'measurement', id => 'm1', props => $props, relations => [] };
	}
	$doc = design_sewing_normalise($doc);
	return { ok => 1, measurement => $props, entities => $doc->{'entities'} };
}

sub _sewing_bbox {
	my ($pts) = @_;
	my ( $x0, $y0, $x1, $y1 ) = ( $pts->[0]{'x'}, $pts->[0]{'y'}, $pts->[0]{'x'}, $pts->[0]{'y'} );
	for my $p ( @{$pts} ) {
		$x0 = $p->{'x'} if $p->{'x'} < $x0;
		$x1 = $p->{'x'} if $p->{'x'} > $x1;
		$y0 = $p->{'y'} if $p->{'y'} < $y0;
		$y1 = $p->{'y'} if $p->{'y'} > $y1;
	}
	return { x0 => $x0, y0 => $y0, x1 => $x1, y1 => $y1, w => $x1 - $x0, h => $y1 - $y0 };
}

sub _sewing_area {
	my ($pts) = @_;
	my $sum = 0;
	for my $i ( 0 .. $#$pts ) {
		my $a = $pts->[$i];
		my $b = $pts->[ ( $i + 1 ) % scalar @{$pts} ];
		$sum += $a->{'x'} * $b->{'y'} - $b->{'x'} * $a->{'y'};
	}
	return abs($sum) / 2;
}

# Offset a polygon outward by distance (CCW miter join); negative distance
# shrinks it. Returns the offset polygon.
sub design_sewing_offset_polygon {
	my ( $pts, $off ) = @_;
	my @p = @{ _sewing_pts($pts) };
	return [] if scalar @p < 3;
	my $o = _sewing_num($off);
	$o = 0 unless defined $o;
	my $area2 = 0;
	for my $i ( 0 .. $#p ) {
		my $a = $p[$i];
		my $b = $p[ ( $i + 1 ) % @p ];
		$area2 += $a->{'x'} * $b->{'y'} - $b->{'x'} * $a->{'y'};
	}
	my $flip = $area2 < 0 ? 1 : 0;
	@p = reverse @p if $flip;
	my $n = scalar @p;
	my @edges;
	for my $i ( 0 .. $n - 1 ) {
		my $a = $p[$i];
		my $b = $p[ ( $i + 1 ) % $n ];
		my $dx = $b->{'x'} - $a->{'x'};
		my $dy = $b->{'y'} - $a->{'y'};
		my $len = sqrt( $dx * $dx + $dy * $dy );
		next if $len < 1e-9;
		my ( $nx, $ny ) = ( $dy / $len, -$dx / $len );
		push @edges, { ax => $a->{'x'} + $nx * $o, ay => $a->{'y'} + $ny * $o, bx => $b->{'x'} + $nx * $o, by => $b->{'y'} + $ny * $o };
	}
	my $m = scalar @edges;
	return \@p if $m < 3;
	my @out;
	for my $i ( 0 .. $m - 1 ) {
		my $e1 = $edges[ ( $i - 1 + $m ) % $m ];
		my $e2 = $edges[$i];
		my ( $x1, $y1, $x2, $y2 ) = ( $e1->{'ax'}, $e1->{'ay'}, $e1->{'bx'}, $e1->{'by'} );
		my ( $x3, $y3, $x4, $y4 ) = ( $e2->{'ax'}, $e2->{'ay'}, $e2->{'bx'}, $e2->{'by'} );
		my $den = ( $x1 - $x2 ) * ( $y3 - $y4 ) - ( $y1 - $y2 ) * ( $x3 - $x4 );
		if ( abs($den) < 1e-9 ) {
			push @out, { x => $e2->{'ax'}, y => $e2->{'ay'} };
			next;
		}
		my $t = ( ( $x1 - $x3 ) * ( $y3 - $y4 ) - ( $y1 - $y3 ) * ( $x3 - $x4 ) ) / $den;
		push @out, { x => 0 + sprintf( '%.4f', $x1 + $t * ( $x2 - $x1 ) ), y => 0 + sprintf( '%.4f', $y1 + $t * ( $y2 - $y1 ) ) };
	}
	@out = reverse @out if $flip;
	return \@out;
}

sub design_sewing_piece_offset {
	my ( $doc, $id ) = @_;
	$doc = design_sewing_normalise($doc);
	my $pid = _sewing_id($id);
	my ($piece) = grep { ( $_->{'id'} // '' ) eq $pid } _sewing_entities( $doc, 'piece' );
	return { ok => 0, reason => "no piece '$pid'" } unless $piece;
	my $sa = $piece->{'props'}{'seam_allowance_mm'} // 0;
	my $outline = $piece->{'props'}{'outline'};
	my $offset = $sa > 0 ? design_sewing_offset_polygon( $outline, $sa ) : $outline;
	return {
		ok => 1, piece => $pid, name => $piece->{'props'}{'name'},
		seam_allowance_mm => $sa, fold => $piece->{'props'}{'fold'},
		outline => $outline, offset => $offset,
		outline_area_mm2 => 0 + sprintf( '%.6g', _sewing_area($outline) ),
		cut_area_mm2 => 0 + sprintf( '%.6g', _sewing_area($offset) ),
	};
}

sub design_sewing_edge_lengths {
	my ( $doc, $id ) = @_;
	$doc = design_sewing_normalise($doc);
	my $pid = _sewing_id($id);
	my ($piece) = grep { ( $_->{'id'} // '' ) eq $pid } _sewing_entities( $doc, 'piece' );
	return { ok => 0, reason => "no piece '$pid'" } unless $piece;
	my $pts = $piece->{'props'}{'outline'};
	my @lengths;
	my $perim = 0;
	for my $i ( 0 .. $#$pts ) {
		my $a = $pts->[$i];
		my $b = $pts->[ ( $i + 1 ) % scalar @{$pts} ];
		my $len = sqrt( ( $b->{'x'} - $a->{'x'} ) ** 2 + ( $b->{'y'} - $a->{'y'} ) ** 2 );
		$perim += $len;
		push @lengths, { edge => $i, length_mm => 0 + sprintf( '%.4g', $len ) };
	}
	return { ok => 1, piece => $pid, edges => \@lengths, perimeter_mm => 0 + sprintf( '%.4g', $perim ) };
}

sub _sewing_edge_length {
	my ( $piece, $idx ) = @_;
	my $pts = $piece->{'props'}{'outline'};
	my $n = scalar @{$pts};
	return undef unless $n >= 2 && $idx >= 0 && $idx < $n;
	my $a = $pts->[$idx];
	my $b = $pts->[ ( $idx + 1 ) % $n ];
	return sqrt( ( $b->{'x'} - $a->{'x'} ) ** 2 + ( $b->{'y'} - $a->{'y'} ) ** 2 );
}

# Draft the pieces of a block from the measurement profile and ease. The
# formulas are deterministic (golden numbers live in the test):
#   t-shirt  front/back: width chest/4 + ease/2, length height*0.36,
#            neck width neck/4, shoulder drop chest*0.03, neck depth neck*0.25
#            (front) and neck*0.10 (back).
#   trousers waistband waist/2 + ease/2 x 40; leg hip/4 + ease/2 x inseam.
#   backpack panel_front/panel_back chest/3 + ease/2 x hip/2; gusset hip/8 x hip/2.
#   bag      bag_front hip/2 + ease x hip*0.35.
sub design_sewing_draft {
	my ( $doc, %a ) = @_;
	$doc = design_sewing_normalise($doc);
	my $block = lc( defined $a{'block'} ? "$a{'block'}" : 't-shirt' );
	$block =~ s/\s+//g;
	$block = 't-shirt' if $block eq 'tshirt' || $block eq 'tee';
	return { ok => 0, reason => "unknown block '$block' (want: " . join( ', ', @SEWING_BLOCKS ) . ')', entities => $doc->{'entities'} }
		unless grep { $_ eq $block } @SEWING_BLOCKS;
	my $m = _sewing_measurement($doc);
	my $ease = _sewing_num( $a{'ease_mm'} );
	$ease = _sewing_num( $m->{'ease_mm'} ) // 40 unless defined $ease && $ease >= 0;
	my $sa = _sewing_num( $a{'seam_allowance_mm'} );
	$sa = 15 unless defined $sa && $sa >= 0;
	my $chest = $m->{'chest_mm'};
	my $waist = $m->{'waist_mm'};
	my $hip = $m->{'hip_mm'};
	my $inseam = $m->{'inseam_mm'};
	my $neck = $m->{'neck_mm'};
	my $height = $m->{'height_mm'};
	my @specs;
	if ( $block eq 't-shirt' ) {
		my $W = $chest / 4 + $ease / 2;
		my $L = $height * 0.36;
		my $N = $neck / 4;
		my $S = $chest * 0.03;
		my $Nd = $neck * 0.25;
		my $Nb = $neck * 0.10;
		push @specs, [ 'front', [ [ 0, $S ], [ $W / 2 - $N / 2, $S ], [ $W / 2, $S + $Nd ], [ $W / 2 + $N / 2, $S ], [ $W, $S ], [ $W, $L ], [ 0, $L ] ], 2 ];
		push @specs, [ 'back', [ [ 0, $S ], [ $W / 2 - $N / 2, $S ], [ $W / 2, $S + $Nb ], [ $W / 2 + $N / 2, $S ], [ $W, $S ], [ $W, $L ], [ 0, $L ] ], 2 ];
	}
	elsif ( $block eq 'trousers' ) {
		my $WB = $waist / 2 + $ease / 2;
		my $LW = $hip / 4 + $ease / 2;
		push @specs, [ 'waistband', [ [ 0, 0 ], [ $WB, 0 ], [ $WB, 40 ], [ 0, 40 ] ], 1 ];
		push @specs, [ 'leg', [ [ 0, 0 ], [ $LW, 0 ], [ $LW, $inseam ], [ 0, $inseam ] ], 2 ];
	}
	elsif ( $block eq 'backpack' ) {
		my $PW = $chest / 3 + $ease / 2;
		my $PH = $hip / 2;
		my $GW = $hip / 8;
		push @specs, [ 'panel_front', [ [ 0, 0 ], [ $PW, 0 ], [ $PW, $PH ], [ 0, $PH ] ], 1 ];
		push @specs, [ 'panel_back', [ [ 0, 0 ], [ $PW, 0 ], [ $PW, $PH ], [ 0, $PH ] ], 1 ];
		push @specs, [ 'gusset', [ [ 0, 0 ], [ $GW, 0 ], [ $GW, $PH ], [ 0, $PH ] ], 1 ];
	}
	elsif ( $block eq 'bag' ) {
		my $BW = $hip / 2 + $ease;
		my $BH = $hip * 0.35;
		push @specs, [ 'bag_front', [ [ 0, 0 ], [ $BW, 0 ], [ $BW, $BH ], [ 0, $BH ] ], 2 ];
	}
	my @ids;
	my @pieces;
	for my $spec (@specs) {
		my ( $name, $raw, $cut ) = @{$spec};
		my @pts = map { { x => 0 + sprintf( '%.4g', $_->[0] ), y => 0 + sprintf( '%.4g', $_->[1] ) } } @{$raw};
		my $bb = _sewing_bbox( \@pts );
		my $cx = ( $bb->{'x0'} + $bb->{'x1'} ) / 2;
		my $cy = ( $bb->{'y0'} + $bb->{'y1'} ) / 2;
		my $id = _sewing_next_id( $doc, 'pc' );
		my $piece = {
			type => 'piece', id => $id,
			props => {
				name => $name, block => $block,
				outline => \@pts,
				seam_allowance_mm => $sa,
				fold => 'none',
				cut_count => $cut,
				grainline => { from => { x => 0 + sprintf( '%.4g', $cx ), y => 0 + sprintf( '%.4g', $cy - $bb->{'h'} * 0.25 ) }, to => { x => 0 + sprintf( '%.4g', $cx ), y => 0 + sprintf( '%.4g', $cy + $bb->{'h'} * 0.25 ) } },
				notches => [ { x => 0 + sprintf( '%.4g', $cx ), y => 0 + sprintf( '%.4g', $bb->{'y1'} ) }, { x => 0 + sprintf( '%.4g', $bb->{'x0'} ), y => 0 + sprintf( '%.4g', $cy ) } ],
				labels => [ { x => 0 + sprintf( '%.4g', $cx ), y => 0 + sprintf( '%.4g', $cy ), text => "$block $name" } ],
			},
			relations => [ { type => 'of', to => $block } ],
		};
		push @{ $doc->{'entities'} }, $piece;
		push @ids, $id;
		push @pieces, $piece;
	}
	$doc = design_sewing_normalise($doc);
	return { ok => 1, block => $block, ids => \@ids, pieces => \@pieces, entities => $doc->{'entities'}, ease_mm => $ease };
}

# Edit a piece: outline, seam allowance, fold, cut count, grainline, labels,
# notches or name.
sub design_sewing_set_piece {
	my ( $doc, $id, %a ) = @_;
	$doc = design_sewing_normalise($doc);
	$id = _sewing_id($id);
	my ($piece) = grep { ( $_->{'type'} // '' ) eq 'piece' && ( $_->{'id'} // '' ) eq $id } @{ $doc->{'entities'} };
	return { ok => 0, reason => "no piece '$id'", entities => $doc->{'entities'} } unless $piece;
	my $pr = $piece->{'props'};
	if ( ref $a{'outline'} eq 'ARRAY' ) {
		my $pts = _sewing_pts( $a{'outline'} );
		return { ok => 0, reason => 'a piece outline needs at least three points', entities => $doc->{'entities'} } unless scalar @{$pts} >= 3;
		$pr->{'outline'} = $pts;
	}
	for my $k (qw(seam_allowance_mm cut_count)) {
		my $v = _sewing_num( $a{$k} );
		$pr->{$k} = $v if defined $v && $v >= 0;
	}
	$pr->{'fold'} = lc("$a{'fold'}") eq 'on-fold' ? 'on-fold' : 'none' if defined $a{'fold'} && !ref $a{'fold'};
	$pr->{'name'} = "$a{'name'}" if defined $a{'name'} && !ref $a{'name'} && length "$a{'name'}";
	if ( ref $a{'grainline'} eq 'HASH' ) {
		my $from = _sewing_pt( $a{'grainline'}{'from'} );
		my $to = _sewing_pt( $a{'grainline'}{'to'} );
		return { ok => 0, reason => 'a grainline needs from and to points', entities => $doc->{'entities'} } unless $from && $to;
		$pr->{'grainline'} = { from => $from, to => $to };
	}
	$pr->{'notches'} = _sewing_pts( $a{'notches'} ) if ref $a{'notches'} eq 'ARRAY';
	$pr->{'labels'} = _sewing_pts( $a{'labels'} ) if ref $a{'labels'} eq 'ARRAY';
	$doc = design_sewing_normalise($doc);
	my ($clean) = grep { ( $_->{'type'} // '' ) eq 'piece' && ( $_->{'id'} // '' ) eq $id } @{ $doc->{'entities'} };
	return { ok => 1, id => $id, piece => $clean, entities => $doc->{'entities'} };
}

sub design_sewing_delete {
	my ( $doc, $id ) = @_;
	$doc = design_sewing_normalise($doc);
	$id = _sewing_id($id);
	my $before = scalar @{ $doc->{'entities'} };
	my @keep = grep {
		my $e = $_;
		( $e->{'id'} // '' ) ne $id
			&& !( ( $e->{'type'} // '' ) eq 'seam' && ( ( $e->{'props'}{'piece_a'} // '' ) eq $id || ( $e->{'props'}{'piece_b'} // '' ) eq $id ) )
	} @{ $doc->{'entities'} };
	return { ok => 0, reason => "no item '$id'", entities => $doc->{'entities'} } if scalar(@keep) == $before;
	$doc->{'entities'} = \@keep;
	$doc = design_sewing_normalise($doc);
	return { ok => 1, entities => $doc->{'entities'} };
}

sub design_sewing_add_seam {
	my ( $doc, %a ) = @_;
	$doc = design_sewing_normalise($doc);
	my $pa = _sewing_id( $a{'piece_a'} // '' );
	my $pb = _sewing_id( $a{'piece_b'} // '' );
	my %piece = map { ( $_->{'id'} // '' ) => $_ } _sewing_entities( $doc, 'piece' );
	return { ok => 0, reason => "no piece '$pa'", entities => $doc->{'entities'} } unless $piece{$pa};
	return { ok => 0, reason => "no piece '$pb'", entities => $doc->{'entities'} } unless $piece{$pb};
	my $ea = _sewing_num( $a{'edge_a'} );
	$ea = 0 unless defined $ea && $ea >= 0;
	my $eb = _sewing_num( $a{'edge_b'} );
	$eb = 0 unless defined $eb && $eb >= 0;
	my $na = scalar @{ $piece{$pa}{'props'}{'outline'} };
	my $nb = scalar @{ $piece{$pb}{'props'}{'outline'} };
	return { ok => 0, reason => "piece $pa has no edge $ea", entities => $doc->{'entities'} } if $ea >= $na;
	return { ok => 0, reason => "piece $pb has no edge $eb", entities => $doc->{'entities'} } if $eb >= $nb;
	my $id = _sewing_next_id( $doc, 's' );
	my $st = defined $a{'seam_type'} && $a{'seam_type'} =~ /\A(?:straight|ease|overlock)\z/ ? $a{'seam_type'} : 'straight';
	my $seam = {
		type => 'seam', id => $id,
		props => { piece_a => $pa, edge_a => int( $ea + 0.5 ), piece_b => $pb, edge_b => int( $eb + 0.5 ), seam_type => $st },
		relations => [ { type => 'joins', to => $pa }, { type => 'joins', to => $pb } ],
	};
	push @{ $doc->{'entities'} }, $seam;
	$doc = design_sewing_normalise($doc);
	return { ok => 1, id => $id, seam => $seam, entities => $doc->{'entities'} };
}

# Fabric consumption estimate: lay each piece's cut outline (seam allowance
# included) in rows across the fabric width, sorted tallest first.
sub design_sewing_fabric_estimate {
	my ( $doc, %opt ) = @_;
	$doc = design_sewing_normalise($doc);
	my ($fabric) = _sewing_entities( $doc, 'fabric' );
	my $fw = _sewing_num( $opt{'fabric_width_mm'} );
	$fw = _sewing_num( $fabric->{'props'}{'width_mm'} ) // 1500 unless defined $fw && $fw > 0;
	$fw = 1500 unless defined $fw && $fw > 0;
	my $gap = 10;
	my $margin = 20;
	my @boxes;
	my $piece_area = 0;
	for my $p ( _sewing_entities( $doc, 'piece' ) ) {
		my $sa = $p->{'props'}{'seam_allowance_mm'} // 0;
		my $outline = $sa > 0 ? design_sewing_offset_polygon( $p->{'props'}{'outline'}, $sa ) : $p->{'props'}{'outline'};
		my $bb = _sewing_bbox($outline);
		my $cuts = $p->{'props'}{'cut_count'} || 1;
		$piece_area += _sewing_area($outline) * $cuts;
		my $span = $p->{'props'}{'fold'} eq 'on-fold' ? $bb->{'w'} / 2 : $bb->{'w'};
		for my $c ( 1 .. $cuts ) {
			push @boxes, { id => $p->{'id'}, name => $p->{'props'}{'name'}, w => $span, h => $bb->{'h'} };
		}
	}
	@boxes = sort { $b->{'h'} <=> $a->{'h'} || $a->{'name'} cmp $b->{'name'} || $a->{'id'} cmp $b->{'id'} } @boxes;
	my ( $row_w, $row_h, $used ) = ( 0, 0, $margin );
	my $rows = 1;
	for my $b (@boxes) {
		my $w = $b->{'w'} > $fw ? $fw : $b->{'w'};
		if ( $row_w > 0 && $row_w + $gap + $w > $fw ) {
			$used += $row_h + $gap;
			$rows++;
			( $row_w, $row_h ) = ( 0, 0 );
		}
		$row_w += ( $row_w > 0 ? $gap : 0 ) + $w;
		$row_h = $b->{'h'} if $b->{'h'} > $row_h;
	}
	$used += $row_h + $margin if @boxes;
	$used = $margin * 2 unless @boxes;
	my $consumption = $fw * $used / 1e6;
	my $piece_m2 = $piece_area / 1e6;
	my $waste = $consumption > 0 ? ( $consumption - $piece_m2 ) / $consumption * 100 : 0;
	return {
		ok => 1,
		pieces => scalar @boxes,
		rows => $rows,
		fabric_width_mm => 0 + sprintf( '%.4g', $fw ),
		length_used_mm => 0 + sprintf( '%.4g', $used ),
		consumption_m2 => 0 + sprintf( '%.4g', $consumption ),
		piece_area_m2 => 0 + sprintf( '%.4g', $piece_m2 ),
		waste_percent => 0 + sprintf( '%.4g', $waste ),
	};
}

sub design_sewing_rules {
	my ( $doc, %opt ) = @_;
	$doc = design_sewing_normalise($doc);
	my @pieces = _sewing_entities( $doc, 'piece' );
	my %piece = map { ( $_->{'id'} // '' ) => $_ } @pieces;
	my @seams = _sewing_entities( $doc, 'seam' );
	my @results;

	# seam_length_mismatch
	{
		my ( @msgs, @refs );
		for my $s (@seams) {
			my $pa = $s->{'props'}{'piece_a'};
			my $pb = $s->{'props'}{'piece_b'};
			my $a = $piece{$pa};
			my $b = $piece{$pb};
			if ( !$a || !$b ) {
				push @msgs, "seam $s->{'id'} names a missing piece (" . ( !$a ? $pa : $pb ) . ')';
				push @refs, $s->{'id'};
				next;
			}
			my $la = _sewing_edge_length( $a, $s->{'props'}{'edge_a'} );
			my $lb = _sewing_edge_length( $b, $s->{'props'}{'edge_b'} );
			if ( !defined $la || !defined $lb ) {
				push @msgs, "seam $s->{'id'} names an edge that does not exist";
				push @refs, $s->{'id'};
				next;
			}
			my $diff = abs( $la - $lb );
			my $limit = 0.05 * ( $la > $lb ? $la : $lb );
			$limit = 3 if $limit < 3;
			if ( $diff > $limit + 1e-9 ) {
				push @msgs, sprintf( 'seam %s joins %s edge %d (%.1f mm) to %s edge %d (%.1f mm): mismatch %.1f mm', $s->{'id'}, $pa, $s->{'props'}{'edge_a'}, $la, $pb, $s->{'props'}{'edge_b'}, $lb, $diff );
				push @refs, $s->{'id'};
			}
		}
		push @results, { id => 'seam_length_mismatch', rule => 'seam_length_mismatch', severity => 'warning', passed => @msgs ? 0 : 1, refs => \@refs, message => join( '; ', @msgs ) };
	}

	# seam_allowance_too_wide
	{
		my ( @msgs, @refs );
		for my $p (@pieces) {
			my $sa = $p->{'props'}{'seam_allowance_mm'} // 0;
			my $bb = _sewing_bbox( $p->{'props'}{'outline'} );
			my $narrow = $bb->{'w'} < $bb->{'h'} ? $bb->{'w'} : $bb->{'h'};
			if ( $sa * 2 >= $narrow ) {
				push @msgs, sprintf( "piece %s seam allowance %.1f mm is too wide for its %.1f mm narrowest side", $p->{'id'}, $sa, $narrow );
				push @refs, $p->{'id'};
			}
		}
		push @results, { id => 'seam_allowance_too_wide', rule => 'seam_allowance_too_wide', severity => 'warning', passed => @msgs ? 0 : 1, refs => \@refs, message => join( '; ', @msgs ) };
	}

	# missing_grainline_label
	{
		my ( @msgs, @refs );
		for my $p (@pieces) {
			my $g = $p->{'props'}{'grainline'};
			my $ok_grain = 0;
			if ( ref $g eq 'HASH' && $g->{'from'} && $g->{'to'} ) {
				my $len = sqrt( ( $g->{'to'}{'x'} - $g->{'from'}{'x'} ) ** 2 + ( $g->{'to'}{'y'} - $g->{'from'}{'y'} ) ** 2 );
				$ok_grain = $len > 1e-6 ? 1 : 0;
			}
			if ( !$ok_grain ) {
				push @msgs, "piece $p->{'id'} has no grainline";
				push @refs, $p->{'id'};
			}
			my $ok_label = 0;
			for my $l ( @{ $p->{'props'}{'labels'} || [] } ) {
				$ok_label = 1 if ref $l eq 'HASH' && defined $l->{'text'} && length "$l->{'text'}";
			}
			if ( !$ok_label ) {
				push @msgs, "piece $p->{'id'} has no label";
				push @refs, $p->{'id'};
			}
		}
		push @results, { id => 'missing_grainline_label', rule => 'missing_grainline_label', severity => 'warning', passed => @msgs ? 0 : 1, refs => \@refs, message => join( '; ', @msgs ) };
	}

	# fabric_consumption (advisory estimate, always reported)
	{
		my $est = design_sewing_fabric_estimate( $doc, %opt );
		my $msg = sprintf( 'estimated fabric: %.4g m2 of %.4g mm fabric (%.4g mm length, %d rows, waste %.1f%%)',
			$est->{'consumption_m2'}, $est->{'fabric_width_mm'}, $est->{'length_used_mm'}, $est->{'rows'}, $est->{'waste_percent'} );
		push @results, { id => 'fabric_consumption', rule => 'fabric_consumption', severity => 'info', passed => 1, refs => [], message => $msg, estimate => $est };
	}

	my %counts = ( total => scalar @results, errors => 0, warnings => 0, infos => 0, passed => 0, failed => 0 );
	for my $r (@results) {
		if ( $r->{'passed'} ) { $counts{'passed'}++; }
		else {
			$counts{'failed'}++;
			if ( $r->{'severity'} eq 'error' ) { $counts{'errors'}++; } elsif ( $r->{'severity'} eq 'warning' ) { $counts{'warnings'}++; } else { $counts{'infos'}++; }
		}
	}
	return { ok => 1, results => \@results, counts => \%counts };
}

sub design_sewing_snap {
	my ( $doc, $x, $y, %opt ) = @_;
	$doc = design_sewing_normalise($doc);
	my @geometry;
	for my $p ( _sewing_entities( $doc, 'piece' ) ) {
		my $pts = $p->{'props'}{'outline'};
		for my $i ( 0 .. $#$pts ) {
			my $a = $pts->[$i];
			my $b = $pts->[ ( $i + 1 ) % scalar @{$pts} ];
			push @geometry, { type => 'line', id => $p->{'id'} . '.' . $i, from => { %{$a} }, to => { %{$b} } };
		}
	}
	my %args = %opt;
	$args{'grid'} = 10 unless defined $args{'grid'};
	$args{'radius'} = 10 unless defined $args{'radius'};
	return subs::design_sketch_snap( { geometry => \@geometry, constraints => [] }, $x, $y, %args );
}

# The dispatcher the page posts to (/manager/design/sewing).
# op: schema | blocks | measurements | normalise | set_measurement | draft |
# set_piece | delete | add_seam | offset | lengths | fabric | rules | snap.
sub design_sewing_handle {
	my ($req) = @_;
	$req = {} unless ref $req eq 'HASH';
	my $op = lc( defined $req->{'op'} ? "$req->{'op'}" : 'schema' );
	my $doc = ref $req->{'document'} eq 'HASH' ? $req->{'document'} : { entities => [] };
	my %opt;
	for my $k (qw(ease_mm seam_allowance_mm fabric_width_mm grid radius size overlap_mm margin_mm)) {
		$opt{$k} = $req->{$k} if defined $req->{$k};
	}
	my %args = %{$req};
	my $finish = sub {
		my ($res) = @_;
		my $norm = design_sewing_normalise($doc);
		$res->{'entities'} = $norm->{'entities'} unless ref $res->{'entities'} eq 'ARRAY';
		$res->{'ok'} = 1 unless defined $res->{'ok'};
		return $res;
	};
	return { ok => 1, schema => design_sewing_schema() } if $op eq 'schema';
	return { ok => 1, blocks => design_sewing_blocks(), seams => [qw(straight ease overlock)] } if $op eq 'blocks';
	return { ok => 1, measurements => _sewing_measurement($doc), defaults => design_sewing_default_measurements() } if $op eq 'measurements';
	return $finish->( { ok => 1 } ) if $op eq 'normalise';
	return $finish->( design_sewing_set_measurement( $doc, %args ) ) if $op eq 'set_measurement';
	return $finish->( design_sewing_draft( $doc, %args ) ) if $op eq 'draft';
	return $finish->( design_sewing_set_piece( $doc, $req->{'id'}, %args ) ) if $op eq 'set_piece';
	return $finish->( design_sewing_delete( $doc, $req->{'id'} ) ) if $op eq 'delete';
	return $finish->( design_sewing_add_seam( $doc, %args ) ) if $op eq 'add_seam';
	return design_sewing_piece_offset( $doc, $req->{'piece'} // $req->{'id'} ) if $op eq 'offset';
	return design_sewing_edge_lengths( $doc, $req->{'piece'} // $req->{'id'} ) if $op eq 'lengths';
	return design_sewing_fabric_estimate( $doc, %opt ) if $op eq 'fabric';
	return $finish->( design_sewing_rules( $doc, %opt ) ) if $op eq 'rules';
	return design_sewing_snap( $doc, $req->{'x'}, $req->{'y'}, %opt ) if $op eq 'snap';
	return design_sewing_export_svg( $doc, %opt ) if $op eq 'export_svg' || $op eq 'svg';
	return design_sewing_export_dxf( $doc, %opt ) if $op eq 'export_dxf' || $op eq 'dxf';
	return design_sewing_export_aama( $doc, %opt ) if $op eq 'export_aama' || $op eq 'aama';
	return design_sewing_cut_list( $doc, %opt ) if $op eq 'cut_list';
	return design_sewing_instructions( $doc, %opt ) if $op eq 'instructions';
	return design_sewing_preview3d( $doc, %opt ) if $op eq 'preview3d' || $op eq 'preview';
	if ( $op eq 'tiled_pdf' ) {
		require MIME::Base64;
		my $res = design_sewing_tiled_pdf( $doc, %opt );
		return $res unless $res->{'ok'};
		my $raw = delete $res->{'data'};
		$res->{'encoding'} = 'base64';
		$res->{'data'} = MIME::Base64::encode_base64( defined $raw ? $raw : '', '' );
		$res->{'mime'} = 'application/pdf';
		return $res;
	}
	if ( $op eq 'packet' ) {
		require MIME::Base64;
		my $res = design_sewing_packet( $doc, %opt );
		return $res unless $res->{'ok'};
		my @files;
		for my $f ( @{ $res->{'files'} || [] } ) {
			my %row = %{$f};
			my $raw = delete $row{'data'};
			$row{'encoding'} = 'base64';
			$row{'data'} = MIME::Base64::encode_base64( defined $raw ? $raw : '', '' );
			push @files, \%row;
		}
		return { ok => 1, packet => $res->{'packet'}, files => \@files, document => $res->{'document'} };
	}
	return { ok => 0, error => 'unknown sewing op', reason => "unknown sewing op '$op'", entities => design_sewing_normalise($doc)->{'entities'} };
}

1;
