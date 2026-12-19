package subs;

# The phone's own sensors, read into the house's small state store.
#
# The phone serves the device bridge (Say.pm device_call); sensor.read asks one
# sensor by name and answers the app's result hash, or undef when no bridge is
# connected. This module samples the sensors a house can use (light, proximity,
# pressure, the step counter, and ambient temperature/humidity when a phone has
# them) and keeps one JSON document under app=house, setting=sensors - the same
# store laundry, room_climate and door use, through the same read/write helpers
# in Domain::ErrandVoice. It never invents a reading: a sensor the phone refuses
# or does not have keeps the previous value and names its error.
#
# Temperature is the trap. TYPE_AMBIENT_TEMPERATURE on many phones reports the
# battery's temperature, not the room's. So a reading becomes phone_temperature_c
# unless the sensor's own name/vendor says it is a real ambient/room sensor, and
# only such a credible reading - with a room configured - is written into
# room_climate. With no room configured the value stays in the sensors document;
# the house never guesses which room the phone is in.
use strict;
use warnings;
use utf8;
use feature 'signatures';
no warnings 'experimental::signatures';

# The sensors a house can use, in sampling order. Relative humidity and ambient
# temperature are optional: most phones do not have them, so a miss is normal.
my @HOUSE_SENSORS = qw(
	light proximity pressure step_counter step_detector
	ambient_temperature relative_humidity
);

# ---- the bridge ------------------------------------------------------------

# One sensor.read through the device bridge. The app's own timeout is in
# milliseconds; the socket wait is a little longer so a slow-but-real answer is
# not thrown away. Returns the app's result hash (which may carry {error}) or
# undef when the bridge is not there.
sub sensor_phone_read($type, $timeout_ms = undef) {
	return undef unless defined $type && !ref $type && length $type;
	$timeout_ms = 800
		unless defined $timeout_ms && !ref $timeout_ms && $timeout_ms =~ /^\d+$/ && $timeout_ms > 0;
	my $wait = int($timeout_ms / 1000) + 2;
	my $result = eval {
		&subs::device_call(
			'sensor.read',
			{ type => $type, timeout_ms => 0 + $timeout_ms },
			$wait,
		);
	};
	return ref $result eq 'HASH' ? $result : undef;
}

# ---- heading ----------------------------------------------------------------

# A rotation vector is [x, y, z, w]: the quaternion that turns the phone's own
# axes into the world's (x east, y north, z up). The phone points along its own
# +y, so that axis lands on the rotation matrix's second column and the heading
# is atan2(east, north). Android builds that column as (2(xy - wz),
# 1 - 2(xx + zz), ...), which is what this reads. Rounded to a tenth of a degree,
# the precision the picture records keep.
sub sensor_rotation_heading($values) {
	my @v;
	if (ref $values eq 'ARRAY') { @v = @{$values}; }
	elsif (ref $values eq 'HASH') { @v = map { $values->{$_} } qw(x y z w); }
	else { return undef; }
	return undef if @v < 4;
	for my $v (@v[0 .. 3]) {
		return undef if !defined $v || ref $v;
		return undef unless "$v" =~ /^-?(?:\d+(?:\.\d*)?|\.\d+)(?:[eE][-+]?\d+)?$/;
	}
	my ($x, $y, $z, $w) = map { $_ + 0 } @v[0 .. 3];
	my $length = sqrt($x * $x + $y * $y + $z * $z + $w * $w);
	# A reset event can report four near-zero values; that is not a
	# quaternion and its direction is meaningless.
	return undef if $length < 0.5;
	($x, $y, $z, $w) = map { $_ / $length } ($x, $y, $z, $w);
	my $east  = 2 * ($x * $y - $w * $z);
	my $north = 1 - 2 * ($x * $x + $z * $z);
	return undef if abs($east) < 1e-9 && abs($north) < 1e-9;
	my $heading = atan2($east, $north) * 180 / 3.141592653589793;
	$heading += 360 while $heading < 0;
	$heading -= 360 while $heading >= 360;
	my $rounded = sprintf('%.1f', $heading) + 0;
	$rounded = 0 if $rounded >= 360;
	return $rounded;
}

