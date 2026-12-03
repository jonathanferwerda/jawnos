package Manager;

# The house's small state store: the laundry, a room's temperature and the
# doors. It is not an appliance and it never invents one. A sensor or a person
# writes a reading here, and the spoken resolver reads it back; until something
# reports, a read says it does not know rather than guessing.
#
# The store is the house settings row (app=house, device=all), one JSON document
# per kind: laundry { state }, room_climate { rooms }, door { doors }. The
# helpers that read and write it live in Domain::ErrandVoice, so the voice path
# and these routes share one shape.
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

1;
