package subs;

# A proxy is a control layout a device wears in a place: the button slots a
# watch or deck should show, bound to the same plate areas the home-plate
# automation already reads. The layout is deliberately narrow - the slots and
# the room count only - so loading one never rewrites the device's voice, GPS,
# radio, WiFi or pairing. A proxy with no areas and fallback set is the layout
# used when the person is outside every known place.
#
# Storage is one settings row per device: app='embedded', setting='proxies',
# subsetting=<chip_id>, device='all'. The row is house-wide, so a proxy saved on
# one machine is the same proxy on every machine that serves the device.
#
# Matching reuses Domain::Plates: a fix is inside a proxy when any of its areas
# contains it, and overlapping proxies are ordered by the smallest reach so a
# tight trail polygon beats a wide "outside home" circle.

use strict;
use warnings;
use utf8;

use Clone qw(clone);
use Mojo::JSON qw(decode_json encode_json);

# The keys that are control slots, not device specs. A watch and a deck number
# their buttons b1..bN; a board names the component and the pin (relay28).
sub proxy_slot_regex {
	my ($edt) = @_;
	return qr/^(?:relay|led|servo|irtx|button|switch|pot|irrx)\d+$/
		if ($edt || '') eq 'microcontroller';
	return qr/^b\d+$/;
}

sub proxy_is_slot {
	my ($edt, $key) = @_;
	return 0 unless defined $key && length $key;
	return $key =~ proxy_slot_regex($edt) ? 1 : 0;
}

# What a proxy stores from a live operator door: every slot, and the room count.
# Nothing from __specs besides room_count, and never __shutup (the live pairing
# patience), so a load cannot un-pair or re-provision the device.
sub proxy_snapshot {
	my ($op_d, $edt) = @_;
	my $snapshot = { slots => {} };
	return $snapshot unless ref $op_d eq 'HASH';
	my $re = proxy_slot_regex($edt);
	foreach my $key ( keys %{$op_d} ) {
		next unless $key =~ $re;
		next unless ref $op_d->{$key} eq 'HASH';
		$snapshot->{'slots'}->{$key} = clone( $op_d->{$key} );
	}
	my $rooms = $op_d->{'__specs'}->{'room_count'};
	$snapshot->{'room_count'} = 0 + $rooms if defined $rooms && $rooms =~ /^\d+$/;
	return $snapshot;
}

# Put a snapshot back on a live door. The slots are replaced wholesale (a slot
# removed from the proxy must disappear), the room count follows when the
# snapshot has one, and every other __specs key and __shutup stay exactly as
# they were.
sub proxy_apply {
	my ($op_d, $snapshot, $edt) = @_;
	$op_d = {} unless ref $op_d eq 'HASH';
	$snapshot = {} unless ref $snapshot eq 'HASH';
	my $re = proxy_slot_regex($edt);
	delete $op_d->{$_} for grep { /$re/ } keys %{$op_d};
	my $slots = ref $snapshot->{'slots'} eq 'HASH' ? $snapshot->{'slots'} : {};
	foreach my $key ( keys %{$slots} ) {
		next unless $key =~ $re;
		next unless ref $slots->{$key} eq 'HASH';
		$op_d->{$key} = clone( $slots->{$key} );
	}
	my $rooms = $snapshot->{'room_count'};
	if (defined $rooms && $rooms =~ /^\d+$/) {
		$op_d->{'__specs'} = {} unless ref $op_d->{'__specs'} eq 'HASH';
		$op_d->{'__specs'}->{'room_count'} = 0 + $rooms;
	}
	return $op_d;
}

# A stored proxy, made safe: an identity, a name, the slot vocabulary for its
# device, and normalised plate areas. plate_normalize also keeps the latitude
# and longitude mirror every older reader expects.
sub proxy_normalize {
	my ($proxy) = @_;
	return undef unless ref $proxy eq 'HASH';
	$proxy->{'uuid'} = &random_string_creator(22) unless defined $proxy->{'uuid'} && length $proxy->{'uuid'};
	$proxy->{'timestamp'} = &rightNow() unless defined $proxy->{'timestamp'} && length $proxy->{'timestamp'};
	$proxy->{'edt'} = 'watch' unless defined $proxy->{'edt'} && length $proxy->{'edt'};
	$proxy->{'name'} = 'Proxy' unless defined $proxy->{'name'} && length $proxy->{'name'};
	$proxy->{'areas'} = [] unless ref $proxy->{'areas'} eq 'ARRAY';
	my $re = proxy_slot_regex($proxy->{'edt'});
	my %slots;
	if (ref $proxy->{'slots'} eq 'HASH') {
		foreach my $key ( keys %{$proxy->{'slots'}} ) {
			next unless $key =~ $re;
			next unless ref $proxy->{'slots'}->{$key} eq 'HASH';
			$slots{$key} = $proxy->{'slots'}->{$key};
		}
	}
	$proxy->{'slots'} = \%slots;
	$proxy->{'room_count'} = 0 + $proxy->{'room_count'}
		if defined $proxy->{'room_count'} && $proxy->{'room_count'} =~ /^\d+$/;
	$proxy->{'fallback'} = $proxy->{'fallback'} ? 1 : 0;
	&plate_normalize($proxy);
	return $proxy;
}

