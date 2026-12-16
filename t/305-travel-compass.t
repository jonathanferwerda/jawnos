# tests-for: templates/travel/travel.html.ep public/js/manager/travel.js public/js/manager/travel/01_map_render_points.js public/js/manager/travel/08_compass.js lib/JawnOS/Controller/manager_travel.pm lib/JawnOS/Routes/manager_travel.pm lib/JawnOS/Domain/Sensors.pm lib/JawnOS/Domain/Loader.pm perl/help/topics_people.pl
# covers:    The Travel compass. The map carries a rose in its top right corner;
#            the browser's own deviceorientation is the fast path and the
#            phone's rotation vector through the device bridge is the true-north
#            fallback (and the tap); the quaternion is turned into a clockwise
#            heading, with a relative reading marked and absent sensors named;
#            and the help topic says how the corner works.

use strict;
use warnings;
use utf8;
use Test::More;
use File::Slurp qw(read_file);

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use JawnOSTest;

my $root = root();

# ---- the corner ------------------------------------------------------------
my $template = read_file("$root/templates/travel/travel.html.ep");
like($template, qr/id="travel_compass"/, 'the map carries a compass control');
like($template, qr/class="travel_compass_needle"/, 'with a needle');
like($template, qr/class="travel_compass_text"/, 'and the heading beneath it');
like($template, qr/hint="<%= &subs::ui\('Compass'\) %>"/, 'the control names itself for the Labels overlay');
my $wrap = index($template, 'id="travel_map_wrap"');
my $compass = index($template, 'id="travel_compass"');
my $hint = index($template, 'class="travel_map_hint"');
ok($wrap >= 0 && $compass > $wrap && $hint > $compass,
	'the rose sits inside the map, in the top right corner');

