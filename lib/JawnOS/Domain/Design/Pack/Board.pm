#!/usr/bin/perl
package subs;

# Board pack (slice 10): the PCB board model, the through-hole footprint
# library, placement, traces, vias, connectivity/ratsnest and DRC.
#
# The board lives in the Design document's `entities` graph:
#   board     { id, props: width_mm, height_mm, profile, min_trace_mm,
#               min_space_mm, min_drill_mm, edge_clearance_mm, layers }
#   footprint { id, props: type, ref, x, y, rotation, side, nets, pads }
#   trace     { id, props: layer top|bottom, net, width_mm, points }
#   via       { id, props: x, y, drill_mm, diameter_mm, net }
# Pad coordinates are absolute millimetres, recomputed on every normalise from
# the library, the footprint origin and its rotation, so connectivity and DRC
# only ever read one shape. Loaded on demand by lib/JawnOS/Domain/Loader.pm.
use strict;
use warnings;
use utf8;

use IO::Compress::Zip;
use MIME::Base64 qw(encode_base64 decode_base64);

my $PI = 3.14159265358979323846;
my %BOARD_FP = (
	resistor => { title => 'Resistor', prefix => 'R', pad_w => 1.6, pad_h => 1.6, drill => 0.8,
		pads => [ [ '1', 0, 0 ], [ '2', 10, 0 ] ] },
	capacitor => { title => 'Capacitor', prefix => 'C', pad_w => 1.6, pad_h => 1.6, drill => 0.8,
		pads => [ [ '1', 0, 0 ], [ '2', 2.5, 0 ] ] },
	diode => { title => 'Diode', prefix => 'D', pad_w => 1.6, pad_h => 1.6, drill => 0.8,
		pads => [ [ '1', 0, 0 ], [ '2', 10, 0 ] ] },
	led => { title => 'LED', prefix => 'D', pad_w => 1.4, pad_h => 1.4, drill => 0.7,
		pads => [ [ '1', 0, 0 ], [ '2', 2.54, 0 ] ] },
	dip => { title => 'DIP IC', prefix => 'U', pad_w => 1.6, pad_h => 1.6, drill => 0.8,
		pads => [ [ '1', 0, 0 ], [ '2', 0, 2.54 ], [ '3', 0, 5.08 ], [ '4', 0, 7.62 ],
			[ '5', 7.62, 7.62 ], [ '6', 7.62, 5.08 ], [ '7', 7.62, 2.54 ], [ '8', 7.62, 0 ] ] },
	header => { title => 'Header', prefix => 'J', pad_w => 1.7, pad_h => 1.7, drill => 0.9,
		pads => [ [ '1', 0, 0 ], [ '2', 2.54, 0 ], [ '3', 5.08, 0 ], [ '4', 7.62, 0 ] ] },
	jack => { title => 'Jack', prefix => 'J', pad_w => 2.0, pad_h => 2.0, drill => 1.0,
		pads => [ [ '1', 0, 0 ], [ '2', 5, 0 ], [ '3', 10, 0 ] ] },
	switch => { title => 'Switch', prefix => 'SW', pad_w => 1.8, pad_h => 1.8, drill => 1.0,
		pads => [ [ '1', 0, 0 ], [ '2', 6.5, 0 ], [ '3', 0, 4.5 ], [ '4', 6.5, 4.5 ] ] },
	relay => { title => 'Relay', prefix => 'K', pad_w => 2.2, pad_h => 2.2, drill => 1.2,
		pads => [ [ '1', 0, 0 ], [ '2', 5.08, 0 ], [ '3', 10.16, 0 ], [ '4', 15.24, 0 ], [ '5', 20.32, 0 ] ] },
	terminal => { title => 'Terminal block', prefix => 'TB', pad_w => 2.5, pad_h => 2.5, drill => 1.2,
		pads => [ [ '1', 0, 0 ], [ '2', 5.08, 0 ] ] },
);
my @BOARD_TYPES = sort keys %BOARD_FP;
my @BOARD_LAYERS = qw(outline copper_top copper_bottom silkscreen drill);
my %BOARD_LAYER_OK = map { $_ => 1 } qw(top bottom);
my @BOARD_PRIMITIVES = qw(geometry dc_power dc_circuit);
my $DEFAULT_MIN_TRACE = 0.2;
my $DEFAULT_MIN_SPACE = 0.2;
my $DEFAULT_MIN_DRILL = 0.3;
my $DEFAULT_EDGE_CLEARANCE = 0.5;
my $BOARD_TOL = 0.05;

sub _board_num {
	my ($v) = @_;
	return undef if !defined $v || ref $v;
	$v =~ s/^\s+|\s+$//g;
	return undef unless $v =~ /\A[-+]?(?:\d+\.?\d*|\.\d+)(?:[eE][-+]?\d+)?\z/;
	return 0 + $v;
}

