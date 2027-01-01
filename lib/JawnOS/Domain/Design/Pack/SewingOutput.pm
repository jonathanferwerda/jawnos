#!/usr/bin/perl
package subs;

# Design slice 14: the sewing pattern packet and the 3D preview. A garment
# design's pieces export as a tiled A4/Letter PDF at 1:1 with overlap, crop
# marks and a 100 mm scale check bar, as SVG (1:1 mm), as DXF R12 (LINE
# entities on the CUT and STITCH layers), as an AAMA/ASTM D6673-style text
# file, as a fabric cut list with yardage and as a plain assembly instruction
# sheet. The 3D preview builds a simple mannequin from the measurements and
# lays the pieces over it as a static approximate drape: a visual, never a fit
# guarantee. Loaded on demand by lib/JawnOS/Domain/Loader.pm.
use strict;
use warnings;
use utf8;
use Digest::SHA qw(sha256_hex);
use JawnOS::PDF ();

my $SEWOUT_MM_PT = 72 / 25.4;
my $SEWOUT_YARD_MM = 914.4;
my $SEWOUT_PI = 3.14159265358979;
my @SEWOUT_NOTES = (
	'These pattern pieces are drafted deterministically from body measurements and a block, not graded commercial pattern pieces.',
	'Print the tiled PDF at 100 percent and check the 100 mm scale bar before cutting.',
	'The 3D preview is a static approximate drape: a visual, not a fit guarantee.',
);

sub _sewout_num {
	my ( $v, $default ) = @_;
	return $default unless defined $v && !ref $v;
	my $s = "$v";
	return $default unless $s =~ /\A[+-]?(?:\d+\.?\d*|\.\d+)\z/;
	return 0 + $s;
}

sub _sewout_text {
	my ($v) = @_;
	return '' unless defined $v && !ref $v;
	my $s = "$v";
	$s =~ s/\r?\n/ /g;
	$s =~ s/^\s+|\s+$//g;
	return $s;
}

sub _sewout_xml {
	my ($v) = @_;
	my $s = _sewout_text($v);
	$s =~ s/&/&amp;/g;
	$s =~ s/</&lt;/g;
	$s =~ s/>/&gt;/g;
	$s =~ s/"/&quot;/g;
	$s =~ s/'/&#39;/g;
	return $s;
}

sub _sewout_csv {
	my ($v) = @_;
	my $s = defined $v ? "$v" : '';
	if ( $s =~ /[",\r\n]/ ) {
		$s =~ s/"/""/g;
		return '"' . $s . '"';
	}
	return $s;
}

sub _sewout_attr {
	my ( $attrs, $name ) = @_;
	return undef unless defined $attrs && defined $name;
	return $1 if $attrs =~ /\b\Q$name\E="([^"]*)"/;
	return undef;
}

sub _sewout_svg_xy {
	my ( $pt, $b, $pad ) = @_;
	return ( $pt->{'x'} - $b->{'x0'} + $pad, $pt->{'y'} - $b->{'y0'} + $pad );
}

