#!/usr/bin/env perl
# tests-for: lib/JawnOS/Domain/Design/Pack/Network.pm lib/JawnOS/Domain/Design/Graph.pm public/js/manager/design/02_graph.js public/js/manager/design/packs/network.js public/js/manager/design.js lib/JawnOS/Controller/manager_design.pm lib/JawnOS/Routes/manager_design.pm lib/JawnOS/Domain/Loader.pm perl/help/topics_apps.pl docs/design-roadmap.md
# covers:    Design slice 12: the network pack (devices, interfaces, links,
#            VLANs, subnets, addresses, DHCP ranges, routes, rooms, racks,
#            ports), each advisory rule's pass and fail fixture, the IP plan
#            and cabling schedule (CSV + PDF), the config templates per vendor
#            type, the packet and the Graph view (nodes/edges, deterministic
#            layout, drag move, SVG and PDF export, route/Loader/JS/help pins).

use strict;
use warnings;
use utf8;
no warnings 'once';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use MIME::Base64 qw(decode_base64);
use JSON::PP qw(encode_json decode_json);
use File::Slurp qw(read_file);

my $root = "$FindBin::Bin/..";

package subs;
sub rightNow { return 1767225600000 }

package main;

require "$root/lib/JawnOS/Domain/Design.pm";
require "$root/lib/JawnOS/Domain/Design/Packet.pm";
require "$root/lib/JawnOS/Domain/Design/Graph.pm";
require "$root/lib/JawnOS/Domain/Design/Pack/Network.pm";

sub doc_op {
	my ( $doc, $op, %args ) = @_;
	my $res = subs::design_network_handle( { %args, op => $op, document => $doc } );
	if ( ref $res eq 'HASH' && ref $res->{'entities'} eq 'ARRAY' ) { $doc->{'entities'} = $res->{'entities'}; }
	return $res;
}

sub rule_by {
	my ( $doc, $id ) = @_;
	my $r = subs::design_network_rules($doc);
	my ($row) = grep { $_->{'id'} eq $id } @{ $r->{'results'} };
	return $row;
}

sub clean_doc {
	my $doc = { version => 1, name => 'Lab network', pack => 'network', entities => [] };
	doc_op( $doc, 'add_vlan', vlan_id => 10, name => 'staff', purpose => 'office' );
	doc_op( $doc, 'add_vlan', vlan_id => 20, name => 'guest' );
	doc_op( $doc, 'add_subnet', cidr => '192.168.10.0/24', vlan => 10, gateway => '192.168.10.1', name => 'Staff LAN', dhcp => 1 );
	doc_op( $doc, 'add_device', name => 'core-sw', kind => 'switch', vendor => 'pd', ports => 8, x => 100, y => 100 );
	doc_op( $doc, 'add_device', name => 'ap1', kind => 'access_point', vendor => 'ubiquiti', ports => 2, x => 360, y => 100 );
	doc_op( $doc, 'add_interface', device => 'dev1', name => 'eth1', port => 1, speed_mbps => 1000, mode => 'access', vlan => 10 );
	doc_op( $doc, 'add_interface', device => 'dev2', name => 'eth1', port => 1, speed_mbps => 1000, mode => 'access', vlan => 10 );
	doc_op( $doc, 'add_link', from => 'dev1', to => 'dev2', from_interface => 'if1', to_interface => 'if2', type => 'copper', length_m => 12, run_path => 'ceiling tray A' );
	doc_op( $doc, 'add_address', ip => '192.168.10.50', subnet => 'sn1', host => 'core-sw', device => 'dev1' );
	doc_op( $doc, 'add_dhcp_range', subnet => 'sn1', start => '192.168.10.100', end => '192.168.10.200' );
	doc_op( $doc, 'add_route', destination => '0.0.0.0/0', via => '192.168.10.1', metric => 10 );
	return $doc;
}

# --- schema -------------------------------------------------------------------
my $schema = subs::design_network_schema();
is( $schema->{'id'}, 'network', 'the network pack id is network' );
my $valid = subs::design_pack_validate($schema);
ok( $valid->{'ok'}, 'the network pack declaration passes the kernel pack contract' )
	or diag( 'errors: ' . join( '; ', @{ $valid->{'errors'} || [] } ) );
