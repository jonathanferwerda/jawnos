package subs;

# Design sketch: the typed 2D sketch entities and the deterministic constraint
# solver. A sketch is one layer of the Design document:
#   { kind => 'sketch', geometry => [ entities ], constraints => [ rules ] }
# Entities: point, line, circle, arc, polyline. Constraints: horizontal,
# vertical, coincident, parallel, perpendicular, equal, distance, radius,
# angle. Coordinates and distances are stored in SI millimetres; the design's
# display unit (mm, cm, in) only formats a dimension.
#
# The solver is a deterministic damped least-squares (Levenberg-Marquardt)
# solve on the constraint residuals with a numeric Jacobian. It reports a
# conflict when a residual cannot reach zero and an over-constrained sketch
# when the constraint rows are dependent (rank < rows), refusing the change
# with a visible reason. Loaded on demand by lib/JawnOS/Domain/Loader.pm.
use strict;
use warnings;
use utf8;

use POSIX qw(floor);

my $TOL         = 1e-5;   # mm (or rad for angles)
my $MAX_ITER    = 80;
my @SKETCH_TOOLS = qw(select line rectangle circle arc polyline point);
my @SKETCH_CONSTRAINTS = qw(horizontal vertical coincident parallel perpendicular equal distance radius angle);
my @SKETCH_SNAPS = qw(grid endpoint mid intersection);
my %SKETCH_ENTITY = map { $_ => 1 } qw(point line circle arc polyline);
my %SKETCH_CONSTRAINT = map { $_ => 1 } @SKETCH_CONSTRAINTS;

sub design_sketch_tools {
	return {
		tools       => [ @SKETCH_TOOLS ],
		constraints => [ @SKETCH_CONSTRAINTS ],
		snaps       => [ @SKETCH_SNAPS ],
		units       => [ 'mm', 'cm', 'in' ],
		entities    => [ sort keys %SKETCH_ENTITY ],
		tolerance   => $TOL,
	};
}

sub _sketch_num {
	my ($v) = @_;
	return undef if !defined $v || ref $v;
	$v =~ s/^\s+|\s+$//g;
	return undef unless $v =~ /\A[-+]?(?:\d+\.?\d*|\.\d+)(?:[eE][-+]?\d+)?\z/;
	return 0 + $v;
}

sub _sketch_id {
	my ($v) = @_;
	return '' if !defined $v || ref $v;
	$v = "$v";
	$v =~ s/[^A-Za-z0-9_]//g;
	$v = substr($v, 0, 40);
	return $v;
}

sub _sketch_pt {
	my ($p) = @_;
	return undef unless ref $p eq 'HASH';
	my $x = _sketch_num($p->{'x'});
	my $y = _sketch_num($p->{'y'});
	return undef unless defined $x && defined $y;
	return { x => $x, y => $y };
}

sub _sketch_clean_entity {
	my ($e) = @_;
	return undef unless ref $e eq 'HASH';
	my $type = defined $e->{'type'} && !ref $e->{'type'} ? lc $e->{'type'} : '';
	return undef unless $SKETCH_ENTITY{$type};
	my $id = _sketch_id($e->{'id'});
	return undef unless length $id;
	if ($type eq 'point') {
		my $x = _sketch_num($e->{'x'});
		my $y = _sketch_num($e->{'y'});
		return undef unless defined $x && defined $y;
		return { type => 'point', id => $id, x => $x, y => $y };
	}
	if ($type eq 'line') {
		my $from = _sketch_pt($e->{'from'});
		my $to = _sketch_pt($e->{'to'});
		return undef unless $from && $to;
		return { type => 'line', id => $id, from => $from, to => $to };
	}
	if ($type eq 'circle') {
		my $centre = _sketch_pt($e->{'centre'});
		my $radius = _sketch_num($e->{'radius'});
		return undef unless $centre && defined $radius && $radius > 0;
		return { type => 'circle', id => $id, centre => $centre, radius => $radius };
	}
	if ($type eq 'arc') {
		my $centre = _sketch_pt($e->{'centre'});
		my $radius = _sketch_num($e->{'radius'});
		my $start = _sketch_num($e->{'start'});
		my $end = _sketch_num($e->{'end'});
		return undef unless $centre && defined $radius && $radius > 0 && defined $start && defined $end;
		return { type => 'arc', id => $id, centre => $centre, radius => $radius, start => $start, end => $end };
	}
	if ($type eq 'polyline') {
		return undef unless ref $e->{'points'} eq 'ARRAY';
		my @pts = grep { defined } map { _sketch_pt($_) } @{ $e->{'points'} };
		return undef unless scalar @pts >= 2;
		return { type => 'polyline', id => $id, points => \@pts };
	}
	return undef;
}

sub _sketch_clean_constraint {
	my ($c) = @_;
	return undef unless ref $c eq 'HASH';
	my $type = defined $c->{'type'} && !ref $c->{'type'} ? lc $c->{'type'} : '';
	return undef unless $SKETCH_CONSTRAINT{$type};
	my $id = _sketch_id($c->{'id'});
	$id ||= '';
	my @refs;
	if (ref $c->{'refs'} eq 'ARRAY') {
		foreach my $r ( @{ $c->{'refs'} } ) {
			next unless defined $r && !ref $r;
			$r = "$r";
			$r =~ s/^\s+|\s+$//g;
			push @refs, $r if length $r;
		}
	}
	my %out = ( type => $type, refs => \@refs );
	$out{'id'} = $id if length $id;
	my $value = _sketch_num($c->{'value'});
	$out{'value'} = $value if defined $value;
	return \%out;
}

# Normalise a sketch layer: known entities and constraints only, numeric
# coordinates, one id per item, and the next id to hand out. Unknown keys on
# the sketch survive so later slices can add fields.
sub design_sketch_normalise {
	my ($sketch) = @_;
	$sketch = {} unless ref $sketch eq 'HASH';
	my %out = %{$sketch};
	my @geometry;
	my %seen;
	foreach my $e ( @{ ref $sketch->{'geometry'} eq 'ARRAY' ? $sketch->{'geometry'} : [] } ) {
		my $clean = _sketch_clean_entity($e);
		next unless $clean;
		next if $seen{ $clean->{'id'} }++;
		push @geometry, $clean;
	}
	my @constraints;
	foreach my $c ( @{ ref $sketch->{'constraints'} eq 'ARRAY' ? $sketch->{'constraints'} : [] } ) {
		my $clean = _sketch_clean_constraint($c);
		next unless $clean;
		next if defined $clean->{'id'} && length $clean->{'id'} && $seen{ $clean->{'id'} }++;
		push @constraints, $clean;
	}
	$out{'geometry'} = \@geometry;
	$out{'constraints'} = \@constraints;
	$out{'kind'} = 'sketch';
	my $next = 1;
	foreach my $item ( @geometry, @constraints ) {
		my $id = $item->{'id'} // '';
		$next = $1 + 1 if $id =~ /(\d+)\z/ && $1 + 1 > $next;
	}
	my $declared = _sketch_num($sketch->{'next_id'});
	$next = int($declared) if defined $declared && int($declared) > $next;
	$out{'next_id'} = $next;
	return \%out;
}

