#!/usr/bin/env perl
# tests-for: lib/JawnOS/Domain/Design/Pack/Vehicle.pm lib/JawnOS/Domain/Design/Analysis.pm lib/JawnOS/Domain/Design.pm public/js/manager/design/packs/vehicle.js public/js/manager/design.js lib/JawnOS/Domain/Loader.pm lib/JawnOS/Controller/manager_design.pm lib/JawnOS/Routes/manager_design.pm perl/help/topics_apps.pl docs/design-roadmap.md engine/crates/jawn-geom/Cargo.toml engine/crates/jawn-geom/src/lib.rs engine/Cargo.toml engine/Cargo.lock t/2329-design-analysis.t
# covers:    Design slice 15: tube/beam sweep geometry and mass roll-up, the
#            made/purchased assembly tree and starter purchased-part library,
#            envelope clearance and interference, the fastener and drill list,
#            the bill of materials, mass/CG roll-up, the Tier-1 route motion
#            primitive and the product-neutral motion/power/wire/thermal
#            analyses, the vehicle rules, the assembly packet, and the
#            route/Loader/JS/help/engine-crate pins.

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
require "$root/lib/JawnOS/Domain/Design/Analysis.pm";
require "$root/lib/JawnOS/Domain/Design/Pack/Vehicle.pm";

sub approx {
	my ( $got, $want, $tol, $name ) = @_;
	my $v = ref $got eq 'HASH' ? $got->{'value'} : $got;
	ok( defined $v && abs( $v - $want ) <= $tol, $name ) or diag( "got " . ( defined $v ? $v : 'undef' ) . " want $want" );
}

sub doc_op {
	my ( $doc, $op, %args ) = @_;
	my $res = subs::design_vehicle_handle( { %args, op => $op, document => $doc } );
	if ( ref $res eq 'HASH' && ref $res->{'entities'} eq 'ARRAY' ) { $doc->{'entities'} = $res->{'entities'}; }
	if ( ref $res eq 'HASH' && ref $res->{'derived'} eq 'HASH' ) { $doc->{'derived'} = $res->{'derived'}; }
	return $res;
}

# --- schema, profiles, materials and library ------------------------------------
my $schema = subs::design_vehicle_schema();
is( $schema->{'id'}, 'vehicle', 'the vehicle pack declares id vehicle' );
ok( $schema->{'entity_schema'}{'tube'} && $schema->{'entity_schema'}{'assembly'} && $schema->{'entity_schema'}{'part'}, 'the schema names tube, assembly and part' );
ok( $schema->{'entity_schema'}{'fastener'} && $schema->{'entity_schema'}{'drill'}, 'the schema names fastener and drill' );
ok( ( grep { $_ eq 'route_motion' } @{ $schema->{'primitives'} } ), 'the pack names the Tier-1 route_motion primitive' );
is( scalar @{ $schema->{'rules'} }, 8, 'the pack declares eight advisory rules' );
my $valid = subs::design_pack_validate( { id => 'vehicle', entity_schema => $schema->{'entity_schema'}, primitives => $schema->{'primitives'}, rules => $schema->{'rules'}, views => $schema->{'views'}, exporters => $schema->{'exporters'}, libraries => $schema->{'libraries'} } );
ok( $valid->{'ok'}, 'the vehicle pack declaration passes the kernel pack contract' );

my $profiles = subs::design_vehicle_profiles();
is_deeply( $profiles, [qw(round square rect flat)], 'the pack lists the four tube profiles' );
my $mats = subs::design_vehicle_materials();
ok( ( grep { $_->{'id'} eq 'steel' && $_->{'density_kg_m3'} == 7850 } @{$mats} ), 'steel is 7850 kg/m3' );