# Move a proxy's ground to a new fix, keeping its shape: a circle re-centres, a
# box or a path/polygon shifts every point by the same delta. The anchor is the
# first area's anchor, so a proxy with several areas moves as one piece.
sub proxy_move_to {
	my ($proxy, $lat, $lon) = @_;
	return $proxy unless ref $proxy eq 'HASH';
	return $proxy unless defined $lat && defined $lon && $lat ne '' && $lon ne '';
	my $anchor = &plate_anchor($proxy);
	return $proxy unless $anchor;
	my $dlat = $lat - $anchor->{'lat'};
	my $dlon = $lon - $anchor->{'lon'};
	foreach my $area ( @{ $proxy->{'areas'} || [] } ) {
		next unless ref $area eq 'HASH';
		my $shape = &plate_area_shape($area);
		if ($shape eq 'circle') {
			$area->{'lat'} = (0 + $area->{'lat'}) + $dlat if defined $area->{'lat'};
			$area->{'lon'} = (0 + $area->{'lon'}) + $dlon if defined $area->{'lon'};
		}
		elsif ($shape eq 'box') {
			foreach my $corner ( qw/nw se/ ) {
				next unless ref $area->{$corner} eq 'HASH';
				$area->{$corner}->{'lat'} = (0 + $area->{$corner}->{'lat'}) + $dlat;
				$area->{$corner}->{'lon'} = (0 + $area->{$corner}->{'lon'}) + $dlon;
			}
		}
		elsif (ref $area->{'points'} eq 'ARRAY') {
			foreach my $point ( @{ $area->{'points'} } ) {
				next unless ref $point eq 'HASH';
				my $plat = defined $point->{'lat'} ? 'lat' : 'latitude';
				my $plon = defined $point->{'lon'} ? 'lon' : 'longitude';
				$point->{$plat} = (0 + $point->{$plat}) + $dlat if defined $point->{$plat};
				$point->{$plon} = (0 + $point->{$plon}) + $dlon if defined $point->{$plon};
			}
		}
	}
	&plate_normalize($proxy);
	return $proxy;
}

# The proxy a fix wears, or undef. An area that contains the fix wins; among
# overlapping areas the smallest reach wins, then the newest. With no containing
# area the fallback proxy stands in. The answer is
#   { proxy => {...}, inside => 0|1, distance => km or undef }
# so a caller can tell "inside a named place" from "the elsewhere layout".
sub proxy_for {
	my ($proxies, $lat, $lon) = @_;
	return undef unless ref $proxies eq 'ARRAY';
	my ($best, $best_reach, $best_ts);
	my ($fallback, $fallback_ts);
	my $have_fix = defined $lat && defined $lon && $lat ne '' && $lon ne '';
	foreach my $proxy ( @{$proxies} ) {
		next unless ref $proxy eq 'HASH';
		my $ts = 0 + ($proxy->{'timestamp'} || 0);
		if ($proxy->{'fallback'}) {
			if (!$fallback || $ts > $fallback_ts) {
				$fallback = $proxy;
				$fallback_ts = $ts;
			}
			next;
		}
		next unless $have_fix;
		next unless &plate_contains($proxy, $lat, $lon);
		my $reach = &plate_reach_km($proxy);
		$reach = 1_000_000 unless $reach > 0;
		next unless $reach > 0;
		if (!$best || $reach < $best_reach || ($reach == $best_reach && $ts > $best_ts)) {
			$best = $proxy;
			$best_reach = $reach;
			$best_ts = $ts;
		}
	}
	return undef unless $best || $fallback;
	return {
		proxy => ($best || $fallback),
		inside => ($best ? 1 : 0),
		distance => ($best ? 0 : undef)
	};
}

