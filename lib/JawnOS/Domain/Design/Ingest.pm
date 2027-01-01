#!/usr/bin/env perl
package subs;

# Design slice 3: sketch ingestion and calibration. A photographed or scanned
# sketch becomes an underlay picture inside the shared project record; the
# person picks two points on the picture and types the real distance between
# them, which produces the px -> mm transform (a calibration block that is
# mandatory before any dimension is trusted). Trace assist cleans a pixel trace
# deterministically (threshold, simplify, straighten, snap 90 degrees, close
# loops) and an optional vision-model read turns the picture into JSON
# primitives in the calibrated frame. Every assisted result lands as CANDIDATE
# geometry: the person accepts, corrects or discards it; nothing writes straight
# into the sketch layer.
#
# Privacy: the picture and the prompt leave this machine only to the configured
# model role ('visual_assistant', else the Guide's 'help_assistant'), as Marker
# AI does; the deterministic trace runs locally and needs no model.
# Loaded on demand by lib/JawnOS/Domain/Loader.pm.
use strict;
use warnings;
use utf8;
use POSIX qw(floor);

my %ING_UNIT = ( mm => 1, cm => 10, in => 25.4, m => 1000 );
my %ING_PRIMITIVE = ( point => 1, line => 1, circle => 1, arc => 1, polyline => 1 );
my $MAX_PRIMITIVES = 400;
my $MAX_POINTS = 4000;
my $PRIVACY_NOTE = 'The picture and the prompt leave this machine only to the configured model role (visual_assistant, else help_assistant), as Marker AI does; the deterministic trace runs locally and needs no model.';
my $TRACE_NOTE = 'Trace assist proposes candidate geometry only: straighten and snap 90 degrees are approximate clean-up of a hand sketch, so check dimensions before trusting them.';
my $VISION_PROMPT = 'You are reading a hand sketch for the JawnOS Design workbench. Return ONLY a JSON object {"primitives":[...]} in the calibrated millimetre frame of the sketch (origin and scale already applied). Allowed primitives: {"type":"point","x":0,"y":0}, {"type":"line","from":{"x":0,"y":0},"to":{"x":10,"y":0}}, {"type":"circle","centre":{"x":0,"y":0},"radius":5}, {"type":"arc","centre":{"x":0,"y":0},"radius":5,"start":0,"end":90}, {"type":"polyline","points":[{"x":0,"y":0},{"x":10,"y":0}]} with start/end in degrees. Never guess a dimension you cannot read: leave it out.';

sub _ing_num {
	my ($v) = @_;
	return undef if !defined $v || ref $v;
	return 0 + $v if $v =~ /\A\s*[-+]?(?:\d+\.?\d*|\.\d+)(?:[eE][-+]?\d+)?\s*\z/;
	return undef;
}

sub _ing_trim {
	my ($v) = @_;
	return '' unless defined $v && !ref $v;
	$v = "$v";
	$v =~ s/^\s+|\s+$//g;
	return $v;
}

sub _ing_decode {
	my ($s) = @_;
	return undef unless defined $s && !ref $s && length $s;
	require JSON::PP;
	return eval { JSON::PP->new->utf8->decode($s) };
}

sub _ing_deep {
	my ($v) = @_;
	return $v unless ref $v;
	if (ref $v eq 'HASH') { return { map { $_ => _ing_deep($v->{$_}) } keys %{$v} }; }
	if (ref $v eq 'ARRAY') { return [ map { _ing_deep($_) } @{$v} ]; }
	return $v;
}

# A point in any of the shapes a caller or a model uses: {x,y}, [x,y], "x,y".
sub _ing_pt {
	my ($p) = @_;
	return undef unless defined $p;
	my ($x, $y);
	if (ref $p eq 'HASH') { $x = _ing_num($p->{'x'}); $y = _ing_num($p->{'y'}); }
	elsif (ref $p eq 'ARRAY') { $x = _ing_num($p->[0]); $y = _ing_num($p->[1]); }
	elsif (!ref $p && $p =~ /^\s*([-+0-9.eE]+)\s*[,\s]\s*([-+0-9.eE]+)\s*$/) { $x = _ing_num($1); $y = _ing_num($2); }
	return undef unless defined $x && defined $y;
	return { x => 0 + $x, y => 0 + $y };
}

