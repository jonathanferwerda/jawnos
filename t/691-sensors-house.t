# tests-for: lib/JawnOS/Domain/Sensors.pm lib/JawnOS/Controller/manager_house.pm lib/JawnOS/Routes/manager_house.pm lib/JawnOS/Domain/Loader.pm perl/gb/12_voice_actions_errand.pl perl/gb/app_actions.jawncode perl/gb/guide_tools.jawncode lib/JawnOS/Domain/Ai.pm lib/JawnOS/Manager/Part29.pm lib/JawnOS/Controller/manager_help.pm perl/help/topics_web.pl
# covers:    The phone's sensors in the house store. The three /manager/home/sensors
#            routes are registered and defined; a sample through a mocked
#            sensor.read reads light, proximity, pressure, steps and ambient
#            temperature into one sensors document; a refused, timed-out or
#            absent sensor keeps the previous value and names its error; the
#            stale sampler refreshes only an old document; the ambient
#            temperature is the phone's own unless the sensor names a room, and
#            room_climate is written only for a configured room with a credible
#            reading (humidity extends an existing row); and a posted sample is
#            normalized. The device bridge and the house store are stubbed, so
#            no phone and no database are touched.

use strict;
use warnings;
use utf8;
use Test::More;
use File::Slurp qw(read_file);

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use JawnOSTest;

# Load the domain modules before stubbing their names: AUTOLOAD would otherwise
# require the module later and overwrite the stub.
subs::preload('sensor_house_sample');
subs::preload('_errand_state_read');   # Domain::ErrandVoice
subs::preload('rightNow');             # Domain::Render

my $root = root();
my $routes = read_file("$root/lib/JawnOS/Routes/manager_house.pm");
my $ctrl   = read_file("$root/lib/JawnOS/Controller/manager_house.pm");
my $loader = read_file("$root/lib/JawnOS/Domain/Loader.pm");

# ---- the routes and their actions ------------------------------------------

like($routes,
	qr/\[\s*99736\s*,\s*'get'\s*,\s*'\/manager\/home\/sensors'\s*,\s*'action_99736'\s*\]/,
	'GET /manager/home/sensors is registered');
like($routes,
	qr/\[\s*99737\s*,\s*'post'\s*,\s*'\/manager\/home\/sensors'\s*,\s*'action_99737'\s*\]/,
	'POST /manager/home/sensors is registered');
like($routes,
	qr/\[\s*99738\s*,\s*'post'\s*,\s*'\/manager\/home\/sensors\/room'\s*,\s*'action_99738'\s*\]/,
	'POST /manager/home/sensors/room is registered');