my $lib = subs::design_vehicle_library();
ok( scalar @{$lib} >= 12, 'the purchased-part library has starter parts' );
my ($battery) = grep { $_->{'id'} eq 'battery-48v-13ah' } @{$lib};
ok( $battery && ref $battery->{'envelope'} eq 'HASH' && $battery->{'mass_kg'} > 0 && $battery->{'electrical'}{'capacity_wh'} == 624, 'the battery carries envelope, mass and electrical parameters' );
ok( subs::design_vehicle_library_part('bolt-m6x30')->{'fastener'}{'size'} eq 'M6', 'the library finds a fastener part' );
ok( !defined subs::design_vehicle_library_part('no-such-part'), 'an unknown library part is undefined' );

# --- tube sweep geometry and mass roll-up ---------------------------------------
my $doc = { entities => [] };
my $t1 = doc_op( $doc, 'add_tube', name => 'Top tube', profile => 'round', diameter_mm => 25, wall_mm => 2, material => 'steel', path => [ { x => 0, y => 0, z => 0 }, { x => 1000, y => 0, z => 0 } ] );
ok( $t1->{'ok'}, 'a straight round tube is added' );
my $sw1 = $t1->{'sweep'};
my $area1 = 3.141592653589793 / 4 * ( 625 - 441 );
approx( $sw1->{'length_mm'}, 1000, 1e-6, 'the straight tube sweeps 1000 mm' );
approx( $sw1->{'area_mm2'}, $area1, 1e-6, 'the hollow 25x2 round tube area' );
approx( $sw1->{'mass_kg'}, $area1 * 1000 * 1e-9 * 7850, 1e-9, 'the tube mass follows area, length and steel density' );
approx( $sw1->{'centroid'}{'x'}, 500, 1e-6, 'the sweep centroid is at the middle' );
approx( $sw1->{'envelope'}{'x'}, -12.5, 1e-6, 'the envelope grows by the profile half-extent' );
approx( $sw1->{'envelope'}{'w'}, 1025, 1e-6, 'the envelope runs the path plus both half-extents' );

my $t2 = doc_op( $doc, 'add_tube', name => 'Bent rail', profile => 'rect', width_mm => 20, height_mm => 10, wall_mm => 0, material => 'aluminium', path => [ { x => 0, y => 0, z => 0 }, { x => 300, y => 400, z => 0 }, { x => 300, y => 400, z => 500 } ] );
ok( $t2->{'ok'}, 'a bent rectangular tube is added' );
my $sw2 = $t2->{'sweep'};
approx( $sw2->{'length_mm'}, 1000, 1e-6, 'the bent path length is 1000 mm' );
approx( $sw2->{'area_mm2'}, 200, 1e-9, 'the 20x10 rect area is 200 mm2' );
approx( $sw2->{'mass_kg'}, 200 * 1000 * 1e-9 * 2700, 1e-9, 'the bent rail mass uses aluminium density' );
approx( $sw2->{'centroid'}{'x'}, 225, 1e-6, 'the length-weighted centroid x' );
approx( $sw2->{'centroid'}{'y'}, 300, 1e-6, 'the length-weighted centroid y' );
approx( $sw2->{'centroid'}{'z'}, 125, 1e-6, 'the length-weighted centroid z' );
is( $sw2->{'segment_count'}, 2, 'the bent path has two segments' );

my $square = subs::design_vehicle_tube_sweep( { type => 'tube', id => 's1', props => { profile => 'square', width_mm => 30, wall_mm => 3, material => 'steel', path => [ { x => 0, y => 0 }, { x => 100, y => 0 } ] } } );
ok( $square->{'ok'}, 'a hollow square sweep computes' );
approx( $square->{'area_mm2'}, 900 - 576, 1e-9, 'the 30x30x3 square tube area' );
my $flat = subs::design_vehicle_tube_sweep( { type => 'tube', id => 'f1', props => { profile => 'flat', width_mm => 40, height_mm => 5, material => 'plastic', path => [ { x => 0, y => 0 }, { x => 0, y => 200 } ] } } );
ok( $flat->{'ok'}, 'a flat strip sweep computes' );
approx( $flat->{'area_mm2'}, 200, 1e-9, 'the 40x5 flat strip area' );
ok( !doc_op( $doc, 'add_tube', name => 'Zero', profile => 'round', diameter_mm => 25, path => [ { x => 5, y => 5 }, { x => 5, y => 5 } ] )->{'ok'}, 'a zero-length tube path is refused' );