sub _ing_unit_mm {
	my ($unit) = @_;
	$unit = lc(_ing_trim($unit // 'mm'));
	$unit = 'mm' unless length $unit;
	return $ING_UNIT{$unit};
}

sub _ing_round {
	my ($v, $dp) = @_;
	$dp = 6 unless defined $dp;
	my $f = 10 ** $dp;
	return int($v * $f + ($v < 0 ? -0.5 : 0.5)) / $f;
}

sub _ing_mm_point {
	my ($p) = @_;
	return { x => _ing_round($p->{'x'}), y => _ing_round($p->{'y'}) };
}

# The underlay picture layer: the photo/drawing kept beside the sketch layer as
# a raster layer with its own transform (x, y offset in mm, scale in mm per px
# when calibrated, rotation in degrees). A data: URL (Camera app / file picker)
# or a shared-record ref both work.
sub design_ingest_underlay {
	my ($doc, %a) = @_;
	$doc = {} unless ref $doc eq 'HASH';
	my $out = _ing_deep($doc);
	my $src = _ing_trim($a{'src'} // $a{'image'} // $a{'ref'} // '');
	my $name = _ing_trim($a{'name'} // '');
	my $ing = ref $out->{'ingest'} eq 'HASH' ? $out->{'ingest'} : {};
	my $prev = ref $ing->{'underlay'} eq 'HASH' ? $ing->{'underlay'} : {};
	my $u = {
		src => length $src ? $src : ($prev->{'src'} // ''),
		name => length $name ? $name : ($prev->{'name'} // ''),
		width_px => _ing_num($a{'width_px'} // $a{'width'}) // $prev->{'width_px'},
		height_px => _ing_num($a{'height_px'} // $a{'height'}) // $prev->{'height_px'},
		visible => (defined $a{'visible'} ? ($a{'visible'} ? 1 : 0) : ($prev->{'visible'} // 1)),
		opacity => _ing_num($a{'opacity'}) // $prev->{'opacity'} // 0.6,
		transform => {
			x_mm => _ing_num($a{'x_mm'}) // (ref $prev->{'transform'} eq 'HASH' ? $prev->{'transform'}->{'x_mm'} : undef) // 0,
			y_mm => _ing_num($a{'y_mm'}) // (ref $prev->{'transform'} eq 'HASH' ? $prev->{'transform'}->{'y_mm'} : undef) // 0,
			scale => _ing_num($a{'scale'}) // (ref $prev->{'transform'} eq 'HASH' ? $prev->{'transform'}->{'scale'} : undef) // 1,
			rotation_deg => _ing_num($a{'rotation_deg'} // $a{'rotation'}) // (ref $prev->{'transform'} eq 'HASH' ? $prev->{'transform'}->{'rotation_deg'} : undef) // 0,
		},
	};
	$ing->{'underlay'} = $u;
	$out->{'ingest'} = $ing;
	my $layers = ref $out->{'layers'} eq 'ARRAY' ? $out->{'layers'} : [];
	my $found = 0;
	foreach my $layer (@$layers) {
		next unless ref $layer eq 'HASH' && ($layer->{'kind'} // '') eq 'raster';
		$layer->{'ref'} = $u->{'src'} if length $u->{'src'} && !length($layer->{'ref'} // '');
		$layer->{'underlay'} = 1;
		$layer->{'width_px'} = $u->{'width_px'} if defined $u->{'width_px'};
		$layer->{'height_px'} = $u->{'height_px'} if defined $u->{'height_px'};
		$layer->{'transform'} = $u->{'transform'};
		$found = 1;
		last;
	}
	unless ($found) {
		unshift @$layers, {
			kind => 'raster', id => 'underlay_1', ref => $u->{'src'},
			underlay => 1, width_px => $u->{'width_px'}, height_px => $u->{'height_px'},
			transform => $u->{'transform'},
		};
	}
	$out->{'layers'} = $layers;
	return { ok => 1, underlay => $u, document => $out };
}

# Two-point calibration: pick two pixel points p1, p2 on the underlay and type
# the real distance between them (in `unit`, default mm). The transform maps a
# pixel to millimetres with a uniform scale and a rotation, p1 landing on
# origin_mm (default 0,0):  mm = R(-angle) * (px - p1) * mm_per_px + origin_mm.
# A single measurement fixes scale and angle, not an aspect ratio: the sketch
# is assumed square-pixel (a phone photo of a drawing is).
sub design_ingest_calibration {
	my ($p1, $p2, $distance, %a) = @_;
	my $a1 = _ing_pt($p1);
	my $a2 = _ing_pt($p2);
	return { ok => 0, error => 'bad_points', message => 'two calibration points are required (x and y in pixels)' }
		unless $a1 && $a2;
	my $real = _ing_num($distance);
	return { ok => 0, error => 'bad_distance', message => 'type the real distance between the two points' }
		unless defined $real && $real > 0;
	my $unit = lc(_ing_trim($a{'unit'} // 'mm'));
	my $factor = _ing_unit_mm($unit);
	return { ok => 0, error => 'bad_unit', message => "unknown unit '$unit' (use mm, cm, in or m)" } unless $factor;
	my $dx = $a2->{'x'} - $a1->{'x'};
	my $dy = $a2->{'y'} - $a1->{'y'};
	my $px_dist = sqrt($dx * $dx + $dy * $dy);
	return { ok => 0, error => 'coincident_points', message => 'the two calibration points are the same spot; pick two points apart on the picture' }
		unless $px_dist > 1e-9;
	my $dist_mm = $real * $factor;
	my $mm_per_px = $dist_mm / $px_dist;
	my $angle = atan2($dy, $dx);   # direction of p1 -> p2 in pixel coordinates (y down)
	my $origin = _ing_pt($a{'origin_mm'}) || { x => 0, y => 0 };
	my $cos = cos($angle);
	my $sin = sin($angle);
	return {
		ok => 1,
		version => 1,
		source => 'two_point',
		unit => $unit,
		distance_mm => _ing_round($dist_mm, 4),
		px_distance => _ing_round($px_dist, 4),
		mm_per_px => _ing_round($mm_per_px, 8),
		px_per_mm => _ing_round(1 / $mm_per_px, 8),
		angle_rad => _ing_round($angle, 8),
		rotation_deg => _ing_round($angle * 180 / 3.141592653589793, 6),
		p1 => $a1,
		p2 => $a2,
		origin_mm => { x => 0 + $origin->{'x'}, y => 0 + $origin->{'y'} },
		cos => _ing_round($cos, 10),
		sin => _ing_round($sin, 10),
	};
}

# px -> mm through a calibration block. The rotation removes the angle the two
# picked points made, so the p1 -> p2 direction becomes the +x axis in mm.
sub design_ingest_px_to_mm {
	my ($calib, $p) = @_;
	return undef unless ref $calib eq 'HASH' && ref $calib->{'p1'} eq 'HASH' && ref $calib->{'p2'} eq 'HASH';
	my $pt = _ing_pt($p);
	return undef unless $pt;
	my $dx = $pt->{'x'} - $calib->{'p1'}->{'x'};
	my $dy = $pt->{'y'} - $calib->{'p1'}->{'y'};
	my $cos = _ing_num($calib->{'cos'});
	my $sin = _ing_num($calib->{'sin'});
	unless (defined $cos && defined $sin) {
		my $ang = atan2($calib->{'p2'}->{'y'} - $calib->{'p1'}->{'y'}, $calib->{'p2'}->{'x'} - $calib->{'p1'}->{'x'});
		$cos = cos($ang);
		$sin = sin($ang);
	}
	my $s = _ing_num($calib->{'mm_per_px'});
	return undef unless defined $s && $s > 0;
	my $ox = ref $calib->{'origin_mm'} eq 'HASH' ? (_ing_num($calib->{'origin_mm'}->{'x'}) // 0) : 0;
	my $oy = ref $calib->{'origin_mm'} eq 'HASH' ? (_ing_num($calib->{'origin_mm'}->{'y'}) // 0) : 0;
	# rotate by -angle (the image y axis points down, so a positive angle in
	# pixel space is a clockwise rotation of the drawing)
	my $rx = $dx * $cos + $dy * $sin;
	my $ry = -$dx * $sin + $dy * $cos;
	return { x => _ing_round($rx * $s + $ox), y => _ing_round($ry * $s + $oy) };
}

sub design_ingest_mm_to_px {
	my ($calib, $p) = @_;
	return undef unless ref $calib eq 'HASH' && ref $calib->{'p1'} eq 'HASH';
	my $pt = _ing_pt($p);
	return undef unless $pt;
	my $s = _ing_num($calib->{'mm_per_px'});
	return undef unless defined $s && $s > 0;
	my $cos = _ing_num($calib->{'cos'});
	my $sin = _ing_num($calib->{'sin'});
	unless (defined $cos && defined $sin) {
		my $ang = atan2($calib->{'p2'}->{'y'} - $calib->{'p1'}->{'y'}, $calib->{'p2'}->{'x'} - $calib->{'p1'}->{'x'});
		$cos = cos($ang);
		$sin = sin($ang);
	}
	my $ox = ref $calib->{'origin_mm'} eq 'HASH' ? (_ing_num($calib->{'origin_mm'}->{'x'}) // 0) : 0;
	my $oy = ref $calib->{'origin_mm'} eq 'HASH' ? (_ing_num($calib->{'origin_mm'}->{'y'}) // 0) : 0;
	my $ux = ($pt->{'x'} - $ox) / $s;
	my $uy = ($pt->{'y'} - $oy) / $s;
	# rotate by +angle and undo the p1 origin
	my $dx = $ux * $cos - $uy * $sin;
	my $dy = $ux * $sin + $uy * $cos;
	return { x => _ing_round($calib->{'p1'}->{'x'} + $dx, 4), y => _ing_round($calib->{'p1'}->{'y'} + $dy, 4) };
}

# Store a two-point calibration on the document (doc.ingest.calibration).
sub design_ingest_calibrate {
	my ($doc, %a) = @_;
	$doc = {} unless ref $doc eq 'HASH';
	my $cal = design_ingest_calibration($a{'p1'}, $a{'p2'}, $a{'distance'}, %a);
	return $cal unless $cal->{'ok'};
	my $out = _ing_deep($doc);
	my $ing = ref $out->{'ingest'} eq 'HASH' ? $out->{'ingest'} : {};
	$ing->{'calibration'} = $cal;
	$out->{'ingest'} = $ing;
	return { ok => 1, calibration => $cal, document => $out };
}

sub design_ingest_calibration_get {
	my ($doc) = @_;
	$doc = {} unless ref $doc eq 'HASH';
	my $ing = ref $doc->{'ingest'} eq 'HASH' ? $doc->{'ingest'} : {};
	my $cal = ref $ing->{'calibration'} eq 'HASH' ? $ing->{'calibration'} : undef;
	return { ok => 1, calibrated => ($cal ? 1 : 0), calibration => $cal };
}

# A calibration block is mandatory before dimensions are trusted: every
# measuring op (trace, vision, dimensions) asks this first.
sub design_ingest_calibration_check {
	my ($doc) = @_;
	my $got = design_ingest_calibration_get($doc);
	return {
		ok => 1, calibrated => 1, calibration => $got->{'calibration'},
		message => 'the underlay is calibrated; dimensions are in millimetres',
		privacy => $PRIVACY_NOTE,
	} if $got->{'calibrated'};
	return {
		ok => 0, calibrated => 0, error => 'not_calibrated',
		message => 'calibrate the underlay first: pick two points on the picture and type the real distance between them',
		privacy => $PRIVACY_NOTE,
	};
}

1;

# --- Deterministic trace assist ------------------------------------------------
# A grayscale grid { w, h, data => [0..255, row-major] } thresholded to an ink
# mask, then its pixel-boundary edges chained into closed loops. This is the
# local, model-free half of trace assist: no picture leaves the machine.
sub _ing_grid {
	my ($grid) = @_;
	return undef unless ref $grid eq 'HASH';
	my $w = _ing_num($grid->{'w'} // $grid->{'width'});
	my $h = _ing_num($grid->{'h'} // $grid->{'height'});
	my $data = ref $grid->{'data'} eq 'ARRAY' ? $grid->{'data'} : ref $grid->{'gray'} eq 'ARRAY' ? $grid->{'gray'} : undef;
	return undef unless defined $w && defined $h && $w > 0 && $h > 0 && $data;
	$w = int $w; $h = int $h;
	return undef if $w * $h > 4000000;
	return { w => $w, h => $h, data => $data };
}

sub design_ingest_threshold {
	my ($grid, $threshold) = @_;
	my $g = _ing_grid($grid);
	return { ok => 0, error => 'bad_grid', message => 'a grayscale grid {w, h, data} is required (dark ink <= threshold)' } unless $g;
	my $thr = _ing_num($threshold);
	$thr = 128 unless defined $thr;
	my ($w, $h, $data) = ($g->{'w'}, $g->{'h'}, $g->{'data'});
	my @bits;
	for my $i (0 .. $w * $h - 1) {
		my $v = _ing_num($data->[$i]);
		push @bits, ( defined $v && $v <= $thr ) ? 1 : 0;
	}
	my $ink = 0;
	$ink += $_ for @bits;
	my @loops = $w * $h > 0 ? _ing_mask_loops($w, $h, \@bits) : ();
	return {
		ok => 1,
		width => $w, height => $h, threshold => 0 + $thr,
		ink_pixels => $ink,
		loops => \@loops,
		privacy => $PRIVACY_NOTE,
	};
}

# Chain the boundary edges of an ink mask into closed pixel-corner loops. Every
# ink pixel contributes the sides that face a non-ink neighbour, wound clockwise
# so the shared edges between ink pixels cancel.
sub _ing_mask_loops {
	my ($w, $h, $bits) = @_;
	my $on = sub {
		my ($x, $y) = @_;
		return 0 if $x < 0 || $y < 0 || $x >= $w || $y >= $h;
		return $bits->[$y * $w + $x] ? 1 : 0;
	};
	my %next;
	my @order;
	for my $y (0 .. $h - 1) {
		for my $x (0 .. $w - 1) {
			next unless $on->($x, $y);
			my @edges;
			push @edges, [ $x, $y, $x + 1, $y ] if !$on->($x, $y - 1);
			push @edges, [ $x + 1, $y, $x + 1, $y + 1 ] if !$on->($x + 1, $y);
			push @edges, [ $x + 1, $y + 1, $x, $y + 1 ] if !$on->($x, $y + 1);
			push @edges, [ $x, $y + 1, $x, $y ] if !$on->($x - 1, $y);
			foreach my $e (@edges) {
				my $k = $e->[0] . ',' . $e->[1];
				push @{ $next{$k} }, $e->[2] . ',' . $e->[3];
			}
		}
	}
	my @loops;
	foreach my $start (sort { _ing_xy_cmp($a, $b) } keys %next) {
		while (ref $next{$start} eq 'ARRAY' && @{ $next{$start} }) {
			my @loop;
			my $cur = $start;
			my $guard = 0;
			my @first = split /,/, $start;
			push @loop, [ 0 + $first[0], 0 + $first[1] ];
			while ($cur && ref $next{$cur} eq 'ARRAY' && @{ $next{$cur} }) {
				my $nxt = shift @{ $next{$cur} };
				last if $guard++ > 200000;
				$cur = $nxt;
				last if $cur eq $start;
				my @xy = split /,/, $cur;
				push @loop, [ 0 + $xy[0], 0 + $xy[1] ];
			}
			push @loops, \@loop if scalar @loop >= 3;
		}
	}
	return @loops;
}

sub _ing_xy_cmp {
	my ($a, $b) = @_;
	my @pa = split /,/, $a;
	my @pb = split /,/, $b;
	return ($pa[1] <=> $pb[1]) || ($pa[0] <=> $pb[0]);
}

# Ramer-Douglas-Peucker simplification of an open polyline in `tol` units.
sub design_ingest_simplify {
	my ($points, $tol) = @_;
	$tol = _ing_num($tol);
	$tol = 1 unless defined $tol && $tol > 0;
	my @pts;
	foreach my $p ( ref $points eq 'ARRAY' ? @$points : () ) {
		my $pt = _ing_pt($p);
		push @pts, $pt if $pt;
	}
	return [] if scalar @pts <= 2;
	my $rdp;
	$rdp = sub {
		my ($i, $j) = @_;
		my $ax = $pts[$i]->{'x'}; my $ay = $pts[$i]->{'y'};
		my $bx = $pts[$j]->{'x'}; my $by = $pts[$j]->{'y'};
		my $dx = $bx - $ax; my $dy = $by - $ay;
		my $len = sqrt($dx * $dx + $dy * $dy);
		my ($best, $idx) = (-1, -1);
		for my $k ($i + 1 .. $j - 1) {
			my ($px, $py) = ($pts[$k]->{'x'}, $pts[$k]->{'y'});
			my $d = $len > 1e-12
				? abs($dy * $px - $dx * $py + $bx * $ay - $by * $ax) / $len
				: sqrt(($px - $ax) ** 2 + ($py - $ay) ** 2);
			if ($d > $best) { $best = $d; $idx = $k; }
		}
		if ($best > $tol && $idx > $i) {
			my $left = $rdp->($i, $idx);
			my $right = $rdp->($idx, $j);
			return [ @$left[0 .. $#$left - 1], @$right ];
		}
		return [ $pts[$i], $pts[$j] ];
	};
	return $rdp->(0, $#pts);
}

# Straighten a polyline: each segment whose direction is within tol_deg of a
# multiple of 90 degrees is snapped to it, keeping its length and keeping the
# chain connected.
sub design_ingest_straighten {
	my ($points, $tol_deg) = @_;
	$tol_deg = _ing_num($tol_deg);
	$tol_deg = 3 unless defined $tol_deg && $tol_deg >= 0;
	my @pts;
	foreach my $p ( ref $points eq 'ARRAY' ? @$points : () ) {
		my $pt = _ing_pt($p);
		push @pts, { x => 0 + $pt->{'x'}, y => 0 + $pt->{'y'} } if $pt;
	}
	return [] if scalar @pts < 2;
	my $snapped = 0;
	for my $i (1 .. $#pts) {
		my $a = $pts[$i - 1];
		my $b = $pts[$i];
		my $dx = $b->{'x'} - $a->{'x'};
		my $dy = $b->{'y'} - $a->{'y'};
		my $len = sqrt($dx * $dx + $dy * $dy);
		next if $len < 1e-9;
		my $ang = atan2($dy, $dx) * 180 / 3.141592653589793;
		my $q = int($ang / 90 + ($ang < 0 ? -0.5 : 0.5)) * 90;
		my $diff = $ang - $q;
		$diff += 180 if $diff < -90;
		$diff -= 180 if $diff > 90;
		if (abs($diff) <= $tol_deg) {
			# snap the deviation axis to zero, keeping the progress along the
			# snapped axis, so a run of nearly-horizontal segments lands exactly
			# on the axis instead of accumulating its own drift.
			my $rad = $q * 3.141592653589793 / 180;
			if (abs(cos($rad)) >= abs(sin($rad))) {
				$pts[$i] = { x => $a->{'x'} + $dx, y => $a->{'y'} };
			}
			else {
				$pts[$i] = { x => $a->{'x'}, y => $a->{'y'} + $dy };
			}
			$snapped++;
		}
	}
	return [ map { { x => _ing_round($_->{'x'}, 4), y => _ing_round($_->{'y'}, 4) } } @pts ];
}

# Snap the endpoints of several polylines together within `tol` (so a traced
# hand sketch closes its loops). Returns { polylines => [...], joined => n }.
sub design_ingest_close_loops {
	my ($polylines, $tol) = @_;
	$tol = _ing_num($tol);
	$tol = 0.5 unless defined $tol && $tol >= 0;
	my @lines;
	foreach my $pl ( ref $polylines eq 'ARRAY' ? @$polylines : () ) {
		next unless ref $pl eq 'ARRAY' && scalar @$pl >= 2;
		my @pts = grep { defined } map { _ing_pt($_) } @$pl;
		push @lines, [ map { { x => 0 + $_->{'x'}, y => 0 + $_->{'y'} } } @pts ];
	}
	return { polylines => [], joined => 0 } unless scalar @lines;
	my @ends;
	for my $li (0 .. $#lines) {
		push @ends, [ $li, 0, $lines[$li][0] ];
		my $last = $#{$lines[$li]};
		push @ends, [ $li, $last, $lines[$li][$last] ];
	}
	my %seen;
	my $joined = 0;
	foreach my $i (0 .. $#ends) {
		next if $seen{$i}++;
		my @cluster = ($i);
		foreach my $j ($i + 1 .. $#ends) {
			next if $seen{$j};
			my $dx = $ends[$i][2]{'x'} - $ends[$j][2]{'x'};
			my $dy = $ends[$i][2]{'y'} - $ends[$j][2]{'y'};
			if (sqrt($dx * $dx + $dy * $dy) <= $tol && scalar @cluster < 64) {
				push @cluster, $j;
				$seen{$j} = 1;
			}
		}
		next unless scalar @cluster > 1;
		my ($sx, $sy) = (0, 0);
		foreach my $k (@cluster) { $sx += $ends[$k][2]{'x'}; $sy += $ends[$k][2]{'y'}; }
		$sx /= scalar @cluster; $sy /= scalar @cluster;
		foreach my $k (@cluster) {
			my ($li, $idx) = @{ $ends[$k] };
			$lines[$li][$idx] = { x => _ing_round($sx, 4), y => _ing_round($sy, 4) };
		}
		$joined += scalar @cluster - 1;
	}
	return { polylines => \@lines, joined => $joined };
}


# --- Primitive schema and validation ------------------------------------------
# A primitive is {type: point|line|circle|arc|polyline, ...} in the calibrated
# millimetre frame (frame => 'px' converts through the calibration first). This
# is the marker_ai_plan_validate pattern: a reply from a model is data to be
# checked, never trusted; anything malformed is dropped with a reason.
sub design_ingest_validate_primitives {
	my ($raw, $calib, %a) = @_;
	if (!ref $raw && defined $raw && length $raw) {
		my $decoded = _ing_decode($raw);
		$raw = $decoded if ref $decoded;
	}
	my $list;
	if (ref $raw eq 'ARRAY') { $list = $raw; }
	elsif (ref $raw eq 'HASH') {
		$list = ref $raw->{'primitives'} eq 'ARRAY' ? $raw->{'primitives'} : ref $raw->{'geometry'} eq 'ARRAY' ? $raw->{'geometry'} : undef;
	}
	return { ok => 0, error => 'bad_primitives', message => 'a list of primitives {primitives:[...]} is required', primitives => [], errors => [] }
		unless ref $list eq 'ARRAY';
	my $frame = lc(_ing_trim($a{'frame'} // ($calib ? 'px' : 'mm')));
	$frame = 'mm' unless $frame eq 'px';
	if ($frame eq 'px' && !ref $calib) {
		return { ok => 0, error => 'not_calibrated', message => 'pixel primitives need a calibration block first', primitives => [], errors => [] };
	}
	my $conv = sub {
		my ($p) = @_;
		my $pt = _ing_pt($p);
		return undef unless $pt;
		return _ing_mm_point($pt) if $frame eq 'mm';
		return design_ingest_px_to_mm($calib, $pt);
	};
	my (@out, @errors);
	my $rejected = 0;
	my $n = 0;
	foreach my $item (@$list) {
		$n++;
		if (scalar @out >= $MAX_PRIMITIVES) { push @errors, { index => $n, message => "more than $MAX_PRIMITIVES primitives; split the read" }; $rejected++; next; }
		if (ref $item ne 'HASH') { push @errors, { index => $n, message => 'a primitive must be an object' }; $rejected++; next; }
		my $type = lc(_ing_trim($item->{'type'} // ''));
		$type = 'line' if $type eq 'segment';
		unless ($ING_PRIMITIVE{$type}) {
			push @errors, { index => $n, message => "unknown primitive type '$type' (point, line, circle, arc, polyline)" };
			$rejected++;
			next;
		}
		my $clean;
		if ($type eq 'point') {
			my $p = _ing_pt( ref $item->{'point'} ? $item->{'point'} : { x => $item->{'x'}, y => $item->{'y'} } );
			$p = $conv->($p) if $p;
			if ($p) { $clean = { type => 'point', x => $p->{'x'}, y => $p->{'y'} }; }
		}
		elsif ($type eq 'line') {
			my $from = $conv->($item->{'from'});
			my $to = $conv->($item->{'to'});
			if ($from && $to) {
				my $len = sqrt((($to->{'x'} - $from->{'x'}) ** 2) + (($to->{'y'} - $from->{'y'}) ** 2));
				if ($len > 1e-6) { $clean = { type => 'line', from => $from, to => $to, length_mm => _ing_round($len, 4) }; }
			}
		}
		elsif ($type eq 'circle') {
			my $centre_px = $item->{'centre'} // $item->{'center'};
			my $centre = $conv->($centre_px);
			my $r = _ing_num($item->{'radius'});
			if ($frame eq 'px' && $centre) {
				my $c = _ing_pt($centre_px);
				my $edge = $c ? $conv->({ x => $c->{'x'} + ($r // 0), y => $c->{'y'} }) : undef;
				if ($edge) { $r = sqrt((($edge->{'x'} - $centre->{'x'}) ** 2) + (($edge->{'y'} - $centre->{'y'}) ** 2)); }
			}
			if ($centre && defined $r && $r > 0) { $clean = { type => 'circle', centre => $centre, radius => _ing_round($r, 4) }; }
		}
		elsif ($type eq 'arc') {
			my $centre_px = $item->{'centre'} // $item->{'center'};
			my $centre = $conv->($centre_px);
			my $r = _ing_num($item->{'radius'});
			my $start = _ing_num($item->{'start'});
			my $end = _ing_num($item->{'end'});
			if ($frame eq 'px' && $centre) {
				my $c = _ing_pt($centre_px);
				my $edge = $c ? $conv->({ x => $c->{'x'} + ($r // 0), y => $c->{'y'} }) : undef;
				if ($edge) { $r = sqrt((($edge->{'x'} - $centre->{'x'}) ** 2) + (($edge->{'y'} - $centre->{'y'}) ** 2)); }
			}
			if ($centre && defined $r && $r > 0 && defined $start && defined $end) {
				$clean = { type => 'arc', centre => $centre, radius => _ing_round($r, 4), start => _ing_round($start, 4), end => _ing_round($end, 4) };
			}
		}
		elsif ($type eq 'polyline') {
			my $src = ref $item->{'points'} eq 'ARRAY' ? $item->{'points'} : [];
			$src = [ @$src[0 .. $MAX_POINTS - 1] ] if scalar @$src > $MAX_POINTS;
			my @pts;
			foreach my $p (@$src) {
				my $conv_p = $conv->($p);
				push @pts, $conv_p if $conv_p;
			}
			if (scalar @pts >= 2) {
				my $closed = 0;
				my $a = $pts[0];
				my $b = $pts[-1];
				$closed = 1 if sqrt((($a->{'x'} - $b->{'x'}) ** 2) + (($a->{'y'} - $b->{'y'}) ** 2)) <= 1e-6;
				$clean = { type => 'polyline', points => \@pts, closed => $closed };
			}
		}
		unless ($clean) {
			push @errors, { index => $n, type => $type, message => "the $type primitive is missing its numbers (points, radius or angles)" };
			$rejected++;
			next;
		}
		push @out, $clean;
	}
	return {
		ok => (scalar @out ? 1 : 0),
		frame => $frame,
		primitives => \@out,
		errors => \@errors,
		rejected => $rejected,
		( scalar @out ? () : ( error => 'no_primitives', message => 'no usable primitives in the request' ) ),
	};
}

# The deterministic trace: a thresholded grid (or a ready list of pixel
# polylines) -> simplify -> straighten -> snap 90 degrees -> px -> mm -> close
# loops -> candidate geometry (never straight into the sketch layer).
sub design_ingest_trace {
	my ($doc, %a) = @_;
	$doc = {} unless ref $doc eq 'HASH';
	my $check = design_ingest_calibration_check($doc);
	return $check unless $check->{'calibrated'};
	my $calib = $check->{'calibration'};
	my $tol_px = _ing_num($a{'tol_px'});
	$tol_px = 1.5 unless defined $tol_px && $tol_px >= 0;
	my $tol_deg = _ing_num($a{'straighten_deg'});
	$tol_deg = 3 unless defined $tol_deg && $tol_deg >= 0;
	my $close_mm = _ing_num($a{'close_tol_mm'});
	$close_mm = 0.5 unless defined $close_mm && $close_mm >= 0;
	my $do_snap = exists $a{'snap_90'} ? ($a{'snap_90'} ? 1 : 0) : 1;

	my @px_lines;
	my $source = '';
	if (ref $a{'grid'} eq 'HASH') {
		my $thr = design_ingest_threshold($a{'grid'}, $a{'threshold'});
		return $thr unless $thr->{'ok'};
		@px_lines = @{ $thr->{'loops'} || [] };
		$source = 'threshold';
	}
	elsif (ref $a{'polylines'} eq 'ARRAY') {
		@px_lines = @{ $a{'polylines'} };
		$source = 'polylines';
	}
	else {
		return { ok => 0, error => 'no_trace_input', message => 'give a thresholded grayscale grid or a list of pixel polylines to trace' };
	}

	my @mm_lines;
	my $simplified = 0;
	foreach my $pl (@px_lines) {
		next unless ref $pl eq 'ARRAY' && scalar @$pl >= 2;
		my $pts = design_ingest_simplify($pl, $tol_px);
		$simplified++ if ref $pts eq 'ARRAY' && scalar @$pts < scalar @$pl;
		my $clean = (ref $pts eq 'ARRAY' && scalar @$pts >= 2) ? $pts : $pl;
		my @mm;
		foreach my $p (@$clean) {
			my $q = design_ingest_px_to_mm($calib, $p);
			push @mm, $q if $q;
		}
		next unless scalar @mm >= 2;
		if ($do_snap) { @mm = @{ design_ingest_straighten(\@mm, $tol_deg) }; }
		push @mm_lines, \@mm;
	}
	my $closed = design_ingest_close_loops(\@mm_lines, $close_mm);
	my @prims;
	foreach my $line (@{ $closed->{'polylines'} || [] }) {
		next unless scalar @$line >= 2;
		if ($a{'explode_lines'}) {
			for my $i (1 .. $#{$line}) {
				push @prims, { type => 'line', from => $line->[$i - 1], to => $line->[$i] };
			}
		}
		else {
			push @prims, { type => 'polyline', points => $line };
		}
	}
	my $val = design_ingest_validate_primitives(\@prims, $calib, frame => 'mm');
	return {
		ok => 0, error => 'no_primitives',
		message => 'the trace found no ink to trace; check the threshold or the picture',
		trace => { source => $source, lines => scalar @mm_lines, closed => $closed->{'joined'}, simplified => $simplified },
		privacy => $PRIVACY_NOTE,
	} unless $val->{'ok'};
	my $cand = design_ingest_candidate_add($doc, {
		source => 'trace',
		primitives => $val->{'primitives'},
		note => "deterministic trace: threshold/simplify/straighten/close ($source)",
	});
	return {
		ok => 1,
		candidate => $cand->{'candidate'},
		document => $cand->{'document'},
		trace => {
			source => $source, lines => scalar @mm_lines, closed => $closed->{'joined'},
			simplified => $simplified, tol_px => $tol_px, straighten_deg => ($do_snap ? $tol_deg : 0),
			close_tol_mm => $close_mm,
		},
		note => $TRACE_NOTE,
		privacy => $PRIVACY_NOTE,
	};
}

# --- Candidate geometry --------------------------------------------------------
# Assisted geometry lands in doc.ingest.candidates as pending candidates; only
# accept promotes primitives into the sketch layer (with an optional correction),
# and discard drops them. Nothing else writes the sketch layer.
sub design_ingest_candidates {
	my ($doc) = @_;
	$doc = {} unless ref $doc eq 'HASH';
	my $ing = ref $doc->{'ingest'} eq 'HASH' ? $doc->{'ingest'} : {};
	my $list = ref $ing->{'candidates'} eq 'ARRAY' ? $ing->{'candidates'} : [];
	return { ok => 1, candidates => $list };
}

sub _ing_cand_index {
	my ($doc, $id) = @_;
	my $ing = ref $doc->{'ingest'} eq 'HASH' ? $doc->{'ingest'} : {};
	my $list = ref $ing->{'candidates'} eq 'ARRAY' ? $ing->{'candidates'} : [];
	for my $i (0 .. $#$list) {
		my $c = $list->[$i];
		return $i if ref $c eq 'HASH' && defined $c->{'id'} && "$c->{'id'}" eq "$id";
	}
	return -1;
}

sub design_ingest_candidate_add {
	my ($doc, $cand) = @_;
	$doc = {} unless ref $doc eq 'HASH';
	$cand = {} unless ref $cand eq 'HASH';
	my $out = _ing_deep($doc);
	my $ing = ref $out->{'ingest'} eq 'HASH' ? $out->{'ingest'} : {};
	my $list = ref $ing->{'candidates'} eq 'ARRAY' ? $ing->{'candidates'} : [];
	my $next = 1;
	foreach my $c (@$list) {
		next unless ref $c eq 'HASH' && defined $c->{'id'} && !ref $c->{'id'};
		$next = $1 + 1 if $c->{'id'} =~ /(\d+)\z/ && $1 + 1 > $next;
	}
	my $prims = ref $cand->{'primitives'} eq 'ARRAY' ? $cand->{'primitives'} : [];
	my $entry = {
		id => 'cand_' . $next,
		source => _ing_trim($cand->{'source'} // 'manual') || 'manual',
		status => 'pending',
		primitives => _ing_deep($prims),
		note => _ing_trim($cand->{'note'} // ''),
	};
	push @$list, $entry;
	$ing->{'candidates'} = $list;
	$out->{'ingest'} = $ing;
	return { ok => 1, candidate => $entry, document => $out };
}

sub design_ingest_candidate_discard {
	my ($doc, $id) = @_;
	$doc = {} unless ref $doc eq 'HASH';
	my $out = _ing_deep($doc);
	my $i = _ing_cand_index($out, $id);
	return { ok => 0, error => 'no_candidate', message => "there is no candidate '$id' on this design" } if $i < 0;
	my $list = $out->{'ingest'}->{'candidates'};
	my $entry = $list->[$i];
	return { ok => 0, error => 'already_resolved', message => "candidate '$id' is already $entry->{'status'}; nothing to discard" } if ($entry->{'status'} // '') ne 'pending';
	$entry->{'status'} = 'discarded';
	$list->[$i] = $entry;
	return { ok => 1, candidate => $entry, document => $out, note => 'candidate discarded; the sketch layer was not touched' };
}

# Accept a pending candidate into the sketch layer. A correction (replacement
# primitives, in mm) is accepted in the same call; the candidate is marked
# accepted (or corrected) with the ids the sketch solver assigned.
sub design_ingest_candidate_accept {
	my ($doc, $id, %a) = @_;
	$doc = {} unless ref $doc eq 'HASH';
	my $out = _ing_deep($doc);
	my $i = _ing_cand_index($out, $id);
	return { ok => 0, error => 'no_candidate', message => "there is no candidate '$id' on this design" } if $i < 0;
	my $entry = $out->{'ingest'}->{'candidates'}->[$i];
	return { ok => 0, error => 'already_resolved', message => "candidate '$id' is already $entry->{'status'}; nothing left to accept" } if ($entry->{'status'} // '') ne 'pending';
	my $corrected = ref $a{'primitives'} eq 'ARRAY' ? 1 : 0;
	my $prims = $corrected ? $a{'primitives'} : $entry->{'primitives'};
	my $val = design_ingest_validate_primitives($prims, $out->{'ingest'}->{'calibration'}, frame => 'mm');
	return { ok => 0, error => 'bad_correction', message => join('; ', map { $_->{'message'} } @{ $val->{'errors'} || [] }) || 'no usable primitives to accept' }
		unless $val->{'ok'};
	my $layers = ref $out->{'layers'} eq 'ARRAY' ? $out->{'layers'} : [];
	my $sketch;
	foreach my $layer (@$layers) {
		if (ref $layer eq 'HASH' && ($layer->{'kind'} // '') eq 'sketch') { $sketch = $layer; last; }
	}
	unless ($sketch) {
		$sketch = { kind => 'sketch', id => 'sketch_1', geometry => [], constraints => [] };
		push @$layers, $sketch;
		$out->{'layers'} = $layers;
	}
	my @ids;
	my $added = 0;
	foreach my $p (@{ $val->{'primitives'} }) {
		my $type = $p->{'type'};
		my %args;
		if ($type eq 'point') { %args = (x => $p->{'x'}, y => $p->{'y'}); }
		elsif ($type eq 'line') { %args = (from => $p->{'from'}, to => $p->{'to'}); }
		elsif ($type eq 'circle') { %args = (centre => $p->{'centre'}, radius => $p->{'radius'}); }
		elsif ($type eq 'arc') { %args = (centre => $p->{'centre'}, radius => $p->{'radius'}, start => $p->{'start'}, end => $p->{'end'}); }
		elsif ($type eq 'polyline') { %args = (points => $p->{'points'}); }
		my $res = eval { &subs::design_sketch_add($sketch, $type, %args) };
		next unless ref $res eq 'HASH' && $res->{'ok'};
		$sketch = $res->{'sketch'};
		push @ids, @{ $res->{'ids'} || [] };
		$added++;
	}
	return { ok => 0, error => 'nothing_added', message => 'the sketch solver refused every primitive in this candidate' } unless $added;
	foreach my $layer (@$layers) {
		next unless ref $layer eq 'HASH' && ($layer->{'kind'} // '') eq 'sketch';
		if (defined $layer->{'id'} && defined $sketch->{'id'} && "$layer->{'id'}" eq "$sketch->{'id'}") {
			%$layer = %$sketch;
			last;
		}
	}
	$out->{'layers'} = $layers;
	$entry->{'status'} = $corrected ? 'corrected' : 'accepted';
	$entry->{'accepted_ids'} = \@ids;
	$entry->{'primitives'} = $val->{'primitives'} if $corrected;
	$out->{'ingest'}->{'candidates'}->[$i] = $entry;
	return {
		ok => 1,
		candidate => $entry,
		ids => \@ids,
		document => $out,
		note => 'accepted into the sketch layer; undo with the sketch undo stack',
	};
}

# --- Optional vision read -----------------------------------------------------
# The vision-model read turns the underlay picture into candidate primitives in
# the calibrated frame. The model role is the house role config:
# 'visual_assistant' when set, else the Guide's 'help_assistant' role
# (subs::ai_role_models / ai_chat_role). Only the picture (crop) and the prompt
# go to the configured model; the reply is validated, never trusted.
sub _ing_role_model {
	my $role = 'visual_assistant';
	my ($primary) = eval { &subs::ai_role_models($role) };
	if (!defined $primary || !length $primary) {
		$role = 'help_assistant';
		($primary) = eval { &subs::ai_role_models($role) };
	}
	return ($role, defined $primary ? "$primary" : '');
}

sub design_ingest_vision_read {
	my ($doc, %a) = @_;
	$doc = {} unless ref $doc eq 'HASH';
	my $check = design_ingest_calibration_check($doc);
	return $check unless $check->{'calibrated'};
	my $calib = $check->{'calibration'};
	my $image = _ing_trim($a{'image'} // $a{'src'} // '');
	if (!length $image) {
		my $u = $doc->{'ingest'}->{'underlay'};
		$image = _ing_trim($u->{'src'} // '') if ref $u eq 'HASH';
	}
	return { ok => 0, error => 'no_image', message => 'add an underlay picture before asking the vision read' } unless length $image;
	my $note = _ing_trim($a{'prompt'} // $a{'question'} // '');
	my ($role, $model) = _ing_role_model();
	my $prompt = $VISION_PROMPT;
	$prompt .= ' The person adds: ' . substr($note, 0, 600) if length $note;
	$prompt .= sprintf(' Calibration: %.6f mm per pixel, rotation %.3f degrees; the picture is in the calibrated millimetre frame.',
		0 + ($calib->{'mm_per_px'} // 0), 0 + ($calib->{'rotation_deg'} // 0));
	my @messages = (
		{ role => 'system', content => 'You read a hand sketch for the JawnOS Design workbench and answer with JSON primitives only. ' . $PRIVACY_NOTE },
		{ role => 'user', content => [
			{ type => 'text', text => $prompt },
			{ type => 'image_url', image_url => { url => $image } },
		] },
	);
	my ($reply, $err);
	if (defined $a{'mock_reply'} || ref $a{'caller'} eq 'CODE') {
		$model = defined $a{'model'} && length "$a{'model'}" ? "$a{'model'}" : 'mock-vision';
		if (ref $a{'caller'} eq 'CODE') {
			($reply, $err) = eval { $a{'caller'}->($role, \@messages, '') };
			$err = "$@" if $@ && !$err;
		}
		else { $reply = $a{'mock_reply'}; $err = $a{'mock_error'}; }
	}
	else {
		($reply, $err) = eval { &subs::ai_chat_role($role, \@messages, '', {}) };
		$err = "$@" if $@ && !$err;
	}
	if ($err || !defined $reply) {
		return {
			ok => 0, error => 'model_unavailable',
			message => ($err || 'the vision model role returned nothing') . '; the deterministic trace works without a model',
			role => $role, model => $model, privacy => $PRIVACY_NOTE,
		};
	}
	my $decoded;
	if (ref $reply eq 'HASH' || ref $reply eq 'ARRAY') { $decoded = $reply; }
	else {
		my $text = "$reply";
		$text =~ s/\A\s*```(?:json)?\s*//i;
		$text =~ s/\s*```\s*\z//;
		my $start = index($text, '{');
		my $astart = index($text, '[');
		$start = $astart if $astart >= 0 && ($start < 0 || $astart < $start);
		$text = substr($text, $start) if $start > 0;
		$decoded = _ing_decode($text);
	}
	my $val = design_ingest_validate_primitives($decoded, $calib, frame => 'mm');
	if (!$val->{'ok'}) {
		return {
			ok => 0, error => 'bad_vision_reply',
			message => 'the vision model did not answer usable JSON primitives: ' . join('; ', map { $_->{'message'} } @{ $val->{'errors'} || [] }) . '; check the picture or trace it by hand',
			rejected => $val->{'rejected'} // 0,
			role => $role, model => $model, privacy => $PRIVACY_NOTE,
		};
	}
	my $cand = design_ingest_candidate_add($doc, {
		source => 'vision',
		primitives => $val->{'primitives'},
		note => 'vision read (' . $role . ') in the calibrated frame; review every dimension before accepting',
	});
	return {
		ok => 1,
		candidate => $cand->{'candidate'},
		document => $cand->{'document'},
		primitives => $val->{'primitives'},
		rejected => $val->{'rejected'} // 0,
		errors => $val->{'errors'} || [],
		role => $role, model => $model,
		privacy => $PRIVACY_NOTE,
		note => 'candidate geometry only: accept, correct or discard it; nothing is written to the sketch layer until you accept',
	};
}

# --- Dispatcher ----------------------------------------------------------------
# POST /manager/design/ingest: one dispatcher for slice 3. Ops: tools |
# underlay | calibrate | check | threshold | trace | validate | vision |
# candidates | accept | discard, plus a session uuid or a design document; a
# mutating op saves back to the shared project record when a session is given.
sub design_ingest_handle {
	my ($req) = @_;
	$req = {} unless ref $req eq 'HASH';
	my $op = lc(_ing_trim($req->{'op'} // 'tools'));
	$op = 'tools' unless length $op;
	if ($op eq 'tools') {
		my ($role, $model) = _ing_role_model();
		return {
			ok => 1,
			ops => [qw(tools underlay calibrate check threshold trace validate vision candidates accept discard)],
			primitives => [ sort keys %ING_PRIMITIVE ],
			role => $role, model => $model,
			max_primitives => $MAX_PRIMITIVES,
			privacy => $PRIVACY_NOTE,
			note => $TRACE_NOTE,
		};
	}
	if ($op eq 'threshold') {
		return design_ingest_threshold($req->{'grid'}, $req->{'threshold'});
	}
	if ($op eq 'calibrate' || $op eq 'calibration') {
		my $res = design_ingest_calibration($req->{'p1'}, $req->{'p2'}, $req->{'distance'} // $req->{'real_distance'}, %$req);
		return $res unless $res->{'ok'};
		if (ref $req->{'document'} eq 'HASH' || defined $req->{'session'}) {
			my $doc = _ing_doc($req);
			return { ok => 0, error => 'no_document', message => 'open or start a design first, then calibrate the underlay' } unless ref $doc eq 'HASH';
			my $stored = design_ingest_calibrate($doc, %$req);
			return $stored unless $stored->{'ok'};
			return _ing_finish($req, $stored, $stored->{'calibration'} ? (calibration => $stored->{'calibration'}) : ());
		}
		return $res;
	}
	my $doc = _ing_doc($req);
	if ($op eq 'validate') {
		my $calib = ref $req->{'calibration'} eq 'HASH' ? $req->{'calibration'}
			: (ref $doc eq 'HASH' && ref $doc->{'ingest'} eq 'HASH' ? $doc->{'ingest'}->{'calibration'} : undef);
		my %opt;
		$opt{'frame'} = $req->{'frame'} if defined $req->{'frame'};
		return design_ingest_validate_primitives($req->{'primitives'} // $req->{'raw'}, $calib, %opt);
	}
	my %DOC_OP = map { $_ => 1 } qw(underlay check trace vision candidates accept discard);
	if (!$DOC_OP{$op}) {
		return { ok => 0, error => 'unknown_op', message => "unknown ingest op '$op' (tools, underlay, calibrate, check, threshold, trace, validate, vision, candidates, accept, discard)" };
	}
	if ($op eq 'underlay') {
		my $res = design_ingest_underlay( ref $doc eq 'HASH' ? $doc : {}, %$req);
		return $res unless $res->{'ok'};
		return _ing_finish($req, $res, underlay => $res->{'underlay'});
	}
	return { ok => 0, error => 'no_document', message => 'open or start a design first (a session uuid or a design document is required)' } unless ref $doc eq 'HASH';
	if ($op eq 'check') {
		return design_ingest_calibration_check($doc);
	}
	if ($op eq 'candidates') {
		return design_ingest_candidates($doc);
	}
	if ($op eq 'trace') {
		my %opt = (tol_px => $req->{'tol_px'}, straighten_deg => $req->{'straighten_deg'}, close_tol_mm => $req->{'close_tol_mm'});
		$opt{'grid'} = $req->{'grid'} if ref $req->{'grid'} eq 'HASH';
		$opt{'polylines'} = $req->{'polylines'} if ref $req->{'polylines'} eq 'ARRAY';
		$opt{'threshold'} = $req->{'threshold'} if defined $req->{'threshold'};
		$opt{'snap_90'} = $req->{'snap_90'} if exists $req->{'snap_90'};
		$opt{'explode_lines'} = 1 if $req->{'explode_lines'};
		my $res = eval { design_ingest_trace($doc, %opt) };
		$res = { ok => 0, error => 'trace_failed', message => "$@" } if $@ || ref $res ne 'HASH';
		return $res unless $res->{'ok'};
		return _ing_finish($req, $res, candidate => $res->{'candidate'}, trace => $res->{'trace'});
	}
	if ($op eq 'vision') {
		my %opt;
		$opt{'image'} = $req->{'image'} if defined $req->{'image'} && !ref $req->{'image'};
		$opt{'prompt'} = $req->{'prompt'} if defined $req->{'prompt'};
		$opt{'model'} = $req->{'model'} if defined $req->{'model'} && !ref $req->{'model'};
		$opt{'mock_reply'} = $req->{'mock_reply'} if defined $req->{'mock_reply'};
		my $res = eval { design_ingest_vision_read($doc, %opt) };
		$res = { ok => 0, error => 'vision_failed', message => "$@" } if $@ || ref $res ne 'HASH';
		return $res unless $res->{'ok'};
		return _ing_finish($req, $res, candidate => $res->{'candidate'});
	}
	if ($op eq 'accept') {
		my $id = _ing_trim($req->{'id'} // $req->{'candidate'} // '');
		return { ok => 0, error => 'no_candidate', message => 'name the candidate to accept (id)' } unless length $id;
		my %opt;
		$opt{'primitives'} = $req->{'primitives'} if ref $req->{'primitives'} eq 'ARRAY';
		my $res = eval { design_ingest_candidate_accept($doc, $id, %opt) };
		$res = { ok => 0, error => 'accept_failed', message => "$@" } if $@ || ref $res ne 'HASH';
		return $res unless $res->{'ok'};
		return _ing_finish($req, $res, candidate => $res->{'candidate'}, ids => $res->{'ids'});
	}
	if ($op eq 'discard') {
		my $id = _ing_trim($req->{'id'} // $req->{'candidate'} // '');
		return { ok => 0, error => 'no_candidate', message => 'name the candidate to discard (id)' } unless length $id;
		my $res = design_ingest_candidate_discard($doc, $id);
		return $res unless $res->{'ok'};
		return _ing_finish($req, $res, candidate => $res->{'candidate'});
	}
	return { ok => 0, error => 'unknown_op', message => "unknown ingest op '$op'" };
}

sub _ing_doc {
	my ($req) = @_;
	if (ref $req->{'document'} eq 'HASH') { return $req->{'document'}; }
	my $session = defined $req->{'session'} && !ref $req->{'session'} ? "$req->{'session'}" : '';
	$session = '' unless $session =~ /\A[A-Za-z0-9_.-]{1,80}\z/;
	return undef unless length $session;
	my $loaded = eval { &subs::design_load($session) };
	return ref $loaded eq 'HASH' && ref $loaded->{'document'} eq 'HASH' ? $loaded->{'document'} : undef;
}

# Save a successful mutating op back to the shared project record when the
# request named a session, and fold the extra fields into the answer.
sub _ing_finish {
	my ($req, $res, %extra) = @_;
	my $session = defined $req->{'session'} && !ref $req->{'session'} ? "$req->{'session'}" : '';
	$session = '' unless $session =~ /\A[A-Za-z0-9_.-]{1,80}\z/;
	my $doc = $res->{'document'};
	if (length $session && ref $doc eq 'HASH') {
		my $saved = eval { &subs::design_save($session, $doc) };
		$doc = $saved->{'document'} if ref $saved eq 'HASH' && ref $saved->{'document'} eq 'HASH';
		$res->{'document'} = $doc;
		$res->{'saved'} = (ref $saved eq 'HASH' ? 1 : 0);
	}
	foreach my $k (keys %extra) {
		$res->{$k} = $extra{$k} if defined $extra{$k};
	}
	return $res;
}

1;
