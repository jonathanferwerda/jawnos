#!/usr/bin/perl
package subs;

# Network pack (slice 12): a site network modelled on the Design document's
# typed entity graph - devices (router, switch, access point, server,
# workstation, camera, printer, pd, ubiquiti, generic), interfaces, links
# (type, length, run path), VLANs, subnets, addresses, DHCP ranges, routes,
# rooms, racks and ports. The device library starts blank; the house roster is
# never seeded in. Advisory rules check subnet overlap, duplicate addresses,
# gateways and addresses outside their subnet, links to a missing device,
# topology loops and single points of failure, port capacity, VLAN consistency,
# access VLANs joined by a link and link/interface speed mismatches. Generators
# export the IP plan and cabling schedule (rows, CSV and PDF), a device config
# template per vendor type and the network packet. Loaded on demand by
# lib/JawnOS/Domain/Loader.pm.
use strict;
use warnings;
use utf8;

my @NET_DEVICE_KINDS = qw(router switch access_point server workstation camera printer pd ubiquiti generic);
my @NET_LINK_TYPES = qw(copper fibre wifi dac);
my @NET_VENDORS = qw(pd ubiquiti generic);
my @NET_INTERFACE_MODES = qw(access trunk);
my @NET_ROUTE_KINDS = qw(static rule);
my %NET_LINK_NOMINAL = ( copper => 1000, fibre => 10000, wifi => 300, dac => 10000 );

# The rule ids this pack declares (severity 'error' fails a review, 'warning'
# is an advisory capacity or design note).
my @NET_RULES = (
	[ 'subnet_overlap', 'error' ],
	[ 'duplicate_address', 'error' ],
	[ 'gateway_outside_subnet', 'error' ],
	[ 'link_missing_device', 'error' ],
	[ 'vlan_consistency', 'error' ],
	[ 'loop_spof', 'warning' ],
	[ 'port_capacity', 'warning' ],
	[ 'link_vlan_mismatch', 'warning' ],
	[ 'link_speed_mismatch', 'warning' ],
);

sub _net_num {
	my ( $v, $default ) = @_;
	return $default unless defined $v && !ref $v;
	my $s = "$v";
	return $default unless $s =~ /\A[+-]?(?:\d+\.?\d*|\.\d+)\z/;
	return 0 + $s;
}

sub _net_trim {
	my ($v) = @_;
	return '' unless defined $v && !ref $v;
	my $s = "$v";
	$s =~ s/^\s+|\s+$//g;
	return $s;
}

sub _net_id {
	my ($v) = @_;
	my $s = _net_trim($v);
	$s =~ s/[^A-Za-z0-9_.:-]/_/g;
	return $s;
}

sub _net_flag {
	my ($v) = @_;
	return 0 unless defined $v && !ref $v;
	return 0 if "$v" eq '' || "$v" eq '0';
	return 1;
}

sub _net_ip_to_int {
	my ($ip) = @_;
	my $s = _net_trim($ip);
	return undef unless $s =~ /\A(\d{1,3})\.(\d{1,3})\.(\d{1,3})\.(\d{1,3})\z/;
	my @o = ( $1, $2, $3, $4 );
	for my $o (@o) { return undef if $o > 255; }
	return ( ( $o[0] << 24 ) | ( $o[1] << 16 ) | ( $o[2] << 8 ) | $o[3] );
}

sub _net_int_to_ip {
	my ($n) = @_;
	return undef unless defined $n;
	$n = int($n);
	return sprintf( '%d.%d.%d.%d', ( $n >> 24 ) & 255, ( $n >> 16 ) & 255, ( $n >> 8 ) & 255, $n & 255 );
}

# Parse a CIDR block: returns the network and broadcast integers and the
# normalised cidr text, or undef when the text is not a valid IPv4 block.
sub _net_cidr_parse {
	my ($cidr) = @_;
	my $s = _net_trim($cidr);
	return undef unless $s =~ m{\A([0-9.]+)/(\d{1,2})\z};
	my ( $ip, $bits ) = ( $1, $2 );
	my $ipn = _net_ip_to_int($ip);
	return undef unless defined $ipn && $bits >= 0 && $bits <= 32;
	my $mask = $bits == 0 ? 0 : ( ( 0xFFFFFFFF << ( 32 - $bits ) ) & 0xFFFFFFFF );
	my $net = $ipn & $mask;
	return {
		ip => $ip, ip_int => $ipn, bits => $bits, mask => $mask,
		network => $net,
		broadcast => ( $net | ( ~$mask & 0xFFFFFFFF ) ),
		cidr => _net_int_to_ip($net) . "/$bits",
	};
}

