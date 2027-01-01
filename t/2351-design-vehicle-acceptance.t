#!/usr/bin/env perl
# tests-for: lib/JawnOS/Domain/Design/Pack/Vehicle.pm public/js/manager/design/packs/vehicle.js lib/JawnOS/Controller/manager_design.pm lib/JawnOS/Domain/Loader.pm perl/help/topics_apps.pl docs/design-roadmap.md t/2349-design-vehicle.t
# covers:    Design slice 16 (workshop-class acceptance): the e-bike, speaker
#            cabinet and shelf acceptance fixtures computed from the general
#            Vehicle pack entities and kernel primitives (mass/CG, Tier-1
#            route motion, DC power/wire, lumped thermal, acoustic Helmholtz
#            tuning, beam deflection), the cut-sheet DXF/SVG export and
#            parse-back, the BOM CSV and part STL, the engineering summary and
#            packet, the advisory e-bike class limit rules and the
#            Loader/JS/help/roadmap pins.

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

sub accept_doc {
	my ($name) = @_;
	my $raw = subs::design_vehicle_acceptance_doc($name);
	return undef unless ref $raw eq 'HASH';
	my $doc = subs::design_vehicle_normalise($raw);
	$doc->{'params'} = $raw->{'params'} if ref $raw->{'params'} eq 'HASH';
	$doc->{'name'} = $raw->{'name'} if defined $raw->{'name'};
	return $doc;
}

sub rule_named {
	my ( $rules, $id ) = @_;
	my ($r) = grep { $_->{'id'} eq $id } @{ $rules->{'results'} || [] };
	return $r;
}

my $G = 9.80665;

# --- fixtures exist and the pack declaration names them -------------------------
my $fixtures = subs::design_vehicle_acceptance_fixtures();
ok( ref $fixtures eq 'HASH', 'the acceptance fixtures answer' );
is_deeply( [ sort keys %{$fixtures} ], [qw(ebike shelf speaker_cabinet)], 'the three acceptance fixtures are named' );
my $acc = subs::design_vehicle_handle( { op => 'acceptance' } );
ok( $acc->{'ok'} && ref $acc->{'fixtures'} eq 'HASH', 'handle acceptance answers the fixtures' );
my $acc_doc = subs::design_vehicle_handle( { op => 'acceptance_doc', name => 'ebike' } );
ok( ref $acc_doc eq 'HASH' && $acc_doc->{'name'} eq 'Workshop e-bike', 'handle acceptance_doc answers one fixture' );
ok( !subs::design_vehicle_handle( { op => 'acceptance_doc', name => 'nope' } )->{'ok'}, 'an unknown fixture name is refused' );

my $schema = subs::design_vehicle_schema();
ok( $schema->{'entity_schema'}{'panel'}, 'the schema names the panel cut-sheet entity' );
is( scalar @{ $schema->{'rules'} }, 8, 'the pack declares eight advisory rules' );
ok( ( grep { $_->{'id'} eq 'ebike_power_limit' } @{ $schema->{'rules'} } ), 'the schema names the e-bike power limit rule' );
ok( ( grep { $_->{'id'} eq 'ebike_speed_limit' } @{ $schema->{'rules'} } ), 'the schema names the e-bike speed limit rule' );
ok( ( grep { $_->{'id'} eq 'fuse_undersized' } @{ $schema->{'rules'} } ), 'the schema names the fuse undersized rule' );

# --- e-bike workshop acceptance -------------------------------------------------
my $ebike = accept_doc('ebike');
ok( $ebike && ref $ebike->{'entities'} eq 'ARRAY', 'the e-bike fixture normalises' );
my $emass = doc_op( $ebike, 'mass' );
ok( $emass->{'ok'}, 'the e-bike mass roll-up answers' );
approx( $emass->{'mass_kg'}, 20.65, 1e-6, 'e-bike golden total mass is 20.65 kg' );
approx( $emass->{'cg'}{'x'}, 470 / 20.65, 1e-6, 'e-bike golden cg x is 22.760 mm' );
approx( $emass->{'cg'}{'y'}, -85 / 20.65, 1e-6, 'e-bike golden cg y is -4.116 mm' );
approx( $emass->{'cg'}{'z'}, 0, 1e-9, 'e-bike golden cg z is 0' );
is( $emass->{'count'}, 6, 'the e-bike has six parts' );
my $einter = doc_op( $ebike, 'interference', clearance_mm => 5 );
is( $einter->{'interference_count'}, 0, 'the e-bike envelopes do not interfere' );
ok( $einter->{'min_clearance_mm'} >= 5 - 1e-9, 'the e-bike closest envelopes keep at least 5 mm' );