# Every pattern piece in the design: its stitch outline and the cut outline
# (the stitch outline offset by the seam allowance), plus its bbox in mm.
sub design_sewing_export_pieces {
	my ($doc) = @_;
	$doc = design_sewing_normalise($doc);
	my @rows;
	for my $p ( sort { $a->{'id'} cmp $b->{'id'} } _sewing_entities( $doc, 'piece' ) ) {
		my $props = $p->{'props'};
		my $outline = ref $props->{'outline'} eq 'ARRAY' ? $props->{'outline'} : [];
		next unless scalar @{$outline} >= 3;
		my $sa = $props->{'seam_allowance_mm'} // 0;
		my $cut = $sa > 0 ? design_sewing_offset_polygon( $outline, $sa ) : $outline;
		$cut = $outline unless ref $cut eq 'ARRAY' && scalar @{$cut} >= 3;
		my $bb = _sewing_bbox($cut);
		push @rows, {
			id => $p->{'id'},
			name => ( defined $props->{'name'} && length "$props->{'name'}" ? "$props->{'name'}" : $p->{'id'} ),
			block => ( $props->{'block'} // '' ),
			cut_count => ( $props->{'cut_count'} || 1 ),
			fold => ( $props->{'fold'} // 'none' ),
			seam_allowance_mm => $sa,
			outline => $outline,
			cut => $cut,
			grainline => $props->{'grainline'},
			notches => ( ref $props->{'notches'} eq 'ARRAY' ? $props->{'notches'} : [] ),
			labels => ( ref $props->{'labels'} eq 'ARRAY' ? $props->{'labels'} : [] ),
			bbox => $bb,
			width_mm => 0 + sprintf( '%.4g', $bb->{'w'} ),
			height_mm => 0 + sprintf( '%.4g', $bb->{'h'} ),
			cut_area_m2 => 0 + sprintf( '%.6g', _sewing_area($cut) / 1e6 ),
		};
	}
	return @rows;
}

sub design_sewing_pattern_bounds {
	my ($doc) = @_;
	my @pieces = design_sewing_export_pieces($doc);
	my ( $x0, $y0, $x1, $y1 );
	for my $p (@pieces) {
		for my $pt ( @{ $p->{'cut'} } ) {
			$x0 = $pt->{'x'} if !defined $x0 || $pt->{'x'} < $x0;
			$y0 = $pt->{'y'} if !defined $y0 || $pt->{'y'} < $y0;
			$x1 = $pt->{'x'} if !defined $x1 || $pt->{'x'} > $x1;
			$y1 = $pt->{'y'} if !defined $y1 || $pt->{'y'} > $y1;
		}
	}
	$x0 = 0 unless defined $x0;
	$y0 = 0 unless defined $y0;
	$x1 = $x0 unless defined $x1;
	$y1 = $y0 unless defined $y1;
	return { x0 => $x0, y0 => $y0, x1 => $x1, y1 => $y1, w => $x1 - $x0, h => $y1 - $y0 };
}

# 1:1 mm SVG: the cut and stitch outlines per piece as polygons, the
# grainline, notches and labels, and a 100 mm scale bar.
sub design_sewing_export_svg {
	my ( $doc, %opt ) = @_;
	$doc = design_sewing_normalise($doc);
	my $name = _sewout_text( $doc->{'name'} ) || 'Pattern';
	my @pieces = design_sewing_export_pieces($doc);
	my $b = design_sewing_pattern_bounds($doc);
	my $pad = 10;
	my $w = $b->{'w'} + $pad * 2;
	my $h = $b->{'h'} + $pad * 2;
	my @out;
	push @out, '<?xml version="1.0" encoding="UTF-8"?>';
	push @out, sprintf( '<svg xmlns="http://www.w3.org/2000/svg" width="%.2fmm" height="%.2fmm" viewBox="0 0 %.2f %.2f" class="design_sewing_svg" data-units="mm" data-scale="1:1">', $w, $h, $w, $h );
	push @out, '<title>' . _sewout_xml($name) . ' pattern</title>';
	for my $p (@pieces) {
		my $pid = _sewout_xml( $p->{'id'} );
		my $cut_pts = join( ' ', map { sprintf( '%.2f,%.2f', _sewout_svg_xy( $_, $b, $pad ) ) } @{ $p->{'cut'} } );
		my $out_pts = join( ' ', map { sprintf( '%.2f,%.2f', _sewout_svg_xy( $_, $b, $pad ) ) } @{ $p->{'outline'} } );
		push @out, sprintf( '<polygon data-piece="%s" data-layer="cut" data-cut-count="%d" points="%s"/>', $pid, $p->{'cut_count'}, $cut_pts );
		push @out, sprintf( '<polygon data-piece="%s" data-layer="stitch" data-cut-count="%d" points="%s"/>', $pid, $p->{'cut_count'}, $out_pts );
		if ( ref $p->{'grainline'} eq 'HASH' && ref $p->{'grainline'}{'from'} eq 'HASH' && ref $p->{'grainline'}{'to'} eq 'HASH' ) {
			my ( $gx1, $gy1 ) = _sewout_svg_xy( $p->{'grainline'}{'from'}, $b, $pad );
			my ( $gx2, $gy2 ) = _sewout_svg_xy( $p->{'grainline'}{'to'}, $b, $pad );
			push @out, sprintf( '<line data-piece="%s" data-layer="grainline" x1="%.2f" y1="%.2f" x2="%.2f" y2="%.2f"/>', $pid, $gx1, $gy1, $gx2, $gy2 );
		}
		for my $n ( @{ $p->{'notches'} } ) {
			my ( $nx, $ny ) = _sewout_svg_xy( $n, $b, $pad );
			push @out, sprintf( '<circle data-piece="%s" data-layer="notch" cx="%.2f" cy="%.2f" r="1.5"/>', $pid, $nx, $ny );
		}
		my @labels = @{ $p->{'labels'} };
		push @labels, { x => ( $p->{'bbox'}{'x0'} + $p->{'bbox'}{'x1'} ) / 2, y => ( $p->{'bbox'}{'y0'} + $p->{'bbox'}{'y1'} ) / 2, text => $p->{'name'} . ' x' . $p->{'cut_count'} } unless @labels;
		for my $l (@labels) {
			next unless ref $l eq 'HASH';
			my ( $lx, $ly ) = _sewout_svg_xy( $l, $b, $pad );
			push @out, sprintf( '<text data-piece="%s" data-layer="label" x="%.2f" y="%.2f">%s</text>', $pid, $lx, $ly, _sewout_xml( $l->{'text'} // $p->{'name'} ) );
		}
	}
	push @out, sprintf( '<line class="scale_bar" x1="%d" y1="%.2f" x2="%d" y2="%.2f" stroke="#000" stroke-width="0.5"/>', $pad, $h - 5, $pad + 100, $h - 5 );
	push @out, sprintf( '<text class="scale_bar_label" x="%.2f" y="%.2f">100 mm</text>', $pad + 104, $h - 4 );
	push @out, '</svg>';
	my $svg = join( "\n", @out ) . "\n";
	return { ok => 1, format => 'svg', svg => $svg, byte_length => length $svg, sha256 => sha256_hex($svg), width_mm => $w, height_mm => $h, piece_count => scalar @pieces, filename => 'pattern.svg' };
}

sub design_sewing_svg_parse {
	my ($svg) = @_;
	$svg = '' unless defined $svg;
	my @polygons;
	while ( $svg =~ /<polygon\b([^>]*)\/?>/g ) {
		my $attrs = $1;
		my $piece = _sewout_attr( $attrs, 'data-piece' );
		my $layer = _sewout_attr( $attrs, 'data-layer' );
		my $points = _sewout_attr( $attrs, 'points' );
		my @pts;
		for my $pair ( split /\s+/, defined $points ? $points : '' ) {
			next unless $pair =~ /\A([+-]?\d+(?:\.\d+)?),([+-]?\d+(?:\.\d+)?)\z/;
			push @pts, [ 0 + $1, 0 + $2 ];
		}
		push @polygons, { piece => ( defined $piece ? $piece : '' ), layer => ( defined $layer ? $layer : '' ), points => \@pts };
	}
	return { ok => 1, polygons => \@polygons, polygon_count => scalar @polygons };
}

sub design_sewing_svg_check {
	my ($doc) = @_;
	$doc = design_sewing_normalise($doc);
	my $svg = design_sewing_export_svg($doc);
	my $parsed = design_sewing_svg_parse( $svg->{'svg'} );
	my $b = design_sewing_pattern_bounds($doc);
	my $pad = 10;
	my @pieces = design_sewing_export_pieces($doc);
	my %cut = map { ( $_->{'piece'} => $_ ) } grep { $_->{'layer'} eq 'cut' } @{ $parsed->{'polygons'} };
	my %stitch = map { ( $_->{'piece'} => $_ ) } grep { $_->{'layer'} eq 'stitch' } @{ $parsed->{'polygons'} };
	my @mismatches;
	for my $p (@pieces) {
		my $c = $cut{ $p->{'id'} };
		my $s = $stitch{ $p->{'id'} };
		if ( !$c ) { push @mismatches, "piece $p->{'id'} has no cut polygon"; next; }
		if ( !$s ) { push @mismatches, "piece $p->{'id'} has no stitch polygon"; }
		if ( scalar @{ $c->{'points'} } != scalar @{ $p->{'cut'} } ) {
			push @mismatches, "piece $p->{'id'} cut polygon has " . scalar( @{ $c->{'points'} } ) . ' points, want ' . scalar( @{ $p->{'cut'} } );
			next;
		}
		for my $i ( 0 .. $#{ $p->{'cut'} } ) {
			my ( $ex, $ey ) = _sewout_svg_xy( $p->{'cut'}[$i], $b, $pad );
			my $got = $c->{'points'}[$i];
			if ( abs( $got->[0] - $ex ) > 0.02 || abs( $got->[1] - $ey ) > 0.02 ) {
				push @mismatches, "piece $p->{'id'} cut point $i is $got->[0],$got->[1] want $ex,$ey";
				last;
			}
		}
	}
	return { ok => ( scalar @mismatches ? 0 : 1 ), piece_count => scalar @pieces, cut_polygons => scalar keys %cut, stitch_polygons => scalar keys %stitch, mismatches => \@mismatches };
}

1;

# DXF R12 ASCII: one LINE per polygon edge on the CUT layer (the cut outline)
# and the STITCH layer (the stitch outline), shifted so the pattern starts at
# 0,0.
sub design_sewing_export_dxf {
	my ( $doc, %opt ) = @_;
	$doc = design_sewing_normalise($doc);
	my @pieces = design_sewing_export_pieces($doc);
	my $b = design_sewing_pattern_bounds($doc);
	my @out = ( '0', 'SECTION', '2', 'HEADER', '9', '$ACADVER', '1', 'AC1009', '0', 'ENDSEC', '0', 'SECTION', '2', 'ENTITIES' );
	my $line_count = 0;
	my $add_poly = sub {
		my ( $pts, $layer ) = @_;
		my $n = scalar @{$pts};
		for my $i ( 0 .. $n - 1 ) {
			my $a = $pts->[$i];
			my $c = $pts->[ ( $i + 1 ) % $n ];
			push @out, '0', 'LINE', '8', $layer,
				'10', sprintf( '%.4f', $a->{'x'} - $b->{'x0'} ), '20', sprintf( '%.4f', $a->{'y'} - $b->{'y0'} ),
				'11', sprintf( '%.4f', $c->{'x'} - $b->{'x0'} ), '21', sprintf( '%.4f', $c->{'y'} - $b->{'y0'} );
			$line_count++;
		}
	};
	for my $p (@pieces) {
		$add_poly->( $p->{'cut'}, 'CUT' );
		$add_poly->( $p->{'outline'}, 'STITCH' );
	}
	push @out, '0', 'ENDSEC', '0', 'EOF';
	my $dxf = join( "\n", @out ) . "\n";
	return { ok => 1, format => 'dxf', dxf => $dxf, byte_length => length $dxf, sha256 => sha256_hex($dxf), piece_count => scalar @pieces, line_count => $line_count, filename => 'pattern.dxf' };
}

sub design_sewing_dxf_parse {
	my ($dxf) = @_;
	$dxf = '' unless defined $dxf;
	my @lines = split /\r?\n/, $dxf;
	my ( @entities, $expect_section, $cur );
	my $section = '';
	for ( my $i = 0; $i + 1 < @lines; $i += 2 ) {
		my $code = $lines[$i]; $code =~ s/^\s+|\s+$//g;
		my $val = $lines[$i + 1]; $val =~ s/^\s+|\s+$//g;
		if ($expect_section) { $section = $val; $expect_section = 0; next; }
		if ( $code eq '0' ) {
			if ( $section eq 'ENTITIES' && $cur ) { push @entities, $cur; $cur = undef; }
			if ( $val eq 'SECTION' ) { $expect_section = 1; next; }
			if ( $val eq 'ENDSEC' ) { $section = ''; next; }
			if ( $section eq 'ENTITIES' && $val eq 'LINE' ) { $cur = { layer => '', x1 => 0, y1 => 0, x2 => 0, y2 => 0 }; next; }
			next;
		}
		next unless $section eq 'ENTITIES' && $cur;
		if ( $code eq '8' ) { $cur->{'layer'} = $val; }
		elsif ( $code eq '10' ) { $cur->{'x1'} = 0 + $val; }
		elsif ( $code eq '20' ) { $cur->{'y1'} = 0 + $val; }
		elsif ( $code eq '11' ) { $cur->{'x2'} = 0 + $val; }
		elsif ( $code eq '21' ) { $cur->{'y2'} = 0 + $val; }
	}
	push @entities, $cur if $cur;
	my @cut = grep { $_->{'layer'} eq 'CUT' } @entities;
	my @stitch = grep { $_->{'layer'} eq 'STITCH' } @entities;
	my $total = 0;
	for my $e (@cut) {
		$total += sqrt( ( $e->{'x2'} - $e->{'x1'} ) ** 2 + ( $e->{'y2'} - $e->{'y1'} ) ** 2 );
	}
	return { ok => 1, entities => \@entities, cut_lines => \@cut, stitch_lines => \@stitch, line_count => scalar @entities, cut_length_mm => 0 + sprintf( '%.4f', $total ) };
}

# Read the exported DXF back and check it against the model: the CUT and
# STITCH line counts and the cut perimeter.
sub design_sewing_dxf_check {
	my ($doc) = @_;
	$doc = design_sewing_normalise($doc);
	my $dxf = design_sewing_export_dxf($doc);
	my $parsed = design_sewing_dxf_parse( $dxf->{'dxf'} );
	my @pieces = design_sewing_export_pieces($doc);
	my @mismatches;
	my ( $want_cut, $want_stitch, $cut_sum ) = ( 0, 0, 0 );
	for my $p (@pieces) {
		my $pts = $p->{'cut'};
		$want_cut += scalar @{$pts};
		$want_stitch += scalar @{ $p->{'outline'} };
		for my $i ( 0 .. $#$pts ) {
			my $a = $pts->[$i];
			my $c = $pts->[ ( $i + 1 ) % scalar @{$pts} ];
			$cut_sum += sqrt( ( $c->{'x'} - $a->{'x'} ) ** 2 + ( $c->{'y'} - $a->{'y'} ) ** 2 );
		}
	}
	push @mismatches, 'cut lines ' . scalar( @{ $parsed->{'cut_lines'} } ) . ", want $want_cut" if scalar @{ $parsed->{'cut_lines'} } != $want_cut;
	push @mismatches, 'stitch lines ' . scalar( @{ $parsed->{'stitch_lines'} } ) . ", want $want_stitch" if scalar @{ $parsed->{'stitch_lines'} } != $want_stitch;
	my $zero = 0;
	for my $e ( @{ $parsed->{'entities'} } ) {
		my $l = sqrt( ( $e->{'x2'} - $e->{'x1'} ) ** 2 + ( $e->{'y2'} - $e->{'y1'} ) ** 2 );
		$zero++ if $l < 1e-6;
	}
	push @mismatches, "$zero zero-length lines" if $zero;
	my $got = $parsed->{'cut_length_mm'};
	push @mismatches, sprintf( 'cut length %.3f != %.3f', $got, $cut_sum ) if abs( $got - $cut_sum ) > 0.05;
	return { ok => ( scalar @mismatches ? 0 : 1 ), cut_lines => scalar @{ $parsed->{'cut_lines'} }, stitch_lines => scalar @{ $parsed->{'stitch_lines'} }, cut_length_mm => $got, want_cut_length_mm => 0 + sprintf( '%.4f', $cut_sum ), mismatches => \@mismatches };
}

# An AAMA/ASTM D6673-style pattern text file: a header, then one PIECE block
# per piece with its name, block, cut count, fold, seam allowance, the stitch
# and cut outlines in mm, its notches, grainline and labels.
sub design_sewing_export_aama {
	my ( $doc, %opt ) = @_;
	$doc = design_sewing_normalise($doc);
	my $name = _sewout_text( $doc->{'name'} ) || 'Design';
	my @pieces = design_sewing_export_pieces($doc);
	my @lines;
	push @lines, 'AAMA/ASTM-D6673';
	push @lines, 'VERSION 1';
	push @lines, 'UNITS MM';
	push @lines, 'PATTERN ' . $name;
	push @lines, 'PIECE_COUNT ' . scalar @pieces;
	for my $p (@pieces) {
		push @lines, 'PIECE ' . $p->{'id'};
		push @lines, 'NAME ' . _sewout_text( $p->{'name'} );
		push @lines, 'BLOCK ' . ( $p->{'block'} // '' );
		push @lines, 'CUT_COUNT ' . $p->{'cut_count'};
		push @lines, 'FOLD ' . ( $p->{'fold'} // 'none' );
		push @lines, sprintf( 'SEAM_ALLOWANCE_MM %.4g', $p->{'seam_allowance_mm'} );
		push @lines, 'OUTLINE ' . scalar @{ $p->{'outline'} };
		push @lines, sprintf( '  %.4f %.4f', $_->{'x'}, $_->{'y'} ) for @{ $p->{'outline'} };
		push @lines, 'CUT ' . scalar @{ $p->{'cut'} };
		push @lines, sprintf( '  %.4f %.4f', $_->{'x'}, $_->{'y'} ) for @{ $p->{'cut'} };
		for my $n ( @{ $p->{'notches'} } ) { push @lines, sprintf( 'NOTCH %.4f %.4f', $n->{'x'}, $n->{'y'} ); }
		if ( ref $p->{'grainline'} eq 'HASH' && ref $p->{'grainline'}{'from'} eq 'HASH' && ref $p->{'grainline'}{'to'} eq 'HASH' ) {
			push @lines, sprintf( 'GRAINLINE %.4f %.4f %.4f %.4f', $p->{'grainline'}{'from'}{'x'}, $p->{'grainline'}{'from'}{'y'}, $p->{'grainline'}{'to'}{'x'}, $p->{'grainline'}{'to'}{'y'} );
		}
		for my $l ( @{ $p->{'labels'} } ) {
			next unless ref $l eq 'HASH';
			push @lines, sprintf( 'LABEL %.4f %.4f %s', $l->{'x'}, $l->{'y'}, _sewout_text( $l->{'text'} // '' ) );
		}
		push @lines, 'END_PIECE';
	}
	push @lines, 'PATTERN_END';
	my $text = join( "\n", @lines ) . "\n";
	return { ok => 1, format => 'aama', aama => $text, text => $text, byte_length => length $text, sha256 => sha256_hex($text), piece_count => scalar @pieces, filename => 'pattern.aama' };
}

sub design_sewing_aama_parse {
	my ($text) = @_;
	$text = '' unless defined $text;
	my @lines = split /\r?\n/, $text;
	my @pieces;
	my ( $piece, $target, $expect );
	while ( defined( my $line = shift @lines ) ) {
		my $t = $line; $t =~ s/^\s+|\s+$//g;
		if ($target) {
			if ( $t =~ /\A([+-]?\d+(?:\.\d+)?)\s+([+-]?\d+(?:\.\d+)?)\z/ ) {
				push @{ $piece->{$target} }, { x => 0 + $1, y => 0 + $2 };
				my $n = scalar @{ $piece->{$target} };
				$target = undef if $n >= $expect;
				next;
			}
			$target = undef;
		}
		next unless length $t;
		if ( $t =~ /\APIECE\s+(\S+)\s*\z/ ) {
			$piece = { id => $1, outline => [], cut => [], notches => [], labels => [] };
			next;
		}
		if ( $t eq 'END_PIECE' ) { push @pieces, $piece if $piece; $piece = undef; $target = undef; next; }
		next unless $piece;
		if ( $t =~ /\ANAME\s+(.*)\z/ ) { $piece->{'name'} = $1; next; }
		if ( $t =~ /\ABLOCK\s+(.*)\z/ ) { $piece->{'block'} = $1; next; }
		if ( $t =~ /\ACUT_COUNT\s+(\d+)\z/ ) { $piece->{'cut_count'} = 0 + $1; next; }
		if ( $t =~ /\AFOLD\s+(\S+)\z/ ) { $piece->{'fold'} = $1; next; }
		if ( $t =~ /\ASEAM_ALLOWANCE_MM\s+([+-]?\d+(?:\.\d+)?)\z/ ) { $piece->{'seam_allowance_mm'} = 0 + $1; next; }
		if ( $t =~ /\A(OUTLINE|CUT)\s+(\d+)\z/ ) {
			my $which = lc $1;
			$piece->{$which} = [];
			$expect = 0 + $2;
			$target = $which if $expect > 0;
			next;
		}
		if ( $t =~ /\ANOTCH\s+([+-]?\d+(?:\.\d+)?)\s+([+-]?\d+(?:\.\d+)?)\z/ ) { push @{ $piece->{'notches'} }, { x => 0 + $1, y => 0 + $2 }; next; }
		if ( $t =~ /\AGRAINLINE\s+(.+)\z/ ) {
			my @n = split /\s+/, $1;
			if ( @n >= 4 ) { $piece->{'grainline'} = { from => { x => 0 + $n[0], y => 0 + $n[1] }, to => { x => 0 + $n[2], y => 0 + $n[3] } }; }
			next;
		}
		if ( $t =~ /\ALABEL\s+([+-]?\d+(?:\.\d+)?)\s+([+-]?\d+(?:\.\d+)?)\s?(.*)\z/ ) { push @{ $piece->{'labels'} }, { x => 0 + $1, y => 0 + $2, text => $3 }; next; }
	}
	return { ok => 1, pieces => \@pieces, piece_count => scalar @pieces };
}

sub design_sewing_aama_check {
	my ($doc) = @_;
	$doc = design_sewing_normalise($doc);
	my $aama = design_sewing_export_aama($doc);
	my $parsed = design_sewing_aama_parse( $aama->{'aama'} );
	my @pieces = design_sewing_export_pieces($doc);
	my %got = map { ( $_->{'id'} => $_ ) } @{ $parsed->{'pieces'} };
	my @mismatches;
	if ( scalar @{ $parsed->{'pieces'} } != scalar @pieces ) {
		push @mismatches, 'piece count ' . scalar( @{ $parsed->{'pieces'} } ) . ' != ' . scalar @pieces;
	}
	for my $p (@pieces) {
		my $g = $got{ $p->{'id'} };
		if ( !$g ) { push @mismatches, "piece $p->{'id'} missing from the AAMA file"; next; }
		push @mismatches, "piece $p->{'id'} cut count differs" if ( $g->{'cut_count'} // -1 ) != $p->{'cut_count'};
		push @mismatches, "piece $p->{'id'} fold differs" if ( $g->{'fold'} // '' ) ne $p->{'fold'};
		push @mismatches, "piece $p->{'id'} seam allowance differs" if abs( ( $g->{'seam_allowance_mm'} // 0 ) - $p->{'seam_allowance_mm'} ) > 0.01;
		push @mismatches, "piece $p->{'id'} outline point count differs" if scalar @{ $g->{'outline'} } != scalar @{ $p->{'outline'} };
		push @mismatches, "piece $p->{'id'} cut point count differs" if scalar @{ $g->{'cut'} } != scalar @{ $p->{'cut'} };
		for my $i ( 0 .. $#{ $p->{'cut'} } ) {
			my $want = $p->{'cut'}[$i];
			my $have = $g->{'cut'}[$i];
			last unless $have;
			if ( abs( $have->{'x'} - $want->{'x'} ) > 0.001 || abs( $have->{'y'} - $want->{'y'} ) > 0.001 ) {
				push @mismatches, "piece $p->{'id'} cut point $i differs";
				last;
			}
		}
	}
	return { ok => ( scalar @mismatches ? 0 : 1 ), piece_count => scalar @pieces, pieces => scalar @{ $parsed->{'pieces'} }, mismatches => \@mismatches };
}

# The fabric cut list: one row per piece with its cut count and cut area, the
# totals, the fabric lay-out estimate and the yardage (1 yard = 914.4 mm).
sub design_sewing_cut_list {
	my ( $doc, %opt ) = @_;
	$doc = design_sewing_normalise($doc);
	my @pieces = design_sewing_export_pieces($doc);
	my $est = design_sewing_fabric_estimate( $doc, %opt );
	my @rows;
	my ( $pieces_n, $cuts_n, $area_m2 ) = ( 0, 0, 0 );
	for my $p (@pieces) {
		my $area = _sewing_area( $p->{'cut'} ) / 1e6;
		push @rows, {
			piece => $p->{'id'}, name => $p->{'name'}, block => $p->{'block'},
			cut_count => $p->{'cut_count'}, fold => $p->{'fold'},
			seam_allowance_mm => $p->{'seam_allowance_mm'},
			width_mm => $p->{'width_mm'}, height_mm => $p->{'height_mm'},
			cut_area_m2 => 0 + sprintf( '%.6g', $area ),
		};
		$pieces_n++;
		$cuts_n += $p->{'cut_count'};
		$area_m2 += $area * $p->{'cut_count'};
	}
	my $len_mm = $est->{'length_used_mm'} // 0;
	my $totals = {
		piece_count => $pieces_n,
		total_cut_count => $cuts_n,
		total_cut_area_m2 => 0 + sprintf( '%.6g', $area_m2 ),
		fabric_width_mm => $est->{'fabric_width_mm'},
		fabric_length_used_mm => $len_mm,
		fabric_length_used_m => 0 + sprintf( '%.4g', $len_mm / 1000 ),
		fabric_length_used_yards => 0 + sprintf( '%.4g', $len_mm / $SEWOUT_YARD_MM ),
		consumption_m2 => $est->{'consumption_m2'},
		waste_percent => $est->{'waste_percent'},
	};
	my @csv = ( 'piece,name,block,cut_count,fold,seam_allowance_mm,width_mm,height_mm,cut_area_m2' );
	for my $r (@rows) {
		push @csv, join( ',', map { _sewout_csv($_) } ( $r->{'piece'}, $r->{'name'}, $r->{'block'}, $r->{'cut_count'}, $r->{'fold'}, $r->{'seam_allowance_mm'}, $r->{'width_mm'}, $r->{'height_mm'}, $r->{'cut_area_m2'} ) );
	}
	push @csv, join( ',', map { _sewout_csv($_) } ( 'TOTAL', '', '', $cuts_n, '', '', '', '', $totals->{'total_cut_area_m2'} ) );
	return { ok => 1, rows => \@rows, totals => $totals, csv => join( "\n", @csv ) . "\n", piece_count => $pieces_n };
}

# A plain assembly instruction sheet: measurements, fabric, the cut pieces,
# each seam with its edge lengths, and the cutting and finishing notes.
sub design_sewing_instructions {
	my ( $doc, %opt ) = @_;
	$doc = design_sewing_normalise($doc);
	my $name = _sewout_text( $doc->{'name'} ) || 'Design';
	my @pieces = design_sewing_export_pieces($doc);
	my $m = _sewing_measurement($doc);
	my $est = design_sewing_fabric_estimate( $doc, %opt );
	my @lines;
	push @lines, "Assembly instructions - $name";
	push @lines, '';
	push @lines, sprintf( 'Measurements (mm): chest %g, waist %g, hip %g, inseam %g, sleeve %g, neck %g, height %g, ease %g.',
		map { _sewout_num( $m->{$_}, 0 ) } qw(chest_mm waist_mm hip_mm inseam_mm sleeve_mm neck_mm height_mm ease_mm) );
	push @lines, sprintf( 'Fabric estimate: %g m2 (%g m of %g mm wide fabric), waste %g%%.',
		$est->{'consumption_m2'} // 0, ( $est->{'length_used_mm'} // 0 ) / 1000, $est->{'fabric_width_mm'} // 0, $est->{'waste_percent'} // 0 );
	push @lines, '';
	push @lines, 'Cut the pieces:';
	my $n = 0;
	for my $p (@pieces) {
		$n++;
		my $fold = $p->{'fold'} eq 'on-fold' ? 'cut on the fold' : 'fold none';
		push @lines, sprintf( '  %d. %s (%s): cut %d, %s, seam allowance %g mm.', $n, $p->{'name'}, $p->{'id'}, $p->{'cut_count'}, $fold, $p->{'seam_allowance_mm'} );
	}
	my @seams = sort { $a->{'id'} cmp $b->{'id'} } _sewing_entities( $doc, 'seam' );
	if (@seams) {
		my %edge_len;
		for my $p (@pieces) {
			my $el = design_sewing_edge_lengths( $doc, $p->{'id'} );
			my %len = map { ( $_->{'edge'} => $_->{'length_mm'} ) } @{ $el->{'edges'} || [] };
			$edge_len{ $p->{'id'} } = \%len;
		}
		push @lines, '';
		push @lines, 'Join the seams:';
		for my $s (@seams) {
			my $q = $s->{'props'};
			my ( $a, $b ) = ( $q->{'piece_a'}, $q->{'piece_b'} );
			my ( $ea, $eb ) = ( $q->{'edge_a'}, $q->{'edge_b'} );
			my $la = $edge_len{$a}{$ea} // 0;
			my $lb = $edge_len{$b}{$eb} // 0;
			my $diff = abs( $la - $lb );
			my $note = $diff > 0.5 ? sprintf( ' -- CHECK: edges differ by %.1f mm', $diff ) : '';
			push @lines, sprintf( '  %s: join %s edge %s (%g mm) to %s edge %s (%g mm) with a %s seam; match notches and grainlines.%s',
				$s->{'id'}, $a, $ea, $la, $b, $eb, $lb, $q->{'seam_type'} || 'straight', $note );
		}
	}
	push @lines, '';
	push @lines, 'Notes:';
	for my $note (@SEWOUT_NOTES) { push @lines, "  - $note"; }
	my $text = join( "\n", @lines ) . "\n";
	return { ok => 1, title => "Assembly instructions - $name", lines => \@lines, text => $text, step_count => scalar @lines };
}

# Cohen-Sutherland clip of a segment to a rectangle (mm); returns () when the
# segment misses it, or (x1, y1, x2, y2).
sub _sewout_clip_seg {
	my ( $ax, $ay, $bx, $by, $xmin, $ymin, $xmax, $ymax ) = @_;
	my @p = ( $ax, $ay, $bx, $by );
	my $code = sub {
		my ( $x, $y ) = @_;
		my $c = 0;
		$c |= 1 if $x < $xmin;
		$c |= 2 if $x > $xmax;
		$c |= 4 if $y < $ymin;
		$c |= 8 if $y > $ymax;
		return $c;
	};
	my $c1 = $code->( $p[0], $p[1] );
	my $c2 = $code->( $p[2], $p[3] );
	for ( 1 .. 64 ) {
		last if !( $c1 || $c2 );
		return () if $c1 && $c2 && ( $c1 & $c2 );
		my $c = $c1 || $c2;
		my $dx = $p[2] - $p[0];
		my $dy = $p[3] - $p[1];
		my ( $x, $y );
		if ( $c & 1 ) { return () if abs($dx) < 1e-12; $x = $xmin; $y = $p[1] + $dy * ( $xmin - $p[0] ) / $dx; }
		elsif ( $c & 2 ) { return () if abs($dx) < 1e-12; $x = $xmax; $y = $p[1] + $dy * ( $xmax - $p[0] ) / $dx; }
		elsif ( $c & 4 ) { return () if abs($dy) < 1e-12; $y = $ymin; $x = $p[0] + $dx * ( $ymin - $p[1] ) / $dy; }
		else { return () if abs($dy) < 1e-12; $y = $ymax; $x = $p[0] + $dx * ( $ymax - $p[1] ) / $dy; }
		if ($c1) { $p[0] = $x; $p[1] = $y; $c1 = $code->( $p[0], $p[1] ); }
		else { $p[2] = $x; $p[3] = $y; $c2 = $code->( $p[2], $p[3] ); }
	}
	return () if $c1 || $c2;
	return @p;
}

# The tiled 1:1 pattern PDF. Page math (all mm): the printable tile is the
# page less the left/right margin (10 mm), the top margin (8 mm) and the
# bottom band (20 mm: scale check bar and page label). Tiles step by
# printable minus overlap, so neighbouring pages share an overlap strip; the
# tile count is ceil((content - overlap) / step) for any content wider than
# one tile. Each page draws the cut and stitch outlines clipped to its tile,
# crop crosses at the four printable corners, a 100 mm scale check bar and the
# page label naming the right and down neighbour pages.
sub design_sewing_tiled_pdf {
	my ( $doc, %opt ) = @_;
	$doc = design_sewing_normalise($doc);
	my @pieces = design_sewing_export_pieces($doc);
	my $b = design_sewing_pattern_bounds($doc);
	my $size = lc( defined $opt{'size'} ? "$opt{'size'}" : 'a4' );
	$size = 'a4' unless $size eq 'a4' || $size eq 'letter';
	my $pdf = JawnOS::PDF->new( size => $size, quiet => 1 );
	my $pw_mm = $pdf->width / $SEWOUT_MM_PT;
	my $ph_mm = $pdf->height / $SEWOUT_MM_PT;
	my $mx = _sewout_num( $opt{'margin_mm'}, 10 );
	$mx = 5 if $mx < 5;
	my $top_mm = 8;
	my $band_mm = 20;
	my $print_w = $pw_mm - 2 * $mx;
	my $print_h = $ph_mm - $top_mm - $band_mm;
	my $overlap = _sewout_num( $opt{'overlap_mm'}, 10 );
	$overlap = 0 if $overlap < 0;
	$overlap = $print_w - 10 if $overlap > $print_w - 10;
	$overlap = $print_h - 10 if $overlap > $print_h - 10;
	my $step_x = $print_w - $overlap;
	my $step_y = $print_h - $overlap;
	my $pat_w = $b->{'w'} > 0 ? $b->{'w'} : 0;
	my $pat_h = $b->{'h'} > 0 ? $b->{'h'} : 0;
	my $cols = 1;
	if ( $pat_w > $print_w + 1e-6 ) {
		my $need = ( $pat_w - $overlap ) / $step_x;
		$cols = int($need);
		$cols++ if $cols < $need - 1e-9;
		$cols = 1 if $cols < 1;
	}
	my $rows = 1;
	if ( $pat_h > $print_h + 1e-6 ) {
		my $need = ( $pat_h - $overlap ) / $step_y;
		$rows = int($need);
		$rows++ if $rows < $need - 1e-9;
		$rows = 1 if $rows < 1;
	}
	my $pages = $cols * $rows;
	my $title = ( _sewout_text( $doc->{'name'} ) || 'Design' ) . ' - pattern tiles (1:1 mm)';
	my $MM = $SEWOUT_MM_PT;
	my ( $page_no, @tiles ) = ( 0, () );
	for my $r ( 0 .. $rows - 1 ) {
		for my $c ( 0 .. $cols - 1 ) {
			$page_no++;
			$pdf->new_page() if $page_no > 1;
			my $ox = $c * $step_x;
			my $oy = $r * $step_y;
			$pdf->text( $title, $mx * $MM, 4 * $MM, font => 'Helvetica-Bold', size => 8 );
			my $draw_poly = sub {
				my ( $pts, $color, $width ) = @_;
				my $n = scalar @{$pts};
				for my $i ( 0 .. $n - 1 ) {
					my $a = $pts->[$i];
					my $q = $pts->[ ( $i + 1 ) % $n ];
					my $lx1 = ( $a->{'x'} - $b->{'x0'} ) - $ox;
					my $ly1 = ( $a->{'y'} - $b->{'y0'} ) - $oy;
					my $lx2 = ( $q->{'x'} - $b->{'x0'} ) - $ox;
					my $ly2 = ( $q->{'y'} - $b->{'y0'} ) - $oy;
					my @cl = _sewout_clip_seg( $lx1, $ly1, $lx2, $ly2, 0, 0, $print_w, $print_h );
					next unless @cl == 4;
					$pdf->rule( ( $mx + $cl[0] ) * $MM, ( $top_mm + $cl[1] ) * $MM, ( $mx + $cl[2] ) * $MM, ( $top_mm + $cl[3] ) * $MM, width => $width, color => $color );
				}
			};
			for my $p (@pieces) {
				$draw_poly->( $p->{'cut'}, 0, 0.6 );
				$draw_poly->( $p->{'outline'}, 0.45, 0.3 );
				my $cxm = ( $p->{'bbox'}{'x0'} + $p->{'bbox'}{'x1'} ) / 2;
				my $cym = ( $p->{'bbox'}{'y0'} + $p->{'bbox'}{'y1'} ) / 2;
				my $lx = $cxm - $b->{'x0'} - $ox;
				my $ly = $cym - $b->{'y0'} - $oy;
				if ( $lx >= 8 && $lx <= $print_w - 8 && $ly >= 8 && $ly <= $print_h - 8 ) {
					my $label = $p->{'name'} . ' x' . $p->{'cut_count'};
					$pdf->text( $label, ( $mx + $lx - 24 ) * $MM, ( $top_mm + $ly ) * $MM, font => 'Helvetica', size => 8 );
				}
			}
			for my $cr ( [ $mx, $top_mm ], [ $mx + $print_w, $top_mm ], [ $mx, $top_mm + $print_h ], [ $mx + $print_w, $top_mm + $print_h ] ) {
				my ( $x, $y ) = ( $cr->[0] * $MM, $cr->[1] * $MM );
				$pdf->rule( $x - 2 * $MM, $y, $x + 2 * $MM, $y, width => 0.4, color => 0 );
				$pdf->rule( $x, $y - 2 * $MM, $x, $y + 2 * $MM, width => 0.4, color => 0 );
			}
			my $bar_y = $ph_mm - 12;
			$pdf->rule( $mx * $MM, $bar_y * $MM, ( $mx + 100 ) * $MM, $bar_y * $MM, width => 0.8, color => 0 );
			for my $t ( 0, 50, 100 ) {
				my $tx = ( $mx + $t ) * $MM;
				$pdf->rule( $tx, ( $bar_y - 2 ) * $MM, $tx, ( $bar_y + 2 ) * $MM, width => 0.8, color => 0 );
			}
			$pdf->text( '100 mm (1:1 check)', ( $mx + 104 ) * $MM, ( $bar_y + 1 ) * $MM, font => 'Helvetica', size => 7 );
			my $label = sprintf( 'Page %d/%d - row %d, col %d - overlap %g mm', $page_no, $pages, $r + 1, $c + 1, $overlap );
			$label .= sprintf( ' - right joins page %d', $page_no + 1 ) if $c < $cols - 1;
			$label .= sprintf( ' - down joins page %d', ( $r + 1 ) * $cols + $c + 1 ) if $r < $rows - 1;
			$pdf->text( $label, $mx * $MM, ( $ph_mm - 6 ) * $MM, font => 'Helvetica', size => 7 );
			push @tiles, { page => $page_no, row => $r + 1, col => $c + 1, x0_mm => $ox, y0_mm => $oy, w_mm => 0 + sprintf( '%.4g', $print_w ), h_mm => 0 + sprintf( '%.4g', $print_h ) };
		}
	}
	my $data = $pdf->bytes();
	return {
		ok => 1, format => 'pdf', data => $data, byte_length => length $data, sha256 => sha256_hex($data),
		page_count => $pdf->page_count, page_size => $size,
		page_width_mm => 0 + sprintf( '%.4g', $pw_mm ), page_height_mm => 0 + sprintf( '%.4g', $ph_mm ),
		printable_width_mm => 0 + sprintf( '%.4g', $print_w ), printable_height_mm => 0 + sprintf( '%.4g', $print_h ),
		overlap_mm => $overlap, step_x_mm => 0 + sprintf( '%.4g', $step_x ), step_y_mm => 0 + sprintf( '%.4g', $step_y ),
		cols => $cols, rows => $rows, pages => $pages,
		pattern_width_mm => 0 + sprintf( '%.4g', $pat_w ), pattern_height_mm => 0 + sprintf( '%.4g', $pat_h ),
		scale_check_mm => 100, manufacturer => 'design_sewing_tiled_pdf', tiles => \@tiles, filename => 'pattern_tiled.pdf',
	};
}

# ---- the 3D preview -------------------------------------------------------
# A simple approximate mannequin from the measurements (y up, mm): tapered
# elliptical cylinders for the torso, neck, arms and legs and an ellipsoid
# head. Pieces wrap the torso (front and back sheets), the waist and the legs,
# or hang as a box at the back. This is a static visual, never a fit solver.
sub _sewout_cyl {
	my ( $cx, $cz, $y0, $y1, $r0, $r1, $seg, $rings, $ellip ) = @_;
	$seg ||= 12;
	$rings ||= 2;
	$ellip = 1 unless defined $ellip;
	my ( @v, @t );
	for my $ring ( 0 .. $rings ) {
		my $f = $rings ? $ring / $rings : 0;
		my $y = $y0 + ( $y1 - $y0 ) * $f;
		my $r = $r0 + ( $r1 - $r0 ) * $f;
		for my $s ( 0 .. $seg - 1 ) {
			my $a = 2 * $SEWOUT_PI * $s / $seg;
			push @v, [ $cx + $r * cos($a), $y, $cz + $r * $ellip * sin($a) ];
		}
	}
	for my $ring ( 0 .. $rings - 1 ) {
		for my $s ( 0 .. $seg - 1 ) {
			my $a = $ring * $seg + $s;
			my $b = $ring * $seg + ( ( $s + 1 ) % $seg );
			my $c = ( $ring + 1 ) * $seg + $s;
			my $d = ( $ring + 1 ) * $seg + ( ( $s + 1 ) % $seg );
			push @t, [ $a, $c, $b ], [ $b, $c, $d ];
		}
	}
	return { vertices => \@v, triangles => \@t };
}

sub _sewout_sphere {
	my ( $cx, $cy, $cz, $rx, $ry, $rz, $lat, $lon ) = @_;
	$lat ||= 6;
	$lon ||= 10;
	my ( @v, @t );
	for my $i ( 0 .. $lat ) {
		my $phi = $SEWOUT_PI * $i / $lat;
		for my $j ( 0 .. $lon - 1 ) {
			my $th = 2 * $SEWOUT_PI * $j / $lon;
			push @v, [ $cx + $rx * sin($phi) * cos($th), $cy + $ry * cos($phi), $cz + $rz * sin($phi) * sin($th) ];
		}
	}
	for my $i ( 0 .. $lat - 1 ) {
		for my $j ( 0 .. $lon - 1 ) {
			my $a = $i * $lon + $j;
			my $b = $i * $lon + ( ( $j + 1 ) % $lon );
			my $c = ( $i + 1 ) * $lon + $j;
			my $d = ( $i + 1 ) * $lon + ( ( $j + 1 ) % $lon );
			push @t, [ $a, $c, $b ], [ $b, $c, $d ];
		}
	}
	return { vertices => \@v, triangles => \@t };
}

sub _sewout_box {
	my ( $cx, $cy, $cz, $w, $h, $d ) = @_;
	my ( $hx, $hy, $hz ) = ( $w / 2, $h / 2, $d / 2 );
	my @v = (
		[ $cx - $hx, $cy - $hy, $cz - $hz ], [ $cx + $hx, $cy - $hy, $cz - $hz ],
		[ $cx + $hx, $cy + $hy, $cz - $hz ], [ $cx - $hx, $cy + $hy, $cz - $hz ],
		[ $cx - $hx, $cy - $hy, $cz + $hz ], [ $cx + $hx, $cy - $hy, $cz + $hz ],
		[ $cx + $hx, $cy + $hy, $cz + $hz ], [ $cx - $hx, $cy + $hy, $cz + $hz ],
	);
	my @t = (
		[ 4, 5, 6 ], [ 4, 6, 7 ], [ 1, 0, 3 ], [ 1, 3, 2 ],
		[ 0, 4, 7 ], [ 0, 7, 3 ], [ 5, 1, 2 ], [ 5, 2, 6 ],
		[ 3, 7, 6 ], [ 3, 6, 2 ], [ 0, 1, 5 ], [ 0, 5, 4 ],
	);
	return { vertices => \@v, triangles => \@t };
}

sub _sewout_wrap_sheet {
	my ( $y0, $y1, $theta0, $theta1, $radius_at, $nu, $nv, $offset ) = @_;
	$nu ||= 8;
	$nv ||= 4;
	$offset ||= 0;
	my ( @v, @t );
	for my $iv ( 0 .. $nv ) {
		my $fv = $nv ? $iv / $nv : 0;
		my $y = $y0 + ( $y1 - $y0 ) * $fv;
		my ( $rx, $rz ) = $radius_at->($y);
		$rx += $offset;
		$rz += $offset;
		for my $iu ( 0 .. $nu ) {
			my $fu = $nu ? $iu / $nu : 0;
			my $th = $theta0 + ( $theta1 - $theta0 ) * $fu;
			push @v, [ $rx * sin($th), $y, $rz * cos($th) ];
		}
	}
	my $row = $nu + 1;
	for my $iv ( 0 .. $nv - 1 ) {
		for my $iu ( 0 .. $nu - 1 ) {
			my $a = $iv * $row + $iu;
			my $b = $a + 1;
			my $c = $a + $row;
			my $d = $c + 1;
			push @t, [ $a, $c, $b ], [ $b, $c, $d ];
		}
	}
	return { vertices => \@v, triangles => \@t };
}

sub design_sewing_preview3d {
	my ( $doc, %opt ) = @_;
	$doc = design_sewing_normalise($doc);
	my $m = _sewing_measurement($doc);
	my $height = _sewout_num( $m->{'height_mm'}, 1750 );
	my $chest = _sewout_num( $m->{'chest_mm'}, 960 );
	my $waist = _sewout_num( $m->{'waist_mm'}, 800 );
	my $hip = _sewout_num( $m->{'hip_mm'}, 980 );
	my $inseam = _sewout_num( $m->{'inseam_mm'}, 780 );
	my $neck = _sewout_num( $m->{'neck_mm'}, 380 );
	my $sleeve = _sewout_num( $m->{'sleeve_mm'}, 600 );
	my $ease = _sewout_num( $m->{'ease_mm'}, 40 );
	my $PI = $SEWOUT_PI;
	my $chest_r = ( $chest + $ease ) / ( 2 * $PI );
	my $waist_r = $waist / ( 2 * $PI );
	my $hip_r = $hip / ( 2 * $PI );
	my $head_r = $height * 0.06;
	my $shoulder_y = $height - 2 * $head_r - 80;
	my $hip_y = $height * 0.48;
	my $waist_y = $hip_y + ( $shoulder_y - $hip_y ) * 0.35;
	my $ankle_y = $hip_y - $inseam;
	$ankle_y = 40 if $ankle_y < 40;
	my $ellip = 0.62;
	my @parts;
	push @parts, { name => 'torso_lower', part => 'torso', color => '#c9ccd6', mesh => _sewout_cyl( 0, 0, $hip_y, $waist_y, $hip_r * 0.95, $waist_r, 14, 2, $ellip ) };
	push @parts, { name => 'torso_upper', part => 'torso', color => '#c9ccd6', mesh => _sewout_cyl( 0, 0, $waist_y, $shoulder_y, $waist_r, $chest_r, 14, 2, $ellip ) };
	push @parts, { name => 'neck', part => 'neck', color => '#d6d0c8', mesh => _sewout_cyl( 0, 0, $shoulder_y, $shoulder_y + 80, $neck / ( 2 * $PI ), $neck / ( 2 * $PI ), 10, 1, 1 ) };
	push @parts, { name => 'head', part => 'head', color => '#d6d0c8', mesh => _sewout_sphere( 0, $shoulder_y + 80 + $head_r, 0, $head_r * 0.85, $head_r, $head_r * 0.95, 6, 10 ) };
	my $arm_r = $chest_r * 0.17;
	my $arm_x = $chest_r + $arm_r + 10;
	my $wrist_y = $shoulder_y - $sleeve;
	$wrist_y = 60 if $wrist_y < 60;
	for my $side ( -1, 1 ) {
		push @parts, { name => ( $side < 0 ? 'arm_left' : 'arm_right' ), part => 'arm', color => '#d6d0c8', mesh => _sewout_cyl( $side * $arm_x, 0, $wrist_y, $shoulder_y, $arm_r * 0.7, $arm_r, 8, 1, 1 ) };
	}
	my $leg_x = $hip_r * 0.45;
	my $leg_r = $hip_r * 0.42;
	for my $side ( -1, 1 ) {
		push @parts, { name => ( $side < 0 ? 'leg_left' : 'leg_right' ), part => 'leg', color => '#b8bcc8', mesh => _sewout_cyl( $side * $leg_x, 0, $ankle_y, $hip_y, $leg_r * 0.5, $leg_r, 10, 1, 0.85 ) };
	}
	my $torso_radius = sub {
		my ($y) = @_;
		if ( $y >= $waist_y ) {
			my $span = $shoulder_y - $waist_y;
			my $f = $span > 0 ? ( $y - $waist_y ) / $span : 0;
			$f = 1 if $f > 1;
			$f = 0 if $f < 0;
			my $r = $waist_r + ( $chest_r - $waist_r ) * $f;
			return ( $r, $r * $ellip );
		}
		my $span = $waist_y - $hip_y;
		my $f = $span > 0 ? ( $y - $hip_y ) / $span : 0;
		$f = 1 if $f > 1;
		$f = 0 if $f < 0;
		my $r = $hip_r + ( $waist_r - $hip_r ) * $f;
		return ( $r, $r * $ellip );
	};
	my @pieces;
	my ( $total_tris, $total_verts ) = ( 0, 0 );
	for my $part (@parts) {
		$total_tris += scalar @{ $part->{'mesh'}{'triangles'} };
		$total_verts += scalar @{ $part->{'mesh'}{'vertices'} };
	}
	for my $p ( design_sewing_export_pieces($doc) ) {
		my $name = lc( $p->{'name'} // '' );
		my $block = lc( $p->{'block'} // '' );
		my ( $mesh, $placement );
		if ( $block eq 't-shirt' || $block eq 'top' ) {
			my $back = $name =~ /back/ ? 1 : 0;
			my $th0 = $back ? $PI / 2 : -$PI / 2;
			my $th1 = $back ? 3 * $PI / 2 : $PI / 2;
			$mesh = _sewout_wrap_sheet( $shoulder_y, $hip_y, $th0, $th1, $torso_radius, 8, 4, 8 );
			$placement = $back ? 'torso back' : 'torso front';
		}
		elsif ( $block eq 'trousers' ) {
			if ( $name =~ /waist/ ) {
				$mesh = _sewout_cyl( 0, 0, $waist_y - 20, $waist_y + 20, $waist_r + 10, $waist_r + 10, 14, 1, $ellip );
				$placement = 'waist';
			}
			else {
				my $len = $p->{'bbox'}{'h'} // 780;
				my $y0 = $hip_y;
				my $y1 = $hip_y - $len;
				$y1 = 40 if $y1 < 40;
				$mesh = _sewout_cyl( $leg_x, 0, $y1, $y0, $leg_r * 0.55, $leg_r + 8, 10, 2, 0.85 );
				$placement = 'leg';
			}
		}
		elsif ( $block eq 'backpack' || $block eq 'bag' ) {
			my $w = $p->{'width_mm'} || 200;
			$w = $chest_r * 1.8 if $w > $chest_r * 1.8;
			my $h = $p->{'height_mm'} || 300;
			my $span = $shoulder_y - $waist_y;
			$h = $span if $span > 0 && $h > $span;
			my $cy = $shoulder_y - $h / 2;
			my $cz = -( $chest_r * $ellip + 50 );
			$mesh = _sewout_box( 0, $cy, $cz, $w, $h, $block eq 'bag' ? 90 : 120 );
			$placement = $block eq 'bag' ? 'hip bag' : 'back';
		}
		else {
			my $w = $p->{'width_mm'} || 200;
			my $h = $p->{'height_mm'} || 300;
			$mesh = _sewout_box( 0, $waist_y, -( $chest_r * $ellip + 50 ), $w, $h, 80 );
			$placement = 'back';
		}
		$total_tris += scalar @{ $mesh->{'triangles'} };
		$total_verts += scalar @{ $mesh->{'vertices'} };
		push @pieces, {
			id => $p->{'id'}, name => $p->{'name'}, block => $p->{'block'}, placement => $placement,
			vertices => $mesh->{'vertices'}, triangles => $mesh->{'triangles'},
		};
	}
	my ( @mn, @mx );
	my @all;
	for my $part (@parts) { push @all, @{ $part->{'mesh'}{'vertices'} }; }
	for my $piece (@pieces) { push @all, @{ $piece->{'vertices'} }; }
	for my $v (@all) {
		for my $i ( 0 .. 2 ) {
			$mn[$i] = $v->[$i] if !defined $mn[$i] || $v->[$i] < $mn[$i];
			$mx[$i] = $v->[$i] if !defined $mx[$i] || $v->[$i] > $mx[$i];
		}
	}
	return {
		ok => 1,
		label => 'Visual preview, not a fit guarantee',
		note => 'A static approximate drape from the measurements. No cloth simulation is run; the preview is a visual, not a fit guarantee.',
		guarantee => 0,
		mannequin => { parts => [ map { { name => $_->{'name'}, part => $_->{'part'}, color => $_->{'color'}, vertices => $_->{'mesh'}{'vertices'}, triangles => $_->{'mesh'}{'triangles'} } } @parts ] },
		pieces => \@pieces,
		measurements => { map { ( $_ => $m->{$_} ) } qw(chest_mm waist_mm hip_mm inseam_mm sleeve_mm neck_mm height_mm ease_mm) },
		triangle_count => $total_tris,
		vertex_count => $total_verts,
		bounds => { min => [ map { defined $_ ? 0 + sprintf( '%.2f', $_ ) : 0 } @mn ], max => [ map { defined $_ ? 0 + sprintf( '%.2f', $_ ) : 0 } @mx ] },
	};
}

# The pattern packet: the tiled PDF, SVG, DXF, the AAMA/ASTM D6673-style file,
# the cut list CSV and the assembly instructions PDF, with the notes and the
# export recorded on the design like the house and board packets.
sub design_sewing_packet {
	my ( $doc, %opt ) = @_;
	$doc = design_sewing_normalise($doc);
	my $name = _sewout_text( $doc->{'name'} ) || 'Design';
	my $tiled = design_sewing_tiled_pdf( $doc, %opt );
	my $svg = design_sewing_export_svg( $doc, %opt );
	my $dxf = design_sewing_export_dxf( $doc, %opt );
	my $aama = design_sewing_export_aama( $doc, %opt );
	my $cut = design_sewing_cut_list( $doc, %opt );
	my $instr = design_sewing_instructions( $doc, %opt );
	my $instr_pdf = design_packet_pdf( $instr->{'lines'}, size => ( $opt{'size'} || 'a4' ) );
	my @files = (
		{ name => 'pattern_tiled.pdf', kind => 'pattern_tiled_pdf', format => 'pdf', data => $tiled->{'data'}, byte_length => $tiled->{'byte_length'}, sha256 => $tiled->{'sha256'}, page_count => $tiled->{'page_count'} },
		{ name => 'pattern.svg', kind => 'pattern_svg', format => 'svg', data => $svg->{'svg'}, byte_length => $svg->{'byte_length'}, sha256 => $svg->{'sha256'} },
		{ name => 'pattern.dxf', kind => 'pattern_dxf', format => 'dxf', data => $dxf->{'dxf'}, byte_length => $dxf->{'byte_length'}, sha256 => $dxf->{'sha256'} },
		{ name => 'pattern.aama', kind => 'pattern_aama', format => 'aama', data => $aama->{'aama'}, byte_length => $aama->{'byte_length'}, sha256 => $aama->{'sha256'} },
		{ name => 'cut_list.csv', kind => 'cut_list', format => 'csv', data => $cut->{'csv'}, byte_length => length( $cut->{'csv'} ), sha256 => sha256_hex( $cut->{'csv'} ) },
		{ name => 'instructions.pdf', kind => 'instructions_pdf', format => 'pdf', data => $instr_pdf->{'data'}, byte_length => $instr_pdf->{'byte_length'}, sha256 => $instr_pdf->{'sha256'}, page_count => $instr_pdf->{'page_count'} },
	);
	my @contents = (
		{ kind => 'pattern_tiled_pdf', label => 'Tiled pattern PDF (1:1, overlap, crop marks, 100 mm scale check)', file => 'pattern_tiled.pdf', pages => $tiled->{'page_count'}, cols => $tiled->{'cols'}, rows => $tiled->{'rows'} },
		{ kind => 'pattern_svg', label => 'Pattern SVG (1:1 mm)', file => 'pattern.svg' },
		{ kind => 'pattern_dxf', label => 'Pattern DXF (CUT and STITCH layers)', file => 'pattern.dxf' },
		{ kind => 'pattern_aama', label => 'AAMA/ASTM D6673-style pattern file', file => 'pattern.aama' },
		{ kind => 'cut_list', label => 'Fabric cut list', file => 'cut_list.csv', rows => $cut->{'rows'} },
		{ kind => 'instructions_pdf', label => 'Assembly instructions PDF', file => 'instructions.pdf' },
	);
	my $packet = {
		title => "$name - pattern packet",
		project => $name,
		generated_at => ( eval { &subs::rightNow() } // 0 ),
		units => 'mm',
		contents => \@contents,
		files => [ map { { %$_, data => undef } } @files ],
		assumptions => [ @SEWOUT_NOTES ],
		disclaimers => [ @SEWOUT_NOTES ],
		totals => $cut->{'totals'},
	};
	$doc->{'exports'} = [] unless ref $doc->{'exports'} eq 'ARRAY';
	my $entry = {
		kind => 'pattern_packet', title => $packet->{'title'}, generated_at => $packet->{'generated_at'},
		files => [ map { { name => $_->{'name'}, byte_length => $_->{'byte_length'}, sha256 => $_->{'sha256'} } } @files ],
	};
	my @kept = grep { !( ref $_ eq 'HASH' && ( $_->{'kind'} // '' ) eq 'pattern_packet' ) } @{ $doc->{'exports'} };
	push @kept, $entry;
	$doc->{'exports'} = \@kept;
	return { ok => 1, packet => $packet, files => \@files, document => $doc };
}

1;
