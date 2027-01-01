#!/usr/bin/env perl
package subs;

# Design slice 4: 2.5D solids from the sketch. Closed sketch loops (line
# chains, closed polylines, circles) extrude into prisms; features apply
# Boolean add/cut against the previous solid with a deterministic BSP CSG; the
# mesh exports to binary STL, OBJ and GLB and each export round-trips through
# its own parser. Geometry is stored in millimetres (the Design document's SI
# length), the viewport converts for display; formulas live here, not in JS.
# Loaded on demand by lib/JawnOS/Domain/Loader.pm.
use strict;
use warnings;
use utf8;
use POSIX qw(floor ceil);
use Digest::SHA qw(sha256_hex);
use JSON::PP ();
use Storable ();

my $EPS = 1e-6;
my $CIRCLE_SEGMENTS = 24;

sub _g_num {
	my ($v) = @_;
	return undef if !defined $v || ref $v;
	return 0 + $v if $v =~ /\A[-+]?(?:\d+\.?\d*|\.\d+)(?:[eE][-+]?\d+)?\z/;
	return undef;
}

sub _g_sketch_geometry {
	my ($doc) = @_;
	return [] unless ref $doc eq 'HASH';
	if (ref $doc->{'layers'} eq 'ARRAY') {
		my @geom;
		foreach my $layer (@{ $doc->{'layers'} }) {
			next unless ref $layer eq 'HASH' && ($layer->{'kind'} // '') eq 'sketch';
			next unless ref $layer->{'geometry'} eq 'ARRAY';
			push @geom, grep { ref $_ eq 'HASH' } @{ $layer->{'geometry'} };
		}
		return \@geom if @geom;
	}
	return ref $doc->{'geometry'} eq 'ARRAY' ? $doc->{'geometry'} : [];
}

sub _g_round_key {
	my ($x, $y) = @_;
	return sprintf('%.4f,%.4f', $x, $y);
}

sub _g_area2 {
	my ($pts) = @_;
	my $a = 0;
	for my $i (0 .. $#{$pts}) {
		my $p = $pts->[$i];
		my $q = $pts->[($i + 1) % scalar @{$pts}];
		$a += $p->[0] * $q->[1] - $q->[0] * $p->[1];
	}
	return $a;
}

# The closed loops a sketch holds: lines chained end to end, closed polylines,
# and circles approximated by a regular polygon. Every loop is returned CCW
# with its points in mm and the entity ids it came from.
sub design_geometry_loops {
	my ($doc, %opt) = @_;
	my $geom = _g_sketch_geometry($doc);
	my @loops;
	my @segments;
	my $seg_index = 0;
	foreach my $e (@{$geom}) {
		my $type = lc($e->{'type'} // '');
		my $id = defined $e->{'id'} ? "$e->{'id'}" : 'e' . $seg_index;
		if ($type eq 'circle') {
			my $c = ref $e->{'centre'} eq 'HASH' ? $e->{'centre'} : {};
			my $cx = _g_num($c->{'x'});
			my $cy = _g_num($c->{'y'});
			my $r = _g_num($e->{'radius'});
			next unless defined $cx && defined $cy && defined $r && $r > 0;
			my @pts;
			for my $i (0 .. $CIRCLE_SEGMENTS - 1) {
				my $a = 2 * 3.141592653589793 * $i / $CIRCLE_SEGMENTS;
				push @pts, [ $cx + $r * cos($a), $cy + $r * sin($a) ];
			}
			push @loops, { id => 'loop' . (scalar(@loops) + 1), points => \@pts, source_ids => [ $id ], closed => 1 };
			next;
		}
		if ($type eq 'polyline') {
			next unless ref $e->{'points'} eq 'ARRAY' && scalar @{ $e->{'points'} } >= 3;
			my @pts;
			foreach my $p (@{ $e->{'points'} }) {
				next unless ref $p eq 'HASH';
				my $x = _g_num($p->{'x'});
				my $y = _g_num($p->{'y'});
				next unless defined $x && defined $y;
				push @pts, [ $x, $y ];
			}
			next unless scalar @pts >= 3;
			my $first = $pts[0];
			my $last = $pts[-1];
			if (abs($first->[0] - $last->[0]) < 1e-6 && abs($first->[1] - $last->[1]) < 1e-6) {
				pop @pts;
			}
			elsif (!$e->{'closed'}) {
				next;
			}
			next unless scalar @pts >= 3;
			push @loops, { id => 'loop' . (scalar(@loops) + 1), points => \@pts, source_ids => [ $id ], closed => 1 };
			next;
		}
		if ($type eq 'line') {
			my $from = ref $e->{'from'} eq 'HASH' ? $e->{'from'} : {};
			my $to = ref $e->{'to'} eq 'HASH' ? $e->{'to'} : {};
			my ($fx, $fy) = (_g_num($from->{'x'}), _g_num($from->{'y'}));
			my ($tx, $ty) = (_g_num($to->{'x'}), _g_num($to->{'y'}));
			next unless defined $fx && defined $fy && defined $tx && defined $ty;
			push @segments, { id => $id, a => [ $fx, $fy ], b => [ $tx, $ty ], seg => $seg_index++ };
		}
	}
	# Chain the line segments into closed loops: walk from an unused segment,
	# always taking the next unused segment sharing the current end point.
	while (@segments) {
		my $start = shift @segments;
		my @pts = ( [ @{ $start->{'a'} } ], [ @{ $start->{'b'} } ] );
		my @ids = ($start->{'id'});
		my $start_key = _g_round_key(@{ $start->{'a'} });
		my $cur = $start->{'b'};
		my $guard = 0;
		while ($guard++ < 10000) {
			my $cur_key = _g_round_key(@{$cur});
			last if $cur_key eq $start_key;
			my $found;
			for my $i (0 .. $#segments) {
				my $s = $segments[$i];
				my $ak = _g_round_key(@{ $s->{'a'} });
				my $bk = _g_round_key(@{ $s->{'b'} });
				if ($ak eq $cur_key) {
					splice @segments, $i, 1;
					$found = { next => $s->{'b'}, id => $s->{'id'} };
					last;
				}
				if ($bk eq $cur_key) {
					splice @segments, $i, 1;
					$found = { next => $s->{'a'}, id => $s->{'id'} };
					last;
				}
			}
			last unless $found;
			$cur = $found->{'next'};
			push @pts, [ @{$cur} ];
			push @ids, $found->{'id'};
		}
		next unless $cur && _g_round_key(@{$cur}) eq $start_key && scalar @pts >= 4;
		pop @pts; # closing point repeats the start
		push @loops, { id => 'loop' . (scalar(@loops) + 1), points => \@pts, source_ids => \@ids, closed => 1 };
	}
	foreach my $loop (@loops) {
		$loop->{'area_mm2'} = abs(_g_area2($loop->{'points'})) / 2;
		$loop->{'points'} = [ reverse @{ $loop->{'points'} } ] if _g_area2($loop->{'points'}) < 0;
	}
	return { ok => 1, loops => \@loops };
}

# Ear-clipping triangulation of a simple polygon (points [x,y], CCW after
# orientation correction). Returns index triples into the original point order.
sub _g_point_in_tri {
	my ($p, $a, $b, $c) = @_;
	my $d1 = ($p->[0] - $b->[0]) * ($a->[1] - $b->[1]) - ($a->[0] - $b->[0]) * ($p->[1] - $b->[1]);
	my $d2 = ($p->[0] - $c->[0]) * ($b->[1] - $c->[1]) - ($b->[0] - $c->[0]) * ($p->[1] - $c->[1]);
	my $d3 = ($p->[0] - $a->[0]) * ($c->[1] - $a->[1]) - ($c->[0] - $a->[0]) * ($p->[1] - $a->[1]);
	my $has_neg = ($d1 < -$EPS) || ($d2 < -$EPS) || ($d3 < -$EPS);
	my $has_pos = ($d1 > $EPS) || ($d2 > $EPS) || ($d3 > $EPS);
	return !($has_neg && $has_pos);
}

sub _g_triangulate {
	my ($points) = @_;
	my @p = map { [ $_->[0] + 0, $_->[1] + 0 ] } @{$points};
	my @idx;
	if (_g_area2(\@p) < 0) { @idx = reverse 0 .. $#p; }
	else { @idx = 0 .. $#p; }
	my @tris;
	my $guard = 0;
	while (scalar(@idx) > 3 && $guard++ < 10000) {
		my $clipped = 0;
		for my $i (0 .. $#idx) {
			my $ia = $idx[($i - 1) % scalar @idx];
			my $ib = $idx[$i];
			my $ic = $idx[($i + 1) % scalar @idx];
			my ($a, $b, $c) = ($p[$ia], $p[$ib], $p[$ic]);
			my $cross = ($b->[0] - $a->[0]) * ($c->[1] - $b->[1]) - ($b->[1] - $a->[1]) * ($c->[0] - $b->[0]);
			next if $cross <= $EPS;
			my $inside = 0;
			foreach my $j (@idx) {
				next if $j == $ia || $j == $ib || $j == $ic;
				if (_g_point_in_tri($p[$j], $a, $b, $c)) { $inside = 1; last; }
			}
			next if $inside;
			push @tris, [ $ia, $ib, $ic ];
			splice @idx, $i, 1;
			$clipped = 1;
			last;
		}
		return { ok => 0, error => 'not_simple', message => 'the loop is self-intersecting or degenerate' } unless $clipped;
	}
	push @tris, [ @idx ] if scalar @idx == 3;
	return { ok => 1, triangles => \@tris };
}

# A prism solid: the loop's polygon extruded from z to z + height (mm). The
# result is a list of convex polygons (each an array of [x,y,z]) with outward
# winding, ready for the CSG.
sub _g_prism_polygons {
	my ($loop, $height, $z0) = @_;
	$z0 = 0 unless defined $z0;
	my $pts = $loop->{'points'};
	my $tri = _g_triangulate($pts);
	return { ok => 0, error => $tri->{'error'}, message => $tri->{'message'} } unless $tri->{'ok'};
	my $n = scalar @{$pts};
	my $z1 = $z0 + $height;
	my @polys;
	foreach my $t (@{ $tri->{'triangles'} }) {
		my ($a, $b, $c) = @{$t};
		push @polys, [ [ $pts->[$a][0], $pts->[$a][1], $z0 ], [ $pts->[$c][0], $pts->[$c][1], $z0 ], [ $pts->[$b][0], $pts->[$b][1], $z0 ] ];
		push @polys, [ [ $pts->[$a][0], $pts->[$a][1], $z1 ], [ $pts->[$b][0], $pts->[$b][1], $z1 ], [ $pts->[$c][0], $pts->[$c][1], $z1 ] ];
	}
	for my $i (0 .. $n - 1) {
		my $p = $pts->[$i];
		my $q = $pts->[($i + 1) % $n];
		push @polys, [ [ $p->[0], $p->[1], $z0 ], [ $q->[0], $q->[1], $z0 ], [ $q->[0], $q->[1], $z1 ], [ $p->[0], $p->[1], $z1 ] ];
	}
	return { ok => 1, polygons => \@polys };
}

1;

# ---- deterministic BSP CSG (the classic csg.js algorithm) -----------------
# Polygons carry outward winding; the BSP tree clips polygon soups against
# each other so union, subtract and intersect are exact for closed prisms and
# independent of hash order.

sub _g_vsub { my ($a, $b) = @_; return [ $a->[0] - $b->[0], $a->[1] - $b->[1], $a->[2] - $b->[2] ]; }
sub _g_vdot { my ($a, $b) = @_; return $a->[0] * $b->[0] + $a->[1] * $b->[1] + $a->[2] * $b->[2]; }
sub _g_vcross {
	my ($a, $b) = @_;
	return [
		$a->[1] * $b->[2] - $a->[2] * $b->[1],
		$a->[2] * $b->[0] - $a->[0] * $b->[2],
		$a->[0] * $b->[1] - $a->[1] * $b->[0],
	];
}
sub _g_vlerp {
	my ($a, $b, $t) = @_;
	return [ $a->[0] + ($b->[0] - $a->[0]) * $t, $a->[1] + ($b->[1] - $a->[1]) * $t, $a->[2] + ($b->[2] - $a->[2]) * $t ];
}

sub _g_poly_normal {
	my ($poly) = @_;
	my ($nx, $ny, $nz) = (0, 0, 0);
	my $n = scalar @{$poly};
	for my $i (0 .. $n - 1) {
		my $p = $poly->[$i];
		my $q = $poly->[($i + 1) % $n];
		$nx += ($p->[1] - $q->[1]) * ($p->[2] + $q->[2]);
		$ny += ($p->[2] - $q->[2]) * ($p->[0] + $q->[0]);
		$nz += ($p->[0] - $q->[0]) * ($p->[1] + $q->[1]);
	}
	my $len = sqrt($nx * $nx + $ny * $ny + $nz * $nz);
	return [ 0, 0, 0 ] if $len < 1e-12;
	return [ $nx / $len, $ny / $len, $nz / $len ];
}

sub _g_plane_from_poly {
	my ($poly) = @_;
	my $n = _g_poly_normal($poly);
	return { n => $n, w => _g_vdot($n, $poly->[0]) };
}

sub _g_plane_flip {
	my ($plane) = @_;
	return { n => [ -$plane->{'n'}[0], -$plane->{'n'}[1], -$plane->{'n'}[2] ], w => -$plane->{'w'} };
}

sub _g_poly_flip {
	my ($poly) = @_;
	return [ reverse @{$poly} ];
}

# Split $poly by $plane. Coplanar polygons land in the coplanar list matching
# their facing; spanning polygons are cut and each half keeps >= 3 points.
sub _g_split_polygon {
	my ($plane, $poly, $cf, $cb, $front, $back) = @_;
	my $COPLANAR = 0;
	my $FRONT = 1;
	my $BACK = 2;
	my $SPANNING = 3;
	my $n = $plane->{'n'};
	my $w = $plane->{'w'};
	my $poly_type = 0;
	my @types;
	foreach my $v (@{$poly}) {
		my $t = _g_vdot($n, $v) - $w;
		my $type = ($t < -$EPS) ? $BACK : ($t > $EPS) ? $FRONT : $COPLANAR;
		$poly_type |= $type;
		push @types, $type;
	}
	if ($poly_type == $COPLANAR) {
		my $pnorm = _g_poly_normal($poly);
		if (_g_vdot($n, $pnorm) > 0) { push @{$cf}, $poly; }
		else { push @{$cb}, $poly; }
		return;
	}
	if ($poly_type == $FRONT) { push @{$front}, $poly; return; }
	if ($poly_type == $BACK) { push @{$back}, $poly; return; }
	my (@f, @b);
	my $count = scalar @{$poly};
	for my $i (0 .. $count - 1) {
		my $j = ($i + 1) % $count;
		my ($ti, $tj) = ($types[$i], $types[$j]);
		my $vi = $poly->[$i];
		my $vj = $poly->[$j];
		if ($ti != $BACK) { push @f, $vi; }
		if ($ti != $FRONT) { push @b, $vi; }
		if (($ti | $tj) == $SPANNING) {
			my $denom = _g_vdot($n, _g_vsub($vj, $vi));
			my $t = abs($denom) < 1e-12 ? 0 : ($w - _g_vdot($n, $vi)) / $denom;
			my $v = _g_vlerp($vi, $vj, $t);
			push @f, $v;
			push @b, $v;
		}
	}
	push @{$front}, \@f if scalar(@f) >= 3;
	push @{$back}, \@b if scalar(@b) >= 3;
}

sub _g_node_new {
	my ($polys) = @_;
	my $node = { plane => undef, front => undef, back => undef, polygons => [] };
	_g_node_build($node, $polys) if ref $polys eq 'ARRAY' && scalar(@{$polys});
	return $node;
}

sub _g_node_build {
	my ($node, $polys) = @_;
	return unless ref $polys eq 'ARRAY' && scalar(@{$polys});
	$node->{'plane'} = _g_plane_from_poly($polys->[0]) unless $node->{'plane'};
	my (@front, @back);
	foreach my $p (@{$polys}) {
		_g_split_polygon($node->{'plane'}, $p, $node->{'polygons'}, $node->{'polygons'}, \@front, \@back);
	}
	if (@front) {
		$node->{'front'} ||= _g_node_new();
		_g_node_build($node->{'front'}, \@front);
	}
	if (@back) {
		$node->{'back'} ||= _g_node_new();
		_g_node_build($node->{'back'}, \@back);
	}
}

sub _g_node_clip_polygons {
	my ($node, $polys) = @_;
	return [] unless ref $polys eq 'ARRAY' && scalar(@{$polys});
	my (@front, @back);
	foreach my $p (@{$polys}) {
		_g_split_polygon($node->{'plane'}, $p, \@front, \@back, \@front, \@back);
	}
	if ($node->{'front'}) {
		@front = @{ _g_node_clip_polygons($node->{'front'}, \@front) };
	}
	if ($node->{'back'}) {
		@back = @{ _g_node_clip_polygons($node->{'back'}, \@back) };
	}
	else {
		@back = ();
	}
	return [ @front, @back ];
}

sub _g_node_clip_to {
	my ($node, $bsp) = @_;
	$node->{'polygons'} = _g_node_clip_polygons($bsp, $node->{'polygons'});
	_g_node_clip_to($node->{'front'}, $bsp) if $node->{'front'};
	_g_node_clip_to($node->{'back'}, $bsp) if $node->{'back'};
}

sub _g_node_invert {
	my ($node) = @_;
	$node->{'polygons'} = [ map { _g_poly_flip($_) } @{ $node->{'polygons'} } ];
	$node->{'plane'} = _g_plane_flip($node->{'plane'}) if $node->{'plane'};
	_g_node_invert($node->{'front'}) if $node->{'front'};
	_g_node_invert($node->{'back'}) if $node->{'back'};
	my $tmp = $node->{'front'};
	$node->{'front'} = $node->{'back'};
	$node->{'back'} = $tmp;
}

sub _g_node_all_polygons {
	my ($node) = @_;
	my @out = @{ $node->{'polygons'} || [] };
	push @out, @{ _g_node_all_polygons($node->{'front'}) } if $node->{'front'};
	push @out, @{ _g_node_all_polygons($node->{'back'}) } if $node->{'back'};
	return \@out;
}

sub _g_csg_union {
	my ($pa, $pb) = @_;
	my $a = _g_node_new($pa);
	my $b = _g_node_new($pb);
	_g_node_clip_to($a, $b);
	_g_node_clip_to($b, $a);
	_g_node_invert($b);
	_g_node_clip_to($b, $a);
	_g_node_invert($b);
	_g_node_build($a, _g_node_all_polygons($b));
	return _g_node_all_polygons($a);
}

sub _g_csg_subtract {
	my ($pa, $pb) = @_;
	my $a = _g_node_new($pa);
	my $b = _g_node_new($pb);
	_g_node_invert($a);
	_g_node_clip_to($a, $b);
	_g_node_clip_to($b, $a);
	_g_node_invert($b);
	_g_node_clip_to($b, $a);
	_g_node_invert($b);
	_g_node_build($a, _g_node_all_polygons($b));
	_g_node_invert($a);
	return _g_node_all_polygons($a);
}

sub _g_csg_intersect {
	my ($pa, $pb) = @_;
	my $a = _g_node_new($pa);
	my $b = _g_node_new($pb);
	_g_node_clip_to($a, $b);
	_g_node_clip_to($b, $a);
	_g_node_invert($b);
	_g_node_clip_to($b, $a);
	_g_node_invert($b);
	_g_node_build($a, _g_node_all_polygons($b));
	return _g_node_all_polygons($a);
}

# ---- the solid from the document's features -------------------------------
# doc.features: [{ id, kind:'extrude', loop | entities, height (mm), op:'add'|'cut', z }]
# Each feature is applied in document order: add is a CSG union with the solid
# so far, cut is a CSG subtract. The final mesh is indexed triangles with
# outward winding, a volume in mm3 and its bounds.

sub _g_mesh_from_polygons {
	my ($solids, $features) = @_;
	my (@vertices, %seen, @triangles);
	my @smin = (1e300, 1e300, 1e300);
	my @smax = (-1e300, -1e300, -1e300);
	my $volume6 = 0;
	my $vid = sub {
		my ($v) = @_;
		my $key = sprintf('%.5f,%.5f,%.5f', $v->[0], $v->[1], $v->[2]);
		return $seen{$key} if exists $seen{$key};
		my $idx = scalar @vertices;
		$seen{$key} = $idx;
		push @vertices, [ $v->[0] + 0, $v->[1] + 0, $v->[2] + 0 ];
		for my $k (0 .. 2) {
			$smin[$k] = $v->[$k] if $v->[$k] < $smin[$k];
			$smax[$k] = $v->[$k] if $v->[$k] > $smax[$k];
		}
		return $idx;
	};
	foreach my $poly (@{$solids}) {
		next unless ref $poly eq 'ARRAY';
		my $pn = scalar @{$poly};
		next unless $pn >= 3;
		my @tris;
		for my $i (1 .. $pn - 2) {
			push @tris, [ $poly->[0], $poly->[$i], $poly->[$i + 1] ];
		}
		foreach my $t (@tris) {
			my ($va, $vb, $vc) = ( $t->[0], $t->[1], $t->[2] );
			my $ia = $vid->($va);
			my $ib = $vid->($vb);
			my $ic = $vid->($vc);
			push @triangles, [ $ia, $ib, $ic ];
			$volume6 += _g_vdot($va, _g_vcross($vb, $vc));
		}
	}
	my $empty = scalar(@triangles) == 0;
	if ($empty) { @smin = (0, 0, 0); @smax = (0, 0, 0); }
	return {
		ok => 1,
		mesh => {
			units => 'mm',
			vertices => \@vertices,
			triangles => \@triangles,
			vertex_count => scalar @vertices,
			triangle_count => scalar @triangles,
			volume_mm3 => $volume6 / 6,
			bounds => { min => \@smin, max => \@smax },
			features => $features,
		},
	};
}

sub design_geometry_mesh {
	my ($doc, %opt) = @_;
	my $features = ref $opt{'features'} eq 'ARRAY' ? $opt{'features'}
		: (ref $doc eq 'HASH' && ref $doc->{'features'} eq 'ARRAY' ? $doc->{'features'} : []);
	my $loops_res = design_geometry_loops($doc);
	my @loops = @{ $loops_res->{'loops'} };
	my $solid;
	my @rows;
	my $fi = 0;
	foreach my $f (@{$features}) {
		$fi++;
		next unless ref $f eq 'HASH';
		my $fid = defined $f->{'id'} && !ref $f->{'id'} && length "$f->{'id'}" ? "$f->{'id'}" : "feature$fi";
		my $kind = lc($f->{'kind'} // 'extrude');
		return { ok => 0, error => 'unsupported_feature', message => "feature '$fid' has unsupported kind '$kind'" } unless $kind eq 'extrude';
		my $op = lc($f->{'op'} // 'add');
		$op = 'add' unless $op eq 'add' || $op eq 'cut';
		my $height = _g_num(defined $f->{'height'} ? $f->{'height'} : $f->{'height_mm'});
		return { ok => 0, error => 'bad_height', message => "feature '$fid' needs a positive height in mm" } unless defined $height && $height > 0;
		my $z = _g_num($f->{'z'});
		$z = 0 unless defined $z;
		my $loop;
		if (defined $f->{'loop'} && !ref $f->{'loop'} && length "$f->{'loop'}") {
			my $want = "$f->{'loop'}";
			if ($want =~ /\A\d+\z/) {
				$loop = $loops[$want - 1];
			}
			else {
				foreach my $l (@loops) { $loop = $l if ($l->{'id'} // '') eq $want; }
			}
		}
		elsif (ref $f->{'entities'} eq 'ARRAY' && scalar(@{ $f->{'entities'} })) {
			my %want;
			foreach my $sid (@{ $f->{'entities'} }) { $want{"$sid"} = 1; }
			foreach my $l (@loops) {
				my $hit = 0;
				foreach my $sid (@{ $l->{'source_ids'} || [] }) { $hit = 1 if $want{$sid}; }
				if ($hit) { $loop = $l; last; }
			}
		}
		elsif (scalar(@loops) == 1) {
			$loop = $loops[0];
		}
		return { ok => 0, error => 'unknown_loop', message => "feature '$fid' does not name a closed loop" } unless $loop;
		my $prism = _g_prism_polygons($loop, $height, $z);
		return $prism unless $prism->{'ok'};
		if ($op eq 'cut') {
			return { ok => 0, error => 'cut_without_solid', message => "feature '$fid' cuts before any solid exists" } unless ref $solid eq 'ARRAY';
			$solid = _g_csg_subtract($solid, $prism->{'polygons'});
		}
		else {
			$solid = ref $solid eq 'ARRAY' ? _g_csg_union($solid, $prism->{'polygons'}) : $prism->{'polygons'};
		}
		push @rows, { id => $fid, kind => 'extrude', op => $op, loop => $loop->{'id'}, height => $height, z => $z, polygons_after => scalar @{$solid} };
	}
	my $built = _g_mesh_from_polygons($solid || [], \@rows);
	my @loop_rows;
	foreach my $l (@loops) {
		push @loop_rows, { id => $l->{'id'}, points => $l->{'points'}, area_mm2 => $l->{'area_mm2'} };
	}
	$built->{'mesh'}{'loops'} = \@loop_rows;
	return $built;
}

1;

# ---- exports: binary STL, OBJ, GLB, and a parser for each -----------------

sub _g_now {
	my $t = eval { &subs::rightNow() };
	return $t if defined $t && !ref $t && $t =~ /\A\d+(?:\.\d+)?\z/;
	return int(time() * 1000);
}

sub design_geometry_export_stl {
	my ($mesh, %opt) = @_;
	my $verts = ref $mesh eq 'HASH' && ref $mesh->{'vertices'} eq 'ARRAY' ? $mesh->{'vertices'} : [];
	my $tris = ref $mesh eq 'HASH' && ref $mesh->{'triangles'} eq 'ARRAY' ? $mesh->{'triangles'} : [];
	my $header = 'JawnOS Design binary STL (mm)';
	$header = substr($header . (' ' x 80), 0, 80);
	my $count = 0;
	my $body = '';
	foreach my $t (@{$tris}) {
		next unless ref $t eq 'ARRAY' && scalar(@{$t}) == 3;
		my $a = $verts->[$t->[0]] || [ 0, 0, 0 ];
		my $b = $verts->[$t->[1]] || [ 0, 0, 0 ];
		my $c = $verts->[$t->[2]] || [ 0, 0, 0 ];
		my $n = _g_poly_normal([ $a, $b, $c ]);
		$body .= pack('f<*', $n->[0], $n->[1], $n->[2], $a->[0], $a->[1], $a->[2], $b->[0], $b->[1], $b->[2], $c->[0], $c->[1], $c->[2]);
		$body .= pack('v', 0);
		$count++;
	}
	my $data = $header . pack('V', $count) . $body;
	return { ok => 1, format => 'stl', data => $data, triangle_count => $count, byte_length => length $data };
}

sub design_geometry_export_obj {
	my ($mesh, %opt) = @_;
	my $verts = ref $mesh eq 'HASH' && ref $mesh->{'vertices'} eq 'ARRAY' ? $mesh->{'vertices'} : [];
	my $tris = ref $mesh eq 'HASH' && ref $mesh->{'triangles'} eq 'ARRAY' ? $mesh->{'triangles'} : [];
	my @lines = ('# JawnOS Design OBJ (mm)', 'o design');
	foreach my $v (@{$verts}) {
		push @lines, sprintf('v %.6f %.6f %.6f', $v->[0], $v->[1], $v->[2]);
	}
	foreach my $t (@{$tris}) {
		next unless ref $t eq 'ARRAY' && scalar(@{$t}) == 3;
		push @lines, sprintf('f %d %d %d', $t->[0] + 1, $t->[1] + 1, $t->[2] + 1);
	}
	my $text = join("\n", @lines) . "\n";
	return { ok => 1, format => 'obj', data => $text, triangle_count => scalar @{$tris}, vertex_count => scalar @{$verts}, byte_length => length $text };
}

sub design_geometry_export_glb {
	my ($mesh, %opt) = @_;
	require JSON::PP;
	my $verts = ref $mesh eq 'HASH' && ref $mesh->{'vertices'} eq 'ARRAY' ? $mesh->{'vertices'} : [];
	my $tris = ref $mesh eq 'HASH' && ref $mesh->{'triangles'} eq 'ARRAY' ? $mesh->{'triangles'} : [];
	my $bounds = ref $mesh eq 'HASH' && ref $mesh->{'bounds'} eq 'HASH' ? $mesh->{'bounds'} : { min => [ 0, 0, 0 ], max => [ 0, 0, 0 ] };
	my @pos_floats;
	foreach my $v (@{$verts}) { push @pos_floats, $v->[0] + 0, $v->[1] + 0, $v->[2] + 0; }
	my $pos_bin = pack('f<*', @pos_floats);
	my @idx;
	foreach my $t (@{$tris}) { next unless ref $t eq 'ARRAY' && scalar(@{$t}) == 3; push @idx, $t->[0], $t->[1], $t->[2]; }
	my $idx_bin = pack('V*', @idx);
	my $pos_len = length $pos_bin;
	my $idx_len = length $idx_bin;
	my $bin = $pos_bin . $idx_bin;
	my $pad = (4 - (length($bin) % 4)) % 4;
	$bin .= "\0" x $pad;
	my $gltf = {
		asset => { version => '2.0', generator => 'JawnOS Design' },
		scene => 0,
		scenes => [ { nodes => [ 0 ] } ],
		nodes => [ { mesh => 0, name => 'design' } ],
		meshes => [ { primitives => [ { attributes => { POSITION => 0 }, indices => 1, mode => 4 } ] } ],
		buffers => [ { byteLength => length $bin } ],
		bufferViews => [
			{ buffer => 0, byteOffset => 0, byteLength => $pos_len, target => 34962 },
			{ buffer => 0, byteOffset => $pos_len, byteLength => $idx_len, target => 34963 },
		],
		accessors => [
			{ bufferView => 0, componentType => 5126, count => scalar @{$verts}, type => 'VEC3',
			  min => [ @{ $bounds->{'min'} } ], max => [ @{ $bounds->{'max'} } ] },
			{ bufferView => 1, componentType => 5125, count => scalar @idx, type => 'SCALAR' },
		],
	};
	my $json = JSON::PP->new->utf8->canonical->encode($gltf);
	my $jpad = (4 - (length($json) % 4)) % 4;
	$json .= ' ' x $jpad;
	my $total = 12 + 8 + length($json) + 8 + length($bin);
	my $glb = 'glTF' . pack('V V', 2, $total)
		. pack('V V', length($json), 0x4E4F534A) . $json
		. pack('V V', length($bin), 0x004E4942) . $bin;
	return { ok => 1, format => 'glb', data => $glb, triangle_count => scalar(@{$tris}), vertex_count => scalar(@{$verts}), byte_length => length $glb };
}

sub _g_f32 {
	my ($v) = @_;
	return unpack('f<', pack('f<', $v + 0));
}

sub design_geometry_parse_stl {
	my ($data) = @_;
	return { ok => 0, error => 'bad_stl', message => 'not a binary STL' } unless defined $data && !ref $data && length($data) >= 84;
	my $count = unpack('V', substr($data, 80, 4));
	return { ok => 0, error => 'bad_stl', message => 'STL triangle count does not match its length' }
		if length($data) < 84 + 50 * $count;
	my @min = (1e300, 1e300, 1e300);
	my @max = (-1e300, -1e300, -1e300);
	for my $i (0 .. $count - 1) {
		my @f = unpack('f<*', substr($data, 84 + 50 * $i, 48));
		for my $tri (0 .. 2) {
			for my $k (0 .. 2) {
				my $v = $f[3 + $tri * 3 + $k];
				my $axis = $k;
				$min[$axis] = $v if $v < $min[$axis];
				$max[$axis] = $v if $v > $max[$axis];
			}
		}
	}
	@min = (0, 0, 0) if $count == 0;
	@max = (0, 0, 0) if $count == 0;
	return { ok => 1, format => 'stl', triangle_count => $count, vertex_count => $count * 3,
		bounds => { min => [ map { _g_f32($_) } @min ], max => [ map { _g_f32($_) } @max ] } };
}

sub design_geometry_parse_obj {
	my ($text) = @_;
	return { ok => 0, error => 'bad_obj', message => 'no OBJ text' } unless defined $text && !ref $text;
	my @min = (1e300, 1e300, 1e300);
	my @max = (-1e300, -1e300, -1e300);
	my ($vc, $fc) = (0, 0);
	foreach my $line (split /\r?\n/, $text) {
		if ($line =~ /\A\s*v\s+([-+.\deE]+)\s+([-+.\deE]+)\s+([-+.\deE]+)/) {
			$vc++;
			my @v = ($1 + 0, $2 + 0, $3 + 0);
			for my $k (0 .. 2) {
				$min[$k] = $v[$k] if $v[$k] < $min[$k];
				$max[$k] = $v[$k] if $v[$k] > $max[$k];
			}
		}
		elsif ($line =~ /\A\s*f\s+\S+\s+\S+\s+\S+/) { $fc++; }
	}
	return { ok => 0, error => 'bad_obj', message => 'OBJ has no faces' } if $vc == 0;
	return { ok => 1, format => 'obj', vertex_count => $vc, face_count => $fc, triangle_count => $fc,
		bounds => { min => \@min, max => \@max } };
}

sub design_geometry_parse_glb {
	my ($data) = @_;
	require JSON::PP;
	return { ok => 0, error => 'bad_glb', message => 'not a GLB' } unless defined $data && !ref $data && length($data) >= 20;
	return { ok => 0, error => 'bad_glb', message => 'bad GLB magic' } unless substr($data, 0, 4) eq 'glTF';
	my ($version, $total) = unpack('V V', substr($data, 4, 8));
	return { ok => 0, error => 'bad_glb', message => "unsupported GLB version $version" } unless $version == 2;
	my $off = 12;
	my ($json, $bin);
	while ($off + 8 <= length($data)) {
		my ($len, $type) = unpack('V V', substr($data, $off, 8));
		my $chunk = substr($data, $off + 8, $len);
		if ($type == 0x4E4F534A) { $json = $chunk; }
		elsif ($type == 0x004E4942) { $bin = $chunk; }
		$off += 8 + $len;
	}
	return { ok => 0, error => 'bad_glb', message => 'GLB has no JSON chunk' } unless defined $json;
	my $gltf = eval { JSON::PP->new->utf8->decode($json) };
	return { ok => 0, error => 'bad_glb', message => 'GLB JSON does not parse' } unless ref $gltf eq 'HASH';
	my $acc = ref $gltf->{'accessors'} eq 'ARRAY' ? $gltf->{'accessors'} : [];
	my $pos = $acc->[0] || {};
	my $idx = $acc->[1] || {};
	my $vc = $pos->{'count'} || 0;
	my $ic = $idx->{'count'} || 0;
	return { ok => 0, error => 'bad_glb', message => 'GLB binary chunk is short' } if defined $bin && $vc && length($bin) < $vc * 12;
	return {
		ok => 1,
		format => 'glb',
		vertex_count => $vc,
		triangle_count => int($ic / 3),
		bounds => {
			min => (ref $pos->{'min'} eq 'ARRAY' ? [ @{ $pos->{'min'} } ] : [ 0, 0, 0 ]),
			max => (ref $pos->{'max'} eq 'ARRAY' ? [ @{ $pos->{'max'} } ] : [ 0, 0, 0 ]),
		},
	};
}

# Build the mesh, write it in the requested format and record the export on
# the design's exports list (one entry per format, kept current).
sub design_geometry_export {
	my ($doc, $format, %opt) = @_;
	$format = lc(defined $format && !ref $format ? "$format" : 'stl');
	$format = 'stl' unless length $format;
	return { ok => 0, error => 'unknown_format', message => "unknown export format '$format' (stl, obj, glb)" }
		unless $format eq 'stl' || $format eq 'obj' || $format eq 'glb';
	my $built = design_geometry_mesh($doc, %opt);
	return $built unless $built->{'ok'};
	my $mesh = $built->{'mesh'};
	my $out = $format eq 'stl' ? design_geometry_export_stl($mesh)
		: $format eq 'obj' ? design_geometry_export_obj($mesh)
		: design_geometry_export_glb($mesh);
	return $out unless $out->{'ok'};
	my $filename = 'design.' . ($format eq 'stl' ? 'stl' : $format eq 'obj' ? 'obj' : 'glb');
	my $sha = sha256_hex($out->{'data'});
	if (ref $doc eq 'HASH') {
		$doc->{'exports'} = [] unless ref $doc->{'exports'} eq 'ARRAY';
		my $entry = {
			kind => 'solid',
			format => $format,
			filename => $filename,
			bytes => length $out->{'data'},
			sha256 => $sha,
			triangle_count => $mesh->{'triangle_count'},
			volume_mm3 => $mesh->{'volume_mm3'},
			generated_at => _g_now(),
		};
		my @kept = grep { !(ref $_ eq 'HASH' && ($_->{'kind'} // '') eq 'solid' && ($_->{'format'} // '') eq $format) } @{ $doc->{'exports'} };
		push @kept, $entry;
		$doc->{'exports'} = \@kept;
	}
	return {
		ok => 1,
		format => $format,
		filename => $filename,
		data => $out->{'data'},
		sha256 => $sha,
		byte_length => length $out->{'data'},
		triangle_count => $mesh->{'triangle_count'},
		vertex_count => $mesh->{'vertex_count'},
		volume_mm3 => $mesh->{'volume_mm3'},
		bounds => $mesh->{'bounds'},
		document => $doc,
	};
}

# POST /manager/design/geometry: { op, session|document, ... } answers
# JSON-ready. ops: registry, loops, mesh, view, export (format stl|obj|glb).
# The view/mesh op is pure: the same document and feature list always build the
# same mesh bytes. Cache the last computed meshes by a canonical digest of the
# document so a repeat view (Section/Dollhouse toggles, a second client, a
# refresh with no edit) skips the whole CSG build. The cache is bounded, and
# every hit returns a fresh copy so callers can attach their own document.
my %GEOMETRY_MESH_CACHE;
my @GEOMETRY_MESH_CACHE_ORDER;
my $GEOMETRY_MESH_CACHE_MAX = 16;

sub _g_cache_key {
	my ($doc, $opt) = @_;
	my $features = ref $opt eq 'HASH' && ref $opt->{'features'} eq 'ARRAY' ? $opt->{'features'} : undef;
	my $blob = eval { JSON::PP->new->canonical(1)->allow_nonref(1)->encode([ $doc, $features ]) };
	return undef unless defined $blob;
	return sha256_hex($blob);
}

sub _g_cache_get {
	my ($key) = @_;
	return undef unless defined $key && exists $GEOMETRY_MESH_CACHE{$key};
	return Storable::dclone($GEOMETRY_MESH_CACHE{$key});
}

sub _g_cache_put {
	my ($key, $value) = @_;
	return unless defined $key;
	my $fresh = !exists $GEOMETRY_MESH_CACHE{$key};
	$GEOMETRY_MESH_CACHE{$key} = Storable::dclone($value);
	push @GEOMETRY_MESH_CACHE_ORDER, $key if $fresh;
	while (@GEOMETRY_MESH_CACHE_ORDER > $GEOMETRY_MESH_CACHE_MAX) {
		my $old = shift @GEOMETRY_MESH_CACHE_ORDER;
		delete $GEOMETRY_MESH_CACHE{$old} if defined $old && $old ne $key;
	}
	return;
}

sub _g_cache_clear {
	%GEOMETRY_MESH_CACHE = ();
	@GEOMETRY_MESH_CACHE_ORDER = ();
	return;
}

sub design_geometry_handle {
	my ($req) = @_;
	require MIME::Base64;
	$req = {} unless ref $req eq 'HASH';
	my $op = lc(defined $req->{'op'} && !ref $req->{'op'} ? "$req->{'op'}" : '');
	$op = 'registry' unless length $op;
	if ($op eq 'registry') {
		return {
			ok => 1,
			units => 'mm',
			features => [ 'extrude' ],
			ops => [ 'add', 'cut' ],
			formats => [ 'stl', 'obj', 'glb' ],
			planar => '2.5D',
		};
	}
	my $session = defined $req->{'session'} && !ref $req->{'session'} ? "$req->{'session'}" : '';
	$session = '' unless $session =~ /\A[A-Za-z0-9_.-]{1,80}\z/;
	my $doc;
	if (ref $req->{'document'} eq 'HASH') {
		$doc = $req->{'document'};
	}
	elsif (length $session) {
		my $loaded = eval { &subs::design_load($session) };
		$doc = ref $loaded eq 'HASH' && ref $loaded->{'document'} eq 'HASH' ? $loaded->{'document'} : undef;
	}
	return { ok => 0, error => 'no_document', message => 'a session uuid or a design document is required' } unless ref $doc eq 'HASH';
	my %opt;
	$opt{'features'} = $req->{'features'} if ref $req->{'features'} eq 'ARRAY';
	if ($op eq 'loops') {
		my $res = design_geometry_loops($doc);
		$res->{'document'} = $doc;
		return $res;
	}
	if ($op eq 'mesh' || $op eq 'view') {
		my $key = _g_cache_key($doc, \%opt);
		my $cached = _g_cache_get($key);
		if (ref $cached eq 'HASH') {
			$cached->{'cache'} = 'hit';
			$cached->{'document'} = $doc;
			return $cached;
		}
		my $res = design_geometry_mesh($doc, %opt);
		if ($res->{'ok'}) {
			my %payload = %{$res};
			delete $payload{'document'};
			_g_cache_put($key, \%payload);
		}
		$res->{'cache'} = 'miss';
		$res->{'document'} = $doc;
		return $res;
	}
	if ($op eq 'export') {
		my $res = design_geometry_export($doc, $req->{'format'}, %opt);
		return $res unless $res->{'ok'};
		if (length $session) {
			my $saved = eval { &subs::design_save($session, $doc) };
			if (ref $saved eq 'HASH' && ref $saved->{'document'} eq 'HASH') { $res->{'document'} = $saved->{'document'}; }
		}
		my $raw = $res->{'data'};
		delete $res->{'data'};
		$res->{'encoding'} = 'base64';
		$res->{'data'} = MIME::Base64::encode_base64($raw, '');
		return $res;
	}
	return { ok => 0, error => 'unknown_op', message => "unknown geometry op '$op'" };
}

1;