for my $n (99736, 99737, 99738) {
	like($ctrl, qr/sub action_$n \{\s*my \$c = shift;/, "action_$n is defined");
}
like($ctrl, qr/sensor_house_sample_if_stale\(60\)/, 'the GET samples only when the document is stale');
like($loader, qr/JawnOS::Domain::Sensors' for qw\([^)]*\bsensor_house_sample\b/,
	'the domain module is mapped in the loader');

# ---- the stubs -------------------------------------------------------------

my %STORE;             # settings kind -> document
my $CLOCK = 1_700_000_000_000;
my $CALLS = 0;
my $DEVICE;            # per-test coderef(type) -> result

{
	no warnings 'redefine';
	*subs::_errand_state_read = sub {
		my ($kind) = @_;
		my $row = $STORE{$kind};
		return ref $row eq 'HASH' ? { %{$row} } : {};
	};
	*subs::_errand_state_write = sub {
		my ($kind, $data) = @_;
		my $state = ref $STORE{$kind} eq 'HASH' ? { %{ $STORE{$kind} } } : {};
		if (ref $data eq 'HASH') {
			$state->{$_} = $data->{$_} for keys %{$data};
		}
		$state->{'updated'} = $CLOCK;
		$STORE{$kind} = $state;
		return { %{$state} };
	};
	*subs::rightNow = sub { return $CLOCK };
	*subs::device_call = sub {
		my ($method, $args) = @_;
		$CALLS++;
		return undef unless defined $method && $method eq 'sensor.read';
		return undef unless ref $args eq 'HASH';
		return $DEVICE ? $DEVICE->($args->{'type'} // '') : undef;
	};
}

sub reset_state {
	%STORE = ();
	$CLOCK = 1_700_000_000_000;
	$CALLS = 0;
	$DEVICE = undef;
}

sub readings_map {
	my (%spec) = @_;
	return sub {
		my ($type) = @_;
		return $spec{$type};
	};
}

# ---- one good sample -------------------------------------------------------

reset_state();
$DEVICE = readings_map(
	light               => { ok => 1, values => { light => 120 } },
	proximity           => { ok => 1, values => { proximity => 0 } },
	pressure            => { ok => 1, values => { pressure => 1013.2 } },
	step_counter        => { ok => 1, values => { steps => 1000 } },
	step_detector       => { error => 'timeout' },
	ambient_temperature => { ok => 1, name => 'Battery Temperature', values => { temperature => 31.5 } },
	relative_humidity   => { error => 'sensor_unavailable' },
);

my $sample = subs::sensor_house_sample();
is($sample->{'readings'}{'light'}{'value'}, 120, 'light is read into the sample');
is($sample->{'readings'}{'step_counter'}{'value'}, 1000, 'the step counter is read');
is_deeply($sample->{'missing'}, [ 'step_detector', 'relative_humidity' ],
	'the timed-out and absent sensors are named missing');
is($sample->{'errors'}{'step_detector'}, 'timeout', 'the timeout keeps its own word');
is($sample->{'errors'}{'relative_humidity'}, 'sensor_unavailable', 'and so does an absent sensor');

my $doc = subs::sensor_house_state_write($sample);
is($doc->{'environment'}{'light_lux'}, 120, 'the document keeps the light reading');
is($doc->{'environment'}{'pressure_hpa'}, 1013.2, 'and the pressure');
is($doc->{'environment'}{'phone_temperature_c'}, 31.5,
	'a phone-named ambient sensor is stored as the phone temperature');
ok(!exists $doc->{'environment'}{'temperature_c'},
	'and is never mistaken for a room temperature');
is($doc->{'presence'}{'near'}, 1, 'a near proximity reading is presence near');
is($doc->{'activity'}{'steps'}, 1000, 'the step count is kept');
is($doc->{'status'}, 'degraded', 'a sample with a missing sensor is degraded, not clean');
ok(!exists $STORE{'room_climate'}, 'no room_climate is written with no room configured');

# ---- the step delta --------------------------------------------------------

reset_state();
$STORE{'sensors'} = { updated => $CLOCK - 5000, activity => { steps => 900 }, environment => {} };
$DEVICE = readings_map(step_counter => { ok => 1, values => { steps => 1000 } });
$doc = subs::sensor_house_state_write(subs::sensor_house_sample());
is($doc->{'activity'}{'step_delta'}, 100, 'the step delta is this count less the stored one');

# ---- degradation: a refused sensor keeps the previous value ----------------

reset_state();
$STORE{'sensors'} = {
	updated => $CLOCK - 5000,
	environment => { light_lux => 50 },
	presence => { near => 0 },
	activity => { steps => 900 },
};
$DEVICE = sub { return { error => 'permission_denied' } };
$doc = subs::sensor_house_state_write(subs::sensor_house_sample());
is($doc->{'environment'}{'light_lux'}, 50, 'a refused read keeps the previous light');
is($doc->{'activity'}{'steps'}, 900, 'and the previous step count');
is($doc->{'status'}, 'bridge_unavailable', 'with nothing read the document says the bridge is unavailable');
is($doc->{'errors'}{'light'}, 'permission_denied', 'and names the refusal');

# ---- bridge_unavailable: an absent bridge is not fatal ---------------------

reset_state();
$STORE{'sensors'} = { updated => $CLOCK - 5000, environment => { pressure_hpa => 1000 } };
$sample = subs::sensor_house_sample();
ok(!keys %{ $sample->{'readings'} }, 'no readings come back without a bridge');
is($sample->{'errors'}{'light'}, 'bridge_unavailable', 'the missing bridge is named');
$doc = subs::sensor_house_state_write($sample);
is($doc->{'environment'}{'pressure_hpa'}, 1000, 'the previous pressure is kept');
is($doc->{'status'}, 'bridge_unavailable', 'and the status is honest');

# ---- the stale sampler -----------------------------------------------------

reset_state();
$STORE{'sensors'} = {
	updated => $CLOCK - 10_000,
	environment => { light_lux => 10 },
	status => 'ok',
};
$DEVICE = readings_map(light => { ok => 1, values => { light => 20 } });
my $fresh = subs::sensor_house_sample_if_stale(60);
is($CALLS, 0, 'a document younger than the max age is not resampled');
is($fresh->{'environment'}{'light_lux'}, 10, 'the stored reading is returned');

$CLOCK += 61_000;
my $stale = subs::sensor_house_sample_if_stale(60);
cmp_ok($CALLS, '>', 0, 'an older document is resampled through the bridge');
is($stale->{'environment'}{'light_lux'}, 20, 'and the fresh reading is returned');
is($stale->{'updated'}, $CLOCK, 'the stored stamp moves with the sample');

# ---- the ambient-temperature caveat ---------------------------------------

reset_state();
$STORE{'sensor_room'} = { room => 'living_room', label => 'living room' };
$DEVICE = readings_map(
	ambient_temperature => { ok => 1, name => 'Ambient Temperature', values => { temperature => 31.5 } },
);
$doc = subs::sensor_house_state_write(subs::sensor_house_sample());
is($doc->{'environment'}{'phone_temperature_c'}, 31.5,
	'a plain "Ambient Temperature" sensor is the phone temperature');
ok(!exists $STORE{'room_climate'}, 'and is not written into a room even with a room set');

reset_state();
$STORE{'sensor_room'} = { room => 'living_room', label => 'living room' };
$DEVICE = readings_map(
	ambient_temperature => { ok => 1, name => 'Room Temperature', values => { temperature => 21.5 } },
);
$doc = subs::sensor_house_state_write(subs::sensor_house_sample());
is($doc->{'environment'}{'temperature_c'}, 21.5, 'a room-named sensor is a room temperature');
is($STORE{'room_climate'}{'rooms'}{'living_room'}{'temperature'}, 21.5,
	'and is written into the configured room');
is($STORE{'room_climate'}{'rooms'}{'living_room'}{'unit'}, 'C', 'in Celsius');
is($doc->{'room_written'}, 1, 'the document records that the room was written');

reset_state();
$DEVICE = readings_map(
	ambient_temperature => { ok => 1, name => 'Room Temperature', values => { temperature => 21.5 } },
);
$doc = subs::sensor_house_state_write(subs::sensor_house_sample());
is($doc->{'environment'}{'phone_temperature_c'}, 21.5,
	'a credible sensor with no room configured stays the phone temperature');
ok(!exists $doc->{'environment'}{'temperature_c'},
	'and is not stored as a room temperature');
ok(!exists $STORE{'room_climate'}, 'with no room to write');

# ---- humidity extends the room row; no room means no climate write ---------

reset_state();
$STORE{'sensor_room'} = { room => 'living_room', label => 'living room' };
$DEVICE = readings_map(
	ambient_temperature => { ok => 1, name => 'Room Temperature', values => { temperature => 22 } },
	relative_humidity   => { ok => 1, values => { humidity => 45 } },
);
$doc = subs::sensor_house_state_write(subs::sensor_house_sample());
is($STORE{'room_climate'}{'rooms'}{'living_room'}{'humidity'}, 45,
	'humidity extends the room row');
is($STORE{'room_climate'}{'rooms'}{'living_room'}{'temperature'}, 22,
	'beside the temperature');

reset_state();
$DEVICE = readings_map(
	relative_humidity => { ok => 1, values => { humidity => 45 } },
);
$doc = subs::sensor_house_state_write(subs::sensor_house_sample());
is($doc->{'environment'}{'humidity_pct'}, 45, 'humidity is kept in the sensors document');
ok(!exists $STORE{'room_climate'}, 'but no room_climate is written without a configured room');

# ---- the credibility test itself ------------------------------------------

ok(subs::_sensor_temperature_credible({ name => 'Room Temperature' }), 'a room sensor is credible');
ok(subs::_sensor_temperature_credible({ name => 'Bosch BME280' }), 'a real sensor part is credible');
ok(!subs::_sensor_temperature_credible({ name => 'Ambient Temperature' }), 'a bare ambient sensor is not');
ok(!subs::_sensor_temperature_credible({ name => 'Battery Temperature' }), 'a battery sensor is not');

# ---- a posted sample is normalized ----------------------------------------

reset_state();
my $posted = subs::sensor_house_sample_from_params({
	light => 55, pressure_hpa => 1005, steps => 42, humidity => 40,
});
ok(ref $posted eq 'HASH', 'a posted sample becomes a sample');
is($posted->{'readings'}{'light'}{'value'}, 55, 'light is mapped');
is($posted->{'readings'}{'step_counter'}{'value'}, 42, 'steps are mapped to the counter');
is($posted->{'readings'}{'relative_humidity'}{'value'}, 40, 'humidity is mapped');
ok(!defined subs::sensor_house_sample_from_params({ nothing => 1 }),
	'a post with no numeric value is no sample');

# ---- the room setting ------------------------------------------------------

reset_state();
my $saved = subs::sensor_house_room_write('Living Room');
is($saved->{'room'}, 'living_room', 'a room name becomes a key');
is($saved->{'label'}, 'living room', 'with a spoken label');
is(subs::sensor_house_room_read(), 'living_room', 'and reads back');
subs::sensor_house_room_write('');
is(subs::sensor_house_room_read(), '', 'an empty name clears the room');

done_testing();