sub _board_id { my ($v) = @_; return '' if !defined $v || ref $v; $v = "$v"; $v =~ s/[^A-Za-z0-9_.-]//g; return substr($v, 0, 40); }

sub _board_pt {
	my ($p) = @_;
	return undef unless ref $p eq 'HASH';
	my $x = _board_num( $p->{'x'} );
	my $y = _board_num( $p->{'y'} );
	return undef unless defined $x && defined $y;
	return { x => $x, y => $y };
}

# The through-hole-first footprint library. Each pad is relative to the
# footprint origin in millimetres.
sub design_board_footprints {
	my @out;
	foreach my $type (@BOARD_TYPES) {
		my $fp = $BOARD_FP{$type};
		my @pads = map {
			{ number => $_->[0], dx => $_->[1], dy => $_->[2], w_mm => $fp->{'pad_w'}, h_mm => $fp->{'pad_h'}, drill_mm => $fp->{'drill'}, shape => 'circle' }
		} @{ $fp->{'pads'} };
		push @out, { type => $type, title => $fp->{'title'}, prefix => $fp->{'prefix'}, pads => \@pads };
	}
	return \@out;
}

sub design_board_schema {
	return {
		id => 'board',
		title => 'Board',
		entity_schema => {
			board => { required => [ 'id', 'width_mm', 'height_mm' ], props => { width_mm => 'number', height_mm => 'number', profile => 'string', min_trace_mm => 'number', min_space_mm => 'number', min_drill_mm => 'number', edge_clearance_mm => 'number', layers => 'array' } },
			footprint => { required => [ 'id', 'type', 'x', 'y' ], props => { type => [ @BOARD_TYPES ], ref => 'string', x => 'number', y => 'number', rotation => [ 0, 90, 180, 270 ], side => [ 'top', 'bottom' ], nets => 'hash', pads => 'array' } },
			trace => { required => [ 'id', 'layer', 'points' ], props => { layer => [ 'top', 'bottom' ], net => 'string', width_mm => 'number', points => 'array' } },
			via => { required => [ 'id', 'x', 'y' ], props => { x => 'number', y => 'number', drill_mm => 'number', diameter_mm => 'number', net => 'string' } },
		},
		primitives => [ @BOARD_PRIMITIVES ],
		rules => [
			{ id => 'min_trace_width', severity => 'error', check => 'design_board_drc', message => 'A trace is narrower than the fabricator profile.' },
			{ id => 'min_space', severity => 'error', check => 'design_board_drc', message => 'Two traces are closer than the profile minimum space.' },
			{ id => 'min_drill', severity => 'error', check => 'design_board_drc', message => 'A drill is smaller than the profile minimum.' },
			{ id => 'pad_to_edge', severity => 'error', check => 'design_board_drc', message => 'A pad or trace is too close to (or past) the board edge.' },
			{ id => 'unrouted_nets', severity => 'error', check => 'design_board_drc', message => 'A net with two or more pads is not fully routed.' },
		],
		views => [ qw(sketch view3d sheet) ],
		libraries => { fields => 'hash', provenance => 'hash', source => 'string' },
		exporters => [
			{ id => 'gerber', format => 'gerber', label => 'Gerber RS-274X', run => 'gerber' },
			{ id => 'drill', format => 'excellon', label => 'Excellon drill', run => 'drill' },
			{ id => 'bom', format => 'csv', label => 'BOM', run => 'bom' },
		],
	};
}

sub _board_rotate {
	my ( $dx, $dy, $deg ) = @_;
	$deg = int( $deg + 0.5 ) % 360;
	$deg += 360 if $deg < 0;
	return ( $dx, $dy ) if $deg == 0;
	return ( -$dy, $dx ) if $deg == 90;
	return ( -$dx, -$dy ) if $deg == 180;
	return ( $dy, -$dx );
}

sub _board_type {
	my ($v) = @_;
	return '' unless defined $v && !ref $v;
	$v = lc "$v";
	$v =~ s/[\s_-]+//g;
	return $v if $BOARD_FP{$v};
	return 'resistor' if $v eq 'res';
	return 'capacitor' if $v eq 'cap';
	return 'terminal' if $v eq 'terminalblock' || $v eq 'screwterminal';
	return 'header' if $v eq 'pinheader';
	return 'dip' if $v =~ /\Adip/ || $v =~ /\Aic\z/;
	return '';
}

sub _board_pads_for {
	my ($fp) = @_;
	my $type = $fp->{'props'}{'type'} // '';
	my $def = $BOARD_FP{$type} or return [];
	my $x = $fp->{'props'}{'x'} // 0;
	my $y = $fp->{'props'}{'y'} // 0;
	my $rot = $fp->{'props'}{'rotation'} // 0;
	my $nets = ref $fp->{'props'}{'nets'} eq 'HASH' ? $fp->{'props'}{'nets'} : {};
	my @pads;
	foreach my $p ( @{ $def->{'pads'} } ) {
		my ( $n, $dx, $dy ) = @{$p};
		my ( $rx, $ry ) = _board_rotate( $dx, $dy, $rot );
		my $shape = ( $type eq 'dip' && $n eq '1' ) ? 'rect' : 'circle';
		my $net = defined $nets->{$n} && !ref $nets->{$n} ? "$nets->{$n}" : ( defined $fp->{'props'}{'net'} && !ref $fp->{'props'}{'net'} ? "$fp->{'props'}{'net'}" : '' );
		push @pads, {
			number => "$n",
			x => $x + $rx, y => $y + $ry,
			w_mm => $def->{'pad_w'}, h_mm => $def->{'pad_h'},
			drill_mm => $def->{'drill'}, shape => $shape, net => $net,
		};
	}
	return \@pads;
}

sub _board_clean {
	my ($e) = @_;
	return undef unless ref $e eq 'HASH';
	my $type = defined $e->{'type'} && !ref $e->{'type'} ? lc $e->{'type'} : '';
	my $props = ref $e->{'props'} eq 'HASH' ? $e->{'props'} : {};
	my $id = _board_id( $e->{'id'} );
	return undef unless length $id;
	if ( $type eq 'board' ) {
		my $w = _board_num( $props->{'width_mm'} );
		my $h = _board_num( $props->{'height_mm'} );
		return undef unless defined $w && defined $h && $w > 0 && $h > 0;
		my %pr = (
			width_mm => $w, height_mm => $h,
			profile => defined $props->{'profile'} && !ref $props->{'profile'} ? "$props->{'profile'}" : '2layer',
			min_trace_mm => _board_num( $props->{'min_trace_mm'} ) // $DEFAULT_MIN_TRACE,
			min_space_mm => _board_num( $props->{'min_space_mm'} ) // $DEFAULT_MIN_SPACE,
			min_drill_mm => _board_num( $props->{'min_drill_mm'} ) // $DEFAULT_MIN_DRILL,
			edge_clearance_mm => _board_num( $props->{'edge_clearance_mm'} ) // $DEFAULT_EDGE_CLEARANCE,
			layers => [ @BOARD_LAYERS ],
		);
		return { type => 'board', id => $id, props => \%pr, relations => ref $e->{'relations'} eq 'ARRAY' ? [ @{ $e->{'relations'} } ] : [] };
	}
	if ( $type eq 'footprint' ) {
		my $ft = _board_type( $props->{'type'} );
		return undef unless length $ft;
		my $x = _board_num( $props->{'x'} );
		my $y = _board_num( $props->{'y'} );
		return undef unless defined $x && defined $y;
		my $rot = _board_num( $props->{'rotation'} ) // 0;
		$rot = ( int( $rot / 90 + 0.5 ) * 90 ) % 360;
		my $side = defined $props->{'side'} && lc( "$props->{'side'}" ) eq 'bottom' ? 'bottom' : 'top';
		my $ref = defined $props->{'ref'} && !ref $props->{'ref'} ? "$props->{'ref'}" : '';
		my $nets = ref $props->{'nets'} eq 'HASH' ? { %{ $props->{'nets'} } } : {};
		my $fp = {
			type => 'footprint', id => $id,
			props => {
				type => $ft, ref => $ref, x => $x, y => $y,
				rotation => $rot, side => $side,
				nets => $nets, pads => [],
			},
			relations => ref $e->{'relations'} eq 'ARRAY' ? [ @{ $e->{'relations'} } ] : [],
		};
		$fp->{'props'}{'pads'} = _board_pads_for($fp);
		return $fp;
	}
	if ( $type eq 'trace' ) {
		my $layer = defined $props->{'layer'} && $BOARD_LAYER_OK{ lc "$props->{'layer'}" } ? lc "$props->{'layer'}" : '';
		return undef unless length $layer;
		my @pts = grep { defined } map { _board_pt($_) } @{ ref $props->{'points'} eq 'ARRAY' ? $props->{'points'} : [] };
		return undef unless scalar @pts >= 2;
		my $width = _board_num( $props->{'width_mm'} );
		return { type => 'trace', id => $id, props => {
			layer => $layer,
			net => defined $props->{'net'} && !ref $props->{'net'} ? "$props->{'net'}" : '',
			width_mm => defined $width ? $width : 0.4,
			points => \@pts,
		}, relations => ref $e->{'relations'} eq 'ARRAY' ? [ @{ $e->{'relations'} } ] : [] };
	}
	if ( $type eq 'via' ) {
		my $x = _board_num( $props->{'x'} );
		my $y = _board_num( $props->{'y'} );
		return undef unless defined $x && defined $y;
		my $drill = _board_num( $props->{'drill_mm'} );
		$drill = 0.6 unless defined $drill;
		my $diam = _board_num( $props->{'diameter_mm'} );
		$diam = $drill + 0.4 unless defined $diam;
		return { type => 'via', id => $id, props => {
			x => $x, y => $y, drill_mm => $drill, diameter_mm => $diam,
			net => defined $props->{'net'} && !ref $props->{'net'} ? "$props->{'net'}" : '',
		}, relations => ref $e->{'relations'} eq 'ARRAY' ? [ @{ $e->{'relations'} } ] : [] };
	}
	return undef;
}

# Normalise the board entities of a Design document: footprints recompute
# their absolute pads from the library, rotation and nets; unknown entities
# pass through.
sub design_board_normalise {
	my ($doc) = @_;
	$doc = {} unless ref $doc eq 'HASH';
	my %out = %{$doc};
	my @entities;
	foreach my $e ( @{ ref $doc->{'entities'} eq 'ARRAY' ? $doc->{'entities'} : [] } ) {
		next unless ref $e eq 'HASH';
		my $type = defined $e->{'type'} && !ref $e->{'type'} ? lc $e->{'type'} : '';
		if ( $type eq 'board' || $type eq 'footprint' || $type eq 'trace' || $type eq 'via' ) {
			my $clean = _board_clean($e);
			push @entities, $clean if $clean;
		}
		else {
			push @entities, $e;
		}
	}
	$out{'entities'} = \@entities;
	return \%out;
}

sub _board_entities {
	my ($doc, $type) = @_;
	$doc = design_board_normalise($doc);
	my @e = @{ $doc->{'entities'} };
	return defined $type ? grep { ( $_->{'type'} // '' ) eq $type } @e : @e;
}

sub _board_board {
	my ($doc) = @_;
	my ($b) = _board_entities( $doc, 'board' );
	return $b;
}

sub _board_next_id {
	my ($doc, $prefix) = @_;
	my $n = 1;
	foreach my $e ( _board_entities($doc) ) {
		my $id = $e->{'id'} // '';
		$n = $1 + 1 if $id =~ /\A\Q$prefix\E(\d+)\z/ && $1 + 1 > $n;
	}
	return $prefix . $n;
}

sub _board_next_ref {
	my ($doc, $type) = @_;
	my $def = $BOARD_FP{$type} or return 'X1';
	my $prefix = $def->{'prefix'};
	my %used;
	foreach my $f ( _board_entities( $doc, 'footprint' ) ) {
		my $ref = $f->{'props'}{'ref'} // '';
		$used{$ref} = 1 if length $ref;
	}
	my $n = 1;
	$n++ while $used{ $prefix . $n };
	return $prefix . $n;
}

sub _board_all_pads {
	my ($doc) = @_;
	my @pads;
	foreach my $f ( _board_entities( $doc, 'footprint' ) ) {
		my $ref = ( defined $f->{'props'}{'ref'} && length $f->{'props'}{'ref'} ) ? $f->{'props'}{'ref'} : $f->{'id'};
		foreach my $p ( @{ $f->{'props'}{'pads'} || [] } ) {
			push @pads, {
				%{$p},
				pi => $ref . '.' . $p->{'number'},
				footprint => $f->{'id'},
				ref => $ref,
			};
		}
	}
	return @pads;
}

sub design_board_add_board {
	my ($doc, %a) = @_;
	$doc = design_board_normalise($doc);
	return { ok => 0, reason => 'the board already exists', entities => $doc->{'entities'} } if _board_board($doc);
	my $w = _board_num( $a{'width_mm'} );
	my $h = _board_num( $a{'height_mm'} );
	return { ok => 0, reason => 'the board needs width_mm and height_mm', entities => $doc->{'entities'} } unless defined $w && defined $h && $w > 0 && $h > 0;
	my $id = 'b1';
	my $board = {
		type => 'board', id => $id,
		props => {
			width_mm => $w, height_mm => $h,
			profile => defined $a{'profile'} && !ref $a{'profile'} ? "$a{'profile'}" : '2layer',
			min_trace_mm => _board_num( $a{'min_trace_mm'} ) // $DEFAULT_MIN_TRACE,
			min_space_mm => _board_num( $a{'min_space_mm'} ) // $DEFAULT_MIN_SPACE,
			min_drill_mm => _board_num( $a{'min_drill_mm'} ) // $DEFAULT_MIN_DRILL,
			edge_clearance_mm => _board_num( $a{'edge_clearance_mm'} ) // $DEFAULT_EDGE_CLEARANCE,
			layers => [ @BOARD_LAYERS ],
		},
		relations => [],
	};
	unshift @{ $doc->{'entities'} }, $board;
	$doc = design_board_normalise($doc);
	return { ok => 1, id => $id, board => $board, entities => $doc->{'entities'} };
}

# Place a footprint: type (from the library), x/y (mm), rotation (0/90/180/270),
# side (top/bottom) and optional nets { pad number => net name }.
sub design_board_add_footprint {
	my ($doc, %a) = @_;
	$doc = design_board_normalise($doc);
	my $type = _board_type( $a{'type'} );
	return { ok => 0, reason => 'unknown footprint type', entities => $doc->{'entities'} } unless length $type;
	my $x = _board_num( $a{'x'} );
	my $y = _board_num( $a{'y'} );
	return { ok => 0, reason => 'a footprint needs x and y', entities => $doc->{'entities'} } unless defined $x && defined $y;
	my $rot = _board_num( $a{'rotation'} ) // 0;
	$rot = ( int( $rot / 90 + 0.5 ) * 90 ) % 360;
	my $side = defined $a{'side'} && lc("$a{'side'}") eq 'bottom' ? 'bottom' : 'top';
	my $ref = defined $a{'ref'} && length _board_id( $a{'ref'} ) ? _board_id( $a{'ref'} ) : _board_next_ref( $doc, $type );
	my $id = _board_next_id( $doc, 'f' );
	my $nets = ref $a{'nets'} eq 'HASH' ? { %{ $a{'nets'} } } : {};
	my $fp = {
		type => 'footprint', id => $id,
		props => { type => $type, ref => $ref, x => $x, y => $y, rotation => $rot, side => $side, nets => $nets, pads => [] },
		relations => [],
	};
	$fp->{'props'}{'pads'} = _board_pads_for($fp);
	push @{ $doc->{'entities'} }, $fp;
	$doc = design_board_normalise($doc);
	my ($clean) = grep { ( $_->{'id'} // '' ) eq $id } @{ $doc->{'entities'} };
	return { ok => 1, id => $id, ref => $ref, footprint => $clean, entities => $doc->{'entities'} };
}

sub design_board_set_footprint {
	my ($doc, $id, %a) = @_;
	$doc = design_board_normalise($doc);
	$id = _board_id($id);
	my ($fp) = grep { ( $_->{'type'} // '' ) eq 'footprint' && ( $_->{'id'} // '' ) eq $id } @{ $doc->{'entities'} };
	return { ok => 0, reason => "no footprint '$id'", entities => $doc->{'entities'} } unless $fp;
	my $pr = $fp->{'props'};
	foreach my $k (qw(x y)) {
		my $v = _board_num( $a{$k} );
		$pr->{$k} = $v if defined $v;
	}
	if ( defined $a{'rotation'} ) {
		my $r = _board_num( $a{'rotation'} );
		$pr->{'rotation'} = ( int( $r / 90 + 0.5 ) * 90 ) % 360 if defined $r;
	}
	$pr->{'side'} = lc("$a{'side'}") eq 'bottom' ? 'bottom' : 'top' if defined $a{'side'} && !ref $a{'side'};
	$pr->{'ref'} = _board_id( $a{'ref'} ) if defined $a{'ref'} && length _board_id( $a{'ref'} );
	$pr->{'nets'} = { %{ $a{'nets'} } } if ref $a{'nets'} eq 'HASH';
	$pr->{'pads'} = _board_pads_for($fp);
	$doc = design_board_normalise($doc);
	my ($clean) = grep { ( $_->{'id'} // '' ) eq $id } @{ $doc->{'entities'} };
	return { ok => 1, id => $id, footprint => $clean, entities => $doc->{'entities'} };
}

sub design_board_add_trace {
	my ($doc, %a) = @_;
	$doc = design_board_normalise($doc);
	my $layer = defined $a{'layer'} && !ref $a{'layer'} ? lc "$a{'layer'}" : 'top';
	$layer = 'bottom' if $layer eq 'copper_bottom' || $layer eq 'bottom';
	$layer = 'top' if $layer ne 'bottom';
	my @pts = grep { defined } map { _board_pt($_) } @{ ref $a{'points'} eq 'ARRAY' ? $a{'points'} : [] };
	return { ok => 0, reason => 'a trace needs at least two points', entities => $doc->{'entities'} } unless scalar @pts >= 2;
	my $width = _board_num( $a{'width_mm'} );
	$width = 0.4 unless defined $width;
	my $id = _board_next_id( $doc, 't' );
	my $trace = {
		type => 'trace', id => $id,
		props => {
			layer => $layer,
			net => defined $a{'net'} && !ref $a{'net'} ? "$a{'net'}" : '',
			width_mm => $width,
			points => \@pts,
		},
		relations => [],
	};
	push @{ $doc->{'entities'} }, $trace;
	$doc = design_board_normalise($doc);
	return { ok => 1, id => $id, trace => $trace, entities => $doc->{'entities'} };
}

sub design_board_add_via {
	my ($doc, %a) = @_;
	$doc = design_board_normalise($doc);
	my $x = _board_num( $a{'x'} );
	my $y = _board_num( $a{'y'} );
	return { ok => 0, reason => 'a via needs x and y', entities => $doc->{'entities'} } unless defined $x && defined $y;
	my $drill = _board_num( $a{'drill_mm'} );
	$drill = 0.6 unless defined $drill;
	my $diam = _board_num( $a{'diameter_mm'} );
	$diam = $drill + 0.4 unless defined $diam;
	my $id = _board_next_id( $doc, 'v' );
	my $via = {
		type => 'via', id => $id,
		props => { x => $x, y => $y, drill_mm => $drill, diameter_mm => $diam, net => defined $a{'net'} && !ref $a{'net'} ? "$a{'net'}" : '' },
		relations => [],
	};
	push @{ $doc->{'entities'} }, $via;
	$doc = design_board_normalise($doc);
	return { ok => 1, id => $id, via => $via, entities => $doc->{'entities'} };
}

sub design_board_delete {
	my ($doc, $id) = @_;
	$doc = design_board_normalise($doc);
	$id = _board_id($id);
	my @keep = grep { ( $_->{'id'} // '' ) ne $id } @{ $doc->{'entities'} };
	return { ok => 0, reason => "no item '$id'", entities => $doc->{'entities'} } if scalar(@keep) == scalar( @{ $doc->{'entities'} } );
	$doc->{'entities'} = \@keep;
	$doc = design_board_normalise($doc);
	return { ok => 1, entities => $doc->{'entities'} };
}

# ---- geometry helpers for connectivity and DRC -----------------------------
sub _board_seg_dist {
	my ( $px, $py, $ax, $ay, $bx, $by ) = @_;
	my $dx = $bx - $ax;
	my $dy = $by - $ay;
	my $len2 = $dx * $dx + $dy * $dy;
	my $t = $len2 > 0 ? ( ( $px - $ax ) * $dx + ( $py - $ay ) * $dy ) / $len2 : 0;
	$t = 0 if $t < 0;
	$t = 1 if $t > 1;
	my $cx = $ax + $t * $dx;
	my $cy = $ay + $t * $dy;
	return sqrt( ( $px - $cx ) ** 2 + ( $py - $cy ) ** 2 );
}

sub _board_seg_seg_dist {
	my ( $a, $b, $c, $d ) = @_;
	my $o = sub { my ( $p, $q, $r ) = @_; ( $q->{'x'} - $p->{'x'} ) * ( $r->{'y'} - $p->{'y'} ) - ( $q->{'y'} - $p->{'y'} ) * ( $r->{'x'} - $p->{'x'} ) };
	my ( $o1, $o2, $o3, $o4 ) = ( $o->( $a, $b, $c ), $o->( $a, $b, $d ), $o->( $c, $d, $a ), $o->( $c, $d, $b ) );
	return 0 if ( ( $o1 > 0 && $o2 < 0 ) || ( $o1 < 0 && $o2 > 0 ) ) && ( ( $o3 > 0 && $o4 < 0 ) || ( $o3 < 0 && $o4 > 0 ) );
	my $d1 = _board_seg_dist( $a->{'x'}, $a->{'y'}, $c->{'x'}, $c->{'y'}, $d->{'x'}, $d->{'y'} );
	my $d2 = _board_seg_dist( $b->{'x'}, $b->{'y'}, $c->{'x'}, $c->{'y'}, $d->{'x'}, $d->{'y'} );
	my $d3 = _board_seg_dist( $c->{'x'}, $c->{'y'}, $a->{'x'}, $a->{'y'}, $b->{'x'}, $b->{'y'} );
	my $d4 = _board_seg_dist( $d->{'x'}, $d->{'y'}, $a->{'x'}, $a->{'y'}, $b->{'x'}, $b->{'y'} );
	my $min = $d1;
	for my $d ( $d2, $d3, $d4 ) { $min = $d if $d < $min; }
	return $min;
}

sub _board_poly_dist {
	my ( $pt, $trace ) = @_;
	my @p = @{ $trace->{'props'}{'points'} };
	my $min = 1e9;
	for my $i ( 0 .. $#p - 1 ) {
		my $d = _board_seg_dist( $pt->{'x'}, $pt->{'y'}, $p[$i]{'x'}, $p[$i]{'y'}, $p[ $i + 1 ]{'x'}, $p[ $i + 1 ]{'y'} );
		$min = $d if $d < $min;
	}
	return $min;
}

sub _board_uf {
	my (%parent);
	$parent{$_} = $_ for @_;
	my $find;
	$find = sub { my ($x) = @_; $parent{$x} = $find->( $parent{$x} ) if $parent{$x} ne $x; return $parent{$x}; };
	my $union = sub {
		my ( $a, $b ) = @_;
		return unless defined $a && defined $b && exists $parent{$a} && exists $parent{$b};
		my ( $ra, $rb ) = ( $find->($a), $find->($b) );
		$parent{$ra} = $rb if $ra ne $rb;
	};
	return ( $find, $union, \%parent );
}

# Extract the connectivity: pads, traces and vias joined where they touch
# (pad/trace overlap, trace endpoint on a trace, via on a trace or pad), then
# group the pads by their net label. A net with two or more pads is routed
# when all its pads are in one component; the ratsnest lists the missing runs.
sub design_board_connectivity {
	my ($doc) = @_;
	$doc = design_board_normalise($doc);
	my @pads = _board_all_pads($doc);
	my @traces = _board_entities( $doc, 'trace' );
	my @vias = _board_entities( $doc, 'via' );
	my @node_ids = ( ( map { 'pad:' . $_->{'pi'} } @pads ), ( map { 'trace:' . $_->{'id'} } @traces ), ( map { 'via:' . $_->{'id'} } @vias ) );
	my ( $find, $union ) = _board_uf(@node_ids);

	foreach my $tr (@traces) {
		my $tw = $tr->{'props'}{'width_mm'} // 0.4;
		my $tid = 'trace:' . $tr->{'id'};
		foreach my $p (@pads) {
			my $r = ( $p->{'w_mm'} > $p->{'h_mm'} ? $p->{'w_mm'} : $p->{'h_mm'} ) / 2;
			my $d = _board_poly_dist( $p, $tr );
			$union->( $tid, 'pad:' . $p->{'pi'} ) if $d <= $r + $tw / 2 + $BOARD_TOL;
		}
	}
	foreach my $v (@vias) {
		my $vid = 'via:' . $v->{'id'};
		my $vd = $v->{'props'}{'diameter_mm'} // 1.0;
		my $vp = { x => $v->{'props'}{'x'}, y => $v->{'props'}{'y'} };
		foreach my $p (@pads) {
			my $r = ( $p->{'w_mm'} > $p->{'h_mm'} ? $p->{'w_mm'} : $p->{'h_mm'} ) / 2;
			my $d = sqrt( ( $p->{'x'} - $vp->{'x'} ) ** 2 + ( $p->{'y'} - $vp->{'y'} ) ** 2 );
			$union->( $vid, 'pad:' . $p->{'pi'} ) if $d <= $r + $vd / 2 + $BOARD_TOL;
		}
		foreach my $tr (@traces) {
			my $tw = $tr->{'props'}{'width_mm'} // 0.4;
			my $d = _board_poly_dist( $vp, $tr );
			$union->( $vid, 'trace:' . $tr->{'id'} ) if $d <= $vd / 2 + $tw / 2 + $BOARD_TOL;
		}
	}
	for my $i ( 0 .. $#traces ) {
		for my $j ( $i + 1 .. $#traces ) {
			my ( $ta, $tb ) = ( $traces[$i], $traces[$j] );
			next unless ( $ta->{'props'}{'layer'} // '' ) eq ( $tb->{'props'}{'layer'} // '' );
			my @pa = @{ $ta->{'props'}{'points'} };
			my @pb = @{ $tb->{'props'}{'points'} };
			my $wa = $ta->{'props'}{'width_mm'} // 0.4;
			my $wb = $tb->{'props'}{'width_mm'} // 0.4;
			my $touch = 0;
			for my $pt ( $pa[0], $pa[-1] ) {
				$touch = 1 if _board_poly_dist( $pt, $tb ) <= $wb / 2 + $wa / 2 + $BOARD_TOL;
			}
			for my $pt ( $pb[0], $pb[-1] ) {
				$touch = 1 if _board_poly_dist( $pt, $ta ) <= $wa / 2 + $wb / 2 + $BOARD_TOL;
			}
			$union->( 'trace:' . $ta->{'id'}, 'trace:' . $tb->{'id'} ) if $touch;
		}
	}

	my %by_net;
	foreach my $p (@pads) {
		my $net = defined $p->{'net'} ? "$p->{'net'}" : '';
		next unless length $net;
		push @{ $by_net{$net} }, $p;
	}
	my @nets;
	my @ratsnest;
	my @unrouted;
	foreach my $net ( sort keys %by_net ) {
		my @np = @{ $by_net{$net} };
		next unless scalar @np >= 2;
		my %roots;
		my %rep;
		foreach my $p (@np) {
			my $r = $find->( 'pad:' . $p->{'pi'} );
			$roots{$r}++;
			$rep{$r} ||= $p;
		}
		my @reps = map { $rep{$_} } sort keys %roots;
		for my $i ( 0 .. $#reps - 1 ) {
			push @ratsnest, {
				net => $net,
				from => { x => $reps[$i]{'x'}, y => $reps[$i]{'y'} },
				to => { x => $reps[ $i + 1 ]{'x'}, y => $reps[ $i + 1 ]{'y'} },
			};
		}
		my $routed = scalar( keys %roots ) == 1 ? 1 : 0;
		push @unrouted, $net unless $routed;
		push @nets, {
			net => $net,
			pads => [ map { $_->{'pi'} } @np ],
			components => scalar( keys %roots ),
			routed => $routed,
		};
	}
	return {
		ok => 1,
		nets => \@nets,
		unrouted => \@unrouted,
		ratsnest => \@ratsnest,
		pads => scalar @pads,
		traces => scalar @traces,
		vias => scalar @vias,
	};
}

# DRC against the board's rule profile: minimum trace width, minimum space
# between different-net traces on the same layer, minimum drill, pads/traces
# close to or past the board edge, and unrouted nets.
sub design_board_drc {
	my ($doc, %opt) = @_;
	$doc = design_board_normalise($doc);
	my $board = _board_board($doc);
	my $profile = $board ? $board->{'props'} : {
		width_mm => 0, height_mm => 0,
		min_trace_mm => $DEFAULT_MIN_TRACE, min_space_mm => $DEFAULT_MIN_SPACE,
		min_drill_mm => $DEFAULT_MIN_DRILL, edge_clearance_mm => $DEFAULT_EDGE_CLEARANCE,
	};
	foreach my $k (qw(min_trace_mm min_space_mm min_drill_mm edge_clearance_mm)) {
		$profile->{$k} = $opt{$k} if defined $opt{$k};
	}
	my $min_trace = $profile->{'min_trace_mm'};
	my $min_space = $profile->{'min_space_mm'};
	my $min_drill = $profile->{'min_drill_mm'};
	my $edge_ec = $profile->{'edge_clearance_mm'};
	my $bw = $profile->{'width_mm'} // 0;
	my $bh = $profile->{'height_mm'} // 0;
	my @pads = _board_all_pads($doc);
	my @traces = _board_entities( $doc, 'trace' );
	my @vias = _board_entities( $doc, 'via' );
	my @results;

	# min_trace_width
	{
		my ( @msgs, @refs );
		foreach my $tr (@traces) {
			my $w = $tr->{'props'}{'width_mm'} // 0.4;
			if ( $w < $min_trace - 1e-9 ) {
				push @msgs, sprintf( "trace %s is %.3g mm wide; the profile minimum is %.3g mm", $tr->{'id'}, $w, $min_trace );
				push @refs, $tr->{'id'};
			}
		}
		push @results, { id => 'min_trace_width', rule => 'min_trace_width', severity => 'error', passed => @msgs ? 0 : 1, refs => \@refs, message => join('; ', @msgs) };
	}
	# min_space: different-net (or unlabelled) traces on the same layer
	{
		my ( @msgs, @refs );
		for my $i ( 0 .. $#traces ) {
			for my $j ( $i + 1 .. $#traces ) {
				my ( $a, $b ) = ( $traces[$i], $traces[$j] );
				next unless ( $a->{'props'}{'layer'} // '' ) eq ( $b->{'props'}{'layer'} // '' );
				my ( $na, $nb ) = ( $a->{'props'}{'net'} // '', $b->{'props'}{'net'} // '' );
				next if length $na && $na eq $nb;
				my $wa = $a->{'props'}{'width_mm'} // 0.4;
				my $wb = $b->{'props'}{'width_mm'} // 0.4;
				my @pa = @{ $a->{'props'}{'points'} };
				my @pb = @{ $b->{'props'}{'points'} };
				my $min = 1e9;
				for my $k ( 0 .. $#pa - 1 ) {
					for my $m ( 0 .. $#pb - 1 ) {
						my $d = _board_seg_seg_dist( $pa[$k], $pa[ $k + 1 ], $pb[$m], $pb[ $m + 1 ] );
						$min = $d if $d < $min;
					}
				}
				my $edge_gap = $min - ( $wa + $wb ) / 2;
				if ( $edge_gap < $min_space - 1e-9 ) {
					push @msgs, sprintf( "trace %s and trace %s are %.3g mm apart; the profile minimum space is %.3g mm", $a->{'id'}, $b->{'id'}, $edge_gap, $min_space );
					push @refs, $a->{'id'}, $b->{'id'};
				}
			}
		}
		push @results, { id => 'min_space', rule => 'min_space', severity => 'error', passed => @msgs ? 0 : 1, refs => \@refs, message => join('; ', @msgs) };
	}
	# min_drill: vias and plated holes
	{
		my ( @msgs, @refs );
		foreach my $v (@vias) {
			my $d = $v->{'props'}{'drill_mm'} // 0;
			if ( $d < $min_drill - 1e-9 ) {
				push @msgs, sprintf( "via %s drill is %.3g mm; the profile minimum is %.3g mm", $v->{'id'}, $d, $min_drill );
				push @refs, $v->{'id'};
			}
		}
		foreach my $p (@pads) {
			my $d = $p->{'drill_mm'} // 0;
			if ( $d > 0 && $d < $min_drill - 1e-9 ) {
				push @msgs, sprintf( "pad %s drill is %.3g mm; the profile minimum is %.3g mm", $p->{'pi'}, $d, $min_drill );
				push @refs, $p->{'pi'};
			}
		}
		push @results, { id => 'min_drill', rule => 'min_drill', severity => 'error', passed => @msgs ? 0 : 1, refs => \@refs, message => join('; ', @msgs) };
	}
	# pad_to_edge: pads and traces outside the board or inside the edge clearance
	{
		my ( @msgs, @refs );
		if ( $bw > 0 && $bh > 0 ) {
			foreach my $p (@pads) {
				my $r = ( $p->{'w_mm'} > $p->{'h_mm'} ? $p->{'w_mm'} : $p->{'h_mm'} ) / 2;
				if ( $p->{'x'} - $r < $edge_ec - 1e-9 || $p->{'y'} - $r < $edge_ec - 1e-9
					|| $p->{'x'} + $r > $bw - $edge_ec + 1e-9 || $p->{'y'} + $r > $bh - $edge_ec + 1e-9 ) {
					push @msgs, sprintf( "pad %s at (%.3g, %.3g) is within %.3g mm of or outside the board edge", $p->{'pi'}, $p->{'x'}, $p->{'y'}, $edge_ec );
					push @refs, $p->{'pi'};
				}
			}
			foreach my $tr (@traces) {
				my $w = $tr->{'props'}{'width_mm'} // 0.4;
				my $bad = 0;
				foreach my $pt ( @{ $tr->{'props'}{'points'} } ) {
					if ( $pt->{'x'} - $w / 2 < $edge_ec - 1e-9 || $pt->{'y'} - $w / 2 < $edge_ec - 1e-9
						|| $pt->{'x'} + $w / 2 > $bw - $edge_ec + 1e-9 || $pt->{'y'} + $w / 2 > $bh - $edge_ec + 1e-9 ) { $bad = 1; last; }
				}
				if ($bad) {
					push @msgs, sprintf( "trace %s runs within %.3g mm of or outside the board edge", $tr->{'id'}, $edge_ec );
					push @refs, $tr->{'id'};
				}
			}
		}
		push @results, { id => 'pad_to_edge', rule => 'pad_to_edge', severity => 'error', passed => @msgs ? 0 : 1, refs => \@refs, message => join('; ', @msgs) };
	}
	# unrouted_nets
	{
		my $conn = design_board_connectivity($doc);
		my @msgs = map { "net $_ has pads that are not connected by copper" } @{ $conn->{'unrouted'} };
		push @results, { id => 'unrouted_nets', rule => 'unrouted_nets', severity => 'error', passed => @msgs ? 0 : 1, refs => [ @{ $conn->{'unrouted'} } ], message => join('; ', @msgs) };
	}

	my %counts = ( total => scalar @results, errors => 0, warnings => 0, passed => 0, failed => 0 );
	foreach my $r (@results) {
		if ( $r->{'passed'} ) { $counts{'passed'}++; }
		else {
			$counts{'failed'}++;
			if ( $r->{'severity'} eq 'error' ) { $counts{'errors'}++; } else { $counts{'warnings'}++; }
		}
	}
	return {
		ok => 1,
		results => \@results,
		counts => \%counts,
		clean => $counts{'errors'} == 0 ? 1 : 0,
		profile => { map { $_ => $profile->{$_} } qw(width_mm height_mm min_trace_mm min_space_mm min_drill_mm edge_clearance_mm) },
	};
}

# Bill of materials by footprint type (reference list and quantity).
sub design_board_bom {
	my ($doc) = @_;
	$doc = design_board_normalise($doc);
	my %groups;
	foreach my $f ( _board_entities( $doc, 'footprint' ) ) {
		my $type = $f->{'props'}{'type'} // '';
		push @{ $groups{$type} }, { ref => $f->{'props'}{'ref'}, id => $f->{'id'} };
	}
	my @items;
	foreach my $type ( sort keys %groups ) {
		my $def = $BOARD_FP{$type} || {};
		my @refs = sort map { defined $_->{'ref'} && length $_->{'ref'} ? $_->{'ref'} : $_->{'id'} } @{ $groups{$type} };
		push @items, { type => $type, title => $def->{'title'} || $type, quantity => scalar @refs, refs => \@refs };
	}
	my $conn = design_board_connectivity($doc);
	return { ok => 1, items => \@items, count => scalar @items, footprints => scalar( _board_entities( $doc, 'footprint' ) ), nets => $conn->{'nets'} };
}

# Snap to the nearest pad centre within the radius, else to the 2.54 mm (0.1 in)
# placement grid.
sub design_board_snap {
	my ($doc, $x, $y, %opt) = @_;
	$doc = design_board_normalise($doc);
	my @pads = _board_all_pads($doc);
	my $x0 = _board_num($x) // 0;
	my $y0 = _board_num($y) // 0;
	my $radius = _board_num( $opt{'radius'} );
	$radius = 3 unless defined $radius && $radius > 0;
	my $grid = _board_num( $opt{'grid'} );
	$grid = 2.54 unless defined $grid && $grid >= 0;
	my ( $best, $best_d );
	foreach my $p (@pads) {
		my $d = sqrt( ( $p->{'x'} - $x0 ) ** 2 + ( $p->{'y'} - $y0 ) ** 2 );
		if ( $d <= $radius && ( !defined $best_d || $d < $best_d ) ) {
			$best_d = $d;
			$best = { kind => 'pad', x => $p->{'x'}, y => $p->{'y'}, pad => $p->{'pi'}, distance => 0 + sprintf( '%.4g', $d ) };
		}
	}
	return { ok => 1, snap => $best } if $best;
	if ( $grid > 0 ) {
		my $gx = sprintf( '%.4f', int( $x0 / $grid + ( $x0 >= 0 ? 0.5 : -0.5 ) ) * $grid ) + 0;
		my $gy = sprintf( '%.4f', int( $y0 / $grid + ( $y0 >= 0 ? 0.5 : -0.5 ) ) * $grid ) + 0;
		return { ok => 1, snap => { kind => 'grid', x => 0 + $gx, y => 0 + $gy, distance => 0 + sprintf( '%.4g', sqrt( ( $gx - $x0 ) ** 2 + ( $gy - $y0 ) ** 2 ) ) } };
	}
	return { ok => 1, snap => { kind => 'free', x => $x0, y => $y0, distance => 0 } };
}

# The single dispatcher the page posts to (/manager/design/board).
# op: schema | footprints | normalise | add_board | add_footprint | set_footprint |
# add_trace | add_via | delete | connectivity | drc | bom | snap.
sub design_board_handle {
	my ($req) = @_;
	$req = {} unless ref $req eq 'HASH';
	my $op = lc( defined $req->{'op'} ? "$req->{'op'}" : 'schema' );
	my $doc = ref $req->{'document'} eq 'HASH' ? $req->{'document'} : { entities => [] };
	my %opt;
	for my $k (qw(min_trace_mm min_space_mm min_drill_mm edge_clearance_mm grid radius)) {
		$opt{$k} = $req->{$k} if defined $req->{$k};
	}
	my %args = %{$req};
	my $finish = sub {
		my ($res) = @_;
		my $norm = design_board_normalise($doc);
		$res->{'entities'} = $norm->{'entities'} unless ref $res->{'entities'} eq 'ARRAY';
		$res->{'ok'} = 1 unless defined $res->{'ok'};
		return $res;
	};
	return { ok => 1, schema => design_board_schema() } if $op eq 'schema';
	return { ok => 1, footprints => design_board_footprints(), types => [ @BOARD_TYPES ] } if $op eq 'footprints';
	return $finish->( { ok => 1 } ) if $op eq 'normalise';
	return $finish->( design_board_add_board( $doc, %args ) ) if $op eq 'add_board';
	return $finish->( design_board_add_footprint( $doc, %args ) ) if $op eq 'add_footprint';
	return $finish->( design_board_set_footprint( $doc, $req->{'id'}, %args ) ) if $op eq 'set_footprint';
	return $finish->( design_board_add_trace( $doc, %args ) ) if $op eq 'add_trace';
	return $finish->( design_board_add_via( $doc, %args ) ) if $op eq 'add_via';
	return $finish->( design_board_delete( $doc, $req->{'id'} ) ) if $op eq 'delete';
	return $finish->( design_board_connectivity($doc) ) if $op eq 'connectivity';
	return $finish->( design_board_drc( $doc, %opt ) ) if $op eq 'drc';
	return $finish->( design_board_bom($doc) ) if $op eq 'bom';
	return $finish->( design_board_snap( $doc, $req->{'x'}, $req->{'y'}, %opt ) ) if $op eq 'snap';
	return { ok => 1, gerber => design_board_gerber($doc), check => design_board_gerber_check($doc) } if $op eq 'gerber';
	return design_board_gerber_check($doc) if $op eq 'gerber_check';
	return design_board_drill($doc) if $op eq 'drill';
	return design_board_drill_check($doc) if $op eq 'drill_check';
	return design_board_fab_check( $doc, %opt ) if $op eq 'fab_check';
	return design_board_enclosure( $doc, %opt ) if $op eq 'enclosure';
	return design_board_stl( $doc, %opt ) if $op eq 'stl';
	return design_board_3mf( $doc, %opt ) if $op eq '3mf' || $op eq 'enclosure_3mf';
	return design_board_assembly( $doc, %opt ) if $op eq 'assembly';
	return design_board_bom_csv($doc) if $op eq 'bom_csv';
	return design_board_packet( $doc, %opt ) if $op eq 'packet';
	if ( $op eq 'packet' ) { return design_board_packet( $doc, %opt ); }
	return { ok => 0, error => 'unknown board op', reason => "unknown board op '$op'", entities => design_board_normalise($doc)->{'entities'} };
}

1;
