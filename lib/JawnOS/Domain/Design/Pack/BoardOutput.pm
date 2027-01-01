package subs;

# Board outputs (slice 11): Gerber RS-274X per layer, Excellon drill, a
# fabricator-profile check, the enclosure generator (shell, lid, standoffs and
# port cutouts) with STL/3MF export, the assembly PDF, the BOM CSV and the
# packet that carries them together.
#
# Everything reads the board model through lib/JawnOS/Domain/Design/Pack/Board.pm
# (same package), so the model stays the single source of truth. The writers
# are deterministic: the same document produces byte-identical output.
# Loaded on demand by lib/JawnOS/Domain/Loader.pm.
use strict;
use warnings;
use utf8;

use IO::Compress::Zip;
use MIME::Base64 qw(encode_base64 decode_base64);

# ---- Gerber RS-274X --------------------------------------------------------
sub _board_gerber_coord {
	my ($mm) = @_;
	return sprintf( '%d', int( $mm * 10000 + ( $mm >= 0 ? 0.5 : -0.5 ) ) );
}

sub design_board_gerber {
	my ($doc) = @_;
	$doc = design_board_normalise($doc);
	my $board = _board_board($doc);
	my $bw = $board ? $board->{'props'}{'width_mm'} : 0;
	my $bh = $board ? $board->{'props'}{'height_mm'} : 0;
	my @pads = _board_all_pads($doc);
	my @traces = _board_entities( $doc, 'trace' );
	my $xy = sub {
		my ( $x, $y ) = @_;
		return 'X' . _board_gerber_coord($x) . 'Y' . _board_gerber_coord($y);
	};
	my $build = sub {
		my ( $layer, $fn ) = @_;
		my ( @ap_order, %ap, @ops );
		my $ap_id = sub {
			my ( $shape, $w, $h ) = @_;
			my $key = $shape . ':' . sprintf( '%.4f', $w ) . ( defined $h ? 'x' . sprintf( '%.4f', $h ) : '' );
			if ( !$ap{$key} ) {
				my $id = 10 + scalar @ap_order;
				my $a = { id => $id, shape => $shape, w => sprintf( '%.4f', $w ), h => defined $h ? sprintf( '%.4f', $h ) : undef };
				$ap{$key} = $a;
				push @ap_order, $a;
			}
			return 'D' . $ap{$key}{'id'};
		};
		$fn->( $ap_id, \@ops );
		my $out = "G04 JawnOS Design board - $layer*\n%FSLAX24Y24*%\n%MOMM*%\n%LPD*%\n";
		for my $a (@ap_order) {
			$out .= $a->{'shape'} eq 'R'
				? sprintf( "%%ADD%dR,%sX%s*%%\n", $a->{'id'}, $a->{'w'}, $a->{'h'} )
				: sprintf( "%%ADD%dC,%s*%%\n", $a->{'id'}, $a->{'w'} );
		}
		$out .= join( '', @ops );
		$out .= "M02*\n";
		return $out;
	};
	my @files;
	my $outline = $build->( 'outline', sub {
		my ( $ap_id, $ops ) = @_;
		my $d = $ap_id->( 'C', 0.1 );
		push @$ops, $d . "*\nG01*\n" . $xy->( 0, 0 ) . "D02*\n" . $xy->( $bw, 0 ) . "D01*\n"
			. $xy->( $bw, $bh ) . "D01*\n" . $xy->( 0, $bh ) . "D01*\n" . $xy->( 0, 0 ) . "D01*\n";
	} );
	push @files, { layer => 'outline', name => 'outline.gbr', content => $outline };
	for my $layer (qw(top bottom)) {
		my $content = $build->( "copper_$layer", sub {
			my ( $ap_id, $ops ) = @_;
			my $last = '';
			for my $tr ( grep { ( $_->{'props'}{'layer'} // '' ) eq $layer } @traces ) {
				my $d = $ap_id->( 'C', $tr->{'props'}{'width_mm'} );
				if ( $d ne $last ) { push @$ops, "$d*\n"; $last = $d; }
				my @p = @{ $tr->{'props'}{'points'} };
				push @$ops, $xy->( $p[0]{'x'}, $p[0]{'y'} ) . "D02*\n";
				for my $k ( 1 .. $#p ) { push @$ops, $xy->( $p[$k]{'x'}, $p[$k]{'y'} ) . "D01*\n"; }
			}
			for my $p (@pads) {
				my $d = $p->{'shape'} eq 'rect' ? $ap_id->( 'R', $p->{'w_mm'}, $p->{'h_mm'} ) : $ap_id->( 'C', $p->{'w_mm'} );
				if ( $d ne $last ) { push @$ops, "$d*\n"; $last = $d; }
				push @$ops, $xy->( $p->{'x'}, $p->{'y'} ) . "D03*\n";
			}
		} );
		push @files, { layer => "copper_$layer", name => "copper_$layer.gbr", content => $content };
	}
	my $silk = $build->( 'silkscreen', sub {
		my ( $ap_id, $ops ) = @_;
		my $d = $ap_id->( 'C', 0.15 );
		push @$ops, "$d*\n";
		for my $f ( _board_entities( $doc, 'footprint' ) ) {
			my @p = @{ $f->{'props'}{'pads'} || [] };
			next unless @p;
			my ( $x0, $y0, $x1, $y1 ) = ( $p[0]{'x'}, $p[0]{'y'}, $p[0]{'x'}, $p[0]{'y'} );
			for my $q (@p) {
				$x0 = $q->{'x'} if $q->{'x'} < $x0;
				$x1 = $q->{'x'} if $q->{'x'} > $x1;
				$y0 = $q->{'y'} if $q->{'y'} < $y0;
				$y1 = $q->{'y'} if $q->{'y'} > $y1;
			}
			$x0 -= 1;
			$y0 -= 1;
			$x1 += 1;
			$y1 += 1;
			push @$ops, $xy->( $x0, $y0 ) . "D02*\n" . $xy->( $x1, $y0 ) . "D01*\n"
				. $xy->( $x1, $y1 ) . "D01*\n" . $xy->( $x0, $y1 ) . "D01*\n" . $xy->( $x0, $y0 ) . "D01*\n";
		}
	} );
	push @files, { layer => 'silkscreen', name => 'silkscreen.gbr', content => $silk };
	return { ok => 1, files => \@files, layers => scalar @files };
}

sub design_board_gerber_parse {
	my ($content) = @_;
	$content = '' unless defined $content && !ref $content;
	my ( %ap, @draws, @flashes );
	my ( $cx, $cy, $cur_ap ) = ( 0, 0, '' );
	for my $line ( split /\n/, $content ) {
		if ( $line =~ /^%ADD(\d+)([A-Z]),([0-9.]+)(?:X([0-9.]+))?\*%/ ) {
			$ap{$1} = { shape => $2, w => 0 + $3, h => defined $4 ? 0 + $4 : undef };
		}
		elsif ( $line =~ /^D(\d+)\*$/ ) { $cur_ap = $1; }
		elsif ( $line =~ /^X(-?\d+)Y(-?\d+)D0([123])\*$/ ) {
			my ( $x, $y, $code ) = ( $1 / 10000, $2 / 10000, $3 );
			if ( $code == 2 ) { ( $cx, $cy ) = ( $x, $y ); }
			elsif ( $code == 1 ) {
				push @draws, { x1 => $cx, y1 => $cy, x2 => $x, y2 => $y, aperture => $cur_ap };
				( $cx, $cy ) = ( $x, $y );
			}
			else { push @flashes, { x => $x, y => $y, aperture => $cur_ap }; }
		}
	}
	return { ok => 1, apertures => \%ap, draws => \@draws, flashes => \@flashes };
}

sub design_board_gerber_check {
	my ($doc) = @_;
	my $g = design_board_gerber($doc);
	my $norm = design_board_normalise($doc);
	my @pads = _board_all_pads($norm);
	my @traces = _board_entities( $norm, 'trace' );
	my @layers;
	my $all = 1;
	for my $f ( @{ $g->{'files'} } ) {
		my $p = design_board_gerber_parse( $f->{'content'} );
		my $match = 1;
		if ( $f->{'layer'} eq 'outline' ) {
			$match = ( scalar( @{ $p->{'draws'} } ) == 4 && !@{ $p->{'flashes'} } ) ? 1 : 0;
		}
		elsif ( $f->{'layer'} =~ /^copper_(top|bottom)$/ ) {
			my $layer = $1;
			my @exp_pads = sort map { sprintf( '%.3f,%.3f', $_->{'x'}, $_->{'y'} ) } @pads;
			my @got_pads = sort map { sprintf( '%.3f,%.3f', $_->{'x'}, $_->{'y'} ) } @{ $p->{'flashes'} };
			my @segs;
			for my $tr ( grep { ( $_->{'props'}{'layer'} // '' ) eq $layer } @traces ) {
				my @pts = @{ $tr->{'props'}{'points'} };
				for my $k ( 0 .. $#pts - 1 ) {
					my @a = sort ( sprintf( '%.3f,%.3f', $pts[$k]{'x'}, $pts[$k]{'y'} ), sprintf( '%.3f,%.3f', $pts[ $k + 1 ]{'x'}, $pts[ $k + 1 ]{'y'} ) );
					push @segs, join( '~', @a );
				}
			}
			my @got_segs = map {
				my @a = sort ( sprintf( '%.3f,%.3f', $_->{'x1'}, $_->{'y1'} ), sprintf( '%.3f,%.3f', $_->{'x2'}, $_->{'y2'} ) );
				join( '~', @a );
			} @{ $p->{'draws'} };
			$match = ( join( '|', @exp_pads ) eq join( '|', @got_pads ) && join( '|', sort @segs ) eq join( '|', sort @got_segs ) ) ? 1 : 0;
		}
		$all = 0 unless $match;
		push @layers, { layer => $f->{'layer'}, name => $f->{'name'}, match => $match, parsed_flashes => scalar @{ $p->{'flashes'} }, parsed_draws => scalar @{ $p->{'draws'} } };
	}
	return { ok => 1, match => $all, layers => \@layers, files => scalar @{ $g->{'files'} } };
}

# ---- Excellon drill --------------------------------------------------------
sub design_board_drill {
	my ($doc) = @_;
	my $norm = design_board_normalise($doc);
	my @pads = _board_all_pads($norm);
	my @vias = _board_entities( $norm, 'via' );
	my @holes;
	for my $p (@pads) {
		next unless ( $p->{'drill_mm'} // 0 ) > 0;
		push @holes, { x => $p->{'x'}, y => $p->{'y'}, drill_mm => $p->{'drill_mm'}, id => $p->{'pi'} };
	}
	for my $v (@vias) {
		next unless ( $v->{'props'}{'drill_mm'} // 0 ) > 0;
		push @holes, { x => $v->{'props'}{'x'}, y => $v->{'props'}{'y'}, drill_mm => $v->{'props'}{'drill_mm'}, id => $v->{'id'} };
	}
	my %sizes = map { sprintf( '%.3f', $_->{'drill_mm'} ) => $_->{'drill_mm'} } @holes;
	my @sizes = sort { $a <=> $b } values %sizes;
	my ( %tool_for, @tools );
	for my $i ( 0 .. $#sizes ) {
		my $tn = 'T' . ( $i + 1 );
		$tool_for{ sprintf( '%.3f', $sizes[$i] ) } = $tn;
		push @tools, { tool => $tn, drill_mm => 0 + $sizes[$i], count => 0 };
	}
	my $out = "M48\n;JawnOS Design drill - board\nFMAT,2\nMETRIC,TZ\n";
	for my $t (@tools) { $out .= sprintf( "%sC%.3f\n", $t->{'tool'}, $t->{'drill_mm'} ); }
	$out .= "%\nG90\nG05\n";
	my %by_tool;
	for my $h (@holes) { push @{ $by_tool{ $tool_for{ sprintf( '%.3f', $h->{'drill_mm'} ) } } }, $h; }
	for my $t (@tools) {
		my $tn = $t->{'tool'};
		next unless $by_tool{$tn};
		$out .= "$tn\n";
		$out .= sprintf( "X%.3fY%.3f\n", $_->{'x'}, $_->{'y'} ) for @{ $by_tool{$tn} };
		$t->{'count'} = scalar @{ $by_tool{$tn} };
	}
	$out .= "M30\n";
	return { ok => 1, content => $out, tools => \@tools, holes => scalar @holes, bytes => length($out) };
}

sub design_board_drill_parse {
	my ($content) = @_;
	$content = '' unless defined $content && !ref $content;
	my %tools;
	my @holes;
	my $cur;
	for my $line ( split /\n/, $content ) {
		if ( $line =~ /^T(\d+)C([0-9.]+)\s*$/ ) { $tools{$1} = 0 + $2; }
		elsif ( $line =~ /^T(\d+)\s*$/ ) { $cur = $1; }
		elsif ( $line =~ /^X(-?[0-9.]+)Y(-?[0-9.]+)\s*$/ ) {
			next unless defined $cur;
			push @holes, { x => 0 + $1, y => 0 + $2, tool => $cur, drill_mm => $tools{$cur} };
		}
	}
	return { ok => 1, tools => \%tools, holes => \@holes };
}

sub design_board_drill_check {
	my ($doc) = @_;
	my $norm = design_board_normalise($doc);
	my $d = design_board_drill($norm);
	my $p = design_board_drill_parse( $d->{'content'} );
	my @exp = map { sprintf( '%.3f,%.3f,%.3f', $_->{'x'}, $_->{'y'}, $_->{'drill_mm'} ) }
		grep { ( $_->{'drill_mm'} // 0 ) > 0 } _board_all_pads($norm);
	push @exp, map { sprintf( '%.3f,%.3f,%.3f', $_->{'props'}{'x'}, $_->{'props'}{'y'}, $_->{'props'}{'drill_mm'} ) }
		grep { ( $_->{'props'}{'drill_mm'} // 0 ) > 0 } _board_entities( $norm, 'via' );
	my @got = map { sprintf( '%.3f,%.3f,%.3f', $_->{'x'}, $_->{'y'}, $_->{'drill_mm'} ) } @{ $p->{'holes'} };
	my $match = join( '|', sort @exp ) eq join( '|', sort @got ) ? 1 : 0;
	return { ok => 1, match => $match, expected => scalar @exp, parsed => scalar @got, tools => $p->{'tools'} };
}

# ---- fabricator rule profile ------------------------------------------------
sub design_board_fab_profile {
	return { name => '2layer-std', layers => 2, min_trace_mm => 0.15, min_space_mm => 0.15, min_drill_mm => 0.3, edge_clearance_mm => 0.5 };
}

sub design_board_fab_check {
	my ($doc, %opt) = @_;
	my $profile = design_board_fab_profile();
	my %args = (
		min_trace_mm => $profile->{'min_trace_mm'}, min_space_mm => $profile->{'min_space_mm'},
		min_drill_mm => $profile->{'min_drill_mm'}, edge_clearance_mm => $profile->{'edge_clearance_mm'},
	);
	$args{$_} = $opt{$_} for grep { defined $opt{$_} } keys %args;
	my $drc = design_board_drc( $doc, %args );
	return { ok => 1, passed => $drc->{'clean'} ? 1 : 0, results => $drc->{'results'}, counts => $drc->{'counts'}, profile => $profile };
}

# ---- enclosure generator ----------------------------------------------------
sub design_board_fp_height {
	my ($type) = @_;
	my %h = ( resistor => 4, capacitor => 10, diode => 4, led => 5, dip => 4, header => 8.5, jack => 11, switch => 5, relay => 15, terminal => 10 );
	return $h{ $type // '' } // 8;
}

sub design_board_port_spec {
	my ($type) = @_;
	my %s = (
		jack => { w => 12, h => 6 }, switch => { w => 8, h => 6 }, terminal => { w => 12, h => 8 },
		relay => { w => 22, h => 12 }, header => { w => 10, h => 3 }, led => { w => 3, h => 3 },
	);
	return $s{ $type // '' };
}

sub design_board_enclosure {
	my ($doc, %opt) = @_;
	$doc = design_board_normalise($doc);
	my $board = _board_board($doc);
	return { ok => 0, reason => 'the board needs an outline before an enclosure' } unless $board;
	my $bw = $board->{'props'}{'width_mm'};
	my $bh = $board->{'props'}{'height_mm'};
	my $wall = _board_num( $opt{'wall_mm'} );
	$wall = 2.4 unless defined $wall && $wall > 0;
	my $lid = _board_num( $opt{'lid_mm'} );
	$lid = 2.4 unless defined $lid && $lid > 0;
	my $clearance = _board_num( $opt{'clearance_mm'} );
	$clearance = 2 unless defined $clearance && $clearance >= 0;
	my $standoff_h = _board_num( $opt{'standoff_height_mm'} );
	$standoff_h = 3 unless defined $standoff_h && $standoff_h >= 0;
	my @fps = _board_entities( $doc, 'footprint' );
	my $max_h = 0;
	for my $f (@fps) {
		my $h = design_board_fp_height( $f->{'props'}{'type'} );
		$max_h = $h if $h > $max_h;
	}
	$max_h = 8 if $max_h <= 0;
	my $W = $bw + 2 * $wall;
	my $D = $bh + 2 * $wall;
	my $H = $standoff_h + $max_h + $clearance + $lid;
	my @standoffs;
	for my $c ( [ 4, 4 ], [ $bw - 4, 4 ], [ 4, $bh - 4 ], [ $bw - 4, $bh - 4 ] ) {
		push @standoffs, { x => $wall + $c->[0], y => $wall + $c->[1], height_mm => $standoff_h, diameter_mm => 4 };
	}
	my @cutouts;
	for my $f (@fps) {
		my $spec = design_board_port_spec( $f->{'props'}{'type'} );
		next unless $spec;
		my $x = $f->{'props'}{'x'};
		my $y = $f->{'props'}{'y'};
		my @edges = ( [ left => $x, $wall + $y ], [ right => $bw - $x, $wall + $y ], [ bottom => $y, $wall + $x ], [ top => $bh - $y, $wall + $x ] );
		my ($best) = sort { $a->[1] <=> $b->[1] } @edges;
		next unless $best->[1] <= 10;
		push @cutouts, {
			side => $best->[0], ref => $f->{'props'}{'ref'}, port_type => $f->{'props'}{'type'},
			center_mm => 0 + sprintf( '%.3g', $best->[2] ),
			width_mm => $spec->{'w'}, height_mm => $spec->{'h'},
			z_center_mm => 0 + sprintf( '%.3g', $standoff_h + $spec->{'h'} / 2 ),
			distance_to_edge_mm => 0 + sprintf( '%.3g', $best->[1] ),
		};
	}
	my @features = (
		{ kind => 'shell', outer => { w_mm => $W, d_mm => $D, h_mm => $H - $lid }, inner => { w_mm => $W - 2 * $wall, d_mm => $D - 2 * $wall, h_mm => $H - $lid - $wall }, wall_mm => $wall, bottom_mm => $wall },
		{ kind => 'lid', w_mm => $W, d_mm => $D, thickness_mm => $lid, z_mm => $H - $lid },
		( map { { kind => 'standoff', %{$_} } } @standoffs ),
		( map { { kind => 'cutout', %{$_} } } @cutouts ),
	);
	return {
		ok => 1,
		enclosure => {
			width_mm => 0 + sprintf( '%.4g', $W ), depth_mm => 0 + sprintf( '%.4g', $D ), height_mm => 0 + sprintf( '%.4g', $H ),
			wall_mm => $wall, lid_mm => $lid, bottom_mm => $wall, clearance_mm => $clearance,
			standoff_height_mm => $standoff_h, component_height_mm => $max_h,
			standoffs => \@standoffs, cutouts => \@cutouts, features => \@features,
			board => { width_mm => $bw, height_mm => $bh },
		},
	};
}

sub design_board_enclosure_mesh {
	my ($doc, %opt) = @_;
	my $enc = design_board_enclosure( $doc, %opt );
	return { ok => 0, reason => $enc->{'reason'} } unless $enc->{'ok'};
	my $e = $enc->{'enclosure'};
	my ( $W, $D, $H, $wall, $lid ) = ( $e->{'width_mm'}, $e->{'depth_mm'}, $e->{'height_mm'}, $e->{'wall_mm'}, $e->{'lid_mm'} );
	my $shell_top = $H - $lid;
	my ( @verts, @tris );
	my $quad = sub {
		my ( $a, $b, $c, $d ) = @_;
		my $i = scalar @verts;
		push @verts, $a, $b, $c, $d;
		push @tris, [ $i, $i + 1, $i + 2 ], [ $i, $i + 2, $i + 3 ];
	};
	my $box = sub {
		my ( $x0, $y0, $z0, $x1, $y1, $z1 ) = @_;
		$quad->( [ $x0, $y0, $z0 ], [ $x0, $y1, $z0 ], [ $x1, $y1, $z0 ], [ $x1, $y0, $z0 ] );
		$quad->( [ $x0, $y0, $z1 ], [ $x1, $y0, $z1 ], [ $x1, $y1, $z1 ], [ $x0, $y1, $z1 ] );
		$quad->( [ $x0, $y0, $z0 ], [ $x1, $y0, $z0 ], [ $x1, $y0, $z1 ], [ $x0, $y0, $z1 ] );
		$quad->( [ $x1, $y1, $z0 ], [ $x0, $y1, $z0 ], [ $x0, $y1, $z1 ], [ $x1, $y1, $z1 ] );
		$quad->( [ $x0, $y0, $z0 ], [ $x0, $y0, $z1 ], [ $x0, $y1, $z1 ], [ $x0, $y1, $z0 ] );
		$quad->( [ $x1, $y0, $z1 ], [ $x1, $y0, $z0 ], [ $x1, $y1, $z0 ], [ $x1, $y1, $z1 ] );
	};
	# hollow shell: outer bottom and sides, inner bottom and sides, top rim
	$quad->( [ 0, 0, 0 ], [ 0, $D, 0 ], [ $W, $D, 0 ], [ $W, 0, 0 ] );
	$quad->( [ 0, 0, 0 ], [ $W, 0, 0 ], [ $W, 0, $shell_top ], [ 0, 0, $shell_top ] );
	$quad->( [ $W, 0, 0 ], [ $W, $D, 0 ], [ $W, $D, $shell_top ], [ $W, 0, $shell_top ] );
	$quad->( [ $W, $D, 0 ], [ 0, $D, 0 ], [ 0, $D, $shell_top ], [ $W, $D, $shell_top ] );
	$quad->( [ 0, $D, 0 ], [ 0, 0, 0 ], [ 0, 0, $shell_top ], [ 0, $D, $shell_top ] );
	$quad->( [ $wall, $wall, $wall ], [ $W - $wall, $wall, $wall ], [ $W - $wall, $D - $wall, $wall ], [ $wall, $D - $wall, $wall ] );
	$quad->( [ $wall, $wall, $wall ], [ $wall, $wall, $shell_top ], [ $W - $wall, $wall, $shell_top ], [ $W - $wall, $wall, $wall ] );
	$quad->( [ $W - $wall, $wall, $wall ], [ $W - $wall, $wall, $shell_top ], [ $W - $wall, $D - $wall, $shell_top ], [ $W - $wall, $D - $wall, $wall ] );
	$quad->( [ $W - $wall, $D - $wall, $wall ], [ $W - $wall, $D - $wall, $shell_top ], [ $wall, $D - $wall, $shell_top ], [ $wall, $D - $wall, $wall ] );
	$quad->( [ $wall, $D - $wall, $wall ], [ $wall, $D - $wall, $shell_top ], [ $wall, $wall, $shell_top ], [ $wall, $wall, $wall ] );
	$quad->( [ 0, 0, $shell_top ], [ $W, 0, $shell_top ], [ $W, $wall, $shell_top ], [ 0, $wall, $shell_top ] );
	$quad->( [ $W, 0, $shell_top ], [ $W, $D, $shell_top ], [ $W - $wall, $D, $shell_top ], [ $W - $wall, $wall, $shell_top ] );
	$quad->( [ $W, $D, $shell_top ], [ 0, $D, $shell_top ], [ 0, $D - $wall, $shell_top ], [ $W - $wall, $D - $wall, $shell_top ] );
	$quad->( [ 0, $D, $shell_top ], [ 0, 0, $shell_top ], [ $wall, 0, $shell_top ], [ $wall, $D - $wall, $shell_top ] );
	# lid
	$box->( 0, 0, $shell_top, $W, $D, $H );
	# standoffs
	for my $s ( @{ $e->{'standoffs'} } ) {
		my $r = ( $s->{'diameter_mm'} || 4 ) / 2;
		$box->( $s->{'x'} - $r, $s->{'y'} - $r, $wall, $s->{'x'} + $r, $s->{'y'} + $r, $wall + ( $s->{'height_mm'} || 0 ) );
	}
	return {
		ok => 1, width_mm => $W, depth_mm => $D, height_mm => $H,
		vertices => \@verts, triangles => \@tris,
		triangle_count => scalar @tris, vertex_count => scalar @verts,
		enclosure => $e,
	};
}

sub design_board_stl {
	my ($doc, %opt) = @_;
	my $m = design_board_enclosure_mesh( $doc, %opt );
	return { ok => 0, reason => $m->{'reason'} || 'no mesh' } unless $m->{'ok'};
	my @t = @{ $m->{'triangles'} };
	my @v = @{ $m->{'vertices'} };
	my $data = pack( 'a80 V', 'JawnOS Design enclosure', scalar @t );
	for my $tri (@t) {
		my ( $p, $q, $r ) = map { $v[$_] } @{$tri};
		my ( $ux, $uy, $uz ) = ( $q->[0] - $p->[0], $q->[1] - $p->[1], $q->[2] - $p->[2] );
		my ( $vx, $vy, $vz ) = ( $r->[0] - $p->[0], $r->[1] - $p->[1], $r->[2] - $p->[2] );
		my ( $nx, $ny, $nz ) = ( $uy * $vz - $uz * $vy, $uz * $vx - $ux * $vz, $ux * $vy - $uy * $vx );
		my $len = sqrt( $nx * $nx + $ny * $ny + $nz * $nz ) || 1;
		$data .= pack( 'f<*', $nx / $len, $ny / $len, $nz / $len, @$p, @$q, @$r ) . pack( 'v', 0 );
	}
	return { ok => 1, format => 'stl', filename => 'enclosure.stl', bytes => length($data), triangles => scalar @t, content_base64 => encode_base64( $data, '' ) };
}

sub design_board_3mf {
	my ($doc, %opt) = @_;
	my $m = design_board_enclosure_mesh( $doc, %opt );
	return { ok => 0, reason => $m->{'reason'} || 'no mesh' } unless $m->{'ok'};
	my $verts = join( '', map { sprintf( '<vertex x="%.4f" y="%.4f" z="%.4f"/>', @{$_} ) } @{ $m->{'vertices'} } );
	my $tris = join( '', map { sprintf( '<triangle v1="%d" v2="%d" v3="%d"/>', @{$_} ) } @{ $m->{'triangles'} } );
	my $model = '<?xml version="1.0" encoding="UTF-8"?>' . "\n"
		. '<model unit="millimeter" xmlns="http://schemas.microsoft.com/3dmanufacturing/core/2015/02"><resources><object id="1" type="model"><mesh><vertices>'
		. $verts . '</vertices><triangles>' . $tris . '</triangles></mesh></object></resources><build><item objectid="1"/></build></model>';
	my $ct = '<?xml version="1.0" encoding="UTF-8"?>' . "\n"
		. '<Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types"><Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/><Default Extension="model" ContentType="application/vnd.ms-package.3dmanufacturing-3dmodel+xml"/></Types>';
	my $rels = '<?xml version="1.0" encoding="UTF-8"?>' . "\n"
		. '<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships"><Relationship Target="/3D/3dmodel.model" Id="rel0" Type="http://schemas.microsoft.com/3dmanufacturing/2013/01/3dmodel"/></Relationships>';
	my $buf;
	my $ok = eval {
		my $z = IO::Compress::Zip->new( \$buf, Name => '[Content_Types].xml', Level => 0 ) or die $IO::Compress::Zip::ZipError;
		$z->print($ct);
		$z->newStream( Name => '_rels/.rels', Level => 0 ) or die $IO::Compress::Zip::ZipError;
		$z->print($rels);
		$z->newStream( Name => '3D/3dmodel.model', Level => 0 ) or die $IO::Compress::Zip::ZipError;
		$z->print($model);
		$z->close();
		1;
	};
	return { ok => 0, reason => "could not write the 3MF zip: $@" } unless $ok;
	return { ok => 1, format => '3mf', filename => 'enclosure.3mf', bytes => length($buf), triangles => $m->{'triangle_count'}, content_base64 => encode_base64( $buf, '' ) };
}

# ---- assembly drawing, BOM CSV and packet ----------------------------------
sub _board_pdf {
	my (@lines) = @_;
	my $content = "BT\n/F1 11 Tf\n50 800 Td\n14 TL\n";
	for my $l (@lines) {
		my $t = "$l";
		$t =~ s/[^\x20-\x7e]/ /g;
		$t =~ s/([\\()])/\\$1/g;
		$content .= "($t) Tj T*\n";
	}
	$content .= "ET\n";
	my @objs = (
		'<< /Type /Catalog /Pages 2 0 R >>',
		'<< /Type /Pages /Kids [3 0 R] /Count 1 >>',
		'<< /Type /Page /Parent 2 0 R /MediaBox [0 0 595 842] /Resources << /Font << /F1 4 0 R >> >> /Contents 5 0 R >>',
		'<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>',
		"<< /Length " . length($content) . " >>\nstream\n" . $content . "endstream",
	);
	my $pdf = "%PDF-1.4\n";
	my @off = (0);
	my $i = 0;
	for my $o (@objs) {
		$i++;
		push @off, length($pdf);
		$pdf .= "$i 0 obj\n$o\nendobj\n";
	}
	my $xref = length($pdf);
	$pdf .= 'xref' . "\n0 " . ( scalar @objs + 1 ) . "\n0000000000 65535 f \n";
	for my $k ( 1 .. $#off ) { $pdf .= sprintf( "%010d 00000 n \n", $off[$k] ); }
	$pdf .= 'trailer' . "\n<< /Size " . ( scalar @objs + 1 ) . " /Root 1 0 R >>\nstartxref\n$xref\n%%EOF\n";
	return $pdf;
}

sub design_board_assembly {
	my ($doc, %opt) = @_;
	$doc = design_board_normalise($doc);
	my $board = _board_board($doc);
	my @lines;
	push @lines, 'JawnOS Design - board assembly drawing';
	push @lines, 'Board: ' . ( $board ? $board->{'props'}{'width_mm'} . ' x ' . $board->{'props'}{'height_mm'} . ' mm, profile ' . ( $board->{'props'}{'profile'} // '2layer' ) : 'no board outline' );
	push @lines, '';
	push @lines, 'Parts (top silkscreen):';
	for my $f ( sort { ( $a->{'props'}{'ref'} // '' ) cmp ( $b->{'props'}{'ref'} // '' ) } _board_entities( $doc, 'footprint' ) ) {
		my $ref = $f->{'props'}{'ref'} || $f->{'id'};
		my @nets = map { ( $_->{'number'} // '' ) . ':' . ( length( $_->{'net'} // '' ) ? $_->{'net'} : '-' ) } @{ $f->{'props'}{'pads'} || [] };
		push @lines, sprintf( '  %-5s %-12s at (%.2f, %.2f) mm rot %s  pads %s', $ref, $f->{'props'}{'type'}, $f->{'props'}{'x'}, $f->{'props'}{'y'}, $f->{'props'}{'rotation'}, join( ' ', @nets ) );
	}
	push @lines, '';
	my $conn = design_board_connectivity($doc);
	push @lines, 'Nets: ' . join( ', ', map { $_->{'net'} . ' (' . ( $_->{'routed'} ? 'routed' : $_->{'components'} . ' parts' ) . ')' } @{ $conn->{'nets'} } );
	push @lines, 'Traces: ' . scalar( _board_entities( $doc, 'trace' ) ) . '; vias: ' . scalar( _board_entities( $doc, 'via' ) );
	push @lines, '';
	push @lines, 'Assumptions: through-hole 2-layer board; copper is labelled by net; verify the Gerbers and BOM with the fabricator before ordering. Not a fabrication sign-off.';
	my $pdf = _board_pdf(@lines);
	return { ok => 1, content => $pdf, bytes => length($pdf), lines => scalar @lines };
}

sub design_board_bom_csv {
	my ($doc) = @_;
	my $bom = design_board_bom($doc);
	my $csv = "refs,type,title,quantity\n";
	for my $it ( @{ $bom->{'items'} } ) {
		my $refs = join( ' ', @{ $it->{'refs'} } );
		$csv .= '"' . $refs . '",' . $it->{'type'} . ',"' . $it->{'title'} . '",' . $it->{'quantity'} . "\n";
	}
	return { ok => 1, content => $csv, bytes => length($csv), rows => scalar @{ $bom->{'items'} } };
}

sub design_board_packet {
	my ($doc, %opt) = @_;
	my $g = design_board_gerber($doc);
	my $dr = design_board_drill($doc);
	my $csv = design_board_bom_csv($doc);
	my $asm = design_board_assembly( $doc, %opt );
	my $stl = design_board_stl( $doc, %opt );
	my $tmf = design_board_3mf( $doc, %opt );
	my $zipbuf;
	my $zok = eval {
		my @members = ( ( map { [ $_->{'name'}, $_->{'content'} ] } @{ $g->{'files'} } ), [ 'drill.xln', $dr->{'content'} ] );
		my $z = IO::Compress::Zip->new( \$zipbuf, Name => $members[0][0], Level => 0 ) or die $IO::Compress::Zip::ZipError;
		$z->print( $members[0][1] );
		for my $m ( @members[ 1 .. $#members ] ) {
			$z->newStream( Name => $m->[0], Level => 0 ) or die $IO::Compress::Zip::ZipError;
			$z->print( $m->[1] );
		}
		$z->close();
		1;
	};
	my @files;
	if ($zok) { push @files, { name => 'gerber.zip', format => 'zip', bytes => length($zipbuf), content_base64 => encode_base64( $zipbuf, '' ) }; }
	for my $f ( @{ $g->{'files'} } ) {
		push @files, { name => $f->{'name'}, format => 'gerber', bytes => length( $f->{'content'} ), content => $f->{'content'} };
	}
	push @files, { name => 'drill.xln', format => 'excellon', bytes => $dr->{'bytes'}, content => $dr->{'content'} };
	push @files, { name => 'bom.csv', format => 'csv', bytes => $csv->{'bytes'}, content => $csv->{'content'} };
	push @files, { name => 'assembly.pdf', format => 'pdf', bytes => $asm->{'bytes'}, content => $asm->{'content'} };
	push @files, { name => 'enclosure.stl', format => 'stl', bytes => $stl->{'bytes'}, content_base64 => $stl->{'content_base64'} } if $stl->{'ok'};
	push @files, { name => 'enclosure.3mf', format => '3mf', bytes => $tmf->{'bytes'}, content_base64 => $tmf->{'content_base64'} } if $tmf->{'ok'};
	my $board = _board_board($doc);
	my @assumptions = (
		'2-layer fabricator profile: minimum trace 0.15 mm, minimum space 0.15 mm, minimum drill 0.3 mm, edge clearance 0.5 mm',
		'Connectivity and DRC are checked from copper geometry and net labels; DRC checks manufacturing rules, not electrical correctness',
		'The enclosure is generated from the board outline, component heights and declared ports; fit a prototype before production',
		'Not a fabrication sign-off: review the Gerbers, drill, BOM and assembly drawing with the fabricator before ordering',
	);
	my $notes = join( "\n",
		'JawnOS Design board build notes',
		'Board: ' . ( $board ? $board->{'props'}{'width_mm'} . ' x ' . $board->{'props'}{'height_mm'} . ' mm' : 'none' ),
		'Files: ' . join( ', ', map { $_->{'name'} } @files ),
		'Assumptions:',
		( map { ' - ' . $_ } @assumptions ),
	) . "\n";
	push @files, { name => 'build_notes.txt', format => 'text', bytes => length($notes), content => $notes };
	return {
		ok => 1, files => \@files, assumptions => \@assumptions,
		counts => { files => scalar @files, gerber_layers => scalar @{ $g->{'files'} }, drills => $dr->{'holes'}, triangles => $stl->{'triangles'} || 0 },
	};
}

1;