# The list the Proxies pill draws: every proxy with its distance from the fix,
# split into the ones within the scope (metres) and the rest. The fallback is
# carried separately so the UI can name it "Elsewhere".
sub proxy_list {
	my ($proxies, $lat, $lon, $scope_m) = @_;
	my $km = (defined $scope_m && $scope_m =~ /^\d+$/ && $scope_m > 0) ? $scope_m / 1000 : 0.2;
	my (@near, @far, $fallback);
	my $have_fix = defined $lat && defined $lon && $lat ne '' && $lon ne '';
	foreach my $proxy ( @{ $proxies || [] } ) {
		next unless ref $proxy eq 'HASH';
		if ($proxy->{'fallback'}) {
			$fallback = $proxy;
			next;
		}
		my $distance = $have_fix ? &plate_distance_km($proxy, $lat, $lon) : undef;
		my $row = { %{$proxy} };
		$row->{'distance_km'} = $distance;
		$row->{'inside'} = ($have_fix && &plate_contains($proxy, $lat, $lon)) ? 1 : 0;
		$row->{'reach_km'} = &plate_reach_km($proxy);
		if ($have_fix && defined $distance && $distance <= $km) {
			push @near, $row;
		}
		else {
			push @far, $row;
		}
	}
	@near = sort { ($a->{'distance_km'} <=> $b->{'distance_km'}) || (($a->{'reach_km'} || 1e9) <=> ($b->{'reach_km'} || 1e9)) } @near;
	@far = sort { ($a->{'distance_km'} // 1e9) <=> ($b->{'distance_km'} // 1e9) } @far;
	return { near => \@near, far => \@far, fallback => $fallback };
}

sub proxy_read {
	my ($chip_id) = @_;
	return [] unless defined $chip_id && length $chip_id;
	my $raw = &setting_grabber({
		app => 'embedded', setting => 'proxies', subsetting => $chip_id, device => 'all'
	});
	my $list = eval { decode_json($raw || '') } || [];
	$list = [] unless ref $list eq 'ARRAY';
	return [ grep { ref $_ eq 'HASH' } @{$list} ];
}

sub proxy_write {
	my ($chip_id, $list) = @_;
	return unless defined $chip_id && length $chip_id;
	$list = [] unless ref $list eq 'ARRAY';
	&setting_setter({
		app => 'embedded', setting => 'proxies', subsetting => $chip_id, device => 'all',
		value => encode_json($list)
	});
	return $list;
}

sub proxy_find {
	my ($proxies, $uuid) = @_;
	return undef unless defined $uuid && length $uuid && ref $proxies eq 'ARRAY';
	foreach my $proxy ( @{$proxies} ) {
		next unless ref $proxy eq 'HASH';
		return $proxy if ($proxy->{'uuid'} || '') eq $uuid;
	}
	return undef;
}

# Every device that has a proxy row, for the fix-time pass.
sub proxy_rows {
	my $rows = &db_query(
		"select distinct subsetting from settings where app = 'embedded' and setting = 'proxies' and value is not null and value != '[]'"
	)->hashes;
	return [ grep { defined $_->{'subsetting'} && length $_->{'subsetting'} } @{$rows} ];
}

# Apply the proxy a fresh GPS fix belongs to, for every device that asked to
# follow places. Only a change is written: the same proxy on the next fix is a
# no-op, so a manual button change survives while the person stays in one place.
# A manual Load holds the layout for a while (proxy_manual_until) and this pass
# leaves it alone until that hold runs out.
sub proxy_automation {
	my ($fix, $provider) = @_;
	return unless ref $fix eq 'HASH';
	return unless (($provider || '') eq 'gps');
	my $lat = $fix->{'latitude'};
	my $lon = $fix->{'longitude'};
	return unless defined $lat && defined $lon && $lat ne '' && $lon ne '';
	my $signatorial = $fix->{'signatorial'} || &signatorial_designer();
	my $cache = &cache_get({ app => '__president', context => 'proxy_automation', subcontext => $signatorial });
	return if $cache && ($cache->{'timestamp'} || 0) + 5000 > &rightNow();
	&cache_set({ app => '__president', context => 'proxy_automation', subcontext => $signatorial }, { timestamp => &rightNow() });

	foreach my $row ( @{ &proxy_rows() } ) {
		my $chip_id = $row->{'subsetting'};
		my $proxies = &proxy_read($chip_id);
		next unless scalar @{$proxies};
		my $edt = $proxies->[0]->{'edt'} || '';
		next unless length $edt;
		$proxies = [ grep { ($_->{'edt'} || $edt) eq $edt } @{$proxies} ];
		my $raw = &embedded_operator_door($edt, $chip_id);
		my $op_d = eval { decode_json($raw || '') } || {};
		next unless ref $op_d eq 'HASH';
		next unless (($op_d->{'__specs'}->{'proxy_follow'} || '') eq 'on');
		my $hold = $op_d->{'__specs'}->{'proxy_manual_until'};
		next if defined $hold && $hold =~ /^\d+$/ && $hold > &rightNow();
		my $match = &proxy_for($proxies, $lat, $lon);
		next unless $match && $match->{'proxy'};
		my $uuid = $match->{'proxy'}->{'uuid'} || '';
		next if ($op_d->{'__specs'}->{'proxy_current'} || '') eq $uuid;
		&proxy_apply($op_d, $match->{'proxy'}, $edt);
		$op_d->{'__specs'}->{'proxy_current'} = $uuid;
		delete $op_d->{'__specs'}->{'proxy_manual_until'};
		&setting_setter({
			app => $edt, setting => 'operator_door', subsetting => $chip_id,
			value => encode_json($op_d)
		});
		&Manager::now_me({
			edt => $edt, chip_id => $chip_id, timestamp => &rightNow(), keep_pairing => 1
		});
	}
	return 1;
}

1;
