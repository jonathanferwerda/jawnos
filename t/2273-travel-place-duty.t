# tests-for: lib/JawnOS/Domain/TravelDuty.pm lib/JawnOS/Domain/Loader.pm lib/JawnOS/Controller/manager_travel.pm lib/JawnOS/Routes/manager_travel.pm perl/help/topics_people.pl
# covers:    A named place's boundary becomes a home_plate_duties plate through
#            plate_normalize in the same shape navigation_automation reads; the
#            duty shape answers inside/outside/uncertain for a polygon fix; the
#            route row answers POST /manager/travel/plate_from_place and refuses
#            an app with no ground, a bad placement/action and a hidden app.

use strict;
use warnings;
no warnings 'once';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use File::Slurp qw(read_file);
use JawnOSTest;

my $root = root();
subs::preload('travel_duty_behaviour travel_duty_area travel_duty_build travel_duty_merge travel_duty_ok plate_normalize plate_has_ground plate_reach_km plate_areas plate_fix_relation plate_anchor plate_contains random_string_creator rightNow');

# --------------------------------------------------------------- the behaviour
is_deeply([ subs::travel_duty_behaviour('within', 'start') ], [ 'within', 'start' ], 'a known placement and action pass through');
is_deeply([ subs::travel_duty_behaviour('without', 'stop') ], [ 'without', 'stop' ], 'leaving with a stop is allowed');
is_deeply([ subs::travel_duty_behaviour('sideways', 'explode') ], [ 'within', 'start' ], 'an unknown placement or action takes the safe default');

# --------------------------------------------------------------- the area
my $square = {
	shape => 'polygon',
	points => [ { lat => 43.0, lon => -80.0 }, { lat => 43.1, lon => -80.0 }, { lat => 43.1, lon => -79.9 }, { lat => 43.0, lon => -79.9 } ],
};
my $area = subs::travel_duty_area($square);
is($area->{'shape'}, 'polygon', 'a square becomes a polygon area');
is(scalar @{ $area->{'points'} }, 5, 'the ring is closed');
is($area->{'points'}[0]{'lat'}, $area->{'points'}[-1]{'lat'}, 'the closing point repeats the first latitude');
ok(!defined subs::travel_duty_area({ shape => 'polygon', points => [ { lat => 1, lon => 1 }, { lat => 2, lon => 2 } ] }), 'two points are not a ground');
ok(!defined subs::travel_duty_area({ shape => 'polygon', points => [ { lat => 200, lon => 1 }, { lat => 1, lon => 1 }, { lat => 2, lon => 2 } ] }), 'an out-of-range point is dropped');
ok(!defined subs::travel_duty_area({}), 'an empty area is refused');

my @huge = map { { lat => 43 + ($_ / 10000), lon => -80 + ($_ / 10000) } } ( 0 .. 399 );
my $big = subs::travel_duty_area({ shape => 'polygon', points => \@huge });
ok(scalar @{ $big->{'points'} } <= 202, 'a huge ring is capped at 200 points plus the closing repeat');

# --------------------------------------------------------------- the build
local *subs::rightNow = sub { 1_700_000_000_000 };
my $plate = subs::travel_duty_build({ app => 'hike', name => 'Warwick Conservation Area', areas => [ $square ], placement => 'within', action => 'start', source => 'osm:way/11' });
ok(ref $plate eq 'HASH', 'a place plate builds');
is($plate->{'app'}, 'hike', 'it belongs to the named app');
is($plate->{'name'}, 'Warwick Conservation Area', 'it carries the place name');
is($plate->{'source'}, 'osm:way/11', 'and the OSM source');
is($plate->{'placement'}, 'within', 'and the placement');
is($plate->{'action'}, 'start', 'and the action');
is($plate->{'kind'}, 'area', 'it is an area plate');
is(scalar @{ $plate->{'areas'} }, 1, 'one polygon area');
is($plate->{'areas'}[0]{'shape'}, 'polygon', 'the area is a polygon');
ok(length $plate->{'latitude'} && length $plate->{'longitude'}, 'the anchor is mirrored for older readers');
ok(subs::travel_duty_ok($plate), 'the built plate is a duty navigation_automation can read');

my $no_name = subs::travel_duty_build({ app => 'hike', name => '', areas => [ $square ] });
ok(!defined $no_name, 'a plate with no name is refused');
my $no_areas = subs::travel_duty_build({ app => 'hike', name => 'Somewhere', areas => [] });
ok(!defined $no_areas, 'a plate with no ground is refused');
my $bad_app = subs::travel_duty_build({ app => 'bad app!', name => 'Somewhere', areas => [ $square ] });
ok(!defined $bad_app, 'a bad app name is refused');