# --- assembly tree and purchased parts ------------------------------------------
my $a1 = doc_op( $doc, 'add_assembly', name => 'Frame' );
ok( $a1->{'ok'}, 'a root assembly is added' );
my $a2 = doc_op( $doc, 'add_assembly', name => 'Drivetrain', parent => $a1->{'id'} );
ok( $a2->{'ok'}, 'a child assembly is added' );

my $motor = doc_op( $doc, 'add_part', from_library => 'hub-motor-500w', assembly => $a2->{'id'}, position => { x => 0, y => 0, z => 0 } );
ok( $motor->{'ok'}, 'a purchased motor is placed from the library' );
my $mprops = ( grep { $_->{'id'} eq $motor->{'id'} } @{ $doc->{'entities'} } )[0]{'props'};
is( $mprops->{'kind'}, 'purchased', 'the library part is a purchased part' );
ok( ref $mprops->{'envelope'} eq 'HASH' && approx( $mprops->{'mass_kg'}, 3.2, 1e-9, 'the library part copies its mass' ), 'the library part copies its envelope and mass' );
approx( $mprops->{'electrical'}{'voltage_v'}, 48, 1e-9, 'the library part copies its electrical parameters' );

my $battery_part = doc_op( $doc, 'add_part', from_library => 'battery-48v-13ah', assembly => $a1->{'id'}, position => { x => 100, y => 50, z => 0 } );
ok( $battery_part->{'ok'}, 'a purchased battery is placed from the library' );
my $made = doc_op( $doc, 'add_part', name => 'Head tube', kind => 'made', assembly => $a1->{'id'}, tube => $t1->{'id'}, position => { x => 200, y => 0, z => 0 } );
ok( $made->{'ok'}, 'a made part can reference a swept tube' );
approx( $made->{'mass_kg'}, $sw1->{'mass_kg'}, 1e-9, 'the made part derives its mass from the tube sweep' );

my $mass = doc_op( $doc, 'mass' );
ok( $mass->{'ok'}, 'the mass roll-up answers' );
my $want_mass = 3.2 + 3.8 + $sw1->{'mass_kg'};
approx( $mass->{'mass_kg'}, $want_mass, 1e-6, 'the mass roll-up sums parts and tube-derived mass' );
approx( $mass->{'cg'}{'x'}, ( 3.2 * 0 + 3.8 * 100 + $sw1->{'mass_kg'} * 200 ) / $want_mass, 1e-6, 'the centre of gravity is mass-weighted in x' );
approx( $mass->{'cg'}{'y'}, ( 3.8 * 50 ) / $want_mass, 1e-6, 'the centre of gravity is mass-weighted in y' );
is( $mass->{'count'}, 3, 'three parts roll up' );

my $tree = doc_op( $doc, 'tree' );
ok( $tree->{'ok'}, 'the assembly tree answers' );
is( $tree->{'assembly_count'}, 2, 'the tree counts two assemblies' );
is( scalar @{ $tree->{'assemblies'} }, 1, 'one root assembly' );
is( scalar @{ $tree->{'assemblies'}[0]{'assemblies'} }, 1, 'the root assembly holds the drivetrain child' );
approx( $tree->{'mass_kg'}, $want_mass, 1e-6, 'the tree rolls up the same total mass' );