# ---- the script ------------------------------------------------------------
my $part = read_file("$root/public/js/manager/travel/08_compass.js");
like($part, qr/function travelCompassStart\(\)/, 'the part starts with the map');
like($part, qr/addEventListener\('deviceorientationabsolute'/, 'it reads the absolute orientation event');
like($part, qr/addEventListener\('deviceorientation'/, 'and the plain one');
like($part, qr{url: '/manager/travel/heading'}, 'the bridge is the fallback route');
like($part, qr/heading_source === 'bridge'/, 'a bridge reading is kept apart from a browser one');
like($part, qr/heading_source === 'relative' \? '~' : ''/, 'a relative heading is marked, not passed off as north');
like($part, qr/travelCompassT\('No compass'\)/, 'an absent compass says so');
like($part, qr/travelCompassT\('Tap for compass'\)/, 'and a press-gated one asks for the tap');
like($part, qr/window\.JawnSensors/, 'the app bridge is the first choice');
like($part, qr/JawnSensors\.available\(\)/, 'a machine without a rotation vector is asked');
like($part, qr/JawnSensors\.start\(\)/, 'the native listener starts with the map');
like($part, qr/JawnSensors\.stop\(\)/, 'and stops with it');
like($part, qr/JawnSensors\.heading\(\)/, 'the frame reads the latest heading');
like($part, qr/requestAnimationFrame\(travelCompassNativeFrame\)/, 'the native reading runs on the frame');
like($part, qr/heading_source: 'native'/, 'a native reading names its source');
like($part, qr/function travelCompassHide\(\)/, 'a missing compass has a hide');
like($part, qr/this\.style\.display = 'none'/, 'which takes the rose off the map');
like($part, qr/setInterval\(travelCompassTick, 150\)/, 'the bridge is asked several times a second');
like($part, qr/find\('\.travel_compass_needle'\)\.css\('transform', 'rotate\('/, 'the needle turns to the heading');

my $viewer = read_file("$root/public/js/manager/travel/01_map_render_points.js");
like($viewer, qr/travelMapRender\(response, w\);\s*\n\s*if \(typeof travelCompassStart === 'function'\) \{ travelCompassStart\(\); \}/,
	'the viewer starts it once the map is drawn');
like(read_file("$root/public/js/manager/travel.js"), qr/08_compass\.js/, 'the split index names the part');

# ---- the route -------------------------------------------------------------
my $routes = read_file("$root/lib/JawnOS/Routes/manager_travel.pm");
my $ctrl   = read_file("$root/lib/JawnOS/Controller/manager_travel.pm");
like($routes, qr/\[\s*54321\s*,\s*'get'\s*,\s*'\/manager\/travel\/heading'\s*,\s*'action_54321'\s*\]/,
	'GET /manager/travel/heading is registered');
like($ctrl, qr/sub action_54321 \{\s*my \$c = shift;/, 'action_54321 is defined');
like($ctrl, qr/sensor_phone_heading\(600\)/, 'the route asks the domain for a heading');

# ---- the heading itself ----------------------------------------------------
subs::preload('sensor_rotation_heading');
subs::preload('sensor_phone_heading');

# A rotation vector is [x, y, z, w]. The phone points along its own +y, so the
# identity is north and a turn about z gives the clockwise heading.
is(subs::sensor_rotation_heading([0, 0, 0, 1]), 0, 'level and facing north is 0');
is(subs::sensor_rotation_heading([0, 0, -0.70710678, 0.70710678]), 90, 'a quarter turn to the east is 90');
is(subs::sensor_rotation_heading([0, 0, 1, 0]), 180, 'half a turn is south');
is(subs::sensor_rotation_heading([0, 0, 0.70710678, 0.70710678]), 270, 'the other quarter is west');
is(subs::sensor_rotation_heading([0, 0, -2, 2]), 90, 'an unnormalized quaternion reads the same');
is(subs::sensor_rotation_heading({ x => 0, y => 0, z => -0.70710678, w => 0.70710678 }), 90,
	'a named hash of channels reads the same');
is(subs::sensor_rotation_heading([0, 0, 0, 0]), undef, 'a zero quaternion has no direction');
is(subs::sensor_rotation_heading([0, 0, 0, 0.1]), undef, 'a reset event is not a direction');
is(subs::sensor_rotation_heading([0, 0, 0]), undef, 'three channels are not a quaternion');
is(subs::sensor_rotation_heading(['x', 0, 0, 1]), undef, 'a non-number is refused');
is(subs::sensor_rotation_heading(undef), undef, 'and no value is no heading');

{
	no warnings 'redefine';
	*subs::sensor_phone_read = sub {
		my ($type) = @_;
		return { ok => 1, values => [0, 0, -0.70710678, 0.70710678],
			name => 'Samsung Rotation Vector', accuracy => 3, timestamp_ns => 42 }
			if $type eq 'rotation_vector';
		return { error => 'sensor_unavailable' };
	};
}
my $reading = subs::sensor_phone_heading(600);
is($reading->{'ok'}, 1, 'a bridge reading is ok');
is($reading->{'heading'}, 90, 'and carries the heading');
is($reading->{'source'}, 'rotation_vector', 'with its source named');
is($reading->{'name'}, 'Samsung Rotation Vector', 'and the sensor that answered');

{
	no warnings 'redefine';
	*subs::sensor_phone_read = sub { return { error => 'permission_denied' }; };
}
my $refused = subs::sensor_phone_heading(600);
is($refused->{'ok'}, 0, 'a refused sensor is not ok');
is($refused->{'error'}, 'permission_denied', 'and its word is kept');

# ---- the help topic --------------------------------------------------------
my $help = read_file("$root/perl/help/topics_people.pl");
like($help, qr/controls => \[[^\]]*\bCompass\b/, 'the topic names the Compass control');
like($help, qr/08_compass\.js/, 'and lists the compass part');
like($help, qr/several times a second/, 'the words promise the live reading');
like($help, qr/The compass in the top right corner of the map turns with the phone/,
	'the words say where it is and what it does');

done_testing();