# One heading through the bridge, in the shape a route can render. The phone's
# rotation vector is the sensor that knows true north, so a missing or refused
# one is an error the caller can name rather than a zero.
sub sensor_phone_heading($timeout_ms = 600) {
	$timeout_ms = 600
		unless defined $timeout_ms && !ref $timeout_ms && $timeout_ms =~ /^\d+$/ && $timeout_ms > 0;
	my $result = &sensor_phone_read('rotation_vector', $timeout_ms);
	my $error = &_sensor_error($result);
	return { ok => 0, type => 'rotation_vector', error => $error } if length $error;
	my $heading = &sensor_rotation_heading($result->{'values'});
	return { ok => 0, type => 'rotation_vector', error => 'no_value' } unless defined $heading;
	return {
		ok => 1,
		type => 'rotation_vector',
		heading => $heading,
		source => 'rotation_vector',
		name => ($result->{'name'} // ''),
		accuracy => ($result->{'accuracy'} // 0) + 0,
		timestamp_ns => ($result->{'timestamp_ns'} // 0) + 0,
	};
}

# The error a result names, or '' when it carries a value. A missing result is a
# bridge outage; an app refusal is its own word (permission_denied, timeout, ...).
sub _sensor_error($result) {
	return 'bridge_unavailable' unless ref $result eq 'HASH';
	my $err = $result->{'error'} // '';
	return "$err" if length $err && !ref $err;
	return '' if $result->{'ok'};
	return 'sensor_unavailable';
}

# The first real number in a result's values. A sensor may answer a hash of
# channels, a bare array or a scalar; any non-numeric channel is skipped.
sub _sensor_number($result) {
	return undef unless ref $result eq 'HASH';
	return undef if length($result->{'error'} // '');
	my $values = $result->{'values'};
	if (ref $values eq 'HASH') {
		foreach my $key (sort keys %{$values}) {
			my $v = $values->{$key};
			next if ref $v || !defined $v;
			return $v + 0 if "$v" =~ /^-?\d+(?:\.\d+)?$/;
		}
	}
	elsif (ref $values eq 'ARRAY') {
		foreach my $v (@{$values}) {
			next if ref $v || !defined $v;
			return $v + 0 if "$v" =~ /^-?\d+(?:\.\d+)?$/;
		}
	}
	elsif (defined $values && !ref $values && "$values" =~ /^-?\d+(?:\.\d+)?$/) {
		return $values + 0;
	}
	foreach my $key (qw(value reading)) {
		my $v = $result->{$key};
		next if !defined $v || ref $v;
		return $v + 0 if "$v" =~ /^-?\d+(?:\.\d+)?$/;
	}
	return undef;
}

# Whether an ambient-temperature answer can be trusted as a room reading. A
# phone's default "Ambient Temperature" sensor is the battery's on many models,
# so only a name/vendor that names a room, an environment, or a real sensor part
# (BME280, SHT31, ...) qualifies; a battery/CPU/device word disqualifies it.
sub _sensor_temperature_credible($result) {
	return 0 unless ref $result eq 'HASH';
	my $label = lc(
		($result->{'name'} // '') . ' '
		. ($result->{'type_name'} // '') . ' '
		. ($result->{'vendor'} // '')
	);
	return 0 if $label =~ /\b(?:battery|cpu|device|phone|skin|board|charger|soc|gpu)\b/;
	return 1 if $label =~ /\b(?:room|environment|environmental|thermometer|thermistor)\b/;
	return 1 if $label =~ /\b(?:bme\d{3}|bmp\d{3}|sht\d{2}|dht\d{2}|htu\d{2})\b/;
	return 0;
}

# ---- the sample ------------------------------------------------------------

# Read every house sensor once and return a normalized sample. A sensor that is
# absent, refused or timed out is named in missing/errors, never fatal.
sub sensor_house_sample() {
	my $now = eval { &subs::rightNow() } || time() * 1000;
	my (%readings, @missing, %errors);
	foreach my $type (@HOUSE_SENSORS) {
		my $result = &sensor_phone_read($type);
		my $error = &_sensor_error($result);
		if (length $error) {
			push @missing, $type;
			$errors{$type} = $error;
			next;
		}
		my $number = &_sensor_number($result);
		if (!defined $number) {
			push @missing, $type;
			$errors{$type} = 'no_value';
			next;
		}
		$readings{$type} = { value => $number, result => $result };
	}
	return {
		captured_at => $now,
		readings => \%readings,
		missing => \@missing,
		errors => \%errors,
	};
}

# A sample posted by the phone. It accepts scalar parameters (light or light_lux,
# pressure, proximity, steps, temperature with an optional temperature_name,
# humidity) and returns the same sample shape sensor_house_sample() builds, or
# undef when nothing numeric was posted.
sub sensor_house_sample_from_params($params) {
	return undef unless ref $params eq 'HASH';
	my %readings;
	my %map = (
		light => 'light', light_lux => 'light',
		pressure => 'pressure', pressure_hpa => 'pressure',
		proximity => 'proximity',
		steps => 'step_counter', step_counter => 'step_counter',
		temperature => 'ambient_temperature', ambient_temperature => 'ambient_temperature',
		humidity => 'relative_humidity', humidity_pct => 'relative_humidity', relative_humidity => 'relative_humidity',
	);
	foreach my $param (sort keys %map) {
		my $type = $map{$param};
		next if exists $readings{$type};
		my $v = $params->{$param};
		next if ref $v || !defined $v;
		next unless "$v" =~ /^-?\d+(?:\.\d+)?$/;
		$readings{$type} = { value => $v + 0 };
	}
	return undef unless keys %readings;
	# A posted ambient reading may name itself, so the room/temperature caveat
	# applies the same to a phone push as to a live read.
	my $name = $params->{'temperature_name'} // '';
	if (exists $readings{'ambient_temperature'} && !ref $name && length $name) {
		$readings{'ambient_temperature'}{'result'} = { ok => 1, name => "$name" };
	}
	return {
		captured_at => (eval { &subs::rightNow() } || time() * 1000),
		readings => \%readings,
		missing => [],
		errors => {},
	};
}

# ---- the stored document ---------------------------------------------------

sub sensor_house_state_read() {
	my $doc = &subs::_errand_state_read('sensors');
	return ref $doc eq 'HASH' ? $doc : {};
}

# The configured room's key, or '' when none is set. It lives in the house store
# as its own small document, so the sensors document stays one sample.
sub sensor_house_room_read() {
	my $row = &subs::_errand_state_read('sensor_room');
	my $room = ref $row eq 'HASH' ? ($row->{'room'} // '') : '';
	return '' if ref $room;
	return "$room";
}

# Set (or, with an empty name, clear) the room the phone's credible temperature
# is written into. Returns the stored key and a spoken-friendly label.
sub sensor_house_room_write($name) {
	$name = '' if ref $name;
	my $key = length $name ? &subs::_errand_key($name) : '';
	my $label = $key ? join(' ', split /_+/, $key) : '';
	my $saved = &subs::_errand_state_write('sensor_room', {
		room => $key,
		label => $label,
	});
	return {
		ok => 1, room => $key, label => $label,
		updated => ($saved->{'updated'} // 0),
	};
}

# Extend one room_climate row with this sample's credible temperature and/or
# humidity. The room_climate document keeps its { rooms } shape, so the voice
# answer and the GET route read it unchanged.
sub _sensor_room_climate_write($room, $temperature, $humidity) {
	return unless defined $room && !ref $room && length $room;
	return unless defined $temperature || defined $humidity;
	my $state = &subs::_errand_state_read('room_climate');
	my $rooms = (ref $state->{'rooms'} eq 'HASH') ? { %{ $state->{'rooms'} } } : {};
	my $row = (ref $rooms->{$room} eq 'HASH') ? { %{ $rooms->{$room} } } : {};
	my $now = eval { &subs::rightNow() } || time() * 1000;
	if (defined $temperature) {
		$row->{'temperature'} = 0 + $temperature;
		$row->{'unit'} = 'C';
	}
	if (defined $humidity) {
		$row->{'humidity'} = 0 + $humidity;
	}
	$row->{'updated'} = $now;
	$row->{'source'} = 'phone';
	$rooms->{$room} = $row;
	&subs::_errand_state_write('room_climate', { rooms => $rooms });
	return $row;
}

# Merge one sample into the stored document and return it. A field this sample
# did not get keeps its previous value; the document's own status says whether
# the read was clean, degraded, or could not reach the bridge at all.
sub sensor_house_state_write($sample) {
	my $prev = &sensor_house_state_read();
	my $readings = (ref $sample eq 'HASH' && ref $sample->{'readings'} eq 'HASH')
		? $sample->{'readings'} : {};
	my $missing = (ref $sample eq 'HASH' && ref $sample->{'missing'} eq 'ARRAY')
		? $sample->{'missing'} : [];
	my $errors = (ref $sample eq 'HASH' && ref $sample->{'errors'} eq 'HASH')
		? $sample->{'errors'} : {};
	my $now = (ref $sample eq 'HASH' && defined $sample->{'captured_at'} && !ref $sample->{'captured_at'})
		? $sample->{'captured_at'} + 0
		: (eval { &subs::rightNow() } || time() * 1000);

	my %env = (ref $prev->{'environment'} eq 'HASH') ? %{ $prev->{'environment'} } : ();
	my %presence = (ref $prev->{'presence'} eq 'HASH') ? %{ $prev->{'presence'} } : ();
	my %activity = (ref $prev->{'activity'} eq 'HASH') ? %{ $prev->{'activity'} } : ();

	my $got = 0;
	if (exists $readings->{'light'}) {
		$env{'light_lux'} = $readings->{'light'}{'value'};
		$got++;
	}
	if (exists $readings->{'pressure'}) {
		$env{'pressure_hpa'} = $readings->{'pressure'}{'value'};
		$got++;
	}
	my $humidity;
	if (exists $readings->{'relative_humidity'}) {
		$humidity = $readings->{'relative_humidity'}{'value'};
		$env{'humidity_pct'} = $humidity;
		$got++;
	}
	if (exists $readings->{'proximity'}) {
		my $v = $readings->{'proximity'}{'value'};
		$presence{'near'} = ($v < 3) ? 1 : 0;
		$presence{'source'} = 'proximity';
		$presence{'updated'} = $now;
		$got++;
	}
	if (exists $readings->{'step_counter'}) {
		my $steps = $readings->{'step_counter'}{'value'};
		my $prev_steps = $activity{'steps'};
		if (defined $prev_steps && !ref $prev_steps && $prev_steps =~ /^\d+$/ && $steps >= $prev_steps) {
			$activity{'step_delta'} = $steps - $prev_steps;
		}
		$activity{'steps'} = $steps;
		$activity{'updated'} = $now;
		$got++;
	}
	elsif (exists $readings->{'step_detector'} && !defined $activity{'steps'}) {
		# The step detector is an event sensor; it seeds a count only when no
		# hardware counter has ever answered.
		$activity{'steps'} = $readings->{'step_detector'}{'value'};
		$activity{'updated'} = $now;
		$got++;
	}

	# The temperature caveat: a credible ambient reading is a room temperature;
	# anything else (the common phone ambient sensor) is the phone's own.
	my $ambient;
	my $credible = 0;
	if (exists $readings->{'ambient_temperature'}) {
		$ambient = $readings->{'ambient_temperature'}{'value'};
		$credible = &_sensor_temperature_credible($readings->{'ambient_temperature'}{'result'});
		$got++;
	}

	my $room = &sensor_house_room_read();
	my $room_written = 0;
	if (defined $ambient) {
		# Only a configured room with a credible sensor carries a room
		# temperature; every other ambient reading is the phone's own, so a
		# bare phone sensor never reads as the room and no room is guessed.
		if ($credible && length $room) {
			$env{'temperature_c'} = $ambient;
		}
		else {
			$env{'phone_temperature_c'} = $ambient;
		}
	}
	# Only a configured room receives a climate write, and only from a credible
	# reading (temperature) or a real humidity sensor. With no room the values
	# stay in this document; the house never guesses the room.
	if (length $room) {
		my $room_temp = (defined $ambient && $credible) ? $ambient : undef;
		if (defined $room_temp || defined $humidity) {
			&_sensor_room_climate_write($room, $room_temp, $humidity);
			$room_written = 1;
		}
	}

	my $status;
	if (!$got) {
		$status = 'bridge_unavailable';
	}
	elsif (@{$missing}) {
		$status = 'degraded';
	}
	else {
		$status = 'ok';
	}

	return &subs::_errand_state_write('sensors', {
		captured_at => $now,
		status => $status,
		environment => \%env,
		presence => \%presence,
		activity => \%activity,
		missing => $missing,
		errors => $errors,
		room => $room,
		room_written => $room_written ? 1 : 0,
	});
}

# The document a GET route reads. A document younger than $max_age_seconds is
# returned as it stands; an older one is refreshed from the phone first.
sub sensor_house_sample_if_stale($max_age_seconds = 60) {
	$max_age_seconds = 60
		unless defined $max_age_seconds && !ref $max_age_seconds && $max_age_seconds =~ /^\d+$/;
	my $doc = &sensor_house_state_read();
	my $now = eval { &subs::rightNow() } || time() * 1000;
	my $updated = ($doc->{'updated'} // 0) + 0;
	my $fresh = $updated > 0 && ($now - $updated) <= $max_age_seconds * 1000;
	unless ($fresh) {
		my $written = &sensor_house_state_write(&sensor_house_sample());
		$doc = $written if ref $written eq 'HASH';
	}
	return $doc;
}

# The phone's step counter feeds the same hourly step appointment as the watch.
# TYPE_STEP_COUNTER is cumulative since boot and only emits when a step moves
# it, so a poll while the phone is still times out: that is normal and loses
# nothing. The bridge is re-read often enough that the next reading catches up
# every step since the last one, and step_source_touch keeps the next span
# starting at the last check instead of hours back when the phone was still.
sub phone_steps_tick() {
	return { ok => 0, skipped => 'not_mobile' }
		unless &subs::device_setter() eq 'mobile';
	my $now_ms = eval { &subs::rightNow() } || time() * 1000;
	my $result = &sensor_phone_read('step_counter', 800);
	my $error = &_sensor_error($result);
	my $number = length $error ? undef : &_sensor_number($result);
	if (!defined $number) {
		&subs::step_source_touch('phone', $now_ms);
		return { ok => 0, skipped => (length $error ? $error : 'no_value') };
	}
	my $state = &subs::step_source_state_read('phone');
	my $base = (defined $state->{'counter'} && !ref $state->{'counter'}
		&& "$state->{'counter'}" =~ /^-?\d+(?:\.\d+)?$/)
		? $state->{'counter'} + 0 : 0;
	&subs::step_ingest([
		{ timestamp => int($now_ms / 1000), steps => $number }
	], $base, { source => 'phone' });
	return { ok => 1, steps => $number };
}

1;