is( scalar @{ $schema->{'rules'} }, 9, 'the pack declares nine advisory rules' );
is_deeply( subs::design_network_device_types(), [qw(router switch access_point server workstation camera printer pd ubiquiti generic)], 'the device library lists the ten kinds' );

# --- model operations and clean rules ------------------------------------------
my $doc = clean_doc();
ok( !grep( { $_->{'type'} eq 'link' && !$_->{'id'} } @{ $doc->{'entities'} } ), 'every entity has an id' );
is( scalar( grep { $_->{'type'} eq 'device' } @{ $doc->{'entities'} } ), 2, 'two devices are stored' );
is( scalar( grep { $_->{'type'} eq 'subnet' } @{ $doc->{'entities'} } ), 1, 'one subnet is stored' );
my $sn = ( grep { $_->{'type'} eq 'subnet' } @{ $doc->{'entities'} } )[0];
is( $sn->{'props'}{'cidr'}, '192.168.10.0/24', 'the subnet stores its normalised CIDR' );
ok( grep( { ( $_->{'relations'} || [] ) && grep { ( $_->{'type'} // '' ) eq 'in' && $_->{'to'} eq 'v1' } @{ $_->{'relations'} } } grep { $_->{'type'} eq 'subnet' } @{ $doc->{'entities'} } ), 'the subnet links to its VLAN entity' );

my $rules = subs::design_network_rules($doc);
my %rule = map { $_->{'id'} => $_ } @{ $rules->{'results'} };
ok( $rule{'subnet_overlap'}{'passed'}, 'non-overlapping subnets pass the overlap rule' );
ok( $rule{'duplicate_address'}{'passed'}, 'unique addresses pass the duplicate rule' );
ok( $rule{'gateway_outside_subnet'}{'passed'}, 'gateways inside their subnet pass' );
ok( $rule{'link_missing_device'}{'passed'}, 'links to existing devices pass' );
ok( $rule{'vlan_consistency'}{'passed'}, 'declared VLANs pass the VLAN rule' );
ok( $rule{'loop_spof'}{'passed'}, 'a two-device link has no loop or single point of failure' );
ok( $rule{'port_capacity'}{'passed'}, 'devices stay inside their port count' );
ok( $rule{'link_vlan_mismatch'}{'passed'}, 'equal access VLANs pass the VLAN match rule' );
ok( $rule{'link_speed_mismatch'}{'passed'}, 'matching link and interface speed pass' );
is( $rules->{'counts'}{'warnings'}, 0, 'a clean network has no warnings' );
is( $rules->{'counts'}{'errors'}, 0, 'a clean network has no errors' );

# --- rule fail fixtures --------------------------------------------------------
{
	my $d = clean_doc();
	my $r = doc_op( $d, 'add_subnet', cidr => '192.168.10.128/25', vlan => 10, gateway => '192.168.10.129', name => 'Second' );
	ok( $r->{'ok'}, 'an overlapping subnet can be added' );
	my $row = rule_by( $d, 'subnet_overlap' );
	ok( !$row->{'passed'}, 'an overlapping subnet is flagged' );
	like( $row->{'message'}, qr/overlaps subnet/, 'the overlap message names the overlap' );
}
{
	my $d = clean_doc();
	doc_op( $d, 'add_address', ip => '192.168.10.1', subnet => 'sn1', host => 'dup' );
	my $row = rule_by( $d, 'duplicate_address' );
	ok( !$row->{'passed'}, 'an address equal to the gateway is flagged' );
	like( $row->{'message'}, qr/192\.168\.10\.1 is used by/, 'the duplicate message names the address' );
}
{
	my $d = clean_doc();
	doc_op( $d, 'add_address', ip => '10.0.0.5', subnet => 'sn1', host => 'outside' );
	my $row = rule_by( $d, 'gateway_outside_subnet' );
	ok( !$row->{'passed'}, 'an address outside its subnet is flagged' );
	like( $row->{'message'}, qr/10\.0\.0\.5 is outside subnet sn1/, 'the message names the address and subnet' );
}
{
	my $d = clean_doc();
	push @{ $d->{'entities'} }, { type => 'link', id => 'lk9', props => { from => 'dev1', to => 'ghost', type => 'copper' }, relations => [] };
	my $row = rule_by( $d, 'link_missing_device' );
	ok( !$row->{'passed'}, 'a link to a missing device is flagged' );
	like( $row->{'message'}, qr/link lk9 connects to missing device 'ghost'/, 'the message names the link and the missing device' );
}
{
	my $d = clean_doc();
	my $r = doc_op( $d, 'add_interface', device => 'dev1', name => 'eth9', port => 2, mode => 'access', vlan => 99 );
	ok( $r->{'ok'}, 'an interface naming an undefined VLAN can be added' );
	my $row = rule_by( $d, 'vlan_consistency' );
	ok( !$row->{'passed'}, 'an undefined VLAN reference is flagged' );
	like( $row->{'message'}, qr/undefined VLAN 99/, 'the message names the undefined VLAN' );
}
{
	my $d = clean_doc();
	doc_op( $d, 'add_device', name => 'cam1', kind => 'camera', vendor => 'generic', ports => 1 );
	doc_op( $d, 'add_link', from => 'dev1', to => 'dev3', type => 'copper', length_m => 5 );
	my $row = rule_by( $d, 'loop_spof' );
	ok( !$row->{'passed'}, 'a star with one hub is flagged' );
	like( $row->{'message'}, qr/single point of failure: dev1/, 'the message names the single point of failure' );
	doc_op( $d, 'add_link', from => 'dev2', to => 'dev3', type => 'copper', length_m => 5 );
	my $row2 = rule_by( $d, 'loop_spof' );
	like( $row2->{'message'}, qr/link loop: dev1 - dev2 - dev3/, 'a triangle link loop is named' );
}
{
	my $d = clean_doc();
	doc_op( $d, 'add_device', name => 'cam1', kind => 'camera', vendor => 'generic', ports => 1 );
	doc_op( $d, 'add_link', from => 'dev1', to => 'dev3', type => 'copper', length_m => 5 );
	doc_op( $d, 'add_link', from => 'dev2', to => 'dev3', type => 'copper', length_m => 5 );
	my $row = rule_by( $d, 'port_capacity' );
	ok( !$row->{'passed'}, 'a device over its port count is flagged' );
	like( $row->{'message'}, qr/device dev3 needs 2 ports but has 1/, 'the message names the device, need and ports' );
}
{
	my $d = clean_doc();
	doc_op( $d, 'add_interface', device => 'dev2', name => 'eth2', port => 2, speed_mbps => 1000, mode => 'access', vlan => 20 );
	doc_op( $d, 'add_link', from => 'dev1', to => 'dev2', from_interface => 'if1', to_interface => 'if3', type => 'copper' );
	my $row = rule_by( $d, 'link_vlan_mismatch' );
	ok( !$row->{'passed'}, 'a link joining two different access VLANs is flagged' );
	like( $row->{'message'}, qr/joins VLAN 10 and VLAN 20 access ports/, 'the message names both VLANs' );
}
{
	my $d = clean_doc();
	doc_op( $d, 'add_interface', device => 'dev2', name => 'eth2', port => 2, speed_mbps => 100, mode => 'access', vlan => 10 );
	doc_op( $d, 'add_link', from => 'dev1', to => 'dev2', from_interface => 'if1', to_interface => 'if3', type => 'copper' );
	my $row = rule_by( $d, 'link_speed_mismatch' );
	ok( !$row->{'passed'}, 'a 100 Mbps interface on a copper (1000 Mbps) link is flagged' );
	like( $row->{'message'}, qr/\(copper, 1000 Mbps\) joins if3 at 100 Mbps/, 'the message names the link type, nominal speed and interface speed' );
}

# --- interface default name, duplicate id, bad input ---------------------------
{
	my $fresh = { entities => [] };
	doc_op( $fresh, 'add_device', name => 'sw1', kind => 'switch', vendor => 'pd', ports => 4 );
	my $r = doc_op( $fresh, 'add_interface', device => 'dev1' );
	ok( $r->{'ok'}, 'an interface without a name is named from its id' );
	my ($if) = grep { $_->{'type'} eq 'interface' } @{ $fresh->{'entities'} };
	is( $if->{'props'}{'name'}, 'eth1', 'the default interface name is eth1 for if1' );
	my $dup = doc_op( $fresh, 'add_device', id => 'dev1', name => 'again' );
	ok( !$dup->{'ok'}, 'a duplicate entity id is refused' );
	like( $dup->{'reason'}, qr/already exists/, 'the refusal names the duplicate id' );
	ok( !doc_op( $fresh, 'add_subnet', cidr => 'not-a-cidr' )->{'ok'}, 'an invalid CIDR subnet is refused' );
	ok( !doc_op( $fresh, 'add_address', ip => '999.1.1.1' )->{'ok'}, 'an invalid address is refused' );
	ok( !doc_op( $fresh, 'add_link', from => 'dev1', to => 'nope' )->{'ok'}, 'a link to an unknown device is refused' );
}

# --- IP plan, cabling schedule and config templates ----------------------------
my $plan = subs::design_network_ip_plan($doc);
is( $plan->{'count'}, 1, 'the IP plan has one subnet row' );
my $prow = $plan->{'rows'}[0];
is( $prow->{'cidr'}, '192.168.10.0/24', 'the IP plan row carries the CIDR' );
is( $prow->{'gateway'}, '192.168.10.1', 'the IP plan row carries the gateway' );
is( $prow->{'vlan_name'}, 'staff', 'the IP plan row carries the VLAN name' );
is( scalar @{ $prow->{'addresses'} }, 1, 'the IP plan row carries its address' );
is( $prow->{'addresses'}[0]{'ip'}, '192.168.10.50', 'the address is 192.168.10.50' );
is( scalar @{ $prow->{'dhcp_ranges'} }, 1, 'the IP plan row carries its DHCP range' );
like( $plan->{'csv'}, qr/^subnet,name,cidr,vlan,gateway,address,host,device,dhcp,dhcp_range$/m, 'the IP plan CSV has its header' );
like( $plan->{'csv'}, qr/^sn1,Staff LAN,192\.168\.10\.0\/24,10,192\.168\.10\.1,192\.168\.10\.50,core-sw,dev1,0,192\.168\.10\.100-192\.168\.10\.200$/m, 'the IP plan CSV line is the golden row' );

my $cab = subs::design_network_cabling_schedule($doc);
is( $cab->{'count'}, 1, 'the cabling schedule has one link row' );
is( $cab->{'rows'}[0]{'length_m'}, 12, 'the cabling row carries the link length' );
like( $cab->{'csv'}, qr/^link,type,length_m,run_path,from_device,from_interface,to_device,to_interface,speed_mbps$/m, 'the cabling CSV has its header' );
like( $cab->{'csv'}, qr/^lk1,copper,12,ceiling tray A,core-sw,eth1,ap1,eth1,1000$/m, 'the cabling CSV line is the golden row' );

my $pd = subs::design_network_config_template( $doc, 'dev1' );
ok( $pd->{'ok'}, 'the PD config template builds' );
is( $pd->{'vendor'}, 'pd', 'the template names the PD vendor' );
like( $pd->{'config'}, qr/^hostname core-sw$/m, 'the PD template names the host' );
like( $pd->{'config'}, qr/^interface eth1$/m, 'the PD template lists the interface' );
like( $pd->{'config'}, qr/^ switchport mode access$/m, 'the PD template sets access mode' );
like( $pd->{'config'}, qr/^ switchport access vlan 10$/m, 'the PD template sets the access VLAN' );
like( $pd->{'config'}, qr/^vlan 10 name staff$/m, 'the PD template declares the VLAN' );
like( $pd->{'config'}, qr/^ ip address 192\.168\.10\.1\/24$/m, 'the PD template sets the VLAN gateway' );
like( $pd->{'config'}, qr/^ip route 0\.0\.0\.0\/0 192\.168\.10\.1 10$/m, 'the PD template sets the static route' );
my $ub = subs::design_network_config_template( $doc, 'dev2' );
is( $ub->{'vendor'}, 'ubiquiti', 'the ap template uses the Ubiquiti vendor' );
like( $ub->{'config'}, qr/^set interfaces ethernet eth1 mode access$/m, 'the Ubiquiti template sets the interface mode' );
like( $ub->{'config'}, qr/^set network vlan 10 name staff$/m, 'the Ubiquiti template declares the VLAN' );
like( $ub->{'config'}, qr/^set system route 0\.0\.0\.0\/0 next-hop 192\.168\.10\.1 metric 10$/m, 'the Ubiquiti template sets the route' );
{
	my $d = clean_doc();
	doc_op( $d, 'add_device', name => 'gen1', kind => 'server', vendor => 'generic', ports => 1 );
	my $g = subs::design_network_config_template( $d, 'dev3' );
	is( $g->{'vendor'}, 'generic', 'the generic vendor template builds' );
	like( $g->{'config'}, qr/# Generic config template for gen1/, 'the generic template names its host' );
}
ok( !subs::design_network_config_template( $doc, 'nope' )->{'ok'}, 'a config template for an unknown device is refused' );

# --- packet --------------------------------------------------------------------
my $packet = subs::design_network_packet($doc);
ok( $packet->{'ok'}, 'the network packet builds' );
like( $packet->{'ip_plan'}{'csv'}, qr/192\.168\.10\.50/, 'the packet carries the IP plan' );
like( $packet->{'cabling'}{'csv'}, qr/ceiling tray A/, 'the packet carries the cabling schedule' );
like( $packet->{'configs'}{'dev1'}, qr/hostname core-sw/, 'the packet carries the device config' );
like( $packet->{'diagram'}{'svg'}, qr/<svg/, 'the packet carries the diagram SVG' );
my %file = map { $_->{'name'} => $_ } @{ $packet->{'files'} || [] };
ok( $file{'ip_plan.pdf'}, 'the packet has the IP plan PDF' );
ok( $file{'cabling_schedule.pdf'}, 'the packet has the cabling schedule PDF' );
ok( $file{'network_diagram.svg'}, 'the packet has the diagram SVG file' );
ok( $file{'network_diagram.pdf'}, 'the packet has the diagram PDF file' );
ok( $file{'config-dev1.txt'}, 'the packet has the dev1 config template file' );
like( decode_base64( $file{'ip_plan.pdf'}{'data'} // '' ), qr/\A%PDF/, 'the IP plan PDF starts with %PDF' );
like( decode_base64( $file{'cabling_schedule.pdf'}{'data'} // '' ), qr/\A%PDF/, 'the cabling PDF starts with %PDF' );
like( $file{'network_diagram.svg'}{'data'}, qr/<svg/, 'the diagram SVG file holds the SVG' );

# --- graph data, layout, SVG/PDF and move -------------------------------------
my $gd = subs::design_graph_data($doc);
my %node_by = map { $_->{'id'} => $_ } @{ $gd->{'nodes'} };
ok( $node_by{'dev1'}, 'the graph has a node for dev1' );
ok( $node_by{'dev2'}, 'the graph has a node for dev2' );
ok( $node_by{'v1'}, 'the graph has a node for the VLAN' );
ok( $node_by{'sn1'}, 'the graph has a node for the subnet' );
ok( !$node_by{'lk1'}, 'a link is an edge, not a node' );
ok( !$node_by{'if1'}, 'an interface is detail, not a node' );
my ($link_edge) = grep { $_->{'type'} eq 'link' } @{ $gd->{'edges'} };
ok( $link_edge, 'the link is an edge' );
is( $link_edge->{'from'}, 'dev1', 'the link edge starts at dev1' );
is( $link_edge->{'to'}, 'dev2', 'the link edge ends at dev2' );
is( $link_edge->{'id'}, 'lk1', 'the link edge keeps the link id' );
my ($vlan_edge) = grep { $_->{'type'} eq 'in' } @{ $gd->{'edges'} };
ok( $vlan_edge && $vlan_edge->{'from'} eq 'sn1' && $vlan_edge->{'to'} eq 'v1', 'the subnet-to-VLAN edge is drawn' );

my $layout1 = subs::design_graph_layout($doc);
my $layout2 = subs::design_graph_layout($doc);
is_deeply( $layout1, $layout2, 'the graph layout is deterministic' );
ok( defined $layout1->{'nodes'}[0]{'x'} && defined $layout1->{'nodes'}[0]{'y'}, 'the layout gives every node a position' );
is( $layout1->{'node_count'}, scalar @{ $gd->{'nodes'} }, 'the layout keeps the node count' );

my $moved = subs::design_graph_move( $doc, 'dev1', 400, 250 );
ok( $moved->{'ok'}, 'a graph node can be moved' );
my ($dev1) = grep { $_->{'id'} eq 'dev1' } @{ $moved->{'entities'} };
is( $dev1->{'props'}{'x'}, 400, 'the moved node keeps its x on the entity' );
is( $dev1->{'props'}{'y'}, 250, 'the moved node keeps its y on the entity' );
ok( !subs::design_graph_move( $doc, 'nope', 0, 0 )->{'ok'}, 'moving an unknown node is refused' );

my $svg = subs::design_graph_svg($doc);
ok( $svg->{'ok'}, 'the graph SVG export builds' );
like( $svg->{'svg'}, qr/\A<\?xml/, 'the SVG starts with the XML declaration' );
like( $svg->{'svg'}, qr/<svg xmlns="http:\/\/www\.w3\.org\/2000\/svg"/, 'the SVG has the SVG namespace' );
like( $svg->{'svg'}, qr/data-node="dev1"/, 'the SVG draws the dev1 node' );
like( $svg->{'svg'}, qr/data-edge="lk1"/, 'the SVG draws the lk1 edge' );
like( $svg->{'svg'}, qr/class="label">core-sw</, 'the SVG labels the device by name' );
is( length( $svg->{'sha256'} ), 64, 'the SVG export carries a sha256' );
my $pdf = subs::design_graph_pdf($doc);
ok( $pdf->{'ok'}, 'the graph PDF export builds' );
like( $pdf->{'data'}, qr/\A%PDF/, 'the graph PDF starts with %PDF' );
ok( $pdf->{'page_count'} >= 1, 'the graph PDF has at least one page' );
is( length( $pdf->{'sha256'} ), 64, 'the PDF export carries a sha256' );

# --- round trip and dispatchers -------------------------------------------------
my $norm = subs::design_network_normalise($doc);
my $rt = subs::design_network_normalise( decode_json( encode_json($norm) ) );
is_deeply( $rt, $norm, 'the network document survives a JSON round trip' );

my $h = subs::design_network_handle( { op => 'schema' } );
ok( $h->{'ok'} && ref $h->{'schema'} eq 'HASH', 'handle schema answers the declaration' );
is( scalar @{ subs::design_network_handle( { op => 'devices' } )->{'devices'} }, 10, 'handle devices lists the ten kinds' );
ok( subs::design_network_handle( { op => 'rules', document => $doc } )->{'ok'}, 'handle rules answers the results' );
ok( subs::design_network_handle( { op => 'ip_plan', document => $doc } )->{'count'} == 1, 'handle ip_plan answers the plan' );
ok( subs::design_network_handle( { op => 'cabling', document => $doc } )->{'count'} == 1, 'handle cabling answers the schedule' );
ok( subs::design_network_handle( { op => 'config', document => $doc, device => 'dev1' } )->{'vendor'} eq 'pd', 'handle config answers the template' );
ok( subs::design_network_handle( { op => 'packet', document => $doc } )->{'ok'}, 'handle packet answers the packet' );
ok( subs::design_network_handle( { op => 'topology', document => $doc } )->{'ok'}, 'handle topology answers the adjacency' );
ok( !subs::design_network_handle( { op => 'bogus' } )->{'ok'}, 'an unknown network op is refused' );
my $gh = subs::design_graph_handle( { op => 'layout', document => $doc } );
ok( $gh->{'ok'} && ref $gh->{'nodes'} eq 'ARRAY', 'graph handle layout answers' );
my $gs = subs::design_graph_handle( { op => 'svg', document => $doc } );
ok( $gs->{'ok'} && $gs->{'filename'} eq 'graph.svg', 'graph handle svg answers the SVG file' );
my $gp = subs::design_graph_handle( { op => 'pdf', document => $doc } );
ok( $gp->{'ok'} && $gp->{'encoding'} eq 'base64' && $gp->{'filename'} eq 'graph.pdf', 'graph handle pdf answers the base64 PDF' );
like( decode_base64( $gp->{'data'} // '' ), qr/\A%PDF/, 'graph handle pdf data decodes to a PDF' );
ok( !subs::design_graph_handle( { op => 'bogus' } )->{'ok'}, 'an unknown graph op is refused' );

# --- route, controller, Loader, JS and help pins --------------------------------
my $routes = read_file("$root/lib/JawnOS/Routes/manager_design.pm");
my $controller = read_file("$root/lib/JawnOS/Controller/manager_design.pm");
my $loader = read_file("$root/lib/JawnOS/Domain/Loader.pm");
my $graph_js = read_file("$root/public/js/manager/design/02_graph.js");
my $pack_js = read_file("$root/public/js/manager/design/packs/network.js");
my $design_js = read_file("$root/public/js/manager/design.js");
my $help = read_file("$root/perl/help/topics_apps.pl");

like( $routes, qr/\[44900, 'post', '\/manager\/design\/network', 'action_44900'\]/, 'the network route is registered' );
like( $controller, qr/\bsub\s+action_44900\b/, 'the controller defines action_44900' );
like( $controller, qr/&subs::design_network_handle\(\$req\)/, 'the network route calls the network dispatcher' );
like( $routes, qr/\[44902, 'post', '\/manager\/design\/graph', 'action_44902'\]/, 'the graph route is registered' );
like( $controller, qr/\bsub\s+action_44902\b/, 'the controller defines action_44902' );
like( $controller, qr/&subs::design_graph_handle\(\$req\)/, 'the graph route calls the graph dispatcher' );
like( $controller, qr/&subs::design_kernel_handle\(\$req\)/, 'the kernel route calls the kernel dispatcher directly (AUTOLOAD loads it)' );
like( $controller, qr/&subs::design_geometry_handle\(\$req\)/, 'the geometry route calls the geometry dispatcher directly (AUTOLOAD loads it)' );
unlike( $controller, qr/kernel_unavailable/, 'no dynamic defined-& kernel_unavailable guard remains' );
unlike( $controller, qr/geometry_unavailable/, 'no dynamic defined-& geometry_unavailable guard remains' );
like( $loader, qr/JawnOS::Domain::Design::Graph' for qw\([^)]*design_graph_data[^)]*design_graph_svg[^)]*design_graph_handle/s, 'the Loader maps the graph subs' );
like( $loader, qr/JawnOS::Domain::Design::Pack::Network' for qw\([^)]*design_network_rules[^)]*design_network_packet[^)]*design_network_handle/s, 'the Loader maps the network subs' );

like( $pack_js, qr/registerDesignPack\('network', \{/, 'the network pack registers in jawnosDesignPacks' );
like( $pack_js, qr/url: '\/manager\/design\/network'/, 'the pack posts to the network route' );
like( $pack_js, qr/op: 'add_device'/, 'the pack adds devices' );
like( $pack_js, qr/op: 'add_link'/, 'the pack adds links' );
like( $pack_js, qr/op: 'rules'/, 'the pack runs the rules' );
like( $pack_js, qr/op: 'packet'/, 'the pack builds the packet' );
like( $pack_js, qr/drawSketch: function \(ctx, doc\) \{ designNetworkDraw\(ctx, doc\); \}/, 'the pack draws devices on the sketch canvas' );

like( $graph_js, qr/url: '\/manager\/design\/graph'/, 'the graph view posts to the graph route' );
like( $graph_js, qr/function designGraphShow\(/, 'the graph part defines the graph view renderer the shell delegates to' );
like( read_file("$root/public/js/manager/design/00_shell.js"), qr/designGraphShow/, 'the shell delegates the graph view to designGraphShow' );
like( $graph_js, qr/function designGraphLayout\(/, 'the graph view lays the nodes out' );
like( $graph_js, qr/op: 'svg'/, 'the graph view exports SVG' );
like( $graph_js, qr/op: 'pdf'/, 'the graph view exports PDF' );
like( $design_js, qr/02_graph\.js/, 'the design.js manifest names the graph part' );

my ($topic) = $help =~ /(\$topic\{'design'\} = \{.*?\n\t\};\n)/s;
ok( defined $topic, 'the Design help topic exists' );
like( $topic // '', qr/With the Network pack chosen/, 'the Design help topic explains the Network pack' );
like( $topic // '', qr/subnet overlap/i, 'the help names the subnet overlap rule' );

done_testing();