my $ean = doc_op( $ebike, 'analyses', %{ $ebike->{'params'} } );
ok( $ean->{'ok'}, 'the e-bike analyses answer' );
my @eok = grep { $_->{'ok'} } @{ $ean->{'records'} };
is( scalar @eok, 5, 'the e-bike records mass, route, power, wire and thermal' );
my $em = $ean->{'outputs'}{'vehicle_mass'}{'outputs'};
approx( $em->{'mass'}, 20.65, 1e-6, 'mass_cg sees the e-bike 20.65 kg' );
approx( $em->{'cg_x'}, 470 / 20.65, 1e-6, 'mass_cg sees the e-bike cg x' );
approx( $em->{'cg_y'}, -85 / 20.65, 1e-6, 'mass_cg sees the e-bike cg y' );

my $f0flat = 100 * $G * 0.012;
my $limit_ms = 32 / 3.6;
my $vflat = 500 * 0.8 / $f0flat;
my $v1 = $limit_ms < $vflat ? $limit_ms : $vflat;
my $f0hill = 100 * $G * ( 0.012 + 0.05 );
my $v2 = 500 * 0.8 / $f0hill;
my $tt = 5000 / $v1 + 1000 / $v2;
my $ej = $f0flat * 5000 / 0.8 + $f0hill * 1000 / 0.8;
my $ewh = $ej / 3600;
my $ero = $ean->{'outputs'}{'vehicle_route'}{'outputs'};
approx( $ero->{'distance_m'}, 6000, 1e-3, 'e-bike route distance is 6000 m' );
approx( $ero->{'climb_m'}, 50, 1e-3, 'e-bike route climbs 50 m' );
approx( $ero->{'time_s'}, $tt, 1e-2, 'e-bike Tier-1 route time golden' );
approx( $ero->{'energy_wh'}, $ewh, 1e-2, 'e-bike Tier-1 route energy golden' );
approx( $ero->{'avg_speed_kmh'}, 6000 / $tt * 3.6, 1e-2, 'e-bike Tier-1 average speed golden' );
approx( $ero->{'max_speed_kmh'}, 32, 1e-3, 'e-bike top assisted speed is capped at 32 km/h' );
approx( $ero->{'range_km'}, 624 / $ewh * 6, 1e-2, 'e-bike range on the 624 Wh battery golden' );
approx( $ero->{'segment_count'}, 2, 1e-9, 'the e-bike route has two segments' );

my $ep = $ean->{'outputs'}{'vehicle_power'}{'outputs'};
approx( $ep->{'power'}, 720, 1e-6, 'e-bike current draw is 48 V x 15 A = 720 W' );
approx( $ep->{'energy_wh'}, 720, 1e-6, 'e-bike one hour of draw is 720 Wh' );
approx( $ep->{'charge_ah'}, 15, 1e-6, 'e-bike one hour draws 15 Ah' );

my $ewire = $ean->{'outputs'}{'vehicle_wire'}{'outputs'};
my $rw = 1.72e-8 * ( 2 * 1.5 ) / 1.5e-6;
approx( $ewire->{'resistance'}, $rw, 1e-9, 'e-bike wire round-trip resistance golden' );
approx( $ewire->{'voltage_drop'}, 15 * $rw, 1e-6, 'e-bike wire voltage drop golden' );
approx( $ewire->{'drop_percent'}, ( 15 * $rw ) / 48 / 0.01, 1e-4, 'e-bike wire drop percentage golden' );
approx( $ewire->{'required_area'}, ( 1.72e-8 * 3 * 15 / ( 48 * 0.03 ) ) / 1e-6, 1e-4, 'e-bike required wire area golden' );