# --- envelope interference and clearance fixture ---------------------------------
my $idoc = { entities => [] };
my $p1 = doc_op( $idoc, 'add_part', name => 'Box A', kind => 'made', mass_kg => 1, envelope => { x => 0, y => 0, z => 0, w => 100, h => 100, d => 100 }, position => { x => 50, y => 50, z => 50 } );
my $p2 = doc_op( $idoc, 'add_part', name => 'Box B', kind => 'made', mass_kg => 1, envelope => { x => 90, y => 95, z => 0, w => 100, h => 100, d => 100 }, position => { x => 140, y => 145, z => 50 } );
my $p3 = doc_op( $idoc, 'add_part', name => 'Box C', kind => 'made', mass_kg => 1, envelope => { x => 230, y => 235, z => 0, w => 100, h => 100, d => 100 }, position => { x => 280, y => 285, z => 50 } );
my $inter = doc_op( $idoc, 'interference', clearance_mm => 200 );
ok( $inter->{'ok'}, 'the interference check answers' );
is( $inter->{'checked'}, 3, 'it checks all three envelopes' );
is( $inter->{'interference_count'}, 1, 'it finds one overlapping pair' );
approx( $inter->{'interferences'}[0]{'overlap_mm'}, 5, 1e-9, 'the overlap depth is 5 mm' );
approx( $inter->{'interferences'}[0]{'overlap_volume_mm3'}, 5000, 1e-6, 'the overlap volume is 10 x 5 x 100 mm3' );
is( $inter->{'interferences'}[0]{'a'}, $p1->{'id'}, 'the interference names the first envelope' );
my ($ab_pair) = grep { $_->{'a'} eq $p1->{'id'} && $_->{'b'} eq $p2->{'id'} } @{ $inter->{'pairs'} };
ok( $ab_pair && $ab_pair->{'interference'}, 'the pair list carries the overlapping pair' );
my ($ac_pair) = grep { ( $_->{'a'} eq $p1->{'id'} && $_->{'b'} eq $p3->{'id'} ) || ( $_->{'a'} eq $p3->{'id'} && $_->{'b'} eq $p1->{'id'} ) } @{ $inter->{'pairs'} };
ok( $ac_pair && !$ac_pair->{'interference'}, 'the separated pair does not interfere' );
approx( $ac_pair->{'clearance_mm'}, sqrt( 130 * 130 + 135 * 135 ), 1e-6, 'the clearance is the diagonal gap between the boxes' );
ok( ( grep { $_->{'a'} eq $p1->{'id'} && $_->{'b'} eq $p3->{'id'} } @{ $inter->{'near'} } ) || ( grep { $_->{'a'} eq $p3->{'id'} && $_->{'b'} eq $p1->{'id'} } @{ $inter->{'near'} } ), 'a pair within the clearance threshold is listed near' );

# --- fasteners, drills, BOM and rules --------------------------------------------
my $f1 = doc_op( $idoc, 'add_fastener', kind => 'bolt', size => 'M6', length_mm => 30, qty => 4, part => $p1->{'id'} );
my $f2 = doc_op( $idoc, 'add_fastener', kind => 'bolt', size => 'M6', length_mm => 30, qty => 2, part => $p2->{'id'} );
my $f3 = doc_op( $idoc, 'add_fastener', kind => 'bolt', size => 'M8', length_mm => 40, qty => 2, part => $p1->{'id'} );
ok( $f1->{'ok'} && $f2->{'ok'} && $f3->{'ok'}, 'fasteners are added' );
my $d1 = doc_op( $idoc, 'add_drill', diameter_mm => 6.5, depth_mm => 0, qty => 4, through => 1, part => $p1->{'id'} );
my $d2 = doc_op( $idoc, 'add_drill', diameter_mm => 6.5, depth_mm => 0, qty => 2, through => 1, part => $p2->{'id'} );
ok( $d1->{'ok'} && $d2->{'ok'}, 'drills are added' );
my $fl = doc_op( $idoc, 'fasteners' );
ok( $fl->{'ok'}, 'the fastener list answers' );
is( $fl->{'fastener_count'}, 8, 'the fastener roll-up sums the quantities' );
is( scalar @{ $fl->{'fasteners'} }, 2, 'two distinct fastener rows after aggregation' );
my ($m6) = grep { $_->{'size'} eq 'M6' } @{ $fl->{'fasteners'} };
is( $m6->{'qty'}, 6, 'the two M6 rows aggregate to six' );
is( $fl->{'drill_count'}, 6, 'the drill roll-up sums the holes' );
is( scalar @{ $fl->{'drills'} }, 1, 'one drill row after aggregation' );
is( $fl->{'drills'}[0]{'qty'}, 6, 'the 6.5 mm through holes aggregate to six' );