sub _sketch_next_id {
	my ($sketch, $prefix) = @_;
	my $n = 1;
	foreach my $item ( @{ $sketch->{'geometry'} }, @{ $sketch->{'constraints'} } ) {
		my $id = $item->{'id'} // '';
		$n = $1 + 1 if $id =~ /\A\Q$prefix\E(\d+)\z/ && $1 + 1 > $n;
	}
	my $declared = $sketch->{'next_id'} || 1;
	$n = $declared if int($declared) > $n;
	$sketch->{'next_id'} = $n + 1;
	return $prefix . $n;
}

sub _sketch_by_id {
	my ($sketch) = @_;
	my %by;
	foreach my $e ( @{ $sketch->{'geometry'} } ) { $by{ $e->{'id'} } = $e; }
	foreach my $c ( @{ $sketch->{'constraints'} } ) { $by{ $c->{'id'} } = $c if length($c->{'id'} // ''); }
	return \%by;
}

# Resolve a point reference: a point id, or line.from / line.to /
# circle.centre / arc.centre / polyline.<index>.
sub _sketch_point_ref {
	my ($by, $ref) = @_;
	return undef unless defined $ref && !ref $ref;
	if ($ref =~ /\A([A-Za-z0-9_]+)\.([A-Za-z0-9_]+)\z/) {
		my ($id, $part) = ($1, $2);
		my $e = $by->{$id};
		return undef unless ref $e eq 'HASH';
		if ($part eq 'from' || $part eq 'to') { return ref $e->{$part} eq 'HASH' ? $e->{$part} : undef; }
		if ($part eq 'centre') { return ref $e->{'centre'} eq 'HASH' ? $e->{'centre'} : undef; }
		if ($part =~ /\A\d+\z/ && ref $e->{'points'} eq 'ARRAY') { return $e->{'points'}->[$part]; }
		return undef;
	}
	my $e = $by->{$ref};
	return ref $e eq 'HASH' && ($e->{'type'} // '') eq 'point' ? $e : undef;
}

sub _sketch_line_ref {
	my ($by, $ref) = @_;
	return undef unless defined $ref && !ref $ref;
	my $e = $by->{$ref};
	return ref $e eq 'HASH' && ($e->{'type'} // '') eq 'line' ? $e : undef;
}

sub _sketch_circle_ref {
	my ($by, $ref) = @_;
	return undef unless defined $ref && !ref $ref;
	my $e = $by->{$ref};
	return ref $e eq 'HASH' && (($e->{'type'} // '') eq 'circle' || ($e->{'type'} // '') eq 'arc') ? $e : undef;
}

sub _sketch_lines {
	my ($sketch) = @_;
	return grep { ($_->{'type'} // '') eq 'line' } @{ $sketch->{'geometry'} };
}

# Every scalar variable the solver may move, in a deterministic order.
sub _sketch_variables {
	my ($sketch) = @_;
	my @vars;
	foreach my $e ( @{ $sketch->{'geometry'} } ) {
		my $t = $e->{'type'} // '';
		if ($t eq 'point') { push @vars, [ $e, 'x' ], [ $e, 'y' ]; }
		elsif ($t eq 'line') {
			push @vars, [ $e->{'from'}, 'x' ], [ $e->{'from'}, 'y' ],
				[ $e->{'to'}, 'x' ], [ $e->{'to'}, 'y' ];
		}
		elsif ($t eq 'circle') {
			push @vars, [ $e->{'centre'}, 'x' ], [ $e->{'centre'}, 'y' ], [ $e, 'radius' ];
		}
		elsif ($t eq 'arc') {
			push @vars, [ $e->{'centre'}, 'x' ], [ $e->{'centre'}, 'y' ],
				[ $e, 'radius' ], [ $e, 'start' ], [ $e, 'end' ];
		}
		elsif ($t eq 'polyline') {
			foreach my $p ( @{ $e->{'points'} } ) { push @vars, [ $p, 'x' ], [ $p, 'y' ]; }
		}
	}
	return @vars;
}

sub _sketch_len {
	my ($x, $y) = @_;
	my $l = sqrt( $x * $x + $y * $y );
	return $l > 1e-9 ? $l : 1e-9;
}

sub _sketch_wrap {
	my ($a) = @_;
	my $pi = 3.14159265358979323846;
	$a -= 2 * $pi * floor( ( $a + $pi ) / ( 2 * $pi ) );
	return $a;
}

# One residual (or two) per constraint: each is [ constraint id, residual ].
sub _sketch_residuals {
	my ($sketch, $by) = @_;
	my @out;
	foreach my $c ( @{ $sketch->{'constraints'} } ) {
		my $cid = $c->{'id'} // ( $c->{'type'} // 'constraint' );
		my $type = $c->{'type'} // '';
		my $refs = ref $c->{'refs'} eq 'ARRAY' ? $c->{'refs'} : [];
		if ($type eq 'horizontal') {
			my $l = _sketch_line_ref( $by, $refs->[0] );
			push @out, [ $cid, $l ? ( $l->{'to'}->{'y'} - $l->{'from'}->{'y'} ) : 1000 ];
		}
		elsif ($type eq 'vertical') {
			my $l = _sketch_line_ref( $by, $refs->[0] );
			push @out, [ $cid, $l ? ( $l->{'to'}->{'x'} - $l->{'from'}->{'x'} ) : 1000 ];
		}
		elsif ($type eq 'coincident') {
			my $p1 = _sketch_point_ref( $by, $refs->[0] );
			my $p2 = _sketch_point_ref( $by, $refs->[1] );
			push @out, [ $cid, $p1 && $p2 ? ( $p1->{'x'} - $p2->{'x'} ) : 1000 ];
			push @out, [ $cid, $p1 && $p2 ? ( $p1->{'y'} - $p2->{'y'} ) : 1000 ];
		}
		elsif ($type eq 'parallel' || $type eq 'perpendicular' || $type eq 'angle') {
			my $l1 = _sketch_line_ref( $by, $refs->[0] );
			my $l2 = _sketch_line_ref( $by, $refs->[1] );
			if ( !$l1 || !$l2 ) { push @out, [ $cid, 1000 ]; next; }
			my $dx1 = $l1->{'to'}->{'x'} - $l1->{'from'}->{'x'};
			my $dy1 = $l1->{'to'}->{'y'} - $l1->{'from'}->{'y'};
			my $dx2 = $l2->{'to'}->{'x'} - $l2->{'from'}->{'x'};
			my $dy2 = $l2->{'to'}->{'y'} - $l2->{'from'}->{'y'};
			my $n = _sketch_len( $dx1, $dy1 ) * _sketch_len( $dx2, $dy2 );
			my $cross = ( $dx1 * $dy2 - $dy1 * $dx2 ) / $n;
			my $dot   = ( $dx1 * $dx2 + $dy1 * $dy2 ) / $n;
			if ($type eq 'parallel') { push @out, [ $cid, $cross ]; }
			elsif ($type eq 'perpendicular') { push @out, [ $cid, $dot ]; }
			else {
				my $angle = atan2( $cross, $dot );
				my $target = ( defined $c->{'value'} ? $c->{'value'} : 0 ) * 3.14159265358979323846 / 180;
				push @out, [ $cid, _sketch_wrap( $angle - $target ) ];
			}
		}
		elsif ($type eq 'equal') {
			my $a = $by->{ $refs->[0] // '' };
			my $b = $by->{ $refs->[1] // '' };
			if ( ref $a eq 'HASH' && ref $b eq 'HASH' && ( $a->{'type'} // '' ) eq 'line' && ( $b->{'type'} // '' ) eq 'line' ) {
				my $l1 = _sketch_len( $a->{'to'}->{'x'} - $a->{'from'}->{'x'}, $a->{'to'}->{'y'} - $a->{'from'}->{'y'} );
				my $l2 = _sketch_len( $b->{'to'}->{'x'} - $b->{'from'}->{'x'}, $b->{'to'}->{'y'} - $b->{'from'}->{'y'} );
				push @out, [ $cid, $l1 - $l2 ];
			}
			elsif ( ref $a eq 'HASH' && ref $b eq 'HASH' && defined $a->{'radius'} && defined $b->{'radius'} ) {
				push @out, [ $cid, $a->{'radius'} - $b->{'radius'} ];
			}
			else { push @out, [ $cid, 1000 ]; }
		}
		elsif ($type eq 'distance') {
			my $value = defined $c->{'value'} ? $c->{'value'} : 0;
			if ( scalar @{$refs} >= 2 ) {
				my $p1 = _sketch_point_ref( $by, $refs->[0] );
				my $p2 = _sketch_point_ref( $by, $refs->[1] );
				if ($p1 && $p2) {
					my $d = _sketch_len( $p2->{'x'} - $p1->{'x'}, $p2->{'y'} - $p1->{'y'} );
					push @out, [ $cid, $d - $value ];
				}
				else { push @out, [ $cid, 1000 ]; }
			}
			else {
				my $l = _sketch_line_ref( $by, $refs->[0] );
				if ($l) {
					my $d = _sketch_len( $l->{'to'}->{'x'} - $l->{'from'}->{'x'}, $l->{'to'}->{'y'} - $l->{'from'}->{'y'} );
					push @out, [ $cid, $d - $value ];
				}
				else { push @out, [ $cid, 1000 ]; }
			}
		}
		elsif ($type eq 'radius') {
			my $c1 = _sketch_circle_ref( $by, $refs->[0] );
			my $value = defined $c->{'value'} ? $c->{'value'} : 0;
			push @out, [ $cid, $c1 ? ( $c1->{'radius'} - $value ) : 1000 ];
		}
	}
	return @out;
}

sub _sketch_solve_linear {
	my ($A, $b, $n) = @_;
	my @M = map { [ @{ $A->[$_] }, $b->[$_] ] } ( 0 .. $n - 1 );
	for my $col ( 0 .. $n - 1 ) {
		my $pivot = $col;
		for my $r ( $col + 1 .. $n - 1 ) {
			$pivot = $r if abs( $M[$r][$col] ) > abs( $M[$pivot][$col] );
		}
		return () if abs( $M[$pivot][$col] ) < 1e-12;
		@M[ $col, $pivot ] = @M[ $pivot, $col ];
		my $div = $M[$col][$col];
		for my $k ( $col .. $n ) { $M[$col][$k] /= $div; }
		for my $r ( 0 .. $n - 1 ) {
			next if $r == $col;
			my $f = $M[$r][$col];
			next unless $f;
			for my $k ( $col .. $n ) { $M[$r][$k] -= $f * $M[$col][$k]; }
		}
	}
	return map { $M[$_][$n] } ( 0 .. $n - 1 );
}

sub _sketch_rank {
	my ($J, $m, $n) = @_;
	return 0 unless $m && $n;
	my @M = map { [ @{ $J->[$_] } ] } ( 0 .. $m - 1 );
	my $rank = 0;
	my $row = 0;
	for my $col ( 0 .. $n - 1 ) {
		last if $row >= $m;
		my $pivot = $row;
		for my $r ( $row + 1 .. $m - 1 ) {
			$pivot = $r if abs( $M[$r][$col] ) > abs( $M[$pivot][$col] );
		}
		next if abs( $M[$pivot][$col] ) < 1e-7;
		@M[ $row, $pivot ] = @M[ $pivot, $row ];
		my $div = $M[$row][$col];
		for my $k ( $col .. $n - 1 ) { $M[$row][$k] /= $div; }
		for my $r ( $row + 1 .. $m - 1 ) {
			my $f = $M[$r][$col];
			next unless $f;
			for my $k ( $col .. $n - 1 ) { $M[$r][$k] -= $f * $M[$row][$k]; }
		}
		$row++;
		$rank++;
	}
	return $rank;
}

sub _sketch_summary {
	my ($res) = @_;
	return {
		converged        => $res->{'converged'} ? 1 : 0,
		iterations       => $res->{'iterations'} + 0,
		max_residual     => 0 + sprintf( '%.6g', $res->{'max_residual'} // 0 ),
		dof              => 0 + ( $res->{'dof'} // 0 ),
		rank             => 0 + ( $res->{'rank'} // 0 ),
		constraints      => 0 + ( $res->{'constraints'} // 0 ),
		over_constrained => $res->{'over_constrained'} ? 1 : 0,
		conflict         => $res->{'conflict'},
		conflict_type    => $res->{'conflict_type'},
		reason           => $res->{'reason'} // '',
	};
}

# The deterministic constraint solver. Works on a normalised copy; the input
# sketch is never changed. A conflict (a residual that cannot reach zero) or
# an over-constrained sketch (more constraint rows than independent rows)
# refuses with ok 0 and a reason naming the constraint.
sub design_sketch_solve {
	my ($sketch) = @_;
	$sketch = design_sketch_normalise($sketch);
	my $by = _sketch_by_id($sketch);
	my @vars = _sketch_variables($sketch);
	my $n = scalar @vars;
	my @res = _sketch_residuals( $sketch, $by );
	my $m = scalar @res;

	my $maxabs = sub {
		my ($list) = @_;
		my $mx = 0;
		foreach my $p ( @{$list} ) { my $a = abs( $p->[1] ); $mx = $a if $a > $mx; }
		return $mx;
	};

	if ( $m == 0 ) {
		return {
			ok => 1, sketch => $sketch, converged => 1, iterations => 0,
			max_residual => 0, dof => $n, rank => 0, constraints => 0,
			over_constrained => 0, conflict => undef, conflict_type => undef, reason => '',
		};
	}
	if ( $n == 0 ) {
		my $mx = $maxabs->(\@res);
		my ($worst) = sort { abs( $b->[1] ) <=> abs( $a->[1] ) } @res;
		return {
			ok => $mx <= $TOL ? 1 : 0, sketch => $sketch, converged => $mx <= $TOL ? 1 : 0,
			iterations => 0, max_residual => $mx, dof => 0, rank => 0, constraints => $m,
			over_constrained => 0,
			conflict => $mx <= $TOL ? undef : $worst->[0],
			conflict_type => undef,
			reason => $mx <= $TOL ? '' : 'conflict: the constraints cannot be satisfied without geometry',
		};
	}

	my $lambda = 1e-6;
	my $iter = 0;
	my $converged = $maxabs->(\@res) < 1e-9 ? 1 : 0;
	my @J;
	while ( !$converged && $iter < $MAX_ITER ) {
		$iter++;
		@J = ();
		for my $j ( 0 .. $n - 1 ) {
			my ( $node, $key ) = @{ $vars[$j] };
			my $old = $node->{$key};
			my $h = 1e-5 * ( abs($old) > 1 ? abs($old) : 1 );
			$node->{$key} = $old + $h;
			my @rp = _sketch_residuals( $sketch, $by );
			$node->{$key} = $old;
			for my $i ( 0 .. $m - 1 ) {
				$J[$i][$j] = ( ( $rp[$i] ? $rp[$i][1] : 0 ) - $res[$i][1] ) / $h;
			}
		}
		my ( @A, @b );
		for my $i ( 0 .. $n - 1 ) {
			for my $k ( 0 .. $n - 1 ) {
				my $s = 0;
				for my $row ( 0 .. $m - 1 ) { $s += ( $J[$row][$i] // 0 ) * ( $J[$row][$k] // 0 ); }
				$A[$i][$k] = $s;
			}
			$A[$i][$i] += $lambda;
			my $s = 0;
			for my $row ( 0 .. $m - 1 ) { $s += ( $J[$row][$i] // 0 ) * $res[$row][1]; }
			$b[$i] = -$s;
		}
		my @delta = _sketch_solve_linear( \@A, \@b, $n );
		last unless scalar @delta == $n;
		my @oldvals = map { $_->[0]->{ $_->[1] } } @vars;
		my $before = $maxabs->(\@res);
		my $step = 1.0;
		my $accepted = 0;
		for my $try ( 0 .. 5 ) {
			for my $j ( 0 .. $n - 1 ) {
				my ( $node, $key ) = @{ $vars[$j] };
				$node->{$key} = $oldvals[$j] + $delta[$j] * $step;
			}
			my @rn = _sketch_residuals( $sketch, $by );
			my $after = $maxabs->(\@rn);
			if ( $after < $before || $after < 1e-9 || $try == 5 ) {
				@res = @rn;
				$accepted = 1;
				$lambda = $lambda > 1e-9 ? $lambda * 0.3 : $lambda;
				last;
			}
			for my $j ( 0 .. $n - 1 ) {
				my ( $node, $key ) = @{ $vars[$j] };
				$node->{$key} = $oldvals[$j];
			}
			$step *= 0.5;
			$lambda *= 10;
		}
		last unless $accepted;
		last if $maxabs->(\@res) < 1e-8;
		my $maxstep = 0;
		for my $d (@delta) { my $a = abs($d); $maxstep = $a if $a > $maxstep; }
		last if $maxstep < 1e-12;
		$converged = 1 if $maxabs->(\@res) < 1e-8;
	}

	my $max_res = $maxabs->(\@res);
	my ($worst) = sort { abs( $b->[1] ) <=> abs( $a->[1] ) } @res;
	@J = ();
	for my $j ( 0 .. $n - 1 ) {
		my ( $node, $key ) = @{ $vars[$j] };
		my $old = $node->{$key};
		my $h = 1e-5 * ( abs($old) > 1 ? abs($old) : 1 );
		$node->{$key} = $old + $h;
		my @rp = _sketch_residuals( $sketch, $by );
		$node->{$key} = $old;
		for my $i ( 0 .. $m - 1 ) {
			$J[$i][$j] = ( ( $rp[$i] ? $rp[$i][1] : 0 ) - $res[$i][1] ) / $h;
		}
	}
	my $rank = _sketch_rank( \@J, $m, $n );
	my $over = $rank < $m ? 1 : 0;
	my $reason = '';
	my $ok = 1;
	my $conflict_type;
	if ( $max_res > $TOL ) {
		$ok = 0;
		foreach my $c ( @{ $sketch->{'constraints'} } ) {
			$conflict_type = $c->{'type'} // ''
				if ( $c->{'id'} // '' ) eq ( $worst->[0] // '' );
		}
		$reason = 'conflict: ' . ( defined $conflict_type && length $conflict_type ? "$conflict_type " : '' )
			. '(' . ( $worst->[0] // '?' ) . ') cannot be satisfied (residual '
			. sprintf( '%.4g', $max_res ) . ' mm); remove or change that constraint';
	}
	elsif ($over) {
		$ok = 0;
		$reason = "over-constrained: $m constraint equation(s) but only $rank independent; "
			. 'free degrees of freedom ' . ( $n - $rank ) . '; remove a redundant constraint';
	}
	my %solved = %{$sketch};
	$solved{'geometry'} = $sketch->{'geometry'};
	$solved{'constraints'} = $sketch->{'constraints'};
	my $solved_ref = design_sketch_normalise( \%solved );
	return {
		ok               => $ok,
		sketch           => $solved_ref,
		converged        => $max_res <= $TOL ? 1 : 0,
		iterations       => $iter,
		max_residual     => $max_res,
		dof              => $n - $rank,
		rank             => $rank,
		constraints      => $m,
		over_constrained => $over,
		conflict         => $ok ? undef : ( $max_res > $TOL ? $worst->[0] : undef ),
		conflict_type    => $ok ? undef : $conflict_type,
		reason           => $reason,
	};
}

# Add one entity to the sketch. tool: line, rectangle, circle, arc, polyline or
# point. Coordinates are millimetres. A rectangle is four lines with corner
# coincidences plus horizontal and vertical constraints.
sub design_sketch_add {
	my ($sketch, $tool, %a) = @_;
	$sketch = design_sketch_normalise($sketch);
	$tool = lc "$tool";
	my @ids;
	if ( $tool eq 'point' ) {
		my $x = _sketch_num( $a{'x'} );
		my $y = _sketch_num( $a{'y'} );
		return { ok => 0, reason => 'point needs x and y', sketch => $sketch } unless defined $x && defined $y;
		my $id = _sketch_next_id( $sketch, 'p' );
		push @{ $sketch->{'geometry'} }, { type => 'point', id => $id, x => $x, y => $y };
		push @ids, $id;
	}
	elsif ( $tool eq 'line' ) {
		my $from = _sketch_pt( $a{'from'} );
		my $to   = _sketch_pt( $a{'to'} );
		return { ok => 0, reason => 'line needs from and to points', sketch => $sketch } unless $from && $to;
		my $id = _sketch_next_id( $sketch, 'l' );
		push @{ $sketch->{'geometry'} }, { type => 'line', id => $id, from => $from, to => $to };
		push @ids, $id;
	}
	elsif ( $tool eq 'rectangle' ) {
		my $from = _sketch_pt( $a{'from'} );
		my $to   = _sketch_pt( $a{'to'} );
		return { ok => 0, reason => 'rectangle needs from and to points', sketch => $sketch } unless $from && $to;
		my ( $x1, $y1, $x2, $y2 ) = ( $from->{'x'}, $from->{'y'}, $to->{'x'}, $to->{'y'} );
		my @corners = ( [ $x1, $y1 ], [ $x2, $y1 ], [ $x2, $y2 ], [ $x1, $y2 ] );
		my @lines;
		for my $i ( 0 .. 3 ) {
			my $id = _sketch_next_id( $sketch, 'l' );
			my $c1 = $corners[$i];
			my $c2 = $corners[ ( $i + 1 ) % 4 ];
			my $line = {
				type => 'line', id => $id,
				from => { x => $c1->[0], y => $c1->[1] },
				to   => { x => $c2->[0], y => $c2->[1] },
			};
			push @{ $sketch->{'geometry'} }, $line;
			push @lines, $line;
			push @ids, $id;
		}
		for my $i ( 0 .. 3 ) {
			my $l = $lines[$i];
			my $n = $lines[ ( $i + 1 ) % 4 ];
			my $kid = _sketch_next_id( $sketch, 'k' );
			push @{ $sketch->{'constraints'} },
				{ type => 'coincident', id => $kid, refs => [ $l->{'id'} . '.to', $n->{'id'} . '.from' ] };
		}
		for my $i ( 0, 2 ) {
			my $kid = _sketch_next_id( $sketch, 'k' );
			push @{ $sketch->{'constraints'} }, { type => 'horizontal', id => $kid, refs => [ $lines[$i]->{'id'} ] };
		}
		for my $i ( 1, 3 ) {
			my $kid = _sketch_next_id( $sketch, 'k' );
			push @{ $sketch->{'constraints'} }, { type => 'vertical', id => $kid, refs => [ $lines[$i]->{'id'} ] };
		}
	}
	elsif ( $tool eq 'circle' ) {
		my $centre = _sketch_pt( $a{'centre'} );
		return { ok => 0, reason => 'circle needs a centre', sketch => $sketch } unless $centre;
		my $radius = _sketch_num( $a{'radius'} );
		if ( !defined $radius && ref $a{'edge'} eq 'HASH' ) {
			my $edge = _sketch_pt( $a{'edge'} );
			$radius = _sketch_len( $edge->{'x'} - $centre->{'x'}, $edge->{'y'} - $centre->{'y'} ) if $edge;
		}
		return { ok => 0, reason => 'circle needs a radius', sketch => $sketch } unless defined $radius && $radius > 0;
		my $id = _sketch_next_id( $sketch, 'c' );
		push @{ $sketch->{'geometry'} }, { type => 'circle', id => $id, centre => $centre, radius => $radius };
		push @ids, $id;
	}
	elsif ( $tool eq 'arc' ) {
		my $centre = _sketch_pt( $a{'centre'} );
		return { ok => 0, reason => 'arc needs a centre', sketch => $sketch } unless $centre;
		my $radius = _sketch_num( $a{'radius'} );
		my $start = _sketch_num( $a{'start'} );
		my $end = _sketch_num( $a{'end'} );
		return { ok => 0, reason => 'arc needs centre, radius, start and end', sketch => $sketch }
			unless defined $radius && $radius > 0 && defined $start && defined $end;
		my $id = _sketch_next_id( $sketch, 'a' );
		push @{ $sketch->{'geometry'} }, { type => 'arc', id => $id, centre => $centre, radius => $radius, start => $start, end => $end };
		push @ids, $id;
	}
	elsif ( $tool eq 'polyline' ) {
		my $points = ref $a{'points'} eq 'ARRAY' ? $a{'points'} : [];
		my @pts = grep { defined } map { _sketch_pt($_) } @{$points};
		return { ok => 0, reason => 'polyline needs at least two points', sketch => $sketch } unless scalar @pts >= 2;
		my $id = _sketch_next_id( $sketch, 'pl' );
		push @{ $sketch->{'geometry'} }, { type => 'polyline', id => $id, points => \@pts };
		push @ids, $id;
	}
	else {
		return { ok => 0, reason => "unknown sketch tool '$tool'", sketch => $sketch };
	}
	$sketch = design_sketch_normalise($sketch);
	return { ok => 1, sketch => $sketch, ids => \@ids, id => $ids[0] };
}

sub _sketch_constraint_problem {
	my ($sketch, $c) = @_;
	my $by = _sketch_by_id($sketch);
	my $type = $c->{'type'} // '';
	my $refs = ref $c->{'refs'} eq 'ARRAY' ? $c->{'refs'} : [];
	my %need = ( horizontal => 1, vertical => 1, coincident => 2, parallel => 2, perpendicular => 2, equal => 2, distance => 1, radius => 1, angle => 2 );
	my $want = $need{$type} // 0;
	return "unknown constraint '$type'" unless $want;
	return "$type needs $want reference(s)" if scalar @{$refs} < $want;
	if ( $type eq 'horizontal' || $type eq 'vertical' ) {
		return "$type needs a line" unless _sketch_line_ref( $by, $refs->[0] );
	}
	elsif ( $type eq 'coincident' ) {
		return 'coincident needs two points' unless _sketch_point_ref( $by, $refs->[0] ) && _sketch_point_ref( $by, $refs->[1] );
	}
	elsif ( $type eq 'parallel' || $type eq 'perpendicular' || $type eq 'angle' ) {
		return "$type needs two lines" unless _sketch_line_ref( $by, $refs->[0] ) && _sketch_line_ref( $by, $refs->[1] );
		return 'angle needs a value in degrees' if $type eq 'angle' && !defined $c->{'value'};
	}
	elsif ( $type eq 'equal' ) {
		my $a = $by->{ $refs->[0] // '' };
		my $b = $by->{ $refs->[1] // '' };
		my $ok = ref $a eq 'HASH' && ref $b eq 'HASH' && (
			( ( $a->{'type'} // '' ) eq 'line' && ( $b->{'type'} // '' ) eq 'line' )
			|| ( defined $a->{'radius'} && defined $b->{'radius'} )
		);
		return 'equal needs two lines or two circles/arcs' unless $ok;
	}
	elsif ( $type eq 'distance' ) {
		return 'distance needs a value in millimetres' unless defined $c->{'value'};
		my $ok = 0;
		if ( scalar @{$refs} >= 2 ) { $ok = _sketch_point_ref( $by, $refs->[0] ) && _sketch_point_ref( $by, $refs->[1] ) ? 1 : 0; }
		else { $ok = _sketch_line_ref( $by, $refs->[0] ) ? 1 : 0; }
		return 'distance needs two points or a line' unless $ok;
	}
	elsif ( $type eq 'radius' ) {
		return 'radius needs a value in millimetres' unless defined $c->{'value'};
		return 'radius needs a circle or arc' unless _sketch_circle_ref( $by, $refs->[0] );
	}
	return '';
}

# Add a constraint and solve. A conflict or an over-constrained sketch refuses
# the constraint and returns the unchanged sketch with the reason.
sub design_sketch_constrain {
	my ($sketch, $constraint) = @_;
	my $original = design_sketch_normalise($sketch);
	my $clean = _sketch_clean_constraint($constraint);
	return { ok => 0, reason => 'no constraint', sketch => $original } unless $clean;
	my $problem = _sketch_constraint_problem( $original, $clean );
	return { ok => 0, reason => $problem, sketch => $original } if length $problem;
	my $copy = design_sketch_normalise($original);
	$clean->{'id'} = _sketch_next_id( $copy, 'k' ) unless defined $clean->{'id'} && length $clean->{'id'};
	push @{ $copy->{'constraints'} }, $clean;
	my $res = design_sketch_solve($copy);
	return { ok => 0, reason => $res->{'reason'} || 'could not solve the sketch', solver => _sketch_summary($res), sketch => $original }
		unless $res->{'ok'};
	return { ok => 1, sketch => $res->{'sketch'}, constraint => $clean, solver => _sketch_summary($res) };
}

# Delete an entity or a constraint by id. Constraints that name a deleted
# entity go too.
sub design_sketch_delete {
	my ($sketch, $id) = @_;
	$sketch = design_sketch_normalise($sketch);
	$id = _sketch_id($id);
	return { ok => 0, reason => 'no id', sketch => $sketch } unless length $id;
	my $before = scalar( @{ $sketch->{'geometry'} } ) + scalar( @{ $sketch->{'constraints'} } );
	my %gone = map { $_->{'id'} => 1 } grep { ( $_->{'id'} // '' ) eq $id } @{ $sketch->{'geometry'} };
	my @geometry = grep { ( $_->{'id'} // '' ) ne $id } @{ $sketch->{'geometry'} };
	my @kept;
	for my $c ( @{ $sketch->{'constraints'} } ) {
		next if ( $c->{'id'} // '' ) eq $id;
		my $named = 0;
		for my $r ( @{ ref $c->{'refs'} eq 'ARRAY' ? $c->{'refs'} : [] } ) {
			next unless defined $r && !ref $r;
			my ($base) = $r =~ /\A([A-Za-z0-9_]+)/;
			if ( $base && $gone{$base} ) { $named = 1; last; }
		}
		push @kept, $c unless $named;
	}
	my $after = scalar(@geometry) + scalar(@kept);
	return { ok => 0, reason => "no item '$id'", sketch => $sketch } if $before == $after;
	$sketch->{'geometry'} = \@geometry;
	$sketch->{'constraints'} = \@kept;
	$sketch = design_sketch_normalise($sketch);
	my $res = design_sketch_solve($sketch);
	return { ok => $res->{'ok'}, sketch => $res->{'ok'} ? $res->{'sketch'} : $sketch, solver => _sketch_summary($res), reason => $res->{'reason'} || '' };
}

# Move an entity (a drag: dx, dy).
sub design_sketch_move {
	my ($sketch, $id, %a) = @_;
	$sketch = design_sketch_normalise($sketch);
	$id = _sketch_id($id);
	my $by = _sketch_by_id($sketch);
	my $e = $by->{$id};
	return { ok => 0, reason => "no entity '$id'", sketch => $sketch }
		unless ref $e eq 'HASH' && !$SKETCH_CONSTRAINT{ $e->{'type'} // '' } && ref $e->{'constraints'} ne 'ARRAY';
	my $dx = _sketch_num( $a{'dx'} ) // 0;
	my $dy = _sketch_num( $a{'dy'} ) // 0;
	my $shift = sub { my ($p) = @_; $p->{'x'} += $dx; $p->{'y'} += $dy if ref $p eq 'HASH'; };
	if ( $e->{'type'} eq 'point' ) { $shift->($e); }
	elsif ( $e->{'type'} eq 'line' ) { $shift->( $e->{'from'} ); $shift->( $e->{'to'} ); }
	elsif ( $e->{'type'} eq 'circle' || $e->{'type'} eq 'arc' ) { $shift->( $e->{'centre'} ); }
	elsif ( $e->{'type'} eq 'polyline' ) { $shift->($_) for @{ $e->{'points'} }; }
	my $res = design_sketch_solve($sketch);
	return { ok => $res->{'ok'}, sketch => $res->{'ok'} ? $res->{'sketch'} : $sketch, solver => _sketch_summary($res), reason => $res->{'reason'} || '' };
}

sub _sketch_line_intersection {
	my ($l1, $l2) = @_;
	my $x1 = $l1->{'from'}->{'x'}; my $y1 = $l1->{'from'}->{'y'};
	my $x2 = $l1->{'to'}->{'x'};   my $y2 = $l1->{'to'}->{'y'};
	my $x3 = $l2->{'from'}->{'x'}; my $y3 = $l2->{'from'}->{'y'};
	my $x4 = $l2->{'to'}->{'x'};   my $y4 = $l2->{'to'}->{'y'};
	my $den = ( $x1 - $x2 ) * ( $y3 - $y4 ) - ( $y1 - $y2 ) * ( $x3 - $x4 );
	return undef if abs($den) < 1e-12;
	my $t = ( ( $x1 - $x3 ) * ( $y3 - $y4 ) - ( $y1 - $y3 ) * ( $x3 - $x4 ) ) / $den;
	my $u = ( ( $x1 - $x3 ) * ( $y1 - $y2 ) - ( $y1 - $y3 ) * ( $x1 - $x2 ) ) / $den;
	return { x => $x1 + $t * ( $x2 - $x1 ), y => $y1 + $t * ( $y2 - $y1 ), t => $t, u => $u };
}

# Trim or extend a line to its intersection with another line: the endpoint
# nearest the click (x, y) moves to the intersection. The intersection must lie
# on the other line's segment.
sub design_sketch_trim {
	my ($sketch, $id, $other_id, %a) = @_;
	$sketch = design_sketch_normalise($sketch);
	my $by = _sketch_by_id($sketch);
	my $l1 = _sketch_line_ref( $by, _sketch_id($id) );
	my $l2 = _sketch_line_ref( $by, _sketch_id($other_id) );
	return { ok => 0, reason => 'trim needs two lines', sketch => $sketch } unless $l1 && $l2;
	my $hit = _sketch_line_intersection( $l1, $l2 );
	return { ok => 0, reason => 'the lines do not meet', sketch => $sketch } unless $hit;
	return { ok => 0, reason => 'the intersection is not on the other line', sketch => $sketch }
		if $hit->{'u'} < -1e-9 || $hit->{'u'} > 1 + 1e-9;
	my $x = _sketch_num( $a{'x'} );
	$x = $l1->{'to'}->{'x'} unless defined $x;
	my $y = _sketch_num( $a{'y'} );
	$y = $l1->{'to'}->{'y'} unless defined $y;
	my $df = ( $x - $l1->{'from'}->{'x'} ) ** 2 + ( $y - $l1->{'from'}->{'y'} ) ** 2;
	my $dt = ( $x - $l1->{'to'}->{'x'} ) ** 2 + ( $y - $l1->{'to'}->{'y'} ) ** 2;
	my $end = $df <= $dt ? 'from' : 'to';
	$l1->{$end} = { x => $hit->{'x'}, y => $hit->{'y'} };
	my $res = design_sketch_solve($sketch);
	return { ok => $res->{'ok'}, sketch => $res->{'ok'} ? $res->{'sketch'} : $sketch, solver => _sketch_summary($res), reason => $res->{'reason'} || '', endpoint => $end };
}

sub design_sketch_extend {
	my ($sketch, $id, $other_id, %a) = @_;
	return design_sketch_trim( $sketch, $id, $other_id, %a );
}

# Snap a point to the nearest entity feature within the radius (endpoint, mid,
# intersection), otherwise to the nearest grid point. All in millimetres.
sub design_sketch_snap {
	my ($sketch, $x, $y, %opt) = @_;
	$sketch = design_sketch_normalise($sketch);
	my $x0 = _sketch_num($x) // 0;
	my $y0 = _sketch_num($y) // 0;
	my $radius = _sketch_num( $opt{'radius'} );
	$radius = 12 unless defined $radius && $radius > 0;
	my $grid = _sketch_num( $opt{'grid'} );
	$grid = 10 unless defined $grid && $grid >= 0;
	my @cand;
	my $add = sub {
		my ( $kind, $cx, $cy ) = @_;
		my $d = sqrt( ( $cx - $x0 ) ** 2 + ( $cy - $y0 ) ** 2 );
		push @cand, { kind => $kind, x => $cx, y => $cy, distance => $d };
	};
	foreach my $e ( @{ $sketch->{'geometry'} } ) {
		my $t = $e->{'type'} // '';
		if ( $t eq 'point' ) { $add->( 'endpoint', $e->{'x'}, $e->{'y'} ); }
		elsif ( $t eq 'line' ) {
			$add->( 'endpoint', $e->{'from'}->{'x'}, $e->{'from'}->{'y'} );
			$add->( 'endpoint', $e->{'to'}->{'x'}, $e->{'to'}->{'y'} );
			$add->( 'mid', ( $e->{'from'}->{'x'} + $e->{'to'}->{'x'} ) / 2, ( $e->{'from'}->{'y'} + $e->{'to'}->{'y'} ) / 2 );
		}
		elsif ( $t eq 'circle' || $t eq 'arc' ) { $add->( 'endpoint', $e->{'centre'}->{'x'}, $e->{'centre'}->{'y'} ); }
		elsif ( $t eq 'polyline' ) {
			foreach my $p ( @{ $e->{'points'} } ) { $add->( 'endpoint', $p->{'x'}, $p->{'y'} ); }
		}
	}
	my @lines = _sketch_lines($sketch);
	for my $i ( 0 .. $#lines ) {
		for my $j ( $i + 1 .. $#lines ) {
			my $hit = _sketch_line_intersection( $lines[$i], $lines[$j] );
			next unless $hit;
			next if $hit->{'t'} < -1e-9 || $hit->{'t'} > 1 + 1e-9 || $hit->{'u'} < -1e-9 || $hit->{'u'} > 1 + 1e-9;
			$add->( 'intersection', $hit->{'x'}, $hit->{'y'} );
		}
	}
	my @ranked = sort {
		( $a->{'kind'} eq 'grid' ? 1 : 0 ) <=> ( $b->{'kind'} eq 'grid' ? 1 : 0 )
			|| $a->{'distance'} <=> $b->{'distance'}
	} @cand;
	foreach my $c ( @ranked ) {
		next if $c->{'kind'} eq 'grid';
		if ( $c->{'distance'} <= $radius ) {
			$c->{'distance'} = 0 + sprintf( '%.4g', $c->{'distance'} );
			return { ok => 1, snap => $c };
		}
	}
	if ( $grid > 0 ) {
		my $gx = floor( $x0 / $grid + 0.5 ) * $grid;
		my $gy = floor( $y0 / $grid + 0.5 ) * $grid;
		my $d = sqrt( ( $gx - $x0 ) ** 2 + ( $gy - $y0 ) ** 2 );
		return { ok => 1, snap => { kind => 'grid', x => $gx, y => $gy, distance => 0 + sprintf( '%.4g', $d ) } };
	}
	return { ok => 1, snap => { kind => 'free', x => $x0, y => $y0, distance => 0 } };
}

# Format a number without trailing zeros.
sub _sketch_fmt {
	my ($v) = @_;
	my $s = sprintf( '%.3f', $v );
	$s =~ s/0+$//;
	$s =~ s/\.$//;
	$s = '' if $s eq '-0';
	return $s eq '' ? '0' : $s;
}

# Millimetres per display unit.
sub design_sketch_unit_mm {
	my ($unit) = @_;
	$unit = lc( defined $unit ? "$unit" : 'cm' );
	return 1 if $unit eq 'mm';
	return 25.4 if $unit eq 'in';
	return 10;
}

# Dimension annotations for the sketch in the design's display unit: one per
# distance/radius/angle constraint, with the value in millimetres and the text
# a person reads (for example "5 cm" or "45°").
sub design_sketch_dimensions {
	my ($sketch, $unit) = @_;
	$sketch = design_sketch_normalise($sketch);
	$unit = lc( defined $unit && !ref $unit && $unit =~ /\A(?:mm|cm|in)\z/ ? $unit : 'cm' );
	my $per = design_sketch_unit_mm($unit);
	my @out;
	foreach my $c ( @{ $sketch->{'constraints'} } ) {
		my $type = $c->{'type'} // '';
		my $id = $c->{'id'} // '';
		if ( $type eq 'distance' || $type eq 'radius' ) {
			next unless defined $c->{'value'};
			my $mm = $c->{'value'};
			my $val = $mm / $per;
			push @out, {
				id => $id, kind => $type, refs => $c->{'refs'} || [],
				value_mm => 0 + sprintf( '%.6g', $mm ),
				value => 0 + sprintf( '%.6g', $val ),
				unit => $unit,
				text => _sketch_fmt($val) . ' ' . $unit,
			};
		}
		elsif ( $type eq 'angle' ) {
			next unless defined $c->{'value'};
			my $deg = $c->{'value'};
			push @out, {
				id => $id, kind => $type, refs => $c->{'refs'} || [],
				value_mm => 0 + sprintf( '%.6g', $deg * 3.14159265358979323846 / 180 ),
				value => 0 + sprintf( '%.6g', $deg ),
				unit => 'deg',
				text => _sketch_fmt($deg) . '°',
			};
		}
	}
	return \@out;
}

# The single dispatcher the Design page posts to (/manager/design/sketch).
# op: tools | normalise | solve | add | constrain | snap | dimensions | delete |
# move | trim | extend. Answers JSON-ready: { ok, sketch, solver, dimensions,
# reason, ... }.
sub design_sketch_handle {
	my ($req) = @_;
	$req = {} unless ref $req eq 'HASH';
	my $op = lc( defined $req->{'op'} ? "$req->{'op'}" : 'solve' );
	my $sketch = ref $req->{'sketch'} eq 'HASH' ? $req->{'sketch'} : {};
	my $unit = $req->{'unit'};
	my $finish = sub {
		my ($res) = @_;
		$res->{'solver'} ||= {};
		my $s = ref $res->{'sketch'} eq 'HASH' ? $res->{'sketch'} : design_sketch_normalise($sketch);
		$res->{'sketch'} = $s;
		$res->{'dimensions'} = design_sketch_dimensions( $s, $unit );
		$res->{'reason'} = '' unless defined $res->{'reason'};
		return $res;
	};
	if ( $op eq 'tools' ) {
		return { ok => 1, %{ design_sketch_tools() } };
	}
	if ( $op eq 'normalise' ) {
		return $finish->( { ok => 1, sketch => design_sketch_normalise($sketch) } );
	}
	if ( $op eq 'snap' ) {
		return design_sketch_snap( $sketch, $req->{'x'}, $req->{'y'}, radius => $req->{'radius'}, grid => $req->{'grid'} );
	}
	if ( $op eq 'dimensions' ) {
		return { ok => 1, dimensions => design_sketch_dimensions( $sketch, $unit ), unit => ( defined $unit ? "$unit" : 'cm' ) };
	}
	if ( $op eq 'constrain' ) {
		return $finish->( design_sketch_constrain( $sketch, $req->{'constraint'} ) );
	}
	if ( $op eq 'delete' ) {
		return $finish->( design_sketch_delete( $sketch, $req->{'id'} ) );
	}
	if ( $op eq 'move' ) {
		return $finish->( design_sketch_move( $sketch, $req->{'id'}, dx => $req->{'dx'}, dy => $req->{'dy'} ) );
	}
	if ( $op eq 'trim' || $op eq 'extend' ) {
		return $finish->( design_sketch_trim( $sketch, $req->{'id'}, $req->{'other'}, x => $req->{'x'}, y => $req->{'y'} ) );
	}
	if ( $op eq 'solve' ) {
		return $finish->( design_sketch_solve($sketch) );
	}
	if ( $op eq 'add' ) {
		my %args = %{$req};
		my $r = design_sketch_add( $sketch, $req->{'tool'} // 'line', %args );
		return $finish->($r) unless $r->{'ok'};
		my $solved = design_sketch_solve( $r->{'sketch'} );
		$r->{'sketch'} = $solved->{'sketch'};
		$r->{'solver'} = _sketch_summary($solved);
		$r->{'ok'} = $solved->{'ok'};
		$r->{'reason'} = $solved->{'reason'} || '';
		return $finish->($r);
	}
	return { ok => 0, error => 'unknown sketch op', reason => "unknown sketch op '$op'", sketch => design_sketch_normalise($sketch) };
}

1;
