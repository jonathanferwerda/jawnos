#!/usr/bin/env perl
# tests-for: lib/JawnOS/Domain/Design/Geometry.pm public/js/manager/design/03_view3d.js lib/JawnOS/Domain/Loader.pm docs/design-roadmap.md
# covers:    Design slice 4: closed sketch loops, prism extrude, Boolean add/cut with the
#            deterministic BSP CSG, mesh determinism from a fixture document, STL/OBJ/GLB
#            export plus round-trip parse and the geometry dispatcher.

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

require "$root/lib/JawnOS/Domain/Design/Geometry.pm";

# Fixture document: a 100 x 50 mm rectangle drawn as four lines and a closed
# 50 x 50 polyline 100 mm to its right, plus a 10 mm radius circle inside the
# rectangle.
sub fixture_doc {
	return {
		version => 1,
		name => 'Geometry fixture',
		units => { display => 'mm' },
		layers => [
			{ kind => 'raster', ref => 'layer:0' },
			{ kind => 'sketch', geometry => [
				{ type => 'line', id => 'l1', from => { x => 0, y => 0 }, to => { x => 100, y => 0 } },
				{ type => 'line', id => 'l2', from => { x => 100, y => 0 }, to => { x => 100, y => 50 } },
				{ type => 'line', id => 'l3', from => { x => 100, y => 50 }, to => { x => 0, y => 50 } },
				{ type => 'line', id => 'l4', from => { x => 0, y => 50 }, to => { x => 0, y => 0 } },
				{ type => 'polyline', id => 'p1', closed => 1, points => [
					{ x => 200, y => 0 }, { x => 250, y => 0 }, { x => 250, y => 50 }, { x => 200, y => 50 }, { x => 200, y => 0 },
				] },
				{ type => 'circle', id => 'c1', centre => { x => 50, y => 25 }, radius => 10 },
				{ type => 'line', id => 'open1', from => { x => 300, y => 0 }, to => { x => 320, y => 10 } },
			], constraints => [] },
		],
		features => [
			{ id => 'box', kind => 'extrude', entities => [ 'l1' ], height => 20, op => 'add' },
			{ id => 'hole', kind => 'extrude', entities => [ 'c1' ], height => 20, op => 'cut' },
		],
		exports => [],
	};
}

my $loops = subs::design_geometry_loops(fixture_doc());
ok( $loops->{ok}, 'loops answers ok' );
is( scalar @{ $loops->{loops} }, 3, 'three closed loops found (rectangle chain, polyline, circle)' );
my ($rect) = grep { $_->{area_mm2} && abs($_->{area_mm2} - 5000) < 1e-6 } @{ $loops->{loops} };
ok( $rect, 'the four chained lines close into a 5000 mm2 rectangle' );
my ($circ) = grep { @{ $_->{source_ids} } && $_->{source_ids}[0] eq 'c1' } @{ $loops->{loops} };
ok( $circ, 'the circle is a loop' );
approx( $circ->{area_mm2}, 310.582854, 1e-3, 'the 24-gon circle area is 310.58 mm2' );
my ($poly) = grep { @{ $_->{source_ids} } && $_->{source_ids}[0] eq 'p1' } @{ $loops->{loops} };
ok( $poly, 'the closed polyline is a loop' );
approx( $poly->{area_mm2}, 2500, 1e-6, 'the polyline loop area is 2500 mm2' );
my @ids = map { $_->{id} } @{ $loops->{loops} };
is_deeply( [ sort @ids ], [ 'loop1', 'loop2', 'loop3' ], 'loops are named deterministically' );

# Extrude the rectangle: 100 x 50 x 20 = 100000 mm3.
my $doc = fixture_doc();
my $one = subs::design_geometry_mesh($doc, features => [ { id => 'box', kind => 'extrude', entities => [ 'l1' ], height => 20, op => 'add' } ]);
ok( $one->{ok}, 'rectangle extrudes' );
approx( $one->{mesh}{volume_mm3}, 100000, 1e-3, 'the box volume is 100000 mm3' );
is_deeply( $one->{mesh}{bounds}{min}, [ 0, 0, 0 ], 'box bounds min at the origin' );
is_deeply( $one->{mesh}{bounds}{max}, [ 100, 50, 20 ], 'box bounds max is 100 x 50 x 20 mm' );
ok( $one->{mesh}{triangle_count} >= 12, 'the box mesh has its cap and side triangles' );