my $bom = doc_op( $idoc, 'bom' );
ok( $bom->{'ok'}, 'the BOM answers' );
is( $bom->{'made_count'}, 3, 'the BOM counts three made parts' );
is( $bom->{'purchased_count'}, 0, 'the BOM counts no purchased parts here' );
approx( $bom->{'total_mass_kg'}, 3, 1e-9, 'the BOM mass sums the three 1 kg parts' );

my $rules_bad = doc_op( $idoc, 'rules' );
ok( $rules_bad->{'ok'}, 'the rules answer' );
my ($inter_rule) = grep { $_->{'id'} eq 'envelope_interference' } @{ $rules_bad->{'results'} };
is( $inter_rule->{'passed'}, 0, 'the interference rule fails on the overlapping boxes' );
is( $inter_rule->{'severity'}, 'error', 'the interference rule is an error' );
my ($fuse_rule) = grep { $_->{'id'} eq 'fuse_missing' } @{ $rules_bad->{'results'} };
is( $fuse_rule->{'passed'}, 1, 'the fuse rule passes with no electrical load' );

# clean doc: one part with mass, no overlap, battery + motor + fuse
my $cdoc = { entities => [] };
doc_op( $cdoc, 'add_part', from_library => 'battery-48v-13ah', position => { x => 0, y => 0, z => 0 } );
my $clean_motor = doc_op( $cdoc, 'add_part', from_library => 'hub-motor-500w', position => { x => 400, y => 0, z => 0 } );
doc_op( $cdoc, 'add_part', from_library => 'controller-48v-18a', position => { x => 600, y => 0, z => 0 } );
my $clean_rules = doc_op( $cdoc, 'rules' );
is( $clean_rules->{'counts'}{'failed'}, 0, 'a clean battery/motor/controller assembly passes every rule' );

# voltage mismatch: a 36 V motor against the 48 V battery bus
my $vdoc = { entities => [] };
doc_op( $vdoc, 'add_part', from_library => 'battery-48v-13ah', position => { x => 0, y => 0, z => 0 } );
doc_op( $vdoc, 'add_part', from_library => 'hub-motor-500w', location => { x => 400 }, position => { x => 400, y => 0, z => 0 }, electrical => { voltage_v => 36 } );
doc_op( $vdoc, 'add_part', from_library => 'controller-48v-18a', position => { x => 600, y => 0, z => 0 } );
my $vrules = doc_op( $vdoc, 'rules' );
my ($vrule) = grep { $_->{'id'} eq 'battery_voltage_mismatch' } @{ $vrules->{'results'} };
is( $vrule->{'passed'}, 0, 'a 36 V motor fails the battery voltage rule against a 48 V bus' );
like( $vrule->{'message'}, qr/36 V.*48 V/, 'the voltage rule names both voltages' );

# tube with no mass (unknown material) and zero-length tube entity flagged
my $zdoc = { entities => [ { type => 'tube', id => 'tz', props => { profile => 'round', diameter_mm => 25, material => 'unobtainium', path => [ { x => 0, y => 0 }, { x => 10, y => 0 } ] } }, { type => 'tube', id => 't0', props => { profile => 'round', diameter_mm => 25, path => [ { x => 0, y => 0 }, { x => 0, y => 0 } ] } } ] };
doc_op( $zdoc, 'add_part', name => 'Mystery', kind => 'made', tube => 'tz', position => { x => 0, y => 0, z => 0 } );
my $zrules = doc_op( $zdoc, 'rules' );
my ($zrule) = grep { $_->{'id'} eq 'tube_zero_length' } @{ $zrules->{'results'} };
is( $zrule->{'passed'}, 0, 'the zero-length tube fails its rule' );
my ($mrule) = grep { $_->{'id'} eq 'part_mass_missing' } @{ $zrules->{'results'} };
is( $mrule->{'passed'}, 0, 'a part with an unknown material and no mass fails the mass rule' );

