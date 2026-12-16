package Manager;

# The house's small state store: the laundry, a room's temperature, the doors,
# and the phone's own sensors. It is not an appliance and it never invents one. A
# sensor or a person writes a reading here, and the spoken resolver reads it
# back; until something reports, a read says it does not know rather than
# guessing.
#
# The store is the house settings row (app=house, device=all), one JSON document
# per kind: laundry { state }, room_climate { rooms }, door { doors }, sensors
# { environment, presence, activity } and sensor_room { room }. The helpers that
# read and write it live in Domain::ErrandVoice (laundry, rooms, doors) and
# Domain::Sensors (the phone's sensors), so the voice path and these routes share
# one shape.
use strict;
use warnings;
use utf8;

# GET /manager/house/laundry
sub action_99730 {
	my $c = shift;
	my $state = &subs::_errand_state_read('laundry');
	my $s = lc($state->{'state'} // '');
	my %known = map { $_ => 1 } qw(dry wet damp);
	unless ($known{$s}) {
		return $c->render(json => {
			ok => 1, known => 0, state => '', updated => ($state->{'updated'} // 0),
		});
	}
	$c->render(json => {
		ok => 1, known => 1, state => $s, updated => ($state->{'updated'} // 0),
	});
}

# POST /manager/house/laundry
#
# A sensor writes "state=dry" (or wet, damp); a simple dry contact writes
# "dry=1". Anything else is refused, because a wrong state is worse than none.
sub action_99731 {
	my $c = shift;
	my $state = lc($c->param('state') // '');
	$state =~ s/^\s+|\s+$//g;
	if (!length $state) {
		my $dry = $c->param('dry');
		if (defined $dry && length $dry) {
			$state = $dry =~ /^(?:1|true|yes|on|dry)$/i ? 'dry' : 'wet';
		}
	}
	my %known = map { $_ => 1 } qw(dry wet damp);
	return $c->render(json => { ok => 0, error => 'state' }) unless $known{$state};
	my $saved = &subs::_errand_state_write('laundry', { state => $state });
	$c->render(json => {
		ok => 1, state => $state, updated => ($saved->{'updated'} // 0),
	});
}

# GET /manager/house/room_climate
#
# With a room, that room's reading; with none, the one room that has a reading.
# More than one room and no room named is ambiguous, and the answer says so by
# leaving known false, so the voice path can decline instead of picking a room.
sub action_99732 {
	my $c = shift;
	my $state = &subs::_errand_state_read('room_climate');
	my $rooms = (ref $state->{'rooms'} eq 'HASH') ? $state->{'rooms'} : {};
	my $room = &subs::_errand_key($c->param('room'));
	if (!length $room) {
		my @keys = sort keys %{$rooms};
		return $c->render(json => { ok => 1, known => 0, rooms => \@keys }) unless @keys;
		return $c->render(json => {
			ok => 1, known => 0, ambiguous => 1, rooms => \@keys,
		}) if @keys > 1;
		$room = $keys[0];
	}
	my $row = $rooms->{$room};
	my $label = join(' ', split /_+/, $room);
	unless (ref $row eq 'HASH' && defined $row->{'temperature'}) {
		return $c->render(json => {
			ok => 1, known => 0, room => $room, label => $label,
			rooms => [ sort keys %{$rooms} ],
		});
	}
	$c->render(json => {
		ok => 1, known => 1, room => $room, label => $label,
		temperature => $row->{'temperature'}, unit => ($row->{'unit'} || 'C'),
		(defined $row->{'humidity'} && !ref $row->{'humidity'} ? (humidity => $row->{'humidity'}) : ()),
		updated => ($row->{'updated'} // $state->{'updated'} // 0),
	});
}

# POST /manager/house/room_climate
#
# A board or a person writes one room's reading: room, temperature and, when it
# is Fahrenheit, unit=F. The room is a key, so a later write to the same room
# replaces only that room and leaves the others alone.
sub action_99733 {
	my $c = shift;
	my $room = &subs::_errand_key($c->param('room'));
	return $c->render(json => { ok => 0, error => 'room' }) unless length $room;
	my $t = $c->param('temperature');
	$t = $c->param('value') unless defined $t;
	return $c->render(json => { ok => 0, error => 'temperature' })
		unless defined $t && $t =~ /^-?\d+(?:\.\d+)?$/;
	my $unit = $c->param('unit') || 'C';
	$unit = $unit =~ /^f/i ? 'F' : 'C';
	my $state = &subs::_errand_state_read('room_climate');
	my $rooms = (ref $state->{'rooms'} eq 'HASH') ? $state->{'rooms'} : {};
	my $now = &subs::rightNow();
	$rooms->{$room} = { temperature => $t + 0, unit => $unit, updated => $now };
	&subs::_errand_state_write('room_climate', { rooms => $rooms });
	$c->render(json => {
		ok => 1, room => $room, label => join(' ', split /_+/, $room),
		temperature => $t + 0, unit => $unit, updated => $now,
	});
}

# GET /manager/house/door
#
# The lock state of a door, written by a lock or a person. A door the house has
# never heard from is known false; the answer is "not known", never a guess.
sub action_99734 {
	my $c = shift;
	my $state = &subs::_errand_state_read('door');
	my $doors = (ref $state->{'doors'} eq 'HASH') ? $state->{'doors'} : {};
	my $door = &subs::_errand_door_key($c->param('door'));
	if (!length $door) {
		my @keys = sort keys %{$doors};
		return $c->render(json => { ok => 1, known => 0, doors => \@keys }) unless @keys;
		return $c->render(json => {
			ok => 1, known => 0, ambiguous => 1, doors => \@keys,
		}) if @keys > 1;
		$door = $keys[0];
	}
	my $row = $doors->{$door};
	my $label = join(' ', split /_+/, $door);
	unless (ref $row eq 'HASH' && exists $row->{'locked'}) {
		return $c->render(json => {
			ok => 1, known => 0, door => $door, label => $label,
			doors => [ sort keys %{$doors} ],
		});
	}
	$c->render(json => {
		ok => 1, known => 1, door => $door, label => $label,
		locked => ($row->{'locked'} ? 1 : 0),
		updated => ($row->{'updated'} // $state->{'updated'} // 0),
	});
}

# POST /manager/house/door
#
# A lock or a person records one door. "locked=1" and "locked=0" are the two
# answers; "locked" and "unlocked" are accepted as the same thing. The security
# padlock routes report the screen's own lock, not the front door, so they are
# deliberately not read here.
sub action_99735 {
	my $c = shift;
	my $door = &subs::_errand_door_key($c->param('door'));
	return $c->render(json => { ok => 0, error => 'door' }) unless length $door;
	my $raw = $c->param('locked');
	my $locked;
	if (defined $raw) {
		$locked = 1 if $raw =~ /^(?:1|true|yes|locked|on)$/i;
		$locked = 0 if $raw =~ /^(?:0|false|no|unlocked|off)$/i;
	}
	return $c->render(json => { ok => 0, error => 'locked' }) unless defined $locked;
	my $state = &subs::_errand_state_read('door');
	my $doors = (ref $state->{'doors'} eq 'HASH') ? $state->{'doors'} : {};
	my $now = &subs::rightNow();
	$doors->{$door} = { locked => $locked, updated => $now };
	&subs::_errand_state_write('door', { doors => $doors });
	$c->render(json => {
		ok => 1, door => $door, label => join(' ', split /_+/, $door),
		locked => $locked, updated => $now,
	});
}

# GET /manager/home/sensors
#
# The phone's own sensors, read through the device bridge and kept in the house
# store. A document younger than a minute is answered as it stands; an older
# one is sampled first. With no bridge the answer is still ok, names what was
# missing, and keeps the previous reading rather than inventing one.
sub action_99736 {
	my $c = shift;
	$c->render(json => &_sensor_house_json(&subs::sensor_house_sample_if_stale(60)));
}

# POST /manager/home/sensors
#
# The phone may push a sample (scalar parameters, or a JSON body with a readings
# hash); with none, the sensors are sampled now. The posted values are
# normalized and merged, and the stored document comes back.
sub action_99737 {
	my $c = shift;
	my %posted;
	foreach my $key (qw(light light_lux pressure pressure_hpa proximity steps
		step_counter temperature temperature_name ambient_temperature
		humidity humidity_pct relative_humidity)) {
		my $v = $c->param($key);
		$posted{$key} = $v if defined $v && !ref $v;
	}
	my $body = eval { $c->req->json };
	if (ref $body eq 'HASH') {
		foreach my $key (keys %{$body}) {
			$posted{$key} = $body->{$key} if !ref $body->{$key} && !exists $posted{$key};
		}
		$posted{'readings'} = $body->{'readings'} if ref $body->{'readings'} eq 'HASH';
	}
	my $sample;
	if (ref $posted{'readings'} eq 'HASH') {
		my %readings;
		foreach my $type (qw(light pressure proximity step_counter step_detector
			ambient_temperature relative_humidity)) {
			my $v = $posted{'readings'}{$type};
			$v = $v->{'value'} if ref $v eq 'HASH';
			next if ref $v || !defined $v;
			next unless "$v" =~ /^-?\d+(?:\.\d+)?$/;
			$readings{$type} = { value => $v + 0 };
		}
		if (keys %readings) {
			$sample = {
				captured_at => &subs::rightNow(),
				readings => \%readings, missing => [], errors => {},
			};
		}
	}
	delete $posted{'readings'};
	$sample ||= &subs::sensor_house_sample_from_params(\%posted);
	$sample ||= &subs::sensor_house_sample();
	$c->render(json => &_sensor_house_json(&subs::sensor_house_state_write($sample)));
}

# POST /manager/home/sensors/room
#
# Name the room the phone's credible temperature is written into as room_climate.
# An empty room clears it; the reading then stays in the sensors document and no
# room is guessed.
sub action_99738 {
	my $c = shift;
	my $room = $c->param('room');
	$room = $c->param('name') unless defined $room;
	$room = '' if ref $room;
	$c->render(json => &subs::sensor_house_room_write($room));
}

# The JSON a sensors read or write answers, and the one sentence a spoken turn
# says. The same shape serves GET and POST, so a phone push and a live sample
# read alike.
sub _sensor_house_json {
	my ($doc) = @_;
	$doc = {} unless ref $doc eq 'HASH';
	my $env = ref $doc->{'environment'} eq 'HASH' ? $doc->{'environment'} : {};
	my $presence = ref $doc->{'presence'} eq 'HASH' ? $doc->{'presence'} : {};
	my $activity = ref $doc->{'activity'} eq 'HASH' ? $doc->{'activity'} : {};
	my $known = 0;
	foreach my $v (values %{$env}) { $known = 1 if defined $v && !ref $v; }
	$known = 1 if defined $presence->{'near'};
	$known = 1 if defined $activity->{'steps'};
	my $missing = ref $doc->{'missing'} eq 'ARRAY' ? $doc->{'missing'} : [];
	my $errors = ref $doc->{'errors'} eq 'HASH' ? $doc->{'errors'} : {};
	my $room = $doc->{'room'} // &subs::sensor_house_room_read();
	return {
		ok => 1,
		known => $known ? 1 : 0,
		updated => ($doc->{'updated'} // 0),
		status => ($doc->{'status'} // ($known ? 'ok' : 'unknown')),
		environment => $env,
		presence => $presence,
		activity => $activity,
		missing => $missing,
		errors => $errors,
		room => $room,
		speech => &_sensor_house_speech($known, $env, $presence, $activity),
	};
}

sub _sensor_house_speech {
	my ($known, $env, $presence, $activity) = @_;
	return &subs::ui('There is no sensor reading yet.') unless $known;
	my @parts;
	push @parts, ($env->{'light_lux'} == int($env->{'light_lux'}) ? int($env->{'light_lux'}) : $env->{'light_lux'}) . ' lux'
		if defined $env->{'light_lux'} && !ref $env->{'light_lux'};
	push @parts, ($env->{'pressure_hpa'} + 0) . ' hectopascals'
		if defined $env->{'pressure_hpa'} && !ref $env->{'pressure_hpa'};
	push @parts, ($env->{'temperature_c'} + 0) . ' degrees Celsius'
		if defined $env->{'temperature_c'} && !ref $env->{'temperature_c'};
	push @parts, ($env->{'humidity_pct'} + 0) . ' percent humidity'
		if defined $env->{'humidity_pct'} && !ref $env->{'humidity_pct'};
	my $sentence;
	if (@parts) {
		$sentence = 'The sensors read ' . join(', ', @parts) . '.';
	}
	elsif (defined $activity->{'steps'} && !ref $activity->{'steps'}) {
		$sentence = 'The step counter reads ' . int($activity->{'steps'}) . ' steps.';
	}
	elsif (defined $presence->{'near'}) {
		$sentence = $presence->{'near'} ? 'Something is close to the phone.' : 'Nothing is close to the phone.';
	}
	else {
		$sentence = 'There is no sensor reading yet.';
	}
	return &subs::ui($sentence);
}

1;
