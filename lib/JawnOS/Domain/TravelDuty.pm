package subs;

# Place-derived home plate duties: a named place whose OpenStreetMap boundary
# (Domain/TravelPlace.pm) becomes a duty in the app's `home_plate_duties` - the
# same shape the map's own flag writes, so `navigation_automation` on every GPS
# fix (start inside / stop outside) and the Travel map's area drawing need no
# new reader. This module is the pure half: validate, build, merge. The
# controller owns the lookup, the settings write and the peer relay.

use strict;
use warnings;
use utf8;
use feature 'signatures';
no warnings 'experimental::signatures';
no warnings 'uninitialized';

use constant TRAVEL_DUTY_PLACEMENTS => ( 'within', 'without' );
use constant TRAVEL_DUTY_ACTIONS => ( 'start', 'record', 'stop' );
use constant TRAVEL_DUTY_AREA_CAP => 60;
use constant TRAVEL_DUTY_POINT_CAP => 200;

sub _travel_duty_num {
	my ($value) = @_;
	return undef unless defined $value && !ref $value && "$value" =~ /^-?\d+(?:\.\d+)?$/;
	return 0 + $value;
}

# The duty's behaviour, with the same defaults and vocabulary the map's own
# flag uses: `placement` is where the duty fires (within = arriving, without =
# leaving), `action` is what it does (start, record, stop).
sub travel_duty_behaviour {
	my ($placement, $action) = @_;
	$placement = lc("$placement");
	$placement = 'within' unless grep { $placement eq $_ } TRAVEL_DUTY_PLACEMENTS;
	$action = lc("$action");
	$action = 'start' unless grep { $action eq $_ } TRAVEL_DUTY_ACTIONS;
	return ( $placement, $action );
}

# A boundary area from a caller (slice 3's candidate `areas`): polygon points
# that are valid coordinates, capped so a duty row cannot grow without bound.
# Returns undef for an area that is not a usable polygon.
sub travel_duty_area {
	my ($area) = @_;
	return undef unless ref $area eq 'HASH';
	my $points = $area->{'points'};
	return undef unless ref $points eq 'ARRAY';
	my @out;
	foreach my $p ( @{$points} ) {
		next unless ref $p eq 'HASH';
		my $lat = _travel_duty_num($p->{'lat'} // $p->{'latitude'});
		my $lon = _travel_duty_num($p->{'lon'} // $p->{'longitude'});
		next unless defined $lat && defined $lon;
		next unless $lat >= -90 && $lat <= 90 && $lon >= -180 && $lon <= 180;
		push @out, { lat => sprintf('%.7f', $lat), lon => sprintf('%.7f', $lon) };
	}
	return undef unless scalar @out >= 3;
	# the ring is kept closed: a repeated last point is harmless and a missing
	# one is put back, so every polygon reader sees the same shape
	if ($out[0]{'lat'} != $out[-1]{'lat'} || $out[0]{'lon'} != $out[-1]{'lon'}) {
		push @out, { lat => $out[0]{'lat'}, lon => $out[0]{'lon'} };
	}
	if (scalar @out > TRAVEL_DUTY_POINT_CAP + 1) {
		my @open = @out;
		pop @open;
		my $stride = scalar(@open) / (TRAVEL_DUTY_POINT_CAP - 1);
		my @kept;
		for (my $i = 0; $i < TRAVEL_DUTY_POINT_CAP - 1; $i++) {
			my $idx = int($i * $stride + 0.5);
			$idx = $#open if $idx > $#open;
			push @kept, $open[$idx] unless @kept && $kept[-1]{'lat'} == $open[$idx]{'lat'} && $kept[-1]{'lon'} == $open[$idx]{'lon'};
		}
		push @kept, $open[-1] unless @kept && $kept[-1]{'lat'} == $open[-1]{'lat'} && $kept[-1]{'lon'} == $open[-1]{'lon'};
		push @kept, { lat => $kept[0]{'lat'}, lon => $kept[0]{'lon'} } if @kept >= 3;
		@out = @kept if scalar @kept >= 4;
	}
	return { shape => 'polygon', points => \@out };
}

# The duty to store: the app it belongs to, its name, its placement/action, an
# optional device and the ground (polygon areas), normalised through
# plate_normalize so it is the map flag's own shape. Undef when there is no
# usable ground (never a guessed circle), no app, or no name.
sub travel_duty_build {
	my ($opts) = @_;
	$opts = {} unless ref $opts eq 'HASH';
	my $app = lc("$opts->{'app'}");
	$app =~ s/^\s+|\s+$//g;
	return undef unless length $app && $app =~ /^[a-z0-9_\-]+$/;
	my $name = join ' ', split ' ', ("$opts->{'name'}");
	return undef unless length $name;
	$name = substr($name, 0, 80);
	my @areas;
	foreach my $a ( @{ (ref $opts->{'areas'} eq 'ARRAY' ? $opts->{'areas'} : []) } ) {
		my $area = travel_duty_area($a);
		push @areas, $area if $area;
		last if @areas >= TRAVEL_DUTY_AREA_CAP;
	}
	return undef unless @areas;
	my ($placement, $action) = travel_duty_behaviour($opts->{'placement'}, $opts->{'action'});
	my $uuid = ($opts->{'uuid'} && "$opts->{'uuid'}" =~ /^[A-Za-z0-9_\-]{4,40}$/) ? "$opts->{'uuid'}" : &subs::random_string_creator(22);
	my %plate = (
		uuid => $uuid,
		timestamp => &subs::rightNow(),
		placement => $placement,
		action => $action,
		self => 'on',
		app => $app,
		device => (defined $opts->{'device'} ? "$opts->{'device'}" : ''),
		name => $name,
		source => (defined $opts->{'source'} ? "$opts->{'source'}" : 'osm'),
		kind => 'area',
		areas => \@areas,
	);
	&subs::plate_normalize(\%plate);
	# plate_normalize mirrors the anchor and radius; a place plate keeps the
	# boundary's own centre, so the mirror is harmless and older readers agree
	return \%plate;
}

# Put a duty into an app's `home_plate_duties` list: replace the row with the
# same uuid when there is one, else append. Returns the new list.
sub travel_duty_merge {
	my ($duties, $plate) = @_;
	my @out = grep { ref $_ eq 'HASH' } @{ (ref $duties eq 'ARRAY' ? $duties : []) };
	return \@out unless ref $plate eq 'HASH' && defined $plate->{'uuid'};
	my $uuid = "$plate->{'uuid'}";
	@out = grep { ("$_->{'uuid'}" // '') ne $uuid } @out;
	push @out, $plate;
	return \@out;
}

# The duty shape navigation_automation reads, as a plain check: ground present,
# reach > 0 (an empty pattern or an empty polygon has none), placement and
# action in the reader's vocabulary. Used by the route to refuse a bad duty
# before it is written.
sub travel_duty_ok {
	my ($plate) = @_;
	return 0 unless ref $plate eq 'HASH';
	return 0 unless &subs::plate_has_ground($plate);
	return 0 unless &subs::plate_reach_km($plate) > 0;
	return 0 unless scalar @{ &subs::plate_areas($plate) };
	return 0 unless grep { ("$plate->{'placement'}" // '') eq $_ } TRAVEL_DUTY_PLACEMENTS;
	return 0 unless grep { ("$plate->{'action'}" // '') eq $_ } TRAVEL_DUTY_ACTIONS;
	return 1;
}

1;