# --- the Tier-1 route_motion primitive and the analyses -------------------------
my $reg = subs::design_analysis_registry();
ok( $reg->{'primitives'}{'route_motion'}, 'the analysis registry exposes route_motion' );
is( scalar @{ $reg->{'order'} }, 10, 'the registry lists ten primitives' );

my $rdoc = { entities => [] };
doc_op( $rdoc, 'add_part', name => 'Load', kind => 'made', mass_kg => 100, position => { x => 0, y => 0, z => 0 } );
my $rec = subs::design_analysis_record( $rdoc, 'ride', 'route_motion', {
	route => '1000, 0; 500, 5', system_mass => '100 kg', motor_power => '250 W',
	efficiency => '80 %', rolling_coefficient => '0.012', battery_energy => '20 Wh',
} );
ok( $rec->{'ok'}, 'route_motion records a result' );
my $ro = $rec->{'record'}{'outputs'};
my $vflat = 250 * 0.8 / ( 100 * 9.80665 * 0.012 );
my $vhill = 250 * 0.8 / ( 100 * 9.80665 * ( 0.012 + 0.05 ) );
my $tgold = 1000 / $vflat + 500 / $vhill;
my $jgold = 250 * $tgold;
approx( $ro->{'distance_m'}, 1500, 1e-3, 'the route distance is 1500 m' );
approx( $ro->{'climb_m'}, 25, 1e-3, 'the route climb is 25 m' );
approx( $ro->{'time_s'}, $tgold, 1e-2, 'the golden Tier-1 route time' );
approx( $ro->{'energy_wh'}, $jgold / 3600, 1e-2, 'the golden Tier-1 route energy' );
approx( $ro->{'avg_speed_kmh'}, ( 1500 / $tgold ) * 3.6, 1e-2, 'the golden Tier-1 average speed' );
approx( $ro->{'max_speed_kmh'}, $vflat * 3.6, 1e-2, 'the flat segment speed is the maximum' );
approx( $ro->{'range_km'}, ( 20 / ( $jgold / 3600 ) ) * 1.5, 1e-2, 'the range scales the 20 Wh battery' );
approx( $ro->{'segment_count'}, 2, 1e-9, 'two route segments' );

my $badrec = subs::design_analysis_record( $rdoc, 'b', 'route_motion', { route => 'nope', system_mass => '100 kg', motor_power => '250 W' } );
ok( !$badrec->{'ok'}, 'a malformed route is refused' );
my $speedrec = subs::design_analysis_record( $rdoc, 'lim', 'route_motion', { route => '1000, 0', system_mass => '100 kg', motor_power => '250 W', efficiency => '80 %', speed_limit_kmh => '20 km/h' } );
ok( $speedrec->{'ok'}, 'a speed-limited route runs' );
approx( $speedrec->{'record'}{'outputs'}{'max_speed_kmh'}, 20, 1e-3, 'the speed limit caps the segment speed' );

