# tests-for: lib/JawnOS/Domain/Design/Pack/House.pm lib/JawnOS/Domain/Loader.pm public/js/manager/design/packs/house.js public/js/manager/design/01_sketch.js lib/JawnOS/Controller/manager_design.pm lib/JawnOS/Routes/manager_design.pm perl/help/topics_apps.pl docs/design-roadmap.md
# covers:    Design slice 7: the house pack schema (walls, openings, storeys),
#            room detection from closed wall faces, areas in the design unit,
#            the advisory rules, snap/equal spacing/dimensions and the route/JS pin.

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
do "$root/lib/JawnOS/Domain/Design/Pack/House.pm" or die "House.pm: $@";
do "$root/lib/JawnOS/Domain/Design.pm" or die "Design.pm: $@";

sub near { my ($a, $b, $tol) = @_; return abs($a - $b) <= ($tol // 1e-4) }

sub add_wall {
	my ($doc, $x1, $y1, $x2, $y2, %a) = @_;
	return subs::design_house_add_wall($doc, from => { x => $x1, y => $y1 }, to => { x => $x2, y => $y2 }, %a);
}

# --- schema and pack contract ------------------------------------------------
my $schema = subs::design_house_schema();
is($schema->{'id'}, 'house', 'the house pack id is house');
is_deeply($schema->{'primitives'}, [qw(geometry mass_cg beam_deflection lumped_thermal)], 'the pack declares kernel primitives');
is_deeply($schema->{'views'}, [qw(sketch view3d sheet)], 'the pack declares its views');
my $valid = subs::design_pack_validate($schema);
ok($valid->{'ok'}, 'the house pack declaration passes the kernel pack contract')
	or diag('errors: ' . join('; ', @{ $valid->{'errors'} || [] }));

# --- walls, openings and storeys in the document entity graph ----------------
my $doc = { entities => [] };
my $w1 = add_wall($doc, 0, 0, 6000, 0, kind => 'exterior');
ok($w1->{'ok'}, 'a wall is added');
is($w1->{'id'}, 'w1', 'the first wall gets id w1');
$doc->{'entities'} = $w1->{'entities'};
is($w1->{'entities'}[0]{'props'}{'thickness_mm'}, 100, 'a wall defaults to 100 mm thick');
is($w1->{'entities'}[0]{'props'}{'height_mm'}, 2700, 'a wall defaults to 2700 mm high');
my $zero = subs::design_house_add_wall($doc, from => { x => 0, y => 0 }, to => { x => 0, y => 0 });
ok(!$zero->{'ok'}, 'a zero-length wall is refused');

# --- room detection: one rectangle, then a split into two rooms ---------------
for my $seg ( [ 6000, 0, 6000, 4000 ], [ 6000, 4000, 0, 4000 ], [ 0, 4000, 0, 0 ] ) {
	my $r = add_wall($doc, $seg->[0], $seg->[1], $seg->[2], $seg->[3], kind => 'exterior');
	$doc->{'entities'} = $r->{'entities'};
}
my $det = subs::design_house_rooms($doc);
is(scalar @{ $det->{'rooms'} }, 1, 'a closed rectangle of walls is one room');
ok(near( $det->{'rooms'}[0]{'area_mm2'} / 1e6, 24, 1e-6 ), 'the room area is 24 m2');
is(scalar @{ $det->{'open_ends'} }, 0, 'a closed rectangle has no open wall ends');

my $split = add_wall($doc, 3000, 0, 3000, 4000);
$doc->{'entities'} = $split->{'entities'};
my $det2 = subs::design_house_rooms($doc);
is(scalar @{ $det2->{'rooms'} }, 2, 'a middle wall meeting the outer walls at T-junctions splits the rectangle into two rooms');
my @areas = sort { $a <=> $b } map { sprintf( '%.3f', $_->{'area_mm2'} / 1e6 ) } @{ $det2->{'rooms'} };
is_deeply(\@areas, [ '12.000', '12.000' ], 'each half room is 12 m2');

# areas in the design's display unit
my $cm = subs::design_house_areas($doc, unit => 'cm');
is($cm->{'rooms'}[0]{'text'}, '120000 cm²', 'a 12 m2 room reads 120000 cm² in centimetres');
is($cm->{'total_text'}, '240000 cm²', 'the total area is 240000 cm²');
my $mm = subs::design_house_areas($doc, unit => 'mm');
is($mm->{'rooms'}[0]{'text'}, '12000000 mm²', 'the same room reads 12000000 mm² in millimetres');
my $inch = subs::design_house_areas($doc, unit => 'in');
ok(near( $inch->{'rooms'}[0]{'area_m2'}, 12, 1e-6 ), 'the area keeps its square metres whatever the display unit');

# --- openings and the advisory rules ----------------------------------------
my $door = subs::design_house_add_opening($doc, wall => 'w1', kind => 'door', width_mm => 900);
ok($door->{'ok'}, 'a door is added to a wall');
is($door->{'id'}, 'o1', 'the first opening gets id o1');
$doc->{'entities'} = $door->{'entities'};
is($door->{'opening'}{'props'}{'height_mm'}, 2100, 'a door defaults to 2100 mm high');
is($door->{'opening'}{'props'}{'offset_mm'}, 2550, 'a door with no offset is centred on the wall (6000-900)/2');
my $win = subs::design_house_add_opening($doc, wall => 'w1', kind => 'window', width_mm => 1200);
ok($win->{'ok'}, 'a window is added');
is($win->{'opening'}{'props'}{'sill_mm'}, 900, 'a window defaults to a 900 mm sill');

my $rules = subs::design_house_rules($doc);
is($rules->{'counts'}{'passed'}, 4, 'a clean plan passes every advisory rule');
is($rules->{'counts'}{'errors'}, 0, 'a clean plan has no rule errors');

# opening wider than its wall
my $wide = subs::design_house_add_opening($doc, wall => 'w1', width_mm => 7000);
$doc->{'entities'} = $wide->{'entities'};
my $r_wide = subs::design_house_rules($doc);
my ($ow) = grep { $_->{'id'} eq 'opening_wider_than_wall' } @{ $r_wide->{'results'} };
ok(!$ow->{'passed'}, 'an opening wider than its wall is flagged');
like($ow->{'message'}, qr/opening \S+ is 7000 mm wide but wall w1 is only 6000 mm long/, 'the message names the opening, the width and the wall');
is($ow->{'severity'}, 'error', 'the opening rule is an error');

# opening past the end of its wall
my $past = subs::design_house_add_opening($doc, wall => 'w1', kind => 'door', width_mm => 900, offset_mm => 5500);
$doc->{'entities'} = $past->{'entities'};
my $r_past = subs::design_house_rules($doc);
($ow) = grep { $_->{'id'} eq 'opening_wider_than_wall' } @{ $r_past->{'results'} };
like($ow->{'message'}, qr/extends past wall w1/, 'an opening extending past the wall end is flagged');

# wall with no thickness
my $thin = subs::design_house_set_wall($doc, 'w2', thickness_mm => 0);
$doc->{'entities'} = $thin->{'entities'};
my $r_thin = subs::design_house_rules($doc);
my ($nt) = grep { $_->{'id'} eq 'wall_no_thickness' } @{ $r_thin->{'results'} };
ok(!$nt->{'passed'}, 'a wall with no thickness is flagged');
like($nt->{'message'}, qr/wall w2 has no thickness/, 'the message names the wall');

# open wall chain
my $open_doc = { entities => [] };
my $ow1 = add_wall($open_doc, 0, 0, 4000, 0); $open_doc->{'entities'} = $ow1->{'entities'};
my $ow2 = add_wall($open_doc, 4000, 0, 4000, 3000); $open_doc->{'entities'} = $ow2->{'entities'};
my $ow3 = add_wall($open_doc, 4000, 3000, 0, 3000); $open_doc->{'entities'} = $ow3->{'entities'};
my $r_open = subs::design_house_rules($open_doc);
my ($op) = grep { $_->{'id'} eq 'open_room' } @{ $r_open->{'results'} };
ok(!$op->{'passed'}, 'an open wall chain is flagged');
like($op->{'message'}, qr/open end/, 'the open-room message names the open end');
is($op->{'severity'}, 'warning', 'the open-room rule is a warning');

# storey height outside the configured range
my $st = { entities => [ { type => 'storey', id => 's1', props => { name => 'Ground', elevation_mm => 0, height_mm => 1800 } } ] };
my $r_st = subs::design_house_rules($st);
my ($sh) = grep { $_->{'id'} eq 'storey_height_range' } @{ $r_st->{'results'} };
ok(!$sh->{'passed'}, 'a storey height outside the usual range is flagged');
like($sh->{'message'}, qr/storey s1 is 1800 mm high; expected 2100 to 4000 mm/, 'the message states the height and range');
my $r_st2 = subs::design_house_rules($st, min_storey_height_mm => 1500, max_storey_height_mm => 2000);
($sh) = grep { $_->{'id'} eq 'storey_height_range' } @{ $r_st2->{'results'} };
ok($sh->{'passed'}, 'the storey range can be configured');

# --- snap, dimensions, equal spacing, delete, round trip --------------------
my $plan = { entities => [] };
for my $seg ( [ 0, 0, 4000, 0 ], [ 4000, 0, 4000, 3000 ], [ 4000, 3000, 0, 3000 ], [ 0, 3000, 0, 0 ] ) {
	my $r = add_wall($plan, @$seg, kind => 'exterior'); $plan->{'entities'} = $r->{'entities'};
}
my $snap = subs::design_house_snap($plan, 3950, 80);
is($snap->{'snap'}{'kind'}, 'endpoint', 'a point near a wall corner snaps to the corner');
ok(near($snap->{'snap'}{'x'}, 4000) && near($snap->{'snap'}{'y'}, 0), 'the corner snap has the corner coordinates');
my $grid = subs::design_house_snap({ entities => [] }, 1040, 620);
is($grid->{'snap'}{'kind'}, 'grid', 'an empty plan snaps to the 100 mm grid');
is($grid->{'snap'}{'x'}, 1000, 'the grid snap rounds to 100 mm');

my $dims = subs::design_house_dimensions($plan, unit => 'cm');
my ($wdim) = grep { $_->{'kind'} eq 'wall' && $_->{'id'} eq 'w1' } @{ $dims->{'dimensions'} };
is($wdim->{'text'}, '400 cm', 'a 4000 mm wall reads 400 cm');
my ($adim) = grep { $_->{'kind'} eq 'area' } @{ $dims->{'dimensions'} };
is($adim->{'text'}, '120000 cm²', 'the room dimension carries the area text');

my $e1 = subs::design_house_add_opening($plan, wall => 'w1', kind => 'door', width_mm => 900);
$plan->{'entities'} = $e1->{'entities'};
my $e2 = subs::design_house_add_opening($plan, wall => 'w1', width_mm => 900);
$plan->{'entities'} = $e2->{'entities'};
my $eq = subs::design_house_equal_spacing($plan, 'w1');
ok($eq->{'ok'}, 'equal spacing solves');
ok(near($eq->{'gap_mm'}, 733.333, 0.01), 'the gap between the two 900 mm doors on a 4000 mm wall is 733.333 mm');
my @offs = map { $_->{'props'}{'offset_mm'} } grep { $_->{'type'} eq 'opening' } @{ $eq->{'entities'} };
@offs = sort { $a <=> $b } @offs;
ok(near($offs[0], 733.333, 0.01) && near($offs[1], 2366.667, 0.01), 'the openings are evenly spaced from the wall ends');

my $del = subs::design_house_delete($plan, 'w1');
ok($del->{'ok'}, 'deleting a wall succeeds');
my @left = map { $_->{'id'} } @{ $del->{'entities'} };
ok(!grep({ $_ eq 'w1' } @left), 'the wall is gone');
ok(!grep({ /^o/ } @left), 'the openings on the deleted wall are gone too');

my $json = encode_json($plan);
my $back = subs::design_house_normalise(decode_json($json));
is_deeply($back, subs::design_house_normalise($plan), 'the house plan survives a JSON round trip');
my $norm = subs::design_house_normalise({ entities => [ { type => 'room', id => 'r9', props => {} }, { type => 'wall', id => 'w1', props => { from => { x => 0, y => 0 }, to => { x => 1000, y => 0 } } }, { type => 'note', id => 'n1' } ] });
is(scalar @{ $norm->{'entities'} }, 2, 'derived room entities are dropped; non-house entities are kept');

# --- the dispatcher the route uses -----------------------------------------
my $h = subs::design_house_handle({ op => 'schema' });
ok($h->{'ok'} && ref $h->{'schema'} eq 'HASH', 'handle schema answers the declaration');
my $ha = subs::design_house_handle({ op => 'add_wall', document => { entities => [] }, from => { x => 0, y => 0 }, to => { x => 3000, y => 0 } });
ok($ha->{'ok'}, 'handle add_wall answers ok');
is($ha->{'ids'}[0] // $ha->{'id'}, 'w1', 'handle add_wall returns the new wall id');
my $hr = subs::design_house_handle({ op => 'rooms', document => $plan });
ok($hr->{'ok'} && ref $hr->{'rooms'} eq 'ARRAY', 'handle rooms answers rooms');
my $hb = subs::design_house_handle({ op => 'bogus' });
ok(!$hb->{'ok'}, 'an unknown house op is refused');

# --- route, controller, Loader, JS and help pin -----------------------------
my $routes = read_file("$root/lib/JawnOS/Routes/manager_design.pm");
my $controller = read_file("$root/lib/JawnOS/Controller/manager_design.pm");
my $loader = read_file("$root/lib/JawnOS/Domain/Loader.pm");
my $js = read_file("$root/public/js/manager/design/packs/house.js");
my $sketch = read_file("$root/public/js/manager/design/01_sketch.js");
my $help = read_file("$root/perl/help/topics_apps.pl");

like($routes, qr/\[44896, 'post', '\/manager\/design\/house', 'action_44896'\]/, 'the house route is registered');
like($controller, qr/\bsub\s+action_44896\b/, 'the controller defines action_44896');
like($controller, qr/&subs::design_house_handle\(\$req\)/, 'the house route calls the house dispatcher');
like($loader, qr/JawnOS::Domain::Design::Pack::House' for qw\([^)]*design_house_rooms[^)]*design_house_handle/s, 'the Loader maps the house subs');
like($js, qr/registerDesignPack\('house', \{/, 'the house pack registers in jawnosDesignPacks');
like($js, qr/url: '\/manager\/design\/house'/, 'the pack posts to the house route');
like($js, qr/drawSketch: function \(ctx, doc\) \{ designHouseDraw\(ctx, doc\); \}/, 'the pack draws the plan on the sketch canvas');
like($js, qr/clickSketch: function \(p, ctx\) \{ return designHouseClick\(p, ctx\); \}/, 'the pack handles plan clicks');
like($js, qr/house_wall/, 'the pack adds its Wall tool');
like($js, qr/house_door/, 'the pack adds its Door tool');
like($js, qr/op: 'equal_spacing'|op: 'rules'/, 'the pack runs equal spacing and the rules');
like($sketch, qr/function designActivePack\(\)/, 'the sketch view asks the active pack for its layer');
like($sketch, qr/pack\.drawSketch\(ctx, designDoc\(\)\)/, 'the sketch view calls the pack draw hook');
like($sketch, qr/pk\.clickSketch\(p, \{ tool: tool, ev: ev, doc: designDoc\(\), state: designSketchState \}\)/, 'the sketch view calls the pack click hook');

my ($topic) = $help =~ /(\$topic\{'design'\} = \{.*?\n\t\};\n)/s;
ok(defined $topic, 'the Design help topic exists');
like($topic // '', qr/With the House pack chosen/, 'the Design help topic explains the House pack');
like($topic // '', qr/rooms detected automatically from closed wall faces/, 'the help says rooms are detected from closed wall faces');

done_testing();
