#!/usr/bin/env perl
# tests-for: lib/JawnOS/Domain/Design/Packet.pm lib/JawnOS/Domain/Design/Pack/House.pm public/js/manager/design/packs/house.js lib/JawnOS/Domain/Loader.pm docs/design-roadmap.md
# covers:    Design slice 8: house 3D solids from walls with openings cut, the house analyses
#            recorded as derived values with assumptions, the advisory rules on them, and the
#            contractor packet (plan/elevation PDFs, room/opening schedules, cut list,
#            assumptions, engineer-review notice and the engineering summary sheet).

use strict;
use warnings;
no warnings 'once';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use MIME::Base64 qw(decode_base64);

my $root = "$FindBin::Bin/..";

package subs;
sub rightNow { return 1767225600000 }

package main;

require "$root/lib/JawnOS/Domain/Design/Analysis.pm";
require "$root/lib/JawnOS/Domain/Design/Geometry.pm";
require "$root/lib/JawnOS/Domain/Design/Pack/House.pm";
require "$root/lib/JawnOS/Domain/Design/Packet.pm";

# A 6 m x 4 m house: four exterior walls, one door on w1 and a window on w2.
sub house_doc {
	return {
		version => 1, name => 'Cottage fixture',
		units => { display => 'cm' }, pack => 'house',
		entities => [
			{ type => 'storey', id => 's1', props => { name => 'Ground', elevation_mm => 0, height_mm => 2700 } },
			{ type => 'wall', id => 'w1', props => { from => { x => 0, y => 0 }, to => { x => 6000, y => 0 }, thickness_mm => 100, height_mm => 2700, kind => 'exterior', storey => 's1' } },
			{ type => 'wall', id => 'w2', props => { from => { x => 6000, y => 0 }, to => { x => 6000, y => 4000 }, thickness_mm => 100, height_mm => 2700, kind => 'exterior', storey => 's1' } },
			{ type => 'wall', id => 'w3', props => { from => { x => 6000, y => 4000 }, to => { x => 0, y => 4000 }, thickness_mm => 100, height_mm => 2700, kind => 'exterior', storey => 's1' } },
			{ type => 'wall', id => 'w4', props => { from => { x => 0, y => 4000 }, to => { x => 0, y => 0 }, thickness_mm => 100, height_mm => 2700, kind => 'exterior', storey => 's1' } },
			{ type => 'opening', id => 'o1', props => { kind => 'door', wall => 'w1', width_mm => 900, height_mm => 2100, sill_mm => 0, offset_mm => 1000 } },
			{ type => 'opening', id => 'o2', props => { kind => 'window', wall => 'w2', width_mm => 1200, height_mm => 1200, sill_mm => 900, offset_mm => 1000 } },
		],
		derived => {}, exports => [],
	};
}