my $eth = $ean->{'outputs'}{'vehicle_thermal'}{'outputs'};
approx( $eth->{'temperature_rise'}, 27, 1e-6, 'e-bike controller thermal rise is 18 W x 1.5 K/W = 27 K' );
approx( $eth->{'surface_temp'}, 52, 1e-6, 'e-bike controller surface temperature is 52 degC' );

my $erules = doc_op( $ebike, 'rules' );
ok( $erules->{'ok'}, 'the e-bike rules answer' );
is( $erules->{'counts'}{'total'}, 8, 'eight advisory rules run' );
is( $erules->{'counts'}{'failed'}, 0, 'the e-bike passes every advisory rule' );
is( rule_named( $erules, 'ebike_power_limit' )->{'passed'}, 1, 'the e-bike 500 W motor passes the power limit' );
is( rule_named( $erules, 'ebike_speed_limit' )->{'passed'}, 1, 'the e-bike 32 km/h route passes the speed limit' );
is( rule_named( $erules, 'fuse_undersized' )->{'passed'}, 1, 'the e-bike 20 A fuse carries the 18 A circuit' );

# --- advisory e-bike class limit failures ---------------------------------------
my $overpower = decode_json( encode_json( $ebike ) );
for my $e ( @{ $overpower->{'entities'} } ) {
	$e->{'props'}{'electrical'}{'power_w'} = 750 if $e->{'type'} eq 'part' && $e->{'id'} eq 'p3';
}
my $oprules = doc_op( $overpower, 'rules' );
my $op_rule = rule_named( $oprules, 'ebike_power_limit' );
is( $op_rule->{'passed'}, 0, 'a 750 W motor fails the e-bike power limit rule' );
like( $op_rule->{'message'}, qr/750 W.*500 W/, 'the power rule names the 750 W motor and the 500 W limit' );

my $fast = decode_json( encode_json( $ebike ) );
doc_op( $fast, 'analyses', ( %{ $fast->{'params'} }, speed_limit_kmh => 40 ) );
my $farules = doc_op( $fast, 'rules' );
my $fa_rule = rule_named( $farules, 'ebike_speed_limit' );
is( $fa_rule->{'passed'}, 0, 'a 40 km/h route fails the e-bike speed limit rule' );
like( $fa_rule->{'message'}, qr/40\.0 km\/h.*32 km\/h/, 'the speed rule names the 40 km/h speed and the 32 km/h limit' );

my $badfuse = decode_json( encode_json( $ebike ) );
for my $e ( @{ $badfuse->{'entities'} } ) {
	$e->{'props'}{'electrical'}{'current_a'} = 25 if $e->{'type'} eq 'part' && $e->{'id'} eq 'p4';
}
my $bfrules = doc_op( $badfuse, 'rules' );
my $bf_rule = rule_named( $bfrules, 'fuse_undersized' );
is( $bf_rule->{'passed'}, 0, 'a 25 A circuit on a 20 A fuse fails the fuse rule' );
like( $bf_rule->{'message'}, qr/25\.0 A.*20\.0 A fuse/, 'the fuse rule names the current and the fuse' );

