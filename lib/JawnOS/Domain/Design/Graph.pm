#!/usr/bin/perl
package subs;

# Design slice 12: the Graph view over the kernel's entity graph. Any design
# document's entities become nodes and their relations (and connector
# entities - a link or a seam - become node-to-node edges). The layout is a
# deterministic breadth-first layering from the highest-degree node, so the
# same document always draws the same picture; a node whose entity carries
# props.x/props.y keeps its dragged position. The diagram exports as SVG and
# as a PDF through JawnOS::PDF. Loaded on demand by Domain/Loader.pm.
use strict;
use warnings;
use utf8;
use Digest::SHA qw(sha256_hex);
use JawnOS::PDF ();

my $GRAPH_DX = 170;
my $GRAPH_DY = 96;
my $GRAPH_NODE_W = 120;
my $GRAPH_NODE_H = 40;

sub _graph_num {
	my ( $v, $default ) = @_;
	return $default unless defined $v && !ref $v;
	my $s = "$v";
	return $default unless $s =~ /\A[+-]?(?:\d+\.?\d*|\.\d+)\z/;
	return 0 + $s;
}

sub _graph_text {
	my ($v) = @_;
	return '' unless defined $v && !ref $v;
	return "$v";
}

sub _graph_xml {
	my ($v) = @_;
	$v = _graph_text($v);
	$v =~ s/&/&amp;/g;
	$v =~ s/</&lt;/g;
	$v =~ s/>/&gt;/g;
	$v =~ s/"/&quot;/g;
	$v =~ s/'/&#39;/g;
	return $v;
}

# A connector entity names its two endpoints in props: a link has from/to, a
# seam has piece_a/piece_b. Returns the two ids (empty strings when absent).
sub _graph_connector_ends {
	my ($e) = @_;
	my $p = ref $e->{'props'} eq 'HASH' ? $e->{'props'} : {};
	my $type = lc _graph_text( $e->{'type'} );
	return ( _graph_text( $p->{'from'} ), _graph_text( $p->{'to'} ) ) if $type eq 'link';
	return ( _graph_text( $p->{'piece_a'} ), _graph_text( $p->{'piece_b'} ) ) if $type eq 'seam';
	return ( '', '' );
}

sub _graph_entities {
	my ($doc) = @_;
	return @{ ref $doc->{'entities'} eq 'ARRAY' ? $doc->{'entities'} : [] };
}

