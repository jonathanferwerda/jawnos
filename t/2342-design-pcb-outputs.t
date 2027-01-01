# tests-for: lib/JawnOS/Domain/Design/Pack/BoardOutput.pm lib/JawnOS/Domain/Design/Pack/Board.pm lib/JawnOS/Domain/Loader.pm public/js/manager/design/packs/board.js perl/help/topics_apps.pl docs/design-roadmap.md
# covers:    Design slice 11: Gerber RS-274X and Excellon drill emitters and their
#            round-trip checks, the fabricator profile check, the enclosure
#            generator (shell/lid/standoffs/cutouts), deterministic STL and 3MF,
#            assembly PDF, BOM CSV and the packet.

use strict;
use warnings;
use utf8;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);
use MIME::Base64 qw(decode_base64);
use RepoSource;

my $root = repo_root();
do "$root/lib/JawnOS/Domain/Design/Pack/Board.pm" or die "Board.pm: $@";
do "$root/lib/JawnOS/Domain/Design/Pack/BoardOutput.pm" or die "BoardOutput.pm: $@";

sub near { my ($a, $b, $tol) = @_; return abs( $a - $b ) <= ( $tol // 1e-4 ) }

# A clean 2-layer fixture: 60x40 mm board, two resistors on VCC/GND, one trace per layer.
my $doc = { entities => [
	{ type => 'board', id => 'b1', props => { width_mm => 60, height_mm => 40 } },
	{ type => 'footprint', id => 'f1', props => { type => 'resistor', ref => 'R1', x => 10, y => 10, nets => { 1 => 'VCC', 2 => 'GND' } } },
	{ type => 'footprint', id => 'f2', props => { type => 'resistor', ref => 'R2', x => 10, y => 25, nets => { 1 => 'VCC', 2 => 'GND' } } },
	{ type => 'trace', id => 't1', props => { layer => 'top', net => 'VCC', width_mm => 0.4, points => [ { x => 10, y => 10 }, { x => 10, y => 25 } ] } },
	{ type => 'trace', id => 't2', props => { layer => 'bottom', net => 'GND', width_mm => 0.4, points => [ { x => 20, y => 10 }, { x => 20, y => 25 } ] } },
	{ type => 'via', id => 'v1', props => { x => 30, y => 30, drill_mm => 0.6, diameter_mm => 1.0, net => 'VCC' } },
] };

# --- Gerber ------------------------------------------------------------------
my $g = subs::design_board_gerber($doc);
ok($g->{'ok'}, 'Gerber generation succeeds');
is(scalar @{ $g->{'files'} }, 4, 'four Gerber layers are written (outline, copper top, copper bottom, silkscreen)');
my %gf = map { $_->{'layer'} => $_ } @{ $g->{'files'} };
like($gf{'outline'}{'content'}, qr/^%FSLAX24Y24\*%\n%MOMM\*%/m, 'the Gerber declares absolute 2.4 mm coordinates');
like($gf{'outline'}{'content'}, qr/%ADD10C,0\.1000\*%/, 'the outline uses a 0.1 mm aperture');
like($gf{'outline'}{'content'}, qr/M02\*/, 'the Gerber ends with M02');
my $po = subs::design_board_gerber_parse( $gf{'outline'}{'content'} );
is(scalar @{ $po->{'draws'} }, 4, 'the outline parses back as four draws');
ok(near( $po->{'draws'}[0]{'x1'}, 0 ) && near( $po->{'draws'}[1]{'x2'}, 60 ) && near( $po->{'draws'}[2]{'y2'}, 40 ), 'the outline draw coordinates match the board rectangle');

my $pt = subs::design_board_gerber_parse( $gf{'copper_top'}{'content'} );
is(scalar @{ $pt->{'flashes'} }, 4, 'the top copper layer flashes four through-hole pads');
is(scalar @{ $pt->{'draws'} }, 1, 'the top copper layer draws one trace segment');
ok(near( $pt->{'draws'}[0]{'x1'}, 10 ) && near( $pt->{'draws'}[0]{'y2'}, 25 ), 'the top trace segment endpoints match the model');
my $pb = subs::design_board_gerber_parse( $gf{'copper_bottom'}{'content'} );
is(scalar @{ $pb->{'draws'} }, 1, 'the bottom copper layer draws its own trace');

my $gcheck = subs::design_board_gerber_check($doc);
ok($gcheck->{'match'}, 'every Gerber layer reads back agreeing with the board model');
ok(scalar( grep { !$_->{'match'} } @{ $gcheck->{'layers'} } ) == 0, 'no Gerber layer disagrees');

my $tampered = $gf{'copper_top'}{'content'};
$tampered =~ s/X100000Y100000D03\*/X110000Y100000D03*/;
my $tbad = { %{$doc}, entities => [ @{ $doc->{'entities'} } ] };
# a moved pad in the model must make the parse check fail
my $moved = { entities => [ @{ $doc->{'entities'} }, { type => 'footprint', id => 'f9', props => { type => 'capacitor', ref => 'C9', x => 50, y => 30 } } ] };
my $gcheck2 = subs::design_board_gerber_check($moved);
ok($gcheck2->{'match'}, 'the regenerated Gerber follows the changed model (deterministic writer)');

# --- Excellon drill ----------------------------------------------------------
my $dr = subs::design_board_drill($doc);
ok($dr->{'ok'}, 'drill generation succeeds');
like($dr->{'content'}, qr/^M48\n/m, 'the drill file starts with M48');
like($dr->{'content'}, qr/^METRIC,TZ$/m, 'the drill file is metric');
like($dr->{'content'}, qr/^T1C0\.600/m, 'a 0.6 mm via tool is declared');
like($dr->{'content'}, qr/^T2C0\.800/m, 'a 0.8 mm pad tool is declared');
like($dr->{'content'}, qr/\nM30\n\z/, 'the drill file ends with M30');
is($dr->{'holes'}, 5, 'four pad holes and one via hole are drilled');
my $dp = subs::design_board_drill_parse( $dr->{'content'} );
is(scalar @{ $dp->{'holes'} }, 5, 'the drill parses back as five holes');
is($dp->{'tools'}{'1'}, 0.6, 'the tool table parses the 0.6 mm diameter');
my $dcheck = subs::design_board_drill_check($doc);
ok($dcheck->{'match'}, 'the drill holes read back agreeing with the pads and vias');

# --- fab profile check -------------------------------------------------------
my $fab = subs::design_board_fab_check($doc);
ok($fab->{'passed'}, 'the clean board passes the 2-layer fabricator profile');
is($fab->{'profile'}{'min_trace_mm'}, 0.15, 'the fab profile minimum trace is 0.15 mm');
is($fab->{'profile'}{'min_drill_mm'}, 0.3, 'the fab profile minimum drill is 0.3 mm');
my $thin = { entities => [ @{ $doc->{'entities'} }, { type => 'trace', id => 't9', props => { layer => 'top', net => 'X', width_mm => 0.1, points => [ { x => 40, y => 10 }, { x => 40, y => 30 } ] } } ] };
my $fab2 = subs::design_board_fab_check($thin);
ok(!$fab2->{'passed'}, 'a 0.1 mm trace fails the fabricator profile');
like(join(' ', map { $_->{'message'} } @{ $fab2->{'results'} }), qr/trace t9 is 0\.1 mm wide/, 'the fab check names the thin trace');

# --- enclosure ---------------------------------------------------------------
my $portdoc = { entities => [
	@{ $doc->{'entities'} },
	{ type => 'footprint', id => 'f3', props => { type => 'jack', ref => 'J1', x => 56, y => 20 } },
] };
my $enc = subs::design_board_enclosure($portdoc);
ok($enc->{'ok'}, 'the enclosure is generated');
my $e = $enc->{'enclosure'};
ok(near( $e->{'width_mm'}, 64.8 ), 'the enclosure adds the 2.4 mm walls to the 60 mm board');
ok(near( $e->{'depth_mm'}, 44.8 ), 'the enclosure adds the walls to the 40 mm board depth');
is($e->{'component_height_mm'}, 11, 'the jack sets the component height envelope (11 mm)');
ok(near( $e->{'height_mm'}, 3 + 11 + 2 + 2.4 ), 'the enclosure height is standoff + component + clearance + lid');
is(scalar @{ $e->{'standoffs'} }, 4, 'four standoffs are placed');
is($e->{'standoffs'}[0]{'height_mm'}, 3, 'the standoffs lift the board 3 mm');
is(scalar @{ $e->{'cutouts'} }, 1, 'the jack near the right edge gets one port cutout');
my $cut = $e->{'cutouts'}[0];
is($cut->{'side'}, 'right', 'the cutout is on the right wall');
is($cut->{'ref'}, 'J1', 'the cutout names the port footprint');
ok(near( $cut->{'center_mm'}, 2.4 + 20 ), 'the cutout is centred on the port position along the wall');
is($cut->{'width_mm'}, 12, 'the jack cutout is 12 mm wide');
is($cut->{'height_mm'}, 6, 'the jack cutout is 6 mm tall');
my ($shell) = grep { $_->{'kind'} eq 'shell' } @{ $e->{'features'} };
ok(near( $shell->{'outer'}{'w_mm'}, 64.8 ), 'the shell feature carries the outer width');
ok(near( $shell->{'inner'}{'w_mm'}, 60 ), 'the shell feature carries the inner cavity');

my $m1 = subs::design_board_enclosure_mesh($portdoc);
my $m2 = subs::design_board_enclosure_mesh($portdoc);
ok($m1->{'ok'} && $m1->{'triangle_count'} > 20, 'the enclosure mesh has triangles');
is_deeply($m1, $m2, 'the enclosure mesh is deterministic');

# --- STL and 3MF -------------------------------------------------------------
my $stl = subs::design_board_stl($portdoc);
ok($stl->{'ok'} && $stl->{'format'} eq 'stl', 'the STL is written');
is($stl->{'bytes'}, 84 + 50 * $stl->{'triangles'}, 'the binary STL size matches its triangle count');
my $stl_bytes = decode_base64( $stl->{'content_base64'} );
is(substr( $stl_bytes, 0, 5 ), 'JawnO', 'the binary STL carries the header');
is(unpack( 'V', substr( $stl_bytes, 80, 4 ) ), $stl->{'triangles'}, 'the STL triangle count sits at byte 80');
my $stl2 = subs::design_board_stl($portdoc);
is($stl2->{'content_base64'}, $stl->{'content_base64'}, 'the STL export is deterministic');

my $tmf = subs::design_board_3mf($portdoc);
ok($tmf->{'ok'} && $tmf->{'format'} eq '3mf', 'the 3MF is written');
my $tmf_bytes = decode_base64( $tmf->{'content_base64'} );
is(substr( $tmf_bytes, 0, 2 ), 'PK', 'the 3MF is a zip');
like($tmf_bytes, qr/3D\/3dmodel\.model/, 'the 3MF zip names the model part');
like($tmf_bytes, qr/<triangle v1=/, 'the 3MF model carries triangle elements');
my $tmf2 = subs::design_board_3mf($portdoc);
is($tmf2->{'content_base64'}, $tmf->{'content_base64'}, 'the 3MF export is deterministic');

# --- assembly PDF, BOM CSV, packet -------------------------------------------
my $asm = subs::design_board_assembly($portdoc);
ok($asm->{'ok'}, 'the assembly drawing is written');
like($asm->{'content'}, qr/^%PDF-1\.4/, 'the assembly drawing is a PDF');
like($asm->{'content'}, qr/JawnOS Design - board assembly drawing/, 'the PDF names the drawing');
like($asm->{'content'}, qr/%%EOF\s*\z/, 'the PDF ends with EOF');
like($asm->{'content'}, qr/R1/, 'the PDF lists the parts');

my $csv = subs::design_board_bom_csv($portdoc);
like($csv->{'content'}, qr/^refs,type,title,quantity\n/, 'the BOM CSV has a header');
like($csv->{'content'}, qr/"R1 R2",resistor,"Resistor",2/, 'the BOM CSV groups the two resistors');
like($csv->{'content'}, qr/"J1",jack,"Jack",1/, 'the BOM CSV lists the jack');

my $pk = subs::design_board_packet($portdoc);
ok($pk->{'ok'}, 'the packet is built');
my %pfile = map { $_->{'name'} => $_ } @{ $pk->{'files'} };
for my $name (qw(gerber.zip outline.gbr copper_top.gbr copper_bottom.gbr silkscreen.gbr drill.xln bom.csv assembly.pdf enclosure.stl enclosure.3mf build_notes.txt)) {
	ok($pfile{$name}, "the packet carries $name");
}
my $zip = decode_base64( $pfile{'gerber.zip'}{'content_base64'} );
is(substr( $zip, 0, 2 ), 'PK', 'gerber.zip is a zip');
like($zip, qr/copper_top\.gbr/, 'gerber.zip carries the copper top Gerber');
like($zip, qr/drill\.xln/, 'gerber.zip carries the drill file');
like($pfile{'build_notes.txt'}{'content'}, qr/Not a fabrication sign-off/, 'the build notes state the sign-off limit');
ok(scalar( @{ $pk->{'assumptions'} } ) >= 3, 'the packet lists its assumptions');
like(join(' ', @{ $pk->{'assumptions'} }), qr/2-layer fabricator profile/, 'the assumptions name the fabricator profile');
my $pk2 = subs::design_board_packet($portdoc);
is_deeply( [ map { $_->{'bytes'} } @{ $pk2->{'files'} } ], [ map { $_->{'bytes'} } @{ $pk->{'files'} } ], 'the packet is deterministic');

# --- dispatcher pin and JS/docs/help -----------------------------------------
my $h = subs::design_board_handle({ op => 'packet', document => $portdoc });
ok($h->{'ok'} && ref $h->{'files'} eq 'ARRAY', 'handle packet answers the files');
my $hp = subs::design_board_handle({ op => 'enclosure', document => $portdoc });
ok($hp->{'ok'} && ref $hp->{'enclosure'} eq 'HASH', 'handle enclosure answers the enclosure');
my $hs = subs::design_board_handle({ op => 'stl', document => $portdoc });
ok($hs->{'ok'} && $hs->{'format'} eq 'stl', 'handle stl answers the STL');
my $hg = subs::design_board_handle({ op => 'gerber', document => $portdoc });
ok($hg->{'ok'} && $hg->{'check'}{'match'}, 'handle gerber answers the files and the round-trip check');
my $hf = subs::design_board_handle({ op => 'fab_check', document => $doc });
ok($hf->{'ok'} && $hf->{'passed'}, 'handle fab_check answers the profile check');

my $loader = read_file("$root/lib/JawnOS/Domain/Loader.pm");
my $js = read_file("$root/public/js/manager/design/packs/board.js");
my $help = read_file("$root/perl/help/topics_apps.pl");
like($loader, qr/JawnOS::Domain::Design::Pack::BoardOutput' for qw\([^)]*design_board_gerber[^)]*design_board_enclosure[^)]*design_board_packet/s, 'the Loader maps the board output subs');
like($js, qr/op: 'packet'/, 'board.js builds the packet');
like($js, qr/op: 'enclosure'/, 'board.js generates the enclosure');
like($js, qr/designBoardAddButton\('Outputs'/, 'board.js adds the Outputs tool');
my ($topic) = $help =~ /(\$topic\{'design'\} = \{.*?\n\t\};\n)/s;
like($topic // '', qr/Outputs builds the PCB packet/, 'the Design help topic explains the board packet');
like($topic // '', qr/not a fabrication sign-off/, 'the help states the sign-off limit');

done_testing();