# --------------------------------------------------------------- the merge
my $first = subs::travel_duty_merge([], $plate);
is(scalar @{$first}, 1, 'a duty merges into an empty list');
my $other = subs::travel_duty_build({ app => 'hike', name => 'Another Place', areas => [ $square ], placement => 'without', action => 'stop' });
my $second = subs::travel_duty_merge($first, $other);
is(scalar @{$second}, 2, 'a second duty appends');
my $replaced = subs::travel_duty_merge($second, $plate);
is(scalar @{$replaced}, 2, 'the same uuid replaces instead of duplicating');
ok(subs::travel_duty_ok($replaced->[0]), 'the replaced list still holds good duties');

# --------------------------------------------------------------- navigation_automation's own reader
my $ground = $plate;
is(subs::plate_has_ground($ground), 1, 'the duty has ground');
ok(subs::plate_reach_km($ground) > 0, 'the duty has a reach');
is(scalar @{ subs::plate_areas($ground) }, 1, 'the duty has an area');
is(subs::plate_fix_relation($ground, 43.05, -79.95, 0), 'inside', 'a fix in the middle of the polygon is inside');
is(subs::plate_fix_relation($ground, 43.5, -80.5, 0), 'outside', 'a fix far from the polygon is outside');
is(subs::plate_fix_relation($ground, 43.1005, -79.95, 60), 'uncertain', 'a loose fix on the edge stays uncertain instead of flipping');
ok(subs::plate_contains($ground, 43.05, -79.95), 'plate_contains agrees a middle fix is inside');
ok(!subs::plate_contains($ground, 43.5, -80.5), 'and a far fix is outside');

# --------------------------------------------------------------- the duty shape a bad build is refused for
my $bad = { %{$plate}, areas => [], placement => 'within', action => 'start' };
delete $bad->{'latitude'};
delete $bad->{'longitude'};
ok(!subs::travel_duty_ok($bad), 'a plate with empty ground is not a duty');
my $bad2 = { %{$plate}, placement => 'sideways' };
ok(!subs::travel_duty_ok($bad2), 'a duty with an unknown placement is not readable');
my $bad3 = { %{$plate}, action => 'explode' };
ok(!subs::travel_duty_ok($bad3), 'a duty with an unknown action is not readable');

# ------------------------------------------------------------- the route row
my $routes = read_file("$root/lib/JawnOS/Routes/manager_travel.pm");
my @row = $routes =~ /\[\s*(\d+)\s*,\s*'post'\s*,\s*'\/manager\/travel\/plate_from_place'\s*,\s*'(action_\d+)'\s*\]/;
is(scalar @row, 2, 'the plate_from_place POST route is registered') or diag("rows: " . scalar @row);
is($row[1], "action_$row[0]", 'the plate row names the action for its own index');
isnt($row[0], 99003, 'the plate row has its own route index');

my $controller = read_file("$root/lib/JawnOS/Controller/manager_travel.pm");
like($controller, qr/^\s*sub\s+\Q$row[1]\E\b/m, 'the plate action exists in the controller');
my ($pbody) = $controller =~ /^sub\s+\Q$row[1]\E\b(.*?)(?=^sub\s|\z)/ms;
$pbody //= '';
like($pbody, qr/\$c->param\('app'\)/, 'the action reads the app');
like($pbody, qr/\$c->param\('placement'\)/, 'the action reads the placement');
like($pbody, qr/\$c->param\('action'\)/, 'the action reads the action');
like($pbody, qr/travel_duty_build/, 'the action builds the duty with the domain helper');
like($pbody, qr/travel_duty_ok/, 'and checks it is a duty the reader understands');
like($pbody, qr/travel_duty_merge/, 'and merges it into the duties list');
like($pbody, qr/setting_setter\(\s*\{[^}]*setting\s*=>\s*'home_plate_duties'/, 'the duty is written to home_plate_duties');
like($pbody, qr/app_hidden_now/, 'a hidden app is refused');
like($pbody, qr/ambiguous/, 'several places with the same name come back for a pick');
like($pbody, qr/remote_relay_request/, 'the peers are relayed the changed duties');
like($pbody, qr/travel_place_shape_lookup/, 'and the name is looked up with the slice 3 helper');

# --------------------------------------------------------------- the help topic
my $topic = read_file("$root/perl/help/topics_people.pl");
like($topic, qr/home-plate duty on the app/, 'the travel topic names the named-place plate route');

# --------------------------------------------------------------- the loader map
my $loader = read_file("$root/lib/JawnOS/Domain/Loader.pm");
like($loader, qr/travel_duty_build/, 'the duty subs are registered in the domain loader');

done_testing();