sub _net_cidr_contains {
	my ( $cidr, $ip ) = @_;
	my $c = ref $cidr eq 'HASH' ? $cidr : _net_cidr_parse($cidr);
	my $ipn = ref $ip eq 'HASH' ? ($ip->{'ip_int'} // undef) : _net_ip_to_int($ip);
	return 0 unless $c && defined $ipn;
	return ( ( $ipn & $c->{'mask'} ) == $c->{'network'} ) ? 1 : 0;
}

sub _net_cidr_overlap {
	my ( $a, $b ) = @_;
	my $ca = ref $a eq 'HASH' ? $a : _net_cidr_parse($a);
	my $cb = ref $b eq 'HASH' ? $b : _net_cidr_parse($b);
	return 0 unless $ca && $cb;
	return ( $ca->{'network'} <= $cb->{'broadcast'} && $cb->{'network'} <= $ca->{'broadcast'} ) ? 1 : 0;
}

sub design_network_device_types {
	return [ @NET_DEVICE_KINDS ];
}

sub design_network_schema {
	return {
		id => 'network',
		title => 'Network',
		entity_schema => {
			device => { props => { name => 'string', kind => [@NET_DEVICE_KINDS], vendor => [@NET_VENDORS], model => 'string', room => 'string', rack => 'string', ports => 'number', x => 'number', y => 'number' } },
			interface => { props => { device => 'string', name => 'string', port => 'number', speed_mbps => 'number', mode => [@NET_INTERFACE_MODES], vlan => 'number', vlans => 'array' } },
			link => { props => { from => 'string', to => 'string', from_interface => 'string', to_interface => 'string', type => [@NET_LINK_TYPES], length_m => 'number', run_path => 'string', speed_mbps => 'number' } },
			vlan => { props => { vlan_id => 'number', name => 'string', purpose => 'string' } },
			subnet => { props => { cidr => 'string', vlan => 'number', name => 'string', gateway => 'string', dhcp => 'boolean' } },
			address => { props => { ip => 'string', subnet => 'string', host => 'string', device => 'string', dhcp => 'boolean' } },
			dhcp_range => { props => { subnet => 'string', start => 'string', end => 'string' } },
			route => { props => { kind => [@NET_ROUTE_KINDS], destination => 'string', via => 'string', metric => 'number' } },
			room => { props => { name => 'string', x => 'number', y => 'number' } },
			rack => { props => { name => 'string', room => 'string', height_u => 'number' } },
			port => { props => { name => 'string', room => 'string', device => 'string', interface => 'string' } },
		},
		primitives => [ 'graph_flow', 'geometry' ],
		rules => [ map { { id => $_->[0], severity => $_->[1] } } @NET_RULES ],
		views => [ 'sketch', 'graph', 'sheet' ],
		exporters => [
			{ id => 'network_ip_plan', format => 'csv', label => 'IP plan CSV', run => 'design_network_ip_plan' },
			{ id => 'network_cabling', format => 'csv', label => 'Cabling schedule CSV', run => 'design_network_cabling_schedule' },
			{ id => 'network_config', format => 'txt', label => 'Config template', run => 'design_network_config_template' },
			{ id => 'network_diagram', format => 'svg', label => 'Diagram SVG', run => 'design_graph_svg' },
		],
	};
}

sub _net_clean_rel {
	my ($rel) = @_;
	return undef unless ref $rel eq 'HASH';
	my $t = _net_trim( $rel->{'type'} );
	my $to = _net_id( $rel->{'to'} );
	return undef unless length $t && length $to;
	return { type => $t, to => $to };
}

sub _net_clean_relations {
	my ($e) = @_;
	my @out;
	for my $rel ( @{ ref $e->{'relations'} eq 'ARRAY' ? $e->{'relations'} : [] } ) {
		my $c = _net_clean_rel($rel);
		push @out, $c if $c;
	}
	return \@out;
}

sub _net_clean_device {
	my ($e) = @_;
	my $id = _net_id( $e->{'id'} );
	return undef unless length $id;
	my $p = ref $e->{'props'} eq 'HASH' ? $e->{'props'} : {};
	my $kind = lc _net_trim( $p->{'kind'} );
	$kind = 'generic' unless grep { $_ eq $kind } @NET_DEVICE_KINDS;
	my $vendor = lc _net_trim( $p->{'vendor'} );
	$vendor = 'generic' unless grep { $_ eq $vendor } @NET_VENDORS;
	my $name = _net_trim( $p->{'name'} );
	return {
		type => 'device', id => $id,
		props => {
			name => ( length $name ? $name : $id ),
			kind => $kind, vendor => $vendor,
			model => _net_trim( $p->{'model'} ),
			room => _net_id( $p->{'room'} ),
			rack => _net_id( $p->{'rack'} ),
			ports => int( _net_num( $p->{'ports'}, 0 ) + 0.5 ),
			x => _net_num( $p->{'x'}, 0 ),
			y => _net_num( $p->{'y'}, 0 ),
		},
		relations => _net_clean_relations($e),
	};
}

sub _net_clean_interface {
	my ($e) = @_;
	my $id = _net_id( $e->{'id'} );
	return undef unless length $id;
	my $p = ref $e->{'props'} eq 'HASH' ? $e->{'props'} : {};
	my $mode = lc _net_trim( $p->{'mode'} );
	$mode = 'access' unless grep { $_ eq $mode } @NET_INTERFACE_MODES;
	my @vlans;
	if ( ref $p->{'vlans'} eq 'ARRAY' ) {
		for my $v ( @{ $p->{'vlans'} } ) {
			my $n = _net_num( $v, undef );
			push @vlans, int( $n + 0.5 ) if defined $n && $n >= 1 && $n <= 4094;
		}
	}
	my $device = _net_id( $p->{'device'} );
	my $name = _net_trim( $p->{'name'} );
	my @rel = @{ _net_clean_relations($e) };
	push @rel, { type => 'on', to => $device } if length $device && !grep { ( $_->{'type'} // '' ) eq 'on' && ( $_->{'to'} // '' ) eq $device } @rel;
	return {
		type => 'interface', id => $id,
		props => {
			device => $device,
			name => ( length $name ? $name : $id ),
			port => int( _net_num( $p->{'port'}, 0 ) + 0.5 ),
			speed_mbps => _net_num( $p->{'speed_mbps'}, 0 ),
			mode => $mode,
			vlan => int( _net_num( $p->{'vlan'}, 0 ) + 0.5 ),
			vlans => \@vlans,
		},
		relations => \@rel,
	};
}

sub _net_clean_link {
	my ($e) = @_;
	my $id = _net_id( $e->{'id'} );
	return undef unless length $id;
	my $p = ref $e->{'props'} eq 'HASH' ? $e->{'props'} : {};
	my $type = lc _net_trim( $p->{'type'} );
	$type = 'copper' unless grep { $_ eq $type } @NET_LINK_TYPES;
	my $from = _net_id( $p->{'from'} );
	my $to = _net_id( $p->{'to'} );
	my @rel = @{ _net_clean_relations($e) };
	for my $end ( grep { length } ( $from, $to ) ) {
		push @rel, { type => 'connects', to => $end } unless grep { ( $_->{'type'} // '' ) eq 'connects' && ( $_->{'to'} // '' ) eq $end } @rel;
	}
	return {
		type => 'link', id => $id,
		props => {
			from => $from, to => $to,
			from_interface => _net_id( $p->{'from_interface'} ),
			to_interface => _net_id( $p->{'to_interface'} ),
			type => $type,
			length_m => _net_num( $p->{'length_m'}, 0 ),
			run_path => _net_trim( $p->{'run_path'} ),
			speed_mbps => _net_num( $p->{'speed_mbps'}, 0 ),
		},
		relations => \@rel,
	};
}

sub _net_clean_vlan {
	my ($e) = @_;
	my $id = _net_id( $e->{'id'} );
	return undef unless length $id;
	my $p = ref $e->{'props'} eq 'HASH' ? $e->{'props'} : {};
	my $vid = int( _net_num( $p->{'vlan_id'}, 0 ) + 0.5 );
	return undef unless $vid >= 1 && $vid <= 4094;
	my $name = _net_trim( $p->{'name'} );
	return {
		type => 'vlan', id => $id,
		props => { vlan_id => $vid, name => ( length $name ? $name : "vlan$vid" ), purpose => _net_trim( $p->{'purpose'} ) },
		relations => _net_clean_relations($e),
	};
}

sub _net_clean_subnet {
	my ($e) = @_;
	my $id = _net_id( $e->{'id'} );
	return undef unless length $id;
	my $p = ref $e->{'props'} eq 'HASH' ? $e->{'props'} : {};
	my $cidr = _net_trim( $p->{'cidr'} );
	my $name = _net_trim( $p->{'name'} );
	return {
		type => 'subnet', id => $id,
		props => {
			cidr => $cidr,
			vlan => int( _net_num( $p->{'vlan'}, 0 ) + 0.5 ),
			name => ( length $name ? $name : $id ),
			gateway => _net_trim( $p->{'gateway'} ),
			dhcp => _net_flag( $p->{'dhcp'} ),
		},
		relations => _net_clean_relations($e),
	};
}

sub _net_clean_address {
	my ($e) = @_;
	my $id = _net_id( $e->{'id'} );
	return undef unless length $id;
	my $p = ref $e->{'props'} eq 'HASH' ? $e->{'props'} : {};
	return {
		type => 'address', id => $id,
		props => {
			ip => _net_trim( $p->{'ip'} ),
			subnet => _net_id( $p->{'subnet'} ),
			host => _net_trim( $p->{'host'} ),
			device => _net_id( $p->{'device'} ),
			dhcp => _net_flag( $p->{'dhcp'} ),
		},
		relations => _net_clean_relations($e),
	};
}

sub _net_clean_dhcp_range {
	my ($e) = @_;
	my $id = _net_id( $e->{'id'} );
	return undef unless length $id;
	my $p = ref $e->{'props'} eq 'HASH' ? $e->{'props'} : {};
	return {
		type => 'dhcp_range', id => $id,
		props => { subnet => _net_id( $p->{'subnet'} ), start => _net_trim( $p->{'start'} ), end => _net_trim( $p->{'end'} ) },
		relations => _net_clean_relations($e),
	};
}

sub _net_clean_route {
	my ($e) = @_;
	my $id = _net_id( $e->{'id'} );
	return undef unless length $id;
	my $p = ref $e->{'props'} eq 'HASH' ? $e->{'props'} : {};
	my $kind = lc _net_trim( $p->{'kind'} );
	$kind = 'static' unless grep { $_ eq $kind } @NET_ROUTE_KINDS;
	return {
		type => 'route', id => $id,
		props => {
			kind => $kind,
			destination => _net_trim( $p->{'destination'} ),
			via => _net_trim( $p->{'via'} ),
			metric => int( _net_num( $p->{'metric'}, 10 ) + 0.5 ),
		},
		relations => _net_clean_relations($e),
	};
}

sub _net_clean_room {
	my ($e) = @_;
	my $id = _net_id( $e->{'id'} );
	return undef unless length $id;
	my $p = ref $e->{'props'} eq 'HASH' ? $e->{'props'} : {};
	my $name = _net_trim( $p->{'name'} );
	return {
		type => 'room', id => $id,
		props => { name => ( length $name ? $name : $id ), x => _net_num( $p->{'x'}, 0 ), y => _net_num( $p->{'y'}, 0 ) },
		relations => _net_clean_relations($e),
	};
}

sub _net_clean_rack {
	my ($e) = @_;
	my $id = _net_id( $e->{'id'} );
	return undef unless length $id;
	my $p = ref $e->{'props'} eq 'HASH' ? $e->{'props'} : {};
	my $name = _net_trim( $p->{'name'} );
	return {
		type => 'rack', id => $id,
		props => { name => ( length $name ? $name : $id ), room => _net_id( $p->{'room'} ), height_u => int( _net_num( $p->{'height_u'}, 12 ) + 0.5 ) },
		relations => _net_clean_relations($e),
	};
}

sub _net_clean_port {
	my ($e) = @_;
	my $id = _net_id( $e->{'id'} );
	return undef unless length $id;
	my $p = ref $e->{'props'} eq 'HASH' ? $e->{'props'} : {};
	my $name = _net_trim( $p->{'name'} );
	return {
		type => 'port', id => $id,
		props => { name => ( length $name ? $name : $id ), room => _net_id( $p->{'room'} ), device => _net_id( $p->{'device'} ), interface => _net_id( $p->{'interface'} ) },
		relations => _net_clean_relations($e),
	};
}

sub design_network_normalise {
	my ($doc, %opt) = @_;
	my $base = ref $doc eq 'HASH' ? { %{$doc} } : {};
	$base->{'entities'} = [] unless ref $base->{'entities'} eq 'ARRAY';
	my @out;
	for my $e ( @{ $base->{'entities'} } ) {
		next unless ref $e eq 'HASH';
		my $type = lc _net_trim( $e->{'type'} );
		my $clean;
		$clean = _net_clean_device($e)       if $type eq 'device';
		$clean = _net_clean_interface($e)    if $type eq 'interface';
		$clean = _net_clean_link($e)         if $type eq 'link';
		$clean = _net_clean_vlan($e)         if $type eq 'vlan';
		$clean = _net_clean_subnet($e)       if $type eq 'subnet';
		$clean = _net_clean_address($e)      if $type eq 'address';
		$clean = _net_clean_dhcp_range($e)   if $type eq 'dhcp_range';
		$clean = _net_clean_route($e)        if $type eq 'route';
		$clean = _net_clean_room($e)         if $type eq 'room';
		$clean = _net_clean_rack($e)         if $type eq 'rack';
		$clean = _net_clean_port($e)         if $type eq 'port';
		push @out, $clean if $clean;
	}
	# Link a subnet to its VLAN entity so the graph view draws a VLAN<->subnet edge.
	my %vlan_ent = map { ( $_->{'props'}{'vlan_id'} => $_->{'id'} ) } grep { $_->{'type'} eq 'vlan' } @out;
	for my $e (@out) {
		next unless $e->{'type'} eq 'subnet';
		my $v = $e->{'props'}{'vlan'} // 0;
		my $target = $v && $vlan_ent{$v} ? $vlan_ent{$v} : '';
		next unless length $target;
		next if grep { ( $_->{'type'} // '' ) eq 'in' && ( $_->{'to'} // '' ) eq $target } @{ ref $e->{'relations'} eq 'ARRAY' ? $e->{'relations'} : [] };
		$e->{'relations'} = [ @{ ref $e->{'relations'} eq 'ARRAY' ? $e->{'relations'} : [] }, { type => 'in', to => $target } ];
	}
	$base->{'entities'} = \@out;
	return $base;
}

sub _net_entities {
	my ( $doc, $type ) = @_;
	my @list = grep { ref $_ eq 'HASH' && ( $_->{'type'} // '' ) eq $type } @{ ref $doc->{'entities'} eq 'ARRAY' ? $doc->{'entities'} : [] };
	return @list;
}

sub _net_next_id {
	my ( $doc, $type, $prefix ) = @_;
	my $max = 0;
	for my $e ( _net_entities( $doc, $type ) ) {
		my $id = $e->{'id'} // '';
		$max = $1 if $id =~ /\A\Q$prefix\E(\d+)\z/ && $1 > $max;
	}
	return $prefix . ( $max + 1 );
}

sub _net_doc_append {
	my ( $doc, $entity ) = @_;
	my $base = design_network_normalise($doc);
	my $id = $entity->{'id'} // '';
	if ( length $id && grep { ( $_->{'id'} // '' ) eq $id } @{ $base->{'entities'} } ) {
		return { ok => 0, reason => "an entity '$id' already exists", entities => $base->{'entities'} };
	}
	push @{ $base->{'entities'} }, $entity;
	$base = design_network_normalise($base);
	return { ok => 1, id => $entity->{'id'}, entities => $base->{'entities'} };
}

sub design_network_add_device {
	my ( $doc, %a ) = @_;
	my $base = design_network_normalise($doc);
	my $id = length _net_id( $a{'id'} ) ? _net_id( $a{'id'} ) : _net_next_id( $base, 'device', 'dev' );
	my $e = _net_clean_device( { id => $id, props => { %a, name => ( defined $a{'name'} ? $a{'name'} : $id ) } } );
	return { ok => 0, reason => 'a device needs an id', entities => $base->{'entities'} } unless $e;
	return _net_doc_append( $base, $e );
}

sub design_network_set_device {
	my ( $doc, $id, %a ) = @_;
	my $base = design_network_normalise($doc);
	my $pid = _net_id($id);
	my ($dev) = grep { ( $_->{'id'} // '' ) eq $pid } _net_entities( $base, 'device' );
	return { ok => 0, reason => "no device '$pid'", entities => $base->{'entities'} } unless $dev;
	my %props = ( %{ $dev->{'props'} }, %a );
	my $e = _net_clean_device( { %{$dev}, props => \%props } );
	for my $ent ( @{ $base->{'entities'} } ) { $ent = $e if ( $ent->{'id'} // '' ) eq $pid && ( $ent->{'type'} // '' ) eq 'device'; }
	return { ok => 1, id => $pid, entities => $base->{'entities'} };
}

sub _net_csv_cell {
	my ($v) = @_;
	$v = defined $v ? "$v" : '';
	if ( $v =~ /[",\r\n]/ ) {
		$v =~ s/"/""/g;
		return '"' . $v . '"';
	}
	return $v;
}

sub design_network_add_interface {
	my ( $doc, %a ) = @_;
	my $base = design_network_normalise($doc);
	my $id = length _net_id( $a{'id'} ) ? _net_id( $a{'id'} ) : _net_next_id( $base, 'interface', 'if' );
	my $name = defined $a{'name'} && length _net_trim( $a{'name'} ) ? $a{'name'} : do {
		my $n = $id;
		$n =~ s/\Aif//;
		"eth$n";
	};
	my $e = _net_clean_interface( { id => $id, props => { %a, name => $name } } );
	return { ok => 0, reason => 'an interface needs an id', entities => $base->{'entities'} } unless $e;
	return _net_doc_append( $base, $e );
}

sub design_network_add_link {
	my ( $doc, %a ) = @_;
	my $base = design_network_normalise($doc);
	my $id = length _net_id( $a{'id'} ) ? _net_id( $a{'id'} ) : _net_next_id( $base, 'link', 'lk' );
	my $from = _net_id( $a{'from'} );
	my $to = _net_id( $a{'to'} );
	return { ok => 0, reason => 'a link needs a from and a to device', entities => $base->{'entities'} } unless length $from && length $to;
	my ($fd) = grep { ( $_->{'id'} // '' ) eq $from } _net_entities( $base, 'device' );
	my ($td) = grep { ( $_->{'id'} // '' ) eq $to } _net_entities( $base, 'device' );
	return { ok => 0, reason => "unknown device '$from'", entities => $base->{'entities'} } unless $fd;
	return { ok => 0, reason => "unknown device '$to'", entities => $base->{'entities'} } unless $td;
	my $e = _net_clean_link( { id => $id, props => { %a, from => $from, to => $to } } );
	return _net_doc_append( $base, $e );
}

sub design_network_add_vlan {
	my ( $doc, %a ) = @_;
	my $base = design_network_normalise($doc);
	my $id = length _net_id( $a{'id'} ) ? _net_id( $a{'id'} ) : _net_next_id( $base, 'vlan', 'v' );
	my $vid = int( _net_num( $a{'vlan_id'}, 0 ) + 0.5 );
	return { ok => 0, reason => 'a VLAN needs a vlan_id between 1 and 4094', entities => $base->{'entities'} } unless $vid >= 1 && $vid <= 4094;
	my $e = _net_clean_vlan( { id => $id, props => { %a, vlan_id => $vid } } );
	return _net_doc_append( $base, $e );
}

sub design_network_add_subnet {
	my ( $doc, %a ) = @_;
	my $base = design_network_normalise($doc);
	my $id = length _net_id( $a{'id'} ) ? _net_id( $a{'id'} ) : _net_next_id( $base, 'subnet', 'sn' );
	my $c = _net_cidr_parse( $a{'cidr'} );
	return { ok => 0, reason => 'a subnet needs a valid IPv4 CIDR', entities => $base->{'entities'} } unless $c;
	my $e = _net_clean_subnet( { id => $id, props => { %a, cidr => $c->{'cidr'} } } );
	return _net_doc_append( $base, $e );
}

sub design_network_add_address {
	my ( $doc, %a ) = @_;
	my $base = design_network_normalise($doc);
	my $id = length _net_id( $a{'id'} ) ? _net_id( $a{'id'} ) : _net_next_id( $base, 'address', 'ip' );
	my $ipn = _net_ip_to_int( $a{'ip'} );
	return { ok => 0, reason => 'an address needs a valid IPv4 address', entities => $base->{'entities'} } unless defined $ipn;
	my $e = _net_clean_address( { id => $id, props => { %a, ip => _net_trim( $a{'ip'} ) } } );
	return _net_doc_append( $base, $e );
}

sub design_network_add_dhcp_range {
	my ( $doc, %a ) = @_;
	my $base = design_network_normalise($doc);
	my $id = length _net_id( $a{'id'} ) ? _net_id( $a{'id'} ) : _net_next_id( $base, 'dhcp_range', 'dh' );
	my $s = _net_ip_to_int( $a{'start'} );
	my $e = _net_ip_to_int( $a{'end'} );
	return { ok => 0, reason => 'a DHCP range needs a start and an end address', entities => $base->{'entities'} } unless defined $s && defined $e;
	return { ok => 0, reason => 'a DHCP range end must not come before its start', entities => $base->{'entities'} } unless $e >= $s;
	my $ent = _net_clean_dhcp_range( { id => $id, props => { %a, start => _net_trim( $a{'start'} ), end => _net_trim( $a{'end'} ) } } );
	return _net_doc_append( $base, $ent );
}

sub design_network_add_route {
	my ( $doc, %a ) = @_;
	my $base = design_network_normalise($doc);
	my $id = length _net_id( $a{'id'} ) ? _net_id( $a{'id'} ) : _net_next_id( $base, 'route', 'rt' );
	my $dest = _net_cidr_parse( $a{'destination'} );
	return { ok => 0, reason => 'a route needs a destination CIDR', entities => $base->{'entities'} } unless $dest;
	my $ent = _net_clean_route( { id => $id, props => { %a, destination => $dest->{'cidr'} } } );
	return _net_doc_append( $base, $ent );
}

sub design_network_add_room {
	my ( $doc, %a ) = @_;
	my $base = design_network_normalise($doc);
	my $id = length _net_id( $a{'id'} ) ? _net_id( $a{'id'} ) : _net_next_id( $base, 'room', 'rm' );
	my $ent = _net_clean_room( { id => $id, props => { %a } } );
	return _net_doc_append( $base, $ent );
}

sub design_network_add_rack {
	my ( $doc, %a ) = @_;
	my $base = design_network_normalise($doc);
	my $id = length _net_id( $a{'id'} ) ? _net_id( $a{'id'} ) : _net_next_id( $base, 'rack', 'rk' );
	my $ent = _net_clean_rack( { id => $id, props => { %a } } );
	return _net_doc_append( $base, $ent );
}

sub design_network_add_port {
	my ( $doc, %a ) = @_;
	my $base = design_network_normalise($doc);
	my $id = length _net_id( $a{'id'} ) ? _net_id( $a{'id'} ) : _net_next_id( $base, 'port', 'pt' );
	my $ent = _net_clean_port( { id => $id, props => { %a } } );
	return _net_doc_append( $base, $ent );
}

sub design_network_delete {
	my ( $doc, $id ) = @_;
	my $base = design_network_normalise($doc);
	my $pid = _net_id($id);
	my @kept = grep { ( $_->{'id'} // '' ) ne $pid } @{ $base->{'entities'} };
	my $removed = @{ $base->{'entities'} } - @kept;
	$base->{'entities'} = \@kept;
	return { ok => ( $removed ? 1 : 0 ), id => $pid, removed => $removed, entities => $base->{'entities'}, reason => ( $removed ? '' : "no entity '$pid'" ) };
}

# The device-level adjacency from the links (only endpoints that are devices).
sub design_network_device_graph {
	my ($doc) = @_;
	$doc = design_network_normalise($doc);
	my %dev = map { ( $_->{'id'} => $_ ) } _net_entities( $doc, 'device' );
	my %adj = map { ( $_->{'id'} => [] ) } values %dev;
	my @links;
	for my $lk ( sort { $a->{'id'} cmp $b->{'id'} } _net_entities( $doc, 'link' ) ) {
		my $from = $lk->{'props'}{'from'} // '';
		my $to = $lk->{'props'}{'to'} // '';
		next unless length $from && length $to && $dev{$from} && $dev{$to};
		push @{ $adj{$from} }, $to;
		push @{ $adj{$to} }, $from;
		push @links, { id => $lk->{'id'}, from => $from, to => $to, type => $lk->{'props'}{'type'} };
	}
	$adj{$_} = [ sort @{ $adj{$_} } ] for keys %adj;
	return { ok => 1, adjacency => \%adj, links => \@links, devices => [ sort keys %dev ] };
}

sub design_network_find_loops {
	my ($doc) = @_;
	my $g = design_network_device_graph($doc);
	my $adj = $g->{'adjacency'};
	my %state;    # 0 unseen, 1 on stack, 2 done
	my @loops;
	my %seen;
	my $dfs;
	$dfs = sub {
		my ( $v, $parent, @stack ) = @_;
		$state{$v} = 1;
		push @stack, $v;
		for my $nb ( @{ $adj->{$v} || [] } ) {
			if ( !$state{$nb} ) {
				$dfs->( $nb, $v, @stack );
			}
			elsif ( $state{$nb} == 1 && $nb ne $parent ) {
				my ($start) = grep { $stack[$_] eq $nb } ( 0 .. $#stack );
				next unless defined $start;
				my @cycle = @stack[ $start .. $#stack ];
				my $key = join ',', sort @cycle;
				next if $seen{$key}++;
				push @loops, \@cycle;
			}
		}
		pop @stack;
		$state{$v} = 2;
	};
	for my $v ( sort keys %$adj ) {
		next if $state{$v};
		$dfs->( $v, '', () );
	}
	@loops = sort { join( ',', @{$a} ) cmp join( ',', @{$b} ) } @loops;
	return \@loops;
}

# Devices whose removal splits their connected component: a single point of
# failure. Brute force per component (the graph is a site network).
sub design_network_spof {
	my ($doc) = @_;
	my $g = design_network_device_graph($doc);
	my $adj = $g->{'adjacency'};
	my %component;
	my $comp = 0;
	for my $v ( sort keys %$adj ) {
		next if exists $component{$v};
		$comp++;
		$component{$v} = $comp;
		my @q = ($v);
		while (@q) {
			my $cur = shift @q;
			for my $nb ( @{ $adj->{$cur} || [] } ) {
				next if exists $component{$nb};
				$component{$nb} = $comp;
				push @q, $nb;
			}
		}
	}
	my %members;
	push @{ $members{ $component{$_} } }, $_ for sort keys %component;
	my @spof;
	for my $c ( sort { $a <=> $b } keys %members ) {
		my @nodes = @{ $members{$c} };
		next if scalar @nodes < 2;
		for my $cut (@nodes) {
			my @rest = grep { $_ ne $cut } @nodes;
			my %seen = ( $rest[0] => 1 );
			my @q = ( $rest[0] );
			while (@q) {
				my $cur = shift @q;
				for my $nb ( @{ $adj->{$cur} || [] } ) {
					next if $nb eq $cut || $seen{$nb};
					$seen{$nb} = 1;
					push @q, $nb;
				}
			}
			push @spof, $cut if scalar( keys %seen ) < scalar @rest;
		}
	}
	return [ sort @spof ];
}

sub design_network_rules {
	my ( $doc, %opt ) = @_;
	$doc = design_network_normalise($doc);
	my @results;
	my $push = sub {
		my ( $id, $sev, $passed, $msg, $refs ) = @_;
		push @results, { id => $id, severity => $sev, passed => ( $passed ? 1 : 0 ), message => $msg, refs => ( ref $refs eq 'ARRAY' ? $refs : [] ) };
	};
	my %by;
	for my $e ( @{ $doc->{'entities'} } ) { push @{ $by{ $e->{'type'} } }, $e; }
	my @devices = @{ $by{'device'} || [] };
	my @interfaces = @{ $by{'interface'} || [] };
	my @links = @{ $by{'link'} || [] };
	my @vlans = @{ $by{'vlan'} || [] };
	my @subnets = sort { $a->{'id'} cmp $b->{'id'} } @{ $by{'subnet'} || [] };
	my @addresses = sort { $a->{'id'} cmp $b->{'id'} } @{ $by{'address'} || [] };
	my %dev = map { ( $_->{'id'} => $_ ) } @devices;
	my %iface = map { ( $_->{'id'} => $_ ) } @interfaces;
	my %vlan_by_id = map { ( $_->{'props'}{'vlan_id'} => $_ ) } @vlans;

	# subnet_overlap
	{
		my @fails;
		my @parsed;
		for my $sn (@subnets) {
			my $c = _net_cidr_parse( $sn->{'props'}{'cidr'} );
			if ( !$c ) { push @fails, "subnet $sn->{'id'} has an invalid CIDR '$sn->{'props'}{'cidr'}'"; next; }
			push @parsed, [ $sn, $c ];
		}
		for my $i ( 0 .. $#parsed ) {
			for my $j ( $i + 1 .. $#parsed ) {
				next unless _net_cidr_overlap( $parsed[$i][1], $parsed[$j][1] );
				push @fails, "subnet $parsed[$i][0]{'id'} ($parsed[$i][1]{'cidr'}) overlaps subnet $parsed[$j][0]{'id'} ($parsed[$j][1]{'cidr'})";
			}
		}
		$push->( 'subnet_overlap', 'error', scalar(@fails) ? 0 : 1, scalar(@fails) ? join( '; ', @fails ) : 'no subnets overlap', [] );
	}

	# duplicate_address
	{
		my %uses;
		for my $sn (@subnets) { my $gw = $sn->{'props'}{'gateway'} // ''; push @{ $uses{$gw} }, "$sn->{'id'} gateway" if length $gw; }
		for my $a (@addresses) { my $ip = $a->{'props'}{'ip'} // ''; push @{ $uses{$ip} }, $a->{'id'} if length $ip; }
		my @fails;
		for my $ip ( sort keys %uses ) {
			next unless scalar @{ $uses{$ip} } > 1;
			push @fails, "address $ip is used by " . join( ' and ', @{ $uses{$ip} } );
		}
		$push->( 'duplicate_address', 'error', scalar(@fails) ? 0 : 1, scalar(@fails) ? join( '; ', @fails ) : 'no duplicate addresses', [] );
	}

	# gateway_outside_subnet
	{
		my @fails;
		my %subnet_cidr = map { ( $_->{'id'} => $_->{'props'}{'cidr'} ) } @subnets;
		for my $sn (@subnets) {
			my $gw = $sn->{'props'}{'gateway'} // '';
			next unless length $gw;
			my $c = _net_cidr_parse( $sn->{'props'}{'cidr'} );
			if ( !$c || !_net_cidr_contains( $c, $gw ) ) {
				push @fails, "subnet $sn->{'id'} gateway $gw is outside $sn->{'props'}{'cidr'}";
			}
		}
		for my $a (@addresses) {
			my $ip = $a->{'props'}{'ip'} // '';
			my $sub = $a->{'props'}{'subnet'} // '';
			next unless length $sub;
			my $cidr = exists $subnet_cidr{$sub} ? $subnet_cidr{$sub} : $sub;
			my $c = _net_cidr_parse($cidr);
			if ( !$c ) { push @fails, "address $a->{'id'} names an unknown subnet '$sub'"; next; }
			if ( !_net_cidr_contains( $c, $ip ) ) {
				push @fails, "address $a->{'id'} $ip is outside subnet $sub ($cidr)";
			}
		}
		$push->( 'gateway_outside_subnet', 'error', scalar(@fails) ? 0 : 1, scalar(@fails) ? join( '; ', @fails ) : 'every gateway and address sits inside its subnet', [] );
	}

	# link_missing_device
	{
		my @fails;
		for my $lk (@links) {
			my $from = $lk->{'props'}{'from'} // '';
			my $to = $lk->{'props'}{'to'} // '';
			push @fails, "link $lk->{'id'} connects to missing device '$from'" unless $dev{$from};
			push @fails, "link $lk->{'id'} connects to missing device '$to'" unless $dev{$to};
			for my $pair ( [ 'from_interface', $from ], [ 'to_interface', $to ] ) {
				my $ifid = $lk->{'props'}{ $pair->[0] } // '';
				next unless length $ifid;
				if ( !$iface{$ifid} ) { push @fails, "link $lk->{'id'} names missing interface '$ifid'"; next; }
				if ( ( $iface{$ifid}{'props'}{'device'} // '' ) ne $pair->[1] ) { push @fails, "link $lk->{'id'} interface $ifid is not on device $pair->[1]"; }
			}
		}
		for my $if (@interfaces) {
			my $d = $if->{'props'}{'device'} // '';
			next unless length $d;
			push @fails, "interface $if->{'id'} is on missing device '$d'" unless $dev{$d};
		}
		$push->( 'link_missing_device', 'error', scalar(@fails) ? 0 : 1, scalar(@fails) ? join( '; ', @fails ) : 'every link and interface names a device that exists', [] );
	}

	# vlan_consistency
	{
		my @fails;
		my %count;
		for my $v (@vlans) { push @{ $count{ $v->{'props'}{'vlan_id'} } }, $v->{'id'}; }
		for my $vid ( sort { $a <=> $b } keys %count ) {
			next unless scalar @{ $count{$vid} } > 1;
			push @fails, "VLAN $vid is declared twice (" . join( ', ', @{ $count{$vid} } ) . ")";
		}
		for my $if (@interfaces) {
			my $v = $if->{'props'}{'vlan'} // 0;
			push @fails, "interface $if->{'id'} references undefined VLAN $v" if $v && !$vlan_by_id{$v};
			for my $tv ( @{ $if->{'props'}{'vlans'} || [] } ) {
				push @fails, "interface $if->{'id'} trunk references undefined VLAN $tv" unless $vlan_by_id{$tv};
			}
		}
		for my $sn (@subnets) {
			my $v = $sn->{'props'}{'vlan'} // 0;
			push @fails, "subnet $sn->{'id'} references undefined VLAN $v" if $v && !$vlan_by_id{$v};
		}
		$push->( 'vlan_consistency', 'error', scalar(@fails) ? 0 : 1, scalar(@fails) ? join( '; ', @fails ) : 'every VLAN reference resolves and no VLAN is declared twice', [] );
	}

	# loop_spof
	{
		my $loops = design_network_find_loops($doc);
		my $spof = design_network_spof($doc);
		my @fails;
		for my $loop (@$loops) { push @fails, 'link loop: ' . join( ' - ', @{$loop} ); }
		for my $s (@$spof) { push @fails, "single point of failure: $s"; }
		$push->( 'loop_spof', 'warning', scalar(@fails) ? 0 : 1, scalar(@fails) ? join( '; ', @fails ) : 'no link loops or single points of failure', [] );
	}

	# port_capacity
	{
		my @fails;
		my %used;
		for my $if (@interfaces) { $used{ $if->{'props'}{'device'} }++ if length( $if->{'props'}{'device'} // '' ); }
		my %linked;
		for my $lk (@links) {
			$linked{ $lk->{'props'}{'from'} }++ if length( $lk->{'props'}{'from'} // '' );
			$linked{ $lk->{'props'}{'to'} }++ if length( $lk->{'props'}{'to'} // '' );
		}
		for my $d ( sort { $a->{'id'} cmp $b->{'id'} } @devices ) {
			my $ports = $d->{'props'}{'ports'} // 0;
			next unless $ports > 0;
			my $n = $used{ $d->{'id'} } // 0;
			my $l = $linked{ $d->{'id'} } // 0;
			my $need = $n > $l ? $n : $l;
			push @fails, "device $d->{'id'} needs $need ports but has $ports" if $need > $ports;
		}
		$push->( 'port_capacity', 'warning', scalar(@fails) ? 0 : 1, scalar(@fails) ? join( '; ', @fails ) : 'no device exceeds its port count', [] );
	}

	# link_vlan_mismatch
	{
		my @fails;
		for my $lk (@links) {
			my $fi = $iface{ $lk->{'props'}{'from_interface'} // '' };
			my $ti = $iface{ $lk->{'props'}{'to_interface'} // '' };
			next unless $fi && $ti;
			next unless ( $fi->{'props'}{'mode'} // '' ) eq 'access' && ( $ti->{'props'}{'mode'} // '' ) eq 'access';
			my $fv = $fi->{'props'}{'vlan'} // 0;
			my $tv = $ti->{'props'}{'vlan'} // 0;
			next unless $fv && $tv;
			push @fails, "link $lk->{'id'} joins VLAN $fv and VLAN $tv access ports" if $fv != $tv;
		}
		$push->( 'link_vlan_mismatch', 'warning', scalar(@fails) ? 0 : 1, scalar(@fails) ? join( '; ', @fails ) : 'every link joins access ports in the same VLAN', [] );
	}

	# link_speed_mismatch
	{
		my @fails;
		for my $lk (@links) {
			my $type = $lk->{'props'}{'type'} // 'copper';
		my $speed = $lk->{'props'}{'speed_mbps'} // 0;
			my $nominal = $speed > 0 ? $speed : ( $NET_LINK_NOMINAL{$type} // 0 );
			next unless $nominal > 0;
			for my $key (qw(from_interface to_interface)) {
				my $if = $iface{ $lk->{'props'}{$key} // '' };
				next unless $if;
				my $speed = $if->{'props'}{'speed_mbps'} // 0;
				next unless $speed > 0 && $speed != $nominal;
				push @fails, "link $lk->{'id'} ($type, $nominal Mbps) joins $if->{'id'} at $speed Mbps";
			}
		}
		$push->( 'link_speed_mismatch', 'warning', scalar(@fails) ? 0 : 1, scalar(@fails) ? join( '; ', @fails ) : 'every interface matches its link speed', [] );
	}

	my %count = ( total => scalar @results, passed => 0, failed => 0, warnings => 0, errors => 0 );
	for my $r (@results) {
		if ( $r->{'passed'} ) { $count{'passed'}++; next; }
		$count{'failed'}++;
		if ( $r->{'severity'} eq 'warning' ) { $count{'warnings'}++; } else { $count{'errors'}++; }
	}
	return { ok => 1, results => \@results, counts => \%count };
}

sub design_network_ip_plan {
	my ( $doc, %opt ) = @_;
	$doc = design_network_normalise($doc);
	my %by;
	for my $e ( @{ $doc->{'entities'} } ) { push @{ $by{ $e->{'type'} } }, $e; }
	my %vlan_by_id = map { ( $_->{'props'}{'vlan_id'} => $_ ) } @{ $by{'vlan'} || [] };
	my @subnets = sort {
		my $ca = _net_cidr_parse( $a->{'props'}{'cidr'} );
		my $cb = _net_cidr_parse( $b->{'props'}{'cidr'} );
		( $ca ? $ca->{'network'} : 0 ) <=> ( $cb ? $cb->{'network'} : 0 ) || $a->{'id'} cmp $b->{'id'};
	} @{ $by{'subnet'} || [] };
	my @rows;
	for my $sn (@subnets) {
		my $p = $sn->{'props'};
		my @addrs = grep { ( $_->{'props'}{'subnet'} // '' ) eq $sn->{'id'} || ( $_->{'props'}{'subnet'} // '' ) eq ( $p->{'cidr'} // '' ) } sort { $a->{'id'} cmp $b->{'id'} } @{ $by{'address'} || [] };
		my @ranges = grep { ( $_->{'props'}{'subnet'} // '' ) eq $sn->{'id'} || ( $_->{'props'}{'subnet'} // '' ) eq ( $p->{'cidr'} // '' ) } sort { $a->{'id'} cmp $b->{'id'} } @{ $by{'dhcp_range'} || [] };
		my $vname = $p->{'vlan'} && $vlan_by_id{ $p->{'vlan'} } ? $vlan_by_id{ $p->{'vlan'} }{'props'}{'name'} : '';
		push @rows, {
			subnet => $sn->{'id'},
			name => $p->{'name'},
			cidr => $p->{'cidr'},
			vlan => ( $p->{'vlan'} // 0 ),
			vlan_name => $vname,
			gateway => $p->{'gateway'},
			dhcp => ( $p->{'dhcp'} ? 1 : 0 ),
			dhcp_ranges => [ map { { start => $_->{'props'}{'start'}, end => $_->{'props'}{'end'} } } @ranges ],
			addresses => [ map { { ip => $_->{'props'}{'ip'}, host => $_->{'props'}{'host'}, device => $_->{'props'}{'device'}, dhcp => ( $_->{'props'}{'dhcp'} ? 1 : 0 ) } } @addrs ],
		};
	}
	my @csv = ( 'subnet,name,cidr,vlan,gateway,address,host,device,dhcp,dhcp_range' );
	for my $r (@rows) {
		my $range = join( ' ', map { "$_->{'start'}-$_->{'end'}" } @{ $r->{'dhcp_ranges'} } );
		my @base = map { _net_csv_cell($_) } ( $r->{'subnet'}, $r->{'name'}, $r->{'cidr'}, $r->{'vlan'}, $r->{'gateway'} );
		if ( @{ $r->{'addresses'} } ) {
			for my $a ( @{ $r->{'addresses'} } ) {
				push @csv, join( ',', @base, map { _net_csv_cell($_) } ( $a->{'ip'}, $a->{'host'}, $a->{'device'}, $a->{'dhcp'}, $range ) );
			}
		}
		else {
			push @csv, join( ',', @base, '', '', '', _net_csv_cell( $r->{'dhcp'} ), _net_csv_cell($range) );
		}
	}
	return { ok => 1, rows => \@rows, count => scalar @rows, csv => join( "\n", @csv ) . "\n" };
}

sub design_network_cabling_schedule {
	my ( $doc, %opt ) = @_;
	$doc = design_network_normalise($doc);
	my %dev = map { ( $_->{'id'} => $_ ) } _net_entities( $doc, 'device' );
	my %iface = map { ( $_->{'id'} => $_ ) } _net_entities( $doc, 'interface' );
	my @rows;
	for my $lk ( sort { $a->{'id'} cmp $b->{'id'} } _net_entities( $doc, 'link' ) ) {
		my $p = $lk->{'props'};
		my $fi = $iface{ $p->{'from_interface'} // '' };
		my $ti = $iface{ $p->{'to_interface'} // '' };
		push @rows, {
			link => $lk->{'id'},
			from => $p->{'from'}, from_name => ( $dev{ $p->{'from'} } ? $dev{ $p->{'from'} }{'props'}{'name'} : '' ), from_interface => ( $fi ? $fi->{'props'}{'name'} : '' ),
			to => $p->{'to'}, to_name => ( $dev{ $p->{'to'} } ? $dev{ $p->{'to'} }{'props'}{'name'} : '' ), to_interface => ( $ti ? $ti->{'props'}{'name'} : '' ),
			type => $p->{'type'}, length_m => $p->{'length_m'}, run_path => $p->{'run_path'},
			speed_mbps => ( $p->{'speed_mbps'} || $NET_LINK_NOMINAL{ $p->{'type'} // '' } || 0 ),
		};
	}
	my @csv = ( 'link,type,length_m,run_path,from_device,from_interface,to_device,to_interface,speed_mbps' );
	for my $r (@rows) {
		push @csv, join( ',', map { _net_csv_cell($_) } ( $r->{'link'}, $r->{'type'}, $r->{'length_m'}, $r->{'run_path'}, $r->{'from_name'}, $r->{'from_interface'}, $r->{'to_name'}, $r->{'to_interface'}, $r->{'speed_mbps'} ) );
	}
	return { ok => 1, rows => \@rows, count => scalar @rows, csv => join( "\n", @csv ) . "\n" };
}

# A deterministic device config template per vendor type: the device's
# interfaces, the VLANs and subnets those touch and the static routes. A
# starting point a person adapts, never a certified vendor config.
sub design_network_config_template {
	my ( $doc, $device_id, %opt ) = @_;
	$doc = design_network_normalise($doc);
	my $did = _net_id($device_id);
	my ($dev) = grep { ( $_->{'id'} // '' ) eq $did } _net_entities( $doc, 'device' );
	return { ok => 0, reason => "no device '$did'" } unless $dev;
	my $p = $dev->{'props'};
	my $vendor = $p->{'vendor'} || 'generic';
	my @ifaces = sort { $a->{'props'}{'port'} <=> $b->{'props'}{'port'} || $a->{'id'} cmp $b->{'id'} } grep { ( $_->{'props'}{'device'} // '' ) eq $did } _net_entities( $doc, 'interface' );
	my @vlans = sort { $a->{'props'}{'vlan_id'} <=> $b->{'props'}{'vlan_id'} } _net_entities( $doc, 'vlan' );
	my %vlan_by_id = map { ( $_->{'props'}{'vlan_id'} => $_ ) } @vlans;
	my @subnets = sort { $a->{'props'}{'vlan'} <=> $b->{'props'}{'vlan'} || $a->{'id'} cmp $b->{'id'} } _net_entities( $doc, 'subnet' );
	my %subnet_by_vlan;
	for my $sn (@subnets) { push @{ $subnet_by_vlan{ $sn->{'props'}{'vlan'} } }, $sn; }
	my @routes = sort { $a->{'props'}{'metric'} <=> $b->{'props'}{'metric'} || $a->{'id'} cmp $b->{'id'} } _net_entities( $doc, 'route' );
	my $host = lc( $p->{'name'} || $did );
	$host =~ s/[^a-z0-9.-]/-/g;
	my @lines;
	my @touched_vlans;
	for my $if (@ifaces) {
		my $ip = $if->{'props'};
		my @v = $ip->{'mode'} eq 'trunk' ? @{ $ip->{'vlans'} || [] } : ( $ip->{'vlan'} || 0 );
		push @touched_vlans, grep { $_ } @v;
	}
	@touched_vlans = sort { $a <=> $b } do { my %seen; grep { !$seen{$_}++ } @touched_vlans };
	if ( $vendor eq 'pd' ) {
		push @lines, "# PD config template for $host";
		push @lines, "hostname $host";
		push @lines, '!';
		push @lines, '! interfaces';
		for my $if (@ifaces) {
			my $q = $if->{'props'};
			push @lines, "interface $q->{'name'}";
			if ( $q->{'mode'} eq 'trunk' ) {
				push @lines, ' switchport mode trunk';
				push @lines, ' switchport trunk allowed vlan ' . join( ',', @{ $q->{'vlans'} || [] } ) if @{ $q->{'vlans'} || [] };
			}
			else {
				push @lines, ' switchport mode access';
				push @lines, " switchport access vlan $q->{'vlan'}" if $q->{'vlan'};
			}
			push @lines, " speed $q->{'speed_mbps'}" if $q->{'speed_mbps'};
			push @lines, '!';
		}
		push @lines, '! vlans';
		for my $vid (@touched_vlans) {
			my $v = $vlan_by_id{$vid};
			push @lines, "vlan $vid" . ( $v ? " name $v->{'props'}{'name'}" : '' );
		}
		push @lines, '! addressing';
		for my $vid (@touched_vlans) {
			for my $sn ( @{ $subnet_by_vlan{$vid} || [] } ) {
				my $c = _net_cidr_parse( $sn->{'props'}{'cidr'} );
				next unless $c && length( $sn->{'props'}{'gateway'} // '' );
				push @lines, "interface vlan$vid";
				push @lines, " ip address $sn->{'props'}{'gateway'}/$c->{'bits'}";
				push @lines, '!';
			}
		}
		push @lines, '! routes';
		for my $r (@routes) { push @lines, "ip route $r->{'props'}{'destination'} $r->{'props'}{'via'} $r->{'props'}{'metric'}" if length( $r->{'props'}{'via'} // '' ); }
	}
	elsif ( $vendor eq 'ubiquiti' ) {
		push @lines, "# UniFi-style config template for $host";
		push @lines, "set system host-name $host";
		push @lines, '! interfaces';
		for my $if (@ifaces) {
			my $q = $if->{'props'};
			my @v = $q->{'mode'} eq 'trunk' ? @{ $q->{'vlans'} || [] } : ( $q->{'vlan'} || 0 );
			push @lines, "set interfaces ethernet $q->{'name'} mode " . ( $q->{'mode'} eq 'trunk' ? 'trunk' : 'access' );
			push @lines, "set interfaces ethernet $q->{'name'} vlan " . join( ',', grep { $_ } @v ) if grep { $_ } @v;
			push @lines, "set interfaces ethernet $q->{'name'} speed $q->{'speed_mbps'}" if $q->{'speed_mbps'};
		}
		push @lines, '! vlans';
		for my $vid (@touched_vlans) {
			my $v = $vlan_by_id{$vid};
			push @lines, "set network vlan $vid" . ( $v ? " name $v->{'props'}{'name'}" : '' );
		}
		push @lines, '! addressing';
		for my $vid (@touched_vlans) {
			for my $sn ( @{ $subnet_by_vlan{$vid} || [] } ) {
				my $c = _net_cidr_parse( $sn->{'props'}{'cidr'} );
				next unless $c && length( $sn->{'props'}{'gateway'} // '' );
				push @lines, "set network vlan $vid address $sn->{'props'}{'gateway'}/$c->{'bits'}";
			}
		}
		push @lines, '! routes';
		for my $r (@routes) { push @lines, "set system route $r->{'props'}{'destination'} next-hop $r->{'props'}{'via'} metric $r->{'props'}{'metric'}" if length( $r->{'props'}{'via'} // '' ); }
	}
	else {
		push @lines, "# Generic config template for $host";
		push @lines, "hostname $host";
		push @lines, '! interfaces';
		for my $if (@ifaces) {
			my $q = $if->{'props'};
			my @v = $q->{'mode'} eq 'trunk' ? @{ $q->{'vlans'} || [] } : ( $q->{'vlan'} || 0 );
			push @lines, "iface $q->{'name'} mode=$q->{'mode'}" . ( @v ? ' vlan=' . join( ',', grep { $_ } @v ) : '' ) . ( $q->{'speed_mbps'} ? " speed=$q->{'speed_mbps'}" : '' );
		}
		push @lines, '! vlans';
		for my $vid (@touched_vlans) {
			my $v = $vlan_by_id{$vid};
			push @lines, "vlan $vid" . ( $v ? " name=$v->{'props'}{'name'}" : '' );
		}
		push @lines, '! addressing';
		for my $vid (@touched_vlans) {
			for my $sn ( @{ $subnet_by_vlan{$vid} || [] } ) {
				my $c = _net_cidr_parse( $sn->{'props'}{'cidr'} );
				next unless $c && length( $sn->{'props'}{'gateway'} // '' );
				push @lines, "gateway vlan=$vid address=$sn->{'props'}{'gateway'}/$c->{'bits'}";
			}
		}
		push @lines, '! routes';
		for my $r (@routes) { push @lines, "route $r->{'props'}{'destination'} via $r->{'props'}{'via'} metric $r->{'props'}{'metric'}" if length( $r->{'props'}{'via'} // '' ); }
	}
	my $config = join( "\n", @lines ) . "\n";
	return { ok => 1, device => $did, name => $p->{'name'}, vendor => $vendor, config => $config, lines => \@lines };
}

sub design_network_packet {
	my ( $doc, %opt ) = @_;
	$doc = design_network_normalise($doc);
	my $plan = design_network_ip_plan($doc);
	my @plan_lines = ( 'IP plan', "subnet name cidr vlan gateway" );
	for my $r ( @{ $plan->{'rows'} } ) {
		push @plan_lines, join( ' ', $r->{'subnet'}, $r->{'name'}, $r->{'cidr'}, $r->{'vlan'}, $r->{'gateway'} );
		for my $a ( @{ $r->{'addresses'} } ) { push @plan_lines, "  $a->{'ip'} $a->{'host'} $a->{'device'}"; }
		for my $d ( @{ $r->{'dhcp_ranges'} } ) { push @plan_lines, "  dhcp $d->{'start'}-$d->{'end'}"; }
	}
	my $plan_pdf = design_packet_pdf( \@plan_lines, size => ( $opt{'size'} || 'a4' ) );
	my $cab = design_network_cabling_schedule($doc);
	my @cab_lines = ( 'Cabling schedule', 'link type length_m run_path from from_if to to_if' );
	for my $r ( @{ $cab->{'rows'} } ) {
		push @cab_lines, join( ' ', $r->{'link'}, $r->{'type'}, $r->{'length_m'}, $r->{'run_path'}, $r->{'from_name'}, $r->{'from_interface'}, $r->{'to_name'}, $r->{'to_interface'} );
	}
	my $cab_pdf = design_packet_pdf( \@cab_lines, size => ( $opt{'size'} || 'a4' ) );
	my @devices = sort { $a->{'id'} cmp $b->{'id'} } _net_entities( $doc, 'device' );
	my %configs;
	for my $d (@devices) {
		my $cfg = design_network_config_template( $doc, $d->{'id'} );
		$configs{ $d->{'id'} } = $cfg->{'config'} if $cfg->{'ok'};
	}
	my $diagram_svg = eval { design_graph_svg($doc) };
	my $diagram_pdf = eval { design_graph_pdf($doc) };
	my $rules = design_network_rules($doc);
	require MIME::Base64;
	my @files;
	push @files, { name => 'ip_plan.pdf', mime => 'application/pdf', encoding => 'base64', data => MIME::Base64::encode_base64( $plan_pdf->{'data'} // '', '' ) } if ref $plan_pdf eq 'HASH' && defined $plan_pdf->{'data'};
	push @files, { name => 'cabling_schedule.pdf', mime => 'application/pdf', encoding => 'base64', data => MIME::Base64::encode_base64( $cab_pdf->{'data'} // '', '' ) } if ref $cab_pdf eq 'HASH' && defined $cab_pdf->{'data'};
	push @files, { name => 'network_diagram.svg', mime => 'image/svg+xml', encoding => 'utf8', data => $diagram_svg->{'svg'} } if ref $diagram_svg eq 'HASH' && length( $diagram_svg->{'svg'} // '' );
	push @files, { name => 'network_diagram.pdf', mime => 'application/pdf', encoding => 'base64', data => MIME::Base64::encode_base64( $diagram_pdf->{'data'} // '', '' ) } if ref $diagram_pdf eq 'HASH' && defined $diagram_pdf->{'data'};
	for my $did ( sort keys %configs ) {
		push @files, { name => "config-$did.txt", mime => 'text/plain', encoding => 'utf8', data => $configs{$did} };
	}
	return {
		ok => 1,
		ip_plan => { rows => $plan->{'rows'}, csv => $plan->{'csv'}, pdf_bytes => $plan_pdf->{'byte_length'}, pdf_sha256 => $plan_pdf->{'sha256'}, pages => $plan_pdf->{'page_count'} },
		cabling => { rows => $cab->{'rows'}, csv => $cab->{'csv'}, pdf_bytes => $cab_pdf->{'byte_length'}, pdf_sha256 => $cab_pdf->{'sha256'}, pages => $cab_pdf->{'page_count'} },
		configs => \%configs,
		files => \@files,
		diagram => { svg => ( $diagram_svg && $diagram_svg->{'svg'} ? $diagram_svg->{'svg'} : '' ), pdf_bytes => ( $diagram_pdf && $diagram_pdf->{'byte_length'} ? $diagram_pdf->{'byte_length'} : 0) },
		rules => $rules->{'counts'},
		assumptions => [
			'Config templates are starting points to adapt, not vendor-certified configurations.',
			'Advisory rules are a review aid, not a network certification.',
			'The device library starts blank; devices are added by hand.',
		],
	};
}

sub design_network_handle {
	my ($req) = @_;
	$req = {} unless ref $req eq 'HASH';
	my $op = lc( defined $req->{'op'} ? "$req->{'op'}" : 'schema' );
	my $doc = ref $req->{'document'} eq 'HASH' ? $req->{'document'} : { entities => [] };
	my %args = %{$req};
	my $finish = sub {
		my ($res) = @_;
		my $norm = design_network_normalise($doc);
		if ( ref $res eq 'HASH' ) {
			$res->{'entities'} = $norm->{'entities'} unless ref $res->{'entities'} eq 'ARRAY';
			$res->{'ok'} = 1 unless defined $res->{'ok'};
			return $res;
		}
		return { ok => 0, error => 'network_failed', entities => $norm->{'entities'} };
	};
	return { ok => 1, schema => design_network_schema(), device_kinds => design_network_device_types(), vendors => [@NET_VENDORS], link_types => [@NET_LINK_TYPES] } if $op eq 'schema';
	return $finish->( { ok => 1, devices => design_network_device_types(), kinds => design_network_device_types(), vendors => [@NET_VENDORS] } ) if $op eq 'devices';
	return $finish->( { ok => 1 } ) if $op eq 'normalise';
	return $finish->( design_network_add_device( $doc, %args ) ) if $op eq 'add_device';
	return $finish->( design_network_set_device( $doc, $req->{'id'}, %args ) ) if $op eq 'set_device';
	return $finish->( design_network_add_interface( $doc, %args ) ) if $op eq 'add_interface';
	return $finish->( design_network_add_link( $doc, %args ) ) if $op eq 'add_link';
	return $finish->( design_network_add_vlan( $doc, %args ) ) if $op eq 'add_vlan';
	return $finish->( design_network_add_subnet( $doc, %args ) ) if $op eq 'add_subnet';
	return $finish->( design_network_add_address( $doc, %args ) ) if $op eq 'add_address';
	return $finish->( design_network_add_dhcp_range( $doc, %args ) ) if $op eq 'add_dhcp_range';
	return $finish->( design_network_add_route( $doc, %args ) ) if $op eq 'add_route';
	return $finish->( design_network_add_room( $doc, %args ) ) if $op eq 'add_room';
	return $finish->( design_network_add_rack( $doc, %args ) ) if $op eq 'add_rack';
	return $finish->( design_network_add_port( $doc, %args ) ) if $op eq 'add_port';
	return $finish->( design_network_delete( $doc, $req->{'id'} ) ) if $op eq 'delete';
	return $finish->( design_network_rules($doc) ) if $op eq 'rules';
	return $finish->( design_network_ip_plan($doc) ) if $op eq 'ip_plan';
	return $finish->( design_network_cabling_schedule($doc) ) if $op eq 'cabling';
	return $finish->( design_network_config_template( $doc, $req->{'device'} || $req->{'id'} ) ) if $op eq 'config';
	return $finish->( design_network_packet( $doc, size => ( $req->{'size'} || 'a4' ) ) ) if $op eq 'packet';
	return $finish->( design_network_device_graph($doc) ) if $op eq 'topology';
	return { ok => 0, error => 'unknown network op', reason => "unknown network op '$op'", entities => design_network_normalise($doc)->{'entities'} };
}

1;