# Cut the circle prism through the box: 100000 - 310.5829 * 20 = 93788.34 mm3.
my $cut = subs::design_geometry_mesh($doc);
ok( $cut->{ok}, 'the document features apply' );
approx( $cut->{mesh}{volume_mm3}, 100000 - 310.582854 * 20, 2, 'cut subtracts the cylinder volume' );
is( scalar @{ $cut->{mesh}{features} }, 2, 'two features ran' );
is( $cut->{mesh}{features}[1]{op}, 'cut', 'the second feature is the cut' );

# Boolean add of a disjoint prism: 100000 + 50*50*10 = 125000.
my $add_doc = fixture_doc();
$add_doc->{features} = [
	{ id => 'box', kind => 'extrude', entities => [ 'l1' ], height => 20, op => 'add' },
	{ id => 'wing', kind => 'extrude', entities => [ 'p1' ], height => 10, op => 'add' },
];
my $add = subs::design_geometry_mesh($add_doc);
ok( $add->{ok}, 'two disjoint solids union' );
approx( $add->{mesh}{volume_mm3}, 125000, 1e-2, 'union of two disjoint prisms is 125000 mm3' );

# Union of the same footprint at two heights leaves one solid of the taller volume.
my $overlap_doc = fixture_doc();
$overlap_doc->{features} = [
	{ id => 'a', kind => 'extrude', entities => [ 'l1' ], height => 20, op => 'add' },
	{ id => 'b', kind => 'extrude', entities => [ 'l1' ], height => 10, op => 'add' },
];
my $overlap = subs::design_geometry_mesh($overlap_doc);
ok( $overlap->{ok}, 'overlapping union runs' );
approx( $overlap->{mesh}{volume_mm3}, 100000, 1e-2, 'union of the same footprint keeps the taller volume' );

# Mesh determinism: the same document gives the same mesh and the same bytes.
my $again = subs::design_geometry_mesh(fixture_doc());
is( $again->{mesh}{triangle_count}, $cut->{mesh}{triangle_count}, 'triangle count is deterministic' );
is( $again->{mesh}{vertex_count}, $cut->{mesh}{vertex_count}, 'vertex count is deterministic' );
approx( $again->{mesh}{volume_mm3}, $cut->{mesh}{volume_mm3}, 1e-9, 'volume is deterministic' );
is_deeply( $again->{mesh}{vertices}, $cut->{mesh}{vertices}, 'vertices are deterministic' );
is_deeply( $again->{mesh}{triangles}, $cut->{mesh}{triangles}, 'triangles are deterministic' );

# Error paths.
my $bad_loop = subs::design_geometry_mesh($doc, features => [ { id => 'x', kind => 'extrude', loop => 'loopX', height => 5 } ]);
is( $bad_loop->{error}, 'unknown_loop', 'an unknown loop is refused' );
my $bad_cut = subs::design_geometry_mesh($doc, features => [ { id => 'x', kind => 'extrude', entities => [ 'l1' ], height => 5, op => 'cut' } ]);
is( $bad_cut->{error}, 'cut_without_solid', 'a cut before any solid is refused' );
my $bad_h = subs::design_geometry_mesh($doc, features => [ { id => 'x', kind => 'extrude', entities => [ 'l1' ], height => 0 } ]);
is( $bad_h->{error}, 'bad_height', 'a zero height is refused' );
my $bad_kind = subs::design_geometry_mesh($doc, features => [ { id => 'x', kind => 'revolve', entities => [ 'l1' ], height => 5 } ]);
is( $bad_kind->{error}, 'unsupported_feature', 'an unknown feature kind is refused' );

# STL: binary export and round-trip parse.
my $mesh = $cut->{mesh};
my $stl = subs::design_geometry_export_stl($mesh);
ok( $stl->{ok}, 'STL export runs' );
is( length($stl->{data}), 84 + 50 * $mesh->{triangle_count}, 'binary STL length matches its triangle count' );
my $stl_back = subs::design_geometry_parse_stl($stl->{data});
ok( $stl_back->{ok}, 'STL parses back' );
is( $stl_back->{triangle_count}, $mesh->{triangle_count}, 'STL round-trips its triangle count' );
approx( $stl_back->{bounds}{min}[0], 0, 1e-3, 'STL bounds min X' );
approx( $stl_back->{bounds}{max}[2], 20, 1e-3, 'STL bounds max Z is the 20 mm height' );
ok( !subs::design_geometry_parse_stl('short')->{ok}, 'a short STL is refused' );