# The graph the view draws: nodes (one per non-connector entity) and edges
# (connector entities collapsed to a single node-to-node edge plus every
# entity relation). A dangling endpoint keeps its edge and is named in the
# edge's missing list so the renderer can mark it.
sub design_graph_data {
	my ( $doc, %opt ) = @_;
	$doc = {} unless ref $doc eq 'HASH';
	my %connector = map { ( $_ => 1 ) } qw(link seam);
	my %detail = map { ( $_ => 1 ) } qw(interface address dhcp_range route port rack room);
	my @entities = grep { ref $_ eq 'HASH' && defined $_->{'id'} && length $_->{'id'} } _graph_entities($doc);
	my %by_id = map { ( $_->{'id'} => $_ ) } @entities;
	my ( @nodes, @edges );
	my %have_node;
	for my $e (@entities) {
		my $type = lc _graph_text( $e->{'type'} );
		next if $connector{$type} && !$opt{'include_connectors'};
		next if $detail{$type};
		my $p = ref $e->{'props'} eq 'HASH' ? $e->{'props'} : {};
		my $label = length _graph_text( $p->{'name'} ) ? _graph_text( $p->{'name'} ) : ( length _graph_text( $p->{'label'} ) ? _graph_text( $p->{'label'} ) : $e->{'id'} );
		my $detail = '';
		if ( $type eq 'device' ) {
			$detail = join( ' ', grep { length } ( _graph_text( $p->{'kind'} ), _graph_text( $p->{'vendor'} ) ) );
		}
		elsif ( $type eq 'vlan' ) { $detail = 'vlan ' . _graph_text( $p->{'vlan_id'} ); }
		elsif ( $type eq 'subnet' ) { $detail = _graph_text( $p->{'cidr'} ); }
		elsif ( $type eq 'address' ) { $detail = _graph_text( $p->{'ip'} ); }
		push @nodes, {
			id => $e->{'id'}, kind => ( length $type ? $type : 'node' ), label => $label, detail => $detail,
			x => ( defined $p->{'x'} ? _graph_num( $p->{'x'}, undef ) : undef ),
			y => ( defined $p->{'y'} ? _graph_num( $p->{'y'}, undef ) : undef ),
		};
		$have_node{ $e->{'id'} } = 1;
	}
	my %edge_seen;
	my $add_edge = sub {
		my ( $from, $to, $type, $label, $id ) = @_;
		$from = _graph_text($from);
		$to = _graph_text($to);
		return unless length $from && length $to;
		my $from_type = $by_id{$from} ? lc _graph_text( $by_id{$from}{'type'} ) : '';
		my $to_type = $by_id{$to} ? lc _graph_text( $by_id{$to}{'type'} ) : '';
		return if $detail{$from_type} || $detail{$to_type};
		my $key = "$from\0$to\0$type";
		return if $edge_seen{$key}++;
		my @missing = grep { !$have_node{$_} } ( $from, $to );
		push @edges, {
			id => ( defined $id && length $id ? $id : "$from-$to" ),
			from => $from, to => $to, type => ( length _graph_text($type) ? _graph_text($type) : 'edge' ),
			label => _graph_text($label), missing => \@missing,
		};
	};
	for my $e (@entities) {
		my $type = lc _graph_text( $e->{'type'} );
		my $p = ref $e->{'props'} eq 'HASH' ? $e->{'props'} : {};
		if ( $connector{$type} ) {
			my ( $a, $b ) = _graph_connector_ends($e);
			$add_edge->( $a, $b, $type, ( _graph_text( $p->{'run_path'} ) || _graph_text( $p->{'name'} ) ), $e->{'id'} );
			next;
		}
		for my $rel ( @{ ref $e->{'relations'} eq 'ARRAY' ? $e->{'relations'} : [] } ) {
			next unless ref $rel eq 'HASH';
			my $to = _graph_text( $rel->{'to'} );
			next unless length $to;
			my $to_type = $by_id{$to} ? lc _graph_text( $by_id{$to}{'type'} ) : '';
			next if $connector{$to_type} || $detail{$to_type};
			$add_edge->( $e->{'id'}, $to, _graph_text( $rel->{'type'} ) || 'rel', '', '' );
		}
	}
	return { ok => 1, nodes => \@nodes, edges => \@edges, node_count => scalar @nodes, edge_count => scalar @edges };
}

