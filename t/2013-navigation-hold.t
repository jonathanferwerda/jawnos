# tests-for: lib/JawnOS/Domain/Headless.pm
# covers:    navigation_hold_export writes gps_hold/gps_geofences from the same plate
#            duties the automation reads (inside, nearest, hold, circles).

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);
use File::Temp qw(tempdir);
use JSON::PP ();
use Mojo::JSON qw(encode_json);
use JawnOSTest;

my $install = JawnOSTest::isolate();

subs::preload($_) for qw(
	navigation_hold_export navigation_interval
	plate_contains plate_distance_km plate_reach_km plate_has_ground plate_anchor plate_ground_for
);

my $NOW = 1_800_000_000_000;
local *subs::rightNow = sub { return $NOW };
my $minute = 60 * 1000;
my $old = $NOW - 2 * 60 * $minute;

# ------------------------------------------------------- plate hold + hints
my $app = 'holdnav';
my $sign = 'holdnav-sign';
my $rows = &subs::db_query("select uuid from settings where setting='home_plate_duties'")->hashes;
foreach my $row ( @{$rows} ) {
	&subs::db_delete('settings', { uuid => $row->{'uuid'} }) if defined $row->{'uuid'};
}

my $circle = sub {
	my ($lat, $lon, $r) = @_;
	return { shape => 'circle', lat => $lat, lon => $lon, radius_m => $r };
};

my @duties = (
	# 250 m reach -> 500 m wake circle; key is sanitised and cut to eight chars.
	{ uuid => 'ABCD-1234-5678', placement => 'within', action => 'start', areas => [ $circle->(43.0, -81.0, 250) ] },
	# Same anchor and radius: a duplicate hint, not a second circle.
	{ uuid => 'beef-5678', placement => 'within', action => 'start', areas => [ $circle->(43.0, -81.0, 250) ] },
	# 100 m reach -> the 200 m floor.
	{ uuid => 'cafe-9999', placement => 'within', action => 'start', areas => [ $circle->(43.5, -81.5, 100) ] },
	# A duty for another device is not this machine's hint.
	{ uuid => 'dead-0000', device => 'someone-else', areas => [ $circle->(44.0, -82.0, 4000) ] },
	# 5000 m reach -> the 5000 m cap.
	{ uuid => 'f00d-1111', placement => 'within', action => 'start', areas => [ $circle->(45.0, -83.0, 5000) ] },
);

&subs::setting_setter({ app => $app, setting => 'home_plate', value => encode_json({}) });
&subs::setting_setter({ app => $app, setting => 'home_plate_duties', value => encode_json(\@duties) });

no warnings 'redefine';
local *subs::navigation_interval = sub { return 240 };

my $inside_dir = tempdir(CLEANUP => 1);
my $inside = &subs::navigation_hold_export({
	signatorial => $sign,
	dir => $inside_dir,
	loc => { latitude => 43.0, longitude => -81.0, time => $old, accuracy => 12 },
});

is($inside->{'inside'}, 1, 'a fix inside the duty is inside');
is($inside->{'nearest_m'}, 0, 'inside reports zero metres to the nearest plate');
is($inside->{'until'}, $NOW + 900_000, 'inside holds for fifteen minutes');

my $hold = JSON::PP::decode_json(read_file("$inside_dir/gps_hold"));
ok($hold->{'inside'}, 'gps_hold marks inside');
is($hold->{'at'}, $old, 'gps_hold at is the fix time');
is($hold->{'until'}, $NOW + 900_000, 'gps_hold until is server now plus the hold');
is($hold->{'nearest_m'}, 0, 'gps_hold nearest_m is zero inside');
is($hold->{'reason'}, 'plate', 'gps_hold reason is plate');
is($hold->{'pace_s'}, 240, 'gps_hold pace_s is the navigation interval');

my $fences = JSON::PP::decode_json(read_file("$inside_dir/gps_geofences"));
is($fences->{'at'}, $NOW, 'gps_geofences at is server now');
is(scalar @{ $fences->{'circles'} }, 3, 'one hint per distinct usable duty ground');
is($fences->{'circles'}[0]{'key'}, 'holdnav:abcd1234', 'the key is sanitised app plus eight uuid chars');
is($fences->{'circles'}[0]{'radius_m'}, 500, 'the wake radius is twice the reach');
cmp_ok($fences->{'circles'}[0]{'lat'}, '==', 43.0, 'the hint uses the plate anchor latitude');
cmp_ok($fences->{'circles'}[0]{'lon'}, '==', -81.0, 'the hint uses the plate anchor longitude');
is($fences->{'circles'}[1]{'radius_m'}, 200, 'a small reach is raised to the 200 m floor');
is($fences->{'circles'}[2]{'radius_m'}, 5000, 'a large reach is capped at 5000 m');
is($fences->{'circles'}[2]{'key'}, 'holdnav:f00d1111', 'the capped duty keeps its own key');

my $travel_dir = tempdir(CLEANUP => 1);
my $travel = &subs::navigation_hold_export({
	signatorial => $sign,
	dir => $travel_dir,
	loc => { latitude => 40.0, longitude => -80.0, time => $old, accuracy => 12 },
});

is($travel->{'inside'}, 0, 'a far fix is outside every duty');
cmp_ok($travel->{'nearest_m'}, '>', 0, 'and reports a positive distance');
is($travel->{'until'}, $NOW + 1_800_000, 'a far fix caps the hold at thirty minutes');
my $travel_hold = JSON::PP::decode_json(read_file("$travel_dir/gps_hold"));
ok(!$travel_hold->{'inside'}, 'gps_hold marks the far fix outside');
is($travel_hold->{'reason'}, 'travel', 'gps_hold reason is travel');
is($travel_hold->{'nearest_m'}, $travel->{'nearest_m'}, 'gps_hold writes the reported distance');

# A reading just outside whose own accuracy still reaches the plate counts as
# inside for the hold hint: a loose fix must not wake the GPS as if the machine
# had left.
my $loose_dir = tempdir(CLEANUP => 1);
my $loose = &subs::navigation_hold_export({
	signatorial => $sign,
	dir => $loose_dir,
	loc => { latitude => 43.0024, longitude => -81.0, time => $old, accuracy => 50 },
});
is($loose->{'inside'}, 1, 'a loose reading just outside the duty is treated as inside');
is($loose->{'until'}, $NOW + 900_000, 'and holds for fifteen minutes like an inside fix');
is($loose->{'nearest_m'}, 0, 'and reports zero metres inside');

# No plate has ground: the hint says travel and the whole world is the distance.
&subs::db_delete('settings', { app => $app, setting => 'home_plate_duties' });
my $none_dir = tempdir(CLEANUP => 1);
my $none = &subs::navigation_hold_export({
	signatorial => $sign,
	dir => $none_dir,
	loc => { latitude => 43.0, longitude => -81.0, time => $old, accuracy => 12 },
});
is($none->{'inside'}, 0, 'no plate ground means not inside');
is($none->{'nearest_m'}, 1_000_000, 'no plate ground means the sentinel distance');
is($none->{'until'}, $NOW + 1_800_000, 'no plate ground still caps the hold');
is(scalar @{ $none->{'circles'} }, 0, 'no plate ground writes no circles');
my $none_hold = JSON::PP::decode_json(read_file("$none_dir/gps_hold"));
is($none_hold->{'reason'}, 'travel', 'no plate ground writes the travel reason');

done_testing();