# --- cut sheet, SVG and parse-back on the e-bike tray ----------------------------
my $cs = doc_op( $ebike, 'cut_sheet' );
ok( $cs->{'ok'}, 'the e-bike cut sheet builds' );
is( $cs->{'panel_count'}, 1, 'the e-bike battery tray is one panel' );
is( $cs->{'hole_count'}, 4, 'the tray carries four holes' );
approx( $cs->{'sheet_width_mm'}, 200, 1e-6, 'the single panel sheet width is 200 mm' );
like( $cs->{'dxf'}, qr/^0\nSECTION\n2\nENTITIES\n/m, 'the DXF starts an ENTITIES section' );
like( $cs->{'dxf'}, qr/^0\nLINE\n8\nPANEL_pn1\n/m, 'the DXF draws the panel on its PANEL layer' );
is( scalar( () = $cs->{'dxf'} =~ /^CIRCLE$/mg ), 4, 'the DXF carries four CIRCLE entities' );
my $parsed = doc_op( $ebike, 'cut_sheet_parse', dxf => $cs->{'dxf'} );
ok( $parsed->{'ok'}, 'the cut sheet DXF parses back' );
is( $parsed->{'panel_count'}, 1, 'parse-back finds one panel' );
is( $parsed->{'line_count'}, 4, 'parse-back finds the four outline lines' );
is( $parsed->{'circle_count'}, 4, 'parse-back finds the four holes' );
my $ppn = $parsed->{'panels'}[0];
is( $ppn->{'id'}, 'pn1', 'parse-back keeps the panel id' );
approx( $ppn->{'width_mm'}, 200, 1e-6, 'parse-back recovers the 200 mm width' );
approx( $ppn->{'height_mm'}, 120, 1e-6, 'parse-back recovers the 120 mm height' );
is( $ppn->{'hole_count'}, 4, 'parse-back recovers four holes' );
approx( $ppn->{'holes'}[0]{'x'}, 20, 1e-6, 'parse-back recovers the first hole x' );
approx( $ppn->{'holes'}[0]{'y'}, 20, 1e-6, 'parse-back recovers the first hole y' );
approx( $ppn->{'holes'}[0]{'diameter_mm'}, 5.5, 1e-6, 'parse-back recovers the 5.5 mm hole diameter' );
my $esvg = doc_op( $ebike, 'cut_sheet_svg' );
ok( $esvg->{'ok'}, 'the e-bike cut sheet SVG builds' );
like( $esvg->{'svg'}, qr/\A<\?xml/, 'the SVG starts with the XML declaration' );
like( $esvg->{'svg'}, qr/<rect data-panel="pn1" x="0" y="0" width="200" height="120"/, 'the SVG draws the tray rectangle' );
is( scalar( () = $esvg->{'svg'} =~ /<circle data-panel="pn1"/g ), 4, 'the SVG draws the four tray holes' );
my $baddxf = subs::design_vehicle_cut_sheet_parse("0\nSECTION\n0\nENDSEC\n0\nEOF\n");
ok( !$baddxf->{'ok'}, 'a DXF with no panel entities is refused' );

# --- BOM CSV, part STL, engineering summary and packet ---------------------------
my $bcsv = doc_op( $ebike, 'bom_csv' );
ok( $bcsv->{'ok'}, 'the e-bike BOM CSV builds' );
like( $bcsv->{'csv'}, qr/\Aid,name,kind,mass_kg,material,library_ref\n/, 'the BOM CSV header' );
is( $bcsv->{'rows'}, 6, 'the BOM CSV has six part rows' );
like( $bcsv->{'csv'}, qr/^p1,Frame,made,10\.000,aluminium,$/m, 'the BOM CSV carries the made frame row' );
like( $bcsv->{'csv'}, qr/^p2,Battery,purchased,3\.800,,battery-48v-13ah$/m, 'the BOM CSV carries the purchased battery row' );
approx( $bcsv->{'made_mass_kg'}, 10, 1e-6, 'the BOM made mass is the 10 kg frame' );
approx( $bcsv->{'purchased_mass_kg'}, 10.65, 1e-6, 'the BOM purchased mass is 10.65 kg' );

my $stl = doc_op( $ebike, 'part_stl', id => 'p1' );
ok( $stl->{'ok'}, 'the frame part STL builds' );
like( $stl->{'stl'}, qr/\Asolid /, 'the STL starts with a solid declaration' );
like( $stl->{'stl'}, qr/endsolid /, 'the STL ends with endsolid' );
is( scalar( () = $stl->{'stl'} =~ /^facet normal /mg ), 12, 'the box STL has twelve facets' );
is( $stl->{'facets'}, 12, 'the STL reports twelve facets' );
ok( !doc_op( $ebike, 'part_stl', id => 'nope' )->{'ok'}, 'a part STL for an unknown part is refused' );