# OBJ: text export and round-trip parse.
my $obj = subs::design_geometry_export_obj($mesh);
ok( $obj->{ok}, 'OBJ export runs' );
like( $obj->{data}, qr/^v 0\.0/m, 'OBJ carries vertex lines' );
like( $obj->{data}, qr/^f \d+ \d+ \d+/m, 'OBJ carries face lines' );
my $obj_back = subs::design_geometry_parse_obj($obj->{data});
ok( $obj_back->{ok}, 'OBJ parses back' );
is( $obj_back->{vertex_count}, $mesh->{vertex_count}, 'OBJ round-trips its vertex count' );
is( $obj_back->{face_count}, $mesh->{triangle_count}, 'OBJ round-trips its face count' );
approx( $obj_back->{bounds}{max}[1], 50, 1e-3, 'OBJ bounds max Y is 50 mm' );

# GLB: glTF 2.0 binary export and round-trip parse.
my $glb = subs::design_geometry_export_glb($mesh);
ok( $glb->{ok}, 'GLB export runs' );
is( substr($glb->{data}, 0, 4), 'glTF', 'GLB has the glTF magic' );
my $glb_back = subs::design_geometry_parse_glb($glb->{data});
ok( $glb_back->{ok}, 'GLB parses back' );
is( $glb_back->{vertex_count}, $mesh->{vertex_count}, 'GLB round-trips its vertex count' );
is( $glb_back->{triangle_count}, $mesh->{triangle_count}, 'GLB round-trips its triangle count' );
approx( $glb_back->{bounds}{max}[0], 100, 1e-3, 'GLB bounds max X is 100 mm' );
ok( !subs::design_geometry_parse_glb('glTFjunk')->{ok}, 'a bad GLB is refused' );

