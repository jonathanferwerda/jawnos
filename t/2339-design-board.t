# tests-for: lib/JawnOS/Domain/Design/Pack/Board.pm lib/JawnOS/Domain/Loader.pm public/js/manager/design/packs/board.js lib/JawnOS/Controller/manager_design.pm lib/JawnOS/Routes/manager_design.pm perl/help/topics_apps.pl docs/design-roadmap.md
# covers:    Design slice 10: board pack schema and footprint library, placement
#            with rotation, traces/vias, connectivity/ratsnest, DRC, BOM, snap,
#            the board route and the board.js pack pin.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);
use JSON::PP qw(encode_json decode_json);
use RepoSource;

my $root = repo_root();
do "$root/lib/JawnOS/Domain/Design/Pack/Board.pm" or die "Board.pm: $@";
do "$root/lib/JawnOS/Domain/Design.pm" or die "Design.pm: $@";

sub near { my ($a, $b, $tol) = @_; return abs($a - $b) <= ($tol // 1e-4) }

# --- schema and footprint library --------------------------------------------
my $schema = subs::design_board_schema();
is($schema->{'id'}, 'board', 'the board pack id is board');
my $valid = subs::design_pack_validate($schema);
ok($valid->{'ok'}, 'the board pack declaration passes the kernel pack contract')
	or diag('errors: ' . join('; ', @{ $valid->{'errors'} || [] }));

my $lib = subs::design_board_footprints();
my %types = map { $_->{'type'} => $_ } @{$lib};
is_deeply([ sort keys %types ], [ sort qw(resistor capacitor diode led dip header jack switch relay terminal) ],
	'the library is the through-hole starter set');
is(scalar @{ $types{'dip'}{'pads'} }, 8, 'the DIP IC has eight pads');
is(scalar @{ $types{'header'}{'pads'} }, 4, 'the header has four pads');
is($types{'resistor'}{'pads'}[1]{'dx'}, 10, 'the resistor pads are 10 mm apart');

# --- board, footprints, rotation ---------------------------------------------
my $doc = { entities => [] };
my $b = subs::design_board_add_board($doc, width_mm => 60, height_mm => 40);
ok($b->{'ok'}, 'a board outline is added');
is($b->{'id'}, 'b1', 'the board gets id b1');
is($b->{'board'}{'props'}{'min_trace_mm'}, 0.2, 'the 2-layer profile starts at a 0.2 mm minimum trace');
is_deeply($b->{'board'}{'props'}{'layers'}, [qw(outline copper_top copper_bottom silkscreen drill)], 'the board declares the five layers');
$doc->{'entities'} = $b->{'entities'};
ok(!subs::design_board_add_board($doc, width_mm => 10, height_mm => 10)->{'ok'}, 'a second board outline is refused');

my $r1 = subs::design_board_add_footprint($doc, type => 'resistor', x => 10, y => 10, nets => { 1 => 'VCC', 2 => 'GND' });
ok($r1->{'ok'}, 'a resistor is placed');
is($r1->{'ref'}, 'R1', 'the first resistor reference is R1');
$doc->{'entities'} = $r1->{'entities'};
my $r2 = subs::design_board_add_footprint($doc, type => 'resistor', x => 10, y => 25, nets => { 1 => 'VCC', 2 => 'GND' });
is($r2->{'ref'}, 'R2', 'the second resistor reference is R2');
$doc->{'entities'} = $r2->{'entities'};
my $cap = subs::design_board_add_footprint($doc, type => 'capacitor', x => 40, y => 20, nets => { 1 => 'VCC', 2 => 'GND' });
is($cap->{'ref'}, 'C1', 'the first capacitor reference is C1');
$doc->{'entities'} = $cap->{'entities'};
ok(!subs::design_board_add_footprint($doc, type => 'nonsense', x => 5, y => 5)->{'ok'}, 'an unknown footprint type is refused');

my $rot = subs::design_board_set_footprint($doc, $r1->{'id'}, rotation => 90, x => 12, y => 10);
ok($rot->{'ok'}, 'a footprint can be rotated and moved');
my ($fp) = grep { $_->{'id'} eq $r1->{'id'} } @{ $rot->{'entities'} };
is($fp->{'props'}{'pads'}[0]{'x'}, 12, 'the first pad follows the moved origin');
is($fp->{'props'}{'pads'}[0]{'y'}, 10, 'the first pad y follows the moved origin');
is($fp->{'props'}{'pads'}[1]{'x'}, 12, 'rotating 90 turns the resistor along y');
is($fp->{'props'}{'pads'}[1]{'y'}, 20, 'the second pad is 10 mm up the y axis');
$doc->{'entities'} = $rot->{'entities'};
# put it back for the connectivity plan
my $back = subs::design_board_set_footprint($doc, $r1->{'id'}, rotation => 0, x => 10, y => 10);
$doc->{'entities'} = $back->{'entities'};

# --- connectivity: unrouted, then routed -------------------------------------
my $conn = subs::design_board_connectivity($doc);
is_deeply([ sort @{ $conn->{'unrouted'} } ], [ 'GND', 'VCC' ], 'two names nets with no copper are unrouted');
ok(scalar( @{ $conn->{'ratsnest'} } ) >= 2, 'the ratsnest lists the missing runs');
is($conn->{'pads'}, 6, 'the board has six pads across R1, R2 and C1');

my $tv = subs::design_board_add_trace($doc, layer => 'top', net => 'VCC', width_mm => 0.4, points => [ { x => 10, y => 10 }, { x => 10, y => 25 } ]);
ok($tv->{'ok'}, 'a top trace is added');
is($tv->{'id'}, 't1', 'the first trace gets id t1');
$doc->{'entities'} = $tv->{'entities'};
my $tg = subs::design_board_add_trace($doc, layer => 'bottom', net => 'GND', width_mm => 0.4, points => [ { x => 20, y => 10 }, { x => 20, y => 25 } ]);
$doc->{'entities'} = $tg->{'entities'};

my $conn2 = subs::design_board_connectivity($doc);
my %net = map { $_->{'net'} => $_ } @{ $conn2->{'nets'} };
# C1 is on the same VCC/GND nets too, so VCC and GND each still have the capacitor
# pads to route: the two resistors are connected, the capacitor is not.
ok($net{'VCC'}{'components'} >= 1, 'the VCC net groups its pads');
is($net{'GND'}{'routed'} ? 1 : 0, 0, 'GND is still unrouted because C1 sits away from the two resistors');
like(join(',', @{ $conn2->{'unrouted'} }), qr/VCC|GND/, 'an unrouted net is listed');

my $conn3 = subs::design_board_connectivity({ entities => [
	@{ $b->{'entities'} }[0 .. 0], 
	@{ $r1->{'entities'} }[1],
	@{ $r2->{'entities'} }[2],
	@{ $tv->{'entities'} }[-1], @{ $tg->{'entities'} }[-1],
] });
my $c3 = subs::design_board_connectivity({ entities => [
	{ type => 'board', id => 'b1', props => { width_mm => 60, height_mm => 40 } },
	@{ $r1->{'entities'} }[1],
	@{ $r2->{'entities'} }[2],
	{ type => 'trace', id => 't1', props => { layer => 'top', net => 'VCC', width_mm => 0.4, points => [ { x => 10, y => 10 }, { x => 10, y => 25 } ] } },
	{ type => 'trace', id => 't2', props => { layer => 'bottom', net => 'GND', width_mm => 0.4, points => [ { x => 20, y => 10 }, { x => 20, y => 25 } ] } },
] });
ok(scalar( @{ $c3->{'unrouted'} } ) == 0, 'two resistors with VCC and GND traces are fully routed');
is(scalar( @{ $c3->{'ratsnest'} } ), 0, 'a routed board has no ratsnest');

# a via joins the top and bottom copper
my $via = subs::design_board_add_via($doc, x => 5, y => 5, drill_mm => 0.6, diameter_mm => 1.0);
ok($via->{'ok'}, 'a via is added');
$doc->{'entities'} = $via->{'entities'};

# --- DRC ---------------------------------------------------------------------
my $clean_doc = { entities => [
	{ type => 'board', id => 'b1', props => { width_mm => 60, height_mm => 40 } },
	@{ $r1->{'entities'} }[1],
	@{ $r2->{'entities'} }[2],
	{ type => 'trace', id => 't1', props => { layer => 'top', net => 'VCC', width_mm => 0.4, points => [ { x => 10, y => 10 }, { x => 10, y => 25 } ] } },
	{ type => 'trace', id => 't2', props => { layer => 'bottom', net => 'GND', width_mm => 0.4, points => [ { x => 20, y => 10 }, { x => 20, y => 25 } ] } },
] };
my $drc = subs::design_board_drc($clean_doc);
is($drc->{'counts'}{'errors'}, 0, 'a routed board inside the outline passes DRC');
is($drc->{'counts'}{'passed'}, 5, 'all five DRC rules pass');
is($drc->{'clean'}, 1, 'the board is clean');

my $bad = { entities => [
	{ type => 'board', id => 'b1', props => { width_mm => 60, height_mm => 40 } },
	{ type => 'footprint', id => 'f1', props => { type => 'capacitor', ref => 'C9', x => 30, y => 30, nets => { 1 => 'A', 2 => 'B' } } },
	{ type => 'footprint', id => 'f2', props => { type => 'resistor', ref => 'R9', x => 30, y => 35, nets => { 1 => 'A', 2 => 'C' } } },
	{ type => 'footprint', id => 'f3', props => { type => 'capacitor', ref => 'C8', x => 0.8, y => 20, nets => {} } },
	{ type => 'trace', id => 't1', props => { layer => 'top', net => 'X', width_mm => 0.1, points => [ { x => 20, y => 10 }, { x => 20, y => 30 } ] } },
	{ type => 'trace', id => 't2', props => { layer => 'top', net => 'Y', width_mm => 0.2, points => [ { x => 20.25, y => 12 }, { x => 20.25, y => 28 } ] } },
	{ type => 'via', id => 'v1', props => { x => 30, y => 20, drill_mm => 0.1, diameter_mm => 0.5, net => 'X' } },
] };
my $bdrc = subs::design_board_drc($bad);
my %rule = map { $_->{'id'} => $_ } @{ $bdrc->{'results'} };
ok(!$rule{'min_trace_width'}{'passed'}, 'a trace narrower than the profile is a DRC error');
like($rule{'min_trace_width'}{'message'}, qr/trace t1 is 0\.1 mm wide; the profile minimum is 0\.2 mm/, 'the width message names the trace and both widths');
ok(!$rule{'min_space'}{'passed'}, 'two traces closer than the minimum space are a DRC error');
like($rule{'min_space'}{'message'}, qr/profile minimum space/, 'the spacing message states the minimum space');
ok(!$rule{'min_drill'}{'passed'}, 'a via drill smaller than the minimum is a DRC error');
like($rule{'min_drill'}{'message'}, qr/via v1 drill is 0\.1 mm/, 'the drill message names the via');
ok(!$rule{'pad_to_edge'}{'passed'}, 'a pad inside the edge clearance is a DRC error');
like($rule{'pad_to_edge'}{'message'}, qr/pad C\d+\.1 .* board edge/, 'the edge message names the pad');
ok(!$rule{'unrouted_nets'}{'passed'}, 'nets with unconnected pads fail the unrouted rule');
is($bdrc->{'clean'}, 0, 'the bad board is not clean');

my $drilled = subs::design_board_drc($clean_doc, min_drill_mm => 0.9);
my ($rd) = grep { $_->{'id'} eq 'min_drill' } @{ $drilled->{'results'} };
ok(!$rd->{'passed'}, 'the DRC profile can be overridden');

# --- BOM, snap, delete, round trip, dispatcher -------------------------------
my $bom = subs::design_board_bom($doc);
my %bom = map { $_->{'type'} => $_ } @{ $bom->{'items'} };
is($bom{'resistor'}{'quantity'}, 2, 'the BOM counts two resistors');
is_deeply([ sort @{ $bom{'resistor'}{'refs'} } ], [ 'R1', 'R2' ], 'the BOM lists the resistor references');
is($bom{'capacitor'}{'quantity'}, 1, 'the BOM counts one capacitor');

my $snap = subs::design_board_snap($doc, 10.5, 10.2);
is($snap->{'snap'}{'kind'}, 'pad', 'a point near a pad centre snaps to it');
is($snap->{'snap'}{'pad'}, 'R1.1', 'the pad snap names the pad');
my $grid = subs::design_board_snap({ entities => [] }, 3.0, 4.0);
is($grid->{'snap'}{'kind'}, 'grid', 'an empty board snaps to the placement grid');
ok(near($grid->{'snap'}{'x'}, 2.54) && near($grid->{'snap'}{'y'}, 5.08), 'the grid snap rounds to 2.54 mm steps');

my $del = subs::design_board_delete($doc, $r1->{'id'});
ok($del->{'ok'}, 'deleting a footprint succeeds');
ok(!grep({ ($_->{'id'} // '') eq $r1->{'id'} } @{ $del->{'entities'} }), 'the footprint is gone');
my $norm = subs::design_board_normalise($doc);
my $back2 = subs::design_board_normalise(decode_json(encode_json($norm)));
is_deeply($back2, $norm, 'the board document survives a JSON round trip');

my $h = subs::design_board_handle({ op => 'schema' });
ok($h->{'ok'} && ref $h->{'schema'} eq 'HASH', 'handle schema answers the declaration');
my $hf = subs::design_board_handle({ op => 'footprints' });
is_deeply($hf->{'types'}, [ sort qw(resistor capacitor diode led dip header jack switch relay terminal) ], 'handle footprints lists the library types');
my $ha = subs::design_board_handle({ op => 'add_board', document => { entities => [] }, width_mm => 50, height_mm => 30 });
ok($ha->{'ok'} && $ha->{'id'} eq 'b1', 'handle add_board answers the new board');
my $hc = subs::design_board_handle({ op => 'connectivity', document => $doc });
ok($hc->{'ok'} && ref $hc->{'nets'} eq 'ARRAY', 'handle connectivity answers the nets');
my $hd = subs::design_board_handle({ op => 'drc', document => $clean_doc });
is($hd->{'counts'}{'errors'}, 0, 'handle drc answers the clean board');
my $hb = subs::design_board_handle({ op => 'bogus' });
ok(!$hb->{'ok'}, 'an unknown board op is refused');

# --- route, controller, Loader, JS and help pin ------------------------------
my $routes = read_file("$root/lib/JawnOS/Routes/manager_design.pm");
my $controller = read_file("$root/lib/JawnOS/Controller/manager_design.pm");
my $loader = read_file("$root/lib/JawnOS/Domain/Loader.pm");
my $js = read_file("$root/public/js/manager/design/packs/board.js");
my $help = read_file("$root/perl/help/topics_apps.pl");

like($routes, qr/\[44898, 'post', '\/manager\/design\/board', 'action_44898'\]/, 'the board route is registered');
like($controller, qr/\bsub\s+action_44898\b/, 'the controller defines action_44898');
like($controller, qr/&subs::design_board_handle\(\$req\)/, 'the board route calls the board dispatcher');
like($loader, qr/JawnOS::Domain::Design::Pack::Board' for qw\([^)]*design_board_footprints[^)]*design_board_connectivity[^)]*design_board_handle/s, 'the Loader maps the board subs');
like($js, qr/registerDesignPack\('board', \{/, 'the board pack registers in jawnosDesignPacks');
like($js, qr/url: '\/manager\/design\/board'/, 'the pack posts to the board route');
like($js, qr/drawSketch: function \(ctx, doc\) \{ designBoardDraw\(ctx, doc\); \}/, 'the pack draws the board on the sketch canvas');
like($js, qr/clickSketch: function \(p, ctx\) \{ return designBoardClick\(p, ctx\); \}/, 'the pack handles board clicks');
like($js, qr/op: 'add_board'/, 'the pack adds the board outline');
like($js, qr/op: 'add_footprint'/, 'the pack places footprints');
like($js, qr/op: 'add_trace'/, 'the pack draws traces');
like($js, qr/op: 'drc'/, 'the pack runs DRC');

my ($topic) = $help =~ /(\$topic\{'design'\} = \{.*?\n\t\};\n)/s;
ok(defined $topic, 'the Design help topic exists');
like($topic // '', qr/With the Board pack chosen/, 'the Design help topic explains the Board pack');
like($topic // '', qr/design rule check|DRC/i, 'the help names the design rule check');

done_testing();