my $sum = doc_op( $ebike, 'summary' );
ok( $sum->{'ok'}, 'the e-bike engineering summary builds' );
like( $sum->{'text'}, qr/Engineering summary/, 'the summary names itself' );
like( $sum->{'text'}, qr/Assembly mass 20\.650 kg/, 'the summary carries the golden mass' );
like( $sum->{'text'}, qr/vehicle_route \(route_motion\)/, 'the summary lists the recorded route analysis' );
like( $sum->{'text'}, qr/ebike_power_limit \[warning\] pass/, 'the summary lists the advisory rules' );

my $epkt = doc_op( $ebike, 'packet' );
ok( $epkt->{'ok'}, 'the e-bike packet builds' );
my %efiles = map { $_->{'name'} => $_ } @{ $epkt->{'files'} };
ok( $efiles{'vehicle_assembly.pdf'}, 'the packet carries the assembly sheet PDF' );
like( decode_base64( $efiles{'vehicle_assembly.pdf'}{'data'} // '' ), qr/\A%PDF/, 'the assembly sheet decodes to a PDF' );
ok( $efiles{'cut_sheet.dxf'}, 'the packet carries the cut-sheet DXF' );
like( $efiles{'cut_sheet.dxf'}{'data'}, qr/ENTITIES/, 'the packet cut sheet is a DXF with entities' );
ok( $efiles{'cut_sheet.pdf'}, 'the packet carries the cut-sheet PDF' );
ok( $efiles{'vehicle_bom.csv'}, 'the packet carries the BOM CSV' );
like( $efiles{'vehicle_bom.csv'}{'data'}, qr/\Aid,name,kind,mass_kg/, 'the packet BOM CSV has its header' );
ok( $efiles{'engineering_summary.pdf'}, 'the packet carries the engineering summary PDF' );
ok( $efiles{'part_p1.stl'}, 'the packet carries the frame part STL' );
is( $epkt->{'cut_sheet'}{'panel_count'}, 1, 'the packet reports the one cut-sheet panel' );
like( $epkt->{'summary'}, qr/Engineering summary/, 'the packet carries the summary text' );
approx( $epkt->{'mass'}{'mass_kg'}, 20.65, 1e-6, 'the packet carries the e-bike mass' );
ok( scalar @{ $epkt->{'assumptions'} } >= 4, 'the packet carries its assumptions' );

# --- speaker cabinet acceptance --------------------------------------------------
my $cab = accept_doc('speaker_cabinet');
ok( $cab, 'the speaker cabinet fixture normalises' );
my $cmass = doc_op( $cab, 'mass' );
approx( $cmass->{'mass_kg'}, 1.956, 1e-6, 'speaker cabinet golden mass is 0.756 kg wood box + 1.2 kg driver' );
approx( $cmass->{'cg'}{'x'}, 150, 1e-6, 'speaker cabinet cg x is 150 mm' );
approx( $cmass->{'cg'}{'y'}, 100, 1e-6, 'speaker cabinet cg y is 100 mm' );
my $canalysis = subs::design_analysis_record( $cab, 'cab_tuning', 'acoustic', {
	cabinet_volume => '12 L', port_area => '50 cm2', port_length => '6 cm',
} );
ok( $canalysis->{'ok'}, 'the cabinet acoustic analysis records' );
my $A = 50e-4;
my $V = 12e-3;
my $Lp = 6e-2;
my $rr = sqrt( $A / 3.141592653589793 );
my $leff = $Lp + 1.7 * $rr;
my $ftune = ( 343 / ( 2 * 3.141592653589793 ) ) * sqrt( $A / ( $V * $leff ) );
my $co = $canalysis->{'record'}{'outputs'};
approx( $co->{'tuning_hz'}, $ftune, 1e-2, 'speaker cabinet Helmholtz tuning golden' );
approx( $co->{'port_radius'}, $rr * 1000, 1e-2, 'speaker cabinet port radius golden' );
approx( $co->{'effective_length'}, $leff * 1000, 1e-2, 'speaker cabinet effective port length golden' );
my $crules = doc_op( $cab, 'rules' );
is( $crules->{'counts'}{'failed'}, 0, 'the speaker cabinet passes every rule' );
my $ccs = doc_op( $cab, 'cut_sheet' );
is( $ccs->{'panel_count'}, 2, 'the cabinet has two cut-sheet panels' );
is( $ccs->{'hole_count'}, 1, 'the cabinet front baffle has one driver hole' );
approx( $ccs->{'sheet_width_mm'}, 610, 1e-6, 'two 300 mm panels with a 10 mm gap make a 610 mm sheet' );
approx( $ccs->{'sheet_height_mm'}, 200, 1e-6, 'the cabinet sheet height is 200 mm' );
my $cparsed = subs::design_vehicle_cut_sheet_parse( $ccs->{'dxf'} );
ok( $cparsed->{'ok'}, 'the cabinet cut sheet DXF parses back' );
is( $cparsed->{'panel_count'}, 2, 'cabinet parse-back finds two panels' );
my ($cp1) = grep { $_->{'id'} eq 'pn1' } @{ $cparsed->{'panels'} };
my ($cp2) = grep { $_->{'id'} eq 'pn2' } @{ $cparsed->{'panels'} };
approx( $cp1->{'width_mm'}, 300, 1e-6, 'cabinet pn1 width parse-back' );
approx( $cp1->{'height_mm'}, 200, 1e-6, 'cabinet pn1 height parse-back' );
is( $cp1->{'hole_count'}, 1, 'cabinet pn1 has one hole' );
approx( $cp1->{'holes'}[0]{'diameter_mm'}, 90, 1e-6, 'cabinet pn1 driver hole diameter parse-back' );
approx( $cp2->{'x_min'}, 310, 1e-6, 'cabinet pn2 starts 310 mm along the sheet' );
is( $cp2->{'hole_count'}, 0, 'cabinet pn2 has no holes' );
my $cpkt = doc_op( $cab, 'packet' );
ok( $cpkt->{'ok'} && $cpkt->{'cut_sheet'}{'panel_count'} == 2, 'the cabinet packet carries its cut sheet' );
my %cfiles = map { $_->{'name'} => 1 } @{ $cpkt->{'files'} };
ok( $cfiles{'cut_sheet.dxf'} && $cfiles{'cut_sheet.pdf'} && $cfiles{'vehicle_bom.csv'} && $cfiles{'engineering_summary.pdf'}, 'the cabinet packet carries its files' );

# --- shelf acceptance ------------------------------------------------------------
my $shelf = accept_doc('shelf');
ok( $shelf, 'the shelf fixture normalises' );
my $smass = doc_op( $shelf, 'mass' );
approx( $smass->{'mass_kg'}, 2.92, 1e-6, 'shelf golden mass is 2.52 kg board + 2 x 0.2 kg brackets' );
approx( $smass->{'cg'}{'x'}, 400, 1e-6, 'shelf cg x is 400 mm' );
approx( $smass->{'cg'}{'y'}, 125, 1e-6, 'shelf cg y is 125 mm' );
my $sanalysis = subs::design_analysis_record( $shelf, 'shelf_beam', 'beam_deflection', {
	load => '200 N', span => '0.8 m', youngs_modulus => '10 GPa', second_moment => '1e6 mm4', support => 'simply',
} );
ok( $sanalysis->{'ok'}, 'the shelf beam analysis records' );
my $so = $sanalysis->{'record'}{'outputs'};
my $defl_mm = 200 * ( 0.8 ** 3 ) / ( 48 * 10e9 * 1e-6 ) * 1000;
approx( $so->{'deflection'}, $defl_mm, 1e-4, 'shelf golden simply-supported deflection is 0.213 mm' );
approx( $so->{'allowable_deflection'}, 0.8 * 1000 / 240, 1e-4, 'shelf allowable deflection is span/240' );
approx( $so->{'max_moment'}, 40, 1e-6, 'shelf maximum moment golden' );
my $srules = doc_op( $shelf, 'rules' );
is( $srules->{'counts'}{'failed'}, 0, 'the shelf passes every rule' );
my $scs = doc_op( $shelf, 'cut_sheet' );
is( $scs->{'panel_count'}, 1, 'the shelf has one cut-sheet panel' );
is( $scs->{'hole_count'}, 4, 'the shelf board carries four mounting holes' );
approx( $scs->{'sheet_width_mm'}, 800, 1e-6, 'the shelf cut sheet is 800 mm wide' );
approx( $scs->{'sheet_height_mm'}, 250, 1e-6, 'the shelf cut sheet is 250 mm high' );
my $sparsed = subs::design_vehicle_cut_sheet_parse( $scs->{'dxf'} );
ok( $sparsed->{'ok'}, 'the shelf cut sheet DXF parses back' );
my $spn = $sparsed->{'panels'}[0];
approx( $spn->{'width_mm'}, 800, 1e-6, 'shelf panel width parse-back' );
approx( $spn->{'height_mm'}, 250, 1e-6, 'shelf panel height parse-back' );
is( $spn->{'hole_count'}, 4, 'shelf panel hole count parse-back' );
approx( $spn->{'holes'}[1]{'x'}, 780, 1e-6, 'shelf second mounting hole x parse-back' );
approx( $spn->{'holes'}[1]{'y'}, 20, 1e-6, 'shelf second mounting hole y parse-back' );
approx( $spn->{'holes'}[1]{'diameter_mm'}, 5, 1e-6, 'shelf mounting hole diameter parse-back' );
my $spkt = doc_op( $shelf, 'packet' );
ok( $spkt->{'ok'} && $spkt->{'cut_sheet'}{'panel_count'} == 1, 'the shelf packet carries its cut sheet' );

# --- pins ------------------------------------------------------------------------
my $schema_rules = scalar @{ $schema->{'rules'} };
my $controller = read_file("$root/lib/JawnOS/Controller/manager_design.pm");
my $loader = read_file("$root/lib/JawnOS/Domain/Loader.pm");
my $pack_js = read_file("$root/public/js/manager/design/packs/vehicle.js");
my $help = read_file("$root/perl/help/topics_apps.pl");
my $roadmap = read_file("$root/docs/design-roadmap.md");
my $t2349 = read_file("$root/t/2349-design-vehicle.t");

like( $loader, qr/JawnOS::Domain::Design::Pack::Vehicle' for qw\([^)]*design_vehicle_cut_sheet[^)]*design_vehicle_acceptance_doc[^)]*design_vehicle_acceptance_fixtures/s, 'the Loader maps the cut-sheet and acceptance subs' );
like( $loader, qr/JawnOS::Domain::Design::Pack::Vehicle' for qw\([^)]*_veh_clean_panel[^)]*_veh_stl_box/s, 'the Loader maps the panel and STL helpers' );
like( $controller, qr/thickness_mm/, 'the vehicle route accepts panel thickness' );
like( $controller, qr/\(qw\(path position envelope electrical holes\)\)/, 'the vehicle route decodes panel holes' );
like( $pack_js, qr/op: 'add_panel'/, 'the vehicle pack adds panels' );
like( $pack_js, qr/op: 'cut_sheet'/, 'the vehicle pack builds the cut sheet' );
like( $pack_js, qr/op: 'summary'/, 'the vehicle pack builds the summary' );
like( $pack_js, qr/designVehicleAddButton\('Panel'/, 'the vehicle pack adds the Panel button' );
like( $pack_js, qr/designVehicleAddButton\('Cut sheet'/, 'the vehicle pack adds the Cut sheet button' );
like( $help, qr/Panel adds a flat cut-sheet panel/, 'the Design help explains the Panel tool' );
like( $help, qr/500 W motor power and 32 km\/h assisted speed/, 'the Design help names the advisory e-bike class limits' );
like( $roadmap, qr/### Slice 16[^\n]*\n(?:.|\n){0,3000}?\*\*Status:\*\* built/, 'the design roadmap records slice 16 status' );
like( $t2349, qr/the pack declares eight advisory rules/, 'the slice 15 test expects eight rules' );
is( $schema_rules, 8, 'the schema count matches the eight rules' );

done_testing();
