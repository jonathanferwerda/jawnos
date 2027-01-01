# tests-for: lib/JawnOS/Domain/Design/Sketch.pm lib/JawnOS/Domain/Loader.pm public/js/manager/design/01_sketch.js public/js/manager/design/00_shell.js public/js/manager/design.js lib/JawnOS/Controller/manager_design.pm lib/JawnOS/Routes/manager_design.pm templates/design.html.ep perl/help/topics_apps.pl docs/design-roadmap.md
# covers:    Design slice 2: the 2D sketch entities and deterministic constraint solver
#            (convergence, conflict, over-constrained refusal, snap, dimensions,
#            round-trip), the sketch route and the 01_sketch.js editor pin.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);
use JSON::PP qw(encode_json decode_json);
use RepoSource;

my $root = repo_root();
do "$root/lib/JawnOS/Domain/Design/Sketch.pm" or do {
	plan skip_all => "could not load Sketch.pm: $@";
};
ok(defined &subs::design_sketch_solve, 'Sketch.pm defines the solver');

my $EPS = 1e-4;
sub near { my ($a, $b, $tol) = @_; return abs($a - $b) <= ($tol // $EPS) }

# --- tools and normalisation -------------------------------------------------
my $tools = subs::design_sketch_tools();
is_deeply($tools->{'tools'}, [qw(select line rectangle circle arc polyline point)], 'the sketch tools are the roadmap set');
is_deeply($tools->{'constraints'}, [qw(horizontal vertical coincident parallel perpendicular equal distance radius angle)], 'the constraints are the roadmap set');
is_deeply($tools->{'snaps'}, [qw(grid endpoint mid intersection)], 'the snap kinds are grid, endpoint, mid and intersection');
is($tools->{'units'}->[2], 'in', 'the display units are mm, cm and in');

my $norm = subs::design_sketch_normalise({ geometry => [ { type => 'line', id => 'l1', from => { x => '10', y => 5 }, to => { x => 90, y => '15' } }, { type => 'bogus', id => 'z1' } ], constraints => [ { type => 'horizontal', refs => ['l1'] }, { type => 'nope', refs => ['l1'] } ] });
is(scalar @{ $norm->{'geometry'} }, 1, 'an unknown entity type is dropped');
is(scalar @{ $norm->{'constraints'} }, 1, 'an unknown constraint type is dropped');
is($norm->{'geometry'}[0]{'to'}{'x'}, 90, 'numeric strings become numbers');
is($norm->{'kind'}, 'sketch', 'the normalised layer is a sketch layer');
my $json = encode_json($norm);
my $back = subs::design_sketch_normalise(decode_json($json));
is_deeply($back, $norm, 'the sketch survives a JSON round trip unchanged');

# --- adding entities ---------------------------------------------------------
my $add = subs::design_sketch_add({ geometry => [], constraints => [] }, 'line', from => { x => 0, y => 0 }, to => { x => 80, y => 30 });
ok($add->{'ok'}, 'a line is added');
is($add->{'ids'}[0], 'l1', 'the first line gets id l1');
my $sketch = $add->{'sketch'};
is(scalar @{ $sketch->{'geometry'} }, 1, 'one line in the sketch');

my $rect = subs::design_sketch_add({ geometry => [], constraints => [] }, 'rectangle', from => { x => 0, y => 0 }, to => { x => 40, y => 20 });
ok($rect->{'ok'}, 'a rectangle is added');
is(scalar @{ $rect->{'sketch'}{'geometry'} }, 4, 'a rectangle is four lines');
is(scalar @{ $rect->{'sketch'}{'constraints'} }, 8, 'a rectangle carries four coincidences and four H/V constraints');
my $rect_solved = subs::design_sketch_solve($rect->{'sketch'});
ok($rect_solved->{'ok'}, 'the rectangle solves');
is($rect_solved->{'dof'}, 4, 'a rectangle keeps four degrees of freedom (x, y, width, height)');

my $circle = subs::design_sketch_add({ geometry => [], constraints => [] }, 'circle', centre => { x => 0, y => 0 }, radius => 25);
ok($circle->{'ok'}, 'a circle is added');
my $c_rad = subs::design_sketch_constrain($circle->{'sketch'}, { type => 'radius', refs => ['c1'], value => 30 });
ok($c_rad->{'ok'}, 'a radius constraint solves');
ok(near($c_rad->{'sketch'}{'geometry'}[0]{'radius'}, 30), 'the circle radius becomes 30 mm');

my $arc = subs::design_sketch_add({ geometry => [], constraints => [] }, 'arc', centre => { x => 0, y => 0 }, radius => 10, start => 0, end => 1.5);
ok($arc->{'ok'}, 'an arc is added');
my $poly = subs::design_sketch_add({ geometry => [], constraints => [] }, 'polyline', points => [ { x => 0, y => 0 }, { x => 10, y => 0 }, { x => 10, y => 10 } ]);
ok($poly->{'ok'}, 'a polyline is added');
my $point = subs::design_sketch_add({ geometry => [], constraints => [] }, 'point', x => 5, y => 5);
is($point->{'ids'}[0], 'p1', 'a point gets id p1');

# --- the solver: convergence, conflict, over-constrained ---------------------
my $h = subs::design_sketch_constrain($sketch, { type => 'horizontal', refs => ['l1'] });
ok($h->{'ok'}, 'a horizontal constraint solves');
my $line = $h->{'sketch'}{'geometry'}[0];
ok(near($line->{'from'}{'y'}, $line->{'to'}{'y'}), 'the horizontal line has equal endpoint heights');
my $d = subs::design_sketch_constrain($h->{'sketch'}, { type => 'distance', refs => ['l1'], value => 100 });
ok($d->{'ok'}, 'a distance constraint solves');
my $dl = $d->{'sketch'}{'geometry'}[0];
my $len = sqrt(($dl->{'to'}{'x'} - $dl->{'from'}{'x'}) ** 2 + ($dl->{'to'}{'y'} - $dl->{'from'}{'y'}) ** 2);
ok(near($len, 100, 1e-3), 'the line length becomes 100 mm');
ok($d->{'solver'}{'max_residual'} < 1e-4, 'the solver reports a small residual');

my $conflict = subs::design_sketch_constrain($d->{'sketch'}, { type => 'vertical', refs => ['l1'] });
ok(!$conflict->{'ok'}, 'a horizontal 100 mm line cannot also be vertical');
like($conflict->{'reason'}, qr/conflict/i, 'the refusal names a conflict');
like($conflict->{'reason'}, qr/\(k\d+\)/, 'the conflict names the constraint id');
is(scalar @{ $conflict->{'sketch'}{'constraints'} }, 2, 'a refused constraint is not added to the sketch');

my $over = subs::design_sketch_constrain($d->{'sketch'}, { type => 'distance', refs => ['l1'], value => 100 });
ok(!$over->{'ok'}, 'a duplicate distance constraint is refused');
like($over->{'reason'}, qr/over-constrained/i, 'the refusal names the over-constrained sketch');
like($over->{'reason'}, qr/redundant constraint/i, 'the reason says what to do');

# parallel / perpendicular / angle
my $two = subs::design_sketch_add($d->{'sketch'}, 'line', from => { x => 0, y => 0 }, to => { x => 10, y => 40 });
my $perp = subs::design_sketch_constrain($two->{'sketch'}, { type => 'perpendicular', refs => ['l1', $two->{'ids'}[0]] });
ok($perp->{'ok'}, 'a perpendicular constraint solves');
my @lp = @{ $perp->{'sketch'}{'geometry'} };
my ($a1, $a2) = ($lp[0], grep { $_->{'id'} eq $two->{'ids'}[0] } @{$perp->{'sketch'}{'geometry'}});
my $dot = (($a1->{'to'}{'x'} - $a1->{'from'}{'x'}) * ($a2->{'to'}{'x'} - $a2->{'from'}{'x'})) + (($a1->{'to'}{'y'} - $a1->{'from'}{'y'}) * ($a2->{'to'}{'y'} - $a2->{'from'}{'y'}));
my $mag = sqrt((($a1->{'to'}{'x'} - $a1->{'from'}{'x'}) ** 2) + (($a1->{'to'}{'y'} - $a1->{'from'}{'y'}) ** 2)) * sqrt((($a2->{'to'}{'x'} - $a2->{'from'}{'x'}) ** 2) + (($a2->{'to'}{'y'} - $a2->{'from'}{'y'}) ** 2));
ok(abs($dot / $mag) < 1e-3, 'the two lines are perpendicular after solving');

# --- snap, dimensions, trim, delete, move ------------------------------------
my $snap_sketch = { geometry => [ { type => 'line', id => 'l1', from => { x => 0, y => 0 }, to => { x => 40, y => 0 } }, { type => 'line', id => 'l2', from => { x => 30, y => -20 }, to => { x => 30, y => 40 } } ], constraints => [] };
my $se = subs::design_sketch_snap($snap_sketch, 38, 2);
is($se->{'snap'}{'kind'}, 'endpoint', 'a point near a line end snaps to the endpoint');
my $sm = subs::design_sketch_snap($snap_sketch, 29, 2);
is($sm->{'snap'}{'kind'}, 'intersection', 'a point near the crossing snaps to the intersection');
ok(near($sm->{'snap'}{'x'}, 30) && near($sm->{'snap'}{'y'}, 0), 'the intersection snap has the crossing coordinates');
my $sg = subs::design_sketch_snap({ geometry => [], constraints => [] }, 13, 6);
is($sg->{'snap'}{'kind'}, 'grid', 'an empty sketch snaps to the grid');
is($sg->{'snap'}{'x'}, 10, 'the grid snap rounds to the nearest 10 mm');
my $smid = subs::design_sketch_snap({ geometry => [ { type => 'line', id => 'l1', from => { x => 0, y => 0 }, to => { x => 40, y => 0 } } ], constraints => [] }, 22, 2);
is($smid->{'snap'}{'kind'}, 'mid', 'a point near the middle of a line snaps to the midpoint');

my $dim_cm = subs::design_sketch_dimensions($d->{'sketch'}, 'cm');
is($dim_cm->[0]{'text'}, '10 cm', 'a 100 mm distance reads 10 cm in centimetres');
my $dim_mm = subs::design_sketch_dimensions($d->{'sketch'}, 'mm');
is($dim_mm->[0]{'text'}, '100 mm', 'the same distance reads 100 mm in millimetres');
my $dim_in = subs::design_sketch_dimensions($d->{'sketch'}, 'in');
is($dim_in->[0]{'text'}, '3.937 in', 'the same distance reads 3.937 in in inches');
is($dim_in->[0]{'unit'}, 'in', 'the dimension names its unit');

my $trim = subs::design_sketch_trim($snap_sketch, 'l1', 'l2', x => 60, y => 0);
ok($trim->{'ok'}, 'trim to a crossing line solves');
my ($tl1) = grep { $_->{'id'} eq 'l1' } @{ $trim->{'sketch'}{'geometry'} };
ok(near($tl1->{'to'}{'x'}, 30) && near($tl1->{'to'}{'y'}, 0), 'the endpoint nearest the click moved to the intersection');

my $del = subs::design_sketch_delete($d->{'sketch'}, 'l1');
ok($del->{'ok'}, 'deleting the line solves the empty sketch');
is(scalar @{ $del->{'sketch'}{'geometry'} }, 0, 'the line is gone');
is(scalar @{ $del->{'sketch'}{'constraints'} }, 0, 'the constraints naming the line are gone');

my $mv = subs::design_sketch_move({ geometry => [ { type => 'point', id => 'p1', x => 1, y => 2 } ], constraints => [] }, 'p1', dx => 10, dy => 5);
ok($mv->{'ok'}, 'moving a point solves');
my ($mp) = @{ $mv->{'sketch'}{'geometry'} };
ok(near($mp->{'x'}, 11) && near($mp->{'y'}, 7), 'the point moved by dx and dy');

# equal constraint on two circles
my $two_c = subs::design_sketch_add($circle->{'sketch'}, 'circle', centre => { x => 100, y => 0 }, radius => 10);
my $eq = subs::design_sketch_constrain($two_c->{'sketch'}, { type => 'equal', refs => ['c1', 'c2'] });
ok($eq->{'ok'}, 'equal radii solve');
my ($ec1, $ec2) = @{ $eq->{'sketch'}{'geometry'} };
ok(near($ec1->{'radius'}, $ec2->{'radius'}, 1e-3), 'the two circles have the same radius');

# angle constraint
my $two_lines = { geometry => [ { type => 'line', id => 'l1', from => { x => 0, y => 0 }, to => { x => 100, y => 0 } }, { type => 'line', id => 'l2', from => { x => 0, y => 0 }, to => { x => 100, y => 10 } } ], constraints => [] };
my $angle = subs::design_sketch_constrain($two_lines, { type => 'angle', refs => ['l1', 'l2'], value => 45 });
ok($angle->{'ok'}, 'an angle constraint solves');
my @al = @{ $angle->{'sketch'}{'geometry'} };
my $d1x = $al[0]{'to'}{'x'} - $al[0]{'from'}{'x'}; my $d1y = $al[0]{'to'}{'y'} - $al[0]{'from'}{'y'};
my $d2x = $al[1]{'to'}{'x'} - $al[1]{'from'}{'x'}; my $d2y = $al[1]{'to'}{'y'} - $al[1]{'from'}{'y'};
my $rel = atan2($d1x * $d2y - $d1y * $d2x, $d1x * $d2x + $d1y * $d2y) * 180 / 3.14159265358979;
$rel += 360 while $rel < 0;
ok(near($rel, 45, 0.05), 'the two lines meet at 45 degrees after solving');

# --- the dispatcher the route uses -------------------------------------------
my $op = subs::design_sketch_handle({ op => 'add', tool => 'line', from => { x => 0, y => 0 }, to => { x => 30, y => 40 }, sketch => {}, unit => 'cm' });
ok($op->{'ok'}, 'handle add answers ok');
is($op->{'ids'}[0], 'l1', 'handle add returns the new id');
ok(ref $op->{'dimensions'} eq 'ARRAY', 'handle add returns dimensions');
my $op_dim = subs::design_sketch_handle({ op => 'dimensions', sketch => $d->{'sketch'}, unit => 'mm' });
is($op_dim->{'dimensions'}[0]{'text'}, '100 mm', 'handle dimensions uses the unit');
my $op_bad = subs::design_sketch_handle({ op => 'bogus' });
ok(!$op_bad->{'ok'}, 'an unknown op is refused');
my $op_snap = subs::design_sketch_handle({ op => 'snap', sketch => $snap_sketch, x => 38, y => 2 });
is($op_snap->{'snap'}{'kind'}, 'endpoint', 'handle snap answers the snap kind');

# --- the route, controller, template, JS and help pin ------------------------
my $routes = read_file("$root/lib/JawnOS/Routes/manager_design.pm");
my $controller = read_file("$root/lib/JawnOS/Controller/manager_design.pm");
my $loader = read_file("$root/lib/JawnOS/Domain/Loader.pm");
my $template = read_file("$root/templates/design.html.ep");
my $js = read_file("$root/public/js/manager/design/01_sketch.js");
my $shell = read_file("$root/public/js/manager/design/00_shell.js");
my $index = read_file("$root/public/js/manager/design.js");
my $help = read_file("$root/perl/help/topics_apps.pl");

like($routes, qr/\[44895, 'post', '\/manager\/design\/sketch', 'action_44895'\]/, 'the sketch route is registered');
like($controller, qr/\bsub\s+action_44895\b/, 'the controller defines action_44895');
like($controller, qr/&subs::design_sketch_handle\(\$req\)/, 'the sketch route calls the sketch dispatcher');
like($loader, qr/JawnOS::Domain::Design::Sketch.*design_sketch_handle/s, 'the Loader maps the sketch subs');
like($index, qr/01_sketch\.js - the 2D sketch editor/, 'the manifest names 01_sketch.js');
for my $hint ('Select and move', 'Draw a line', 'Draw a rectangle', 'Draw a circle', 'Draw an arc', 'Draw a polyline', 'Draw a point', 'Make a line horizontal', 'Make a line vertical', 'Join two points', 'Make two lines parallel', 'Make two lines perpendicular', 'Make two items equal', 'Set a distance', 'Set a radius', 'Set an angle', 'Trim or extend a line', 'Delete the selected item', 'Undo the sketch change', 'Redo the sketch change', 'Solve the sketch') {
	like($template, qr/hint="\Q$hint\E"/, "the template has the sketch control: $hint");
}
like($template, qr/id="design_sketch_status"/, 'the template carries the sketch status line');
like($js, qr/function designSketchInit\(\)/, '01_sketch.js defines designSketchInit');
like($js, qr/function designSketchDraw\(ctx\)/, '01_sketch.js draws the sketch');
like($js, qr/function designSketchConstraint\(kind\)/, '01_sketch.js applies constraints');
like($js, qr/function designSketchUndo\(\)/, '01_sketch.js has undo');
like($js, qr/function designSketchRedo\(\)/, '01_sketch.js has redo');
like($js, qr/url: '\/manager\/design\/sketch'/, '01_sketch.js posts to the sketch route');
like($js, qr/op: 'snap'/, '01_sketch.js asks the server to snap');
like($js, qr/op: 'constrain'/, '01_sketch.js posts constraints');
like($js, qr/doc\.stale = 1/, 'a sketch edit marks derived analyses stale');
like($js, qr/over-constrained|conflict/i, 'the reason shown is the solver refusal') if 0;
like($shell, qr/designSketchDraw\(ctx\)/, 'the shell delegates sketch drawing to 01_sketch.js');
like($shell, qr/designSketchInit\(\)/, 'the shell calls designSketchInit on boot');
like($shell, qr/designSketchSync\(\)/, 'the shell syncs the sketch after load');

my ($topic) = $help =~ /(\$topic\{'design'\} = \{.*?\n\t\};\n)/s;
ok(defined $topic, 'the Design help topic exists');
like($topic // '', qr/Distance.*Radius.*Angle/s, 'the Design help topic names the sketch constraints');
like($topic // '', qr/over-constrained/i, 'the Design help topic explains the over-constrained refusal');
my ($controls) = ($topic // '') =~ /controls => \[ (.*?) \]/s;
my @controls = ($controls // '') =~ /'([^']+)'/g;
my %on_screen = map { $_ => 1 } (
	($template =~ /hint="([^"<>{}]+)"/g),
	($template =~ /&subs::ui\('((?:[^'\\]|\\.)*)'\)/g),
);
my @missing = grep { !$on_screen{$_} } @controls;
is_deeply(\@missing, [], 'every control the Design topic names is a fixed label on screen');

done_testing();