# assembly analyses through the dispatcher
my $adoc = { entities => [] };
doc_op( $adoc, 'add_part', name => 'Frame', kind => 'made', mass_kg => 2, position => { x => 0, y => 0, z => 0 } );
doc_op( $adoc, 'add_part', name => 'Battery', kind => 'made', mass_kg => 3, position => { x => 100, y => 50, z => 0 } );
my $an = doc_op( $adoc, 'analyses', route => '1000, 0; 500, 5', motor_power => 250, efficiency => 80, voltage => 48, current => 15, duration => 1, wire_length => 2, wire_area => 1.5, thermal_power => 10, thermal_resistance => 1.5, ambient => 25 );
ok( $an->{'ok'}, 'the analyses op answers' );
my @okrecs = grep { $_->{'ok'} } @{ $an->{'records'} };
is( scalar @okrecs, 5, 'mass, route, power, wire and thermal all record' );
my $mo = $an->{'outputs'}{'vehicle_mass'}{'outputs'};
approx( $mo->{'mass'}, 5, 1e-6, 'the mass_cg primitive sees 5 kg' );
approx( $mo->{'cg_x'}, 60, 1e-6, 'the mass_cg primitive sees cg x 60 mm' );
approx( $mo->{'cg_y'}, 30, 1e-6, 'the mass_cg primitive sees cg y 30 mm' );
approx( $an->{'outputs'}{'vehicle_power'}{'outputs'}{'power'}, 720, 1e-6, 'dc_power sees 48 V x 15 A = 720 W' );
approx( $an->{'outputs'}{'vehicle_wire'}{'outputs'}{'drop_percent'}, ( 15 * 1.72e-8 * 4 / 1.5e-6 ) / 48 / 0.01, 1e-6, 'dc_circuit sees the 2 m 1.5 mm2 wire drop' );
approx( $an->{'outputs'}{'vehicle_thermal'}{'outputs'}{'temperature_rise'}, 15, 1e-6, 'lumped_thermal sees 10 W x 1.5 K/W = 15 K' );
ok( ref $adoc->{'derived'}{'vehicle_mass'} eq 'HASH', 'the derived values land on the document' );
ok( ref $adoc->{'derived'}{'vehicle_route'} eq 'HASH', 'the route analysis lands on the document' );

