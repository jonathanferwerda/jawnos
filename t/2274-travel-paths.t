# tests-for: lib/JawnOS/Domain/TravelPaths.pm lib/JawnOS/Domain/Loader.pm lib/JawnOS/Controller/manager_travel.pm lib/JawnOS/Routes/manager_travel.pm perl/help/topics_people.pl
# covers:    Usual paths and one-time spots derived from recorded fixes: a 50 m
#            grid cell, distinct days per cell, edges between consecutive fixes
#            of one session, usual (>=3 days / >=3 crossings) vs once (one day),
#            the bounded cache row, and the paths routes.

use strict;
use warnings;
no warnings 'once';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use File::Slurp qw(read_file);
use JawnOSTest;

my $root = root();
subs::preload('travel_paths_cell travel_paths_day travel_paths_fixes travel_paths_build travel_paths_summary travel_paths_named geodesic_offset rightNow');

# --------------------------------------------------------------- the cell
my $a = subs::travel_paths_cell(43.0000, -80.5000);
my $b = subs::travel_paths_cell(43.0001, -80.5001);
is($a, $b, 'two fixes metres apart share a cell');
isnt(subs::travel_paths_cell(43.0000, -80.5000), subs::travel_paths_cell(43.0020, -80.5000), 'a fix 200 m north is a different cell');
ok(!defined subs::travel_paths_cell('', ''), 'no point is no cell');
ok(!defined subs::travel_paths_cell(200, 0), 'a latitude past the pole is no cell');
like($a, qr/^-?\d+:-?\d+$/, 'a cell is two integer grid indexes');

# --------------------------------------------------------------- the day
is(subs::travel_paths_day(1_700_000_000_000), int(1_700_000_000 / 86400), 'an epoch-ms moment falls on its UTC day');
is(subs::travel_paths_day(1_700_000_000), int(1_700_000_000 / 86400), 'an epoch-s moment falls on the same day');

# --------------------------------------------------------------- the build: usual vs once
my $day_ms = 86400 * 1000;
my @fixes;
# a walk along one line, repeated on 4 days: 5 cells, 4 edges
my $base = 1_700_000_000_000;
for my $d ( 0 .. 3 ) {
	my $t = $base + ($d * $day_ms);
	for my $step ( 0 .. 4 ) {
		push @fixes, {
			lat => 43.000 + ($step * 0.0005),
			lon => -80.500,
			timestamp => $t + ($step * 10000),
			day => subs::travel_paths_day($t),
			session => 'trip-' . $d,
		};
	}
}
# one spot seen on exactly one day, nowhere near the line
push @fixes, { lat => 43.5, lon => -81.0, timestamp => $base + 500000, day => subs::travel_paths_day($base), session => 'oneoff' };
my $built = subs::travel_paths_build(\@fixes, {});
ok(ref $built eq 'HASH', 'the build answers a summary');
is($built->{'fixes'}, scalar @fixes, 'the summary counts the fixes it read');
ok(scalar @{ $built->{'usual_cells'} } >= 1, 'the repeated walk has usual cells');
ok(scalar @{ $built->{'usual_edges'} } >= 1, 'and usual edges');
ok(scalar @{ $built->{'once'} } == 1, 'the one-off spot is a once spot');
is($built->{'once'}[0]{'key'}, subs::travel_paths_cell(43.5, -81.0), 'the once spot is the one-off cell');
is($built->{'once'}[0]{'days'}, 1, 'and it says one day');
ok(!(grep { $_->{'key'} eq subs::travel_paths_cell(43.5, -81.0) } @{ $built->{'usual_cells'} }),
	'the one-off spot is not usual');

my $edge = $built->{'usual_edges'}[0];
ok(defined $edge->{'count'} && $edge->{'count'} >= 3, 'an edge says how many times it was crossed');
ok(defined $edge->{'from_lat'} && defined $edge->{'to_lat'}, 'an edge names both ends so a line can be drawn');

# a cell seen on 2 days is neither usual nor once
my @two;
for my $d ( 0, 1 ) {
	push @two, { lat => 44.0, lon => -82.0, timestamp => $base + ($d * $day_ms), day => subs::travel_paths_day($base + ($d * $day_ms)), session => 's' . $d };
}
my $two_built = subs::travel_paths_build(\@two, {});
is(scalar @{ $two_built->{'usual_cells'} }, 0, 'two days is not usual');
is(scalar @{ $two_built->{'once'} }, 0, 'and not once either');

# jitter inside one cell on one day is still once (one day), not many
my @jitter;
for my $i ( 0 .. 9 ) {
	push @jitter, { lat => 45.0 + ($i * 0.00001), lon => -83.0, timestamp => $base + $i, day => subs::travel_paths_day($base), session => 'j' };
}
my $jit = subs::travel_paths_build(\@jitter, {});
is(scalar @{ $jit->{'usual_cells'} }, 0, 'one day of parked jitter is not usual');
is(scalar @{ $jit->{'once'} }, 1, 'it is one once spot');

