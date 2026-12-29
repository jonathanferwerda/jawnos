# tests-for: lib/JawnOS/Domain/TravelPlace.pm lib/JawnOS/Domain/Loader.pm lib/JawnOS/Controller/manager_travel.pm lib/JawnOS/Routes/manager_travel.pm perl/help/topics_people.pl
# covers:    A named place becomes its OpenStreetMap boundary: the name is cleaned
#            and escaped, the Overpass query names the boundary-like tag groups,
#            way geometry and a relation's outer members become plate polygons
#            (inner rings dropped), a ring is capped at 200 points and closed,
#            and the route row answers POST /manager/travel/place_shape.

use strict;
use warnings;
no warnings 'once';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use File::Slurp qw(read_file);
use JawnOSTest;

my $root = root();
subs::preload('travel_place_clean_name travel_place_radius travel_place_centre travel_place_query travel_place_kind travel_place_close_ring travel_place_simplify travel_place_area_m2 travel_place_parse travel_place_exact travel_place_cache_key plate_branch_escape');

# --------------------------------------------------------------- the name
is(subs::travel_place_clean_name("  Warwick  Conservation Area "), 'Warwick Conservation Area', 'a place name is trimmed and folded');
is(subs::travel_place_clean_name(''), '', 'an empty name is refused');
ok(length(subs::travel_place_clean_name('x' x 500)) <= 80, 'an over-long name is bounded');
is(subs::travel_place_clean_name(undef), '', 'no name is empty');

# --------------------------------------------------------------- the radius and centre
is(subs::travel_place_radius(undef), 20000, 'no radius takes the default');
is(subs::travel_place_radius(10), 1000, 'a tiny radius is clamped up to 1 km');
is(subs::travel_place_radius(999999), 50000, 'a huge radius is clamped down to 50 km');
is(subs::travel_place_radius('5000'), 5000, 'a numeric radius is read');
ok(!defined subs::travel_place_radius('far'), 'a non-numeric radius is refused');

my $c = subs::travel_place_centre(43.5, -80.5);
is($c->{'lat'}, 43.5, 'a centre reads its latitude');
is($c->{'lon'}, -80.5, 'a centre reads its longitude');
ok(!defined subs::travel_place_centre('', ''), 'no centre is a centre');
ok(!defined subs::travel_place_centre(200, -80.5), 'a latitude past the pole is not a centre');
ok(!defined subs::travel_place_centre(43.5, -181), 'a longitude past the meridian is not a centre');

