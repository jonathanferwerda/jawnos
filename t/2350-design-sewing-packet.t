#!/usr/bin/env perl
# tests-for: lib/JawnOS/Domain/Design/Pack/SewingOutput.pm lib/JawnOS/Domain/Design/Pack/Sewing.pm public/js/manager/design/packs/sewing.js lib/JawnOS/Domain/Loader.pm perl/help/topics_apps.pl docs/design-roadmap.md
# covers:    Design slice 14: the sewing pattern packet (tiled A4/Letter 1:1 PDF
#            with overlap, crop marks and a 100 mm scale check bar, SVG, DXF,
#            an AAMA/ASTM D6673-style file, the fabric cut list with yardage and
#            the assembly instructions) and the 3D preview (a labelled static
#            approximate drape on a mannequin, not a fit guarantee).

use strict;
use warnings;
no warnings 'once';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use JSON::PP qw(encode_json decode_json);
use MIME::Base64 qw(decode_base64);
use File::Slurp qw(read_file);

my $root = "$FindBin::Bin/..";

package subs;
sub rightNow { return 1767225600000 }

package main;

require "$root/lib/JawnOS/Domain/Design.pm";
require "$root/lib/JawnOS/Domain/Design/Packet.pm";
require "$root/lib/JawnOS/Domain/Design/Pack/Sewing.pm";
require "$root/lib/JawnOS/Domain/Design/Pack/SewingOutput.pm";