# Export attaches to the design exports list (one entry per format).
my $exp_doc = fixture_doc();
my $exp = subs::design_geometry_export($exp_doc, 'stl');
ok( $exp->{ok}, 'document export runs' );
is( $exp->{format}, 'stl', 'export format is stl' );
is( $exp->{filename}, 'design.stl', 'export filename is design.stl' );
is( length($exp->{data}), $stl->{byte_length}, 'document export is the same STL size' );
my @solid = grep { ($_->{kind} // '') eq 'solid' } @{ $exp_doc->{exports} };
is( scalar @solid, 1, 'one solid export attached' );
is( $solid[0]{filename}, 'design.stl', 'the export entry names the file' );
subs::design_geometry_export($exp_doc, 'stl');
is( scalar( grep { ($_->{kind} // '') eq 'solid' } @{ $exp_doc->{exports} } ), 1, 'a second STL export replaces, not duplicates' );
ok( !subs::design_geometry_export($exp_doc, 'dwg')->{ok}, 'an unknown export format is refused' );

# Dispatcher: the one geometry route's backend.
my $kreg = subs::design_geometry_handle({ op => 'registry' });
ok( $kreg->{ok}, 'geometry registry answers' );
is_deeply( [ sort @{ $kreg->{formats} } ], [ 'glb', 'obj', 'stl' ], 'registry lists the three formats' );
ok( $kreg->{planar} eq '2.5D', 'registry declares the 2.5D scope' );
my $kmesh = subs::design_geometry_handle({ op => 'mesh', document => fixture_doc() });
ok( $kmesh->{ok}, 'dispatcher builds the mesh from a document' );
approx( $kmesh->{mesh}{volume_mm3}, $cut->{mesh}{volume_mm3}, 1e-6, 'dispatched mesh matches' );
my $kexp = subs::design_geometry_handle({ op => 'export', format => 'stl', document => fixture_doc() });
ok( $kexp->{ok}, 'dispatcher exports' );
is( $kexp->{encoding}, 'base64', 'binary export is base64 in JSON' );
is( length(decode_base64($kexp->{data})), $exp->{byte_length}, 'dispatched export decodes to the STL bytes' );
is( $kexp->{sha256}, $exp->{sha256}, 'dispatched export carries the same sha256' );
is( subs::design_geometry_handle({ op => 'nonsense', document => fixture_doc() })->{error}, 'unknown_op', 'unknown geometry op is refused' );
is( subs::design_geometry_handle({ op => 'mesh' })->{error}, 'no_document', 'a mesh without a document is refused' );

# The viewport part: lazy three.js guard, server-only geometry, node syntax.
my $part_path = "$root/public/js/manager/design/03_view3d.js";
ok( -f $part_path, 'the 3D viewport part exists' );
my $part = '';
if (open my $fh, '<', $part_path) { local $/; $part = <$fh>; close $fh; }
like( $part, qr/\/manager\/design\/geometry/, 'the part posts to the geometry route' );
like( $part, qr/typeof window\.THREE === 'undefined'/, 'the part guards on THREE before touching it' );
unlike( $part, qr/three\.min\.js/, 'the part never loads three.js itself (the shell loads it lazily)' );
unlike( $part, qr/STL.*pack\('f/, 'the part carries no STL encoder (the kernel owns the mesh formulas)' );
like( $part, qr/function designView3dShow/, 'the part provides the viewport renderer' );
like( $part, qr/designV3ClipPlane/, 'the part has the section/dollhouse clipping plane' );
my $node = `command -v node 2>/dev/null`;
chomp $node if defined $node;
SKIP: {
	skip 'node is not installed', 1 unless defined $node && length $node && -x $node;
	my $err = `$node --check '$part_path' 2>&1`;
	is( $?, 0, 'node --check passes on the viewport part' ) or diag($err);
}

# Geometry view cache: a repeat view returns the same mesh bytes without a rebuild.
subs::_g_cache_clear();
my $hit_doc = fixture_doc();
my $v1 = subs::design_geometry_handle({ op => 'view', document => $hit_doc });
my $v2 = subs::design_geometry_handle({ op => 'view', document => $hit_doc });
is( $v1->{cache}, 'miss', 'the first view builds the mesh (cache miss)' );
is( $v2->{cache}, 'hit', 'a repeat view of the same document is a cache hit' );
is( $v2->{mesh}{triangle_count}, $v1->{mesh}{triangle_count}, 'the cached view keeps the triangle count' );
is_deeply( $v2->{mesh}{vertices}, $v1->{mesh}{vertices}, 'the cached view returns identical vertex bytes' );
is_deeply( $v2->{mesh}{triangles}, $v1->{mesh}{triangles}, 'the cached view returns identical triangle bytes' );
approx( $v2->{mesh}{volume_mm3}, $v1->{mesh}{volume_mm3}, 1e-12, 'the cached view matches the volume' );
my $other_doc = fixture_doc();
$other_doc->{features} = [ { id => 'box', kind => 'extrude', entities => [ 'l1' ], height => 30, op => 'add' } ];
my $v3 = subs::design_geometry_handle({ op => 'view', document => $other_doc });
is( $v3->{cache}, 'miss', 'a changed document misses the cache' );
approx( $v3->{mesh}{volume_mm3}, 150000, 1e-3, 'the changed document builds its own mesh (100 x 50 x 30 mm)' );
my $v4 = subs::design_geometry_handle({ op => 'view', document => $hit_doc });
is( $v4->{cache}, 'hit', 'the original document is still cached' );
is_deeply( $v4->{mesh}{triangles}, $v1->{mesh}{triangles}, 'the cache does not cross-contaminate documents' );

# The viewport part fixes: local clipping, dispose on replace, resize, rAF coalescing.
like( $part, qr/localClippingEnabled\s*=\s*true/, 'the renderer enables local clipping so section/dollhouse planes apply' );
like( $part, qr/function designV3DisposeObject/, 'the part has a geometry/material dispose helper' );
like( $part, qr/\.dispose\(\)/, 'the part calls dispose on old geometry/materials' );
like( $part, qr/designV3DisposeObject\(designV3\.solid\)/, 'a rebuilt mesh disposes the replaced group' );
like( $part, qr/function designView3dDispose/, 'the part has a dispose path when the view closes' );
like( $part, qr/ResizeObserver/, 'the part observes the host size for renderer/camera resize' );
like( $part, qr/camera\.aspect\s*=/, 'a resize updates the camera aspect' );
like( $part, qr/requestAnimationFrame/, 'orbit/pan/wheel renders are coalesced with requestAnimationFrame' );
like( $part, qr/function designV3ApplyClipping/, 'section/dollhouse toggles update clipping planes instead of rebuilding' );
unlike( $part, qr/design_v3_section[\s\S]{0,200}designV3DrawMesh/, 'the section toggle no longer rebuilds the mesh' );
unlike( $part, qr/design_v3_dollhouse[\s\S]{0,200}designV3DrawMesh/, 'the dollhouse toggle no longer rebuilds the mesh' );

done_testing();

sub approx {
	my ($got, $want, $tol, $name) = @_;
	$tol = 1e-6 unless defined $tol;
	ok( defined $got && abs($got - $want) <= $tol, $name . (defined $got ? " (got $got, want $want)" : ' (got undef)') );
}