# --------------------------------------------------------------- the query
my $q = subs::travel_place_query('Warwick Conservation Area', { lat => 43.5, lon => -80.5 }, 20000);
like($q, qr/\[out:json\]\[timeout:25\]/, 'the query asks for JSON with a timeout');
like($q, qr/out geom;/, 'the query asks for member geometry');
like($q, qr/\["name"~"Warwick\\ Conservation\\ Area",i\]/, 'the name is escaped and matched without case');
like($q, qr/\["boundary"\]/, 'the boundary tag group is asked');
like($q, qr/\["leisure"~"park\|nature_reserve\|golf_course"\]/, 'the leisure tag group is asked');
like($q, qr/\["landuse"~"forest\|meadow\|recreation_ground\|conservation"\]/, 'the landuse tag group is asked');
like($q, qr/\["natural"~"wood\|wetland"\]/, 'the natural tag group is asked');
like($q, qr/\(around:20000,43\.5000000,-80\.5000000\)/, 'a centre bounds the search');
unlike($q, qr/\(around:/, 'no centre means no around clause') if 0;
my $q_wide = subs::travel_place_query('Somewhere', undef, undef);
unlike($q_wide, qr/around:/, 'no centre means no around clause');
is(subs::travel_place_query('', undef, undef), '', 'an empty name builds no query');
like(subs::travel_place_query('a"b', undef, undef), qr/a\\+"b/, 'a quote is escaped in the query');

# --------------------------------------------------------------- the kind
is(subs::travel_place_kind({ boundary => 'protected_area' }), 'protected_area', 'a boundary tag names the kind');
is(subs::travel_place_kind({ leisure => 'nature_reserve' }), 'nature_reserve', 'a leisure tag names the kind');
is(subs::travel_place_kind({ landuse => 'forest' }), 'forest', 'a landuse tag names the kind');
is(subs::travel_place_kind({ natural => 'wood' }), 'wood', 'a natural tag names the kind');
is(subs::travel_place_kind({}), '', 'no tag is no kind');

# --------------------------------------------------------------- the ring
my $ring = subs::travel_place_close_ring([ { lat => 43.0, lon => -80.0 }, { lat => 43.1, lon => -80.0 }, { lat => 43.1, lon => -79.9 } ]);
is(scalar @{$ring}, 4, 'a three-point ring closes');
is($ring->[-1]{'lat'}, 43.0, 'the closing point repeats the first');
is($ring->[-1]{'lon'}, -80.0, 'in both coordinates');
is(scalar @{ subs::travel_place_close_ring([ { lat => 43.0, lon => -80.0 }, { lat => 43.1, lon => -80.0 } ]) }, 0, 'two points are not a polygon');
my $already = subs::travel_place_close_ring([ { lat => 0, lon => 0 }, { lat => 0, lon => 1 }, { lat => 1, lon => 1 }, { lat => 0, lon => 0 } ]);
is(scalar @{$already}, 4, 'an already closed ring is not closed twice');

# --------------------------------------------------------------- the simplification
my @big = map { { lat => 43 + ($_ / 1000), lon => -80 } } ( 0 .. 499 );
my $simp = subs::travel_place_simplify(\@big, 200);
ok(scalar @{$simp} <= 201, 'a huge ring is capped (200 points plus the closing repeat)');
is($simp->[0]{'lat'}, 43.0, 'the first point is kept');
is($simp->[-1]{'lat'}, 43.0, 'and the ring closes');
is($simp->[-1]{'lon'}, -80, 'in both coordinates');
my $small = subs::travel_place_simplify([ { lat => 0, lon => 0 }, { lat => 0, lon => 1 }, { lat => 1, lon => 1 } ], 200);
is(scalar @{$small}, 4, 'a small ring passes through closed');
is(scalar @{ subs::travel_place_simplify([], 200) }, 0, 'no points simplify to nothing');

# area: a one-degree square near the equator is about 12,300 km2
my $sq = [ { lat => 0, lon => 0 }, { lat => 0, lon => 1 }, { lat => 1, lon => 1 }, { lat => 1, lon => 0 } ];
my $area = subs::travel_place_area_m2($sq);
ok($area > 1.2e10 && $area < 1.3e10, "a one-degree square's area is about 12,300 km2 (got $area)");
ok(subs::travel_place_area_m2([ { lat => 0, lon => 0 } ]) == 0, 'a single point has no area');

# --------------------------------------------------------------- the Overpass parse
my $body = {
	elements => [
		{
			type => 'way', id => 11,
			tags => { name => 'Warwick Conservation Area', boundary => 'protected_area' },
			geometry => [ { lat => 43.0, lon => -80.0 }, { lat => 43.2, lon => -80.0 }, { lat => 43.2, lon => -79.8 }, { lat => 43.0, lon => -79.8 } ],
		},
		{
			type => 'relation', id => 22,
			tags => { name => 'Big Park', leisure => 'park' },
			members => [
				{ type => 'way', role => 'outer', geometry => [ { lat => 44.0, lon => -81.0 }, { lat => 44.3, lon => -81.0 }, { lat => 44.3, lon => -80.7 }, { lat => 44.0, lon => -80.7 } ] },
				{ type => 'way', role => 'inner', geometry => [ { lat => 44.1, lon => -80.9 }, { lat => 44.2, lon => -80.9 }, { lat => 44.2, lon => -80.8 }, { lat => 44.1, lon => -80.8 } ] },
			],
		},
		{ type => 'node', id => 33, tags => { name => 'Just a shop' }, lat => 43.0, lon => -80.0 },
	],
};
my $places = subs::travel_place_parse($body);
is(scalar @{$places}, 2, 'a way and a relation become candidates; a node is skipped');
is($places->[0]{'id'}, 'relation/22', 'the bigger ground sorts first');
is($places->[0]{'kind'}, 'park', 'the relation carries its kind');
is(scalar @{ $places->[0]{'areas'} }, 1, 'only the outer ring of a multipolygon is kept');
is($places->[0]{'areas'}[0]{'shape'}, 'polygon', 'an area is a polygon');
ok($places->[0]{'area_m2'} > $places->[1]{'area_m2'}, 'the candidate names its area in square metres');
is($places->[1]{'name'}, 'Warwick Conservation Area', 'the way keeps its name');
ok($places->[1]{'bbox'}{'nw'}{'lat'} > $places->[1]{'bbox'}{'se'}{'lat'}, 'a candidate carries a bbox');
is(ref(subs::travel_place_parse({})), 'ARRAY', 'an empty body parses to an array');
is(scalar @{ subs::travel_place_parse({ elements => [] }) }, 0, 'no elements means no candidates');

my $exact = subs::travel_place_exact($places, 'warwick conservation area');
is(scalar @{$exact}, 1, 'an exact name match finds one candidate');
is($exact->[0]{'id'}, 'way/11', 'and it is the right one');
is(scalar @{ subs::travel_place_exact($places, 'Somewhere Else') }, 0, 'a name nobody has finds none');

# --------------------------------------------------------------- the cache key
is(subs::travel_place_cache_key('Warwick Conservation Area', undef, 5000), 'warwick conservation area||5000', 'the cache key carries the name and radius');
is(subs::travel_place_cache_key('A B', { lat => 43.5, lon => -80.5 }, 5000), 'a b|43.500,-80.500|5000', 'and the centre when one is given');

# ------------------------------------------------------------- the route row
my $routes = read_file("$root/lib/JawnOS/Routes/manager_travel.pm");
my @row = $routes =~ /\[\s*(\d+)\s*,\s*'post'\s*,\s*'\/manager\/travel\/place_shape'\s*,\s*'(action_\d+)'\s*\]/;
is(scalar @row, 2, 'the place_shape POST route is registered') or diag("rows: " . scalar @row);
is($row[1], "action_$row[0]", 'the place row names the action for its own index');
isnt($row[0], 99000, 'the place row has its own route index');

my $controller = read_file("$root/lib/JawnOS/Controller/manager_travel.pm");
like($controller, qr/^\s*sub\s+\Q$row[1]\E\b/m, 'the place action exists in the controller');
my ($pbody) = $controller =~ /^sub\s+\Q$row[1]\E\b(.*?)(?=^sub\s|\z)/ms;
$pbody //= '';
like($pbody, qr/travel_place_clean_name/, 'the action cleans the name with the domain helper');
like($pbody, qr/travel_place_shape_lookup/, 'the action runs the shared lookup helper');
# The lookup itself is shared with the plate route (slice 4), so the
# query/parse/cache contract is read from that helper's body.
my ($lbody) = $controller =~ /^sub\s+travel_place_shape_lookup\b(.*?)(?=^sub\s|\z)/ms;
$lbody //= '';
like($lbody, qr/travel_place_query/, 'the lookup builds the query with the domain helper');
like($lbody, qr/travel_place_parse/, 'the lookup parses the Overpass answer with the domain helper');
like($lbody, qr/overpass-api\.de\/api\/interpreter/, 'the query goes to the Overpass interpreter');
like($lbody, qr/context\s*=>\s*'travel_place_shape'/, 'the answer is cached under its own context');
like($lbody, qr/warranty\s*=>\s*'-7d'/, 'the answer is kept for a week');
like($pbody, qr/none\s*=>/, 'an empty answer says no boundary was found');

# --------------------------------------------------------------- the help topic
my $topic = read_file("$root/perl/help/topics_people.pl");
like($topic, qr/OpenStreetMap for the place.*own boundary polygon/, 'the travel topic mentions the OpenStreetMap boundary route');

done_testing();