# --- packet, handle, round trip and pins -----------------------------------------
my $packet = doc_op( $adoc, 'packet' );
ok( $packet->{'ok'}, 'the assembly packet builds' );
my %pkt = map { $_->{'name'} => $_ } @{ $packet->{'files'} };
is( scalar @{ $packet->{'files'} }, 3, 'the packet carries the assembly sheet, BOM CSV and engineering summary' );
ok( $pkt{'vehicle_assembly.pdf'}, 'the assembly sheet file name' );
like( decode_base64( $pkt{'vehicle_assembly.pdf'}{'data'} // '' ), qr/\A%PDF/, 'the assembly sheet decodes to a PDF' );
ok( $packet->{'pdf_bytes'} > 100 && $packet->{'pages'} >= 1, 'the packet reports bytes and pages' );
is( length( $packet->{'pdf_sha256'} ), 64, 'the packet carries a sha256' );
approx( $packet->{'mass'}{'mass_kg'}, 5, 1e-6, 'the packet carries the mass roll-up' );

my $h = subs::design_vehicle_handle( { op => 'schema' } );
ok( $h->{'ok'} && ref $h->{'schema'} eq 'HASH', 'handle schema answers the declaration' );
my $hl = subs::design_vehicle_handle( { op => 'library' } );
ok( $hl->{'ok'} && scalar @{ $hl->{'library'} } >= 12, 'handle library answers the starter library' );
ok( !subs::design_vehicle_handle( { op => 'bogus' } )->{'ok'}, 'an unknown vehicle op is refused' );
my $del = doc_op( $adoc, 'delete', id => 'p2' );
ok( $del->{'ok'}, 'a part can be deleted' );
ok( !doc_op( $adoc, 'delete', id => 'nope' )->{'ok'}, 'deleting an unknown id is refused' );

my $doc2 = doc_op( { entities => [] }, 'add_tube', name => 'T', profile => 'round', diameter_mm => 25, material => 'steel', path => [ { x => 0, y => 0 }, { x => 100, y => 0 } ] );
my $norm = subs::design_vehicle_normalise($doc2);
my $rt = subs::design_vehicle_normalise( decode_json( encode_json($norm) ) );
is_deeply( $rt, $norm, 'the vehicle document survives a JSON round trip' );

# route, controller, Loader, JS, help, docs and engine crate pins
my $routes = read_file("$root/lib/JawnOS/Routes/manager_design.pm");
my $controller = read_file("$root/lib/JawnOS/Controller/manager_design.pm");
my $loader = read_file("$root/lib/JawnOS/Domain/Loader.pm");
my $pack_js = read_file("$root/public/js/manager/design/packs/vehicle.js");
my $design_js = read_file("$root/public/js/manager/design.js");
my $help = read_file("$root/perl/help/topics_apps.pl");
my $roadmap = read_file("$root/docs/design-roadmap.md");
my $workspace = read_file("$root/engine/Cargo.toml");
my $crate_toml = read_file("$root/engine/crates/jawn-geom/Cargo.toml");
my $crate_lib = read_file("$root/engine/crates/jawn-geom/src/lib.rs");

like( $routes, qr/\[44904, 'post', '\/manager\/design\/vehicle', 'action_44904'\]/, 'the vehicle route is registered' );
like( $controller, qr/\bsub\s+action_44904\b/, 'the controller defines action_44904' );
like( $controller, qr/&subs::design_vehicle_handle\(\$req\)/, 'the vehicle route calls the vehicle dispatcher directly' );
unlike( $controller, qr/vehicle_unavailable/, 'no dynamic vehicle_unavailable guard remains' );
like( $loader, qr/JawnOS::Domain::Design::Pack::Vehicle' for qw\([^)]*design_vehicle_tube_sweep[^)]*design_vehicle_analyses[^)]*design_vehicle_handle/s, 'the Loader maps the vehicle subs' );
like( $pack_js, qr/registerDesignPack\('vehicle', \{/, 'the vehicle pack registers in jawnosDesignPacks' );
like( $pack_js, qr/url: '\/manager\/design\/vehicle'/, 'the pack posts to the vehicle route' );
like( $pack_js, qr/op: 'add_tube'/, 'the pack adds tubes' );
like( $pack_js, qr/op: 'add_part'/, 'the pack adds parts' );
like( $pack_js, qr/op: 'analyses'/, 'the pack runs the analyses' );
like( $pack_js, qr/op: 'rules'/, 'the pack runs the rules' );
like( $pack_js, qr/drawSketch: function \(ctx, doc\) \{ designVehicleDraw\(ctx, doc\); \}/, 'the pack draws envelopes on the sketch canvas' );
like( $design_js, qr/packs\/vehicle\.js/, 'the design.js manifest names the vehicle pack' );
my ($topic) = $help =~ /(\$topic\{'design'\} = \{.*?\n\t\};\n)/s;
ok( defined $topic, 'the Design help topic exists' );
like( $topic // '', qr/With the Vehicle pack chosen/, 'the Design help topic explains the Vehicle pack' );
like( $topic // '', qr/Tier-1 motion over a route and grade profile/, 'the help names the Tier-1 route motion' );
like( $roadmap, qr/Slice 15[^\n]*\n(?:.|\n){0,1200}?Status:/, 'the design roadmap records slice 15 status' );
like( $workspace, qr/"crates\/jawn-geom"/, 'jawn-geom is a Cargo workspace member' );
like( $crate_toml, qr/^name = "jawn-geom"$/m, 'the crate manifest names jawn-geom' );
like( $crate_lib, qr/pub fn sweep\(/, 'jawn-geom exposes the profile sweep' );
like( $crate_lib, qr/pub fn envelope_pair\(/, 'jawn-geom exposes envelope clearance and interference' );
like( $crate_lib, qr/pub fn mass_cg\(/, 'jawn-geom exposes mass and centre of gravity' );
like( $crate_lib, qr/pub fn route_motion\(/, 'jawn-geom exposes the Tier-1 route motion ODE' );

done_testing();