# an edge over the assembly distance is not a walk
my @far = (
	{ lat => 43.000, lon => -80.500, timestamp => $base, session => 'far' },
	{ lat => 43.050, lon => -80.500, timestamp => $base + 1000, session => 'far' },
	{ lat => 43.000, lon => -80.500, timestamp => $base + $day_ms, session => 'far2' },
	{ lat => 43.050, lon => -80.500, timestamp => $base + $day_ms + 1000, session => 'far2' },
	{ lat => 43.000, lon => -80.500, timestamp => $base + 2 * $day_ms, session => 'far3' },
	{ lat => 43.050, lon => -80.500, timestamp => $base + 2 * $day_ms + 1000, session => 'far3' },
);
my $far_built = subs::travel_paths_build(\@far, {});
is(scalar @{ $far_built->{'usual_edges'} }, 0, 'a 5 km jump is not a usual edge');

# --------------------------------------------------------------- the fixes read
package FakeCursor2;
sub hashes { return $_[0]->{'rows'} }
package main;
my @queries;
local *subs::db_query = sub {
	push @queries, [ @_ ];
	return bless { rows => [
		{ uuid => 'appt-1-x', app => 'walk', latitude => '43.0', longitude => '-80.5', timestamp => "$base" },
		{ uuid => 'appt-1-y', app => 'walk', latitude => '43.0005', longitude => '-80.5', timestamp => '' , },
		{ uuid => 'bad', app => 'walk', latitude => '', longitude => '-80.5', timestamp => "$base" },
	] }, 'FakeCursor2';
};
my $fixes = subs::travel_paths_fixes({ now => $base + 1000 });
is(scalar @{$fixes}, 1, 'a fix with no coordinates is dropped');
is($fixes->[0]{'session'}, 'appt', 'a fix carries its session prefix');
like($queries[0][0], qr/from continent/, 'the read is from the continent fixes');
like($queries[0][0], qr/type != \?/, 'temporary fixes are excluded');
like($queries[0][0], qr/limit 5000/, 'the read is bounded');

# --------------------------------------------------------------- the summary cache
my @sets;
local *subs::rightNow = sub { $base };
local *subs::cache_get = sub { return undef };
local *subs::cache_set = sub { push @sets, [ @_ ]; return 1 };
local *subs::db_query = sub { return bless { rows => [] }, 'FakeCursor2' };
my $sum = subs::travel_paths_summary({ now => $base });
is(scalar @sets, 1, 'a summary build is cached once');
is($sets[0][0]{'context'}, 'travel_paths', 'under the travel_paths context');
is($sets[0][0]{'warranty'}, '-1d', 'for a day');

# a fresh cached row is served without a rebuild
my @sets2;
local *subs::cache_get = sub { return { at => $base, usual_cells => [], usual_edges => [], once => [] } };
local *subs::cache_set = sub { push @sets2, [ @_ ]; return 1 };
subs::travel_paths_summary({ now => $base + 1000 });
is(scalar @sets2, 0, 'a fresh cached summary is served without a rebuild');

# --------------------------------------------------------------- the named places
my $named = subs::travel_paths_named(
	{ usual_cells => [ { key => '1:2', days => 5, lat => 43.0, lon => -80.5 } ], once => [ 1, 2, 3 ] },
	[ { name => 'Home', lat => 43.0001, lon => -80.5001 } ],
);
like($named->{'names'}[0], qr/^Home \(5 days\)$/, 'a usual cell is named by its nearest measured place');
is($named->{'once'}, 3, 'the once count is carried');
my $unnamed = subs::travel_paths_named(
	{ usual_cells => [ { key => '1:2', days => 5, lat => 43.0, lon => -80.5 } ], once => [] },
	[ { name => 'Far', lat => 50.0, lon => -70.0 } ],
);
like($unnamed->{'names'}[0], qr/an unnamed spot visited 5 days/, 'a far-from-places cell is called unnamed, never invented');

# ------------------------------------------------------------- the route rows
my $routes = read_file("$root/lib/JawnOS/Routes/manager_travel.pm");
my @post = $routes =~ /\[\s*(\d+)\s*,\s*'post'\s*,\s*'\/manager\/travel\/paths'\s*,\s*'(action_\d+)'\s*\]/;
my @get = $routes =~ /\[\s*(\d+)\s*,\s*'get'\s*,\s*'\/manager\/travel\/paths'\s*,\s*'(action_\d+)'\s*\]/;
is(scalar @post, 2, 'the paths POST route is registered') or diag("rows: " . scalar @post);
is(scalar @get, 2, 'the paths GET route is registered') or diag("rows: " . scalar @get);
is($post[1], "action_$post[0]", 'the POST row names its action');
is($get[1], "action_$get[0]", 'the GET row names its action');
isnt($post[0], $get[0], 'the two rows have different indexes');
isnt($post[0], 99003, 'and neither is the place_shape index');

my $controller = read_file("$root/lib/JawnOS/Controller/manager_travel.pm");
like($controller, qr/^\s*sub\s+\Q$post[1]\E\b/m, 'the paths POST action exists');
like($controller, qr/^\s*sub\s+\Q$get[1]\E\b/m, 'the paths GET action exists');
like($controller, qr/travel_paths_summary/, 'both actions read the summary');
like($controller, qr/travel_paths_named/, 'the POST action names the places');

# --------------------------------------------------------------- the help topic
my $topic = read_file("$root/perl/help/topics_people.pl");
like($topic, qr/usual paths and the spots you have stood at once/, 'the travel topic names usual paths and once spots');

# --------------------------------------------------------------- the loader map
my $loader = read_file("$root/lib/JawnOS/Domain/Loader.pm");
like($loader, qr/travel_paths_build/, 'the paths subs are registered in the domain loader');

done_testing();