# The 3D solids: walls extruded and openings cut, floor and roof slabs.
my $doc = house_doc();
my $solids = subs::design_house_solids($doc);
ok( $solids->{ok}, 'house solids build' );
my $mesh = $solids->{mesh};
is( $mesh->{openings_cut}, 2, 'both openings cut the walls' );
my @wall_rows = grep { ($_->{kind} // '') =~ /exterior|interior/ } @{ $mesh->{walls} };
is( scalar @wall_rows, 4, 'four walls in the solid' );
my ($floor_row) = grep { ($_->{kind} // '') eq 'floor' } @{ $mesh->{walls} };
my ($roof_row) = grep { ($_->{kind} // '') eq 'roof' } @{ $mesh->{walls} };
ok( $floor_row, 'a floor slab closes the shell' );
ok( $roof_row, 'a flat roof slab closes the shell' );
approx( $mesh->{bounds}{min}[2], -100, 1e-6, 'floor slab sits 100 mm below zero' );
approx( $mesh->{bounds}{max}[2], 2780, 1e-6, 'roof slab tops out at 2700 + 80 mm' );
ok( $mesh->{triangle_count} > 20, 'the house mesh has walls, caps and slabs' );
ok( $mesh->{volume_mm3} > 0, 'the house solid has positive volume' );
my $solids2 = subs::design_house_solids(house_doc());
is( $solids2->{mesh}{triangle_count}, $mesh->{triangle_count}, 'house solids are deterministic (triangles)' );
is( $solids2->{mesh}{vertex_count}, $mesh->{vertex_count}, 'house solids are deterministic (vertices)' );
approx( $solids2->{mesh}{volume_mm3}, $mesh->{volume_mm3}, 1e-6, 'house solids are deterministic (volume)' );
my $glb = subs::design_house_handle({ op => 'export_solids', document => house_doc() });
ok( $glb->{ok}, 'export_solids answers ok' );
is( $glb->{format}, 'glb', 'the house solid exports as GLB' );
is( substr(decode_base64($glb->{data}), 0, 4), 'glTF', 'the GLB data has the glTF magic' );
is( $glb->{triangle_count}, $mesh->{triangle_count}, 'the GLB triangle count matches' );

# Analyses: areas, mass, heating load and the header check, recorded as derived.
my $adoc = house_doc();
my $ana = subs::design_house_analyses($adoc);
ok( $ana->{ok}, 'house analyses run' );
is_deeply( [ sort @{ $ana->{analyses}{recorded} } ], [ sort qw(house_areas house_mass house_heating house_header) ], 'four house analyses recorded' );
approx( $ana->{analyses}{values}{floor_area}, 24, 1e-2, 'floor area is 24 m2 (synthetic value check)' ) if 0;
like( $ana->{analyses}{values}{floor_area}, qr/^24 m2$/, 'floor area reports 24 m2' );
like( $ana->{analyses}{values}{wall_area}, qr/^50\.67 m2$/, 'wall area is 50.67 m2 (54 minus door and window)' );
like( $ana->{analyses}{values}{envelope_area}, qr/^50\.67 m2$/, 'exterior envelope area is 50.67 m2' );
like( $ana->{analyses}{values}{wall_mass}, qr/^12160\.8 kg$/, 'wall mass is 12160.8 kg at 2400 kg/m3' );
like( $ana->{analyses}{values}{heating_load}, qr/^557\.4 W$/, 'heating load is 557.4 W at U 0.5 and 22 K' );
like( $ana->{analyses}{values}{header_deflection}, qr/^18 mm$/, 'header deflection over the 1.2 m window is 18 mm' );
like( $ana->{analyses}{values}{header_allowable}, qr/^5 mm$/, 'header allowance is span/240 = 5 mm' );
ok( ref $adoc->{derived}{house_areas} eq 'HASH', 'house_areas is a derived record on the document' );
is( $adoc->{derived}{house_mass}{primitive}, 'mass_cg', 'the mass roll-up names the mass_cg primitive' );
is( $adoc->{derived}{house_heating}{primitive}, 'lumped_thermal', 'the heating load names the lumped_thermal primitive' );
ok( scalar @{ $adoc->{derived}{house_areas}{assumptions} } >= 3, 'the analyses carry assumptions' );
ok( (grep { /not a permit set/i } @{ $adoc->{derived}{house_areas}{assumptions} }), 'the assumptions say not a permit set' );
my $write = subs::design_derived_write($adoc, 'house_mass', 1);
ok( !$write->{ok}, 'a house derived value is read-only' );
my $rules = subs::design_rules_run($adoc);
ok( $rules->{ok}, 'the rule runner reads the house analyses' );
my ($def_rule) = grep { $_->{id} eq 'deflection_span' } @{ $rules->{results} };
ok( $def_rule && !$def_rule->{passed}, 'the deflection rule flags the over-deflected header' );

# The contractor packet: PDFs, schedules, cut list, assumptions and summary.
my $pdoc = house_doc();
my $built = subs::design_packet_build($pdoc, unit => 'cm');
ok( $built->{ok}, 'the contractor packet builds' );
my $pkt = $built->{packet};
like( $pkt->{title}, qr/contractor packet/, 'the packet is titled a contractor packet' );
my %kinds = map { ($_->{kind} // '') => 1 } @{ $pkt->{contents} };
for my $k (qw(plan_pdf elevation_pdf room_schedule opening_schedule cut_list assumptions review_notice summary_sheet)) {
	ok( $kinds{$k}, "the packet carries $k" );
}
my @files = @{ $built->{files} };
is( scalar @files, 2, 'two PDF files' );
like( $files[0]{data}, qr/\A%PDF-/, 'the plan file is a PDF' );
like( $files[0]{data}, qr/%%EOF/, 'the plan PDF closes with EOF' );
like( $files[1]{data}, qr/\A%PDF-/, 'the elevation file is a PDF' );
like( $files[0]{sha256}, qr/\A[0-9a-f]{64}\z/, 'the plan PDF has a sha256' );
like( $pkt->{review_notice}, qr/not a permit set/i, 'the packet carries the not-a-permit-set notice' );
my ($room_entry) = grep { ($_->{kind} // '') eq 'room_schedule' } @{ $pkt->{contents} };
is( scalar @{ $room_entry->{rows} }, 1, 'the room schedule has the one detected room' );
like( $room_entry->{rows}[0]{area_text}, qr/240000 cm|24 m/, 'the room schedule shows the area in the design unit' );
my ($open_entry) = grep { ($_->{kind} // '') eq 'opening_schedule' } @{ $pkt->{contents} };
is( scalar @{ $open_entry->{rows} }, 2, 'the opening schedule has the door and window' );
my ($cut_entry) = grep { ($_->{kind} // '') eq 'cut_list' } @{ $pkt->{contents} };
is( scalar @{ $cut_entry->{rows} }, 6, 'the cut list has 4 plates and 2 headers' );
my @plates = grep { ($_->{item} // '') eq 'stud plate' } @{ $cut_entry->{rows} };
is( scalar @plates, 4, 'four plate rows' );
ok( (grep { ($_->{item} // '') eq 'header' && $_->{length_mm} == 1200 } @{ $cut_entry->{rows} }), 'a 1200 mm header for the window is cut' );
my ($sum_entry) = grep { ($_->{kind} // '') eq 'summary_sheet' } @{ $pkt->{contents} };
ok( $sum_entry, 'the engineering summary sheet is attached to the packet' );
ok( (grep { ($_->{kind} // '') eq 'contractor_packet' } @{ $pdoc->{exports} }), 'the export is recorded on the design' );
subs::design_packet_build($pdoc, unit => 'cm');
is( scalar( grep { ($_->{kind} // '') eq 'contractor_packet' } @{ $pdoc->{exports} } ), 1, 'a second build replaces the export entry' );
my $mm_built = subs::design_packet_build(house_doc(), unit => 'mm');
like( (grep { ($_->{kind} // '') eq 'room_schedule' } @{ $mm_built->{packet}{contents} })[0]{rows}[0]{area_text}, qr/24000000 mm/, 'the room area is shown in mm2 when mm is chosen' );

# The house dispatcher reaches the new ops.
my $hd_solids = subs::design_house_handle({ op => 'solids', document => house_doc() });
ok( $hd_solids->{ok}, 'house handle op solids' );
is( $hd_solids->{mesh}{openings_cut}, 2, 'handle solids cut the openings' );
my $hd_ana = subs::design_house_handle({ op => 'analyses', document => house_doc(), unit => 'cm' });
ok( $hd_ana->{ok}, 'house handle op analyses' );
is( scalar @{ $hd_ana->{analyses}{recorded} }, 4, 'handle analyses records four derived values' );
my $hd_pkt = subs::design_house_handle({ op => 'packet', document => house_doc(), unit => 'cm' });
ok( $hd_pkt->{ok}, 'house handle op packet' );
is( scalar @{ $hd_pkt->{files} }, 2, 'handle packet returns two files' );
is( $hd_pkt->{files}[0]{encoding}, 'base64', 'handle packet base64-encodes the PDFs' );
is( substr(decode_base64($hd_pkt->{files}[0]{data}), 0, 4), '%PDF', 'the base64 file decodes to a PDF' );

# The pack JS part calls the new ops.
my $js = '';
if (open my $fh, '<', "$root/public/js/manager/design/packs/house.js") { local $/; $js = <$fh>; close $fh; }
like( $js, qr/op:\s*'packet'|'packet'/, 'house.js can ask for the packet' ) if length $js;
like( $js, qr/'solids'|'analyses'/, 'house.js can ask for the 3D solids and analyses' ) if length $js;

done_testing();

sub approx {
	my ($got, $want, $tol, $name) = @_;
	$tol = 1e-6 unless defined $tol;
	ok( defined $got && abs($got - $want) <= $tol, $name . (defined $got ? " (got $got, want $want)" : ' (got undef)') );
}