sub near { my ( $a, $b, $tol ) = @_; return abs( $a - $b ) <= ( $tol // 1e-4 ) }

# The default t-shirt draft (chest 960, ease 40, height 1750): two pieces,
# front and back, 260 mm wide stitch outline with a 15 mm seam allowance.
sub shirt_doc {
	my $doc = { version => 1, name => 'Test shirt', pack => 'sewing', entities => [] };
	my $d = subs::design_sewing_draft( $doc, block => 't-shirt' );
	$doc->{'entities'} = $d->{'entities'};
	return $doc;
}

my $doc = shirt_doc();
my @pieces = subs::design_sewing_export_pieces($doc);
is( scalar @pieces, 2, 'the t-shirt exports two pieces' );
is( $pieces[0]{'id'}, 'pc1', 'the first piece is pc1' );
is( $pieces[0]{'name'}, 'front', 'the first piece is the front' );
is( $pieces[0]{'width_mm'}, 290, 'the front cut width is 290 mm (260 + 2 x 15)' );
is( $pieces[0]{'height_mm'}, 631.2, 'the front cut height is 631.2 mm (630 + 2 x 15)' );
my $bounds = subs::design_sewing_pattern_bounds($doc);
is( $bounds->{'w'}, 290, 'the pattern is 290 mm wide' );
is( $bounds->{'h'}, 631.2, 'the pattern is 631.2 mm tall' );

# --- SVG -----------------------------------------------------------------------
my $svg = subs::design_sewing_export_svg($doc);
ok( $svg->{'ok'}, 'the pattern SVG builds' );
is( $svg->{'format'}, 'svg', 'the SVG export says svg' );
is( $svg->{'width_mm'}, 310, 'the SVG is 310 mm wide (pattern + 2 x 10 pad)' );
is( $svg->{'height_mm'}, 651.2, 'the SVG is 651.2 mm tall' );
like( $svg->{'svg'}, qr/<svg xmlns="http:\/\/www\.w3\.org\/2000\/svg" width="310\.00mm" height="651\.20mm" viewBox="0 0 310\.00 651\.20"/, 'the SVG declares its mm size and 1:1 viewBox' );
like( $svg->{'svg'}, qr/data-units="mm" data-scale="1:1"/, 'the SVG names mm units and a 1:1 scale' );
like( $svg->{'svg'}, qr/<polygon data-piece="pc1" data-layer="cut" data-cut-count="2" points="/, 'the SVG draws the pc1 cut polygon' );
like( $svg->{'svg'}, qr/<polygon data-piece="pc2" data-layer="stitch" data-cut-count="2" points="/, 'the SVG draws the pc2 stitch polygon' );
like( $svg->{'svg'}, qr/data-layer="grainline"/, 'the SVG draws a grainline' );
like( $svg->{'svg'}, qr/data-layer="notch"/, 'the SVG draws a notch' );
like( $svg->{'svg'}, qr/<text data-piece="pc1" data-layer="label"/, 'the SVG draws a label' );
like( $svg->{'svg'}, qr/<line class="scale_bar"[^>]*x1="10" y1="646\.20" x2="110" y2="646\.20"/, 'the SVG draws the 100 mm scale bar' );
is( length( $svg->{'sha256'} ), 64, 'the SVG export carries a sha256' );

my $svg_check = subs::design_sewing_svg_check($doc);
ok( $svg_check->{'ok'}, 'the SVG parse-back check passes' );
is( $svg_check->{'cut_polygons'}, 2, 'the SVG has two cut polygons' );
is( $svg_check->{'stitch_polygons'}, 2, 'the SVG has two stitch polygons' );
is( scalar @{ $svg_check->{'mismatches'} }, 0, 'the SVG cut points match the model' );
my $parsed_svg = subs::design_sewing_svg_parse( $svg->{'svg'} );
is( $parsed_svg->{'polygon_count'}, 4, 'the SVG parser reads the four polygons' );

# --- DXF -----------------------------------------------------------------------
my $dxf = subs::design_sewing_export_dxf($doc);
ok( $dxf->{'ok'}, 'the pattern DXF builds' );
is( $dxf->{'format'}, 'dxf', 'the DXF export says dxf' );
like( $dxf->{'dxf'}, qr/\A0\nSECTION\n2\nHEADER\n9\n\$ACADVER\n1\nAC1009/, 'the DXF starts with an R12 header' );
is( substr( $dxf->{'dxf'}, -15 ), "0\nENDSEC\n0\nEOF\n", 'the DXF ends with ENDSEC and EOF' );
is( $dxf->{'line_count'}, 28, 'the DXF has 28 LINE entities (7 cut + 7 stitch edges per piece)' );
my $dxf_check = subs::design_sewing_dxf_check($doc);
ok( $dxf_check->{'ok'}, 'the DXF parse-back check passes' ) or diag( join( '; ', @{ $dxf_check->{'mismatches'} } ) );
is( $dxf_check->{'cut_lines'}, 14, 'the DXF has 14 CUT lines' );
is( $dxf_check->{'stitch_lines'}, 14, 'the DXF has 14 STITCH lines' );
is( $dxf_check->{'cut_length_mm'}, 3803.0147, 'the DXF cut perimeter is the golden 3803.0147 mm' );
my $parsed_dxf = subs::design_sewing_dxf_parse( $dxf->{'dxf'} );
is( scalar @{ $parsed_dxf->{'entities'} }, 28, 'the DXF parser reads every LINE' );
is( $parsed_dxf->{'cut_lines'}[0]{'layer'}, 'CUT', 'the first parsed line is on the CUT layer' );
is( $parsed_dxf->{'cut_lines'}[0]{'x1'}, 0, 'the DXF is shifted so the cut starts at x 0' );

# --- AAMA/ASTM D6673-style file -------------------------------------------------
my $aama = subs::design_sewing_export_aama($doc);
ok( $aama->{'ok'}, 'the AAMA-style file builds' );
like( $aama->{'aama'}, qr/\AAAMA\/ASTM-D6673\nVERSION 1\nUNITS MM\nPATTERN Test shirt\nPIECE_COUNT 2\n/, 'the AAMA file carries its header' );
like( $aama->{'aama'}, qr/^PIECE pc1$/m, 'the AAMA file has the pc1 piece' );
like( $aama->{'aama'}, qr/^CUT_COUNT 2$/m, 'the AAMA piece carries its cut count' );
like( $aama->{'aama'}, qr/^SEAM_ALLOWANCE_MM 15$/m, 'the AAMA piece carries its seam allowance' );
like( $aama->{'aama'}, qr/^OUTLINE 7$/m, 'the AAMA piece carries the 7-point stitch outline' );
like( $aama->{'aama'}, qr/^CUT 7$/m, 'the AAMA piece carries the 7-point cut outline' );
like( $aama->{'aama'}, qr/^GRAINLINE /m, 'the AAMA piece carries its grainline' );
like( $aama->{'aama'}, qr/^END_PIECE$/m, 'the AAMA piece closes with END_PIECE' );
my $aama_check = subs::design_sewing_aama_check($doc);
ok( $aama_check->{'ok'}, 'the AAMA parse-back check passes' ) or diag( join( '; ', @{ $aama_check->{'mismatches'} } ) );
is( $aama_check->{'pieces'}, 2, 'the AAMA parser reads two pieces' );

# --- cut list with yardage ------------------------------------------------------
my $cut = subs::design_sewing_cut_list($doc);
ok( $cut->{'ok'}, 'the fabric cut list builds' );
is( scalar @{ $cut->{'rows'} }, 2, 'the cut list has one row per piece' );
is( $cut->{'rows'}[0]{'piece'}, 'pc1', 'the first cut list row is pc1' );
is( $cut->{'rows'}[0]{'cut_count'}, 2, 'the front is cut twice' );
is( $cut->{'totals'}{'piece_count'}, 2, 'the cut list totals two pieces' );
is( $cut->{'totals'}{'total_cut_count'}, 4, 'the cut list totals four cuts' );
is( $cut->{'totals'}{'total_cut_area_m2'}, 0.723492, 'the total cut area is the golden 0.723492 m2' );
is( $cut->{'totals'}{'fabric_length_used_mm'}, 671.2, 'the lay-out uses the golden 671.2 mm of length' );
is( $cut->{'totals'}{'fabric_width_mm'}, 1500, 'the default fabric is 1500 mm wide' );
is( $cut->{'totals'}{'fabric_length_used_m'}, 0.6712, 'the lay-out is 0.6712 m long' );
is( $cut->{'totals'}{'fabric_length_used_yards'}, 0.734, 'the lay-out is the golden 0.734 yards' );
like( $cut->{'csv'}, qr/^piece,name,block,cut_count,fold,seam_allowance_mm,width_mm,height_mm,cut_area_m2$/m, 'the cut list CSV has its header' );
like( $cut->{'csv'}, qr/^pc1,front,t-shirt,2,none,15,290,631\.2,0\.180125$/m, 'the pc1 cut list CSV row is the golden row' );
like( $cut->{'csv'}, qr/^pc2,back,t-shirt,2,none,15,290,631\.2,0\.181621$/m, 'the pc2 cut list CSV row is the golden row' );
like( $cut->{'csv'}, qr/^TOTAL,,,4,,,,,0\.723492$/m, 'the cut list CSV has the TOTAL row' );

# --- assembly instructions -------------------------------------------------------
my $instr = subs::design_sewing_instructions($doc);
ok( $instr->{'ok'}, 'the assembly instructions build' );
is( $instr->{'title'}, 'Assembly instructions - Test shirt', 'the instructions title names the design' );
like( $instr->{'text'}, qr/Measurements \(mm\): chest 960, waist 800, hip 980/, 'the instructions list the measurements' );
like( $instr->{'text'}, qr/Fabric estimate: 1\.007 m2 \(0\.6712 m of 1500 mm wide fabric\)/, 'the instructions carry the fabric estimate' );
like( $instr->{'text'}, qr/1\. front \(pc1\): cut 2, fold none, seam allowance 15 mm\./, 'the instructions list the front piece' );
like( $instr->{'text'}, qr/2\. back \(pc2\): cut 2, fold none, seam allowance 15 mm\./, 'the instructions list the back piece' );
like( $instr->{'text'}, qr/not a fit guarantee/, 'the instructions carry the not-a-fit-guarantee note' );

# --- tiled 1:1 PDF page math -----------------------------------------------------
my $tiled = subs::design_sewing_tiled_pdf($doc);
ok( $tiled->{'ok'}, 'the tiled pattern PDF builds' );
is( $tiled->{'format'}, 'pdf', 'the tiled export says pdf' );
is( substr( $tiled->{'data'}, 0, 4 ), '%PDF', 'the tiled PDF starts with %PDF' );
is( $tiled->{'page_size'}, 'a4', 'the default page is A4' );
is( $tiled->{'page_width_mm'}, 210, 'the A4 page is 210 mm wide' );
is( $tiled->{'page_height_mm'}, 297, 'the A4 page is 297 mm tall' );
is( $tiled->{'printable_width_mm'}, 190, 'the A4 printable tile is 190 mm wide (210 - 2 x 10)' );
is( $tiled->{'printable_height_mm'}, 269, 'the A4 printable tile is 269 mm tall (297 - 8 top - 20 band)' );
is( $tiled->{'overlap_mm'}, 10, 'the default overlap is 10 mm' );
is( $tiled->{'step_x_mm'}, 180, 'the A4 column step is 180 mm (190 - 10)' );
is( $tiled->{'step_y_mm'}, 259, 'the A4 row step is 259 mm (269 - 10)' );
is( $tiled->{'pattern_width_mm'}, 290, 'the pattern is 290 mm wide' );
is( $tiled->{'pattern_height_mm'}, 631.2, 'the pattern is 631.2 mm tall' );
is( $tiled->{'cols'}, 2, 'the 290 mm pattern tiles into 2 columns (ceil((290-10)/180))' );
is( $tiled->{'rows'}, 3, 'the 631.2 mm pattern tiles into 3 rows (ceil((631.2-10)/259))' );
is( $tiled->{'pages'}, 6, 'the tiled PDF has 6 pages' );
is( $tiled->{'page_count'}, 6, 'the PDF page count matches the tile count' );
is( scalar @{ $tiled->{'tiles'} }, 6, 'the export lists six tiles' );
my $t1 = $tiled->{'tiles'}[0];
is( $t1->{'page'}, 1, 'the first tile is page 1' );
is( $t1->{'row'}, 1, 'the first tile is row 1' );
is( $t1->{'col'}, 1, 'the first tile is column 1' );
ok( near( $t1->{'x0_mm'}, 0, 0.01 ) && near( $t1->{'y0_mm'}, 0, 0.01 ), 'the first tile starts at the pattern origin' );
my $t2 = $tiled->{'tiles'}[1];
is( $t2->{'page'}, 2, 'the second tile is page 2' );
is( $t2->{'col'}, 2, 'the second tile is column 2' );
ok( near( $t2->{'x0_mm'}, 180, 0.01 ), 'the second tile starts one column step across (180 mm)' );
my $t3 = $tiled->{'tiles'}[2];
is( $t3->{'row'}, 2, 'the third tile is row 2' );
is( $t3->{'col'}, 1, 'the third tile is column 1' );
ok( near( $t3->{'y0_mm'}, 259, 0.01 ), 'the third tile starts one row step down (259 mm)' );
is( $tiled->{'scale_check_mm'}, 100, 'the page carries the 100 mm scale check bar' );
is( length( $tiled->{'sha256'} ), 64, 'the tiled PDF carries a sha256' );

my $letter = subs::design_sewing_tiled_pdf( $doc, size => 'letter' );
is( $letter->{'page_size'}, 'letter', 'the Letter page is selectable' );
is( $letter->{'printable_width_mm'}, 195.9, 'the Letter printable tile is 195.9 mm wide (215.9 - 20)' );
is( $letter->{'printable_height_mm'}, 251.4, 'the Letter printable tile is 251.4 mm tall (279.4 - 8 - 20)' );
is( $letter->{'cols'}, 2, 'the Letter tiling is 2 columns' );
is( $letter->{'rows'}, 3, 'the Letter tiling is 3 rows' );
is( $letter->{'pages'}, 6, 'the Letter tiled PDF has 6 pages' );

my $zero_ov = subs::design_sewing_tiled_pdf( $doc, overlap_mm => 0 );
is( $zero_ov->{'overlap_mm'}, 0, 'the overlap can be set to zero' );
is( $zero_ov->{'step_x_mm'}, 190, 'a zero overlap steps a full 190 mm column' );
is( $zero_ov->{'step_y_mm'}, 269, 'a zero overlap steps a full 269 mm row' );
is( $zero_ov->{'cols'}, 2, 'a zero overlap still tiles 290 mm into 2 columns' );
is( $zero_ov->{'rows'}, 3, 'a zero overlap still tiles 631.2 mm into 3 rows' );
{
	my $tiny = { entities => [ { type => 'piece', id => 'p1', props => { name => 'patch', block => 'bag', outline => [ { x => 0, y => 0 }, { x => 50, y => 0 }, { x => 50, y => 50 }, { x => 0, y => 50 } ], seam_allowance_mm => 0, cut_count => 1, fold => 'none' }, relations => [] } ] };
	my $t = subs::design_sewing_tiled_pdf($tiny);
	is( $t->{'cols'}, 1, 'a small pattern fits one column' );
	is( $t->{'rows'}, 1, 'a small pattern fits one row' );
	is( $t->{'pages'}, 1, 'a small pattern is a single page' );
	my $sv = subs::design_sewing_export_svg($tiny);
	is( $sv->{'width_mm'}, 70, 'a 50 mm piece is 70 mm wide in the SVG (50 + 2 x 10 pad)' );
	is( $sv->{'height_mm'}, 70, 'a 50 mm piece is 70 mm tall in the SVG' );
}

# --- 3D preview ---------------------------------------------------------------
my $pv = subs::design_sewing_preview3d($doc);
ok( $pv->{'ok'}, 'the 3D preview builds' );
is( $pv->{'label'}, 'Visual preview, not a fit guarantee', 'the preview carries the not-a-fit-guarantee label' );
like( $pv->{'note'}, qr/static approximate drape/, 'the preview note says it is a static approximate drape' );
is( $pv->{'guarantee'}, 0, 'the preview declares no fit guarantee' );
is( scalar @{ $pv->{'mannequin'}{'parts'} }, 8, 'the mannequin has eight body parts' );
is( scalar @{ $pv->{'pieces'} }, 2, 'the preview fits both pieces' );
is( $pv->{'pieces'}[0]{'placement'}, 'torso front', 'the front piece wraps the torso front' );
is( $pv->{'pieces'}[1]{'placement'}, 'torso back', 'the back piece wraps the torso back' );
is( $pv->{'measurements'}{'height_mm'}, 1750, 'the preview reads the height measurement' );
is( $pv->{'bounds'}{'max'}[1], 1750, 'the mannequin reaches the measured height' );
ok( $pv->{'triangle_count'} > 100 && $pv->{'vertex_count'} > 100, 'the preview has a real mesh' );
ok( ref $pv->{'pieces'}[0]{'vertices'} eq 'ARRAY' && ref $pv->{'pieces'}[0]{'triangles'} eq 'ARRAY', 'a fitted piece carries its vertices and triangles' );
{
	my $tr = shirt_doc();
	my $td = subs::design_sewing_draft( $tr, block => 'trousers' );
	$tr->{'entities'} = $td->{'entities'};
	my $tp = subs::design_sewing_preview3d($tr);
	ok( $tp->{'ok'}, 'a trousers design previews too' );
	my @pl = map { $_->{'placement'} } @{ $tp->{'pieces'} };
	ok( grep( { $_ eq 'waist' } @pl ), 'the waistband fits the waist' ) or diag( join( ',', @pl ) );
	ok( grep( { $_ eq 'leg' } @pl ), 'the leg piece fits a leg' );
}

# --- the packet ---------------------------------------------------------------
my $packet = subs::design_sewing_packet($doc);
ok( $packet->{'ok'}, 'the pattern packet builds' );
my %file = map { $_->{'name'} => $_ } @{ $packet->{'files'} };
is( scalar @{ $packet->{'files'} }, 6, 'the packet has six files' );
ok( $file{'pattern_tiled.pdf'} && $file{'pattern.svg'} && $file{'pattern.dxf'} && $file{'pattern.aama'} && $file{'cut_list.csv'} && $file{'instructions.pdf'}, 'the packet carries the tiled PDF, SVG, DXF, AAMA, cut list and instructions' );
is( substr( $file{'pattern_tiled.pdf'}{'data'}, 0, 4 ), '%PDF', 'the packet tiled PDF starts with %PDF' );
is( substr( $file{'instructions.pdf'}{'data'}, 0, 4 ), '%PDF', 'the packet instructions PDF starts with %PDF' );
like( $file{'pattern.svg'}{'data'}, qr/<svg/, 'the packet SVG file carries the SVG' );
like( $file{'pattern.dxf'}{'data'}, qr/\$ACADVER/, 'the packet DXF file carries the DXF header' );
like( $file{'pattern.aama'}{'data'}, qr/\AAAMA\/ASTM-D6673/, 'the packet AAMA file carries its header' );
like( $file{'cut_list.csv'}{'data'}, qr/pc1,front,t-shirt/, 'the packet cut list carries the CSV' );
is( $packet->{'packet'}{'title'}, 'Test shirt - pattern packet', 'the packet title names the design' );
is( $packet->{'packet'}{'units'}, 'mm', 'the packet is in mm' );
is( scalar @{ $packet->{'packet'}{'contents'} }, 6, 'the packet lists its six contents' );
ok( grep( { $_ =~ /not a fit guarantee/i } @{ $packet->{'packet'}{'assumptions'} || [] } ), 'the packet carries the not-a-fit-guarantee assumption' );
is( $packet->{'document'}{'exports'}[0]{'kind'}, 'pattern_packet', 'the packet records a pattern_packet export on the design' );
my $again = subs::design_sewing_packet($packet->{'document'});
is( scalar @{ $again->{'document'}{'exports'} }, 1, 'rebuilding the packet replaces its export entry' );

# --- dispatcher ops and JSON round trip -------------------------------------------
my $h_svg = subs::design_sewing_handle( { op => 'export_svg', document => $doc } );
ok( $h_svg->{'ok'} && $h_svg->{'filename'} eq 'pattern.svg', 'handle export_svg answers the SVG file' );
ok( subs::design_sewing_handle( { op => 'export_dxf', document => $doc } )->{'ok'}, 'handle export_dxf answers' );
ok( subs::design_sewing_handle( { op => 'export_aama', document => $doc } )->{'ok'}, 'handle export_aama answers' );
ok( subs::design_sewing_handle( { op => 'cut_list', document => $doc } )->{'totals'}{'total_cut_count'} == 4, 'handle cut_list answers the totals' );
ok( subs::design_sewing_handle( { op => 'instructions', document => $doc } )->{'ok'}, 'handle instructions answers' );
ok( subs::design_sewing_handle( { op => 'preview3d', document => $doc } )->{'label'}, 'handle preview3d answers the labelled preview' );
my $h_tiled = subs::design_sewing_handle( { op => 'tiled_pdf', document => $doc } );
ok( $h_tiled->{'ok'} && $h_tiled->{'encoding'} eq 'base64' && $h_tiled->{'mime'} eq 'application/pdf', 'handle tiled_pdf answers a base64 PDF' );
is( substr( decode_base64( $h_tiled->{'data'} // '' ), 0, 4 ), '%PDF', 'the handle tiled PDF decodes to a %PDF' );
my $h_packet = subs::design_sewing_handle( { op => 'packet', document => $doc } );
ok( $h_packet->{'ok'} && scalar @{ $h_packet->{'files'} } == 6, 'handle packet answers the six files' );
my ($tiled_row) = grep { $_->{'name'} eq 'pattern_tiled.pdf' } @{ $h_packet->{'files'} };
ok( $tiled_row && $tiled_row->{'encoding'} eq 'base64', 'handle packet base64-encodes its tiled PDF' );
is( substr( decode_base64( $tiled_row->{'data'} // '' ), 0, 4 ), '%PDF', 'the packet tiled PDF decodes to a %PDF' );
ok( !subs::design_sewing_handle( { op => 'bogus' } )->{'ok'}, 'an unknown sewing op is still refused' );
my $rt = subs::design_sewing_normalise( decode_json( encode_json( $packet->{'document'} ) ) );
is_deeply( $rt, subs::design_sewing_normalise( $packet->{'document'} ), 'the design with its packet export survives a JSON round trip' );

# --- JS, Loader, help and docs pins ------------------------------------------------
my $js = read_file("$root/public/js/manager/design/packs/sewing.js");
my $loader = read_file("$root/lib/JawnOS/Domain/Loader.pm");
my $help = read_file("$root/perl/help/topics_apps.pl");
my $roadmap = read_file("$root/docs/design-roadmap.md");

like( $js, qr/designSewingAddButton\('Packet', 'sewing_packet'/, 'the Sewing pack adds a Packet button' );
like( $js, qr/designSewingAddButton\('Cut list', 'sewing_cutlist'/, 'the Sewing pack adds a Cut list button' );
like( $js, qr/designSewingAddButton\('3D preview', 'sewing_preview3d'/, 'the Sewing pack adds a 3D preview button' );
like( $js, qr/op: 'packet'/, 'the pack builds the packet' );
like( $js, qr/op: 'cut_list'/, 'the pack downloads the cut list' );
like( $js, qr/op: 'preview3d'/, 'the pack asks for the 3D preview' );
like( $js, qr/function designSewingPreviewDraw\(/, 'the pack draws the preview canvas' );
like( $js, qr/res\.label \|\| designSewingT\('Visual preview, not a fit guarantee'\)/, 'the preview shows the not-a-fit-guarantee label' );
like( $js, qr/'pattern_tiled_pdf'/, 'the pack declares the tiled PDF exporter' );
like( $js, qr/'instructions_pdf'/, 'the pack declares the instructions PDF exporter' );

like( $loader, qr/JawnOS::Domain::Design::Pack::SewingOutput' for qw\([^)]*design_sewing_export_svg[^)]*design_sewing_tiled_pdf[^)]*design_sewing_preview3d[^)]*design_sewing_packet/s, 'the Loader maps the sewing output subs' );

my ($topic) = $help =~ /(\$topic\{'design'\} = \{.*?\n\t\};\n)/s;
ok( defined $topic, 'the Design help topic exists' );
like( $topic // '', qr/Packet builds the pattern packet/, 'the Design help topic explains the pattern packet' );
like( $topic // '', qr/tiled A4 or Letter PDF/, 'the help names the tiled A4/Letter PDF' );
like( $topic // '', qr/100 mm scale check bar/, 'the help names the 100 mm scale check bar' );
like( $topic // '', qr/AAMA\/ASTM D6673-style/, 'the help names the AAMA/ASTM D6673-style file' );
like( $topic // '', qr/not a fit guarantee/, 'the help says the 3D preview is not a fit guarantee' );
like( $roadmap, qr/SewingOutput\.pm/, 'docs/design-roadmap.md records the SewingOutput module' );
like( $roadmap, qr/design_sewing_tiled_pdf/, 'docs/design-roadmap.md records the tiled PDF builder' );
like( $roadmap, qr/design_sewing_preview3d/, 'docs/design-roadmap.md records the 3D preview builder' );

done_testing();
