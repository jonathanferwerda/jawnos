# tests-for: lib/JawnOS/Domain/Design/Pack/Sewing.pm lib/JawnOS/Domain/Loader.pm public/js/manager/design/packs/sewing.js lib/JawnOS/Controller/manager_design.pm lib/JawnOS/Routes/manager_design.pm perl/help/topics_apps.pl docs/design-roadmap.md
# covers:    Design slice 13: sewing pack schema, measurements, block drafting
#            golden numbers, seam-allowance polygon offset, piece editing, seams,
#            rules (seam mismatch, allowance too wide, missing grainline/label,
#            fabric estimate), snap, round trip and the route/JS pin.

use strict;
use warnings;
use utf8;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);
use JSON::PP qw(encode_json decode_json);
use RepoSource;

my $root = repo_root();
do "$root/lib/JawnOS/Domain/Design/Sketch.pm" or die "Sketch.pm: $@";
do "$root/lib/JawnOS/Domain/Design/Pack/Sewing.pm" or die "Sewing.pm: $@";
do "$root/lib/JawnOS/Domain/Design.pm" or die "Design.pm: $@";

sub near { my ($a, $b, $tol) = @_; return abs( $a - $b ) <= ( $tol // 1e-4 ) }

# --- schema and blocks -------------------------------------------------------
my $schema = subs::design_sewing_schema();
is($schema->{'id'}, 'sewing', 'the sewing pack id is sewing');
my $valid = subs::design_pack_validate($schema);
ok($valid->{'ok'}, 'the sewing pack declaration passes the kernel pack contract')
	or diag('errors: ' . join('; ', @{ $valid->{'errors'} || [] }));
my $blocks = subs::design_sewing_blocks();
is_deeply([ map { $_->{'id'} } @{$blocks} ], [ 't-shirt', 'trousers', 'backpack', 'bag' ], 'the pack offers the four blocks');
my $def = subs::design_sewing_default_measurements();
is($def->{'chest_mm'}, 960, 'the default chest is 960 mm');
is($def->{'ease_mm'}, 40, 'the default ease is 40 mm');

# --- measurements ------------------------------------------------------------
my $doc = { entities => [] };
my $m = subs::design_sewing_set_measurement($doc, chest_mm => 1000, waist_mm => 820, ease_mm => 50);
ok($m->{'ok'}, 'measurements can be set');
is($m->{'measurement'}{'chest_mm'}, 1000, 'the chest measurement is stored');
is($m->{'measurement'}{'ease_mm'}, 50, 'the ease is stored');
$doc->{'entities'} = $m->{'entities'};
my $m2 = subs::design_sewing_set_measurement($doc, chest_mm => 1111);
is($m2->{'measurement'}{'chest_mm'}, 1111, 'a second set updates the profile');
is($m2->{'measurement'}{'waist_mm'}, 820, 'the other measurements are kept');

# --- block drafting: golden numbers --------------------------------------------
my $d = subs::design_sewing_draft({ entities => [] }, block => 't-shirt');
ok($d->{'ok'}, 'the t-shirt block drafts');
is_deeply($d->{'ids'}, [ 'pc1', 'pc2' ], 'the t-shirt drafts a front and a back piece (pc1, pc2)');
my ( $front, $back ) = @{ $d->{'pieces'} };
is($front->{'props'}{'name'}, 'front', 'the first piece is the front');
is($back->{'props'}{'name'}, 'back', 'the second piece is the back');
my $fo = $front->{'props'}{'outline'};
is(scalar @{$fo}, 7, 'the t-shirt front outline has seven points (shoulders, neck and hem)');
ok(near( $fo->[0]{'y'}, 28.8 ), 'the shoulder drop is chest * 0.03 (28.8 mm)');
ok(near( $fo->[1]{'x'}, 82.5 ), 'the neck left is chest/4 + ease/2 over two minus neck/4 over two (82.5 mm)');
ok(near( $fo->[2]{'y'}, 28.8 + 95 ), 'the front neck depth is neck * 0.25 (95 mm below the shoulder)');
ok(near( $fo->[4]{'x'}, 260 ), 'the front width is chest/4 + ease/2 (260 mm)');
ok(near( $fo->[5]{'y'}, 630 ), 'the body length is height * 0.36 (630 mm)');
my $bo = $back->{'props'}{'outline'};
ok(near( $bo->[2]{'y'}, 28.8 + 38 ), 'the back neck depth is neck * 0.10 (38 mm below the shoulder)');
is($front->{'props'}{'cut_count'}, 2, 'the front is cut twice');
is($front->{'props'}{'seam_allowance_mm'}, 15, 'the drafted piece starts with a 15 mm seam allowance');
ok(ref $front->{'props'}{'grainline'} eq 'HASH' && $front->{'props'}{'grainline'}{'from'} && $front->{'props'}{'grainline'}{'to'}, 'the piece carries a grainline');
like($front->{'props'}{'labels'}[0]{'text'} // '', qr/t-shirt front/, 'the piece carries a label');
ok(scalar @{ $front->{'props'}{'notches'} } >= 1, 'the piece carries notches');

my $t = subs::design_sewing_draft({ entities => [] }, block => 'trousers');
is(scalar @{ $t->{'pieces'} }, 2, 'trousers draft a waistband and a leg');
my $wb = $t->{'pieces'}[0]{'props'}{'outline'};
my $leg = $t->{'pieces'}[1]{'props'}{'outline'};
ok(near( $wb->[1]{'x'}, 420 ), 'the waistband length is waist/2 + ease/2 (420 mm)');
ok(near( $wb->[2]{'y'}, 40 ), 'the waistband is 40 mm tall');
ok(near( $leg->[1]{'x'}, 265 ), 'the leg width is hip/4 + ease/2 (265 mm)');
ok(near( $leg->[2]{'y'}, 780 ), 'the leg length is the inseam (780 mm)');

my $b = subs::design_sewing_draft({ entities => [] }, block => 'backpack');
is(scalar @{ $b->{'pieces'} }, 3, 'the backpack drafts two panels and a gusset');
ok(near( $b->{'pieces'}[0]{'props'}{'outline'}[1]{'x'}, 340 ), 'the panel width is chest/3 + ease/2 (340 mm)');
ok(near( $b->{'pieces'}[0]{'props'}{'outline'}[2]{'y'}, 490 ), 'the panel height is hip/2 (490 mm)');
ok(near( $b->{'pieces'}[2]{'props'}{'outline'}[1]{'x'}, 122.5 ), 'the gusset width is hip/8 (122.5 mm)');

my $bag = subs::design_sewing_draft({ entities => [] }, block => 'bag');
ok(near( $bag->{'pieces'}[0]{'props'}{'outline'}[1]{'x'}, 530 ), 'the bag width is hip/2 + ease (530 mm)');
ok(near( $bag->{'pieces'}[0]{'props'}{'outline'}[2]{'y'}, 343 ), 'the bag height is hip * 0.35 (343 mm)');

my $bad = subs::design_sewing_draft({ entities => [] }, block => 'spacesuit');
ok(!$bad->{'ok'}, 'an unknown block is refused');
like($bad->{'reason'}, qr/unknown block 'spacesuit'/, 'the refusal names the block');

# --- seam allowance offset geometry ------------------------------------------
my $sq = [ { x => 0, y => 0 }, { x => 100, y => 0 }, { x => 100, y => 100 }, { x => 0, y => 100 } ];
my $off = subs::design_sewing_offset_polygon( $sq, 10 );
is(scalar @{$off}, 4, 'the offset polygon keeps four corners for a square');
ok(near( $off->[0]{'x'}, -10 ) && near( $off->[0]{'y'}, -10 ), 'the first corner moves out by the allowance');
ok(near( $off->[2]{'x'}, 110 ) && near( $off->[2]{'y'}, 110 ), 'the opposite corner moves out by the allowance');
my $off_area = abs( ( $off->[1]{'x'} - $off->[0]{'x'} ) * ( $off->[2]{'y'} - $off->[1]{'y'} ) );
ok(near( $off_area, 14400 ), 'the 10 mm offset square is 120 by 120 mm');
my $shrink = subs::design_sewing_offset_polygon( $sq, -10 );
ok(near( $shrink->[0]{'x'}, 10 ) && near( $shrink->[2]{'x'}, 90 ), 'a negative offset shrinks the polygon');
my $cw = subs::design_sewing_offset_polygon( [ reverse @{$sq} ], 10 );
my %cw_corner = map { sprintf( '%.1f,%.1f', $_->{'x'}, $_->{'y'} ) => 1 } @{$cw};
ok($cw_corner{'-10.0,-10.0'} && $cw_corner{'110.0,110.0'}, 'a clockwise outline offsets outward the same way');

my $tdoc = { entities => $d->{'entities'} };
my $poff = subs::design_sewing_piece_offset( $tdoc, 'pc1' );
ok($poff->{'ok'}, 'a piece offset is computed');
ok($poff->{'cut_area_mm2'} > $poff->{'outline_area_mm2'}, 'the cut outline is larger than the stitch outline');

my $lens = subs::design_sewing_edge_lengths( { entities => $bag->{'entities'} }, 'pc1' );
ok($lens->{'ok'}, 'piece edge lengths are computed');
ok(near( $lens->{'edges'}[0]{'length_mm'}, 530 ), 'the bag top edge is 530 mm');
ok(near( $lens->{'edges'}[1]{'length_mm'}, 343 ), 'the bag side edge is 343 mm');
ok(near( $lens->{'perimeter_mm'}, 1746 ), 'the bag perimeter is 1746 mm');

# --- seams and rules -----------------------------------------------------------
my $good = subs::design_sewing_add_seam( $tdoc, piece_a => 'pc1', edge_a => 5, piece_b => 'pc2', edge_b => 5 );
ok($good->{'ok'}, 'a seam is added');
is($good->{'id'}, 's1', 'the first seam gets id s1');
$tdoc->{'entities'} = $good->{'entities'};
my $rules = subs::design_sewing_rules($tdoc);
my %rule = map { $_->{'id'} => $_ } @{ $rules->{'results'} };
ok($rule{'seam_length_mismatch'}{'passed'}, 'equal seam edges pass the seam rule');
ok($rule{'seam_allowance_too_wide'}{'passed'}, 'a 15 mm allowance on a 260 mm piece passes');
ok($rule{'missing_grainline_label'}{'passed'}, 'a drafted piece has its grainline and label');
ok($rule{'fabric_consumption'}{'passed'}, 'the fabric estimate is reported as info');
like($rule{'fabric_consumption'}{'message'}, qr/estimated fabric: .* m2 of 1500 mm fabric/, 'the fabric rule reports the estimate');
is($rules->{'counts'}{'warnings'}, 0, 'a clean drafted t-shirt has no warnings');

my $mism = subs::design_sewing_add_seam( $tdoc, piece_a => 'pc1', edge_a => 5, piece_b => 'pc2', edge_b => 0 );
$tdoc->{'entities'} = $mism->{'entities'};
my $r_mism = subs::design_sewing_rules($tdoc);
my ($sm) = grep { $_->{'id'} eq 'seam_length_mismatch' } @{ $r_mism->{'results'} };
ok(!$sm->{'passed'}, 'joining a 260 mm hem to an 82.5 mm shoulder edge is flagged');
like($sm->{'message'}, qr/seam s2 joins .* mismatch/, 'the mismatch message names the seam');
ok(scalar @{ $sm->{'refs'} } >= 1, 'the mismatch names the seam reference');

my $doc2 = { entities => $d->{'entities'} };
my $wide = subs::design_sewing_set_piece( $doc2, 'pc1', seam_allowance_mm => 200 );
$doc2->{'entities'} = $wide->{'entities'};
my $r_wide = subs::design_sewing_rules($doc2);
my ($aw) = grep { $_->{'id'} eq 'seam_allowance_too_wide' } @{ $r_wide->{'results'} };
ok(!$aw->{'passed'}, 'a 200 mm allowance on a 260 mm piece is flagged');
like($aw->{'message'}, qr/piece pc1 seam allowance 200\.0 mm is too wide/, 'the allowance message names the piece and the allowance');

my $doc3 = { entities => $d->{'entities'} };
my $logo = subs::design_sewing_set_piece( $doc3, 'pc1', grainline => { from => { x => 10, y => 10 }, to => { x => 10, y => 10 } }, labels => [] );
$doc3->{'entities'} = $logo->{'entities'};
my $r_logo = subs::design_sewing_rules($doc3);
my ($gl) = grep { $_->{'id'} eq 'missing_grainline_label' } @{ $r_logo->{'results'} };
ok(!$gl->{'passed'}, 'a zero-length grainline and no label are flagged');
like($gl->{'message'}, qr/piece pc1 has no grainline/, 'the message names the missing grainline');
like($gl->{'message'}, qr/piece pc1 has no label/, 'the message names the missing label');

# --- fabric estimate, edit, delete, snap, round trip ---------------------------
my $est = subs::design_sewing_fabric_estimate($tdoc);
ok($est->{'ok'}, 'the fabric estimate runs');
is($est->{'fabric_width_mm'}, 1500, 'the default fabric width is 1500 mm');
ok($est->{'length_used_mm'} > 630, 'the lay-out length covers the 630 mm body length');
ok(near( $est->{'consumption_m2'}, 1500 * $est->{'length_used_mm'} / 1e6, 0.01 ), 'consumption is width times length');
my $est2 = subs::design_sewing_fabric_estimate($tdoc);
is_deeply($est, $est2, 'the fabric estimate is deterministic');
my $est_narrow = subs::design_sewing_fabric_estimate($tdoc, fabric_width_mm => 600);
ok($est_narrow->{'length_used_mm'} > $est->{'length_used_mm'}, 'a narrower fabric uses more length');

my $edit = subs::design_sewing_set_piece($tdoc, 'pc1', outline => [ { x => 0, y => 0 }, { x => 100, y => 0 }, { x => 50, y => 80 } ], fold => 'on-fold', cut_count => 1);
ok($edit->{'ok'}, 'a piece outline and fold can be edited');
my ($ep) = grep { $_->{'id'} eq 'pc1' } @{ $edit->{'entities'} };
is(scalar @{ $ep->{'props'}{'outline'} }, 3, 'the piece has its new triangle outline');
is($ep->{'props'}{'fold'}, 'on-fold', 'the piece is cut on the fold');
ok(!subs::design_sewing_set_piece($tdoc, 'pc1', outline => [ { x => 0, y => 0 }, { x => 1, y => 1 } ])->{'ok'}, 'a two-point outline is refused');

my $del = subs::design_sewing_delete($tdoc, 'pc1');
ok($del->{'ok'}, 'a piece can be deleted');
ok(!grep({ ($_->{'id'} // '') eq 'pc1' } @{ $del->{'entities'} }), 'the piece is gone');
ok(!grep({ ($_->{'type'} // '') eq 'seam' } @{ $del->{'entities'} }), 'its seams are gone too');

my $snap = subs::design_sewing_snap( { entities => $bag->{'entities'} }, 1, 2 );
is($snap->{'snap'}{'kind'}, 'endpoint', 'a point near a piece corner snaps to the corner');

my $norm = subs::design_sewing_normalise($tdoc);
my $rt = subs::design_sewing_normalise( decode_json( encode_json($norm) ) );
is_deeply($rt, $norm, 'the sewing document survives a JSON round trip');

# --- dispatcher, route, controller, Loader, JS and help pin --------------------
my $h = subs::design_sewing_handle({ op => 'schema' });
ok($h->{'ok'} && ref $h->{'schema'} eq 'HASH', 'handle schema answers the declaration');
my $hb = subs::design_sewing_handle({ op => 'blocks' });
is(scalar @{ $hb->{'blocks'} }, 4, 'handle blocks lists the four blocks');
my $hm = subs::design_sewing_handle({ op => 'measurements', document => { entities => [] } });
is($hm->{'measurements'}{'chest_mm'}, 960, 'handle measurements answers the defaults');
my $hd = subs::design_sewing_handle({ op => 'draft', block => 't-shirt', document => { entities => [] } });
ok($hd->{'ok'} && $hd->{'ids'}[0] eq 'pc1', 'handle draft answers the new pieces');
my $hr = subs::design_sewing_handle({ op => 'rules', document => $tdoc });
ok($hr->{'ok'} && ref $hr->{'results'} eq 'ARRAY', 'handle rules answers the results');
my $hf = subs::design_sewing_handle({ op => 'fabric', document => $tdoc });
ok($hf->{'ok'} && $hf->{'consumption_m2'} > 0, 'handle fabric answers the estimate');
my $hbad = subs::design_sewing_handle({ op => 'bogus' });
ok(!$hbad->{'ok'}, 'an unknown sewing op is refused');

my $routes = read_file("$root/lib/JawnOS/Routes/manager_design.pm");
my $controller = read_file("$root/lib/JawnOS/Controller/manager_design.pm");
my $loader = read_file("$root/lib/JawnOS/Domain/Loader.pm");
my $js = read_file("$root/public/js/manager/design/packs/sewing.js");
my $help = read_file("$root/perl/help/topics_apps.pl");

like($routes, qr/\[44899, 'post', '\/manager\/design\/sewing', 'action_44899'\]/, 'the sewing route is registered');
like($controller, qr/\bsub\s+action_44899\b/, 'the controller defines action_44899');
like($controller, qr/&subs::design_sewing_handle\(\$req\)/, 'the sewing route calls the sewing dispatcher');
like($loader, qr/JawnOS::Domain::Design::Pack::Sewing' for qw\([^)]*design_sewing_draft[^)]*design_sewing_rules[^)]*design_sewing_handle/s, 'the Loader maps the sewing subs');
like($js, qr/registerDesignPack\('sewing', \{/, 'the sewing pack registers in jawnosDesignPacks');
like($js, qr/url: '\/manager\/design\/sewing'/, 'the pack posts to the sewing route');
like($js, qr/drawSketch: function \(ctx, doc\) \{ designSewingDraw\(ctx, doc\); \}/, 'the pack draws the pieces on the sketch canvas');
like($js, qr/clickSketch: function \(p, ctx\) \{ return designSewingClick\(p, ctx\); \}/, 'the pack handles piece clicks');
like($js, qr/op: 'draft'/, 'the pack drafts blocks');
like($js, qr/op: 'rules'/, 'the pack runs the rules');
like($js, qr/op: 'fabric'/, 'the pack estimates the fabric');

my ($topic) = $help =~ /(\$topic\{'design'\} = \{.*?\n\t\};\n)/s;
ok(defined $topic, 'the Design help topic exists');
like($topic // '', qr/With the Sewing pack chosen/, 'the Design help topic explains the Sewing pack');
like($topic // '', qr/seam length mismatch/i, 'the help names the seam mismatch rule');

done_testing();