# Deterministic layering: build the adjacency from the edges over the node ids,
# root each component at its highest-degree node (ties by id), assign levels by
# breadth-first distance and place each level in a column.
sub design_graph_layout {
	my ( $doc, %opt ) = @_;
	my $g = ref $doc eq 'HASH' && ref $doc->{'nodes'} eq 'ARRAY' ? $doc : design_graph_data($doc, %opt);
	my @nodes = @{ $g->{'nodes'} || [] };
	my %pos;
	my %adj = map { ( $_->{'id'} => [] ) } @nodes;
	for my $ed ( @{ $g->{'edges'} || [] } ) {
		next unless exists $adj{ $ed->{'from'} } && exists $adj{ $ed->{'to'} };
		push @{ $adj{ $ed->{'from'} } }, $ed->{'to'};
		push @{ $adj{ $ed->{'to'} } }, $ed->{'from'};
	}
	$adj{$_} = [ sort @{ $adj{$_} } ] for keys %adj;
	my %degree = map { ( $_ => scalar @{ $adj{$_} } ) } keys %adj;
	my %placed;
	my @combined = sort { $a->{'id'} cmp $b->{'id'} } @nodes;
	my @ids = map { $_->{'id'} } @combined;
	my @components;
	for my $id (@ids) {
		next if $placed{$id}++;
		my @comp = ($id);
		my @q = ($id);
		while (@q) {
			my $cur = shift @q;
			for my $nb ( @{ $adj{$cur} || [] } ) {
				next if $placed{$nb}++;
				push @comp, $nb;
				push @q, $nb;
			}
		}
		push @components, \@comp;
	}
	my $col = 0;
	for my $comp (@components) {
		my ($root) = sort { $degree{$b} <=> $degree{$a} || $a cmp $b } @{$comp};
		my %level = ( $root => 0 );
		my @q = ($root);
		while (@q) {
			my $cur = shift @q;
			for my $nb ( @{ $adj{$cur} || [] } ) {
				next if exists $level{$nb};
				$level{$nb} = $level{$cur} + 1;
				push @q, $nb;
			}
		}
		my %buckets;
		for my $id ( sort @{$comp} ) { push @{ $buckets{ $level{$id} // 0 } }, $id; }
		my $max_level = 0;
		for my $l ( keys %buckets ) { $max_level = $l if $l > $max_level; }
		for my $l ( 0 .. $max_level ) {
			my @in = @{ $buckets{$l} || [] };
			my $i = 0;
			for my $id (@in) {
				$pos{$id} = { x => 40 + ( $col + $l ) * $GRAPH_DX, y => 40 + $i * $GRAPH_DY };
				$i++;
			}
		}
		$col += $max_level + 1;
	}
	for my $n (@combined) {
		my $p = $pos{ $n->{'id'} } || { x => 40, y => 40 };
		my $x = ( defined $n->{'x'} && !ref $n->{'x'} ) ? _graph_num( $n->{'x'}, $p->{'x'} ) : $p->{'x'};
		my $y = ( defined $n->{'y'} && !ref $n->{'y'} ) ? _graph_num( $n->{'y'}, $p->{'y'} ) : $p->{'y'};
		$n->{'x'} = $x;
		$n->{'y'} = $y;
	}
	return { ok => 1, nodes => \@nodes, edges => $g->{'edges'}, node_count => scalar @nodes, edge_count => scalar @{ $g->{'edges'} || [] } };
}

sub _graph_bounds {
	my ($nodes) = @_;
	my ( $minx, $miny, $maxx, $maxy );
	for my $n ( @{$nodes} ) {
		my $x = _graph_num( $n->{'x'}, 0 );
		my $y = _graph_num( $n->{'y'}, 0 );
		$minx = $x if !defined $minx || $x < $minx;
		$miny = $y if !defined $miny || $y < $miny;
		$maxx = $x if !defined $maxx || $x > $maxx;
		$maxy = $y if !defined $maxy || $y > $maxy;
	}
	return { minx => ( defined $minx ? $minx : 0 ), miny => ( defined $miny ? $miny : 0 ), maxx => ( defined $maxx ? $maxx : 0 ), maxy => ( defined $maxy ? $maxy : 0 ) };
}

# The diagram as SVG: one line per edge, a rounded rectangle with the node's
# label and detail per node. Sizes are in layout units (pixels).
sub design_graph_svg {
	my ( $doc, %opt ) = @_;
	my $layout = design_graph_layout($doc, %opt);
	my @nodes = @{ $layout->{'nodes'} };
	my @edges = @{ $layout->{'edges'} || [] };
	my $b = _graph_bounds( \@nodes );
	my $pad = 24;
	my $w = $GRAPH_NODE_W;
	my $h = $GRAPH_NODE_H;
	my $width = int( $b->{'maxx'} - $b->{'minx'} + $w + $pad * 2 );
	my $height = int( $b->{'maxy'} - $b->{'miny'} + $h + $pad * 2 );
	my %at = map { ( $_->{'id'} => { cx => _graph_num( $_->{'x'}, 0 ) - $b->{'minx'} + $pad + $w / 2, cy => _graph_num( $_->{'y'}, 0 ) - $b->{'miny'} + $pad + $h / 2 } ) } @nodes;
	my @out;
	push @out, qq{<?xml version="1.0" encoding="UTF-8"?>};
	push @out, sprintf( '<svg xmlns="http://www.w3.org/2000/svg" width="%d" height="%d" viewBox="0 0 %d %d" class="design_graph_svg">', $width, $height, $width, $height );
	push @out, '<title>' . _graph_xml( _graph_text( $doc->{'name'} ) || 'Design graph' ) . '</title>';
	push @out, '<g class="design_graph_edges">';
	my %missing;
	for my $ed (@edges) {
		my $a = $at{ $ed->{'from'} };
		my $c = $at{ $ed->{'to'} };
		$missing{ $ed->{'from'} } = 1 unless $a;
		$missing{ $ed->{'to'} } = 1 unless $c;
		my $from = $a || { cx => $pad, cy => $pad };
		my $to = $c || { cx => $w + $pad, cy => $height - $pad };
		push @out, sprintf( '<line x1="%.1f" y1="%.1f" x2="%.1f" y2="%.1f" class="edge %s" data-edge="%s"/>', $from->{'cx'}, $from->{'cy'}, $to->{'cx'}, $to->{'cy'}, _graph_xml( $ed->{'type'} ), _graph_xml( $ed->{'id'} ) );
	}
	push @out, '</g>';
	push @out, '<g class="design_graph_nodes">';
	for my $n ( sort { $a->{'id'} cmp $b->{'id'} } @nodes ) {
		my $cx = $at{ $n->{'id'} }{'cx'};
		my $cy = $at{ $n->{'id'} }{'cy'};
		my $x = $cx - $w / 2;
		my $y = $cy - $h / 2;
		push @out, sprintf( '<g class="node %s" data-node="%s">', _graph_xml( $n->{'kind'} ), _graph_xml( $n->{'id'} ) );
		push @out, sprintf( '<rect x="%.1f" y="%.1f" width="%d" height="%d" rx="6" ry="6"/>', $x, $y, $w, $h );
		push @out, sprintf( '<text x="%.1f" y="%.1f" text-anchor="middle" class="label">%s</text>', $cx, $cy - 4, _graph_xml( $n->{'label'} ) );
		push @out, sprintf( '<text x="%.1f" y="%.1f" text-anchor="middle" class="detail">%s</text>', $cx, $cy + 11, _graph_xml( $n->{'detail'} || $n->{'kind'} ) );
		push @out, '</g>';
	}
	push @out, '</g></svg>';
	my $svg = join( "\n", @out ) . "\n";
	return {
		ok => 1, format => 'svg', svg => $svg, byte_length => length $svg,
		sha256 => sha256_hex($svg), node_count => scalar @nodes, edge_count => scalar @edges,
		width => $width, height => $height,
	};
}

# The same diagram as a PDF page through JawnOS::PDF: edges as rules, nodes as
# rectangles with their label and detail.
sub design_graph_pdf {
	my ( $doc, %opt ) = @_;
	my $layout = design_graph_layout($doc, %opt);
	my @nodes = @{ $layout->{'nodes'} };
	my @edges = @{ $layout->{'edges'} || [] };
	my $b = _graph_bounds( \@nodes );
	my $pdf = JawnOS::PDF->new( size => ( $opt{'size'} || 'a4' ), quiet => 1 );
	my ( $mx, $my ) = $pdf->margin;
	my $avail_w = $pdf->width - $mx * 2;
	my $avail_h = $pdf->height - $my * 2;
	my $content_w = ( $b->{'maxx'} - $b->{'minx'} ) + $GRAPH_NODE_W + 48;
	my $content_h = ( $b->{'maxy'} - $b->{'miny'} ) + $GRAPH_NODE_H + 48;
	my $scale = 1;
	$scale = $avail_w / $content_w if $content_w > 0 && $avail_w / $content_w < $scale;
	$scale = $avail_h / $content_h if $content_h > 0 && $avail_h / $content_h < $scale;
	my $tx = sub { $mx + ( $_[0] - $b->{'minx'} + 24 ) * $scale };
	my $ty = sub { $my + ( $_[0] - $b->{'miny'} + 24 ) * $scale };
	my %at = map { ( $_->{'id'} => { cx => _graph_num( $_->{'x'}, 0 ) + $GRAPH_NODE_W / 2, cy => _graph_num( $_->{'y'}, 0 ) + $GRAPH_NODE_H / 2 } ) } @nodes;
	$pdf->text( _graph_text( $doc->{'name'} ) || 'Design graph', $mx, $my - 8, font => 'Helvetica-Bold', size => 12 );
	for my $ed (@edges) {
		my $a = $at{ $ed->{'from'} } || { cx => 0, cy => 0 };
		my $c = $at{ $ed->{'to'} } || { cx => $GRAPH_NODE_W * 2, cy => $GRAPH_NODE_H * 2 };
		$pdf->rule( $tx->( $a->{'cx'} ), $ty->( $a->{'cy'} ), $tx->( $c->{'cx'} ), $ty->( $c->{'cy'} ), width => 0.5, color => [ 0.55, 0.55, 0.55 ] );
	}
	for my $n ( sort { $a->{'id'} cmp $b->{'id'} } @nodes ) {
		my $x = $tx->( _graph_num( $n->{'x'}, 0 ) );
		my $y = $ty->( _graph_num( $n->{'y'}, 0 ) );
		my $w = $GRAPH_NODE_W * $scale;
		my $h = $GRAPH_NODE_H * $scale;
		$pdf->rect( $x, $y, $w, $h, fill => [ 0.94, 0.96, 1 ], stroke => 1, color => [ 0.2, 0.3, 0.5 ], line_width => 0.6 );
		$pdf->text( $n->{'label'}, $x + 4, $y + $h * 0.45, font => 'Helvetica-Bold', size => ( 8 * $scale < 5 ? 5 : 8 * $scale ) );
		$pdf->text( $n->{'detail'} || $n->{'kind'} || '', $x + 4, $y + $h * 0.8, font => 'Helvetica', size => ( 6 * $scale < 4 ? 4 : 6 * $scale ) );
	}
	my $data = $pdf->bytes();
	return { ok => 1, format => 'pdf', data => $data, byte_length => length $data, page_count => $pdf->page_count, sha256 => sha256_hex($data), node_count => scalar @nodes, edge_count => scalar @edges };
}

# Move a node: store the dragged position on the entity props so it survives
# a save and a re-open.
sub design_graph_move {
	my ( $doc, $id, $x, $y ) = @_;
	my $base = ref $doc eq 'HASH' ? { %{$doc} } : {};
	$base->{'entities'} = ref $doc->{'entities'} eq 'ARRAY' ? [ map { ref $_ eq 'HASH' ? { %{$_} } : $_ } @{ $doc->{'entities'} } ] : [];
	my $pid = _graph_text($id);
	my $found = 0;
	for my $e ( @{ $base->{'entities'} } ) {
		next unless ref $e eq 'HASH' && ( $e->{'id'} // '' ) eq $pid;
		$e->{'props'} = {} unless ref $e->{'props'} eq 'HASH';
		$e->{'props'} = { %{$e->{'props'}} };
		$e->{'props'}{'x'} = _graph_num( $x, 0 );
		$e->{'props'}{'y'} = _graph_num( $y, 0 );
		$found = 1;
		last;
	}
	return { ok => ( $found ? 1 : 0 ), id => $pid, x => _graph_num( $x, 0 ), y => _graph_num( $y, 0 ), entities => $base->{'entities'}, reason => ( $found ? '' : "no node '$pid'" ) };
}

sub design_graph_handle {
	my ($req) = @_;
	$req = {} unless ref $req eq 'HASH';
	my $op = lc( defined $req->{'op'} ? "$req->{'op'}" : 'data' );
	my $doc = ref $req->{'document'} eq 'HASH' ? $req->{'document'} : { entities => [] };
	my %args = %{$req};
	return design_graph_data( $doc, %args ) if $op eq 'data' || $op eq 'nodes' || $op eq 'edges';
	return design_graph_layout( $doc, %args ) if $op eq 'layout';
	if ( $op eq 'pdf' || $op eq 'export_pdf' ) {
		require MIME::Base64;
		my $res = design_graph_pdf( $doc, %args );
		$res->{'filename'} = 'graph.pdf';
		$res->{'mime'} = 'application/pdf';
		my $raw = $res->{'data'};
		$res->{'encoding'} = 'base64';
		$res->{'data'} = MIME::Base64::encode_base64( $raw, '' );
		return $res;
	}
	if ( $op eq 'svg' || $op eq 'export_svg' ) {
		my $res = design_graph_svg( $doc, %args );
		$res->{'filename'} = 'graph.svg';
		$res->{'mime'} = 'image/svg+xml';
		return $res;
	}
	return { ok => 0, error => 'unknown graph op', reason => "unknown graph op '$op'" };
}

1;
